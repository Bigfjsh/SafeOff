#!/bin/sh
# v0.7: explicit SFTPGo control, no extra boot hook/service.
set -eu
umask 077
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
mp=/mnt/SDCARD
svcdir=$mp/System/sftpgo
svc=$svcdir/sftpgo
root=
if [ "${1:-}" = --fixture ]; then
    [ "$#" -ge 3 ] || exit 2
    root=$(CDPATH= cd -- "$2" && pwd -P)
    shift 2
    case "$root" in /tmp/brickpro-v07-fixture.*/sftp-fixture) ;; *) exit 2;; esac
fi
if [ -z "$root" ]; then
    [ "$(id -u)" = 0 ] && [ "$(cat /etc/model)" = TG4040 ] &&
    [ "$(cat /etc/version)" = 1.1.1 ] || exit 4
fi
conf=$root$mp/System/etc/ex_config
init=$root$mp/System/starts/ex_init.sh
boot=$(cat "$root/proc/sys/kernel/random/boot_id")
printf '%s\n' "$boot" | grep -Eq '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' || exit 4
lock=$root/tmp/brickpro-irq-shutdown-lock-$boot
msg() { printf '%s\n' "$*"; }
fail() { msg "$*"; exit 1; }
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
        # ash builtin read avoids spawning cat and a subshell for every PID.
        # Still enumerate every process and retain all exact-service checks.
        IFS= read -r name 2>/dev/null < "$p/comm" || continue
        [ "$name" = sftpgo ] || continue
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

# Read only the exact existing extrimui data line; never source the config.
saved_state() {
    [ -f "$conf" ] && [ ! -L "$conf" ] && [ "$(wc -c < "$conf")" -le 16384 ] || return 1
    awk '
      /^[[:space:]]*#/ || /^[[:space:]]*$/ {next}
      /NETWORK_SFTPGO/ {
        if ($0=="export NETWORK_SFTPGO=\"Y\"") {v="on";n++}
        else if ($0=="export NETWORK_SFTPGO=\"N\"") {v="off";n++}
        else bad=1
      }
      END {if(n!=1 || bad)exit 1;print v}
    ' "$conf"
}
layout_ok() {
    [ -f "$init" ] && [ ! -L "$init" ] || return 1
    if [ -n "$root" ]; then [ ! -f "$root/unsupported-init" ]; return; fi
    [ -f "$svc" ] && [ ! -L "$svc" ] && [ -x "$svc" ] || return 1
    [ "$(sha256sum "$init" | awk '{print $1}')" = 292f803627e5aa3a69abb92de63deb770a7d966bf8ce6ae29cf3a31dfa252001 ] || return 1
}
live_state() {
    p=$(service_pid) || { echo unknown;return; }
    if [ -n "$p" ]; then echo on;else echo off;fi
}
state() {
    # Status is independent of saved boot preference; unknown never looks safe.
    live=$(live_state)
    saved=$(saved_state 2>/dev/null || :)
    if ! layout_ok || [ -z "$saved" ]; then saved=unknown; fi
    printf '%s %s\n' "$live" "$saved"
}
# Atomic same-directory replacement, preserve all unrelated bytes and reject
# concurrent edits before commit. No firmware or init script is edited.
save_config() {
    want=$1
    old=$(saved_state) || return 1
    [ "$old" != "$want" ] || return 0
    [ -z "$root" ] || [ ! -f "$root/fail-config" ] || return 1
    # Reject CRLF, missing final LF, or non-text input instead of normalizing.
    [ "$(tail -c 1 "$conf" | wc -l)" = 1 ] || return 1
    [ "$(tr -cd '\r\000' < "$conf" | wc -c)" = 0 ] || return 1
    before=$(sha256sum "$conf" | awk '{print $1}') || return 1
    case "$want" in on) letter=Y;;off) letter=N;;*) return 1;;esac
    tmpcfg=$(mktemp "$conf.XXXXXX") || return 1
    if ! sed "s/^export NETWORK_SFTPGO=\"[YN]\"$/export NETWORK_SFTPGO=\"$letter\"/" "$conf" > "$tmpcfg"; then return 1; fi
    /bin/sh -n "$tmpcfg" || return 1
    [ "$(wc -c < "$conf")" = "$(wc -c < "$tmpcfg")" ] || return 1
    [ "$(sha256sum "$conf" | awk '{print $1}')" = "$before" ] || return 1
    # On FAT/exFAT permissions come from the mount, not individual inodes.
    mv -f "$tmpcfg" "$conf" || return 1
    tmpcfg=
    [ "$(saved_state)" = "$want" ] && sync_data
}
cleanup() {
    settle_io
    if [ -n "$tmpcfg" ]; then rm -f "$tmpcfg" || :; fi
    if [ -n "$ram" ]; then rm -f "$ram/env.raw" "$ram/env.lines"; rmdir "$ram" || :; fi
    rmdir "$lock" || :
}
listener_ready() {
    pid=$1
    if [ -n "$root" ]; then [ -f "$root/service-idle" ] && [ ! -f "$root/fail-listen" ]; return; fi
    exact_service "$pid" || return 1
    seen2022=0; seen8080=0
    for f in /proc/"$pid"/fd/[0-9]*; do
        path=$(readlink "$f" 2>/dev/null || :)
        case "$path" in socket:\[*\])
            inode=${path#socket:[}; inode=${inode%]}
            ports=$(awk -v i="$inode" '$10==i && $4=="0A" {print $2}' /proc/net/tcp /proc/net/tcp6 2>/dev/null || :)
            case "$ports" in *:07E6*) seen2022=1;;esac
            case "$ports" in *:1F90*) seen8080=1;;esac;;
        esac
    done
    [ "$seen2022" = 1 ] && [ "$seen8080" = 1 ] && exact_service "$pid"
}
start_service() {
    if [ -n "$root" ]; then
        [ ! -f "$root/fail-start" ] || return 1
        : > "$root/service-idle"
        return 0
    fi
    # Known boot command and binary, confirmed on this exact StockOS build.
    [ "$(sha256sum "$svc" | awk '{print $1}')" = 0e602f582b687709f23cb25a43591ee8f6e62b27836ebda1c2f0568d3e824aa5 ] || return 1
    [ -d /opt/sftpgo ] && [ ! -L /opt/sftpgo ] || return 1
    for c in setsid nice env; do command -v "$c" >/dev/null || return 1;done
    cur=$(sed 's/^.*) //' "/proc/$$/stat" | awk '{print $17}')
    printf '%s\n' "$cur" | grep -Eq '^-?[0-9]+$' || return 1
    delta=$((2-cur))
    # No SFTPGO_* environment overrides were present in verified stock process.
    # Do not inherit app loader overrides or persist process environment.
    (
        cd / || exit 1
        umask 022
        exec setsid nice -n "$delta" env -i HOME=/ PWD=/ \
            PATH=/mnt/SDCARD/System/bin:/usr/trimui/bin:/usr/sbin:/usr/bin:/sbin:/bin \
            LD_LIBRARY_PATH=/mnt/SDCARD/System/lib:/usr/trimui/lib: \
            "$svc" serve -c "$svcdir/"
    ) </dev/null >/dev/null 2>&1 &
    return 0
}
action=${1:-state}
case "$action" in
    state) [ "$#" = 1 ] || exit 2; state; exit;;
    set) [ "$#" = 2 ] || exit 2; want=$2; case "$want" in on|off) ;;*)exit 2;;esac;;
    *) exit 2;;
