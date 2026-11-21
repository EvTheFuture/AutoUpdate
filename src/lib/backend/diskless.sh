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
#      moves to boot/backup/ (only if it is the one running) and the new
#      set takes its place
#   4. syslinux/grub configs on the media get an owned "previous kernel"
#      entry pointing to boot/backup/

# Root of the boot media
alpine_diskless_media() {
    printf '%s/media/%s\n' "$AU_ROOT" "$AU_ALPINE_MEDIA"
}

# Space for building a kernel set in KiB, an estimate: update-kernel unpacks
# the kernel, modules and firmware (about three times the compressed
# modloop), then writes the new set next to it
alpine_diskless_staging_kb() {
    _dsk_set=$(alpine_kernel_set_kb)
    printf '%s\n' "$((${_dsk_set:-0} * 5))"
}

# Free RAM for staging in KiB: the filesystem of the run's temporary
# directory (never inside AU_ROOT)
alpine_diskless_ram_free_kb() {
    df -Pk "${AU_TMP:-${TMPDIR:-/tmp}}" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

# Where the kernel set is built, as a path inside AU_ROOT: DISKLESS_STAGING
# as configured, or for auto RAM when it has room, else the boot media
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

        # The media also needs room for the new set and the fallback copy
        if [ "${_dsb_ram:-0}" -ge "$_dsb_need" ] || [ "${_dsb_media:-0}" -lt "$((_dsb_need * 2))" ]; then
            printf '%s\n' "${TMPDIR:-/tmp}"
        else
            printf '/media/%s\n' "$AU_ALPINE_MEDIA"
        fi
        ;;
    esac
}

# Info file of a kernel set directory
alpine_diskless_set_info() {
    printf '%s/autoupgrade-set.info\n' "$1"
}

