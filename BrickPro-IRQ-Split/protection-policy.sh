#!/bin/sh
# v0.8: selected protection profile on SD, owned runtime state in RAM. No daemon.
set -eu
umask 077
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
root=
if [ "${1:-}" = --fixture ]; then
    [ "$#" -ge 3 ] || exit 2
    root=$(CDPATH= cd -- "$2" && pwd -P)
    shift 2
fi
if [ -z "$root" ]; then
    [ "$(id -u)" = 0 ] && [ "$(cat /etc/model)" = TG4040 ] &&
    [ "$(cat /etc/version)" = 1.1.1 ] || exit 4
    conf=$here/protection-settings.txt
    logs=$here/reboot-logs
else
    conf=$root/protection-settings.txt
    logs=$root/policy-logs
fi
boot=$(cat "$root/proc/sys/kernel/random/boot_id")
printf '%s\n' "$boot" | grep -Eq '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' || exit 4
lock=$root/tmp/brickpro-policy-$boot.lock
donefile=$root/tmp/brickpro-policy-$boot.done
fail() { printf 'Protection policy: %s\n' "$*" >&2; exit 1; }
# Legacy two-line files are Custom ON. Maximum and master OFF each add
# one strict line; both retain the custom choices. No executable config.
read_profile() {
    [ ! -L "$conf" ] || return 1
    if [ ! -e "$conf" ]; then printf 'custom off off\n'; return; fi
    [ -f "$conf" ] || return 1
    [ "$(wc -c < "$conf")" -le 48 ] || return 1
    awk 'NR==1 && /^irq=(on|off)$/ {a=substr($0,5)}
         NR==2 && /^console=(on|off)$/ {b=substr($0,9)}
         NR==3 && /^mode=(maximum|off)$/ {m=substr($0,6)}
         END {if(a=="" || b=="" || (NR!=2 && (NR!=3 || (m!="maximum" && m!="off"))))exit 1;
              if(NR==2)m="custom";print m,a,b}' "$conf"
}
read_settings() {
    profile=$(read_profile) || return 1
    case "$profile" in
        "maximum "*) printf 'on on\n';;
        "off "*) printf 'off off\n';;
        "custom "*) printf '%s\n' "${profile#* }";;
        *) return 1;;
    esac
}
save_profile() {
    mode=$1; ci=$2; cc=$3
    case "$mode:$ci:$cc" in maximum:on:on|maximum:on:off|maximum:off:on|maximum:off:off|custom:on:on|custom:on:off|custom:off:on|custom:off:off|off:on:on|off:on:off|off:off:on|off:off:off) ;; *) return 1;; esac
    [ ! -L "$conf" ] || return 1
    if [ -n "$root" ] && [ -f "$root/fail-policy-save" ]; then return 1; fi
    temp=$(mktemp "${conf}.XXXXXX") || return 1
    if { printf 'irq=%s\nconsole=%s\n' "$ci" "$cc" &&
         { [ "$mode" = custom ] || printf 'mode=%s\n' "$mode"; }; } > "$temp" &&
       mv -f "$temp" "$conf"; then
        [ "$(read_profile)" = "$mode $ci $cc" ]
        return
    fi
    rm -f "$temp"
    return 1
}
save_settings() { save_profile custom "$1" "$2"; }
backend() {
    module=$1; operation=$2
    if [ -n "$root" ]; then
        if [ "$module" = console ] && [ -f "$root/real-console-fixture" ]; then
            /bin/sh "$here/console-guard.sh" --fixture "$root" "$operation"
            return
        fi
        f=$root/policy-$module.state
        if [ "$operation" = state ]; then cat "$f"; return; fi
        if [ "$operation" = wake-state ]; then
            if [ -f "$root/confirmed-irq-wake" ]; then echo confirmed; else echo unverified; fi
            return
        fi
        [ ! -f "$root/fail-policy-$module-$operation" ] || return 1
        if [ "$operation" = observe ]; then return 0; fi
        case "$(cat "$f")" in external|unknown) return 1 ;; esac
        case "$operation" in enable) echo on > "$f";; restore) echo off > "$f";; *) return 2;; esac
    else
        case "$module" in irq) script=irq-split.sh;; console) script=console-guard.sh;; *) return 2;; esac
        /bin/sh "$here/$script" "$operation"
    fi
}
live_state() {
    v=$(backend "$1" state 2>/dev/null) || v=unknown
    case "$v" in on|off|external|recovery) printf '%s\n' "$v";; *) echo unknown;; esac
}
record() {
    [ ! -L "$logs" ] || return 1
    mkdir -p "$logs" || return 1
    [ ! -L "$logs/protection-last-state.txt" ] || return 1
    t=$(mktemp "$logs/.policy.XXXXXX") || return 1
    if printf '%s\nIRQ desired=%s live=%s\nConsole desired=%s live=%s\n%s\n' "$boot" "$irq" "$(live_state irq)" "$console" "$(live_state console)" "$1" > "$t" &&
       mv -f "$t" "$logs/protection-last-state.txt"; then return 0; fi
    rm -f "$t"
    return 1
}
lock_policy() {
    [ ! -L "$lock" ] && mkdir "$lock" || fail 'another policy operation is active'
    trap 'rmdir "$lock" || :' EXIT
    trap 'exit 1' HUP INT TERM
}
apply_on() {
    case "$(live_state "$1")" in
        on) return 0;;
        off) backend "$1" enable && [ "$(live_state "$1")" = on ];;
        recovery)
            { [ "$1" = console ] || [ "$(backend irq wake-state)" = confirmed ]; } &&
            backend "$1" enable && [ "$(live_state "$1")" = on ];;
        *) return 1;;
    esac
}
verify_pair() {
    [ "$(live_state irq)" = "$irq" ] && [ "$(live_state console)" = "$console" ]
}
action=${1:-desired}
case "$action" in
    profile)
        [ "$#" = 1 ] || exit 2
        read_profile ;;
    set-mode)
        [ "$#" = 2 ] || exit 2
        selected=$2
        case "$selected" in maximum|custom|off) ;; *) exit 2;; esac
        lock_policy
        profile=$(read_profile) || fail 'invalid saved settings; no kernel changes'
        prior_mode=${profile%% *}; choices=${profile#* }
        ci=${choices%% *}; cc=${choices#* }
        # Commit the intended mode before any mutation. On partial failure
        # preserve the requested mode; UI reports the live mismatch.
        if [ "$prior_mode" != "$selected" ]; then
            save_profile "$selected" "$ci" "$cc" || fail 'could not save selected mode; no kernel changes'
        fi
        settings=$(read_settings) || fail 'invalid saved settings; no kernel changes'
        irq=${settings%% *}; console=${settings#* }
        rc=0
        for target in irq console; do
            case "$target" in irq) want=$irq;; console) want=$console;; esac
            current=$(live_state "$target")
            case "$want:$current" in
                on:on|off:off) ;;
                on:off|on:recovery) apply_on "$target" || rc=1 ;;
                off:on|off:recovery)
                    backend "$target" restore && [ "$(live_state "$target")" = off ] || rc=1;;
                *) rc=1;;
            esac
        done
        verify_pair || rc=1
        record "Mode $selected apply result=$rc" || :
        if [ -z "$root" ]; then /bin/sh "$here/reboot-report.sh" --record-irq || :; fi
        printf 'Mode %s: IRQ saved=%s live=%s; Console saved=%s live=%s\n' "$selected" "$irq" "$(live_state irq)" "$console" "$(live_state console)"
        exit "$rc" ;;
    set-preset)
        [ "$#" = 3 ] || exit 2
        target=$2; want=$3
        case "$target:$want" in irq:on|irq:off|console:on|console:off) ;; *) exit 2;; esac
        lock_policy
        profile=$(read_profile) || fail 'invalid saved settings; no kernel changes'
        prior_mode=${profile%% *}; choices=${profile#* }
        [ "$prior_mode" != custom ] || fail 'Custom is active; use set to apply individual changes'
        ci=${choices%% *}; cc=${choices#* }
        case "$target" in irq) ci=$want;; console) cc=$want;; esac
        save_profile "$prior_mode" "$ci" "$cc" || fail 'could not save Custom preset'
        printf 'Custom %s preset=%s; active mode unchanged\n' "$target" "$want" ;;
    snapshot)
        [ "$#" = 1 ] || exit 2
        lock_policy
        [ -f "$logs/last-boot.txt" ] && [ "$(sed -n '1p' "$logs/last-boot.txt")" = "$boot" ] || exit 1
        [ "$(sed -n '1p' "$logs/protection-last-state.txt" 2>/dev/null || :)" != "$boot" ] || exit 0
        settings=$(read_settings) || exit 1
        irq=${settings%% *}; console=${settings#* }
        record "First foreground observation (not a continuous monitor)" ;;
    reconcile)
        [ "$#" = 1 ] || exit 2
        lock_policy
        settings=$(read_settings) || fail 'invalid saved settings; no kernel changes'
        irq=${settings%% *}; console=${settings#* }
        rc=0
        irq_attempt=no
        console_attempt=no
        if [ "$(live_state irq)" = recovery ] && [ "$(backend irq wake-state)" = confirmed ]; then
            irq_attempt=yes
            if [ "$irq" = on ]; then
                backend irq enable && [ "$(live_state irq)" = on ] || rc=1
            else
                backend irq restore && [ "$(live_state irq)" = off ] || rc=1
            fi
        fi
        if [ "$console" = on ]; then
            case "$(live_state console)" in
                on) backend console observe || rc=1 ;;
                recovery)
                    if backend console resume && [ "$(live_state console)" = on ]; then
                        console_attempt=yes
                    else
                        rc=1
                    fi ;;
            esac
        fi
        if [ "$irq_attempt" = yes ] || [ "$console_attempt" = yes ]; then
            verify_pair || rc=1
            record "Wake reconcile IRQ=$irq_attempt console=$console_attempt result=$rc" || :
            if [ "$irq_attempt" = yes ] && [ -z "$root" ]; then
                /bin/sh "$here/reboot-report.sh" --record-irq || :
            fi
        fi
        exit "$rc" ;;
    desired)
        [ "$#" = 1 ] || exit 2
        read_settings ;;
    boot)
        [ "$#" = 1 ] || exit 2
        [ ! -L "$donefile" ] || fail 'unsafe boot marker'
        lock_policy
        # Startup is independent of the SD history. Preserve the last observed
        # session until the foreground collector has committed its transition.
        logs=$root/tmp/brickpro-policy-$boot.snapshot
        settings=$(read_settings) || fail 'invalid saved settings; no kernel changes'
        irq=${settings%% *}; console=${settings#* }
        marker=$(cat "$donefile" 2>/dev/null || :)
        case "$marker" in
            "verified $boot")
                # A prior success suppresses further boot writes, not live verification.
                verify_pair || fail 'live settings changed since boot verification'
                exit 0 ;;
            "attempt 3") fail 'boot recovery exhausted; review live status' ;;
            "attempt 2") attempt=3 ;;
            "attempt 1") attempt=2 ;;
            ""|"$boot") attempt=1 ;;
            *) fail 'invalid boot marker' ;;
        esac
        # Reserve a bounded attempt in RAM. A completed marker requires readback.
        mark() { printf '%s\n' "$1" > "$lock/marker" && mv -f "$lock/marker" "$donefile"; }
        mark "attempt $attempt" || fail 'cannot reserve recovery attempt' 
        rc=0
        for target in irq console; do
            case "$target" in irq) want=$irq;; console) want=$console;; esac
            if [ "$want" = on ]; then
                apply_on "$target" || rc=1
            else
                case "$(live_state "$target")" in
                    off) ;;
                    on) backend "$target" restore && [ "$(live_state "$target")" = off ] || rc=1 ;;
                    recovery) { [ "$target" = console ] || [ "$(backend irq wake-state)" = confirmed ]; } &&
                              backend "$target" restore && [ "$(live_state "$target")" = off ] || rc=1 ;;
                    *) rc=1 ;;
                esac
            fi
        done
        verify_pair || rc=1
        if [ "$rc" = 0 ]; then mark "verified $boot" || rc=1; fi
        record "Boot apply result=$rc" || :
        exit "$rc" ;;
    set)
        [ "$#" = 3 ] || exit 2
        target=$2; want=$3
        case "$target:$want" in irq:on|irq:off|console:on|console:off) ;; *) exit 2;; esac
        lock_policy
        profile=$(read_profile) || fail 'invalid saved settings; no kernel changes'
        [ "${profile%% *}" = custom ] || fail 'select Custom before changing an individual safeguard'
        settings=$(read_settings) || fail 'invalid saved settings; no kernel changes'
        irq=${settings%% *}; console=${settings#* }
        newirq=$irq; newconsole=$console
        case "$target" in irq) newirq=$want;; console) newconsole=$want;; esac
        prior=$(live_state "$target")
        if [ "$want" = on ]; then
            if ! apply_on "$target"; then
                record 'Enable refused; saved settings unchanged' || :
                fail 'enable not verified; saved settings unchanged'
            fi
            if ! save_settings "$newirq" "$newconsole"; then
                if [ "$prior" = off ]; then backend "$target" restore || :; fi
                record 'Save failed; checked runtime rollback' || :
                fail 'could not save ON; runtime rollback attempted'
            fi
        else
            # Persist OFF before restoring. No automatic re-enable after failed restore.
            save_settings "$newirq" "$newconsole" || fail 'could not save OFF; runtime unchanged'
            irq=$newirq; console=$newconsole
            case "$prior" in
                on|recovery)
                    if ! backend "$target" restore || [ "$(live_state "$target")" != off ]; then
                        record 'OFF saved; runtime restore failed' || :
                        fail 'OFF saved; runtime restore not verified'
                    fi ;;
                off) ;;
                *) record 'OFF saved; external runtime untouched' || :
                   fail 'OFF saved; external or unknown runtime untouched';;
            esac
        fi
        irq=$newirq; console=$newconsole
        record 'User setting committed' || :
        if [ -z "$root" ] && [ "$target" = irq ]; then
            /bin/sh "$here/reboot-report.sh" --record-irq || :
        fi
        printf 'Saved %s=%s; live=%s\n' "$target" "$want" "$(live_state "$target")" ;;
    *) exit 2 ;;
esac
