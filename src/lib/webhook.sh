#!/bin/sh
# webhook.sh - JSON reports to WEBHOOK_URL (Home Assistant, n8n, ...)

# webhook_build STATUS LEVEL SUMMARY BODYFILE - JSON document on stdout
webhook_build() {
    printf '{'
    printf '"host":%s,' "$(uname -n | json_string)"
    printf '"address":%s,' "$(host_address | json_string)"
    printf '"status":%s,' "$(printf '%s' "$1" | json_string)"
    printf '"level":%s,' "$(printf '%s' "$2" | json_string)"
    printf '"summary":%s,' "$(printf '%s' "$3" | json_string)"
    printf '"run_id":%s,' "$(printf '%s' "$AU_RUN_ID" | json_string)"
    printf '"platform":%s,' "$(printf '%s' "${AU_BACKEND:-unknown}" | json_string)"
    printf '"kernel_running":%s,' "$(kernel_running | json_string)"
    printf '"version":%s,' "$(printf '%s' "$AU_VERSION" | json_string)"
    printf '"timestamp":%s,' "$(date -u +%Y-%m-%dT%H:%M:%SZ | json_string)"
    printf '"body":%s' "$(json_string <"$4")"
    printf '}\n'
}

# curl_cfg_quote VALUE - a value for a curl config file, in double quotes
curl_cfg_quote() {
    printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
}

# webhook_send FILE - POST the JSON document, extra headers from
# WEBHOOK_HEADERS (one "Name: value" per line). The URL (for Home
# Assistant the credential) and the headers go to curl in a config file in
# the run's private directory: on its command line any local user could
# read them in /proc
webhook_send() {
    if ! have curl; then
        log ERROR "curl not found, cannot call the webhook"
        return 1
    fi

    # The umask inside: the redirection of a subshell opens the file before
    # its first command runs
    (
        umask 077
        exec >"$AU_TMP/webhook.curl"
        printf 'url = %s\n' "$(curl_cfg_quote "$WEBHOOK_URL")"

        if [ -n "$WEBHOOK_HEADERS" ]; then
            printf '%s\n' "$WEBHOOK_HEADERS" | while IFS= read -r _ws_header; do

                if [ -n "$_ws_header" ]; then
                    printf 'header = %s\n' "$(curl_cfg_quote "$_ws_header")"
                fi
            done
        fi
    )

    if au_curl -fsS -m 20 --retry 2 -X POST -H 'Content-Type: application/json' --data-binary "@$1" \
        -K "$AU_TMP/webhook.curl" >/dev/null 2>"$AU_TMP/curl.err"; then
        log INFO "webhook delivered to $(url_redact "$WEBHOOK_URL")"
        return 0
    fi

    log WARN "webhook to $(url_redact "$WEBHOOK_URL") failed: $(mail_curl_error)"
    return 1
}
