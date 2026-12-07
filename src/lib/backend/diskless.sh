#!/bin/sh
# diskless.sh - kernel set updates on the boot media of diskless Alpine
#
# A diskless host boots vmlinuz, initramfs and modloop from the media and
# apk never touches them. When the kernel packages change:
#   1. update-kernel builds a new set (kernel, initramfs, modloop with the
#      installed <name>-<flavor> module packages, e.g. zfs-lts) in staging
#      (DISKLESS_STAGING: RAM, the boot media or a directory on a disk;
#      update-kernel's own scratch files go there too); xen.gz is copied
#      from the installed xen-hypervisor package
#   2. the set is verified before it goes near the media: the modloop must
#      hold every loaded and every critical module (ZFS, LVM, Xen
#      backends), the initramfs every module needed to reach the media
#   3. the set is copied to the media and checksummed, then the current set
#      becomes boot/backup/ (only if it is the one running and its kernel,
#      initramfs and modloop are of that release; a modloop of another one
#      is replaced by the running modloop, read from its loop device), the
#      older ones move to boot/backup.2/ ... (DISKLESS_KEEP_SETS, fewer when
#      the media gets short of room) and the new set takes its place
#   4. syslinux/grub configs on the media get owned "Previous kernel"
#      entries, one per kept set, each naming its own modloop

# Root of the boot media
alpine_diskless_media() {
    printf '%s/media/%s\n' "$AU_ROOT" "$AU_ALPINE_MEDIA"
}

# Space for building a kernel set in KiB. update-kernel downloads the
# kernel, the module packages and all of linux-firmware into the staging
# place, unpacks them there, copies the modules and the firmware they name
# for the modloop and writes the new set next to it. What the last build
# took is in the info file of the set on the media (staging_kb), a fifth
# goes on top; without it an estimate, thirteen times the current set
# (measured on a dom0 with linux-lts: 2.8 GB for a set of 219 MB; most of
# it is the firmware, downloaded, unpacked and copied for the modloop)
alpine_diskless_staging_kb() {
    _dsk_was=$(sed -n 's/^staging_kb=\([0-9][0-9]*\)$/\1/p' \
        "$(alpine_diskless_set_info "$(alpine_diskless_media)/boot")" 2>/dev/null | head -n 1)

    if [ "${_dsk_was:-0}" -gt 0 ]; then
        printf '%s\n' "$((_dsk_was * 6 / 5))"
        return 0
    fi

    _dsk_set=$(alpine_kernel_set_kb)
    printf '%s\n' "$((${_dsk_set:-0} * 13))"
}

# True when the boot media has no symbolic links (vfat and its kin):
# update-kernel unpacks packages that have them, so it cannot work there
alpine_diskless_media_plain() {
    case "$(mount_fstype "/media/$AU_ALPINE_MEDIA")" in
    vfat | msdos | fat | exfat) return 0 ;;
    esac

    return 1
}

