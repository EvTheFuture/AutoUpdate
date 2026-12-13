#!/bin/sh
# common.sh - exit codes, logging, config, directories, lock, state, time window

AU_EXIT_OK=0
AU_EXIT_FAIL=1
AU_EXIT_LOCKED=2
AU_EXIT_UPGRADED=10
AU_EXIT_REBOOT=20
AU_EXIT_ACTION=30

AU_TAB=$(printf '\t')

# Release of the running kernel (AU_TEST_UNAME_R for the test suite)
kernel_running() {
    if [ -n "${AU_TEST_UNAME_R:-}" ]; then
        printf '%s\n' "$AU_TEST_UNAME_R"
    else
        uname -r
    fi
}

# Xen role of this system: dom0, domU or empty when not on Xen. A dom0 has
# "control_d" in /proc/xen/capabilities; a guest has /proc/xen without it
# (PV) or reports xen in /sys/hypervisor/type (PVH, HVM).
xen_role() {
    if grep -q control_d "$AU_ROOT/proc/xen/capabilities" 2>/dev/null; then
        echo dom0
    elif [ -d "$AU_ROOT/proc/xen" ] || [ "$(cat "$AU_ROOT/sys/hypervisor/type" 2>/dev/null)" = xen ]; then
        echo domU
    fi
}

# curl with the IP version from IP_VERSION (auto, 4 or 6)
au_curl() {
    case "$IP_VERSION" in
    4) curl -4 "$@" ;;
    6) curl -6 "$@" ;;
    *) curl "$@" ;;
    esac
}

# True if a command exists
have() {
    command -v "$1" >/dev/null 2>&1
}

# color_init - colours for the terminal only: AU_COLOR=auto (default: when
# the output is a terminal, NO_COLOR is unset and TERM is not dumb),
# always or never. Sets AU_COLOR_OUT (stdout), AU_COLOR_ERR (stderr) and
# the C_* sequences
color_init() {
    AU_COLOR_OUT=0
    AU_COLOR_ERR=0
    C_GREEN=""
    C_YELLOW=""
    C_RED=""
    C_BOLD=""
    C_OFF=""

    case "${AU_COLOR:-auto}" in
    never) return 0 ;;
    always)
        AU_COLOR_OUT=1
        AU_COLOR_ERR=1
        ;;
    *)

        if [ -n "${NO_COLOR:-}" ] || [ "${TERM:-dumb}" = dumb ]; then
            return 0
        fi

        if [ -t 1 ]; then
            AU_COLOR_OUT=1
        fi

        if [ -t 2 ]; then
            AU_COLOR_ERR=1
        fi
        ;;
    esac

    _ci_esc=$(printf '\033')
    C_GREEN="${_ci_esc}[32m"
    C_YELLOW="${_ci_esc}[33m"
    C_RED="${_ci_esc}[31m"
    C_BOLD="${_ci_esc}[1m"
    C_OFF="${_ci_esc}[0m"
}

# log LEVEL message...
# LEVEL is DEBUG, INFO, WARN or ERROR. Everything goes to the run log,
# INFO and above to syslog, WARN and above always to stderr.
log() {
    _log_level=$1
    shift
    _log_line="$(date '+%Y-%m-%d %H:%M:%S') [$_log_level] $*"

    if [ -n "$AU_LOG_FILE" ]; then
        printf '%s\n' "$_log_line" >>"$AU_LOG_FILE" 2>/dev/null
    fi

    if [ "$_log_level" = DEBUG ] && [ "$AU_VERBOSE" != 1 ]; then
        return 0
    fi

    if [ "$AU_VERBOSE" = 1 ] || [ "$_log_level" != INFO ]; then

        case "${AU_COLOR_ERR:-0}:$_log_level" in
        1:ERROR) printf '%s%s%s\n' "$C_RED" "$_log_line" "$C_OFF" >&2 ;;
        1:WARN) printf '%s%s%s\n' "$C_YELLOW" "$_log_line" "$C_OFF" >&2 ;;
        *) printf '%s\n' "$_log_line" >&2 ;;
        esac
    fi

    if [ "$AU_SYSLOG" = 1 ] && [ "$_log_level" != DEBUG ] && have logger; then

        case "$_log_level" in
        ERROR) _log_prio="err" ;;
        WARN) _log_prio="warning" ;;
        *) _log_prio="info" ;;
        esac

        logger -t autoupgrade -p "daemon.$_log_prio" -- "$*" 2>/dev/null
    fi

    return 0
}

