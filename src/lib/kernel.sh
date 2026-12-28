#!/bin/sh
# kernel.sh - boot target kernel and verification of what it needs to boot
#
# Kb is the kernel the machine boots next. Before a reboot into Kb:
#   R  modules needed to reach the root filesystem (filesystem type and the
#      block stack from sysfs: dm-crypt, LVM, md, ZFS vdevs, disk drivers)
#      must exist for Kb and be in its initramfs
#   M  modules loaded right now must exist for Kb; critical ones (ZFS,
#      device mapper, md, Xen backends) are a failure, others a warning
# Dependencies come from Kb's modules.dep and modules.builtin.

# Normalise a module path or name: basename, no .ko(.gz|.xz|.zst), "-" as "_"
kmod_name() {
    printf '%s\n' "$@" | sed -e 's|.*/||' -e 's/\.ko\..*$//' -e 's/\.ko$//' | tr '-' '_'
}

# Modules directory of a kernel release
kmod_dir() {
    if [ -n "${AU_KMOD_DIR:-}" ] && [ -f "$AU_KMOD_DIR/modules.dep" ]; then
        printf '%s\n' "$AU_KMOD_DIR"
        return 0
    fi

    for _kd_base in "$AU_ROOT/lib/modules" "$AU_ROOT/usr/lib/modules"; do

        if [ -f "$_kd_base/$1/modules.dep" ]; then
            printf '%s\n' "$_kd_base/$1"
            return 0
        fi
    done

    return 1
}

# kmod_resolve KVER NAME... - print the module paths needed for the names
# including dependencies, "BUILTIN name" and "MISSING name" lines
kmod_resolve() {
    _kr_dir=$(kmod_dir "$1") || return 1
    shift

    {
        printf '%s\n' "$@" | sed 's/^/WANT /'
        sed 's/^/BUILTIN_IDX /' "$_kr_dir/modules.builtin" 2>/dev/null
        sed 's/^/DEP /' "$_kr_dir/modules.dep"
    } | awk '
        function norm(p) {
            sub(/.*\//, "", p)
            sub(/\.ko(\.[a-z]+)?$/, "", p)
            gsub(/-/, "_", p)
            return p
        }

        $1 == "WANT" { want[++nw] = $2; next }
        $1 == "BUILTIN_IDX" { builtin[norm($2)] = 1; next }

        $1 == "DEP" {
            path = $2
            sub(/:$/, "", path)
            name = norm(path)
            file[name] = path
            d = ""
            for (i = 3; i <= NF; i++)
                d = d " " norm($i)
            deps[name] = d
        }

        function add(n,    k, parts, i) {
            if (n in seen)
                return
            seen[n] = 1
            if (n in builtin) {
                print "BUILTIN " n
                return
            }
            if (!(n in file)) {
                print "MISSING " n
                return
            }
            print file[n]
            k = split(deps[n], parts, " ")
            for (i = 1; i <= k; i++)
                add(parts[i])
        }

        END {
            for (j = 1; j <= nw; j++)
                add(want[j])
        }
    '
}

# Block device name (sda2, dm-0) of the filesystem mounted on MOUNTPOINT
blk_name_of_mount() {
    _bn_majmin=$(mountpoint -d "$AU_ROOT$1" 2>/dev/null)

    if [ -z "$_bn_majmin" ] || [ ! -e "$AU_ROOT/sys/dev/block/$_bn_majmin" ]; then
        return 1
    fi

    _bn_path=$(readlink -f "$AU_ROOT/sys/dev/block/$_bn_majmin")
    printf '%s\n' "${_bn_path##*/}"
}

# blk_walk NAME - NAME and everything below it: slaves of dm/md devices,
# the disk of a partition
blk_walk() {
    _bw_sys="$AU_ROOT/sys/class/block/$1"
    printf '%s\n' "$1"

    for _bw_slave in "$_bw_sys"/slaves/*; do

        if [ -e "$_bw_slave" ]; then
            blk_walk "${_bw_slave##*/}"
        fi
    done

    if [ -e "$_bw_sys/partition" ]; then
        _bw_parent=$(readlink -f "$_bw_sys")
        _bw_parent=${_bw_parent%/*}
        blk_walk "${_bw_parent##*/}"
    fi
}

