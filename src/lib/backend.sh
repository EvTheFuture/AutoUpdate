#!/bin/sh
# backend.sh - platform detection and dispatch to the backend functions
#
# Every backend implements functions named <prefix>_<name>. The main code
# calls them through "be <name>". AU_BACKEND_PREFIXES lists the prefixes to
# try in order, so alpine-diskless can override single alpine functions.

# os_release_get KEY - value of KEY from /etc/os-release, unquoted
os_release_get() {
    sed -n "s/^$1=//p" "$AU_ROOT/etc/os-release" | head -n 1 | tr -d "\"'"
}

# mount_fstype MOUNTPOINT - filesystem type, empty if not mounted.
# The last entry wins, as later mounts shadow earlier ones.
mount_fstype() {
    awk -v m="$1" '$2 == m { t = $3 } END { if (t != "") print t }' "$AU_ROOT/proc/mounts"
}

# The mount point a PATH is on: the longest mount point that contains it
mount_point_of() {
    awk -v p="$1" '
        $2 == "/" || p == $2 || index(p, $2 "/") == 1 {
            if (length($2) > length(best))
                best = $2
        }
        END { print best }
    ' "$AU_ROOT/proc/mounts"
}

# True if something is mounted on MOUNTPOINT
mount_is_mounted() {
    [ -n "$(mount_fstype "$1")" ]
}

# Set AU_BACKEND, AU_BACKEND_PREFIXES and the AU_OS_* variables, or die on
# unsupported systems
backend_detect() {
    AU_ALPINE_MEDIA=""

    if [ ! -r "$AU_ROOT/etc/os-release" ]; then
        die "cannot read $AU_ROOT/etc/os-release"
    fi

    AU_OS_ID=$(os_release_get ID)
    AU_OS_ID_LIKE=$(os_release_get ID_LIKE)
    AU_OS_CODENAME=$(os_release_get VERSION_CODENAME)

    # PiKVM OS is Arch Linux ARM with kvmd, check it before the distro ID
    if [ -d "$AU_ROOT/etc/kvmd" ] && [ -x "$AU_ROOT/usr/bin/kvmd" ]; then
        AU_BACKEND="pikvm"
        AU_BACKEND_PREFIXES="pikvm"
        return 0
    fi

    case "$AU_OS_ID" in
    alpine)
        alpine_detect_mode
        ;;
    debian)

        # 64 bit Raspberry Pi OS also says ID=debian
        if [ -e "$AU_ROOT/etc/rpi-issue" ]; then
            die "Raspberry Pi OS is not supported"
        fi

        # Proxmox VE keeps the plain Debian os-release
        if [ -x "$AU_ROOT/usr/bin/pveversion" ]; then
            AU_BACKEND="proxmox"
            AU_BACKEND_PREFIXES="proxmox debian"
            return 0
        fi

        AU_BACKEND="debian"
        AU_BACKEND_PREFIXES="debian"
        ;;
    ubuntu)
        # Debian's apt and systemd, Ubuntu's own release upgrade
        AU_BACKEND="ubuntu"
        AU_BACKEND_PREFIXES="ubuntu debian"
        ;;
    *)

        case " $AU_OS_ID_LIKE " in
        *" debian "*) die "Debian derivative '$AU_OS_ID' is not supported, only Debian and Ubuntu" ;;
        esac

        die "unsupported distribution: '$AU_OS_ID'"
        ;;
    esac
}

# Packages whose upgrade itself restarts something users notice (all
# containers, the remote console). Held back outside the reboot window.
disruptive_list() {
    if [ "$DISRUPTIVE_PKGS" != auto ]; then
        printf '%s\n' "$DISRUPTIVE_PKGS"
    elif be_has disruptive_default; then
        be disruptive_default
    fi
}

# be_fn NAME - print the function implementing NAME for this backend
be_fn() {
    for _bf_prefix in $AU_BACKEND_PREFIXES; do

        if command -v "${_bf_prefix}_$1" >/dev/null 2>&1; then
            printf '%s\n' "${_bf_prefix}_$1"
            return 0
        fi
    done

    return 1
}

# True if this backend implements NAME
be_has() {
    be_fn "$1" >/dev/null
}

# be NAME [args...] - call the backend function NAME. The run lock (fd 9)
# is closed for it: what it starts (package managers, their scripts, the
# daemons those restart) must not inherit the lock and keep it after the
# run. The shell keeps its own saved copy, so the lock stays held
be() {
    _be_name=$1
    shift
    _be_fn=$(be_fn "$_be_name") || die "backend $AU_BACKEND does not implement '$_be_name'"
    "$_be_fn" "$@" 9>&-
}
