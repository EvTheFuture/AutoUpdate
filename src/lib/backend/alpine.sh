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
alpine_parse_simulate() {
    awk -v OFS='\t' '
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

# Print the pending changes as plan lines
alpine_plan() {
    if ! _ap_out=$(apk upgrade --simulate 2>&1); then
        log ERROR "apk upgrade --simulate failed: $_ap_out"
        return 1
    fi

    printf '%s\n' "$_ap_out" | alpine_parse_simulate
}

# Upgrading these restarts the Docker daemon and with it every container
alpine_disruptive_default() {
    echo "docker docker-engine containerd"
}

# Kernel flavor of the running kernel (lts, virt, rpi, stable)
alpine_flavor() {
    uname -r | sed 's/.*-//'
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
