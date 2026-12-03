#!/bin/sh
# debian.sh - Debian backend: apt + systemd

# One line description of the installed release
debian_release() {
    _dr_version=$(cat "$AU_ROOT/etc/debian_version" 2>/dev/null)
    printf 'Debian %s (%s)\n' "${_dr_version:-unknown}" "${AU_OS_CODENAME:-no codename}"
}

# Refresh the package lists. Error-Mode=any makes failed downloads fatal
# instead of a warning with exit code 0.
debian_refresh() {
    LC_ALL=C apt-get update -q -o APT::Update::Error-Mode=any >>"$AU_LOG_FILE" 2>&1
}

# Package manager sanity checks, problems on stdout; returns 2 when apt is
# in use by another process (not a problem of the system)
debian_health() {
    _dh_rc=0
    _dh_audit=$(LC_ALL=C dpkg --audit 2>&1)

    if [ -n "$_dh_audit" ]; then
        printf 'dpkg --audit reports problems:\n%s\n' "$_dh_audit"
        _dh_rc=1
    fi

    # A short apt-get update or install elsewhere is waited for
    if ! _dh_check=$(LC_ALL=C apt-get check -q -o DPkg::Lock::Timeout=60 2>&1); then

        case "$_dh_check" in
        *"Could not get lock"* | *"Unable to acquire the dpkg"*)
            _dh_pid=$(printf '%s\n' "$_dh_check" | sed -n 's/.*held by process \([0-9][0-9]*\).*/\1/p' | head -n 1)
            _dh_who=""

            if [ -n "$_dh_pid" ]; then
                _dh_cmd=$(tr '\0' ' ' <"$AU_ROOT/proc/$_dh_pid/cmdline" 2>/dev/null | sed 's/ *$//')
                _dh_who=" (PID $_dh_pid${_dh_cmd:+: $_dh_cmd})"
            fi

            printf 'apt is in use by another process%s for over a minute, apt-get check skipped\n' "$_dh_who"

            if [ "$_dh_rc" = 0 ]; then
                return 2
            fi
            ;;
        *)
            printf 'apt-get check failed:\n%s\n' "$_dh_check"
            _dh_rc=1
            ;;
        esac
    fi

    return "$_dh_rc"
}

# Turn "apt-get -s full-upgrade" output into plan lines:
# action<TAB>name<TAB>old<TAB>new
debian_parse_simulate() {
    awk -v OFS='\t' '
        $1 == "Inst" && $3 ~ /^\[/ {
            old = $3
            new = $4
            gsub(/\[|\]/, "", old)
            gsub(/[()]/, "", new)
            print "upgrade", $2, old, new
            next
        }

        $1 == "Inst" {
            new = $3
            gsub(/[()]/, "", new)
            print "install", $2, "-", new
            next
        }

        $1 == "Remv" || $1 == "Purg" {
            old = $3
            gsub(/\[|\]/, "", old)
            print "remove", $2, old, "-"
        }
    '
}

# Print the pending changes as plan lines
debian_plan() {
    if ! _dp_out=$(LC_ALL=C apt-get -s -o Debug::NoLocking=1 full-upgrade 2>&1); then
        log ERROR "apt-get -s full-upgrade failed: $_dp_out"
        return 1
    fi

    printf '%s\n' "$_dp_out" | debian_parse_simulate
}

# Packages whose removal must stop an upgrade
debian_protected_default() {
    echo "openssh-server sudo systemd systemd-sysv init apt dpkg"
}

# The package for a need of notify_needs
debian_dep_pkg() {
    case "$1" in
    dns) echo dnsutils ;;
    *) echo "$1" ;;
    esac
}

# debian_install_pkgs PKG... - install packages (the package lists are
# refreshed once when apt does not find one)
debian_install_pkgs() {
    set -- -y -q --no-install-recommends -o DPkg::Lock::Timeout=600 install "$@"

    if DEBIAN_FRONTEND=noninteractive LC_ALL=C apt-get "$@" >>"$AU_LOG_FILE" 2>&1; then
        return 0
    fi

    debian_refresh &&
        DEBIAN_FRONTEND=noninteractive LC_ALL=C apt-get "$@" >>"$AU_LOG_FILE" 2>&1
}

