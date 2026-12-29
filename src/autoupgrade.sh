#!/bin/sh
# autoupgrade - unattended upgrades for Alpine Linux, Debian and PiKVM
#
# This file only holds the command line handling and the sequencing of the
# phases. All logic lives in src/lib and is merged into a single file by
# tools/build.sh.

set -u

AU_VERSION="@VERSION@"
AU_GITREV="@GITREV@"

# A development checkout has no version substituted
case "$AU_VERSION" in
*VERSION*)
    AU_VERSION="dev"
    AU_GITREV="src"
    ;;
esac

# Paths, overridable from the environment (used by the test suite)
AU_ROOT=${AU_ROOT:-}
AU_CONFIG=${AU_CONFIG:-/etc/autoupgrade/autoupgrade.conf}
AU_SECRETS=${AU_SECRETS:-/etc/autoupgrade/secrets}
AU_HOOKS_DIR=${AU_HOOKS_DIR:-/etc/autoupgrade/hooks}
AU_XEN_DOM0=${AU_XEN_DOM0:-$AU_ROOT/etc/autoupgrade/xen-dom0}
AU_STATE_DIR=${AU_STATE_DIR:-/var/lib/autoupgrade}
AU_LOG_DIR=${AU_LOG_DIR:-/var/log/autoupgrade}
AU_RUN_DIR=${AU_RUN_DIR:-/run/autoupgrade}
AU_LOCK_FILE=${AU_LOCK_FILE:-/run/autoupgrade.lock}
AU_SYSLOG=${AU_SYSLOG:-1}
AU_ALLOW_NONROOT=${AU_ALLOW_NONROOT:-0}

# Runtime state
AU_MODE="run"
AU_RUN_OPTS=""
AU_VERBOSE=0
AU_NO_NOTIFY=0
AU_DRY_RUN=0
AU_REBOOT_OVERRIDE=""
AU_CONFIG_EXPLICIT=0
AU_LOG_FILE=""
AU_DIRS_FALLBACK=0
AU_TMP=""
AU_RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"

# @@LIBS_BEGIN@@
# Development mode: source the libraries from the source tree.
# tools/build.sh replaces this block with the library contents.
AU_SRC_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)

while IFS= read -r au_lib; do

    case "$au_lib" in
    '' | '#'*) continue ;;
    esac

    # shellcheck source=/dev/null
    . "$AU_SRC_DIR/lib/$au_lib"
done <"$AU_SRC_DIR/lib/ORDER"
# @@LIBS_END@@

