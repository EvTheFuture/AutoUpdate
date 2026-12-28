#!/bin/sh
# check.sh - the --check and --status reports

# Print a report line and copy it to the run log
report_line() {
    if [ "${AU_COLOR_OUT:-0}" = 1 ]; then
        report_colored "$*"
    else
        printf '%s\n' "$*"
    fi

    if [ -n "$AU_LOG_FILE" ]; then
        printf '%s\n' "$*" >>"$AU_LOG_FILE"
    fi

    # Runs collect the report for the notification body
    if [ -n "${AU_REPORT:-}" ]; then
        printf '%s\n' "$*" >>"$AU_REPORT"
    fi
}

# report_colored LINE - a report line on the terminal: the tags green,
# yellow and red, the result line in the colour of the outcome, section
# headings bold (the log and the notification get the plain line)
report_colored() {
    case "$1" in
    "  [ok]"*) printf '  %s[ok]%s%s\n' "$C_GREEN" "$C_OFF" "${1#"  [ok]"}" ;;
    "  [warn]"*) printf '  %s[warn]%s%s\n' "$C_YELLOW" "$C_OFF" "${1#"  [warn]"}" ;;
    "  [FAIL]"*) printf '  %s[FAIL]%s%s\n' "$C_RED" "$C_OFF" "${1#"  [FAIL]"}" ;;
    "Result: "*)
        case "$1" in
        *"ACTION NEEDED"* | "Result: FAILED"* | "Result: "[1-9]*" failure"*) _rc_c=$C_RED ;;
        *", "[1-9]*" warning"* | "Result: REBOOT"*) _rc_c=$C_YELLOW ;;
        *) _rc_c=$C_GREEN ;;
        esac

        printf '%s%s%s\n' "$_rc_c" "$1" "$C_OFF"
        ;;
    [!\ ]*:* | "") printf '%s\n' "$1" ;;
    *[!\ ]*)

        # A section heading: no indent, no colon
        case "$1" in
        " "*) printf '%s\n' "$1" ;;
        *) printf '%s%s%s\n' "$C_BOLD" "$1" "$C_OFF" ;;
        esac
        ;;
    *) printf '%s\n' "$1" ;;
    esac
}

# check_item ok|info|warn|fail TEXT - one result line, counted for the summary
check_item() {
    case "$1" in
    ok) _ci_tag="[ok]  " ;;
    info) _ci_tag="[info]" ;;
    warn)
        _ci_tag="[warn]"
        AU_CHECK_WARNS=$((AU_CHECK_WARNS + 1))
        ;;
    *)
        _ci_tag="[FAIL]"
        AU_CHECK_FAILS=$((AU_CHECK_FAILS + 1))
        ;;
    esac

    report_line "  $_ci_tag $2"
}

# Boot filesystems listed in fstab must be mounted, otherwise a new kernel
# would be written into the empty mount point on the root filesystem
check_boot_mounts() {
    if [ "$AU_BACKEND" = alpine-diskless ]; then

        if [ -z "$AU_ALPINE_MEDIA" ]; then
            check_item fail "LBU_MEDIA is not set in /etc/lbu/lbu.conf, boot media unknown"
        elif mount_is_mounted "/media/$AU_ALPINE_MEDIA"; then
            check_item ok "boot media /media/$AU_ALPINE_MEDIA mounted ($(mount_fstype "/media/$AU_ALPINE_MEDIA"))"
        else
            check_item fail "boot media /media/$AU_ALPINE_MEDIA is not mounted"
        fi

        if mount_is_mounted /.modloop; then
            check_item ok "modloop mounted"
        else
            check_item warn "/.modloop is not mounted"
        fi

        check_diskless_next_boot

        # The fallback entries on the media, repaired by a run
        if [ "$AU_MODE" = run ] && [ "$AU_DRY_RUN" = 0 ]; then
            alpine_diskless_bootcfg_check 1
        else
            alpine_diskless_bootcfg_check 0
        fi

        return 0
    fi

    if [ ! -r "$AU_ROOT/etc/fstab" ]; then
        check_item warn "cannot read /etc/fstab"
        return 0
    fi

    _cb_found=0
    awk '$1 !~ /^#/ && ($2 == "/boot" || $2 == "/boot/efi" || $2 == "/boot/firmware" || $2 == "/efi") { print $2 }' \
        "$AU_ROOT/etc/fstab" >"$AU_TMP/bootmounts"

    while IFS= read -r _cb_mp; do
        _cb_found=1

        if mount_is_mounted "$_cb_mp"; then
            check_item ok "$_cb_mp mounted ($(mount_fstype "$_cb_mp"))"
        else
            check_item fail "$_cb_mp is in fstab but not mounted"
        fi
    done <"$AU_TMP/bootmounts"

    if [ "$_cb_found" = 0 ]; then
        check_item info "no separate boot filesystem in fstab"
    fi
}