# Log an error and exit with the generic failure code
die() {
    log ERROR "$*"
    exit "$AU_EXIT_FAIL"
}

# Abort unless running as root (the test suite sets AU_ALLOW_NONROOT)
require_root() {
    if [ "$AU_ALLOW_NONROOT" = 1 ]; then
        return 0
    fi

    if [ "$(id -u)" != 0 ]; then
        die "must be run as root"
    fi
}

# file_has_perm_bit FILE BIT...
# True if any of the given octal permission bits is set on FILE.
# One find test per bit, since -perm /MASK and +MASK are not portable.
file_has_perm_bit() {
    _fp_path=$1
    shift

    for _fp_bit in "$@"; do

        if [ -n "$(find "$_fp_path" -prune -perm "-$_fp_bit" 2>/dev/null)" ]; then
            return 0
        fi
    done

    return 1
}

# True if FILE can be trusted as root-run shell input:
# not group/world writable and, when we are root, owned by root. A symlink
# is judged by what it points to (its own mode is always 777)
file_is_trusted() {
    set -- "$1"

    if [ -L "$1" ]; then
        set -- "$(readlink -f -- "$1" 2>/dev/null)"

        if [ -z "$1" ] || [ ! -e "$1" ]; then
            return 1
        fi
    fi

    if file_has_perm_bit "$1" 020 002; then
        return 1
    fi

    if [ "$(id -u)" = 0 ] && [ -z "$(find "$1" -prune -user 0 2>/dev/null)" ]; then
        return 1
    fi

    return 0
}

