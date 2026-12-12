#!/bin/sh
# v0.8: mandatory external connection and on-disk flag gates; no forced shutdown.
set -eu
umask 077
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
mp=/mnt/SDCARD
svcdir=$mp/System/sftpgo
svc=$svcdir/sftpgo
root=
action=${1:-check}
case "$action" in
    check|request|commit) ;;
    --fixture)
        [ "$#" = 3 ] || exit 2
        root=$(CDPATH= cd -- "$2" && pwd -P)
        action=$3
        case "$action" in check|test) ;; *) exit 2 ;; esac ;;
    *) exit 2 ;;
esac
msg() { printf '%s\n' "$*"; }
fail() { msg "Safe Shutdown: $*"; exit 1; }
identity() {
    [ -n "$root" ] || { [ "$(id -u)" = 0 ] && [ "$(cat /etc/model)" = TG4040 ] &&
        [ "$(cat /etc/version)" = 1.1.1 ]; }
}
identity || fail 'Unsupported device or firmware'
boot=$(cat "$root/proc/sys/kernel/random/boot_id")
printf '%s\n' "$boot" | grep -Eq '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' || fail 'Boot identity unavailable'
lock=$root/tmp/brickpro-irq-shutdown-lock-$boot
mountline() {
    awk -v m="$mp" '$2==m{if($1!~/^\/dev\/mmcblk1p[0-9]+$/ || $3!~/^(vfat|exfat)$/) bad=1; print $1,$3,$4; n++}
       index($2,m"/")==1{bad=1} END{exit(n!=1 || bad)}' "$root/proc/mounts"
}
mode_is() {
    printf '%s\n' "$1" | awk -v m="$2" '{n=split($3,a,","); for(i=1;i<=n;i++) if(a[i]==m) ok=1} END{exit !ok}'
}
# Compare original mount options independent of order; RW recovery must
# preserve the original SD mount policy, including sync/noexec/noatime.
normalized_options() {
    printf '%s\n' "$1" | awk '{print $3}' | tr ',' '\n' | sort
}
generic_flags() {
    printf '%s\n' "$1" | awk '{n=split($3,a,",");for(i=1;i<=n;i++)
        if(a[i]~/^(nosuid|nodev|noexec|sync|dirsync|noatime|nodiratime|relatime|strictatime|lazytime)$/)
        printf ",%s",a[i]}'
}
super_mode_is() {
    [ -z "$root" ] || return 0
    awk -v m="$mp" -v mode="$1" '$5==m {
        n++; a=0;b=0; count=split($6,f,",");for(j=1;j<=count;j++)if(f[j]==mode)a=1
        for(k=7;k<=NF;k++)if($k=="-"){count=split($(k+3),f,",");for(j=1;j<=count;j++)if(f[j]==mode)b=1;break}
        if(a && b)ok++
    }END{exit(n!=1 || ok!=1)}' /proc/self/mountinfo
}
same_mount() {
    [ -n "$1" ] && [ "${1%% *}" = "$expected" ] &&
        [ "$(printf '%s\n' "$1" | awk '{print $2}')" = "$expected_fs" ]
}
unique_source() {
    awk -v s="$1" -v m="$mp" '$1==s && $2!=m {bad=1} END{exit bad}' "$root/proc/mounts" || return 1
    if [ -z "$root" ]; then
        awk -v m="$mp" '$5==m{id=$3;n++} {count[$3]++} END{exit(n!=1 || count[id]!=1)}' /proc/self/mountinfo
    fi
}
proc_stamp() {
    sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '$1!="Z" && NF>=20{print $20}'
}
exact_service() {
    p=$1
    [ "$(readlink "/proc/$p/exe" 2>/dev/null || :)" = "$svc" ] || return 1
    awk '$1=="Uid:" && $2==0 && $3==0 {ok=1} END{exit !ok}' "/proc/$p/status" 2>/dev/null || return 1
    args=$(tr '\000' '\n' < "/proc/$p/cmdline" 2>/dev/null) || return 1
    a=$(printf '%s\nserve\n-c\n%s/' "$svc" "$svcdir")
    b=$(printf '%s\nserve\n-c\n%s' "$svc" "$svcdir")
    [ "$args" = "$a" ] || [ "$args" = "$b" ] || return 1
    [ -n "$(proc_stamp "$p")" ]
}
service_pid() {
    if [ -n "$root" ]; then
        [ ! -f "$root/service-unsupported" ] || return 2
        if [ -f "$root/service-idle" ] || [ -f "$root/service-active" ] || [ -f "$root/service-timeout" ]; then echo 1234; fi
        return 0
    fi
    found=
    for p in /proc/[0-9]*; do
        [ -r "$p/comm" ] || continue
        [ "$(cat "$p/comm" 2>/dev/null || :)" = sftpgo ] || continue
        id=${p##*/}
        [ -n "$(proc_stamp "$id")" ] || continue
        exact_service "$id" || return 2
        [ -z "$found" ] || return 2
        found=$id
    done
    [ -z "$found" ] || printf '%s\n' "$found"
}
service_idle() {
    if [ -n "$root" ]; then [ ! -f "$root/service-active" ]; return; fi
    pid=$1
    exact_service "$pid" || return 1
    [ -r /proc/net/tcp ] || return 1
    for f in /proc/"$pid"/fd/[0-9]*; do
        [ -L "$f" ] || continue
        path=$(readlink "$f" 2>/dev/null) || continue
        case "$path" in
            socket:\[*\])
                inode=${path#socket:[}; inode=${inode%]}
                case "$inode" in ''|*[!0-9]*) return 1 ;; esac
                # Every owned TCP socket must be listening; other TCP states
                # indicate a connection/transfer or a close still in progress.
                states=$(awk -v i="$inode" '$10==i{print $4}' /proc/net/tcp /proc/net/tcp6 2>/dev/null || :)
                if [ -n "$states" ]; then
                    [ -z "$(printf '%s\n' "$states" | grep -v '^0A$' || :)" ] || return 1
                else
                    # Unknown socket type: do not guess it is idle.
                    return 1
                fi ;;
            "$svcdir"/*) ;;
            /*) [ ! -f "$path" ] || return 1 ;;
        esac
    done
    exact_service "$pid"
}
find_writer() {
    ignore=$1
    if [ -n "$root" ]; then
        if [ -f "$root/writer" ]; then echo 'fixture-writer'; return 0; fi
        if [ -f "$root/service-idle" ] && [ "$ignore" != 1234 ]; then echo sftpgo; return 0; fi
        return 1
    fi
    for f in /proc/[0-9]*/fd/[0-9]*; do
        [ -L "$f" ] || continue
        path=$(readlink "$f" 2>/dev/null) || continue
        case "$path" in "$mp"|"$mp"/*|/dev/mmcblk1|/dev/mmcblk1p[0-9]*|/dev/block/mmcblk1|/dev/block/mmcblk1p[0-9]*) ;; *) continue ;; esac
        proc=${f%/fd/*}; id=${proc##*/}
        if [ -n "$ignore" ] && [ "$id" = "$ignore" ] && exact_service "$id"; then continue; fi
        info=$proc/fdinfo/${f##*/}
        if awk '$1=="flags:" && $2~/^[0-7]+$/ {d=substr($2,length($2),1); if(d==1||d==2||d==3||d==5||d==6||d==7) found=1} END{exit !found}' "$info" 2>/dev/null; then
            name=$(head -c 40 "$proc/comm" 2>/dev/null || :)
            printf '%s (PID %s)\n' "${name:-unknown}" "$id"
            return 0
        fi
    done
    return 1
}
# Shutdown connection and on-disk flag gates, included in the RAM transaction.
# root is empty on the real device and points into a private fixture otherwise.
# All probes are read-only; a missing/ambiguous signal is never a positive result.
storage_export_clear() {
    if [ -n "$root" ] && [ ! -f "$root/guard-fixture" ]; then return 0; fi
    for f in "$root"/sys/class/android_usb/*/f_mass_storage/lun*/file \
             "$root"/sys/class/android_usb/*/f_mass_storage/lun/file \
             "$root"/sys/kernel/config/usb_gadget/*/functions/mass_storage.*/lun.*/file \
             "$root"/config/usb_gadget/*/functions/mass_storage.*/lun.*/file \
             "$root"/sys/class/udc/*/device/gadget/lun*/file; do
        [ -e "$f" ] || continue
        v=$(cat "$f" 2>/dev/null) || return 1
        [ -z "$v" ] || return 1
    done
    return 0
}
# TG4040 StockOS 1.1.1: both gadget state exports can remain CONFIGURED
# after physical VBUS disappears (confirmed on-device via SSH).
# This narrow exception needs the exact AXP2202 supply and battery evidence;
# it never treats a missing or ambiguous reading as detached.
axp2202_detached() {
    p="$root/sys/class/power_supply/axp2202-usb"
    b="$root/sys/class/power_supply/axp2202-battery"
    [ "$(cat "$p/type" 2>/dev/null)" = USB ] &&
    [ "$(cat "$p/online" 2>/dev/null)" = 0 ] &&
    [ "$(cat "$p/present" 2>/dev/null)" = 0 ] &&
    [ "$(cat "$b/type" 2>/dev/null)" = Battery ] &&
    [ "$(cat "$b/status" 2>/dev/null)" = Discharging ]
}
usb_clear() {
    if [ -n "$root" ] && [ ! -f "$root/guard-fixture" ]; then return 0; fi
    seen=0
    stale=0
    android="$root/sys/class/android_usb/android0/state"
    udc="$root/sys/class/udc/5100000.udc-controller/state"
    if [ "$(cat "$android" 2>/dev/null || :)" = CONFIGURED ] &&
       [ "$(cat "$udc" 2>/dev/null || :)" = configured ] &&
       axp2202_detached; then
        stale=1
    fi
    # All other gadget states remain fail closed. Only the measured exact
    # stale pair is eligible, and physical supply is checked again below.
    for f in "$root"/sys/class/android_usb/*/state "$root"/sys/class/udc/*/state; do
        [ -e "$f" ] || continue
        v=$(cat "$f" 2>/dev/null) || return 1
        case "$v" in DISCONNECTED|'not attached') seen=1;;
            CONFIGURED)
                [ "$stale" = 1 ] && [ "$f" = "$android" ] || return 1
                seen=1;;
            configured)
                [ "$stale" = 1 ] && [ "$f" = "$udc" ] || return 1
                seen=1;;
            *) return 1;; esac
    done
    # VBUS provides an independent conservative gate. Do not infer that
    # "DISCONNECTED" means charge-only if USB power is present.
    for d in "$root"/sys/class/power_supply/*; do
        [ -d "$d" ] || continue
        n=${d##*/}
        t=$(cat "$d/type" 2>/dev/null || :)
        case "$n:$t" in *[Uu][Ss][Bb]*:*|*:USB*|*:Mains)
            # Only USB/external power supplies; never battery.
            got=0
            for f in "$d/online" "$d/present"; do
                [ -e "$f" ] || continue
                v=$(cat "$f" 2>/dev/null) || return 1
                [ "$v" = 0 ] || return 1
                got=1
            done
            [ "$got" = 1 ] || return 1
            case "$t" in Mains) ;; *) seen=1;; esac;;
        esac
    done
    [ "$seen" = 1 ] || return 1
    if [ "$stale" = 1 ]; then
        # Debounce physical unplug, then recheck the exact evidence.
        if [ -z "$root" ]; then sleep 1; fi
        axp2202_detached || return 1
        [ "$(cat "$android" 2>/dev/null || :)" = CONFIGURED ] &&
        [ "$(cat "$udc" 2>/dev/null || :)" = configured ] || return 1
    fi
    storage_export_clear
}
remote_clear() {
    # Check standard SSH/ADB ports, and socket ownership for nonstandard ports.
    # TIME_WAIT and CLOSED are not active sessions.
    [ -r "$root/proc/net/tcp" ] || return 1
    set -- "$root/proc/net/tcp"
    if [ -e "$root/proc/net/tcp6" ]; then
        [ -r "$root/proc/net/tcp6" ] || return 1
        set -- "$@" "$root/proc/net/tcp6"
    fi
    active=$(awk 'FNR==1{headers++;if($1!="sl")bad=1;next}
        NF && (NF<10 || $4!~/^[0-9A-F][0-9A-F]$/ || $10!~/^[0-9]+$/){bad=1;next}
        NF>=10 && $4!="0A" && $4!="06" && $4!="07" {
            if($2 ~ /:(0016|15B3)$/) print "standard";
            if($10~/^[0-9]+$/ && $10!="0")print $10
        } END{exit (bad || headers!=ARGC-1)}' "$@") || return 1
    case "
$active
" in *'
standard
'*) return 1;; esac
    [ -n "$active" ] || return 0
    for p in "$root"/proc/[0-9]*; do
        [ -d "$p" ] || continue
        if ! IFS= read -r n < "$p/comm"; then
            [ ! -d "$p" ] && continue
            return 1
        fi
        case "$n" in sshd|sshd-session|sshd-auth|dropbear|adbd) ;; *) continue;; esac
        [ -r "$p/fd" ] && [ -x "$p/fd" ] || return 1
        for f in "$p"/fd/[0-9]*; do
            [ -L "$f" ] || continue
            target=$(readlink "$f" 2>/dev/null) || return 1
            case "$target" in socket:\[*\])
                inode=${target#socket:[}; inode=${inode%]}
                case "
$active
" in *"
$inode
"*) return 1;; esac;;
            esac
        done
    done
    return 0
}
connection_gate() {
    if [ -n "$root" ] && [ ! -f "$root/guard-fixture" ]; then return 0; fi
    storage_export_clear || fail 'USB storage export detected. Disconnect USB and retry.'
    usb_clear || fail 'USB connected or unverified. Unplug USB cable and retry.'
    remote_clear || fail 'SSH or ADB network session active or unverified. Disconnect and retry.'
}
# Read only a bounded number of bytes. The real transaction runs from RAM;
# no writes to the block device or clearing of dirty flags.
disk_read() {
    # Arguments: block/fixture image, byte offset, length. Output decimal bytes.
    # od seeks to the offset. Use run_io on-device so a stalled read cannot race
    # rollback or poweroff. The private output is always in RAM.
    if [ -n "$root" ]; then
        od -An -v -tu1 -j "$2" -N "$3" "$1" > "$ram/guard-bytes" || return 1
    else
        run_io od -An -v -tu1 -j "$2" -N "$3" "$1" > "$ram/guard-bytes" || return 1
    fi
}
disk_bytes() {
    # Normalize and validate count without relying on the pipeline exit status.
    awk -v count="$1" '{
        for(i=1;i<=NF;i++){if($i!~/^[0-9]+$/ || $i>255)bad=1;
            printf "%s%s",n?" ":"",$i;n++}
        } END{printf "\n";exit(n!=count || bad)}' "$ram/guard-bytes"
}
disk_flags_clear() {
    dev=$expected
    if [ -n "$root" ]; then
        # Existing fixture runs create no raw device. New dedicated tests
        # provide real synthetic sectors; legacy cases model clean flags.
        [ ! -f "$root/fail-disk-flags" ] || return 1
        [ -f "$root/disk-image" ] || return 0
        dev=$root/disk-image
    else
        [ -b "$dev" ] || return 1
    fi
    disk_read "$dev" 0 512 || return 1
    bytes=$(disk_bytes 512) || return 1
    # Output: bps, reserved sectors, FAT count, FAT size, extended flags.
    # Reject FAT12/16, malformed BPB, wrong signature, impossible layout.
    if [ "$expected_fs" = vfat ]; then
        geometry=$(printf '%s\n' "$bytes" | awk '{
            bps=$12+256*$13; spc=$14; r=$15+256*$16; nf=$17;
            root=$18+256*$19; f16=$23+256*$24;
            f32=$37+256*$38+65536*$39+16777216*$40;
            ext=$41+256*$42; total=$33+256*$34+65536*$35+16777216*$36;
            if(NF!=512 || $511!=85 || $512!=170 || ($67!=40 && $67!=41) ||
               (bps!=512 && bps!=1024 && bps!=2048 && bps!=4096) ||
               (spc!=1 && spc!=2 && spc!=4 && spc!=8 && spc!=16 && spc!=32 && spc!=64 && spc!=128) ||
               r<1 || (nf!=1 && nf!=2) || root!=0 || f16!=0 || f32<1 ||
               total<=r+nf*f32 || (total-r-nf*f32)/spc<65525 ||
               int($66)%2!=0)exit 1;
            printf "%.0f %.0f %.0f %.0f %.0f\n",bps,r,nf,f32,ext
        }') || return 1
        set -- $geometry
        [ "$#" = 5 ] || return 1
        bps=$1; reserved=$2; nf=$3; fatsz=$4; ext=$5
        first=0; end=$nf
        if [ $((ext & 128)) -ne 0 ]; then
            first=$((ext & 15)); [ "$first" -lt "$nf" ] || return 1
            end=$((first+1))
        fi
        i=$first
        while [ "$i" -lt "$end" ]; do
            offset=$(((reserved+i*fatsz)*bps+4))
            disk_read "$dev" "$offset" 4 || return 1
            entry=$(disk_bytes 4) || return 1
            # FAT[1] bits 27/26: clean shutdown and no hard error.
            # Check both mirrored copies, or the declared active copy.
            printf '%s\n' "$entry" | awk 'NF==4 && int($4/4)%4==3{ok=1}END{exit !ok}' || return 1
            i=$((i+1))
        done
    elif [ "$expected_fs" = exfat ]; then
        # Main boot sector VolumeFlags: dirty=bit1, media failure=bit2.
        printf '%s\n' "$bytes" | awk 'NF==512 && $4==69 && $5==88 && $6==70 && $7==65 &&
            $8==84 && $9==32 && $10==32 && $11==32 &&
            $511==85 && $512==170 && int($107/2)%4==0{ok=1}END{exit !ok}' || return 1
    else return 1
    fi
    return 0
}

