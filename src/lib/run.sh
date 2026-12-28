#!/bin/sh
# run.sh - the upgrade run (no mode option)
#
# Pre-flight, plan, guards, disk space, upgrade, collect, report. Nothing
# is changed before every check has passed.

# Packages whose removal stops a run
run_protected_list() {
    if [ "$PROTECTED_PKGS" != auto ]; then
        printf '%s\n' "$PROTECTED_PKGS"
    elif be_has protected_default; then
        be protected_default
    fi
}

# autoremove_phase - packages no longer needed (Debian, Proxmox): AUTOREMOVE
# =no reports them, yes or purge removes them in a run (not in a dry run or
# a check). A protected package among them stops the removal
autoremove_phase() {
    if ! be_has autoremove_list; then
        return 0
    fi

    _ap_list=$(be autoremove_list | sort -u)

    if [ -z "$_ap_list" ]; then
        return 0
    fi

    _ap_n=$(printf '%s\n' "$_ap_list" | wc -l | tr -d ' ')
    _ap_words=$(printf '%s\n' "$_ap_list" | words_line)

    if [ "$AUTOREMOVE" = no ]; then
        check_item info "$_ap_n package(s) no longer needed: $_ap_words (AUTOREMOVE=yes removes them)"
        return 0
    fi

    _ap_protected=$(run_protected_list)

    for _ap_pkg in $_ap_list; do

        if pkg_in_list "$_ap_pkg" "$_ap_protected"; then
            check_item warn "not removing the packages no longer needed: $_ap_pkg is protected (PROTECTED_PKGS)"
            return 0
        fi
    done

    if [ "$AU_MODE" != run ] || [ "$AU_DRY_RUN" = 1 ]; then
        check_item info "would remove $_ap_n package(s) no longer needed: $_ap_words"
    elif be autoremove; then
        check_item ok "removed $_ap_n package(s) no longer needed: $_ap_words"
    else
        check_item warn "removing the packages no longer needed failed, see $AU_LOG_FILE"
    fi
}

