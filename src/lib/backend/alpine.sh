#!/bin/sh
# alpine.sh - Alpine Linux backend: apk + OpenRC, shared by sys and diskless mode

# Decide between sys mode (root on disk) and diskless/data mode (root in RAM)
alpine_detect_mode() {
    if [ "$(mount_fstype /)" = tmpfs ]; then
        AU_BACKEND="alpine-diskless"
        AU_BACKEND_PREFIXES="alpine_diskless alpine"

        if [ -r "$AU_ROOT/etc/lbu/lbu.conf" ]; then
            AU_ALPINE_MEDIA=$(sed -n 's/^[[:space:]]*LBU_MEDIA=//p' "$AU_ROOT/etc/lbu/lbu.conf" |
                tail -n 1 | tr -d "\"'")
        fi

        return 0
    fi

    AU_BACKEND="alpine-sys"
    AU_BACKEND_PREFIXES="alpine"
}

# Print the release branches (v3.22, edge, ...) of the untagged apk
# repositories, the ones apk upgrade uses. Tagged lines (@testing ...) only
# serve packages installed as name@tag and are listed by alpine_repo_tagged.
alpine_repo_branches() {
    sed -n \
        -e 's/#.*//' \
        -e '/^[[:space:]]*@/d' \
        -e 's|.*/\(v[0-9][0-9]*\.[0-9][0-9]*\)/.*|\1|p' \
        -e 's|.*/\(edge\)/.*|\1|p' \
        "$AU_ROOT/etc/apk/repositories" 2>/dev/null | sort -u
}

# Print the tagged repositories as @tag=branch
alpine_repo_tagged() {
    sed -n \
        -e 's/#.*//' \
        -e 's|^[[:space:]]*\(@[^[:space:]]*\)[[:space:]].*/\(v[0-9][0-9]*\.[0-9][0-9]*\)/.*|\1=\2|p' \
        -e 's|^[[:space:]]*\(@[^[:space:]]*\)[[:space:]].*/\(edge\)/.*|\1=\2|p' \
        "$AU_ROOT/etc/apk/repositories" 2>/dev/null | sort -u
}

# One line description of the installed release
alpine_release() {
    _ar_version=$(cat "$AU_ROOT/etc/alpine-release" 2>/dev/null)
    _ar_branches=$(alpine_repo_branches | words_line)
    _ar_tagged=$(alpine_repo_tagged | words_line)
    _ar_line="Alpine ${_ar_version:-unknown}, repositories: ${_ar_branches:-none found}"

    if [ -n "$_ar_tagged" ]; then
        _ar_line="$_ar_line, tagged: $_ar_tagged"
    fi

    printf '%s\n' "$_ar_line"
}

# Refresh the package index
alpine_refresh() {
    apk update >>"$AU_LOG_FILE" 2>&1
}

# Package manager sanity checks, problems on stdout
alpine_health() {
    _ah_rc=0

    if [ "$(alpine_repo_branches | wc -l)" -gt 1 ]; then
        printf 'untagged repositories mix several branches: %s\n' "$(alpine_repo_branches | words_line)"
        _ah_rc=1
    fi

    if ! apk info >/dev/null 2>&1; then
        printf 'apk cannot read its package database\n'
        _ah_rc=1
    fi

    return "$_ah_rc"
}

