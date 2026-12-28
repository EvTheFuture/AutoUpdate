#!/bin/sh
# reboot.sh - hooks, reboot decision, delayed reboot, post-boot report
#
# REBOOT=auto reboots inside REBOOT_WINDOW (or with --reboot-if-needed) after
# the boot target passed verification; notify and never only report.
# State across the reboot: reboot_expected (kernel), reboot_tried (loop
# guard, with reboot_tried_boot_id and reboot_due: a run in the same boot
# finds the reboot waiting, not failed), reboot_zpools. --post-boot
# compares, reports and clears it.

# hooks_run NAME - run the executables in $AU_HOOKS_DIR/NAME.d in name
# order. Returns 1 if one failed or is not trusted.
hooks_run() {
    _hr_dir="$AU_HOOKS_DIR/$1.d"
    _hr_rc=0

    if [ ! -d "$_hr_dir" ]; then
        return 0
    fi

    # Who can write the directory can swap the hooks in it
    for _hr_d in "$AU_HOOKS_DIR" "$_hr_dir"; do

        if ! file_is_trusted "$_hr_d"; then
            check_item fail "hooks in $1.d not run: ${_hr_d} must be owned by root and not group/world writable"
            return 1
        fi
    done

    for _hr_hook in "$_hr_dir"/*; do

        if [ ! -f "$_hr_hook" ] || [ ! -x "$_hr_hook" ]; then
            continue
        fi

        _hr_name="$1.d/${_hr_hook##*/}"

        if ! file_is_trusted "$_hr_hook"; then
            check_item fail "hook $_hr_name not run: must be owned by root and not group/world writable"
            _hr_rc=1
            continue
        fi

        # The run lock (fd 9) is not passed on
        AU_HOOK=$1 AU_RUN_ID=$AU_RUN_ID AU_BACKEND=$AU_BACKEND \
            AU_KERNEL_TARGET=${AU_KERNEL_TARGET:-} "$_hr_hook" >"$AU_TMP/hook.out" 2>&1 9>&-
        _hr_status=$?

        if [ "$_hr_status" = 0 ]; then
            check_item ok "hook $_hr_name"
        else
            check_item fail "hook $_hr_name failed (exit $_hr_status)"
            _hr_rc=1
        fi

        head -n 20 "$AU_TMP/hook.out" | while IFS= read -r _hr_line; do
            report_line "         $_hr_line"
        done
    done

    return "$_hr_rc"
}

# Schedule the reboot REBOOT_DELAY_MIN minutes from now, without waiting
reboot_schedule() {
    if [ -n "${AU_REBOOT_CMD:-}" ]; then
        $AU_REBOOT_CMD "$REBOOT_DELAY_MIN"
        return
    fi

    sync

    if [ -d "$AU_ROOT/run/systemd/system" ] && have shutdown; then
        shutdown -r "+$REBOOT_DELAY_MIN" "autoupgrade: reboot into ${AU_KERNEL_TARGET:-new kernel}" >>"$AU_LOG_FILE" 2>&1 9>&-
        return
    fi

    # A script of its own, so ps shows what waits:
    # sh /run/autoupgrade/autoupgrade-reboot
    _rs_wait="$AU_RUN_DIR/autoupgrade-reboot"
    _rs_at=$(date -d "@$(($(date +%s) + REBOOT_DELAY_MIN * 60))" '+%H:%M' 2>/dev/null || echo "in $REBOOT_DELAY_MIN min")

    if mkdir -p "$AU_RUN_DIR" && printf '#!/bin/sh\n# autoupgrade: reboot into %s at %s;\n# autoupgrade --cancel-reboot stops it\nsleep %s\nsync\nreboot\n' \
        "${AU_KERNEL_TARGET:-the new kernel}" "$_rs_at" $((REBOOT_DELAY_MIN * 60)) >"$_rs_wait"; then
        nohup sh "$_rs_wait" >/dev/null 2>&1 9>&- &
    else
        nohup sh -c "sleep $((REBOOT_DELAY_MIN * 60)); sync; reboot" >/dev/null 2>&1 9>&- &
    fi

    echo "$!" >"$(reboot_pid_file)"
    log INFO "reboot at $_rs_at by pid $! (ps: autoupgrade-reboot), autoupgrade --cancel-reboot stops it"
}