# Defaults for every config key this build understands
config_defaults() {
    LOG_KEEP=30
    ROOT_MIN_MB=1024
    BOOT_MIN_MB=100
    LOG_MIN_MB=50
    SPACE_MARGIN_MB=200
    MIN_FREE_INODES=2000
    REBOOT_WINDOW="03:00-05:00"
    REBOOT="notify"
    REBOOT_DELAY_MIN=2
    CONFIRM_SERVICES=""
    TRIAL_BOOT="auto"
    XEN_SHUTDOWN="yes"
    XEN_DRIVER_DOMAINS=""
    XEN_SHUTDOWN_TIMEOUT=300
    XEN_SHUTDOWN_FAIL="abort"
    XEN_AUTO_DIR=""
    XEN_MANUAL_DOMAINS=""
    XEN_BACKEND_BROKER="yes"
    XEN_BACKEND_REBOOT="dom0"
    XEN_GUEST_KERNEL="auto"
    DOCKER_COMPOSE_DIRS=""
    DOCKER_LABEL=""
    DOCKER_IN_WINDOW="yes"
    DOCKER_HEALTH_TIMEOUT=120
    DOCKER_SETTLE=10
    DOCKER_PRUNE="yes"
    DOCKER_RESTORE="yes"
    THIRD_PARTY_REPOS="disable"
    PIKVM_CONFLICTS="ask"
    PIKVM_UPDATER="auto"
    BACKUP_PATHS=""
    BACKUP_EXTRA="/usr/local"
    HOLD_ALLOW=""
    SNAPSHOT="no"
    SNAPSHOT_DATASETS=""
    SNAPSHOT_KEEP=3
    SNAPSHOT_KEEP_DAYS=7
    FIREWALL_KEEP="yes"
    REPORT_ADDRESS="auto"
    SNAPSHOT_EXCLUDE="*swap*"
    WG_WATCH="no"
    WG_WATCH_INTERFACES=""
    WG_WATCH_STALE=180
    WG_WATCH_ACTION="both"
    WG_WATCH_NOTIFY="failed"
    SNAPSHOT_REQUIRED="yes"
    RESTART_SERVICES="yes"
    RESTART_DENY=""
    RESTART_ALLOW=""
    RESTART_SETTLE=5
    RESTART_FAIL_ACTION="report"
    REBOOT_IF_UPGRADED="musl libc6 glibc systemd"
    DISRUPTIVE_PKGS="auto"
    AUTOREMOVE="no"

    PROTECTED_PKGS="auto"
    MAX_REMOVALS=5
    LBU_COMMIT="auto"
    DISKLESS_XEN_HYPERVISOR="report"
    DISKLESS_KERNEL="yes"
    DISKLESS_STAGING="auto"
    DISKLESS_KEEP_SETS="3"
    DISKLESS_MODULE_PKGS=""
    FALLBACK="yes"
    FALLBACK_DIR="/boot/backup"
    INITRAMFS_FIX="yes"
    INITRAMFS_EXTRA_MODULES=""
    CRITICAL_MODULES=""

    IP_VERSION="auto"
    MAIL_TO=""
    MAIL_FROM=""
    MAIL_LEVEL="info"
    MAIL_TRANSPORT="auto"
    MAIL_HELO=""
    MAIL_MX_TLS="opportunistic"
    SMTP_URL="smtps://smtp.gmail.com:465"
    SMTP_USER=""
    SMTP_PASSWORD=""
    DOH_URL=""
    WEBHOOK_URL=""
    WEBHOOK_LEVEL="warning"
    WEBHOOK_HEADERS=""
    NOTIFY_NOOP="no"
    SPOOL_MAX_DAYS=7
}

# config_check_enum NAME VALUE ALLOWED... - die unless VALUE is allowed
config_check_enum() {
    _ce_name=$1
    _ce_value=$2
    shift 2

    for _ce_ok in "$@"; do

        if [ "$_ce_value" = "$_ce_ok" ]; then
            return 0
        fi
    done

    die "$_ce_name must be one of: $*, got '$_ce_value'"
}