# Modules of the drivers between a disk and the system bus (sysfs device
# chain), e.g. sd_mod, ahci; nvme; virtio_blk, virtio_pci; usb_storage
blk_disk_modules() {
    _bd_dev=$(readlink -f "$AU_ROOT/sys/class/block/$1/device" 2>/dev/null)

    while [ -n "$_bd_dev" ] && [ "$_bd_dev" != "$AU_ROOT/sys" ] && [ "$_bd_dev" != / ]; do

        if [ -e "$_bd_dev/driver/module" ]; then
            _bd_mod=$(readlink -f "$_bd_dev/driver/module")
            printf '%s\n' "${_bd_mod##*/}"
        fi

        _bd_dev=${_bd_dev%/*}
    done
}

# blk_modules NAME - modules needed for one device of the stack
blk_modules() {
    _bm_sys="$AU_ROOT/sys/class/block/$1"

    case "$1" in
    dm-*)
        echo dm_mod

        case "$(cat "$_bm_sys/dm/uuid" 2>/dev/null)" in
        CRYPT-*) echo dm_crypt ;;
        esac
        ;;
    md*)
        echo md_mod

        case "$(cat "$_bm_sys/md/level" 2>/dev/null)" in
        raid0) echo raid0 ;;
        raid1) echo raid1 ;;
        raid10) echo raid10 ;;
        raid4 | raid5 | raid6) echo raid456 ;;
        esac
        ;;
    loop*) echo loop ;;
    *)

        if [ ! -e "$_bm_sys/partition" ] && [ -e "$_bm_sys/device" ]; then
            blk_disk_modules "$1"
        fi
        ;;
    esac
}

# fs_modules FSTYPE MOUNT_OPTIONS - modules for a filesystem type
fs_modules() {
    case "$1" in
    ext2 | ext3 | ext4) echo ext4 ;;
    vfat)
        echo vfat

        case ",$2," in
        *,codepage=437,*) echo nls_cp437 ;;
        esac

        case ",$2," in
        *,iocharset=utf8,*) echo nls_utf8 ;;
        *,iocharset=iso8859-1,*) echo nls_iso8859_1 ;;
        esac
        ;;
    xfs | btrfs | f2fs | zfs | squashfs | iso9660 | exfat) echo "$1" ;;
    esac
}

# Mount points whose filesystems must be reachable from the initramfs
kernel_boot_mounts() {
    if [ "$AU_BACKEND" = alpine-diskless ]; then
        printf '/media/%s\n' "$AU_ALPINE_MEDIA"
    else
        echo /
    fi
}

# Print the required initramfs module names (R), one per line
kernel_required_modules() {
    if [ -n "${AU_TEST_REQUIRED_MODULES:-}" ]; then
        # shellcheck disable=SC2086
        printf '%s\n' $AU_TEST_REQUIRED_MODULES
        return 0
    fi

    for _kq_mp in $(kernel_boot_mounts); do
        _kq_line=$(awk -v m="$_kq_mp" '$2 == m { l = $0 } END { print l }' "$AU_ROOT/proc/mounts")
        _kq_dev=$(printf '%s\n' "$_kq_line" | awk '{ print $1 }')
        _kq_type=$(printf '%s\n' "$_kq_line" | awk '{ print $3 }')
        _kq_opts=$(printf '%s\n' "$_kq_line" | awk '{ print $4 }')
        fs_modules "$_kq_type" "$_kq_opts"

        if [ "$_kq_type" = zfs ]; then
            echo spl
            _kq_names=$(zpool status -P "${_kq_dev%%/*}" 2>/dev/null |
                awk '$1 ~ /^\/dev\// { print $1 }' | while IFS= read -r _kq_vdev; do
                _kq_real=$(readlink -f "$AU_ROOT$_kq_vdev" 2>/dev/null)
                printf '%s\n' "${_kq_real##*/}"
            done)
        else
            _kq_names=$(blk_name_of_mount "$_kq_mp")
        fi

        for _kq_name in $_kq_names; do

            for _kq_dev in $(blk_walk "$_kq_name"); do
                blk_modules "$_kq_dev"
            done
        done
    done

    if [ "$AU_BACKEND" = alpine-diskless ]; then
        printf 'loop\nsquashfs\n'
    fi

    # shellcheck disable=SC2086
    printf '%s\n' $INITRAMFS_EXTRA_MODULES
}

