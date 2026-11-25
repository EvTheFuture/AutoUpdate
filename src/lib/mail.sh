#!/bin/sh
# mail.sh - build and deliver report emails with curl
#
# Transports (MAIL_TRANSPORT):
#   mx          deliver straight to the recipient domains' mail servers
#   submission  authenticated submission at the sender domain's provider,
#               server from SMTP_URL, DNS SRV (RFC 6186) or autoconfig
#   sendmail    hand over to a local MTA
#   auto        submission when SMTP_PASSWORD is set, else mx

# Address part of MAIL_FROM ("Name <a@b>" or "a@b"), with a default
mail_from_addr() {
    if [ -z "$MAIL_FROM" ]; then
        printf 'autoupgrade@%s\n' "$(host_fqdn)"
        return 0
    fi

    case "$MAIL_FROM" in
    *'<'*'>'*) printf '%s\n' "$MAIL_FROM" | sed 's/.*<\([^>]*\)>.*/\1/' ;;
    *) printf '%s\n' "$MAIL_FROM" ;;
    esac
}

# Transport actually used
mail_transport() {
    if [ "$MAIL_TRANSPORT" != auto ]; then
        printf '%s\n' "$MAIL_TRANSPORT"
    elif [ -n "$SMTP_PASSWORD" ]; then
        echo submission
    else
        echo mx
    fi
}

# Name used in EHLO
mail_helo() {
    if [ -n "$MAIL_HELO" ]; then
        printf '%s\n' "$MAIL_HELO"
    else
        host_fqdn
    fi
}

# mail_build STATUS SUMMARY BODYFILE - RFC 5322 message on stdout
mail_build() {
    _mb_host=$(uname -n)
    _mb_from=${MAIL_FROM:-$(mail_from_addr)}
    _mb_to=$(printf '%s\n' "$MAIL_TO" | awk '{ $1 = $1; gsub(/ /, ", "); print }')
    _mb_subject="[autoupgrade] $_mb_host $1: $2"

    printf 'Date: %s\n' "$(LC_ALL=C date '+%a, %d %b %Y %H:%M:%S %z')"
    printf 'From: %s\n' "$_mb_from"
    printf 'To: %s\n' "$_mb_to"
    printf 'Subject: %s\n' "$_mb_subject"
    printf 'Message-ID: <%s.%s@%s>\n' "$AU_RUN_ID" "$(date +%s)" "$(mail_from_addr | sed 's/.*@//')"
    printf 'MIME-Version: 1.0\n'
    printf 'Content-Type: text/plain; charset=UTF-8\n'
    printf 'Content-Transfer-Encoding: 8bit\n'
    printf 'Auto-Submitted: auto-generated\n'
    printf 'X-Autoupgrade-Status: %s\n' "$1"
    printf '\n'
    cat -- "$3"
}

# mail_curl URL TLS NETRC MSGFILE RCPT... - one SMTP transaction.
# TLS: opportunistic, verify, implicit or none. Returns curl's exit code,
# curl's error text is left in $AU_TMP/curl.err.
mail_curl() {
    _mc_url=$1
    _mc_tls=$2
    _mc_netrc=$3
    _mc_msg=$4
    shift 4
    _mc_count=$#

    for _mc_rcpt in "$@"; do
        set -- "$@" --mail-rcpt "$_mc_rcpt"
    done

    shift "$_mc_count"
    set -- "$@" --url "$_mc_url" --mail-from "$(mail_from_addr)" \
        --upload-file "$_mc_msg" --crlf -sS --connect-timeout 20 --max-time 180

    case "$_mc_tls" in
    opportunistic) set -- "$@" --ssl --insecure ;;
    verify) set -- "$@" --ssl-reqd ;;
    esac

    # The SMTP conversation is traced into the log, but never for
    # submission, where it would contain the login
    if [ -n "$_mc_netrc" ]; then
        set -- "$@" --netrc-file "$_mc_netrc"
    else
        set -- "$@" -v
    fi

    au_curl "$@" >/dev/null 2>"$AU_TMP/curl.err"
    _mc_rc=$?

    if [ -z "$_mc_netrc" ] && [ -n "$AU_LOG_FILE" ]; then
        mail_trace | sed 's/^/    smtp: /' >>"$AU_LOG_FILE"
    fi

    return "$_mc_rc"
}