# Turn "apk upgrade --simulate" output into plan lines:
# action<TAB>name<TAB>old<TAB>new
# apk 3 (Alpine 3.23) pads the counter to the width of the total,
# "(  1/267)": the blanks go first, or every line before the last digit
# place was no plan line (the first 99 of 267 packages, musl among them)
alpine_parse_simulate() {
    awk -v OFS='\t' '
        /^\( +[0-9]/ { sub(/^\( +/, "(") }
        $1 ~ /^\([0-9]+\/[0-9]+\)$/ {
            old = $4
            new = $6
            gsub(/[()]/, "", old)
            gsub(/[()]/, "", new)

            if ($2 == "Upgrading")
                print "upgrade", $3, old, new
            else if ($2 == "Downgrading")
                print "downgrade", $3, old, new
            else if ($2 == "Installing")
                print "install", $3, "-", old
            else if ($2 == "Purging")
                print "remove", $3, old, "-"
            else if ($2 == "Reinstalling" || $2 == "Replacing")
                print "reinstall", $3, old, old
        }
    '
}

# Check items for a failed upgrade simulation: names in /etc/apk/world that
# no repository has (renamed or dropped in this release) block every
# upgrade until they are removed from world
alpine_plan_hint() {
    if [ ! -s "$AU_TMP/plan-error" ]; then
        return 0
    fi

    # Nothing wrong but apk's count: a mark of an earlier run
    if alpine_apk_marked "$AU_TMP/plan-error"; then
        check_item fail "apk counts $(sed -n 's/^\([0-9]*\) errors\{0,1\};.*/\1/p' "$AU_TMP/plan-error" | tail -n 1) error(s) of an earlier run (a script or trigger that failed, the one of mkinitfs in a full /tmp, say): apk fix clears it; a run of autoupgrade does it with /tmp on the disk"
        return 0
    fi

    awk '
        /\(no such package\):/ { name = $1; next }
        name != "" && /required by:/ && index($0, "world[" name "]") { print name }
        /^[^ ]/ { name = "" }
    ' "$AU_TMP/plan-error" | awk '!seen[$0]++' | while IFS= read -r _ph_name; do
        _ph_how="remove it from /etc/apk/world"

        if [ "$AU_BACKEND" = alpine-diskless ]; then
            _ph_how="$_ph_how and lbu commit"
        fi

        check_item fail "$_ph_name in /etc/apk/world is in no repository (renamed or dropped in this release?): $_ph_how"
    done
}

# alpine_apk_marked FILE - apk's output in FILE has no error of its own,
# only the count at its end ("1 error; ... in N packages"): packages apk
# marked when a script or trigger of theirs failed in an earlier run
alpine_apk_marked() {
    grep -q '^[0-9][0-9]* errors\{0,1\};' "$1" && ! grep -q 'ERROR:\|^ *[^ ].*(no such package)\|breaks:\|conflicts:' "$1"
}

# alpine_apk_fix - apk fix: what apk marked (a script or trigger that
# failed) runs again, with /tmp a directory on the disk in a mount
# namespace of its own (mkinitfs builds there: a small tmpfs is what
# failed it); without unshare in the /tmp there is
alpine_apk_fix() {
    _aaf_tmp=$(mktemp -d "$AU_ROOT/var/tmp/autoupgrade-apkfix.XXXXXX") || return 1

    # shellcheck disable=SC2016
    if have unshare; then
        unshare -m sh -c 'mount --make-rprivate / 2>/dev/null || mount --make-private / 2>/dev/null; mount --bind "$1" /tmp && apk fix' sh "$_aaf_tmp" >>"$AU_LOG_FILE" 2>&1 && _aaf_rc=0 || _aaf_rc=1
    else
        apk fix >>"$AU_LOG_FILE" 2>&1 && _aaf_rc=0 || _aaf_rc=1
    fi

    rm -rf "$_aaf_tmp"
    return "$_aaf_rc"
}

# Print the pending changes as plan lines. A run (not --check, not a dry
# run) whose only trouble is what apk marked in an earlier run has apk fix
# clear it first (alpine_apk_fix)
alpine_plan() {
    rm -f "$AU_TMP/plan-error"

    if ! _ap_out=$(apk upgrade ${AU_RELEASE_TARGET:+--available} --simulate 2>&1); then
        printf '%s\n' "$_ap_out" >"$AU_TMP/plan-error"

        if [ "$AU_MODE" != check ] && [ "$AU_DRY_RUN" != 1 ] && alpine_apk_marked "$AU_TMP/plan-error"; then
            log WARN "apk counts errors of an earlier run (a script or trigger that failed): apk fix first"

            if alpine_apk_fix && _ap_out=$(apk upgrade ${AU_RELEASE_TARGET:+--available} --simulate 2>&1); then
                check_item warn "apk had packages marked by a script or trigger that failed earlier: apk fix ran them again"
                rm -f "$AU_TMP/plan-error"
                printf '%s\n' "$_ap_out" | alpine_parse_simulate
                return 0
            fi
        fi

        log ERROR "apk upgrade --simulate failed: $_ap_out"
        return 1
    fi

    printf '%s\n' "$_ap_out" | alpine_parse_simulate
}

# Packages whose removal must stop an upgrade
alpine_protected_default() {
    echo "alpine-base apk-tools busybox openrc openssh openssh-server musl"
}

# The package for a need of notify_needs
alpine_dep_pkg() {
    case "$1" in
    dns) echo bind-tools ;;
    *) echo "$1" ;;
    esac
}

# alpine_install_pkgs PKG... - install packages; diskless Alpine also puts
# them in the apk cache for the next boot (lbu commit is the caller's)
alpine_install_pkgs() {
    apk add -q "$@" >>"$AU_LOG_FILE" 2>&1 || return 1

    if [ -L "$AU_ROOT/etc/apk/cache" ]; then
        apk cache download >>"$AU_LOG_FILE" 2>&1 || log WARN "apk cache download failed, the next boot may lack $*"
    fi
}

# alpine_upgrade HELD PLANFILE - apk upgrade (alpine_apk_upgrade). On a
# host with its root on disk, an upgrade whose only error was the trigger
# of mkinitfs (its build in a /tmp too small: a tmpfs of a VM with little
# RAM) builds the initramfs again on the disk and counts as done; the boot
# target is verified before any reboot as always. Diskless hosts build
# their kernel set elsewhere (DISKLESS_STAGING) and are left as they are
alpine_upgrade() {
    _au_from=$(wc -l <"$AU_LOG_FILE" 2>/dev/null || echo 0)

    if alpine_apk_upgrade "$1" "$2"; then
        return 0
    fi

    if [ "$AU_BACKEND" = alpine-sys ] && alpine_mkinitfs_repair "$_au_from"; then
        return 0
    fi

    return 1
}

# alpine_mkinitfs_tmp_kb - KiB mkinitfs needs to build an initramfs, an
# estimate: five times the largest initramfs in /boot (it is compressed,
# its files are not) and 20 MiB, 100 MiB at least
alpine_mkinitfs_tmp_kb() {
    _amt=$(find "$AU_ROOT/boot" -maxdepth 1 -name 'initramfs-*' -type f -exec du -k {} + 2>/dev/null | awk '$1 > m { m = $1 } END { print m + 0 }')
    _amt=$((_amt * 5 + 20480))

    if [ "$_amt" -lt 102400 ]; then
        _amt=102400
    fi

    echo "$_amt"
}

