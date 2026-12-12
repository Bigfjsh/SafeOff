#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
cd "$here"
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if ! integrity=$(sha256sum -c CORE-SHA256SUMS 2>&1); then
    printf 'SafeOff: core integrity check failed.\n%s\n' "$integrity" >&2
    if [ ! -L "$here/last-integrity-error.txt" ]; then
        err=$(mktemp "$here/.integrity.XXXXXX" 2>/dev/null) || err=
        if [ -n "$err" ]; then
            if printf 'SafeOff: core integrity check failed.\n%s\n' "$integrity" | head -c 4096 > "$err"; then
                mv -f "$err" "$here/last-integrity-error.txt" || rm -f "$err"
            else rm -f "$err"; fi
        fi
    fi
    exit 1
fi
case "${1:-}" in
    status|state) exec /bin/sh "$here/irq-split.sh" "$1" ;;
    enable) exec /bin/sh "$here/protection-policy.sh" set irq on ;;
    restore) exec /bin/sh "$here/protection-policy.sh" set irq off ;;
    collect) exec /bin/sh "$here/reboot-report.sh" ;;
    console-state) exec /bin/sh "$here/console-guard.sh" state ;;
    console-status) exec /bin/sh "$here/console-guard.sh" status ;;
    console-enable) exec /bin/sh "$here/protection-policy.sh" set console on ;;
    console-restore) exec /bin/sh "$here/protection-policy.sh" set console off ;;
    desired) exec /bin/sh "$here/protection-policy.sh" desired ;;
    profile) exec /bin/sh "$here/protection-policy.sh" profile ;;
    mode-maximum) exec /bin/sh "$here/protection-policy.sh" set-mode maximum ;;
    mode-custom) exec /bin/sh "$here/protection-policy.sh" set-mode custom ;;
    mode-off) exec /bin/sh "$here/protection-policy.sh" set-mode off ;;
    irq-wake-state) exec /bin/sh "$here/irq-split.sh" wake-state ;;
    irq-reconcile) exec /bin/sh "$here/protection-policy.sh" reconcile ;;
    sftp-state) exec /bin/sh "$here/sftp-control.sh" state ;;
    sftp-on) exec /bin/sh "$here/sftp-control.sh" set on ;;
    sftp-off) exec /bin/sh "$here/sftp-control.sh" set off ;;
    shutdown-check) exec /bin/sh "$here/safe-shutdown.sh" check ;;
    '') ;;
    *) exit 2 ;;
esac
export SDL_VIDEODRIVER=mali
BRICKPRO_COLLECTION_STATUS=0
/bin/sh "$here/reboot-report.sh" || BRICKPRO_COLLECTION_STATUS=$?
if [ "$BRICKPRO_COLLECTION_STATUS" = 3 ]; then
    sleep 1
    BRICKPRO_COLLECTION_STATUS=0
    /bin/sh "$here/reboot-report.sh" || BRICKPRO_COLLECTION_STATUS=$?
fi
export BRICKPRO_COLLECTION_STATUS
BRICKPRO_POLICY_STATUS=0
if [ "$BRICKPRO_COLLECTION_STATUS" = 0 ]; then
    /bin/sh "$here/protection-policy.sh" boot || BRICKPRO_POLICY_STATUS=$?
    /bin/sh "$here/protection-policy.sh" reconcile || BRICKPRO_POLICY_STATUS=$?
    /bin/sh "$here/protection-policy.sh" snapshot || BRICKPRO_POLICY_STATUS=$?
else
    # RAM-only safe policy retry remains possible even without a report.
    /bin/sh "$here/protection-policy.sh" boot || BRICKPRO_POLICY_STATUS=$?
fi
export BRICKPRO_POLICY_STATUS
code=0
"$here/irq-panel" || code=$?
if [ "$code" = 42 ]; then
    # UI has already released SDL. Do not start any parallel app or daemon.
    BRICKPRO_POWER_STATUS=$(/bin/sh "$here/safe-shutdown.sh" request 2>&1) || :
    export BRICKPRO_POWER_STATUS
    # A returned helper means power-off was not observed; surface the reason.
    "$here/irq-panel" || :
    exit 1
fi
if [ "$code" -ne 0 ] && command -v logger >/dev/null; then
    logger -t BrickProIRQ "panel exit=$code" || :
fi
exit "$code"