# Finish a run: report line, notification, exit code
# upgrade_progress_start TOTAL - while the upgrade runs, a line now and
# then on the output (not the log: that has all of it) of how far it is,
# from what the package manager wrote to the log since now: apk and
# pacman count "(N/M) ...", apt is counted by its "Unpacking" and
# "Setting up" lines of TOTAL packages. A line when that changes (every
# 5 s at most), and every minute when it does not, with how long it has
# been at it: a run that hangs shows so. upgrade_progress_stop ends it
upgrade_progress_start() {
    AU_PROGRESS_PID=""

    if [ "${AU_PROGRESS:-1}" != 1 ] || [ -z "$AU_LOG_FILE" ]; then
        return 0
    fi

    _up_from=$(wc -l <"$AU_LOG_FILE" 2>/dev/null || echo 0)
    AU_PROGRESS_READY="${AU_TMP:-/tmp}/progress-watch.$$"
    rm -f -- "$AU_PROGRESS_READY"
    (
        # None of the run's traps here (its cleanup above all); output that
        # is gone ends this alone
        trap - EXIT HUP INT TERM PIPE
        : >"$AU_PROGRESS_READY"
        _up_last=""
        _up_at=$(date +%s)
        _up_said=$_up_at

        # The sleep outlives this subshell when it is ended: it must not
        # hold the lock of the run (fd 9) or its output meanwhile
        while sleep "${AU_PROGRESS_EVERY:-5}" >/dev/null 2>&1 9>&-; do
            _up_now=$(tail -n "+$((_up_from + 1))" "$AU_LOG_FILE" 2>/dev/null | awk -v total="$1" '
                /^\( *[0-9]+\/[0-9]+\) / {
                    s = $0
                    n = $0
                    sub(/^\( */, "", n)
                    split(n, a, /[\/)]/)
                    done = a[1]
                    all = a[2]
                    next
                }
                /^(Unpacking|Setting up) / {
                    k++
                    s = $0
                    next
                }
                NF { last = $0 }
                END {
                    if (all > 0)
                        printf "%d%% %s", done * 100 / all, s
                    else if (k > 0 && total > 0) {
                        p = int(k * 100 / (2 * total))
                        printf "%d%% %s", (p > 99 ? 99 : p), s
                    } else if (last != "")
                        printf "... %s", last
                }')
            _up_t=$(date +%s)

            if [ -z "$_up_now" ]; then
                continue
            fi

            if [ "$_up_now" != "$_up_last" ]; then
                printf '  [%4s] %.110s\n' "${_up_now%% *}" "${_up_now#* }"
                _up_last=$_up_now
                _up_at=$_up_t
                _up_said=$_up_t
            elif [ $((_up_t - _up_said)) -ge 60 ]; then
                printf '  [%4s] still at it for %dm: %.90s\n' "${_up_now%% *}" $(((_up_t - _up_at) / 60)) "${_up_now#* }"
                _up_said=$_up_t
            fi
        done
    ) &
    AU_PROGRESS_PID=$!
}

# upgrade_progress_stop - the lines of upgrade_progress_start end
upgrade_progress_stop() {
    if [ -n "${AU_PROGRESS_PID:-}" ]; then
        bg_stop "$AU_PROGRESS_PID" "$AU_PROGRESS_READY"
        AU_PROGRESS_PID=""
    fi
}

# packages_refresh - the package sources asked for what there is (the
# refresh of the backend). It waits for every source: minutes when one
# does not answer (a tunnel that is down, no name service). So that this
# is seen, a line on the output after 15 s and then every 30 s; and when
# it failed, AU_REFRESH_WHY has how long it took and what the package
# manager said of it
packages_refresh() {
    AU_REFRESH_WHY=""
    _pr_from=0

    if [ -n "$AU_LOG_FILE" ] && [ -f "$AU_LOG_FILE" ]; then
        _pr_from=$(wc -c <"$AU_LOG_FILE" 2>/dev/null | tr -d ' ')
    fi

    _pr_t0=$(date +%s)
    _pr_pid=""
    _pr_ready="${AU_TMP:-/tmp}/refresh-watch.$$"

    if [ "${AU_PROGRESS:-1}" = 1 ]; then
        rm -f -- "$_pr_ready"
        (
            trap - EXIT HUP INT TERM PIPE
            : >"$_pr_ready"
            _pr_n=0
            _pr_next=${AU_REFRESH_SAY:-15}

            # The sleep outlives this subshell when it is ended: it must
            # not hold the lock of the run (fd 9) or its output meanwhile,
            # the next run and whoever reads the output would wait for it
            while sleep 5 >/dev/null 2>&1 9>&-; do
                _pr_n=$((_pr_n + 5))

                if [ "$_pr_n" -ge "$_pr_next" ]; then
                    printf '  [info] the package sources are asked for %s s now: one of them may not answer (network, name service)\n' "$_pr_n"
                    _pr_next=$((_pr_n + 30))
                fi
            done
        ) &
        _pr_pid=$!
    fi

    be refresh && _pr_rc=0 || _pr_rc=$?

    if [ -n "$_pr_pid" ]; then
        bg_stop "$_pr_pid" "$_pr_ready"
    fi

    if [ "$_pr_rc" != 0 ]; then
        _pr_said=""

        # What the package manager wrote of it: its warnings and errors,
        # the first two of them
        if [ -n "$AU_LOG_FILE" ] && [ -f "$AU_LOG_FILE" ]; then
            _pr_said=$(tail -c "+$((_pr_from + 1))" "$AU_LOG_FILE" 2>/dev/null |
                sed -n 's/^[ \t]*\(WARNING\|ERROR\|E\|W\|Err\|error\):[0-9]* *//p' |
                awk 'NF && !seen[$0]++ { printf "%s%s", (n++ ? "; " : ""), $0 } n >= 2 { exit }' | cut -c 1-240)
        fi

        AU_REFRESH_WHY="after $(($(date +%s) - _pr_t0)) s${_pr_said:+: $_pr_said}"
    fi

    return "$_pr_rc"
}

# run_finish STATUS SUMMARY EXIT_CODE
run_finish() {
    _rf_disks=${AU_DISKS_BAD:-}

    if [ -z "$_rf_disks" ]; then
        _rf_disks=${AU_DISKS_NEW:-}
    fi

    # A disk of an array or a pool is broken, or shows signs of it: what
    # the run did stands, and this is said as ACTION NEEDED. A reboot it
    # decided on is not changed by it, only the word it is told with. Not
    # in a dry run, nor in what a release upgrade runs before itself
    _rf_tell=$1

    if [ -n "$_rf_disks" ] && [ "$AU_DRY_RUN" != 1 ] && [ "${AU_NOTIFY_HOLD:-0}" != 1 ]; then

        case "$1" in
        OK) set -- "ACTION NEEDED" "$2; $_rf_disks" "$AU_EXIT_ACTION" ;;
        *) set -- "$1" "$2; $_rf_disks" "$3" ;;
        esac

        case "$1" in
        REBOOTING | "REBOOT PENDING") _rf_tell="ACTION NEEDED" ;;
        *) _rf_tell=$1 ;;
        esac
    fi

    report_line ""
    report_line "Result: $1 - $2. Log: $AU_LOG_FILE"
    AU_LAST_SUMMARY=$2

    if [ "$AU_DRY_RUN" = 1 ]; then
        log INFO "dry run, no notification sent"
    elif [ "${AU_NOTIFY_HOLD:-0}" = 1 ]; then
        log INFO "no notification of its own: the release upgrade that follows reports it"
    elif [ "$1" = OK ] && [ "$3" = "$AU_EXIT_OK" ] && [ "$NOTIFY_NOOP" != yes ]; then
        log INFO "nothing upgraded, no notification (NOTIFY_NOOP=no)"
    else
        notify "$_rf_tell" "$2" "$AU_REPORT"
    fi

    # When it last ran and how it ended, for tools/deploy.sh; a read-only
    # state directory (PiKVM outside rw) only loses the note
    if [ "$AU_DRY_RUN" != 1 ]; then
        state_set last_run "$(date +%s) $1" 2>/dev/null || true
    fi

    log INFO "run finished: $1 - $2 (exit $3)"
    return "$3"
}