# debian_upgrade HELD PLANFILE - apt-get full-upgrade, keeping the HELD
# packages at their installed version through a temporary apt preferences
# file (no apt-mark state is left behind if the run is interrupted)
debian_upgrade() {
    set -- "$1" -y -q \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        -o DPkg::Lock::Timeout=600

    if [ -n "$1" ]; then
        _du_prefs="$AU_TMP/apt-preferences"

        {
            cat "$AU_ROOT/etc/apt/preferences" 2>/dev/null
            echo

            for _du_pkg in $1; do
                _du_ver=$(dpkg-query -W -f '${Version}' "$_du_pkg" 2>/dev/null)

                if [ -n "$_du_ver" ]; then
                    printf 'Package: %s\nPin: version %s\nPin-Priority: 1001\n\n' "$_du_pkg" "$_du_ver"
                fi
            done
        } >"$_du_prefs"

        set -- "$@" -o "Dir::Etc::Preferences=$_du_prefs"
    fi

    shift

    if [ -z "${AU_RELEASE_TARGET:-}" ]; then
        debian_apt "$@" full-upgrade
        return
    fi

    # A release upgrade goes in two steps, as the release notes describe.
    # A step that fails has left packages half installed: they are
    # configured, what is broken is repaired, and the upgrade is tried
    # once more the way the release notes say for that case
    _du_from=$(wc -c <"$AU_LOG_FILE" 2>/dev/null || echo 0)

    if ! debian_apt "$@" upgrade --without-new-pkgs; then
        log WARN "the first step of the release upgrade failed, repairing and going on"
        debian_apt_repair "$@"
    fi

    if debian_apt "$@" full-upgrade; then
        return 0
    fi

    log WARN "the release upgrade failed, repairing and trying once more"
    debian_apt_repair "$@"

    if debian_apt "$@" -o APT::Immediate-Configure=0 full-upgrade; then
        AU_RUN_NOTES="${AU_RUN_NOTES}the release upgrade failed at first and went through after a repair (dpkg --configure -a, apt-get -f install); the log has what failed
"
        return 0
    fi

    # What was wrong, for the report: each package dpkg stopped at with
    # the line before it (what its script said), each once
    tail -c "+$((_du_from + 1))" "$AU_LOG_FILE" 2>/dev/null | awk '
        /^dpkg: error processing package / {
            name = $5
            line = name ": " (before != "" ? before : "its script failed")

            if (!(line in seen)) {
                seen[line] = 1
                print line
                found = 1
            }

            next
        }
        /^E: / && !/Sub-process .*dpkg returned an error code/ {
            if (!($0 in seen)) {
                seen[$0] = 1
                other = other $0 "\n"
            }
        }
        NF { before = $0 }
        END {
            printf "%s", other

            if (!found && other == "")
                print "E: dpkg returned an error, the log has what it was"
        }' | tail -n 8 >"$AU_TMP/upgrade-why"

    # Everything of the new release is in and only single packages are
    # not configured: said so, and what the release needs before a reboot
    # is still done (run_main)
    _du_broken=$(debian_unconfigured | words_line)

    if [ -n "$_du_broken" ] && LC_ALL=C apt-get -s full-upgrade 2>/dev/null | grep -q '^0 upgraded, 0 newly installed, 0 to remove'; then
        printf '%s\n' "$_du_broken" >"$AU_TMP/upgrade-partial"
        echo "the other packages are installed and configured; after the cause is fixed: dpkg --configure -a" >>"$AU_TMP/upgrade-why"
    else
        echo "packages may be half installed: dpkg --configure -a and apt-get -f install show what is left${AU_RELEASE_TARGET:+, or go back to the snapshot}" >>"$AU_TMP/upgrade-why"
    fi

    return 1
}

# debian_unconfigured - the packages that are unpacked but not configured,
# a line each
debian_unconfigured() {
    dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 ~ /^i[UFHWt]/ { print $2 }'
}

# debian_apt ARGS... - apt-get without questions, into the log
debian_apt() {
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 \
        APT_LISTCHANGES_FRONTEND=none LC_ALL=C \
        apt-get "$@" >>"$AU_LOG_FILE" 2>&1
}

# debian_apt_repair APT-OPTIONS... - after an upgrade that stopped halfway:
# configure what is unpacked, then let apt fix what is broken
debian_apt_repair() {
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 LC_ALL=C \
        dpkg --force-confdef --force-confold --configure -a >>"$AU_LOG_FILE" 2>&1
    debian_apt "$@" -f install
}

