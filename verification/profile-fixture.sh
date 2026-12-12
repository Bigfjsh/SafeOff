#!/bin/sh
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
base=$(CDPATH= cd -- "$1" && pwd -P)
case "$base" in /tmp/brickpro-v07-fixture.*) ;; *) exit 2;; esac
app=$base/BrickPro-IRQ-Split
f=$base/profile-fixture
mkdir -p "$f/tmp" "$f/proc/sys/kernel/random"
printf '2a260000-cafe-4000-8000-000000000901\n' > "$f/proc/sys/kernel/random/boot_id"
p() { /bin/sh "$app/protection-policy.sh" --fixture "$f" "$@"; }
eq() { [ "$1" = "$2" ] || { printf 'expected <%s>, got <%s>\n' "$2" "$1"; exit 1; }; }
live() { printf '%s\n' "$1" > "$f/policy-irq.state";printf '%s\n' "$2" > "$f/policy-console.state"; }
printf 'irq=off\nconsole=on\n' > "$f/protection-settings.txt"
live off on
eq "$(p profile)" 'custom off on'
eq "$(p desired)" 'off on'
echo 'PASS Legacy profile read without rewriting custom settings'
p set-mode maximum
eq "$(p profile)" 'maximum off on'
eq "$(p desired)" 'on on'
eq "$(cat "$f/policy-irq.state")" on
eq "$(cat "$f/policy-console.state")" on
echo 'PASS Maximum selects both verified safeguards'
if p set irq off;then exit 1;fi
eq "$(p profile)" 'maximum off on'
echo 'PASS Individual mutation refused while Maximum selected'
p set-mode custom
eq "$(p profile)" 'custom off on'
eq "$(cat "$f/policy-irq.state")" off
eq "$(cat "$f/policy-console.state")" on
eq "$(wc -l < "$f/protection-settings.txt")" 2
echo 'PASS Custom restores saved choices and legacy file format'
p set-mode maximum
live off off
printf '2a260000-cafe-4000-8000-000000000902\n' > "$f/proc/sys/kernel/random/boot_id"
p boot
eq "$(cat "$f/policy-irq.state")" on
eq "$(cat "$f/policy-console.state")" on
eq "$(p profile)" 'maximum off on'
echo 'PASS Maximum persists and reapplies after simulated boot'
p set-mode custom
touch "$f/fail-policy-save"
if p set-mode maximum;then exit 1;fi
eq "$(p profile)" 'custom off on'
eq "$(cat "$f/policy-irq.state")" off
rm "$f/fail-policy-save"
echo 'PASS Failed mode save does not mutate runtime'
touch "$f/fail-policy-irq-enable"
if p set-mode maximum;then exit 1;fi
eq "$(p profile)" 'maximum off on'
eq "$(p desired)" 'on on'
eq "$(cat "$f/policy-irq.state")" off
rm "$f/fail-policy-irq-enable"
p set-mode maximum
eq "$(cat "$f/policy-irq.state")" on
echo 'PASS Partial activation preserves intent and explicit safe retry works'
live recovery on
touch "$f/fail-policy-irq-enable"
if p set-mode maximum;then exit 1;fi
eq "$(cat "$f/policy-irq.state")" recovery
eq "$(p desired)" 'on on'
rm "$f/fail-policy-irq-enable"
echo 'PASS Drift refusal does not discard saved ON'
live external on
if p set-mode maximum;then exit 1;fi
eq "$(cat "$f/policy-irq.state")" external
echo 'PASS External state never overwritten by profile action'
printf 'irq=off\nconsole=on\nmode=invalid\n' > "$f/protection-settings.txt"
if p profile;then exit 1;fi
if p set-mode custom;then exit 1;fi
eq "$(cat "$f/policy-irq.state")" external
echo 'PASS Malformed profile rejected'
printf 'irq=off\nconsole=on\n' > "$f/protection-settings.txt"
live off on
p set-mode off
eq "$(p profile)" 'off off on'
eq "$(p desired)" 'off off'
eq "$(cat "$f/policy-irq.state")" off
eq "$(cat "$f/policy-console.state")" off
echo 'PASS Master OFF disables both effective requests and preserves Custom preset'
p set-preset irq on
eq "$(p profile)" 'off on on'
eq "$(p desired)" 'off off'
eq "$(cat "$f/policy-irq.state")" off
echo 'PASS Inactive Custom preset edit leaves both runtime states OFF'
printf '2a260000-cafe-4000-8000-000000000903\n' > "$f/proc/sys/kernel/random/boot_id"
p boot
eq "$(cat "$f/policy-irq.state")" off
eq "$(cat "$f/policy-console.state")" off
eq "$(p profile)" 'off on on'
echo 'PASS Master OFF persists through simulated boot'
p set-mode maximum
p set-preset irq off
eq "$(p profile)" 'maximum off on'
eq "$(p desired)" 'on on'
eq "$(cat "$f/policy-irq.state")" on
eq "$(cat "$f/policy-console.state")" on
echo 'PASS Editing inactive Custom while Maximum is ON does not change active protection'
p set-mode custom
eq "$(p profile)" 'custom off on'
eq "$(p desired)" 'off on'
eq "$(cat "$f/policy-irq.state")" off
eq "$(cat "$f/policy-console.state")" on
if p set-preset irq on; then exit 1; fi
echo 'PASS Explicit Custom master activates presets and replaces Maximum'
live recovery on
touch "$f/fail-policy-irq-restore"
if p set-mode off;then exit 1;fi
eq "$(p desired)" 'off off'
eq "$(p profile)" 'off off on'
eq "$(cat "$f/policy-irq.state")" recovery
eq "$(cat "$f/policy-console.state")" off
rm "$f/fail-policy-irq-restore"
echo 'PASS Master OFF saved despite refused unowned IRQ restoration'
printf 'irq=off\nconsole=on\n' > "$f/protection-settings.txt"
live recovery on
cp "$f/protection-settings.txt" "$f/before-wake-conf"
p reconcile
eq "$(cat "$f/policy-irq.state")" recovery
touch "$f/confirmed-irq-wake"
p reconcile
eq "$(cat "$f/policy-irq.state")" off
cmp "$f/protection-settings.txt" "$f/before-wake-conf"
echo 'PASS Reconcile restores saved OFF only for proven wake drift'
printf 'irq=on\nconsole=on\n' > "$f/protection-settings.txt"
live recovery on
cp "$f/protection-settings.txt" "$f/before-wake-conf"
p reconcile
eq "$(cat "$f/policy-irq.state")" on
cmp "$f/protection-settings.txt" "$f/before-wake-conf"
echo 'PASS Reconcile restores saved ON without rewriting user choices'
printf 'irq=on\nconsole=on\nmode=off\n' > "$f/protection-settings.txt"
live recovery off
p reconcile
eq "$(cat "$f/policy-irq.state")" off
eq "$(p profile)" 'off on on'
echo 'PASS Master OFF respected despite remembered ON presets'
rm "$f/confirmed-irq-wake"
for ci in off on; do
    for cc in off on; do
        p set-mode off
        p set-preset irq "$ci"
        p set-preset console "$cc"
        p set-mode maximum
        eq "$(p desired)" 'on on'
        eq "$(cat "$f/policy-irq.state") $(cat "$f/policy-console.state")" 'on on'
        p set-mode custom
        eq "$(cat "$f/policy-irq.state") $(cat "$f/policy-console.state")" "$ci $cc"
    done
done
echo 'PASS Maximum and Custom verified for all four saved combinations'
printf '2a260000-cafe-4000-8000-000000000944\n' > "$f/proc/sys/kernel/random/boot_id"
live off off
touch "$f/fail-policy-irq-enable"
for n in 1 2 3; do
    if p boot; then exit 1; fi
    eq "$(cat "$f/tmp/brickpro-policy-$(cat "$f/proc/sys/kernel/random/boot_id").done")" "attempt $n"
done
rm "$f/fail-policy-irq-enable"
if p boot; then exit 1; fi
eq "$(cat "$f/policy-irq.state")" off
echo 'PASS Boot recovery stops after three event-driven attempts'
echo V08_PROFILE_SUITE_PASS
