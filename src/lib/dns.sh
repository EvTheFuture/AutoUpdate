#!/bin/sh
# dns.sh - MX and SRV lookups with whatever resolver tool is installed
#
# Order: dig, drill, host, nslookup (busybox or bind), then DNS over HTTPS
# with curl when DOH_URL is set. Every tool's output is turned into plain
# RDATA lines ("10 mx.example.com", "0 1 465 smtp.example.com") without
# the trailing dot.

# Print the lookup method to use, fail if there is none
dns_tool() {
    for _dt_tool in dig drill host nslookup; do

        if have "$_dt_tool"; then
            printf '%s\n' "$_dt_tool"
            return 0
        fi
    done

    if [ -n "${DOH_URL:-}" ] && have curl; then
        printf 'doh\n'
        return 0
    fi

    return 1
}

# dns_raw TOOL TYPE NAME - run one lookup, raw tool output on stdout
dns_raw() {
    case "$1" in
    dig) dig +short +time=5 +tries=2 "$2" "$3" ;;
    drill) drill "$3" "$2" ;;
    host) host -W 5 -t "$2" "$3" ;;
    nslookup) nslookup -type="$2" "$3" ;;
    doh) au_curl -fsS -m 15 -H 'accept: application/dns-json' "$DOH_URL?name=$3&type=$2" ;;
    esac 2>/dev/null
}

# dns_parse TOOL - raw tool output on stdin, RDATA lines on stdout
dns_parse() {
    case "$1" in
    dig) cat ;;
    drill)
        awk '$1 !~ /^;/ && ($4 == "MX" || $4 == "SRV") {
            $1 = ""
            $2 = ""
            $3 = ""
            $4 = ""
            print
        }'
        ;;
    host)
        awk '
            / mail is handled by / { print $(NF - 1), $NF }
            / has SRV record / { print $(NF - 3), $(NF - 2), $(NF - 1), $NF }
        '
        ;;
    nslookup)
        awk -F 'mail exchanger = |service = ' 'NF > 1 { print $2 }'
        ;;
    doh)
        awk '{
            s = $0

            while (match(s, /"data": *"[^"]*"/)) {
                v = substr(s, RSTART, RLENGTH)
                sub(/^"data": *"/, "", v)
                sub(/"$/, "", v)
                print v
                s = substr(s, RSTART + RLENGTH)
            }
        }'
        ;;
    esac | awk '{
        $1 = $1
        sub(/\.$/, "")
        print
    }'
}

# dns_filter TYPE - keep the RDATA lines that are valid for TYPE
dns_filter() {
    case "$1" in
    MX) awk 'NF == 2 && $1 ~ /^[0-9]+$/' ;;
    SRV) awk 'NF == 4 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/' ;;
    esac
}

# dns_lookup TYPE NAME - RDATA lines, returns 2 if no lookup method exists
dns_lookup() {
    _dl_tool=$(dns_tool) || return 2
    log DEBUG "dns: $_dl_tool $1 $2"
    dns_raw "$_dl_tool" "$1" "$2" | dns_parse "$_dl_tool" | dns_filter "$1"
}

# dns_mx DOMAIN - mail hosts in preference order. Without MX records the
# domain itself is the mail host (RFC 5321, implicit MX).
dns_mx() {
    _dm_out=$(dns_lookup MX "$1")
    _dm_rc=$?

    if [ "$_dm_rc" = 2 ]; then
        return 2
    fi

    if [ -z "$_dm_out" ]; then
        printf '%s\n' "$1"
        return 0
    fi

    printf '%s\n' "$_dm_out" | sort -n -k 1,1 | awk '{ print $2 }'
}

# dns_srv NAME - "port host" lines in priority order, the "." target
# (service not offered) dropped
dns_srv() {
    dns_lookup SRV "$1" | awk '$4 != "" && $4 != "."' | sort -n -k 1,1 | awk '{ print $3, $4 }'
}