# alpine_mkinitfs_repair FROM - after apk failed (its output in the log
# from line FROM on): when its one error was the trigger of mkinitfs, each
# initramfs the trigger was at is built again with mkinitfs -t on the disk
# (/var/tmp), not in /tmp. True when that was so and all of them were built
alpine_mkinitfs_repair() {
    tail -n "+$(($1 + 1))" "$AU_LOG_FILE" >"$AU_TMP/apk-out" 2>/dev/null || return 1

    if ! grep -q 'mkinitfs.*trigger: exited with error' "$AU_TMP/apk-out" || ! grep -q '^1 error;' "$AU_TMP/apk-out"; then
        return 1
    fi

    sed -n 's,.*creating \(/[^ ]*\) for \([^ ]*\)$,\1 \2,p' "$AU_TMP/apk-out" | awk '!seen[$0]++' >"$AU_TMP/apk-initramfs"

    if [ ! -s "$AU_TMP/apk-initramfs" ]; then
        return 1
    fi

    _amr_need=$(alpine_mkinitfs_tmp_kb)
    _amr_free=$(df -Pk "$AU_ROOT/var/tmp" 2>/dev/null | awk 'NR == 2 { print $4 + 0 }')

    if [ "${_amr_free:-0}" -lt "$_amr_need" ]; then
        log ERROR "the mkinitfs trigger failed, and /var/tmp has $((${_amr_free:-0} / 1024)) MB free, not the $((_amr_need / 1024)) MB to build the initramfs there"
        return 1
    fi

    log WARN "the mkinitfs trigger failed (/tmp too small?): the initramfs is built again on the disk (/var/tmp)"

    # apk fix runs the trigger again with /tmp on the disk: that builds them
    # and clears apk's mark of the failure
    if alpine_apk_fix; then
        check_item warn "apk's trigger of mkinitfs failed in /tmp: run again with /tmp on the disk (apk fix), the initramfs built"
        return 0
    fi

    log WARN "apk fix did not do it: mkinitfs -t on the disk, apk keeps its mark of the failure (apk fix by hand)"

    while read -r _amr_file _amr_kv; do
        _amr_tmp=$(mktemp -d "$AU_ROOT/var/tmp/autoupgrade-mkinitfs.XXXXXX") || return 1

        if ! mkinitfs -t "$_amr_tmp" -o "$_amr_file" "$_amr_kv" >>"$AU_LOG_FILE" 2>&1; then
            rm -rf "$_amr_tmp"
            log ERROR "mkinitfs -t on the disk failed too for $_amr_kv: $_amr_file may not boot"
            return 1
        fi

        rm -rf "$_amr_tmp"
        log INFO "$_amr_file built again for $_amr_kv"
        check_item warn "the initramfs of $_amr_kv was built again on the disk: apk's trigger of mkinitfs failed in /tmp"
    done <"$AU_TMP/apk-initramfs"
}

# alpine_apk_upgrade HELD PLANFILE - apk upgrade; with HELD packages only
# the other planned packages are named, so apk leaves the held ones alone
alpine_apk_upgrade() {
    # A release upgrade updates apk itself first, then everything
    if [ -n "${AU_RELEASE_TARGET:-}" ]; then
        apk add --upgrade apk-tools >>"$AU_LOG_FILE" 2>&1 || return 1
        apk upgrade --available >>"$AU_LOG_FILE" 2>&1
        return
    fi

    if [ -z "$1" ]; then
        apk upgrade >>"$AU_LOG_FILE" 2>&1
        return
    fi

    # Not the kernel set of a diskless host, that is not a package here
    _au_names=$(awk -F '\t' '$1 != "remove" && $1 != "install" && $1 != "kernel" { print $2 }' "$2" | while IFS= read -r _au_name; do

        if ! pkg_in_list "$_au_name" "$1"; then
            printf '%s\n' "$_au_name"
        fi
    done)

    if [ -z "$_au_names" ]; then
        log INFO "only held packages pending, nothing to upgrade now"
        return 0
    fi

    # shellcheck disable=SC2086
    apk upgrade $_au_names >>"$AU_LOG_FILE" 2>&1
}

# Kernel the machine boots next: the release of the installed kernel
# package of the running flavor
alpine_kernel_target() {
    cat "$AU_ROOT/usr/share/kernel/$(alpine_flavor)/kernel.release" 2>/dev/null
}

# alpine_kernel_image KVER - one image per flavor
alpine_kernel_image() {
    printf '%s/vmlinuz-%s\n' "$(alpine_boot_dir)" "$(alpine_flavor)"
}

# alpine_initramfs_file KVER
alpine_initramfs_file() {
    printf '%s/initramfs-%s\n' "$(alpine_boot_dir)" "$(alpine_flavor)"
}

# mkinitfs feature that brings a module together with its tools
alpine_feature_for_module() {
    case "$1" in
    dm_mod) echo lvm ;;
    dm_crypt) echo cryptsetup ;;
    zfs | spl) echo zfs ;;
    md_mod | raid*) echo raid ;;
    nvme) echo nvme ;;
    *) return 1 ;;
    esac
}

