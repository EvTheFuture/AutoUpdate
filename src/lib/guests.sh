#!/bin/sh
# guests.sh - --guest-start NAME...: start guests of this host that do not
# run: Xen domains by their configuration, VMs and containers of Proxmox VE
#
# A name is all that is taken, never a file or an option: a Xen guest is
# started with the configuration that has this name in the auto start
# directory or /etc/xen, and only with that. A guest that uses another one
# of those named (backend= of a vif or a disk) is started after it, once
# that one says that it is up; one whose driver domain does not run is not
# started. Nothing is ever stopped.

# guest_uses CFG - the domains that the vifs and disks of a configuration
# name with backend=, on one line
guest_uses() {
    sed 's/#.*//' "$1" | tr ',"' '\n\n' | tr "'" '\n' |
        sed -n 's/^[[:space:]]*backend=[[:space:]]*\([A-Za-z0-9._-]*\).*/\1/p' | sort -u | words_line
}

# guest_up_wait NAME - until a driver domain says that it is up
# (data/driver-online, see docs/xen-network.md). One that says nothing is
# only waited for when it was started just now (AU_GS_NEW), for a minute.
# False after AU_GS_WAIT seconds
guest_up_wait() {
    _gu_waited=0
    _gu_new=0

    case " ${AU_GS_NEW:-} " in
    *" $1 "*) _gu_new=1 ;;
    esac

    while [ "$_gu_waited" -lt "${AU_GS_WAIT:-300}" ]; do
        _gu_id=$(xen_dom_id "$1")

        if [ -z "$_gu_id" ]; then
            return 1
        fi

        case "$(xs read "/local/domain/$_gu_id/data/driver-online" 2>/dev/null)" in
        1) return 0 ;;
        '')

            if [ "$_gu_new" = 0 ] || [ "$_gu_waited" -ge "${AU_GS_SILENT:-60}" ]; then
                return 0
            fi
            ;;
        esac

        sleep 2
        _gu_waited=$((_gu_waited + 2))
    done

    return 1
}

# guest_start_pve NAME - a VM or container of Proxmox VE by its name; 2 when
# there is none of that name
guest_start_pve() {
    _gp=""

    if have qm; then
        _gp=$(qm list 2>/dev/null | awk -v n="$1" 'NR > 1 && $2 == n { print "qm " $1 " " $3; exit }')
    fi

    if [ -z "$_gp" ] && have pct; then
        _gp=$(pct list 2>/dev/null | awk -v n="$1" 'NR > 1 && $NF == n { print "pct " $1 " " $2; exit }')
    fi

    if [ -z "$_gp" ]; then
        return 2
    fi

    # shellcheck disable=SC2086
    set -- "$1" $_gp

    if [ "$4" = running ]; then
        check_item info "$1 runs already"
        return 0
    fi

    if _gp_err=$("$2" start "$3" 2>&1 </dev/null); then
        check_item ok "$1 started ($2 $3)"
        return 0
    fi

    check_item fail "$1 not started: $(printf '%s\n' "$_gp_err" | grep -v '^[[:space:]]*$' | tail -n 1)"
    return 1
}

# guest_start_xen NAME LATER - one Xen guest; LATER: the other names that
# are still to come (" a b "). 3 when it uses one of them: that one first
guest_start_xen() {
    if [ -n "$(xen_dom_id "$1")" ]; then
        check_item info "$1 runs already"
        return 0
    fi

    if ! _gx_cfg=$(xen_cfg_of "$1"); then
        check_item fail "$1 not started: no configuration with that name in $(xen_auto_dir) or /etc/xen"
        return 1
    fi

    for _gx_u in $(guest_uses "$_gx_cfg"); do

        case "$2" in
        *" $_gx_u "*) return 3 ;;
        esac

        _gx_id=$(xen_dom_id "$_gx_u")

        if [ -z "$_gx_id" ]; then
            check_item fail "$1 not started: it uses $_gx_u, which does not run: start that one first"
            return 1
        fi

        # Started a moment ago, or on its way up
        if ! guest_up_wait "$_gx_u"; then
            check_item fail "$1 not started: $_gx_u, which it uses, is not up"
            return 1
        fi
    done

    if _gx_err=$(xl create "$_gx_cfg" 2>&1 </dev/null); then
        check_item ok "$1 started"
        AU_GS_NEW="${AU_GS_NEW:-} $1"
        xen_waiting_drop "$1"
        return 0
    fi

    log WARN "xl create $_gx_cfg: $(printf '%s\n' "$_gx_err" | words_line)"
    # The first error is the cause, what follows is the clean-up
    check_item fail "$1 not started (a disk that is not there yet, a passphrase?): $(printf '%s\n' "$_gx_err" | grep -i error | head -n 1 | sed 's/^libxl: error: [^:]*:[0-9]*:[a-z_0-9]*: *//')"
    return 1
}

# guests_but NAME "NAME..." - the names without that one, on one line
guests_but() {
    printf '%s\n' "$2" | tr ' ' '\n' | awk -v n="$1" '$0 != "" && $0 != n { printf "%s%s", s, $0; s = " " }'
}

# guest_start_main NAME... - see the top of this file
guest_start_main() {
    if [ $# = 0 ]; then
        die "--guest-start takes the names of guests of this host"
    fi

    for _gs_n in "$@"; do

        case "$_gs_n" in
        '' | -* | *[!A-Za-z0-9._-]*) die "'$_gs_n' is not the name of a guest" ;;
        esac
    done

    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    report_line "Guests to start"
    _gs_left="$*"
    _gs_rc=$AU_EXIT_OK

    while [ -n "$_gs_left" ]; do
        _gs_again=""
        _gs_did=0

        for _gs_n in $_gs_left; do

            # Those that are left besides this one
            _gs_others=" $(guests_but "$_gs_n" "$_gs_left") "
            _gs_r=0
            guest_start_pve "$_gs_n" || _gs_r=$?

            if [ "$_gs_r" = 2 ]; then
                _gs_r=0

                if [ "$(xen_role)" = dom0 ]; then
                    guest_start_xen "$_gs_n" "$_gs_others" || _gs_r=$?
                else
                    check_item fail "$_gs_n not started: no guest of that name here"
                    _gs_r=1
                fi
            fi

            if [ "$_gs_r" = 3 ]; then
                _gs_again="$_gs_again $_gs_n"
                continue
            fi

            _gs_did=1
            _gs_left=$(guests_but "$_gs_n" "$_gs_left")

            if [ "$_gs_r" != 0 ]; then
                _gs_rc=$AU_EXIT_ACTION
            fi
        done

        # Two that use each other
        if [ "$_gs_did" = 0 ]; then
            check_item fail "not started, each of them uses another one of them:$_gs_again"
            return "$AU_EXIT_ACTION"
        fi

        _gs_left=${_gs_again# }
    done

    return "$_gs_rc"
}
