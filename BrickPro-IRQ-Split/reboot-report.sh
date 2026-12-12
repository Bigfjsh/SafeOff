#!/bin/sh
# One collection per boot. All system sources are read-only.
set -eu
umask 077
export LC_ALL=C
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
root=
scratch=/tmp
mode=collect
if [ "$#" -ne 0 ]; then
    case "$1:$#" in
        --fixture:2) root=$(CDPATH= cd -- "$2" && pwd -P); scratch=$root/tmp ;;
        --fixture:3)
            root=$(CDPATH= cd -- "$2" && pwd -P); scratch=$root/tmp
            [ "$3" = --clear-history ] || exit 2
            mode=clear ;;
        --record-irq:1) mode=record-irq ;;
        --clear-history:1) mode=clear ;;
        *) exit 2 ;;
    esac
fi
if [ -z "$root" ]; then
    [ "$(cat /etc/model 2>/dev/null)" = TG4040 ] &&
        [ "$(cat /etc/version 2>/dev/null)" = 1.1.1 ] || exit 4
fi
boot=$(cat "$root/proc/sys/kernel/random/boot_id" 2>/dev/null)
printf '%s\n' "$boot" | grep -Eq '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' || exit 4
logs=$here/reboot-logs
records=$logs/incidents
state=$logs/last-boot.txt
[ ! -L "$logs" ] && [ ! -L "$records" ] || exit 1

if [ "$mode" = record-irq ]; then
    irq=$(/bin/sh "$here/irq-split.sh" state) || exit 1
    case "$irq" in on|off|external|recovery) ;; *) exit 1 ;; esac
    mkdir -p "$logs"
    tmp=$(mktemp "$logs/.irq.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    printf '%s\n%s\n%s\n' "$boot" "$irq" "$(date '+%Y-%m-%d %H:%M:%S %z')" > "$tmp"
    mv -f "$tmp" "$logs/mitigation-last-change.txt"
    exit
fi

lock=$scratch/brickpro-irq-collector-$boot
already_collected() {
    [ -r "$state" ] && [ "$(sed -n '1p' "$state")" = "$boot" ]
}
owned_report() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ -f "$1/notice.txt" ] &&
        printf '%s\n' "${1##*/}" | grep -Eq '^[0-9]{9}-[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
}
report_count() {
    n=0
    for entry in "$records"/[0-9]*-*; do
        if owned_report "$entry"; then n=$((n+1)); fi
    done
    echo "$n"
}
prune_reports() {
    set --
    for entry in "$records"/[0-9]*-*; do
        if owned_report "$entry"; then set -- "$@" "$entry"; fi
    done
    while [ "$#" -gt 10 ]; do rm -rf -- "$1" || return 1; shift; done
}
if [ "$mode" = collect ] && already_collected && [ "$(report_count)" -le 10 ]; then exit 0; fi
if ! mkdir "$lock" 2>/dev/null; then
    # The app can open while the startup hook is finishing. Avoid a second collector.
    exit 3
fi
stage=
cleanup() {
    if [ -n "$stage" ]; then rm -rf -- "$stage" || :; fi
    rm -rf -- "$lock" || :
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
if [ "$mode" = clear ]; then
    # Do not delete the only recovery evidence of an interrupted commit.
    already_collected && [ ! -L "$state" ] || exit 1
    total=$(sed -n '2p' "$state")
    case "$total" in ''|*[!0-9]*) exit 1;; esac
    [ "${#total}" -le 9 ] || exit 1
    for entry in "$records"/[0-9]*-*; do
        owned_report "$entry" || continue
        name=${entry##*/}; sequence=${name%%-*}
        value=$(printf '%s\n' "$sequence" | sed 's/^0*//')
        [ -n "$value" ] && [ "$value" -le "$total" ] || exit 1
    done
    # Preserve last-boot, lifetime total, seen digests and transition metadata.
    for entry in "$records"/[0-9]*-*; do
        if owned_report "$entry"; then rm -rf -- "$entry" || exit 1; fi
    done
    echo 'Stored reports cleared; lifetime count and dedup retained.'
    exit 0
fi
if already_collected; then prune_reports; exit; fi

previous=unknown
before=unknown
total=0
: > "$lock/seen"
if [ -r "$state" ]; then
    previous=$(sed -n '1p' "$state")
    printf '%s\n' "$previous" | grep -Eq '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' || exit 1
    total=$(sed -n '2p' "$state")
    before=$(sed -n '4p' "$state")
    sed -n '5,132p' "$state" > "$lock/seen"
    case "$total" in ''|*[!0-9]*) exit 1 ;; esac
    [ "${#total}" -le 9 ] || exit 1