# alpine_initramfs_fix KVER "NAMES" RESOLVED - add the features, rebuild
alpine_initramfs_fix() {
    alpine_initramfs_features_add "$2" "$3"
    _aif_free=$(df -Pk "$AU_ROOT/tmp" 2>/dev/null | awk 'NR == 2 { print $4 + 0 }')

    # Too little room in /tmp (a small tmpfs): built on the disk
    if [ "$AU_BACKEND" = alpine-sys ] && [ "${_aif_free:-0}" -lt "$(alpine_mkinitfs_tmp_kb)" ] &&
        _aif_tmp=$(mktemp -d "$AU_ROOT/var/tmp/autoupgrade-mkinitfs.XXXXXX"); then
        mkinitfs -t "$_aif_tmp" -o "$(alpine_initramfs_file "$1")" "$1" >>"$AU_LOG_FILE" 2>&1 && _aif_rc=0 || _aif_rc=1
        rm -rf "$_aif_tmp"
        return "$_aif_rc"
    fi

    mkinitfs -o "$(alpine_initramfs_file "$1")" "$1" >>"$AU_LOG_FILE" 2>&1
}

# alpine_initramfs_features_add "NAMES" RESOLVED - enable mkinitfs features
# for device mapper, crypt, ZFS and md, list other modules in the feature
# "autoupgrade"
alpine_initramfs_features_add() {
    _af_conf="$AU_ROOT/etc/mkinitfs/mkinitfs.conf"
    _af_feat="$AU_ROOT/etc/mkinitfs/features.d/autoupgrade.modules"
    _af_features=$(sed -n 's/^features="\(.*\)"/\1/p' "$_af_conf" 2>/dev/null)
    _af_add=""

    for _af_mod in $1; do

        if _af_f=$(alpine_feature_for_module "$_af_mod"); then
            _af_add="$_af_add $_af_f"
            continue
        fi

        _af_path=$(grep "/$_af_mod\.ko" "$3" | head -n 1)

        if [ -z "$_af_path" ]; then
            _af_path=$(awk -v m="$_af_mod" '{ n = $0; sub(/.*\//, "", n); sub(/\.ko.*/, "", n); gsub(/-/, "_", n); if (n == m) { print; exit } }' "$3")
        fi

        if [ -n "$_af_path" ]; then
            mkdir -p "${_af_feat%/*}"

            if ! grep -qx "${_af_path%.ko*}.ko*" "$_af_feat" 2>/dev/null; then
                printf '%s\n' "${_af_path%.ko*}.ko*" >>"$_af_feat"
            fi

            _af_add="$_af_add autoupgrade"
        fi
    done

    # shellcheck disable=SC2086
    alpine_mkinitfs_features_enable $_af_add
}

# The features in /etc/mkinitfs/mkinitfs.conf, one line
alpine_mkinitfs_features() {
    sed -n 's/^features="\(.*\)"/\1/p' "$AU_ROOT/etc/mkinitfs/mkinitfs.conf" 2>/dev/null | tail -n 1
}

# alpine_mkinitfs_features_enable FEATURE... - add features to mkinitfs.conf
alpine_mkinitfs_features_enable() {
    _ae_conf="$AU_ROOT/etc/mkinitfs/mkinitfs.conf"
    _ae_features=$(alpine_mkinitfs_features)

    for _ae_f in "$@"; do

        case " $_ae_features " in
        *" $_ae_f "*) ;;
        *) _ae_features="$_ae_features $_ae_f" ;;
        esac
    done

    _ae_features=$(printf '%s\n' "$_ae_features" | awk '{ $1 = $1; print }')

    if [ -f "$_ae_conf" ]; then
        sed "s/^features=.*/features=\"$_ae_features\"/" "$_ae_conf" >"$_ae_conf.tmp" &&
            mv -f "$_ae_conf.tmp" "$_ae_conf"
    else
        mkdir -p "${_ae_conf%/*}"
        printf 'features="%s"\n' "$_ae_features" >"$_ae_conf"
    fi

    log INFO "mkinitfs features now: $_ae_features"
}

# alpine_is_feature NAME - NAME is a mkinitfs feature (features.d)
alpine_is_feature() {
    [ -e "$AU_ROOT/etc/mkinitfs/features.d/$1.modules" ] || [ -e "$AU_ROOT/etc/mkinitfs/features.d/$1.files" ]
}

# alpine_feature_progs NAME - the programs of a feature: the bin and sbin
# entries of features.d/NAME.files without globs (config files are shared
# by features), as listed
alpine_feature_progs() {
    sed -n '/[*?[]/d; /bin\//p' "$AU_ROOT/etc/mkinitfs/features.d/$1.files" 2>/dev/null
}

# alpine_feature_pkg NAME - the package with the programs of a feature
alpine_feature_pkg() {
    case "$1" in
    lvm) echo lvm2 ;;
    raid) echo mdadm ;;
    btrfs) echo btrfs-progs ;;
    xfs) echo xfsprogs ;;
    cryptsetup | zfs | kms) echo "$1" ;;
    esac
}

# alpine_listing_has LISTING PROG - an initramfs listing has a program by
# its name in a bin or sbin directory (/sbin or /usr/sbin alike)
alpine_listing_has() {
    awk -v n="${2##*/}" '{ sub(/^\.?\//, "") } $0 ~ "(^|/)s?bin/" n "$" { f = 1 } END { exit !f }' "$1"
}

