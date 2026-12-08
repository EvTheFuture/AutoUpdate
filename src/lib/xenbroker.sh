#!/bin/sh
# xenbroker.sh - the reboot of a Xen guest that serves disks to other
# guests (a storage driver domain: ZFS, NVMe)
#
# Its guests must be down while it reboots, and only the dom0 can stop
# and start them. So the driver domain asks, and the dom0 does it:
#
#   1. The driver domain's run has a reboot to do. It writes a request to
#      its own xenstore node (data/autoupgrade/reboot; a guest can write
#      there, and only it and the dom0 can) and waits.
#   2. The dom0 ("autoupgrade --xen-watch", the autoupgrade-xen service)
#      answers "working" (and from then on what it is at: "working
#      SECONDS shutting down NAME (2 of 3)", which the driver domain's
#      run shows), finds the guests that use its disks, and the
#      guests that use theirs (a ZFS driver domain on an NVMe one), waits
#      for any of them that is in an autoupgrade run of its own, and shuts
#      them down from the outside in.
#   3. It answers "ok"; the driver domain reboots as any host does.
#   4. Back up, the driver domain's post-boot writes "ready". The dom0
#      starts what it stopped from the inside out, a driver domain among
#      them first and its "ready" waited for. What does not start (its
#      disk is not there: storage that waits for a passphrase) is kept as
#      waiting, "autoupgrade --xen-start-waiting" starts it later.
#
# Two driver domains with a request at once: the one the other depends on
# is done, the other is restarted with its guests and so rebooted too.
# No answer from the dom0, or "refused": no reboot, it stays pending.

# Seconds a driver domain waits for the dom0's first answer, and for all
# of it; seconds the dom0 waits for a guest's own run to end, for the
# driver domain to go and come back, for its "ready", and for guests that
# do not start at once
AU_XB_ANSWER=${AU_XB_ANSWER:-120}
AU_XB_TOTAL=${AU_XB_TOTAL:-3600}
AU_XB_RUNS=${AU_XB_RUNS:-1800}
AU_XB_BOOT=${AU_XB_BOOT:-900}
AU_XB_READY=${AU_XB_READY:-600}
AU_XB_START=${AU_XB_START:-600}

# xen_note KEY VALUE - a note in this guest's own xenstore node
xen_note() {
    xs_available && xs write "data/autoupgrade/$1" "$2" >/dev/null 2>&1
}

# xen_note_read KEY - this guest's note
xen_note_read() {
    xs read "data/autoupgrade/$1" 2>/dev/null
}

# xen_note_rm KEY
xen_note_rm() {
    xs rm "data/autoupgrade/$1" >/dev/null 2>&1
}

# xen_serves_disks - true when this guest serves disks to other domains
xen_serves_disks() {
    for _xv in "$AU_ROOT"/sys/bus/xen-backend/devices/vbd-*; do

        if [ -e "$_xv" ]; then
            return 0
        fi
    done

    return 1
}

# xen_run_flag set|clear - a guest says that its run goes on, so the dom0
# does not shut it down in the middle of an upgrade
xen_run_flag() {
    if [ "$(xen_role)" != domU ]; then
        return 0
    fi

    case "$1" in
    set) xen_note running "$(date +%s)" || true ;;
    *) xen_note_rm running || true ;;
    esac
}

# xen_ready_note - after a boot: this guest is up (for a dom0 that waits
# to start the guests on its disks)
xen_ready_note() {
    if [ "$(xen_role)" = domU ]; then
        xen_note ready "$(boot_id) $(date +%s)" || true
    fi
}