# kernel_init_rootfs - the type the initramfs will mount / with, when it is
# not the one it is mounted with now: its init mounts with the type blkid
# says of the device (an ext4 without a journal says ext2), unless
# rootfstype= on the command line names one. "TYPE DEVICE MOUNTED", or
# nothing
kernel_init_rootfs() {
    if [ "$AU_BACKEND" = alpine-diskless ] || ! have blkid; then
        return 0
    fi

    case " $(cat "$AU_ROOT/proc/cmdline" 2>/dev/null) " in
    *" rootfstype="*) return 0 ;;
    esac

    # The next boot has it, set where its command line is kept
    if kernel_next_rootfstype; then
        return 0
    fi

    _ki_line=$(awk '$2 == "/" { l = $0 } END { print l }' "$AU_ROOT/proc/mounts" 2>/dev/null)
    _ki_dev=$(printf '%s\n' "$_ki_line" | awk '{ print $1 }')
    _ki_mt=$(printf '%s\n' "$_ki_line" | awk '{ print $3 }')

    case "$_ki_dev" in
    /dev/*) ;;
    *) return 0 ;;
    esac

    _ki_it=$(blkid "$AU_ROOT$_ki_dev" 2>/dev/null | sed -n 's/.* TYPE="\([^"]*\)".*/\1/p' | head -n 1)

    if [ -n "$_ki_it" ] && [ "$_ki_it" != "$_ki_mt" ]; then
        printf '%s %s %s\n' "$_ki_it" "$_ki_dev" "$_ki_mt"
    fi
}

# kernel_cmdline_files - where the command line of the next boot is kept,
# that autoupgrade can change, a line each: "grub FILE" (a grub.cfg
# written by hand: its linux lines), "extlinux FILE"
# (/etc/update-extlinux.conf: default_kernel_opts), "default FILE"
# (/etc/default/grub for grub-mkconfig: GRUB_CMDLINE_LINUX)
kernel_cmdline_files() {
    _kc_grub=$AU_ROOT/boot/grub/grub.cfg

    if [ -f "$_kc_grub" ] && grep -q '^[[:space:]]*linux' "$_kc_grub"; then

        if grep -q '^### BEGIN /etc/grub.d/' "$_kc_grub"; then

            if [ -f "$AU_ROOT/etc/default/grub" ]; then
                echo "default $AU_ROOT/etc/default/grub"
            fi
        else
            echo "grub $_kc_grub"
        fi
    fi

    if [ -f "$AU_ROOT/etc/update-extlinux.conf" ] && [ -f "$AU_ROOT/boot/extlinux.conf" ]; then
        echo "extlinux $AU_ROOT/etc/update-extlinux.conf"
    fi
}

# kernel_next_rootfstype - true when every place the command line of the
# next boot is kept (at least one) names a rootfstype=
kernel_next_rootfstype() {
    kernel_cmdline_files >"$AU_TMP/cmdline-files"

    if [ ! -s "$AU_TMP/cmdline-files" ]; then
        return 1
    fi

    while read -r _kn_kind _kn_file; do

        case "$_kn_kind" in
        grub)
            if grep '^[[:space:]]*linux' "$_kn_file" | grep -qv 'rootfstype='; then
                return 1
            fi
            ;;
        extlinux)
            grep -q '^default_kernel_opts=.*rootfstype=' "$_kn_file" || return 1
            ;;
        default)
            grep -q '^GRUB_CMDLINE_LINUX=.*rootfstype=' "$_kn_file" || return 1
            ;;
        esac
    done <"$AU_TMP/cmdline-files"
}