# Validate the values that the rest of the code relies on
config_validate() {
    for _cv_key in LOG_KEEP ROOT_MIN_MB BOOT_MIN_MB LOG_MIN_MB SPOOL_MAX_DAYS SPACE_MARGIN_MB MIN_FREE_INODES MAX_REMOVALS REBOOT_DELAY_MIN RESTART_SETTLE \
        XEN_SHUTDOWN_TIMEOUT DOCKER_HEALTH_TIMEOUT DOCKER_SETTLE; do
        _cv_val=""
        eval "_cv_val=\${$_cv_key}"

        case "$_cv_val" in
        *[!0-9]* | '') die "$_cv_key must be a whole number, got '$_cv_val'" ;;
        esac
    done

    if [ -n "$REBOOT_WINDOW" ]; then
        time_in_window "$REBOOT_WINDOW" 0000

        if [ $? -eq 2 ]; then
            die "REBOOT_WINDOW must look like HH:MM-HH:MM (or always, or closed), got '$REBOOT_WINDOW'"
        fi
    fi

    for _cv_val in $BACKUP_PATHS; do

        case "$_cv_val" in
        /*/../* | /*/..) die "BACKUP_PATHS takes paths without .., got '$_cv_val'" ;;
        /?*) ;;
        *) die "BACKUP_PATHS takes absolute paths separated by spaces, got '$_cv_val'" ;;
        esac
    done

    # Each its own backup, and a word of a request through the gate: no
    # character a path there could not have
    for _cv_val in $BACKUP_EXTRA; do

        case "$_cv_val" in
        *[!A-Za-z0-9._@+/-]*) die "BACKUP_EXTRA takes paths of letters, digits and . _ @ + / - only, got '$_cv_val'" ;;
        */../* | */.. | */./* | */. | //*) die "BACKUP_EXTRA takes paths without . or .. or //, got '$_cv_val'" ;;
        / | /?*) ;;
        *) die "BACKUP_EXTRA takes absolute paths separated by spaces, got '$_cv_val'" ;;
        esac
    done

    config_check_enum MAIL_LEVEL "$MAIL_LEVEL" info notice warning critical
    config_check_enum WEBHOOK_LEVEL "$WEBHOOK_LEVEL" info notice warning critical
    config_check_enum IP_VERSION "$IP_VERSION" auto 4 6
    config_check_enum MAIL_TRANSPORT "$MAIL_TRANSPORT" auto mx submission sendmail
    config_check_enum MAIL_MX_TLS "$MAIL_MX_TLS" opportunistic verify none
    config_check_enum NOTIFY_NOOP "$NOTIFY_NOOP" yes no
    config_check_enum LBU_COMMIT "$LBU_COMMIT" auto yes no
    config_check_enum DISKLESS_XEN_HYPERVISOR "$DISKLESS_XEN_HYPERVISOR" report install
    config_check_enum INITRAMFS_FIX "$INITRAMFS_FIX" yes no
    config_check_enum FALLBACK "$FALLBACK" yes no
    config_check_enum DISKLESS_KERNEL "$DISKLESS_KERNEL" yes no
    case "$DISKLESS_STAGING" in
    auto | ram | media | /*) ;;
    *) die "DISKLESS_STAGING must be auto, ram, media or an absolute path, got '$DISKLESS_STAGING'" ;;
    esac
    config_check_enum DISKLESS_KEEP_SETS "$DISKLESS_KEEP_SETS" 1 2 3 4 5 6 7 8 9
    config_check_enum REBOOT "$REBOOT" auto notify never
    config_check_enum TRIAL_BOOT "$TRIAL_BOOT" auto no
    config_check_enum XEN_SHUTDOWN "$XEN_SHUTDOWN" yes no
    config_check_enum XEN_SHUTDOWN_FAIL "$XEN_SHUTDOWN_FAIL" abort continue
    config_check_enum XEN_BACKEND_BROKER "$XEN_BACKEND_BROKER" yes no
    config_check_enum XEN_BACKEND_REBOOT "$XEN_BACKEND_REBOOT" dom0 self never
    config_check_enum XEN_GUEST_KERNEL "$XEN_GUEST_KERNEL" auto decompress keep
    config_check_enum DOCKER_IN_WINDOW "$DOCKER_IN_WINDOW" yes no
    config_check_enum DOCKER_PRUNE "$DOCKER_PRUNE" yes no
    config_check_enum DOCKER_RESTORE "$DOCKER_RESTORE" yes report no
    config_check_enum AUTOREMOVE "$AUTOREMOVE" no yes purge
    config_check_enum THIRD_PARTY_REPOS "$THIRD_PARTY_REPOS" disable keep
    config_check_enum SNAPSHOT "$SNAPSHOT" no release
    config_check_enum SNAPSHOT_REQUIRED "$SNAPSHOT_REQUIRED" yes no

    case "$SNAPSHOT_KEEP" in
    '' | *[!0-9]* | 0) die "SNAPSHOT_KEEP must be a whole number above 0, got '$SNAPSHOT_KEEP'" ;;
    esac

    case "$SNAPSHOT_KEEP_DAYS" in
    '' | *[!0-9]*) die "SNAPSHOT_KEEP_DAYS must be a whole number (0: none kept for their age), got '$SNAPSHOT_KEEP_DAYS'" ;;
    esac

    config_check_enum FIREWALL_KEEP "$FIREWALL_KEEP" yes report

    config_check_enum WG_WATCH "$WG_WATCH" yes no
    config_check_enum WG_WATCH_ACTION "$WG_WATCH_ACTION" both rebind restart
    config_check_enum WG_WATCH_NOTIFY "$WG_WATCH_NOTIFY" failed always no

    case "$WG_WATCH_STALE" in
    '' | *[!0-9]*) die "WG_WATCH_STALE takes seconds (180), got '$WG_WATCH_STALE'" ;;
    esac

    if [ "$WG_WATCH_STALE" -lt 150 ]; then
        die "WG_WATCH_STALE below 150 would call a tunnel stuck between two handshakes (they are two minutes apart), got '$WG_WATCH_STALE'"
    fi

    case "$WG_WATCH_INTERFACES" in
    *[!A-Za-z0-9_.\ -]*) die "WG_WATCH_INTERFACES takes interface names separated by spaces, got '$WG_WATCH_INTERFACES'" ;;
    esac

    case "$SNAPSHOT_EXCLUDE" in
    *[!A-Za-z0-9._*?/:+\ -]*) die "SNAPSHOT_EXCLUDE takes patterns for dataset names separated by spaces (*swap*), got '$SNAPSHOT_EXCLUDE'" ;;
    esac

    for _cv_val in $SNAPSHOT_DATASETS; do

        case "$_cv_val" in
        /* | */ | *@* | *//*) die "SNAPSHOT_DATASETS takes ZFS datasets (pool/data) separated by spaces, got '$_cv_val'" ;;
        esac
    done
    config_check_enum PIKVM_CONFLICTS "$PIKVM_CONFLICTS" ask remove
    config_check_enum PIKVM_UPDATER "$PIKVM_UPDATER" auto pacman
    config_check_enum RESTART_SERVICES "$RESTART_SERVICES" yes report no
    config_check_enum RESTART_FAIL_ACTION "$RESTART_FAIL_ACTION" report reboot
}

