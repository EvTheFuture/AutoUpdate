#!/bin/sh
# check.sh - the --check and --status reports

# Print a report line and copy it to the run log
report_line() {
    printf '%s\n' "$*"

    if [ -n "$AU_LOG_FILE" ]; then
        printf '%s\n' "$*" >>"$AU_LOG_FILE"
    fi
}

# check_item ok|info|warn|fail TEXT - one result line, counted for the summary
check_item() {
    case "$1" in
    ok) _ci_tag="[ok]  " ;;
    info) _ci_tag="[info]" ;;
    warn)
        _ci_tag="[warn]"
        AU_CHECK_WARNS=$((AU_CHECK_WARNS + 1))
        ;;
    *)
        _ci_tag="[FAIL]"
        AU_CHECK_FAILS=$((AU_CHECK_FAILS + 1))
        ;;
    esac

    report_line "  $_ci_tag $2"
}

# Boot filesystems listed in fstab must be mounted, otherwise a new kernel
# would be written into the empty mount point on the root filesystem
check_boot_mounts() {
    if [ "$AU_BACKEND" = alpine-diskless ]; then

        if [ -z "$AU_ALPINE_MEDIA" ]; then
            check_item fail "LBU_MEDIA is not set in /etc/lbu/lbu.conf, boot media unknown"
        elif mount_is_mounted "/media/$AU_ALPINE_MEDIA"; then
            check_item ok "boot media /media/$AU_ALPINE_MEDIA mounted ($(mount_fstype "/media/$AU_ALPINE_MEDIA"))"
        else
            check_item fail "boot media /media/$AU_ALPINE_MEDIA is not mounted"
        fi

        if mount_is_mounted /.modloop; then
            check_item ok "modloop mounted"
        else
            check_item warn "/.modloop is not mounted"
        fi

        return 0
    fi

    if [ ! -r "$AU_ROOT/etc/fstab" ]; then
        check_item warn "cannot read /etc/fstab"
        return 0
    fi

    _cb_found=0
    awk '$1 !~ /^#/ && ($2 == "/boot" || $2 == "/boot/efi" || $2 == "/boot/firmware" || $2 == "/efi") { print $2 }' \
        "$AU_ROOT/etc/fstab" >"$AU_TMP/bootmounts"

    while IFS= read -r _cb_mp; do
        _cb_found=1

        if mount_is_mounted "$_cb_mp"; then
            check_item ok "$_cb_mp mounted ($(mount_fstype "$_cb_mp"))"
        else
            check_item fail "$_cb_mp is in fstab but not mounted"
        fi
    done <"$AU_TMP/bootmounts"

    if [ "$_cb_found" = 0 ]; then
        check_item info "no separate boot filesystem in fstab"
    fi
}

# Package manager health as reported by the backend
check_pm_health() {
    if ! be_has health; then
        return 0
    fi

    if _cp_out=$(be health 2>&1); then
        check_item ok "package manager healthy"
        return 0
    fi

    check_item fail "package manager problems:"
    printf '%s\n' "$_cp_out" >"$AU_TMP/health"

    while IFS= read -r _cp_line; do
        report_line "         $_cp_line"
    done <"$AU_TMP/health"
}

# check_space_row PATH MIN_MB - compare free space with a floor.
# MIN_MB "-" only reports the value.
check_space_row() {
    _cs_free=$(space_free_mb "$1")

    if [ -z "$_cs_free" ]; then
        check_item warn "$1: cannot determine free space"
    elif [ "$2" = "-" ]; then
        check_item info "$1: $_cs_free MB free"
    elif [ "$_cs_free" -ge "$2" ]; then
        check_item ok "$1: $_cs_free MB free (minimum $2)"
    else
        check_item fail "$1: $_cs_free MB free, below the minimum of $2"
    fi
}