fi
recorded_total=$total
# Recover a committed report even if updating last-boot.txt was interrupted.
for entry in "$records"/[0-9]*-*; do
    [ -f "$entry/notice.txt" ] || continue
    name=${entry##*/}
    sequence=${name%%-*}
    case "$sequence" in *[!0-9]*) continue ;; esac
    [ "${#sequence}" = 9 ] || continue
    value=$(printf '%s\n' "$sequence" | sed 's/^0*//')
    [ -n "$value" ] || continue
    if [ "$value" -gt "$total" ]; then total=$value; fi
    if [ "$value" -gt "$recorded_total" ] && [ -r "$entry/previous-SHA256SUMS" ]; then
        head -n 9 "$entry/previous-SHA256SUMS" >> "$lock/seen"
    fi
    if [ "${name#*-}" = "$boot" ]; then committed=$entry; fi
done

work=$lock/snapshot
mkdir -p "$work/previous" "$work/current"
: > "$work/sources.txt"
: > "$lock/new"
park() {
    # Copy at most limit bytes and record whether bytes were omitted.
    source=$1
    target=$2
    limit=$3
    if [ ! -r "$source" ] || ! head -c "$((limit + 1))" "$source" > "$work/read" 2>/dev/null; then
        printf '%s  unavailable\n' "$target" >> "$work/sources.txt"
        return 1
    fi
    bytes=$(wc -c < "$work/read")
    if [ "$bytes" -gt "$limit" ]; then
        head -c "$limit" "$work/read" > "$work/$target"
        printf '%s  truncated at %s bytes\n' "$target" "$limit" >> "$work/sources.txt"
    else
        mv "$work/read" "$work/$target"
        printf '%s  captured (%s bytes)\n' "$target" "$bytes" >> "$work/sources.txt"
    fi
}
fresh() {
    input=$1
    file=$2
    kind=$3
    park "$input" "previous/$file" 65536 || return 0
    [ -s "$work/previous/$file" ] || return 0
    hash=$(sha256sum "$work/previous/$file")
    sig="${hash%% *}  previous/$file"
    # pstore_blk can move identical records between numbered slots.
    if awk -v digest="${hash%% *}" '$1==digest{found=1} END{exit !found}' "$lock/seen" "$lock/new"; then
        rm "$work/previous/$file"
        printf 'previous/%s  unchanged record excluded\n' "$file" >> "$work/sources.txt"
        return 0
    fi
    printf '%s\n' "$sig" >> "$lock/new"
    if [ "$kind" = kernel ]; then
        case "$file" in *.enc.z|*.z|*.gz) ;; *) printf '%s\n' "$file" >> "$lock/prior-kernel" ;; esac
    fi
}
: > "$lock/prior-kernel"
# Crash dumps have priority over other pstore records. Keep at most eight plus last_kmsg.
slots=0
for input in "$root"/sys/fs/pstore/dmesg-* "$root"/sys/fs/pstore/console-* \
             "$root"/sys/fs/pstore/pmsg-* "$root"/sys/fs/pstore/ftrace-*; do
    [ -f "$input" ] || continue
    file=${input##*/}
    case "$file" in *[!A-Za-z0-9_.-]*) continue ;; esac
    if [ "$slots" -ge 8 ]; then
        printf 'previous/pstore  additional files omitted (limit 8)\n' >> "$work/sources.txt"
        break
    fi
    kind=other
    case "$file" in dmesg-*|console-*) kind=kernel ;; esac
    fresh "$input" "$file" "$kind"
    slots=$((slots + 1))
done
if [ "$slots" -eq 0 ]; then printf 'previous/pstore  no readable records found\n' >> "$work/sources.txt"; fi
fresh "$root/proc/last_kmsg" last_kmsg kernel
park "$root/proc/cmdline" current/cmdline.txt 4096 || :
park "$root/proc/mounts" current/mounts.txt 16384 || :
# Linux watchdog class attributes are passive. Opening /dev/watchdog can arm it.
watchdog_reset=no
: > "$work/current/watchdog.txt"
devices=0
for device in "$root"/sys/class/watchdog/watchdog[0-9]*; do
    [ -d "$device" ] || continue
    devices=$((devices + 1))
    [ "$devices" -le 4 ] || break
    for attr in identity bootstatus status state timeout nowayout; do
        val=$(head -c 160 "$device/$attr" 2>/dev/null) || continue
        printf '%s/%s: %s\n' "${device##*/}" "$attr" "$val" >> "$work/current/watchdog.txt"
        [ "$attr" = bootstatus ] || continue
        case "$val" in
            ''|*[!0-9]*) continue ;;
        esac
        if awk -v val="$val" 'BEGIN {exit (int(val/32)%2 != 1)}'; then watchdog_reset=yes; fi
    done
