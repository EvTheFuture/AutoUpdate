#!/bin/sh
# restart.sh - restart services that still run replaced code
#
# A process runs old code when its executable or a mapped library under
# /usr, /lib, /bin, /sbin or /opt was deleted (replaced by the upgrade).
# Processes are mapped to services through their cgroup (systemd, OpenRC
# with cgroups) or pidfiles (OpenRC). VMs and containers are reported,
# never restarted; services on RESTART_DENY are reported too.

# Print "pid<TAB>comm<TAB>reason" for every process running replaced code
restart_stale_pids() {
    for _sp_dir in "$AU_ROOT"/proc/[0-9]*; do
        _sp_pid=${_sp_dir##*/}

        if [ "$_sp_pid" = "$$" ]; then
            continue
        fi

        if [ ! -r "$_sp_dir/maps" ] && [ ! -L "$_sp_dir/exe" ]; then
            continue
        fi

        _sp_exe=$(readlink "$_sp_dir/exe" 2>/dev/null)
        _sp_why=""

        case "$_sp_exe" in
        /usr/*" (deleted)" | /lib/*" (deleted)" | /bin/*" (deleted)" | /sbin/*" (deleted)" | /opt/*" (deleted)")
            _sp_why="binary ${_sp_exe% (deleted)}"
            ;;
        esac

        if [ -z "$_sp_why" ] && [ -r "$_sp_dir/maps" ]; then
            _sp_lib=$(awk '
                / \(deleted\)$/ && $6 ~ /^\/(usr|lib|lib64|bin|sbin|opt)\// { print $6; exit }
            ' "$_sp_dir/maps" 2>/dev/null)

            if [ -n "$_sp_lib" ]; then
                _sp_why="library $_sp_lib"
            fi
        fi

        if [ -n "$_sp_why" ]; then
            _sp_comm=$(cat "$_sp_dir/comm" 2>/dev/null)
            printf '%s\t%s\t%s\n' "$_sp_pid" "${_sp_comm:-?}" "$_sp_why"
        fi
    done
}

# restart_service_of PID - print "kind<TAB>name": service, vm, container,
# session or unknown
restart_service_of() {
    _so_cg=$(sed -n 's/^0:://p' "$AU_ROOT/proc/$1/cgroup" 2>/dev/null | head -n 1)

    if [ -z "$_so_cg" ]; then
        _so_cg=$(awk -F: '$2 ~ /name=systemd|^$/ { print $3; exit }' "$AU_ROOT/proc/$1/cgroup" 2>/dev/null)
    fi

    case "$_so_cg" in
    */qemu.slice/* | */machine.slice/*)
        printf 'vm\t%s\n' "$(printf '%s\n' "$_so_cg" | sed 's|.*/||')"
        return 0
        ;;
    */lxc/* | */lxc.payload.*)
        printf 'container\t%s\n' "$(printf '%s\n' "$_so_cg" | sed -e 's|.*lxc[./]payload\.||' -e 's|.*/lxc/||' -e 's|/.*||')"
        return 0
        ;;
    */docker-*.scope | */docker/*)
        printf 'container\tdocker\n'
        return 0
        ;;
    /user.slice/* | */session-*.scope)
        printf 'session\t%s\n' "${_so_cg##*/}"
        return 0
        ;;
    *.service | *.service/*)
        _so_unit=$(printf '%s\n' "$_so_cg" | awk -F/ '{ for (i = NF; i > 0; i--) if ($i ~ /\.service$/) { print $i; exit } }')
        printf 'service\t%s\n' "$_so_unit"
        return 0
        ;;
    esac

    # OpenRC with cgroups puts each service in /<name> or /openrc.<name>
    _so_name=${_so_cg#/}
    _so_name=${_so_name#openrc.}
    _so_name=${_so_name%%/*}

    if [ -n "$_so_name" ] && [ -x "$AU_ROOT/etc/init.d/$_so_name" ]; then
        printf 'service\t%s\n' "$_so_name"
        return 0
    fi

    # OpenRC without cgroups: a pidfile naming this process or its parent
    _so_ppid=$(awk '/^PPid:/ { print $2 }' "$AU_ROOT/proc/$1/status" 2>/dev/null)

    for _so_pidfile in "$AU_ROOT"/run/*.pid "$AU_ROOT"/run/*/*.pid; do

        if [ ! -f "$_so_pidfile" ]; then
            continue
        fi

        _so_val=$(head -n 1 "$_so_pidfile" 2>/dev/null | tr -d ' ')

        if [ "$_so_val" = "$1" ] || [ "$_so_val" = "$_so_ppid" ]; then
            _so_name=${_so_pidfile%.pid}
            _so_name=${_so_name##*/}

            if [ "$_so_name" = pid ] || [ ! -x "$AU_ROOT/etc/init.d/$_so_name" ]; then
                _so_name=${_so_pidfile%/*}
                _so_name=${_so_name##*/}
            fi

            if [ -x "$AU_ROOT/etc/init.d/$_so_name" ]; then
                printf 'service\t%s\n' "$_so_name"
                return 0
            fi
        fi
    done

    printf 'unknown\t-\n'
}