# kernel_rootfstype_set TYPE - rootfstype=TYPE on the command line of the
# next boot, in every place it is kept (kernel_cmdline_files), each file
# saved to the state directory first; the files changed in
# AU_ROOTFSTYPE_FILES. False when there is no such place, or one failed
kernel_rootfstype_set() {
    AU_ROOTFSTYPE_FILES=""
    kernel_cmdline_files >"$AU_TMP/cmdline-files"

    if [ ! -s "$AU_TMP/cmdline-files" ]; then
        return 1
    fi

    mkdir -p "$AU_STATE_DIR/backup"

    while read -r _kt_kind _kt_file; do
        cp -p "$_kt_file" "$AU_STATE_DIR/backup/${_kt_file##*/}.$AU_RUN_ID" || return 1

        case "$_kt_kind" in
        grub)
            awk -v t="$1" '/^[ \t]*linux/ && !/rootfstype=/ { $0 = $0 " rootfstype=" t } { print }' "$_kt_file" >"$_kt_file.autoupgrade.tmp" &&
                file_replace "$_kt_file.autoupgrade.tmp" "$_kt_file" || return 1
            ;;
        extlinux)
            sed '/rootfstype=/!s/^\(default_kernel_opts="[^"]*\)"/\1 rootfstype='"$1"'"/' "$_kt_file" >"$_kt_file.autoupgrade.tmp" &&
                file_replace "$_kt_file.autoupgrade.tmp" "$_kt_file" || return 1

            if have update-extlinux; then
                update-extlinux >/dev/null 2>&1 || return 1
            fi
            ;;
        default)
            sed '/rootfstype=/!s/^\(GRUB_CMDLINE_LINUX="[^"]*\)"/\1 rootfstype='"$1"'"/' "$_kt_file" >"$_kt_file.autoupgrade.tmp" &&
                file_replace "$_kt_file.autoupgrade.tmp" "$_kt_file" || return 1

            if have update-grub; then
                update-grub >/dev/null 2>&1 || return 1
            elif have grub-mkconfig; then
                grub-mkconfig -o "$AU_ROOT/boot/grub/grub.cfg" >/dev/null 2>&1 || return 1
            fi
            ;;
        esac

        AU_ROOTFSTYPE_FILES="${AU_ROOTFSTYPE_FILES:+$AU_ROOTFSTYPE_FILES }${_kt_file#"$AU_ROOT"}"
        log INFO "rootfstype=$1 added to ${_kt_file#"$AU_ROOT"} (saved as $AU_STATE_DIR/backup/${_kt_file##*/}.$AU_RUN_ID)"
    done <"$AU_TMP/cmdline-files"

    kernel_next_rootfstype
}

# Modules currently loaded
kernel_loaded_modules() {
    awk '{ print $1 }' "$AU_ROOT/proc/modules" 2>/dev/null
}

# Loaded modules whose absence after a reboot breaks the system
kernel_critical_modules() {
    _kc_loaded=" $(kernel_loaded_modules | words_line) "

    {
        for _kc_mod in zfs spl dm_mod dm_crypt md_mod raid0 raid1 raid10 raid456 \
            xen_blkback xen_netback xen_gntdev xen_gntalloc xen_evtchn xen_privcmd xenfs \
            xen_blkfront xen_netfront; do

            case "$_kc_loaded" in
            *" $_kc_mod "*) printf '%s\n' "$_kc_mod" ;;
            esac
        done

        # Named ones count even when not loaded right now
        # shellcheck disable=SC2086
        kmod_name $CRITICAL_MODULES
    } | awk 'NF && !seen[$0]++'
}

# initramfs_magic FILE - compression of an initramfs image
initramfs_magic() {
    case "$(od -An -tx1 -N6 "$1" 2>/dev/null | tr -d ' \n')" in
    1f8b*) echo gzip ;;
    28b52ffd*) echo zstd ;;
    fd377a585a00) echo xz ;;
    02214c18*) echo lz4 ;;
    303730373031 | 303730373032) echo cpio ;;
    *) echo unknown ;;
    esac
}

