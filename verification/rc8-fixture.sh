#!/bin/sh
set -eu
base=$1
case "$base" in /tmp/brickpro-v07-fixture.*) ;; *) exit 2;; esac
app=$base/BrickPro-IRQ-Split
f=$base/guard
mkdir -p "$f/proc/sys/kernel/random" "$f/tmp" "$f/sys/kernel/debug" \
    "$f/sys/module/printk/parameters" "$f/sys/fs/pstore" "$f/fixtures"
boot=2a260000-cafe-4000-8000-000000000888
echo "$boot" > "$f/proc/sys/kernel/random/boot_id"
marker=$f/tmp/brickpro-policy-$boot.done
knob=$f/proc/sys/kernel/printk
stats=$f/sys/kernel/debug/suspend_stats
override=$f/sys/module/printk/parameters/ignore_loglevel
count=$f/tmp/brickpro-console-guard-$boot/suspend-count
p(){ sh "$app/protection-policy.sh" --fixture "$f" "$@"; }
c(){ sh "$app/console-guard.sh" --fixture "$f" "$@"; }
eq(){ [ "$1" = "$2" ] || { echo "Expected $2, got $1"; exit 1; }; }
refuse(){ if "$@"; then echo "Unexpected success $*"; exit 1; fi; }
echo off > "$f/policy-irq.state"
echo recovery > "$f/policy-console.state"
printf 'irq=off\nconsole=on\n' > "$f/protection-settings.txt"
touch "$f/fail-policy-console-enable"
refuse p boot
eq "$(cat "$marker")" 'attempt 1'
eq "$(cat "$f/policy-irq.state")" off
echo 'PASS Failed Console recovery leaves IRQ OFF and marker unverified'
rm "$f/fail-policy-console-enable"
p boot
eq "$(cat "$marker")" "verified $boot"
eq "$(cat "$f/policy-irq.state")" off
eq "$(cat "$f/policy-console.state")" on
echo 'PASS Boot retries only requested Guard for Custom IRQ OFF'
echo recovery > "$f/policy-console.state"
refuse p boot
eq "$(cat "$f/policy-console.state")" recovery
p set console on
eq "$(cat "$f/policy-irq.state")" off
eq "$(cat "$f/policy-console.state")" on
echo 'PASS Prior verification cannot mask drift and manual Console ON stays independent'
echo recovery > "$f/policy-console.state"
p set-mode maximum
eq "$(cat "$f/policy-irq.state")" on
eq "$(cat "$f/policy-console.state")" on
echo 'PASS Maximum verifies both modules after console recovery'
touch "$f/real-console-fixture"
echo 'success: 3' > "$stats"
echo N > "$override"
echo '8 7 1 7' > "$knob"
p set-mode custom
eq "$(cat "$knob")" '3 7 1 7'
eq "$(cat "$count")" 3
eq "$(cat "$f/policy-irq.state")" off
echo 'PASS Real guard records same-boot suspend baseline and preserves severity'
rm "$count"
p reconcile
eq "$(cat "$count")" 3
echo 'PASS Upgrade from RC7 learns a baseline only from a verified target'
echo '8 7 1 7' > "$knob"
refuse p reconcile
eq "$(c state)" recovery
echo 'success: 4' > "$stats"
p reconcile
eq "$(c state)" on
eq "$(cat "$count")" 4
eq "$(cat "$f/policy-irq.state")" off
echo '8 7 1 7' > "$knob"
refuse p reconcile
eq "$(c state)" recovery
echo 'PASS One verified wake restores Console exactly once without enabling IRQ'
echo 'success: 5' > "$stats"
echo '4 7 1 7' > "$knob"
p reconcile
eq "$(c state)" external
eq "$(cat "$knob")" '4 7 1 7'
echo '8 7 1 7' > "$knob"
echo 'success: unknown' > "$stats"
refuse p reconcile
eq "$(cat "$knob")" '8 7 1 7'
rm "$count"
echo 'success: 6' > "$stats"
refuse p reconcile
eq "$(c state)" recovery
echo 'PASS External changes and missing wake evidence prevent writes'
p set console on
echo Y > "$override"
eq "$(c state)" external
refuse p boot
eq "$(cat "$override")" Y
echo N > "$override"
echo 'PASS Kernel override suppresses green status without changing the override'
p set-mode off
eq "$(cat "$knob")" '8 7 1 7'
[ ! -e "$count" ]
echo 'PASS Master OFF releases console ownership and wake baseline'
echo 'ttyS0 -W- (EC ) 247:0' > "$f/proc/consoles"
echo 'btime 1796945340' > "$f/proc/stat"
echo 'bootreason=kernel_panic' > "$f/proc/cmdline"
echo '/dev/mmcblk1p1 /mnt/SDCARD vfat rw 0 0' > "$f/proc/mounts"
awk 'BEGIN{for(i=0;i<105;i++)print "[   20.0123] test"}' > "$f/fixtures/dmesg"
echo '<3>[   12.300] Kernel panic - not syncing: test' > "$f/sys/fs/pstore/dmesg-ramoops-0"
cd "$app"
sh reboot-report.sh --fixture "$f"
report=$(find reboot-logs/incidents -name report.txt)
grep -F 'Current boot peak: 105 line(s) in second 20 (burst)' "$report"
grep -F 'Retained dmesg-ramoops-0 peak: 1 line(s) in second 12' "$report"
grep -F 'printk (live): 8 7 1 7' "$report"
grep -F 'Active consoles: ttyS0' "$report"
grep -F 'Classification: Confirmed Crash' "$report"
echo 'PASS Separate current and retained kernel peaks with console context'