# xen_backend_reboot - a guest that serves disks: ask the dom0 to stop the
# guests on them. True when it did and the reboot can go on
xen_backend_reboot() {
    xen_note_rm reboot-ack

    if ! xen_note reboot "$AU_RUN_ID $(date +%s)"; then
        check_item fail "cannot write the reboot request to xenstore (xenstore-write, from the Xen tools, and /dev/xen/xenbus)"
        return 1
    fi

    _xq_waited=0
    _xq_seen=0
    _xq_text=""
    _xq_said=0

    while :; do
        _xq_ack=$(xen_note_read reboot-ack)

        case "$_xq_ack" in
        ok*)
            check_item ok "the dom0 stopped the guests on this host's disks (${_xq_waited} s)"
            return 0
            ;;
        refused*)
            check_item fail "the dom0 refused the reboot: ${_xq_ack#refused }"
            xen_note_rm reboot
            return 1
            ;;
        working*)
            # What the dom0 is at, after its time ("working SECONDS TEXT");
            # an older one says no more than that it works
            _xq_now=$(printf '%s' "$_xq_ack" | sed 's/^working *[0-9]* *//')

            if [ "$_xq_seen" = 0 ]; then
                _xq_seen=1
                check_item info "the dom0 answered: it stops the guests on this host's disks, then this host reboots"
                _xq_said=$_xq_waited
            fi

            if [ -n "$_xq_now" ] && [ "$_xq_now" != "$_xq_text" ]; then
                _xq_text=$_xq_now
                check_item info "the dom0: $_xq_text"
                _xq_said=$_xq_waited
            fi
            ;;
        esac

        # Nothing new for a while: said, so that it is seen to go on
        if [ $((_xq_waited - _xq_said)) -ge "${AU_XB_SAY:-30}" ]; then

            if [ "$_xq_seen" = 0 ]; then
                check_item info "waiting for the dom0 to answer ($_xq_waited s)"
            else
                check_item info "still at it${_xq_text:+: $_xq_text} ($_xq_waited s)"
            fi

            _xq_said=$_xq_waited
        fi

        if [ "$_xq_seen" = 0 ] && [ "$_xq_waited" -ge "$AU_XB_ANSWER" ]; then
            check_item fail "the dom0 did not answer the reboot request within $AU_XB_ANSWER s: is autoupgrade there, and its autoupgrade-xen service running?"
            xen_note_rm reboot
            return 1
        fi

        if [ "$_xq_waited" -ge "$AU_XB_TOTAL" ]; then
            check_item fail "the dom0 did not finish stopping the guests within $AU_XB_TOTAL s"
            xen_note_rm reboot
            return 1
        fi

        sleep "${AU_XEN_POLL:-5}"
        _xq_waited=$((_xq_waited + ${AU_XEN_POLL:-5}))
    done
}

# --- The dom0's side ---

# xen_dom_note ID KEY - a guest's note, read from the dom0
xen_dom_note() {
    xs read "/local/domain/$1/data/autoupgrade/$2" 2>/dev/null
}

# xen_dom_id NAME - the id of the running domain of that name
xen_dom_id() {
    xen_running | awk -F '\t' -v n="$1" '$2 == n { print $1; exit }'
}

# xen_disk_users ID - "id<TAB>name" of the running domains with a disk
# that the domain ID serves
xen_disk_users() {
    xen_running >"$AU_TMP/xb-running"

    while IFS="$AU_TAB" read -r _xu_id _xu_name <&3; do

        if [ "$_xu_id" = "$1" ]; then
            continue
        fi

        for _xu_dev in $(xs list "/local/domain/$_xu_id/device/vbd" 2>/dev/null); do

            if [ "$(xs read "/local/domain/$_xu_id/device/vbd/$_xu_dev/backend-id" 2>/dev/null)" = "$1" ]; then
                printf '%s\t%s\n' "$_xu_id" "$_xu_name"
                break
            fi
        done
    done 3<"$AU_TMP/xb-running"
}