# alpine_features_in_initramfs LISTING - features whose programs are in an
# initramfs listing
alpine_features_in_initramfs() {
    for _ai_files in "$AU_ROOT"/etc/mkinitfs/features.d/*.files; do
        [ -f "$_ai_files" ] || continue
        _ai_name=${_ai_files##*/}
        _ai_name=${_ai_name%.files}

        # base is always built in
        if [ "$_ai_name" = base ]; then
            continue
        fi

        for _ai_prog in $(alpine_feature_progs "$_ai_name"); do

            if alpine_listing_has "$1" "$_ai_prog"; then
                printf '%s\n' "$_ai_name"
                break
            fi
        done
    done
}

# alpine_feature_programs_check LEVEL LISTING NAME FEATURE... - the
# programs of the features against this system and an initramfs listing
# (NAME in the messages). LEVEL need: a feature the boot needs, missing
# programs fail. LEVEL opt: a feature that is only configured (mkinitfs
# leaves out what is not installed, e.g. mdadm for the default raid):
# not installed is a note, installed but not in the initramfs a warning.
# LEVEL new: a new initramfs must have every installed one. Returns 1 on
# a failure
alpine_feature_programs_check() {
    _ap_level=$1
    _ap_list=$2
    _ap_name=$3
    shift 3
    _ap_rc=0

    for _ap_f in "$@"; do
        _ap_host=""
        _ap_absent=""

        for _ap_prog in $(alpine_feature_progs "$_ap_f"); do

            if [ ! -e "$AU_ROOT/${_ap_prog#/}" ]; then
                _ap_host="${_ap_host:+$_ap_host }/${_ap_prog#/}"
            elif [ -n "$_ap_list" ] && ! alpine_listing_has "$_ap_list" "$_ap_prog"; then
                _ap_absent="${_ap_absent:+$_ap_absent }${_ap_prog##*/}"
            fi
        done

        if [ -n "$_ap_host" ]; then
            _ap_pkg=$(alpine_feature_pkg "$_ap_f")
            _ap_how=""

            if [ -n "$_ap_pkg" ]; then
                _ap_how=", apk add $_ap_pkg"

                if [ "$AU_BACKEND" = alpine-diskless ]; then
                    _ap_how="$_ap_how and lbu commit"
                fi
            fi

            case "$_ap_level" in
            need)
                check_item fail "mkinitfs feature $_ap_f is needed and needs $_ap_host, not installed here$_ap_how"
                _ap_rc=1
                ;;
            opt)
                log INFO "mkinitfs feature $_ap_f: $_ap_host not installed, the initramfs is built without it"
                ;;
            esac
        fi

        if [ -n "$_ap_absent" ]; then

            case "$_ap_level" in
            opt)
                check_item warn "$_ap_name lacks the $_ap_f programs: $_ap_absent (built before they were installed?); the next kernel set gets them"
                ;;
            *)
                check_item fail "$_ap_name lacks the $_ap_f programs: $_ap_absent"
                _ap_rc=1
                ;;
            esac
        fi
    done

    return "$_ap_rc"
}

# alpine_initramfs_features_check FIX(0|1) - the next initramfs is built
# from the features in mkinitfs.conf (also by update-kernel on diskless):
# it must keep the features the current initramfs has (its LVM, crypt, ZFS,
# raid tools) and those named in INITRAMFS_EXTRA_MODULES. FIX=1 with
# INITRAMFS_FIX=yes adds them.
alpine_initramfs_features_check() {
    _ac_initrd=$(alpine_initramfs_file)
    _ac_features=$(alpine_mkinitfs_features)
    _ac_want=""
    rm -f "$AU_TMP/initrd-now"

    if [ -s "$_ac_initrd" ] && initramfs_list "$_ac_initrd" | sed 's|^\./||; s|^/||' >"$AU_TMP/initrd-now"; then
        # bootchart (the ISO's initramfs has it) only records the boot:
        # nothing needs it kept
        _ac_want=$(alpine_features_in_initramfs "$AU_TMP/initrd-now" | grep -vx bootchart | words_line)
    fi

    for _ac_name in $INITRAMFS_EXTRA_MODULES; do

        if alpine_is_feature "$_ac_name"; then
            _ac_want="$_ac_want $_ac_name"
        fi
    done

    # shellcheck disable=SC2086
    _ac_want=$(printf '%s\n' $_ac_want | awk 'NF && !seen[$0]++' | words_line)
    _ac_missing=""

    for _ac_f in $_ac_want; do

        case " $_ac_features " in
        *" $_ac_f "*) ;;
        *) _ac_missing="${_ac_missing:+$_ac_missing }$_ac_f" ;;
        esac
    done

    if [ -z "$_ac_missing" ]; then

        if [ -n "$_ac_want" ]; then
            check_item ok "mkinitfs features keep: $_ac_want"
        fi
    elif [ "$1" = 1 ] && [ "$INITRAMFS_FIX" = yes ]; then
        # shellcheck disable=SC2086
        alpine_mkinitfs_features_enable $_ac_missing
        check_item warn "added to the mkinitfs features (the current initramfs has them): $_ac_missing"
    else
        check_item warn "the next initramfs would lack: $_ac_missing (in the current initramfs or INITRAMFS_EXTRA_MODULES, not in the features of /etc/mkinitfs/mkinitfs.conf)"
    fi

    # The features with programs (lvm, cryptsetup, ...): mkinitfs copies them
    # from this system. Needed: the ones the current initramfs has and those
    # in INITRAMFS_EXTRA_MODULES; the others are only configured. Not on
    # diskless: update-kernel builds the initramfs in its own root, the
    # programs needed after boot come from the apkovl world
    if [ "$AU_BACKEND" = alpine-diskless ]; then
        return 0
    fi

    _ac_need=""
    _ac_opt=""

    for _ac_f in $_ac_want; do

        if [ -n "$(alpine_feature_progs "$_ac_f")" ]; then
            _ac_need="$_ac_need $_ac_f"
        fi
    done

    for _ac_f in $(alpine_mkinitfs_features); do

        case " $_ac_want " in
        *" $_ac_f "*) continue ;;
        esac

        if [ -n "$(alpine_feature_progs "$_ac_f")" ]; then
            _ac_opt="$_ac_opt $_ac_f"
        fi
    done

    _ac_listing=""

    if [ -s "$AU_TMP/initrd-now" ]; then
        _ac_listing="$AU_TMP/initrd-now"
    fi

    _ac_rc=0

    # shellcheck disable=SC2086
    alpine_feature_programs_check need "$_ac_listing" "${_ac_initrd#"$AU_ROOT"}" $_ac_need || _ac_rc=1
    # shellcheck disable=SC2086
    alpine_feature_programs_check opt "$_ac_listing" "${_ac_initrd#"$AU_ROOT"}" $_ac_opt
    return "$_ac_rc"
}