# The SMTP exchange and connection notes of the last curl call
mail_trace() {
    grep -E '^[<>*] ' "$AU_TMP/curl.err" 2>/dev/null |
        grep -v -e '^\* *[A-Za-z-]*: ' -e '^> *$' -e '^\* TLSv' -e '^\* (' |
        tr -d '\r'
}

# The server's last reply in the trace as "code text", multi-line replies
# joined; empty when there is no trace (submission) or no reply
mail_last_reply() {
    awk '
        /^< [0-9][0-9][0-9][ -]/ {
            if (done) {
                text = ""
                done = 0
            }
            code = substr($0, 3, 3)
            line = substr($0, 7)
            sub(/\r$/, "", line)
            text = (text == "" ? line : text " " line)
            if (substr($0, 6, 1) == " ") {
                done = 1
                last = code " " text
            }
        }
        END { if (last != "") print last }
    ' "$AU_TMP/curl.err" 2>/dev/null
}

# True if the last curl error is a permanent SMTP rejection (5xx), also
# after DATA, which curl only reports as "Weird server reply"
mail_curl_permanent() {
    case "$(mail_last_reply)" in
    5[0-9][0-9]" "*) return 0 ;;
    esac

    grep -Eq 'curl: \([0-9]+\).*failed: 5[0-9][0-9]' "$AU_TMP/curl.err" 2>/dev/null
}

# Last curl error as one line: the server's refusal when there is one
mail_curl_error() {
    case "$(mail_last_reply)" in
    [45][0-9][0-9]" "*)
        mail_last_reply
        return 0
        ;;
    esac

    _me_line=$(grep 'curl: (' "$AU_TMP/curl.err" 2>/dev/null | tail -n 1)

    if [ -n "$_me_line" ]; then
        printf '%s\n' "$_me_line"
    else
        grep -v -E '^[<>*{}] ' "$AU_TMP/curl.err" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//'
    fi
}

# --test-notify: show where the SMTP exchange stopped
mail_show_trace() {
    if [ "${AU_NOTIFY_VERBOSE:-0}" = 1 ]; then
        mail_trace | tail -n 8 | while IFS= read -r _ms_line; do
            report_line "      $_ms_line"
        done
    fi
}

# mail_deliver MSGFILE "RCPT..." - deliver with the configured transport.
# Sets MAIL_FAILED to the recipients worth retrying and MAIL_REJECTED to
# the permanently rejected ones. Returns 0 only if all were delivered.
mail_deliver() {
    MAIL_FAILED=""
    MAIL_REJECTED=""

    if ! have curl && [ "$(mail_transport)" != sendmail ]; then
        log ERROR "curl not found, cannot send mail"
        MAIL_FAILED=$2
        return 1
    fi

    case "$(mail_transport)" in
    mx) mail_deliver_mx "$1" "$2" ;;
    submission) mail_deliver_submission "$1" "$2" ;;
    sendmail) mail_deliver_sendmail "$1" "$2" ;;
    esac

    [ -z "$MAIL_FAILED" ] && [ -z "$MAIL_REJECTED" ]
}

# Unique recipient domains, in order of appearance
mail_domains() {
    for _md_rcpt in $1; do
        printf '%s\n' "${_md_rcpt##*@}" | tr '[:upper:]' '[:lower:]'
    done | awk '!seen[$0]++'
}