# Baseline free space floors
check_space() {
    if [ "$AU_BACKEND" = alpine-diskless ]; then
        # Root is RAM here, the plan based check will cover it
        check_space_row / -

        if [ -n "$AU_ALPINE_MEDIA" ]; then
            check_space_row "/media/$AU_ALPINE_MEDIA" "$BOOT_MIN_MB"
        fi
    else
        check_space_row / "$ROOT_MIN_MB"

        for _cs_mp in /boot /boot/efi /boot/firmware; do

            if mount_is_mounted "$_cs_mp"; then
                check_space_row "$_cs_mp" "$BOOT_MIN_MB"
            fi
        done
    fi

    if [ -z "$AU_ROOT" ]; then
        check_space_row "$AU_LOG_DIR" "$LOG_MIN_MB"
    fi
}

# Refresh package metadata and list what an upgrade would change
check_pending() {
    if ! be refresh; then
        check_item fail "package metadata refresh failed, see $AU_LOG_FILE"
        return 0
    fi

    if ! be plan >"$AU_TMP/plan"; then
        check_item fail "upgrade simulation failed, see $AU_LOG_FILE"
        return 0
    fi

    _ck_count=$(wc -l <"$AU_TMP/plan" | tr -d ' ')

    if [ "$_ck_count" = 0 ]; then
        check_item ok "nothing to upgrade"
        return 0
    fi

    AU_PLAN_COUNT=$_ck_count
    check_item info "$_ck_count package change(s) pending"
    _ck_kernel=""
    _ck_boot=""
    _ck_disruptive=""
    _ck_disruptive_list=$(disruptive_list)
    _ck_removes=0

    while IFS="$AU_TAB" read -r _ck_action _ck_name _ck_old _ck_new; do
        report_line "$(printf '         %-9s %-30s %s -> %s' "$_ck_action" "$_ck_name" "$_ck_old" "$_ck_new")"

        if [ "$_ck_action" = remove ]; then
            _ck_removes=$((_ck_removes + 1))
        fi

        if be is_kernel_pkg "$_ck_name"; then
            _ck_kernel="$_ck_kernel $_ck_name"
        fi

        if be_has is_bootloader_pkg && be is_bootloader_pkg "$_ck_name"; then
            _ck_boot="$_ck_boot $_ck_name"
        fi

        if pkg_in_list "$_ck_name" "$_ck_disruptive_list"; then
            _ck_disruptive="$_ck_disruptive $_ck_name"
        fi
    done <"$AU_TMP/plan"

    if [ "$_ck_removes" -gt 0 ]; then
        check_item warn "the upgrade would remove $_ck_removes package(s)"
    fi

    if [ -n "$_ck_kernel" ]; then
        check_item info "kernel set would change (reboot needed):$_ck_kernel"
        AU_PLAN_KERNEL=1
    else
        check_item info "kernel set unchanged"
        AU_PLAN_KERNEL=0
    fi

    if [ -n "$_ck_boot" ]; then
        check_item info "boot loader would change:$_ck_boot"
    fi

    if [ -z "$_ck_disruptive" ]; then
        return 0
    fi

    if time_in_window "$REBOOT_WINDOW"; then
        check_item info "disruptive (restart services), upgraded now as the window is open:$_ck_disruptive"
    else
        check_item info "disruptive (restart services), held until the $REBOOT_WINDOW window:$_ck_disruptive"
    fi
}

# Notification settings, without sending anything
check_notify() {
    if [ -z "$MAIL_TO" ]; then
        check_item info "email: disabled (MAIL_TO is empty)"
    else
        _cn_transport=$(mail_transport)
        check_item info "email: to $MAIL_TO from $(mail_from_addr), level >= $MAIL_LEVEL, transport $_cn_transport"

        if [ "$_cn_transport" != sendmail ] && ! have curl; then
            check_item fail "email needs curl, which is not installed"
        fi

        if [ "$_cn_transport" = mx ] && ! dns_tool >/dev/null; then
            check_item fail "email via mx needs dig, drill, host or nslookup, or DOH_URL"
        fi

        if [ "$_cn_transport" = sendmail ] && ! have sendmail; then
            check_item fail "MAIL_TRANSPORT=sendmail but there is no sendmail command"
        fi
    fi

    if [ -z "$WEBHOOK_URL" ]; then
        check_item info "webhook: disabled (WEBHOOK_URL is empty)"
    else
        check_item info "webhook: $(url_redact "$WEBHOOK_URL"), level >= $WEBHOOK_LEVEL"

        if ! have curl; then
            check_item fail "webhook needs curl, which is not installed"
        fi
    fi

    _cn_spooled=$(notify_spool_count)

    if [ "$_cn_spooled" -gt 0 ]; then
        check_item warn "$_cn_spooled undelivered notification(s) in $AU_STATE_DIR/spool"
    fi
}