# xen_disk_hosts ID - the ids of the domains that serve the disks of the
# domain ID, and of those that serve theirs (not the dom0)
xen_disk_hosts() {
    _xh_todo=$1
    _xh_seen=" $1 "
    _xh_n=0

    while [ -n "$_xh_todo" ] && [ "$_xh_n" -lt 20 ]; do
        _xh_n=$((_xh_n + 1))
        _xh_next=""

        for _xh_id in $_xh_todo; do

            for _xh_dev in $(xs list "/local/domain/$_xh_id/device/vbd" 2>/dev/null); do
                _xh_be=$(xs read "/local/domain/$_xh_id/device/vbd/$_xh_dev/backend-id" 2>/dev/null)

                case "$_xh_be" in
                '' | 0 | *[!0-9]*) continue ;;
                esac

                case "$_xh_seen" in
                *" $_xh_be "*) ;;
                *)
                    _xh_seen="$_xh_seen$_xh_be "
                    _xh_next="$_xh_next $_xh_be"
                    printf '%s\n' "$_xh_be"
                    ;;
                esac
            done
        done

        _xh_todo=$_xh_next
    done
}

# xen_dependents ID - the domains to stop before the domain ID goes down,
# in the order to stop them ("id<TAB>name<TAB>driver": driver is 1 for one
# that serves disks itself): the users of its disks, each after the users
# of its own. Level by level outwards, then from the end, a domain met
# more than once at its outermost place
xen_dependents() {
    : >"$AU_TMP/xb-levels"
    _xe_todo=$1
    _xe_n=0

    while [ -n "$_xe_todo" ] && [ "$_xe_n" -lt 20 ]; do
        _xe_n=$((_xe_n + 1))
        _xe_next=""

        for _xe_id in $_xe_todo; do
            xen_disk_users "$_xe_id" >"$AU_TMP/xb-users"

            while IFS="$AU_TAB" read -r _xe_uid _xe_uname <&4; do
                printf '%s\t%s\t%s\n' "$_xe_uid" "$_xe_uname" "$_xe_id" >>"$AU_TMP/xb-levels"
                _xe_next="$_xe_next $_xe_uid"
            done 4<"$AU_TMP/xb-users"
        done

        _xe_todo=$_xe_next
    done

    awk -F '\t' -v OFS='\t' -v root="$1" '
        { id[NR] = $1; name[NR] = $2; if ($3 != root) drv[$3] = 1 }
        END {
            for (i = NR; i >= 1; i--)
                if (!(id[i] in seen)) {
                    seen[id[i]] = 1
                    print id[i], name[i], (id[i] in drv ? 1 : 0)
                }
        }' "$AU_TMP/xb-levels"
}

# xen_cfg_of NAME - the config file of the guest of that name: in the
# auto start directory, else in /etc/xen
xen_cfg_of() {
    for _xg_cfg in "$AU_ROOT$(xen_auto_dir)"/* "$AU_ROOT"/etc/xen/*.cfg; do

        if [ -f "$_xg_cfg" ] && [ "$(sed -n "s/^[[:space:]]*name[[:space:]]*=[[:space:]]*[\"']\([^\"']*\)[\"'].*/\1/p" "$_xg_cfg" | head -n 1)" = "$1" ]; then
            printf '%s\n' "$_xg_cfg"
            return 0
        fi
    done

    return 1
}

# xen_waiting_file - the guests the dom0 stopped and has not started
# again yet, a name per line
xen_waiting_file() {
    printf '%s/state/xen_waiting\n' "$AU_STATE_DIR"
}

# xen_waiting_drop NAME - started, or running by itself: no longer waiting
xen_waiting_drop() {
    _xw_f=$(xen_waiting_file)

    if [ -f "$_xw_f" ]; then
        grep -vxF -- "$1" "$_xw_f" >"$_xw_f.tmp"
        mv -f "$_xw_f.tmp" "$_xw_f"

        if [ ! -s "$_xw_f" ]; then
            rm -f "$_xw_f"
        fi
    fi
}

# xen_guest_start NAME - xl create with its config; true when it runs
xen_guest_start() {
    if [ -n "$(xen_dom_id "$1")" ]; then
        return 0
    fi

    _xt_cfg=$(xen_cfg_of "$1") || {
        log WARN "no config with name = \"$1\" in $(xen_auto_dir) or /etc/xen, cannot start it"
        return 1
    }

    xl create "$_xt_cfg" >>"${AU_LOG_FILE:-/dev/null}" 2>&1 </dev/null
}

