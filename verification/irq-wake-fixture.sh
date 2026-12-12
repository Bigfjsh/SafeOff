#!/bin/sh
set -eu
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
base=$(CDPATH= cd -- "$1" && pwd -P)
case "$base" in /tmp/brickpro-v07-fixture.*) ;; *) exit 2;; esac
app=$base/BrickPro-IRQ-Split
f=$base/irq-fixture
mkdir -p "$f/etc" "$f/proc/irq/353" "$f/proc/irq/365" "$f/proc/irq/360" "$f/proc/sys/kernel/random" "$f/sys/devices/system/cpu" "$f/sys/kernel/debug" "$f/tmp"
printf 'TG4040\n' > "$f/etc/model"
printf '1.1.1\n' > "$f/etc/version"
boot=2a260000-cafe-4000-8000-000000000951
printf '%s\n' "$boot" > "$f/proc/sys/kernel/random/boot_id"
printf '0-3\n' > "$f/sys/devices/system/cpu/online"
printf 'f\n' > "$f/proc/irq/default_smp_affinity"
cat > "$f/proc/interrupts" <<'EOF'
353: 1 2 3 4 wakeupgen 10 Level twi3
365: 1 2 3 4 wakeupgen 40 Level sunxi-mmc1
360: 1 2 3 4 wakeupgen 35 Level ledcirq
EOF
b=$f/tmp/portgame-brickpro-irq-$boot
i() { /bin/sh "$app/irq-split.sh" --fixture "$f" "$@"; }
eq() { [ "$1" = "$2" ] || { printf 'expected <%s>, got <%s>\n' "$2" "$1";exit 1;}; }
masks() {
    printf '%s\n' "$1" > "$f/proc/irq/353/smp_affinity"
    printf '%s\n' "$2" > "$f/proc/irq/365/smp_affinity"
    printf '%s\n' "$3" > "$f/proc/irq/360/smp_affinity"
}
snapshot(){ printf '%s %s %s\n' "$(cat "$f/proc/irq/353/smp_affinity")" "$(cat "$f/proc/irq/365/smp_affinity")" "$(cat "$f/proc/irq/360/smp_affinity")"; }
count(){ printf 'success: %s\nfail: 0\n' "$1" > "$f/sys/kernel/debug/suspend_stats"; }
cycle(){
    cat > "$f/dmesg" <<'EOF'
[  100.000000] PM: suspend entry 2026-12-09 07:26:40.513245828 UTC
[  101.000000] Disabling non-boot CPUs ...
[  102.000000] IRQ365 no longer affine to CPU1
[  103.000000] CPU1: shutdown
[  104.000000] IRQ360 no longer affine to CPU2
[  105.000000] CPU2: shutdown
[  106.000000] IRQ353 no longer affine to CPU3
[  107.000000] CPU3: shutdown
[  108.000000] Enabling non-boot CPUs ...
[  109.000000] CPU1: Booted secondary processor [410fd034]
[  110.000000] CPU2: Booted secondary processor [410fd034]
[  111.000000] CPU3: Booted secondary processor [410fd034]
[  112.000000] PM: suspend exit 2026-12-09 15:02:06.927138251 UTC
EOF
    count 1
}
new_owned(){
    rm -rf "$b"
    : > "$f/dmesg"
    count 0
    masks f f f
    i enable
    eq "$(snapshot)" '8 2 4'
    eq "$(cat "$b/resume-baseline")" '0 0'
}
masks f 3 f
eq "$(i state)" external
if i enable; then exit 1; fi
eq "$(snapshot)" 'f 3 f'
test ! -e "$b/original"
echo 'PASS Partial unowned non-stock affinity refused before backup or write'
new_owned
eq "$(i state)" on
i restore
eq "$(snapshot)" 'f f f'
eq "$(i state)" off
test ! -e "$b/original"
echo 'PASS Ordinary IRQ enable and restore still verify exact masks'
new_owned
cycle
masks 1 d 9
eq "$(i state)" recovery
eq "$(i wake-state)" confirmed
i enable
eq "$(snapshot)" '8 2 4'
eq "$(i state)" on
eq "$(cat "$b/resume-baseline")" '1 112.000000'
echo 'PASS Proven CPU hotplug migration can restore requested ON'
masks 1 d 9
eq "$(i wake-state)" unverified
if i enable;then exit 1;fi
eq "$(snapshot)" '1 d 9'
echo 'PASS Already consumed suspend evidence cannot authorize another mutation'
new_owned
cycle
masks 1 d 9
eq "$(i wake-state)" confirmed
i restore
eq "$(snapshot)" 'f f f'
eq "$(i state)" off
test ! -e "$b/original"
echo 'PASS Proven migration restores original masks when requested OFF'
new_owned
cycle
masks 1 d b
eq "$(i wake-state)" unverified
if i restore;then exit 1;fi
eq "$(snapshot)" '1 d b'
echo 'PASS Arbitrary external mask drift refused'
new_owned
cycle
masks 1 d 9
sed -i '/IRQ360 no longer affine/d' "$f/dmesg"
eq "$(i wake-state)" unverified
if i enable;then exit 1;fi
eq "$(snapshot)" '1 d 9'
echo 'PASS Matching masks alone are insufficient without complete kernel evidence'
new_owned
cycle
masks 1 d 9
printf '[  113.000000] PM: suspend entry 2026-12-09 16:00:00.000000000 UTC\n' >> "$f/dmesg"
eq "$(i wake-state)" unverified
if i restore;then exit 1;fi
echo 'PASS In-progress or newer suspend invalidates older proof'
new_owned
cycle
masks 1 d 9
printf '0-2\n' > "$f/sys/devices/system/cpu/online"
if i restore;then exit 1;fi
eq "$(snapshot)" '1 d 9'
printf '0-3\n' > "$f/sys/devices/system/cpu/online"
echo 'PASS Offline CPU gate prevents writes'
new_owned
cycle
masks 1 d 9
touch "$f/fail-write-sunxi-mmc1"
if i restore;then exit 1;fi
eq "$(snapshot)" '1 d 9'
test -f "$b/original"
eq "$(i wake-state)" unverified
rm "$f/fail-write-sunxi-mmc1"
echo 'PASS Mid-transaction failure rolls back owned write and consumes proof'
new_owned
cycle
masks 1 d 9
rm "$b/resume-baseline"
touch -t 202612080000 "$b/original"
eq "$(i wake-state)" confirmed
i restore
eq "$(snapshot)" 'f f f'
echo 'PASS Legacy same-boot original predating suspend can be recovered'
new_owned
cycle
masks 1 d 9
rm "$b/resume-baseline"
touch -t 202612100000 "$b/original"
eq "$(i wake-state)" unverified
if i restore;then exit 1;fi
eq "$(snapshot)" '1 d 9'
echo 'PASS Legacy original newer than wake evidence rejected'
new_owned
cycle
masks 1 d 9
printf 'f\n' > "$f/proc/irq/365/smp_affinity"
eq "$(i wake-state)" unverified
if i restore;then exit 1;fi
echo 'PASS Partial signature not treated as proven migration'
echo V08_IRQ_WAKE_FIXTURE_PASS