# mail_deliver_mx MSGFILE "RCPT..." - one delivery per recipient domain,
# trying its mail servers in preference order
mail_deliver_mx() {
    _mx_helo=$(mail_helo)

    for _mx_domain in $(mail_domains "$2"); do
        _mx_rcpts=""

        for _mx_rcpt in $2; do

            if [ "$(printf '%s' "${_mx_rcpt##*@}" | tr '[:upper:]' '[:lower:]')" = "$_mx_domain" ]; then
                _mx_rcpts="$_mx_rcpts $_mx_rcpt"
            fi
        done

        _mx_hosts=$(dns_mx "$_mx_domain")

        if [ $? = 2 ]; then
            log ERROR "no DNS lookup tool (dig, drill, host, nslookup) and DOH_URL unset"
            notify_step "$_mx_domain: no DNS lookup tool"
            MAIL_FAILED="$MAIL_FAILED$_mx_rcpts"
            continue
        fi

        notify_step "$_mx_domain: mail servers: $(printf '%s\n' "$_mx_hosts" | words_line)"
        _mx_done=0

        for _mx_host in $_mx_hosts; do

            # The URL path sets the EHLO name
            # shellcheck disable=SC2086
            if mail_curl "smtp://$_mx_host:25/$_mx_helo" "$MAIL_MX_TLS" "" "$1" $_mx_rcpts; then
                notify_step "$_mx_domain: delivered via $_mx_host"
                log INFO "mail for$_mx_rcpts delivered via $_mx_host"
                _mx_done=1
                break
            fi

            if mail_curl_permanent; then
                notify_step "$_mx_domain: rejected by $_mx_host: $(mail_curl_error)"
                mail_show_trace
                log ERROR "mail for$_mx_rcpts rejected by $_mx_host: $(mail_curl_error)"
                MAIL_REJECTED="$MAIL_REJECTED$_mx_rcpts"
                _mx_done=1
                break
            fi

            notify_step "$_mx_domain: $_mx_host failed: $(mail_curl_error)"
            mail_show_trace
            log WARN "mail via $_mx_host failed: $(mail_curl_error)"
        done

        if [ "$_mx_done" = 0 ]; then
            MAIL_FAILED="$MAIL_FAILED$_mx_rcpts"
        fi
    done

    MAIL_FAILED=${MAIL_FAILED# }
    MAIL_REJECTED=${MAIL_REJECTED# }
}

# Parse a Mozilla autoconfig XML document (stdin) into a submission URL.
# Only TLS servers are used, as credentials are sent.
mail_parse_autoconfig() {
    awk -v domain="$1" '
        function value(line, tag) {
            sub(".*<" tag ">[ \t]*", "", line)
            sub("[ \t]*</" tag ">.*", "", line)
            return line
        }

        /<outgoingServer[^>]*type="smtp"/ {
            in_server = 1
            host = ""
            port = ""
            sock = ""
        }

        in_server && /<hostname>/ { host = value($0, "hostname") }
        in_server && /<port>/ { port = value($0, "port") }
        in_server && /<socketType>/ { sock = value($0, "socketType") }

        in_server && /<\/outgoingServer>/ {
            in_server = 0
            gsub(/%EMAILDOMAIN%/, domain, host)

            if (host == "" || port == "")
                next

            if (sock == "SSL") {
                print "smtps://" host ":" port
                exit
            }

            if (sock == "STARTTLS") {
                print "smtp://" host ":" port
                exit
            }
        }
    '
}

# mail_srv_target_ok DOMAIN SRV - true when the target of an SRV answer
# ("port host") lies in DOMAIN or one of its parents with two labels or
# more (st001.example.net: anything under example.net). DNS answers are
# not authenticated, and the server named receives SMTP_PASSWORD: a target
# elsewhere (as RFC 6186 says) is not taken; SMTP_URL can name it
mail_srv_target_ok() {
    _so_host=$(printf '%s\n' "${2#* }" | sed 's/\.$//' | tr '[:upper:]' '[:lower:]')
    _so_dom=$(printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]')

    while :; do

        case "$_so_dom" in
        *.*) ;;
        *) return 1 ;;
        esac

        case "$_so_host" in
        "$_so_dom" | *".$_so_dom") return 0 ;;
        esac

        _so_dom=${_so_dom#*.}
    done
}

# Find the submission server for the MAIL_FROM domain, print its URL
mail_submission_route() {
    if [ -n "$SMTP_URL" ]; then
        notify_step "submission server from SMTP_URL: $(url_redact "$SMTP_URL")"
        printf '%s\n' "$SMTP_URL"
        return 0
    fi

    _sr_addr=$(mail_from_addr)
    _sr_domain=${_sr_addr##*@}

    if _sr_cached=$(state_get "smtp_route_$_sr_domain" 2>/dev/null) && [ -n "$_sr_cached" ]; then
        notify_step "submission server from cache: $_sr_cached"
        printf '%s\n' "$_sr_cached"
        return 0
    fi

    _sr_url=""
    _sr_srv=$(dns_srv "_submissions._tcp.$_sr_domain" | head -n 1)

    if [ -n "$_sr_srv" ] && ! mail_srv_target_ok "$_sr_domain" "$_sr_srv"; then
        notify_step "SRV _submissions._tcp.$_sr_domain names ${_sr_srv#* }, outside $_sr_domain: not used (set SMTP_URL to use it)"
        _sr_srv=""
    fi

    if [ -n "$_sr_srv" ]; then
        _sr_url="smtps://${_sr_srv#* }:${_sr_srv%% *}"
        notify_step "submission server from SRV _submissions._tcp.$_sr_domain: $_sr_url"
    fi

    if [ -z "$_sr_url" ]; then
        _sr_srv=$(dns_srv "_submission._tcp.$_sr_domain" | head -n 1)

        if [ -n "$_sr_srv" ] && ! mail_srv_target_ok "$_sr_domain" "$_sr_srv"; then
            notify_step "SRV _submission._tcp.$_sr_domain names ${_sr_srv#* }, outside $_sr_domain: not used (set SMTP_URL to use it)"
            _sr_srv=""
        fi

        if [ -n "$_sr_srv" ]; then
            _sr_url="smtp://${_sr_srv#* }:${_sr_srv%% *}"
            notify_step "submission server from SRV _submission._tcp.$_sr_domain: $_sr_url"
        fi
    fi

    if [ -z "$_sr_url" ]; then

        for _sr_cfg in \
            "https://autoconfig.$_sr_domain/mail/config-v1.1.xml?emailaddress=$_sr_addr" \
            "https://autoconfig.thunderbird.net/v1.1/$_sr_domain"; do
            _sr_url=$(au_curl -fsS -m 20 "$_sr_cfg" 2>/dev/null | mail_parse_autoconfig "$_sr_domain")

            if [ -n "$_sr_url" ]; then
                notify_step "submission server from ${_sr_cfg%%\?*}: $_sr_url"
                break
            fi
        done
    fi

    if [ -z "$_sr_url" ]; then
        notify_step "no submission server found for $_sr_domain (no SRV, no autoconfig); set SMTP_URL"
        log ERROR "no submission server found for $_sr_domain, set SMTP_URL"
        return 1
    fi

    state_set "smtp_route_$_sr_domain" "$_sr_url" 2>/dev/null
    printf '%s\n' "$_sr_url"
}

# mail_deliver_submission MSGFILE "RCPT..."
mail_deliver_submission() {
    if ! _ds_url=$(mail_submission_route); then
        MAIL_FAILED=$2
        return 0
    fi

    _ds_host=${_ds_url#*://}
    _ds_host=${_ds_host%%/*}
    _ds_host=${_ds_host%%:*}
    _ds_user=${SMTP_USER:-$(mail_from_addr)}
    _ds_netrc="$AU_TMP/netrc"

    # App passwords are shown in groups ("abcd efgh ijkl mnop"); spaces are
    # never part of them and netrc cannot hold them
    _ds_pass=$(printf '%s' "$SMTP_PASSWORD" | tr -d ' \t')

    # The netrc file keeps the password out of the process list
    (
        umask 077
        printf 'machine %s login %s password %s\n' "$_ds_host" "$_ds_user" "$_ds_pass" >"$_ds_netrc"
    )

    case "$_ds_url" in
    smtps://*) _ds_tls=implicit ;;
    *) _ds_tls=verify ;;
    esac

    # The URL path sets the EHLO name, unless SMTP_URL already has a path
    case "${_ds_url#*://}" in
    */*) ;;
    *) _ds_url="$_ds_url/$(mail_helo)" ;;
    esac

    # shellcheck disable=SC2086
    if mail_curl "$_ds_url" "$_ds_tls" "$_ds_netrc" "$1" $2; then
        notify_step "delivered via $_ds_host as $_ds_user"
        log INFO "mail for $2 delivered via $_ds_host"
    elif mail_curl_permanent; then
        notify_step "rejected by $_ds_host: $(mail_curl_error)"
        log ERROR "mail rejected by $_ds_host: $(mail_curl_error)"
        MAIL_REJECTED=$2
    else
        notify_step "$_ds_host failed: $(mail_curl_error)"
        log WARN "mail via $_ds_host failed: $(mail_curl_error)"
        MAIL_FAILED=$2

        # A discovered route may be stale, look it up again next time
        if [ -z "$SMTP_URL" ]; then
            state_clear "smtp_route_$(mail_from_addr | sed 's/.*@//')"
        fi
    fi

    rm -f -- "$_ds_netrc"
}

# mail_deliver_sendmail MSGFILE "RCPT..."
mail_deliver_sendmail() {
    if ! have sendmail; then
        log ERROR "MAIL_TRANSPORT=sendmail but no sendmail command"
        MAIL_FAILED=$2
        return 0
    fi

    # shellcheck disable=SC2086
    if sendmail -f "$(mail_from_addr)" $2 <"$1" 2>"$AU_TMP/curl.err"; then
        notify_step "handed to sendmail"
    else
        notify_step "sendmail failed: $(mail_curl_error)"
        log WARN "sendmail failed: $(mail_curl_error)"
        MAIL_FAILED=$2
    fi
}