# Free RAM for staging in KiB: the filesystem of the run's temporary
# directory (never inside AU_ROOT)
alpine_diskless_ram_free_kb() {
    df -Pk "${AU_TMP:-${TMPDIR:-/tmp}}" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

# Where the kernel set is built, as a path inside AU_ROOT: DISKLESS_STAGING
# as configured, or for auto RAM when it has room, else the boot media when
# that has room and can hold it (not vfat), else RAM all the same: the
# space check of the run then says that it is short
alpine_diskless_staging_base() {
    case "$DISKLESS_STAGING" in
    ram)
        printf '%s\n' "${TMPDIR:-/tmp}"
        ;;
    media)
        printf '/media/%s\n' "$AU_ALPINE_MEDIA"
        ;;
    /*)
        printf '%s\n' "$DISKLESS_STAGING"
        ;;
    *)
        _dsb_need=$(alpine_diskless_staging_kb)
        _dsb_ram=$(alpine_diskless_ram_free_kb)
        _dsb_media=$(space_free_kb "/media/$AU_ALPINE_MEDIA")
        _dsb_set=$(alpine_kernel_set_kb)

        # The media also needs room for the new set and the fallback copy
        if [ "${_dsb_ram:-0}" -ge "$_dsb_need" ]; then
            printf '%s\n' "${TMPDIR:-/tmp}"
        elif ! alpine_diskless_media_plain && [ "${_dsb_media:-0}" -ge "$((_dsb_need + ${_dsb_set:-0} * 3))" ]; then
            printf '/media/%s\n' "$AU_ALPINE_MEDIA"
        else
            printf '%s\n' "${TMPDIR:-/tmp}"
        fi
        ;;
    esac
}

# Info file of a kernel set directory
alpine_diskless_set_info() {
    printf '%s/autoupgrade-set.info\n' "$1"
}

# Release of the set in DIR (default: the current set on the media): the
# one autoupgrade recorded, else the one of its kernel image (sets written
# by hand or by update-kernel itself)
alpine_diskless_set_release() {
    _sr_dir=${1:-$(alpine_diskless_media)/boot}
    _sr_rel=$(sed -n 's/^release=//p' "$(alpine_diskless_set_info "$_sr_dir")" 2>/dev/null | head -n 1)

    if [ -z "$_sr_rel" ]; then
        _sr_rel=$(kimg_version "$_sr_dir/vmlinuz-$(alpine_flavor)" 2>/dev/null)
    fi

    printf '%s\n' "$_sr_rel"
}

# alpine_diskless_staging_unmounted BASE - true when a staging directory on
# a disk is really on the RAM root: its disk is not mounted
alpine_diskless_staging_unmounted() {
    case "$1" in
    "${TMPDIR:-/tmp}" | "/media/$AU_ALPINE_MEDIA") return 1 ;;
    esac

    [ "$(mount_point_of "$1")" = / ] && [ "$(mount_fstype /)" = tmpfs ]
}

# alpine_diskless_staging_ondemand BASE - true when a staging directory on
# a disk is not mounted now and fstab has a line for it (noauto): it is
# mounted for the build and unmounted after it
alpine_diskless_staging_ondemand() {
    case "$1" in
    "${TMPDIR:-/tmp}" | "/media/$AU_ALPINE_MEDIA") return 1 ;;
    esac

    if [ "$(mount_point_of "$1")" = "$1" ]; then
        return 1
    fi

    awk -v m="$1" '$1 !~ /^#/ && $2 == m { found = 1 } END { exit !found }' "$AU_ROOT/etc/fstab" 2>/dev/null
}

# alpine_diskless_staging_mount BASE - the mount point made (the root of a
# diskless host is RAM, a reboot takes the directory with it) and the
# filesystem mounted as fstab says; unmounted again when the run ends
alpine_diskless_staging_mount() {
    mkdir -p "$AU_ROOT$1" || return 1

    if ! $(alpine_mount_cmd) "$1" >>"$AU_LOG_FILE" 2>&1; then
        return 1
    fi

    cleanup_add "sync; $(alpine_umount_cmd) '$1' >>'$AU_LOG_FILE' 2>&1 || true"
}

# The kernel that boots next: the current set on the media
alpine_diskless_kernel_target() {
    _dt_rel=$(alpine_diskless_set_release)

    if [ -n "$_dt_rel" ]; then
        printf '%s\n' "$_dt_rel"
    elif kmod_dir "$(kernel_running)" >/dev/null; then
        kernel_running
    fi
}

# alpine_pkg_available NAME - the newest version of a package that an
# untagged repository offers, from "apk policy" (versions that only a
# tagged repository, the installed database or the cache has do not count:
# update-kernel installs from the untagged repositories)
alpine_pkg_available() {
    _pa_best=""

    for _pa_ver in $(apk policy "$1" 2>/dev/null | awk '
        /^  [^ ]/ { v = $1; sub(/:$/, "", v); next }
        /^    / {
            if (v != "" && $1 !~ /^@/ && $1 !~ /\/installed$/ && $1 != "etc/apk/cache" && !(v in seen)) {
                seen[v] = 1
                print v
            }
        }
    '); do

        if [ -z "$_pa_best" ] || [ "$(apk version -t "$_pa_best" "$_pa_ver" 2>/dev/null)" = "<" ]; then
            _pa_best=$_pa_ver
        fi
    done

    printf '%s\n' "$_pa_best"
}

# The package version of a kernel release: 6.18.63-0-lts is 6.18.63-r0
alpine_kernel_pkgver() {
    printf '%s\n' "$1" | sed -e "s/-$(alpine_flavor)\$//" -e 's/-\([0-9][0-9]*\)$/-r\1/'
}

# The module packages the set on the media was built with, as autoupgrade
# recorded them; false for a set without that record (built before
# 0.9.117, or not by autoupgrade)
alpine_diskless_set_modules() {
    _sm_info=$(alpine_diskless_set_info "$(alpine_diskless_media)/boot")

    if ! grep -q '^modules=' "$_sm_info" 2>/dev/null; then
        return 1
    fi

    sed -n 's/^modules=//p' "$_sm_info" | head -n 1
}

# The module a package of out-of-tree modules brings, where it is known
alpine_diskless_pkg_module() {
    case "$1" in
    zfs-*) echo zfs ;;
    xtables-addons-*) echo compat_xtables ;;
    *) return 1 ;;
    esac
}

# alpine_diskless_set_has_module KVER MODULE - true when the set on the
# media (of KVER) has MODULE: the modules of the running kernel when KVER
# runs, else the list of its modloop (unsquashfs). True when neither can
# be looked at: no build for what cannot be told
alpine_diskless_set_has_module() {
    if [ "$1" = "$(kernel_running)" ] && _hm_dir=$(kmod_dir "$1"); then
        [ -n "$(find "$_hm_dir/" -name "$2.ko*" 2>/dev/null | head -n 1)" ]
        return
    fi

    _hm_loop="$(alpine_diskless_media)/boot/modloop-$(alpine_flavor)"

    if have unsquashfs && [ -f "$_hm_loop" ]; then
        unsquashfs -l "$_hm_loop" 2>/dev/null | grep -q "/$2\.ko"
        return
    fi

    return 0
}

# alpine_diskless_modules_missing KVER - the packages of DISKLESS_MODULE_PKGS
# that the set on the media (of KVER) was built without, on one line. A
# set with a record goes by it; one without by the module of a package
# where that is known, and else counts as without (one build records it).
# A package that no repository has is left out (kernel-modules-unknown)
alpine_diskless_modules_missing() {
    _mm_rec=0

    if _mm_have=$(alpine_diskless_set_modules); then
        _mm_rec=1
    fi

    # shellcheck disable=SC2086
    for _mm_pkg in $DISKLESS_MODULE_PKGS; do

        if [ "$_mm_rec" = 1 ]; then

            case " $_mm_have " in
            *" $_mm_pkg "*) continue ;;
            esac
        elif _mm_mod=$(alpine_diskless_pkg_module "$_mm_pkg") && alpine_diskless_set_has_module "$1" "$_mm_mod"; then
            continue
        fi

        if [ -z "$(alpine_pkg_available "$_mm_pkg")" ]; then
            log WARN "DISKLESS_MODULE_PKGS: no repository has $_mm_pkg"
            printf '%s\n' "$_mm_pkg" >>"$AU_TMP/kernel-modules-unknown"
            continue
        fi

        printf '%s\n' "$_mm_pkg"
    done | words_line
}

# alpine_diskless_kernel_pending PLANFILE - a plan line "kernel" when the
# repositories have a newer linux-<flavor> than the set on the boot media.
# A diskless host boots its kernel from the media and usually has no
# kernel package installed, so apk upgrade never mentions it; update-kernel
# fetches the package itself. Nothing when the plan already has the package.
# With the same kernel, a "kernel" line from the version to itself when the
# set lacks a package of DISKLESS_MODULE_PKGS (kernel-modules-missing)
alpine_diskless_kernel_pending() {
    rm -f -- "$AU_TMP/kernel-modules-missing" "$AU_TMP/kernel-modules-unknown"

    if [ "$DISKLESS_KERNEL" != yes ]; then
        return 0
    fi

    _kp_pkg="linux-$(alpine_flavor)"

    if awk -F '\t' -v p="$_kp_pkg" '$2 == p { found = 1 } END { exit !found }' "$1"; then
        return 0
    fi

    _kp_rel=$(alpine_diskless_kernel_target)
    _kp_have=$(alpine_kernel_pkgver "$_kp_rel")
    _kp_avail=$(alpine_pkg_available "$_kp_pkg")

    if [ -z "$_kp_rel" ] || [ -z "$_kp_avail" ]; then
        log INFO "kernel on the boot media: ${_kp_rel:-unknown}, $_kp_pkg in the repositories: ${_kp_avail:-unknown}"
        return 0
    fi

    _kp_cmp=$(apk version -t "$_kp_have" "$_kp_avail" 2>/dev/null)
    log INFO "kernel on the boot media: $_kp_have, $_kp_pkg in the repositories: $_kp_avail ($_kp_cmp)"

    if [ "$_kp_cmp" = "<" ]; then
        printf 'kernel\t%s\t%s\t%s\n' "$_kp_pkg" "$_kp_have" "$_kp_avail"
        return 0
    fi

    # The same kernel as the repositories (a newer one on the media would be
    # built back to the older)
    if [ "$_kp_cmp" != "=" ]; then
        return 0
    fi

    _kp_miss=$(alpine_diskless_modules_missing "$_kp_rel")

    if [ -n "$_kp_miss" ]; then
        log INFO "kernel set on the boot media without $_kp_miss (DISKLESS_MODULE_PKGS): it is built again"
        printf '%s\n' "$_kp_miss" >"$AU_TMP/kernel-modules-missing"
        printf 'kernel\t%s\t%s\t%s\n' "$_kp_pkg" "$_kp_have" "$_kp_have"
    fi
}

# The pending changes: the packages, and the kernel set on the media
alpine_diskless_plan() {
    alpine_plan >"$AU_TMP/plan-apk" || return 1
    cat "$AU_TMP/plan-apk"
    alpine_diskless_kernel_pending "$AU_TMP/plan-apk"
}

# alpine_diskless_verify_target KVER FIX - the running set is verified as
# usual; a new set was verified when it was built
alpine_diskless_verify_target() {
    # A set written to the media outside autoupgrade: verify it in place
    if alpine_diskless_modloop_replaced; then

        if alpine_diskless_verify_set "$(alpine_diskless_media)/boot"; then
            check_item ok "${AU_DISKLESS_NEW_KVER:-the new set}: the externally written kernel set passed verification"
            return 0
        fi

        return 1
    fi

    if [ "$1" = "$(kernel_running)" ]; then
        kernel_verify "$1" 0
        return
    fi

    # A PVH guest booted by grub needs the bzImage; an older autoupgrade
    # unpacked it in sets it built
    if xen_guest_pvh_grub && ! xen_kernel_pvh_grub_verify "$1" "$(alpine_boot_dir)/vmlinuz-$(alpine_flavor)"; then
        return 1
    fi

    if grep -q '^verified=yes' "$(alpine_diskless_set_info "$(alpine_diskless_media)/boot")" 2>/dev/null; then
        check_item ok "$1: kernel set on the boot media was verified when it was built"
        return 0
    fi

    # A set autoupgrade did not build (a manual update, or one that did not
    # boot): verify it where it is
    check_item info "$1: the kernel set on the boot media was not built by autoupgrade, verifying it in place"

    if alpine_diskless_verify_set "$(alpine_diskless_media)/boot"; then
        check_item ok "$1: the kernel set on the boot media passed verification"
        return 0
    fi

    check_item fail "$1: the kernel set on the boot media would not boot cleanly (see above)"
    return 1
}

# Names of the files of a kernel set of FLAVOR
alpine_diskless_set_names() {
    printf '%s\n' "vmlinuz-$1" "initramfs-$1" "modloop-$1" "System.map-$1" "config-$1" "dtbs-$1"
}

# Boot configurations on the media: "path<TAB>syslinux|grub"
alpine_diskless_bootcfgs() {
    _db_media=$(alpine_diskless_media)

    for _db_cfg in boot/syslinux/syslinux.cfg boot/extlinux/extlinux.conf boot/extlinux.conf syslinux.cfg; do

        if [ -f "$_db_media/$_db_cfg" ]; then
            printf '%s\tsyslinux\n' "$_db_media/$_db_cfg"
        fi
    done

    for _db_cfg in boot/grub/grub.cfg efi/boot/grub.cfg EFI/BOOT/grub.cfg EFI/boot/grub.cfg; do

        if [ -f "$_db_media/$_db_cfg" ]; then
            printf '%s\tgrub\n' "$_db_media/$_db_cfg"
        fi
    done
}

# Module packages built into the modloop: installed <name>-<flavor>, the
# packages of out-of-tree modules loaded now (ZFS, xtables-addons; the
# running modloop can have them from an update-kernel -p without the
# package being installed) and DISKLESS_MODULE_PKGS
alpine_diskless_module_pkgs() {
    apk info 2>/dev/null | grep -- "-$1\$" | grep -v -x -e "linux-$1" -e "linux-firmware-$1"

    for _dm_mod in $(kernel_loaded_modules); do

        case "$_dm_mod" in
        zfs | spl) echo "zfs-$1" ;;
        compat_xtables) echo "xtables-addons-$1" ;;
        esac
    done

    # shellcheck disable=SC2086
    printf '%s\n' $DISKLESS_MODULE_PKGS
}

# alpine_diskless_output SHOW - update-kernel's output: all of it into the
# log; with SHOW=1 also on the terminal, indented, without progress bars
# and without known harmless noise: depmod cannot stat the vmlinuz link in
# the module directory, which points outside the build root (the new
# modloop is checked for modules.dep and every needed module afterwards)
alpine_diskless_output() {
    tr '\r' '\n' | while IFS= read -r _do_line; do
        printf '%s\n' "$_do_line" >>"$AU_LOG_FILE"

        # What the failure is then called
        case "$_do_line" in
        *"No space left on device"*) : >"$AU_TMP/update-kernel.nospace" 2>/dev/null || true ;;
        esac

        if [ "$1" != 1 ]; then
            continue
        fi

        case "$_do_line" in
        "" | *"fstatat("*", vmlinuz): No such file or directory" | "["*"]"*"%") continue ;;
        esac

        printf '         | %s\n' "$_do_line"
    done
}

# alpine_diskless_step - the step update-kernel is in, by the program that
# runs (mkinitfs is called with -q by update-kernel, so it prints nothing)
alpine_diskless_step() {
    if ! have pgrep; then
        echo "building"
    elif pgrep -x mkinitfs >/dev/null 2>&1; then
        echo "building the initramfs (mkinitfs)"
    elif pgrep -x mksquashfs >/dev/null 2>&1; then
        echo "compressing the modloop (mksquashfs)"
    elif pgrep -x depmod >/dev/null 2>&1; then
        echo "indexing the modules (depmod)"
    elif pgrep -x apk >/dev/null 2>&1; then
        echo "installing the kernel and firmware packages (apk)"
    else
        echo "building"
    fi
}

# alpine_diskless_free_kb DIR - free room of the filesystem of DIR in KiB
alpine_diskless_free_kb() {
    df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

# alpine_diskless_watch SHOW [DIR] - every few seconds the step
# update-kernel is in: logged when it changes, shown with the time taken
# when it changes and every minute, with the room left in the staging
# place DIR (between update-kernel's own lines with SHOW=1, as a line of
# its own otherwise: a build takes minutes and says nothing by itself). The
# least room seen goes into kernel-staging-low. Runs until killed
alpine_diskless_watch() {
    _dw_step_s=${AU_TEST_WATCH_STEP:-5}
    _dw_start=$(date +%s)
    _dw_last=""
    _dw_next=60
    _dw_low=""

    # The sleep outlives this when it is ended: not with the output of the run
    while sleep "$_dw_step_s" >/dev/null 2>&1; do
        _dw_now=$(alpine_diskless_step)
        _dw_took=$(($(date +%s) - _dw_start))
        _dw_free=""

        if [ -n "${2:-}" ]; then
            _dw_free=$(alpine_diskless_free_kb "$2")
        fi

        if [ -n "$_dw_free" ] && { [ -z "$_dw_low" ] || [ "$_dw_free" -lt "$_dw_low" ]; }; then
            _dw_low=$_dw_free
            printf '%s\n' "$_dw_low" 2>/dev/null >"$AU_TMP/kernel-staging-low" || true
        fi

        if [ "$_dw_now" = "$_dw_last" ] && [ "$_dw_took" -lt "$_dw_next" ]; then
            continue
        fi

        _dw_msg=$(printf 'kernel set: %s, %dm%02ds' "$_dw_now" $((_dw_took / 60)) $((_dw_took % 60)))

        if [ "$_dw_now" != "$_dw_last" ]; then
            log INFO "$_dw_msg${_dw_free:+, $((_dw_free / 1024)) MB free}"
        fi

        if [ -n "$_dw_free" ]; then
            _dw_msg="$_dw_msg, $((_dw_free / 1024)) MB free"
        fi

        if [ "$1" = 1 ]; then
            printf '         %s\n' "$_dw_msg"
        else
            printf '  [info] %s\n' "$_dw_msg"
        fi

        _dw_last=$_dw_now
        _dw_next=$((_dw_took + 60))
    done
}

# alpine_diskless_build DIR - update-kernel into DIR
alpine_diskless_build() {
    _dk_flavor=$(alpine_flavor)
    _dk_pkgs=$(alpine_diskless_module_pkgs "$_dk_flavor" | awk 'NF && !seen[$0]++')

    # Recorded with the set (modules=): what it was built with
    AU_DISKLESS_SET_PKGS=$(printf '%s\n' "$_dk_pkgs" | words_line)
    set -- "$1" -f "$_dk_flavor"

    for _dk_pkg in $_dk_pkgs; do
        set -- "$@" -p "$_dk_pkg"
    done

    _dk_dir=$1
    shift
    _dk_work="${_dk_dir%/*}/work"
    mkdir -p "$_dk_dir" "$_dk_work"

    # The kernel and firmware packages are downloaded into the staging place,
    # not into the apk cache on the media: the boot does not need them there
    # (several hundred MB of firmware), they go with the scratch files
    if update-kernel -h 2>&1 | grep -q -- '--cache-dir'; then
        mkdir -p "$_dk_work/cache"
        set -- "$@" -c "$_dk_work/cache"
    fi

    # On a terminal the output is shown as it comes, verbose
    _dk_show=0

    if [ -t 1 ] || [ "$AU_VERBOSE" = 1 ]; then
        _dk_show=1
        set -- -v "$@"
    fi

    log INFO "update-kernel $* $_dk_dir (scratch in $_dk_work)"
    rm -f -- "$AU_TMP/update-kernel.nospace" "$AU_TMP/kernel-staging-low"
    AU_DISKLESS_STAGING_USED=""
    _dk_free0=$(alpine_diskless_free_kb "$_dk_work")
    _dk_ready="$AU_TMP/kernel-watch.$$"
    rm -f -- "$_dk_ready"

    # The step that runs, every minute and when it changes; stopped below
    (
        trap - EXIT HUP INT TERM PIPE
        : >"$_dk_ready"
        alpine_diskless_watch "$_dk_show" "$_dk_work"
    ) &
    _dk_watch=$!

    # Also when the run is stopped meanwhile
    cleanup_add "kill $_dk_watch 2>/dev/null || true"

    # update-kernel keeps its scratch files in TMPDIR, by default RAM. The
    # exit status is kept in a file, the pipe would lose it
    echo 1 >"$AU_TMP/update-kernel.rc"

    {
        TMPDIR=$_dk_work update-kernel "$@" "$_dk_dir" 2>&1
        echo $? >"$AU_TMP/update-kernel.rc"
    } | alpine_diskless_output "$_dk_show"

    bg_stop "$_dk_watch" "$_dk_ready"

    if [ "$(cat "$AU_TMP/update-kernel.rc")" != 0 ]; then
        rm -rf -- "${_dk_work:?}"
        return 1
    fi

    # What the build took of the staging place, for the next one: the room
    # at the start less the least seen, now included (all is still there)
    _dk_low=$(cat "$AU_TMP/kernel-staging-low" 2>/dev/null)
    _dk_free1=$(alpine_diskless_free_kb "$_dk_work")

    if [ -n "$_dk_free1" ] && { [ -z "$_dk_low" ] || [ "$_dk_free1" -lt "$_dk_low" ]; }; then
        _dk_low=$_dk_free1
    fi

    if [ -n "$_dk_free0" ] && [ -n "$_dk_low" ] && [ "$_dk_free0" -gt "$_dk_low" ]; then
        AU_DISKLESS_STAGING_USED=$((_dk_free0 - _dk_low))
        log INFO "kernel set: the build took $((AU_DISKLESS_STAGING_USED / 1024)) MB of the staging place"
    fi

    rm -rf -- "${_dk_work:?}"

    # Xen is not handled by update-kernel; take it from the installed
    # xen-hypervisor package when the media boots Xen
    if ls "$(alpine_diskless_media)"/boot/xen*.gz >/dev/null 2>&1; then
        _dk_found=0

        for _dk_xen in "$AU_ROOT"/boot/xen*.gz; do

            if [ -f "$_dk_xen" ]; then
                cp -- "$_dk_xen" "$_dk_dir/"
                _dk_found=1
            fi
        done

        if [ "$_dk_found" = 0 ]; then
            log WARN "the boot media has xen.gz but xen-hypervisor is not installed, the current xen.gz is kept (apk add xen-hypervisor && lbu commit, or DISKLESS_XEN_HYPERVISOR=install)"
        fi
    fi
}

# alpine_diskless_verify_set DIR - check items, returns 1 on failure
alpine_diskless_verify_set() {
    _dv_flavor=$(alpine_flavor)
    _dv_mnt="$AU_TMP/modloop-new"
    _dv_mounted=0

    for _dv_name in "vmlinuz-$_dv_flavor" "initramfs-$_dv_flavor" "modloop-$_dv_flavor"; do

        if [ ! -s "$1/$_dv_name" ]; then
            check_item fail "new kernel set lacks $_dv_name"
            return 1
        fi
    done

    if [ -n "${AU_TEST_MODLOOP_DIR:-}" ]; then
        _dv_mnt=$AU_TEST_MODLOOP_DIR
    else
        mkdir -p "$_dv_mnt"

        if ! $(alpine_mount_cmd) -o loop,ro "$1/modloop-$_dv_flavor" "$_dv_mnt" >>"$AU_LOG_FILE" 2>&1; then
            check_item fail "cannot mount the new modloop"
            return 1
        fi

        _dv_mounted=1
        # Only for a stop in between: it is unmounted below as well
        cleanup_add "umount '$_dv_mnt' 2>/dev/null || :"
    fi

    _dv_kver=""

    for _dv_dep in "$_dv_mnt"/modules/*/modules.dep; do

        if [ -f "$_dv_dep" ]; then
            _dv_kver=${_dv_dep%/modules.dep}
            _dv_kver=${_dv_kver##*/}
        fi
    done

    if [ -z "$_dv_kver" ]; then
        check_item fail "the new modloop has no modules.dep"
        return 1
    fi

    AU_DISKLESS_NEW_KVER=$_dv_kver
    AU_KMOD_DIR="$_dv_mnt/modules/$_dv_kver"
    _dv_save_backend=$AU_BACKEND_PREFIXES

    # kernel_verify with the new modloop as modules directory and the
    # staged initramfs; both are called through the backend dispatcher
    # shellcheck disable=SC2317,SC2329
    alpine_diskless_initramfs_file() {
        printf '%s\n' "$AU_DISKLESS_STAGING/initramfs-$(alpine_flavor)"
    }

    # shellcheck disable=SC2317,SC2329
    alpine_diskless_kernel_image() {
        printf '%s\n' "$AU_DISKLESS_STAGING/vmlinuz-$(alpine_flavor)"
    }

    AU_DISKLESS_STAGING=$1
    kernel_verify "$_dv_kver" 0
    _dv_rc=$?
    AU_KMOD_DIR=""
    AU_BACKEND_PREFIXES=$_dv_save_backend
    unset -f alpine_diskless_initramfs_file alpine_diskless_kernel_image

    # Only the new modloop is unmounted here; the staging directory and the
    # media state are cleaned up by the run
    if [ "$_dv_mounted" = 1 ]; then
        umount "$_dv_mnt" 2>/dev/null
    fi

    return "$_dv_rc"
}