# Print the command line help
usage() {
    cat <<USAGE
autoupgrade $AU_VERSION ($AU_GITREV)

Usage:
  autoupgrade [--check] [--dry-run] [--release-upgrade]
              [--no-reboot | --reboot-if-needed] [--no-notify]
              [--config FILE] [--verbose]
  autoupgrade --status
  autoupgrade --post-boot
  autoupgrade --test-notify
  autoupgrade --event TEXT
  autoupgrade --install-deps
  autoupgrade --cancel-reboot | --reboot-now
  autoupgrade --reboot[=force]
  autoupgrade --xen-watch | --xen-start-waiting
  autoupgrade --guest-start NAME...
  autoupgrade --snapshot [DATASET | DEVICE | GUEST]...
  autoupgrade --snapshot-plan
  autoupgrade --fallback-entry
  autoupgrade --decompress-kernel IMAGE
  autoupgrade --version | --help

Options:
  --dry-run       all checks, no changes
  --no-reboot     never reboot in this run
  --reboot-if-needed
                  maintenance now: reboot if one is needed regardless of
                  REBOOT and REBOOT_WINDOW, upgrade held packages and
                  containers now (checks and verification still apply);
                  no reboot when nothing needs it. Old name: --force-reboot
  --no-notify     do not send this run's notification
  --install-deps  install what the configured notifications need and is
                  missing (curl; a DNS tool for email straight to MX)
  --cancel-reboot stop a reboot scheduled with a delay (REBOOT_DELAY_MIN)
  --reboot-now    such a reboot now instead of when the delay is over
  --reboot        reboot now, the way a run does it (the boot target
                  verified, the hooks, the delay): a Xen dom0 shuts its
                  guests down first, a guest that serves disks to others
                  has its dom0 stop and start them (XEN_BACKEND_REBOOT)
  --reboot=force  the same, but what would stop that reboot only warns:
                  a boot target that failed its verification, a kernel
                  that was tried and did not come up, changes that are
                  not saved (diskless: lbu) or a configuration that does
                  not fit (PiKVM), a packet filter the next boot would
                  not load, a pre-reboot hook that fails. Guests are
                  stopped first all the same, and a reboot that cannot
                  stop them is not done
  --xen-watch     Xen dom0, run by the autoupgrade-xen service: answer the
                  reboot requests of guests that serve disks to others
  --xen-start-waiting
                  Xen dom0: start the guests that were stopped for such a
                  reboot and could not be started again (storage that
                  waited for a passphrase)
  --guest-start   start guests of this host that do not run, by name: Xen
                  domains (their configuration in the auto start directory
                  or /etc/xen), VMs and containers of Proxmox VE. One that
                  another of them uses is started before it
  --snapshot-plan what such a snapshot takes here and what it leaves out,
                  by which rule, of this host and of its Xen guests;
                  nothing is changed
  --snapshot      a ZFS snapshot now, as before a release upgrade
                  (SNAPSHOT): of SNAPSHOT_DATASETS (empty: of the system
                  itself, when / is on ZFS), or of what is named: a
                  dataset (pool/data), the volume behind a device or file
                  (/dev/zvol/pool/vm), or a guest of this host by its name
                  (Proxmox VE: qm or pct snapshot; Xen dom0: the volumes
                  of its disks). Prints "snapshot NAME" for each and keeps
                  the newest SNAPSHOT_KEEP of its own
  --save-state    diskless: keep the state and unsent notifications on the
                  boot media for the next boot (run at shutdown by the
                  post-boot service)
  --fallback-entry
                  add the boot entry of the saved fallback kernel to a hand
                  written /boot/grub/grub.cfg now, and with ZFSBootMenu
                  make it boot the regular kernel, not the saved one
                  (every run does both too); prints nothing when there is
                  nothing to do
  --config FILE   another configuration file
  --decompress-kernel IMAGE
                  Xen PV/PVH guest: replace a compressed kernel image with
                  the uncompressed kernel (XEN_GUEST_KERNEL); used by the
                  kernel install hook, takes no lock

Exit codes:
  0 ok / nothing to do     10 upgraded, no reboot    20 reboot scheduled
  30 action needed          1 failure                  2 already running
USAGE
}

# Parse the command line into AU_MODE and friends
parse_args() {
    while [ $# -gt 0 ]; do

        case "$1" in
        --check) AU_MODE="check" ;;
        --status) AU_MODE="status" ;;
        --post-boot) AU_MODE="post-boot" ;;
        --boot-previous) AU_MODE="boot-previous" ;;
        --test-notify) AU_MODE="test-notify" ;;
        --event)
            AU_MODE="event"
            AU_EVENT=${2:-}

            if [ $# -gt 1 ]; then
                shift
            fi
            ;;
        --install-deps) AU_MODE="install-deps" ;;
        --fallback-entry) AU_MODE="fallback-entry" ;;
        --save-state) AU_MODE="save-state" ;;
        --cancel-reboot) AU_MODE="cancel-reboot" ;;
        --reboot-now) AU_MODE="reboot-soon" ;;
        --reboot) AU_MODE="reboot" ;;
        --reboot=force)
            AU_MODE="reboot"
            AU_REBOOT_FORCED=1
            ;;
        --xen-watch) AU_MODE="xen-watch" ;;
        --xen-start-waiting) AU_MODE="xen-start-waiting" ;;
        --snapshot-plan) AU_MODE="snapshot-plan" ;;
        --guest-start)
            AU_MODE="guest-start"

            while [ $# -gt 1 ]; do

                case "$2" in
                -*) break ;;
                esac

                AU_GUESTS="${AU_GUESTS:-} $2"
                shift
            done
            ;;
        --snapshot)
            AU_MODE="snapshot"

            # What to snapshot: the words up to the next option
            while [ $# -gt 1 ]; do

                case "$2" in
                -*) break ;;
                esac

                AU_SNAPSHOT_WHAT="${AU_SNAPSHOT_WHAT:-} $2"
                shift
            done
            ;;
        --test-watchdog) AU_MODE="test-watchdog" ;;
        --decompress-kernel)

            if [ $# -lt 2 ]; then
                usage >&2
                exit "$AU_EXIT_FAIL"
            fi

            AU_MODE="decompress-kernel"
            AU_KERNEL_IMAGE=$2
            shift
            ;;
        --no-notify) AU_NO_NOTIFY=1 ;;
        --dry-run) AU_DRY_RUN=1 ;;
        --no-reboot) AU_REBOOT_OVERRIDE=no ;;
        # --force-reboot is the old name, kept for existing scripts
        --reboot-if-needed | --force-reboot) AU_REBOOT_OVERRIDE=force ;;
        --release-upgrade) AU_MODE="release-upgrade" ;;
        --once)
            AU_RUN_OPTS="$AU_RUN_OPTS $1"
            die "$1 is not implemented in this build"
            ;;
        --config)

            if [ $# -lt 2 ]; then
                usage >&2
                exit "$AU_EXIT_FAIL"
            fi

            AU_CONFIG=$2
            AU_CONFIG_EXPLICIT=1
            shift
            ;;
        --config=*)
            AU_CONFIG=${1#--config=}
            AU_CONFIG_EXPLICIT=1
            ;;
        -v | --verbose) AU_VERBOSE=1 ;;
        -V | --version)
            printf 'autoupgrade %s (%s)\n' "$AU_VERSION" "$AU_GITREV"
            exit "$AU_EXIT_OK"
            ;;
        -h | --help)
            usage
            exit "$AU_EXIT_OK"
            ;;
        *)
            printf 'autoupgrade: unknown option: %s\n\n' "$1" >&2
            usage >&2
            exit "$AU_EXIT_FAIL"
            ;;
        esac

        shift
    done
}