# The process that reboots after the delay (no systemd), for --cancel-reboot
reboot_pid_file() {
    printf '%s/reboot.pid\n' "$AU_RUN_DIR"
}

# reboot_cancel_main - --cancel-reboot: stop a reboot that is scheduled
# with a delay, and forget it was expected
reboot_cancel_main() {
    _rc_pidf=$(reboot_pid_file)
    _rc_done=""

    if [ -n "${AU_REBOOT_CANCEL_CMD:-}" ]; then
        $AU_REBOOT_CANCEL_CMD && _rc_done=1
    elif [ -s "$_rc_pidf" ] && _rc_pid=$(cat "$_rc_pidf") && kill -0 "$_rc_pid" 2>/dev/null; then

        # The waiting shell, then its sleep
        if kill "$_rc_pid" 2>/dev/null; then
            pkill -P "$_rc_pid" sleep 2>/dev/null || true
            _rc_done=1
        fi
    elif [ -d "$AU_ROOT/run/systemd/system" ] && have shutdown && shutdown -c >>"$AU_LOG_FILE" 2>&1; then
        _rc_done=1
    fi

    rm -f "$_rc_pidf" "$AU_RUN_DIR/autoupgrade-reboot"

    if [ -z "$_rc_done" ]; then
        report_line "no scheduled reboot found to cancel (shutdown -c, or kill the waiting reboot by hand)"
        return "$AU_EXIT_FAIL"
    fi

    state_clear reboot_expected
    state_clear reboot_tried
    state_clear reboot_trial
    state_clear reboot_run_id

    # Diskless: the state on the boot media must not announce this reboot
    if be_has state_save; then
        be state_save
    fi

    log INFO "scheduled reboot cancelled"
    report_line "reboot cancelled; the upgrade stays installed, a later run (or autoupgrade --reboot-if-needed) reboots"

    if [ "$(xen_role)" = dom0 ] && [ "$XEN_SHUTDOWN" = yes ]; then
        report_line "Xen domains that were shut down for it stay down: rc-service xendomains start"
    fi

    return "$AU_EXIT_OK"
}

# reboot_soon_main - --reboot-now: a reboot that waits for its delay
# (REBOOT_DELAY_MIN) happens now. All before it is done already (the boot
# target, the hooks, the guests): the waiting ends, nothing else changes
reboot_soon_main() {
    _rs_pidf=$(reboot_pid_file)
    _rs_done=""

    if [ -n "${AU_REBOOT_NOW_CMD:-}" ]; then
        $AU_REBOOT_NOW_CMD && _rs_done=1
    elif [ -s "$_rs_pidf" ] && _rs_pid=$(cat "$_rs_pidf") && kill -0 "$_rs_pid" 2>/dev/null; then

        # Its sleep ended, the waiting script goes on with sync and reboot
        if pkill -P "$_rs_pid" sleep 2>/dev/null; then
            _rs_done=1
        fi
    elif [ -f "$AU_ROOT/run/systemd/shutdown/scheduled" ] && have shutdown; then
        # systemd: the scheduled shutdown -r, now
        sync
        shutdown -r now "autoupgrade: reboot now instead of after the delay" >>"$AU_LOG_FILE" 2>&1 && _rs_done=1
    fi

    if [ -z "$_rs_done" ]; then
        report_line "no reboot waits for its delay here (autoupgrade --reboot does one)"
        return "$AU_EXIT_FAIL"
    fi

    log INFO "scheduled reboot brought forward: now"
    report_line "rebooting now instead of after the delay"
    return "$AU_EXIT_OK"
}