# Services never restarted by autoupgrade. Xen: the dom0 qemu (xenqemu on
# OpenRC, xen-qemu-dom0 on systemd) is a disk backend of running guests
restart_deny_list() {
    printf '%s\n' "dbus* systemd-logind* systemd-udevd* udev* getty@* serial-getty@* user@* \
display-manager* gdm* sddm* lightdm* networking* NetworkManager* autoupgrade* \
docker* containerd* pve-cluster* corosync* pve-ha-* \
xenstored* xenconsoled* xendomains* xen-init-dom0* xen-qemu-dom0* xenqemu* xencommons* $RESTART_DENY"
}

# restart_service NAME - restart and check after RESTART_SETTLE seconds
restart_service() {
    if [ -d "$AU_ROOT/run/systemd/system" ] && have systemctl; then
        systemctl restart "$1" >>"$AU_LOG_FILE" 2>&1 9>&- || return 1
        sleep "$RESTART_SETTLE"
        systemctl is-active --quiet "$1"
    else
        rc-service "${1%.service}" restart >>"$AU_LOG_FILE" 2>&1 9>&- || return 1
        sleep "$RESTART_SETTLE"
        rc-service "${1%.service}" status >/dev/null 2>&1
    fi
}

# Debian: services needrestart reports (its process and library scan)
restart_needrestart_services() {
    if [ -z "$AU_ROOT" ] && have needrestart; then
        needrestart -b -r l 2>/dev/null | sed -n 's/^NEEDRESTART-SVC: //p'
    fi
}

# restart_phase - find and restart, check items for the report. Sets
# AU_RESTART_REBOOT when a restart failed and RESTART_FAIL_ACTION=reboot.
restart_phase() {
    AU_RESTART_REBOOT=""

    if [ "$RESTART_SERVICES" = no ]; then
        return 0
    fi

    restart_stale_pids >"$AU_TMP/stale"
    : >"$AU_TMP/stale-services"
    : >"$AU_TMP/stale-other"

    while IFS="$AU_TAB" read -r _rs_pid _rs_comm _rs_why; do
        _rs_owner=$(restart_service_of "$_rs_pid")
        _rs_kind=${_rs_owner%%"$AU_TAB"*}
        _rs_name=${_rs_owner#*"$AU_TAB"}

        case "$_rs_kind" in
        service) printf '%s\n' "$_rs_name" >>"$AU_TMP/stale-services" ;;
        vm) printf 'VM %s (%s) runs old code: stop/start or migrate it\n' "$_rs_name" "$_rs_comm" >>"$AU_TMP/stale-other" ;;
        container) printf 'container %s: %s (pid %s) runs old code\n' "$_rs_name" "$_rs_comm" "$_rs_pid" >>"$AU_TMP/stale-other" ;;
        *) printf '%s (pid %s, %s) needs a manual restart\n' "$_rs_comm" "$_rs_pid" "$_rs_why" >>"$AU_TMP/stale-other" ;;
        esac
    done <"$AU_TMP/stale"

    restart_needrestart_services >>"$AU_TMP/stale-services"
    _rs_services=$(awk 'NF && !seen[$0]++' "$AU_TMP/stale-services")
    _rs_deny=$(restart_deny_list)

    if [ -z "$_rs_services" ] && [ ! -s "$AU_TMP/stale-other" ]; then
        check_item ok "no process runs replaced code"
        return 0
    fi

    for _rs_svc in $_rs_services; do

        if pkg_in_list "$_rs_svc" "$_rs_deny" && ! pkg_in_list "$_rs_svc" "$RESTART_ALLOW"; then
            check_item warn "$_rs_svc runs old code, not restarted automatically (deny list)"
            continue
        fi

        if [ "$RESTART_SERVICES" = report ]; then
            check_item warn "$_rs_svc runs old code (RESTART_SERVICES=report)"
            continue
        fi

        if restart_service "$_rs_svc"; then
            check_item ok "restarted $_rs_svc"
        else
            check_item fail "restarting $_rs_svc failed"

            if [ "$RESTART_FAIL_ACTION" = reboot ]; then
                AU_RESTART_REBOOT="restart of $_rs_svc failed"
            fi
        fi
    done

    awk '!seen[$0]++' "$AU_TMP/stale-other" | head -n 30 | while IFS= read -r _rs_line; do
        check_item warn "$_rs_line"
    done
}

# Packages whose upgrade needs a reboot instead of service restarts:
# REBOOT_IF_UPGRADED, and always the Xen hypervisor (xen-hypervisor on
# Alpine, xen-hypervisor-VERSION-ARCH on Debian). The new one runs only
# after a reboot, and after a change of its version the tools that came
# with it cannot talk to the running one ("xl list: Permission denied")
restart_reboot_pkgs() {
    awk -F '\t' '$1 != "remove" { print $2 }' "$1" | while IFS= read -r _rr_pkg; do

        if pkg_in_list "$_rr_pkg" "$REBOOT_IF_UPGRADED xen-hypervisor xen-hypervisor-*"; then
            printf '%s\n' "$_rr_pkg"
        fi
    done | words_line
}