# initramfs_unpacker FORMAT - the program that unpacks it
initramfs_unpacker() {
    case "$1" in
    cpio) echo cat ;;
    unknown) ;;
    *) echo "$1" ;;
    esac
}

# initramfs_why FILE - why initramfs_list could not list FILE
initramfs_why() {
    _iw_fmt=$(initramfs_magic "$1")
    _iw_tool=$(initramfs_unpacker "$_iw_fmt")

    if [ ! -e "$1" ]; then
        echo "missing"
    elif [ ! -r "$1" ]; then
        echo "not readable"
    elif [ -z "$_iw_tool" ]; then
        echo "unknown format"
    elif ! have "$_iw_tool"; then
        echo "$_iw_fmt image, $_iw_tool is not installed"
    elif ! have cpio && ! have bsdtar; then
        echo "listing it needs cpio, bsdtar or lsinitcpio"
    else
        echo "$_iw_fmt image, its contents cannot be listed"
    fi
}

# initramfs_list FILE - file names inside an initramfs image
initramfs_list() {
    if have lsinitramfs && [ "${AU_TEST_NO_LSINITRAMFS:-0}" != 1 ]; then
        lsinitramfs "$1" 2>/dev/null
        return
    fi

    # Arch and PiKVM: mkinitcpio's own lister
    if have lsinitcpio && [ "${AU_TEST_NO_LSINITRAMFS:-0}" != 1 ]; then
        lsinitcpio "$1" 2>/dev/null
        return
    fi

    # Arch has no cpio in its base, but bsdtar reads compressed archives
    if ! have cpio && have bsdtar; then
        bsdtar -tf "$1" 2>/dev/null
        return
    fi

    case "$(initramfs_magic "$1")" in
    gzip) gzip -dc "$1" ;;
    zstd) zstd -dcq "$1" ;;
    xz) xz -dc "$1" ;;
    lz4) lz4 -dc "$1" ;;
    cpio) cat "$1" ;;
    *) return 1 ;;
    esac 2>/dev/null | cpio -it 2>/dev/null
}

# Print the name of the version of a module file (modinfo -F version)
kmod_version() {
    modinfo -F version "$1" 2>/dev/null | head -n 1
}

# kmod_builtin_now NAME - true when NAME is compiled into the running
# kernel: /sys/module has it, but without the initstate of a loaded module
kmod_builtin_now() {
    [ -d "$AU_ROOT/sys/module/$1" ] && [ ! -e "$AU_ROOT/sys/module/$1/initstate" ]
}