# Release of the set in DIR (default: the current set on the media)
alpine_diskless_set_release() {
    sed -n 's/^release=//p' "$(alpine_diskless_set_info "${1:-$(alpine_diskless_media)/boot}")" 2>/dev/null | head -n 1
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

# alpine_diskless_kernel_pending PLANFILE - a plan line "kernel" when the
# repositories have a newer linux-<flavor> than the set on the boot media.
# A diskless host boots its kernel from the media and usually has no
# kernel package installed, so apk upgrade never mentions it; update-kernel
# fetches the package itself. Nothing when the plan already has the package
alpine_diskless_kernel_pending() {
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

    if grep -q '^verified=yes' "$(alpine_diskless_set_info "$(alpine_diskless_media)/boot")" 2>/dev/null; then
        check_item ok "$1: kernel set on the boot media was verified when it was built"
        return 0
    fi

    check_item fail "$1: kernel set on the boot media is not verified"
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

# Module packages built into the modloop: installed <name>-<flavor>
alpine_diskless_module_pkgs() {
    apk info 2>/dev/null | grep -- "-$1\$" | grep -v -x -e "linux-$1" -e "linux-firmware-$1"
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

# alpine_diskless_watch SHOW - every few seconds the step update-kernel is
# in: logged when it changes, shown with the time taken on a terminal
# (SHOW=1) when it changes and every minute. Runs until killed
alpine_diskless_watch() {
    _dw_step_s=${AU_TEST_WATCH_STEP:-5}
    _dw_start=$(date +%s)
    _dw_last=""
    _dw_next=60

    while sleep "$_dw_step_s"; do
        _dw_now=$(alpine_diskless_step)
        _dw_took=$(($(date +%s) - _dw_start))

        if [ "$_dw_now" = "$_dw_last" ] && [ "$_dw_took" -lt "$_dw_next" ]; then
            continue
        fi

        _dw_msg=$(printf 'kernel set: %s, %dm%02ds' "$_dw_now" $((_dw_took / 60)) $((_dw_took % 60)))

        if [ "$_dw_now" != "$_dw_last" ]; then
            log INFO "$_dw_msg"
        fi

        if [ "$1" = 1 ]; then
            printf '         %s\n' "$_dw_msg"
        fi

        _dw_last=$_dw_now
        _dw_next=$((_dw_took + 60))
    done
}

# alpine_diskless_build DIR - update-kernel into DIR
alpine_diskless_build() {
    _dk_flavor=$(alpine_flavor)
    set -- "$1" -f "$_dk_flavor"

    for _dk_pkg in $(alpine_diskless_module_pkgs "$_dk_flavor" | awk 'NF && !seen[$0]++'); do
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

    # The step that runs, every minute and when it changes; stopped below
    alpine_diskless_watch "$_dk_show" &
    _dk_watch=$!

    # Also when the run is stopped meanwhile
    cleanup_add "kill $_dk_watch 2>/dev/null"

    # update-kernel keeps its scratch files in TMPDIR, by default RAM. The
    # exit status is kept in a file, the pipe would lose it
    echo 1 >"$AU_TMP/update-kernel.rc"

    {
        TMPDIR=$_dk_work update-kernel "$@" "$_dk_dir" 2>&1
        echo $? >"$AU_TMP/update-kernel.rc"
    } | alpine_diskless_output "$_dk_show"

    kill "$_dk_watch" 2>/dev/null
    wait "$_dk_watch" 2>/dev/null

    if [ "$(cat "$AU_TMP/update-kernel.rc")" != 0 ]; then
        rm -rf -- "${_dk_work:?}"
        return 1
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
            log WARN "the boot media has xen.gz but xen-hypervisor is not installed, the current xen.gz is kept"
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

# alpine_diskless_install_set STAGING KVER - copy, checksum, rotate, update
# the boot entries
alpine_diskless_install_set() {
    _di_media=$(alpine_diskless_media)
    _di_boot="$_di_media/boot"
    _di_new="$_di_boot/.autoupgrade-new"
    _di_flavor=$(alpine_flavor)
    rm -rf -- "${_di_new:?}"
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
    _di_current=$(alpine_diskless_set_release)

    # The current set becomes the fallback only if it is the running one;
    # an unbooted set is replaced and the fallback kept
    if [ -z "$_di_current" ] || [ "$_di_current" = "$(kernel_running)" ]; then
        rm -rf -- "${_di_boot:?}/backup.old"

        if [ -d "$_di_boot/backup" ]; then
            mv -- "$_di_boot/backup" "$_di_boot/backup.old" || return 1
        fi

        mkdir -p "$_di_boot/backup" || return 1

        for _di_name in $(alpine_diskless_set_names "$_di_flavor") autoupgrade-set.info; do

            if [ -e "$_di_boot/$_di_name" ]; then
                mv -- "$_di_boot/$_di_name" "$_di_boot/backup/" || return 1
            fi
        done

        # The hypervisor is copied, not moved: when the new set brings no
        # xen.gz (xen-hypervisor not installed in RAM) the current one must
        # stay, or the Xen entry would boot nothing
        for _di_xen in "$_di_boot"/xen*.gz; do

            if [ -f "$_di_xen" ]; then
                cp -p -- "$_di_xen" "$_di_boot/backup/" || return 1
            fi
        done

        if [ ! -f "$_di_boot/backup/autoupgrade-set.info" ]; then
            printf 'release=%s\n' "$(kernel_running)" >"$_di_boot/backup/autoupgrade-set.info"
        fi

        rm -rf -- "${_di_boot:?}/backup.old"
    else
        check_item info "the current set $_di_current never booted, it is replaced and the fallback kept"
    fi

    for _di_file in "$_di_new"/*; do

        if [ -e "$_di_file" ]; then
            rm -rf -- "${_di_boot:?}/${_di_file##*/}"
            mv -- "$_di_file" "$_di_boot/" || return 1
        fi
    done

    rmdir -- "$_di_new" 2>/dev/null
    printf 'release=%s\nverified=yes\nbuilt=%s\n' "$2" "$(date '+%Y-%m-%d %H:%M')" >"$_di_boot/autoupgrade-set.info"
    sync

    if [ -d "$_di_boot/backup" ]; then
        _di_prev=$(alpine_diskless_set_release "$_di_boot/backup")
        alpine_diskless_bootcfgs >"$AU_TMP/bootcfgs"

        while IFS="$AU_TAB" read -r _di_cfg _di_type; do

            if bootcfg_update "$_di_cfg" "$_di_type" "Previous kernel ($_di_prev)"; then
                check_item ok "boot entry \"Previous kernel ($_di_prev)\" in ${_di_cfg#"$_di_media"/}"
            else
                check_item warn "could not add the previous kernel entry to ${_di_cfg#"$_di_media"/}"
            fi
        done <"$AU_TMP/bootcfgs"
    fi

    sync
    check_item ok "kernel set $2 installed on the boot media"
}

# alpine_diskless_bootcfg_check FIX - the owned "Previous kernel" entries
# must be what this version writes (older ones lacked modloop=, so the old
# kernel would mount the new modloop). FIX=1 rewrites them (a run)
alpine_diskless_bootcfg_check() {
    _dc_media=$(alpine_diskless_media)
    _dc_prev=$(alpine_diskless_set_release "$_dc_media/boot/backup")

    if [ -z "$_dc_prev" ]; then
        return 0
    fi

    alpine_diskless_bootcfgs >"$AU_TMP/bootcfgs-check"

    while IFS="$AU_TAB" read -r _dc_cfg _dc_type; do

        if ! grep -qxF "$AU_CFG_BEGIN" "$_dc_cfg"; then
            continue
        fi

        bootcfg_entry "$_dc_cfg" "$_dc_type" "Previous kernel ($_dc_prev)" >"$AU_TMP/bootcfg-want"
        bootcfg_block "$_dc_cfg" >"$AU_TMP/bootcfg-have"

        if cmp -s "$AU_TMP/bootcfg-want" "$AU_TMP/bootcfg-have"; then
            continue
        fi

        _dc_name=${_dc_cfg#"$_dc_media"/}

        if [ "$1" = 1 ] && alpine_diskless_media_rw && bootcfg_update "$_dc_cfg" "$_dc_type" "Previous kernel ($_dc_prev)"; then
            sync
            check_item ok "boot entry \"Previous kernel ($_dc_prev)\" in $_dc_name rewritten (it was out of date)"
        elif [ "$1" = 1 ]; then
            check_item warn "could not rewrite the out of date boot entry \"Previous kernel ($_dc_prev)\" in $_dc_name"
        else
            check_item warn "boot entry \"Previous kernel ($_dc_prev)\" in $_dc_name is out of date (e.g. no modloop=): the next run rewrites it"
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

    # RAM: inside the run's own temporary directory
    if [ "$_du_base" = "${TMPDIR:-/tmp}" ]; then
        _du_top="$AU_TMP/kernel"
        mkdir -p "$_du_top"
    elif [ ! -d "$AU_ROOT$_du_base" ]; then
        check_item fail "DISKLESS_STAGING directory $_du_base does not exist (is the disk mounted?)"
        return 1
    elif ! _du_top=$(mktemp -d "$AU_ROOT$_du_base/.autoupgrade-kernel.XXXXXX"); then
        check_item fail "cannot create a staging directory in $_du_base"
        return 1
    else
        cleanup_add "rm -rf '$_du_top'"
    fi

    _du_staging="$_du_top/set"
    check_item info "building the new kernel set in $_du_base"

    if ! alpine_diskless_build "$_du_staging"; then
        check_item fail "update-kernel failed, see $AU_LOG_FILE"
        return 1
    fi

    if ! alpine_diskless_verify_set "$_du_staging"; then

        if [ "$INITRAMFS_FIX" = yes ] && [ -n "${_kv_absent:-}" ]; then
            check_item warn "rebuilding with the missing modules added to the mkinitfs features"
            alpine_initramfs_features_add "$_kv_absent" "$AU_TMP/kv-resolved"
            rm -rf -- "${_du_staging:?}"

            if ! alpine_diskless_build "$_du_staging" || ! alpine_diskless_verify_set "$_du_staging"; then
                check_item fail "the new kernel set failed verification, the boot media is unchanged"
                return 1
            fi
        else
            check_item fail "the new kernel set failed verification, the boot media is unchanged"
            return 1
        fi
    fi

    alpine_diskless_media_rw || return 1
    alpine_diskless_install_set "$_du_staging" "$AU_DISKLESS_NEW_KVER"
}