# Undo temporary changes (read-write remounts) and remove temporary files
cleanup() {
    upgrade_progress_stop
    cleanup_run

    if [ -n "$AU_TMP" ] && [ -d "$AU_TMP" ]; then
        rm -rf -- "$AU_TMP"
    fi
}

main() {
    parse_args "$@"

    # A relative --config from where it was started; then a working
    # directory with nothing in it to surprise a glob or a relative path
    case "$AU_CONFIG" in
    /*) ;;
    *) AU_CONFIG="$(pwd)/$AU_CONFIG" ;;
    esac

    case "$AU_SECRETS" in
    /*) ;;
    *) AU_SECRETS="$(pwd)/$AU_SECRETS" ;;
    esac

    case "${AU_KERNEL_IMAGE:-/}" in
    /*) ;;
    *) AU_KERNEL_IMAGE="$(pwd)/$AU_KERNEL_IMAGE" ;;
    esac

    cd / || exit "$AU_EXIT_FAIL"
    color_init

    # Refuse modes that are planned but not built yet, before touching anything
    case "$AU_MODE" in
    run | check | status | test-notify | event | install-deps | fallback-entry | save-state | cancel-reboot | reboot-soon | post-boot | release-upgrade | decompress-kernel | snapshot | snapshot-plan | reboot | xen-watch | xen-start-waiting | guest-start) ;;
    *)
        die "mode '$AU_MODE' is not implemented in this build ($AU_VERSION does not have it yet)"
        ;;
    esac

    # The configuration, state and logs are readable by root only
    if [ "$AU_MODE" = status ]; then
        require_root
    fi

    config_load

    # Called from the kernel install hook, often inside a run that holds
    # the lock, so no lock and no run log here
    if [ "$AU_MODE" = decompress-kernel ]; then
        require_root
        xen_kernel_hook "$AU_KERNEL_IMAGE"
        exit $?
    fi

    if [ "$AU_MODE" = status ]; then
        dirs_select_existing
        backend_detect
        status_report
        exit "$AU_EXIT_OK"
    fi

    # The dom0's service and its helper: beside the runs, so without their
    # lock and run log
    case "$AU_MODE" in
    xen-watch | xen-start-waiting | guest-start)
        require_root
        dirs_init
        AU_LOG_FILE="$AU_LOG_DIR/xen-watch.txt"
        AU_TMP=$(mktemp -d) || die "cannot create a temporary directory"
        trap cleanup EXIT
        trap 'exit 1' INT TERM
        backend_detect
        secrets_load

        if [ "$AU_MODE" = xen-watch ]; then
            xen_watch_main
        elif [ "$AU_MODE" = guest-start ]; then
            # shellcheck disable=SC2086
            guest_start_main ${AU_GUESTS:-}
        else
            xen_start_waiting_main
        fi

        exit $?
        ;;
    esac

    # Something a helper of autoupgrade found (the WireGuard watchdog),
    # told through the channels of the reports as a warning: beside the
    # runs, so without their lock, and without a log of its own (the
    # helper logs to syslog, and a PiKVM is read-only between runs)
    if [ "$AU_MODE" = event ]; then
        require_root

        if [ -z "${AU_EVENT:-}" ]; then
            die "--event takes what happened, in a line"
        fi

        AU_LOG_FILE=/dev/null
        AU_TMP=$(mktemp -d) || die "cannot create a temporary directory"
        trap cleanup EXIT
        trap 'exit 1' INT TERM
        # The platform is only named in the message: a system autoupgrade
        # does not know still tells
        AU_BACKEND=$( (backend_detect >/dev/null 2>&1 && printf '%s' "$AU_BACKEND") 2>/dev/null) || AU_BACKEND=""
        secrets_load
        printf '%s\n\nHost: %s\n' "$AU_EVENT" "$(host_fqdn)" >"$AU_TMP/event-body"
        notify EVENT "$AU_EVENT" "$AU_TMP/event-body"
        exit $?
    fi

    # A snapshot now: quick, and wanted while a run of another host waits
    # for it, so no lock and no run log
    if [ "$AU_MODE" = snapshot ]; then
        require_root
        # shellcheck disable=SC2086
        snapshot_main ${AU_SNAPSHOT_WHAT:-}
        exit $?
    fi

    # What it would take and leave out: reads only
    if [ "$AU_MODE" = snapshot-plan ]; then
        require_root
        snapshot_plan
        exit $?
    fi

    require_root
    dirs_init
    log_init
    lock_acquire

    trap cleanup EXIT
    trap 'exit 1' INT TERM

    # A dropped ssh session must not end a run halfway (the default action
    # of HUP also skips the EXIT trap, leaving the boot media or a PiKVM
    # writable), nor the first write to its gone output (a pipe without a
    # terminal, deploy --run): the output goes to /dev/null from there, the
    # log has everything. Handled, not ignored: what the run starts must
    # not inherit ignored signals (HUP is a common reload signal)
    trap 'log WARN "the terminal hung up, the run goes on"' HUP
    trap 'exec >/dev/null 2>&1; log WARN "the output is gone, the run goes on (the log has it)"' PIPE
    AU_TMP=$(mktemp -d) || die "cannot create a temporary directory"

    log INFO "autoupgrade $AU_VERSION ($AU_GITREV) run $AU_RUN_ID mode $AU_MODE"
    backend_detect
    log INFO "platform: $AU_BACKEND"

    # State that had to live through a reboot outside /var/lib (diskless)
    if be_has state_restore; then
        be state_restore
    fi

    # A Xen guest in a run: its dom0 does not shut it down under it for a
    # driver domain's reboot
    case "$AU_MODE" in
    run | release-upgrade)
        xen_run_flag set
        cleanup_add "xen_run_flag clear"
        ;;
    esac

    case "$AU_MODE" in
    check)
        secrets_load
        check_run
        exit $?
        ;;
    test-notify)
        secrets_load
        notify_test
        exit $?
        ;;
    install-deps)
        secrets_load
        install_deps_main
        exit $?
        ;;
    fallback-entry)
        lkg_grub_entry_missing && lkg_grub_entry "$(lkg_release)"
        zbm_pin
        exit 0
        ;;
    cancel-reboot)
        reboot_cancel_main
        exit $?
        ;;
    reboot-soon)
        reboot_soon_main
        exit $?
        ;;
    reboot)
        secrets_load
        reboot_now_main
        exit $?
        ;;
    save-state)
        # At shutdown (the post-boot service's stop): what is in RAM for
        # the next boot on diskless systems; nothing elsewhere
        if be_has state_save; then
            be state_save
        fi

        exit 0
        ;;
    run)
        secrets_load
        run_main
        exit $?
        ;;
    post-boot)
        secrets_load
        postboot_main
        exit $?
        ;;
    release-upgrade)
        secrets_load
        release_main
        exit $?
        ;;
    esac
}

# The test suite sources this file to reach the functions
if [ "${AU_TEST_SOURCE:-0}" != 1 ]; then
    main "$@"
fi