# alpine_initramfs_programs_verify INITRD - a newly built initramfs has the
# programs of the mkinitfs features that are installed; returns 1 when not
alpine_initramfs_programs_verify() {
    _av_progs=""

    for _av_f in $(alpine_mkinitfs_features); do

        if [ -n "$(alpine_feature_progs "$_av_f")" ]; then
            _av_progs="$_av_progs $_av_f"
        fi
    done

    if [ -z "$_av_progs" ]; then
        return 0
    fi

    if ! initramfs_list "$1" | sed 's|^\./||; s|^/||' >"$AU_TMP/initrd-new"; then
        check_item fail "cannot read the new initramfs"
        return 1
    fi

    # shellcheck disable=SC2086
    alpine_feature_programs_check new "$AU_TMP/initrd-new" "the new initramfs" $_av_progs
}

# Name patterns of config files a package upgrade left for merging
alpine_conffile_patterns() {
    echo "*.apk-new"
}

# True if the running kernel's modules were removed by the upgrade
alpine_reboot_flagged() {
    [ ! -d "$AU_ROOT/lib/modules/$(kernel_running)" ]
}

# Upgrading these restarts the Docker daemon and with it every container
alpine_disruptive_default() {
    echo "docker docker-engine containerd"
}

# Kernel flavor of the running kernel (lts, virt, rpi, stable)
alpine_flavor() {
    kernel_running | sed 's/.*-//'
}

# Directory holding the kernel set: /boot, or boot/ on the diskless media
alpine_boot_dir() {
    if [ "$AU_BACKEND" = alpine-diskless ]; then
        printf '%s\n' "$AU_ROOT/media/$AU_ALPINE_MEDIA/boot"
    else
        printf '%s\n' "$AU_ROOT/boot"
    fi
}

# Size of the current kernel set in KiB
alpine_kernel_set_kb() {
    _ak_flavor=$(alpine_flavor)
    _ak_dir=$(alpine_boot_dir)
    du -ck "$_ak_dir/vmlinuz-$_ak_flavor" "$_ak_dir/initramfs-$_ak_flavor" "$_ak_dir/modloop-$_ak_flavor" \
        "$_ak_dir/System.map-$_ak_flavor" "$_ak_dir/config-$_ak_flavor" "$_ak_dir"/xen*.gz \
        "$_ak_dir/dtbs-$_ak_flavor" 2>/dev/null | awk '$2 == "total" { print $1 }'
}

# APKINDEX files of the configured repositories (apk v2 index format)
alpine_index_files() {
    for _ai_dir in "$AU_ROOT/var/cache/apk" "$AU_ROOT/etc/apk/cache"; do

        for _ai_file in "$_ai_dir"/APKINDEX.*.tar.gz; do

            if [ -f "$_ai_file" ]; then
                printf '%s\n' "$_ai_file"
            fi
        done
    done | sort -u
}

# alpine_space_estimate PLANFILE - "download_kb delta_kb" from the S: and
# I: fields of the new versions in APKINDEX and of the installed versions
# in the apk database. Fails when a planned package is not in the index.
alpine_space_estimate() {
    _ae_files=$(alpine_index_files)

    if [ -z "$_ae_files" ]; then
        return 1
    fi

    for _ae_file in $_ae_files; do
        tar -xzOf "$_ae_file" APKINDEX 2>/dev/null
        echo
    done >"$AU_TMP/apkindex"

    awk -F '\t' -v plan="$1" -v index_file="$AU_TMP/apkindex" '
        FILENAME == plan {
            # The kernel set of a diskless host is built in its staging place
            if ($1 == "kernel")
                next
            if ($1 != "remove") {
                want[$2] = $4
                nwant++
            }
            if ($1 != "install")
                old[$2] = 1
            next
        }

        # Index and installed database: "X:value" records, blank line ends one
        /^P:/ { p = substr($0, 3) }
        /^V:/ { v = substr($0, 3) }
        /^S:/ { s = substr($0, 3) }
        /^I:/ { i = substr($0, 3) }

        /^$/ {
            if (FILENAME == index_file && (p in want) && want[p] == v && !(p in found)) {
                found[p] = 1
                nfound++
                dl += s
                inst += i
            } else if (FILENAME != index_file && (p in old)) {
                oldinst += i
            }
            p = v = s = i = ""
        }

        END {
            if (nfound < nwant)
                exit 1
            printf "%d %d\n", dl / 1024, (inst - oldinst) / 1024
        }
    ' "$1" "$AU_TMP/apkindex" "$AU_ROOT/lib/apk/db/installed"
}