# kernel_verify KVER FIX(0|1) - check items for a boot target, returns 1
# when the kernel must not be booted. For a caller that rebuilds: the
# modules its initramfs lacks in AU_VERIFY_ABSENT, the critical modules
# missing for it in AU_VERIFY_LOST_CRIT
kernel_verify() {
    _kv_ver=$1
    _kv_fix=$2
    _kv_rc=0
    _kv_absent=""
    _kv_list_rc=0
    _kv_lost_crit=""
    AU_VERIFY_ABSENT=""
    AU_VERIFY_LOST_CRIT=""

    if ! _kv_dir=$(kmod_dir "$_kv_ver"); then
        check_item fail "$_kv_ver: no modules.dep for this kernel"
        return 1
    fi

    if be_has kernel_image; then
        _kv_image=$(be kernel_image "$_kv_ver")

        if [ ! -s "$_kv_image" ]; then
            check_item fail "$_kv_ver: kernel image ${_kv_image#"$AU_ROOT"} missing or empty"
            _kv_rc=1
        elif ! xen_kernel_verify "$_kv_ver" "$_kv_image"; then
            _kv_rc=1
        fi
    fi

    # Modules needed for the root filesystem must exist for this kernel
    _kv_req=$(kernel_required_modules | awk 'NF && !seen[$0]++' | words_line)
    # shellcheck disable=SC2086
    kmod_resolve "$_kv_ver" $_kv_req >"$AU_TMP/kv-resolved"
    _kv_missing=""

    # A driver compiled into the kernel (no modules.builtin entry for bool
    # options such as the PCIe port driver) is not missing, nor is a mkinitfs
    # feature named in INITRAMFS_EXTRA_MODULES (checked on its own)
    for _kv_mod in $(awk '$1 == "MISSING" { print $2 }' "$AU_TMP/kv-resolved" | words_line); do

        if kmod_builtin_now "$_kv_mod"; then
            continue
        fi

        if be_has is_feature && be is_feature "$_kv_mod"; then
            continue
        fi

        _kv_missing="${_kv_missing:+$_kv_missing }$_kv_mod"
    done

    if [ -n "$_kv_missing" ]; then
        check_item fail "$_kv_ver: modules needed for the root filesystem do not exist: $_kv_missing"
        _kv_rc=1
    else
        check_item ok "$_kv_ver: root filesystem modules available: ${_kv_req:-none}"
    fi

    # They must also be in the initramfs, when the system uses one
    _kv_initrd=""

    if be_has initramfs_file; then
        _kv_initrd=$(be initramfs_file "$_kv_ver")
    fi

    if [ -n "$_kv_initrd" ]; then
        _kv_needed=$(grep -v -e '^BUILTIN ' -e '^MISSING ' "$AU_TMP/kv-resolved" | while IFS= read -r _kv_path; do
            kmod_name "$_kv_path"
        done | words_line)
        _kv_absent=$(initramfs_absent "$_kv_initrd" "$_kv_needed")
        _kv_list_rc=$?

        if [ "$_kv_list_rc" = 2 ]; then
            check_item fail "$_kv_ver: cannot read ${_kv_initrd#"$AU_ROOT"} ($(initramfs_why "$_kv_initrd"))"
            _kv_rc=1
        elif [ -n "$_kv_absent" ] && [ "$_kv_fix" = 1 ] && [ "$INITRAMFS_FIX" = yes ] && be_has initramfs_fix; then
            check_item warn "$_kv_ver: initramfs lacks $_kv_absent, rebuilding"

            if be initramfs_fix "$_kv_ver" "$_kv_absent" "$AU_TMP/kv-resolved"; then
                _kv_absent=$(initramfs_absent "$_kv_initrd" "$_kv_needed")
            fi

            if [ -n "$_kv_absent" ]; then
                check_item fail "$_kv_ver: initramfs still lacks: $_kv_absent"
                _kv_rc=1
            else
                check_item ok "$_kv_ver: initramfs rebuilt and now complete"
            fi
        elif [ -n "$_kv_absent" ]; then
            check_item fail "$_kv_ver: initramfs ${_kv_initrd#"$AU_ROOT"} lacks: $_kv_absent"
            _kv_rc=1
        else
            check_item ok "$_kv_ver: initramfs contains all root filesystem modules"
        fi
    fi

    # The initramfs mounts / with the type blkid says of its device: when
    # that is not the type it is mounted with now (an ext4 without a journal
    # is "ext2"), this kernel must serve that type from the initramfs or
    # itself, else / is not mounted at boot ("No such device")
    _kv_ir=""

    # (an initramfs that cannot be read failed above already)
    if [ -n "$_kv_initrd" ] && [ "$_kv_list_rc" != 2 ]; then
        _kv_ir=$(kernel_init_rootfs)
    fi

    if [ -n "$_kv_ir" ]; then
        _kv_it=${_kv_ir%% *}
        _kv_idev=${_kv_ir#* }
        _kv_imt=${_kv_idev#* }
        _kv_idev=${_kv_idev%% *}
        _kv_why="$_kv_ver: the initramfs mounts / as $_kv_it (what blkid says of $_kv_idev, mounted as $_kv_imt now)"
        _kv_tmod=$(awk -v a="fs-$_kv_it" '$1 == "alias" && $2 == a { print $3; exit }' "$_kv_dir/modules.alias" 2>/dev/null)
        _kv_tby=""

        if [ -n "$_kv_tmod" ] && kmod_resolve "$_kv_ver" "$_kv_tmod" | grep -q '^BUILTIN '; then
            _kv_tby="$_kv_tmod (built in)"
        elif [ -n "$_kv_tmod" ] && _kv_tabs=$(initramfs_absent "$_kv_initrd" "$_kv_tmod") && [ -z "$_kv_tabs" ]; then
            _kv_tby="$_kv_tmod in the initramfs"
        elif [ -z "$_kv_tmod" ] && tr '\000' '\n' <"$_kv_dir/modules.builtin.modinfo" 2>/dev/null | grep -q "[.]alias=fs-$_kv_it\$"; then
            _kv_tby="the kernel itself"
        fi

        # A journal again: tune2fs, on Alpine in e2fsprogs-extra
        _kv_tune="tune2fs -j $_kv_idev"

        case "$AU_BACKEND" in
        alpine*) _kv_tune="$_kv_tune (apk add e2fsprogs-extra)" ;;
        esac

        if [ -n "$_kv_tby" ]; then
            check_item ok "$_kv_why: served by $_kv_tby"
        elif [ "$_kv_fix" = 1 ] && [ "$AU_DRY_RUN" != 1 ] && kernel_rootfstype_set "$_kv_imt"; then
            # The command line of the next boot names the type: the init
            # mounts / as it is mounted now
            check_item warn "$_kv_ver: / would not have been mounted at boot as $_kv_it (blkid of $_kv_idev): rootfstype=$_kv_imt added to $AU_ROOTFSTYPE_FILES; a journal makes it $_kv_imt again: $_kv_tune"
        else
            _kv_files=$(kernel_cmdline_files | awk '{ sub(/^[^ ]+ /, ""); print }' | sed "s,^$AU_ROOT,," | words_line)
            _kv_how="add rootfstype=$_kv_imt to its command line"

            if [ -n "$_kv_files" ]; then
                _kv_how="a run that reboots adds rootfstype=$_kv_imt to $_kv_files"
            fi

            # The way out in the same line: lists of results show only it
            check_item fail "$_kv_ver: / would not mount at boot (the initramfs takes it as $_kv_it: blkid of $_kv_idev); fix: $_kv_how, or tune2fs -j $_kv_idev"
            check_item info "$_kv_ver: a journal makes $_kv_idev $_kv_imt again for blkid too: $_kv_tune"
            _kv_rc=1
        fi
    fi

    # Every module loaded now must exist for the new kernel, and the ones in
    # CRITICAL_MODULES, loaded or not
    _kv_crit=$(kernel_critical_modules | words_line)
    # shellcheck disable=SC2046,SC2086
    kmod_resolve "$_kv_ver" $(kernel_loaded_modules) $_kv_crit >"$AU_TMP/kv-loaded"
    _kv_lost=$(awk '$1 == "MISSING" { print $2 }' "$AU_TMP/kv-loaded" | words_line)
    _kv_lost_crit=""
    _kv_lost_other=""

    for _kv_mod in $_kv_lost; do

        case " $_kv_crit " in
        *" $_kv_mod "*) _kv_lost_crit="$_kv_lost_crit $_kv_mod" ;;
        *) _kv_lost_other="$_kv_lost_other $_kv_mod" ;;
        esac
    done

    if [ -n "$_kv_lost_crit" ]; then
        check_item fail "$_kv_ver: critical modules are missing:$_kv_lost_crit"
        _kv_rc=1
    elif [ -n "$_kv_crit" ]; then
        check_item ok "$_kv_ver: critical modules available: $_kv_crit"
    fi

    if [ -n "$_kv_lost_other" ]; then
        check_item warn "$_kv_ver: loaded modules missing for this kernel:$_kv_lost_other"
    fi

    # The ZFS module must match the installed ZFS tools
    case " $_kv_crit " in
    *" zfs "*) kernel_verify_zfs "$_kv_ver" || _kv_rc=1 ;;
    esac

    AU_VERIFY_ABSENT=$_kv_absent
    AU_VERIFY_LOST_CRIT=$_kv_lost_crit
    return "$_kv_rc"
}