done
if [ "$devices" -eq 0 ]; then printf 'No watchdog class attributes exposed.\n' > "$work/current/watchdog.txt"; fi

# Only interpret explicit, unambiguous tokens. Always retain the raw command line.
reason=$(awk '{for(i=1;i<=NF;i++) if ($i ~ /^(androidboot[.]bootreason|bootreason|boot_reason|reset_reason)=/) {
    sub(/^[^=]*=/, "", $i)
    if (r != "" && r != $i) conflict=1
    r=$i
}} END {if (conflict) print "conflicting"; else if (r != "") print tolower(r); else print "unavailable"}' \
    "$work/current/cmdline.txt" 2>/dev/null) || reason=unavailable
case "$reason" in ''|*[!a-z0-9,_-]*) reason=unrecognized ;; esac
panic=no
last_panic=no
lockup=no
poweroff=no
while IFS= read -r file; do
    source=$work/previous/$file
    # Panic#N is the pstore dmesg header. Require the full kernel prefix elsewhere.
    case "$file" in
        dmesg-*) if head -n 2 "$source" | grep -aEiq '^(Panic#[0-9]+([[:space:]]|$)|Panic: Total [1-9][0-9]* times$)'; then panic=yes; fi ;;
    esac
    if grep -aEiq '^(<[0-9]+>)?(\[[^]]+\][[:space:]]*)?Kernel panic - not syncing:' "$source"; then
        panic=yes
        [ "$file" != last_kmsg ] || last_panic=yes
    fi
    if grep -aEiq 'watchdog:.*(BUG: soft lockup|hard LOCKUP)|NMI watchdog:.*(soft lockup|hard LOCKUP)' "$source"; then lockup=yes; fi
    if tail -n 8 "$source" | grep -aEq '^(<[0-9]+>)?(\[[^]]+\][[:space:]]*)?(reboot: )?Power down[.!]?$'; then poweroff=yes; fi
done < "$lock/prior-kernel"

transition="Indeterminate boot"
cause=Unknown
confidence=Unknown
proof="No decisive prior-session or boot reason evidence."
if [ "$previous" = unknown ]; then transition="First observed boot"; fi
case "$reason" in
    shutdown|poweroff|power_off|reboot,shutdown) transition="Boot after shutdown"; proof="Explicit shutdown boot reason." ;;
    reboot,userrequested|user_requested|userrequested|reboot,adb|adb_reboot) transition="Intentional reboot"; proof="Explicit user-requested reboot reason." ;;
    poweron|power_on|por|button) transition="Normal power-on"; proof="Boot reason indicates power-on. Previous session ending unknown." ;;
esac
# Retained power-down text is not proof of the immediately prior ending.
if [ "$poweroff" = yes ] && { [ "$transition" = "Indeterminate boot" ] || [ "$transition" = "First observed boot" ]; }; then
    transition="Power-down record; link unknown"
    proof="A retained kernel log ends with a power-down message. Its boot attribution is unknown."
fi
# Boot-specific evidence takes precedence over retained log records.
case "$reason" in
    kernel_panic|panic|reboot,kernel_panic)
        transition="Abnormal reboot"; cause="Kernel panic"; confidence=Confirmed; proof="Explicit kernel panic boot reason." ;;
    *)
        if [ "$watchdog_reset" = yes ]; then
            transition="Abnormal reboot"; cause="Watchdog reset"; confidence=Confirmed; proof="Watchdog bootstatus reports WDIOF_CARDRESET."
        else
            case "$reason" in
                watchdog|wdt|reboot,watchdog)
                    transition="Abnormal reboot"; cause="Watchdog reset"; confidence=Suspected; proof="Boot reason names watchdog. No driver reset flag available." ;;
                unexpected_reset|abnormal_reset|unclean_reset)
                    transition="Abnormal reboot"; proof="Boot reason reports an unexpected reset without a cause." ;;
                unexpected_shutdown|abnormal_shutdown|unclean_shutdown)
                    transition="Unexpected shutdown"; proof="Boot reason explicitly names an abnormal shutdown; initiator and cause are unknown." ;;
                brownout|power_loss|power_failure)
                    transition="Suspected power failure"; cause="Power failure"; confidence=Suspected; proof="Boot reason names a power failure. No independent hardware confirmation." ;;
                *)
                    if [ "$transition" != "Boot after shutdown" ] && [ "$transition" != "Intentional reboot" ]; then
                        if [ "$last_panic" = yes ] && [ "$reason" = unavailable ]; then
                            transition="Abnormal reboot"; cause="Kernel panic"; confidence=Confirmed
                            proof="Fresh previous-session last_kmsg contains the kernel panic signature."
                        elif [ "$panic" = yes ]; then
                            transition="Crash record; boot link unknown"; cause="Kernel panic record"; confidence=Suspected
                            proof="A newly observed retained record proves a kernel panic occurred; the immediately preceding ending is unknown."
                        elif [ "$lockup" = yes ]; then
                            transition="Crash record; boot link unknown"; cause="Kernel lockup record"; confidence=Suspected
                            proof="New retained kernel log reports a lockup. Reset mechanism and boot association unknown."
                        fi
                    fi ;;
            esac
        fi ;;
