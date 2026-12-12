#!/bin/sh
set -eu
umask 077
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
PROC=/proc
SYS=/sys
ETC=/etc
STATE_ROOT=/tmp
DEBUG=/sys/kernel/debug
fixture=
if [ "${1:-}" = --fixture ]; then
    [ "$#" -eq 3 ] || exit 2
    fixture=$(CDPATH= cd -- "$2" && pwd -P) || exit 2
    case "$fixture" in /tmp/brickpro-v07-fixture.*/irq-fixture) ;; *) exit 2;; esac
    PROC=$fixture/proc
    SYS=$fixture/sys
    ETC=$fixture/etc
    STATE_ROOT=$fixture/tmp
    DEBUG=$fixture/sys/kernel/debug
    shift 2
fi

fail() { echo "IRQ Split: $*" >&2; exit 1; }
action=${1:-status}
case "$action" in status|state|wake-state|enable|restore|toggle) ;; *) fail 'unsupported operation';; esac
[ "$(id -u)" = 0 ] || fail 'root required'
[ "$(cat "$ETC/model")" = TG4040 ] && [ "$(cat "$ETC/version")" = 1.1.1 ] || fail 'requires Brick Pro StockOS 1.1.1'
[ "$(cat "$SYS/devices/system/cpu/online")" = 0-3 ] || fail 'expected CPUs 0–3 online'
boot=$(cat "$PROC/sys/kernel/random/boot_id")
case "$boot" in ''|*[!a-f0-9-]*) fail 'invalid boot identity';; esac
[ "${#boot}" -eq 36 ] || fail 'invalid boot identity length'
state=$STATE_ROOT/portgame-brickpro-irq-$boot
backup=$state/original
anchor=$state/resume-baseline

irq_number() {
    awk -v name="$1" '$NF==name && $1~/^[0-9]+:$/ {sub(/:$/, "", $1); print $1; n++} END {if (n!=1) exit 1}' "$PROC/interrupts"
}
valid_mask() { case "$1" in ''|*[!0-9a-f]*) return 1;; *) [ "${#1}" -le 8 ];; esac; }
snapshot() {
    awk -v proc="$PROC" '
        BEGIN {names[1]="twi3"; names[2]="sunxi-mmc1"; names[3]="ledcirq";
               target["twi3"]=8; target["sunxi-mmc1"]=2; target["ledcirq"]=4}
        $NF in target && $1 ~ /^[0-9]+:$/ {
            name=$NF; irq=$1; sub(/:$/,"",irq); number[name]=irq; hits[name]++
        }
        END {
            for(i=1;i<=3;i++){
                name=names[i]; if(hits[name]!=1)exit 1
                file=proc "/irq/" number[name] "/smp_affinity"
                if((getline mask < file)!=1 || mask !~ /^[0-9a-f]+$/ || length(mask)>8)exit 1
                close(file)
                print name,number[name],mask,target[name]
            }
        }' "$PROC/interrupts"
}