# True if PACKAGE is installed
debian_pkg_installed() {
    dpkg-query -W -f '${db:Status-Abbrev}' "$1" 2>/dev/null | grep -q '^ii'
}

# The settings in /etc/sysctl.conf, counted
debian_sysctl_conf_settings() {
    grep -Ec '^[[:space:]]*[^#;[:space:]]' "$AU_ROOT/etc/sysctl.conf" 2>/dev/null || true
}

# True if /etc/crypttab names a device
debian_crypttab_used() {
    grep -Eq '^[[:space:]]*[^#[:space:]]' "$AU_ROOT/etc/crypttab" 2>/dev/null
}

# The network interfaces of hardware that would get another name at the
# next boot, as "NOW>THEN", one a line (the names udev works out now, with
# the upgraded rules)
debian_ifnames_changing() {
    have udevadm || return 0

    for _dn_dir in "$AU_ROOT"/sys/class/net/*; do

        if [ ! -e "$_dn_dir/device" ]; then
            continue
        fi

        _dn_now=${_dn_dir##*/}
        _dn_then=$(udevadm test-builtin net_setup_link "/sys/class/net/$_dn_now" 2>/dev/null | sed -n 's/^ID_NET_NAME=//p' | head -n 1)

        if [ -n "$_dn_then" ] && [ "$_dn_then" != "$_dn_now" ]; then
            printf '%s>%s\n' "$_dn_now" "$_dn_then"
        fi
    done
}

# release_item LEVEL TEXT - an item of the checks for a release upgrade.
# In --check they are only told (as info): nothing is wrong today
release_item() {
    if [ "${AU_RELEASE_TELL:-0}" = 1 ]; then
        check_item info "for the release upgrade to $AU_RELEASE_TELL_TARGET: $2"
    else
        check_item "$1" "$2"
    fi
}

