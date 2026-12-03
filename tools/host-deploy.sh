#!/bin/sh
# host-deploy.sh - what a deploy does on the host, once the build is
# unpacked: install, configure, dependencies, boot entries, the Xen network
# helpers, lbu commit on diskless Alpine, the check, a test notification
# and a run, then what a refresh would ask
#
# Usage: sh tools/host-deploy.sh    (in the unpacked build, deploy/ next
#                                   to tools/ with what configure.sh takes)
#
# Run by tools/deploy.sh over ssh, as root or as a user with sudo, and by
# the gate (extras/gate) as root. What to do comes in the environment:
#
#   HD_UNINSTALL=1         remove autoupgrade instead
#   HD_INSTALL_ARGS=...    arguments for install.sh (the schedule)
#   HD_SCHED_DEFAULT=...   the same, for a host without a configuration yet
#   HD_CONFIGURE=1         apply deploy/ with configure.sh
#   HD_DEFAULTS=1          apply deploy/defaults on a host without a
#                          configuration yet
#   HD_INSTALL_DEPS=1      autoupgrade --install-deps
#   HD_XEN_NET=1           the Xen network helpers
#   HD_LBU_COMMIT=1        lbu commit on diskless Alpine
#   HD_RUN_CHECK=0|1|2     the check (2: the whole report)
#   HD_TEST_NOTIFY=1       autoupgrade --test-notify
#   HD_RUN_NOW=1           a run, with HD_RUN_FLAGS
#   HD_GATE=1              set the gate up (tools/gate-setup.sh, with
#                          HD_GATE_USER, HD_GATE_KEYS, HD_GATE_SIGNER
#                          and, on a jump host, HD_GATE_OPEN): a root
#                          deploy only
#   HD_SNAPSHOT_NOTE       through the gate: the snapshots taken of this
#                          host elsewhere before its release upgrade
#                          (NAME+HOST,NAME+HOST), as a note for the run
#   HD_XEN_DOM0            a Xen guest: "NAME FORMATS HV" of its dom0,
#                          kept in /etc/autoupgrade/xen-dom0
#   AU_TAG_HOST, AU_TAG_FQDN, AU_TAG_ADDRESS   for the common settings
#
# For tests: DESTDIR and INIT (a staged install), HD_ROOT (the root the
# host's facts are read from), HD_DEPS_CMD, HD_ENTRY_CMD, HD_CHECK_CMD,
# HD_NOTIFY_CMD, HD_RUN_CMD (stand-ins for autoupgrade).
#
# Lines that start with "#" (#installed, #phase, #check, #run-rc, #host,
# #sched, #info ...) are for deploy.sh.

set -e
umask 077

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$top"

DESTDIR=${DESTDIR:-}
uninstall=${HD_UNINSTALL:-0}
run_check=${HD_RUN_CHECK:-0}
run_now=${HD_RUN_NOW:-0}
staged_root=${HD_ROOT:-}

if [ "$(id -u)" = 0 ]; then
    as_root=''
else
    as_root='sudo'
fi

# env_root COMMAND... - COMMAND as root, with DESTDIR and INIT of a staged
# install when they are set
env_root() {
    if [ -n "${INIT:-}" ]; then
        set -- "INIT=$INIT" "$@"
    fi

    if [ -n "$DESTDIR" ]; then
        set -- "DESTDIR=$DESTDIR" "AU_GATE_STAGED=${AU_GATE_STAGED:-}" "$@"
    fi

    $as_root env "$@"
}

# PiKVM: the root is read-only outside rw ... ro; writable for every step
# here (install, configure, dependencies), read-only again at the end
if [ -d /etc/kvmd ] && [ -z "$DESTDIR" ] && command -v rw >/dev/null 2>&1; then
    echo 'PiKVM: file systems read-write for the deploy'
    $as_root rw >/dev/null 2>&1 || true
    trap 'if $as_root ro >/dev/null 2>&1; then echo "PiKVM: file systems read-only again"; else echo "PiKVM: ro failed, the file systems stay read-write until a reboot"; fi' EXIT
    export AU_PIKVM_RW=held
fi

prog="$DESTDIR/usr/local/sbin/autoupgrade"

if [ -f "$prog" ]; then
    echo "#installed $(sed -n 's/^AU_VERSION="\(.*\)"$/\1/p' "$prog" | head -n 1) $(sed -n 's/^AU_GITREV="\(.*\)"$/\1/p' "$prog" | head -n 1)"
else
    echo '#installed -'
fi

fresh=0