# alpine_modloop_kver FILE - the kernel release a modloop holds modules for
alpine_modloop_kver() {
    _mk_mnt="$AU_TMP/modloop-kver"
    mkdir -p "$_mk_mnt"

    if ! $(alpine_mount_cmd) -o loop,ro "$1" "$_mk_mnt" >>"$AU_LOG_FILE" 2>&1; then
        return 1
    fi

    for _mk_dir in "$_mk_mnt"/modules/*/modules.dep; do

        if [ -f "$_mk_dir" ]; then
            _mk_dir=${_mk_dir%/modules.dep}
            printf '%s\n' "${_mk_dir##*/}"
            break
        fi
    done

    umount "$_mk_mnt" 2>/dev/null
}

# alpine_initramfs_kver FILE - the kernel release an initramfs has modules for
alpine_initramfs_kver() {
    initramfs_list "$1" 2>/dev/null |
        sed -n -e 's|^\./||' -e 's|^/||' -e 's|^lib/modules/\([^/][^/]*\)/.*|\1|p' | head -n 1
}

# alpine_diskless_set_mismatch DIR RELEASE - the parts of the kernel set in
# DIR that belong to another release: "part<TAB>release" lines (kernel,
# initramfs, modloop). A part whose release cannot be read is not listed
alpine_diskless_set_mismatch() {
    _sm_flavor=$(alpine_flavor)
    _sm_k=$(kimg_version "$1/vmlinuz-$_sm_flavor" 2>/dev/null)
    _sm_i=""
    _sm_m=""

    if [ -s "$1/initramfs-$_sm_flavor" ]; then
        _sm_i=$(alpine_initramfs_kver "$1/initramfs-$_sm_flavor")
    fi

    if [ -s "$1/modloop-$_sm_flavor" ]; then
        _sm_m=$(alpine_modloop_kver "$1/modloop-$_sm_flavor")
    fi

    for _sm_part in "kernel $_sm_k" "initramfs $_sm_i" "modloop $_sm_m"; do
        _sm_rel=${_sm_part#* }

        if [ -n "$_sm_rel" ] && [ "$_sm_rel" != "$2" ]; then
            printf '%s\t%s\n' "${_sm_part%% *}" "$_sm_rel"
        fi
    done
}

# The device of the running modloop: its content is the image that was
# booted, even when the file on the media was replaced since
alpine_running_modloop_dev() {
    _rd_dev=$(awk '$2 == "/.modloop" { print $1 }' "$AU_ROOT/proc/mounts" | head -n 1)

    if [ -n "$_rd_dev" ] && [ -r "$AU_ROOT$_rd_dev" ] && [ -d "$AU_ROOT/.modloop/modules/$(kernel_running)" ]; then
        printf '%s\n' "$AU_ROOT$_rd_dev"
    fi
}

# alpine_diskless_backup_dirs BOOT - the previous sets in BOOT, newest
# first: backup backup.2 backup.3 ...
alpine_diskless_backup_dirs() {
    _bd_n=1

    while [ "$_bd_n" -le 9 ]; do
        _bd_name=backup

        if [ "$_bd_n" -gt 1 ]; then
            _bd_name="backup.$_bd_n"
        fi

        if [ -d "$1/$_bd_name" ]; then
            printf '%s\n' "$_bd_name"
        fi

        _bd_n=$((_bd_n + 1))
    done
}

# alpine_diskless_prev_list BOOT - boot entry list (DIR<TAB>ID<TAB>TEXT) of
# the previous sets in BOOT
alpine_diskless_prev_list() {
    _pl_n=0

    for _pl_dir in $(alpine_diskless_backup_dirs "$1"); do
        _pl_n=$((_pl_n + 1))
        _pl_rel=$(alpine_diskless_set_release "$1/$_pl_dir")
        _pl_rel=${_pl_rel:-unknown}

        if [ "$_pl_n" = 1 ]; then
            printf '%s\tautoupgrade-previous\tPrevious kernel (%s)\n' "$_pl_dir" "$_pl_rel"
        else
            printf '%s\tautoupgrade-previous-%s\tPrevious kernel %s (%s)\n' "$_pl_dir" "$_pl_n" "$_pl_n" "$_pl_rel"
        fi
    done
}

# alpine_diskless_rotate BOOT - make room for a new boot/backup: the set in
# backup.N goes (N = DISKLESS_KEEP_SETS), the others move one place down
alpine_diskless_rotate() {
    _ro_n=$DISKLESS_KEEP_SETS
    _ro_last=backup

    if [ "$_ro_n" -gt 1 ]; then
        _ro_last="backup.$_ro_n"
    fi

    rm -rf -- "${1:?}/$_ro_last"

    while [ "$_ro_n" -gt 1 ]; do
        _ro_to="backup.$_ro_n"
        _ro_n=$((_ro_n - 1))
        _ro_from=backup

        if [ "$_ro_n" -gt 1 ]; then
            _ro_from="backup.$_ro_n"
        fi

        if [ -d "$1/$_ro_from" ]; then
            mv -- "$1/$_ro_from" "$1/$_ro_to" || return 1
        fi
    done
}

# alpine_diskless_room BOOT KB - remove the oldest previous sets (never the
# newest) while the media has less than KB free; false when it still has
# less with only the newest left
alpine_diskless_room() {
    while :; do
        _pr_free=$(space_free_kb "/media/$AU_ALPINE_MEDIA")
        _pr_dirs=$(alpine_diskless_backup_dirs "$1")
        _pr_oldest=$(printf '%s\n' "$_pr_dirs" | tail -n 1)

        if [ "${_pr_free:-0}" -ge "$2" ]; then
            return 0
        fi

        if [ "$_pr_oldest" = backup ] || [ -z "$_pr_oldest" ]; then
            return 1
        fi

        check_item info "removed the previous kernel set $_pr_oldest ($(alpine_diskless_set_release "$1/$_pr_oldest")) to keep room on the boot media"
        rm -rf -- "${1:?}/$_pr_oldest"
    done
}

# alpine_diskless_prune BOOT - the same while the media has less room than
# the next kernel update needs
alpine_diskless_prune() {
    alpine_diskless_room "$1" "$((BOOT_MIN_MB * 1024 + $(alpine_kernel_set_kb) * 5 / 4))" || true
}

# What the previous sets but the newest take on the media, in KiB: room
# that alpine_diskless_room can make
alpine_diskless_reclaim_kb() {
    _rk_boot="$(alpine_diskless_media)/boot"
    _rk_sum=0

    for _rk_dir in $(alpine_diskless_backup_dirs "$_rk_boot"); do

        if [ "$_rk_dir" != backup ]; then
            _rk_kb=$(du -sk "$_rk_boot/$_rk_dir" 2>/dev/null | awk '{ print $1 }')
            _rk_sum=$((_rk_sum + ${_rk_kb:-0}))
        fi
    done

    printf '%s\n' "$_rk_sum"
}

# alpine_diskless_entries BOOT - the boot entries of the previous sets that
# are there, written anew (a set was added or removed)
alpine_diskless_entries() {
    _de_media=$(alpine_diskless_media)
    alpine_diskless_prev_list "$1" >"$AU_TMP/prev-list"

    if [ -s "$AU_TMP/prev-list" ]; then
        alpine_diskless_prev_xen "$1" "$AU_TMP/prev-list" 1
        alpine_diskless_bootcfgs >"$AU_TMP/bootcfgs"

        while IFS="$AU_TAB" read -r _de_cfg _de_type; do

            if bootcfg_write "$_de_cfg" "$_de_type" "$AU_TMP/prev-list"; then
                check_item ok "boot entries for $(wc -l <"$AU_TMP/prev-list" | tr -d ' ') previous kernel set(s) in ${_de_cfg#"$_de_media"/}: $(cut -f 3 "$AU_TMP/prev-list" | sed 's/^Previous kernel //' | paste -s -d ' ' -)"
            else
                check_item warn "could not add the previous kernel entries to ${_de_cfg#"$_de_media"/}"
            fi
        done <"$AU_TMP/bootcfgs"
    fi
}

# alpine_diskless_make_room KB - before an upgrade the media has no room
# for (the downloads go into the apk cache there, then the new kernel
# set): the oldest previous sets go until KB are free, the newest stays,
# and the boot entries follow
alpine_diskless_make_room() {
    alpine_diskless_media_rw || return 1
    _mr_boot="$(alpine_diskless_media)/boot"
    alpine_diskless_room "$_mr_boot" "$1" && _mr_rc=0 || _mr_rc=1
    alpine_diskless_entries "$_mr_boot"
    sync

    return "$_mr_rc"
}

# alpine_diskless_fallback_check - the previous sets on the media: each one
# must fit together (kernel, initramfs and modloop of its release)
alpine_diskless_fallback_check() {
    _fc_boot="$(alpine_diskless_media)/boot"
    _fc_list=""

    for _fc_dir in $(alpine_diskless_backup_dirs "$_fc_boot"); do
        _fc_rel=$(alpine_diskless_set_release "$_fc_boot/$_fc_dir")

        if [ -z "$_fc_rel" ]; then
            check_item warn "previous kernel set boot/$_fc_dir has no release recorded"
            continue
        fi

        _fc_bad=$(alpine_diskless_set_mismatch "$_fc_boot/$_fc_dir" "$_fc_rel" | awk -F '\t' '{ printf "%s%s is for %s", (NR > 1 ? ", " : ""), $1, $2 }')

        if [ -n "$_fc_bad" ]; then
            check_item warn "previous kernel set boot/$_fc_dir ($_fc_rel) does not boot: $_fc_bad"
        else
            _fc_list="$_fc_list, $_fc_rel (boot/$_fc_dir)"
        fi
    done

    if [ -n "$_fc_list" ]; then
        check_item ok "previous kernel sets on the boot media: ${_fc_list#, }"
    elif [ -z "$(alpine_diskless_backup_dirs "$_fc_boot")" ]; then
        check_item info "no previous kernel set on the boot media yet (kept at the next kernel update)"
    fi
}

# alpine_diskless_install_set STAGING KVER - copy, checksum, rotate, update
# the boot entries
alpine_diskless_install_set() {
    _di_media=$(alpine_diskless_media)
    _di_boot="$_di_media/boot"
    _di_new="$_di_boot/.autoupgrade-new"
    _di_flavor=$(alpine_flavor)
    rm -rf -- "${_di_new:?}"

    # Room for the new set first: it is copied next to the current one, and
    # the oldest previous sets were removed only after that, too late for a
    # media that is short (the newest stays)
    _di_kb=$(du -sk "$1" 2>/dev/null | awk '{ print $1 }')

    if ! alpine_diskless_room "$_di_boot" "$((${_di_kb:-0} + 1024))"; then
        log WARN "the boot media has less than the $((${_di_kb:-0} / 1024)) MB of the new kernel set free"
    fi

    mkdir -p "$_di_new" || return 1

    for _di_file in "$1"/*; do

        if [ -e "$_di_file" ]; then
            cp -a -- "$_di_file" "$_di_new/" || return 1
        fi
    done

    for _di_file in "$1"/*; do

        if [ -f "$_di_file" ] && [ "$(sha256sum <"$_di_file")" != "$(sha256sum <"$_di_new/${_di_file##*/}")" ]; then
            check_item fail "checksum mismatch after copying ${_di_file##*/} to the boot media"
            return 1
        fi
    done

    sync

    # The new files first next to the current set under a temporary name:
    # from RAM this is a copy that takes a while, and the boot media keeps
    # a whole set until the renames below
    for _di_file in "$_di_new"/*; do

        if [ -e "$_di_file" ]; then
            rm -rf -- "${_di_boot:?}/${_di_file##*/}.autoupgrade-new"
            mv -- "$_di_file" "$_di_boot/${_di_file##*/}.autoupgrade-new" || return 1
        fi
    done

    sync
    _di_current=$(alpine_diskless_set_release)
    _di_running=$(kernel_running)
    _di_keep=0
    _di_modloop_dev=""

    # The current set becomes the newest fallback only if it is the running
    # one and fits together; an unbooted set is replaced and the fallbacks
    # kept. A modloop of another release is replaced by the running one
    if [ -n "$_di_current" ] && [ "$_di_current" != "$_di_running" ]; then
        check_item info "the current set $_di_current never booted, it is replaced and the fallbacks kept"
    else
        _di_keep=1
        alpine_diskless_set_mismatch "$_di_boot" "$_di_running" >"$AU_TMP/set-mismatch"

        if grep -q -e '^kernel' -e '^initramfs' "$AU_TMP/set-mismatch"; then
            check_item warn "the current set on the boot media is not the running $_di_running ($(awk -F '\t' '{ printf "%s%s is for %s", (NR > 1 ? ", " : ""), $1, $2 }' "$AU_TMP/set-mismatch")): not kept as a fallback, the fallbacks stay"
            _di_keep=0
        elif grep -q '^modloop' "$AU_TMP/set-mismatch"; then
            _di_modloop_dev=$(alpine_running_modloop_dev)

            if [ -z "$_di_modloop_dev" ]; then
                check_item warn "the modloop on the boot media is for $(awk -F '\t' '$1 == "modloop" { print $2 }' "$AU_TMP/set-mismatch"), the running one cannot be read: the current set is not kept as a fallback"
                _di_keep=0
            fi
        fi
    fi

    if [ "$_di_keep" = 1 ]; then
        alpine_diskless_rotate "$_di_boot" || return 1
        mkdir -p "$_di_boot/backup" || return 1

        # update-kernel names System.map and config by release
        for _di_name in $(alpine_diskless_set_names "$_di_flavor") "System.map-$_di_running" "config-$_di_running" autoupgrade-set.info; do

            if [ -e "$_di_boot/$_di_name" ]; then
                mv -- "$_di_boot/$_di_name" "$_di_boot/backup/" || return 1
            fi
        done

        # The modloop that runs, read back from its loop device
        if [ -n "$_di_modloop_dev" ]; then

            if cat "$_di_modloop_dev" >"$_di_boot/backup/modloop-$_di_flavor.tmp" &&
                mv -f "$_di_boot/backup/modloop-$_di_flavor.tmp" "$_di_boot/backup/modloop-$_di_flavor"; then
                check_item ok "the modloop on the boot media was not the running one, the fallback got the running modloop"
            else
                rm -f "$_di_boot/backup/modloop-$_di_flavor.tmp"
                check_item warn "could not copy the running modloop into the fallback set"
            fi
        fi

        # The hypervisor is copied, not moved: when the new set brings no
        # xen.gz (xen-hypervisor not installed in RAM) the current one must
        # stay, or the Xen entry would boot nothing
        for _di_xen in "$_di_boot"/xen*.gz; do

            if [ -f "$_di_xen" ]; then
                cp -p -- "$_di_xen" "$_di_boot/backup/" || return 1
            fi
        done

        if [ ! -f "$_di_boot/backup/autoupgrade-set.info" ]; then
            printf 'release=%s\n' "$_di_running" >"$_di_boot/backup/autoupgrade-set.info"
        fi
    fi

    for _di_file in "$_di_boot"/*.autoupgrade-new; do

        if [ -e "$_di_file" ]; then
            _di_final=${_di_file%.autoupgrade-new}
            rm -rf -- "${_di_final:?}"
            mv -- "$_di_file" "$_di_final" || return 1
        fi
    done

    rmdir -- "$_di_new" 2>/dev/null
    printf 'release=%s\nverified=yes\nbuilt=%s\n' "$2" "$(date '+%Y-%m-%d %H:%M')" >"$_di_boot/autoupgrade-set.info"

    # The module packages it was built with (alpine_diskless_modules_missing)
    if [ "${AU_DISKLESS_SET_PKGS+set}" = set ]; then
        printf 'modules=%s\n' "$AU_DISKLESS_SET_PKGS" >>"$_di_boot/autoupgrade-set.info"
    fi

    # For the space check of the next build
    if [ "${AU_DISKLESS_STAGING_USED:-0}" -ge 1024 ]; then
        printf 'staging_kb=%s\n' "$AU_DISKLESS_STAGING_USED" >>"$_di_boot/autoupgrade-set.info"
    fi

    sync

    alpine_diskless_prune "$_di_boot"
    alpine_diskless_entries "$_di_boot"

    sync
    check_item ok "kernel set $2 installed on the boot media"
}

# alpine_diskless_prev_xen BOOT LIST FIX - every hypervisor file the
# previous entries of LIST (see alpine_diskless_prev_list) boot must exist.
# An entry is a copy of the default one, which boots e.g. /boot/xen.gz; a
# set kept by hand or by an older version can have it only under its
# version name (xen-4.21.1.gz). FIX=1 copies the most specific xen*.gz of
# that set to the name; otherwise, or when the set has none, a warning
alpine_diskless_prev_xen() {
    alpine_diskless_bootcfgs | while IFS="$AU_TAB" read -r _px_cfg _px_type; do
        bootcfg_want "$_px_cfg" "$_px_type" "$2"
    done | grep -o '/boot/backup[^ /]*/xen[^ /]*\.gz' | sed 's,^/boot/,,' | sort -u >"$AU_TMP/prev-xen"

    while IFS= read -r _px_want; do
        _px_dir=${_px_want%%/*}
        _px_name=${_px_want#*/}

        if [ -f "$1/$_px_want" ]; then
            continue
        fi

        # The longest name is the most specific version
        _px_src=$(for _px_f in "$1/$_px_dir"/xen*.gz; do
            if [ -f "$_px_f" ]; then
                printf '%s\t%s\n' "${#_px_f}" "$_px_f"
            fi
        done | sort -n | tail -n 1 | cut -f 2)

        if [ -z "$_px_src" ]; then
            check_item warn "previous kernel set $_px_dir has no $_px_name: its boot entry cannot start Xen"
        elif [ "$3" = 1 ] && alpine_diskless_media_rw && cp -p -- "$_px_src" "$1/$_px_want"; then
            sync
            check_item ok "previous kernel set $_px_dir: ${_px_src##*/} copied to $_px_name, the name its boot entry uses"
        elif [ "$3" = 1 ]; then
            check_item warn "previous kernel set $_px_dir: could not copy ${_px_src##*/} to $_px_name, which its boot entry uses"
        else
            check_item warn "previous kernel set $_px_dir has no $_px_name, which its boot entry uses (it has ${_px_src##*/}): the next run copies it"
        fi
    done <"$AU_TMP/prev-xen"
}

