#!/bin/sh
# lkg.sh - keep the running kernel bootable as "last known good" (LKG)
#
# The LKG is only ever taken from the kernel that is running now, so it is
# proven to boot. Per platform:
#   Alpine sys  copies vmlinuz/initramfs/System.map/config-<flavor> to
#               *-<flavor>-lkg in /boot; update-extlinux and grub-mkconfig
#               list them as their own boot entry, a hand written
#               /boot/grub/grub.cfg (a Xen PVH guest's grub reads one) gets
#               an owned entry. The modules directory apk deletes on
#               upgrade is copied first and put back after.
#   PiKVM       kernel images, device trees, overlays, cmdline.txt and
#               config.txt to FALLBACK_DIR (os_prefix layout), modules as
#               on Alpine
#   Debian      kernels are kept by apt; the running one is protected from
#               autoremove with APT::NeverAutoRemove
# FALLBACK_DIR/../autoupgrade-lkg.info records release, date and checksums.

# Info file of the LKG set
lkg_info_file() {
    printf '%s\n' "$AU_ROOT/boot/autoupgrade-lkg.info"
}

# Where a copy of the running modules directory is kept
lkg_modules_store() {
    printf '%s/lib/modules/.autoupgrade\n' "$AU_ROOT"
}

# True if a file is owned by an installed package
lkg_owned() {
    case "$AU_BACKEND" in
    alpine-*) [ -n "$(apk info -W "$1" 2>/dev/null)" ] ;;
    pikvm) pacman -Qo "$1" >/dev/null 2>&1 ;;
    *) dpkg -S "$1" >/dev/null 2>&1 ;;
    esac
}

# lkg_files - "source<TAB>destination" of the running kernel set
lkg_files() {
    case "$AU_BACKEND" in
    alpine-sys)
        _lf_flavor=$(alpine_flavor)

        for _lf_name in vmlinuz initramfs System.map config; do

            if [ -f "$AU_ROOT/boot/$_lf_name-$_lf_flavor" ]; then
                printf '%s\t%s\n' "$AU_ROOT/boot/$_lf_name-$_lf_flavor" "$AU_ROOT/boot/$_lf_name-$_lf_flavor-lkg"
            fi
        done

        # Xen dom0: the hypervisor that booted with this kernel, as
        # xen-lkg.gz (grub's 20_linux_xen lists xen-*.gz as its own entry)
        for _lf_xen in "$AU_ROOT"/boot/xen*.gz; do

            case "$_lf_xen" in
            *-lkg.gz) continue ;;
            esac

            if [ -f "$_lf_xen" ]; then
                _lf_base=${_lf_xen##*/}
                printf '%s\t%s\n' "$_lf_xen" "$AU_ROOT/boot/${_lf_base%.gz}-lkg.gz"
            fi
        done
        ;;
    pikvm)

        for _lf_path in "$AU_ROOT"/boot/kernel*.img "$AU_ROOT"/boot/*.dtb "$AU_ROOT"/boot/initramfs* \
            "$AU_ROOT/boot/cmdline.txt" "$AU_ROOT/boot/config.txt" "$AU_ROOT/boot/overlays"; do

            if [ -e "$_lf_path" ]; then
                printf '%s\t%s/%s\n' "$_lf_path" "$AU_ROOT$FALLBACK_DIR" "${_lf_path##*/}"
            fi
        done
        ;;
    esac
}

# True if the installed kernel set is the running kernel (no reboot
# pending), the only state in which a snapshot is allowed
lkg_set_is_running() {
    _lr_target=$(be kernel_target 2>/dev/null)
    [ -z "$_lr_target" ] || [ "$_lr_target" = "$(kernel_running)" ]
}

