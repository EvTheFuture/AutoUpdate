#!/bin/sh
# xen.sh - Xen dom0: orderly shutdown of the domains before a reboot
#
# Order: all normal domains are told to shut down and each is waited for,
# then the driver domains from XEN_DRIVER_DOMAINS one at a time in the
# configured order (they provide network or storage to the others).
#
# After an upgrade of the Xen tools, xl may refuse to talk to the still
# running older hypervisor. Domains are therefore listed and watched
# through xenstore, and when "xl shutdown" fails the request is written to
# the domain's control/shutdown node in xenstore, which is what xl does.

# xs CMD ARGS... - xenstore-<cmd>, or the multiplexed "xenstore <cmd>"
xs() {
    _xs_cmd=$1
    shift

    if have "xenstore-$_xs_cmd"; then
        "xenstore-$_xs_cmd" "$@" </dev/null
    else
        xenstore "$_xs_cmd" "$@" </dev/null
    fi
}

# True if xenstore can be used
xs_available() {
    have xenstore-list || have xenstore
}

# Directory with the configs of the domains started at boot: XEN_AUTO_DIR,
# else XENDOMAINS_AUTO / AUTODIR from the xendomains configuration, else
# /etc/xen/auto
xen_auto_dir() {
    if [ -n "$XEN_AUTO_DIR" ]; then
        printf '%s\n' "$XEN_AUTO_DIR"
        return 0
    fi

    for _xa_conf in etc/conf.d/xendomains etc/default/xendomains etc/sysconfig/xendomains; do
        _xa_dir=$(sed -n 's/^[[:space:]]*\(XENDOMAINS_AUTO\|AUTODIR\)=//p' "$AU_ROOT/$_xa_conf" 2>/dev/null |
            tail -n 1 | tr -d "\"'")

        if [ -n "$_xa_dir" ]; then
            printf '%s\n' "$_xa_dir"
            return 0
        fi
    done

    echo /etc/xen/auto
}

# Names of the domains configured in the auto start directory
xen_auto_names() {
    for _xn_cfg in "$AU_ROOT$(xen_auto_dir)"/*; do

        if [ -f "$_xn_cfg" ]; then
            sed -n "s/^[[:space:]]*name[[:space:]]*=[[:space:]]*[\"']\([^\"']*\)[\"'].*/\1/p" "$_xn_cfg" | head -n 1
        fi
    done
}

# Running domains except dom0 and device model stub domains:
# "domid<TAB>name" lines
xen_running() {
    if xs_available; then

        for _xr_id in $(xs list /local/domain 2>/dev/null); do

            if [ "$_xr_id" = 0 ]; then
                continue
            fi

            _xr_name=$(xs read "/local/domain/$_xr_id/name" 2>/dev/null) || continue

            case "$_xr_name" in
            '' | *-dm) continue ;;
            esac

            printf '%s\t%s\n' "$_xr_id" "$_xr_name"
        done

        return 0
    fi

    xl list 2>/dev/null </dev/null | awk -v OFS='\t' 'NR > 1 && $2 != 0 && $1 !~ /-dm$/ { print $2, $1 }'
}

# True while the domain with this id exists
xen_domain_alive() {
    if xs_available; then
        xs read "/local/domain/$1/name" >/dev/null 2>&1
    else
        xl list "$1" >/dev/null 2>&1 </dev/null
    fi
}

# Warn about running domains that are not in the auto start directory:
# they will not come back after the reboot
xen_check_auto() {
    _xc_dir=$(xen_auto_dir)

    if [ ! -d "$AU_ROOT$_xc_dir" ]; then
        return 0
    fi

    _xc_auto=$(xen_auto_names | words_line)
    _xc_missing=""
    _xc_manual=""
    xen_running >"$AU_TMP/xen-running"

    while IFS="$AU_TAB" read -r _xc_id _xc_name; do

        if pkg_in_list "$_xc_name" "$_xc_auto"; then
            continue
        fi

        # Started another way on purpose (XEN_MANUAL_DOMAINS)
        if pkg_in_list "$_xc_name" "$XEN_MANUAL_DOMAINS"; then
            _xc_manual="$_xc_manual $_xc_name"
        else
            _xc_missing="$_xc_missing $_xc_name"
        fi
    done <"$AU_TMP/xen-running"

    if [ -n "$_xc_missing" ]; then
        check_item warn "Xen domain(s) running but not in $_xc_dir, not started again after a reboot:$_xc_missing (started another way: XEN_MANUAL_DOMAINS)"
    fi

    if [ -n "$_xc_manual" ]; then
        check_item info "Xen domain(s) started outside $_xc_dir (XEN_MANUAL_DOMAINS), not started by the reboot:$_xc_manual"
    fi
}

# xen_domain_stop ID NAME - ask a domain to shut down: xl, else xenstore.
# The run lock (fd 9) is not passed on: busybox timeout leaves a helper
# process behind that would keep the lock for its full duration.
xen_domain_stop() {
    if have xl; then

        if have timeout; then
            timeout 30 xl shutdown "$2" >>"$AU_LOG_FILE" 2>&1 </dev/null 9>&- && return 0
        else
            xl shutdown "$2" >>"$AU_LOG_FILE" 2>&1 </dev/null 9>&- && return 0
        fi

        log WARN "xl shutdown $2 failed, using xenstore"
    fi

    if xs_available && xs write "/local/domain/$1/control/shutdown" poweroff >>"$AU_LOG_FILE" 2>&1; then
        AU_XEN_VIA_XENSTORE=1
        return 0
    fi

    return 1
}