# alpine_diskless_bootcfg_check FIX - the owned "Previous kernel" entries
# must be what this version writes (older ones lacked modloop=, so the old
# kernel would mount the new modloop). FIX=1 rewrites them (a run)
alpine_diskless_bootcfg_check() {
    _dc_media=$(alpine_diskless_media)
    alpine_diskless_prev_list "$_dc_media/boot" >"$AU_TMP/prev-list-check"

    if [ ! -s "$AU_TMP/prev-list-check" ]; then
        return 0
    fi

    alpine_diskless_prev_xen "$_dc_media/boot" "$AU_TMP/prev-list-check" "$1"

    alpine_diskless_bootcfgs >"$AU_TMP/bootcfgs-check"

    while IFS="$AU_TAB" read -r _dc_cfg _dc_type; do

        if ! grep -qxF "$AU_CFG_BEGIN" "$_dc_cfg"; then
            continue
        fi

        bootcfg_want "$_dc_cfg" "$_dc_type" "$AU_TMP/prev-list-check" >"$AU_TMP/bootcfg-want"
        bootcfg_block "$_dc_cfg" >"$AU_TMP/bootcfg-have"

        if cmp -s "$AU_TMP/bootcfg-want" "$AU_TMP/bootcfg-have"; then
            continue
        fi

        _dc_name=${_dc_cfg#"$_dc_media"/}

        if [ "$1" = 1 ] && alpine_diskless_media_rw && bootcfg_write "$_dc_cfg" "$_dc_type" "$AU_TMP/prev-list-check"; then
            sync
            check_item ok "previous kernel boot entries in $_dc_name rewritten (they were out of date)"
        elif [ "$1" = 1 ]; then
            check_item warn "could not rewrite the out of date previous kernel boot entries in $_dc_name"
        else
            check_item warn "previous kernel boot entries in $_dc_name are out of date (e.g. no modloop=): the next run rewrites them"
        fi
    done <"$AU_TMP/bootcfgs-check"
}

# True if the modloop file the running system uses was replaced on the
# media (the loop device's backing file is marked deleted) by something
# other than autoupgrade (whose own sets are recorded in the set info)
alpine_diskless_modloop_replaced() {
    _dm_loop=$(awk '$2 == "/.modloop" { print $1 }' "$AU_ROOT/proc/mounts" | head -n 1)
    _dm_loop=${_dm_loop##*/}

    case "$(cat "$AU_ROOT/sys/block/$_dm_loop/loop/backing_file" 2>/dev/null)" in
    *" (deleted)") ;;
    *) return 1 ;;
    esac

    _dm_rel=$(alpine_diskless_set_release)
    [ -z "$_dm_rel" ] || [ "$_dm_rel" = "$(kernel_running)" ]
}