# debian_release_preflight TARGET - what must be right, and what the admin
# should know, before the packages of TARGET are installed. Follows the
# release notes of TARGET; a fail stops the release upgrade
debian_release_preflight() {
    # A default release that is not the new one keeps apt on the old one
    _dp_default=$(apt-config dump 2>/dev/null | sed -n 's/^APT::Default-Release "\(.*\)";$/\1/p' | head -n 1)

    case "$_dp_default" in
    "" | "$1" | stable) ;;
    *) release_item fail "APT::Default-Release is \"$_dp_default\": apt would stay on that release. Remove the setting (grep -r Default-Release /etc/apt) and start again" ;;
    esac

    _dp_pins=""

    for _dp_file in "$AU_ROOT/etc/apt/preferences" "$AU_ROOT"/etc/apt/preferences.d/*; do

        if grep -Eq '^[[:space:]]*Pin:' "$_dp_file" 2>/dev/null; then
            _dp_pins="$_dp_pins ${_dp_file#"$AU_ROOT"}"
        fi
    done

    if [ -n "$_dp_pins" ]; then
        release_item warn "APT pinning in$_dp_pins: check that it lets the packages move to $1"
    fi

    # Kernels by version without the package that brings the next one
    _dp_kernels=$(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 'linux-image-*' 2>/dev/null | awk '$1 == "ii" { print $2 }')

    if printf '%s\n' "$_dp_kernels" | grep -q '^linux-image-[0-9]' &&
        ! printf '%s\n' "$_dp_kernels" | grep -Ev -- '-(dbg|unsigned)$' | grep -q '^linux-image-[a-z]'; then
        release_item warn "no kernel metapackage is installed (linux-image-$(dpkg --print-architecture 2>/dev/null)): the kernel would stay the one of $AU_OS_CODENAME. Install it to get the kernel of $1"
    fi

    if [ "$1" != trixie ]; then
        return 0
    fi

    case "$(dpkg --print-architecture 2>/dev/null)" in
    i386) release_item fail "Debian 13 has no kernel and no installer for i386: such a system is not upgraded (reinstall it as amd64)" ;;
    mipsel | mips64el) release_item fail "Debian 13 does not support this architecture any more" ;;
    armel) release_item warn "Debian 13 is the last release for armel, and its kernels only run on a Raspberry Pi 1 or Zero" ;;
    esac

    # An upgrade over ssh that is interrupted can lock the admin out with
    # an older openssh-server of Debian 12
    _dp_ssh=$(dpkg-query -W -f '${Version}' openssh-server 2>/dev/null)

    if [ -n "$_dp_ssh" ] && dpkg --compare-versions "$_dp_ssh" lt '1:9.2p1-2+deb12u7' 2>/dev/null; then
        release_item fail "openssh-server $_dp_ssh: with it an interrupted upgrade over ssh can leave this host unreachable. Debian 12 has 1:9.2p1-2+deb12u7 against that (bookworm-updates): upgrade to it first"
    fi

    _dp_sysctl=$(debian_sysctl_conf_settings)

    if [ "${_dp_sysctl:-0}" -gt 0 ]; then
        release_item info "Debian 13 does not read /etc/sysctl.conf any more ($_dp_sysctl setting(s) there): after the upgrade a link in /etc/sysctl.d keeps them in force"
    fi

    if debian_crypttab_used; then
        release_item info "/etc/crypttab is in use: Debian 13 needs the package systemd-cryptsetup for it, which is installed before a reboot"
    fi

    # The services the release notes of Debian 13 single out
    while IFS='|' read -r _dp_pkg _dp_text; do

        if debian_pkg_installed "$_dp_pkg"; then
            release_item warn "$_dp_text"
        fi
    done <<NOTES
mariadb-server|MariaDB is installed: it does not recover from a crash across the major version. Stop it cleanly before the release upgrade (systemctl stop mariadb, its log ends with "Shutdown complete")
dovecot-core|Dovecot is installed: Debian 13 has a version with another configuration format, the old files do not fit. Rewrite the configuration (try it elsewhere first) or mail stays down after the upgrade
rabbitmq-server|RabbitMQ is installed: it cannot be upgraded directly from Debian 12 (its database is wiped afterwards, /var/lib/rabbitmq/mnesia), and HA queues are gone (quorum queues instead)
libvirt-daemon-system|libvirt is installed: its drivers and storage backends are packages of their own in Debian 13, check afterwards that the ones in use are installed
samba-ad-dc|Samba as a domain controller: that part is the package samba-ad-dc in Debian 13, check that it is installed afterwards
strongswan-starter|strongSwan with /etc/ipsec.conf is installed: it keeps working while charon-daemon stays installed; the new way is charon-systemd with /etc/swanctl
bacula-director|Bacula director is installed: the change of its database can take hours and needs about twice the space of the database
slapd|OpenLDAP server is installed: TLS is done by OpenSSL in Debian 13, see /usr/share/doc/libldap2/NEWS.Debian.gz for the options that changed
NOTES
}

# debian_release_after TARGET - after the packages of TARGET are in and
# before a reboot: what the release notes ask to be done or looked at
debian_release_after() {
    # The reboot is held while the checks of debian_reboot_veto say so,
    # until the first boot after this upgrade
    state_set release_done "$1 $(boot_id)" 2>/dev/null || true

    _da_gone=$(LC_ALL=C apt list '?obsolete' 2>/dev/null | sed -n 's|/.*||p' | sort -u | words_line)

    if [ -n "$_da_gone" ]; then
        check_item info "$(printf '%s\n' "$_da_gone" | wc -w | tr -d ' ') installed package(s) are not part of $1 and get no updates there (apt purge what is not needed): $_da_gone"
    fi

    if [ "$1" != trixie ]; then
        return 0
    fi

    # /etc/sysctl.conf: no longer read; the link Debian 12 had to it keeps
    # its settings in force
    _da_sysctl=$(debian_sysctl_conf_settings)

    if [ "${_da_sysctl:-0}" -gt 0 ] && [ ! -e "$AU_ROOT/etc/sysctl.d/99-sysctl.conf" ] && [ ! -L "$AU_ROOT/etc/sysctl.d/99-sysctl.conf" ]; then
        mkdir -p "$AU_ROOT/etc/sysctl.d"

        if ln -s ../sysctl.conf "$AU_ROOT/etc/sysctl.d/99-sysctl.conf" 2>>"$AU_LOG_FILE"; then
            check_item warn "Debian 13 does not read /etc/sysctl.conf any more: its $_da_sysctl setting(s) stay in force through the link /etc/sysctl.d/99-sysctl.conf made now (better: move them into a file of their own in /etc/sysctl.d)"
        else
            check_item fail "Debian 13 does not read /etc/sysctl.conf any more and the link /etc/sysctl.d/99-sysctl.conf could not be made: move its $_da_sysctl setting(s) into /etc/sysctl.d before the reboot"
        fi
    fi

    if debian_crypttab_used && ! debian_pkg_installed systemd-cryptsetup; then

        if debian_install_pkgs systemd-cryptsetup && debian_pkg_installed systemd-cryptsetup; then
            check_item ok "installed systemd-cryptsetup, which Debian 13 needs for /etc/crypttab"
        else
            check_item fail "systemd-cryptsetup is not installed and /etc/crypttab is in use: without it the encrypted devices are not opened at the next boot (apt install systemd-cryptsetup)"
        fi
    fi

    _da_names=$(debian_ifnames_changing | words_line)

    if [ -n "$_da_names" ]; then
        check_item warn "network interface names would change with the reboot (now>then): $_da_names. No reboot by itself until the names are pinned (a .link file in /etc/systemd/network) or the network configuration fits the new ones"
    fi

    if ! debian_pkg_installed linux-sysctl-defaults; then
        check_item info "linux-sysctl-defaults is not installed: ping only works for root without it (apt install linux-sysctl-defaults)"
    fi

    if ! awk '$1 !~ /^#/ && $2 == "/tmp" { found = 1 } END { exit !found }' "$AU_ROOT/etc/fstab" 2>/dev/null &&
        [ ! -L "$AU_ROOT/etc/systemd/system/tmp.mount" ]; then
        check_item info "after the reboot /tmp is in memory (a tmpfs, up to half of it), and what lies in /tmp now is hidden; systemctl mask tmp.mount keeps it on disk"
    fi
}

# debian_reboot_veto - a reason not to reboot by itself, and true: after a
# release upgrade, until the first boot, while the network would come up
# under other names or the encrypted devices would not be opened
debian_reboot_veto() {
    _dv_done=$(state_get release_done 2>/dev/null) || return 1

    if [ "${_dv_done#* }" != "$(boot_id)" ]; then
        state_clear release_done
        return 1
    fi

    _dv_names=$(debian_ifnames_changing | words_line)

    if [ -n "$_dv_names" ]; then
        printf 'after the release upgrade the network interface(s) would be renamed by the reboot (now>then): %s. Pin the names or change the network configuration, then reboot (or remove %s/state/release_done to let it reboot as it is)\n' "$_dv_names" "$AU_STATE_DIR"
        return 0
    fi

    if [ "${_dv_done%% *}" != trixie ]; then
        return 1
    fi

    _dv_sysctl=$(debian_sysctl_conf_settings)

    if [ "${_dv_sysctl:-0}" -gt 0 ] && [ ! -e "$AU_ROOT/etc/sysctl.d/99-sysctl.conf" ]; then
        printf 'the %s setting(s) of /etc/sysctl.conf would not be in force after the reboot (Debian 13 does not read the file): move them into /etc/sysctl.d\n' "$_dv_sysctl"
        return 0
    fi

    if debian_crypttab_used && ! debian_pkg_installed systemd-cryptsetup; then
        printf 'systemd-cryptsetup is not installed and /etc/crypttab is in use: the encrypted devices would not be opened at the next boot\n'
        return 0
    fi

    return 1
}

# Packages that "apt-get autoremove" would remove (no longer needed), one
# per line. apt keeps the running and the newest kernels, autoupgrade's
# fallback kernel is in APT::NeverAutoRemove
debian_autoremove_list() {
    LC_ALL=C apt-get -o Debug::NoLocking=1 -s autoremove 2>>"$AU_LOG_FILE" | awk '$1 == "Remv" { print $2 }'
}

# Remove them; AUTOREMOVE=purge also removes their configuration
debian_autoremove() {
    if [ "$AUTOREMOVE" = purge ]; then
        set -- --purge
    else
        set --
    fi

    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 LC_ALL=C \
        apt-get -y -q -o DPkg::Lock::Timeout=600 "$@" autoremove >>"$AU_LOG_FILE" 2>&1
}

# Kernel the machine boots next: the newest installed one, which is the
# default entry generated by grub-mkconfig (and kernel.postinst)
debian_kernel_target() {
    # linux-version only knows the real system, not a test root
    if [ -z "$AU_ROOT" ] && have linux-version; then
        linux-version list 2>/dev/null | debian_kernel_installed | linux-version sort 2>/dev/null | tail -n 1
        return
    fi

    for _dt_image in "$AU_ROOT"/boot/vmlinuz-*; do

        if [ -f "$_dt_image" ]; then
            printf '%s\n' "${_dt_image##*/vmlinuz-}"
        fi
    done | debian_kernel_installed | sort -V | tail -n 1
}