# Clear the pending reboot once the machine has rebooted
run_pending_reboot() {
    if ! _rp_state=$(state_get pending_reboot 2>/dev/null); then
        return 1
    fi

    _rp_boot=$(state_get pending_reboot_boot_id 2>/dev/null)

    if [ -n "$_rp_boot" ] && [ "$_rp_boot" != "$(boot_id)" ]; then
        log INFO "rebooted since the pending reboot was recorded, clearing it"
        state_clear pending_reboot
        state_clear pending_reboot_boot_id
        return 1
    fi

    printf '%s\n' "$_rp_state"
}

# The guards on the plan: protected packages, number of removals
run_guards() {
    _rg_protected=$(run_protected_list)
    _rg_hit=""

    for _rg_pkg in $AU_PLAN_REMOVE_PKGS; do

        if pkg_in_list "$_rg_pkg" "$_rg_protected"; then
            _rg_hit="$_rg_hit $_rg_pkg"
        fi
    done

    if [ -n "$_rg_hit" ]; then
        check_item fail "the upgrade would remove protected package(s):$_rg_hit"
    fi

    _rg_count=$(printf '%s\n' "$AU_PLAN_REMOVE_PKGS" | wc -w | tr -d ' ')

    # A release upgrade removes many packages (libraries that have a new
    # name in the next release): the number is said, not limited. What is
    # no library is named, to be read
    if [ -n "${AU_RELEASE_TARGET:-}" ]; then

        if [ "$_rg_count" -gt 0 ]; then
            _rg_other=$(printf '%s\n' "$AU_PLAN_REMOVE_PKGS" | tr ' ' '\n' | grep -v -e '^lib' -e '^$' | words_line)
            check_item info "the release upgrade removes $_rg_count package(s), which is usual (MAX_REMOVALS is for the daily run)${_rg_other:+; not libraries among them: $_rg_other}"
        fi

        run_guard_backend
        return 0
    fi

    run_guard_backend

    if [ "$_rg_count" -gt "$MAX_REMOVALS" ]; then
        check_item fail "the upgrade would remove $_rg_count packages, more than MAX_REMOVALS=$MAX_REMOVALS"
    fi
}