# Called by the run after apk upgraded kernel packages
alpine_diskless_kernel_update() {
    if [ "$DISKLESS_KERNEL" != yes ]; then
        check_item warn "kernel packages changed; DISKLESS_KERNEL=no, the boot media keeps its kernel set"
        return 0
    fi

    _du_base=$(alpine_diskless_staging_base)

    # Writable for the whole step: update-kernel installs its tools on this
    # system through apk, whose cache is on the media, and the set ends up
    # there
    alpine_diskless_media_rw || return 1

    # A directory that fstab knows and that is not mounted (noauto)
    if alpine_diskless_staging_ondemand "$_du_base"; then

        if ! alpine_diskless_staging_mount "$_du_base"; then
            check_item fail "DISKLESS_STAGING $_du_base is in fstab but cannot be mounted, see $AU_LOG_FILE"
            return 1
        fi

        check_item info "$_du_base mounted for the build (as fstab says), unmounted after it"
    fi

    # RAM: inside the run's own temporary directory
    if [ "$_du_base" = "${TMPDIR:-/tmp}" ]; then
        _du_top="$AU_TMP/kernel"
        mkdir -p "$_du_top"
    elif [ ! -d "$AU_ROOT$_du_base" ]; then
        check_item fail "DISKLESS_STAGING directory $_du_base does not exist (is the disk mounted?)"
        return 1
    elif alpine_diskless_staging_unmounted "$_du_base"; then
        check_item fail "DISKLESS_STAGING $_du_base is not on a mounted disk (it would fill RAM): is its filesystem mounted?"
        return 1
    elif ! _du_top=$(mktemp -d "$AU_ROOT$_du_base/.autoupgrade-kernel.XXXXXX"); then
        check_item fail "cannot create a staging directory in $_du_base"
        return 1
    else
        cleanup_add "rm -rf '$_du_top'"
    fi

    _du_staging="$_du_top/set"
    _du_free=$(alpine_diskless_free_kb "$_du_top")
    _du_free=$((${_du_free:-0} / 1024))
    _du_need=$(($(alpine_diskless_staging_kb) / 1024))
    _du_from=$(wc -l <"$AU_LOG_FILE" 2>/dev/null | tr -d ' ')

    if [ "$_du_free" -lt "$_du_need" ]; then
        check_item warn "building the new kernel set in $_du_base: $_du_free MB free, about $_du_need MB needed, it may not fit"
    else
        check_item info "building the new kernel set in $_du_base ($_du_free MB free, about $_du_need MB needed); this takes minutes"
    fi

    if ! alpine_diskless_build "$_du_staging"; then

        if [ -e "$AU_TMP/update-kernel.nospace" ]; then
            rm -f -- "$AU_TMP/update-kernel.nospace"
            check_item fail "update-kernel ran out of room in $_du_base ($_du_free MB were free, the estimate was $_du_need MB): the boot media is unchanged. Give the build more room (DISKLESS_STAGING: a directory on a disk, more than $((_du_free * 5 / 4)) MB) and run again; see $AU_LOG_FILE"
        else
            # Its last words, where they were not shown as they came
            if [ ! -t 1 ] && [ "$AU_VERBOSE" != 1 ]; then
                tail -n "+$((${_du_from:-0} + 1))" "$AU_LOG_FILE" 2>/dev/null |
                    grep -v -e '^[0-9-]* [0-9:]* \[' -e '^$' -e '^\[.*%$' | tail -n 3 |
                    while IFS= read -r _du_line; do
                        printf '         | %s\n' "$_du_line"
                    done
            fi

            check_item fail "update-kernel failed, see $AU_LOG_FILE"
        fi

        return 1
    fi

    if ! alpine_diskless_verify_set "$_du_staging"; then

        if [ "$INITRAMFS_FIX" = yes ] && [ -n "${AU_VERIFY_ABSENT:-}" ]; then
            check_item warn "rebuilding with the missing modules added to the mkinitfs features"
            alpine_initramfs_features_add "$AU_VERIFY_ABSENT" "$AU_TMP/kv-resolved"
            rm -rf -- "${_du_staging:?}"

            if ! alpine_diskless_build "$_du_staging" || ! alpine_diskless_verify_set "$_du_staging"; then
                check_item fail "the new kernel set failed verification, the boot media is unchanged"
                return 1
            fi
        else

            if [ -n "${AU_VERIFY_LOST_CRIT:-}" ]; then
                check_item info "the package with$AU_VERIFY_LOST_CRIT for the $(alpine_flavor) kernel goes into DISKLESS_MODULE_PKGS"
            fi

            check_item fail "the new kernel set failed verification, the boot media is unchanged"
            return 1
        fi
    fi

    alpine_diskless_media_rw || return 1
    alpine_diskless_install_set "$_du_staging" "$AU_DISKLESS_NEW_KVER"
}