if [ ! -f "$DESTDIR/etc/autoupgrade/autoupgrade.conf" ]; then
    fresh=1
fi

sched_default=''

if [ "$fresh" = 1 ]; then
    sched_default=${HD_SCHED_DEFAULT:-}
fi

if [ "$uninstall" = 1 ]; then
    echo '#phase removing'
else
    echo '#phase installing'
fi

# shellcheck disable=SC2086
env_root "AU_PIKVM_RW=${AU_PIKVM_RW:-}" sh tools/install.sh ${HD_INSTALL_ARGS:-} $sched_default

if [ "${HD_CONFIGURE:-0}" = 1 ] || { [ "${HD_DEFAULTS:-0}" = 1 ] && [ "$fresh" = 1 ]; }; then
    echo '#phase configuring'
    env_root "AU_FRESH=$fresh" "AU_TAG_HOST=${AU_TAG_HOST:-}" "AU_TAG_FQDN=${AU_TAG_FQDN:-}" "AU_TAG_ADDRESS=${AU_TAG_ADDRESS:-}" \
        sh tools/configure.sh "$top/deploy"
fi

# The restricted way in: set up by a root deploy that asks for it, gone
# with autoupgrade
if [ "$uninstall" = 1 ]; then
    env_root sh tools/gate-setup.sh --remove
elif [ "${HD_GATE:-0}" = 1 ]; then
    echo '#phase setting up the gate'
    env_root "HD_GATE_USER=${HD_GATE_USER:-}" "HD_GATE_KEYS=${HD_GATE_KEYS:-}" \
        "HD_GATE_SIGNER=${HD_GATE_SIGNER:-}" "HD_GATE_HOW=${HD_GATE_HOW:-}" \
        "HD_GATE_OPEN=${HD_GATE_OPEN:-}" sh tools/gate-setup.sh
fi

# A Xen guest: what the control center knows of its dom0, "NAME FORMATS
# HV" (the kernel compressions the dom0 loads itself and the hypervisor
# it saw). autoupgrade keeps a kernel of such a compression as packaged
# (XEN_GUEST_KERNEL=auto); gone with autoupgrade
xen_dom0="$DESTDIR/etc/autoupgrade/xen-dom0"

if [ "$uninstall" = 1 ]; then
    $as_root rm -f "$xen_dom0"
elif [ -n "${HD_XEN_DOM0:-}" ]; then

    case "$HD_XEN_DOM0" in
    *[!A-Za-z0-9._,\ -]*) echo "what its dom0 loads has a character it cannot have: left out" >&2 ;;
    *)
        if [ "$(cat "$xen_dom0" 2>/dev/null || true)" != "$HD_XEN_DOM0" ]; then
            printf '%s\n' "$HD_XEN_DOM0" >"$top/xen-dom0.new"
            $as_root cp "$top/xen-dom0.new" "$xen_dom0"
            $as_root chmod 644 "$xen_dom0"
            rm -f "$top/xen-dom0.new"
            echo "Xen guest: its dom0 ${HD_XEN_DOM0%% *} loads $(printf '%s' "$HD_XEN_DOM0" | awk '{ gsub(/,/, ", ", $2); print $2 }') kernels itself; noted in /etc/autoupgrade/xen-dom0"
        fi
        ;;
    esac
fi

# A signed build: its stamp is kept, the gate takes no older one after it
if [ -f BUILD ] && [ "$uninstall" = 0 ]; then
    $as_root cp BUILD "$DESTDIR/etc/autoupgrade/gate-build"
    $as_root chmod 644 "$DESTDIR/etc/autoupgrade/gate-build"
fi

if [ "${HD_INSTALL_DEPS:-0}" = 1 ] && [ "$uninstall" = 0 ] && { [ -z "$DESTDIR" ] || [ -n "${HD_DEPS_CMD:-}" ]; }; then
    echo '#phase installing what the notifications need'
    # shellcheck disable=SC2086
    $as_root ${HD_DEPS_CMD:-/usr/local/sbin/autoupgrade --install-deps} 2>&1 | grep -v 'install-deps: nothing needed' || true

    # PiKVM: installing packages ends with ro
    if [ "${AU_PIKVM_RW:-}" = held ]; then
        $as_root rw >/dev/null 2>&1 || true
    fi
fi

if [ "$uninstall" = 0 ] && { [ -z "$DESTDIR" ] || [ -n "${HD_ENTRY_CMD:-}" ]; }; then
    echo '#phase boot entries'
    # shellcheck disable=SC2086
    $as_root ${HD_ENTRY_CMD:-/usr/local/sbin/autoupgrade --fallback-entry} 2>&1 || true