# The versions from stdin that are installed kernels: with a modules
# directory. A copy next to them (vmlinuz-X.unpacked, vmlinuz-X.old) is
# not a kernel of its own
debian_kernel_installed() {
    while IFS= read -r _dk_ver; do

        if [ -d "$AU_ROOT/lib/modules/$_dk_ver" ] || [ -d "$AU_ROOT/usr/lib/modules/$_dk_ver" ]; then
            printf '%s\n' "$_dk_ver"
        fi
    done
}

# debian_kernel_image KVER
debian_kernel_image() {
    printf '%s\n' "$AU_ROOT/boot/vmlinuz-$1"
}

# debian_initramfs_file KVER
debian_initramfs_file() {
    printf '%s\n' "$AU_ROOT/boot/initrd.img-$1"
}

# debian_initramfs_fix KVER "NAMES" RESOLVED - add the missing modules to
# /etc/initramfs-tools/modules and rebuild the initramfs of KVER
debian_initramfs_fix() {
    _df_conf="$AU_ROOT/etc/initramfs-tools/modules"

    for _df_mod in $2; do

        if ! grep -qx "$_df_mod" "$_df_conf" 2>/dev/null; then
            printf '%s\n' "$_df_mod" >>"$_df_conf"
            log INFO "added $_df_mod to /etc/initramfs-tools/modules"
        fi
    done

    update-initramfs -u -k "$1" >>"$AU_LOG_FILE" 2>&1
}