# True if this package is part of the boot loader chain
alpine_is_bootloader_pkg() {
    case "$1" in
    syslinux | grub | grub-* | systemd-boot*) return 0 ;;
    esac

    return 1
}

# True if a change of this package changes the kernel set (kernel,
# out-of-tree modules, hypervisor, firmware, initramfs generator)
alpine_is_kernel_pkg() {
    case "$1" in
    linux-lts | linux-virt | linux-stable | linux-rpi* | linux-firmware*) return 0 ;;
    *-lts | *-virt | *-stable | *-rpi) return 0 ;;
    xen-hypervisor | mkinitfs) return 0 ;;
    esac

    return 1
}

# ---- diskless mode overrides (prefix alpine_diskless) ----

# Command used to remount the boot media, overridable for the tests
alpine_mount_cmd() {
    printf '%s\n' "${AU_MOUNT_CMD:-mount}"
}

# The same for unmounting
alpine_umount_cmd() {
    printf '%s\n' "${AU_UMOUNT_CMD:-umount}"
}

# Remount the boot media read-write for the rest of the run
alpine_diskless_media_rw() {
    _am_mp="/media/$AU_ALPINE_MEDIA"

    case " $(awk -v m="$_am_mp" '$2 == m { print $4 }' "$AU_ROOT/proc/mounts" | tr ',' ' ') " in
    *" rw "*) return 0 ;;
    esac

    if ! $(alpine_mount_cmd) -o remount,rw "$_am_mp" >>"$AU_LOG_FILE" 2>&1; then
        log ERROR "cannot remount $_am_mp read-write"
        return 1
    fi

    cleanup_add "sync; $(alpine_mount_cmd) -o remount,ro '$_am_mp' >>'$AU_LOG_FILE' 2>&1"
}

# alpine_firewall_install CMD - the commands of iptables or ip6tables,
# installed again: under their own name, or with iptables, which has
# both from 3.19 on
alpine_firewall_install() {
    log INFO "firewall: apk add $1"

    if ! apk add "$1" >>"$AU_LOG_FILE" 2>&1; then
        apk add iptables >>"$AU_LOG_FILE" 2>&1 || return 1
    fi
}

# True if lbu reports uncommitted changes
alpine_diskless_lbu_dirty() {
    [ -n "$(lbu status 2>/dev/null)" ]
}

# alpine_diskless_run_begin - what lbu has not saved, read once before
# the run changes anything: a release upgrade switches
# /etc/apk/repositories and a kernel change can add mkinitfs features, and
# neither is a change of somebody else that the run must not commit
alpine_diskless_run_begin() {
    if [ "${AU_LBU_BEFORE_SET:-0}" = 1 ]; then
        return 0
    fi

    AU_LBU_BEFORE=$(lbu status 2>/dev/null)
    AU_LBU_BEFORE_SET=1

    if [ -n "$AU_LBU_BEFORE" ]; then
        log INFO "lbu has changes that are not saved, before this run: $(alpine_diskless_lbu_list "$AU_LBU_BEFORE")"
    fi
}

# True if lbu had changes that were not saved before this run (as
# alpine_diskless_run_begin read them; read now when it did not run)
alpine_diskless_lbu_dirty_before() {
    if [ "${AU_LBU_BEFORE_SET:-0}" = 1 ]; then
        [ -n "$AU_LBU_BEFORE" ]
        return
    fi

    alpine_diskless_lbu_dirty
}

