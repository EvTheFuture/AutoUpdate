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

    # A release upgrade goes in two steps, as the release notes describe
    if [ -n "${AU_RELEASE_TARGET:-}" ]; then
        DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 \
            APT_LISTCHANGES_FRONTEND=none LC_ALL=C \
            apt-get "$@" upgrade --without-new-pkgs >>"$AU_LOG_FILE" 2>&1 || return 1
    fi

    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 \
        APT_LISTCHANGES_FRONTEND=none LC_ALL=C \
        apt-get "$@" full-upgrade >>"$AU_LOG_FILE" 2>&1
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
