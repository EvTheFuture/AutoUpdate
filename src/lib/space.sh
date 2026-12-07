#!/bin/sh
# space.sh - disk space checks: baseline floors and plan based estimates
#
# Requirements are collected with space_need PATH KB REASON, then summed
# per filesystem by space_evaluate, so /, /var and /boot on one filesystem
# are counted together.

# space_free_mb PATH - free space in MiB of the filesystem holding PATH
space_free_mb() {
    df -Pk "$AU_ROOT$1" 2>/dev/null | awk 'NR == 2 { print int($4 / 1024) }'
}

# space_free_kb PATH
space_free_kb() {
    df -Pk "$AU_ROOT$1" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

# space_mount PATH - mount point of the filesystem holding PATH
space_mount() {
    df -Pk "$AU_ROOT$1" 2>/dev/null | awk 'NR == 2 { print $6 }'
}

# space_free_inodes PATH - free inodes, empty when not reported (vfat,
# busybox builds without -i)
space_free_inodes() {
    df -Pi "$AU_ROOT$1" 2>/dev/null | awk 'NR == 2 && $4 ~ /^[0-9]+$/ && $2 > 0 { print $4 }'
}

# size_to_kb NUMBER UNIT - convert apt/pacman sizes (B, kB, MB, KiB, MiB, ...)
size_to_kb() {
    printf '%s %s\n' "$1" "$2" | tr -d ',' | awk '{
        n = $1
        u = $2
        if (u == "B") n = n / 1024
        else if (u == "MB" || u == "MiB" || u == "M") n = n * 1024
        else if (u == "GB" || u == "GiB" || u == "G") n = n * 1048576
        printf "%d\n", n
    }'
}

# Start a new list of requirements
space_need_reset() {
    : >"$AU_TMP/space-need"
    : >"$AU_TMP/space-credit"
    rm -f -- "$AU_TMP/space-reclaim"
}

# space_credit PATH KB WHAT - room on the filesystem of PATH that a run can
# make before the upgrade (WHAT goes, e.g. old kernel sets): counted when
# the filesystem is short without it
space_credit() {
    if [ "${2:-0}" -le 0 ] 2>/dev/null; then
        return 0
    fi

    printf '%s\t%s\t%s\n' "$(space_mount "$1")" "$2" "$3" >>"$AU_TMP/space-credit"
}

# space_need PATH KB REASON - add a requirement on the filesystem of PATH
space_need() {
    _sn_kb=${2:-0}

    if [ "$_sn_kb" -le 0 ] 2>/dev/null; then
        return 0
    fi

    _sn_mount=$(space_mount "$1")

    if [ -z "$_sn_mount" ]; then
        _sn_mount=/
    fi

    printf '%s\t%s\t%s\n' "$_sn_mount" "$_sn_kb" "$3" >>"$AU_TMP/space-need"
}

# Compare the collected requirements with the free space of each
# filesystem. Prints check items, returns 1 if one is short.
space_evaluate() {
    _se_rc=0

    if [ ! -s "$AU_TMP/space-need" ]; then
        return 0
    fi

    awk -F '\t' '
        {
            if (!($1 in kb))
                order[++n] = $1
            kb[$1] += $2
            why[$1] = (why[$1] == "" ? $3 : why[$1] ", " $3)
        }
        END {
            for (i = 1; i <= n; i++)
                printf "%s\t%.0f\t%s\n", order[i], kb[order[i]], why[order[i]]
        }
    ' "$AU_TMP/space-need" >"$AU_TMP/space-sum"

    while IFS="$AU_TAB" read -r _se_mount _se_kb _se_why; do

        # The mount point is a real path, AU_ROOT does not apply again
        _se_free=$(df -Pk "$_se_mount" 2>/dev/null | awk 'NR == 2 { print $4 }')

        # The tests say what is free
        if [ -n "${AU_TEST_SPACE_FREE_KB:-}" ]; then
            _se_free=$AU_TEST_SPACE_FREE_KB
        fi
        _se_need_mb=$(((_se_kb + 1023) / 1024))

        if [ -z "$_se_free" ]; then
            check_item warn "$_se_mount: cannot determine free space (needs $_se_need_mb MB)"
        elif [ "$_se_free" -ge "$_se_kb" ]; then
            check_item ok "$_se_mount: needs $_se_need_mb MB ($_se_why), $((_se_free / 1024)) MB free"
        else
            # Room that a run makes first (space_credit)
            _se_credit=$(awk -F '\t' -v m="$_se_mount" '$1 == m { s += $2 } END { printf "%.0f", s }' "$AU_TMP/space-credit" 2>/dev/null)
            _se_what=$(awk -F '\t' -v m="$_se_mount" '$1 == m { printf "%s%s", (n++ ? ", " : ""), $3 }' "$AU_TMP/space-credit" 2>/dev/null)

            if [ "${_se_credit:-0}" -gt 0 ] && [ "$((_se_free + _se_credit))" -ge "$_se_kb" ]; then
                check_item ok "$_se_mount: needs $_se_need_mb MB ($_se_why), $((_se_free / 1024)) MB free, $(((_se_free + _se_credit) / 1024)) MB without $_se_what: a run removes them as far as needed, before the upgrade"
                printf '%s\t%s\n' "$_se_mount" "$_se_kb" >"$AU_TMP/space-reclaim"
            elif [ "${_se_credit:-0}" -gt 0 ]; then
                check_item fail "$_se_mount: needs $_se_need_mb MB ($_se_why), only $((_se_free / 1024)) MB free, $(((_se_free + _se_credit) / 1024)) MB without $_se_what"
                _se_rc=1
            else
                check_item fail "$_se_mount: needs $_se_need_mb MB ($_se_why), only $((_se_free / 1024)) MB free"
                _se_rc=1
            fi
        fi

        _se_inodes=$(df -Pi "$_se_mount" 2>/dev/null | awk 'NR == 2 && $4 ~ /^[0-9]+$/ && $2 > 0 { print $4 }')

        if [ -n "$_se_inodes" ] && [ "$_se_inodes" -lt "$MIN_FREE_INODES" ]; then
            check_item fail "$_se_mount: only $_se_inodes free inodes, minimum $MIN_FREE_INODES"
            _se_rc=1
        fi
    done <"$AU_TMP/space-sum"

    return "$_se_rc"
}