esac
if [ "$poweroff" = yes ]; then
    proof="$proof Retained power-down text also exists; its boot attribution is unverified."
fi
# A retained panic can be historical. Do not let an explicit clean ending attribute it to this boot.
if [ "$panic" = yes ]; then
    case "$transition" in
        "Abnormal reboot"|"Crash record; boot link unknown") ;;
        *) proof="$proof Retained panic excluded from this transition." ;;
    esac
fi

intent=none
if [ "$previous" != unknown ] && [ -r "$logs/shutdown-intent.txt" ] && [ ! -L "$logs/shutdown-intent.txt" ] &&
   [ "$(sed -n '1p' "$logs/shutdown-intent.txt")" = "$previous" ]; then
    case "$(sed -n '2p' "$logs/shutdown-intent.txt")" in
        requested) intent=requested ;;
        prepared) intent=prepared ;;
        failed) intent=failed ;;
    esac
fi
# A voluntary action marker is not evidence of a completed poweroff.
# Explicit panic/watchdog evidence always takes priority.
if [ "$intent" = requested ] || [ "$intent" = prepared ]; then
    case "$transition" in
        "Boot after shutdown")
            transition="Requested shutdown; kernel evidence"
            proof="$proof Safe Shutdown was requested in the previous observed boot." ;;
        "Abnormal reboot"|"Crash record; boot link unknown"|"Intentional reboot"|"Unexpected shutdown"|"Suspected power failure")
            proof="$proof Safe Shutdown request also exists; its completion is not established." ;;
        *)
            if [ "$intent" = prepared ]; then
                transition="Shutdown prepared; end unknown"
                proof="User requested Safe Shutdown and reached the sync preparation stage. SD closure and actual poweroff are not established."
            else
                transition="Shutdown requested; end unknown"
                proof="User requested Safe Shutdown in the preceding observed boot. Actual completion and reason for power loss are not established."
            fi ;;
    esac
elif [ "$intent" = failed ]; then
    proof="$proof Previous Safe Shutdown attempt was marked failed."
fi
# Passive current-boot observations. They do not establish who initiated a shutdown.
if [ -n "$root" ]; then
    grep -aEi 'fix to (hot reboot|cold boot), save boot reason|FAT-fs.*not properly unmounted|exfat.*not properly unmounted' "$root/fixtures/dmesg" > "$lock/boot-hints" 2>/dev/null || :
else
    dmesg 2>/dev/null | grep -aEi 'fix to (hot reboot|cold boot), save boot reason|FAT-fs.*not properly unmounted|exfat.*not properly unmounted' | head -n 12 > "$lock/boot-hints" || :
fi
# Correlate two early-boot observations only for the mounted card on this model.
# A single dirty-volume warning can also follow a card removed in another machine.
card=$(awk '$2=="/mnt/SDCARD" && $1 ~ /^\/dev\/mmcblk[0-9]+p[0-9]+$/ &&
            ($3=="vfat" || $3=="exfat"){sub(/^\/dev\//,"",$1); print $1}' "$work/current/mounts.txt" 2>/dev/null) || card=
case "$transition" in
    "Indeterminate boot"|"Shutdown prepared; end unknown"|"Shutdown requested; end unknown")
        if [ "$previous" != unknown ] && [ -n "$card" ] &&
            awk -v card="$card" '/^\[[[:space:]]*[0-9]+\.[0-9]+\]/ {
                t=$0; sub(/^\[[[:space:]]*/,"",t); sub(/\].*/,"",t)
                if (t+0>30) next
                if (index($0,"fix to hot reboot, save boot reason")) hot=1
                if (index($0,"(" card "):") && /not properly unmounted/) dirty=1
            } END {exit !(hot && dirty)}' "$lock/boot-hints"; then
            transition="Unexpected shutdown"
            proof="Early hot reboot hint and unclean mount of the current SD volume. Initiator and reset cause unknown. Prior intent: $intent."
        fi ;;
esac
case "$transition" in
    "Abnormal reboot") if [ "$cause" = "Kernel panic" ] && [ "$confidence" = Confirmed ]; then class="Confirmed Crash"; else class="Suspected Unexpected Reboot"; fi ;;
    "Unexpected shutdown"|"Suspected power failure") class="Suspected Unexpected Reboot" ;;
    "Requested shutdown; kernel evidence"|"Boot after shutdown"|"Intentional reboot") class="Normal Shutdown/Boot" ;;
    *) class="Unknown Boot Transition" ;;