# reboot_now_main - --reboot: a reboot now, the way a run does one: the
# boot target verified, the hooks, a dom0's guests shut down first, a
# storage driver domain's by its dom0
reboot_now_main() {
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    AU_RUN_NOTES=""
    AU_DISKLESS_NEW_KVER=""
    AU_REPORT="$AU_TMP/report"
    : >"$AU_REPORT"
    : >"$AU_TMP/start"
    report_line "autoupgrade $AU_VERSION reboot on $(host_ident), $(date '+%Y-%m-%d %H:%M')"
    report_line "Platform: $AU_BACKEND - $(be release)"
    report_line "Kernel:   $(kernel_running) (running)"
    AU_REBOOT_OVERRIDE=force
    _rn_why="asked for by hand (--reboot)"

    if [ "${AU_REBOOT_FORCED:-0}" = 1 ]; then
        _rn_why="forced by hand (--reboot=force)"
        report_line "Forced:   what would stop this reboot only warns"
    fi

    # A reboot that was pending keeps its reason
    if _rn_pending=$(state_get pending_reboot 2>/dev/null) && [ "$(state_get pending_reboot_boot_id 2>/dev/null)" = "$(boot_id)" ]; then
        _rn_why=$_rn_pending
    fi

    if [ "${AU_REBOOT_FORCED:-0}" = 1 ]; then
        reboot_phase "$_rn_why" "reboot forced by hand"
        return
    fi

    reboot_phase "$_rn_why" "reboot asked for by hand"
}

# reboot_forced TEXT - true for a forced reboot (--reboot=force), after
# saying what it goes past; false for every other reboot, which stops there
reboot_forced() {
    if [ "${AU_REBOOT_FORCED:-0}" != 1 ]; then
        return 1
    fi

    check_item warn "forced, so going on all the same: $1"
}

# ZFS pools imported now, to compare after the reboot
reboot_zpools() {
    if have zpool; then
        zpool list -H -o name 2>/dev/null | words_line
    fi
}