fi

if [ "${HD_XEN_NET:-0}" = 1 ] && { [ -z "$DESTDIR" ] || [ -n "$staged_root" ]; }; then
    echo '#phase Xen network helpers'

    if [ "$uninstall" = 1 ]; then
        $as_root env "ROOT=$staged_root" sh tools/xen-net-setup.sh --remove extras/xen-net
    else
        $as_root env "ROOT=$staged_root" sh tools/xen-net-setup.sh extras/xen-net
    fi
fi

# The WireGuard watchdog, as the host's settings say (WG_WATCH): set up,
# renewed or taken away; silent on a host that has none and wants none
if [ -f tools/wg-watch-setup.sh ] && { [ -z "$DESTDIR" ] || [ -n "$staged_root" ]; }; then

    if [ "$uninstall" = 1 ]; then
        $as_root env "ROOT=$staged_root" sh tools/wg-watch-setup.sh --remove extras/wg-watch
    else
        $as_root env "ROOT=$staged_root" sh tools/wg-watch-setup.sh extras/wg-watch
    fi
fi

root_fs=$(awk '$2 == "/" { t = $3 } END { print t }' "$staged_root/proc/mounts" 2>/dev/null || true)

if [ "${HD_LBU_COMMIT:-0}" = 1 ] && [ "$root_fs" = tmpfs ] && { [ -z "$DESTDIR" ] || [ -n "$staged_root" ]; }; then
    echo '#phase lbu commit'
    echo 'diskless: lbu commit'
    $as_root lbu commit
fi

if [ "$run_check" != 0 ] && [ "$uninstall" = 0 ] && { [ -z "$DESTDIR" ] || [ -n "${HD_CHECK_CMD:-}" ]; }; then
    echo '#phase checking'
    echo
    check_mode=problems

    if [ "$run_check" = 2 ]; then
        check_mode=full
    fi

    # shellcheck disable=SC2086
    $as_root sh tools/check-report.sh "$check_mode" ${HD_CHECK_CMD:-/usr/local/sbin/autoupgrade --check}
fi

if [ "${HD_TEST_NOTIFY:-0}" = 1 ] && [ "$uninstall" = 0 ] && { [ -z "$DESTDIR" ] || [ -n "${HD_NOTIFY_CMD:-}" ]; }; then
    echo '#phase test notification'
    echo
    echo 'autoupgrade --test-notify'
    set +e
    # shellcheck disable=SC2086
    $as_root ${HD_NOTIFY_CMD:-/usr/local/sbin/autoupgrade --test-notify}
    echo "#notify-rc $?"
    set -e
fi

# The snapshots the control center had taken of this host on the host
# that holds its disks: the release upgrade of this run looks for the note
if [ -n "${HD_SNAPSHOT_NOTE:-}" ] && [ "$run_now" = 1 ] && [ "$uninstall" = 0 ]; then

    case "$HD_SNAPSHOT_NOTE" in
    *[!A-Za-z0-9._:/@+,-]*) echo "the note of the snapshots has a character it cannot have: left out" >&2 ;;
    *)
        printf '%s\n' "$HD_SNAPSHOT_NOTE" | tr ',' '\n' | sed 's/+\([^+]*\)$/ (on \1)/' >"$top/snapshot-note.new"
        # A staged install (tests) keeps it under its own root
        note_root=${staged_root:-$DESTDIR}
        $as_root mkdir -p "$note_root/run"
        $as_root cp "$top/snapshot-note.new" "$note_root/run/autoupgrade-snapshot-done"
        rm -f "$top/snapshot-note.new"
        ;;
    esac
fi

if [ "$run_now" = 1 ] && [ "$uninstall" = 0 ]; then
    echo '#phase running autoupgrade'
    echo "#bootid $(cat "$staged_root/proc/sys/kernel/random/boot_id" 2>/dev/null)"
    echo
    echo "Running: autoupgrade${HD_RUN_FLAGS:+ $HD_RUN_FLAGS}"
    set +e
    # shellcheck disable=SC2086
    $as_root ${HD_RUN_CMD:-/usr/local/sbin/autoupgrade} ${HD_RUN_FLAGS:-}
    echo "#run-rc $?"
    set -e
fi

# What kind of host it is and its schedule as the install left it
if [ -f tools/host-info.sh ]; then
    INFO_INSTALLED=0 ROOT="$staged_root" sh tools/host-info.sh || true
fi