# Take the LKG snapshot before an upgrade that changes the kernel set
lkg_snapshot() {
    if [ "$FALLBACK" != yes ]; then
        return 0
    fi

    case "$AU_BACKEND" in
    debian | ubuntu | proxmox)
        lkg_pin_debian
        return
        ;;
    alpine-sys | pikvm) ;;
    *) return 0 ;;
    esac

    if ! lkg_set_is_running; then

        if [ -n "$(lkg_release)" ]; then
            check_item info "a reboot is pending, the fallback kernel stays $(lkg_release)"
            lkg_grub_entry "$(lkg_release)"
        else
            check_item warn "no fallback kernel: the running kernel $(kernel_running) was replaced before autoupgrade could save it"
        fi

        return 0
    fi

    _ls_rel=$(kernel_running)
    _ls_old=$(lkg_release)
    lkg_files >"$AU_TMP/lkg-files"

    if [ ! -s "$AU_TMP/lkg-files" ]; then
        check_item warn "no kernel files found for the fallback copy"
        return 0
    fi

    if [ "$AU_BACKEND" = pikvm ]; then
        mkdir -p "$AU_ROOT$FALLBACK_DIR.new" || return 1
    fi

    # Copy next to the destination first, then rename into place
    while IFS="$AU_TAB" read -r _ls_src _ls_dst; do

        if [ "$AU_BACKEND" = pikvm ]; then
            _ls_dst="$AU_ROOT$FALLBACK_DIR.new/${_ls_dst##*/}"
        fi

        rm -rf -- "$_ls_dst.tmp"

        if ! cp -a -- "$_ls_src" "$_ls_dst.tmp" || ! mv -f -- "$_ls_dst.tmp" "$_ls_dst"; then
            check_item fail "fallback copy of ${_ls_src#"$AU_ROOT"} failed"
            return 1
        fi
    done <"$AU_TMP/lkg-files"

    if [ "$AU_BACKEND" = pikvm ]; then
        rm -rf -- "$AU_ROOT$FALLBACK_DIR.old"

        if [ -d "$AU_ROOT$FALLBACK_DIR" ]; then
            mv -- "$AU_ROOT$FALLBACK_DIR" "$AU_ROOT$FALLBACK_DIR.old"
        fi

        mv -- "$AU_ROOT$FALLBACK_DIR.new" "$AU_ROOT$FALLBACK_DIR" && rm -rf -- "$AU_ROOT$FALLBACK_DIR.old"
    fi

    # The running modules directory, deleted by the package manager later
    _ls_mods=$(kmod_dir "$_ls_rel")

    if [ -n "$_ls_mods" ]; then
        _ls_store=$(lkg_modules_store)
        mkdir -p "$_ls_store"
        rm -rf -- "${_ls_store:?}/${_ls_rel:?}.tmp"

        if ! cp -a -- "$_ls_mods" "$_ls_store/$_ls_rel.tmp"; then
            check_item fail "fallback copy of the modules of $_ls_rel failed"
            return 1
        fi

        rm -rf -- "${_ls_store:?}/${_ls_rel:?}"
        mv -- "$_ls_store/$_ls_rel.tmp" "$_ls_store/$_ls_rel"
    fi

    lkg_write_info "$_ls_rel"
    lkg_prune "$_ls_old" "$_ls_rel"
    check_item ok "fallback kernel: $_ls_rel saved"
    lkg_grub_entry "$_ls_rel"
    zbm_pin
}

# A grub.cfg written by hand: grub-mkconfig leaves its "### BEGIN
# /etc/grub.d/..." sections in the files it makes
lkg_grub_cfg_by_hand() {
    [ "$AU_BACKEND" = alpine-sys ] && [ -f "$AU_ROOT/boot/grub/grub.cfg" ] &&
        ! grep -q '^### BEGIN /etc/grub.d/' "$AU_ROOT/boot/grub/grub.cfg"
}

# True when a saved fallback kernel has no entry in a hand written grub.cfg
lkg_grub_entry_missing() {
    [ "$FALLBACK" = yes ] && [ -n "$(lkg_release)" ] && lkg_grub_cfg_by_hand &&
        ! grep -qxF "$AU_CFG_BEGIN" "$AU_ROOT/boot/grub/grub.cfg"
}