# any_file PATH... - true when one of the paths (globs) is a file
any_file() {
    for _af in "$@"; do

        if [ -f "$_af" ]; then
            return 0
        fi
    done

    return 1
}

# check_diskless_xen_hypervisor - a diskless dom0 renews xen.gz on the boot
# media from the xen-hypervisor package with each kernel set; without it
# the hypervisor stays as it is. DISKLESS_XEN_HYPERVISOR=install installs
# it in a run, otherwise the fix is shown
check_diskless_xen_hypervisor() {
    if ! any_file "$AU_ROOT/media/${AU_ALPINE_MEDIA:-none}"/boot/xen*.gz || any_file "$AU_ROOT"/boot/xen*.gz; then
        return 0
    fi

    if [ "$DISKLESS_XEN_HYPERVISOR" = install ] && [ "$AU_MODE" = run ] && [ "$AU_DRY_RUN" = 0 ]; then

        if apk add -q xen-hypervisor >>"${AU_LOG_FILE:-/dev/null}" 2>&1; then
            check_item ok "xen-hypervisor installed (DISKLESS_XEN_HYPERVISOR=install): the hypervisor on the boot media follows it with the next kernel set"
            return 0
        fi

        check_item warn "could not install xen-hypervisor (DISKLESS_XEN_HYPERVISOR=install), see the log"
        return 0
    fi

    check_item warn "xen-hypervisor is not installed, so xen.gz on the boot media is never updated: apk add xen-hypervisor && lbu commit (or DISKLESS_XEN_HYPERVISOR=install)"
}

# A guest that unpacks its kernels: for which ones, and why. With auto,
# what the control center told about the dom0 counts (xen_kernel_dom0_loads)
check_xen_guest_kernel() {
    _cg_base="Xen guest: new kernels are unpacked so the dom0 can load them (XEN_GUEST_KERNEL=$XEN_GUEST_KERNEL)"

    if [ "$XEN_GUEST_KERNEL" != auto ] || ! _cg_told=$(xen_dom0_told); then
        check_item info "$_cg_base"
        return 0
    fi

    # shellcheck disable=SC2086
    set -- $_cg_told
    _cg_fmt=$(printf '%s' "$2" | sed 's/,/, /g')

    if [ "$(xen_guest_type)" != PVH ]; then
        # A PV guest cannot tell grub in the guest (pvgrub2) from the dom0
        check_item info "$_cg_base; a PV guest may be booted by grub in the guest, which reads no zstd, so what the dom0 $1 unpacks ($_cg_fmt) does not count: unpacked kernels load either way (XEN_GUEST_KERNEL=keep leaves them as packaged)"
    elif xen_guest_grub; then
        check_item info "$_cg_base; grub in the guest loads them, so what the dom0 $1 unpacks ($_cg_fmt) does not count"
    elif ! xen_dom0_current; then
        check_item info "$_cg_base; the hypervisor here ($(xen_hv_id || echo unknown)) is not the one the control center told about ($1: $3), so nothing is kept as packaged until a deploy tells again"
    elif [ "$2" = none ]; then
        check_item info "$_cg_base; its dom0 $1 unpacks none itself"
    else
        check_item info "Xen guest: its dom0 $1 unpacks $_cg_fmt kernels itself (told by the control center), a new kernel of such a compression stays as packaged; others are unpacked (XEN_GUEST_KERNEL=auto)"
    fi
}