# The --check report. Returns AU_EXIT_OK or AU_EXIT_ACTION.
check_run() {
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0

    report_line "autoupgrade $AU_VERSION check on $(uname -n), $(date '+%Y-%m-%d %H:%M')"
    report_line "Platform: $AU_BACKEND - $(be release)"
    report_line "Kernel:   $(uname -r) (running)"
    report_line ""
    report_line "Pre-flight"
    check_boot_mounts
    check_pm_health

    if be_has check_extra; then
        be check_extra
    fi
    report_line ""
    report_line "Disk space"
    check_space
    report_line ""
    report_line "Packages"
    AU_PLAN_COUNT=0
    check_pending
    report_line ""

    if [ "$AU_PLAN_COUNT" -gt 0 ]; then
        report_line "Disk space for this upgrade"
        space_need_reset
        space_plan "$AU_TMP/plan" "$AU_PLAN_KERNEL"
        space_evaluate
        report_line ""
    fi

    report_line "Notifications"
    check_notify
    report_line ""
    report_line "Not checked by this build yet: boot target kernel and"
    report_line "initramfs/modloop verification, fallback kernel, stale services,"
    report_line "newer release."
    report_line ""
    report_line "Result: $AU_CHECK_FAILS failure(s), $AU_CHECK_WARNS warning(s). Log: $AU_LOG_FILE"

    if [ "$AU_CHECK_FAILS" -gt 0 ]; then
        return "$AU_EXIT_ACTION"
    fi

    return "$AU_EXIT_OK"
}

# The --status report: read-only, takes no lock and writes nothing
status_report() {
    printf 'autoupgrade %s (%s)\n' "$AU_VERSION" "$AU_GITREV"
    printf 'Host:          %s\n' "$(uname -n)"
    printf 'Platform:      %s - %s\n' "$AU_BACKEND" "$(be release)"
    printf 'Kernel:        %s (running)\n' "$(uname -r)"

    if [ -f "$AU_CONFIG" ]; then
        printf 'Config:        %s\n' "$AU_CONFIG"
    else
        printf 'Config:        %s (missing, using defaults)\n' "$AU_CONFIG"
    fi

    if lock_is_held; then
        printf 'Run lock:      held, a run is in progress\n'
    else
        printf 'Run lock:      free\n'
    fi

    if _sr_pending=$(state_get pending_reboot 2>/dev/null); then
        printf 'Reboot:        pending (%s)\n' "$_sr_pending"
    else
        printf 'Reboot:        none pending\n'
    fi

    if [ -z "$REBOOT_WINDOW" ]; then
        printf 'Reboot window: any time\n'
    elif time_in_window "$REBOOT_WINDOW"; then
        printf 'Reboot window: %s (open now)\n' "$REBOOT_WINDOW"
    else
        printf 'Reboot window: %s (closed now)\n' "$REBOOT_WINDOW"
    fi

    set -- "$AU_LOG_DIR"/*.log

    while [ $# -gt 1 ]; do
        shift
    done

    if [ -f "$1" ] && [ "$AU_DIRS_FALLBACK" = 1 ]; then
        printf 'Last run log:  %s (in /run, lost at reboot)\n' "$1"
    elif [ -f "$1" ]; then
        printf 'Last run log:  %s\n' "$1"
    else
        printf 'Last run log:  none\n'
    fi
}
