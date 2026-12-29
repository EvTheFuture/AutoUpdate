#!/bin/sh
# xen-net-setup.sh - set up what a Xen host needs so that guests get their
# network back when a network driver domain restarts (run by deploy.sh)
#
# Usage: xen-net-setup.sh [--remove] DIR
#   DIR       the files to install (extras/xen-net of the checkout)
#   --remove  take away what an earlier run installed
#
# What it does depends on what the host is:
#   dom0 with guests whose vifs are on a driver domain (backend= in a vif
#       line of a cfg in /etc/xen/auto or /etc/xen): xen-vif-reattach in
#       /usr/local/sbin and its service (OpenRC or systemd), started now
#       and at boot; diskless Alpine keeps the script with lbu. Driver
#       domains whose cfg lacks "driver_domain = 1" are reported. The same
#       with a PV guest that has pci = [ ... ]: xen-vif-reattach gives it
#       its PCI devices again when they did not connect at its boot.
#       With guests whose disks are on a driver domain (backend= in a disk
#       line): the autoupgrade-xen service, autoupgrade --xen-watch, which
#       stops and starts them around that driver domain's reboot
#       With a driver domain among the guests that start at boot: the
#       service xen-driver-start, which starts it before xendomains starts
#       the others and waits until it says that it is up
#   driver domain (a guest with the xendriverdomain service): the service
#       in the boot runlevel, exactly one xl devd running, and the service
#       xen-driver-online, which tells dom0 at the end of its boot that it
#       is up
#   other guests: /etc/network/vif-reup and what runs it when a vif
#       comes back: on Alpine the mdev rule (or the udev rule with
#       eudev), on Debian a udev rule (through systemd-run)
#   a PV guest that is given PCI devices (a driver domain or not):
#       xen-pci-wait in /usr/local/sbin and its service in the boot
#       runlevel (systemd: enabled), which holds the boot until the devices
#       are there; diskless Alpine keeps both with lbu
#   no Xen: nothing, and no output
# The output is a report section ("Xen network" and [ok]/[warn]/[info]
# items). ROOT prefixes every path (tests).

set -u

ROOT=${ROOT:-}
remove=0

if [ "${1:-}" = --remove ]; then
    remove=1
    shift
fi

src=${1:?usage: xen-net-setup.sh [--remove] DIR}
header=0

# item TAG TEXT - a report line, the section header before the first one
item() {
    if [ "$header" = 0 ]; then
        echo "Xen network"
        header=1
    fi

    case "$1" in
    ok) printf '  [ok]   %s\n' "$2" ;;
    warn) printf '  [warn] %s\n' "$2" ;;
    *) printf '  [info] %s\n' "$2" ;;
    esac
}

# role - dom0, driver (a guest serving vifs), guest, or none
role() {
    if grep -q control_d "$ROOT/proc/xen/capabilities" 2>/dev/null; then
        echo dom0
    elif [ ! -e "$ROOT/proc/xen" ] && [ "$(cat "$ROOT/sys/hypervisor/type" 2>/dev/null)" != xen ]; then
        echo none
    elif [ -e "$ROOT/etc/init.d/xendriverdomain" ] || [ -e "$ROOT/lib/systemd/system/xendriverdomain.service" ] ||
        [ -e "$ROOT/usr/lib/systemd/system/xendriverdomain.service" ]; then
        echo driver
    else
        echo guest
    fi
}

# init_system - openrc or systemd
init_system() {
    if [ -n "${INIT:-}" ]; then
        echo "$INIT"
    elif [ -d "$ROOT/run/systemd/system" ]; then
        echo systemd
    else
        echo openrc
    fi
}

# diskless - true on Alpine with the root in RAM (lbu keeps the changes)
diskless() {
    [ "$(awk '$2 == "/" { t = $3 } END { print t }' "$ROOT/proc/mounts" 2>/dev/null)" = tmpfs ] &&
        command -v lbu >/dev/null 2>&1
}