# Xen dom0 or guest: what that means for kernel updates
check_xen() {
    case "$(xen_role)" in
    dom0)
        if any_file "$AU_ROOT"/boot/xen*.gz "$AU_ROOT/media/${AU_ALPINE_MEDIA:-none}"/boot/xen*.gz; then
            check_item info "Xen dom0: the hypervisor (xen*.gz) is part of the kernel set and its fallback"
        else
            check_item info "Xen dom0"
        fi

        if [ "$AU_BACKEND" = alpine-diskless ]; then
            check_diskless_xen_hypervisor
        fi

        # What its loader unpacks; the control center tells the guests
        if _cx_fmt=$(xen_loader_formats); then
            _cx_lib=$(xen_loader_lib)
            check_item info "Xen dom0: guest kernels its loader unpacks itself: $(printf '%s' "$_cx_fmt" | sed 's/,/, /g') (${_cx_lib#"$AU_ROOT"}, hypervisor $(xen_hv_id || echo unknown)); a guest that the control center told so at a deploy keeps such a kernel as packaged"
        else
            check_item info "Xen dom0: libxenguest was not found, so which guest kernels its loader unpacks itself is not known; its guests unpack theirs"
        fi

        xen_check_auto
        xen_check_shutdown
        ;;
    domU)
        check_item info "Xen guest ($(xen_guest_type || true)): kernel updates only take effect if the guest boots its own /boot (pvgrub, pygrub, PVH/HVM grub), not a kernel given by dom0"

        if xen_guest_pvh_grub; then
            check_item info "Xen guest: PVH booted by grub, kernels stay as packaged (grub loads only a bzImage)"
        elif xen_kernel_wanted; then
            check_xen_guest_kernel
        fi
        ;;
    esac
}

# Package manager health as reported by the backend
check_pm_health() {
    if ! be_has health; then
        return 0
    fi

    _cp_out=$(be health 2>&1)
    _cp_rc=$?

    if [ "$_cp_rc" = 0 ]; then
        check_item ok "package manager healthy"
        return 0
    fi

    # Busy with another job (2): checked again on the next run
    if [ "$_cp_rc" = 2 ]; then
        check_item warn "package manager busy: $_cp_out"
        return 0
    fi

    check_item fail "package manager problems:"
    printf '%s\n' "$_cp_out" >"$AU_TMP/health"

    while IFS= read -r _cp_line; do
        report_line "         $_cp_line"
    done <"$AU_TMP/health"
}

# check_space_row PATH MIN_MB - compare free space with a floor.
# MIN_MB "-" only reports the value.
check_space_row() {
    _cs_free=$(space_free_mb "$1")

    if [ -z "$_cs_free" ]; then
        check_item warn "$1: cannot determine free space"
    elif [ "$2" = "-" ]; then
        check_item info "$1: $_cs_free MB free"
    elif [ "$_cs_free" -ge "$2" ]; then
        check_item ok "$1: $_cs_free MB free (minimum $2)"
    else
        check_item fail "$1: $_cs_free MB free, below the minimum of $2"
    fi
}

# Where a new diskless kernel set would be built, and whether it fits
check_diskless_staging() {
    if [ "$DISKLESS_KERNEL" != yes ]; then
        return 0
    fi

    _cds_base=$(alpine_diskless_staging_base)
    _cds_where="kernel set builds in $_cds_base (DISKLESS_STAGING=$DISKLESS_STAGING)"

    _cds_need=$(($(alpine_diskless_staging_kb) / 1024))

    if [ "$_cds_base" = "${TMPDIR:-/tmp}" ]; then
        _cds_where="kernel set builds in RAM (DISKLESS_STAGING=$DISKLESS_STAGING)"
        _cds_free=$(alpine_diskless_ram_free_kb)
        _cds_free=$((${_cds_free:-0} / 1024))
    elif alpine_diskless_staging_ondemand "$_cds_base"; then
        check_item ok "$_cds_where: not mounted now, it is mounted for the build (as fstab says); about $_cds_need MB needed"
        return 0
    elif [ ! -d "$AU_ROOT$_cds_base" ]; then
        check_item warn "$_cds_where: the directory does not exist, a kernel update would stop"
        return 0
    elif alpine_diskless_staging_unmounted "$_cds_base"; then
        check_item warn "$_cds_where: it is on the RAM root, not on a mounted disk (is its filesystem mounted?); a kernel update would stop"
        return 0
    else
        _cds_free=$(space_free_mb "$_cds_base")
        _cds_free=${_cds_free:-0}
    fi

    if [ "$_cds_base" = "/media/$AU_ALPINE_MEDIA" ] && alpine_diskless_media_plain; then
        check_item warn "$_cds_where: the boot media is $(mount_fstype "$_cds_base"), which has no symbolic links, and update-kernel unpacks packages that have them: the build may fail there; set DISKLESS_STAGING to a directory on a disk"
        return 0
    fi

    if [ "$_cds_free" -ge "$_cds_need" ]; then
        check_item ok "$_cds_where: about $_cds_need MB needed, $_cds_free MB free"
    else
        check_item warn "$_cds_where: about $_cds_need MB needed, only $_cds_free MB free; set DISKLESS_STAGING to a directory on a disk"
    fi
}