# xen_ready_wait NAME SECONDS - until the guest of that name runs and its
# post-boot said "ready"; false when the time is up
xen_ready_wait() {
    _xy_waited=0

    while [ "$_xy_waited" -lt "$2" ]; do
        _xy_id=$(xen_dom_id "$1")

        if [ -n "$_xy_id" ] && [ -n "$(xen_dom_note "$_xy_id" ready)" ]; then
            return 0
        fi

        xen_guests_write
        sleep "${AU_XEN_POLL:-5}"
        _xy_waited=$((_xy_waited + ${AU_XEN_POLL:-5}))
    done

    return 1
}

# xen_start_list FILE - start the guests of FILE ("name<TAB>driver" lines,
# in the order to start them), a driver domain's "ready" waited for;
# guests that do not start are tried again until AU_XB_START seconds are
# over. Prints a check item each; false when one is still down, which then
# stays in the waiting list
xen_start_list() {
    _xl_deadline=$(($(date +%s) + AU_XB_START))
    _xl_rc=0
    cp "$1" "$AU_TMP/xb-tostart"

    while [ -s "$AU_TMP/xb-tostart" ]; do
        : >"$AU_TMP/xb-failed"
        _xl_blocked=0

        while IFS="$AU_TAB" read -r _xl_name _xl_drv <&5; do

            # Behind a driver domain that is not up yet: later
            if [ "$_xl_blocked" = 1 ]; then
                printf '%s\t%s\n' "$_xl_name" "$_xl_drv" >>"$AU_TMP/xb-failed"
                continue
            fi

            if xen_guest_start "$_xl_name"; then
                xen_waiting_drop "$_xl_name"

                if [ "$_xl_drv" = 1 ]; then

                    if xen_ready_wait "$_xl_name" "$AU_XB_READY"; then
                        check_item ok "Xen driver domain $_xl_name started and ready"
                    else
                        check_item warn "Xen driver domain $_xl_name started, but did not say it is ready within $AU_XB_READY s; going on"
                    fi
                else
                    check_item ok "Xen domain $_xl_name started"
                fi
            else
                printf '%s\t%s\n' "$_xl_name" "$_xl_drv" >>"$AU_TMP/xb-failed"

                # What comes after a driver domain needs it
                if [ "$_xl_drv" = 1 ]; then
                    _xl_blocked=1
                fi
            fi
        done 5<"$AU_TMP/xb-tostart"

        cp "$AU_TMP/xb-failed" "$AU_TMP/xb-tostart"

        if [ ! -s "$AU_TMP/xb-tostart" ]; then
            break
        fi

        if [ "$(date +%s)" -ge "$_xl_deadline" ]; then
            _xl_rc=1
            break
        fi

        sleep "${AU_XB_RETRY:-30}"
    done

    if [ "$_xl_rc" != 0 ]; then
        check_item fail "not started (the disk not there yet? xl create says why in the log): $(cut -f 1 "$AU_TMP/xb-tostart" | words_line); autoupgrade --xen-start-waiting starts them once they can"
    fi

    return "$_xl_rc"
}

# xen_start_waiting_main - --xen-start-waiting: the guests the dom0
# stopped for a driver domain's reboot and could not start again
xen_start_waiting_main() {
    _xm_f=$(xen_waiting_file)

    if [ ! -s "$_xm_f" ]; then
        printf 'No guest waits to be started.\n'
        return "$AU_EXIT_OK"
    fi

    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    report_line "Xen guests waiting to be started"
    # As they were stopped, from the end: a driver domain before its guests
    awk '{ l[NR] = $0 } END { for (i = NR; i >= 1; i--) print l[i] "\t0" }' "$_xm_f" >"$AU_TMP/xb-list"

    # One try each, now
    AU_XB_START=0

    if xen_start_list "$AU_TMP/xb-list"; then
        return "$AU_EXIT_OK"
    fi

    return "$AU_EXIT_ACTION"
}