esac
btime=$(awk '$1=="btime" && $2 ~ /^[0-9]+$/ {print $2; exit}' "$root/proc/stat" 2>/dev/null) || btime=
[ -n "$btime" ] || btime=unknown
mkdir -p "$records"
# Remove only our fixed staging directory, which may survive a previous power loss.
stage=$logs/.pending
[ ! -L "$stage" ] || exit 1
if [ -d "$stage" ]; then rm -rf -- "$stage"; fi
mkdir "$stage"

if { [ "$transition" = "Abnormal reboot" ] || [ "$transition" = "Crash record; boot link unknown" ] ||
    [ "$transition" = "Unexpected shutdown" ] || [ "$transition" = "Suspected power failure" ]; } && [ -z "${committed:-}" ]; then
    # Store context only for an incident. Current boot logs never enter the cause classifier.
    park "$root/proc/meminfo" current/meminfo.txt 16384 || :
    park "$root/proc/interrupts" current/interrupts.txt 16384 || :
    if [ -n "$root" ]; then
        park "$root/fixtures/dmesg" current/dmesg.txt 131072 || :
        park "$root/fixtures/logread" current/syslog.txt 32768 || :
        park "$root/fixtures/irq" current/irq-split.txt 4096 || :
    else
        if dmesg 2>/dev/null | tail -c 131073 > "$lock/dmesg" && [ -s "$lock/dmesg" ]; then
            tail -c 131072 "$lock/dmesg" > "$work/current/dmesg.txt"
            if [ "$(wc -c < "$lock/dmesg")" -gt 131072 ]; then
                printf 'current/dmesg.txt  truncated to newest 131072 bytes\n' >> "$work/sources.txt"
            else printf 'current/dmesg.txt  captured from dmesg\n' >> "$work/sources.txt"
            fi
        else printf 'current/dmesg.txt  unavailable\n' >> "$work/sources.txt"; fi
        if command -v logread >/dev/null && command -v timeout >/dev/null &&
           timeout 2 logread 2>/dev/null | tail -c 32769 > "$lock/logread" && [ -s "$lock/logread" ]; then
            syslog_source=logread
        elif [ -f /tmp/log/messages ] && tail -c 32769 /tmp/log/messages > "$lock/logread" 2>/dev/null &&
             [ -s "$lock/logread" ]; then
            syslog_source=/tmp/log/messages
        else
            syslog_source=
        fi
        if [ -n "$syslog_source" ]; then
            tail -c 32768 "$lock/logread" > "$work/current/syslog.txt"
            if [ "$(wc -c < "$lock/logread")" -gt 32768 ]; then
                printf 'current/syslog.txt  %s truncated to newest 32768 bytes\n' "$syslog_source" >> "$work/sources.txt"
            else printf 'current/syslog.txt  captured from %s\n' "$syslog_source" >> "$work/sources.txt"
            fi
        else printf 'current/syslog.txt  unavailable\n' >> "$work/sources.txt"; fi
        { /bin/sh "$here/irq-split.sh" state; /bin/sh "$here/irq-split.sh" status; } \
            > "$work/current/irq-split.txt" 2>&1 || :
    fi
    if [ -n "$root" ]; then
        park "$root/fixtures/protection" current/protection.txt 512 || :
    else
        {
            printf 'Saved profile and Custom choices: '
            /bin/sh "$here/protection-policy.sh" profile || echo unknown
            printf 'Console Guard live: '
            /bin/sh "$here/console-guard.sh" state || echo unknown
        } > "$work/current/protection.txt" 2>/dev/null
    fi
    # Bounded context for this boot. Never pass console activity to the classifier.
    {
        printf 'Console Guard at collection: '
        if [ -n "$root" ]; then
            /bin/sh "$here/console-guard.sh" --fixture "$root" state || echo unknown
        else
            /bin/sh "$here/console-guard.sh" state || echo unknown
        fi
        printf 'printk (live): '
        awk 'NF==4 && $0~/^[0-9[:space:]]+$/ {print $1,$2,$3,$4;ok=1;exit}
            END{if(!ok)exit 1}' "$root/proc/sys/kernel/printk" || echo unknown
        printf 'Ignore log level: '
        case "$(cat "$root/sys/module/printk/parameters/ignore_loglevel" || :)" in
            Y|1) echo yes ;; N|0) echo no ;; *) echo unknown ;;
        esac
        printf 'Active consoles: '
        awk '/\(.*E.*\)/ && $1~/^[a-zA-Z0-9_-]+$/ {printf "%s ",$1;found=1}
             END{if(!found)printf "unknown"; print ""}' "$root/proc/consoles" || echo unknown
    } 2>/dev/null > "$work/current/console.txt"
    # Report the busiest timestamped second per file, regardless of console filtering.
    kernel_peak() {
        [ -s "$1" ] || return 0
        awk -v source="$2" '
          /^(<[0-9]+>)?\[[[:space:]]*[0-9]+\.[0-9]+\]/ {
              sub(/^[^[]*\[[[:space:]]*/, ""); sub(/\..*/, "")
              if (n && second!=$0) n=0
              second=$0
              if (++n>peak) {peak=n;when=second}
          }
          END {
              if (peak) printf "%s peak: %d line(s) in second %s%s\n",source,peak,when,
                             (peak>=100?" (burst)":"")
          }' "$1"
    }
    zones=0
    : > "$work/current/thermal.txt"
    for zone in "$root"/sys/class/thermal/thermal_zone[0-9]*; do
        [ -r "$zone/temp" ] || continue
        zones=$((zones + 1))
        [ "$zones" -le 8 ] || break
        printf '%s %s %s\n' "${zone##*/}" "$(head -c 80 "$zone/type" 2>/dev/null || :)" \
            "$(head -c 80 "$zone/temp" 2>/dev/null || :)" >> "$work/current/thermal.txt"
    done
    mount_state=unknown
    previous_capture="No prior log"
    if [ -s "$lock/new" ]; then previous_capture="Prior record available"; fi
    if [ -r "$work/current/mounts.txt" ]; then
        # On StockOS the app normally lives on /mnt/SDCARD. Select the deepest mount.
        mount_state=$(awk -v path="$here" '($2=="/" || path==$2 || index(path,$2"/")==1) && length($2)>n {
            n=length($2); opts=$4
        } END {
            if (opts ~ /(^|,)ro(,|$)/) print "read-only";
            else if (opts ~ /(^|,)rw(,|$)/) print "read-write";
            else print "unknown";
        }' "$work/current/mounts.txt")
    fi
    detected=$(date '+%Y-%m-%d %H:%M:%S %z')
    storage="Report saved / $mount_state / $previous_capture"
    if grep -Eq 'truncated|omitted' "$work/sources.txt"; then storage="$storage (bounded)"; fi
    storage_warning='I/O error|Buffer I/O|blk_update_request:.*error|FAT-fs.*(error|not properly unmounted)|exfat.*(error|not properly unmounted)|EXT[234]-fs.*error|mmcblk.*(error|timeout)|usb.*device descriptor read.*error|uas.*(abort|reset)'
    storage_observation="No storage warning captured"
    for file in "$work"/previous/dmesg-* "$work"/previous/console-* "$work"/previous/last_kmsg \
                "$work"/current/dmesg.txt "$work"/current/syslog.txt; do
        [ -f "$file" ] || continue
        case "$file" in *.enc.z|*.gz|*.z) continue ;; esac
        if grep -aEiq "$storage_warning" "$file"; then storage_observation="Storage warnings captured"; break; fi
    done
    if [ "$storage_observation" = "Storage warnings captured" ]; then storage="$storage / I/O warnings"; fi
    printf '%s\n%s\n%s\n%s\n%s\n' "$detected" "$cause" "$confidence" "$storage" "$class" > "$work/notice.txt"
    {
        printf 'Brick Pro IRQ Split - Reboot Report\n\n'
        printf 'Classification: %s\n' "$class"
        printf 'Detected at: %s\n' "$detected"
        printf 'Crash time: unavailable. Detection time uses the device clock.\n'
        printf 'Boot epoch: %s (previous observed boot epoch: %s)\n' "$btime" "$before"
        printf 'Transition: %s\nCause: %s\nConfidence: %s\n' "$transition" "$cause" "$confidence"
        printf 'Evidence: %s\nBoot reason token: %s\n' "$proof" "${reason:-unavailable}"
        printf 'Panic record: %s. Watchdog reset flag: %s. Lockup text: %s.\n' "$panic" "$watchdog_reset" "$lockup"
        printf 'Current boot ID: %s\nPrevious observed boot ID: %s\n' "$boot" "$previous"
        printf 'Prior record attribution: persistent records may predate the previous observed boot.\n'
        # Describe only a timestamped signature within one fresh kernel record.
        # Never promote this signature to a cause or attach it to the latest reset.
        while IFS= read -r src; do
            awk -v src="$src" '
              /^(<[0-9]+>)?\[[[:space:]]*[0-9]+\.[0-9]+\]/ {
                t=$0; sub(/^[^[]*\[[[:space:]]*/,"",t); sub(/\].*/,"",t); t+=0
                if (t<last) {wake=0;timeout=0;pc=0;cpu="?"}
                last=t
                if (/PM: suspend exit /) wake=t
                if (/\[i2c3\] xfer timeout \(dev addr:0x28\)/){timeout=t;pc=0;cpu="?"}
                if (timeout && /CPU: [0-9]+ PID:/){cpu=$0;sub(/^.*CPU: /,"",cpu);sub(/ .*/,"",cpu)}
                if (timeout && /PC is at sunxi_i2c_handler[+]/)pc=t
                if (/Kernel panic - not syncing:/){
                    if(timeout && pc && t-timeout<=1 && /Fatal exception in interrupt/){
                        printf "Retained %s: I2C3 0x28 timeout, sunxi_i2c_handler on CPU %s, panic %.1f ms after timeout.\n",src,cpu,(t-timeout)*1000
                        if(wake && wake<=timeout && t-wake<=10)printf "Same record: panic %.3f s after suspend exit. Trigger unknown.\n",t-wake
                    }
                    timeout=0;pc=0;wake=0
                }
              }' "$work/previous/$src"
        done < "$lock/prior-kernel"
        printf 'Prior Safe Shutdown intent: %s (not proof of completion).\n' "$intent"
        printf 'Current boot hints (not proof of previous shutdown cause):\n'
        cat "$lock/boot-hints"
        printf 'Storage: %s\n%s. Save/file integrity: not assessed.\n' "$storage" "$storage_observation"
        printf '\nIRQ split (current boot)\n'
        if [ -s "$work/current/irq-split.txt" ]; then head -n 6 "$work/current/irq-split.txt"; else printf 'Unavailable.\n'; fi
        printf '\nIRQ split (previous observed boot, last app action)\n'
        if [ "$previous" != unknown ] && [ -r "$logs/mitigation-last-change.txt" ] &&
           [ "$(sed -n '1p' "$logs/mitigation-last-change.txt")" = "$previous" ]; then
            sed -n '2,3p' "$logs/mitigation-last-change.txt"
        else printf 'Unavailable.\n'; fi
        printf '\nProtection at collection (current boot, before app recovery)\n'
        if [ -s "$work/current/protection.txt" ]; then head -n 3 "$work/current/protection.txt"; else printf 'Unavailable.\n'; fi
        printf '\nSaved protection state (previous observed boot, last action)\n'
        if [ "$previous" != unknown ] && [ -r "$logs/protection-last-state.txt" ] &&
           [ "$(sed -n '1p' "$logs/protection-last-state.txt")" = "$previous" ]; then
            sed -n '2,4p' "$logs/protection-last-state.txt"
        else printf 'Unavailable.\n'; fi
        printf '\nConsole diagnostics (current boot)\n'
        cat "$work/current/console.txt"
        printf 'Kernel lines in captured samples, not measured UART traffic.\n'
        kernel_peak "$work/current/dmesg.txt" "Current boot"
        while IFS= read -r src; do
            kernel_peak "$work/previous/$src" "Retained $src"
        done < "$lock/prior-kernel"
        printf '\nMemory and CMA (current boot)\n'
        if [ -r "$work/current/meminfo.txt" ]; then
            awk '/^(MemTotal|MemFree|MemAvailable|SwapTotal|SwapFree|CmaTotal|CmaFree):/ {print}' "$work/current/meminfo.txt"
        else printf 'Unavailable.\n'; fi
        printf '\nThermal zones (current boot, raw millidegrees Celsius)\n'
        if [ -s "$work/current/thermal.txt" ]; then cat "$work/current/thermal.txt"; else printf 'Unavailable.\n'; fi
        printf '\nWatchdog (current driver attributes)\n'
        head -n 12 "$work/current/watchdog.txt"
        printf '\nLog excerpts (observations, not root-cause proof)\n'
        for scope in previous current; do
            case "$scope" in
                previous) printf '\nRetained records from before the current boot\n' ;;
                current) printf '\nCurrent boot records\n' ;;
            esac
            for file in "$work/$scope"/*; do
                case "${file##*/}" in dmesg-*|dmesg.txt|console-*|last_kmsg|syslog.txt) ;; *) continue ;; esac
                case "$file" in *.enc.z|*.gz|*.z) continue ;; esac
                grep -aEi 'boot.?reason|hot reboot|cold boot|i2c|twi[0-9]|wifi|wlan|sdio|xr829|irq|ledcirq|powervr|pvrsrv|sgx|watchdog|lockup|panic|out of memory|oom-kill|cma:|thermal|usb|mmcblk|scsi|uas|nvme|sata|i/o error|fat-fs|exfat|ext4-fs|filesystem' "$file" |
                    tail -n 12 | cut -c 1-240 |
                    awk -v name="${file##*/}" '{gsub(/[^[:print:][:blank:]]/,"?"); print name ": " $0}'
            done
        done
        printf '\nSource availability and capture limits\n'
        cat "$work/sources.txt"
    } > "$work/report.txt"
    cp "$lock/new" "$work/previous-SHA256SUMS"
    rm -f "$work/read"
    total=$((total + 1))
    name=$(printf '%09d-%s' "$total" "$boot")
    cp -R "$work" "$stage/incident"
    mv "$stage/incident" "$records/$name"