# Load the optional secrets file (SMTP_PASSWORD, webhook tokens). It must
# be readable by root only.
secrets_load() {
    if [ ! -f "$AU_SECRETS" ]; then
        return 0
    fi

    if ! file_is_trusted "$AU_SECRETS" || file_has_perm_bit "$AU_SECRETS" 040 004; then
        die "secrets $AU_SECRETS must be owned by root with mode 600"
    fi

    case "$AU_SECRETS" in
    */*) ;;
    *) AU_SECRETS="./$AU_SECRETS" ;;
    esac

    # shellcheck source=/dev/null
    . "$AU_SECRETS" || die "cannot load secrets $AU_SECRETS"
}

# Load the config file on top of the defaults
config_load() {
    config_defaults

    if [ ! -f "$AU_CONFIG" ]; then

        if [ "$AU_CONFIG_EXPLICIT" = 1 ]; then
            die "config file not found: $AU_CONFIG"
        fi

        log DEBUG "no config file at $AU_CONFIG, using defaults"
        config_validate
        return 0
    fi

    if ! file_is_trusted "$AU_CONFIG"; then
        die "config $AU_CONFIG must be owned by root and not group/world writable"
    fi

    # A name without a slash would be searched in PATH by the dot command
    case "$AU_CONFIG" in
    */*) ;;
    *) AU_CONFIG="./$AU_CONFIG" ;;
    esac

    # shellcheck source=/dev/null
    . "$AU_CONFIG" || die "cannot load config $AU_CONFIG"

    config_validate
}

# dirs_private DIR... - readable by root only: logs, spooled mails, the
# release-upgrade backups (with /etc/apt/auth.conf) live there. Only the
# directories; a global umask would also reach files the package managers'
# scripts create (a CA bundle others must read)
dirs_private() {
    for _dp_dir in "$@"; do
        chmod 700 "$_dp_dir" 2>/dev/null || true
    done
}

