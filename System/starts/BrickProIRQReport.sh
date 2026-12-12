#!/bin/sh
# SafeOff: identify one installed app by role, never by display name.
(
    PATH=/usr/sbin:/usr/bin:/sbin:/bin
    export PATH
    root=/mnt/SDCARD/Apps
    locate_only=0
    case "${1:-}" in
        --locate) [ "$#" = 1 ] || exit 2; locate_only=1 ;;
        --locate-fixture)
            [ "$#" = 2 ] || exit 2
            root=$(CDPATH= cd -- "$2" && pwd -P) || exit 2
            case "$root" in /tmp/brickpro-v07-fixture.*/portable/Apps) ;; *) exit 2;; esac
            locate_only=1 ;;
    esac
    refuse() { if [ "$locate_only" = 1 ]; then exit 1; fi; exit 0; }
    [ "$(cat /etc/model 2>/dev/null)" = TG4040 ] &&
        [ "$(cat /etc/version 2>/dev/null)" = 1.1.1 ] || refuse
    app=
    for candidate in "$root"/*; do
        [ -d "$candidate" ] && [ ! -L "$candidate" ] || continue
        f=$candidate/safeoff.id
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        [ "$(wc -c < "$f")" = 30 ] || continue
        [ "$(sha256sum "$f" | awk '{print $1}')" = e3a2c2fd4fbac3f4e549ea9e8e8464614d538eb40fc4c7a142a1970d2b1dce4d ] || continue
        [ -z "$app" ] || refuse
        app=$candidate
    done
    [ -n "$app" ] || refuse
    cd "$app" || refuse
    for f in safeoff.id reboot-report.sh irq-split.sh console-guard.sh protection-policy.sh CORE-SHA256SUMS; do
        [ -f "$f" ] && [ ! -L "$f" ] || refuse
    done
    awk '$2=="safeoff.id" || $2=="reboot-report.sh" || $2=="irq-split.sh" || $2=="console-guard.sh" || $2=="protection-policy.sh" {
        if(seen[$2]++)bad=1;print;n++
    } END{exit(n!=5 || bad)}' CORE-SHA256SUMS >/dev/null || refuse
    awk '$2=="safeoff.id" || $2=="reboot-report.sh" || $2=="irq-split.sh" || $2=="console-guard.sh" || $2=="protection-policy.sh"' CORE-SHA256SUMS |
        sha256sum -c - >/dev/null 2>&1 || refuse
    if [ "$locate_only" = 1 ]; then printf '%s\n' "$app"; exit 0; fi
    # Synchronous before MainUI. No collector or SD evidence writes at boot.
    /bin/sh ./protection-policy.sh boot >/dev/null 2>&1 || :
) </dev/null