# check_diskless_services - the services of the runlevels and what lbu
# saves of them: of /etc/init.d only symbolic links, so a script put there
# by hand (not by a package, which the boot installs again) has to be named
# to it (lbu include), or the next boot has the runlevel link and no
# script. Said for both sides: the scripts the next boot would lose, and
# the links that point at nothing already
check_diskless_services() {
    _ks_inc=$(lbu include -l 2>/dev/null)
    _ks_pkg=$(awk '/^F:/ { d = substr($0, 3) } /^R:/ && d == "etc/init.d" { print substr($0, 3) }' \
        "$AU_ROOT/lib/apk/db/installed" 2>/dev/null)
    _ks_gone=""
    _ks_lose=""

    for _ks_name in $(for _ks_link in "$AU_ROOT"/etc/runlevels/*/*; do

        if [ -L "$_ks_link" ]; then
            printf '%s\n' "${_ks_link##*/}"
        fi
    done | sort -u); do
        _ks_file="$AU_ROOT/etc/init.d/$_ks_name"

        if [ ! -e "$_ks_file" ] && [ ! -L "$_ks_file" ]; then
            _ks_gone="$_ks_gone $_ks_name"
        elif [ -f "$_ks_file" ] && [ ! -L "$_ks_file" ] &&
            ! printf '%s\n' "$_ks_pkg" | grep -qxF "$_ks_name" &&
            ! printf '%s\n' "$_ks_inc" | grep -qxF "etc/init.d/$_ks_name"; then
            _ks_lose="$_ks_lose $_ks_name"
        fi
    done

    if [ -n "$_ks_gone" ]; then
        check_item warn "services of a runlevel without their script in /etc/init.d:$_ks_gone: they did not start at this boot. lbu saves no file put into /etc/init.d by hand: install them again (a deploy does it for autoupgrade's own), then lbu include /etc/init.d/NAME and lbu commit"
    fi

    if [ -n "$_ks_lose" ]; then
        check_item warn "services the next boot will not have:$_ks_lose: their scripts in /etc/init.d come from no package and are not named to lbu, which saves only symbolic links there. lbu include /etc/init.d/NAME for each, then lbu commit"
    fi
}