# reboot_phase WHY SUMMARY - verify the boot target, then reboot or record
# the pending reboot. Ends the run through run_finish.
reboot_phase() {
    _rb_why=$1
    _rb_summary=$2
    report_line ""
    report_line "Boot target"

    if ! kernel_section 1 && ! reboot_forced "the boot target did not pass its verification (above): this system may not come up"; then
        state_set boot_blocked "$AU_RUN_ID: $(be kernel_target 2>/dev/null)"
        run_finish "ACTION NEEDED" "$_rb_summary, new kernel failed boot verification, not rebooting" "$AU_EXIT_ACTION"
        return
    fi

    # What else must be right before this system boots again (PiKVM: the
    # KVMD configuration)
    # The reboot stays needed: it is recorded as pending
    if be_has reboot_veto && _rb_veto=$(be reboot_veto) && ! reboot_forced "$_rb_veto"; then
        check_item fail "$_rb_veto"
        state_set pending_reboot "$AU_RUN_ID: $_rb_why"
        state_set pending_reboot_boot_id "$(boot_id)"
        run_finish "ACTION NEEDED" "$_rb_summary, not rebooting" "$AU_EXIT_ACTION"
        return
    fi

    # The packet filter would not be loaded after this boot (firewall_after
    # said why)
    if [ -n "${AU_FIREWALL_VETO:-}" ] && ! reboot_forced "$AU_FIREWALL_VETO"; then
        state_set pending_reboot "$AU_RUN_ID: $_rb_why"
        state_set pending_reboot_boot_id "$(boot_id)"
        run_finish "ACTION NEEDED" "$_rb_summary, not rebooting: $AU_FIREWALL_VETO" "$AU_EXIT_ACTION"
        return
    fi

    state_clear boot_blocked
    AU_KERNEL_TARGET=$(be kernel_target 2>/dev/null)
    # The reason of an earlier pending reboot already starts with its run
    # id; keep the first one instead of stacking more in front
    case "$_rb_why" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-*:*)
        state_set pending_reboot "$_rb_why"
        ;;
    *)
        state_set pending_reboot "$AU_RUN_ID: $_rb_why"
        ;;
    esac
    state_set pending_reboot_boot_id "$(boot_id)"
    report_line ""
    report_line "Reboot"
    check_item info "reboot needed: $(printf '%s\n' "$_rb_why" | sed 's/^\([0-9]\{8\}-[0-9]\{6\}-[0-9]*: \)*//')"

    # Loop guard: a kernel that was tried and did not come up is not
    # tried again automatically
    _rb_tried=$(state_get reboot_tried 2>/dev/null)

    if [ -n "$AU_KERNEL_TARGET" ] && [ "$_rb_tried" = "$AU_KERNEL_TARGET" ] &&
        [ "$(kernel_running)" != "$AU_KERNEL_TARGET" ]; then

        # Tried in this very boot: that reboot has not happened yet. It
        # waits for its delay (a second run in that time is no failed
        # boot), or it was stopped by hand and is scheduled again
        if [ "${AU_REBOOT_FORCED:-0}" = 1 ]; then
            # Forced: tried before or not, and waiting or not, it is done
            # (again) now
            if [ "$(state_get reboot_tried_boot_id 2>/dev/null)" != "$(boot_id)" ]; then
                reboot_forced "booting $AU_KERNEL_TARGET was tried before and the system came back on $(kernel_running)"
            fi
        elif [ "$(state_get reboot_tried_boot_id 2>/dev/null)" = "$(boot_id)" ]; then
            _rb_due=$(state_get reboot_due 2>/dev/null) || _rb_due=0

            case "$_rb_due" in
            "" | *[!0-9]*) _rb_due=0 ;;
            esac

            # Five minutes more: a system on its way down takes its time
            if [ "$(date +%s)" -le "$((_rb_due + 300))" ]; then
                _rb_by=$(state_get reboot_run_id 2>/dev/null) || _rb_by=""
                _rb_at=$(date -d "@$_rb_due" '+%H:%M' 2>/dev/null) || _rb_at="soon"
                check_item info "the reboot into $AU_KERNEL_TARGET is scheduled already${_rb_by:+, by run $_rb_by}: at $_rb_at (autoupgrade --reboot-now does it now, --cancel-reboot stops it)"
                run_finish "REBOOT PENDING" "$_rb_summary, the reboot into $AU_KERNEL_TARGET is scheduled already" "$AU_EXIT_REBOOT"
                return
            fi

            _rb_was="earlier"

            if [ "$_rb_due" -gt 0 ]; then
                _rb_was=$(date -d "@$_rb_due" '+%H:%M' 2>/dev/null) || _rb_was="earlier"
                _rb_was="for $_rb_was"
            fi

            check_item warn "a reboot into $AU_KERNEL_TARGET was scheduled $_rb_was and did not happen (stopped by hand?): scheduling it again"
        else
            check_item fail "booting $AU_KERNEL_TARGET was tried and the system came back on $(kernel_running); not trying again (remove $AU_STATE_DIR/state/reboot_tried to retry)"
            run_finish "ACTION NEEDED" "$_rb_summary, earlier boot into $AU_KERNEL_TARGET failed" "$AU_EXIT_ACTION"
            return
        fi
    fi

    _rb_mode=$REBOOT

    # The command line wins over the configuration
    case "$AU_REBOOT_OVERRIDE" in
    no) _rb_mode=never ;;
    force) _rb_mode=auto ;;
    esac

    # A kernel installed by someone else may be one the admin chose not to
    # boot; it is only rebooted into by hand or with --reboot-if-needed
    if [ "${AU_EXTERNAL_KERNEL:-0}" = 1 ] && [ "$AU_REBOOT_OVERRIDE" != force ] && [ "$_rb_mode" = auto ]; then
        check_item warn "the pending kernel was not installed by autoupgrade: no automatic reboot (reboot by hand or run with --reboot-if-needed)"
        run_finish "REBOOT PENDING" "$_rb_summary" "$AU_EXIT_REBOOT"
        return
    fi

    case "$_rb_mode" in
    never | notify)
        check_item warn "not rebooting (REBOOT=$_rb_mode${AU_REBOOT_OVERRIDE:+, --no-reboot}): reboot by hand"
        run_finish "REBOOT PENDING" "$_rb_summary" "$AU_EXIT_REBOOT"
        return
        ;;
    esac

    if [ "$AU_REBOOT_OVERRIDE" != force ] && window_closed; then
        check_item info "REBOOT_WINDOW is closed: only a run with --reboot-if-needed reboots"
        run_finish "REBOOT PENDING" "$_rb_summary" "$AU_EXIT_REBOOT"
        return
    fi

    if [ "$AU_REBOOT_OVERRIDE" != force ] && ! time_in_window "$REBOOT_WINDOW"; then
        check_item info "outside the reboot window $REBOOT_WINDOW, the next run inside it reboots"
        run_finish "REBOOT PENDING" "$_rb_summary" "$AU_EXIT_REBOOT"
        return
    fi

    # A Xen guest that serves disks to other guests: never under them
    # (XEN_BACKEND_REBOOT=never), or only once the dom0 stopped them
    _rb_backend=0

    if [ "$(xen_role)" = domU ] && [ "$XEN_BACKEND_REBOOT" != self ] && xen_serves_disks; then

        if [ "$XEN_BACKEND_REBOOT" = never ]; then
            check_item warn "not rebooting${AU_REBOOT_FORCED:+, forced or not}: this host serves disks to other Xen guests (XEN_BACKEND_REBOOT=never); reboot by hand with them stopped"
            run_finish "REBOOT PENDING" "$_rb_summary" "$AU_EXIT_REBOOT"
            return
        fi

        _rb_backend=1
    fi

    if ! hooks_run pre-reboot && ! reboot_forced "a pre-reboot hook failed, which cancels a reboot"; then
        run_finish "ACTION NEEDED" "$_rb_summary, a pre-reboot hook cancelled the reboot" "$AU_EXIT_ACTION"
        return
    fi

    state_set reboot_expected "${AU_KERNEL_TARGET:-$(kernel_running)}"
    state_set reboot_tried "${AU_KERNEL_TARGET:-$(kernel_running)}"
    state_set reboot_tried_boot_id "$(boot_id)"
    state_set reboot_run_id "$AU_RUN_ID"
    state_set reboot_at "$(date +%s)"
    state_set reboot_zpools "$(reboot_zpools)"
    state_set reboot_xen_role "$(xen_role)"
    state_clear reboot_trial

    # Trial boot: the new kernel boots once, the running one stays default
    if [ "$TRIAL_BOOT" = auto ] && [ -n "$AU_KERNEL_TARGET" ] &&
        [ "$AU_KERNEL_TARGET" != "$(kernel_running)" ] && be_has trial_boot_arm; then

        if be trial_boot_arm "$AU_KERNEL_TARGET"; then
            state_set reboot_trial 1
            check_item ok "trial boot: $AU_KERNEL_TARGET boots once, $(kernel_running) stays the default until confirmed"
        else
            check_item warn "trial boot could not be set up, rebooting with $AU_KERNEL_TARGET as default"
        fi
    fi

    # Xen dom0: the domains are shut down after the notification went out,
    # as a driver domain may carry the network
    _rb_xen=""

    if [ "$XEN_SHUTDOWN" = yes ] && [ "$(xen_role)" = dom0 ] && _rb_xen=$(xen_shutdown_plan); then
        check_item info "Xen: shutting down $_rb_xen; then rebooting into ${AU_KERNEL_TARGET:-the current kernel}"
    elif [ "$_rb_backend" = 1 ]; then
        _rb_xen=""
        check_item info "Xen: this host serves disks to other guests; asking the dom0 to shut them down, then rebooting into ${AU_KERNEL_TARGET:-the current kernel}"
    else
        _rb_xen=""
        check_item info "rebooting in $REBOOT_DELAY_MIN minute(s) into ${AU_KERNEL_TARGET:-the current kernel}"
    fi

    # From here on the run must finish when the terminal goes away: a Xen
    # driver domain may carry dom0's network, and an ssh session (with the
    # hang-up signal to this run) ends when it stops. Writes to the gone
    # terminal or pipe fail quietly, the log has everything. HUP is ignored
    # so that what runs from here (xl shutdown) does not die with it
    trap '' HUP
    trap ':' PIPE

    run_finish REBOOTING "$_rb_summary" "$AU_EXIT_REBOOT"
    _rb_rc=$?

    if [ -n "$_rb_xen" ]; then
        report_line ""
        report_line "Xen domains"

        if ! xen_domains_shutdown; then
            state_clear reboot_expected
            state_clear reboot_tried
            state_clear reboot_trial
            report_line ""
            report_line "Result: ACTION NEEDED - a Xen domain did not shut down, reboot cancelled; domains already stopped stay down"
            notify "ACTION NEEDED" "a Xen domain did not shut down, reboot cancelled" "$AU_REPORT"
            return "$AU_EXIT_ACTION"
        fi

        # The guests are down, do not wait any longer
        REBOOT_DELAY_MIN=0
    fi

    if [ "$_rb_backend" = 1 ]; then
        report_line ""
        report_line "Xen guests on this host's disks"

        if ! xen_backend_reboot; then
            state_clear reboot_expected
            state_clear reboot_tried
            state_clear reboot_trial
            state_set last_run "$(date +%s) ACTION NEEDED" 2>/dev/null || true
            report_line ""
            report_line "Result: ACTION NEEDED - not rebooted: the dom0 did not stop the guests on this host's disks; the reboot stays pending"
            notify "ACTION NEEDED" "not rebooted, the dom0 did not stop the guests on this host's disks" "$AU_REPORT"
            return "$AU_EXIT_ACTION"
        fi

        # They are down and wait for us
        REBOOT_DELAY_MIN=0
    fi
    # Diskless: the state for the post-boot report to the boot media
    if be_has state_save; then
        be state_save
    fi

    # When it is due: a run before that finds the reboot waiting
    state_set reboot_due "$(($(date +%s) + REBOOT_DELAY_MIN * 60))"
    log INFO "scheduling reboot in $REBOOT_DELAY_MIN minute(s)"
    reboot_schedule

    # A delay leaves time to change one's mind
    if [ "$REBOOT_DELAY_MIN" -gt 0 ]; then
        report_line ""
        report_line "To cancel the reboot: autoupgrade --cancel-reboot (it is in $REBOOT_DELAY_MIN min)"
    fi

    return "$_rb_rc"
}

