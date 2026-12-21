#!/bin/sh
# zbm.sh - a system that ZFSBootMenu boots
#
# ZFSBootMenu boots a kernel from /boot of the root filesystem. Of the
# kernels it finds there (each with its initramfs) it takes the last one
# in version order, or the last one whose path matches the property
# org.zfsbootmenu:kernel, a regular expression. The saved previous kernel
# of an Alpine system, vmlinuz-<flavor>-lkg, comes after vmlinuz-<flavor>
# in that order: with nothing said ZFSBootMenu boots the saved one at
# every boot, and a new kernel is never started. So the property is set
# to the regular kernel, closed at its end ("/vmlinuz-lts$"). The saved
# one stays in ZFSBootMenu's list of kernels, to pick by hand.

# zbm_root - the ZFS filesystem mounted as /, nothing when / is not ZFS
zbm_root() {
    awk '$2 == "/" && $3 == "zfs" { fs = $1 } END { if (fs != "") print fs }' "$AU_ROOT/proc/mounts" 2>/dev/null
}

# zbm_prop NAME [COLUMN] - a property of the root filesystem ("-": not
# set), or with COLUMN source where it was set
zbm_prop() {
    zfs get -H -o "${2:-value}" "$1" "$(zbm_root)" 2>/dev/null
}

# zbm_active - true on a system that ZFSBootMenu boots: / is ZFS, and a
# property of ZFSBootMenu is set for it or its files are on the EFI
# partition
zbm_active() {
    if [ -z "$(zbm_root)" ] || ! have zfs; then
        return 1
    fi

    for _za in org.zfsbootmenu:commandline org.zfsbootmenu:kernel org.zfsbootmenu:active; do
        _za_v=$(zbm_prop "$_za")

        if [ -n "$_za_v" ] && [ "$_za_v" != "-" ]; then
            return 0
        fi
    done

    for _za in "$AU_ROOT"/boot/efi/EFI/zbm "$AU_ROOT"/boot/efi/EFI/*/vmlinuz-bootmenu \
        "$AU_ROOT"/boot/efi/EFI/*/*/vmlinuz-bootmenu "$AU_ROOT"/boot/efi/EFI/*/zfsbootmenu*; do

        if [ -e "$_za" ]; then
            return 0
        fi
    done

    return 1
}

# zbm_kernel - the regular kernel as ZFSBootMenu sees it: /boot/vmlinuz-lts
zbm_kernel() {
    _zk=$(be kernel_image 2>/dev/null)

    if [ -n "$_zk" ]; then
        printf '%s\n' "${_zk#"$AU_ROOT"}"
    fi
}

# zbm_saved - true when the saved previous kernel is one ZFSBootMenu can
# boot: its kernel file with its initramfs
zbm_saved() {
    [ -f "$AU_ROOT$(zbm_kernel)-lkg" ] && [ -f "$(be initramfs_file 2>/dev/null)-lkg" ]
}

# zbm_want - the value of org.zfsbootmenu:kernel that names the regular
# kernel and no other: its file name from the "/" before it, closed at
# the end, with what means something in a regular expression escaped
zbm_want() {
    _zw=$(zbm_kernel)
    printf '/%s$\n' "$(printf '%s' "${_zw##*/}" | sed 's/[][\\.*^$+?(){}|]/\\&/g')"
}

# zbm_boots - which of the two ZFSBootMenu boots with the property as it
# is now: "regular" or "saved". The saved one is the later of the two in
# its order, so it is taken when the property is not set, matches it, or
# matches neither
zbm_boots() {
    _zb_cur=$(zbm_prop org.zfsbootmenu:kernel)
    _zb_k=$(zbm_kernel)

    if [ -z "$_zb_cur" ] || [ "$_zb_cur" = "-" ]; then
        echo saved
    elif printf '%s\n' "$_zb_k-lkg" | grep -Eq -- "$_zb_cur" 2>/dev/null; then
        echo saved
    elif printf '%s\n' "$_zb_k" | grep -Eq -- "$_zb_cur" 2>/dev/null; then
        echo regular
    else
        echo saved
    fi
}

# zbm_applies - true where this matters: an installed Alpine that
# ZFSBootMenu boots, with a saved previous kernel next to the regular one
zbm_applies() {
    [ "$AU_BACKEND" = alpine-sys ] && zbm_active && [ -n "$(zbm_kernel)" ] && zbm_saved
}

# zbm_pin - make ZFSBootMenu boot the regular kernel: set
# org.zfsbootmenu:kernel on the root filesystem, unless it is right
# already or holds a value that somebody else set (zbm_check says what
# that one leads to). A value set here before is replaced (another
# kernel flavor)
zbm_pin() {
    if ! zbm_applies; then
        return 0
    fi

    _zp_want=$(zbm_want)
    _zp_cur=$(zbm_prop org.zfsbootmenu:kernel)

    if [ "$_zp_cur" = "$_zp_want" ]; then
        return 0
    fi

    if [ -n "$_zp_cur" ] && [ "$_zp_cur" != "-" ] && [ "$_zp_cur" != "$(state_get zbm_kernel 2>/dev/null)" ]; then
        return 0
    fi

    if zfs set "org.zfsbootmenu:kernel=$_zp_want" "$(zbm_root)" 2>/dev/null; then
        state_set zbm_kernel "$_zp_want"
        check_item ok "ZFSBootMenu: org.zfsbootmenu:kernel=$_zp_want set on $(zbm_root), so it boots $(zbm_kernel) (with nothing set it takes the last kernel in its order, which is the saved previous one, $(zbm_kernel)-lkg)"
    else
        check_item warn "ZFSBootMenu: org.zfsbootmenu:kernel could not be set on $(zbm_root): it boots the saved previous kernel $(zbm_kernel)-lkg, not $(zbm_kernel) (zfs set org.zfsbootmenu:kernel='$_zp_want' $(zbm_root))"
    fi
}

# zbm_check - for the checks: which kernel ZFSBootMenu boots, and a
# warning when that is the saved previous one
zbm_check() {
    if ! zbm_applies; then
        return 0
    fi

    _zc_cur=$(zbm_prop org.zfsbootmenu:kernel)

    if [ "$(zbm_boots)" = regular ]; then
        check_item ok "ZFSBootMenu boots $(zbm_kernel) (org.zfsbootmenu:kernel=$_zc_cur); the saved previous kernel is in its list of kernels"
        return 0
    fi

    if [ -z "$_zc_cur" ] || [ "$_zc_cur" = "-" ] || [ "$_zc_cur" = "$(state_get zbm_kernel 2>/dev/null)" ]; then
        check_item warn "ZFSBootMenu boots the saved previous kernel $(zbm_kernel)-lkg, not $(zbm_kernel): it takes the last kernel in its order. The next run sets org.zfsbootmenu:kernel=$(zbm_want) on $(zbm_root), or now: autoupgrade --fallback-entry"
    else
        check_item warn "ZFSBootMenu boots the saved previous kernel $(zbm_kernel)-lkg, not $(zbm_kernel): org.zfsbootmenu:kernel=$_zc_cur (not set by autoupgrade, so it is left) matches it or neither. To boot the regular one: zfs set org.zfsbootmenu:kernel='$(zbm_want)' $(zbm_root)"
    fi
}