# initramfs_absent IMAGE "NAMES" - names not present as modules in IMAGE;
# returns 2 if the image cannot be listed
initramfs_absent() {
    if ! initramfs_list "$1" >"$AU_TMP/initramfs-list" || [ ! -s "$AU_TMP/initramfs-list" ]; then
        return 2
    fi

    grep '\.ko' "$AU_TMP/initramfs-list" | while IFS= read -r _ia_path; do
        kmod_name "$_ia_path"
    done >"$AU_TMP/initramfs-mods"

    for _ia_name in $2; do

        if ! grep -qx "$_ia_name" "$AU_TMP/initramfs-mods"; then
            printf '%s\n' "$_ia_name"
        fi
    done | words_line
}

# kernel_verify_zfs KVER - zfs.ko version for KVER equals the zfs tools
kernel_verify_zfs() {
    _kz_path=$(grep '/zfs\.ko' "$AU_TMP/kv-loaded" | head -n 1)

    if [ -z "$_kz_path" ] || ! have zfs; then
        return 0
    fi

    _kz_mod=$(kmod_version "$(kmod_dir "$1")/$_kz_path")
    _kz_user=$(zfs version 2>/dev/null | head -n 1 | sed 's/^zfs-//')

    if [ -z "$_kz_mod" ] || [ -z "$_kz_user" ]; then
        return 0
    fi

    # On the running kernel that is how things are now, a reboot into it
    # changes nothing; a new kernel set with matching modules fixes it
    if [ "$_kz_mod" != "$_kz_user" ] && [ "$1" = "$(kernel_running)" ]; then
        check_item warn "$1: the running kernel's zfs module $_kz_mod differs from the zfs tools $_kz_user (a kernel update with matching modules fixes it)"
        return 0
    fi

    if [ "$_kz_mod" != "$_kz_user" ]; then
        check_item fail "$1: zfs module $_kz_mod does not match the zfs tools $_kz_user"
        return 1
    fi

    check_item ok "$1: zfs module matches the zfs tools ($_kz_user)"
}

