#!/bin/sh
# proxmox.sh - Proxmox VE backend
#
# Proxmox VE is Debian with extra repositories, its own kernels and
# proxmox-boot-tool. AU_BACKEND_PREFIXES is "proxmox debian", so every
# function not defined here falls back to the Debian backend.

# One line description of the installed release
proxmox_release() {
    _xr_pve=$(pveversion 2>/dev/null | sed -n 's|^pve-manager/\([^/]*\)/.*|\1|p')
    printf 'Proxmox VE %s on %s\n' "${_xr_pve:-unknown}" "$(debian_release)"
}

# proxmox_sources_matching ERE - print the apt source files that enable a
# repository whose line or URI matches ERE. One-line .list entries count
# when not commented out; deb822 .sources files count unless they carry
# "Enabled: no".
proxmox_sources_matching() {
    for _xs_file in "$AU_ROOT"/etc/apt/sources.list "$AU_ROOT"/etc/apt/sources.list.d/*.list; do

        if [ -f "$_xs_file" ] &&
            grep -Eq "^[[:space:]]*deb[[:space:]].*$1" "$_xs_file"; then
            printf '%s\n' "${_xs_file#"$AU_ROOT"}"
        fi
    done

    for _xs_file in "$AU_ROOT"/etc/apt/sources.list.d/*.sources; do

        if [ ! -f "$_xs_file" ] || ! grep -Eq "^[[:space:]]*URIs:.*$1" "$_xs_file"; then
            continue
        fi

        if grep -Eiq '^[[:space:]]*Enabled:[[:space:]]*(no|false)' "$_xs_file"; then
            continue
        fi

        printf '%s\n' "${_xs_file#"$AU_ROOT"}"
    done
}

# Source files enabling any enterprise repository (PVE or Ceph)
proxmox_enterprise_sources() {
    proxmox_sources_matching 'enterprise\.proxmox\.com'
}

# Source files enabling a Proxmox VE repository of any kind
proxmox_pve_sources() {
    proxmox_sources_matching '(download|enterprise)\.proxmox\.com/debian/pve'
}

# Major Proxmox VE version, empty if unknown
proxmox_major() {
    pveversion 2>/dev/null | sed -n 's|^pve-manager/\([0-9][0-9]*\)\..*|\1|p'
}

# End of life date (YYYYMMDD) of a Proxmox VE major version, empty when not
# announced. Source: Proxmox VE FAQ support table; extend it when Proxmox
# announces the end of life of the next major version.
proxmox_eol_date() {
    case "$1" in
    7) echo 20240731 ;;
    8) echo 20260831 ;;
    esac
}

# Subscription status as reported by pvesubscription (active, notfound, ...)
proxmox_subscription_status() {
    pvesubscription get 2>/dev/null | sed -n 's/^status:[[:space:]]*//p' | head -n 1
}

# Debian checks plus the enterprise repository trap: without an active
# subscription apt update fails with 401 Unauthorized
proxmox_health() {
    _xh_rc=0

    if ! _xh_out=$(debian_health); then
        printf '%s\n' "$_xh_out"
        _xh_rc=1
    fi

    _xh_sources=$(proxmox_enterprise_sources)

    if [ -n "$_xh_sources" ]; then
        _xh_sub=$(proxmox_subscription_status)

        if [ "$_xh_sub" != active ]; then
            printf 'enterprise repository enabled without an active subscription (%s):\n' "${_xh_sub:-unknown}"
            printf '%s\n' "$_xh_sources" | sed 's/^/  /'
            printf 'disable it or add the pve-no-subscription repository\n'
            _xh_rc=1
        fi
    fi

    return "$_xh_rc"
}

# Count guests in state "running" from qm list / pct list output
proxmox_count_running() {
    "$@" 2>/dev/null | awk 'NR > 1 && / running( |$)/ { n++ } END { print n + 0 }'
}

# Extra --check items: boot tool and running guests
proxmox_check_extra() {
    if [ -s "$AU_ROOT/etc/kernel/proxmox-boot-uuids" ]; then

        if proxmox-boot-tool status >/dev/null 2>&1; then
            _xc_esps=$(grep -c . "$AU_ROOT/etc/kernel/proxmox-boot-uuids")
            check_item ok "proxmox-boot-tool manages $_xc_esps ESP(s)"
        else
            check_item fail "proxmox-boot-tool status failed, ESPs may be out of sync"
        fi
    else
        check_item info "boot not managed by proxmox-boot-tool (plain GRUB)"
    fi

    if [ -z "$(proxmox_pve_sources)" ]; then
        check_item warn "no Proxmox VE repository enabled: kernel, pve-manager and QEMU get no updates"
    fi

    _xc_major=$(proxmox_major)
    _xc_eol=$(proxmox_eol_date "$_xc_major")

    if [ -n "$_xc_eol" ] && [ "$(date +%Y%m%d)" -gt "$_xc_eol" ]; then
        _xc_eol_txt=$(printf '%s' "$_xc_eol" | sed 's/\(....\)\(..\)\(..\)/\1-\2-\3/')
        check_item warn "Proxmox VE $_xc_major reached end of life on $_xc_eol_txt, upgrade by hand (pve${_xc_major}to$((_xc_major + 1)))"
    fi

    _xc_vms=$(proxmox_count_running qm list)
    _xc_cts=$(proxmox_count_running pct list)
    check_item info "running guests: $_xc_vms VM(s), $_xc_cts container(s)"
}

# Packages whose removal must stop an upgrade
proxmox_protected_default() {
    echo "proxmox-ve pve-manager pve-cluster qemu-server openssh-server systemd apt dpkg"
}

# proxmox_trial_boot_arm KVER - keep the running kernel as the default and
# boot KVER once; a reset before the post-boot confirmation (panic, hang
# plus a reset from the console) comes back on the running kernel
proxmox_trial_boot_arm() {
    have proxmox-boot-tool || return 1
    proxmox-boot-tool kernel pin "$(kernel_running)" >>"$AU_LOG_FILE" 2>&1 &&
        proxmox-boot-tool kernel pin "$1" --next-boot >>"$AU_LOG_FILE" 2>&1
}

# After BOOT OK: drop the pin, the newest kernel is the default again
proxmox_trial_boot_confirm() {
    proxmox-boot-tool kernel unpin >>"$AU_LOG_FILE" 2>&1
}

# True if this package is part of the boot loader chain
proxmox_is_bootloader_pkg() {
    case "$1" in
    proxmox-grub) return 0 ;;
    esac

    debian_is_bootloader_pkg "$1"
}

# True if a change of this package changes the kernel set. Proxmox kernels
# ship the ZFS module, so zfs-initramfs and zfsutils-linux count as well.
# proxmox-kernel-* also covers proxmox-kernel-helper (proxmox-boot-tool).
proxmox_is_kernel_pkg() {
    case "$1" in
    proxmox-kernel-* | pve-kernel-* | proxmox-default-kernel) return 0 ;;
    pve-firmware | zfs-initramfs | zfsutils-linux) return 0 ;;
    esac

    debian_is_kernel_pkg "$1"
}