# xen_broker_ack ID TEXT - the dom0's answer to a guest's request
xen_broker_ack() {
    xs write "/local/domain/$1/data/autoupgrade/reboot-ack" "$2" >/dev/null 2>&1
}

# xen_broker_says ID TEXT - what the dom0 is at for the guest ID that asked
# for a reboot ("working SECONDS TEXT"): the guest's run shows it
xen_broker_says() {
    xen_broker_ack "$1" "working $(date +%s) $2"
}

# xen_broker_pending - "id<TAB>name" of the guests with a reboot request
# that is not answered for good yet
xen_broker_pending() {
    xen_running >"$AU_TMP/xb-all"

    while IFS="$AU_TAB" read -r _xn_id _xn_name <&3; do

        if [ -z "$(xen_dom_note "$_xn_id" reboot)" ]; then
            continue
        fi

        case "$(xen_dom_note "$_xn_id" reboot-ack)" in
        ok* | refused*) ;;
        *) printf '%s\t%s\n' "$_xn_id" "$_xn_name" ;;
        esac
    done 3<"$AU_TMP/xb-all"
}

# xen_broker_runs_wait FILE - until none of the domains of FILE (ids in
# the first field) is in an autoupgrade run of its own; false (with the
# name of one) when the time is up. A note older than six hours is stale
xen_broker_runs_wait() {
    _xr_waited=0

    while :; do
        _xr_busy=""

        while IFS="$AU_TAB" read -r _xr_id _xr_name _xr_x <&3; do
            _xr_at=$(xen_dom_note "$_xr_id" running)

            # One that asks for a reboot itself waits for us, not we for it
            if [ -n "$(xen_dom_note "$_xr_id" reboot)" ]; then
                continue
            fi

            case "$_xr_at" in
            '' | *[!0-9]*) continue ;;
            esac

            if [ $(($(date +%s) - _xr_at)) -lt 21600 ]; then
                _xr_busy=$_xr_name
            fi
        done 3<"$1"

        if [ -z "$_xr_busy" ]; then
            return 0
        fi

        if [ "$_xr_waited" -ge "$AU_XB_RUNS" ]; then
            printf '%s\n' "$_xr_busy"
            return 1
        fi

        if [ -n "${_xb_id:-}" ]; then
            xen_broker_says "$_xb_id" "waiting for $_xr_busy, which is in an autoupgrade run of its own" || true
        fi

        xen_guests_write
        sleep "${AU_XEN_POLL:-5}"
        _xr_waited=$((_xr_waited + ${AU_XEN_POLL:-5}))
    done
}