# Describe a kernel change made outside autoupgrade that has not been
# booted yet; fails when there is none. Only meaningful when no reboot was
# recorded by autoupgrade itself.
kernel_external_change() {
    if be_has modloop_replaced && be modloop_replaced; then
        printf 'the kernel set on the boot media was replaced outside autoupgrade and has not been booted\n'
        return 0
    fi

    _ke_target=""

    if be_has kernel_target; then
        _ke_target=$(be kernel_target 2>/dev/null)
    fi

    if [ -n "$_ke_target" ] && [ "$_ke_target" != "$(kernel_running)" ]; then
        printf 'kernel %s was installed outside autoupgrade and has not been booted (running %s)\n' \
            "$_ke_target" "$(kernel_running)"
        return 0
    fi

    if be_has reboot_flagged && be reboot_flagged; then
        printf 'the system reports a pending reboot from changes made outside autoupgrade\n'
        return 0
    fi

    return 1
}

# Report section for --check and runs: the boot target and its check.
# FIX 1 lets the backend rebuild an incomplete initramfs. Returns 1 when
# the boot target must not be booted.
kernel_section() {
    if ! be_has kernel_target; then
        check_item info "boot target verification is not available for $AU_BACKEND"
        return 0
    fi

    _ks_target=$(be kernel_target)

    if [ -z "$_ks_target" ]; then
        check_item warn "cannot determine the kernel that boots next"
        return 0
    fi

    if [ "$_ks_target" = "$(kernel_running)" ]; then
        check_item info "boots next: $_ks_target (running)"
    else
        check_item info "boots next: $_ks_target (running $(kernel_running), reboot pending)"
    fi

    # A dom0: that grub starts Xen again
    _ks_rc=0
    grub_xen_check || _ks_rc=1

    # Features the next initramfs is built with (Alpine mkinitfs)
    if be_has initramfs_features_check; then
        be initramfs_features_check 0
    fi

    if be_has verify_target; then
        be verify_target "$_ks_target" "$1" || _ks_rc=1
        return "$_ks_rc"
    fi

    kernel_verify "$_ks_target" "$1" || _ks_rc=1
    return "$_ks_rc"
}