esac
layout_ok || fail 'Unsupported extrimui service layout; no changes.'
line=$(mountline) || fail 'Unsupported SD mount.'
mode_is "$line" rw && super_mode_is rw && unique_source "${line%% *}" || fail 'SD not safely writable.'
awk '$2=="/tmp" && $3=="tmpfs"{yes=1} END{exit !yes}' "$root/proc/mounts" || fail 'RAM staging unavailable.'
mkdir "$lock" || fail 'Shutdown or service transaction already active.'
ram=;tmpcfg=;stopped=0
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
saved=$(saved_state) || fail 'Unsupported startup setting; no changes.'
spid=$(service_pid) || fail 'Unknown or multiple SFTPGo instances; no changes.'
if [ "$want" = off ]; then
    if [ -n "$spid" ]; then
        service_idle "$spid" || fail 'Active or unverified connection. Close file transfers first.'
        if [ -z "$root" ]; then
            ram=$(mktemp -d /tmp/brickpro-sftp-control.XXXXXX) || fail 'RAM staging failed.'
        fi
        # Existing Safe Shutdown capture validates PID identity/context.
        capture_service || fail 'Unverified service launch context.'
    fi
    save_config off || fail 'Could not verify startup OFF; service not stopped.'
    if [ -n "$spid" ]; then
        if ! service_idle "$spid"; then
            save_config "$saved" || :
            fail 'Connection changed; stop refused. Check startup setting.'
        fi
        if ! stop_service; then
            fail 'Stop not verified; startup OFF, check live state.'
        fi
    fi
    remaining=$(service_pid) || fail 'Unknown service state after stop.'
    [ -z "$remaining" ] || fail 'Service still running; startup OFF.'
    sync_data || fail 'Service stopped; final sync not verified.'
    msg 'SFTPGo OFF; auto-start disabled.'
else
    if [ -z "$spid" ]; then
        start_service || fail 'Start refused or failed; startup setting unchanged.'
        count=0
        while [ "$count" -lt 12 ]; do
            spid=$(service_pid) || fail 'Unknown service after start.'
            if [ -n "$spid" ] && listener_ready "$spid"; then break;fi
            count=$((count+1))
            if [ -z "$root" ]; then sleep 1;fi
        done
    fi
    [ -n "$spid" ] && listener_ready "$spid" || fail 'Listeners not verified; check live state.'
    save_config on || fail 'Service running; auto-start save not verified.'
    msg 'SFTPGo ON; auto-start enabled.'
fi