# Create state and log directories. On a read-only root (PiKVM) fall back
# to the run directory so that --check works without remounting.
dirs_init() {
    _di_bad=""

    for _di_dir in "$AU_STATE_DIR/state" "$AU_STATE_DIR/spool" "$AU_LOG_DIR"; do

        if mkdir -p "$_di_dir" 2>/dev/null && [ -w "$_di_dir" ]; then
            continue
        fi

        # Report the top directory once, not each of its subdirectories
        _di_name=${_di_dir%/state}
        _di_name=${_di_name%/spool}

        case " $_di_bad " in
        *" $_di_name "*) ;;
        *) _di_bad="$_di_bad $_di_name" ;;
        esac
    done

    if [ -z "$_di_bad" ]; then
        dirs_private "$AU_STATE_DIR" "$AU_LOG_DIR"
        return 0
    fi

    # State and logs move together, so --status finds both in one place
    AU_STATE_DIR="$AU_RUN_DIR"
    AU_LOG_DIR="$AU_RUN_DIR/log"
    mkdir -p "$AU_STATE_DIR/state" "$AU_STATE_DIR/spool" "$AU_LOG_DIR" ||
        die "cannot create$_di_bad or the fallback $AU_RUN_DIR"
    dirs_private "$AU_STATE_DIR" "$AU_LOG_DIR"
    log WARN "not writable:$_di_bad - state and logs go to $AU_RUN_DIR (lost at reboot)"
}

# Read-only modes: use the /run fallback when dirs_init chose it. The
# decision follows the state directory, as on PiKVM /var/log is a writable
# tmpfs while /var/lib is read-only, so an empty log directory can exist.
dirs_select_existing() {
    if [ ! -d "$AU_STATE_DIR/state" ] && [ -d "$AU_RUN_DIR/state" ]; then
        AU_STATE_DIR="$AU_RUN_DIR"
        AU_LOG_DIR="$AU_RUN_DIR/log"
        AU_DIRS_FALLBACK=1
    fi
}

# Start the per run log file and prune old ones
log_init() {
    AU_LOG_FILE="$AU_LOG_DIR/$AU_RUN_ID.log"
    : >"$AU_LOG_FILE" || die "cannot write $AU_LOG_FILE"
    log_prune
}