# lbu_keep PATH... - on diskless Alpine: files that lbu does not save by
# itself are named to it. That is /usr/local, and every file put into
# /etc/init.d: of that directory lbu saves symbolic links only, so a
# service installed there was gone after the next boot, with its runlevel
# link left pointing at nothing
lbu_keep() {
    if ! diskless; then
        return 0
    fi

    _lk_have=$(lbu include -l 2>/dev/null)

    for _lk_path in "$@"; do

        if [ -f "$ROOT$_lk_path" ] && ! printf '%s\n' "$_lk_have" | grep -qxF "${_lk_path#/}"; then
            lbu include "$_lk_path" >/dev/null
        fi
    done
}

# cfg_files - the guest configs dom0 knows
cfg_files() {
    for _cf in "$ROOT"/etc/xen/auto/*.cfg "$ROOT"/etc/xen/*.cfg; do

        if [ -f "$_cf" ]; then
            printf '%s\n' "$_cf"
        fi
    done
}

# cfg_vif_backends FILE [nomac] - the backend= of each vif of a config, or
# with nomac only of those without a mac= (the list
# may span lines; comments are ignored)
cfg_vif_backends() {
    cfg_backends "$1" vif "${2:-}"
}

# cfg_backends FILE vif|disk [nomac] - the backend= of each entry of that
# list of a config
cfg_backends() {
    awk -v key="$2" -v nomac="${3:-}" '
        { sub(/#.*/, "") }
        !on && $0 ~ "^[ \t]*" key "[ \t]*=" { on = 1 }

        on {
            buf = buf " " $0

            if (index($0, "]"))
                exit
        }

        END {
            q = "\047"
            re = q "[^" q "]*" q "|\"[^\"]*\""
            s = buf

            while (match(s, re)) {
                spec = substr(s, RSTART + 1, RLENGTH - 2)
                s = substr(s, RSTART + RLENGTH)
                n = split(spec, kv, ",")
                be = ""
                mac = 0

                for (i = 1; i <= n; i++) {
                    if (kv[i] ~ /^[ \t]*mac=/)
                        mac = 1

                    if (kv[i] ~ /^[ \t]*backend=/) {
                        be = kv[i]
                        sub(/^[ \t]*backend=/, "", be)
                    }
                }

                if (be != "" && !(nomac && mac))
                    print be
            }
        }
    ' "$1"
}