# Name patterns of config files a package upgrade left for merging
debian_conffile_patterns() {
    echo "*.dpkg-dist *.dpkg-new *.ucf-dist *.ucf-new"
}

# True if the system asks for a reboot beyond kernel packages
debian_reboot_flagged() {
    [ -f "$AU_ROOT/run/reboot-required" ]
}

# Upgrading these restarts the Docker daemon and with it every container
debian_disruptive_default() {
    echo "docker-ce containerd.io"
}

# True if this package is part of the boot loader chain
debian_is_bootloader_pkg() {
    case "$1" in
    grub-* | grub2-common | shim-* | systemd-boot*) return 0 ;;
    esac

    return 1
}

# Parse "apt-get --assume-no full-upgrade" output (stdin) into
# "download_kb delta_kb"
debian_parse_sizes() {
    awk '
        function kb(n, u) {
            gsub(/,/, "", n)
            sub(/\/.*/, "", u)
            if (u == "B") return n / 1000
            if (u == "MB") return n * 1000
            if (u == "GB") return n * 1000000
            return n
        }

        /^Need to get / { dl = kb($4, $5) }

        /^After this operation, / {
            delta = kb($4, $5)
            if ($0 ~ / freed/)
                delta = -delta
        }

        END { printf "%d %d\n", dl, delta }
    '
}

# debian_space_estimate PLANFILE - "download_kb delta_kb"
debian_space_estimate() {
    LC_ALL=C apt-get --assume-no -o Debug::NoLocking=1 full-upgrade 2>/dev/null | debian_parse_sizes
}

# Size of the largest installed kernel with its initrd in KiB
debian_kernel_set_kb() {
    for _dk_image in "$AU_ROOT"/boot/vmlinuz-*; do

        if [ ! -f "$_dk_image" ]; then
            continue
        fi

        _dk_ver=${_dk_image##*/vmlinuz-}
        du -ck "$_dk_image" "$AU_ROOT/boot/initrd.img-$_dk_ver" "$AU_ROOT/boot/System.map-$_dk_ver" \
            "$AU_ROOT/boot/config-$_dk_ver" 2>/dev/null | awk '$2 == "total" { print $1 }'
    done | sort -n | tail -n 1
}

# True if a change of this package changes the kernel set
debian_is_kernel_pkg() {
    case "$1" in
    linux-image-* | initramfs-tools*) return 0 ;;
    xen-hypervisor-* | firmware-* | *-microcode | *-dkms) return 0 ;;
    esac

    return 1
}