# What the backend says must not be upgraded now (diskless Alpine: lbu
# with changes that are not saved)
run_guard_backend() {
    if be_has upgrade_guard; then
        be upgrade_guard
    fi
}

# List config files left for merging since the run started
run_conffiles() {
    if ! be_has conffile_patterns; then
        return 0
    fi

    for _rc_pat in $(be conffile_patterns); do
        find "$AU_ROOT/etc" -xdev -name "$_rc_pat" -newer "$AU_TMP/start" 2>/dev/null
    done | sed "s|^$AU_ROOT||" | sort -u
}

# Summary text for subject lines: "12 pkgs, kernel change, 2 held"
run_summary() {
    _rs_text="$1 pkgs"

    if [ -n "${AU_RELEASE_TARGET:-}" ]; then
        _rs_text="release upgrade to $AU_RELEASE_TARGET, $_rs_text"
    fi

    if [ "$AU_PLAN_KERNEL" = 1 ]; then
        _rs_text="$_rs_text, kernel change"
    fi

    if [ -n "$2" ]; then
        _rs_text="$_rs_text, $(printf '%s\n' "$2" | wc -w | tr -d ' ') held"
    fi

    if [ "${AU_DOCKER_UPDATED:-0}" -gt 0 ]; then
        _rs_text="$_rs_text, $AU_DOCKER_UPDATED containers updated"
    fi

    if [ "${AU_DOCKER_FAILED:-0}" = 1 ]; then
        _rs_text="$_rs_text, container update rolled back"
    fi

    printf '%s\n' "$_rs_text"
}

# run_oom_note SINCE - when the kernel killed a process for lack of memory
# after SINCE (seconds of uptime): which one, the memory there is, and how
# to finish the upgrade
run_oom_note() {
    _ro_kill=$(dmesg 2>/dev/null | awk -v since="$1" '
        /Out of memory: Killed process|oom-kill:/ {
            t = $0
            sub(/^\[ */, "", t)
            sub(/\].*/, "", t)

            if (t + 0 >= since + 0 && match($0, /Killed process [0-9]+ \([^)]*\)/)) {
                name = substr($0, RSTART, RLENGTH)
                sub(/.*\(/, "", name)
                sub(/\)$/, "", name)
            }
        }
        END { print name }')

    if [ -z "$_ro_kill" ]; then
        return 0
    fi

    _ro_mem=$(awk '$1 == "MemTotal:" { m = int($2 / 1024) } $1 == "SwapTotal:" { s = int($2 / 1024) }
        END { printf "%d MB RAM, %s", m, (s > 0 ? s " MB swap" : "no swap") }' "$AU_ROOT/proc/meminfo" 2>/dev/null)

    case "$AU_BACKEND" in
    alpine-*) _ro_fix="apk fix" ;;
    debian | ubuntu | proxmox) _ro_fix="dpkg --configure -a" ;;
    *) _ro_fix="" ;;
    esac

    check_item fail "out of memory: the kernel killed $_ro_kill during the upgrade (${_ro_mem:-memory unknown}); add memory or swap, then finish it${_ro_fix:+ with $_ro_fix} before a reboot"
}