# Keep the LOG_KEEP newest run logs. Names start with a timestamp, so the
# glob order is the age order.
log_prune() {
    set -- "$AU_LOG_DIR"/*.log

    while [ $# -gt "$LOG_KEEP" ]; do
        rm -f -- "$1"
        shift
    done
}

# Take the run lock on file descriptor 9 or exit with AU_EXIT_LOCKED.
# Note: services restarted by this script must be started with 9>&- so
# that they do not inherit the lock.
lock_acquire() {
    have flock || die "flock not found (util-linux or busybox)"
    _la_dir=$(dirname -- "$AU_LOCK_FILE")

    if [ ! -w "$_la_dir" ]; then
        die "cannot create lock file in $_la_dir"
    fi

    exec 9>"$AU_LOCK_FILE"

    if ! flock -n 9; then
        log WARN "another autoupgrade run holds $AU_LOCK_FILE"
        exit "$AU_EXIT_LOCKED"
    fi
}

# True if another process holds the run lock
lock_is_held() {
    if [ ! -e "$AU_LOCK_FILE" ] || ! have flock; then
        return 1
    fi

    if flock -n "$AU_LOCK_FILE" true 2>/dev/null; then
        return 1
    fi

    return 0
}

# bg_stop PID FILE - end a background subshell of this shell that writes
# FILE once it has let go of this shell's traps (trap - ..., then : >FILE).
# A signal that comes before that would run the traps of this shell in the
# subshell (the cleanup of the run), or be lost and the wait below would
# never end: both seen when the work in between took a few milliseconds.
# So the file is waited for first, a moment at most
bg_stop() {
    _bs_n=0

    while [ ! -e "$2" ] && [ "$_bs_n" -lt 20000 ]; do
        _bs_n=$((_bs_n + 1))
    done

    _bs_n=0

    while [ ! -e "$2" ] && [ "$_bs_n" -lt 5 ]; do
        sleep 1
        _bs_n=$((_bs_n + 1))
    done

    kill "$1" 2>/dev/null || true
    wait "$1" 2>/dev/null || true
    rm -f -- "$2"
}

# cleanup_add COMMAND - run COMMAND (eval) when the script exits, newest
# first. Used to remount read-only filesystems back.
cleanup_add() {
    AU_CLEANUP_CMDS="$1
${AU_CLEANUP_CMDS:-}"
}

# Run and forget the registered cleanup commands
cleanup_run() {
    _cr_cmds=${AU_CLEANUP_CMDS:-}
    AU_CLEANUP_CMDS=""

    printf '%s\n' "$_cr_cmds" | while IFS= read -r _cr_cmd; do

        if [ -n "$_cr_cmd" ]; then
            eval "$_cr_cmd" || log WARN "cleanup failed: $_cr_cmd"
        fi
    done
}

# file_replace NEW FILE - NEW in place of FILE on media that may lose power
# (vfat has no journal): NEW on disk before the rename, the old FILE kept as
# FILE.autoupgrade-bak
file_replace() {
    sync

    if [ -f "$2" ]; then
        cp -p -- "$2" "$2.autoupgrade-bak" || return 1
    fi

    mv -f -- "$1" "$2" || return 1
    sync
}

# Current boot id, used to notice that a reboot happened
boot_id() {
    cat "$AU_ROOT/proc/sys/kernel/random/boot_id" 2>/dev/null || echo unknown
}

# state_set KEY VALUE - persistent key/value state, written atomically
state_set() {
    printf '%s\n' "$2" >"$AU_STATE_DIR/state/$1.tmp" &&
        mv -f -- "$AU_STATE_DIR/state/$1.tmp" "$AU_STATE_DIR/state/$1"
}

# state_get KEY - print the value, fail if the key does not exist
state_get() {
    if [ ! -f "$AU_STATE_DIR/state/$1" ]; then
        return 1
    fi

    cat -- "$AU_STATE_DIR/state/$1"
}

# state_clear KEY
state_clear() {
    rm -f -- "$AU_STATE_DIR/state/$1"
}

# words_line - join stdin lines with single spaces, no trailing space
words_line() {
    tr '\n' ' ' | sed 's/ *$//'
}

# The address a host is told apart by in its reports, after its name (hosts
# of the same name: guests on several dom0s, several sites): REPORT_ADDRESS,
# or for auto the source address of the default route (IPv4, else IPv6),
# else the first address that is not loopback or link-local. Nothing for no,
# or where none is found. Only what an address or a name has (it goes into
# the subject of a mail)
host_address() {
    case "${REPORT_ADDRESS:-auto}" in
    no) return 0 ;;
    auto) ;;
    *)
        printf '%s\n' "$REPORT_ADDRESS" | tr -cd 'A-Za-z0-9._:-'
        echo
        return 0
        ;;
    esac

    # The tests say what the host has
    if [ -n "${AU_TEST_ADDRESS+set}" ]; then
        printf '%s\n' "$AU_TEST_ADDRESS"
        return 0
    fi

    if ! have ip; then
        return 0
    fi

    _ha=$(ip -4 route get 192.0.2.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)

    if [ -z "$_ha" ]; then
        _ha=$(ip -6 route get 2001:db8::1 2>/dev/null | sed -n 's/.* src \([0-9a-fA-F:]*\).*/\1/p' | head -n 1)
    fi

    if [ -z "$_ha" ]; then
        _ha=$(ip -o addr show 2>/dev/null |
            awk '($3 == "inet" && $4 !~ /^127\./) || ($3 == "inet6" && $4 !~ /^(::1\/|fe80)/) { sub(/\/.*/, "", $4); print $4; exit }')
    fi

    printf '%s\n' "$_ha"
}