# Diskless Alpine boots from the apkovl (the last lbu commit) and installs
# its world from the apk cache on the media: what runs now must be there
check_diskless_next_boot() {
    check_diskless_services

    if lbu status 2>/dev/null | grep -q 'etc/apk/world$'; then
        check_item warn "/etc/apk/world has uncommitted changes: the next boot installs the packages of the last lbu commit (run lbu commit)"
    fi

    # LVM in use (active logical volumes): the next boot needs lvm2 to
    # activate them; the initramfs does not
    _cn_lvs=""
    _cn_count=0

    for _cn_uuid in "$AU_ROOT"/sys/class/block/dm-*/dm/uuid; do

        case "$(cat "$_cn_uuid" 2>/dev/null)" in
        LVM-*)
            _cn_lvs="$_cn_lvs $(cat "${_cn_uuid%/uuid}/name" 2>/dev/null)"
            _cn_count=$((_cn_count + 1))
            ;;
        esac
    done

    if [ "$_cn_count" -gt 0 ]; then

        if [ ! -e "$AU_ROOT/sbin/lvm" ] && [ ! -e "$AU_ROOT/usr/sbin/lvm" ]; then
            check_item fail "$_cn_count LVM volume(s) active but lvm2 is not installed: the next boot cannot activate them (apk add lvm2 and lbu commit)"
        else
            check_item ok "lvm2 installed for $_cn_count active LVM volume(s)"
        fi
    fi

    # Can the next boot install what is installed now without a network?
    # A run downloads what is missing (apk cache download, the media
    # read-write meanwhile)
    if [ ! -d "$AU_ROOT/etc/apk/cache" ] || [ ! -r "$AU_ROOT/lib/apk/db/installed" ]; then
        return 0
    fi

    diskless_offline_missing

    if [ "$_cn_n" -gt 0 ] && [ "$AU_MODE" = run ] && [ "$AU_DRY_RUN" = 0 ]; then
        _cn_before=$_cn_n

        if alpine_diskless_media_rw && apk cache download >>"$AU_LOG_FILE" 2>&1; then
            diskless_offline_missing

            if [ "$_cn_n" -lt "$_cn_before" ]; then
                log INFO "apk cache on the media: $((_cn_before - _cn_n)) package(s) downloaded"
            fi
        else
            log WARN "apk cache download failed"
        fi
    fi

    if [ "$_cn_n" = 0 ]; then
        check_item ok "next boot installs all $_cn_total packages offline: $_cn_cached from the apk cache, $_cn_media from the boot media's repository, $_cn_virtual without files"
        return 0
    fi

    _cn_more=""

    if [ "$_cn_n" -gt 5 ]; then
        _cn_more=" ..."
    fi

    check_item warn "$_cn_n installed package(s) the next boot cannot install offline (not in the apk cache, not in a repository on the boot media):$_cn_missing$_cn_more"
}