# xen_broker_handle ID NAME - a driver domain's reboot request: stop the
# guests on its disks, let it reboot, start them again; a report and a
# notification of how it went
xen_broker_handle() {
    _xb_id=$1
    _xb_name=$2
    _xb_start=$(date +%s)
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    AU_REPORT="$AU_TMP/xb-report"
    : >"$AU_REPORT"
    report_line "autoupgrade $AU_VERSION on $(host_ident), $(date '+%Y-%m-%d %H:%M'): reboot of the Xen driver domain $_xb_name"
    report_line ""
    report_line "Guests on its disks"

    if [ "$XEN_BACKEND_BROKER" != yes ]; then
        xen_broker_ack "$_xb_id" "refused the dom0 does not do it (XEN_BACKEND_BROKER=no there)"
        check_item info "refused: XEN_BACKEND_BROKER=no"
        return 0
    fi

    xen_dependents "$_xb_id" >"$AU_TMP/xb-deps"

    # A guest in the middle of its own run is not shut down under it; nor
    # is this done while a driver domain below is in a run that may end
    # with a request of its own, which then takes this one along
    cp "$AU_TMP/xb-deps" "$AU_TMP/xb-related"
    xen_disk_hosts "$_xb_id" | while IFS= read -r _xb_h; do
        printf '%s\t%s\n' "$_xb_h" "$(xs read "/local/domain/$_xb_h/name" 2>/dev/null)"
    done >>"$AU_TMP/xb-related"

    if ! _xb_busy=$(xen_broker_runs_wait "$AU_TMP/xb-related"); then
        xen_broker_ack "$_xb_id" "refused $_xb_busy is in an autoupgrade run of its own for more than $AU_XB_RUNS s"
        check_item fail "refused: $_xb_busy is in an autoupgrade run of its own for more than $AU_XB_RUNS s"
        notify "ACTION NEEDED" "reboot of the driver domain $_xb_name refused, $_xb_busy is busy" "$AU_REPORT"
        return 0
    fi

    # A driver domain it depends on asks too by now: that one first
    for _xb_h in $(xen_disk_hosts "$_xb_id"); do

        if [ -n "$(xen_dom_note "$_xb_h" reboot)" ]; then
            log INFO "$_xb_name waits: the driver domain it is on asks for a reboot too"
            return 0
        fi
    done

    # The same guests again: they may have changed while waiting
    xen_dependents "$_xb_id" >"$AU_TMP/xb-deps"

    if [ ! -s "$AU_TMP/xb-deps" ]; then
        check_item info "no running guest uses its disks"
    fi

    # Noted before the first one stops, so that nothing is forgotten
    while IFS="$AU_TAB" read -r _xb_did _xb_dname _xb_drv <&6; do
        xen_waiting_drop "$_xb_dname"
        printf '%s\n' "$_xb_dname" >>"$(xen_waiting_file)"
    done 6<"$AU_TMP/xb-deps"

    AU_XEN_VIA_XENSTORE=0
    _xb_failed=""
    : >"$AU_TMP/xb-stopped"
    _xb_all=$(grep -c . "$AU_TMP/xb-deps") || _xb_all=0
    _xb_nth=0

    while IFS="$AU_TAB" read -r _xb_did _xb_dname _xb_drv <&6; do
        _xb_nth=$((_xb_nth + 1))
        xen_broker_says "$_xb_id" "shutting down $_xb_dname ($_xb_nth of $_xb_all)" || true

        if xen_domain_stop "$_xb_did" "$_xb_dname" && xen_domain_wait "$_xb_did" "$_xb_dname"; then
            printf '%s\t%s\n' "$_xb_dname" "$_xb_drv" >>"$AU_TMP/xb-stopped"
        else
            _xb_failed="$_xb_failed $_xb_dname"

            if [ "$XEN_SHUTDOWN_FAIL" = abort ]; then
                break
            fi
        fi
    done 6<"$AU_TMP/xb-deps"

    # One that did not stop still runs: it waits for nothing
    for _xb_dname in $_xb_failed; do
        xen_waiting_drop "$_xb_dname"
    done

    # What was stopped starts in the opposite order
    awk '{ l[NR] = $0 } END { for (i = NR; i >= 1; i--) print l[i] }' "$AU_TMP/xb-stopped" >"$AU_TMP/xb-start"

    if [ -n "$_xb_failed" ] && [ "$XEN_SHUTDOWN_FAIL" = abort ]; then
        xen_broker_ack "$_xb_id" "refused$_xb_failed did not shut down"
        report_line ""
        report_line "Not rebooted:$_xb_failed did not shut down (XEN_SHUTDOWN_FAIL=abort). Starting the stopped guests again"

        # The ones never stopped do not wait for anything
        while IFS="$AU_TAB" read -r _xb_did _xb_dname _xb_drv <&6; do

            if ! grep -q "^$_xb_dname$AU_TAB" "$AU_TMP/xb-stopped"; then
                xen_waiting_drop "$_xb_dname"
            fi
        done 6<"$AU_TMP/xb-deps"

        xen_start_list "$AU_TMP/xb-start" || true
        notify "ACTION NEEDED" "reboot of the driver domain $_xb_name refused:$_xb_failed did not shut down" "$AU_REPORT"
        return 0
    fi

    xen_broker_ack "$_xb_id" "ok $(date +%s)"
    report_line ""
    report_line "Reboot of $_xb_name"

    # It goes (its domain id ends) and comes back under a new one
    _xb_waited=0

    while xen_domain_alive "$_xb_id" && [ "$_xb_waited" -lt "$AU_XB_BOOT" ]; do
        xen_guests_write
        sleep "${AU_XEN_POLL:-5}"
        _xb_waited=$((_xb_waited + ${AU_XEN_POLL:-5}))
    done

    _xb_status="OK"

    if xen_domain_alive "$_xb_id"; then
        check_item warn "$_xb_name was told it may reboot and is still up after $AU_XB_BOOT s; starting its guests again"
        _xb_status="ACTION NEEDED"
    elif xen_ready_wait "$_xb_name" "$AU_XB_READY"; then
        check_item ok "$_xb_name is back and ready ($(($(date +%s) - _xb_start)) s after the request)"
    elif [ -n "$(xen_dom_id "$_xb_name")" ]; then
        check_item warn "$_xb_name is back, but did not say it is ready within $AU_XB_READY s; starting its guests"
    else
        # Not restarted by itself (on_reboot of its config): by us
        if xen_guest_start "$_xb_name" && xen_ready_wait "$_xb_name" "$AU_XB_READY"; then
            check_item ok "$_xb_name did not come back by itself, started and ready"
        else
            check_item fail "$_xb_name did not come back: its guests stay down ($(cut -f 1 "$AU_TMP/xb-start" | words_line))"
            notify "FAILED" "the driver domain $_xb_name did not come back after its reboot, its guests are down" "$AU_REPORT"
            return 0
        fi
    fi

    report_line ""
    report_line "Guests"

    if [ -s "$AU_TMP/xb-start" ] && ! xen_start_list "$AU_TMP/xb-start"; then
        _xb_status="ACTION NEEDED"
    fi

    report_line ""
    report_line "Result: $_xb_status - driver domain $_xb_name rebooted, $(grep -c . "$AU_TMP/xb-stopped") guest(s) stopped for it, $(($(date +%s) - _xb_start)) s"
    notify "$_xb_status" "driver domain $_xb_name rebooted, its guests $([ "$_xb_status" = OK ] && echo "are back" || echo "need a look")" "$AU_REPORT"
}