# The host in a report: its name, with its address in brackets
host_ident() {
    _hi_addr=$(host_address)
    printf '%s%s\n' "$(uname -n)" "${_hi_addr:+ ($_hi_addr)}"
}

# pkg_in_list NAME LIST - true if NAME matches one of the shell patterns in
# the space separated LIST (docker-ce, linux-*, ...)
pkg_in_list() {
    _pl_hit=1

    # Splitting LIST must not expand its patterns to file names (docker*
    # would become docker-compose.yml from the current directory)
    case $- in
    *f*) _pl_noglob=1 ;;
    *)
        _pl_noglob=0
        set -f
        ;;
    esac

    for _pl_pat in $2; do

        # The pattern is unquoted on purpose so that globs match
        # shellcheck disable=SC2254
        case "$1" in
        $_pl_pat)
            _pl_hit=0
            break
            ;;
        esac
    done

    if [ "$_pl_noglob" = 0 ]; then
        set +f
    fi

    return "$_pl_hit"
}

# time_hhmm TIME [end] - a time as HHMM digits; H:MM and HH:MM are both
# fine, 24:00 only as the end of a window. Returns 1 for anything else
time_hhmm() {
    case "$1" in
    [0-9]:[0-5][0-9]) _th="0$1" ;;
    [0-2][0-9]:[0-5][0-9]) _th=$1 ;;
    *) return 1 ;;
    esac

    _th=$(printf '%s' "$_th" | tr -d ':')

    # A leading 1 keeps values like 0900 from being read as octal
    _th_n=$((1$_th - 10000))

    if [ "$_th_n" -gt 2359 ] && { [ "${2:-}" != end ] || [ "$_th_n" != 2400 ]; }; then
        return 1
    fi

    if [ $((_th_n % 100)) -gt 59 ]; then
        return 1
    fi

    printf '%s' "$_th"
}

# time_in_window "HH:MM-HH:MM" [HHMM]
# 0 inside the window, 1 outside, 2 for a malformed window. Empty, "always"
# and 00:00-24:00 are always open; H:MM works as well as HH:MM, and the
# window may wrap around midnight (22:00-02:00)
time_in_window() {

    case "$1" in
    '' | always) return 0 ;;
    closed | off) return 1 ;;
    *-*) ;;
    *) return 2 ;;
    esac

    if ! _tw_start=$(time_hhmm "${1%%-*}") || ! _tw_end=$(time_hhmm "${1#*-}" end); then
        return 2
    fi

    # AU_NOW_HHMM fixes the clock for the test suite
    _tw_now=${2:-${AU_NOW_HHMM:-$(date +%H%M)}}
    _tw_now=$((1$_tw_now - 10000))
    _tw_start=$((1$_tw_start - 10000))
    _tw_end=$((1$_tw_end - 10000))

    if [ "$_tw_start" -le "$_tw_end" ]; then

        if [ "$_tw_now" -ge "$_tw_start" ] && [ "$_tw_now" -lt "$_tw_end" ]; then
            return 0
        fi

        return 1
    fi

    if [ "$_tw_now" -ge "$_tw_start" ] || [ "$_tw_now" -lt "$_tw_end" ]; then
        return 0
    fi

    return 1
}

# window_closed - true when REBOOT_WINDOW says the window is never open
# (closed; off means the same): what waits for the window is then done by
# a run with --reboot-if-needed only
window_closed() {
    case "$REBOOT_WINDOW" in
    closed | off) return 0 ;;
    esac

    return 1
}

# window_until - what a package or a reboot that waits for the reboot
# window waits for, in the words of a message
window_until() {
    if window_closed; then
        printf 'a run with --reboot-if-needed (REBOOT_WINDOW is closed)'
        return 0
    fi

    printf 'the %s window' "$REBOOT_WINDOW"
}