# alpine_diskless_lbu_list [STATUS] - what lbu has not saved (or the lines
# of lbu status given), at most three of them on one line
alpine_diskless_lbu_list() {
    if [ $# -gt 0 ]; then
        _ll_all=$(printf '%s\n' "$1" | awk 'NF { print $NF }')
    else
        _ll_all=$(lbu status 2>/dev/null | awk 'NF { print $NF }')
    fi

    _ll_n=$(printf '%s\n' "$_ll_all" | grep -c .)
    printf '%s' "$(printf '%s\n' "$_ll_all" | head -n 3 | paste -s -d ' ' -)"

    if [ "$_ll_n" -gt 3 ]; then
        printf ' and %s more' "$((_ll_n - 3))"
    fi
}

# alpine_diskless_upgrade_guard - before the upgrade: with changes lbu had
# not saved before the run and LBU_COMMIT=auto, the run commits nothing, and the next
# boot brings back the system of the last commit. A release upgrade or a
# new kernel set would then leave the boot media with a kernel set (and
# its hypervisor) for a system that is not there: neither is done
alpine_diskless_upgrade_guard() {
    if [ "$LBU_COMMIT" != auto ] || ! alpine_diskless_lbu_dirty_before; then
        return 0
    fi

    # A kernel set is built only with DISKLESS_KERNEL=yes; without it the
    # media keeps the one it has
    _ug_release=${AU_RELEASE_TARGET:-}${AU_RELEASE_INTENT:-}

    if [ -z "$_ug_release" ] && { [ "${AU_PLAN_KERNEL:-0}" != 1 ] || [ "$DISKLESS_KERNEL" != yes ]; }; then
        return 0
    fi

    _ug_what="the release upgrade"

    if [ -z "$_ug_release" ]; then
        _ug_what="an upgrade with a new kernel set"
    fi

    check_item fail "lbu has changes that are not saved (${AU_LBU_BEFORE:+$(alpine_diskless_lbu_list "$AU_LBU_BEFORE")}): $_ug_what would not be committed, and the next boot would bring back the old system with the new kernel set on the boot media. Look at them (lbu diff), save them (lbu commit), then run again"
}

# alpine_reboot_veto - a reason not to reboot by itself, and true: an
# installed system that ZFSBootMenu boots, where it would start the saved
# previous kernel and not the regular one. The property is set first when
# that is autoupgrade's to do
alpine_reboot_veto() {
    zbm_pin >/dev/null

    if ! zbm_applies || [ "$(zbm_boots)" = regular ]; then
        return 1
    fi

    printf "ZFSBootMenu would boot the saved previous kernel %s-lkg, not %s (org.zfsbootmenu:kernel is '%s' on %s): set it to '%s', then reboot (b)\n" \
        "$(zbm_kernel)" "$(zbm_kernel)" "$(zbm_prop org.zfsbootmenu:kernel)" "$(zbm_root)" "$(zbm_want)"
}

# alpine_diskless_reboot_veto - a reboot loads the system of the last lbu
# commit: while lbu has changes that are not saved, none. Changes this run
# made after its own commit (it committed, so there were none before) are
# committed again first
alpine_diskless_reboot_veto() {
    if ! alpine_diskless_lbu_dirty; then
        return 1
    fi

    if [ "${AU_DISKLESS_COMMITTED:-0}" = 1 ]; then
        log INFO "lbu: changes after the commit of this run, committed again: $(alpine_diskless_lbu_list)"
        alpine_diskless_media_rw >/dev/null 2>&1 || true

        if lbu commit >>"$AU_LOG_FILE" 2>&1 && ! alpine_diskless_lbu_dirty; then
            return 1
        fi
    fi

    printf 'lbu has changes that are not saved (%s): a reboot would bring back the system of the last lbu commit and lose them, the upgrade of this run with them when it was not committed. Look at them (lbu diff), save them (lbu commit), then reboot (b)\n' "$(alpine_diskless_lbu_list)"
}

# alpine_diskless_upgrade HELD PLANFILE - the media holds the apk cache, so
# it is writable during the upgrade; afterwards the cache is completed so
# the next boot installs the new versions, and lbu commit saves /etc
# (LBU_COMMIT=auto only when nothing else was uncommitted before)
alpine_diskless_upgrade() {
    alpine_diskless_media_rw || return 1
    _ad_dirty=0

    # As it was before the run: what the run changed itself since (the
    # package sources of a release upgrade) is committed with the upgrade
    if alpine_diskless_lbu_dirty_before; then
        _ad_dirty=1
    fi

    alpine_upgrade "$1" "$2" || return 1

    if [ -L "$AU_ROOT/etc/apk/cache" ] && ! apk cache download >>"$AU_LOG_FILE" 2>&1; then
        log ERROR "apk cache download failed, the next boot may install old versions"
        return 1
    fi

    case "$LBU_COMMIT" in
    no) return 0 ;;
    auto)

        if [ "$_ad_dirty" = 1 ]; then
            AU_RUN_NOTES="${AU_RUN_NOTES:-}lbu had uncommitted changes before the upgrade, so nothing was committed: you have to run lbu commit yourself (lbu status shows what is not saved)
"
            return 0
        fi
        ;;
    esac

    if ! lbu commit >>"$AU_LOG_FILE" 2>&1; then
        log ERROR "lbu commit failed"
        return 1
    fi

    AU_DISKLESS_COMMITTED=1
    alpine_diskless_cache_clean
}

# The package files of versions that are no longer installed leave the apk
# cache on the boot media: every upgrade adds its files there and nothing
# else takes the old ones away (a release upgrade leaves a whole release
# behind). Only after the upgrade was committed; a failure is a note in
# the log, the files do no harm
alpine_diskless_cache_clean() {
    if [ ! -L "$AU_ROOT/etc/apk/cache" ]; then
        return 0
    fi

    _cc_before=$(space_free_kb "/media/$AU_ALPINE_MEDIA")

    if ! apk cache clean >>"$AU_LOG_FILE" 2>&1; then
        log WARN "apk cache clean failed, old package files stay in the cache on the boot media"
        return 0
    fi

    sync
    _cc_after=$(space_free_kb "/media/$AU_ALPINE_MEDIA")
    _cc_mb=$(((${_cc_after:-0} - ${_cc_before:-0}) / 1024))
    log INFO "apk cache clean: $_cc_mb MB freed on the boot media"

    if [ "$_cc_mb" -ge 1 ]; then
        AU_RUN_INFO="${AU_RUN_INFO:-}apk cache on the boot media: $_cc_mb MB of package versions that are no longer installed removed
"
    fi
}

# On diskless hosts the kernel runs from the boot media and its modules
# from the modloop, so apk does not remove them
alpine_diskless_reboot_flagged() {
    return 1
}