# Package cache directory of the backend, following the apk cache link
space_cache_dir() {
    case "$AU_BACKEND" in
    debian | ubuntu | proxmox) echo /var/cache/apt/archives ;;
    pikvm) echo /var/cache/pacman/pkg ;;
    alpine-*)

        if [ -L "$AU_ROOT/etc/apk/cache" ]; then
            readlink "$AU_ROOT/etc/apk/cache"
        else
            echo /var/cache/apk
        fi
        ;;
    *) echo / ;;
    esac
}

# space_plan PLANFILE KERNEL_CHANGE(0|1) - add the requirements of an
# upgrade. Prints a note when the backend cannot estimate package sizes.
space_plan() {
    _sp_est=""

    if be_has space_estimate; then
        _sp_est=$(be space_estimate "$1" 2>>"$AU_LOG_FILE")
    fi

    if [ -n "$_sp_est" ]; then
        _sp_dl=${_sp_est%% *}
        _sp_delta=${_sp_est#* }
        space_need "$(space_cache_dir)" "$_sp_dl" "downloads"

        # Unpacking needs the new files before the old ones are removed,
        # so a shrinking upgrade still counts the margin
        if [ "$_sp_delta" -lt 0 ]; then
            _sp_delta=0
        fi

        if [ "$AU_BACKEND" = alpine-diskless ]; then
            space_need / "$((_sp_delta + SPACE_MARGIN_MB * 1024))" "installed size + margin (RAM)"
        else
            space_need /usr "$((_sp_delta + SPACE_MARGIN_MB * 1024))" "installed size + margin"
        fi
    else
        check_item info "package sizes unknown for this backend, using the margin of $SPACE_MARGIN_MB MB"
        space_need /usr "$((SPACE_MARGIN_MB * 1024))" "margin"
    fi

    # The initramfs is built again (apk's trigger of mkinitfs) when
    # mkinitfs or a kernel package changes, in /tmp, often a small tmpfs:
    # when it fails there it is built again on the disk
    if [ "$AU_BACKEND" = alpine-sys ] && awk -F '\t' '$2 == "mkinitfs" || $2 ~ /^linux-/ { f = 1 } END { exit !f }' "$1" 2>/dev/null; then
        _sp_need=$(alpine_mkinitfs_tmp_kb)
        _sp_free=$(df -Pk "$AU_ROOT/tmp" 2>/dev/null | awk 'NR == 2 { print $4 + 0 }')

        if [ "${_sp_free:-0}" -lt "$_sp_need" ]; then
            check_item info "/tmp: $((${_sp_free:-0} / 1024)) MB free, building the initramfs may need about $((_sp_need / 1024)) MB: should it fail there, it is built again on the disk (/var/tmp)"
            space_need /var/tmp "$_sp_need" "an initramfs built on the disk"
        fi
    fi

    # A diskless host: the previous kernel sets older than the newest can
    # go when the boot media is short (for the downloads as for a new set)
    if [ "$AU_BACKEND" = alpine-diskless ]; then
        space_credit "/media/$AU_ALPINE_MEDIA" "$(alpine_diskless_reclaim_kb)" "the previous kernel sets older than the newest"
    fi

    if [ "$2" != 1 ] || ! be_has kernel_set_kb; then
        return 0
    fi

    _sp_set=$(be kernel_set_kb)
    _sp_set=${_sp_set:-0}

    # A new kernel set may be a bit larger than the current one
    _sp_new=$((_sp_set * 5 / 4))

    case "$AU_BACKEND" in
    alpine-diskless)
        # The current set becomes the fallback by a rename on the media: no
        # copy, the room of one new set is all it takes
        space_need "/media/$AU_ALPINE_MEDIA" "$_sp_new" "new kernel set"

        # A staging directory that is mounted for the build only is looked
        # at then: now it would be counted on the RAM root
        if [ "$DISKLESS_KERNEL" = yes ] && ! alpine_diskless_staging_ondemand "$(alpine_diskless_staging_base)"; then
            space_need "$(alpine_diskless_staging_base)" "$(alpine_diskless_staging_kb)" "building the kernel set (DISKLESS_STAGING: a directory on a disk gives it room)"
        fi
        ;;
    alpine-sys | pikvm)
        space_need /boot "$((_sp_new + _sp_set))" "new kernel set + fallback copy"
        _sp_mod=$(du -sk "$AU_ROOT/lib/modules/$(kernel_running)" 2>/dev/null | awk '{ print $1 }')
        space_need /lib/modules "${_sp_mod:-0}" "fallback copy of modules"
        ;;
    *)
        space_need /boot "$_sp_new" "new kernel and initrd"
        ;;
    esac
}