# diskless_offline_missing - installed packages the next boot cannot
# install without a network. The initramfs runs "apk add --no-network"
# with the apkovl's world, the repositories on the media (.boot_repository)
# and the apk cache; by apk's own rules a package then needs
#   - nothing when its installed size is 0 (a metapackage such as
#     alpine-base: apk never opens the file and never caches it), or
#   - its file in a repository on the media (apk does not cache what a
#     local repository has, and "apk cache" removes such copies), or
#   - its file in the apk cache.
# Counts in _cn_total, _cn_virtual, _cn_media, _cn_cached and _cn_n (the
# missing ones, the first five in _cn_missing)
diskless_offline_missing() {
    _cn_missing=""
    _cn_n=0
    _cn_total=0
    _cn_virtual=0
    _cn_media=0
    _cn_cached=0

    # Repositories on local paths: the ones of the boot and the listed ones
    _cn_local=$({
        find "$AU_ROOT"/media/* -maxdepth 3 -name .boot_repository -type f 2>/dev/null |
            sed -e 's|/\.boot_repository$||' -e "s|^$AU_ROOT||"
        sed -n -e 's/#.*//' -e 's|^[[:space:]]*file://||' -e 's|^[[:space:]]*\(/[^[:space:]]*\).*|\1|p' \
            "$AU_ROOT/etc/apk/repositories" 2>/dev/null
    } | awk 'NF && !seen[$0]++')

    # name-version and installed size of every installed package
    awk '
        function flush() {
            if (p != "")
                print p "-" v, (i == "" ? 1 : i + 0)
            p = ""
            v = ""
            i = ""
        }

        /^P:/ { p = substr($0, 3) }
        /^V:/ { v = substr($0, 3) }
        /^I:/ { i = substr($0, 3) }
        /^$/ { flush() }
        END { flush() }
    ' "$AU_ROOT/lib/apk/db/installed" >"$AU_TMP/installed-pkgs"

    while read -r _cn_pkg _cn_size; do
        _cn_total=$((_cn_total + 1))

        if [ "$_cn_size" = 0 ]; then
            _cn_virtual=$((_cn_virtual + 1))
            continue
        fi

        _cn_found=0

        for _cn_repo in $_cn_local; do
            set -- "$AU_ROOT$_cn_repo"/*/"$_cn_pkg.apk"

            if [ -f "$1" ]; then
                _cn_found=1
                break
            fi
        done

        if [ "$_cn_found" = 1 ]; then
            _cn_media=$((_cn_media + 1))
            continue
        fi

        set -- "$AU_ROOT/etc/apk/cache/$_cn_pkg".*.apk

        if [ -e "$1" ]; then
            _cn_cached=$((_cn_cached + 1))
            continue
        fi

        _cn_n=$((_cn_n + 1))
        log INFO "next boot: $_cn_pkg is not in the apk cache and not in a repository on the media"

        if [ "$_cn_n" -le 5 ]; then
            _cn_missing="$_cn_missing $_cn_pkg"
        fi
    done <"$AU_TMP/installed-pkgs"
}

# Baseline free space floors
check_space() {
    if [ "$AU_BACKEND" = alpine-diskless ]; then
        # Root is RAM here, the plan based check will cover it
        check_space_row / -

        if [ -n "$AU_ALPINE_MEDIA" ]; then
            check_space_row "/media/$AU_ALPINE_MEDIA" "$BOOT_MIN_MB"
            check_diskless_staging
        fi
    else
        check_space_row / "$ROOT_MIN_MB"

        for _cs_mp in /boot /boot/efi /boot/firmware; do

            if mount_is_mounted "$_cs_mp"; then
                check_space_row "$_cs_mp" "$BOOT_MIN_MB"
            fi
        done
    fi

    if [ -z "$AU_ROOT" ]; then
        check_space_row "$AU_LOG_DIR" "$LOG_MIN_MB"
    fi
}

# plan_print PLANFILE - one report line per planned change
plan_print() {
    while IFS="$AU_TAB" read -r _pp_action _pp_name _pp_old _pp_new; do
        report_line "$(printf '         %-9s %-30s %s -> %s' "$_pp_action" "$_pp_name" "$_pp_old" "$_pp_new")"
    done <"$1"
}

# plan_classify PLANFILE - set AU_PLAN_COUNT, AU_PLAN_KERNEL (0/1) and the
# package lists AU_PLAN_KERNEL_PKGS, AU_PLAN_BOOT_PKGS,
# AU_PLAN_DISRUPTIVE_PKGS, AU_PLAN_REMOVE_PKGS
plan_classify() {
    AU_PLAN_COUNT=0
    AU_PLAN_KERNEL=0
    AU_PLAN_KERNEL_PKGS=""
    AU_PLAN_BOOT_PKGS=""
    AU_PLAN_DISRUPTIVE_PKGS=""
    AU_PLAN_REMOVE_PKGS=""
    _pc_disruptive=$(disruptive_list)

    while IFS="$AU_TAB" read -r _pc_action _pc_name _pc_old _pc_new; do
        AU_PLAN_COUNT=$((AU_PLAN_COUNT + 1))

        if [ "$_pc_action" = remove ]; then
            AU_PLAN_REMOVE_PKGS="$AU_PLAN_REMOVE_PKGS $_pc_name"
        fi

        if be is_kernel_pkg "$_pc_name"; then
            AU_PLAN_KERNEL_PKGS="$AU_PLAN_KERNEL_PKGS $_pc_name"
            AU_PLAN_KERNEL=1
        fi

        if be_has is_bootloader_pkg && be is_bootloader_pkg "$_pc_name"; then
            AU_PLAN_BOOT_PKGS="$AU_PLAN_BOOT_PKGS $_pc_name"
        fi

        if [ "$_pc_action" != remove ] && pkg_in_list "$_pc_name" "$_pc_disruptive"; then
            AU_PLAN_DISRUPTIVE_PKGS="$AU_PLAN_DISRUPTIVE_PKGS $_pc_name"
        fi
    done <"$1"
}

# Report what the classified plan means
plan_report() {
    _pr_removes=$(printf '%s\n' "$AU_PLAN_REMOVE_PKGS" | wc -w | tr -d ' ')

    # In a release upgrade the guards say it, with what is no library
    if [ "$_pr_removes" -gt 0 ] && [ -z "${AU_RELEASE_TARGET:-}" ]; then
        check_item warn "the upgrade would remove $_pr_removes package(s)"
    fi

    if [ -s "$AU_TMP/kernel-modules-unknown" ]; then
        check_item warn "DISKLESS_MODULE_PKGS names $(words_line <"$AU_TMP/kernel-modules-unknown"), which no repository has: left out of the kernel set"
    fi

    if [ "$AU_PLAN_KERNEL" = 1 ] && [ -s "$AU_TMP/kernel-modules-missing" ]; then
        check_item info "the kernel set on the boot media was built without $(words_line <"$AU_TMP/kernel-modules-missing") (DISKLESS_MODULE_PKGS): a run builds it again with the same kernel (reboot needed)"
    elif [ "$AU_PLAN_KERNEL" = 1 ] && grep -q "^kernel$AU_TAB" "$AU_TMP/plan" 2>/dev/null; then
        check_item info "a newer kernel is available: a run builds a new kernel set for the boot media with update-kernel (reboot needed):$AU_PLAN_KERNEL_PKGS"
    elif [ "$AU_PLAN_KERNEL" = 1 ]; then
        check_item info "kernel set would change (reboot needed):$AU_PLAN_KERNEL_PKGS"
    else
        check_item info "kernel set unchanged"
    fi

    if [ -n "$AU_PLAN_BOOT_PKGS" ]; then
        check_item info "boot loader would change:$AU_PLAN_BOOT_PKGS"
    fi

    if [ -z "$AU_PLAN_DISRUPTIVE_PKGS" ]; then
        return 0
    fi

    if [ "$AU_REBOOT_OVERRIDE" = force ]; then
        check_item info "disruptive (restart services), upgraded now (--reboot-if-needed):$AU_PLAN_DISRUPTIVE_PKGS"
    elif time_in_window "$REBOOT_WINDOW"; then
        check_item info "disruptive (restart services), upgraded now as the window is open:$AU_PLAN_DISRUPTIVE_PKGS"
    elif be_has upgrade_whole && be upgrade_whole; then
        check_item info "disruptive (restart services), upgraded with the rest (this system's updater upgrades everything or nothing):$AU_PLAN_DISRUPTIVE_PKGS"
    else
        check_item info "disruptive (restart services), held until $(window_until):$AU_PLAN_DISRUPTIVE_PKGS"
    fi
}

# Refresh package metadata and list what an upgrade would change
check_pending() {
    if ! packages_refresh; then
        check_item fail "the package sources could not be asked (package metadata refresh failed $AU_REFRESH_WHY), see $AU_LOG_FILE"
        return 0
    fi

    if ! be plan >"$AU_TMP/plan"; then
        check_item fail "upgrade simulation failed, see $AU_LOG_FILE"

        if be_has plan_hint; then
            be plan_hint
        fi

        return 0
    fi

    _ck_count=$(wc -l <"$AU_TMP/plan" | tr -d ' ')

    if [ "$_ck_count" = 0 ]; then
        check_item ok "nothing to upgrade"
        autoremove_phase
        return 0
    fi

    check_item info "$_ck_count package change(s) pending"
    plan_print "$AU_TMP/plan"
    plan_classify "$AU_TMP/plan"
    plan_report
    autoremove_phase
}

# Notification settings, without sending anything
check_notify() {
    if [ -z "$MAIL_TO" ]; then
        check_item info "email: disabled (MAIL_TO is empty)"
    else
        _cn_transport=$(mail_transport)
        check_item info "email: to $MAIL_TO from $(mail_from_addr), level >= $MAIL_LEVEL, transport $_cn_transport$([ "$IP_VERSION" = auto ] || printf ', IPv%s only' "$IP_VERSION")"

        case "$(mail_from_addr)" in
        *@*.*) ;;
        *) check_item warn "sender $(mail_from_addr) has no proper domain, many mail servers refuse it: set MAIL_FROM" ;;
        esac

        if [ "$_cn_transport" != sendmail ] && ! have curl; then
            check_item fail "email needs curl, which is not installed (autoupgrade --install-deps installs it)"
        fi

        if [ "$_cn_transport" = mx ] && ! dns_tool >/dev/null; then
            check_item fail "email via mx needs dig, drill, host or nslookup, or DOH_URL (autoupgrade --install-deps installs one)"
        fi

        if [ "$_cn_transport" = sendmail ] && ! have sendmail; then
            check_item fail "MAIL_TRANSPORT=sendmail but there is no sendmail command"
        fi
    fi

    if [ -z "$WEBHOOK_URL" ]; then
        check_item info "webhook: disabled (WEBHOOK_URL is empty)"
    else
        check_item info "webhook: $(url_redact "$WEBHOOK_URL"), level >= $WEBHOOK_LEVEL"

        if ! have curl; then
            check_item fail "webhook needs curl, which is not installed (autoupgrade --install-deps installs it)"
        fi
    fi

    _cn_spooled=$(notify_spool_count)

    if [ "$_cn_spooled" -gt 0 ]; then
        check_item warn "$_cn_spooled undelivered notification(s) in $AU_STATE_DIR/spool"
    fi
}

# The --check report. Returns AU_EXIT_OK or AU_EXIT_ACTION.
check_run() {
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0

    report_line "autoupgrade $AU_VERSION check on $(host_ident), $(date '+%Y-%m-%d %H:%M')"
    report_line "Platform: $AU_BACKEND - $(be release)"
    report_line "Kernel:   $(kernel_running) (running)"
    report_line ""
    report_line "Pre-flight"
    check_boot_mounts
    check_pm_health
    check_xen

    if be_has check_extra; then
        be check_extra
    fi
    report_line ""
    report_line "Disk space"
    check_space
    check_disks

    if [ -n "$AU_DISKS_BAD" ]; then
        AU_CHECK_FAILS=$((AU_CHECK_FAILS + 1))
    fi

    report_line ""
    report_line "Packages"
    AU_PLAN_COUNT=0
    check_pending
    report_line ""

    if [ "$AU_PLAN_COUNT" -gt 0 ]; then
        report_line "Disk space for this upgrade"
        space_need_reset
        space_plan "$AU_TMP/plan" "$AU_PLAN_KERNEL"
        space_evaluate
        report_line ""
    fi

    report_line "Boot target"

    if ! state_get pending_reboot >/dev/null 2>&1 && _ck_ext=$(kernel_external_change); then
        check_item warn "$_ck_ext"
    fi

    kernel_section 0
    lkg_check
    zbm_check
    report_line ""
    report_line "Release"
    release_check
    docker_check
    report_line ""
    report_line "Notifications"
    check_notify
    report_line ""
    report_line "Result: $AU_CHECK_FAILS failure(s), $AU_CHECK_WARNS warning(s). Log: $AU_LOG_FILE"

    if [ "$AU_CHECK_FAILS" -gt 0 ]; then
        return "$AU_EXIT_ACTION"
    fi

    return "$AU_EXIT_OK"
}

# The --status report: read-only, takes no lock and writes nothing
status_report() {
    printf 'autoupgrade %s (%s)\n' "$AU_VERSION" "$AU_GITREV"
    printf 'Host:          %s\n' "$(host_ident)"
    printf 'Platform:      %s - %s\n' "$AU_BACKEND" "$(be release)"
    printf 'Kernel:        %s (running)\n' "$(kernel_running)"

    if [ -f "$AU_CONFIG" ]; then
        printf 'Config:        %s\n' "$AU_CONFIG"
    else
        printf 'Config:        %s (missing, using defaults)\n' "$AU_CONFIG"
    fi

    if lock_is_held; then
        printf 'Run lock:      held, a run is in progress\n'
    else
        printf 'Run lock:      free\n'
    fi

    if _sr_pending=$(state_get pending_reboot 2>/dev/null); then
        printf 'Reboot:        pending (%s)\n' "$_sr_pending"
    else
        printf 'Reboot:        none pending\n'
    fi

    if [ -z "$REBOOT_WINDOW" ]; then
        printf 'Reboot window: any time\n'
    elif window_closed; then
        printf 'Reboot window: closed (only a run with --reboot-if-needed reboots)\n'
    elif time_in_window "$REBOOT_WINDOW"; then
        printf 'Reboot window: %s (open now)\n' "$REBOOT_WINDOW"
    else
        printf 'Reboot window: %s (closed now)\n' "$REBOOT_WINDOW"
    fi

    set -- "$AU_LOG_DIR"/*.log

    while [ $# -gt 1 ]; do
        shift
    done

    if [ -f "$1" ] && [ "$AU_DIRS_FALLBACK" = 1 ]; then
        printf 'Last run log:  %s (in /run, lost at reboot)\n' "$1"
    elif [ -f "$1" ]; then
        printf 'Last run log:  %s\n' "$1"
    else
        printf 'Last run log:  none\n'
    fi
}