# xen_domain_wait ID NAME - wait until the domain is gone, check item
xen_domain_wait() {
    _xw_waited=0

    while xen_domain_alive "$1"; do

        if [ "$_xw_waited" -ge "$XEN_SHUTDOWN_TIMEOUT" ]; then
            check_item fail "Xen domain $2 still running after $XEN_SHUTDOWN_TIMEOUT s"
            return 1
        fi

        sleep "${AU_XEN_POLL:-2}"
        _xw_waited=$((_xw_waited + ${AU_XEN_POLL:-2}))
    done

    check_item ok "Xen domain $2 shut down (${_xw_waited} s)"
}

# One line for the report: what will be shut down and in which order
xen_shutdown_plan() {
    xen_running >"$AU_TMP/xen-running"
    _xp_normal=""
    _xp_driver=""

    while IFS="$AU_TAB" read -r _xp_id _xp_name; do

        if ! pkg_in_list "$_xp_name" "$XEN_DRIVER_DOMAINS"; then
            _xp_normal="$_xp_normal $_xp_name"
        fi
    done <"$AU_TMP/xen-running"

    for _xp_name in $XEN_DRIVER_DOMAINS; do

        if [ -n "$(awk -F '\t' -v n="$_xp_name" '$2 == n { print $1 }' "$AU_TMP/xen-running")" ]; then
            _xp_driver="$_xp_driver $_xp_name"
        fi
    done

    if [ -z "$_xp_normal$_xp_driver" ]; then
        return 1
    fi

    printf 'domains:%s; then driver domains in order:%s\n' "${_xp_normal:- none}" "${_xp_driver:- none}"
}

# xen_check_shutdown - check item: what a reboot shuts down, in which
# order, and names in XEN_DRIVER_DOMAINS that are not running
xen_check_shutdown() {
    if [ "$XEN_SHUTDOWN" != yes ]; then
        check_item info "Xen: domains are not shut down before a reboot (XEN_SHUTDOWN=no)"
        return 0
    fi

    if _xc_plan=$(xen_shutdown_plan); then
        check_item info "Xen: a reboot first shuts down $_xc_plan"
    fi

    _xc_gone=""

    for _xc_name in $XEN_DRIVER_DOMAINS; do

        if [ -z "$(awk -F '\t' -v n="$_xc_name" '$2 == n { print $1 }' "$AU_TMP/xen-running")" ]; then
            _xc_gone="$_xc_gone $_xc_name"
        fi
    done

    if [ -n "$_xc_gone" ]; then
        check_item warn "XEN_DRIVER_DOMAINS names domain(s) that are not running:$_xc_gone (spelling as in xl list?)"
    fi
}

# Shut down all domains in order. Returns 1 when a domain did not stop and
# XEN_SHUTDOWN_FAIL=abort; the remaining domains are then left running.
xen_domains_shutdown() {
    AU_XEN_VIA_XENSTORE=0
    _xd_rc=0
    xen_running >"$AU_TMP/xen-running"
    : >"$AU_TMP/xen-normal"

    # Normal domains: ask all of them, then wait for each
    while IFS="$AU_TAB" read -r _xd_id _xd_name <&3; do

        if pkg_in_list "$_xd_name" "$XEN_DRIVER_DOMAINS"; then
            continue
        fi

        if xen_domain_stop "$_xd_id" "$_xd_name"; then
            printf '%s\t%s\n' "$_xd_id" "$_xd_name" >>"$AU_TMP/xen-normal"
        else
            check_item fail "could not ask Xen domain $_xd_name to shut down"
            _xd_rc=1
        fi
    done 3<"$AU_TMP/xen-running"

    while IFS="$AU_TAB" read -r _xd_id _xd_name <&3; do
        xen_domain_wait "$_xd_id" "$_xd_name" || _xd_rc=1
    done 3<"$AU_TMP/xen-normal"

    if [ "$_xd_rc" != 0 ] && [ "$XEN_SHUTDOWN_FAIL" = abort ]; then
        return 1
    fi

    # Driver domains: one at a time, in the configured order
    for _xd_name in $XEN_DRIVER_DOMAINS; do
        _xd_id=$(awk -F '\t' -v n="$_xd_name" '$2 == n { print $1; exit }' "$AU_TMP/xen-running")

        if [ -z "$_xd_id" ]; then
            continue
        fi

        if ! xen_domain_stop "$_xd_id" "$_xd_name"; then
            check_item fail "could not ask Xen driver domain $_xd_name to shut down"
            _xd_rc=1
        elif ! xen_domain_wait "$_xd_id" "$_xd_name"; then
            _xd_rc=1
        fi

        if [ "$_xd_rc" != 0 ] && [ "$XEN_SHUTDOWN_FAIL" = abort ]; then
            return 1
        fi
    done

    if [ "$AU_XEN_VIA_XENSTORE" = 1 ]; then
        check_item info "xl was not usable (upgraded tools), shutdown requests went through xenstore"
    fi

    if [ "$_xd_rc" != 0 ]; then
        check_item warn "continuing with the reboot although a domain did not stop (XEN_SHUTDOWN_FAIL=continue)"
    fi

    return 0
}