# Require all three exact migration masks AND a matching completed kernel
# suspend cycle. Never treat arbitrary drift as an owned setting.
kernel_log() {
    if [ -n "$fixture" ]; then cat "$fixture/dmesg"; else dmesg; fi
}
success_count() {
    awk '$1=="success:" && $2~/^[0-9]+$/ {print $2; n++}
         END{if(n!=1)exit 1}' "$DEBUG/suspend_stats"
}
# The final completed cycle must contain the exact target IRQ migration
# messages, ordered CPU shutdown, and CPU resume. No later partial cycle
# or target IRQ migration is accepted. Returns entry UTC time and exit tick.
wake_cycle() {
    kernel_log | awk -v twi="$1" -v mmc="$2" -v led="$3" '
    /^\[[[:space:]]*[0-9]+\.[0-9]+\]/ {
        line=$0
        tick=line; sub(/^\[[[:space:]]*/,"",tick); sub(/\].*$/,"",tick)
        sub(/^\[[^]]+\][[:space:]]*/,"",line)
        if(line ~ /^PM: suspend entry /){
            phase=1; step=0; good=0
            n=split(line,a," ")
            day=a[4]; tm=a[5]; sub(/\..*/,"",tm)
            if(n!=6 || a[6]!="UTC")phase=0
            next
        }
        if(line=="Disabling non-boot CPUs ..." && phase==1 && step==0){step=1;next}
        if(line=="IRQ" mmc " no longer affine to CPU1" && phase==1 && step==1){step=2;next}
        if(line=="CPU1: shutdown" && phase==1 && step==2){step=3;next}
        if(line=="IRQ" led " no longer affine to CPU2" && phase==1 && step==3){step=4;next}
        if(line=="CPU2: shutdown" && phase==1 && step==4){step=5;next}
        if(line=="IRQ" twi " no longer affine to CPU3" && phase==1 && step==5){step=6;next}
        if(line=="CPU3: shutdown" && phase==1 && step==6){step=7;next}
        if(line=="Enabling non-boot CPUs ..." && phase==1 && step==7){step=8;next}
        if(line ~ /^CPU1: Booted secondary processor / && phase==1 && step==8){step=9;next}
        if(line ~ /^CPU2: Booted secondary processor / && phase==1 && step==9){step=10;next}
        if(line ~ /^CPU3: Booted secondary processor / && phase==1 && step==10){step=11;next}
        if(line ~ /^PM: suspend exit /){
            good=(phase==1 && step==11); phase=0; exit_tick=tick; next
        }
        # Out-of-order or later relevant migration/CPU events invalidate proof.
        if(line ~ /^CPU[123]: shutdown$/ || line ~ /^CPU[123]: Booted secondary processor / ||
           line ~ /^IRQ[0-9]+ no longer affine to CPU[0-3]$/ &&
           (line ~ ("^IRQ" twi " ") || line ~ ("^IRQ" mmc " ") || line ~ ("^IRQ" led " "))){
            phase=0;good=0
        }
    }
    END{if(good && !phase && day~/^[0-9-]+$/ && tm~/^[0-9:]+$/)print day,tm,exit_tick;else exit 1}'
}
latest_exit() {
    kernel_log | awk '/\] PM: suspend exit / {
        t=$0; sub(/^\[[[:space:]]*/,"",t); sub(/\].*$/,"",t)
        if(t~/^[0-9]+\.[0-9]+$/)last=t
    } END{if(last!="")print last;else exit 1}'
}
baseline_now() {
    count=$(success_count 2>/dev/null) || { echo unavailable; return; }
    case "$count" in 0) echo '0 0';; *)
        tick=$(latest_exit) || { echo unavailable; return; }
        printf '%s %s\n' "$count" "$tick";;
    esac
}
wake_proof() {
    # current/stored are validated under the same transaction lock for writes.
    [ -d "$state" ] && [ ! -L "$state" ] && [ -f "$backup" ] && [ ! -L "$backup" ] || return 1
    [ "$(cat "$SYS/devices/system/cpu/online")" = 0-3 ] || return 1
    [ "$(cat "$PROC/irq/default_smp_affinity")" = f ] || return 1
    [ "$(printf '%s\n' "$current" | awk '{print $1,$3,$4}')" = "$(printf 'twi3 1 8\nsunxi-mmc1 d 2\nledcirq 9 4')" ] || return 1
    [ "$(printf '%s\n' "$stored" | awk '{print $1,$3,$4}')" = "$(printf 'twi3 f 8\nsunxi-mmc1 f 2\nledcirq f 4')" ] || return 1
    [ "$(printf '%s\n' "$stored" | awk 'NF==4{print $1,$2,$4}')" = "$(printf '%s\n' "$current" | awk '{print $1,$2,$4}')" ] || return 1
    twi=$(irq_number twi3) && mmc=$(irq_number sunxi-mmc1) && led=$(irq_number ledcirq) || return 1
    proof=$(wake_cycle "$twi" "$mmc" "$led") || return 1
    [ -n "$proof" ] || return 1
    count=$(success_count) || return 1
    [ "$count" -gt 0 ] || return 1
    tick=${proof##* }
    [ "$(latest_exit)" = "$tick" ] || return 1
    [ ! -L "$anchor" ] || return 1
    if [ -e "$anchor" ]; then
        [ -f "$anchor" ] || return 1
        awk -v n="$count" -v t="$tick" 'NR==1 && NF==2 &&
            $1~/^[0-9]+$/ && $2~/^[0-9]+(\.[0-9]+)?$/ &&
            n+0>$1+0 && t+0>$2+0 {ok=1} END{exit !(NR==1 && ok)}' "$anchor" || return 1
    else
        # Upgrade of an existing owned v0.7/v0.8 state: require that the
        # original record was created before the UTC suspend entry.
        # Wall-clock evidence is only accepted for this legacy case.
        stamp=${proof% *}
        before=$(TZ=UTC0 date -d "$stamp" +%s 2>/dev/null) || return 1
        saved=$(stat -c %Y "$backup") || return 1
        [ "$saved" -lt "$before" ] || return 1
    fi
    printf '%s %s\n' "$count" "$tick"
}
if [ "$action" = wake-state ]; then
    current=$(snapshot) || fail 'IRQ layout unsupported'
    stored=$(cat "$backup" 2>/dev/null) || { echo unverified; exit 0; }
    if wake_proof >/dev/null 2>&1; then echo confirmed; else echo unverified; fi
    exit 0
fi

if [ "$action" = status ]; then
    snapshot || fail 'IRQ layout unsupported'
    [ ! -f "$backup" ] || echo "Original masks: $backup"
    exit 0
fi

stock_masks() {
    [ "$(cat "$PROC/irq/default_smp_affinity" 2>/dev/null)" = f ] &&
        printf '%s\n' "$current" | awk 'NF!=4 || $3!="f"{bad=1} END{exit (bad || NR!=3)}'
}
owned_layout() {
    [ -d "$state" ] && [ ! -L "$state" ] && [ -f "$backup" ] && [ ! -L "$backup" ] &&
        awk -v live="$current" 'BEGIN {split(live,rows,"\n")}
            {split(rows[NR],r," "); if(NF!=4 || $1!=r[1] || $2!=r[2] || $3!="f" || $4!=r[4])bad=1}
            END {exit (NR!=3 || bad)}' "$backup"
}
if [ "$action" = state ]; then
    current=$(snapshot) || fail 'IRQ layout unsupported'
    if printf '%s\n' "$current" | awk '$3!=$4 {n++} END{exit (n!=0)}'; then
        if owned_layout; then echo on; else echo external; fi
    elif owned_layout; then
        echo recovery
    elif [ ! -L "$state" ] && [ ! -e "$backup" ] && [ ! -L "$backup" ] && stock_masks; then
        echo off
    else
        echo external
    fi
    exit 0
fi

[ ! -L "$state" ] || fail 'unsafe state directory'
if [ ! -d "$state" ]; then mkdir "$state" || fail 'could not create private state'; fi
mkdir "$state/lock" || fail 'another operation holds the state lock'
changed=
cleanup() {
    for pair in $changed; do
        name=${pair%%:*}; entry=${pair#*:}; irq=${entry%%:*}; rest=${entry#*:}; mask=${rest%%:*}; wrote=${rest#*:}
        if [ "$(irq_number "$name")" != "$irq" ]; then
            echo "IRQ Split: rollback skipped for changed topology at $name. Original masks: $backup" >&2
            continue
        fi
        now=$(cat "$PROC/irq/$irq/smp_affinity" 2>/dev/null) || continue
        [ "$now" != "$mask" ] || continue
        if [ "$now" != "$wrote" ] || [ "$(cat "$SYS/devices/system/cpu/online")" != 0-3 ]; then
            echo "IRQ Split: rollback refused for changed live mask at $name" >&2
            continue
        fi
        if ! printf '%s\n' "$mask" > "$PROC/irq/$irq/smp_affinity" ||
           [ "$(cat "$PROC/irq/$irq/smp_affinity")" != "$mask" ]; then
            echo "IRQ Split: rollback incomplete for IRQ $irq. Original masks: $backup" >&2
        fi
    done
    rm -f "$state/lock/original" "$state/lock/resume-baseline"
    rmdir "$state/lock"
}
trap cleanup EXIT
trap 'exit 2' HUP INT TERM

current=$(snapshot) || fail 'IRQ layout unsupported'
if printf '%s\n' "$current" | awk '$3!=$4 {n++} END{exit (n!=0)}'; then active=1; else active=0; fi
if [ "$action" = toggle ]; then
    if [ "$active" = 1 ] || [ -f "$backup" ]; then action=restore; else action=enable; fi
fi
[ ! -L "$backup" ] || fail 'unsafe backup file'
if [ ! -f "$backup" ]; then
    [ "$action" = enable ] || fail 'no original masks saved for this boot'
    [ "$active" = 0 ] || fail 'already split outside this tool. Restore with the original record or reboot'
    [ ! -L "$anchor" ] || fail 'unsafe resume baseline'
    stock_masks || fail 'unowned non-stock affinity; refusing adoption'
    baseline_now > "$state/lock/resume-baseline"
    mv "$state/lock/resume-baseline" "$anchor"
    printf '%s\n' "$current" > "$state/lock/original"
    mv "$state/lock/original" "$backup"
fi

# Only the stored mask may differ from the live topology and the fixed target.
owned_layout || fail 'invalid ownership or changed topology'
stored=$(cat "$backup")
expected=$(printf '%s\n' "$current" | awk '{print $1,$2,$4}')
actual=$(printf '%s\n' "$stored" | awk 'NF==4{print $1,$2,$4} NF!=4{exit 1}') || fail 'invalid backup format'
[ "$actual" = "$expected" ] || fail 'IRQ names or numbers changed since backup'
drift=0
if proof=$(wake_proof); then drift=1; fi
while read -r name irq old target; do
    valid_mask "$old" || fail "invalid original mask for $name"
    mask=$(cat "$PROC/irq/$irq/smp_affinity")
    [ "$mask" = "$old" ] || [ "$mask" = "$target" ] || [ "$drift" = 1 ] || fail "$name changed outside this tool"
done <<EOF
$stored
EOF

# Recheck the complete snapshot and consume a confirmed wake event once.
[ "$(snapshot)" = "$current" ] || fail 'IRQ masks changed during preflight'
[ "$(cat "$SYS/devices/system/cpu/online")" = 0-3 ] || fail 'CPUs not ready'
if [ "$drift" = 1 ]; then
    [ "$(wake_proof)" = "$proof" ] || fail 'wake evidence changed'
    printf '%s\n' "$proof" > "$state/lock/resume-baseline"
    mv "$state/lock/resume-baseline" "$anchor"
    echo 'IRQ Split: verified kernel suspend migration; reconciling owned masks'
elif [ "$action" = enable ]; then
    [ ! -L "$anchor" ] || fail 'unsafe resume baseline'
    stock_masks || fail 'unowned non-stock affinity; refusing adoption'
    baseline_now > "$state/lock/resume-baseline"
    mv "$state/lock/resume-baseline" "$anchor"
fi

while read -r name irq old target; do
    [ "$action" = enable ] || target=$old
    [ "$(irq_number "$name")" = "$irq" ] || fail "$name changed during operation"
    [ "$(cat "$SYS/devices/system/cpu/online")" = 0-3 ] || fail 'CPUs changed during operation'
    mask=$(cat "$PROC/irq/$irq/smp_affinity")
    prior=$(printf '%s\n' "$current" | awk -v n="$name" '$1==n{print $3}')
    [ "$mask" = "$prior" ] || fail "$name changed during operation"
    [ "$mask" != "$target" ] || continue
    if [ -n "$fixture" ] && [ -f "$fixture/fail-write-$name" ]; then fail "fixture write refused for $name"; fi
    changed="$name:$irq:$mask:$target $changed"
    printf '%s\n' "$target" > "$PROC/irq/$irq/smp_affinity" || fail "could not set $name"
    [ "$(cat "$PROC/irq/$irq/smp_affinity")" = "$target" ] || fail "could not verify $name"
done <<EOF
$stored
EOF
[ "$(cat "$SYS/devices/system/cpu/online")" = 0-3 ] || fail 'CPUs changed before final verification'
final=$(snapshot) || fail 'final topology unsupported'
if [ "$action" = restore ]; then
    [ "$final" = "$stored" ] || fail 'restore not fully verified'
else
    [ "$final" = "$(printf '%s\n' "$stored" | awk '{print $1,$2,$4,$4}')" ] || fail 'enable not fully verified'
fi
changed=
if [ "$action" = restore ]; then rm "$backup"; rm -f "$anchor"; fi
printf 'IRQ Split: %s complete\n' "$action"