# lkg_grub_entry RELEASE - in a hand written /boot/grub/grub.cfg, an owned
# entry for the fallback kernel: a copy of the first menuentry booting the
# *-lkg files. grub-mkconfig and update-extlinux find them by themselves
lkg_grub_entry() {
    if ! lkg_grub_cfg_by_hand; then
        return 0
    fi

    _lg_cfg="$AU_ROOT/boot/grub/grub.cfg"

    # The diskless entry points to /boot/DIR/FILE; here FILE-lkg
    bootcfg_grub_previous "Previous kernel $1 (autoupgrade fallback)" autoupgrade-previous @lkg@ <"$_lg_cfg" |
        sed 's,/boot/@lkg@/\([^ /]*\),/boot/\1-lkg,g' >"$AU_TMP/lkg-grub"

    if ! grep -q -- '-lkg' "$AU_TMP/lkg-grub"; then
        check_item warn "fallback kernel $1: no menuentry with /boot/vmlinuz-... in /boot/grub/grub.cfg to copy, add an entry for /boot/vmlinuz-<flavor>-lkg by hand"
        return 0
    fi

    {
        bootcfg_strip <"$_lg_cfg"
        printf '%s\n' "$AU_CFG_BEGIN"
        cat "$AU_TMP/lkg-grub"
        printf '%s\n' "$AU_CFG_END"
    } >"$_lg_cfg.autoupgrade.tmp" && file_replace "$_lg_cfg.autoupgrade.tmp" "$_lg_cfg"

    check_item ok "fallback kernel $1: boot entry in the hand written /boot/grub/grub.cfg"
}

# lkg_write_info RELEASE - release, date and checksums of the LKG set
lkg_write_info() {
    {
        printf 'release=%s\n' "$1"
        printf 'flavor=%s\n' "$(kernel_running | sed 's/.*-//')"
        printf 'saved=%s\n' "$(date '+%Y-%m-%d %H:%M')"
        printf 'backend=%s\n' "$AU_BACKEND"

        while IFS="$AU_TAB" read -r _lw_src _lw_dst; do

            if [ -f "$_lw_dst" ]; then
                printf 'sha256 %s %s\n' "$(sha256sum "$_lw_dst" | awk '{ print $1 }')" "${_lw_dst#"$AU_ROOT"}"
            fi
        done <"$AU_TMP/lkg-files"
    } >"$(lkg_info_file).tmp" && mv -f "$(lkg_info_file).tmp" "$(lkg_info_file)"
}

# Release of the current LKG set, empty if there is none
lkg_release() {
    sed -n 's/^release=//p' "$(lkg_info_file)" 2>/dev/null | head -n 1
}

# lkg_prune OLD NEW - drop the modules copy of a previous LKG that is
# neither running nor the new LKG
lkg_prune() {
    if [ -z "$1" ] || [ "$1" = "$2" ] || [ "$1" = "$(kernel_running)" ]; then
        return 0
    fi

    _lp_store=$(lkg_modules_store)
    rm -rf -- "${_lp_store:?}/${1:?}"

    for _lp_base in "$AU_ROOT/lib/modules" "$AU_ROOT/usr/lib/modules"; do

        if [ -d "$_lp_base/$1" ] && [ -f "$_lp_base/$1/.autoupgrade-restored" ] &&
            ! lkg_owned "$_lp_base/$1/modules.dep"; then
            rm -rf -- "${_lp_base:?}/$1"
            log INFO "removed the modules of the old fallback kernel $1"
        fi
    done
}

# After the upgrade: put the running kernel's modules back if the package
# manager removed them, so modules still load until the reboot and the
# fallback entry has its modules
lkg_restore_modules() {
    _lm_rel=$(kernel_running)
    _lm_copy="$(lkg_modules_store)/$_lm_rel"

    if kmod_dir "$_lm_rel" >/dev/null || [ ! -d "$_lm_copy" ]; then
        return 0
    fi

    if [ -d "$AU_ROOT/usr/lib/modules" ] && [ ! -L "$AU_ROOT/usr/lib/modules" ]; then
        _lm_base="$AU_ROOT/usr/lib/modules"
    else
        _lm_base="$AU_ROOT/lib/modules"
    fi

    if cp -a -- "$_lm_copy" "$_lm_base/$_lm_rel"; then
        : >"$_lm_base/$_lm_rel/.autoupgrade-restored"
        check_item ok "modules of the running kernel $_lm_rel restored"
    else
        check_item warn "could not restore the modules of $_lm_rel"
    fi
}