elif [ -n "${committed:-}" ]; then
    saved_class=$(sed -n 's/^Classification: //p' "$committed/report.txt" | head -n 1)
    [ -z "$saved_class" ] || class=$saved_class
    saved_proof=$(sed -n 's/^Evidence: //p' "$committed/report.txt" | head -n 1)
    [ -z "$saved_proof" ] || proof=$saved_proof
    stored_transition=$(sed -n 's/^Transition: //p' "$committed/report.txt" | head -n 1)
    case "$stored_transition" in
        "Abnormal reboot"|"Crash record; boot link unknown"|"Unexpected shutdown"|"Suspected power failure") transition=$stored_transition ;;
        *) transition="Abnormal reboot" ;;
    esac
fi
{
    printf 'Classification: %s\n' "$class"
    printf 'Boot ID: %s\nTransition: %s\nEvidence: %s\nBoot reason: %s\nPrior Safe Shutdown intent: %s\n' "$boot" "$transition" "$proof" "$reason" "$intent"
    printf 'Previous observed boot ID: %s\n' "$previous"
    printf 'Previous saved/live protection snapshot (last action, not continuous monitoring):\n'
    if [ "$previous" != unknown ] && [ -r "$logs/protection-last-state.txt" ] &&
       [ "$(sed -n '1p' "$logs/protection-last-state.txt")" = "$previous" ]; then
        sed -n '2,4p' "$logs/protection-last-state.txt"
    else printf 'Unavailable.\n'; fi
    printf 'Current boot hints (not proof of previous shutdown cause):\n'
    head -n 12 "$lock/boot-hints"
    printf 'Current battery readings (not evidence of earlier power loss):\n'
    battery=$root/sys/class/power_supply/axp2202-battery/uevent
    if [ -r "$battery" ]; then
        grep -E '^POWER_SUPPLY_(STATUS|CAPACITY|VOLTAGE_NOW|TEMP|HEALTH)=' "$battery" | head -n 5 || :
    else printf 'Unavailable.\n'; fi
    printf '\nRecent observed boots (detection time, newest first)\n'
    observed=$(date '+%Y-%m-%d %H:%M:%S %z')
    printf 'Boot | %s | %s | %s | %s\n' "$boot" "$observed" "$class" "$transition"
    if [ -f "$logs/last-transition.txt" ]; then
        awk -F ' [|] ' -v id="$boot" '$1=="Boot" && NF==5 && $2!=id && !seen[$2]++ && ++n<=15' "$logs/last-transition.txt"
    fi
} > "$stage/last-transition.txt"
{
    printf '%s\n%s\n%s\n%s\n' "$boot" "$total" "$transition" "$btime"
    cat "$lock/new" "$lock/seen" | awk '!seen[$0]++ && ++n<=128'
} > "$stage/last-boot.txt"
# Commit the lifetime count and dedup state before pruning old reports.
# If interrupted after commit, the same-boot collector retries only rotation.
mv -f "$stage/last-transition.txt" "$logs/last-transition.txt"
mv -f "$stage/last-boot.txt" "$state"
prune_reports