# xen_broker_scan - one look at the requests: every one gets "working" at
# once, then one is done whose domain does not use the disks of another
# one that asks (that one takes it along). True when it did one
xen_broker_scan() {
    xen_broker_pending >"$AU_TMP/xb-pending"

    if [ ! -s "$AU_TMP/xb-pending" ]; then
        return 1
    fi

    while IFS="$AU_TAB" read -r _xc_id _xc_name <&7; do

        if [ -z "$(xen_dom_note "$_xc_id" reboot-ack)" ]; then
            xen_broker_ack "$_xc_id" "working $(date +%s)"
        fi
    done 7<"$AU_TMP/xb-pending"

    # The dom0's own run may be about to reboot it all
    if lock_is_held; then
        return 1
    fi

    cut -f 1 "$AU_TMP/xb-pending" >"$AU_TMP/xb-asking"

    while IFS="$AU_TAB" read -r _xc_id _xc_name <&7; do
        _xc_under=0

        for _xc_h in $(xen_disk_hosts "$_xc_id"); do

            if grep -qx -- "$_xc_h" "$AU_TMP/xb-asking"; then
                _xc_under=1
            fi
        done

        if [ "$_xc_under" = 0 ]; then
            xen_broker_handle "$_xc_id" "$_xc_name"
            return 0
        fi
    done 7<"$AU_TMP/xb-pending"

    return 1
}

# xen_guests_file - where the dom0's service tells what only root sees of
# the guests, for the live measurements (those run without root)
xen_guests_file() {
    printf '%s\n' "${AU_XEN_GUESTS:-$AU_ROOT/run/autoupgrade-xen/guests}"
}