# State across the reboot. /var/lib/autoupgrade is in RAM on a diskless
# system, so the reboot that --post-boot reports on would take with it what
# it needs (reboot_expected, reboot_tried, undelivered notifications). Right
# before such a reboot state and spool go into one file on the boot media;
# the first run after the boot takes them back. A /var/lib on disk is left
# alone

# The file on the boot media
alpine_diskless_state_file() {
    printf '%s/autoupgrade-state.tar\n' "$(alpine_diskless_media)"
}

# True when the state directory is on a tmpfs (the longest mount point in
# /proc/mounts that contains it)
alpine_diskless_state_volatile() {
    awk -v d="${AU_STATE_DIR#"$AU_ROOT"}/" '
        index(d, ($2 == "/" ? "/" : $2 "/")) == 1 && length($2) >= best {
            best = length($2)
            fs = $3
        }
        END { exit !(fs == "tmpfs") }
    ' "$AU_ROOT/proc/mounts" 2>/dev/null
}

# Before the reboot: state and spool, with this boot's id, to the media
alpine_diskless_state_save() {
    if ! alpine_diskless_state_volatile; then
        return 0
    fi

    _ds_file=$(alpine_diskless_state_file)
    boot_id >"$AU_STATE_DIR/state/saved_boot_id"

    if ! alpine_diskless_media_rw || ! tar -C "$AU_STATE_DIR" -cf "$_ds_file.tmp" state spool 2>>"$AU_LOG_FILE" ||
        ! sync || ! mv -f -- "$_ds_file.tmp" "$_ds_file"; then
        rm -f -- "$_ds_file.tmp"
        log WARN "could not keep the state on the boot media; the post-boot report will not know of this reboot"
        return 1
    fi

    sync
    log INFO "state kept on the boot media for the post-boot report"
}

