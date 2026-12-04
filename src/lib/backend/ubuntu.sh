#!/bin/sh
# ubuntu.sh - Ubuntu backend: the Debian backend (apt + systemd) where
# Ubuntu is the same, and its own release upgrade
#
# The daily run is Debian's: apt-get with phased updates left to apt,
# kernels from /boot, initramfs-tools, GRUB, /run/reboot-required. A
# release upgrade goes through do-release-upgrade, the tool Ubuntu
# supports for it: it switches the sources itself, disables third-party
# ones and knows the quirks of each step. autoupgrade does what is
# around it: the checks before, the snapshot, the fallback kernel, the
# reboot.

# One line description of the installed release: "Ubuntu 24.04.1 LTS
# (noble)"
ubuntu_release() {
    _ur_name=$(os_release_get PRETTY_NAME)
    printf '%s (%s)\n' "${_ur_name:-Ubuntu}" "${AU_OS_CODENAME:-no codename}"
}

# What /etc/update-manager/release-upgrades lets do-release-upgrade go
# to: lts (the default), normal or never
ubuntu_release_prompt() {
    _up_word=$(sed -n 's/^[[:space:]]*Prompt[[:space:]]*=[[:space:]]*//p' "$AU_ROOT/etc/update-manager/release-upgrades" 2>/dev/null |
        tail -n 1 | tr -d '[:space:]')
    printf '%s\n' "${_up_word:-lts}"
}

# The release do-release-upgrade would go to ("24.04.1"), nothing when
# there is none or the setting says never. Asks Canonical's meta-release
# list, so it needs the network
ubuntu_release_next() {
    if [ "$(ubuntu_release_prompt)" = never ] || ! have do-release-upgrade; then
        return 0
    fi

    LC_ALL=C do-release-upgrade -c 2>/dev/null </dev/null |
        sed -n "s/^New release '\([^' ]*\)[^']*' available.*/\1/p" | head -n 1
}

# What stops a release upgrade before it starts
ubuntu_release_blockers() {
    if ! have do-release-upgrade; then
        printf 'do-release-upgrade is not installed (apt-get install ubuntu-release-upgrader-core)\n'
    fi

    if [ "$(ubuntu_release_prompt)" = never ]; then
        printf 'Prompt=never in /etc/update-manager/release-upgrades\n'
    fi

    debian_release_blockers
}

# ubuntu_release_preflight TARGET - what the admin should know before
# do-release-upgrade runs
ubuntu_release_preflight() {
    release_item info "do-release-upgrade does the upgrade to $1 (non-interactive): it switches the sources, disables third-party ones (PPAs) and keeps changed config files; its own log is in /var/log/dist-upgrade"

    if [ -n "${SSH_CONNECTION:-}" ]; then
        release_item info "started over ssh: do-release-upgrade also starts an sshd on port 1022 for the time of the upgrade"
    fi

    if have snap && [ -n "$(snap list 2>/dev/null | sed 1d)" ]; then
        release_item info "snaps are not part of it: snapd keeps refreshing them by itself"
    fi
}

# Nothing is switched here: do-release-upgrade does it
ubuntu_release_switch() {
    log INFO "the sources are switched by do-release-upgrade"
}

# ubuntu_release_run TARGET - the release upgrade by do-release-upgrade.
# Fails when it fails, or when the system is not on a new release after
# it; what it said about why goes to $AU_TMP/upgrade-why
ubuntu_release_run() {
    _uu_was=$(os_release_get VERSION_ID)
    rm -f "$AU_TMP/upgrade-why"

    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 \
        do-release-upgrade -f DistUpgradeViewNonInteractive >>"$AU_LOG_FILE" 2>&1 </dev/null
    _uu_rc=$?
    _uu_now=$(os_release_get VERSION_ID)

    if [ "$_uu_rc" = 0 ] && [ -n "$_uu_now" ] && [ "$_uu_now" != "$_uu_was" ]; then
        log INFO "release upgrade from $_uu_was to $_uu_now done"
        return 0
    fi

    # What its own log says went wrong
    grep -h 'ERROR\|^E:' "$AU_ROOT/var/log/dist-upgrade/main.log" 2>/dev/null | tail -n 3 |
        sed 's/^[0-9-]* [0-9:,]* //' >"$AU_TMP/upgrade-why"

    if [ "$_uu_rc" = 0 ]; then
        printf 'do-release-upgrade ended without error, but the system is still on %s\n' "${_uu_was:-the same release}" >>"$AU_TMP/upgrade-why"
    fi

    return 1
}

# What the new release asks for before the reboot: nothing beyond what
# do-release-upgrade did
ubuntu_release_after() {
    check_item info "do-release-upgrade's log of it: /var/log/dist-upgrade/main.log"
}

# unattended-upgrades is on by default on Ubuntu: it upgrades too, and
# the two wait for each other on the apt lock
ubuntu_check_extra() {
    if grep -qs 'APT::Periodic::Unattended-Upgrade[[:space:]]*"1"' "$AU_ROOT"/etc/apt/apt.conf.d/*; then
        check_item info "unattended-upgrades also upgrades this host (APT::Periodic::Unattended-Upgrade \"1\"): the two wait for each other on the apt lock; to leave it to autoupgrade: dpkg-reconfigure -plow unattended-upgrades"
    fi
}

# Upgrading these restarts the container daemon and with it every
# container: Docker's packages and Ubuntu's own
ubuntu_disruptive_default() {
    echo "docker-ce containerd.io docker.io containerd"
}