# run_release_tool - the release upgrade done by the system's own tool
# (be release_run), with what autoupgrade does around an upgrade: the
# hooks, the fallback kernel, the config files to merge, the reboot
run_release_tool() {
    report_line ""
    report_line "Upgrade"

    if [ "$AU_DRY_RUN" = 1 ]; then
        check_item info "dry run: would upgrade to $AU_RELEASE_TARGET now"
        run_finish OK "dry run, release upgrade to $AU_RELEASE_TARGET" "$AU_EXIT_OK"
        return
    fi

    if ! hooks_run pre-upgrade; then
        run_finish "ACTION NEEDED" "a pre-upgrade hook stopped the upgrade" "$AU_EXIT_ACTION"
        return
    fi

    # A new release brings its kernels: the running one stays to boot
    AU_PLAN_KERNEL=1

    if ! lkg_snapshot; then
        run_finish "ACTION NEEDED" "the fallback kernel could not be saved" "$AU_EXIT_ACTION"
        return
    fi

    log INFO "release upgrade to $AU_RELEASE_TARGET"
    AU_UPGRADE_STARTED=1
    state_clear release_switched

    if ! be release_run "$AU_RELEASE_TARGET"; then
        cleanup_run
        check_item fail "the release upgrade to $AU_RELEASE_TARGET failed, see $AU_LOG_FILE"

        if [ -s "$AU_TMP/upgrade-why" ]; then
            while IFS= read -r _rt_why; do
                report_line "         $_rt_why"
            done <"$AU_TMP/upgrade-why"
        fi

        if [ "$FALLBACK" = yes ]; then
            lkg_restore_modules
        fi

        run_finish FAILED "the release upgrade to $AU_RELEASE_TARGET failed" "$AU_EXIT_FAIL"
        return
    fi

    cleanup_run
    state_set last_upgrade "$(date +%s) 0" 2>/dev/null || true
    check_item ok "upgraded to $AU_RELEASE_TARGET"

    if be_has release_after; then
        be release_after "$AU_RELEASE_TARGET"
    fi

    if [ "$FALLBACK" = yes ]; then
        lkg_restore_modules
    fi

    _rt_conf=$(run_conffiles)

    if [ -n "$_rt_conf" ]; then
        check_item warn "new config files to merge:"

        printf '%s\n' "$_rt_conf" | while IFS= read -r _rt_file; do
            report_line "         $_rt_file"
        done
    fi

    if ! hooks_run post-upgrade; then
        check_item warn "a post-upgrade hook failed"
    fi

    reboot_phase "release upgrade to $AU_RELEASE_TARGET" "release upgrade to $AU_RELEASE_TARGET"
}