# Failed services after boot, one per line
postboot_failed_services() {
    if [ -d "$AU_ROOT/run/systemd/system" ] && have systemctl; then
        systemctl --failed --no-legend --plain 2>/dev/null | awk '{ print $1 }'
    elif have rc-status; then
        rc-status --crashed 2>/dev/null
    fi
}

# True if a service is running
service_is_running() {
    if [ -d "$AU_ROOT/run/systemd/system" ] && have systemctl; then
        systemctl is-active --quiet "$1"
    elif have rc-service; then
        rc-service "$1" status >/dev/null 2>&1
    else
        return 1
    fi
}

# min_sec SECONDS - "4m05s"
min_sec() {
    printf '%dm%02ds' $(($1 / 60)) $(($1 % 60))
}

# --post-boot: report on the boot that autoupgrade asked for
postboot_main() {
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    AU_REPORT="$AU_TMP/report"
    : >"$AU_REPORT"
    # A Xen guest: up, for a dom0 that waits to start the guests on its disks
    xen_ready_note

    if ! _pb_expected=$(state_get reboot_expected 2>/dev/null); then
        log INFO "post-boot: no reboot by autoupgrade pending"
        notify_flush_spool
        return "$AU_EXIT_OK"
    fi

    report_line "autoupgrade $AU_VERSION post-boot report on $(host_ident), $(date '+%Y-%m-%d %H:%M')"
    report_line "Platform: $AU_BACKEND - $(be release)"
    report_line ""
    report_line "Boot"
    _pb_running=$(kernel_running)
    _pb_fell_back=0

    if [ "$_pb_running" = "$_pb_expected" ]; then
        check_item ok "running the expected kernel $_pb_running"
    else
        check_item fail "running $_pb_running, expected $_pb_expected: the new kernel did not come up"
        _pb_fell_back=1
    fi

    _pb_failed=$(postboot_failed_services | words_line)

    if [ -n "$_pb_failed" ]; then
        check_item fail "failed services: $_pb_failed"
    else
        check_item ok "no failed services"
    fi

    for _pb_svc in $CONFIRM_SERVICES; do

        if service_is_running "$_pb_svc"; then
            check_item ok "$_pb_svc is running"
        else
            check_item fail "$_pb_svc is not running"
        fi
    done

    # A dom0 must come back under the hypervisor, not as plain Linux
    if [ "$(state_get reboot_xen_role 2>/dev/null)" = dom0 ]; then

        if [ "$(xen_role)" = dom0 ]; then
            check_item ok "running as Xen dom0"
        else
            check_item fail "booted without the Xen hypervisor (the boot entry was not the Xen one)"
        fi
    fi

    # How long the reboot took: from the run's decision until the new kernel
    # started (domains, shutdown, firmware, boot loader), then the boot
    _pb_at=$(state_get reboot_at 2>/dev/null)
    _pb_up=$(awk '{ printf "%d", $1 }' "$AU_ROOT/proc/uptime" 2>/dev/null)

    if [ -n "$_pb_at" ] && [ -n "$_pb_up" ]; then
        _pb_start=$(($(date +%s) - _pb_up))
        _pb_down=$((_pb_start - _pb_at))

        if [ "$_pb_down" -ge 0 ]; then
            check_item info "the new kernel started $(min_sec "$_pb_down") after the reboot began (domains, shutdown, firmware); this report runs $(min_sec "$_pb_up") after that"
        fi
    fi

    _pb_pools=$(state_get reboot_zpools 2>/dev/null)
    _pb_now=" $(reboot_zpools) "

    for _pb_pool in $_pb_pools; do

        case "$_pb_now" in
        *" $_pb_pool "*) check_item ok "zfs pool $_pb_pool imported" ;;
        *) check_item fail "zfs pool $_pb_pool is not imported" ;;
        esac
    done

    if [ "$(state_get reboot_trial 2>/dev/null)" = 1 ] && [ "$_pb_fell_back" = 1 ]; then
        check_item info "trial boot: $_pb_running stays the default boot entry"
    fi

    hooks_run post-boot
    state_clear reboot_expected
    state_clear reboot_at
    state_clear reboot_zpools
    state_clear reboot_xen_role
    state_clear pending_reboot
    state_clear pending_reboot_boot_id
    notify_flush_spool

    if [ "$_pb_fell_back" = 1 ]; then
        _pb_status="BOOT FELL BACK"
        _pb_summary="booted $_pb_running instead of $_pb_expected"
    elif [ "$AU_CHECK_FAILS" -gt 0 ]; then
        _pb_status="BOOT PROBLEM"
        _pb_summary="$AU_CHECK_FAILS problem(s) after booting $_pb_running"
    else
        _pb_status="BOOT OK"
        _pb_summary="$_pb_running"
        state_clear reboot_tried

        if [ "$(state_get reboot_trial 2>/dev/null)" = 1 ] && be_has trial_boot_confirm; then

            if be trial_boot_confirm; then
                check_item ok "trial boot confirmed, $_pb_running is the default now"
            else
                check_item warn "could not make $_pb_running the default boot entry"
            fi
        fi
    fi

    state_clear reboot_trial

    # The arrays and pools as they are after the boot. No reason to doubt
    # the new kernel, so it is looked at when that is decided
    check_disks
    _pb_tell=$_pb_status

    if [ -n "$AU_DISKS_BAD$AU_DISKS_NEW" ]; then
        _pb_summary="$_pb_summary; ${AU_DISKS_BAD:-$AU_DISKS_NEW}"

        if [ "$_pb_status" = "BOOT OK" ]; then
            _pb_tell="ACTION NEEDED"
        fi
    fi

    report_line ""
    report_line "Result: $_pb_status - $_pb_summary. Log: $AU_LOG_FILE"
    notify "$_pb_tell" "$_pb_summary" "$AU_REPORT"

    if [ "$_pb_status" = "BOOT OK" ]; then
        return "$AU_EXIT_OK"
    fi

    return "$AU_EXIT_ACTION"
}
