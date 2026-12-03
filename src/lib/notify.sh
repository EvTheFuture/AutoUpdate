#!/bin/sh
# notify.sh - levels, report dispatch to email and webhook, spool
#
# notify STATUS SUMMARY BODYFILE sends one report through every channel
# whose minimum level it reaches. A failed delivery is spooled and resent
# by the next run (notify_flush_spool).

# notify_needs - the tools the configured notifications need and the host
# lacks: "curl" (email other than sendmail, webhook), "dns" (email straight
# to the MX servers without DOH_URL)
notify_needs() {
    _nn_curl=0

    if [ -n "$MAIL_TO" ] && [ "$(mail_transport)" != sendmail ]; then
        _nn_curl=1
    fi

    if [ -n "$WEBHOOK_URL" ]; then
        _nn_curl=1
    fi

    if [ "$_nn_curl" = 1 ] && ! have curl; then
        echo curl
    fi

    if [ -n "$MAIL_TO" ] && [ "$(mail_transport)" = mx ] && [ -z "${DOH_URL:-}" ] && ! dns_tool >/dev/null; then
        echo dns
    fi
}

# install_deps_main - --install-deps: install what notify_needs names with
# the platform's package manager
install_deps_main() {
    _id_needs=$(notify_needs)

    if [ -z "$_id_needs" ]; then
        echo "install-deps: nothing needed"
        return 0
    fi

    if ! be_has install_pkgs; then
        echo "install-deps: cannot install on $AU_BACKEND, install by hand: $(printf '%s\n' "$_id_needs" | words_line)" >&2
        return 1
    fi

    _id_pkgs=""

    for _id_need in $_id_needs; do
        _id_pkgs="$_id_pkgs $(be dep_pkg "$_id_need")"
    done

    log INFO "installing$_id_pkgs (needed by the notifications)"

    # shellcheck disable=SC2086
    if be install_pkgs $_id_pkgs; then
        echo "install-deps: installed$_id_pkgs (needed by the notifications)"
        return 0
    fi

    echo "install-deps: installing$_id_pkgs failed, see $AU_LOG_FILE" >&2
    return 1
}

# Level of a status: info, notice, warning or critical
notify_status_level() {
    case "$1" in
    OK | "BOOT OK") echo info ;;
    REBOOTING | "REBOOT PENDING") echo notice ;;
    "ACTION NEEDED" | "BOOT FELL BACK" | EVENT) echo warning ;;
    *) echo critical ;;
    esac
}

# Level name to a number for comparisons
notify_level_num() {
    case "$1" in
    info) echo 1 ;;
    notice) echo 2 ;;
    warning) echo 3 ;;
    critical) echo 4 ;;
    *) echo 0 ;;
    esac
}

# notify_level_reaches LEVEL MINIMUM
notify_level_reaches() {
    [ "$(notify_level_num "$1")" -ge "$(notify_level_num "$2")" ]
}

# Fully qualified host name, short name as fallback
host_fqdn() {
    _hf_name=$(hostname -f 2>/dev/null)

    case "$_hf_name" in
    '' | localhost | localhost.*) _hf_name=$(uname -n) ;;
    esac

    printf '%s\n' "$_hf_name"
}

# Turn stdin into one JSON string literal (quotes included)
json_string() {
    tr -d '\000-\010\013-\037' |
        sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e "s/$AU_TAB/\\\\t/g" |
        awk '
            BEGIN { printf "\"" }
            NR > 1 { printf "%cn", 92 }
            { printf "%s", $0 }
            END { printf "\"" }
        '
}

# notify_spool_add CHANNEL FILE [RECIPIENTS] - keep a failed delivery
notify_spool_add() {
    _sa_dir="$AU_STATE_DIR/spool"
    _sa_n=1

    # Unique also for several notifications within one second
    while [ -e "$_sa_dir/$1-$AU_RUN_ID-$(date +%s)-$_sa_n.msg" ]; do
        _sa_n=$((_sa_n + 1))
    done

    _sa_id="$1-$AU_RUN_ID-$(date +%s)-$_sa_n"
    cp -- "$2" "$_sa_dir/$_sa_id.tmp" || return 1

    if [ -n "${3:-}" ]; then
        printf '%s\n' "$3" >"$_sa_dir/$_sa_id.rcpt"
    fi

    mv -f -- "$_sa_dir/$_sa_id.tmp" "$_sa_dir/$_sa_id.msg"
    log WARN "$1 delivery failed, spooled as $_sa_id"
}

