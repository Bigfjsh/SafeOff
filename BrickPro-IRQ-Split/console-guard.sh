#!/bin/sh
# Runtime-only console threshold, no boot policy or resident process.
set -eu
umask 077
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
root=
if [ "$#" = 3 ] && [ "$1" = --fixture ]; then
    root=$(CDPATH= cd -- "$2" && pwd -P)
    shift 2
fi
[ "$#" = 1 ] || exit 2
action=$1
case "$action" in state|status|enable|restore|observe|resume) ;; *) exit 2 ;; esac
if [ -z "$root" ]; then
    [ "$(id -u)" = 0 ] && [ "$(cat /etc/model)" = TG4040 ] &&
        [ "$(cat /etc/version)" = 1.1.1 ] || exit 4
fi
boot=$(cat "$root/proc/sys/kernel/random/boot_id")
printf '%s\n' "$boot" | grep -Eq '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' || exit 4
knob=$root/proc/sys/kernel/printk
dir=$root/tmp/brickpro-console-guard-$boot
backup=$dir/original
fail() { printf 'Console Guard: %s\n' "$*" >&2; exit 1; }
values() {
    awk 'NF==4 && $1~/^[0-9]+$/ && $2~/^[0-9]+$/ && $3~/^[0-9]+$/ && $4~/^[0-9]+$/ && $1>=1 && $1<=8 && $2<=7 && $3>=1 && $3<=8 && $4<=8 {print $1,$2,$3,$4; n++} END{exit(n!=1)}' "$1"
}
target_for() {
    # Change only console_loglevel; preserve message severity and other fields.
    printf '%s\n' "$1" | awk '$1>3 && $3<=3 {print 3,$2,$3,$4; n++} END{exit(n!=1)}'
}
wake_file=$dir/suspend-count
suspend_count() {
    awk '$1=="success:" && NF==2 && $2~/^[0-9]+$/ {print $2; n++}
         END{if(n!=1)exit 1}' "$root/sys/kernel/debug/suspend_stats" 2>/dev/null
}
remember_count() {
    printf '%s\n' "$1" > "$dir/lock/count" && mv -f "$dir/lock/count" "$wake_file"
}
[ ! -L "$dir" ] && [ ! -L "$backup" ] && [ ! -L "$wake_file" ] || fail 'unsafe state path'
live=$(values "$knob") || fail 'unsupported printk values'
if [ "$action" = status ]; then printf '%s\n' "$live"; exit 0; fi
# ignore_loglevel bypasses the threshold. Never change that system setting.
override=$root/sys/module/printk/parameters/ignore_loglevel
if [ "$action" != restore ] && { [ -z "$root" ] || [ -e "$override" ]; }; then
    case "$(cat "$override" 2>/dev/null || :)" in
        N|0) ;;
        Y|1)
            if [ "$action" = state ]; then echo external; exit 0; fi
            fail 'kernel is ignoring console threshold' ;;
        *) fail 'console override unavailable' ;;
    esac
fi
if [ "$action" = state ]; then
    if [ -f "$backup" ]; then
        orig=$(values "$backup") || fail 'invalid backup'
        target=$(target_for "$orig") || fail 'invalid original threshold'
        if [ "$live" = "$target" ]; then echo on
        elif [ "$live" = "$orig" ]; then echo recovery
        else echo external; fi
    elif printf '%s\n' "$live" | awk '$1<=3 || $3>3{yes=1} END{exit !yes}'; then echo external
    else echo off; fi
    exit 0
fi
mkdir -p "$dir"
mkdir "$dir/lock" || fail 'another operation is active'
cleanup() { rm -f "$dir/lock/original" "$dir/lock/count"; rmdir "$dir/lock" || :; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
live=$(values "$knob") || fail 'cannot re-read printk'
if [ "$action" = enable ] && [ ! -f "$backup" ]; then
    target=$(target_for "$live") || fail 'threshold already managed externally or minimum too high'
    printf '%s\n' "$live" > "$dir/lock/original"
    mv "$dir/lock/original" "$backup"
fi
[ -f "$backup" ] || fail 'no original value from this boot'
orig=$(values "$backup") || fail 'invalid original'
target=$(target_for "$orig") || fail 'invalid original threshold'
[ "$live" = "$orig" ] || [ "$live" = "$target" ] || fail 'external change; refusing to overwrite'
# Bind automatic recovery to a verified target observed before a later suspend.
# An older installation can acquire its first baseline only while still ON.
if [ "$action" = observe ]; then
    [ "$live" = "$target" ] || fail 'target changed before observation'
    count=$(suspend_count) || exit 0
    [ "$(cat "$wake_file" 2>/dev/null || :)" = "$count" ] || remember_count "$count"
    exit 0
fi
if [ "$action" = resume ]; then
    [ "$live" = "$orig" ] || fail 'original threshold not observed'
    count=$(suspend_count) || fail 'suspend count unavailable'
    prior=$(cat "$wake_file" 2>/dev/null) || fail 'no verified suspend baseline'
    case "$prior" in ''|*[!0-9]*) fail 'invalid suspend baseline';; esac
    [ "$count" -gt "$prior" ] || fail 'no new suspend'
    # Consume first so a failed write cannot loop on reopen.
    remember_count "$count" || fail 'cannot reserve wake event'
    [ "$(suspend_count)" = "$count" ] || fail 'suspend count changed'
fi
desired=$target
if [ "$action" = restore ]; then desired=$orig; fi
[ "$(values "$knob")" = "$live" ] || fail 'threshold changed before commit'
if [ "$live" != "$desired" ]; then
    if ! printf '%s\n' "$desired" > "$knob" || [ "$(values "$knob" 2>/dev/null || :)" != "$desired" ]; then
        # Best-effort restoration of only the value owned by this transaction.
        now=$(values "$knob" 2>/dev/null || :)
        if [ "$now" = "$target" ] || [ "$now" = "$orig" ]; then printf '%s\n' "$live" > "$knob" || :; fi
        fail 'write/readback failed; original retained'
    fi
fi
if [ "$action" = restore ]; then
    rm -f "$wake_file"
    rm "$backup"
elif [ "$action" = enable ]; then
    if count=$(suspend_count); then
        remember_count "$count" || rm -f "$wake_file"
    else
        rm -f "$wake_file"
    fi
fi
printf 'Console Guard: %s verified\n' "$action"
