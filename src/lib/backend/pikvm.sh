#!/bin/sh
# pikvm.sh - PiKVM OS backend: Arch Linux ARM, pacman, read-only root

# One line description of the installed release
pikvm_release() {
    _pr_kvmd=$(pacman -Q kvmd 2>/dev/null | awk '{ print $2 }')
    printf 'PiKVM OS (Arch Linux ARM), kvmd %s\n' "${_pr_kvmd:-unknown}"
}

# Directory with a private copy of the sync databases
pikvm_dbpath() {
    printf '%s\n' "$AU_RUN_DIR/pacdb"
}

# Refresh the sync databases into a private dbpath on tmpfs. The system
# databases stay untouched: no remount of the read-only root is needed and
# the system is never left in a "synced but not upgraded" state.
pikvm_refresh() {
    _pf_db=$(pikvm_dbpath)
    mkdir -p "$_pf_db" || return 1
    ln -sfn /var/lib/pacman/local "$_pf_db/local" || return 1
    pacman -Sy --dbpath "$_pf_db" --logfile /dev/null >>"$AU_LOG_FILE" 2>&1
}

# Package manager sanity checks, problems on stdout
pikvm_health() {
    if [ -e "$AU_ROOT/var/lib/pacman/db.lck" ] && ! pgrep -x pacman >/dev/null 2>&1; then
        printf 'stale pacman lock: /var/lib/pacman/db.lck\n'
        return 1
    fi

    return 0
}

# Turn "pacman -Qu" output into plan lines: action<TAB>name<TAB>old<TAB>new
pikvm_parse_qu() {
    awk -v OFS='\t' '$3 == "->" && $5 != "[ignored]" { print "upgrade", $1, $2, $4 }'
}

# Print the pending changes as plan lines. pacman -Qu exits 1 when there
# is nothing to upgrade, so its exit code is not an error signal.
pikvm_plan() {
    pacman -Qu --dbpath "$(pikvm_dbpath)" 2>>"$AU_LOG_FILE" | pikvm_parse_qu
}

# A kvmd upgrade restarts kvmd and drops open remote console sessions
pikvm_disruptive_default() {
    echo "kvmd kvmd-platform-*"
}

# True if a change of this package changes the kernel set
pikvm_is_kernel_pkg() {
    case "$1" in
    linux-rpi* | linux-firmware* | raspberrypi-bootloader* | raspberrypi-firmware*) return 0 ;;
    mkinitcpio*) return 0 ;;
    esac

    return 1
}
