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

# Print the apt source files that enable an enterprise repository.
# One-line .list entries count when not commented out; deb822 .sources
# files count unless they carry "Enabled: no".
proxmox_enterprise_sources() {
    for _xe_file in "$AU_ROOT"/etc/apt/sources.list "$AU_ROOT"/etc/apt/sources.list.d/*.list; do

        if [ -f "$_xe_file" ] &&
            grep -Eq '^[[:space:]]*deb[[:space:]].*enterprise\.proxmox\.com' "$_xe_file"; then
            printf '%s\n' "${_xe_file#"$AU_ROOT"}"
        fi
    done

    for _xe_file in "$AU_ROOT"/etc/apt/sources.list.d/*.sources; do

        if [ ! -f "$_xe_file" ] || ! grep -q 'enterprise\.proxmox\.com' "$_xe_file"; then
            continue
        fi

        if grep -Eiq '^[[:space:]]*Enabled:[[:space:]]*(no|false)' "$_xe_file"; then
            continue
        fi

        printf '%s\n' "${_xe_file#"$AU_ROOT"}"
    done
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

    _xc_vms=$(proxmox_count_running qm list)
    _xc_cts=$(proxmox_count_running pct list)
    check_item info "running guests: $_xc_vms VM(s), $_xc_cts container(s)"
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