run_main() {
    # What the backend reads before anything is changed
    if be_has run_begin; then
        be run_begin
    fi

    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    AU_RUN_NOTES=""
    AU_RUN_INFO=""
    AU_DISKLESS_NEW_KVER=""
    AU_DOCKER_UPDATED=0
    AU_DOCKER_FAILED=0
    AU_REPORT="$AU_TMP/report"
    : >"$AU_REPORT"
    : >"$AU_TMP/start"

    if [ -n "${AU_RELEASE_TARGET:-}" ]; then
        report_line "autoupgrade $AU_VERSION RELEASE UPGRADE to $AU_RELEASE_TARGET on $(host_ident), $(date '+%Y-%m-%d %H:%M')"
    elif [ "$AU_DRY_RUN" = 1 ]; then
        report_line "autoupgrade $AU_VERSION DRY RUN on $(host_ident), $(date '+%Y-%m-%d %H:%M')"
    else
        report_line "autoupgrade $AU_VERSION run on $(host_ident), $(date '+%Y-%m-%d %H:%M')"
        notify_flush_spool
    fi

    report_line "Platform: $AU_BACKEND - $(be release)"
    report_line "Kernel:   $(kernel_running) (running)"

    # A release upgrade that did the upgrades within the release first
    if [ -n "${AU_RELEASE_TARGET:-}" ] && [ -n "${AU_RELEASE_PRE:-}" ]; then
        report_line "First:    within the current release: $AU_RELEASE_PRE"
    fi
    _rm_pending=""

    AU_EXTERNAL_KERNEL=0

    if _rm_pending=$(run_pending_reboot); then
        report_line "Reboot:   pending since an earlier run ($_rm_pending)"
    elif _rm_pending=$(kernel_external_change); then
        AU_EXTERNAL_KERNEL=1
        report_line "Reboot:   pending, $_rm_pending"
    else
        _rm_pending=""
    fi

    report_line ""
    report_line "Pre-flight"

    # A --release-upgrade that ended before its upgrade and could not put
    # the old package sources back: a normal run must not finish it
    if [ -z "${AU_RELEASE_TARGET:-}" ] && _rm_switched=$(state_get release_switched 2>/dev/null); then
        check_item fail "an interrupted release upgrade left the package sources switched; restore them from $_rm_switched (tar -xzf it -C /) or finish with autoupgrade --release-upgrade"
    fi

    check_boot_mounts
    check_pm_health
    check_xen

    if be_has check_extra; then
        be check_extra
    fi

    check_space
    check_disks

    # What the next release asks for before its packages come
    if [ -n "${AU_RELEASE_TARGET:-}" ] && be_has release_preflight; then
        be release_preflight "$AU_RELEASE_TARGET"
    fi

    if [ "$AU_CHECK_FAILS" -gt 0 ]; then
        run_finish "ACTION NEEDED" "pre-flight checks failed" "$AU_EXIT_ACTION"
        return
    fi

    # A fallback saved earlier gets its entry in a hand written grub.cfg,
    # also in a run with nothing to upgrade
    if [ "$AU_DRY_RUN" != 1 ] && lkg_grub_entry_missing; then
        lkg_grub_entry "$(lkg_release)"
    fi

    # And ZFSBootMenu is told to boot the regular kernel, not the saved one
    if [ "$AU_DRY_RUN" != 1 ]; then
        zbm_pin
    fi

    report_line ""
    report_line "Packages"

    # A release the system's own tool upgrades (Ubuntu: do-release-upgrade)
    if [ -n "${AU_RELEASE_TARGET:-}" ] && be_has release_run; then
        run_release_tool
        return
    fi

    if ! packages_refresh; then
        check_item fail "the package sources could not be asked (package metadata refresh failed $AU_REFRESH_WHY), see $AU_LOG_FILE"
        run_finish "ACTION NEEDED" "package metadata refresh failed" "$AU_EXIT_ACTION"
        return
    fi

    if ! be plan >"$AU_TMP/plan"; then
        check_item fail "upgrade simulation failed, see $AU_LOG_FILE"

        if be_has plan_hint; then
            be plan_hint
        fi

        run_finish "ACTION NEEDED" "upgrade simulation failed" "$AU_EXIT_ACTION"
        return
    fi

    plan_classify "$AU_TMP/plan"

    if [ "$AU_PLAN_COUNT" = 0 ]; then
        check_item ok "nothing to upgrade"
        autoremove_phase
        docker_phase

        if [ -n "$_rm_pending" ]; then
            reboot_phase "$_rm_pending" "nothing new, reboot pending"
            return
        fi

        if [ "$AU_DOCKER_FAILED" = 1 ]; then
            run_finish "ACTION NEEDED" "$AU_DOCKER_UPDATED containers updated, a container update was rolled back" "$AU_EXIT_ACTION"
        elif [ "$AU_DOCKER_UPDATED" -gt 0 ]; then
            run_finish OK "$AU_DOCKER_UPDATED containers updated" "$AU_EXIT_UPGRADED"
        else
            run_finish OK "nothing to upgrade" "$AU_EXIT_OK"
        fi

        return
    fi

    check_item info "$AU_PLAN_COUNT package change(s) pending"
    plan_print "$AU_TMP/plan"
    plan_report

    # Disruptive packages wait for the reboot window
    _rm_held=""

    if [ -n "$AU_PLAN_DISRUPTIVE_PKGS" ] && [ "$AU_REBOOT_OVERRIDE" != force ] &&
        ! time_in_window "$REBOOT_WINDOW"; then
        _rm_held=${AU_PLAN_DISRUPTIVE_PKGS# }
    fi

    # An updater that upgrades everything or nothing holds no package
    if [ -n "$_rm_held" ] && be_has upgrade_whole && be upgrade_whole; then
        _rm_win="the $REBOOT_WINDOW window"

        if window_closed; then
            _rm_win="REBOOT_WINDOW"
        fi

        check_item info "not held, though $_rm_win is closed: this system's updater upgrades everything or nothing: $_rm_held"
        _rm_held=""
    fi

    run_guards
    report_line ""
    report_line "Disk space for this upgrade"
    space_need_reset
    space_plan "$AU_TMP/plan" "$AU_PLAN_KERNEL"
    space_evaluate

    if [ "$AU_CHECK_FAILS" -gt 0 ]; then
        run_finish "ACTION NEEDED" "upgrade blocked by checks" "$AU_EXIT_ACTION"
        return
    fi

    report_line ""
    report_line "Upgrade"

    if [ "$AU_DRY_RUN" = 1 ]; then
        check_item info "dry run: would upgrade now${_rm_held:+, holding $_rm_held}"
        run_finish OK "dry run, $(run_summary "$AU_PLAN_COUNT" "$_rm_held")" "$AU_EXIT_OK"
        return
    fi

    # Room the space check counted on is made now, before the downloads
    if [ -s "$AU_TMP/space-reclaim" ] && be_has make_room; then
        IFS="$AU_TAB" read -r _rm_mount _rm_kb <"$AU_TMP/space-reclaim"

        if ! be make_room "$_rm_kb"; then
            check_item fail "$_rm_mount: could not make the room this upgrade needs ($((_rm_kb / 1024)) MB), see $AU_LOG_FILE"
            cleanup_run
            run_finish "ACTION NEEDED" "no room on $_rm_mount" "$AU_EXIT_ACTION"
            return
        fi
    fi

    if ! hooks_run pre-upgrade; then
        run_finish "ACTION NEEDED" "a pre-upgrade hook stopped the upgrade" "$AU_EXIT_ACTION"
        return
    fi

    if [ "$AU_PLAN_KERNEL" = 1 ] && ! lkg_snapshot; then
        run_finish "ACTION NEEDED" "the fallback kernel could not be saved" "$AU_EXIT_ACTION"
        return
    fi

    # A rebuilt initramfs (kernel, mkinitfs, update-kernel on diskless)
    # keeps the features the current one has
    if be_has initramfs_features_check; then
        be initramfs_features_check 1
    fi

    log INFO "upgrading $AU_PLAN_COUNT package(s)${_rm_held:+, holding $_rm_held}"
    AU_UPGRADE_STARTED=1
    state_clear release_switched
    _rm_since=$(cut -d ' ' -f 1 "$AU_ROOT/proc/uptime" 2>/dev/null)

    # The packet filter: what is loaded now, to see after the upgrade
    # that the next boot loads it too
    firewall_before

    # The containers that run now: an upgrade of Docker stops them all
    docker_before

    # How far it is, now and then, while it runs
    upgrade_progress_start "$AU_PLAN_COUNT"
    be upgrade "$_rm_held" "$AU_TMP/plan" && _rm_up=0 || _rm_up=1
    upgrade_progress_stop

    if [ "$_rm_up" != 0 ]; then
        cleanup_run
        check_item fail "the upgrade command failed, see $AU_LOG_FILE"

        # What the backend found out about the failure
        if [ -s "$AU_TMP/upgrade-why" ]; then
            while IFS= read -r _rm_why; do
                report_line "         $_rm_why"
            done <"$AU_TMP/upgrade-why"
        fi

        run_oom_note "${_rm_since:-0}"

        # The running kernel keeps its modules, also when the upgrade
        # stopped after removing them
        if [ "$AU_PLAN_KERNEL" = 1 ] && [ "$FALLBACK" = yes ]; then
            lkg_restore_modules
        fi

        # A release upgrade that is in except for packages that could not
        # be configured: what the new release needs before the system
        # boots again is done all the same. No reboot by itself
        if [ -n "${AU_RELEASE_TARGET:-}" ] && [ -s "$AU_TMP/upgrade-partial" ]; then
            _rm_broken=$(words_line <"$AU_TMP/upgrade-partial")

            if be_has release_after; then
                be release_after "$AU_RELEASE_TARGET"
            fi

            run_finish FAILED "the release upgrade to $AU_RELEASE_TARGET is in, but could not configure: $_rm_broken" "$AU_EXIT_FAIL"
            return
        fi

        run_finish FAILED "upgrade failed" "$AU_EXIT_FAIL"
        return
    fi

    cleanup_run
    state_set last_upgrade "$(date +%s) $AU_PLAN_COUNT" 2>/dev/null || true
    check_item ok "upgraded${_rm_held:+, held until $(window_until): $_rm_held}"
    autoremove_phase

    # What the new release asks to be done before the system boots again
    if [ -n "${AU_RELEASE_TARGET:-}" ] && be_has release_after; then
        be release_after "$AU_RELEASE_TARGET"
    fi

    if [ "$AU_PLAN_KERNEL" = 1 ] && [ "$FALLBACK" = yes ]; then
        lkg_restore_modules
    fi

    # The commands of the packet filter are still there and take the
    # rules that are loaded
    firewall_after

    if [ -n "$AU_RUN_NOTES" ]; then
        printf '%s' "$AU_RUN_NOTES" | while IFS= read -r _rm_note; do
            check_item warn "$_rm_note"
        done
    fi

    # What the backend did besides, said without a warning
    if [ -n "${AU_RUN_INFO:-}" ]; then
        printf '%s' "$AU_RUN_INFO" | while IFS= read -r _rm_note; do
            check_item info "$_rm_note"
        done
    fi

    _rm_conf=$(run_conffiles)

    if [ -n "$_rm_conf" ]; then
        check_item warn "new config files to merge:"

        printf '%s\n' "$_rm_conf" | while IFS= read -r _rm_file; do
            report_line "         $_rm_file"
        done
    fi

    # A reboot is needed for a new kernel set or when the system says so
    _rm_reboot=""

    if [ "$AU_PLAN_KERNEL" = 1 ] && [ "$AU_BACKEND" != alpine-diskless ]; then
        _rm_reboot="kernel set changed:$AU_PLAN_KERNEL_PKGS"
    elif be_has reboot_flagged && be reboot_flagged; then
        _rm_reboot="the system reports that a reboot is required"
    fi

    if [ "$AU_PLAN_KERNEL" = 1 ] && [ "$AU_BACKEND" = alpine-diskless ]; then
        report_line ""
        report_line "Kernel set on the boot media"

        if ! alpine_diskless_kernel_update 9>&-; then
            cleanup_run
            run_finish "ACTION NEEDED" "$(run_summary "$AU_PLAN_COUNT" "$_rm_held"), new kernel set not installed" "$AU_EXIT_ACTION"
            return
        fi

        cleanup_run

        if [ -n "$AU_DISKLESS_NEW_KVER" ] && [ "$AU_DISKLESS_NEW_KVER" != "$(kernel_running)" ]; then
            _rm_reboot="new kernel set $AU_DISKLESS_NEW_KVER on the boot media"
        elif [ -s "$AU_TMP/kernel-modules-missing" ]; then
            _rm_reboot="kernel set built again with $(words_line <"$AU_TMP/kernel-modules-missing"): its modules come with the next boot"
        fi
    fi

    _rm_summary=$(run_summary "$AU_PLAN_COUNT" "$_rm_held")

    _rm_rb_pkgs=$(restart_reboot_pkgs "$AU_TMP/plan")

    if [ -z "$_rm_reboot" ] && [ -n "$_rm_rb_pkgs" ]; then
        _rm_reboot="upgraded packages that need a reboot: $_rm_rb_pkgs"
    fi

    # Restarts are skipped when the reboot follows right away
    if [ -n "$_rm_reboot" ] && [ "$AU_REBOOT_OVERRIDE" != no ] &&
        { [ "$AU_REBOOT_OVERRIDE" = force ] || { [ "$REBOOT" = auto ] && time_in_window "$REBOOT_WINDOW"; }; }; then
        log INFO "service restarts skipped, a reboot follows"
    else
        report_line ""
        report_line "Services"
        restart_phase

        if [ -z "$_rm_reboot" ] && [ -n "$AU_RESTART_REBOOT" ]; then
            _rm_reboot=$AU_RESTART_REBOOT
        fi

        # Docker restarted by the upgrade: what ran before runs again
        docker_restore
    fi

    docker_phase
    _rm_summary=$(run_summary "$AU_PLAN_COUNT" "$_rm_held")

    if ! hooks_run post-upgrade; then
        check_item warn "a post-upgrade hook failed"
    fi

    if [ -n "$_rm_reboot" ] || [ -n "$_rm_pending" ]; then
        reboot_phase "${_rm_reboot:-$_rm_pending}" "$_rm_summary"
        return
    fi

    if [ "$AU_DOCKER_FAILED" = 1 ] || [ -n "${AU_FIREWALL_VETO:-}" ]; then
        run_finish "ACTION NEEDED" "$_rm_summary${AU_FIREWALL_VETO:+, $AU_FIREWALL_VETO}" "$AU_EXIT_ACTION"
        return
    fi

    run_finish OK "$_rm_summary" "$AU_EXIT_UPGRADED"
}