preflight() {
    connection_gate
    line=$(mountline) || fail 'Unsupported SD mount or FUSE. Native FAT32/exFAT only; nested mounts refused.'
    mode_is "$line" rw || fail 'SD is not mounted read-write'
    src=${line%% *}
    fs=$(printf '%s\n' "$line" | awk '{print $2}')
    if [ -z "$root" ]; then
        awk -v fs="$fs" 'NF==1 && $1==fs{ok=1} END{exit !ok}' /proc/filesystems || fail 'Native filesystem driver not confirmed'
    fi
    unique_source "$src" || fail 'SD has another mount alias'
    awk '$2=="/tmp" && $3=="tmpfs"{yes=1} END{exit !yes}' "$root/proc/mounts" || fail 'RAM staging unavailable'
    spid=$(service_pid) || fail 'SFTPGo instance is not recognized; cannot safely stop or restore it'
    if [ -n "$spid" ]; then
        service_idle "$spid" || fail 'SFTPGo has an active or unverified connection. Close file transfers and retry.'
    fi
    writer=$(find_writer "$spid") && fail "SD writer: $writer. Close it and retry."
    if [ -z "$root" ]; then
        for c in sync mount sha256sum env setsid nice od; do command -v "$c" >/dev/null || fail "Missing $c"; done
        [ -x /sbin/poweroff ] || fail 'Stock poweroff unavailable'
    fi
    return 0
}
marker_write() {
    dest=$1; state=$2; dir=${dest%/*}
    [ ! -L "$dir" ] && [ ! -L "$dest" ] || return 1
    mkdir -p "$dir" || return 1
    tmp=$(mktemp "$dir/.shutdown.XXXXXX") || return 1
    if printf '%s\n%s\n%s\n' "$boot" "$state" "$(date '+%Y-%m-%d %H:%M:%S %z')" > "$tmp" &&
       mv -f "$tmp" "$dest"; then return 0; fi
    rm -f "$tmp"
    return 1
}
# Never continue a shutdown or rollback while a mount/sync child is still
# pending in kernel I/O. TERM once after the grace period; no SIGKILL.
io_pid=; io_stamp=
run_io() {
    "$@" &
    io_pid=$!
    io_stamp=$(proc_stamp "$io_pid")
    elapsed=0; expired=0; result=0
    while [ -n "$io_stamp" ] && [ "$(proc_stamp "$io_pid")" = "$io_stamp" ]; do
        if [ "$elapsed" -ge 20 ] && [ "$expired" = 0 ]; then
            expired=1
            kill -TERM "$io_pid" 2>/dev/null || :
            msg 'Safe Shutdown: I/O deadline exceeded; waiting for kernel operation to settle. No forced poweroff.'
        fi
        sleep 1
        elapsed=$((elapsed+1))
    done
    wait "$io_pid" || result=$?
    io_pid=; io_stamp=
    [ "$expired" = 0 ] && [ "$result" = 0 ]
}
settle_io() {
    if [ -n "$io_pid" ] && [ -n "$io_stamp" ]; then
        if [ "$(proc_stamp "$io_pid")" = "$io_stamp" ]; then
            kill -TERM "$io_pid" 2>/dev/null || :
            while [ "$(proc_stamp "$io_pid")" = "$io_stamp" ]; do sleep 1; done
        fi
        wait "$io_pid" 2>/dev/null || :
    fi
    io_pid=; io_stamp=
}
sync_data() {
    if [ -n "$root" ]; then
        [ ! -f "$root/fail-sync" ] || return 1
        if [ -f "$root/fail-final-sync" ] && [ -f "$root/remounted-ro" ]; then return 1; fi
    else run_io sync; fi
}
remount_as() {
    if [ -n "$root" ]; then
        [ ! -f "$root/fail-$1" ] || return 1
        awk -v m="$mp" -v mode="$1" '$2==m{sub(/^(rw|ro)(,|$)/,mode (index($4,",")?",":""),$4)} {print}' "$root/proc/mounts" > "$root/proc/mounts.new" &&
            mv "$root/proc/mounts.new" "$root/proc/mounts" || return 1
        if [ "$1" = ro ]; then
            : > "$root/remounted-ro"
            if [ -f "$root/connect-after-ro" ]; then
                printf 'CONFIGURED\n' > "$root/sys/class/android_usb/android0/state"
            fi
        fi
    else
        # No force/lazy unmount, no SIGKILL fallback. A D-state hang can
        # remain blocked; never race a pending remount with poweroff.
        run_io mount -o "remount,$1$mountflags" "$mp"
    fi
}
request_poweroff() {
    if [ -n "$root" ]; then
        [ ! -f "$root/fail-poweroff" ] || return 1
        : > "$root/poweroff-called"
    else
        /sbin/poweroff
    fi
}
capture_service() {
    [ -z "$root" ] || return 0
    exact_service "$spid" || return 1
    stamp=$(proc_stamp "$spid")
    [ -n "$stamp" ] || return 1
    service_nice=$(sed 's/^.*) //' "/proc/$spid/stat" | awk '{print $17}')
    current_nice=$(sed 's/^.*) //' "/proc/$$/stat" | awk '{print $17}')
    printf '%s\n%s\n' "$service_nice" "$current_nice" | awk '/^-?[0-9]+$/ && $1>=-20 && $1<=19{n++} END{exit(n!=2)}' || return 1
    nice_delta=$((service_nice-current_nice))
    cwd=$(readlink "/proc/$spid/cwd") || return 1
    [ -d "$cwd" ] || return 1
    mask=$(awk '$1=="Umask:"{print $2}' "/proc/$spid/status")
    case "$mask" in [0-7][0-7][0-7][0-7]) ;; *) return 1 ;; esac
    # Preserve the exact launch environment in private RAM only.
    head -c 131073 "/proc/$spid/environ" > "$ram/env.raw" || return 1
    [ "$(wc -c < "$ram/env.raw")" -le 131072 ] || return 1
    [ "$(tr -cd '\n' < "$ram/env.raw" | wc -c)" -eq 0 ] || return 1
    tr '\000' '\n' < "$ram/env.raw" > "$ram/env.lines"
    rm -f "$ram/env.raw"
    if grep -Eqv '^[A-Za-z_][A-Za-z0-9_]*=' "$ram/env.lines"; then return 1; fi
    cfgarg=$(tr '\000' '\n' < "/proc/$spid/cmdline" | sed -n '4p')
    case "$cfgarg" in "$svcdir"|"$svcdir/") ;; *) return 1 ;; esac
    [ "$(proc_stamp "$spid")" = "$stamp" ]
}
stop_service() {
    [ -n "$spid" ] || return 0
    if [ -n "$root" ]; then
        [ ! -f "$root/service-active" ] || return 1
        [ ! -f "$root/service-timeout" ] || return 1
        stopped=1
        rm -f "$root/service-idle"
        : > "$root/service-stopped"
        return 0
    fi
    capture_service || return 1
    service_idle "$spid" || return 1
    [ "$(proc_stamp "$spid")" = "$stamp" ] || return 1
    stopped=1
    kill -TERM "$spid" || return 1
    count=0
    while [ "$(proc_stamp "$spid")" = "$stamp" ]; do
        [ "$count" -lt 20 ] || return 1
        sleep 1; count=$((count+1))
    done
    current_service=$(service_pid) || return 1
    [ -z "$current_service" ]
}
restore_service() {
    [ "$stopped" = 1 ] || return 0
    if [ -n "$root" ]; then
        [ ! -f "$root/fail-restore" ] || return 1
        : > "$root/service-idle"; : > "$root/service-restored"
        return 0
    fi
    current_service=$(service_pid) || return 1
    # Do not create duplicate instances; a still-running original may be stopping.
    if [ -n "$current_service" ]; then
        [ "$current_service" != "$spid" ] || return 1
        return 0
    fi
    [ -f "$ram/env.lines" ] && [ -d "$cwd" ] || return 1
    set --
    while IFS= read -r entry; do set -- "$@" "$entry"; done < "$ram/env.lines"
    (
        cd "$cwd" || exit 1
        umask "$mask"
        exec setsid nice -n "$nice_delta" env -i "$@" "$svc" serve -c "$cfgarg"
    ) </dev/null >/dev/null 2>&1 &
    count=0
    while [ "$count" -lt 8 ]; do
        current_service=$(service_pid) || return 1
        [ -z "$current_service" ] || return 0
        sleep 1; count=$((count+1))
    done
    return 1
}
cleanup_ram() {
    if [ -z "$root" ]; then
        rm -f "$ram/env.raw" "$ram/env.lines" "$ram/run.sh" "$ram/guard-bytes"
        rmdir "$ram" || :
        if [ "$(cat "$lock/owner" 2>/dev/null || :)" = "$ram" ]; then
            rm -f "$lock/owner"; rmdir "$lock" || :
        fi
    fi
}
recover() {
    rc=$?
    trap - EXIT
    trap '' HUP INT TERM
    settle_io
    if [ "$accepted" = 1 ]; then cleanup_ram; exit "$rc"; fi
    current=$(mountline 2>/dev/null || :)
    if [ "$remount_started" = 1 ] && same_mount "$current" && unique_source "$expected" && mode_is "$current" ro; then
        # Do not remount RW while an external USB export is possible.
        if storage_export_clear && usb_clear; then remount_as rw || :; fi
        current=$(mountline 2>/dev/null || :)
    fi
    if ! same_mount "$current" || ! unique_source "$expected" || ! mode_is "$current" rw || ! super_mode_is rw; then
        cleanup_ram
        msg 'Safe Shutdown: SD state uncertain; keep card inserted. No successful poweroff request.'
        exit 6
    fi
    if [ "$remount_started" = 1 ] && [ "$(normalized_options "$current")" != "$original_options" ]; then
        cleanup_ram
        msg 'Safe Shutdown: original mount flags not restored; keep card inserted. No poweroff.'
        exit 6
    fi
    marker_write "$marker" failed || :
    if ! restore_service; then
        cleanup_ram
        msg 'Safe Shutdown: canceled; SFTPGo recovery not verified. SD is read-write.'
        exit 1
    fi
    sync_data || :
    cleanup_ram
    msg 'Safe Shutdown: canceled; SD is read-write. No successful poweroff request.'
    exit 1
}
perform() {
    marker=$1; expected=$2; expected_fs=$3
    stopped=0; accepted=0; remount_started=0
    trap recover EXIT
    trap 'exit 1' HUP INT TERM
    msg 'STEP 1 Checking SD and active connections'
    preflight
    [ "$src" = "$expected" ] && [ "$fs" = "$expected_fs" ] || fail 'SD source changed'
    super_mode_is rw || fail 'Underlying SD filesystem not confirmed read-write'
    original_options=$(normalized_options "$line")
    mountflags=$(generic_flags "$line")
    msg 'STEP 2 Stopping idle SFTPGo, if running'
    stop_service || fail 'SFTPGo stop not verified; no force used'
    current_service=$(service_pid) || fail 'SFTPGo identity changed'
    [ -z "$current_service" ] || fail 'SFTPGo still running'
    writer=$(find_writer '') && fail "SD writer: $writer"
    msg 'STEP 3 Recording intent and syncing writes'
    marker_write "$marker" prepared || fail 'Cannot record prepared intent'
    sync_data || fail 'Initial sync failed'
    connection_gate
    writer=$(find_writer '') && fail "SD writer: $writer"
    msg 'STEP 4 Remounting SD read-only' 
    remount_started=1
    remount_as ro || fail 'Could not remount SD read-only'
    current=$(mountline 2>/dev/null || :)
    same_mount "$current" && unique_source "$expected" && mode_is "$current" ro && super_mode_is ro || fail 'Read-only state could not be verified'
    msg 'STEP 5 Verifying and syncing protected SD'
    sync_data || fail 'Final sync failed'
    connection_gate
    current=$(mountline 2>/dev/null || :)
    same_mount "$current" && unique_source "$expected" && mode_is "$current" ro && super_mode_is ro || fail 'SD read-only verification lost'
    writer=$(find_writer '') && fail "SD writer: $writer"
    disk_flags_clear || fail 'SD clean flags not verified. Keep card inserted; check filesystem.'
    connection_gate
    current=$(mountline 2>/dev/null || :)
    same_mount "$current" && unique_source "$expected" && mode_is "$current" ro && super_mode_is ro || fail 'SD read-only verification lost'
    current_service=$(service_pid) || fail 'SFTPGo identity changed'
    [ -z "$current_service" ] || fail 'SFTPGo restarted during shutdown'
    writer=$(find_writer '') && fail "SD writer: $writer"
    msg 'STEP 6 Requesting normal system poweroff' 
    request_poweroff || fail 'Poweroff request rejected'
    accepted=1
    if [ -n "$root" ]; then return 0; fi
    # Never remount RW or restart service after init accepts poweroff.
    sleep 8
    msg 'Poweroff requested; actual power-off not confirmed. Keep SD inserted.'
    return 5
}
case "$action" in
    check)
        preflight
        if [ -n "$spid" ]; then
            if [ -z "$root" ]; then
                ram=$(mktemp -d /tmp/brickpro-irq-preflight.XXXXXX) || fail 'RAM preflight failed'
                trap 'rm -f "$ram/env.raw" "$ram/env.lines"; rmdir "$ram" || :' EXIT
                trap 'exit 1' HUP INT TERM
                capture_service || fail 'SFTPGo launch context cannot be preserved'
            fi
            msg "Ready ($fs): idle SFTPGo will be stopped after confirmation."
        else msg "Ready ($fs): no writable SD file detected."; fi ;;
    test)
        [ -n "$root" ] || exit 2
        preflight
        ram=$root
        marker=$root/shutdown-intent.txt
        marker_write "$marker" requested || fail 'Cannot record intent'
        perform "$marker" "$src" "$fs" ;;
    request)
        [ "$#" = 1 ] || exit 2
        preflight
        here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
        case "$here" in "$mp"/Apps/*) ;; *) fail 'App not on target SD';; esac
        marker=$here/reboot-logs/shutdown-intent.txt
        # Single transaction lock; never remove another helper's lock.
        mkdir "$lock" || fail 'A shutdown transaction is already active'
        ram=$(mktemp -d /tmp/brickpro-irq-shutdown.XXXXXX) || { rmdir "$lock"; fail 'RAM staging failed'; }
        if ! printf '%s\n' "$ram" > "$lock/owner"; then
            rmdir "$ram"; rm -f "$lock/owner"; rmdir "$lock"; fail 'Cannot acquire transaction lock'
        fi
        trap cleanup_ram EXIT
        trap 'exit 1' HUP INT TERM
        cp "$0" "$ram/run.sh" || fail 'RAM copy failed'
        a=$(sha256sum "$0"); b=$(sha256sum "$ram/run.sh")
        [ "${a%% *}" = "${b%% *}" ] || fail 'RAM checksum mismatch'
        marker_write "$marker" requested || fail 'Could not save shutdown intent'
        if ! sync_data; then marker_write "$marker" failed || :; fail 'Could not flush shutdown intent'; fi
        cd /
        exec /bin/sh "$ram/run.sh" commit "$boot" "$src" "$fs" "$marker" ;;
    commit)
        [ "$#" = 5 ] && [ "$2" = "$boot" ] || fail 'Invalid commit arguments'
        case "$0" in /tmp/brickpro-irq-shutdown.*/run.sh) ;; *) fail 'Must run from RAM';; esac
        case "$5" in "$mp"/Apps/*/reboot-logs/shutdown-intent.txt) ;; *) fail 'Invalid intent path';; esac
        ram=${0%/*}
        [ "$(cat "$lock/owner" 2>/dev/null || :)" = "$ram" ] || fail 'Shutdown transaction lock not owned'
        [ "$(sed -n '1p' "$5")" = "$boot" ] && [ "$(sed -n '2p' "$5")" = requested ] || fail 'Intent not valid'
        perform "$5" "$3" "$4" ;;
esac