# At the start of a run: the state saved before the reboot back into RAM,
# without replacing what this boot wrote already. A file saved in this
# same boot (the reboot did not happen) is stale and only removed
alpine_diskless_state_restore() {
    _dr_file=$(alpine_diskless_state_file)

    if [ ! -f "$_dr_file" ]; then
        return 0
    fi

    _dr_tmp="$AU_TMP/saved-state"
    rm -rf "$_dr_tmp"
    mkdir -p "$_dr_tmp"

    if tar -C "$_dr_tmp" -xf "$_dr_file" 2>>"$AU_LOG_FILE" &&
        [ "$(cat "$_dr_tmp/state/saved_boot_id" 2>/dev/null)" != "$(boot_id)" ]; then

        for _dr_dir in state spool; do

            for _dr_f in "$_dr_tmp/$_dr_dir"/*; do

                if [ -f "$_dr_f" ] && [ ! -e "$AU_STATE_DIR/$_dr_dir/${_dr_f##*/}" ]; then
                    cp -p -- "$_dr_f" "$AU_STATE_DIR/$_dr_dir/"
                fi
            done
        done

        rm -f -- "$AU_STATE_DIR/state/saved_boot_id"
        log INFO "state from before the reboot taken back from the boot media"
    fi

    if alpine_diskless_media_rw; then
        rm -f -- "$_dr_file"
    fi
}