# Debian/Proxmox: keep the running kernel's package from autoremove
lkg_pin_debian() {
    _lp_pkg=$(dpkg -S "/boot/vmlinuz-$(kernel_running)" 2>/dev/null | awk -F: 'NR == 1 { print $1 }')

    if [ -z "$_lp_pkg" ]; then
        return 0
    fi

    # Xen dom0: the hypervisor package replaces /boot/xen-*.gz in place, so
    # the one that booted is kept as *-lkg.gz; update-grub (run by the
    # kernel and hypervisor packages) lists it as its own Xen entry
    : >"$AU_TMP/lkg-files"

    if [ "$(xen_role)" = dom0 ]; then

        for _lp_xen in "$AU_ROOT"/boot/xen*.gz; do

            case "$_lp_xen" in
            *-lkg.gz) continue ;;
            esac

            if [ -f "$_lp_xen" ]; then
                _lp_dst="${_lp_xen%.gz}-lkg.gz"

                if cp -p -- "$_lp_xen" "$_lp_dst.tmp" && mv -f -- "$_lp_dst.tmp" "$_lp_dst"; then
                    printf '%s\t%s\n' "$_lp_xen" "$_lp_dst" >>"$AU_TMP/lkg-files"
                fi
            fi
        done
    fi

    _lp_conf="$AU_ROOT/etc/apt/apt.conf.d/50autoupgrade-lkg"
    _lp_re=$(printf '%s\n' "$_lp_pkg" | sed 's/[.+]/\\&/g')
    printf '// Written by autoupgrade: keep the last known good kernel\nAPT::NeverAutoRemove { "^%s$"; };\n' "$_lp_re" >"$_lp_conf.tmp" &&
        mv -f "$_lp_conf.tmp" "$_lp_conf"
    lkg_write_info "$(kernel_running)"
    printf 'package=%s\n' "$_lp_pkg" >>"$(lkg_info_file)"
    check_item ok "fallback kernel: $_lp_pkg kept from autoremove"
}

# --check: is the LKG set complete and unchanged
lkg_check() {
    # Diskless Alpine keeps its previous sets on the boot media
    if be_has fallback_check; then
        be fallback_check
        return 0
    fi

    if [ "$FALLBACK" != yes ]; then
        check_item info "fallback kernel disabled (FALLBACK=no)"
        return 0
    fi

    _lc_rel=$(lkg_release)

    if [ -z "$_lc_rel" ]; then

        # Debian keeps older kernels by itself; elsewhere a pending kernel
        # without a saved fallback has nothing to fall back to
        case "$AU_BACKEND" in
        alpine-sys | pikvm)

            if ! lkg_set_is_running; then
                check_item warn "no fallback kernel: the running kernel $(kernel_running) was replaced before autoupgrade could save it; if $(be kernel_target) does not boot, there is no older boot entry"
                return 0
            fi
            ;;
        esac

        check_item info "no fallback kernel saved yet (taken before the next kernel upgrade)"
        return 0
    fi

    _lc_bad=0

    while read -r _lc_tag _lc_sum _lc_path; do

        if [ "$_lc_tag" != sha256 ]; then
            continue
        fi

        if [ ! -f "$AU_ROOT$_lc_path" ] || [ "$(sha256sum "$AU_ROOT$_lc_path" | awk '{ print $1 }')" != "$_lc_sum" ]; then
            check_item warn "fallback file $_lc_path missing or changed"
            _lc_bad=1
        fi
    done <"$(lkg_info_file)"

    if [ "$_lc_bad" = 0 ]; then
        check_item ok "fallback kernel $_lc_rel, saved $(sed -n 's/^saved=//p' "$(lkg_info_file)")"
    fi

    if lkg_grub_entry_missing; then
        check_item warn "fallback kernel $_lc_rel has no entry in the hand written /boot/grub/grub.cfg (the next run adds it, or now: autoupgrade --fallback-entry)"
    fi
}
