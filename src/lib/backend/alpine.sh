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

# words_line - join stdin lines with single spaces, no trailing space
words_line() {
    tr '\n' ' ' | sed 's/ *$//'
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