# xen_guests_write - the guests as xl lists them, into that file: a line
# "at TIME", a line "host CPUS TOTAL_MB FREE_MB" and for every domain
# "dom NAME ID MEM_MB VCPUS STATE CPU_SECONDS". Only the dom0's service
# writes it (it runs as root anyway); everybody may read it, nobody else
# may write there. Without an answer of xl the file stays as it is, and
# who reads it sees from its time that it is old
xen_guests_write() {
    if [ "${AU_MODE:-}" != xen-watch ]; then
        return 0
    fi

    _xg_file=$(xen_guests_file)
    _xg_dir=${_xg_file%/*}

    if [ ! -d "$_xg_dir" ]; then
        mkdir -p "$_xg_dir" 2>/dev/null || return 0
        chmod 755 "$_xg_dir"
    fi

    _xg_now=$(date +%s)

    # The processors and the memory of the host: asked for every half
    # minute
    if [ $((_xg_now - ${AU_XG_INFO_AT:-0})) -ge 30 ]; then
        AU_XG_INFO=$(xl info 2>/dev/null </dev/null | awk '
            $1 == "nr_cpus" { c = $3 }
            $1 == "total_memory" { t = $3 }
            $1 == "free_memory" { f = $3 }
            END {
                if (c ~ /^[0-9]+$/ && t ~ /^[0-9]+$/ && f ~ /^[0-9]+$/)
                    print c, t, f
            }')
        AU_XG_INFO_AT=$_xg_now
    fi

    xl list 2>/dev/null </dev/null | awk -v at="$_xg_now" -v info="${AU_XG_INFO:-}" '
        NR > 1 && NF == 6 && $1 ~ /^[A-Za-z0-9._@-]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+(\.[0-9]+)?$/ {
            out = out "dom " $1 " " $2 " " $3 " " $4 " " $5 " " $6 "\n"
            n++
        }
        END {
            if (n) {
                print "at " at

                if (info != "")
                    print "host " info

                printf "%s", out
            }
        }' >"$_xg_file.tmp" 2>/dev/null

    if [ -s "$_xg_file.tmp" ]; then
        chmod 644 "$_xg_file.tmp"
        mv -f "$_xg_file.tmp" "$_xg_file"
    else
        rm -f "$_xg_file.tmp"
    fi
}

# xen_watch_main - --xen-watch: the dom0's service, looking for requests
# every AU_XB_INTERVAL seconds (one look with AU_XB_ONCE=1) and telling of
# the guests every AU_XG_INTERVAL seconds
xen_watch_main() {
    if [ "$(xen_role)" != dom0 ]; then
        die "--xen-watch is for a Xen dom0"
    fi

    xs_available || die "--xen-watch needs the xenstore tools"
    AU_LOG_FILE="$AU_LOG_DIR/xen-watch.txt"

    # Guests that run again by themselves do not wait any more
    if [ -f "$(xen_waiting_file)" ]; then

        cp "$(xen_waiting_file)" "$AU_TMP/xb-waiting"

        while IFS= read -r _xo_name <&3; do

            if [ -n "$(xen_dom_id "$_xo_name")" ]; then
                xen_waiting_drop "$_xo_name"
            fi
        done 3<"$AU_TMP/xb-waiting"
    fi

    _xw_since=${AU_XB_INTERVAL:-15}

    while :; do

        if [ "$_xw_since" -ge "${AU_XB_INTERVAL:-15}" ]; then
            _xw_since=0

            if [ -f "$AU_LOG_FILE" ] && [ "$(wc -l <"$AU_LOG_FILE")" -gt 5000 ]; then
                tail -n 2000 "$AU_LOG_FILE" >"$AU_LOG_FILE.tmp" && mv -f "$AU_LOG_FILE.tmp" "$AU_LOG_FILE"
            fi

            xen_broker_scan || true
        fi

        xen_guests_write

        if [ "${AU_XB_ONCE:-0}" = 1 ]; then
            return 0
        fi

        sleep "${AU_XG_INTERVAL:-5}"
        _xw_since=$((_xw_since + ${AU_XG_INTERVAL:-5}))
    done
}
