#!/bin/sh
# webhook.sh - JSON reports to WEBHOOK_URL (Home Assistant, n8n, ...)

# webhook_build STATUS LEVEL SUMMARY BODYFILE - JSON document on stdout
webhook_build() {
    printf '{'
    printf '"host":%s,' "$(uname -n | json_string)"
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

# webhook_send FILE - POST the JSON document, extra headers from
# WEBHOOK_HEADERS (one "Name: value" per line)
webhook_send() {
    set -- -fsS -m 20 --retry 2 -X POST -H 'Content-Type: application/json' --data-binary "@$1"

    if [ -n "$WEBHOOK_HEADERS" ]; then
        printf '%s\n' "$WEBHOOK_HEADERS" >"$AU_TMP/webhook-headers"

        while IFS= read -r _ws_header; do

            if [ -n "$_ws_header" ]; then
                set -- "$@" -H "$_ws_header"
            fi
        done <"$AU_TMP/webhook-headers"
    fi

    if ! have curl; then
        log ERROR "curl not found, cannot call the webhook"
        return 1
    fi

    if au_curl "$@" "$WEBHOOK_URL" >/dev/null 2>"$AU_TMP/curl.err"; then
        log INFO "webhook delivered to $(url_redact "$WEBHOOK_URL")"
        return 0
    fi

    log WARN "webhook to $(url_redact "$WEBHOOK_URL") failed: $(mail_curl_error)"
    return 1
}