# cfg_pv_pci FILE - true for the config of a PV guest with PCI devices
cfg_pv_pci() {
    _cpp_type=$(cfg_value "$1" type)

    if [ -z "$_cpp_type" ]; then
        _cpp_type=$(cfg_value "$1" builder)
    fi

    case "$_cpp_type" in
    "" | pv | generic | linux) ;;
    *) return 1 ;;
    esac

    # A list with at least one entry (it may span lines)
    awk '
        { sub(/#.*/, "") }
        !on && /^[ \t]*pci[ \t]*=/ { on = 1 }

        on {
            buf = buf " " $0

            if (index($0, "]"))
                exit
        }

        END { exit !(buf ~ /["\047]/) }
    ' "$1"
}

# names LINES - "a b" as "a, b"
names() {
    printf '%s\n' "$1" | paste -s -d ' ' - | sed 's/ /, /g'
}

# cfg_value FILE KEY - a plain setting of a config ("name", "driver_domain")
cfg_value() {
    awk -v k="$2" '
        { sub(/#.*/, "") }
        $0 ~ "^[ \t]*" k "[ \t]*=" {
            v = $0
            sub(/^[^=]*=[ \t]*/, "", v)
            gsub(/["\047 \t]/, "", v)
            print v
            exit
        }
    ' "$1"
}

# svc_enable NAME RUNLEVEL - OpenRC service in a runlevel or systemd unit
# enabled, and (re)started so a new version runs
svc_enable() {
    if [ "$(init_system)" = systemd ]; then
        systemctl daemon-reload
        systemctl enable "$1" >/dev/null 2>&1
        systemctl restart "$1"
    else

        if [ ! -e "$ROOT/etc/runlevels/$2/$1" ]; then
            rc-update add "$1" "$2" >/dev/null
        fi

        rc-service "$1" restart >/dev/null 2>&1 || rc-service "$1" start >/dev/null
    fi
}

# svc_disable NAME - stop it and keep it from starting at boot
svc_disable() {
    if [ "$(init_system)" = systemd ]; then
        systemctl disable --now "$1" >/dev/null 2>&1
    else
        rc-service "$1" stop >/dev/null 2>&1
        rc-update del "$1" >/dev/null 2>&1
    fi
}

# setup_dom0_reboot - the autoupgrade-xen service when guests have disks
# on driver domains: a storage driver domain's reboot goes through it
setup_dom0_reboot() {
    _sr_backends=$(cfg_files | while IFS= read -r _sr_f; do cfg_backends "$_sr_f" disk; done | sort -u)

    if [ -z "$_sr_backends" ]; then
        return 0
    fi

    _sr_on=$(printf '%s\n' "$_sr_backends" | paste -s -d ' ' | sed 's/ /, /g')

    if [ ! -x "$ROOT/usr/local/sbin/autoupgrade" ]; then
        item warn "dom0: guests have disks on $_sr_on, but autoupgrade is not installed here: its reboot cannot stop and start them"
        return 0
    fi

    if [ "$(init_system)" = systemd ]; then
        mkdir -p "$ROOT/etc/systemd/system"
        cp "$src/autoupgrade-xen.service" "$ROOT/etc/systemd/system/autoupgrade-xen.service"
    else
        mkdir -p "$ROOT/etc/init.d"
        cp "$src/autoupgrade-xen.initd" "$ROOT/etc/init.d/autoupgrade-xen"
        chmod 755 "$ROOT/etc/init.d/autoupgrade-xen"
        lbu_keep /etc/init.d/autoupgrade-xen
    fi

    if svc_enable autoupgrade-xen default; then
        item ok "dom0: autoupgrade-xen running: a reboot of $_sr_on stops the guests on its disks first and starts them again after"
    else
        item warn "dom0: autoupgrade-xen installed, but its service did not start: $_sr_on cannot reboot with guests on its disks"
    fi
}

# auto_drivers - the driver domains among the guests that start at boot: a
# vif or a disk of another of them names it with backend=
auto_drivers() {
    _ad_dir=$(sed -n 's/^[[:space:]]*\(AUTODIR\|XENDOMAINS_AUTO\)=//p' "$ROOT/etc/conf.d/xendomains" "$ROOT/etc/default/xendomains" 2>/dev/null |
        tail -n 1 | tr -d "\"' ")
    _ad_dir=$ROOT${_ad_dir:-/etc/xen/auto}

    for _ad_f in "$_ad_dir"/*; do
        [ -f "$_ad_f" ] || continue
        printf 'name %s\n' "$(cfg_value "$_ad_f" name)"
        {
            cfg_backends "$_ad_f" vif
            cfg_backends "$_ad_f" disk
        } | sed 's/^/uses /'
    done | awk '$1 == "name" { n[$2] = 1 } $1 == "uses" { u[$2] = 1 } END { for (i in u) if (i in n) print i }' | sort
}

# setup_dom0_drivers DRIVERS - xen-driver-start: the driver domains first at
# boot, and the others when they are up. Not started now: it is of use at
# boot only. Without such guests it goes away again
setup_dom0_drivers() {
    _so_own=$(sed -n 's/^[[:space:]]*XENDOMAINS_DRIVER_DOM_NAMES=//p' "$ROOT/etc/conf.d/xendomains" 2>/dev/null | tail -n 1 | tr -d "\"'")

    if [ -n "$_so_own" ]; then
        remove_driver_start
        item info "dom0: xendomains starts the driver domains itself and waits for them (XENDOMAINS_DRIVER_DOM_NAMES: $_so_own)"
        return 0
    fi

    if [ -z "$1" ]; then
        remove_driver_start
        return 0
    fi

    _so_ok=0

    if [ "$(init_system)" = systemd ]; then
        cp "$src/xen-driver-start.service" "$ROOT/etc/systemd/system/xen-driver-start.service"
        systemctl daemon-reload

        if systemctl enable xen-driver-start >/dev/null 2>&1; then
            _so_ok=1
        fi
    else
        cp "$src/xen-driver-start.initd" "$ROOT/etc/init.d/xen-driver-start"
        chmod 755 "$ROOT/etc/init.d/xen-driver-start"

        if [ -e "$ROOT/etc/runlevels/default/xen-driver-start" ] || rc-update add xen-driver-start default >/dev/null; then
            _so_ok=1
        fi
    fi

    lbu_keep /etc/init.d/xen-driver-start

    if [ "$_so_ok" = 1 ]; then
        item ok "dom0: at boot $(names "$1") first, the guests that use it when it is up"
    else
        item warn "dom0: xen-driver-start installed, but it could not be set to start at boot"
    fi
}

# remove_driver_start - what setup_dom0_drivers installed
remove_driver_start() {
    if [ ! -f "$ROOT/etc/init.d/xen-driver-start" ] && [ ! -f "$ROOT/etc/systemd/system/xen-driver-start.service" ]; then
        return 0
    fi

    if [ "$(init_system)" = systemd ]; then
        systemctl disable xen-driver-start >/dev/null 2>&1
    else
        rc-update del xen-driver-start default >/dev/null 2>&1
    fi

    rm -f "$ROOT/etc/init.d/xen-driver-start" "$ROOT/etc/systemd/system/xen-driver-start.service"

    if diskless; then
        lbu include -r /etc/init.d/xen-driver-start >/dev/null 2>&1
    fi

    item ok "dom0: xen-driver-start removed"
}

# setup_dom0 - xen-vif-reattach when guests have vifs on driver domains
setup_dom0() {
    _sd_drv=$(auto_drivers)
    _sd_backends=$(cfg_files | while IFS= read -r _sd_f; do cfg_vif_backends "$_sd_f"; done | sort -u)
    _sd_pci=$(cfg_files | while IFS= read -r _sd_f; do
        if cfg_pv_pci "$_sd_f"; then
            cfg_value "$_sd_f" name
        fi
    done | sort -u)

    if [ -z "$_sd_backends" ] && [ -z "$_sd_pci" ] && [ -z "$_sd_drv" ]; then
        remove_driver_start
        item info "dom0: no guest has a vif on a network driver domain and no PV guest has PCI devices, xen-vif-reattach is not needed"
        return 0
    fi

    # What it is there for
    _sd_for=

    if [ -n "$_sd_backends" ]; then
        _sd_for="the vifs on $(names "$_sd_backends")"
    fi

    if [ -n "$_sd_pci" ]; then
        _sd_for="${_sd_for:+$_sd_for and }the PCI devices of $(names "$_sd_pci")"
    fi

    # Only disks on driver domains: the start of the guests at boot
    _sd_for=${_sd_for:-"the start of the guests on $(names "$_sd_drv")"}

    mkdir -p "$ROOT/usr/local/sbin"
    cp "$src/xen-vif-reattach" "$ROOT/usr/local/sbin/xen-vif-reattach"
    chmod 755 "$ROOT/usr/local/sbin/xen-vif-reattach"

    if [ "$(init_system)" = systemd ]; then
        mkdir -p "$ROOT/etc/systemd/system" "$ROOT/etc/default"
        cp "$src/xen-vif-reattach.service" "$ROOT/etc/systemd/system/xen-vif-reattach.service"

        # The settings stay as they were made
        if [ ! -f "$ROOT/etc/default/xen-vif-reattach" ]; then
            cp "$src/xen-vif-reattach.default" "$ROOT/etc/default/xen-vif-reattach"
        fi
    else
        mkdir -p "$ROOT/etc/init.d" "$ROOT/etc/conf.d"
        cp "$src/xen-vif-reattach.initd" "$ROOT/etc/init.d/xen-vif-reattach"
        chmod 755 "$ROOT/etc/init.d/xen-vif-reattach"

        if [ ! -f "$ROOT/etc/conf.d/xen-vif-reattach" ]; then
            cp "$src/xen-vif-reattach.confd" "$ROOT/etc/conf.d/xen-vif-reattach"
        fi
    fi

    # Neither /usr/local nor a file of /etc/init.d is kept by lbu itself
    lbu_keep /usr/local/sbin/xen-vif-reattach /etc/init.d/xen-vif-reattach

    if svc_enable xen-vif-reattach default; then
        item ok "dom0: xen-vif-reattach installed and running, for $_sd_for"
    else
        item warn "dom0: xen-vif-reattach installed, but its service did not start"
    fi

    setup_dom0_drivers "$_sd_drv"

    # Without mac= xl makes up a new MAC at every attach: another DHCP
    # lease, and a NetworkManager profile bound to the MAC no longer fits
    cfg_files | while IFS= read -r _sd_f; do
        _sd_n=$(cfg_vif_backends "$_sd_f" nomac | wc -l)

        if [ "$_sd_n" -gt 0 ]; then
            item warn "dom0: ${_sd_f#"$ROOT"} has $((_sd_n)) vif(s) on a driver domain without mac=, each reattach gives a new MAC (add mac= to keep it)"
        fi
    done

    # A driver domain needs driver_domain = 1 in its own cfg
    for _sd_be in $_sd_backends; do
        _sd_cfg=$(cfg_files | while IFS= read -r _sd_f; do
            if [ "$(cfg_value "$_sd_f" name)" = "$_sd_be" ]; then
                printf '%s\n' "$_sd_f"
                break
            fi
        done)

        if [ -z "$_sd_cfg" ]; then
            item warn "dom0: no cfg with name = \"$_sd_be\" in /etc/xen/auto or /etc/xen, its guests' vifs cannot be checked"
        elif [ "$(cfg_value "$_sd_cfg" driver_domain)" != 1 ]; then
            item warn "dom0: $_sd_be serves vifs but ${_sd_cfg#"$ROOT"} has no driver_domain = 1 (add it; it takes effect when $_sd_be is created next)"
        fi
    done
}

# setup_driver - xl devd from the xendriverdomain service, once
setup_driver() {
    if [ "$(init_system)" = systemd ]; then
        if systemctl enable --now xendriverdomain >/dev/null 2>&1; then
            item ok "driver domain: xendriverdomain enabled"
        else
            item warn "driver domain: could not enable xendriverdomain"
        fi
    else

        # It belongs in boot, with networking, before the guests come
        if [ -e "$ROOT/etc/runlevels/default/xendriverdomain" ]; then
            rc-update del xendriverdomain default >/dev/null 2>&1
        fi

        if [ ! -e "$ROOT/etc/runlevels/boot/xendriverdomain" ]; then
            rc-update add xendriverdomain boot >/dev/null
            item ok "driver domain: xendriverdomain added to the boot runlevel"
        else
            item ok "driver domain: xendriverdomain in the boot runlevel"
        fi
    fi

    _sv_devd=$(pgrep -f 'xl devd' 2>/dev/null | wc -l | tr -d ' ')

    case "$_sv_devd" in
    1) ;;
    0) item warn "driver domain: no xl devd running, start it: rc-service xendriverdomain start" ;;
    *) item warn "driver domain: $_sv_devd xl devd running, stop the one without --pidfile (pgrep -a xl)" ;;
    esac
}

# setup_online - xen-driver-online and its service in a driver domain: dom0
# is told when it is up. The state of now is told too. One that has a way
# of its own to say data/driver-online keeps that
setup_online() {
    _sn_own=$(grep -rl 'driver-online' "$ROOT/etc/init.d" "$ROOT/etc/local.d" "$ROOT/etc/systemd/system" "$ROOT/etc/rc.local" 2>/dev/null |
        grep -v '/xen-driver-online\(\.service\)\{0,1\}$' | head -n 1)

    if [ -n "$_sn_own" ]; then
        remove_online
        item info "driver domain: ${_sn_own#"$ROOT"} tells dom0 that it is up (driver-online)"
        return 0
    fi

    if ! command -v xenstore-write >/dev/null 2>&1; then
        item warn "driver domain: no xenstore-write here, dom0 cannot be told when it is up (Alpine: apk add xen, Debian: apt install xenstore-utils)"
        return 0
    fi

    mkdir -p "$ROOT/usr/local/sbin"
    cp "$src/xen-driver-online" "$ROOT/usr/local/sbin/xen-driver-online"
    chmod 755 "$ROOT/usr/local/sbin/xen-driver-online"
    _sn_ok=0

    if [ "$(init_system)" = systemd ]; then
        mkdir -p "$ROOT/etc/systemd/system"
        cp "$src/xen-driver-online.service" "$ROOT/etc/systemd/system/xen-driver-online.service"
    else
        mkdir -p "$ROOT/etc/init.d"
        cp "$src/xen-driver-online.initd" "$ROOT/etc/init.d/xen-driver-online"
        chmod 755 "$ROOT/etc/init.d/xen-driver-online"
    fi

    lbu_keep /usr/local/sbin/xen-driver-online /etc/init.d/xen-driver-online

    if svc_enable xen-driver-online default; then
        item ok "driver domain: xen-driver-online tells dom0 when it is up, which starts the guests that use it then"
    else
        item warn "driver domain: xen-driver-online installed, but it did not tell dom0 that this one is up: /usr/local/sbin/xen-driver-online 1 says why"
    fi
}

# remove_online - what setup_online installed
remove_online() {
    if [ ! -f "$ROOT/usr/local/sbin/xen-driver-online" ]; then
        return 0
    fi

    svc_disable xen-driver-online
    rm -f "$ROOT/usr/local/sbin/xen-driver-online" "$ROOT/etc/init.d/xen-driver-online" \
        "$ROOT/etc/systemd/system/xen-driver-online.service"

    if diskless; then
        lbu include -r /usr/local/sbin/xen-driver-online >/dev/null 2>&1
        lbu include -r /etc/init.d/xen-driver-online >/dev/null 2>&1
    fi

    item ok "driver domain: xen-driver-online removed"
}

# pci_guest - true in a PV guest that is given PCI devices: it has a PCI
# frontend, or PCI devices (which a PV guest has from dom0 only), or
# xenstore names the frontend (after a boot at which it did not connect
# neither of the first two is there)
pci_guest() {
    _pg_type=$(cat "$ROOT/sys/hypervisor/guest_type" 2>/dev/null)

    if [ -n "$_pg_type" ] && [ "$_pg_type" != PV ]; then
        return 1
    fi

    for _pg in "$ROOT"/sys/bus/xen/devices/pci-*; do

        if [ -e "$_pg" ]; then
            return 0
        fi
    done

    if [ "$_pg_type" = PV ]; then

        for _pg in "$ROOT"/sys/bus/pci/devices/*; do

            if [ -e "$_pg" ]; then
                return 0
            fi
        done
    fi

    if xenstore-read device/pci/0/backend >/dev/null 2>&1; then
        return 0
    fi

    # Without the xenstore tools: a frontend that failed at this boot
    dmesg 2>/dev/null | grep -q 'pcifront pci-'
}

# setup_pci_wait LABEL - xen-pci-wait and its service in a PV guest that
# is given PCI devices: the boot waits for them. Not started now: it is
# of use at boot only. A guest that is given none any more loses it
setup_pci_wait() {
    if ! pci_guest; then
        remove_pci_wait "$1: it is given no PCI devices any more: "
        return 0
    fi

    mkdir -p "$ROOT/usr/local/sbin"
    cp "$src/xen-pci-wait" "$ROOT/usr/local/sbin/xen-pci-wait"
    chmod 755 "$ROOT/usr/local/sbin/xen-pci-wait"
    _sp_ok=0

    if [ "$(init_system)" = systemd ]; then
        mkdir -p "$ROOT/etc/systemd/system"
        cp "$src/xen-pci-wait.service" "$ROOT/etc/systemd/system/xen-pci-wait.service"
        systemctl daemon-reload

        if systemctl enable xen-pci-wait >/dev/null 2>&1; then
            _sp_ok=1
        fi
    else
        mkdir -p "$ROOT/etc/init.d"
        cp "$src/xen-pci-wait.initd" "$ROOT/etc/init.d/xen-pci-wait"
        chmod 755 "$ROOT/etc/init.d/xen-pci-wait"

        # Where the pools are imported in sysinit, which is over before the
        # boot runlevel begins, the wait belongs there too
        _sp_level=boot
        _sp_other=sysinit

        if [ -e "$ROOT/etc/runlevels/sysinit/zfs-import" ] || [ -e "$ROOT/etc/runlevels/sysinit/lvm" ]; then
            _sp_level=sysinit
            _sp_other=boot
        fi

        if [ -e "$ROOT/etc/runlevels/$_sp_level/xen-pci-wait" ] || rc-update add xen-pci-wait "$_sp_level" >/dev/null; then
            _sp_ok=1

            if [ -e "$ROOT/etc/runlevels/$_sp_other/xen-pci-wait" ]; then
                rc-update del xen-pci-wait "$_sp_other" >/dev/null 2>&1
            fi
        fi
    fi

    lbu_keep /usr/local/sbin/xen-pci-wait /etc/init.d/xen-pci-wait

    if [ "$_sp_ok" = 1 ]; then
        item ok "$1: xen-pci-wait installed: this guest is given PCI devices, its boot waits for them before networking (up to 300 s) when they did not connect"
    else
        item warn "$1: xen-pci-wait installed, but its service could not be set to start at boot"
    fi
}

# remove_pci_wait [WHY] - what setup_pci_wait installed
remove_pci_wait() {
    if [ ! -f "$ROOT/usr/local/sbin/xen-pci-wait" ]; then
        return 0
    fi

    if [ "$(init_system)" = systemd ]; then
        systemctl disable xen-pci-wait >/dev/null 2>&1
    else
        rc-update del xen-pci-wait boot >/dev/null 2>&1
        rc-update del xen-pci-wait sysinit >/dev/null 2>&1
    fi

    rm -f "$ROOT/usr/local/sbin/xen-pci-wait" "$ROOT/etc/init.d/xen-pci-wait" \
        "$ROOT/etc/systemd/system/xen-pci-wait.service"

    if diskless; then
        lbu include -r /usr/local/sbin/xen-pci-wait >/dev/null 2>&1
        lbu include -r /etc/init.d/xen-pci-wait >/dev/null 2>&1
    fi

    item ok "${1:-}xen-pci-wait removed"
}

# setup_guest - vif-reup and the rule that runs it when a vif comes back
setup_guest() {
    if [ -f "$ROOT/etc/alpine-release" ]; then
        mkdir -p "$ROOT/etc/network"
        cp "$src/vif-reup" "$ROOT/etc/network/vif-reup"
        chmod 755 "$ROOT/etc/network/vif-reup"

        # mdev when the kernel calls it, or when there is no udev
        _sg_mdev=0

        if grep -q mdev "$ROOT/proc/sys/kernel/hotplug" 2>/dev/null; then
            _sg_mdev=1
        elif [ ! -d "$ROOT/etc/udev/rules.d" ] && ! command -v udevadm >/dev/null 2>&1; then
            _sg_mdev=1
        fi

        if [ "$_sg_mdev" = 1 ]; then
            # mdev stops at the first matching line: the rule goes first,
            # its "-" lets mdev go on to the usual net line
            _sg_conf="$ROOT/etc/mdev.conf"
            touch "$_sg_conf"
            grep -v 'vif-reup' "$_sg_conf" >"$_sg_conf.tmp"
            {
                # shellcheck disable=SC2016
                echo '-SUBSYSTEM=net;INTERFACE=eth[0-9]+;.* root:root 600 @/etc/network/vif-reup $INTERFACE'
                cat "$_sg_conf.tmp"
            } >"$_sg_conf"
            rm -f "$_sg_conf.tmp"
            item ok "guest: vif-reup installed, run by mdev when a vif comes back"
        else
            mkdir -p "$ROOT/etc/udev/rules.d"
            # shellcheck disable=SC2016
            echo 'ACTION=="add", SUBSYSTEM=="net", KERNEL=="eth*", RUN+="/etc/network/vif-reup $name"' \
                >"$ROOT/etc/udev/rules.d/90-xen-vif-reup.rules"
            item ok "guest: vif-reup installed, run by udev when a vif comes back"
        fi

        return 0
    fi

    # Debian: the same script, run by udev. With systemd through
    # systemd-run: udev ends everything its rules start when the event is
    # done, and the script goes on for a while
    mkdir -p "$ROOT/etc/network" "$ROOT/etc/udev/rules.d"
    cp "$src/vif-reup" "$ROOT/etc/network/vif-reup"
    chmod 755 "$ROOT/etc/network/vif-reup"

    if [ -d "$ROOT/run/systemd/system" ] || [ -d "$ROOT/etc/systemd/system" ]; then
        echo 'ACTION=="add", SUBSYSTEM=="net", KERNEL=="eth*|enX*", RUN+="/usr/bin/systemd-run --no-block --collect --quiet --setenv=VIF_REUP_FG=1 /etc/network/vif-reup %k"' \
            >"$ROOT/etc/udev/rules.d/90-xen-vif-reup.rules"
    else
        echo 'ACTION=="add", SUBSYSTEM=="net", KERNEL=="eth*|enX*", RUN+="/etc/network/vif-reup %k"' \
            >"$ROOT/etc/udev/rules.d/90-xen-vif-reup.rules"
    fi

    if [ -z "$ROOT" ] && command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload >/dev/null 2>&1 || true
    fi

    # What it will find to do: an interface of ifupdown, NetworkManager,
    # or nothing, where systemd-networkd does it by itself
    _sg_nics=$(cat "$ROOT/etc/network/interfaces" "$ROOT/etc/network/interfaces.d"/* 2>/dev/null |
        awk '$1 == "iface" && $2 ~ /^(eth|enX)[0-9]/ { printf "%s%s", (n++ ? " " : ""), $2 }')

    if [ -n "$_sg_nics" ]; then
        item ok "guest: vif-reup installed, run by udev when a vif comes back (ifdown and ifup of $_sg_nics)"
    elif command -v nmcli >/dev/null 2>&1; then
        item ok "guest: vif-reup installed, run by udev when a vif comes back (NetworkManager connects it)"
    else
        # Not a problem by itself: systemd-networkd (netplan too) brings
        # an interface back without help
        item info "guest: vif-reup installed; no eth or enX interface in /etc/network/interfaces and no NetworkManager here, so it leaves the network to what configures it (systemd-networkd does that by itself)"
    fi
}

# remove_all - what setup installed
remove_all() {
    case "$(role)" in
    dom0)

        if [ -f "$ROOT/etc/init.d/autoupgrade-xen" ] || [ -f "$ROOT/etc/systemd/system/autoupgrade-xen.service" ]; then
            svc_disable autoupgrade-xen
            rm -f "$ROOT/etc/init.d/autoupgrade-xen" "$ROOT/etc/systemd/system/autoupgrade-xen.service"

            if diskless; then
                lbu include -r /etc/init.d/autoupgrade-xen >/dev/null 2>&1
            fi

            item ok "dom0: autoupgrade-xen removed"
        fi

        remove_driver_start

        if [ -f "$ROOT/usr/local/sbin/xen-vif-reattach" ]; then
            svc_disable xen-vif-reattach
            rm -f "$ROOT/usr/local/sbin/xen-vif-reattach" "$ROOT/etc/init.d/xen-vif-reattach" \
                "$ROOT/etc/systemd/system/xen-vif-reattach.service"

            if diskless; then
                lbu include -r /usr/local/sbin/xen-vif-reattach >/dev/null 2>&1
                lbu include -r /etc/init.d/xen-vif-reattach >/dev/null 2>&1
            fi

            item ok "dom0: xen-vif-reattach removed (its settings are kept)"
        fi
        ;;
    guest)

        if [ -f "$ROOT/etc/network/vif-reup" ]; then
            rm -f "$ROOT/etc/network/vif-reup" "$ROOT/etc/udev/rules.d/90-xen-vif-reup.rules"

            if [ -f "$ROOT/etc/mdev.conf" ]; then
                grep -v 'vif-reup' "$ROOT/etc/mdev.conf" >"$ROOT/etc/mdev.conf.tmp"
                cat "$ROOT/etc/mdev.conf.tmp" >"$ROOT/etc/mdev.conf"
                rm -f "$ROOT/etc/mdev.conf.tmp"
            fi

            item ok "guest: vif-reup and its rule removed"
        fi

        remove_pci_wait
        ;;
    driver)
        remove_online
        remove_pci_wait
        ;;
    esac
}

if [ "$remove" = 1 ]; then
    remove_all
    exit 0
fi

case "$(role)" in
dom0)
    setup_dom0_reboot
    setup_dom0
    ;;
driver)
    setup_driver
    setup_pci_wait "driver domain"
    setup_online
    ;;
guest)
    setup_guest
    setup_pci_wait guest
    ;;
esac

exit 0