# Number of spooled deliveries
notify_spool_count() {
    set -- "$AU_STATE_DIR"/spool/*.msg

    if [ -f "$1" ]; then
        echo $#
    else
        echo 0
    fi
}

# Resend spooled deliveries, drop those older than SPOOL_MAX_DAYS
notify_flush_spool() {
    _fs_dir="$AU_STATE_DIR/spool"

    if [ ! -d "$_fs_dir" ]; then
        return 0
    fi

    find "$_fs_dir" -name '*.msg' -mtime +"$SPOOL_MAX_DAYS" 2>/dev/null >"$AU_TMP/spool-old"

    while IFS= read -r _fs_old; do
        log WARN "dropping spooled delivery older than $SPOOL_MAX_DAYS days: ${_fs_old##*/}"
        rm -f -- "$_fs_old" "${_fs_old%.msg}.rcpt"
    done <"$AU_TMP/spool-old"

    _fs_mail_down=0
    _fs_hook_down=0

    for _fs_msg in "$_fs_dir"/*.msg; do

        if [ ! -f "$_fs_msg" ]; then
            continue
        fi

        _fs_base=${_fs_msg%.msg}

        case "${_fs_msg##*/}" in
        mail-*)

            # After a temporary failure the server is not tried again for
            # the other spooled mails of this run
            if [ "$_fs_mail_down" = 1 ]; then
                continue
            fi

            _fs_rcpt=$(cat -- "$_fs_base.rcpt" 2>/dev/null)

            if [ -z "$_fs_rcpt" ]; then
                _fs_rcpt=$MAIL_TO
            fi

            if mail_deliver "$_fs_msg" "$_fs_rcpt"; then
                rm -f -- "$_fs_msg" "$_fs_base.rcpt"
                log INFO "spooled mail delivered: ${_fs_msg##*/}"
            elif [ -n "$MAIL_FAILED" ]; then
                _fs_mail_down=1

                if [ "$MAIL_FAILED" != "$_fs_rcpt" ]; then
                    printf '%s\n' "$MAIL_FAILED" >"$_fs_base.rcpt"
                fi
            elif [ -z "$MAIL_FAILED" ]; then
                rm -f -- "$_fs_msg" "$_fs_base.rcpt"
            fi
            ;;
        webhook-*)

            if [ -z "$WEBHOOK_URL" ] || [ "$_fs_hook_down" = 1 ]; then
                continue
            fi

            if webhook_send "$_fs_msg"; then
                rm -f -- "$_fs_msg"
                log INFO "spooled webhook delivered: ${_fs_msg##*/}"
            else
                _fs_hook_down=1
            fi
            ;;
        esac
    done
}

# notify STATUS SUMMARY BODYFILE
# Returns 0 when every enabled channel delivered or spooled the report.
notify() {
    _nt_status=$1
    _nt_summary=$2
    _nt_body=$3
    _nt_level=$(notify_status_level "$_nt_status")
    _nt_rc=0

    if [ "${AU_NO_NOTIFY:-0}" = 1 ]; then
        log INFO "notifications disabled for this run (--no-notify)"
        return 0
    fi

    if [ -n "$MAIL_TO" ] && notify_level_reaches "$_nt_level" "$MAIL_LEVEL"; then
        mail_build "$_nt_status" "$_nt_summary" "$_nt_body" >"$AU_TMP/mail.msg"

        if ! mail_deliver "$AU_TMP/mail.msg" "$MAIL_TO"; then

            if [ -n "$MAIL_FAILED" ]; then
                notify_spool_add mail "$AU_TMP/mail.msg" "$MAIL_FAILED" || _nt_rc=1
            fi
        fi
    fi

    if [ -n "$WEBHOOK_URL" ] && notify_level_reaches "$_nt_level" "$WEBHOOK_LEVEL"; then
        webhook_build "$_nt_status" "$_nt_level" "$_nt_summary" "$_nt_body" >"$AU_TMP/webhook.json"

        if ! webhook_send "$AU_TMP/webhook.json"; then
            notify_spool_add webhook "$AU_TMP/webhook.json" || _nt_rc=1
        fi
    fi

    return "$_nt_rc"
}

# --test-notify: send a test report through every configured channel
# directly, show each step, spool nothing. Exit 0 when all succeeded.
notify_test() {
    _tn_rc=0
    AU_NOTIFY_VERBOSE=1
    printf 'This is a test message from autoupgrade %s on %s.\n\nPlatform: %s - %s\nKernel:   %s\n' \
        "$AU_VERSION" "$(host_fqdn)" "$AU_BACKEND" "$(be release)" "$(kernel_running)" >"$AU_TMP/test-body"

    if [ -z "$MAIL_TO" ] && [ -z "$WEBHOOK_URL" ]; then
        report_line "No channel configured: set MAIL_TO and/or WEBHOOK_URL."
        return "$AU_EXIT_ACTION"
    fi

    if [ -n "$MAIL_TO" ]; then
        report_line "Email to $MAIL_TO, transport $(mail_transport)$([ "$IP_VERSION" = auto ] || printf ', IPv%s only' "$IP_VERSION")"
        mail_build TEST "test message" "$AU_TMP/test-body" >"$AU_TMP/test.msg"

        if mail_deliver "$AU_TMP/test.msg" "$MAIL_TO"; then
            report_line "  result: delivered"
        else
            report_line "  result: FAILED for:${MAIL_FAILED:+ $MAIL_FAILED}${MAIL_REJECTED:+ (rejected: $MAIL_REJECTED)}"
            _tn_rc=1
        fi
    else
        report_line "Email: disabled (MAIL_TO is empty)"
    fi

    if [ -n "$WEBHOOK_URL" ]; then
        report_line "Webhook to $(url_redact "$WEBHOOK_URL")"
        webhook_build TEST critical "test message" "$AU_TMP/test-body" >"$AU_TMP/test.json"

        if webhook_send "$AU_TMP/test.json"; then
            report_line "  result: delivered"
        else
            report_line "  result: FAILED, see $AU_LOG_FILE"
            _tn_rc=1
        fi
    else
        report_line "Webhook: disabled (WEBHOOK_URL is empty)"
    fi

    return "$_tn_rc"
}

# Print a URL without its query string and user info, for reports
url_redact() {
    printf '%s\n' "$1" | sed -e 's|[?].*|?...|' -e 's|//[^/@]*@|//...@|'
}

# A progress line for --test-notify, a debug log line otherwise. It goes
# to stderr, as some steps run inside a command substitution whose stdout
# is the result (the discovered submission URL).
notify_step() {
    if [ "${AU_NOTIFY_VERBOSE:-0}" = 1 ]; then
        report_line "  $*" >&2
    else
        log DEBUG "$*"
    fi
}
