#!/bin/sh
# debian.sh - Debian backend: apt + systemd

# One line description of the installed release
debian_release() {
    _dr_version=$(cat "$AU_ROOT/etc/debian_version" 2>/dev/null)
    printf 'Debian %s (%s)\n' "${_dr_version:-unknown}" "${AU_OS_CODENAME:-no codename}"
}

# Refresh the package lists. Error-Mode=any makes failed downloads fatal
# instead of a warning with exit code 0.
debian_refresh() {
    LC_ALL=C apt-get update -q -o APT::Update::Error-Mode=any >>"$AU_LOG_FILE" 2>&1
}

# Package manager sanity checks, problems on stdout
debian_health() {
    _dh_rc=0
    _dh_audit=$(LC_ALL=C dpkg --audit 2>&1)

    if [ -n "$_dh_audit" ]; then
        printf 'dpkg --audit reports problems:\n%s\n' "$_dh_audit"
        _dh_rc=1
    fi

    if ! _dh_check=$(LC_ALL=C apt-get check -q 2>&1); then
        printf 'apt-get check failed:\n%s\n' "$_dh_check"
        _dh_rc=1
    fi

    return "$_dh_rc"
}

# Turn "apt-get -s full-upgrade" output into plan lines:
# action<TAB>name<TAB>old<TAB>new
debian_parse_simulate() {
    awk -v OFS='\t' '
        $1 == "Inst" && $3 ~ /^\[/ {
            old = $3
            new = $4
            gsub(/\[|\]/, "", old)
            gsub(/[()]/, "", new)
            print "upgrade", $2, old, new
            next
        }

        $1 == "Inst" {
            new = $3
            gsub(/[()]/, "", new)
            print "install", $2, "-", new
            next
        }

        $1 == "Remv" || $1 == "Purg" {
            old = $3
            gsub(/\[|\]/, "", old)
            print "remove", $2, old, "-"
        }
    '
}

# Print the pending changes as plan lines
debian_plan() {
    if ! _dp_out=$(LC_ALL=C apt-get -s -o Debug::NoLocking=1 full-upgrade 2>&1); then
        log ERROR "apt-get -s full-upgrade failed: $_dp_out"
        return 1
    fi

    printf '%s\n' "$_dp_out" | debian_parse_simulate
}

# Upgrading these restarts the Docker daemon and with it every container
debian_disruptive_default() {
    echo "docker-ce containerd.io"
}

# True if this package is part of the boot loader chain
debian_is_bootloader_pkg() {
    case "$1" in
    grub-* | grub2-common | shim-* | systemd-boot*) return 0 ;;
    esac

    return 1
}

# True if a change of this package changes the kernel set
debian_is_kernel_pkg() {
    case "$1" in
    linux-image-* | initramfs-tools*) return 0 ;;
    xen-hypervisor-* | firmware-* | *-microcode | *-dkms) return 0 ;;
    esac

    return 1
}
