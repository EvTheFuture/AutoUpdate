#!/bin/sh
# suite.sh - unit tests for the functions and end-to-end tests for --check
# and --status against fixture root trees and stubbed package managers
#
# The variables set here are read by the sourced script, and subshells are
# used on purpose to keep test state apart. Functions are redefined inside
# subshells to stub single lookups.
# shellcheck disable=SC2030,SC2031,SC2034,SC2329

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
AU_FIXTURES="$top/tests/fixtures"
AU_BIN="$top/dist/autoupgrade"
export AU_FIXTURES
# No address after a host's name in its reports, unless a test gives one:
# the machine's own would make every report differ from machine to machine
AU_TEST_ADDRESS=""
export AU_TEST_ADDRESS

# AU_TEST_WORK and AU_TEST_KEEP=1 keep the files of a run for debugging
work=${AU_TEST_WORK:-$(mktemp -d)}
trap 'rm -rf "$work"' EXIT
# The user's own deploy files (hosts, caches, common settings) stay out
XDG_CONFIG_HOME="$work/xdg-config"
XDG_STATE_HOME="$work/xdg-state"
export XDG_CONFIG_HOME XDG_STATE_HOME
unset DEPLOY_DEFAULTS
# No release data from the network: a fetch fails at once
DEPLOY_EOL_URL="file://$work/no-eol"
export DEPLOY_EOL_URL

if [ -n "${AU_TEST_KEEP:-}" ]; then
    trap - EXIT
fi

PASS=0
FAIL=0

# assert_eq NAME EXPECTED ACTUAL
assert_eq() {
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
        return 0
    fi

    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
}

# assert_rc NAME EXPECTED - check $rc from e2e, show the output on mismatch
assert_rc() {
    if [ "$2" = "$rc" ]; then
        PASS=$((PASS + 1))
        return 0
    fi

    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n  expected exit %s, got %s, output:\n%s\n' "$1" "$2" "$rc" "$out"
}

# assert_contains NAME HAYSTACK NEEDLE
assert_contains() {
    case "$2" in
    *"$3"*)
        PASS=$((PASS + 1))
        return 0
        ;;
    esac

    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n  missing: %s\n  in:\n%s\n' "$1" "$3" "$2"
}

# assert_not_contains NAME TEXT PART - TEXT must not hold PART
assert_not_contains() {
    case "$2" in
    *"$3"*)
        FAIL=$((FAIL + 1))
        printf 'FAIL %s\n  unexpected: %s\n' "$1" "$3"
        return 0
        ;;
    esac

    PASS=$((PASS + 1))
}

# Source the built script to reach its functions
AU_TEST_SOURCE=1
AU_SYSLOG=0
AU_ALLOW_NONROOT=1
AU_STATE_DIR="$work/state"
AU_LOG_DIR="$work/log"
AU_RUN_DIR="$work/run"
AU_LOCK_FILE="$work/lock"
# shellcheck source=/dev/null
. "$AU_BIN"
AU_TMP="$work/tmp"
mkdir -p "$AU_TMP" "$AU_STATE_DIR/state" "$AU_STATE_DIR/spool"
config_defaults
set +u

# detect ROOTNAME - print the detected backend, or the exit code on failure
detect() {
    (
        AU_ROOT="$AU_FIXTURES/roots/$1"
        backend_detect 2>/dev/null
        printf '%s' "$AU_BACKEND"
    ) || printf 'exit %s' "$?"
}

# ---- platform detection ----
assert_eq "detect alpine-sys" "alpine-sys" "$(detect alpine-sys)"
assert_eq "detect alpine-diskless" "alpine-diskless" "$(detect alpine-diskless)"
assert_eq "detect debian" "debian" "$(detect debian)"
assert_eq "detect pikvm" "pikvm" "$(detect pikvm)"
assert_eq "detect proxmox" "proxmox" "$(detect proxmox)"
assert_eq "refuse raspios" "exit 1" "$(detect raspios)"
assert_eq "detect ubuntu" "ubuntu" "$(detect ubuntu)"

assert_eq "diskless media" "usb" "$(
    AU_ROOT="$AU_FIXTURES/roots/alpine-diskless"
    backend_detect
    printf '%s' "$AU_ALPINE_MEDIA"
)"
assert_eq "alpine branches ignore comments and tags" "v3.22" "$(
    AU_ROOT="$AU_FIXTURES/roots/alpine-sys"
    alpine_repo_branches | words_line
)"
assert_eq "alpine tagged repositories" "@testing=edge" "$(
    AU_ROOT="$AU_FIXTURES/roots/alpine-sys"
    alpine_repo_tagged | words_line
)"
assert_eq "mount_fstype last entry wins" "ext4" "$(
    AU_ROOT="$AU_FIXTURES/roots/alpine-sys"
    mount_fstype /
)"

# ---- backend dispatch ----
assert_eq "diskless falls back to alpine functions" "alpine_refresh" "$(
    AU_BACKEND_PREFIXES="alpine_diskless alpine"
    be_fn refresh
)"
assert_eq "diskless has its own plan" "alpine_diskless_plan" "$(
    AU_BACKEND_PREFIXES="alpine_diskless alpine"
    be_fn plan
)"
assert_eq "missing backend function" "no" "$(
    AU_BACKEND_PREFIXES="debian"
    be_has no_such_function && echo yes || echo no
)"

assert_eq "proxmox falls back to debian functions" "debian_plan proxmox_health" "$(
    AU_BACKEND_PREFIXES="proxmox debian"
    printf '%s %s' "$(be_fn plan)" "$(be_fn health)"
)"

# ---- proxmox helpers ----
assert_eq "proxmox enterprise disabled in deb822" "" "$(
    AU_ROOT="$AU_FIXTURES/roots/proxmox"
    proxmox_enterprise_sources
)"
assert_eq "proxmox enterprise enabled in list" "/etc/apt/sources.list.d/pve-enterprise.list" "$(
    AU_ROOT="$AU_FIXTURES/roots/proxmox-enterprise"
    proxmox_enterprise_sources
)"
assert_eq "proxmox no-subscription repo in deb822" "/etc/apt/sources.list.d/proxmox.sources" "$(
    AU_ROOT="$AU_FIXTURES/roots/proxmox"
    proxmox_pve_sources
)"
assert_eq "proxmox no pve repo" "" "$(
    AU_ROOT="$AU_FIXTURES/roots/proxmox8-norepo"
    proxmox_pve_sources
)"
assert_eq "proxmox running VMs" 2 "$(proxmox_count_running "$AU_FIXTURES/bin/proxmox/qm" list)"
assert_eq "proxmox running containers" 1 "$(proxmox_count_running "$AU_FIXTURES/bin/proxmox/pct" list)"

# ---- plan parsers ----
tab=$(printf '\t')
apk_plan=$(alpine_parse_simulate <"$AU_FIXTURES/output/apk-simulate.txt")
# apk 3 pads the counter to the width of the total: every line is one
apk3_plan=$(printf '%s\n' \
    '(1/1) Upgrading musl (1.2.5-r24 -> 1.2.6-r3)' \
    'OK: 796.8 MiB in 271 packages' \
    '(  1/267) Upgrading alpine-baselayout-data (3.7.2-r0 -> 3.7.2-r1)' \
    '(  7/267) Replacing libcap2 (2.78-r0 -> 2.78-r0)' \
    '( 36/267) Installing chrony-common (4.8-r7)' \
    '( 85/267) Upgrading mkinitfs (3.13.0-r0 -> 3.14.1-r0)' \
    '(211/267) Upgrading xen-hypervisor (4.20.5-r1 -> 4.21.3-r1)' \
    '(266/267) Purging libxi (1.8.2-r0)' \
    'OK: 854.4 MiB in 280 packages' | alpine_parse_simulate)
assert_eq "apk 3 plan: every line, padded or not" \
    "upgrade musl 1.2.5-r24 1.2.6-r3|upgrade alpine-baselayout-data 3.7.2-r0 3.7.2-r1|reinstall libcap2 2.78-r0 2.78-r0|install chrony-common - 4.8-r7|upgrade mkinitfs 3.13.0-r0 3.14.1-r0|upgrade xen-hypervisor 4.20.5-r1 4.21.3-r1|remove libxi 1.8.2-r0 -" \
    "$(printf '%s\n' "$apk3_plan" | tr '\t' ' ' | paste -s -d '|' -)"
# A new hypervisor needs a reboot, whatever REBOOT_IF_UPGRADED says: the
# tools that came with it cannot talk to the running one
printf '%s\n' "$apk3_plan" >"$work/apk3.plan"
assert_eq "reboot packages: musl and the hypervisor" "musl xen-hypervisor" "$(REBOOT_IF_UPGRADED="musl libc6" restart_reboot_pkgs "$work/apk3.plan")"
assert_eq "reboot packages: the hypervisor by itself" "xen-hypervisor" "$(REBOOT_IF_UPGRADED="" restart_reboot_pkgs "$work/apk3.plan")"
printf 'upgrade\txen-hypervisor-4.17-amd64\t4.17.3\t4.17.5\nupgrade\txen-utils-common\t4.17.3\t4.17.5\nremove\txen-hypervisor-4.14-amd64\t4.14\t-\n' >"$work/deb-xen.plan"
assert_eq "reboot packages: Debian's hypervisor, not one that goes" "xen-hypervisor-4.17-amd64" "$(REBOOT_IF_UPGRADED="" restart_reboot_pkgs "$work/deb-xen.plan")"
assert_eq "apk plan lines" "6" "$(printf '%s\n' "$apk_plan" | wc -l | tr -d ' ')"
assert_contains "apk upgrade" "$apk_plan" "upgrade${tab}musl${tab}1.2.5-r9${tab}1.2.5-r10"
assert_contains "apk install" "$apk_plan" "install${tab}libfoo${tab}-${tab}2.1.0-r0"
assert_contains "apk remove" "$apk_plan" "remove${tab}oldlib${tab}0.9-r3${tab}-"

apt_plan=$(debian_parse_simulate <"$AU_FIXTURES/output/apt-simulate.txt")
assert_eq "apt plan lines" "6" "$(printf '%s\n' "$apt_plan" | wc -l | tr -d ' ')"
assert_contains "apt upgrade" "$apt_plan" "upgrade${tab}libc6${tab}2.41-12${tab}2.41-12+deb13u1"
assert_contains "apt install" "$apt_plan" "install${tab}linux-image-6.12.57+deb13-amd64${tab}-${tab}6.12.57-1"
assert_contains "apt remove" "$apt_plan" "remove${tab}oldthing${tab}1.0-2${tab}-"

pac_plan=$(pikvm_parse_qu <"$AU_FIXTURES/output/pacman-qu.txt")
assert_eq "pacman plan skips ignored" "3" "$(printf '%s\n' "$pac_plan" | wc -l | tr -d ' ')"
assert_contains "pacman upgrade" "$pac_plan" "upgrade${tab}kvmd${tab}4.94-1${tab}4.102-1"

# ---- kernel package classification ----
kernel_pkg() {
    if "$1" "$2"; then
        echo yes
    else
        echo no
    fi
}

assert_eq "alpine linux-lts" yes "$(kernel_pkg alpine_is_kernel_pkg linux-lts)"
assert_eq "alpine zfs-lts" yes "$(kernel_pkg alpine_is_kernel_pkg zfs-lts)"
assert_eq "alpine xen-hypervisor" yes "$(kernel_pkg alpine_is_kernel_pkg xen-hypervisor)"
assert_eq "alpine musl" no "$(kernel_pkg alpine_is_kernel_pkg musl)"
assert_eq "debian linux-image" yes "$(kernel_pkg debian_is_kernel_pkg linux-image-6.12.57+deb13-amd64)"
assert_eq "debian openssl" no "$(kernel_pkg debian_is_kernel_pkg openssl)"
assert_eq "debian grub is boot loader" yes "$(kernel_pkg debian_is_bootloader_pkg grub-efi-amd64)"
assert_eq "debian shim is boot loader" yes "$(kernel_pkg debian_is_bootloader_pkg shim-signed)"
assert_eq "proxmox-grub is boot loader" yes "$(kernel_pkg proxmox_is_bootloader_pkg proxmox-grub)"
assert_eq "alpine syslinux is boot loader" yes "$(kernel_pkg alpine_is_bootloader_pkg syslinux)"
assert_eq "alpine musl is not boot loader" no "$(kernel_pkg alpine_is_bootloader_pkg musl)"
assert_eq "pikvm kernel" yes "$(kernel_pkg pikvm_is_kernel_pkg linux-rpi-pikvm)"
assert_eq "proxmox kernel" yes "$(kernel_pkg proxmox_is_kernel_pkg proxmox-kernel-6.14.11-4-pve-signed)"
assert_eq "proxmox zfsutils" yes "$(kernel_pkg proxmox_is_kernel_pkg zfsutils-linux)"
assert_eq "proxmox falls back to debian list" yes "$(kernel_pkg proxmox_is_kernel_pkg linux-image-amd64)"
assert_eq "proxmox pve-manager" no "$(kernel_pkg proxmox_is_kernel_pkg pve-manager)"

# ---- package lists ----
in_list() {
    if pkg_in_list "$1" "$2"; then
        echo yes
    else
        echo no
    fi
}

assert_eq "list exact match" yes "$(in_list docker-ce "docker-ce containerd.io")"
assert_eq "list no partial match" no "$(in_list docker-ce-cli "docker-ce containerd.io")"
assert_eq "list glob match" yes "$(in_list kvmd-platform-v3-hdmi-rpi4 "kvmd kvmd-platform-*")"
assert_eq "list empty" no "$(in_list docker-ce "")"

# ---- DNS parsing ----
for tool in dig drill host nslookup-busybox nslookup-bind; do
    assert_eq "dns parse $tool mx" "20 mx2.example.com|10 mx1.example.com" "$(
        dns_parse "${tool%%-*}" <"$AU_FIXTURES/output/dns-$tool-mx.txt" | dns_filter MX | paste -s -d '|' -
    )"
done

assert_eq "dns parse doh mx" "20 mx2.example.com|10 mx1.example.com" "$(
    dns_parse doh <"$AU_FIXTURES/output/dns-doh-mx.json" | dns_filter MX | paste -s -d '|' -
)"
assert_eq "dns parse host srv" "0 1 465 smtp.example.com" "$(
    dns_parse host <"$AU_FIXTURES/output/dns-host-srv.txt" | dns_filter SRV
)"
assert_eq "dns parse nslookup srv" "0 1 465 smtp.example.com" "$(
    dns_parse nslookup <"$AU_FIXTURES/output/dns-nslookup-busybox-srv.txt" | dns_filter SRV
)"

mkdir -p "$work/dig"
printf '20 mx2.example.com.\n10 mx1.example.com.\n' >"$work/dig/MX_example.com"
printf '0 1 465 smtp.example.com.\n' >"$work/dig/SRV__submissions._tcp.example.com"
printf '0 0 0 .\n' >"$work/dig/SRV__submissions._tcp.nomail.example"
# Run a command with the stubs, in a subshell so PATH does not leak
dns_env() {
    (
        PATH="$AU_FIXTURES/bin/notify:$PATH"
        AU_DIG_DIR="$work/dig"
        export AU_DIG_DIR
        "$@"
    )
}

assert_eq "dns_mx sorted by preference" "mx1.example.com mx2.example.com" "$(dns_env dns_mx example.com | words_line)"
assert_eq "dns_mx implicit mx" "no-mx.example" "$(dns_env dns_mx no-mx.example)"
assert_eq "dns_srv" "465 smtp.example.com" "$(dns_env dns_srv _submissions._tcp.example.com)"
assert_eq "dns_srv dot target" "" "$(dns_env dns_srv _submissions._tcp.nomail.example)"

# ---- notifications ----
assert_eq "json escaping" '"a \"q\" b\\c\td\nline2"' "$(printf 'a "q" b\\c\td\nline2\n' | json_string)"
assert_eq "level order" yes "$(notify_level_reaches critical warning && echo yes || echo no)"
assert_eq "level below minimum" no "$(notify_level_reaches info warning && echo yes || echo no)"
assert_eq "status level" warning "$(notify_status_level "BOOT FELL BACK")"
assert_eq "from with name" "au@example.org" "$(MAIL_FROM="Auto Upgrade <au@example.org>" mail_from_addr)"
assert_eq "transport auto without password" mx "$(MAIL_TRANSPORT=auto SMTP_PASSWORD="" mail_transport)"
assert_eq "transport auto with password" submission "$(MAIL_TRANSPORT=auto SMTP_PASSWORD=x mail_transport)"
assert_eq "domains unique, lowercased" "example.com example.org" \
    "$(mail_domains "a@Example.com b@example.org c@example.com" | words_line)"
assert_eq "autoconfig skips plain, expands domain" "smtp://smtp.example.org:587" \
    "$(mail_parse_autoconfig example.org <"$AU_FIXTURES/output/autoconfig.xml")"
assert_eq "url redact" "https://hook.example/api/webhook/x?..." "$(url_redact "https://hook.example/api/webhook/x?token=secret")"

printf 'line one\n' >"$work/body"
MAIL_TO="admin@example.com ops@example.org"
MAIL_FROM="autoupgrade@host.example.com"
msg=$(mail_build "REBOOT PENDING" "3 pkgs" "$work/body")
assert_contains "mail subject" "$msg" "Subject: [autoupgrade] $(uname -n) REBOOT PENDING: 3 pkgs"
# The address after the name: hosts of the same name are told apart
msg=$(AU_TEST_ADDRESS=10.0.1.5 mail_build "REBOOT PENDING" "3 pkgs" "$work/body")
assert_contains "mail subject with the address" "$msg" "Subject: [autoupgrade] $(uname -n) (10.0.1.5) REBOOT PENDING: 3 pkgs"
assert_eq "report address: no" "$(uname -n)" "$(REPORT_ADDRESS=no AU_TEST_ADDRESS=10.0.1.5 host_ident)"
assert_eq "report address: given" "$(uname -n) (st101)" "$(REPORT_ADDRESS=st101 host_ident)"
assert_eq "report address: only what a name has" "$(uname -n) (st101x)" "$(REPORT_ADDRESS='st101
x' host_ident)"
assert_eq "report address: none found" "$(uname -n)" "$(AU_TEST_ADDRESS="" host_ident)"
# auto, from ip: the source address of the default route, else the first
# address that is not loopback or link-local
mkdir -p "$work/ipbin"
cat >"$work/ipbin/ip" <<'IPEOF'
#!/bin/sh
case "$*" in
"-4 route get 192.0.2.1") [ -n "${IP_ROUTE4:-}" ] && printf '192.0.2.1 via 10.0.1.1 dev eth0 src %s\n' "$IP_ROUTE4" ;;
"-6 route get 2001:db8::1") [ -n "${IP_ROUTE6:-}" ] && printf '2001:db8::1 from :: via fe80::1 dev eth0 src %s metric 1024\n' "$IP_ROUTE6" ;;
"-o addr show") printf '1: lo    inet 127.0.0.1/8 scope host lo\n2: eth0    inet6 fe80::5/64 scope link\n3: br0    inet 10.0.2.7/24 brd 10.0.2.255 scope global br0\n' ;;
esac
IPEOF
chmod +x "$work/ipbin/ip"
ha_ip() {
    (
        unset AU_TEST_ADDRESS
        PATH="$work/ipbin:$PATH"
        host_address
    )
}
assert_eq "report address: the default route" 10.0.1.5 "$(IP_ROUTE4=10.0.1.5 IP_ROUTE6=2001:db8::5 ha_ip)"
assert_eq "report address: IPv6 without IPv4" 2001:db8::5 "$(IP_ROUTE6=2001:db8::5 ha_ip)"
assert_eq "report address: no default route" 10.0.2.7 "$(ha_ip)"
assert_contains "mail to" "$msg" "To: admin@example.com, ops@example.org"
assert_contains "mail message id domain" "$msg" "@host.example.com>"
assert_contains "mail body after blank line" "$msg" "X-Autoupgrade-Status: REBOOT PENDING

line one"

# Refusal after DATA, which curl reports as "Weird server reply"
cat >"$AU_TMP/curl.err" <<'TRACE'
> DATA
< 354 Go ahead x - gsmtp
< 550-5.7.26 Your email has been blocked because the sender is
< 550 5.7.26 unauthenticated. x - gsmtp
curl: (8) Weird server reply
TRACE
assert_eq "last reply joined" "550 5.7.26 Your email has been blocked because the sender is 5.7.26 unauthenticated. x - gsmtp" "$(mail_last_reply)"
assert_eq "data refusal is permanent" yes "$(mail_curl_permanent && echo yes || echo no)"
assert_contains "data refusal text" "$(mail_curl_error)" "550 5.7.26 Your email has been blocked"
printf '< 220 mx ready\n> EHLO x\ncurl: (28) Operation timed out\n' >"$AU_TMP/curl.err"
assert_eq "timeout not permanent" no "$(mail_curl_permanent && echo yes || echo no)"
assert_eq "timeout text" "curl: (28) Operation timed out" "$(mail_curl_error)"

# notify_env CMD... - run with the curl and dig stubs, curl calls logged
notify_env() {
    rm -f "$work/curl.log"*
    (
        PATH="$AU_FIXTURES/bin/notify:$PATH"
        AU_DIG_DIR="$work/dig"
        AU_CURL_LOG="$work/curl.log"
        export AU_DIG_DIR AU_CURL_LOG AU_CURL_FAIL_HOSTS AU_CURL_PERM_HOSTS AU_CURL_AUTOCONFIG
        "$@"
    )
}

# deliver RCPTS - mail_deliver, prints "rc|failed|rejected"
deliver() {
    printf 'msg\n' >"$work/msg"
    mail_deliver "$work/msg" "$1"
    printf '%s|%s|%s' "$?" "$MAIL_FAILED" "$MAIL_REJECTED"
}

printf '10 mx1.example.org.\n20 mx2.example.org.\n' >"$work/dig/MX_example.org"
AU_CURL_FAIL_HOSTS=""
AU_CURL_PERM_HOSTS=""
AU_CURL_AUTOCONFIG=""
MAIL_TRANSPORT=mx
MAIL_HELO=host.example.com

assert_eq "mx delivery" "0||" "$(notify_env deliver "a@example.com b@example.org")"
calls=$(cat "$work/curl.log")
assert_contains "mx first domain" "$calls" "[--mail-rcpt] [a@example.com] [--url] [smtp://mx1.example.com:25/host.example.com]"
assert_contains "mx second domain" "$calls" "[--url] [smtp://mx1.example.org:25/host.example.com]"
assert_contains "mx opportunistic tls" "$calls" "[--ssl] [--insecure]"
assert_contains "mx crlf" "$calls" "[--crlf]"

assert_contains "mx ipv4 forced" "$(IP_VERSION=4 notify_env deliver "b@example.org"; cat "$work/curl.log")" "CALL [-4]"
assert_contains "mx ipv6 forced" "$(IP_VERSION=6 notify_env deliver "b@example.org"; cat "$work/curl.log")" "CALL [-6]"
case "$(IP_VERSION=auto notify_env deliver "b@example.org"; cat "$work/curl.log")" in
*"[-4]"* | *"[-6]"*) assert_eq "mx auto ip version" none forced ;;
*) assert_eq "mx auto ip version" none none ;;
esac

assert_eq "mx falls back to second server" "0||" \
    "$(AU_CURL_FAIL_HOSTS=mx1.example.org notify_env deliver "b@example.org")"
assert_contains "mx second server used" "$(cat "$work/curl.log")" "smtp://mx2.example.org:25/"

assert_eq "mx all servers down" "1|b@example.org|" \
    "$(AU_CURL_FAIL_HOSTS="mx1.example.org mx2.example.org" notify_env deliver "b@example.org")"
assert_eq "mx permanent rejection" "1||b@example.org" \
    "$(AU_CURL_PERM_HOSTS=mx1.example.org notify_env deliver "b@example.org")"
assert_eq "mx partial failure" "1|b@example.org|" \
    "$(AU_CURL_FAIL_HOSTS="mx1.example.org mx2.example.org" notify_env deliver "a@example.com b@example.org")"

# Spaces in the password (app passwords are shown in groups) are dropped.
# The server is discovered here, so SMTP_URL is emptied (default Gmail)
SMTP_URL=""
MAIL_TRANSPORT=submission
SMTP_PASSWORD="s3c ret"
MAIL_FROM="autoupgrade@example.com"
assert_eq "submission via srv" "0||" "$(notify_env deliver "a@example.com")"
calls=$(cat "$work/curl.log")
assert_contains "submission srv url" "$calls" "[--url] [smtps://smtp.example.com:465/host.example.com]"
assert_contains "submission netrc file" "$calls" "[--netrc-file]"
assert_eq "submission netrc content" "machine smtp.example.com login autoupgrade@example.com password s3cret" \
    "$(cat "$work/curl.log.netrc.1")"
case "$calls" in
*s3cret*) assert_eq "password not on command line" "hidden" "visible" ;;
*) assert_eq "password not on command line" "hidden" "hidden" ;;
esac
assert_eq "submission route cached" "smtps://smtp.example.com:465" "$(state_get smtp_route_example.com)"
assert_eq "submission with progress output" "0||" "$(AU_NOTIFY_VERBOSE=1 notify_env deliver "a@example.com" 2>/dev/null)"
assert_contains "submission url clean with progress output" "$(cat "$work/curl.log")" "[--url] [smtps://smtp.example.com:465/host.example.com]"
state_clear smtp_route_example.com

MAIL_FROM="autoupgrade@example.org"
assert_eq "submission via autoconfig" "0||" \
    "$(AU_CURL_AUTOCONFIG="$AU_FIXTURES/output/autoconfig.xml" notify_env deliver "a@example.com")"
assert_contains "submission autoconfig url" "$(cat "$work/curl.log")" "[--url] [smtp://smtp.example.org:587/host.example.com] [--mail-from] [autoupgrade@example.org]"
assert_contains "submission starttls required" "$(cat "$work/curl.log")" "[--ssl-reqd]"
state_clear smtp_route_example.org

MAIL_FROM="autoupgrade@unknown.example"
assert_eq "submission without route" "1|a@example.com|" "$(notify_env deliver "a@example.com")"

SMTP_URL="smtp://relay.lan:587"
assert_eq "submission with SMTP_URL" "0||" "$(notify_env deliver "a@example.com")"
assert_contains "submission SMTP_URL used" "$(cat "$work/curl.log")" "[--url] [smtp://relay.lan:587/host.example.com]"
SMTP_URL=""
SMTP_PASSWORD=""
MAIL_TRANSPORT=mx
MAIL_FROM="autoupgrade@host.example.com"

# notify: spool on failure, flush later
WEBHOOK_URL="https://hook.example/api/webhook/abc"
WEBHOOK_LEVEL=warning
WEBHOOK_HEADERS="Authorization: Bearer tok"
MAIL_TO="b@example.org"
MAIL_LEVEL=info
AU_BACKEND=debian
rm -f "$AU_STATE_DIR"/spool/*
notify_env notify "ACTION NEEDED" "disk space" "$work/body"
calls=$(cat "$work/curl.log")
assert_contains "notify webhook call" "$calls" "[https://hook.example/api/webhook/abc]"
assert_contains "notify webhook header" "$calls" "[-H] [Authorization: Bearer tok]"
assert_not_contains "webhook url not on the command line" "$(cat "$work/curl.log.raw")" "hook.example"
assert_not_contains "webhook header not on the command line" "$(cat "$work/curl.log.raw")" "Bearer tok"
assert_eq "curl config quoting" '"a \"b\" c\\d"' "$(curl_cfg_quote 'a "b" c\d')"
json=$(cat "$work/curl.log.upload.2")
assert_contains "webhook json status" "$json" '"status":"ACTION NEEDED","level":"warning","summary":"disk space"'
assert_contains "webhook json body" "$json" '"body":"line one"'
assert_eq "nothing spooled on success" 0 "$(notify_spool_count)"

notify_env notify OK "all fine" "$work/body"
assert_eq "info below webhook level" 1 "$(grep -c '^CALL' "$work/curl.log")"

AU_CURL_FAIL_HOSTS="mx1.example.org mx2.example.org hook.example" notify_env notify FAILED "broken" "$work/body"
assert_eq "both channels spooled" 2 "$(notify_spool_count)"
assert_eq "spooled recipients" "b@example.org" "$(cat "$AU_STATE_DIR"/spool/mail-*.rcpt)"

AU_CURL_FAIL_HOSTS="hook.example" notify_env notify_flush_spool
spooled=""

for f in "$AU_STATE_DIR"/spool/*.msg; do
    f=${f##*/}
    spooled="$spooled ${f%%-*}"
done

assert_eq "mail flushed, webhook kept" " webhook" "$spooled"
notify_env notify_flush_spool
assert_eq "spool empty after flush" 0 "$(notify_spool_count)"

# Two spooled mails and the server down: only the first one is tried
AU_CURL_FAIL_HOSTS="mx1.example.org mx2.example.org" notify_env notify FAILED "one" "$work/body"
AU_CURL_FAIL_HOSTS="mx1.example.org mx2.example.org" notify_env notify FAILED "two" "$work/body"
AU_CURL_FAIL_HOSTS="mx1.example.org mx2.example.org" notify_env notify_flush_spool
assert_eq "spool stops after the first failure" 2 "$(grep -c '^CALL' "$work/curl.log")"
assert_eq "spool keeps both mails" 2 "$(notify_spool_count)"
rm -f "$AU_STATE_DIR"/spool/*

AU_CURL_FAIL_HOSTS="hook.example" notify_env notify FAILED "broken" "$work/body"
touch -t 202001010000 "$AU_STATE_DIR"/spool/*.msg
notify_env notify_flush_spool 2>/dev/null
assert_eq "old spool entries dropped" 0 "$(notify_spool_count)"
WEBHOOK_URL=""
WEBHOOK_HEADERS=""
MAIL_TO=""

# ---- disk space ----
assert_eq "size kB" 1024 "$(size_to_kb 1,024 kB)"
assert_eq "size MiB" 2560 "$(size_to_kb 2.5 MiB)"
assert_eq "apt sizes used" "112000 412000" "$(debian_parse_sizes <"$AU_FIXTURES/output/apt-assume-no.txt")"
assert_eq "apt sizes freed" "1024 -2048" "$(debian_parse_sizes <"$AU_FIXTURES/output/apt-assume-no-freed.txt")"
assert_eq "pacman download size" 2048 "$(pikvm_parse_sizes "Download Size" <"$AU_FIXTURES/output/pacman-si.txt")"
assert_eq "pacman installed size" 16384 "$(pikvm_parse_sizes "Installed Size" <"$AU_FIXTURES/output/pacman-si.txt")"

# APKINDEX built at test time: new musl 1 MiB / 2 MiB installed, old 1.5 MiB
aroot="$work/aroot"
mkdir -p "$aroot/var/cache/apk" "$aroot/lib/apk/db" "$work/apkidx"
printf 'P:musl\nV:1.2.5-r10\nS:1048576\nI:2097152\n\nP:libfoo\nV:2.1.0-r0\nS:102400\nI:204800\n\n' >"$work/apkidx/APKINDEX"
(cd "$work/apkidx" && tar -czf "$aroot/var/cache/apk/APKINDEX.12345678.tar.gz" APKINDEX)
printf 'P:musl\nV:1.2.5-r9\nI:1572864\n\nP:oldlib\nV:0.9-r3\nI:102400\n\n' >"$aroot/lib/apk/db/installed"
printf 'upgrade\tmusl\t1.2.5-r9\t1.2.5-r10\ninstall\tlibfoo\t-\t2.1.0-r0\nremove\toldlib\t0.9-r3\t-\n' >"$work/aplan"
assert_eq "apk index estimate" "1124 612" "$(AU_ROOT="$aroot" alpine_space_estimate "$work/aplan")"
printf 'upgrade\tbusybox\t1\t2\n' >"$work/aplan-missing"
assert_eq "apk index missing package" "fail" \
    "$(AU_ROOT="$aroot" alpine_space_estimate "$work/aplan-missing" >/dev/null && echo ok || echo fail)"

# Requirements on one filesystem are summed
space_need_reset
space_need / 100 "a"
space_need / 200 "b"
sum_out=$(space_evaluate)
assert_contains "space summed per filesystem" "$sum_out" "needs 1 MB (a, b)"
space_need_reset
space_need / 999999999999 "huge"
assert_eq "space shortage fails" 1 "$(space_evaluate >/dev/null; echo $?)"
# Room a run can make first counts when the filesystem is short without it
sp_free=$(df -Pk / | awk 'NR == 2 { print $4 }')
space_need_reset
space_need / "$((sp_free + 512000))" "downloads"
space_credit / 2048000 "the previous kernel sets older than the newest"
sum_out=$(space_evaluate)
assert_eq "space credit: enough with it" 0 $?
assert_contains "space credit: said" "$sum_out" "MB without the previous kernel sets older than the newest: a run removes them as far as needed, before the upgrade"
assert_eq "space credit: what the run has to make free" "$((sp_free + 512000))" "$(cut -f 2 "$AU_TMP/space-reclaim")"
space_need_reset
assert_eq "space credit: forgotten with the needs" no "$([ -e "$AU_TMP/space-reclaim" ] && echo yes || echo no)"
space_need / "$((sp_free + 4096000))" "downloads"
space_credit / 1024 "the previous kernel sets older than the newest"
sum_out=$(space_evaluate)
assert_eq "space credit: short all the same" 1 $?
assert_contains "space credit: short, said with it" "$sum_out" "MB without the previous kernel sets older than the newest"
assert_eq "space credit: nothing to make free then" no "$([ -e "$AU_TMP/space-reclaim" ] && echo yes || echo no)"
space_need_reset

# ---- kernel verification ----
kroot="$work/kroot"
kmd="$kroot/lib/modules/6.12.57"
mkdir -p "$kmd" "$kroot/proc" "$kroot/boot"
cat >"$kmd/modules.dep" <<'DEP'
kernel/fs/ext4/ext4.ko.zst: kernel/fs/jbd2/jbd2.ko.zst kernel/fs/mbcache.ko.zst
kernel/fs/jbd2/jbd2.ko.zst:
kernel/fs/mbcache.ko.zst:
kernel/drivers/md/dm-mod.ko.zst:
kernel/drivers/ata/ahci.ko.zst: kernel/drivers/ata/libahci.ko.zst kernel/drivers/ata/libata.ko.zst
kernel/drivers/ata/libahci.ko.zst: kernel/drivers/ata/libata.ko.zst
kernel/drivers/ata/libata.ko.zst:
kernel/net/usb-thing.ko.zst:
DEP
printf 'kernel/drivers/scsi/sd_mod.ko\nkernel/drivers/nvme/host/nvme.ko\n' >"$kmd/modules.builtin"

assert_eq "kmod_name" "dm_mod usb_thing ext4" "$(kmod_name kernel/drivers/md/dm-mod.ko.zst usb-thing.ko ext4 | words_line)"
assert_eq "kmod_resolve deps, builtin, missing" \
    "kernel/fs/ext4/ext4.ko.zst kernel/fs/jbd2/jbd2.ko.zst kernel/fs/mbcache.ko.zst BUILTIN sd_mod MISSING zfs kernel/drivers/ata/ahci.ko.zst kernel/drivers/ata/libahci.ko.zst kernel/drivers/ata/libata.ko.zst" \
    "$(AU_ROOT="$kroot" kmod_resolve 6.12.57 ext4 sd_mod zfs ahci | words_line)"

# A sysfs tree: sda2 on an AHCI disk, LVM dm-0 on top of it
ksys="$kroot/sys"
kdisk="$ksys/devices/pci0000:00/0000:00:17.0/ata1/host0/target0:0:0/0:0:0:0"
mkdir -p "$kdisk/block/sda/sda2" "$ksys/class/block" "$ksys/bus/pci/drivers/ahci" \
    "$ksys/bus/scsi/drivers/sd" "$ksys/module/ahci" "$ksys/module/sd_mod" "$ksys/devices/virtual/block/dm-0/slaves/sda2" \
    "$ksys/devices/virtual/block/dm-0/dm"
: >"$kdisk/block/sda/sda2/partition"
ln -s "$kdisk" "$kdisk/block/sda/device"
ln -s "$ksys/bus/pci/drivers/ahci" "$ksys/devices/pci0000:00/0000:00:17.0/driver"
ln -s "$ksys/module/ahci" "$ksys/bus/pci/drivers/ahci/module"
ln -s "$ksys/bus/scsi/drivers/sd" "$kdisk/driver"
ln -s "$ksys/module/sd_mod" "$ksys/bus/scsi/drivers/sd/module"
ln -s "$kdisk/block/sda" "$ksys/class/block/sda"
ln -s "$kdisk/block/sda/sda2" "$ksys/class/block/sda2"
ln -s "$ksys/devices/virtual/block/dm-0" "$ksys/class/block/dm-0"
echo "LVM-abcdef" >"$ksys/devices/virtual/block/dm-0/dm/uuid"

assert_eq "blk_walk lvm on partition" "dm-0 sda2 sda" "$(AU_ROOT="$kroot" blk_walk dm-0 | words_line)"
assert_eq "blk_modules dm" "dm_mod" "$(AU_ROOT="$kroot" blk_modules dm-0 | words_line)"
assert_eq "blk_modules disk driver chain" "sd_mod ahci" "$(AU_ROOT="$kroot" blk_modules sda | words_line)"
assert_eq "fs_modules vfat" "vfat nls_cp437 nls_utf8" "$(fs_modules vfat rw,codepage=437,iocharset=utf8 | words_line)"
assert_eq "initramfs magic gzip" gzip "$(initramfs_magic "$AU_FIXTURES/output/initrd-sample.gz")"

# Verification: root needs ext4 + dm_mod + ahci; ahci is not in the initrd
cp "$AU_FIXTURES/output/initrd-sample.gz" "$kroot/boot/initrd.img-6.12.57"
printf 'kernel\n' >"$kroot/boot/vmlinuz-6.12.57"
printf 'dm_mod 1 0 - Live\next4 1 0 - Live\nusb_thing 1 0 - Live\n' >"$kroot/proc/modules"

# kverify - kernel_verify on the fixture with the Debian backend functions
kverify() {
    (
        AU_ROOT="$kroot"
        AU_BACKEND=debian
        AU_BACKEND_PREFIXES=debian
        AU_TEST_REQUIRED_MODULES="ext4 dm_mod ahci"
        AU_TEST_NO_LSINITRAMFS=1
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        INITRAMFS_FIX=no
        CRITICAL_MODULES=${KCRIT:-}
        kernel_verify 6.12.57 "${KFIX:-0}"
        echo "rc=$?"
    )
}

# The type the initramfs mounts / with (what blkid says of the device):
# an ext4 without a journal is "ext2"; the kernel must serve that from the
# initramfs, or rootfstype= says what to take
mkdir -p "$work/kibin"
cat >"$work/kibin/blkid" <<'STUB'
#!/bin/sh
echo "$1: UUID=\"9c12\" TYPE=\"${KI_TYPE:-ext4}\""
STUB
chmod +x "$work/kibin/blkid"
printf '/dev/xvda2 / ext4 rw,relatime 0 0\n' >"$kroot/proc/mounts"
# kinit TYPE ALIAS [CMDLINE] - kverify with blkid saying TYPE, fs-TYPE an
# alias of ALIAS, the command line CMDLINE
kinit() {
    printf 'alias fs-%s %s\n' "$1" "$2" >"$kmd/modules.alias"
    printf '%s\n' "${3:-root=/dev/xvda2 modules=ext4}" >"$kroot/proc/cmdline"
    KI_TYPE=$1 PATH="$work/kibin:$PATH" kverify
}
assert_not_contains "init root type: the same, nothing said" "$(kinit ext4 ext4)" "initramfs mounts / as"

# Reading the initramfs needs cpio
if have cpio; then
    assert_contains "init root type: ext2 served by ext4 in the initramfs" "$(kinit ext2 ext4)" "the initramfs mounts / as ext2 (what blkid says of /dev/xvda2, mounted as ext4 now): served by ext4 in the initramfs"
    kout=$(kinit ext2 ext2)
    assert_contains "init root type: ext2 nowhere" "$kout" "[FAIL] 6.12.57: / would not mount at boot (the initramfs takes it as ext2: blkid of /dev/xvda2); fix: add rootfstype=ext4 to its command line, or tune2fs -j /dev/xvda2"
    assert_contains "init root type: no boot" "$kout" "rc=1"
    # A grub.cfg written by hand: a run that reboots adds it to its linux
    # lines (the file saved first); then the next boot has it
    mkdir -p "$kroot/boot/grub"
    printf 'menuentry "alpine" {\n    linux /boot/vmlinuz-virt modules=ext4 console=hvc0 root=/dev/xvda2\n    initrd /boot/initramfs-virt\n}\n' >"$kroot/boot/grub/grub.cfg"
    assert_contains "init root type: a run adds it" "$(kinit ext2 ext2)" "fix: a run that reboots adds rootfstype=ext4 to /boot/grub/grub.cfg, or tune2fs -j /dev/xvda2"
    kout=$(KFIX=1 kinit ext2 ext2)
    assert_contains "init root type: added" "$kout" "[warn] 6.12.57: / would not have been mounted at boot as ext2 (blkid of /dev/xvda2): rootfstype=ext4 added to /boot/grub/grub.cfg"
    assert_not_contains "init root type: no failure of it then" "$kout" "would not mount at boot"
    assert_eq "init root type: the linux line" "    linux /boot/vmlinuz-virt modules=ext4 console=hvc0 root=/dev/xvda2 rootfstype=ext4" "$(grep linux "$kroot/boot/grub/grub.cfg")"
    assert_not_contains "init root type: the next boot has it" "$(kinit ext2 ext2)" "initramfs takes it as"
    rm -rf "$kroot/boot/grub"
fi

assert_not_contains "init root type: rootfstype= decides" "$(kinit ext2 ext2 'root=/dev/xvda2 rootfstype=ext4')" "initramfs mounts / as"
rm -f "$kmd/modules.alias" "$kroot/proc/cmdline" "$kroot/proc/mounts"

# Why an initramfs could not be listed
printf 'not an image' >"$work/initrd-bad"
printf '\050\265\057\375rest' >"$work/initrd-zst"
assert_eq "initramfs why missing" missing "$(initramfs_why "$work/no-such-initrd")"
assert_eq "initramfs why unknown" "unknown format" "$(initramfs_why "$work/initrd-bad")"
assert_eq "initramfs why no zstd" "zstd image, zstd is not installed" "$(
    # shellcheck disable=SC2317,SC2329
    have() {
        [ "$1" != zstd ] && command -v "$1" >/dev/null 2>&1
    }
    initramfs_why "$work/initrd-zst"
)"
echo x | gzip >"$work/initrd-gz"
assert_eq "initramfs why no lister" "listing it needs cpio, bsdtar or lsinitcpio" "$(
    # shellcheck disable=SC2317,SC2329
    have() {
        case "$1" in
        cpio | bsdtar) return 1 ;;
        esac
        command -v "$1" >/dev/null 2>&1
    }
    initramfs_why "$work/initrd-gz"
)"

# Arch has no cpio in its base: bsdtar lists the image
assert_eq "initramfs list bsdtar" "usr/lib/modules/6.12/kernel/fs/ext4/ext4.ko.zst" "$(
    # shellcheck disable=SC2317,SC2329
    have() {
        case "$1" in
        cpio | lsinitramfs | lsinitcpio) return 1 ;;
        esac
        return 0
    }
    # shellcheck disable=SC2317,SC2329
    bsdtar() {
        echo "usr/lib/modules/6.12/kernel/fs/ext4/ext4.ko.zst"
    }
    initramfs_list "$work/initrd-zst"
)"
rm -f "$work/initrd-bad" "$work/initrd-zst" "$work/initrd-gz"

# kverify_req - kverify with AU_TEST_REQUIRED_MODULES from the caller
kverify_req() {
    (
        AU_ROOT="$kroot"
        AU_BACKEND=debian
        AU_BACKEND_PREFIXES=debian
        AU_TEST_NO_LSINITRAMFS=1
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        INITRAMFS_FIX=no
        CRITICAL_MODULES=""
        kernel_verify 6.12.57 0
    )
}

kout=$(kverify)
assert_contains "verify modules available" "$kout" "[ok]   6.12.57: root filesystem modules available: ext4 dm_mod ahci"
assert_contains "verify critical ok" "$kout" "[ok]   6.12.57: critical modules available: dm_mod"
assert_eq "debian kernel target from images" "6.12.57" "$(AU_ROOT="$kroot" debian_kernel_target)"
: >"$kroot/boot/vmlinuz-6.12.57.unpacked"
assert_eq "debian kernel target ignores image copies" "6.12.57" "$(AU_ROOT="$kroot" debian_kernel_target)"
rm -f "$kroot/boot/vmlinuz-6.12.57.unpacked"

if have cpio; then
    assert_contains "verify initramfs lacks ahci" "$kout" "initramfs /boot/initrd.img-6.12.57 lacks: ahci libahci libata"
    assert_contains "verify fails" "$kout" "rc=1"
else
    echo "(cpio not installed, initramfs listing tests skipped)"
fi

# A driver compiled into the running kernel without a modules.builtin
# entry (the PCIe port driver) is not missing; a loaded one is
mkdir -p "$ksys/module/pcieportdrv" "$ksys/module/gone_mod"
: >"$ksys/module/gone_mod/initstate"
kout=$(AU_TEST_REQUIRED_MODULES="ext4 pcieportdrv" kverify_req)
assert_contains "verify built-in driver ok" "$kout" "[ok]   6.12.57: root filesystem modules available: ext4 pcieportdrv"
kout=$(AU_TEST_REQUIRED_MODULES="ext4 gone_mod" kverify_req)
assert_contains "verify loaded module missing" "$kout" "root filesystem do not exist: gone_mod"
rm -rf "$ksys/module/pcieportdrv" "$ksys/module/gone_mod"

# A module named in CRITICAL_MODULES blocks also when it is not loaded
kout=$(KCRIT=nvme_tcp kverify)
assert_contains "verify named critical module missing" "$kout" "[FAIL] 6.12.57: critical modules are missing: nvme_tcp"

printf 'zfs 1 0 - Live\n' >>"$kroot/proc/modules"
kout=$(kverify)
assert_contains "verify critical module missing" "$kout" "[FAIL] 6.12.57: critical modules are missing: zfs"

rm -f "$kroot/boot/vmlinuz-6.12.57"
assert_contains "verify kernel image missing" "$(kverify)" "kernel image /boot/vmlinuz-6.12.57 missing or empty"
assert_contains "verify unknown kernel" "$(AU_ROOT="$kroot" AU_CHECK_FAILS=0 kernel_verify 9.9.9 0)" "9.9.9: no modules.dep for this kernel"

# Alpine: the next initramfs keeps the features (their programs) the
# current one has, and the features named in INITRAMFS_EXTRA_MODULES
if have cpio; then
    froot="$work/froot"
    rm -rf "$froot"
    mkdir -p "$froot/etc/mkinitfs/features.d" "$froot/boot" "$work/finit/sbin" "$work/finit/etc"
    printf '/sbin/lvm\n/etc/lvm/lvm.conf\n' >"$froot/etc/mkinitfs/features.d/lvm.files"
    printf 'kernel/drivers/md/dm-mod.ko*\n' >"$froot/etc/mkinitfs/features.d/lvm.modules"
    printf '/sbin/cryptsetup\n' >"$froot/etc/mkinitfs/features.d/cryptsetup.files"
    printf '/sbin/bootchartd\n' >"$froot/etc/mkinitfs/features.d/bootchart.files"
    printf '/etc/modprobe.d/*.conf\n' >"$froot/etc/mkinitfs/features.d/base.files"
    printf 'features="base squashfs"\n' >"$froot/etc/mkinitfs/mkinitfs.conf"
    : >"$work/finit/sbin/lvm"
    : >"$work/finit/sbin/bootchartd"
    : >"$work/finit/init"
    (cd "$work/finit" && find . | cpio -o -H newc 2>/dev/null | gzip) >"$froot/boot/initramfs-lts"

    # fcheck FIX - the features check on the fixture
    fcheck() {
        (
            AU_ROOT="$froot"
            AU_CHECK_FAILS=0
            AU_CHECK_WARNS=0
            AU_TEST_NO_LSINITRAMFS=1

            # shellcheck disable=SC2317,SC2329
            alpine_initramfs_file() {
                printf '%s\n' "$froot/boot/initramfs-lts"
            }
            alpine_initramfs_features_check "$1"
        )
    }

    fout=$(INITRAMFS_EXTRA_MODULES="" INITRAMFS_FIX=yes fcheck 0)
    assert_contains "features lvm would be lost" "$fout" "[warn] the next initramfs would lack: lvm ("
    assert_eq "features check changes nothing" 'features="base squashfs"' "$(cat "$froot/etc/mkinitfs/mkinitfs.conf")"
    fout=$(INITRAMFS_EXTRA_MODULES="cryptsetup" INITRAMFS_FIX=no fcheck 1)
    assert_contains "features extra wanted" "$fout" "would lack: lvm cryptsetup"
    fout=$(INITRAMFS_EXTRA_MODULES="" INITRAMFS_FIX=yes fcheck 1)
    assert_contains "features fixed" "$fout" "added to the mkinitfs features (the current initramfs has them): lvm"
    assert_eq "features fixed conf" 'features="base squashfs lvm"' "$(cat "$froot/etc/mkinitfs/mkinitfs.conf")"
    fout=$(INITRAMFS_EXTRA_MODULES="" INITRAMFS_FIX=yes fcheck 0)
    assert_contains "features kept" "$fout" "[ok]   mkinitfs features keep: lvm"

    # The programs come from this system (lvm2) and must be in the initramfs
    assert_contains "feature program not installed" "$fout" "[FAIL] mkinitfs feature lvm is needed and needs /sbin/lvm, not installed here, apk add lvm2"
    mkdir -p "$froot/sbin"
    : >"$froot/sbin/lvm"
    fout=$(INITRAMFS_EXTRA_MODULES="" INITRAMFS_FIX=yes fcheck 0)
    assert_not_contains "feature program installed" "$fout" "[FAIL]"
    mv "$work/finit/sbin/lvm" "$work/lvm.keep"
    (cd "$work/finit" && find . | cpio -o -H newc 2>/dev/null | gzip) >"$froot/boot/initramfs-lts"
    fout=$(INITRAMFS_EXTRA_MODULES="" INITRAMFS_FIX=yes fcheck 0)
    assert_contains "initramfs without configured feature programs" "$fout" "[warn] /boot/initramfs-lts lacks the lvm programs: lvm (built before they were installed?)"
    assert_not_contains "configured feature not failed" "$fout" "[FAIL]"

    # A feature that is only configured (the default raid) without its
    # programs installed is no problem; one in INITRAMFS_EXTRA_MODULES is
    printf '/sbin/mdadm\n' >"$froot/etc/mkinitfs/features.d/raid.files"
    printf 'features="base squashfs lvm raid"\n' >"$froot/etc/mkinitfs/mkinitfs.conf"
    fout=$(INITRAMFS_EXTRA_MODULES="" INITRAMFS_FIX=yes fcheck 0)
    assert_not_contains "configured raid without mdadm" "$fout" "mdadm"
    fout=$(INITRAMFS_EXTRA_MODULES="raid" INITRAMFS_FIX=yes fcheck 0)
    assert_contains "needed raid without mdadm" "$fout" "[FAIL] mkinitfs feature raid is needed and needs /sbin/mdadm"
    fout=$(AU_ROOT="$froot" AU_CHECK_FAILS=0 alpine_initramfs_programs_verify "$froot/boot/initramfs-lts"; echo "rc=$?")
    assert_not_contains "new initramfs raid without mdadm" "$fout" "mdadm"
    fout=$(AU_ROOT="$froot" AU_CHECK_FAILS=0 alpine_initramfs_programs_verify "$froot/boot/initramfs-lts"; echo "rc=$?")
    assert_contains "new initramfs without feature programs" "$fout" "the new initramfs lacks the lvm programs: lvm"
    assert_contains "new initramfs rejected" "$fout" "rc=1"
    mkdir -p "$work/finit/usr/sbin"
    mv "$work/lvm.keep" "$work/finit/usr/sbin/lvm"
    (cd "$work/finit" && find . | cpio -o -H newc 2>/dev/null | gzip) >"$froot/boot/initramfs-lts"
    fout=$(AU_ROOT="$froot" AU_CHECK_FAILS=0 alpine_initramfs_programs_verify "$froot/boot/initramfs-lts"; echo "rc=$?")
    assert_eq "new initramfs with usr/sbin/lvm" "rc=0" "$fout"
    assert_eq "feature name" 0 "$(AU_ROOT="$froot" alpine_is_feature lvm; echo $?)"
    assert_eq "not a feature" 1 "$(AU_ROOT="$froot" alpine_is_feature dm_mod; echo $?)"
fi

# Diskless next boot: committed world, lvm2 for active LVM volumes, and
# every installed package installable offline. The fixture is a host that
# was installed from a 3.20 stick and upgraded since: by apk's rules a
# package needs no file (installed size 0), or its file in a repository on
# the media (.boot_repository, apk never caches those), or in the apk cache
nroot="$work/nroot"
rm -rf "$nroot" "$work/nbin"
mkdir -p "$nroot/sys/class/block/dm-0/dm" "$nroot/sys/class/block/dm-1/dm" "$nroot/etc/apk/cache" \
    "$nroot/lib/apk/db" "$nroot/media/sda1/apks/x86_64" "$work/nbin"
echo "LVM-abc" >"$nroot/sys/class/block/dm-0/dm/uuid"
echo "vg0-domu1" >"$nroot/sys/class/block/dm-0/dm/name"
echo "CRYPT-LUKS2-x" >"$nroot/sys/class/block/dm-1/dm/uuid"
cat >"$nroot/lib/apk/db/installed" <<'DBEOF'
C:Q1aaaa=
P:alpine-base
V:3.24.4-r0
A:x86_64
S:1500
I:0
T:Meta package for minimal alpine base
D:alpine-baselayout busybox

C:Q1bbbb=
P:bridge
V:1.5-r5
A:x86_64
S:2000
I:4096
T:Scripts for configuring network bridge interfaces
F:etc/network/if-pre-up.d
R:bridge

C:Q1cccc=
P:musl
V:1.2.5-r10
A:x86_64
S:400000
I:650000
T:the musl c library

C:Q1dddd=
P:lvm2
V:2.03.30-r0
A:x86_64
S:700000
I:1500000
T:Logical Volume Manager 2 utilities
DBEOF
: >"$nroot/media/sda1/apks/.boot_repository"
: >"$nroot/media/sda1/apks/x86_64/alpine-base-3.20.2-r0.apk"
: >"$nroot/media/sda1/apks/x86_64/bridge-1.5-r5.apk"
: >"$nroot/media/sda1/apks/x86_64/lvm2-2.03.23-r0.apk"
: >"$nroot/etc/apk/cache/musl-1.2.5-r10.abcd1234.apk"
printf '#/media/sda1/apks\nhttp://dl-cdn.alpinelinux.org/alpine/v3.24/main\n' >"$nroot/etc/apk/repositories"
ln -sf "$AU_FIXTURES/bin/alpine/lbu" "$work/nbin/lbu"

# The apk stub: "cache download" fetches lvm2 like the real one would
# shellcheck disable=SC2016
printf '#!/bin/sh\nif [ "$1" = cache ]; then : >"%s/etc/apk/cache/lvm2-2.03.30-r0.ef567890.apk"; fi\n' "$nroot" >"$work/nbin/apk"
chmod 755 "$work/nbin/apk"

# nboot - the next boot check on the fixture, the media taken as writable
nboot() {
    (
        AU_ROOT="$nroot"
        AU_MODE=${NBOOT_MODE:-check}
        AU_DRY_RUN=${NBOOT_DRY:-0}
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        AU_LOG_FILE=/dev/null
        PATH="$work/nbin:$PATH"

        # shellcheck disable=SC2317,SC2329
        alpine_diskless_media_rw() {
            return 0
        }

        check_diskless_next_boot
    )
}

nout=$(AU_LBU_STATUS="U etc/apk/world
" nboot)
assert_contains "next boot world uncommitted" "$nout" "[warn] /etc/apk/world has uncommitted changes"

# The services of the runlevels: lbu saves only symbolic links of
# /etc/init.d. A script put there by hand has to be named to it, or the
# next boot has the runlevel link and no script (st001 lost
# xen-vif-reattach and autoupgrade-xen that way)
assert_not_contains "next boot services: nothing to say without runlevels" "$nout" "services"
mkdir -p "$nroot/etc/runlevels/default" "$nroot/etc/runlevels/boot" "$nroot/etc/init.d" "$nroot/lib/apk/db"

for nb_svc in sshd byhand kept linked gone; do
    ln -sf "/etc/init.d/$nb_svc" "$nroot/etc/runlevels/default/$nb_svc"
done

ln -sf /etc/init.d/gone "$nroot/etc/runlevels/boot/gone"
printf '#!/sbin/openrc-run\n' >"$nroot/etc/init.d/sshd"
printf '#!/sbin/openrc-run\n' >"$nroot/etc/init.d/byhand"
printf '#!/sbin/openrc-run\n' >"$nroot/etc/init.d/kept"
ln -sf /usr/local/share/linked.initd "$nroot/etc/init.d/linked"
cp "$nroot/lib/apk/db/installed" "$work/nb-installed.keep"
printf 'P:openssh-server-common-openrc\nV:10.3\nF:etc/init.d\nR:sshd\nZ:Q1x=\nF:etc/conf.d\nR:byhand\n\n' >>"$nroot/lib/apk/db/installed"
nsvc=$(AU_LBU_INCLUDED="usr/local/sbin/x
etc/init.d/kept
" nboot)
assert_contains "next boot services: a script the next boot loses" "$nsvc" "[warn] services the next boot will not have: byhand: their scripts in /etc/init.d come from no package and are not named to lbu"
assert_contains "next boot services: what to do" "$nsvc" "lbu include /etc/init.d/NAME for each, then lbu commit"
assert_contains "next boot services: a link that points at nothing, once" "$nsvc" "[warn] services of a runlevel without their script in /etc/init.d: gone: they did not start at this boot"
assert_not_contains "next boot services: a package's script comes back by itself" "$nsvc" "sshd"
assert_not_contains "next boot services: one named to lbu is saved" "$(printf '%s\n' "$nsvc" | grep 'will not have')" "kept"
assert_not_contains "next boot services: a symbolic link is saved" "$nsvc" "linked"
rm -rf "$nroot/etc/runlevels" "$nroot/etc/init.d"
cp "$work/nb-installed.keep" "$nroot/lib/apk/db/installed"
assert_contains "next boot lvm2 missing" "$nout" "[FAIL] 1 LVM volume(s) active but lvm2 is not installed"
assert_contains "next boot package missing" "$nout" "[warn] 1 installed package(s) the next boot cannot install offline (not in the apk cache, not in a repository on the boot media): lvm2-2.03.30-r0"
assert_not_contains "next boot metapackage needs no file" "$nout" "alpine-base"
assert_not_contains "next boot package on the media" "$nout" "bridge"
nout=$(NBOOT_MODE=run NBOOT_DRY=1 nboot)
assert_contains "next boot dry run no download" "$nout" "1 installed package(s) the next boot cannot install offline"
mkdir -p "$nroot/sbin"
: >"$nroot/sbin/lvm"
nout=$(NBOOT_MODE=run nboot)
assert_eq "next boot run completes the cache" "  [ok]   lvm2 installed for 1 active LVM volume(s)
  [ok]   next boot installs all 4 packages offline: 2 from the apk cache, 1 from the boot media's repository, 1 without files" "$nout"

# A repository on a local path counts when it is listed, too
rm -f "$nroot/media/sda1/apks/.boot_repository"
nout=$(nboot)
assert_contains "next boot unlisted media repository" "$nout" "cannot install offline (not in the apk cache, not in a repository on the boot media): bridge-1.5-r5"
printf '/media/sda1/apks\n' >"$nroot/etc/apk/repositories"
nout=$(nboot)
assert_contains "next boot listed media repository" "$nout" "next boot installs all 4 packages offline"

# Diskless: the kernel is not a package on the host, so apk upgrade never
# lists it. The plan gets a "kernel" line when the repositories have a
# newer linux-<flavor> than the set on the boot media (apk policy output as
# apk 3 prints it; versions of tagged repositories do not count)
kproot="$work/kproot"
rm -rf "$kproot" "$work/kpbin"
mkdir -p "$kproot/lib/modules/6.18.63-0-lts" "$kproot/media/sda1/boot" "$work/kpbin"
: >"$kproot/lib/modules/6.18.63-0-lts/modules.dep"
cat >"$work/kpbin/apk" <<'APKEOF'
#!/bin/sh
# Test stub for apk: policy from $AU_TEST_POLICY, version -t compares
case "$1" in
policy)

    if [ "$2" != nosuch-lts ]; then
        cat "$AU_TEST_POLICY"
    fi
    ;;
version)
    awk -v a="$3" -v b="$4" 'BEGIN {
        na = split(a, x, /[.-]r?/)
        nb = split(b, y, /[.-]r?/)
        for (i = 1; i <= (na > nb ? na : nb); i++) {
            if (x[i] + 0 < y[i] + 0) { print "<"; exit }
            if (x[i] + 0 > y[i] + 0) { print ">"; exit }
        }
        print "="
    }'
    ;;
esac
APKEOF
chmod 755 "$work/kpbin/apk"
cat >"$work/policy-newer" <<'POLEOF'
linux-lts policy:
  6.6.31-r0:
    /media/sda1/apks
  6.18.64-r0:
    http://dl-cdn.alpinelinux.org/alpine/v3.24/main
  6.19.2-r0:
    @edge http://dl-cdn.alpinelinux.org/alpine/edge/main
POLEOF
sed 's/6\.18\.64-r0/6.18.63-r0/' "$work/policy-newer" >"$work/policy-same"

# kpending - the kernel line for an empty or given package plan
kpending() {
    (
        AU_ROOT="$kproot"
        AU_ALPINE_MEDIA=sda1
        AU_BACKEND=alpine-diskless
        AU_BACKEND_PREFIXES="alpine_diskless alpine"
        AU_TEST_UNAME_R=6.18.63-0-lts
        AU_LOG_FILE=/dev/null
        DISKLESS_KERNEL=${KP_KERNEL:-yes}
        DISKLESS_MODULE_PKGS=${KP_MODS:-}
        PATH="$work/kpbin:$PATH"
        export AU_TEST_POLICY
        printf '%b' "${KP_PLAN:-}" >"$AU_TMP/kp-plan"
        alpine_diskless_kernel_pending "$AU_TMP/kp-plan"
    )
}

assert_eq "kernel pkgver of a release" "6.18.63-r0" "$(AU_TEST_UNAME_R=6.18.63-0-lts alpine_kernel_pkgver 6.18.63-0-lts)"
assert_eq "newest untagged version" "6.18.64-r0" "$(PATH="$work/kpbin:$PATH" AU_TEST_POLICY="$work/policy-newer" alpine_pkg_available linux-lts)"
assert_eq "diskless kernel pending" "kernel${AU_TAB}linux-lts${AU_TAB}6.18.63-r0${AU_TAB}6.18.64-r0" "$(AU_TEST_POLICY="$work/policy-newer" kpending)"
assert_eq "diskless kernel current" "" "$(AU_TEST_POLICY="$work/policy-same" kpending)"
assert_eq "diskless kernel off" "" "$(KP_KERNEL=no AU_TEST_POLICY="$work/policy-newer" kpending)"
assert_eq "diskless kernel already a package change" "" \
    "$(KP_PLAN='upgrade\tlinux-lts\t6.18.63-r0\t6.18.64-r0\n' AU_TEST_POLICY="$work/policy-newer" kpending)"

# A set written by autoupgrade: its release counts, not the running kernel
printf 'release=6.18.64-0-lts\nverified=yes\n' >"$kproot/media/sda1/boot/autoupgrade-set.info"
assert_eq "diskless kernel set already newer" "" "$(AU_TEST_POLICY="$work/policy-newer" kpending)"
# A set newer than the repositories is not built back to the older one
assert_eq "diskless modules: never back to an older kernel" "" "$(KP_MODS=zfs-lts AU_TEST_POLICY="$work/policy-same" kpending)"
rm -f "$kproot/media/sda1/boot/autoupgrade-set.info"

# The same kernel: a set built without a package of DISKLESS_MODULE_PKGS is
# built again. A set records what it was built with
kp_same="kernel${AU_TAB}linux-lts${AU_TAB}6.18.63-r0${AU_TAB}6.18.63-r0"
kp_info="$kproot/media/sda1/boot/autoupgrade-set.info"
printf 'release=6.18.63-0-lts\nverified=yes\nmodules=xtables-addons-lts\n' >"$kp_info"
assert_eq "diskless modules: a set without zfs-lts" "$kp_same" "$(KP_MODS=zfs-lts AU_TEST_POLICY="$work/policy-same" kpending)"
assert_eq "diskless modules: what it lacks" "zfs-lts" "$(cat "$AU_TMP/kernel-modules-missing")"
assert_eq "diskless modules: none asked for" "" "$(AU_TEST_POLICY="$work/policy-same" kpending)"
assert_eq "diskless modules: the missing list goes with it" no "$([ -e "$AU_TMP/kernel-modules-missing" ] && echo yes || echo no)"
printf 'release=6.18.63-0-lts\nverified=yes\nmodules=xtables-addons-lts zfs-lts\n' >"$kp_info"
assert_eq "diskless modules: a set with it" "" "$(KP_MODS=zfs-lts AU_TEST_POLICY="$work/policy-same" kpending)"
# Without a record: the module of a known package in the running kernel
rm -f "$kp_info"
assert_eq "diskless modules: no record, no zfs module" "$kp_same" "$(KP_MODS=zfs-lts AU_TEST_POLICY="$work/policy-same" kpending)"
mkdir -p "$kproot/lib/modules/6.18.63-0-lts/extra/zfs"
: >"$kproot/lib/modules/6.18.63-0-lts/extra/zfs/zfs.ko.gz"
assert_eq "diskless modules: no record, the zfs module there" "" "$(KP_MODS=zfs-lts AU_TEST_POLICY="$work/policy-same" kpending)"
# An unknown package without a record: one build records it
assert_eq "diskless modules: no record, an unknown package" "$kp_same" "$(KP_MODS="zfs-lts rtl8821ce-lts" AU_TEST_POLICY="$work/policy-same" kpending)"
assert_eq "diskless modules: only what lacks" "rtl8821ce-lts" "$(cat "$AU_TMP/kernel-modules-missing")"
# A package no repository has: left out and said, no build for it
assert_eq "diskless modules: a package no repository has" "" "$(KP_MODS=nosuch-lts AU_TEST_POLICY="$work/policy-same" kpending)"
assert_eq "diskless modules: noted" "nosuch-lts" "$(cat "$AU_TMP/kernel-modules-unknown")"
# A newer kernel: the usual line (the build takes the packages anyway)
rm -rf "$kproot/lib/modules/6.18.63-0-lts/extra"
assert_eq "diskless modules: with a newer kernel, the newer line" "kernel${AU_TAB}linux-lts${AU_TAB}6.18.63-r0${AU_TAB}6.18.64-r0" \
    "$(KP_MODS=zfs-lts AU_TEST_POLICY="$work/policy-newer" kpending)"

# The line makes it a kernel change, and is no package for apk upgrade
printf 'kernel\tlinux-lts\t6.18.63-r0\t6.18.64-r0\n' >"$AU_TMP/plan"
kout=$(
    AU_BACKEND=alpine-diskless
    AU_BACKEND_PREFIXES="alpine_diskless alpine"
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    plan_classify "$AU_TMP/plan"
    plan_report
    echo "count=$AU_PLAN_COUNT kernel=$AU_PLAN_KERNEL"
)
assert_contains "diskless kernel line classified" "$kout" "count=1 kernel=1"
assert_contains "diskless kernel line reported" "$kout" "a newer kernel is available: a run builds a new kernel set for the boot media with update-kernel (reboot needed): linux-lts"

# update-kernel's output: everything logged, on a terminal shown without
# progress bars and the harmless depmod complaint about the vmlinuz link
printf 'Installing linux-lts\r[====    ] 10/20  50%%\rdepmod: ERROR: fstatat(3, vmlinuz): No such file or directory\nParallel mksquashfs: Using 4 processors\n' >"$work/uk-out"
: >"$work/uk.log"
uout=$(AU_LOG_FILE="$work/uk.log" alpine_diskless_output 1 <"$work/uk-out")
assert_eq "update-kernel output shown" "         | Installing linux-lts
         | Parallel mksquashfs: Using 4 processors" "$uout"
assert_contains "update-kernel output logged" "$(cat "$work/uk.log")" "depmod: ERROR: fstatat(3, vmlinuz)"
uout=$(AU_LOG_FILE="$work/uk.log" alpine_diskless_output 0 <"$work/uk-out")
assert_eq "update-kernel output not shown" "" "$uout"

# The step that runs, by the program, shown when it changes
mkdir -p "$work/pgbin"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$2" = "$(cat %s)" ]\n' "$work/pg-now" >"$work/pgbin/pgrep"
chmod 755 "$work/pgbin/pgrep"
echo mkinitfs >"$work/pg-now"
assert_eq "kernel step initramfs" "building the initramfs (mkinitfs)" "$(PATH="$work/pgbin:$PATH" alpine_diskless_step)"
echo apk >"$work/pg-now"
assert_eq "kernel step packages" "installing the kernel and firmware packages (apk)" "$(PATH="$work/pgbin:$PATH" alpine_diskless_step)"
(
    PATH="$work/pgbin:$PATH"
    AU_LOG_FILE="$work/uk.log"
    AU_TEST_WATCH_STEP=1
    alpine_diskless_watch 1 >"$work/watch.out" &
    _w=$!
    sleep 2
    # In one step: the watcher reading an emptied file sees another step
    echo mksquashfs >"$work/pg-now.new"
    mv "$work/pg-now.new" "$work/pg-now"
    sleep 2
    kill "$_w"
)
assert_contains "kernel step watched" "$(cat "$work/watch.out")" "kernel set: installing the kernel and firmware packages (apk), 0m0"
assert_contains "kernel step change shown" "$(cat "$work/watch.out")" "kernel set: compressing the modloop (mksquashfs), 0m0"
assert_eq "kernel step shown once each" 2 "$(wc -l <"$work/watch.out" | tr -d ' ')"
# Without a terminal the steps are lines of their own, with the room that
# is left in the staging place; the least room seen is kept
(
    PATH="$work/pgbin:$PATH"
    AU_LOG_FILE="$work/uk.log"
    AU_TMP="$work"
    AU_TEST_WATCH_STEP=1
    alpine_diskless_watch 0 "$work" >"$work/watch0.out" &
    _w=$!
    sleep 2
    kill "$_w"
)
assert_contains "kernel step as a line of its own" "$(cat "$work/watch0.out")" "  [info] kernel set: compressing the modloop (mksquashfs), 0m0"
assert_contains "kernel step with the room left" "$(cat "$work/watch0.out")" " MB free"
assert_eq "kernel staging: least room kept" yes "$([ "$(cat "$work/kernel-staging-low")" -gt 0 ] && echo yes || echo no)"
# A lack of room is told apart from other failures
rm -f "$work/update-kernel.nospace"
printf 'pigz: abort: write error on <stdout> (No space left on device)\n' |
    AU_LOG_FILE="$work/uk.log" AU_TMP="$work" alpine_diskless_output 0
assert_eq "update-kernel output: no room seen" yes "$([ -e "$work/update-kernel.nospace" ] && echo yes || echo no)"

# Room for the build: thirteen times the set, or what the last build took
# (in the info file of the set on the media) and a fifth
mkdir -p "$work/stg/media/usb/boot" "$work/stg/proc" "$work/stg/etc"
dd if=/dev/zero of="$work/stg/media/usb/boot/modloop-lts" bs=1024 count=100 2>/dev/null
stg() {
    (
        AU_ROOT="$work/stg"
        AU_ALPINE_MEDIA=usb
        AU_BACKEND=alpine-diskless
        # shellcheck disable=SC2317,SC2329
        alpine_flavor() { echo lts; }
        "$@"
    )
}
stg_set=$(stg alpine_kernel_set_kb)
assert_eq "staging room: thirteen times the set" "$((stg_set * 13))" "$(stg alpine_diskless_staging_kb)"
printf 'release=6.12.1-0-lts\nverified=yes\nstaging_kb=2000000\n' >"$work/stg/media/usb/boot/autoupgrade-set.info"
assert_eq "staging room: what the last build took" 2400000 "$(stg alpine_diskless_staging_kb)"
# The boot media: vfat has no symbolic links
printf 'tmpfs / tmpfs rw 0 0\n/dev/sdb1 /media/usb vfat ro 0 0\n' >"$work/stg/proc/mounts"
assert_eq "staging: a vfat media cannot hold the build" yes "$(stg alpine_diskless_media_plain && echo yes || echo no)"
printf 'tmpfs / tmpfs rw 0 0\n/dev/sdb1 /media/usb ext4 ro 0 0\n' >"$work/stg/proc/mounts"
assert_eq "staging: an ext4 media can" no "$(stg alpine_diskless_media_plain && echo yes || echo no)"
# auto: RAM when it has room, the media only when it can hold the build
stg_auto() {
    # shellcheck disable=SC2016
    stg_ram=$1 stg_media=$2 stg eval '
        DISKLESS_STAGING=auto
        alpine_diskless_ram_free_kb() { echo "$stg_ram"; }
        space_free_kb() { echo "$stg_media"; }
        alpine_diskless_staging_base'
}
assert_eq "staging auto: RAM with room" "${TMPDIR:-/tmp}" "$(stg_auto 9999999 0)"
assert_eq "staging auto: the media when RAM is short" /media/usb "$(stg_auto 10 9999999)"
assert_eq "staging auto: RAM when the media is short too" "${TMPDIR:-/tmp}" "$(stg_auto 10 2400100)"
printf 'tmpfs / tmpfs rw 0 0\n/dev/sdb1 /media/usb vfat ro 0 0\n' >"$work/stg/proc/mounts"
assert_eq "staging auto: never a vfat media" "${TMPDIR:-/tmp}" "$(stg_auto 10 9999999)"
# A directory of fstab that is not mounted is mounted for the build
printf 'UUID=5F2C-AE8F /media/usb vfat noauto,ro 0 0\n/dev/vg_usb/lv_build /kernel_build ext4 noauto,noatime 0 0\n' >"$work/stg/etc/fstab"
assert_eq "staging on demand: in fstab, not mounted" yes "$(stg alpine_diskless_staging_ondemand /kernel_build && echo yes || echo no)"
assert_eq "staging on demand: not what fstab does not know" no "$(stg alpine_diskless_staging_ondemand /srv/build && echo yes || echo no)"
assert_eq "staging on demand: never the media" no "$(stg alpine_diskless_staging_ondemand /media/usb && echo yes || echo no)"
assert_contains "check: staging mounted for the build" "$(stg eval 'DISKLESS_KERNEL=yes; DISKLESS_STAGING=/kernel_build; AU_LOG_FILE=""; check_diskless_staging')" \
    "kernel set builds in /kernel_build (DISKLESS_STAGING=/kernel_build): not mounted now, it is mounted for the build (as fstab says); about "
assert_contains "check: staging on a vfat media" "$(stg eval 'DISKLESS_KERNEL=yes; DISKLESS_STAGING=media; AU_LOG_FILE=""; check_diskless_staging')" \
    "the boot media is vfat, which has no symbolic links"
printf '/dev/mapper/vg_usb-lv_build /kernel_build ext4 rw 0 0\n' >>"$work/stg/proc/mounts"
assert_eq "staging on demand: not when it is mounted" no "$(stg alpine_diskless_staging_ondemand /kernel_build && echo yes || echo no)"

# A failed simulation names the world entries no repository has
printf 'ERROR: unable to select packages:\n  lvm2-dmeventd (no such package):\n    required by: world[lvm2-dmeventd]\n  foo-1.0:\n    breaks: world[foo<1]\n' >"$AU_TMP/plan-error"
hout=$(AU_BACKEND=alpine-diskless AU_CHECK_FAILS=0 alpine_plan_hint)
assert_eq "plan hint world entry" "  [FAIL] lvm2-dmeventd in /etc/apk/world is in no repository (renamed or dropped in this release?): remove it from /etc/apk/world and lbu commit" "$hout"
rm -f "$AU_TMP/plan-error"
assert_eq "plan hint nothing" "" "$(alpine_plan_hint)"

# ZFS module and tools: a mismatch on the running kernel is how things are
# now (warning), on a new kernel it blocks the reboot
zroot="$work/zroot"
rm -rf "$zroot" "$work/zbin"
mkdir -p "$zroot/lib/modules/6.18.39-0-lts/extra" "$zroot/lib/modules/6.18.64-0-lts/extra" "$work/zbin"
: >"$zroot/lib/modules/6.18.39-0-lts/modules.dep"
: >"$zroot/lib/modules/6.18.64-0-lts/modules.dep"
printf '#!/bin/sh\necho zfs-2.4.4-1\necho zfs-kmod-2.4.3-1\n' >"$work/zbin/zfs"
# shellcheck disable=SC2016
printf '#!/bin/sh\ncase "$3" in *6.18.39*) echo 2.4.3-1 ;; *) echo 2.4.4-1 ;; esac\n' >"$work/zbin/modinfo"
chmod 755 "$work/zbin/zfs" "$work/zbin/modinfo"
echo "extra/zfs.ko.gz" >"$AU_TMP/kv-loaded"

# zcheck KVER - the ZFS check for a kernel on the fixture
zcheck() {
    (
        AU_ROOT="$zroot"
        AU_TEST_UNAME_R=6.18.39-0-lts
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        PATH="$work/zbin:$PATH"
        kernel_verify_zfs "$1"
        echo "rc=$?"
    )
}

zout=$(zcheck 6.18.39-0-lts)
assert_contains "zfs mismatch on the running kernel warns" "$zout" "[warn] 6.18.39-0-lts: the running kernel's zfs module 2.4.3-1 differs from the zfs tools 2.4.4-1"
assert_contains "zfs mismatch on the running kernel passes" "$zout" "rc=0"
printf '#!/bin/sh\necho 2.4.3-1\n' >"$work/zbin/modinfo"
zout=$(zcheck 6.18.64-0-lts)
assert_contains "zfs mismatch on a new kernel fails" "$zout" "[FAIL] 6.18.64-0-lts: zfs module 2.4.3-1 does not match the zfs tools 2.4.4-1"
assert_contains "zfs mismatch on a new kernel blocks" "$zout" "rc=1"

# A set on the media that autoupgrade did not build is verified in place
vroot="$work/vroot"
rm -rf "$vroot"
mkdir -p "$vroot/media/sda1/boot" "$vroot/proc"
printf 'tmpfs / tmpfs rw 0 0\n' >"$vroot/proc/mounts"

# vtarget RC - verify a target that is not running, verify_set gives RC
vtarget() {
    (
        AU_ROOT="$vroot"
        AU_ALPINE_MEDIA=sda1
        AU_TEST_UNAME_R=6.18.39-0-lts
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0

        # shellcheck disable=SC2317,SC2329
        alpine_diskless_verify_set() {
            echo "verify_set $1"
            return "$VT_RC"
        }

        VT_RC=$1
        alpine_diskless_verify_target 6.18.50-0-lts 0
        echo "rc=$?"
    )
}

vout=$(vtarget 0)
assert_contains "foreign set verified in place" "$vout" "verify_set $vroot/media/sda1/boot"
assert_contains "foreign set passed" "$vout" "[ok]   6.18.50-0-lts: the kernel set on the boot media passed verification"
vout=$(vtarget 1)
assert_contains "foreign set failed" "$vout" "[FAIL] 6.18.50-0-lts: the kernel set on the boot media would not boot cleanly (see above)"
assert_contains "foreign set blocks" "$vout" "rc=1"

# ---- restart engine ----
proot="$work/proot"
mkdir -p "$proot/proc/4190100" "$proot/proc/4190200" "$proot/proc/4190300" "$proot/proc/4190400" "$proot/proc/4190500" \
    "$proot/run/systemd/system" "$work/pbin"
ln -s "/usr/sbin/nginx (deleted)" "$proot/proc/4190100/exe"
echo nginx >"$proot/proc/4190100/comm"
echo "0::/system.slice/nginx.service" >"$proot/proc/4190100/cgroup"
ln -s "/usr/bin/qemu-system-x86_64 (deleted)" "$proot/proc/4190200/exe"
echo kvm >"$proot/proc/4190200/comm"
echo "0::/qemu.slice/101.scope" >"$proot/proc/4190200/cgroup"
ln -s /usr/bin/dbus-daemon "$proot/proc/4190300/exe"
echo dbus-daemon >"$proot/proc/4190300/comm"
echo "0::/system.slice/dbus.service" >"$proot/proc/4190300/cgroup"
printf '7f00-7f01 r-xp 00000000 08:02 123 /usr/lib/x86_64-linux-gnu/libssl.so.3 (deleted)\n' >"$proot/proc/4190300/maps"
ln -s /usr/bin/bash "$proot/proc/4190400/exe"
printf '7f00-7f01 rw-s 00000000 00:01 9 /dev/shm/x (deleted)\n' >"$proot/proc/4190400/maps"
ln -s "/usr/bin/tmux (deleted)" "$proot/proc/4190500/exe"
echo tmux >"$proot/proc/4190500/comm"
echo "0::/user.slice/user-0.slice/session-3.scope" >"$proot/proc/4190500/cgroup"
cat >"$work/pbin/systemctl" <<'STUB'
#!/bin/sh
echo "systemctl $*" >>"$AU_CMD_LOG"
STUB
chmod 755 "$work/pbin/systemctl"

assert_eq "stale pids" "4190100 4190200 4190300 4190500" "$(AU_ROOT="$proot" restart_stale_pids | cut -f1 | words_line)"
assert_eq "stale library reason" "library /usr/lib/x86_64-linux-gnu/libssl.so.3" \
    "$(AU_ROOT="$proot" restart_stale_pids | awk -F '\t' '$1 == 4190300 { print $3 }')"
assert_eq "service of pid" "service nginx.service" "$(AU_ROOT="$proot" restart_service_of 4190100 | tr '\t' ' ')"
assert_eq "vm of pid" "vm 101.scope" "$(AU_ROOT="$proot" restart_service_of 4190200 | tr '\t' ' ')"
assert_eq "session of pid" "session" "$(AU_ROOT="$proot" restart_service_of 4190500 | cut -f1)"

rm -f "$work/cmd.log"
rout=$(
    AU_ROOT="$proot"
    PATH="$work/pbin:$PATH"
    AU_CMD_LOG="$work/cmd.log"
    export AU_CMD_LOG
    RESTART_SETTLE=0
    AU_CHECK_FAILS=0
    AU_LOG_FILE="$work/restart.log"
    restart_phase
)
assert_contains "restart nginx" "$rout" "[ok]   restarted nginx.service"
assert_contains "restart nginx command" "$(cat "$work/cmd.log")" "systemctl restart nginx.service"
assert_contains "dbus denied" "$rout" "dbus.service runs old code, not restarted automatically (deny list)"
assert_eq "xenqemu denied" 0 "$(pkg_in_list xenqemu "$(restart_deny_list)"; echo $?)"
assert_eq "xen-qemu-dom0 denied" 0 "$(pkg_in_list xen-qemu-dom0.service "$(restart_deny_list)"; echo $?)"
assert_contains "vm reported" "$rout" "VM 101.scope (kvm) runs old code: stop/start or migrate it"
assert_contains "session reported" "$rout" "tmux (pid 4190500, binary /usr/bin/tmux) needs a manual restart"
case "$(cat "$work/cmd.log")" in
*dbus*) assert_eq "dbus not restarted" no yes ;;
*) assert_eq "dbus not restarted" no no ;;
esac

assert_eq "xenstored never restarted" yes "$(pkg_in_list xenstored.service "$(restart_deny_list)" && echo yes || echo no)"
assert_eq "xenconsoled never restarted" yes "$(pkg_in_list xenconsoled "$(restart_deny_list)" && echo yes || echo no)"

printf 'upgrade\tmusl\t1\t2\nupgrade\tcurl\t1\t2\n' >"$work/rplan"
assert_eq "reboot packages" "musl" "$(restart_reboot_pkgs "$work/rplan")"

# ---- Xen ----
xroot="$work/xroot"
mkdir -p "$xroot/proc/xen" "$xroot/sys/hypervisor"
assert_eq "xen domU (PV)" domU "$(AU_ROOT="$xroot" xen_role)"
echo "control_d" >"$xroot/proc/xen/capabilities"
assert_eq "xen dom0" dom0 "$(AU_ROOT="$xroot" xen_role)"
rm -rf "$xroot/proc/xen"
echo xen >"$xroot/sys/hypervisor/type"
assert_eq "xen domU (PVH/HVM)" domU "$(AU_ROOT="$xroot" xen_role)"
assert_eq "not on xen" "" "$(AU_ROOT="$work/nothing" xen_role)"
printf 'xen_blkfront 1 0 - Live\nxen_netfront 1 0 - Live\nfloppy 1 0 - Live\n' >"$xroot/proc/modules"
assert_eq "guest drivers are critical" "xen_blkfront xen_netfront" "$(AU_ROOT="$xroot" CRITICAL_MODULES="" kernel_critical_modules | words_line)"
assert_eq "named critical modules count when not loaded" "xen_blkfront xen_netfront nvme_tcp" \
    "$(AU_ROOT="$xroot" CRITICAL_MODULES="nvme-tcp" kernel_critical_modules | words_line)"

# ---- grub on a dom0: the entry it starts ----
gxroot="$work/gxroot"
mkdir -p "$gxroot/proc/xen" "$gxroot/boot/grub"
echo control_d >"$gxroot/proc/xen/capabilities"
echo "placeholder root=ZFS=pool/ROOT/dom0 ro quiet" >"$gxroot/proc/cmdline"

# gx_cfg DEFAULT KERNEL... - a grub.cfg as grub-mkconfig writes it without
# submenus: the kernels alone, then each Xen file with each of them
gx_cfg() {
    # shellcheck disable=SC2016
    printf 'if [ "${next_entry}" ] ; then\n   set default="${next_entry}"\nelse\n   set default="%s"\nfi\n' "$1"
    shift
    # shellcheck disable=SC2016
    printf 'function load_video {\n  if [ x$feature_all_video_module = xy ]; then\n    insmod all_video\n  fi\n}\n### BEGIN /etc/grub.d/10_linux ###\n'

    for gx_k in "$@"; do
        printf "menuentry 'Alpine, with Linux %s' --class os \$menuentry_id_option 'gnulinux-%s-advanced-x' {\n\tload_video\n\techo\t'Loading Linux'\n\tlinux\t/boot/vmlinuz-%s root=/dev/sda1 ro\n\tinitrd\t/boot/initramfs-%s\n}\n" "$gx_k" "$gx_k" "$gx_k" "$gx_k"
    done

    for gx_x in xen xen-4.21.3; do

        for gx_k in "$@"; do
            printf "menuentry 'Alpine, with Xen %s and Linux %s' --class xen \$menuentry_id_option 'xen-gnulinux-%s-advanced-x' {\n\tif [ \"\$grub_platform\" = \"pc\" ]; then\n\t\txen_rm_opts=\n\telse\n\t\txen_rm_opts=\"no-real-mode edd=off\"\n\tfi\n\tmultiboot2\t/boot/%s.gz placeholder dom0_mem=16G \${xen_rm_opts}\n\tmodule2\t/boot/vmlinuz-%s placeholder root=/dev/sda1\n\tmodule2\t--nounzip\t/boot/initramfs-%s\n}\n" "${gx_x#xen-}" "$gx_k" "$gx_k" "$gx_x" "$gx_k" "$gx_k"
        done
    done

    printf "if [ \"\$grub_platform\" = \"efi\" ]; then\n\tmenuentry 'UEFI Firmware Settings' \$menuentry_id_option 'uefi-firmware' {\n\t\tfwsetup\n\t}\nfi\n"
}

# gx_check - what is said about it, and the return value
gx_check() {
    (
        AU_ROOT="$gxroot"
        AU_BACKEND=alpine-sys
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        AU_LOG_FILE="$work/gx.log"
        grub_xen_check
        echo "rc=$?"
    )
}
gx_cfg 1 lts >"$gxroot/boot/grub/grub.cfg"
gxout=$(gx_check)
assert_contains "grub dom0: a number, Xen now" "$gxout" "[warn] grub starts entry number 1 next, 'Alpine, with Xen xen and Linux lts': right now, but"
assert_contains "grub dom0: the name to use" "$gxout" "GRUB_DEFAULT='Alpine, with Xen xen and Linux lts' in /etc/default/grub, then update-grub"
assert_contains "grub dom0: no failure yet" "$gxout" "rc=0"
# The saved fallback kernel is one entry more: number 1 is Linux alone
gx_cfg 1 lts lts-lkg >"$gxroot/boot/grub/grub.cfg"
gxout=$(gx_check)
assert_contains "grub dom0: the number moved" "$gxout" "[FAIL] grub starts 'Alpine, with Linux lts-lkg' next, Linux without Xen (its default is 1); fix: GRUB_DEFAULT='Alpine, with Xen xen and Linux lts'"
assert_contains "grub dom0: no reboot into it" "$gxout" "rc=1"
gx_cfg 'Alpine, with Xen xen and Linux lts' lts lts-lkg >"$gxroot/boot/grub/grub.cfg"
assert_eq "grub dom0: a title" "  [ok]   grub starts a Xen entry next: Alpine, with Xen xen and Linux lts
rc=0" "$(gx_check)"
gx_cfg xen-gnulinux-lts-lkg-advanced-x lts lts-lkg >"$gxroot/boot/grub/grub.cfg"
assert_contains "grub dom0: an ID, the fallback" "$(gx_check)" "[warn] grub starts 'Alpine, with Xen xen and Linux lts-lkg' next, the saved fallback"
# A name that is not there: grub takes the first entry
gx_cfg 'Alpine, with Xen 4.17' lts >"$gxroot/boot/grub/grub.cfg"
assert_contains "grub dom0: a name that is gone" "$(gx_check)" "[FAIL] grub starts 'Alpine, with Linux lts' next"
# The saved entry, and one asked for once
# shellcheck disable=SC2016
gx_cfg '${saved_entry}' lts >"$gxroot/boot/grub/grub.cfg"
printf '# GRUB Environment Block\nsaved_entry=gnulinux-lts-advanced-x\n####' >"$gxroot/boot/grub/grubenv"
assert_contains "grub dom0: the saved entry" "$(gx_check)" "[FAIL] grub starts 'Alpine, with Linux lts' next, Linux without Xen (its default is gnulinux-lts-advanced-x)"
printf '# GRUB Environment Block\nsaved_entry=0\nnext_entry=1\n' >"$gxroot/boot/grub/grubenv"
assert_eq "grub dom0: another entry once" "rc=0" "$(gx_check)"
# Submenus, as grub-mkconfig makes them by default
cat >"$gxroot/boot/grub/grub.cfg" <<'GRUB'
   set default="1>1>0"
### BEGIN /etc/grub.d/10_linux ###
menuentry 'It'\''s Linux' $menuentry_id_option 'gnulinux-simple-x' {
	linux	/boot/vmlinuz-lts
}
submenu 'Advanced' $menuentry_id_option 'gnulinux-advanced-x' {
	menuentry 'Linux lts' $menuentry_id_option 'a' {
		linux	/boot/vmlinuz-lts
	}
	submenu 'Xen hypervisor' $menuentry_id_option 'b' {
		menuentry 'Xen in a submenu' $menuentry_id_option 'c' {
			multiboot2	/boot/xen.gz placeholder
			module2	/boot/vmlinuz-lts placeholder
		}
	}
}
GRUB
assert_contains "grub dom0: through submenus" "$(gx_check)" "[ok]   grub starts a Xen entry next: Xen in a submenu"
assert_eq "grub: a quote in a title" "linux${AU_TAB}It's Linux" "$(bootcfg_grub_default "$gxroot/boot/grub/grub.cfg" 0)"
sed -i 's/1>1>0/1/' "$gxroot/boot/grub/grub.cfg"
assert_eq "grub dom0: a submenu says nothing" "rc=0" "$(gx_check)"
# Not booted by such an entry, or no dom0: nothing is said
gx_cfg 0 lts >"$gxroot/boot/grub/grub.cfg"
echo "root=/dev/sda1 ro" >"$gxroot/proc/cmdline"
assert_eq "grub dom0: booted another way" "rc=0" "$(gx_check)"
echo "placeholder root=/dev/sda1 ro" >"$gxroot/proc/cmdline"
rm -f "$gxroot/proc/xen/capabilities"
assert_eq "grub: a guest" "rc=0" "$(gx_check)"

# ---- fallback kernel ----
lroot="$work/lroot"
mkdir -p "$lroot/boot" "$lroot/usr/share/kernel/lts" "$lroot/lib/modules/6.12.48-0-lts/kernel" "$lroot/etc/apt/apt.conf.d"
for f in vmlinuz initramfs config System.map; do
    printf '%s old\n' "$f" >"$lroot/boot/$f-lts"
done
echo 6.12.48-0-lts >"$lroot/usr/share/kernel/lts/kernel.release"
echo "xen old" >"$lroot/boot/xen.gz"
: >"$lroot/lib/modules/6.12.48-0-lts/modules.dep"
echo ko >"$lroot/lib/modules/6.12.48-0-lts/kernel/ext4.ko"

# lkg_env CMD... - run with the fixture root as an Alpine sys host
lkg_env() {
    (
        AU_ROOT="$lroot"
        AU_BACKEND=alpine-sys
        AU_BACKEND_PREFIXES=alpine
        AU_TEST_UNAME_R=6.12.48-0-lts
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        AU_LOG_FILE="$work/lkg.log"
        FALLBACK=yes
        "$@"
    )
}

assert_contains "lkg snapshot" "$(lkg_env lkg_snapshot)" "[ok]   fallback kernel: 6.12.48-0-lts saved"
assert_eq "lkg files" "vmlinuz old" "$(cat "$lroot/boot/vmlinuz-lts-lkg")"
assert_eq "lkg initramfs" yes "$([ -f "$lroot/boot/initramfs-lts-lkg" ] && echo yes || echo no)"
assert_eq "lkg xen hypervisor" "xen old" "$(cat "$lroot/boot/xen-lkg.gz")"
assert_contains "lkg xen checksum" "$(cat "$lroot/boot/autoupgrade-lkg.info")" "/boot/xen-lkg.gz"
assert_eq "lkg modules copy" ko "$(cat "$lroot/lib/modules/.autoupgrade/6.12.48-0-lts/kernel/ext4.ko")"
assert_eq "lkg info release" "6.12.48-0-lts" "$(lkg_env lkg_release)"
assert_contains "lkg check ok" "$(lkg_env lkg_check)" "[ok]   fallback kernel 6.12.48-0-lts"

# The upgrade replaces the kernel and removes the running modules
echo 6.12.52-0-lts >"$lroot/usr/share/kernel/lts/kernel.release"
printf 'vmlinuz new\n' >"$lroot/boot/vmlinuz-lts"
rm -rf "$lroot/lib/modules/6.12.48-0-lts"
assert_contains "lkg restore modules" "$(lkg_env lkg_restore_modules)" "modules of the running kernel 6.12.48-0-lts restored"
assert_eq "lkg restored marker" yes "$([ -f "$lroot/lib/modules/6.12.48-0-lts/.autoupgrade-restored" ] && echo yes || echo no)"
# A hand written grub.cfg (a Xen PVH guest's) gets an owned fallback entry
mkdir -p "$lroot/boot/grub"
cat >"$lroot/boot/grub/grub.cfg" <<'GRUB'
set timeout=2
set default=0
menuentry "alpine" {
    linux /boot/vmlinuz-lts modules=ext4 console=hvc0 root=/dev/xvda1 rootfstype=ext4
    initrd /boot/initramfs-lts
}
GRUB
assert_contains "lkg grub missing entry" "$(lkg_env lkg_check)" "has no entry in the hand written /boot/grub/grub.cfg (the next run adds it, or now: autoupgrade --fallback-entry)"
assert_eq "lkg grub entry missing" yes "$(lkg_env lkg_grub_entry_missing && echo yes || echo no)"
assert_contains "lkg grub entry" "$(lkg_env lkg_snapshot)" "boot entry in the hand written /boot/grub/grub.cfg"
assert_eq "lkg grub entry lines" "menuentry \"Previous kernel 6.12.48-0-lts (autoupgrade fallback)\" { linux /boot/vmlinuz-lts-lkg modules=ext4 console=hvc0 root=/dev/xvda1 rootfstype=ext4 initrd /boot/initramfs-lts-lkg }" \
    "$(sed -n "/^# BEGIN autoupgrade/,/^# END autoupgrade/p" "$lroot/boot/grub/grub.cfg" | sed '1d;$d' | tr -s ' \n' '  ' | sed 's/^ //;s/ $//')"
assert_eq "lkg grub default kept" 'menuentry "alpine" {' "$(grep -m 1 menuentry "$lroot/boot/grub/grub.cfg")"
lkg_env lkg_snapshot >/dev/null
assert_eq "lkg grub entry once" 1 "$(grep -c 'autoupgrade fallback' "$lroot/boot/grub/grub.cfg")"
assert_not_contains "lkg grub check ok" "$(lkg_env lkg_check)" "grub.cfg"
assert_eq "lkg grub entry present" no "$(lkg_env lkg_grub_entry_missing && echo yes || echo no)"
printf '### BEGIN /etc/grub.d/10_linux ###\n' >"$lroot/boot/grub/grub.cfg"
lkg_env lkg_snapshot >/dev/null
assert_eq "lkg grub-mkconfig file left alone" "### BEGIN /etc/grub.d/10_linux ###" "$(cat "$lroot/boot/grub/grub.cfg")"
rm -rf "$lroot/boot/grub"

assert_contains "lkg pending reboot keeps set" "$(lkg_env lkg_snapshot)" "a reboot is pending, the fallback kernel stays 6.12.48-0-lts"
assert_eq "lkg not overwritten" "vmlinuz old" "$(cat "$lroot/boot/vmlinuz-lts-lkg")"

mv "$lroot/boot/autoupgrade-lkg.info" "$lroot/boot/info.saved"
lout=$(lkg_env lkg_check)
mv "$lroot/boot/info.saved" "$lroot/boot/autoupgrade-lkg.info"
assert_contains "lkg check no fallback with pending kernel" "$lout" \
    "[warn] no fallback kernel: the running kernel 6.12.48-0-lts was replaced before autoupgrade could save it; if 6.12.52-0-lts does not boot"

echo changed >"$lroot/boot/initramfs-lts-lkg"
assert_contains "lkg check detects change" "$(lkg_env lkg_check)" "fallback file /boot/initramfs-lts-lkg missing or changed"

# Debian: the running kernel package is kept from autoremove
cat >"$work/pbin/dpkg" <<'STUB'
#!/bin/sh
echo "linux-image-6.1.0-54-amd64: /boot/vmlinuz-6.1.0-54-amd64"
STUB
chmod 755 "$work/pbin/dpkg"
(
    AU_ROOT="$lroot"
    AU_BACKEND=debian
    AU_TEST_UNAME_R=6.1.0-54-amd64
    PATH="$work/pbin:$PATH"
    AU_CHECK_FAILS=0
    lkg_pin_debian >/dev/null
)
assert_contains "debian lkg pin" "$(cat "$lroot/etc/apt/apt.conf.d/50autoupgrade-lkg")" 'APT::NeverAutoRemove { "^linux-image-6\.1\.0-54-amd64$"; };'

# Debian dom0: the hypervisor that booted is kept as *-lkg.gz
mkdir -p "$lroot/proc/xen"
echo control_d >"$lroot/proc/xen/capabilities"
echo "xen 4.17 old" >"$lroot/boot/xen-4.17-amd64.gz"
(
    AU_ROOT="$lroot"
    AU_BACKEND=debian
    AU_TEST_UNAME_R=6.1.0-54-amd64
    PATH="$work/pbin:$PATH"
    AU_CHECK_FAILS=0
    lkg_pin_debian >/dev/null
)
assert_eq "debian dom0 xen fallback" "xen 4.17 old" "$(cat "$lroot/boot/xen-4.17-amd64-lkg.gz")"
assert_contains "debian dom0 xen checksum" "$(cat "$lroot/boot/autoupgrade-lkg.info")" "/boot/xen-4.17-amd64-lkg.gz"
assert_contains "debian dom0 package recorded" "$(cat "$lroot/boot/autoupgrade-lkg.info")" "package=linux-image-6.1.0-54-amd64"
rm -rf "$lroot/proc/xen"

# ---- ZFSBootMenu ----
# It boots the last kernel in version order, and the saved previous one
# (vmlinuz-lts-lkg) comes after the regular one
zroot="$work/zroot"
mkdir -p "$zroot/boot" "$zroot/proc" "$zroot/usr/share/kernel/lts" "$work/zbin" "$work/zstate/state"
for f in vmlinuz-lts initramfs-lts vmlinuz-lts-lkg initramfs-lts-lkg; do
    echo "$f" >"$zroot/boot/$f"
done
echo 6.18.69-0-lts >"$zroot/usr/share/kernel/lts/kernel.release"
echo "zpool/ROOT/root-a / zfs rw,relatime,xattr,posixacl 0 0" >"$zroot/proc/mounts"

# zfs: the properties are files in $ZPROPS, named after the property
cat >"$work/zbin/zfs" <<'STUB'
#!/bin/sh
case "$1" in
get)
    f="$ZPROPS/$(printf '%s' "$5" | tr ':' '_')"

    if [ "$4" = source ]; then
        [ -f "$f" ] && echo local || echo -
    elif [ -f "$f" ]; then
        cat "$f"
    else
        echo -
    fi
    ;;
set)
    [ ! -f "$ZPROPS/refuse" ] || exit 1
    echo "$3" >>"$ZPROPS/set.fs"
    printf '%s\n' "${2#*=}" >"$ZPROPS/$(printf '%s' "${2%%=*}" | tr ':' '_')"
    ;;
esac
STUB
chmod 755 "$work/zbin/zfs"

# zbm_env CMD... - run on the fixture root, an installed Alpine on ZFS
zbm_env() {
    (
        AU_ROOT="$zroot"
        AU_BACKEND=alpine-sys
        AU_BACKEND_PREFIXES=alpine
        AU_TEST_UNAME_R=6.18.64-0-lts
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        AU_LOG_FILE="$work/zbm.log"
        AU_STATE_DIR="$work/zstate"
        ZPROPS="$work/zprops"
        PATH="$work/zbin:$PATH"
        export ZPROPS
        "$@"
    )
}

# zbm_props [VALUE] - start over: ZFSBootMenu's command line is set, and
# its kernel property is VALUE (not set without one)
zbm_props() {
    rm -rf "$work/zprops" "$work/zstate/state"
    mkdir -p "$work/zprops" "$work/zstate/state"
    echo "quiet loglevel=4" >"$work/zprops/org.zfsbootmenu_commandline"

    if [ -n "${1:-}" ]; then
        printf '%s\n' "$1" >"$work/zprops/org.zfsbootmenu_kernel"
    fi
}

zbm_props
assert_eq "zbm: root filesystem" "zpool/ROOT/root-a" "$(zbm_env zbm_root)"
assert_eq "zbm: seen by its property" yes "$(zbm_env zbm_active && echo yes || echo no)"
assert_eq "zbm: value for the regular kernel" '/vmlinuz-lts$' "$(zbm_env zbm_want)"
assert_eq "zbm: nothing set boots the saved one" saved "$(zbm_env zbm_boots)"
zout=$(zbm_env zbm_check)
assert_contains "zbm: check warns" "$zout" "[warn] ZFSBootMenu boots the saved previous kernel /boot/vmlinuz-lts-lkg, not /boot/vmlinuz-lts: it takes the last kernel in its order."
assert_contains "zbm: check says what sets it" "$zout" "The next run sets org.zfsbootmenu:kernel=/vmlinuz-lts\$ on zpool/ROOT/root-a, or now: autoupgrade --fallback-entry"
assert_eq "zbm: check sets nothing" no "$([ -f "$work/zprops/org.zfsbootmenu_kernel" ] && echo yes || echo no)"

zout=$(zbm_env zbm_pin)
assert_contains "zbm: pin says so" "$zout" "[ok]   ZFSBootMenu: org.zfsbootmenu:kernel=/vmlinuz-lts\$ set on zpool/ROOT/root-a, so it boots /boot/vmlinuz-lts"
assert_eq "zbm: pin sets the property" '/vmlinuz-lts$' "$(cat "$work/zprops/org.zfsbootmenu_kernel")"
assert_eq "zbm: on the root filesystem" "zpool/ROOT/root-a" "$(cat "$work/zprops/set.fs")"
assert_eq "zbm: pin remembers its value" '/vmlinuz-lts$' "$(cat "$work/zstate/state/zbm_kernel")"
assert_eq "zbm: then the regular one boots" regular "$(zbm_env zbm_boots)"
assert_contains "zbm: check fine" "$(zbm_env zbm_check)" "[ok]   ZFSBootMenu boots /boot/vmlinuz-lts (org.zfsbootmenu:kernel=/vmlinuz-lts\$)"
assert_eq "zbm: pin again is silent" "" "$(zbm_env zbm_pin)"
assert_eq "zbm: and sets nothing again" 1 "$(wc -l <"$work/zprops/set.fs" | tr -d ' ')"

# A value that somebody else set is left: one that matches both kernels
# boots the saved one, the last match
zbm_props vmlinuz-lts
assert_eq "zbm: a loose value boots the saved one" saved "$(zbm_env zbm_boots)"
assert_eq "zbm: a foreign value is left" "" "$(zbm_env zbm_pin)"
assert_eq "zbm: left as it was" vmlinuz-lts "$(cat "$work/zprops/org.zfsbootmenu_kernel")"
assert_contains "zbm: a foreign value that boots the saved one warns" "$(zbm_env zbm_check)" \
    "[warn] ZFSBootMenu boots the saved previous kernel /boot/vmlinuz-lts-lkg, not /boot/vmlinuz-lts: org.zfsbootmenu:kernel=vmlinuz-lts (not set by autoupgrade, so it is left) matches it or neither. To boot the regular one: zfs set org.zfsbootmenu:kernel='/vmlinuz-lts\$' zpool/ROOT/root-a"

zbm_props 'lts$'
assert_eq "zbm: a foreign value that is right" regular "$(zbm_env zbm_boots)"
assert_contains "zbm: is fine in the check" "$(zbm_env zbm_check)" "[ok]   ZFSBootMenu boots /boot/vmlinuz-lts (org.zfsbootmenu:kernel=lts\$)"
assert_eq "zbm: and left" "" "$(zbm_env zbm_pin)"

zbm_props 6.12
assert_eq "zbm: a value that matches neither boots the saved one" saved "$(zbm_env zbm_boots)"

# A reboot by itself is refused while ZFSBootMenu would start the saved
# kernel; what autoupgrade may set is set first, so that is a value of
# somebody else
zbm_props vmlinuz-lts
zout=$(zbm_env be reboot_veto) && zrc=0 || zrc=$?
assert_eq "zbm: a reboot into the saved kernel is refused" 0 "$zrc"
assert_eq "zbm: with the reason" "ZFSBootMenu would boot the saved previous kernel /boot/vmlinuz-lts-lkg, not /boot/vmlinuz-lts (org.zfsbootmenu:kernel is 'vmlinuz-lts' on zpool/ROOT/root-a): set it to '/vmlinuz-lts\$', then reboot (b)" "$zout"
zbm_props
zout=$(zbm_env be reboot_veto) && zrc=0 || zrc=$?
assert_eq "zbm: nothing set is set before a reboot" "1 /vmlinuz-lts\$" "$zrc $(cat "$work/zprops/org.zfsbootmenu_kernel")$zout"
zbm_props 'lts$'
assert_eq "zbm: a reboot with a right value goes on" 1 "$(zbm_env be reboot_veto >/dev/null && echo 0 || echo 1)"
echo "/dev/sda2 / ext4 rw 0 0" >"$zroot/proc/mounts"
assert_eq "zbm: a reboot on ext4 goes on" 1 "$(zbm_env be reboot_veto >/dev/null && echo 0 || echo 1)"
echo "zpool/ROOT/root-a / zfs rw,relatime,xattr,posixacl 0 0" >"$zroot/proc/mounts"

# Its own value of before (another kernel flavor then) is replaced
zbm_props '/vmlinuz-virt$'
echo '/vmlinuz-virt$' >"$work/zstate/state/zbm_kernel"
assert_contains "zbm: its own old value is replaced" "$(zbm_env zbm_pin)" "org.zfsbootmenu:kernel=/vmlinuz-lts\$ set on"
assert_eq "zbm: replaced" '/vmlinuz-lts$' "$(cat "$work/zprops/org.zfsbootmenu_kernel")"

# zfs refuses: said, with the command
zbm_props
: >"$work/zprops/refuse"
assert_contains "zbm: a refused set warns" "$(zbm_env zbm_pin)" "[warn] ZFSBootMenu: org.zfsbootmenu:kernel could not be set on zpool/ROOT/root-a: it boots the saved previous kernel /boot/vmlinuz-lts-lkg, not /boot/vmlinuz-lts (zfs set org.zfsbootmenu:kernel='/vmlinuz-lts\$' zpool/ROOT/root-a)"

# Found by its files on the EFI partition when no property is set
rm -rf "$work/zprops" && mkdir -p "$work/zprops"
assert_eq "zbm: no property, no files" no "$(zbm_env zbm_active && echo yes || echo no)"
assert_eq "zbm: then nothing is set" "" "$(zbm_env zbm_pin)$(zbm_env zbm_check)"
mkdir -p "$zroot/boot/efi/EFI/zbm"
assert_eq "zbm: seen by its files" yes "$(zbm_env zbm_active && echo yes || echo no)"
assert_contains "zbm: and set" "$(zbm_env zbm_pin)" "org.zfsbootmenu:kernel=/vmlinuz-lts\$ set on"

# Nothing to do without a saved kernel, on another filesystem, or on
# another system
zbm_props
mv "$zroot/boot/vmlinuz-lts-lkg" "$zroot/boot/saved"
assert_eq "zbm: no saved kernel" "" "$(zbm_env zbm_pin)$(zbm_env zbm_check)"
mv "$zroot/boot/saved" "$zroot/boot/vmlinuz-lts-lkg"
rm "$zroot/boot/initramfs-lts-lkg"
assert_eq "zbm: a saved kernel without its initramfs is not one it boots" "" "$(zbm_env zbm_pin)$(zbm_env zbm_check)"
echo initramfs >"$zroot/boot/initramfs-lts-lkg"
echo "/dev/sda2 / ext4 rw 0 0" >"$zroot/proc/mounts"
assert_eq "zbm: not on ext4" "no" "$(zbm_env zbm_active && echo yes || echo no)$(zbm_env zbm_pin)"
echo "zpool/ROOT/root-a / zfs rw 0 0" >"$zroot/proc/mounts"
assert_eq "zbm: not on Debian" "" "$(zbm_env eval 'AU_BACKEND=debian; zbm_pin; zbm_check')"
assert_eq "zbm: nothing was set there" no "$([ -f "$work/zprops/org.zfsbootmenu_kernel" ] && echo yes || echo no)"

# ---- previous kernel boot entries ----
printf 'set timeout=5\nmenuentry "Xen hypervisor" --id xen {\n  multiboot2 /boot/xen.gz dom0_mem=2G\n  module2 /boot/vmlinuz-lts modloop=/boot/modloop-lts\n  module2 /boot/initramfs-lts\n}\nmenuentry "Linux lts" {\n  linux /boot/vmlinuz-lts\n}\n' >"$work/grub.cfg"
bootcfg_update "$work/grub.cfg" grub "Previous kernel (6.12.48-0-lts)"
bootcfg_update "$work/grub.cfg" grub "Previous kernel (6.12.48-0-lts)"
assert_eq "grub block written once" 1 "$(grep -c '^# BEGIN autoupgrade' "$work/grub.cfg")"
assert_contains "grub previous entry" "$(cat "$work/grub.cfg")" 'menuentry "Previous kernel (6.12.48-0-lts)" --id autoupgrade-previous {
  multiboot2 /boot/backup/xen.gz dom0_mem=2G
  module2 /boot/backup/vmlinuz-lts modloop=/boot/backup/modloop-lts
  module2 /boot/backup/initramfs-lts
}'
assert_contains "grub original entry kept" "$(cat "$work/grub.cfg")" '  multiboot2 /boot/xen.gz dom0_mem=2G'

printf 'DEFAULT xen\nLABEL lts\n  KERNEL /boot/vmlinuz-lts\nLABEL xen\n  KERNEL /boot/syslinux/mboot.c32\n  APPEND /boot/xen.gz --- /boot/vmlinuz-lts modloop=/boot/modloop-lts --- /boot/initramfs-lts\n' >"$work/syslinux.cfg"
bootcfg_update "$work/syslinux.cfg" syslinux "Previous kernel"
assert_contains "syslinux xen previous" "$(cat "$work/syslinux.cfg")" "  KERNEL /boot/syslinux/mboot.c32
  APPEND /boot/backup/xen.gz --- /boot/backup/vmlinuz-lts modloop=/boot/backup/modloop-lts --- /boot/backup/initramfs-lts"
assert_eq "syslinux default unchanged" "DEFAULT xen" "$(head -n 1 "$work/syslinux.cfg")"

# An entry without modloop= gets the backup's: otherwise the old kernel
# mounts the default /boot/modloop-<flavor> of the new one (the configs of
# a real host, with an entry written by an older version)
cp "$AU_FIXTURES/output/minibomb-grub.cfg" "$work/mb-grub.cfg"
bootcfg_update "$work/mb-grub.cfg" grub "Previous kernel (6.18.63-0-lts)"
assert_contains "grub previous gets modloop" "$(bootcfg_block "$work/mb-grub.cfg")" "module2		/boot/backup/vmlinuz-lts modloop=/boot/backup/modloop-lts modules=loop,squashfs,sd-mod,usb-storage quiet"
assert_contains "grub previous xen" "$(bootcfg_block "$work/mb-grub.cfg")" "multiboot2	/boot/backup/xen.gz ucode=scan"
assert_eq "grub user entries kept" "$(bootcfg_strip <"$AU_FIXTURES/output/minibomb-grub.cfg")" "$(bootcfg_strip <"$work/mb-grub.cfg")"
cp "$AU_FIXTURES/output/minibomb-syslinux.cfg" "$work/mb-syslinux.cfg"
bootcfg_update "$work/mb-syslinux.cfg" syslinux "Previous kernel (6.18.63-0-lts)"
assert_contains "syslinux mboot previous gets modloop" "$(bootcfg_block "$work/mb-syslinux.cfg")" "APPEND /boot/backup/xen.gz  --- /boot/backup/vmlinuz-lts modloop=/boot/backup/modloop-lts modules=loop,squashfs,sd-mod,usb-storage quiet  --- /boot/backup/initramfs-lts"
assert_eq "syslinux previous one modloop" 1 "$(bootcfg_block "$work/mb-syslinux.cfg" | grep -o 'modloop=' | wc -l | tr -d ' ')"

# Plain syslinux: KERNEL names the kernel, APPEND gets the option
printf 'DEFAULT lts\nLABEL lts\n  KERNEL /boot/vmlinuz-lts\n  INITRD /boot/initramfs-lts\n  APPEND modules=loop,squashfs quiet\n' >"$work/plain-syslinux.cfg"
bootcfg_update "$work/plain-syslinux.cfg" syslinux "Previous kernel"
assert_contains "syslinux plain previous gets modloop" "$(bootcfg_block "$work/plain-syslinux.cfg")" "  KERNEL /boot/backup/vmlinuz-lts
  INITRD /boot/backup/initramfs-lts
  APPEND modloop=/boot/backup/modloop-lts modules=loop,squashfs quiet"

# Grub linux line
printf 'menuentry "Linux lts" {\n  linux /boot/vmlinuz-virt modules=loop quiet\n  initrd /boot/initramfs-virt\n}\n' >"$work/linux-grub.cfg"
bootcfg_update "$work/linux-grub.cfg" grub "Previous kernel"
assert_contains "grub linux previous gets modloop" "$(bootcfg_block "$work/linux-grub.cfg")" "  linux /boot/backup/vmlinuz-virt modloop=/boot/backup/modloop-virt modules=loop quiet"

# Check and run find an out of date entry on the media; a run rewrites it
broot="$work/broot"
rm -rf "$broot"
mkdir -p "$broot/media/sda1/boot/grub" "$broot/media/sda1/boot/syslinux" "$broot/media/sda1/boot/backup"
cp "$AU_FIXTURES/output/minibomb-grub.cfg" "$broot/media/sda1/boot/grub/grub.cfg"
cp "$AU_FIXTURES/output/minibomb-syslinux.cfg" "$broot/media/sda1/boot/syslinux/syslinux.cfg"
printf 'release=6.18.63-0-lts\n' >"$broot/media/sda1/boot/backup/autoupgrade-set.info"
echo xen >"$broot/media/sda1/boot/backup/xen.gz"

# bcheck FIX - the boot entry check on the fixture
bcheck() {
    (
        AU_ROOT="$broot"
        AU_ALPINE_MEDIA=sda1
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        AU_LOG_FILE=/dev/null

        # shellcheck disable=SC2317,SC2329
        alpine_diskless_media_rw() {
            return 0
        }

        alpine_diskless_bootcfg_check "$1"
    )
}

bout=$(bcheck 0)
assert_contains "boot entry out of date found" "$bout" '[warn] previous kernel boot entries in boot/grub/grub.cfg are out of date (e.g. no modloop=): the next run rewrites them'
assert_contains "boot entry out of date syslinux" "$bout" "entries in boot/syslinux/syslinux.cfg are out of date"
assert_eq "boot entry check changes nothing" "$(cat "$AU_FIXTURES/output/minibomb-grub.cfg")" "$(cat "$broot/media/sda1/boot/grub/grub.cfg")"
bout=$(bcheck 1)
assert_contains "boot entry rewritten" "$bout" '[ok]   previous kernel boot entries in boot/grub/grub.cfg rewritten (they were out of date)'
assert_contains "boot entry rewritten has modloop" "$(bootcfg_block "$broot/media/sda1/boot/grub/grub.cfg")" "modloop=/boot/backup/modloop-lts"
assert_eq "boot entry up to date" "" "$(bcheck 0)"

# The previous entry boots backup/xen.gz; a set kept with only its version
# named hypervisor gets that copy under the name, the check warns first
rm -rf "$broot"
mkdir -p "$broot/media/sda1/boot/syslinux" "$broot/media/sda1/boot/backup"
printf 'DEFAULT xen\nLABEL xen\n  KERNEL /boot/syslinux/mboot.c32\n  APPEND /boot/xen.gz dom0_mem=4096M --- /boot/vmlinuz-lts modloop=/boot/modloop-lts quiet --- /boot/initramfs-lts\n' \
    >"$broot/media/sda1/boot/syslinux/syslinux.cfg"
printf 'release=6.18.39-0-lts\n' >"$broot/media/sda1/boot/backup/autoupgrade-set.info"
echo "xen 4.21.1" >"$broot/media/sda1/boot/backup/xen-4.21.1.gz"
echo "xen 4.21" >"$broot/media/sda1/boot/backup/xen-4.gz"
bcheck 1 >/dev/null
bout=$(rm -f "$broot/media/sda1/boot/backup/xen.gz"; bcheck 0)
assert_contains "previous xen missing found" "$bout" \
    "[warn] previous kernel set backup has no xen.gz, which its boot entry uses (it has xen-4.21.1.gz): the next run copies it"
assert_eq "previous xen check copies nothing" no "$([ -e "$broot/media/sda1/boot/backup/xen.gz" ] && echo yes || echo no)"
bout=$(bcheck 1)
assert_contains "previous xen copied" "$bout" "[ok]   previous kernel set backup: xen-4.21.1.gz copied to xen.gz, the name its boot entry uses"
assert_eq "previous xen copy" "xen 4.21.1" "$(cat "$broot/media/sda1/boot/backup/xen.gz")"
assert_eq "previous xen then fine" "" "$(bcheck 0)"
rm -f "$broot/media/sda1/boot/backup"/xen*.gz
assert_contains "previous xen none" "$(bcheck 0)" "[warn] previous kernel set backup has no xen.gz: its boot entry cannot start Xen"

# A diskless dom0 without xen-hypervisor: the fix is shown, or with
# DISKLESS_XEN_HYPERVISOR=install a run installs it
xroot="$work/xroot"
rm -rf "$xroot"
mkdir -p "$xroot/media/usb/boot" "$xroot/boot" "$work/xbin"
echo xen >"$xroot/media/usb/boot/xen.gz"
printf '#!/bin/sh\necho "apk $*" >>"%s"\n' "$work/xapk.log" >"$work/xbin/apk"
chmod +x "$work/xbin/apk"

# xcheck MODE SETTING - the hypervisor check on that root
xcheck() {
    (
        AU_ROOT="$xroot"
        AU_ALPINE_MEDIA=usb
        AU_MODE=$1
        AU_DRY_RUN=0
        AU_LOG_FILE=/dev/null
        DISKLESS_XEN_HYPERVISOR=$2
        PATH="$work/xbin:$PATH"
        check_diskless_xen_hypervisor
    )
}

rm -f "$work/xapk.log"
assert_contains "xen hypervisor missing" "$(xcheck run report)" \
    "[warn] xen-hypervisor is not installed, so xen.gz on the boot media is never updated: apk add xen-hypervisor && lbu commit (or DISKLESS_XEN_HYPERVISOR=install)"
assert_contains "xen hypervisor check does not install" "$(xcheck check install)" "[warn] xen-hypervisor is not installed"
assert_eq "xen hypervisor nothing installed" no "$([ -e "$work/xapk.log" ] && echo yes || echo no)"
assert_contains "xen hypervisor installed" "$(xcheck run install)" "[ok]   xen-hypervisor installed (DISKLESS_XEN_HYPERVISOR=install)"
assert_eq "xen hypervisor apk add" "apk add -q xen-hypervisor" "$(cat "$work/xapk.log")"
echo xen >"$xroot/boot/xen-4.21.2.gz"
assert_eq "xen hypervisor present" "" "$(xcheck run report)"

# ---- previous kernel sets on diskless media ----
# The release of an x86 kernel image: the setup header points to it
dd if=/dev/zero of="$work/bzimage" bs=1024 count=1 2>/dev/null
printf 'HdrS' | dd of="$work/bzimage" bs=1 seek=514 conv=notrunc 2>/dev/null
printf '\000\001' | dd of="$work/bzimage" bs=1 seek=526 conv=notrunc 2>/dev/null
printf '6.18.64-0-lts (buildozer@build) #1-Alpine SMP' | dd of="$work/bzimage" bs=1 seek=768 conv=notrunc 2>/dev/null
assert_eq "kernel image release" "6.18.64-0-lts" "$(kimg_version "$work/bzimage")"
assert_eq "kernel image release not x86" "" "$(kimg_version "$work/grub.cfg")"

gen="$work/gen"
rm -rf "$gen"

# gen_set DIR RELEASE - a kernel set of RELEASE in DIR (text modloop)
gen_set() {
    mkdir -p "$1"
    printf 'release=%s\n' "$2" >"$1/autoupgrade-set.info"
    echo "modloop $2" >"$1/modloop-lts"
    echo "vmlinuz $2" >"$1/vmlinuz-lts"
}

gen_set "$gen/backup" 6.18.63-0-lts
gen_set "$gen/backup.2" 6.18.62-0-lts
gen_set "$gen/backup.3" 6.18.61-0-lts
assert_eq "backup dirs newest first" "backup backup.2 backup.3" "$(alpine_diskless_backup_dirs "$gen" | words_line)"
assert_eq "previous entries list" "backup	autoupgrade-previous	Previous kernel (6.18.63-0-lts)
backup.2	autoupgrade-previous-2	Previous kernel 2 (6.18.62-0-lts)
backup.3	autoupgrade-previous-3	Previous kernel 3 (6.18.61-0-lts)" "$(alpine_diskless_prev_list "$gen")"

# A set without an autoupgrade record (written by hand) gets its release
# from its kernel image
mkdir -p "$gen/manual"
cp "$work/bzimage" "$gen/manual/vmlinuz-lts"
assert_eq "set release from the kernel image" "6.18.64-0-lts" "$(AU_TEST_UNAME_R=6.18.63-0-lts alpine_diskless_set_release "$gen/manual")"
rm -rf "$gen/manual"

# Rotation keeps DISKLESS_KEEP_SETS sets, the newest place freed
(DISKLESS_KEEP_SETS=3 alpine_diskless_rotate "$gen")
assert_eq "rotate frees backup" "backup.2 backup.3" "$(alpine_diskless_backup_dirs "$gen" | words_line)"
assert_eq "rotate moves down" "release=6.18.63-0-lts" "$(cat "$gen/backup.2/autoupgrade-set.info")"
gen_set "$gen/backup" 6.18.64-0-lts
(DISKLESS_KEEP_SETS=1 alpine_diskless_rotate "$gen")
assert_eq "rotate one set" "backup.2 backup.3" "$(alpine_diskless_backup_dirs "$gen" | words_line)"
gen_set "$gen/backup" 6.18.64-0-lts

# Several previous entries, each with its own directory and modloop
printf 'backup\tautoupgrade-previous\tPrevious kernel (6.18.64-0-lts)\nbackup.2\tautoupgrade-previous-2\tPrevious kernel 2 (6.18.63-0-lts)\n' >"$work/gen-list"
cp "$AU_FIXTURES/output/minibomb-grub.cfg" "$work/gen-grub.cfg"
bootcfg_write "$work/gen-grub.cfg" grub "$work/gen-list"
gblock=$(bootcfg_block "$work/gen-grub.cfg")
assert_contains "grub second previous entry" "$gblock" 'menuentry "Previous kernel 2 (6.18.63-0-lts)" {
multiboot2	/boot/backup.2/xen.gz ucode=scan'
assert_contains "grub second previous modloop" "$gblock" "module2		/boot/backup.2/vmlinuz-lts modloop=/boot/backup.2/modloop-lts modules="
assert_contains "grub second previous initramfs" "$gblock" "module2		/boot/backup.2/initramfs-lts"
assert_eq "grub two previous entries" 2 "$(printf '%s\n' "$gblock" | grep -c '^menuentry')"
cp "$AU_FIXTURES/output/minibomb-syslinux.cfg" "$work/gen-syslinux.cfg"
bootcfg_write "$work/gen-syslinux.cfg" syslinux "$work/gen-list"
sblock=$(bootcfg_block "$work/gen-syslinux.cfg")
assert_contains "syslinux second previous label" "$sblock" "LABEL autoupgrade-previous-2
  MENU LABEL Previous kernel 2 (6.18.63-0-lts)"
assert_contains "syslinux second previous files" "$sblock" "APPEND /boot/backup.2/xen.gz  --- /boot/backup.2/vmlinuz-lts modloop=/boot/backup.2/modloop-lts"

# Pruning removes the oldest sets while the media lacks room for the next
# update, never the newest
pout=$(
    BOOT_MIN_MB=100
    AU_ALPINE_MEDIA=sda1
    AU_CHECK_FAILS=0

    # shellcheck disable=SC2317,SC2329
    space_free_kb() {
        echo $((100 * 1024 + (4 - $(alpine_diskless_backup_dirs "$gen" | wc -l)) * 1500))
    }

    # shellcheck disable=SC2317,SC2329
    alpine_kernel_set_kb() {
        echo 1600
    }

    alpine_diskless_prune "$gen"
    alpine_diskless_backup_dirs "$gen" | words_line
)
assert_contains "prune oldest" "$pout" "removed the previous kernel set backup.3 (6.18.62-0-lts) to keep room on the boot media"
assert_contains "prune keeps newest" "$pout" "backup"
assert_not_contains "prune stops when it fits" "$pout" "removed the previous kernel set backup.2"

# Room on the media before an upgrade: what the previous sets older than
# the newest take can be made free, the oldest first, the newest stays
mkdir -p "$work/rc/media/usb/boot"

for d in backup backup.2 backup.3; do
    mkdir -p "$work/rc/media/usb/boot/$d"
    dd if=/dev/zero of="$work/rc/media/usb/boot/$d/modloop-lts" bs=1024 count=200 2>/dev/null
    echo "release=6.6.$d" >"$work/rc/media/usb/boot/$d/autoupgrade-set.info"
done

rcl() {
    (
        AU_ROOT="$work/rc"
        AU_ALPINE_MEDIA=usb
        AU_CHECK_FAILS=0
        rc_boot="$work/rc/media/usb/boot"

        # shellcheck disable=SC2317,SC2329
        alpine_diskless_media_rw() { :; }

        # shellcheck disable=SC2317,SC2329
        alpine_diskless_entries() { echo "entries written"; }

        # 1000 KiB free, and 1000 more with every set that is gone
        # shellcheck disable=SC2317,SC2329
        space_free_kb() {
            echo $(((4 - $(alpine_diskless_backup_dirs "$rc_boot" | wc -l)) * 1000))
        }

        "$@"
    )
}
rc_kb=$(rcl alpine_diskless_reclaim_kb)
assert_eq "media room: two older sets can go" yes "$([ "$rc_kb" -ge 400 ] && [ "$rc_kb" -lt 700 ] && echo yes || echo no)"
mout=$(rcl alpine_diskless_make_room 1500 && echo "room made")
assert_contains "media room: the oldest goes" "$mout" "removed the previous kernel set backup.3 (6.6.backup.3) to keep room on the boot media"
assert_not_contains "media room: no more than needed" "$mout" "removed the previous kernel set backup.2"
assert_contains "media room: the boot entries follow" "$mout" "entries written"
assert_contains "media room: made" "$mout" "room made"
mout=$(rcl alpine_diskless_make_room 9999 && echo "room made" || echo "still short")
assert_contains "media room: the next one goes" "$mout" "removed the previous kernel set backup.2"
assert_contains "media room: short with the newest left" "$mout" "still short"
assert_eq "media room: the newest stays" backup "$(alpine_diskless_backup_dirs "$work/rc/media/usb/boot" | words_line)"
assert_eq "media room: nothing left to count on" 0 "$(rcl alpine_diskless_reclaim_kb)"

# The fallback check reads each part of each set
fout=$(
    AU_ROOT="$gen-root"
    AU_ALPINE_MEDIA=sda1
    AU_TEST_UNAME_R=6.18.64-0-lts
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    mkdir -p "$gen-root/media/sda1"
    rm -rf "$gen-root/media/sda1/boot"
    cp -R "$gen" "$gen-root/media/sda1/boot"

    # shellcheck disable=SC2317,SC2329
    alpine_modloop_kver() {
        sed -n 's/^modloop //p' "$1"
    }

    echo "modloop 6.18.62-0-lts" >"$gen-root/media/sda1/boot/backup.2/modloop-lts"
    alpine_diskless_fallback_check
)
assert_contains "fallback check good set" "$fout" "[ok]   previous kernel sets on the boot media: 6.18.64-0-lts (boot/backup)"
assert_contains "fallback check bad set" "$fout" "[warn] previous kernel set boot/backup.2 (6.18.63-0-lts) does not boot: modloop is for 6.18.62-0-lts"

# Installing a set: the current one becomes boot/backup only when it is
# the running one; a modloop of another release is replaced by the running
# one, read from its loop device
iroot="$work/iroot"
rm -rf "$iroot"
mkdir -p "$iroot/media/sda1/boot/syslinux" "$iroot/proc" "$iroot/dev" "$iroot/.modloop/modules/6.18.63-0-lts" "$work/newset"
printf '/dev/loop0 /.modloop squashfs ro 0 0\n' >"$iroot/proc/mounts"
echo "running modloop 6.18.63" >"$iroot/dev/loop0"
echo "modloop 6.18.62-0-lts" >"$iroot/media/sda1/boot/modloop-lts"
echo "vmlinuz 6.18.63" >"$iroot/media/sda1/boot/vmlinuz-lts"
echo "xen 4.20" >"$iroot/media/sda1/boot/xen.gz"
echo "map 6.18.63" >"$iroot/media/sda1/boot/System.map-6.18.63-0-lts"
echo "config 6.18.63" >"$iroot/media/sda1/boot/config-6.18.63-0-lts"
printf 'DEFAULT lts\nLABEL lts\n  KERNEL /boot/syslinux/mboot.c32\n  APPEND /boot/xen.gz --- /boot/vmlinuz-lts quiet --- /boot/initramfs-lts\n' >"$iroot/media/sda1/boot/syslinux/syslinux.cfg"
echo "vmlinuz 6.18.64" >"$work/newset/vmlinuz-lts"
echo "modloop 6.18.64-0-lts" >"$work/newset/modloop-lts"
echo "xen 4.20" >"$work/newset/xen.gz"

# iinstall - install the new set on the fixture
iinstall() {
    (
        AU_ROOT="$iroot"
        AU_ALPINE_MEDIA=sda1
        AU_TEST_UNAME_R=${IUNAME:-6.18.63-0-lts}
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        AU_LOG_FILE=/dev/null
        DISKLESS_KEEP_SETS=3
        BOOT_MIN_MB=1

        # shellcheck disable=SC2317,SC2329
        alpine_modloop_kver() {
            sed -n 's/^modloop //p' "$1"
        }

        alpine_diskless_install_set "$work/newset" "${IREL:-6.18.64-0-lts}"
    )
}

iout=$(iinstall)
assert_contains "install repairs fallback modloop" "$iout" "[ok]   the modloop on the boot media was not the running one, the fallback got the running modloop"
assert_eq "install fallback modloop is the running one" "running modloop 6.18.63" "$(cat "$iroot/media/sda1/boot/backup/modloop-lts")"
assert_eq "install fallback kernel" "vmlinuz 6.18.63" "$(cat "$iroot/media/sda1/boot/backup/vmlinuz-lts")"
assert_eq "install fallback release" "release=6.18.63-0-lts" "$(cat "$iroot/media/sda1/boot/backup/autoupgrade-set.info")"
assert_eq "install new set in place" "vmlinuz 6.18.64" "$(cat "$iroot/media/sda1/boot/vmlinuz-lts")"
assert_eq "install fallback gets System.map by release" "map 6.18.63" "$(cat "$iroot/media/sda1/boot/backup/System.map-6.18.63-0-lts")"
assert_eq "install fallback gets config by release" "config 6.18.63" "$(cat "$iroot/media/sda1/boot/backup/config-6.18.63-0-lts")"
assert_contains "install previous entry with modloop" "$(bootcfg_block "$iroot/media/sda1/boot/syslinux/syslinux.cfg")" \
    "APPEND /boot/backup/xen.gz --- /boot/backup/vmlinuz-lts modloop=/boot/backup/modloop-lts quiet --- /boot/backup/initramfs-lts"

# The next one, after the reboot into 6.18.64: two previous sets
mkdir -p "$iroot/.modloop/modules/6.18.64-0-lts"
echo "vmlinuz 6.18.65" >"$work/newset/vmlinuz-lts"
echo "modloop 6.18.65-0-lts" >"$work/newset/modloop-lts"
iout=$(IUNAME=6.18.64-0-lts IREL=6.18.65-0-lts iinstall)
assert_eq "install second generation" "backup backup.2" "$(alpine_diskless_backup_dirs "$iroot/media/sda1/boot" | words_line)"
assert_eq "install second generation newest" "vmlinuz 6.18.64" "$(cat "$iroot/media/sda1/boot/backup/vmlinuz-lts")"
assert_eq "install second generation older" "vmlinuz 6.18.63" "$(cat "$iroot/media/sda1/boot/backup.2/vmlinuz-lts")"
assert_contains "install entries for both" "$iout" "boot entries for 2 previous kernel set(s) in boot/syslinux/syslinux.cfg: (6.18.64-0-lts) 2 (6.18.63-0-lts)"

# A set on the media that is not the running one (its initramfs or kernel
# is for another release) is not kept, the fallbacks stay
(
    # shellcheck disable=SC2317,SC2329
    alpine_diskless_set_mismatch() {
        printf 'initramfs\t6.18.60-0-lts\n'
    }
    IUNAME=6.18.65-0-lts IREL=6.18.66-0-lts iinstall
) >"$work/iout-bad"
assert_contains "install not running set not kept" "$(cat "$work/iout-bad")" "is not the running 6.18.65-0-lts (initramfs is for 6.18.60-0-lts): not kept as a fallback, the fallbacks stay"
assert_eq "install not running set fallbacks stay" "backup backup.2" "$(alpine_diskless_backup_dirs "$iroot/media/sda1/boot" | words_line)"

# ---- trial boot (Proxmox) ----
rm -f "$work/cmd.log"
tout=$(
    PATH="$AU_FIXTURES/bin/proxmox:$PATH"
    AU_CMD_LOG="$work/cmd.log"
    export AU_CMD_LOG
    AU_BACKEND_PREFIXES="proxmox debian"
    AU_TEST_UNAME_R=6.8.12-9-pve
    AU_LOG_FILE="$work/trial.log"
    proxmox_trial_boot_arm 6.8.12-43-pve && echo armed
    proxmox_trial_boot_confirm && echo confirmed
)
assert_eq "trial boot armed and confirmed" "armed confirmed" "$(printf '%s\n' "$tout" | words_line)"
assert_eq "trial boot commands" "proxmox-boot-tool kernel pin 6.8.12-9-pve|proxmox-boot-tool kernel pin 6.8.12-43-pve --next-boot|proxmox-boot-tool kernel unpin" \
    "$(paste -s -d '|' "$work/cmd.log")"

# ---- Xen network helpers (tools/xen-net-setup.sh) ----

# The reattach loop stops at once on TERM, not after its sleep
mkdir -p "$work/xn-bin"
printf '#!/bin/sh\nexit 0\n' >"$work/xn-bin/xl"
chmod 755 "$work/xn-bin/xl"
PATH="$work/xn-bin:$PATH" $AU_TEST_SHELL "$top/extras/xen-net/xen-vif-reattach" --interval 30 2>/dev/null &
xn_pid=$!
sleep 1
xn_t=$(date +%s)
kill -TERM "$xn_pid"
wait "$xn_pid"
assert_eq "xen-vif-reattach stops at once" yes "$([ $(($(date +%s) - xn_t)) -lt 5 ] && echo yes || echo no)"
mkdir -p "$work/xnbin"

# Stubs for the service and lbu commands: they log, pgrep finds one devd
for xn_cmd in rc-update rc-service lbu systemctl; do
    printf '#!/bin/sh\necho "%s $*" >>"%s"\n' "$xn_cmd" "$work/xn.log" >"$work/xnbin/$xn_cmd"
    chmod +x "$work/xnbin/$xn_cmd"
done

# shellcheck disable=SC2016
printf '#!/bin/sh\necho "${XN_DEVD:-123}"\n' >"$work/xnbin/pgrep"
chmod +x "$work/xnbin/pgrep"

# xn ROOT [--remove] - the setup on a test root
xn() {
    _xn_root=$1
    shift
    rm -f "$work/xn.log"
    PATH="$work/xnbin:$PATH" ROOT="$_xn_root" INIT=${XN_INIT:-openrc} \
        $AU_TEST_SHELL "$top/tools/xen-net-setup.sh" "$@" "$top/extras/xen-net" 2>&1
}

# Not Xen: nothing at all
mkdir -p "$work/xn-none/proc"
assert_eq "xen-net not xen" "" "$(xn "$work/xn-none")"

# dom0 with guests on driver domains: the reattach service, kept by lbu
xd="$work/xn-dom0"
rm -rf "$xd"
mkdir -p "$xd/proc/xen" "$xd/etc/xen/auto"
echo "control_d" >"$xd/proc/xen/capabilities"
echo "tmpfs / tmpfs rw 0 0" >"$xd/proc/mounts"
cat >"$xd/etc/xen/auto/vpn.cfg" <<'CFG'
name = "vpn"
disk = [ 'phy:/dev/zvol/vpn,xvda,w,backend=nvmehost' ]
vif = [ 'mac=00:16:3e:00:00:01,bridge=br0,backend=fw',  # the network
        'mac=00:16:3e:00:00:02,bridge=usbip' ]
CFG
printf 'name = "fw"\ndriver_domain = 1\n' >"$xd/etc/xen/auto/fw.cfg"
printf 'name = "nvmehost"\n' >"$xd/etc/xen/auto/nvmehost.cfg"
xout=$(xn "$xd")
assert_contains "xen-net dom0 section" "$xout" "Xen network"
assert_contains "xen-net dom0 installed" "$xout" "[ok]   dom0: xen-vif-reattach installed and running, for the vifs on fw"
assert_not_contains "xen-net dom0 disk backend is no vif" "$(printf '%s\n' "$xout" | grep 'xen-vif-reattach')" "nvmehost"
assert_contains "xen-net dom0 driver domains first at boot" "$xout" "[ok]   dom0: at boot fw, nvmehost first, the guests that use it when it is up"
assert_contains "xen-net dom0 driver domains first: at boot only" "$(cat "$work/xn.log")" "rc-update add xen-driver-start default"
assert_not_contains "xen-net dom0 driver domains first: not now" "$(cat "$work/xn.log")" "rc-service xen-driver-start"
assert_contains "xen-net dom0 driver domains first: kept by lbu" "$(cat "$work/xn.log")" "lbu include /etc/init.d/xen-driver-start"
mkdir -p "$xd/etc/conf.d"
echo 'XENDOMAINS_DRIVER_DOM_NAMES="nvmehost fw"' >"$xd/etc/conf.d/xendomains"
xout=$(xn "$xd")
assert_contains "xen-net dom0 driver domains: an xendomains that does it" "$xout" "[info] dom0: xendomains starts the driver domains itself and waits for them (XENDOMAINS_DRIVER_DOM_NAMES: nvmehost fw)"
assert_eq "xen-net dom0 driver domains: ours is gone then" no "$([ -e "$xd/etc/init.d/xen-driver-start" ] && echo yes || echo no)"
rm -f "$xd/etc/conf.d/xendomains"
xout=$(xn "$xd")
assert_contains "xen-net dom0 disks on a driver domain, no autoupgrade" "$xout" "[warn] dom0: guests have disks on nvmehost, but autoupgrade is not installed here"
mkdir -p "$xd/usr/local/sbin"
printf '#!/bin/sh\n' >"$xd/usr/local/sbin/autoupgrade"
chmod +x "$xd/usr/local/sbin/autoupgrade"
xout=$(xn "$xd")
assert_contains "xen-net dom0 reboot service" "$xout" "[ok]   dom0: autoupgrade-xen running: a reboot of nvmehost stops the guests on its disks first"
assert_eq "xen-net dom0 reboot initd" yes "$([ -x "$xd/etc/init.d/autoupgrade-xen" ] && echo yes || echo no)"
assert_contains "xen-net dom0 reboot service started" "$(cat "$work/xn.log")" "rc-update add autoupgrade-xen default"
assert_not_contains "xen-net dom0 mac set" "$xout" "without mac="
assert_eq "xen-net dom0 script" yes "$([ -x "$xd/usr/local/sbin/xen-vif-reattach" ] && echo yes || echo no)"
assert_eq "xen-net dom0 initd" yes "$([ -x "$xd/etc/init.d/xen-vif-reattach" ] && echo yes || echo no)"
assert_contains "xen-net dom0 service" "$(cat "$work/xn.log")" "rc-update add xen-vif-reattach default"
assert_contains "xen-net dom0 started" "$(cat "$work/xn.log")" "rc-service xen-vif-reattach restart"
assert_contains "xen-net dom0 lbu" "$(cat "$work/xn.log")" "lbu include /usr/local/sbin/xen-vif-reattach"
# lbu saves only symbolic links of /etc/init.d: the scripts are named too,
# or the services are gone after the next boot of a diskless dom0
assert_contains "xen-net dom0 lbu: the reattach service" "$(cat "$work/xn.log")" "lbu include /etc/init.d/xen-vif-reattach"
assert_contains "xen-net dom0 lbu: the reboot service" "$(cat "$work/xn.log")" "lbu include /etc/init.d/autoupgrade-xen"
echo "INTERVAL=5" >"$xd/etc/conf.d/xen-vif-reattach"
sed -i '/driver_domain/d' "$xd/etc/xen/auto/fw.cfg"
xout=$(xn "$xd")
assert_eq "xen-net dom0 keeps settings" "INTERVAL=5" "$(cat "$xd/etc/conf.d/xen-vif-reattach")"
assert_contains "xen-net dom0 driver_domain missing" "$xout" \
    "[warn] dom0: fw serves vifs but /etc/xen/auto/fw.cfg has no driver_domain = 1"
printf 'name = "web"\nvif = [ "bridge=br0,backend=fw" ]\n' >"$xd/etc/xen/auto/web.cfg"
assert_contains "xen-net dom0 no mac" "$(xn "$xd")" \
    "[warn] dom0: /etc/xen/auto/web.cfg has 1 vif(s) on a driver domain without mac="
rm -f "$xd/etc/xen/auto/web.cfg"
xout=$(xn "$xd" --remove)
assert_contains "xen-net dom0 removed" "$xout" "[ok]   dom0: xen-vif-reattach removed"
assert_eq "xen-net dom0 script gone" no "$([ -e "$xd/usr/local/sbin/xen-vif-reattach" ] && echo yes || echo no)"
rm -f "$xd/etc/xen/auto/vpn.cfg"
assert_contains "xen-net dom0 nothing to do" "$(xn "$xd")" "[info] dom0: no guest has a vif on a network driver domain"

# dom0 on systemd (Debian)
rm -rf "$xd"
mkdir -p "$xd/proc/xen" "$xd/etc/xen"
echo "control_d" >"$xd/proc/xen/capabilities"
printf "name = \"web\"\nvif = [ 'bridge=br0,backend=net' ]\n" >"$xd/etc/xen/web.cfg"
xout=$(XN_INIT=systemd xn "$xd")
assert_eq "xen-net dom0 systemd unit" yes "$([ -f "$xd/etc/systemd/system/xen-vif-reattach.service" ] && echo yes || echo no)"
assert_contains "xen-net dom0 systemd enabled" "$(cat "$work/xn.log")" "systemctl enable xen-vif-reattach"
assert_not_contains "xen-net dom0 not diskless no lbu" "$(cat "$work/xn.log")" "lbu"
assert_contains "xen-net dom0 no cfg for the driver" "$xout" "[warn] dom0: no cfg with name = \"net\""

# Driver domain: xendriverdomain moves to boot, one devd
xr="$work/xn-driver"
rm -rf "$xr"
mkdir -p "$xr/proc/xen" "$xr/etc/init.d" "$xr/etc/runlevels/default"
touch "$xr/etc/init.d/xendriverdomain" "$xr/etc/runlevels/default/xendriverdomain"
xout=$(xn "$xr")
assert_contains "xen-net driver boot" "$xout" "[ok]   driver domain: xendriverdomain added to the boot runlevel"
assert_contains "xen-net driver moved" "$(cat "$work/xn.log")" "rc-update del xendriverdomain default"
assert_contains "xen-net driver: nothing to tell dom0 with" "$xout" "[warn] driver domain: no xenstore-write here, dom0 cannot be told when it is up"
# It tells dom0 when it is up, unless it has a way of its own to do that
printf '#!/bin/sh\nexit 0\n' >"$work/xnbin/xenstore-write"
chmod +x "$work/xnbin/xenstore-write"
xout=$(xn "$xr")
assert_contains "xen-net driver: tells dom0" "$xout" "[ok]   driver domain: xen-driver-online tells dom0 when it is up"
assert_contains "xen-net driver: at every boot" "$(cat "$work/xn.log")" "rc-update add xen-driver-online default"
assert_contains "xen-net driver: and now" "$(cat "$work/xn.log")" "rc-service xen-driver-online restart"
assert_eq "xen-net driver: script and service" "yes yes" \
    "$([ -x "$xr/usr/local/sbin/xen-driver-online" ] && echo yes) $([ -x "$xr/etc/init.d/xen-driver-online" ] && echo yes)"
echo 'xenstore-write data/driver-online 1' >"$xr/etc/init.d/zfs-ok-informdom0"
xout=$(xn "$xr")
assert_contains "xen-net driver: a way of its own" "$xout" "[info] driver domain: /etc/init.d/zfs-ok-informdom0 tells dom0 that it is up (driver-online)"
assert_eq "xen-net driver: a way of its own, ours is gone" no "$([ -e "$xr/etc/init.d/xen-driver-online" ] && echo yes || echo no)"
rm -f "$xr/etc/init.d/zfs-ok-informdom0"
xn "$xr" >/dev/null
xout=$(xn "$xr" --remove)
assert_contains "xen-net driver: removed" "$xout" "[ok]   driver domain: xen-driver-online removed"
rm -f "$work/xnbin/xenstore-write"
assert_contains "xen-net driver two devd" "$(XN_DEVD="$(printf '1\n2')" xn "$xr")" "[warn] driver domain: 2 xl devd running"

# Alpine guest with mdev: vif-reup and the rule on line 1, once
xg="$work/xn-guest"
rm -rf "$xg"
mkdir -p "$xg/proc/xen" "$xg/proc/sys/kernel" "$xg/etc"
echo "/sbin/mdev" >"$xg/proc/sys/kernel/hotplug"
echo "3.24.4" >"$xg/etc/alpine-release"
printf 'SUBSYSTEM=net;INTERFACE=.*;.* root:root 600 @nameif\n' >"$xg/etc/mdev.conf"
assert_contains "xen-net guest mdev" "$(xn "$xg")" "[ok]   guest: vif-reup installed, run by mdev when a vif comes back"
xn "$xg" >/dev/null
assert_eq "xen-net guest rule first and once" "1" "$(grep -c vif-reup "$xg/etc/mdev.conf")"
assert_contains "xen-net guest rule line 1" "$(head -n 1 "$xg/etc/mdev.conf")" "@/etc/network/vif-reup \$INTERFACE"
assert_eq "xen-net guest script" yes "$([ -x "$xg/etc/network/vif-reup" ] && echo yes || echo no)"
xn "$xg" --remove >/dev/null
assert_eq "xen-net guest removed" "0 no" "$(grep -c vif-reup "$xg/etc/mdev.conf") $([ -e "$xg/etc/network/vif-reup" ] && echo yes || echo no)"
# vif-reup itself: it goes on until the interface has its address, says
# what ifdown and ifup said, and gives up after its tries
vr="$work/vr"
mkdir -p "$vr/bin" "$vr/run"
printf 'auto eth0\niface eth0 inet static\n    address 10.3.0.2/24\n\nauto eth1\niface eth1 inet manual\n' >"$vr/interfaces"
cat >"$vr/bin/stub" <<'STUB'
#!/bin/sh
# Stand-in for rc-service, ip, ifdown, ifup and logger
me=${0##*/}
echo "$me $*" >>"$VR/calls"

case "$me" in
rc-service)
    [ ! -f "$VR/booting" ]
    exit
    ;;
logger) echo "$*" >>"$VR/log" ;;
ifup)
    n=$(($(cat "$VR/ups" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$VR/ups"

    # Works from the try in $VR/works on
    if [ "$n" -lt "$(cat "$VR/works" 2>/dev/null || echo 1)" ]; then
        echo "ifup: eth0: the network is unreachable" >&2
        exit 1
    fi

    : >"$VR/addr"
    ;;
ip)
    case "$*" in
    *"addr show"*) [ -f "$VR/addr" ] && echo "2: eth0 inet 10.3.0.2/24 scope global eth0" ;;
    esac
    ;;
ping)
    # Its gateway answers from the ping in $VR/pingworks on
    n=$(($(cat "$VR/pings" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$VR/pings"
    [ "$n" -ge "$(cat "$VR/pingworks" 2>/dev/null || echo 1)" ] || exit 1
    ;;
nmcli)
    [ -f "$VR/nm" ] || exit 1

    case "$*" in
    *RUNNING*) echo running ;;
    "device connect "*) : >"$VR/addr" ;;
    esac
    ;;
esac

exit 0
STUB
chmod +x "$vr/bin/stub"

for vr_c in rc-service ip ifdown ifup logger nmcli ping; do
    ln -sf stub "$vr/bin/$vr_c"
done

vif_reup() {
    rm -f "$vr/calls" "$vr/log" "$vr/ups" "$vr/addr" "$vr/pings"
    PATH="$vr/bin:$PATH" VR="$vr" VIF_REUP_FG=1 VIF_REUP_WAIT=0 VIF_REUP_TRIES="${VR_TRIES:-4}" VIF_REUP_INTERFACES="$vr/interfaces" \
        VIF_REUP_RUN="$vr/run" $AU_TEST_SHELL "$top/extras/xen-net/vif-reup" "$@" >/dev/null 2>&1
    cat "$vr/log" 2>/dev/null
}
echo 1 >"$vr/works"
assert_eq "vif-reup: at once" "-t vif-reup eth0 configured again (try 1)" "$(vif_reup eth0)"
echo 3 >"$vr/works"
vout=$(vif_reup eth0)
assert_contains "vif-reup: what a try that failed said" "$vout" "eth0: try 1 did not do it: ifup ended 1, said: ifup: eth0: the network is unreachable"
assert_contains "vif-reup: goes on until it is configured" "$vout" "eth0 configured again (try 3)"
assert_eq "vif-reup: later tries whatever the list says" "ifdown eth0|ifup eth0|ifdown -f eth0|ifup -f eth0" "$(grep '^if' "$vr/calls" | sed -n '1,4p' | paste -s -d '|' -)"
echo 9 >"$vr/works"
assert_contains "vif-reup: given up" "$(vif_reup eth0)" "eth0: given up after 4 tries: ifdown eth0; ifup eth0 by hand"
# An interface without an address of its own: done when ifup worked
echo 1 >"$vr/works"
assert_eq "vif-reup: no address wanted" "-t vif-reup eth1 configured again (try 1)" "$(vif_reup eth1)"
assert_contains "vif-reup: no interface named" "$(vif_reup)" "called without an interface: nothing done"
: >"$vr/booting"
assert_contains "vif-reup: at boot" "$(vif_reup eth0)" "eth0: the networking service is not started, left to it"
rm -f "$vr/booting"
# An interface that ifupdown does not have: NetworkManager connects it,
# when it runs; else it is left to what configures it
assert_contains "vif-reup: neither ifupdown nor NetworkManager" "$(vif_reup eth7)" "eth7: not in $vr/interfaces and no NetworkManager runs: left to what configures it"
: >"$vr/nm"
assert_eq "vif-reup: NetworkManager" "-t vif-reup eth7 configured again (try 1)" "$(vif_reup eth7)"
assert_eq "vif-reup: NetworkManager, no ifup" "1 0" "$(grep -c '^nmcli device connect eth7' "$vr/calls") $(grep -c '^ifup' "$vr/calls")"
rm -f "$vr/nm"
# With a gateway: done when it answers a ping; configured but silent, it
# is taken down and up again (a Xen interface of kernel 7.3 can be so)
printf '\nauto eth6\niface eth6 inet static\n    address 10.3.0.6/24\n    gateway 10.3.0.1\n' >>"$vr/interfaces"
echo 1 >"$vr/works"
echo 2 >"$vr/pingworks"
vout=$(vif_reup eth6)
assert_contains "vif-reup: its gateway silent" "$vout" "eth6: try 1 configured it, but its gateway 10.3.0.1 does not answer"
assert_contains "vif-reup: down and up again until it answers" "$vout" "eth6 configured again (try 2)"
assert_contains "vif-reup: the ping on it" "$(cat "$vr/calls")" "ping -c 3 -W 1 -I eth6 10.3.0.1"
echo 99 >"$vr/pingworks"
assert_contains "vif-reup: given up when it never answers" "$(vif_reup eth6)" "eth6: given up after 4 tries"
rm -f "$vr/pingworks"
# A stanza in interfaces.d counts
mkdir -p "$vr/interfaces.d"
printf 'iface eth5 inet dhcp\n' >"$vr/interfaces.d/eth5"
assert_eq "vif-reup: a stanza in interfaces.d" "-t vif-reup eth5 configured again (try 1)" "$(vif_reup eth5)"

# Debian guest: the same script, run by udev, whether its NIC is "auto"
# or "allow-hotplug"
xb="$work/xn-debian"
rm -rf "$xb"
mkdir -p "$xb/sys/hypervisor" "$xb/etc/network"
echo xen >"$xb/sys/hypervisor/type"
printf 'auto lo\niface lo inet loopback\nauto enX0\niface enX0 inet dhcp\n' >"$xb/etc/network/interfaces"
assert_contains "xen-net debian" "$(xn "$xb")" "[ok]   guest: vif-reup installed, run by udev when a vif comes back (ifdown and ifup of enX0)"
assert_eq "xen-net debian: the script and its rule" "yes|ACTION==\"add\", SUBSYSTEM==\"net\", KERNEL==\"eth*|enX*\", RUN+=\"/etc/network/vif-reup %k\"" \
    "$([ -x "$xb/etc/network/vif-reup" ] && echo yes)|$(cat "$xb/etc/udev/rules.d/90-xen-vif-reup.rules")"
# With systemd: outside udev's event, which ends what a rule starts
mkdir -p "$xb/etc/systemd/system"
xn "$xb" >/dev/null
assert_contains "xen-net debian: through systemd-run" "$(cat "$xb/etc/udev/rules.d/90-xen-vif-reup.rules")" \
    "RUN+=\"/usr/bin/systemd-run --no-block --collect --quiet --setenv=VIF_REUP_FG=1 /etc/network/vif-reup %k\""

# The deploy runs it and counts its warnings as problems
dout=$(DEPLOY_LOG="$work/xn-deploy.log" DEPLOY_STATUS="$work/xn-status" DEPLOY_HOSTS="$work/no-hosts" \
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$xb" DESTDIR="$work/xn-dest" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check root@guest 2>&1)
assert_not_contains "deploy xen-net ok quiet in problems" "$dout" "Xen network: "
# A dom0 whose guest has its vif on a driver domain that has no cfg
xb="$work/xn-dom0w"
mkdir -p "$xb/proc/xen" "$xb/etc/xen/auto"
echo control_d >"$xb/proc/xen/capabilities"
printf 'name = "g1"\nvif = [ "mac=00:16:3e:00:00:01,bridge=br0,backend=netdd" ]\n' >"$xb/etc/xen/auto/g1.cfg"
dout=$(DEPLOY_LOG="$work/xn-deploy.log" DEPLOY_STATUS="$work/xn-status" DEPLOY_HOSTS="$work/no-hosts" \
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$xb" DESTDIR="$work/xn-dest" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check root@guest 2>&1)
assert_contains "deploy xen-net runs" "$dout" "dom0: no cfg with name = \"netdd\""
assert_contains "deploy xen-net problem" "$dout" "root@guest: Xen network: "
# A guest without anything this knows to configure its network: said,
# and no problem
xb="$work/xn-debian"
printf 'auto lo\niface lo inet loopback\n' >"$xb/etc/network/interfaces"
assert_contains "xen-net debian: nothing it knows" "$(xn "$xb")" "[info] guest: vif-reup installed; no eth or enX interface"
dout=$(DEPLOY_LOG="$work/xn-deploy.log" DEPLOY_STATUS="$work/xn-status" DEPLOY_HOSTS="$work/no-hosts" \
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$xb" DESTDIR="$work/xn-dest" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check --no-xen-net root@guest 2>&1)
assert_not_contains "deploy no-xen-net" "$dout" "Xen network"

# ---- Xen: PCI devices a PV guest lost at boot, vifs without their bridge ----

# Stand-ins: xl answers from files and logs its calls, xenstore is a
# directory ("/local/..." under xs, a guest's own paths under xs/self)
xp="$work/xp"
rm -rf "$xp"
mkdir -p "$xp/bin" "$xp/cfg"
cat >"$xp/bin/xl" <<'XL'
#!/bin/sh
case "$1" in
list) cat "$XT/list" ;;
uptime)
    echo "Name ID Uptime"
    echo "$2 1 $(cat "$XT/uptime-$2" 2>/dev/null || echo 0:10:00)"
    ;;
network-list) cat "$XT/nics-$2" 2>/dev/null ;;
pci-detach)
    echo "xl $*" >>"$XT/calls"
    echo "libxl: error: Backend not ready" >&2
    exit 1
    ;;
pci-attach)
    echo "xl $*" >>"$XT/calls"

    # The guest connects when the test says so
    if [ -f "$XT/pci-connects" ]; then
        id=$(awk -v n="$2" '$1 == n { print $2 }' "$XT/list")
        mkdir -p "$XT/xs/local/domain/0/backend/pci/$id/0"
        echo 4 >"$XT/xs/local/domain/0/backend/pci/$id/0/state"
    fi
    ;;
network-*) echo "xl $*" >>"$XT/calls" ;;
create)
    # fail-NAME: how often it does not start; says-NAME: what it writes to
    # driver-online once it runs
    [ "$2" = --quiet ] && shift
    n=$(sed -n 's/^name = "\(.*\)"$/\1/p' "$2")
    echo "xl create $n" >>"$XT/calls"
    left=$(cat "$XT/fail-$n" 2>/dev/null || echo 0)

    if [ "$left" -gt 0 ]; then
        echo $((left - 1)) >"$XT/fail-$n"
        echo "libxl: error: $n: unable to add vif devices" >&2
        exit 1
    fi

    id=$(($(awk 'NR > 1 && $2 > m { m = $2 } END { print m + 0 }' "$XT/list") + 1))
    echo "$n $id 512 1 -b---- 1.0" >>"$XT/list"

    if [ -f "$XT/says-$n" ]; then
        mkdir -p "$XT/xs/local/domain/$id/data"
        cat "$XT/says-$n" >"$XT/xs/local/domain/$id/data/driver-online"
    fi
    ;;
esac

exit 0
XL
cat >"$xp/bin/xenstore-read" <<'XR'
#!/bin/sh
case "$1" in
/*) cat "$XT/xs$1" 2>/dev/null ;;
*) cat "$XT/xs/self/$1" 2>/dev/null ;;
esac
XR
cat >"$xp/bin/xenstore-rm" <<'XM'
#!/bin/sh
echo "xenstore-rm $*" >>"$XT/calls"
rm -rf "$XT/xs$1"
XM
printf '#!/bin/sh\nexit 0\n' >"$xp/bin/logger"
chmod 755 "$xp/bin/xl" "$xp/bin/xenstore-read" "$xp/bin/xenstore-rm" "$xp/bin/logger"
cat >"$xp/cfg/fw.cfg" <<'CFG'
name = "fw"
driver_domain = 1
pci = [ '06:00.0,permissive=1',   # the network card
        'bdf=07:00.1' ]
CFG
cat >"$xp/cfg/vpn.cfg" <<'CFG'
name = "vpn"
vif = [ 'mac=00:16:3e:00:00:01,bridge=br0,backend=fw',
        'mac=00:16:3e:00:00:02,bridge=usbip' ]
CFG
printf 'name = "win"\ntype = "hvm"\npci = [ "08:00.0" ]\n' >"$xp/cfg/win.cfg"

# xp_reset - the usual state: fw is domain 7 with its PCI devices
# connected, vpn domain 8 with its vif on fw and on its bridge, win an HVM
# guest whose PCI backend never connects (it has no frontend)
xp_reset() {
    rm -rf "$xp/xs" "$xp/calls" "$xp/pci-connects" "$xp"/uptime-*
    mkdir -p "$xp/xs/local/domain/0/backend/pci/7/0" "$xp/xs/local/domain/7/device/pci/0" \
        "$xp/xs/local/domain/0/backend/pci/9/0" "$xp/xs/local/domain/7/backend/vif/8/0"
    echo 4 >"$xp/xs/local/domain/0/backend/pci/7/0/state"
    echo 4 >"$xp/xs/local/domain/7/device/pci/0/state"
    echo 2 >"$xp/xs/local/domain/0/backend/pci/9/0/state"
    echo 4 >"$xp/xs/local/domain/7/backend/vif/8/0/state"
    printf 'Name ID Mem VCPUs State Time(s)\nDomain-0 0 4096 4 r----- 100.0\nfw 7 512 2 -b---- 10.0\nvpn 8 512 2 -b---- 10.0\nwin 9 512 2 -b---- 10.0\n' >"$xp/list"
    printf 'Idx BE Mac\n0 7 00:16:3e:00:00:01\n1 0 00:16:3e:00:00:02\n' >"$xp/nics-vpn"
    : >"$xp/calls"
}

# xp_lost - fw's PCI frontend failed at boot
xp_lost() {
    echo 6 >"$xp/xs/local/domain/0/backend/pci/7/0/state"
    echo "${1:-6}" >"$xp/xs/local/domain/7/device/pci/0/state"
}

# xvr OPTION... - xen-vif-reattach on that state
xvr() {
    XT="$xp" CFG_DIRS="$xp/cfg" XVR_RECHECK=0 PATH="$xp/bin:$PATH" \
        $AU_TEST_SHELL "$top/extras/xen-net/xen-vif-reattach" "$@" 2>&1
}

# xvr_bg OPTION... - the same as the process itself, for a run in the
# background that the test ends with TERM
xvr_bg() {
    XT="$xp" CFG_DIRS="$xp/cfg" XVR_RECHECK=0 PATH="$xp/bin:$PATH" \
        exec $AU_TEST_SHELL "$top/extras/xen-net/xen-vif-reattach" "$@" 2>&1
}

xp_reset
assert_eq "pci heal: all connected, nothing done" "|" "$(xvr --once)|$(cat "$xp/calls")"
xp_lost
xout=$(xvr --once)
assert_contains "pci heal: said" "$xout" "fw: its PCI devices are not connected 600s after its start (backend state 6, frontend state 6): giving it its PCI devices again (try 1 of 3)"
assert_eq "pci heal: taken away, both ends removed, given again as in the config" \
    "xl pci-detach fw 06:00.0|xl pci-detach fw 07:00.1|xenstore-rm /local/domain/0/backend/pci/7|xenstore-rm /local/domain/7/device/pci|xl pci-attach fw 06:00.0,permissive=1|xl pci-attach fw bdf=07:00.1" \
    "$(paste -s -d '|' "$xp/calls")"
assert_not_contains "pci heal: what the detach said is not shown" "$xout" "Backend not ready"
assert_not_contains "pci heal: an HVM guest is left alone" "$(cat "$xp/calls")" "win"
# While fw is without its network card, the vifs on it are left alone
assert_not_contains "pci heal: no vif attached to a backend without its card" "$(cat "$xp/calls")" "network-attach"
xp_reset
xp_lost
xout=$(xvr --once --dry-run)
assert_contains "pci heal: dry run" "$xout" "dry run: xl pci-attach fw 06:00.0,permissive=1"
assert_eq "pci heal: dry run does nothing" "" "$(cat "$xp/calls")"
assert_eq "pci heal: --pci-settle 0 turns it off" "" "$(xvr --once --pci-settle 0 | grep PCI)$(cat "$xp/calls")"
# The guest's kernel leaves the frontend at state 3 when it drops the
# device; the backend may be connected all the same
xp_reset
echo 3 >"$xp/xs/local/domain/7/device/pci/0/state"
assert_contains "pci heal: frontend left at 3, backend connected" "$(xvr --once)" \
    "fw: its PCI devices are not connected 600s after its start (backend state 4, frontend state 3): giving it its PCI devices again (try 1 of 3)"
assert_not_contains "pci heal: frontend left at 3, no vif attached meanwhile" "$(cat "$xp/calls")" "network-attach"
# A device added or removed while the guest runs passes through 7 and 8
xp_reset
echo 7 >"$xp/xs/local/domain/7/device/pci/0/state"
assert_eq "pci heal: a frontend that reconfigures is left alone" "" "$(xvr --once)$(cat "$xp/calls")"
xp_reset
xp_lost
# A guest that just started, a paused one
echo "0:00:10" >"$xp/uptime-fw"
assert_eq "pci heal: not in the first 20 seconds" "" "$(xvr --once)$(cat "$xp/calls")"
rm -f "$xp/uptime-fw"
sed -i 's/^fw 7 512 2 -b----/fw 7 512 2 --p---/' "$xp/list"
assert_eq "pci heal: not a paused guest" "" "$(xvr --once)$(cat "$xp/calls")"
# A frontend that has not started at all (state 1) is a slow boot: three
# times as long
xp_reset
xp_lost 1
echo "0:00:30" >"$xp/uptime-fw"
assert_eq "pci heal: a frontend not started yet gets a minute" "" "$(xvr --once)$(cat "$xp/calls")"
echo "0:01:05" >"$xp/uptime-fw"
assert_contains "pci heal: after that minute" "$(xvr --once)" "(backend state 6, frontend state 1): giving it its PCI devices again"
# The loop: it connects at the first try, and that is said once
xp_reset
xp_lost
touch "$xp/pci-connects"
xvr_bg --interval 1 --pci-settle 1 >"$xp/out" &
xp_pid=$!
sleep 4
kill -TERM "$xp_pid"
wait "$xp_pid"
assert_eq "pci heal: one try when it connects" "2 1" \
    "$(grep -c 'pci-attach' "$xp/calls") $(grep -c 'fw: its PCI devices are connected again (try 1)' "$xp/out")"
# The whole of a boot at which it happens: fw is new (the vif of vpn
# still points at its old ID 3) and lost its card. The card is given
# again, and once fw had its time the vif is attached; the script goes on
# after it (it stopped right after the heal, at the mark it had written)
xp_reset
xp_lost 3
touch "$xp/pci-connects"
printf 'Idx BE Mac\n0 3 00:16:3e:00:00:01\n1 0 00:16:3e:00:00:02\n' >"$xp/nics-vpn"
xvr_bg --interval 1 --pci-settle 1 --settle 2 >"$xp/out" &
xp_pid=$!
sleep 6
assert_eq "pci heal: the script still runs after a heal" yes "$(kill -0 "$xp_pid" 2>/dev/null && echo yes || echo no)"
kill -TERM "$xp_pid" 2>/dev/null
wait "$xp_pid"
assert_contains "pci heal: then the vifs on it" "$(cat "$xp/out")" "vpn: vif 0 points to old backend domain 3, fw is now 7: attaching it again"
assert_eq "pci heal: the card first, the vif after" "pci-attach pci-attach network-detach network-attach" \
    "$(awk '$2 ~ /attach|network-detach/ && $2 != "pci-detach" { print $2 }' "$xp/calls" | sed -n '1,4p' | paste -s -d ' ' -)"
assert_not_contains "pci heal: no error of the shell" "$(cat "$xp/out")" "Illegal number"
# While xendomains starts the guests: the card is given again, the vifs wait
# until it is done; while it stops them nothing is touched
mkdir -p "$xp/rc/starting" "$xp/rc/stopping"
: >"$xp/rc/starting/xendomains"
xp_reset
xp_lost 3
touch "$xp/pci-connects"
printf 'Idx BE Mac\n0 3 00:16:3e:00:00:01\n1 0 00:16:3e:00:00:02\n' >"$xp/nics-vpn"
XVR_RC="$xp/rc" xvr_bg --interval 1 --pci-settle 1 --settle 1 >"$xp/out" &
xp_pid=$!
sleep 5
assert_contains "pci heal: while the guests are started" "$(cat "$xp/calls")" "xl pci-attach fw 06:00.0"
assert_not_contains "pci heal: no vif while the guests are started" "$(cat "$xp/calls")" "network-"
rm -f "$xp/rc/starting/xendomains"
sleep 3
kill -TERM "$xp_pid" 2>/dev/null
wait "$xp_pid"
assert_contains "pci heal: the vifs when they all are" "$(cat "$xp/calls")" "xl network-attach vpn"
xp_reset
xp_lost
: >"$xp/rc/stopping/xendomains"
XVR_RC="$xp/rc" xvr_bg --interval 1 --pci-settle 1 --settle 1 >"$xp/out" &
xp_pid=$!
sleep 3
kill -TERM "$xp_pid" 2>/dev/null
wait "$xp_pid"
assert_eq "pci heal: nothing while the guests are stopped" "" "$(cat "$xp/calls")"
rm -rf "$xp/rc"
assert_eq "pci heal: the service comes before the guests" "1 0 1" \
    "$(grep -c '^    before xendomains' "$top/extras/xen-net/xen-vif-reattach.initd") $(grep -c '^ *after xendomains' "$top/extras/xen-net/xen-vif-reattach.initd") $(grep -c '^Before=xendomains.service' "$top/extras/xen-net/xen-vif-reattach.service")"
# It never connects: three tries, then given up, said once
xp_reset
xp_lost
xvr_bg --interval 1 --pci-settle 1 >"$xp/out" &
xp_pid=$!
sleep 8
kill -TERM "$xp_pid"
wait "$xp_pid"
assert_eq "pci heal: three tries, then given up" "6 1" \
    "$(grep -c 'pci-attach' "$xp/calls") $(grep -c 'fw: its PCI devices are still not connected after 3 tries: given up until fw starts again' "$xp/out")"

# A vif on the right backend that the backend never put on its bridge
xp_reset
echo 2 >"$xp/xs/local/domain/7/backend/vif/8/0/state"
echo connected >"$xp/xs/local/domain/7/backend/vif/8/0/hotplug-status"
assert_eq "vif: on its bridge, the guest's side not up yet: left alone" "" "$(xvr --once)$(cat "$xp/calls")"
echo error >"$xp/xs/local/domain/7/backend/vif/8/0/hotplug-status"
xout=$(xvr --once)
assert_contains "vif: not on its bridge" "$xout" "vpn: vif 0 is on fw (domain 7) but was not put on its bridge there (hotplug-status: error): attaching it again (try 1 of 3)"
assert_eq "vif: detached and attached at its position" \
    "xl network-detach vpn 0|xl network-attach vpn mac=00:16:3e:00:00:01 bridge=br0 backend=fw devid=0" "$(paste -s -d '|' "$xp/calls")"
# The loop takes it at the second sighting, three times, then gives up
: >"$xp/calls"
rm -f "$xp/xs/local/domain/7/backend/vif/8/0/hotplug-status"
xvr_bg --interval 1 >"$xp/out" &
xp_pid=$!
sleep 14
kill -TERM "$xp_pid"
wait "$xp_pid"
assert_eq "vif: three tries, then given up" "3 1" \
    "$(grep -c 'network-attach' "$xp/calls") $(grep -c 'vpn: vif 0 is still not on its bridge in fw after 3 tries: given up' "$xp/out")"
assert_contains "vif: without a status" "$(cat "$xp/out")" "(hotplug-status: none)"
# What it did before: a vif on the old ID of the backend, a missing vif
xp_reset
printf 'Idx BE Mac\n0 3 00:16:3e:00:00:01\n1 0 00:16:3e:00:00:02\n' >"$xp/nics-vpn"
assert_contains "vif: old backend" "$(xvr --once)" "vpn: vif 0 points to old backend domain 3, fw is now 7: attaching it again"
assert_eq "vif: old backend, detached and attached" "xl network-detach vpn 0|xl network-attach vpn mac=00:16:3e:00:00:01 bridge=br0 backend=fw devid=0" \
    "$(paste -s -d '|' "$xp/calls")"
: >"$xp/calls"
printf 'Idx BE Mac\n1 0 00:16:3e:00:00:02\n' >"$xp/nics-vpn"
assert_contains "vif: missing" "$(xvr --once)" "vpn: vif 0 (fw) is missing: attaching it"
assert_eq "vif: missing, attached only" "xl network-attach vpn mac=00:16:3e:00:00:01 bridge=br0 backend=fw devid=0" "$(cat "$xp/calls")"

# At boot: the driver domains first, one that uses another after it, each
# waited for until it says that it is up; then xendomains, and what it
# could not start is tried again
mkdir -p "$xp/auto" "$xp/rc/starting" "$xp/rc/started" "$xp/rc/failed"
printf 'name = "afw"\ndisk = [ "phy:/dev/zvol/a,xvda,w,backend=stor" ]\n' >"$xp/auto/00-afw.cfg"
printf 'name = "dhcp"\nvif = [ "mac=00:16:3e:00:00:01,bridge=br0,backend=afw" ]\n' >"$xp/auto/dhcp.cfg"
printf 'name = "plain"\n' >"$xp/auto/plain.cfg"
printf 'name = "stor"\n' >"$xp/auto/stor.cfg"
printf '# a comment\nAUTODIR=%s\n' "$xp/auto" >"$xp/xendomains.conf"
xb_reset() {
    rm -rf "$xp/xs" "$xp"/fail-* "$xp"/says-* "$xp"/uptime-* "$xp"/rc/*/xendomains
    printf 'Name ID Mem VCPUs State Time(s)\nDomain-0 0 4096 4 r----- 100.0\n' >"$xp/list"
    : >"$xp/calls"
}
xvd() {
    XENDOMAINS_CONF="$xp/xendomains.conf" xvr --start-drivers "$@"
}
xb_reset
echo 1 >"$xp/says-stor"
echo 1 >"$xp/says-afw"
xout=$(xvd)
assert_eq "drivers first: only those others use, the lower one before" "xl create stor|xl create afw" "$(paste -s -d '|' "$xp/calls")"
assert_contains "drivers first: up" "$xout" "afw: up after 0s"
# It says 0 while it boots, and 1 when it is up: the next one waits
xb_reset
echo 0 >"$xp/says-stor"
echo 1 >"$xp/says-afw"
(
    sleep 3
    echo "stor is up" >>"$xp/calls"
    echo 1 >"$xp/xs/local/domain/1/data/driver-online"
) &
xout=$(xvd)
wait
assert_eq "drivers first: the next one when the one below is up" "xl create stor|stor is up|xl create afw" "$(paste -s -d '|' "$xp/calls")"
# One that never gets there, one that says nothing, one that is not there
xb_reset
echo 0 >"$xp/says-stor"
echo 1 >"$xp/fail-afw"
xout=$(xvd --driver-wait 2)
assert_contains "drivers first: not for ever" "$xout" "stor: not up after 2s: going on"
assert_contains "drivers first: one that does not start" "$xout" "afw: not started: libxl: error: afw: unable to add vif devices"
xb_reset
xout=$(xvd)
assert_contains "drivers first: one that says nothing" "$xout" "stor: it does not say when it is up (a deploy of autoupgrade to it brings that): going on 600s after its start"
echo "XENDOMAINS_DRIVER_DOM_NAMES=\"stor afw\"" >>"$xp/xendomains.conf"
xb_reset
assert_contains "drivers first: an xendomains that does it itself" "$(xvd)" "starts the driver domains itself"
assert_eq "drivers first: left to it" "" "$(cat "$xp/calls")"
sed -i '$d' "$xp/xendomains.conf"

# What xendomains could not start. xvm UPTIME SECONDS - the service from a
# boot on, xendomains done after a second
xvm() {
    echo "$1.00 1.00" >"$xp/uptime"
    : >"$xp/rc/starting/xendomains"
    XVR_RC="$xp/rc" XVR_UPTIME="$xp/uptime" XVR_RETRY=1 XENDOMAINS_CONF="$xp/xendomains.conf" xvr_bg --interval 1 >"$xp/out" &
    xvm_pid=$!
    sleep 1
    rm -f "$xp/rc/starting/xendomains"
    : >"$xp/rc/${3:-started}/xendomains"
    sleep "$2"
    kill -TERM "$xvm_pid"
    wait "$xvm_pid"
}
xb_reset
printf 'stor 1 512 1 -b---- 1.0\nafw 2 512 1 -b---- 1.0\nplain 3 512 1 -b---- 1.0\n' >>"$xp/list"
echo 1 >"$xp/fail-dhcp"
xvm 60 6 failed
assert_eq "not started at boot: tried until it runs, once then" "xl create dhcp|xl create dhcp" "$(paste -s -d '|' "$xp/calls")"
assert_contains "not started at boot: said" "$(cat "$xp/out")" "dhcp: it did not start at this boot: starting it again (try 1 of 5)"
# Its driver domain says that it is not up yet: not before that
xb_reset
printf 'stor 1 512 1 -b---- 1.0\nafw 2 512 1 -b---- 1.0\nplain 3 512 1 -b---- 1.0\n' >>"$xp/list"
mkdir -p "$xp/xs/local/domain/2/data"
echo 0 >"$xp/xs/local/domain/2/data/driver-online"
xvm 60 3
assert_eq "not started at boot: not while its driver domain is not up" "" "$(cat "$xp/calls")"
# One that ran and was stopped since is left alone, and long after a boot
# nothing is started at all
xb_reset
printf 'stor 1 512 1 -b---- 1.0\nafw 2 512 1 -b---- 1.0\nplain 3 512 1 -b---- 1.0\ndhcp 4 512 1 -b---- 1.0\n' >>"$xp/list"
(
    sleep 3
    sed -i '/^plain /d' "$xp/list"
) &
xvm 60 6
wait
assert_eq "not started at boot: one that was stopped is no such guest" "" "$(cat "$xp/calls")"
xb_reset
xvm 86400 3
assert_eq "not started at boot: only after a boot" "" "$(cat "$xp/calls")"
# Five tries
xb_reset
printf 'stor 1 512 1 -b---- 1.0\nafw 2 512 1 -b---- 1.0\ndhcp 3 512 1 -b---- 1.0\n' >>"$xp/list"
echo 99 >"$xp/fail-plain"
xvm 60 13
assert_eq "not started at boot: five tries" "5 1" "$(grep -c 'xl create plain' "$xp/calls") $(grep -c 'plain: given up' "$xp/out")"

# The driver domain: tells dom0
cat >"$xp/bin/xenstore-write" <<'XW'
#!/bin/sh
echo "$*" >>"$XT/calls"
XW
chmod 755 "$xp/bin/xenstore-write"
xdo() {
    XT="$xp" PATH="$xp/bin:$PATH" DEVD="${2:-yes}" PCI_WAIT="${3:-/nonexistent}" $AU_TEST_SHELL "$top/extras/xen-net/xen-driver-online" "$1" 2>&1
    echo "rc=$?"
}
: >"$xp/calls"
assert_eq "driver online: told" "rc=0 data/driver-online 1" "$(xdo 1) $(cat "$xp/calls")"
: >"$xp/calls"
printf '#!/bin/sh\nexit 1\n' >"$xp/pci-missing"
chmod 755 "$xp/pci-missing"
assert_contains "driver online: not without its PCI device" "$(xdo 1 yes "$xp/pci-missing")" "a PCI device of this guest is missing"
assert_eq "driver online: then nothing is told" "" "$(cat "$xp/calls")"
assert_contains "driver online: not yet, whatever is there" "$(xdo 0 no "$xp/pci-missing")$(cat "$xp/calls")" "rc=0data/driver-online 0"

# xen-pci-wait in the guest
# xpw OPTION... - on the test's /sys; XP_XS=1 with the xenstore tools
xpw() {
    if [ "${XP_XS:-0}" = 1 ]; then
        XT="$xp" SYS="$xp/sys" PATH="$xp/bin:$PATH" $AU_TEST_SHELL "$top/extras/xen-net/xen-pci-wait" "$@" 2>&1
    else
        XT="$xp" SYS="$xp/sys" PATH="$xp/nobin:$PATH" $AU_TEST_SHELL "$top/extras/xen-net/xen-pci-wait" "$@" 2>&1
    fi

    echo "rc=$?"
}

rm -rf "$xp/sys" "$xp/xs"
mkdir -p "$xp/sys/hypervisor" "$xp/sys/bus/pci/devices" "$xp/nobin" "$xp/xs/self/device/pci/0" "$xp/xs/be"
echo HVM >"$xp/sys/hypervisor/guest_type"
assert_eq "pci wait: not a PV guest" "rc=0" "$(xpw --timeout 1)"
echo PV >"$xp/sys/hypervisor/guest_type"
# Without the xenstore tools: only when the kernel has seen a frontend
printf '#!/bin/sh\ncat "%s/kmsg" 2>/dev/null\n' "$xp" >"$xp/nobin/dmesg"
chmod +x "$xp/nobin/dmesg"
cp "$xp/nobin/dmesg" "$xp/bin/dmesg"
xout=$(xpw --timeout 60)
assert_contains "pci wait: no frontend, nothing to wait for" "$xout" "the kernel knows of no PCI device for this guest: nothing to wait for"
assert_contains "pci wait: no frontend, status" "$xout" "rc=0"
assert_not_contains "pci wait: no frontend, no wait" "$xout" "waiting up to"
echo "pcifront pci-0: xenbus: state reset occurred (xenstore state 1, local state 3), reconnecting" >"$xp/kmsg"
assert_contains "pci wait: a frontend that failed" "$(xpw --timeout 1)" "waiting up to 1s"
rm -f "$xp/kmsg"
mkdir -p "$xp/sys/bus/xen/devices/pci-0"
xout=$(xpw --timeout 2)
assert_contains "pci wait: waits" "$xout" "xen-pci-wait: 0 of 1 PCI device(s) here, waiting up to 2s for dom0 to give them again"
assert_contains "pci wait: not there in time" "$xout" "still 0 of 1 PCI device(s) after 2s: going on without"
assert_contains "pci wait: not there in time, status" "$xout" "rc=1"
(
    sleep 1
    mkdir -p "$xp/sys/bus/pci/devices/0000:00:00.0"
) &
xout=$(xpw --timeout 10)
wait
assert_contains "pci wait: the device came" "$xout" "1 PCI device(s) here after"
assert_contains "pci wait: the device came, status" "$xout" "rc=0"
assert_eq "pci wait: there from the start, nothing said" "rc=0" "$(xpw --timeout 10)"
# A network card needs its interface too
echo 0x020000 >"$xp/sys/bus/pci/devices/0000:00:00.0/class"
assert_contains "pci wait: a network card without its interface" "$(xpw --timeout 1)" "no interface yet for the network card(s) 0000:00:00.0: going on"
mkdir -p "$xp/sys/bus/pci/devices/0000:00:00.0/net/eth0"
assert_eq "pci wait: the interface is there" "rc=0" "$(xpw --timeout 1)"
# With the xenstore tools: as many devices as the backend has, none when
# the guest is given none
echo 7 >"$xp/xs/self/domid"
echo /be >"$xp/xs/self/device/pci/0/backend"
echo 2 >"$xp/xs/be/num_devs"
assert_contains "pci wait: as many as xenstore says" "$(XP_XS=1 xpw --timeout 1)" "1 of 2 PCI device(s) here"
rm -rf "$xp/xs/self/device" "$xp/sys/bus/pci/devices/0000:00:00.0"
assert_eq "pci wait: no PCI device given to this guest" "rc=0" "$(XP_XS=1 xpw --timeout 5)"

# The service is not failed when they did not come: OpenRC would start it
# again in the next runlevel and wait as long once more
pwi() (
    # shellcheck disable=SC2317,SC2329
    ebegin() { :; }
    # shellcheck disable=SC2317,SC2329
    ewarn() { echo "warn: $*"; }
    # shellcheck disable=SC2317,SC2329
    eend() { return "$1"; }
    eval "$(sed -n '/^start() {/,/^}/p' "$top/extras/xen-net/xen-pci-wait.initd" | sed "s,/usr/local/sbin/xen-pci-wait,$1,")"
    start
    echo "rc=$?"
)
assert_eq "pci wait service: they did not come, not failed" "warn: The boot goes on without the PCI devices of this guest|rc=0" "$(pwi false | paste -s -d '|' -)"
assert_eq "pci wait service: they are there" "rc=0" "$(pwi true)"

# The setup: a PV guest with a PCI frontend gets xen-pci-wait in the boot
# runlevel, kept by lbu on diskless
xg="$work/xn-pci"
rm -rf "$xg"
mkdir -p "$xg/proc/xen" "$xg/etc" "$xg/sys/hypervisor" "$xg/sys/bus/xen/devices/pci-0"
echo "3.25.0" >"$xg/etc/alpine-release"
echo "tmpfs / tmpfs rw 0 0" >"$xg/proc/mounts"
echo PV >"$xg/sys/hypervisor/guest_type"
xout=$(xn "$xg")
assert_contains "xen-net pci guest" "$xout" "[ok]   guest: xen-pci-wait installed: this guest is given PCI devices, its boot waits for them before networking"
assert_eq "xen-net pci guest: script and service" "yes yes" \
    "$([ -x "$xg/usr/local/sbin/xen-pci-wait" ] && echo yes) $([ -x "$xg/etc/init.d/xen-pci-wait" ] && echo yes)"
assert_contains "xen-net pci guest: boot runlevel" "$(cat "$work/xn.log")" "rc-update add xen-pci-wait boot"
assert_not_contains "xen-net pci guest: not in sysinit" "$(cat "$work/xn.log")" "rc-update add xen-pci-wait sysinit"
assert_eq "xen-net pci guest: others wait for it without a limit" 1 "$(grep -c '^    keyword -timeout' "$xg/etc/init.d/xen-pci-wait")"
assert_not_contains "xen-net pci guest: not started now" "$(cat "$work/xn.log")" "rc-service xen-pci-wait"
assert_contains "xen-net pci guest: lbu, the script" "$(cat "$work/xn.log")" "lbu include /usr/local/sbin/xen-pci-wait"
assert_contains "xen-net pci guest: lbu, the service" "$(cat "$work/xn.log")" "lbu include /etc/init.d/xen-pci-wait"
# The pools are imported in sysinit: the wait has to be there, and an
# older install moves
mkdir -p "$xg/etc/runlevels/sysinit" "$xg/etc/runlevels/boot"
touch "$xg/etc/runlevels/sysinit/zfs-import" "$xg/etc/runlevels/boot/xen-pci-wait"
xn "$xg" >/dev/null
assert_contains "xen-net pci guest: with zfs-import in sysinit" "$(cat "$work/xn.log")" "rc-update add xen-pci-wait sysinit"
assert_contains "xen-net pci guest: moved out of boot" "$(cat "$work/xn.log")" "rc-update del xen-pci-wait boot"
rm -rf "$xg/etc/runlevels"
xout=$(xn "$xg" --remove)
assert_contains "xen-net pci guest: removed" "$xout" "[ok]   xen-pci-wait removed"
assert_eq "xen-net pci guest: gone" "no no" \
    "$([ -e "$xg/usr/local/sbin/xen-pci-wait" ] && echo yes || echo no) $([ -e "$xg/etc/init.d/xen-pci-wait" ] && echo yes || echo no)"
assert_contains "xen-net pci guest: out of the runlevel" "$(cat "$work/xn.log")" "rc-update del xen-pci-wait boot"
# A driver domain with the device, on systemd
mkdir -p "$xg/etc/init.d"
touch "$xg/etc/init.d/xendriverdomain"
xout=$(XN_INIT=systemd xn "$xg")
assert_contains "xen-net pci driver domain" "$xout" "[ok]   driver domain: xen-pci-wait installed"
assert_eq "xen-net pci driver domain: unit" yes "$([ -f "$xg/etc/systemd/system/xen-pci-wait.service" ] && echo yes || echo no)"
assert_contains "xen-net pci driver domain: enabled" "$(cat "$work/xn.log")" "systemctl enable xen-pci-wait"
# Not in an HVM guest, which has PCI devices of its own, nor in a guest
# without any
rm -rf "${xg:?}/usr" "$xg/etc/init.d" "$xg/etc/systemd" "$xg/sys/bus/xen"
mkdir -p "$xg/sys/bus/pci/devices/0000:00:01.0"
echo HVM >"$xg/sys/hypervisor/guest_type"
assert_not_contains "xen-net pci: not an HVM guest" "$(xn "$xg")" "xen-pci-wait"
echo PV >"$xg/sys/hypervisor/guest_type"
assert_contains "xen-net pci: a PV guest with a PCI device" "$(xn "$xg")" "xen-pci-wait installed"
# Its devices were taken away: the wait goes with the next deploy
rm -rf "$xg/sys/bus/pci"
assert_contains "xen-net pci: a guest that has none any more" "$(xn "$xg")" "[ok]   guest: it is given no PCI devices any more: xen-pci-wait removed"
assert_contains "xen-net pci: none any more, out of the runlevel" "$(cat "$work/xn.log")" "rc-update del xen-pci-wait boot"
assert_eq "xen-net pci: none any more, the files" "no no" \
    "$([ -e "$xg/usr/local/sbin/xen-pci-wait" ] && echo yes || echo no) $([ -e "$xg/etc/init.d/xen-pci-wait" ] && echo yes || echo no)"
assert_not_contains "xen-net pci: a guest without" "$(xn "$xg")" "xen-pci-wait"
# dom0: a PV guest with PCI devices is reason enough for xen-vif-reattach
xd="$work/xn-dom0-pci"
rm -rf "$xd"
mkdir -p "$xd/proc/xen" "$xd/etc/xen/auto"
echo "control_d" >"$xd/proc/xen/capabilities"
cp "$xp/cfg/win.cfg" "$xd/etc/xen/auto/win.cfg"
assert_contains "xen-net dom0: an HVM guest with PCI devices is none" "$(xn "$xd")" "[info] dom0: no guest has a vif on a network driver domain and no PV guest has PCI devices"
cp "$xp/cfg/fw.cfg" "$xd/etc/xen/auto/fw.cfg"
printf 'name = "st"\npci = [\n    "09:00.0" ]\n' >"$xd/etc/xen/auto/st.cfg"
printf 'name = "none"\npci = [ ]\n' >"$xd/etc/xen/auto/none.cfg"
assert_contains "xen-net dom0: PV guests with PCI devices" "$(xn "$xd")" "[ok]   dom0: xen-vif-reattach installed and running, for the PCI devices of fw, st"
cp "$xp/cfg/vpn.cfg" "$xd/etc/xen/auto/vpn.cfg"
assert_contains "xen-net dom0: vifs and PCI devices" "$(xn "$xd")" "[ok]   dom0: xen-vif-reattach installed and running, for the vifs on fw and the PCI devices of fw, st"
assert_contains "xen-net dom0: the service gets the PCI setting" "$(cat "$xd/etc/init.d/xen-vif-reattach")" "--pci-settle \${PCI_SETTLE:-20}"

# ---- what the notifications need (--install-deps) ----

# Every mode main handles gets past the check for unbuilt modes
au_built=$(sed -n '/Refuse modes that are planned/,/esac/p' "$top/src/autoupgrade.sh" | sed -n 's/^ *\(run |.*\)) ;;$/ \1 /p' | tr -d '|')

# shellcheck disable=SC2016
au_handled=$(sed -n '/^main() {/,/^}/p' "$top/src/autoupgrade.sh" |
    sed -n -e 's/^    \([a-z-]*\))$/\1/p' -e 's/.*"\$AU_MODE" = \([a-z-]*\) .*/\1/p' | sort -u)

for au_m in $au_handled; do
    assert_contains "mode $au_m is built" "$au_built" " $au_m "
done
mkdir -p "$work/idbin"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "apk $*" >>"%s"\n' "$work/id.log" >"$work/idbin/apk"
chmod +x "$work/idbin/apk"

# idrun MAIL_TO TRANSPORT WEBHOOK - --install-deps without curl and any
# DNS tool on an Alpine host
idrun() {
    (
        PATH="$work/idbin:$PATH"
        AU_ROOT="$work/idroot"
        AU_BACKEND="alpine-sys"
        AU_BACKEND_PREFIXES="alpine"
        AU_LOG_FILE="$work/id-run.log"
        MAIL_TO=$1
        MAIL_TRANSPORT=$2
        WEBHOOK_URL=$3
        DOH_URL=""
        # shellcheck disable=SC2317,SC2329
        have() {
            case "$1" in
            curl | dig | drill | host | nslookup) return 1 ;;
            esac

            command -v "$1" >/dev/null 2>&1
        }
        install_deps_main
    )
}

mkdir -p "$work/idroot"
rm -f "$work/id.log"
assert_eq "install-deps nothing" "install-deps: nothing needed" "$(idrun "" auto "")"
assert_eq "install-deps nothing for sendmail" "install-deps: nothing needed" "$(idrun me@example.org sendmail "")"
assert_eq "install-deps nothing installed" no "$([ -e "$work/id.log" ] && echo yes || echo no)"
assert_eq "install-deps curl" "install-deps: installed curl (needed by the notifications)" "$(idrun me@example.org submission "")"
assert_eq "install-deps apk" "apk add -q curl" "$(cat "$work/id.log")"
assert_contains "install-deps webhook" "$(idrun "" auto https://hook.example.org/x)" "installed curl"
rm -f "$work/id.log"
assert_eq "install-deps mx" "install-deps: installed curl bind-tools (needed by the notifications)" "$(idrun me@example.org mx "")"

# A process the kernel killed for lack of memory during the upgrade
mkdir -p "$work/oomroot/proc"
printf 'MemTotal:         503808 kB\nSwapTotal:             0 kB\n' >"$work/oomroot/proc/meminfo"
oom_note() {
    (
        # shellcheck disable=SC2317,SC2329
        dmesg() {
            printf '[  100.000000] Out of memory: Killed process 11 (old) total-vm:1kB\n'
            printf '[ 2000.123456] Out of memory: Killed process 12000 (apk) total-vm:91234kB\n'
        }
        AU_ROOT="$work/oomroot"
        AU_BACKEND=alpine-sys
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        run_oom_note "$1"
    )
}
assert_eq "oom note" "  [FAIL] out of memory: the kernel killed apk during the upgrade (492 MB RAM, no swap); add memory or swap, then finish it with apk fix before a reboot" \
    "$(oom_note 1990.5)"
assert_eq "oom note older kill" "" "$(oom_note 2500)"
rm -rf "$work/oomroot"

# A pattern list is never expanded to file names in the current directory
mkdir -p "$work/globdir"
: >"$work/globdir/docker-compose.yml"
assert_eq "deny list not globbed" yes "$(cd "$work/globdir" && pkg_in_list docker.service "dbus* docker*" && echo yes || echo no)"
assert_eq "glob back on after" yes "$(cd "$work/globdir" && set -- *.yml && [ "$1" = docker-compose.yml ] && echo yes || echo no)"
assert_eq "noglob kept" f "$(set -f; pkg_in_list x "x*" >/dev/null; case $- in *f*) echo f ;; *) echo none ;; esac)"
rm -rf "$work/globdir"

# Diskless: the state in RAM goes to the boot media before the reboot and
# comes back at the next start; a file from the same boot is stale
sroot="$work/stroot"
rm -rf "$sroot"
mkdir -p "$sroot/proc/sys/kernel/random" "$sroot/media/usb" "$sroot/var/lib/au/state" "$sroot/var/lib/au/spool" "$work/st-tmp"
printf 'tmpfs / tmpfs rw 0 0\n/dev/sda1 /media/usb vfat rw 0 0\n' >"$sroot/proc/mounts"
echo boot-1 >"$sroot/proc/sys/kernel/random/boot_id"
echo 6.18.65-0-lts >"$sroot/var/lib/au/state/reboot_expected"
echo mail >"$sroot/var/lib/au/spool/0001.msg"
st_env() {
    (
        AU_ROOT=$sroot
        AU_ALPINE_MEDIA=usb
        AU_STATE_DIR="$sroot/var/lib/au"
        AU_TMP="$work/st-tmp"
        AU_LOG_FILE="$work/st.log"
        "$@"
    )
}
st_env alpine_diskless_state_save
assert_eq "diskless state saved" yes "$([ -f "$sroot/media/usb/autoupgrade-state.tar" ] && echo yes || echo no)"
st_env alpine_diskless_state_restore
assert_eq "diskless state same boot is stale" no "$([ -f "$sroot/media/usb/autoupgrade-state.tar" ] && echo yes || echo no)"
st_env alpine_diskless_state_save
rm -rf "$sroot/var/lib/au/state" "$sroot/var/lib/au/spool"
mkdir -p "$sroot/var/lib/au/state" "$sroot/var/lib/au/spool"
echo boot-2 >"$sroot/proc/sys/kernel/random/boot_id"
echo newer >"$sroot/var/lib/au/state/reboot_at"
st_env alpine_diskless_state_restore
assert_eq "diskless state restored" 6.18.65-0-lts "$(cat "$sroot/var/lib/au/state/reboot_expected")"
assert_eq "diskless spool restored" mail "$(cat "$sroot/var/lib/au/spool/0001.msg")"
assert_eq "diskless restore keeps newer" newer "$(cat "$sroot/var/lib/au/state/reboot_at")"
assert_eq "diskless restore no boot id left" no "$([ -f "$sroot/var/lib/au/state/saved_boot_id" ] && echo yes || echo no)"
assert_eq "diskless state file removed" no "$([ -f "$sroot/media/usb/autoupgrade-state.tar" ] && echo yes || echo no)"
printf 'tmpfs / tmpfs rw 0 0\n/dev/sdb1 /var/lib/au ext4 rw 0 0\n/dev/sda1 /media/usb vfat rw 0 0\n' >"$sroot/proc/mounts"
st_env alpine_diskless_state_save
assert_eq "diskless state on disk not saved" no "$([ -f "$sroot/media/usb/autoupgrade-state.tar" ] && echo yes || echo no)"
rm -rf "$sroot" "$work/st-tmp" "$work/st.log"

# Release upgrade: the old package sources come back from the backup, read
# aside first (a bad backup leaves the current ones); only while the
# upgrade has not started
rlroot="$work/rlroot"
rm -rf "$rlroot" "$work/rl-state" "$work/rl-tmp"
mkdir -p "$rlroot/etc/apk" "$work/rl-state/state" "$work/rl-tmp"
echo v3.20 >"$rlroot/etc/apk/repositories"
tar -czf "$work/rl-backup.tar.gz" -C "$rlroot" etc/apk
echo v3.21 >"$rlroot/etc/apk/repositories"
rl_env() {
    (
        # shellcheck disable=SC2317,SC2329
        be() {
            case "$1" in
            release_paths) echo etc/apk ;;
            esac
        }
        AU_ROOT=$rlroot
        AU_STATE_DIR="$work/rl-state"
        AU_TMP="$work/rl-tmp"
        AU_LOG_FILE="$work/rl.log"
        "$@"
    )
}
echo broken >"$work/rl-bad.tar.gz"
rl_env release_restore "$work/rl-bad.tar.gz" 2>/dev/null
assert_eq "release restore bad backup keeps sources" v3.21 "$(cat "$rlroot/etc/apk/repositories")"
echo "$work/rl-backup.tar.gz" >"$work/rl-state/state/release_switched"
AU_UPGRADE_STARTED=1 rl_env release_restore_unless_started
assert_eq "release no restore once started" v3.21 "$(cat "$rlroot/etc/apk/repositories")"
AU_UPGRADE_STARTED=0 rl_env release_restore_unless_started 2>/dev/null
assert_eq "release restored" v3.20 "$(cat "$rlroot/etc/apk/repositories")"
assert_eq "release marker cleared" no "$([ -f "$work/rl-state/state/release_switched" ] && echo yes || echo no)"
assert_eq "release no old copy left" no "$([ -e "$rlroot/etc/apk.autoupgrade-old" ] && echo yes || echo no)"
rm -rf "$rlroot" "$work/rl-state" "$work/rl-tmp" "$work/rl.log" "$work/rl-backup.tar.gz" "$work/rl-bad.tar.gz"

# State and log directories are readable by root only
mkdir -p "$work/priv-a" "$work/priv-b"
chmod 755 "$work/priv-a" "$work/priv-b"
dirs_private "$work/priv-a" "$work/priv-b"
assert_eq "private dirs" "yes yes" "$([ -n "$(find "$work/priv-a" -prune -perm 700)" ] && echo yes) $([ -n "$(find "$work/priv-b" -prune -perm 700)" ] && echo yes)"
rm -rf "$work/priv-a" "$work/priv-b"

# A submission server from SRV is taken only inside the sender's domain
assert_eq "srv target in domain" yes "$(mail_srv_target_ok example.org "465 smtp.example.org." && echo yes || echo no)"
assert_eq "srv target in parent refused" no "$(mail_srv_target_ok st001.example.org "587 mail.example.org" && echo yes || echo no)"
assert_eq "srv target public suffix sibling" no "$(mail_srv_target_ok example.co.th "465 smtp.evil.co.th" && echo yes || echo no)"
assert_eq "srv target subdomain" yes "$(mail_srv_target_ok example.org "465 mail.eu.example.org" && echo yes || echo no)"
assert_eq "srv target elsewhere" no "$(mail_srv_target_ok example.org "465 smtp.attacker.example" && echo yes || echo no)"
assert_eq "srv target suffix trick" no "$(mail_srv_target_ok example.org "465 evilexample.org" && echo yes || echo no)"
assert_eq "srv target bare tld" no "$(mail_srv_target_ok example.org "465 org" && echo yes || echo no)"

# A symlink is trusted as its target; a writable target is not
mkdir -p "$work/trust"
: >"$work/trust/target"
chmod 644 "$work/trust/target"
ln -sf "$work/trust/target" "$work/trust/link"
assert_eq "trusted symlink" yes "$(file_is_trusted "$work/trust/link" && echo yes || echo no)"
chmod 666 "$work/trust/target"
assert_eq "symlink to writable" no "$(file_is_trusted "$work/trust/link" && echo yes || echo no)"
ln -sf "$work/trust/nowhere" "$work/trust/dangling"
assert_eq "dangling symlink" no "$(file_is_trusted "$work/trust/dangling" && echo yes || echo no)"
rm -rf "$work/trust"

# ---- packages no longer needed (Debian autoremove) ----
mkdir -p "$work/arroot/.fixture"
printf 'NOTE: simulation\nRemv linux-image-6.1.0-25-amd64 [6.1.106-3]\nRemv libslirp0 [4.7.0-1]\nRemv slirp4netns [1.2.0-1]\n' \
    >"$work/arroot/.fixture/apt-autoremove.txt"

# ar MODE DRY SETTING - the autoremove phase on that root
ar() {
    (
        PATH="$AU_FIXTURES/bin/debian:$PATH"
        AU_ROOT="$work/arroot"
        AU_CMD_LOG="$work/ar-cmd.log"
        export AU_ROOT AU_CMD_LOG
        AU_BACKEND_PREFIXES="debian"
        AU_LOG_FILE="$work/ar.log"
        AU_MODE=$1
        AU_DRY_RUN=$2
        AUTOREMOVE=$3
        PROTECTED_PKGS=${4:-auto}
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        autoremove_phase
    )
}

rm -f "$work/ar-cmd.log"
assert_eq "autoremove listed" "  [info] 3 package(s) no longer needed: libslirp0 linux-image-6.1.0-25-amd64 slirp4netns (AUTOREMOVE=yes removes them)" \
    "$(ar run 0 no)"
assert_contains "autoremove check" "$(ar check 0 yes)" "[info] would remove 3 package(s) no longer needed"
assert_contains "autoremove dry run" "$(ar run 1 yes)" "[info] would remove 3 package(s)"
assert_eq "autoremove nothing yet" no "$([ -s "$work/ar-cmd.log" ] && echo yes || echo no)"
assert_contains "autoremove run" "$(ar run 0 yes)" "[ok]   removed 3 package(s) no longer needed: libslirp0 linux-image-6.1.0-25-amd64 slirp4netns"
assert_contains "autoremove command" "$(cat "$work/ar-cmd.log")" "-o DPkg::Lock::Timeout=600 autoremove"
assert_not_contains "autoremove no purge" "$(cat "$work/ar-cmd.log")" "--purge"
rm -f "$work/ar-cmd.log"
ar run 0 purge >/dev/null
assert_contains "autoremove purge" "$(cat "$work/ar-cmd.log")" "--purge autoremove"
assert_contains "autoremove protected" "$(ar run 0 yes 'slirp*')" \
    "[warn] not removing the packages no longer needed: slirp4netns is protected (PROTECTED_PKGS)"
rm -f "$work/arroot/.fixture/apt-autoremove.txt"
assert_eq "autoremove none" "" "$(ar run 0 yes)"

# apt busy with another process: a warning that names it, not a failure
mkdir -p "$work/arroot/proc/4242"
printf 'apt-get\0update\0' >"$work/arroot/proc/4242/cmdline"
hout=$(
    PATH="$AU_FIXTURES/bin/debian:$PATH"
    AU_ROOT="$work/arroot"
    AU_APT_LOCKED=4242
    export AU_ROOT AU_APT_LOCKED
    AU_BACKEND_PREFIXES="debian"
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    check_pm_health
)
assert_eq "apt busy warns" "  [warn] package manager busy: apt is in use by another process (PID 4242: apt-get update) for over a minute, apt-get check skipped" "$hout"
hout=$(
    PATH="$AU_FIXTURES/bin/debian:$PATH"
    AU_ROOT="$work/arroot"
    export AU_ROOT
    AU_BACKEND_PREFIXES="debian"
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    check_pm_health
)
assert_eq "apt healthy" "  [ok]   package manager healthy" "$hout"
rm -rf "$work/arroot/proc"

# PiKVM is rolling: the Release section says so instead of staying empty
assert_eq "release pikvm" "  [info] rolling release: no release upgrades, the daily upgrade keeps it current" \
    "$(AU_BACKEND=pikvm AU_CHECK_FAILS=0 AU_CHECK_WARNS=0 release_check)"

# ---- release upgrades ----
rroot="$work/rroot"
mkdir -p "$rroot/etc/apk" "$rroot/etc/apt/sources.list.d"
printf '/media/sda1/apks\nhttp://dl-cdn.alpinelinux.org/alpine/v3.24/main\nhttp://dl-cdn.alpinelinux.org/alpine/v3.24/community\n@edge http://dl-cdn.alpinelinux.org/alpine/edge/community\n@old http://dl-cdn.alpinelinux.org/alpine/v3.24/testing\n' >"$rroot/etc/apk/repositories"
assert_eq "alpine mirror base" "http://dl-cdn.alpinelinux.org/alpine" "$(AU_ROOT="$rroot" alpine_mirror_base)"
(AU_ROOT="$rroot" alpine_release_switch v3.25)
assert_eq "alpine release switch untagged only" "/media/sda1/apks|http://dl-cdn.alpinelinux.org/alpine/v3.25/main|http://dl-cdn.alpinelinux.org/alpine/v3.25/community|@edge http://dl-cdn.alpinelinux.org/alpine/edge/community|@old http://dl-cdn.alpinelinux.org/alpine/v3.24/testing" \
    "$(paste -s -d '|' "$rroot/etc/apk/repositories")"

printf 'deb http://deb.debian.org/debian bookworm main contrib\ndeb http://deb.debian.org/debian bookworm-updates main\ndeb http://security.debian.org/debian-security bookworm-security main\n' >"$rroot/etc/apt/sources.list"
printf 'Types: deb\nURIs: https://deb.debian.org/debian\nSuites: bookworm bookworm-backports\nComponents: main\n' >"$rroot/etc/apt/sources.list.d/debian.sources"
printf 'deb [arch=amd64] https://download.docker.com/linux/debian bookworm stable\n' >"$rroot/etc/apt/sources.list.d/docker.list"
(
    AU_ROOT="$rroot"
    AU_OS_CODENAME=bookworm
    THIRD_PARTY_REPOS=disable
    AU_CHECK_FAILS=0
    AU_LOG_FILE="$work/release.log"
    debian_release_switch trixie >"$work/release.out"
)
assert_eq "debian release switch" "deb http://deb.debian.org/debian trixie main contrib|deb http://deb.debian.org/debian trixie-updates main|deb http://security.debian.org/debian-security trixie-security main" \
    "$(paste -s -d '|' "$rroot/etc/apt/sources.list")"
assert_contains "debian deb822 suites" "$(cat "$rroot/etc/apt/sources.list.d/debian.sources")" "Suites: trixie trixie-backports"
assert_eq "third-party disabled" yes "$([ -f "$rroot/etc/apt/sources.list.d/docker.list.autoupgrade-disabled" ] && echo yes || echo no)"
assert_contains "third-party reported" "$(cat "$work/release.out")" "third-party source /etc/apt/sources.list.d/docker.list disabled"

# A mirror is known by what apt has of it (Origin: Debian), a third-party
# source in the same file is turned off, an installation medium too
dsr="$work/dsroot"
mkdir -p "$dsr/etc/apt/sources.list.d" "$dsr/var/lib/apt/lists"
printf '# mine\ndeb http://deb.debian.org/debian bookworm main contrib\ndeb-src [arch=amd64 signed-by=/x y] http://mirror.example.net/debian/ bookworm-updates main\ndeb https://packages.gitlab.com/gitlab/gitlab-ee/debian/ bookworm main\ndeb cdrom:[Debian GNU/Linux 12 _Bookworm_]/ bookworm main\n' >"$dsr/etc/apt/sources.list"
printf 'Origin: Debian\nLabel: Debian\n' >"$dsr/var/lib/apt/lists/mirror.example.net_debian_dists_bookworm-updates_InRelease"
printf 'Origin: Debian\n' >"$dsr/var/lib/apt/lists/mirror.example.net_debian_dists_bookworm_Release"
printf '# Debian\nTypes: deb\nURIs: http://mirror.example.net/debian\nSuites: bookworm bookworm-backports\nComponents: main\n\nTypes: deb\nURIs: https://download.docker.com/linux/debian\nSuites: bookworm\nComponents: stable\nEnabled: yes\n' >"$dsr/etc/apt/sources.list.d/all.sources"
dout=$(
    AU_ROOT="$dsr"
    AU_OS_CODENAME=bookworm
    THIRD_PARTY_REPOS=disable
    AU_TMP="$work"
    AU_LOG_FILE="$work/release.log"
    debian_release_switch trixie
    echo "rc=$?"
)
assert_eq "debian switch: a mirror by its Release file, the rest of the line kept" \
    "# mine|deb http://deb.debian.org/debian trixie main contrib|deb-src [arch=amd64 signed-by=/x y] http://mirror.example.net/debian/ trixie-updates main|# autoupgrade, release upgrade to trixie: deb https://packages.gitlab.com/gitlab/gitlab-ee/debian/ bookworm main|# autoupgrade, release upgrade to trixie: deb cdrom:[Debian GNU/Linux 12 _Bookworm_]/ bookworm main" \
    "$(paste -s -d '|' "$dsr/etc/apt/sources.list")"
assert_contains "debian switch: a third-party source of a mixed file is named" "$dout" "third-party source(s) in /etc/apt/sources.list turned off for the release upgrade: https://packages.gitlab.com/gitlab/gitlab-ee/debian/ the-installation-medium"
assert_eq "debian switch: stanzas, the mirror moved and the other one turned off" \
    "# Debian|Types: deb|URIs: http://mirror.example.net/debian|Suites: trixie trixie-backports|Components: main||# autoupgrade: turned off for the release upgrade to trixie|Enabled: no|Types: deb|URIs: https://download.docker.com/linux/debian|Suites: bookworm|Components: stable" \
    "$(paste -s -d '|' "$dsr/etc/apt/sources.list.d/all.sources")"
assert_contains "debian switch: done" "$dout" "rc=0"
# Nothing of Debian among the sources: said, not gone on with
printf 'deb http://unknown.example.net/debian bookworm main\n' >"$dsr/etc/apt/sources.list"
rm -f "$dsr/etc/apt/sources.list.d/"*
dout=$(
    AU_ROOT="$dsr"
    AU_OS_CODENAME=bookworm
    THIRD_PARTY_REPOS=keep
    AU_TMP="$work"
    AU_LOG_FILE="$work/release.log"
    debian_release_switch trixie
    echo "rc=$?"
)
assert_contains "debian switch: no Debian source is an error" "$dout" "rc=1"
assert_eq "debian switch: and the file is as it was" "deb http://unknown.example.net/debian bookworm main" "$(cat "$dsr/etc/apt/sources.list")"

# What the release notes of Debian 13 ask for, before the packages come
# Stand-ins for the commands of apt and dpkg with a name no function can have
mkdir -p "$work/relbin"
cat >"$work/relbin/apt-config" <<'STUB'
#!/bin/sh
printf 'APT::Default-Release "%s";\n' "${REL_DEFAULT:-}"
STUB
cat >"$work/relbin/dpkg-query" <<'STUB'
#!/bin/sh
case "$*" in
*'Status-Abbrev} ${Package}'*)
    case "$*" in
    *linux-image-*) printf '%s' "${REL_KERNELS:-}" ;;
    *) printf 'ii  bash\n%s' "${REL_BROKEN:+iF  $REL_BROKEN
}" ;;
    esac
    ;;
*linux-image-*) printf '%s' "${REL_KERNELS:-}" ;;
*Version*openssh-server) printf '%s' "${REL_SSH:-1:9.2p1-2+deb12u7}" ;;
*) case " ${REL_PKGS:-} " in *" $4 "*) printf 'ii ' ;; *) exit 1 ;; esac ;;
esac
STUB
cat >"$work/relbin/apt-get" <<'STUB'
#!/bin/sh
case " $* " in
*" -s "*)
    if [ -n "${REL_BROKEN:-}" ]; then
        echo "0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded."
    else
        echo "12 upgraded, 3 newly installed, 1 to remove and 0 not upgraded."
    fi
    ;;
*" -f install "*) echo "apt-get -f install" >>"$REL_WORK/rel-cmds" ;;
*" upgrade "*) echo "apt-get upgrade --without-new-pkgs" >>"$REL_WORK/rel-cmds" ;;
*)
    case " $* " in
    *Immediate-Configure=0*) echo "apt-get full-upgrade, no immediate configuration" >>"$REL_WORK/rel-cmds" ;;
    *) echo "apt-get full-upgrade" >>"$REL_WORK/rel-cmds" ;;
    esac

    n=$(($(cat "$REL_WORK/rel-count") + 1))
    echo "$n" >"$REL_WORK/rel-count"

    if [ "$n" -le "${REL_FAILS:-0}" ] && [ -n "${REL_BROKEN:-}" ]; then
        echo "Setting up $REL_BROKEN (1:9.20.30-1~deb13u1) ..."
        echo "/etc/bind/named.conf:11: parsing failed: file not found"
        echo "dpkg: error processing package $REL_BROKEN (--configure):"
        echo " installed $REL_BROKEN package post-installation script subprocess returned error exit status 1"
        echo "E: Sub-process /usr/bin/dpkg returned an error code (1)"
        exit 100
    fi

    if [ "$n" -le "${REL_FAILS:-0}" ]; then
        echo "E: Could not perform immediate configuration on 'libc6'"
        exit 100
    fi
    ;;
esac
STUB
chmod +x "$work/relbin/apt-config" "$work/relbin/dpkg-query" "$work/relbin/apt-get"

# rel_pre - the items of the pre-flight for trixie, with stand-ins for
# apt and dpkg (REL_*)
rel_pre() {
    (
        AU_ROOT="$dsr"
        AU_OS_CODENAME=bookworm
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        PATH="$work/relbin:$PATH"
        export REL_DEFAULT REL_KERNELS REL_SSH REL_PKGS
        # shellcheck disable=SC2317,SC2329
        dpkg() {
            case "$1" in
            --print-architecture) echo "${REL_ARCH:-amd64}" ;;
            --compare-versions) [ "$2" = "${REL_SSH_OLD:-none}" ] ;;
            esac
        }
        debian_release_preflight trixie
        echo "fails=$AU_CHECK_FAILS warns=$AU_CHECK_WARNS"
    )
}
rm -f "$dsr/etc/sysctl.conf" "$dsr/etc/crypttab"
assert_eq "release pre-flight: nothing to say on a plain system" "fails=0 warns=0" "$(rel_pre)"
assert_contains "release pre-flight: a default release holds apt back" "$(REL_DEFAULT=bookworm rel_pre)" '[FAIL] APT::Default-Release is "bookworm"'
assert_eq "release pre-flight: the new one as default is fine" "fails=0 warns=0" "$(REL_DEFAULT=trixie rel_pre)"
assert_contains "release pre-flight: i386 is not upgraded" "$(REL_ARCH=i386 rel_pre)" "[FAIL] Debian 13 has no kernel and no installer for i386"
assert_contains "release pre-flight: an old openssh-server" "$(REL_SSH=1:9.2p1-2+deb12u3 REL_SSH_OLD=1:9.2p1-2+deb12u3 rel_pre)" "[FAIL] openssh-server 1:9.2p1-2+deb12u3: with it an interrupted upgrade over ssh"
assert_contains "release pre-flight: kernels without the metapackage" "$(REL_KERNELS='ii linux-image-6.1.0-28-amd64
' rel_pre)" "[warn] no kernel metapackage is installed (linux-image-amd64)"
assert_eq "release pre-flight: with the metapackage" "fails=0 warns=0" "$(REL_KERNELS='ii linux-image-6.1.0-28-amd64
ii linux-image-amd64
' rel_pre)"
assert_contains "release pre-flight: a service the release notes name" "$(REL_PKGS='dovecot-core mariadb-server' rel_pre)" "[warn] Dovecot is installed: Debian 13 has a version with another configuration format"
assert_contains "release pre-flight: and the other one" "$(REL_PKGS='dovecot-core mariadb-server' rel_pre)" "[warn] MariaDB is installed"
mkdir -p "$dsr/etc/apt/preferences.d"
printf 'Package: *\nPin: release n=bookworm\nPin-Priority: 990\n' >"$dsr/etc/apt/preferences.d/mine"
assert_contains "release pre-flight: pinning is pointed at" "$(rel_pre)" "[warn] APT pinning in /etc/apt/preferences.d/mine: check that it lets the packages move to trixie"
rm -f "$dsr/etc/apt/preferences.d/mine"
printf '# comment\nnet.ipv4.ip_forward=1\n\n  vm.swappiness = 10\n' >"$dsr/etc/sysctl.conf"
assert_contains "release pre-flight: sysctl.conf" "$(rel_pre)" "[info] Debian 13 does not read /etc/sysctl.conf any more (2 setting(s) there)"
# In --check the same is only told: nothing is wrong today
assert_contains "release pre-flight in --check: told, not failed" "$(AU_RELEASE_TELL=1 AU_RELEASE_TELL_TARGET=trixie REL_DEFAULT=bookworm rel_pre)" "[info] for the release upgrade to trixie: APT::Default-Release"
assert_contains "release pre-flight in --check: no failure counted" "$(AU_RELEASE_TELL=1 AU_RELEASE_TELL_TARGET=trixie REL_DEFAULT=bookworm rel_pre)" "fails=0 warns=0"

# After the upgrade, before a reboot
# rel_after - the items after the upgrade to trixie, and what holds a reboot
rel_after() {
    (
        AU_ROOT="$dsr"
        AU_STATE_DIR="$work/rel-state"
        AU_LOG_FILE="$work/release.log"
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        mkdir -p "$AU_STATE_DIR/state"
        PATH="$work/relbin:$PATH"
        export REL_PKGS
        # shellcheck disable=SC2317,SC2329
        apt() { printf 'Listing...\nlibfoo1/now 1.0 amd64 [installed,local]\noldtool/now 2.0 amd64 [installed,local]\n'; }
        # shellcheck disable=SC2317,SC2329
        debian_install_pkgs() { echo "install $*" >>"$work/rel-installed"; [ "${REL_INSTALL:-ok}" = ok ] && REL_PKGS="${REL_PKGS:-} $*"; }
        # shellcheck disable=SC2317,SC2329
        udevadm() { case "$3" in */eth0) printf 'ID_NET_LINK_FILE=/usr/lib/systemd/network/99-default.link\nID_NET_NAME=%s\n' "${REL_ETH0:-eth0}" ;; esac }
        # shellcheck disable=SC2317,SC2329
        boot_id() { echo "${REL_BOOT:-boot-1}"; }

        if [ "${REL_ONLY_VETO:-0}" = 0 ]; then
            debian_release_after trixie
        fi

        debian_reboot_veto && echo "veto"
        echo "fails=$AU_CHECK_FAILS"
    )
}
mkdir -p "$dsr/sys/class/net/eth0/device" "$dsr/sys/class/net/lo" "$dsr/etc"
rm -rf "$work/rel-state" "$dsr/etc/sysctl.d"
aout=$(REL_PKGS=linux-sysctl-defaults rel_after)
assert_contains "after the release upgrade: sysctl.conf stays in force" "$aout" "[warn] Debian 13 does not read /etc/sysctl.conf any more: its 2 setting(s) stay in force through the link /etc/sysctl.d/99-sysctl.conf made now"
assert_eq "after the release upgrade: the link" "../sysctl.conf" "$(readlink "$dsr/etc/sysctl.d/99-sysctl.conf")"
assert_contains "after the release upgrade: what is not in the release any more" "$aout" "[info] 2 installed package(s) are not part of trixie and get no updates there (apt purge what is not needed): libfoo1 oldtool"
assert_contains "after the release upgrade: /tmp" "$aout" "[info] after the reboot /tmp is in memory"
assert_not_contains "after the release upgrade: nothing holds the reboot" "$aout" "veto"
assert_not_contains "after the release upgrade: the link is made once" "$(REL_PKGS=linux-sysctl-defaults rel_after)" "made now"
assert_contains "after the release upgrade: ping" "$(rel_after)" "[info] linux-sysctl-defaults is not installed"
# Encrypted devices: the package they need is installed, or the reboot waits
printf '# name device key options\ndata UUID=1234 none luks\n' >"$dsr/etc/crypttab"
rm -f "$work/rel-installed"
aout=$(rel_after)
assert_contains "after the release upgrade: systemd-cryptsetup installed" "$aout" "[ok]   installed systemd-cryptsetup, which Debian 13 needs for /etc/crypttab"
assert_eq "after the release upgrade: by the package manager" "install systemd-cryptsetup" "$(cat "$work/rel-installed")"
aout=$(REL_INSTALL=no rel_after)
assert_contains "after the release upgrade: not installed is a failure" "$aout" "[FAIL] systemd-cryptsetup is not installed and /etc/crypttab is in use"
assert_contains "after the release upgrade: and no reboot by itself" "$aout" "the encrypted devices would not be opened at the next boot"
assert_contains "after the release upgrade: held" "$aout" "veto"
rm -f "$dsr/etc/crypttab"
# An interface that would come up under another name holds the reboot,
# until that is settled or the host has booted
aout=$(REL_ETH0=enp3s0 rel_after)
assert_contains "after the release upgrade: an interface name that changes" "$aout" "[warn] network interface names would change with the reboot (now>then): eth0>enp3s0"
assert_contains "after the release upgrade: the reboot waits for it" "$aout" "the network interface(s) would be renamed by the reboot (now>then): eth0>enp3s0"
assert_contains "the reboot is held in a later run too" "$(REL_ONLY_VETO=1 REL_ETH0=enp3s0 rel_after)" "veto"
assert_not_contains "the names are settled: not held" "$(REL_ONLY_VETO=1 rel_after)" "veto"
assert_not_contains "after a boot it is no matter of the upgrade any more" "$(REL_ONLY_VETO=1 REL_ETH0=enp3s0 REL_BOOT=boot-2 rel_after)" "veto"
assert_eq "and the mark is gone" no "$([ -f "$work/rel-state/state/release_done" ] && echo yes || echo no)"

# The number of removals is not limited in a release upgrade, protected
# packages stop it as ever
gout=$(
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    MAX_REMOVALS=5
    PROTECTED_PKGS="openssh-server sudo"
    AU_PLAN_REMOVE_PKGS=" libssl3 libapt-pkg6.0 libglib2.0-0 libfoo1 libbar2 libbaz3 oldtool"
    AU_RELEASE_TARGET=trixie
    run_guards
    echo "fails=$AU_CHECK_FAILS"
    AU_PLAN_REMOVE_PKGS="$AU_PLAN_REMOVE_PKGS sudo"
    run_guards
    echo "fails=$AU_CHECK_FAILS"
    AU_RELEASE_TARGET=""
    AU_CHECK_FAILS=0
    AU_PLAN_REMOVE_PKGS=" libssl3 libapt-pkg6.0 libglib2.0-0 libfoo1 libbar2 libbaz3"
    run_guards
)
assert_contains "release upgrade: many removals are said" "$gout" "[info] the release upgrade removes 7 package(s), which is usual (MAX_REMOVALS is for the daily run); not libraries among them: oldtool"
assert_contains "release upgrade: and do not stop it" "$gout" "fails=0"
assert_contains "release upgrade: a protected package does" "$gout" "[FAIL] the upgrade would remove protected package(s): sudo"
assert_contains "a daily run keeps its limit" "$gout" "[FAIL] the upgrade would remove 6 packages, more than MAX_REMOVALS=5"

# A release upgrade that fails halfway is repaired and tried once more
# rel_up - debian_upgrade for a release upgrade with an apt-get that fails
# REL_FAILS times at the full-upgrade; what was run, a line each
rel_up() {
    (
        AU_TMP="$work"
        AU_LOG_FILE="$work/release-up.log"
        AU_RELEASE_TARGET=trixie
        AU_RUN_NOTES=""
        : >"$AU_LOG_FILE"
        : >"$work/rel-cmds"
        echo 0 >"$work/rel-count"
        PATH="$work/relbin:$PATH"
        REL_WORK=$work
        export REL_WORK REL_FAILS REL_BROKEN
        rm -f "$work/upgrade-partial"
        # shellcheck disable=SC2317,SC2329
        dpkg() { echo "dpkg $*" >>"$work/rel-cmds"; }
        debian_upgrade "" "$work/plan"
        echo "rc=$? notes=$AU_RUN_NOTES"
    )
}
assert_contains "release upgrade: two steps" "$(rel_up)" "rc=0 notes="
assert_eq "release upgrade: the steps" "apt-get upgrade --without-new-pkgs|apt-get full-upgrade" "$(paste -s -d '|' "$work/rel-cmds")"
uout=$(REL_FAILS=1 rel_up)
assert_contains "release upgrade: went through at the second try" "$uout" "rc=0 notes=the release upgrade failed at first and went through after a repair"
assert_eq "release upgrade: repaired in between" "apt-get upgrade --without-new-pkgs|apt-get full-upgrade|dpkg --force-confdef --force-confold --configure -a|apt-get -f install|apt-get full-upgrade, no immediate configuration" "$(paste -s -d '|' "$work/rel-cmds")"
uout=$(REL_FAILS=2 rel_up)
assert_contains "release upgrade: failed twice is failed" "$uout" "rc=1"
assert_contains "release upgrade: why, for the report" "$(cat "$work/upgrade-why")" "E: Could not perform immediate configuration on 'libc6'"
assert_contains "release upgrade: and what to do" "$(cat "$work/upgrade-why")" "dpkg --configure -a and apt-get -f install show what is left, or go back to the snapshot"
assert_eq "release upgrade: half way is not the release reached" no "$([ -f "$work/upgrade-partial" ] && echo yes || echo no)"
# All packages are in and one could not be configured (the script of
# bind9 on a configuration that no longer fits): said with its cause,
# each once, and kept for the steps that still have to come
uout=$(REL_FAILS=2 REL_BROKEN=bind9 rel_up)
assert_contains "release upgrade: one package not configured is a failure" "$uout" "rc=1"
assert_eq "release upgrade: the package and what its script said, once" "bind9: /etc/bind/named.conf:11: parsing failed: file not found" "$(sed -n 1p "$work/upgrade-why")"
assert_eq "release upgrade: and what is left to do" "the other packages are installed and configured; after the cause is fixed: dpkg --configure -a" "$(sed -n 2p "$work/upgrade-why")"
assert_eq "release upgrade: nothing else in the report" 2 "$(grep -c . "$work/upgrade-why")"
assert_eq "release upgrade: the packages that are left, for the steps before a reboot" "bind9" "$(cat "$work/upgrade-partial")"
rm -f "$work/upgrade-why" "$work/upgrade-partial"

assert_eq "codename index" 4 "$(debian_codename_index trixie)"
assert_eq "next codename" forky "$(
    # shellcheck disable=SC2317,SC2329
    debian_stable_codename() { echo forky; }
    AU_OS_CODENAME=trixie
    debian_release_next
)"
assert_eq "never beyond stable" "" "$(
    # shellcheck disable=SC2317,SC2329
    debian_stable_codename() { echo trixie; }
    AU_OS_CODENAME=trixie
    debian_release_next
)"
# No answer is not "the newest": it is said, and the upgrade fails
rl_none() (
    # shellcheck disable=SC2317,SC2329
    debian_stable_codename() { :; }
    AU_TMP=$work
    AU_OS_CODENAME=bookworm
    debian_release_next && echo "rc=0"
    release_why_not other
)
assert_eq "next codename: no answer" "cannot find out the stable Debian release: deb.debian.org does not answer" "$(rl_none)"
# rl_alpine CURRENT MIRROR-LATEST OFFICIAL-LATEST BRANCHES [BASE] - the
# next Alpine release: what the mirror takes for the newest, the official
# one, and the branches the mirror has
rl_alpine() (
    AU_TMP=$work
    # shellcheck disable=SC2317,SC2329
    alpine_repo_branches() { echo "$rl_cur"; }
    # shellcheck disable=SC2317,SC2329
    alpine_mirror_base() { echo "$rl_base"; }
    # shellcheck disable=SC2317,SC2329
    alpine_latest_stable() {
        if [ "$1" = "$AU_ALPINE_OFFICIAL" ]; then
            echo "$rl_off"
        else
            echo "$rl_mirror"
        fi
    }
    # shellcheck disable=SC2317,SC2329
    alpine_branch_exists() {

        case " $rl_has " in
        *" $1 "*) return 0 ;;
        esac

        return 1
    }
    rl_cur=$1
    rl_mirror=$2
    rl_off=$3
    rl_has=$4
    rl_base=${5:-http://mirror.example/alpine}

    if rl_next=$(alpine_release_next); then
        echo "next=$rl_next"
    else
        release_why_not other
    fi
)
assert_eq "next alpine: one step" "next=v3.21" "$(rl_alpine v3.20 v3.25 v3.25 "v3.20 v3.21 v3.25")"
assert_eq "next alpine: on the newest" "next=" "$(rl_alpine v3.25 v3.25 v3.25 "v3.25")"
assert_eq "next alpine: a mirror of ones own, the official one not reached" "next=" "$(rl_alpine v3.25 v3.25 "" "v3.25")"
assert_eq "next alpine: the mirror does not say, the official one does" "next=v3.21" "$(rl_alpine v3.20 "" v3.25 "v3.20 v3.21")"
assert_contains "next alpine: a mirror that stopped at this branch" "$(rl_alpine v3.20 v3.20 v3.25 "v3.20")" \
    "the newest Alpine release is v3.25, but the mirror http://mirror.example/alpine has none after v3.20"
assert_contains "next alpine: nobody answers" "$(rl_alpine v3.20 "" "" "v3.20")" "cannot find out the newest Alpine release: neither the mirror"
assert_contains "next alpine: nobody answers, the official one in use" "$(rl_alpine v3.20 "" "" "" "$AU_ALPINE_OFFICIAL")" "cannot find out the newest Alpine release"
assert_eq "next alpine: ten is above nine" "next=v3.10" "$(rl_alpine v3.9 v3.10 v3.10 "v3.10")"
assert_eq "release: redirects of a mirror are followed" 3 "$(grep -c -e 'au_curl -fsSL ' -e 'au_curl -fsSIL ' "$top/src/lib/release.sh")"
assert_eq "snapshot: a double slash in the path of a disk" "zpool-1/PLAIN/VM/mariadb-var" "$(snapshot_path_dataset /dev/zvol/zpool-1/PLAIN/VM//mariadb-var)"
assert_eq "snapshot: and with a partition" "tank/vm/a" "$(snapshot_path_dataset //dev/zvol//tank/vm/a-part1)"

# ---- Docker container updates ----
# docker_reset - two compose projects, a plain labelled container and a
# Supervisor container
docker_reset() {
    rm -rf "$work/dk" "$work/cmd.log"
    mkdir -p "$work/dk/containers" "$work/dk/images" "$work/dk/remote" "$work/stacks/web" "$work/stacks/mon"
    w="$work/stacks/web"
    m="$work/stacks/mon"
    echo "c1|/web-app-1|nginx:1|sha256:aaa1|running||$w|app||0" >"$work/dk/containers/c1"
    echo "c2|/web-db-1|postgres:16|sha256:bbb1|running|healthy|$w|db||0" >"$work/dk/containers/c2"
    echo "c3|/mon-grafana-1|grafana/grafana|sha256:ccc1|running||$m|grafana||1" >"$work/dk/containers/c3"
    echo "c4|/plain|redis:7|sha256:ddd1|running|||||1" >"$work/dk/containers/c4"
    echo "c5|/homeassistant|ghcr.io/home-assistant/qemux86-64-homeassistant|sha256:eee1|running||||homeassistant|1" >"$work/dk/containers/c5"
    echo "sha256:aaa1" >"$work/dk/images/nginx_1"
    echo "sha256:bbb1" >"$work/dk/images/postgres_16"
    echo "sha256:ccc1" >"$work/dk/images/grafana_grafana"
    echo "sha256:ddd1" >"$work/dk/images/redis_7"
    echo "sha256:aaa2" >"$work/dk/remote/nginx_1"
    echo "sha256:bbb2" >"$work/dk/remote/postgres_16"
    echo "sha256:ddd2" >"$work/dk/remote/redis_7"
}

# docker_env CMD... - run with the docker stub
docker_env() {
    (
        PATH="$AU_FIXTURES/bin/docker:$PATH"
        AU_DOCKER_DIR="$work/dk"
        AU_CMD_LOG="$work/cmd.log"
        export AU_DOCKER_DIR AU_CMD_LOG AU_DOCKER_BROKEN
        AU_LOG_FILE="$work/docker.log"
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        AU_DOCKER_UPDATED=0
        AU_DOCKER_FAILED=0
        AU_DRY_RUN=0
        AU_REBOOT_OVERRIDE=""
        AU_DOCKER_POLL=1
        DOCKER_COMPOSE_DIRS="$work/stacks/web"
        DOCKER_LABEL="autoupgrade.enable"
        DOCKER_IN_WINDOW=no
        DOCKER_SETTLE=0
        DOCKER_HEALTH_TIMEOUT=1
        DOCKER_PRUNE=yes
        "$@"
        echo "updated=$AU_DOCKER_UPDATED failed=$AU_DOCKER_FAILED"
    )
}

docker_reset
AU_DOCKER_BROKEN=""
assert_eq "docker project dirs: configured and labelled" "$work/stacks/web $work/stacks/mon" \
    "$(docker_env docker_project_dirs | grep -v updated= | words_line)"

# A directory from a label is used only when nobody but root could write it
chmod o+w "$work/stacks/mon"
assert_eq "docker labelled dir writable by others skipped" "$work/stacks/web" \
    "$(docker_env docker_project_dirs | grep -v updated= | words_line)"
chmod o-w "$work/stacks/mon"
: >"$work/stacks/mon/.env"
chmod o+w "$work/stacks/mon/.env"
assert_eq "docker labelled dir with a writable .env skipped" "$work/stacks/web" \
    "$(docker_env docker_project_dirs | grep -v updated= | words_line)"
rm -f "$work/stacks/mon/.env"

# Nor when the image itself brings the compose label: a container running
# as root writes root-owned files into its bind mounts
mkdir -p "$work/dk/image-labels"
echo "$work/stacks/mon|" >"$work/dk/image-labels/sha256_ccc1"
assert_eq "docker label from the image refused" "$work/stacks/web" \
    "$(docker_env docker_project_dirs 2>/dev/null | grep -v updated= | words_line)"
echo "|true" >"$work/dk/image-labels/sha256_ccc1"
assert_eq "docker opt-in from the image refused" "$work/stacks/web" \
    "$(docker_env docker_project_dirs 2>/dev/null | grep -v updated= | words_line)"
rm -rf "$work/dk/image-labels"
dout=$(docker_env docker_phase)
assert_contains "docker app updated" "$dout" "[ok]   web/app: nginx:1 updated (aaa1 -> aaa2)"
assert_contains "docker db updated" "$dout" "[ok]   web/db: postgres:16 updated (bbb1 -> bbb2)"
assert_contains "docker unchanged project" "$dout" "[ok]   mon: images up to date"
assert_contains "docker plain container reported" "$dout" "plain: new image for redis:7 (ddd2); not a Compose service, recreate it by hand"
assert_contains "docker counters" "$dout" "updated=2 failed=0"
dcmds=$(cat "$work/cmd.log")
assert_contains "docker previous image kept" "$dcmds" "docker tag sha256:aaa1 autoupgrade/rollback:web-app"
assert_contains "docker recreate changed only" "$dcmds" "docker compose up -d --no-deps app db"
assert_contains "docker prune" "$dcmds" "docker image prune -f"
case "$dcmds" in
*homeassistant*) assert_eq "supervisor container untouched" no yes ;;
*) assert_eq "supervisor container untouched" no no ;;
esac

docker_reset
dout=$(AU_DOCKER_BROKEN=db docker_env docker_phase)
assert_contains "docker broken image rolled back" "$dout" "[FAIL] web/db: new image bbb2 was restarting, rolled back to bbb1"
assert_contains "docker rollback counters" "$dout" "updated=1 failed=1"
assert_eq "docker rollback image back" "sha256:bbb1" "$(cut -d'|' -f4 "$work/dk/containers/c2")"
assert_eq "docker rollback running" "running" "$(cut -d'|' -f5 "$work/dk/containers/c2")"

docker_reset
dout=$(
    PATH="$AU_FIXTURES/bin/docker:$PATH"
    AU_DOCKER_DIR="$work/dk"
    export AU_DOCKER_DIR
    DOCKER_COMPOSE_DIRS=""
    DOCKER_LABEL=""
    DOCKER_IN_WINDOW=yes
    REBOOT_WINDOW="03:00-05:00"
    AU_CHECK_FAILS=0
    AU_CHECK_WARNS=0
    docker_check
)
assert_contains "docker check supervisor" "$dout" "1 container(s) managed by the Home Assistant Supervisor: never touched"

docker_reset
dout=$(
    AU_NOW_HHMM=1200
    docker_env eval 'DOCKER_IN_WINDOW=yes; REBOOT_WINDOW="03:00-05:00"; docker_phase'
)
assert_contains "docker waits for the window" "$dout" "container images are updated inside the 03:00-05:00 window"
assert_contains "docker nothing done outside window" "$dout" "updated=0 failed=0"
# A closed window: at no time, and the words say what does it instead
docker_reset
dout=$(
    AU_NOW_HHMM=0330
    docker_env eval 'DOCKER_IN_WINDOW=yes; REBOOT_WINDOW="closed"; docker_phase'
)
assert_contains "docker waits with a closed window" "$dout" "container images are updated by a run with --reboot-if-needed (REBOOT_WINDOW is closed)"
assert_contains "docker nothing done with a closed window" "$dout" "updated=0 failed=0"

# ---- the containers after an upgrade that restarted Docker ----

# A Docker of files: c/NAME holds "running|STARTED" or "stopped|STARTED",
# no file is no such container; daemon is there while the daemon answers,
# pid holds its process. DR_BROKEN: names docker start fails for,
# DR_DIES: names that start and end at once
dr="$work/dr"
# shellcheck disable=SC2317
dr_run() {
    (
        AU_TMP="$dr/tmp"
        AU_ROOT="$dr/root"
        AU_LOG_FILE=/dev/null
        AU_DOCKER_POLL=1
        AU_DOCKER_DAEMON_WAIT=1
        DOCKER_HEALTH_TIMEOUT=1
        DOCKER_SETTLE=0
        DOCKER_RESTORE=${DR_MODE:-yes}
        report_line() { :; }
        log() { :; }
        check_item() { echo "[$1] $2"; }
        pidof() { cat "$dr/pid" 2>/dev/null; }
        systemctl() {
            echo "systemctl $*" >>"$dr/calls"

            if [ -f "$dr/startable" ]; then
                touch "$dr/daemon"
                echo 222 >"$dr/pid"
            fi
        }
        docker() {
            case "$1" in
            info) [ -f "$dr/daemon" ] ;;
            ps)
                [ -f "$dr/daemon" ] || return 1
                grep -l '^running' "$dr"/c/* 2>/dev/null | sed 's|.*/||'
                ;;
            inspect)
                [ -f "$dr/daemon" ] || return 1
                _dk_fmt=$3
                shift 3

                for _dk_c in "$@"; do
                    [ -f "$dr/c/$_dk_c" ] || return 1

                    case "$_dk_fmt" in
                    *Running*) grep -q '^running' "$dr/c/$_dk_c" && echo true || echo false ;;
                    *) printf '/%s|%s\n' "$_dk_c" "$(cut -d '|' -f 2 "$dr/c/$_dk_c")" ;;
                    esac
                done
                ;;
            start)
                echo "docker start $2" >>"$dr/calls"

                case " ${DR_BROKEN:-} " in
                *" $2 "*) return 1 ;;
                esac

                case " ${DR_DIES:-} " in
                *" $2 "*) return 0 ;;
                esac

                echo "running|2026-12-11T02:00:09Z" >"$dr/c/$2"
                ;;
            esac
        }
        "$@"
    )
}

# dr_reset - Home Assistant Supervised as it runs: the supervisor first
dr_reset() {
    rm -rf "$dr"
    mkdir -p "$dr/c" "$dr/tmp" "$dr/root/run/systemd/system"
    echo "running|2026-12-01T10:00:01Z" >"$dr/c/hassio_supervisor"
    echo "running|2026-12-01T10:00:20Z" >"$dr/c/homeassistant"
    echo "running|2026-12-01T10:00:40Z" >"$dr/c/addon_mosquitto"
    touch "$dr/daemon" "$dr/calls"
    echo 111 >"$dr/pid"
    dr_run docker_before
}

# dr_restarted NAME... - the upgrade restarted the daemon: everything
# stopped, and only the containers named came back by themselves
dr_restarted() {
    sed -i 's/^running/stopped/' "$dr"/c/*
    echo 222 >"$dr/pid"

    for dr_c in "$@"; do
        echo "running|2026-12-11T02:00:05Z" >"$dr/c/$dr_c"
    done
}

dr_reset
assert_eq "docker restore: noted in the order they were started" "hassio_supervisor homeassistant addon_mosquitto" \
    "$(cut -d '|' -f 1 "$dr/tmp/docker-before" | paste -s -d ' ' -)"
assert_eq "docker restore: Docker not touched by the upgrade, nothing said" "" "$(dr_run docker_restore)$(cat "$dr/calls")"
dr_restarted hassio_supervisor homeassistant addon_mosquitto
assert_eq "docker restore: restarted and all back" "[ok] Docker was restarted by the upgrade: all 3 container(s) that ran before run again" "$(dr_run docker_restore)"
assert_eq "docker restore: all back, nothing started" "" "$(cat "$dr/calls")"
# Without the process of the daemon (no pidof, another name) the
# containers say it: one that runs since before means no restart
dr_reset
rm -f "$dr/pid" "$dr/tmp/docker-pid"
sed -i 's/^running/stopped/' "$dr/c/addon_mosquitto"
assert_eq "docker restore: one container ended, the daemon stayed" "" "$(dr_run docker_restore)$(cat "$dr/calls")"
dr_restarted hassio_supervisor homeassistant addon_mosquitto
rm -f "$dr/pid"
assert_contains "docker restore: all started anew is a restart of the daemon" "$(dr_run docker_restore)" "[ok] Docker was restarted by the upgrade: all 3 container(s)"
# Home Assistant and its add-on stay down, as they do
dr_reset
dr_restarted hassio_supervisor
out=$(dr_run docker_restore)
assert_eq "docker restore: the ones that stayed down are started" \
    "[warn] Docker was restarted by the upgrade and these did not come back by themselves within 1 s: started them again: homeassistant addon_mosquitto" "$out"
assert_eq "docker restore: in the order they were started before" "docker start homeassistant|docker start addon_mosquitto" "$(paste -s -d '|' "$dr/calls")"
assert_eq "docker restore: they run" "running running" "$(cut -d '|' -f 1 "$dr/c/homeassistant") $(cut -d '|' -f 1 "$dr/c/addon_mosquitto")"
# Only said
dr_reset
dr_restarted hassio_supervisor
assert_eq "docker restore: report names them" \
    "[warn] Docker was restarted by the upgrade, not running since: homeassistant addon_mosquitto (DOCKER_RESTORE=report: docker start NAME brings one back)" \
    "$(DR_MODE=report dr_run docker_restore)"
assert_eq "docker restore: report starts nothing" "" "$(cat "$dr/calls")"
# Turned off: nothing noted, nothing done
dr_reset
rm -f "$dr/tmp/docker-before"
DR_MODE=no dr_run docker_before
dr_restarted
assert_eq "docker restore: off" "no " "$([ -f "$dr/tmp/docker-before" ] && echo yes || echo no) $(DR_MODE=no dr_run docker_restore)$(cat "$dr/calls")"
# One that cannot be started, one that ends at once
dr_reset
dr_restarted hassio_supervisor
out=$(DR_BROKEN=homeassistant DR_DIES=addon_mosquitto dr_run docker_restore)
assert_eq "docker restore: not brought back" \
    "[fail] not running after the restart of Docker, and docker start did not bring them back: homeassistant addon_mosquitto (docker logs NAME says why)" "$out"
# A container started with --rm ends with the daemon and is gone
dr_reset
dr_restarted hassio_supervisor homeassistant
rm -f "$dr/c/addon_mosquitto"
out=$(dr_run docker_restore)
assert_contains "docker restore: one that is gone" "$out" "[warn] no longer there after the restart of Docker (started with --rm?): addon_mosquitto"
assert_contains "docker restore: the others are back" "$out" "[ok] Docker was restarted by the upgrade: all 2 container(s) that ran before and are still there run again"
assert_eq "docker restore: one that is gone is not started" "" "$(cat "$dr/calls")"
# The daemon itself stayed down (an upgrade of containerd alone): started
dr_reset
dr_restarted
rm -f "$dr/daemon" "$dr/pid"
touch "$dr/startable"
out=$(dr_run docker_restore)
assert_contains "docker restore: the daemon is started" "$out" "[warn] the Docker daemon was not running after the upgrade: started it"
assert_contains "docker restore: and then the containers" "$out" "started them again: hassio_supervisor homeassistant addon_mosquitto"
assert_contains "docker restore: by its service" "$(cat "$dr/calls")" "systemctl start docker"
dr_reset
dr_restarted
rm -f "$dr/daemon" "$dr/pid"
assert_contains "docker restore: a daemon that does not come" "$(dr_run docker_restore)" \
    "[fail] the Docker daemon does not answer after the upgrade, and starting it did not help: the 3 container(s) that ran before are down (hassio_supervisor homeassistant addon_mosquitto)"
assert_contains "docker restore: the setting is checked" "$( (DOCKER_RESTORE=maybe && config_validate) 2>&1)" \
    "DOCKER_RESTORE must be one of: yes report no, got 'maybe'"

# ---- time window ----
window() {
    time_in_window "$1" "$2"
    echo $?
}

assert_eq "window inside" 0 "$(window 03:00-05:00 0300)"
assert_eq "window end is exclusive" 1 "$(window 03:00-05:00 0500)"
assert_eq "window before" 1 "$(window 03:00-05:00 0259)"
assert_eq "window octal safe" 0 "$(window 08:00-09:30 0859)"
assert_eq "window wraps midnight late" 0 "$(window 22:00-02:00 2330)"
assert_eq "window wraps midnight early" 0 "$(window 22:00-02:00 0130)"
assert_eq "window wraps midnight outside" 1 "$(window 22:00-02:00 1200)"
assert_eq "window empty is always open" 0 "$(window "" 1200)"
assert_eq "window malformed" 2 "$(window 3-5 1200)"
assert_eq "window bad hour" 2 "$(window 25:00-26:00 1200)"
assert_eq "window single digit hours" 0 "$(window 0:00-9:00 0859)"
assert_eq "window single digit end exclusive" 1 "$(window 0:00-9:00 0900)"
assert_eq "window always" 0 "$(window always 1234)"
assert_eq "window closed is never open" "1 1 1" "$(window closed 0000) $(window closed 0300) $(window closed 2359)"
assert_eq "window off means closed" 1 "$(window off 0300)"
assert_eq "window closed is a valid setting" "" "$( (REBOOT_WINDOW=closed && config_validate) 2>&1)"
assert_contains "window: another word is refused, and the words are named" "$( (REBOOT_WINDOW=never && config_validate) 2>&1)" \
    "REBOOT_WINDOW must look like HH:MM-HH:MM (or always, or closed), got 'never'"
assert_eq "window closed: what waits, in words" "a run with --reboot-if-needed (REBOOT_WINDOW is closed)" "$(REBOOT_WINDOW=closed && window_until)"
assert_eq "window: what waits, in words" "the 03:00-05:00 window" "$(REBOOT_WINDOW=03:00-05:00 && window_until)"
assert_eq "window whole day" 0 "$(window 00:00-24:00 2359)"
assert_eq "window whole day midnight" 0 "$(window 00:00-24:00 0000)"
assert_eq "window 24:00 only as end" 2 "$(window 24:00-05:00 1200)"
assert_eq "window bad minutes" 2 "$(window 3:60-5:00 1200)"

# ---- state ----
mkdir -p "$AU_STATE_DIR/state"
state_set pending_reboot "run-1 kernel 6.12.52-0-lts"
assert_eq "state roundtrip" "run-1 kernel 6.12.52-0-lts" "$(state_get pending_reboot)"
state_clear pending_reboot
assert_eq "state cleared" "gone" "$(state_get pending_reboot || echo gone)"

# ---- file permission checks ----
touch "$work/conf-ok" "$work/conf-bad"
chmod 644 "$work/conf-ok"
chmod 664 "$work/conf-bad"
assert_eq "trusted file" yes "$(file_has_perm_bit "$work/conf-ok" 020 002 && echo no || echo yes)"
assert_eq "group writable file" no "$(file_has_perm_bit "$work/conf-bad" 020 002 && echo no || echo yes)"

# ---- log pruning ----
mkdir -p "$work/prune"

for n in 1 2 3 4 5; do
    : >"$work/prune/2026010$n-000000-1.log"
done

(
    AU_LOG_DIR="$work/prune"
    LOG_KEEP=2
    log_prune
)
assert_eq "log prune keeps newest" "20260104-000000-1.log 20260105-000000-1.log" \
    "$(cd "$work/prune" && echo *.log)"

# ---- end to end ----
printf 'ROOT_MIN_MB=1\nBOOT_MIN_MB=1\nLOG_MIN_MB=1\n' >"$work/test.conf"
chmod 644 "$work/test.conf"

# e2e ROOTNAME STUBDIR args... - run the built script, output in $out, code in $rc
e2e() {
    e2e_root=$1
    e2e_stubs=$2
    shift 2
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$AU_FIXTURES/roots/$e2e_root" \
            PATH="$AU_FIXTURES/bin/$e2e_stubs:$PATH" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$AU_STATE_DIR" AU_LOG_DIR="$AU_LOG_DIR" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" "$@" 2>&1
    )
    rc=$?
}

# ZFSBootMenu in the whole program: the check warns and sets nothing, a
# dry run sets nothing, --fallback-entry and a run set the property
zeroot="$work/zeroot"
cp -a "$AU_FIXTURES/roots/alpine-sys" "$zeroot"
echo "zpool/ROOT/root-a / zfs rw,relatime 0 0" >"$zeroot/proc/mounts"
echo "zpool/ROOT/root-a / zfs rw 0 0" >"$zeroot/etc/fstab"
for f in vmlinuz-lts initramfs-lts vmlinuz-lts-lkg initramfs-lts-lkg; do
    echo "$f" >"$zeroot/boot/$f"
done

# zbm_e2e args... - the built script on that root, output in $out
zbm_e2e() {
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$zeroot" AU_TEST_UNAME_R=6.12.48-0-lts \
            PATH="$work/zbin:$AU_FIXTURES/bin/alpine:$PATH" ZPROPS="$work/zprops" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/zstate" AU_LOG_DIR="$AU_LOG_DIR" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" "$@" 2>&1
    )
}

zbm_props
zbm_e2e --check
assert_contains "zbm e2e: the check warns" "$out" "[warn] ZFSBootMenu boots the saved previous kernel /boot/vmlinuz-lts-lkg, not /boot/vmlinuz-lts"
zbm_e2e --dry-run
assert_eq "zbm e2e: check and dry run set nothing" no "$([ -f "$work/zprops/org.zfsbootmenu_kernel" ] && echo yes || echo no)"
zbm_e2e --fallback-entry
assert_contains "zbm e2e: --fallback-entry sets it" "$out" "[ok]   ZFSBootMenu: org.zfsbootmenu:kernel=/vmlinuz-lts\$ set on zpool/ROOT/root-a"
assert_eq "zbm e2e: the property" '/vmlinuz-lts$' "$(cat "$work/zprops/org.zfsbootmenu_kernel")"
zbm_e2e --check
assert_contains "zbm e2e: the check is fine then" "$out" "[ok]   ZFSBootMenu boots /boot/vmlinuz-lts (org.zfsbootmenu:kernel=/vmlinuz-lts\$)"
zbm_props
zbm_e2e
assert_eq "zbm e2e: a run that saves a kernel sets it" '/vmlinuz-lts$' "$(cat "$work/zprops/org.zfsbootmenu_kernel" 2>/dev/null)"

# And a run with nothing to upgrade, for a kernel saved before
zbm_props
echo "OK: 232 MiB in 152 packages" >"$work/zsim"
APK_SIMULATE="$work/zsim"
export APK_SIMULATE
zbm_e2e
unset APK_SIMULATE
assert_contains "zbm e2e: a run with nothing to upgrade" "$out" "nothing to upgrade"
assert_eq "zbm e2e: a run sets it" '/vmlinuz-lts$' "$(cat "$work/zprops/org.zfsbootmenu_kernel" 2>/dev/null)"

e2e alpine-sys alpine --check
assert_rc "check alpine-sys exit" 0

# The output going away (a dropped ssh session without a terminal) does
# not end the run: it finishes into the log. (Where SIGPIPE is ignored, as
# on some CI runners, the writes only fail; the result is the same)
rm -f "$AU_LOG_DIR"/*.log
(
    AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$AU_FIXTURES/roots/alpine-sys" \
        PATH="$AU_FIXTURES/bin/alpine:$PATH" \
        AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$AU_STATE_DIR" AU_LOG_DIR="$AU_LOG_DIR" \
        AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" \
        $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" --check 2>&1
) | head -n 1 >/dev/null
assert_contains "check finishes without its output" "$(cat "$AU_LOG_DIR"/*.log)" "Result: 0 failure(s)"
assert_contains "check alpine-sys platform" "$out" "alpine-sys - Alpine 3.22.2, repositories: v3.22, tagged: @testing=edge"
assert_contains "check alpine-sys tagged edge is healthy" "$out" "[ok]   package manager healthy"
assert_contains "check alpine-sys boot" "$out" "[ok]   /boot mounted (ext4)"
assert_contains "check alpine-sys count" "$out" "6 package change(s) pending"
assert_contains "check alpine-sys kernel" "$out" "kernel set would change (reboot needed): linux-lts zfs-lts"
case "$out" in
*"boot loader would change"*) assert_eq "check alpine-sys no boot loader line" "absent" "present" ;;
*) assert_eq "check alpine-sys no boot loader line" "absent" "absent" ;;
esac
assert_contains "check alpine-sys removal" "$out" "would remove 1 package(s)"

e2e alpine-mixed alpine --check
assert_rc "check untagged edge mix exit" 30
assert_contains "check untagged edge mix" "$out" "untagged repositories mix several branches: edge v3.22"

e2e alpine-sys-noboot alpine --check
assert_rc "check unmounted /boot exit" 30
assert_contains "check unmounted /boot" "$out" "[FAIL] /boot is in fstab but not mounted"

e2e alpine-sys broken --check
assert_rc "check refresh failure exit" 30
assert_contains "check refresh failure" "$out" "[FAIL] the package sources could not be asked (package metadata refresh failed after "
assert_contains "check refresh failure: what the package manager said" "$out" " s: http://dl-cdn.alpinelinux.org/alpine/v3.22/main: temporary error (try again later)), see "
# A refresh that takes its time says so while it waits
pout=$(
    AU_LOG_FILE="$work/refresh.log"
    AU_REFRESH_SAY=5
    : >"$AU_LOG_FILE"
    AU_BACKEND_PREFIXES=slowsrc
    # shellcheck disable=SC2317,SC2329
    slowsrc_refresh() {
        sleep 7
        echo "W: Failed to fetch http://deb.example/InRelease  Temporary failure resolving 'deb.example'" >>"$AU_LOG_FILE"
        return 100
    }
    packages_refresh
    # shellcheck disable=SC2153
    echo "rc=$? why=[$AU_REFRESH_WHY]"
)
assert_contains "refresh: said while it waits" "$pout" "[info] the package sources are asked for 5 s now: one of them may not answer"
assert_contains "refresh: how long, and why" "$pout" "s: Failed to fetch http://deb.example/InRelease  Temporary failure resolving 'deb.example']"
assert_contains "refresh: its exit" "$pout" "rc=100 why=[after "

e2e alpine-diskless alpine --check
assert_rc "check diskless exit" 0
assert_contains "check diskless media" "$out" "[ok]   boot media /media/usb mounted (vfat)"
assert_contains "check diskless modloop" "$out" "[ok]   modloop mounted"
assert_contains "check diskless staging" "$out" "kernel set builds in RAM (DISKLESS_STAGING=auto)"

# Ubuntu: Debian's apt, its own release and release upgrade
e2e ubuntu debian --check
assert_rc "check ubuntu exit" 0
assert_contains "check ubuntu platform" "$out" "ubuntu - Ubuntu 24.04.3 LTS (noble)"
assert_contains "check ubuntu plan" "$out" "package change(s) pending"
assert_not_contains "check ubuntu: no unattended-upgrades" "$out" "unattended-upgrades"
cp -R "$AU_FIXTURES/roots/ubuntu" "$work/uroot"
mkdir -p "$work/uroot/etc/apt/apt.conf.d" "$work/uroot/.fixture" "$work/uroot/etc/update-manager" "$work/ubin"
printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' >"$work/uroot/etc/apt/apt.conf.d/20auto-upgrades"
# ubuntu_e2e ARGS... - the run on that root, with a do-release-upgrade
# that turns it into 26.04 (UB_FAIL: it fails, UB_STAY: it ends well and
# changes nothing)
ubuntu_e2e() {
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$work/uroot" PATH="$work/ubin:$AU_FIXTURES/bin/debian:$PATH" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$AU_STATE_DIR" AU_LOG_DIR="$AU_LOG_DIR" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" UB_ROOT="$work/uroot" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" "$@" 2>&1
    )
    rc=$?
}
cat >"$work/ubin/do-release-upgrade" <<'STUB'
#!/bin/sh
case "$*" in
*-c*)
    echo "Checking for a new Ubuntu release"
    echo "New release '26.04 LTS' available."
    echo "Run 'do-release-upgrade' to upgrade to it."
    ;;
*DistUpgradeViewNonInteractive*)
    echo "do-release-upgrade $* SUSPEND=$NEEDRESTART_SUSPEND FRONTEND=$DEBIAN_FRONTEND" >>"$UB_ROOT/dru.log"

    if [ -n "${UB_FAIL:-}" ]; then
        mkdir -p "$UB_ROOT/var/log/dist-upgrade"
        echo "2026-12-04 10:00:01,123 ERROR Dpkg reported errors with libc6" >"$UB_ROOT/var/log/dist-upgrade/main.log"
        exit 1
    fi

    if [ -z "${UB_STAY:-}" ]; then
        sed -i 's/^VERSION_ID=.*/VERSION_ID="26.04"/; s/^PRETTY_NAME=.*/PRETTY_NAME="Ubuntu 26.04 LTS"/' "$UB_ROOT/etc/os-release"
    fi
    ;;
esac
STUB
# Nothing held
printf '#!/bin/sh\nexit 0\n' >"$work/ubin/apt-mark"
chmod +x "$work/ubin/do-release-upgrade" "$work/ubin/apt-mark"
ubuntu_e2e --check
assert_contains "check ubuntu: unattended-upgrades" "$out" "unattended-upgrades also upgrades this host"
# A release upgrade: first everything of the current release
ubuntu_e2e --release-upgrade --dry-run
assert_contains "ubuntu release: the current release first" "$out" "package(s)) would be done first"
assert_contains "ubuntu release: the release after them" "$out" "dry run: would upgrade to 26.04 now"
# For real: a run of the current release first, no notification of its
# own; what is still pending after it (the stand-in keeps it) stops it
ubuntu_e2e --release-upgrade
assert_contains "ubuntu release: upgraded within first" "$out" "Upgrades within the current release first ("
assert_contains "ubuntu release: still pending after" "$out" "still pending after a run"
assert_eq "ubuntu release: the release not started then" no "$([ -e "$work/uroot/dru.log" ] && echo yes || echo no)"
# The reboot that run left pending is not one of the tests that follow
rm -f "$AU_STATE_DIR/state/pending_reboot" "$AU_STATE_DIR/state/pending_reboot_boot_id"
: >"$work/uroot/.fixture/apt-simulate.txt"
ubuntu_e2e --release-upgrade --dry-run
assert_contains "ubuntu release: what it says first" "$out" "do-release-upgrade does the upgrade to 26.04 (non-interactive)"
assert_contains "ubuntu release: dry run" "$out" "dry run: would upgrade to 26.04 now"
assert_eq "ubuntu release: nothing ran" no "$([ -e "$work/uroot/dru.log" ] && echo yes || echo no)"
ubuntu_e2e --release-upgrade
assert_contains "ubuntu release: done" "$out" "upgraded to 26.04"
assert_contains "ubuntu release: its log" "$out" "/var/log/dist-upgrade/main.log"
assert_contains "ubuntu release: non-interactive, needrestart left alone" "$(cat "$work/uroot/dru.log")" "-f DistUpgradeViewNonInteractive SUSPEND=1 FRONTEND=noninteractive"
assert_eq "ubuntu release: the sources were not touched by us" "" "$(find "$work/uroot/etc/apt" -name '*.autoupgrade*')"
assert_contains "ubuntu release: the reboot it needs" "$out" "release upgrade to 26.04"
# It fails, or it ends and nothing changed: failed, and why (the reboot
# it left pending as if done)
rm -f "$AU_STATE_DIR/state/pending_reboot" "$AU_STATE_DIR/state/pending_reboot_boot_id"
sed -i 's/^VERSION_ID=.*/VERSION_ID="24.04"/' "$work/uroot/etc/os-release"
UB_FAIL=1 ubuntu_e2e --release-upgrade
assert_rc "ubuntu release failed" 1
assert_contains "ubuntu release failed: said" "$out" "the release upgrade to 26.04 failed"
assert_contains "ubuntu release failed: why" "$out" "ERROR Dpkg reported errors with libc6"
UB_STAY=1 ubuntu_e2e --release-upgrade
assert_contains "ubuntu release: still the old release" "$out" "do-release-upgrade ended without error, but the system is still on 24.04"
# Prompt=never: none to go to, and it is said why
printf '[DEFAULT]\nPrompt=never\n' >"$work/uroot/etc/update-manager/release-upgrades"
ubuntu_e2e --release-upgrade
assert_contains "ubuntu release: Prompt=never" "$out" "Already on the newest release"
rm -f "$work/uroot/etc/update-manager/release-upgrades"

e2e debian debian --check
assert_rc "check debian exit" 0
assert_contains "check debian platform" "$out" "debian - Debian 13.2 (trixie)"
assert_contains "check debian esp" "$out" "[ok]   /boot/efi mounted (vfat)"
assert_contains "check debian space plan" "$out" "MB (downloads"
assert_contains "check notifications" "$out" "[info] email: disabled (MAIL_TO is empty)"
assert_contains "check debian esp space" "$out" "[ok]   /boot/efi:"
assert_contains "check debian kernel" "$out" "linux-image-6.12.57+deb13-amd64 linux-image-amd64"
assert_contains "check debian disruptive" "$out" "disruptive (restart services), held until the 03:00-05:00 window: docker-ce"
out=$(
    AU_NOW_HHMM=0330 AU_TEST_SOURCE=0 AU_ROOT="$AU_FIXTURES/roots/debian" PATH="$AU_FIXTURES/bin/debian:$PATH" \
        AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$AU_STATE_DIR" AU_LOG_DIR="$AU_LOG_DIR" \
        AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" \
        $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" --check 2>&1
)
assert_contains "check debian disruptive in window" "$out" "upgraded now as the window is open: docker-ce"

e2e pikvm pikvm --check
assert_rc "check pikvm exit" 0
assert_contains "check pikvm platform" "$out" "pikvm - PiKVM OS (Arch Linux ARM), kvmd 4.94-1"
assert_contains "check pikvm count" "$out" "3 package change(s) pending"
assert_contains "check pikvm kernel" "$out" "kernel set would change (reboot needed): linux-rpi-pikvm"

# Proxmox needs the Debian stubs plus its own tools
e2e_proxmox() {
    e2e_px_root=$1
    shift
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$AU_FIXTURES/roots/$e2e_px_root" \
            PATH="$AU_FIXTURES/bin/proxmox:$AU_FIXTURES/bin/debian:$PATH" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$AU_STATE_DIR" AU_LOG_DIR="$AU_LOG_DIR" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" "$@" 2>&1
    )
    rc=$?
}

e2e_proxmox proxmox --check
assert_rc "check proxmox exit" 0
assert_contains "check proxmox platform" "$out" "proxmox - Proxmox VE 9.0.10 on Debian 13.1 (trixie)"
assert_contains "check proxmox boot tool" "$out" "[ok]   proxmox-boot-tool manages 2 ESP(s)"
assert_contains "check proxmox guests" "$out" "running guests: 2 VM(s), 1 container(s)"
assert_contains "check proxmox kernel" "$out" "proxmox-kernel-6.14.11-4-pve-signed proxmox-kernel-6.14 zfsutils-linux"
assert_contains "check proxmox boot loader" "$out" "[info] boot loader would change: grub-efi-amd64 proxmox-grub shim-signed"

assert_contains "check proxmox repo present" "$out" "[ok]   proxmox-boot-tool"
case "$out" in
*"no Proxmox VE repository"* | *"end of life"*) assert_eq "check proxmox 9 no repo/eol warning" "none" "warned" ;;
*) assert_eq "check proxmox 9 no repo/eol warning" "none" "none" ;;
esac

e2e_proxmox proxmox8-norepo --check
assert_rc "check proxmox 8 exit" 0
assert_contains "check proxmox 8 platform" "$out" "Proxmox VE 8.4.0 on Debian 12.15 (bookworm)"
assert_contains "check proxmox 8 no repo" "$out" "[warn] no Proxmox VE repository enabled"
assert_contains "check proxmox 8 eol" "$out" "[warn] Proxmox VE 8 reached end of life on 2026-08-31, upgrade by hand (pve8to9)"
assert_contains "check proxmox 8 nothing pending" "$out" "nothing to upgrade"

e2e_proxmox proxmox-enterprise --check
assert_rc "check proxmox enterprise exit" 30
assert_contains "check proxmox enterprise" "$out" "enterprise repository enabled without an active subscription (notfound)"

e2e_proxmox proxmox-subscribed --check
assert_rc "check proxmox subscribed exit" 0

e2e raspios debian --check
assert_rc "check raspios exit" 1
assert_contains "check raspios message" "$out" "Raspberry Pi OS is not supported"

e2e debian debian --status
assert_rc "status exit" 0
assert_contains "status lock" "$out" "Run lock:      free"
assert_contains "status reboot" "$out" "Reboot:        none pending"
assert_contains "status log" "$out" "Last run log:  $AU_LOG_DIR/"

# --status finds logs in the /run fallback used on a read-only root, also
# when an empty log directory exists (PiKVM: /var/log is a tmpfs)
mkdir -p "$work/run/log" "$work/run/state" "$work/no-log"
: >"$work/run/log/20261119-180324-1.log"
out=$(
    AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$AU_FIXTURES/roots/pikvm" PATH="$AU_FIXTURES/bin/pikvm:$PATH" \
        AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/no-state" AU_LOG_DIR="$work/no-log" \
        AU_RUN_DIR="$work/run" AU_LOCK_FILE="$AU_LOCK_FILE" \
        $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" --status 2>&1
)
assert_contains "status uses run fallback" "$out" "Last run log:  $work/run/log/20261119-180324-1.log (in /run, lost at reboot)"

# INFO lines stay off the terminal unless --verbose
e2e debian debian --check
case "$out" in
*"[INFO]"*) assert_eq "check hides INFO lines" "hidden" "shown" ;;
*) assert_eq "check hides INFO lines" "hidden" "hidden" ;;
esac

# --test-notify end to end with the stubs
printf 'MAIL_TO="ops@example.org"\nMAIL_FROM="au@host.example.com"\nMAIL_HELO="host.example.com"\nWEBHOOK_URL="https://hook.example/h?token=x"\n' >"$work/notify.conf"
chmod 644 "$work/notify.conf"
out=$(
    AU_TEST_SOURCE=0 AU_ROOT="$AU_FIXTURES/roots/debian" \
        PATH="$AU_FIXTURES/bin/notify:$AU_FIXTURES/bin/debian:$PATH" \
        AU_DIG_DIR="$work/dig" AU_CURL_LOG="$work/curl-e2e.log" AU_CURL_FAIL_HOSTS="mx1.example.org" \
        AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$AU_STATE_DIR" AU_LOG_DIR="$AU_LOG_DIR" \
        AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
        $AU_TEST_SHELL "$AU_BIN" --config "$work/notify.conf" --test-notify 2>&1
)
rc=$?
assert_rc "test-notify exit" 0
assert_contains "test-notify transport" "$out" "Email to ops@example.org, transport mx"
assert_contains "test-notify mx list" "$out" "example.org: mail servers: mx1.example.org mx2.example.org"
assert_contains "test-notify fallback" "$out" "example.org: mx1.example.org failed: curl: (7)"
assert_contains "test-notify delivered" "$out" "example.org: delivered via mx2.example.org"
assert_contains "test-notify webhook redacted" "$out" "Webhook to https://hook.example/h?..."
assert_eq "test-notify spools nothing" 0 "$(notify_spool_count)"
assert_contains "test mail body" "$(cat "$work/curl-e2e.log.upload.2")" "This is a test message from autoupgrade"

# A secrets file readable by others is refused
printf 'SMTP_PASSWORD=x\n' >"$work/secrets"
chmod 644 "$work/secrets"
out=$(
    AU_TEST_SOURCE=0 AU_ROOT="$AU_FIXTURES/roots/debian" PATH="$AU_FIXTURES/bin/debian:$PATH" \
        AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$AU_STATE_DIR" AU_LOG_DIR="$AU_LOG_DIR" \
        AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/secrets" \
        $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" --check 2>&1
)
rc=$?
assert_rc "readable secrets exit" 1
assert_contains "readable secrets message" "$out" "must be owned by root with mode 600"

# The installer keeps an existing configuration: content and mode
stage="$work/stage"
rm -rf "$stage"
DESTDIR="$stage" INIT=openrc $AU_TEST_SHELL "$top/tools/install.sh" >/dev/null 2>&1
assert_eq "install creates config" yes "$([ -f "$stage/etc/autoupgrade/autoupgrade.conf" ] && echo yes || echo no)"
assert_eq "install creates config root only" yes \
    "$([ -n "$(find "$stage/etc/autoupgrade/autoupgrade.conf" -perm 600)" ] && echo yes || echo no)"
chmod 644 "$stage/etc/autoupgrade/autoupgrade.conf"
assert_contains "install tightens a readable config" "$(DESTDIR="$stage" INIT=openrc $AU_TEST_SHELL "$top/tools/install.sh" 2>&1)" \
    "made $stage/etc/autoupgrade/autoupgrade.conf readable by root only"
assert_eq "install config now root only" yes \
    "$([ -n "$(find "$stage/etc/autoupgrade/autoupgrade.conf" -perm 600)" ] && echo yes || echo no)"
printf 'MAIL_TO="me@example.org"\n' >"$stage/etc/autoupgrade/autoupgrade.conf"
chmod 600 "$stage/etc/autoupgrade/autoupgrade.conf"
printf 'POSTBOOT_DELAY=5\n' >"$stage/etc/conf.d/autoupgrade-postboot"
echo "old example" >"$stage/etc/autoupgrade/autoupgrade.conf.example"
iout=$(DESTDIR="$stage" INIT=openrc $AU_TEST_SHELL "$top/tools/install.sh" 2>&1)
assert_contains "install reports kept config" "$iout" "kept $stage/etc/autoupgrade/autoupgrade.conf"
assert_eq "install keeps config content" 'MAIL_TO="me@example.org"' "$(cat "$stage/etc/autoupgrade/autoupgrade.conf")"
assert_eq "install keeps config mode" yes \
    "$([ -n "$(find "$stage/etc/autoupgrade/autoupgrade.conf" -perm 600)" ] && echo yes || echo no)"
assert_eq "install keeps conf.d" "POSTBOOT_DELAY=5" "$(cat "$stage/etc/conf.d/autoupgrade-postboot")"
assert_contains "install refreshes example" "$(cat "$stage/etc/autoupgrade/autoupgrade.conf.example")" "DOCKER_COMPOSE_DIRS"
assert_eq "install one cron line" 1 "$(grep -c autoupgrade "$stage/etc/crontabs/root")"
# With systemd: the timer is stopped before the units are read again, or a
# run missed while the host was down starts in the middle of the deploy
assert_eq "install: the timer stands still while systemd reads the units" "stop daemon-reload touch restart" \
    "$(sed -n '/^systemd)/,/^openrc)/p' "$top/tools/install.sh" | awk '
        /systemctl stop autoupgrade.timer/ { print "stop" }
        /systemctl daemon-reload/ { print "daemon-reload" }
        /touch .*stamp-autoupgrade.timer/ { print "touch" }
        /systemctl restart autoupgrade.timer/ { print "restart" }' | paste -s -d ' ' -)"
DESTDIR="$stage" INIT=openrc $AU_TEST_SHELL "$top/tools/install.sh" --schedule-time 04:05 >/dev/null 2>&1
assert_eq "install schedule time replaces the line" "5 4 * * * /usr/local/sbin/autoupgrade 2>&1 | logger -t autoupgrade-cron" \
    "$(grep autoupgrade "$stage/etc/crontabs/root")"
DESTDIR="$stage" INIT=openrc $AU_TEST_SHELL "$top/tools/install.sh" --no-schedule >/dev/null 2>&1
assert_eq "install no-schedule removes the line" 0 "$(grep -c autoupgrade "$stage/etc/crontabs/root")"
sstage="$work/sdstage"
rm -rf "$sstage"
DESTDIR="$sstage" INIT=systemd $AU_TEST_SHELL "$top/tools/install.sh" --schedule-time 03:40 >/dev/null 2>&1
assert_eq "install systemd timer time" "OnCalendar=*-*-* 03:40:00" \
    "$(grep '^OnCalendar=' "$sstage/etc/systemd/system/autoupgrade.timer")"
assert_eq "install no kernel hook without postinst.d" no \
    "$([ -e "$sstage/etc/kernel/postinst.d/zz-autoupgrade-xen-kernel" ] && echo yes || echo no)"

# Debian kernel install hook, with the installed path
mkdir -p "$sstage/etc/kernel/postinst.d"
PREFIX=/usr DESTDIR="$sstage" INIT=systemd $AU_TEST_SHELL "$top/tools/install.sh" >/dev/null 2>&1
khook="$sstage/etc/kernel/postinst.d/zz-autoupgrade-xen-kernel"
assert_eq "install kernel hook executable" yes "$([ -x "$khook" ] && echo yes || echo no)"
assert_contains "install kernel hook path" "$(cat "$khook")" "/usr/sbin/autoupgrade --decompress-kernel"
PREFIX=/usr DESTDIR="$sstage" INIT=systemd $AU_TEST_SHELL "$top/tools/install.sh" --uninstall >/dev/null 2>&1
assert_eq "uninstall removes kernel hook" no "$([ -e "$khook" ] && echo yes || echo no)"
assert_eq "uninstall removes completion" no \
    "$([ -e "$sstage/usr/share/bash-completion/completions/autoupgrade" ] && echo yes || echo no)"

# Bash completion: installed where bash-completion looks, an older copy
# under PREFIX removed; completes options and files
mkdir -p "$stage/usr/local/share/bash-completion/completions"
echo old >"$stage/usr/local/share/bash-completion/completions/autoupgrade"
DESTDIR="$stage" INIT=openrc $AU_TEST_SHELL "$top/tools/install.sh" --no-schedule >/dev/null 2>&1
bcomp="$stage/usr/share/bash-completion/completions/autoupgrade"
assert_eq "install completion" yes "$([ -f "$bcomp" ] && echo yes || echo no)"
assert_eq "install removes old completion" no \
    "$([ -e "$stage/usr/local/share/bash-completion/completions/autoupgrade" ] && echo yes || echo no)"

if have bash; then
    # shellcheck disable=SC2016
    bout=$(bash -c '. "$1"; COMP_WORDS=(autoupgrade --dr); COMP_CWORD=1; _autoupgrade; printf "%s\n" "${COMPREPLY[@]}"' _ "$bcomp")
    assert_eq "completion of an option" "--dry-run" "$bout"
    : >"$work/compfile.conf"
    # shellcheck disable=SC2016
    bout=$(cd "$work" && bash -c '. "$1"; COMP_WORDS=(autoupgrade --config compf); COMP_CWORD=2; _autoupgrade; printf "%s\n" "${COMPREPLY[@]}"' _ "$bcomp")
    assert_eq "completion of a file" "compfile.conf" "$bout"

    # deploy.sh: options from its usage, hosts from the hosts file, the
    # --run options in a comma list, setting names
    printf 'vpn-home root@10.99.0.1\ncabin root@guest # comment\n' >"$work/comp-hosts.conf"

    # dcomp WORD... - what the deploy completion offers for the last word
    dcomp() {
        # shellcheck disable=SC2016
        DEPLOY_HOSTS="$work/comp-hosts.conf" DEPLOY_LOG="$work/no-log" bash -c '
            . "$1"
            shift
            compopt() { :; }
            COMP_WORDS=("$@")
            COMP_CWORD=$((${#COMP_WORDS[@]} - 1))
            _deploy
            printf "%s\n" "${COMPREPLY[@]}"' _ "$top/tools/deploy-completion.bash" "$top/tools/deploy.sh" "$@" |
            tr '\n' ' ' | sed 's/ $//'
    }

    assert_eq "deploy completion option" "--outdated" "$(dcomp --outd)"
    assert_contains "deploy completion all options" "$(dcomp -)" "--configure"
    assert_not_contains "deploy completion no text" "$(dcomp -)" ");"
    assert_eq "deploy completion hosts" "cabin vpn-home" "$(dcomp '')"
    assert_eq "deploy completion run options" "dry-run,no-reboot dry-run,no-notify" "$(dcomp --run = dry-run,no)"
    assert_eq "deploy completion route" "primary" "$(dcomp --route pr)"
    assert_eq "deploy completion exclude" "vpn-home,cabin" "$(dcomp --exclude vpn-home,ca)"
    assert_eq "deploy completion setting" "REBOOT_WINDOW=" "$(dcomp --set REBOOT_WI)"
else
    echo "(bash not installed, completion tests skipped)"
fi

# The hook never fails a kernel installation
out=$(sh "$top/etc/kernel/zz-autoupgrade-xen-kernel" 6.12.0-1-amd64 "$work/no-such-image" 2>&1)
rc=$?
assert_rc "kernel hook missing image exit" 0

# Deploy configuration: keys set in place, secrets 600, restore on errors
cfg="$work/cfgstage"
rm -rf "$cfg" "$work/dep"
mkdir -p "$cfg/etc/autoupgrade" "$work/dep/settings" "$work/dep/secret"
printf '# Recipients\nMAIL_TO=""\nREBOOT="notify"\n' >"$cfg/etc/autoupgrade/autoupgrade.conf"
printf 'MAIL_TO="a@example.org"\n' >"$work/dep/settings/MAIL_TO"
printf 'IP_VERSION="4"\n' >"$work/dep/settings/IP_VERSION"
printf 'SMTP_PASSWORD="p\\"w"\n' >"$work/dep/secret/SMTP_PASSWORD"
DESTDIR="$cfg" $AU_TEST_SHELL "$top/tools/configure.sh" "$work/dep" >/dev/null 2>&1
assert_eq "configure sets keys in place" '# Recipients|MAIL_TO="a@example.org"|REBOOT="notify"|IP_VERSION="4"' \
    "$(paste -s -d '|' "$cfg/etc/autoupgrade/autoupgrade.conf")"
assert_eq "configure secrets mode" yes "$([ -n "$(find "$cfg/etc/autoupgrade/secrets" -perm 600)" ] && echo yes || echo no)"
# shellcheck source=/dev/null
assert_eq "configure secret value" 'p"w' "$(. "$cfg/etc/autoupgrade/secrets"; printf '%s' "$SMTP_PASSWORD")"
rm -rf "$work/dep"/settings/* "$work/dep"/secret/*
printf 'MAIL_TO="broken\n' >"$work/dep/settings/MAIL_TO"
assert_eq "configure rejects broken syntax" 1 \
    "$(DESTDIR="$cfg" $AU_TEST_SHELL "$top/tools/configure.sh" "$work/dep" >/dev/null 2>&1; echo $?)"
assert_eq "configure restored previous config" 'MAIL_TO="a@example.org"' "$(grep '^MAIL_TO=' "$cfg/etc/autoupgrade/autoupgrade.conf")"

# tunnel_why: a jump host that may not forward, or cannot reach the host
eval "$(sed -n '/^tunnel_why() {/,/^}/p' "$top/tools/deploy.sh")"

# How the details call the last run: a REBOOTING run by the boot since
eval "$(sed -n '/^run_outcome() {/,/^}/p' "$top/tools/deploy.sh")"
assert_eq "outcome ok" OK "$(run_outcome 1764000000:OK 1763000000 0)"
assert_eq "outcome rebooted" REBOOTED "$(run_outcome 1764000000:REBOOTING 1764000100 0)"
assert_eq "outcome reboot waits" "REBOOT WAITS" "$(run_outcome 1764000000:REBOOTING 1763000000 1)"
assert_eq "outcome not rebooted" "NOT REBOOTED, booted before the run" "$(run_outcome 1764000000:REBOOTING 1763000000 0)"
assert_eq "outcome boot unknown" "REBOOTING, r asks whether it came" "$(run_outcome 1764000000:REBOOTING - 0)"
assert_eq "outcome pending" "REBOOT DUE" "$(run_outcome 1764000000:REBOOT_PENDING 1763000000 0)"
assert_eq "outcome action" "ACTION NEEDED" "$(run_outcome 1764000000:ACTION_NEEDED 1763000000 0)"
# shellcheck disable=SC2016
printf '#!/bin/sh\nif [ -n "$TW_SAYS" ]; then echo "channel 0: open failed: $TW_SAYS" >&2; fi\nexit 255\n' >"$work/tw-ssh"
chmod +x "$work/tw-ssh"
tw_of() {
    (
        ssh_cmd="$work/tw-ssh"
        h_via=root@jump:2222
        h_dest=root@10.0.0.5
        h_port=""
        TW_SAYS=$1
        export TW_SAYS
        tunnel_why
    )
}
assert_eq "tunnel why prohibited" "root@jump does not allow forwarding: AllowTcpForwarding yes (or local) in its /etc/ssh/sshd_config, Alpine has no there" \
    "$(tw_of 'administratively prohibited: open failed')"
assert_eq "tunnel why unreachable" "root@jump cannot reach 10.0.0.5 port 22: connect failed: Connection refused" \
    "$(tw_of 'connect failed: Connection refused')"
assert_eq "tunnel why other" no "$(tw_of '' >/dev/null && echo yes || echo no)"

# The common settings on a new install: tags filled in, --set wins; on a
# host with a configuration they are left out
rm -rf "$cfg" "$work/dep"
mkdir -p "$cfg/etc" "$work/dep/defaults" "$work/dep/settings"
echo gw1 >"$cfg/etc/hostname"
printf 'MAIL_FROM="<host>@valitron.net"\n' >"$work/dep/defaults/MAIL_FROM"
printf 'MAIL_HELO="<hostname>.<address>"\n' >"$work/dep/defaults/MAIL_HELO"
printf 'MAIL_TO="all@example.org"\n' >"$work/dep/defaults/MAIL_TO"
printf 'MAIL_TO="me@example.org"\n' >"$work/dep/settings/MAIL_TO"
AU_FRESH=1 AU_TAG_HOST=web AU_TAG_ADDRESS=10.0.0.2 DESTDIR="$cfg" $AU_TEST_SHELL "$top/tools/configure.sh" "$work/dep" >/dev/null 2>&1
assert_eq "defaults with tags" 'MAIL_FROM="web@valitron.net"|MAIL_HELO="gw1.10.0.0.2"|MAIL_TO="me@example.org"' \
    "$(grep '^MAIL_' "$cfg/etc/autoupgrade/autoupgrade.conf" | sort | paste -s -d '|')"
printf 'MAIL_FROM="other@valitron.net"\n' >"$work/dep/defaults/MAIL_FROM"
AU_FRESH=0 DESTDIR="$cfg" $AU_TEST_SHELL "$top/tools/configure.sh" "$work/dep" >/dev/null 2>&1
assert_eq "defaults only on a new install" 'MAIL_FROM="web@valitron.net"' "$(grep '^MAIL_FROM=' "$cfg/etc/autoupgrade/autoupgrade.conf")"
# <fqdn>: the name in full; <host> without the domain when only the host's
# own name is known
rm -rf "$cfg"
mkdir -p "$cfg/etc"
echo gw1.lan >"$cfg/etc/hostname"
printf 'MAIL_HELO="<fqdn>"\n' >"$work/dep/defaults/MAIL_HELO"
printf 'MAIL_FROM="<host>@valitron.net"\n' >"$work/dep/defaults/MAIL_FROM"
AU_FRESH=1 AU_TAG_HOST=fw-st101 AU_TAG_FQDN=fw-st101.valitron.net DESTDIR="$cfg" $AU_TEST_SHELL "$top/tools/configure.sh" "$work/dep" >/dev/null 2>&1
assert_eq "defaults with fqdn" 'MAIL_FROM="fw-st101@valitron.net"|MAIL_HELO="fw-st101.valitron.net"' \
    "$(grep '^MAIL_\(FROM\|HELO\)=' "$cfg/etc/autoupgrade/autoupgrade.conf" | sort | paste -s -d '|')"
rm -rf "$cfg"
mkdir -p "$cfg/etc"
echo gw1.lan >"$cfg/etc/hostname"
AU_FRESH=1 DESTDIR="$cfg" $AU_TEST_SHELL "$top/tools/configure.sh" "$work/dep" >/dev/null 2>&1
assert_eq "defaults tags from the hostname" 'MAIL_FROM="gw1@valitron.net"|MAIL_HELO="gw1.lan"' \
    "$(grep '^MAIL_\(FROM\|HELO\)=' "$cfg/etc/autoupgrade/autoupgrade.conf" | sort | paste -s -d '|')"
printf 'MAIL_HELO="<hostname>.<address>"\n' >"$work/dep/defaults/MAIL_HELO"
# tag_host: the name for <host>
eval "$(sed -n '/^tag_host() {/,/^}/p' "$top/tools/deploy.sh")"
assert_eq "tag host domain cut" fw-st101 "$(tag_host fw-st101.valitron.net)"
assert_eq "tag host user cut" web "$(tag_host root@web.lan)"
assert_eq "tag host ipv4 whole" 10.0.0.2 "$(tag_host root@10.0.0.2)"
assert_eq "tag host ipv6 whole" fd00::2 "$(tag_host fd00::2)"
assert_eq "tag host plain" ha-minibomb "$(tag_host ha-minibomb)"
# SCHEDULE: the daily run of a new install; the command line wins, a host
# that has autoupgrade keeps its own
froot="$work/froot"
rm -rf "$froot"
mkdir -p "$froot/etc"
printf 'SCHEDULE="off"\nMAIL_TO="all@example.org"\n' >"$work/sched-defaults.conf"
fdeploy() {
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$froot" DESTDIR="$froot" INIT=openrc \
        DEPLOY_DEFAULTS="$work/sched-defaults.conf" DEPLOY_HOSTS="$work/no-hosts" \
        $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check "$@" root@guest 2>&1
}
assert_contains "defaults schedule off" "$(fdeploy)" "not scheduled (--no-schedule)"
assert_eq "defaults with the schedule" 'MAIL_TO="all@example.org"' "$(grep '^MAIL_TO=' "$froot/etc/autoupgrade/autoupgrade.conf")"
assert_contains "command line schedule wins" "$(fdeploy --schedule-time 04:00)" "scheduled daily at 04:00"
assert_contains "schedule said with the host's time zone" "$(TZ=ICT-7 fdeploy --schedule-time 04:00)" "scheduled daily at 04:00 ICT ("
assert_contains "defaults schedule only new" "$(fdeploy)" "scheduled daily at 04:00"
printf 'SCHEDULE="25:00"\n' >"$work/sched-defaults.conf"
assert_contains "defaults bad schedule" "$(fdeploy)" "SCHEDULE takes HH:MM or off"
printf 'FOO=1\n' >"$work/bad-defaults.conf"
assert_contains "defaults unknown key" "$(DEPLOY_DEFAULTS="$work/bad-defaults.conf" DEPLOY_HOSTS="$work/no-hosts" \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check root@x 2>&1)" "unknown key(s) FOO"
# A setting of the program itself in the common settings: said with where
# it belongs, and from the overview moved there on a yes before a deploy
# starts; what else would stop the deploy is said in a box
printf 'MAIL_TO="a@example.org"\nRUN_NEAR_MIN=45\n' >"$work/mis-defaults.conf"
assert_contains "defaults program setting said" "$(DEPLOY_DEFAULTS="$work/mis-defaults.conf" DEPLOY_CONF="$work/mis-deploy.conf" DEPLOY_HOSTS="$work/no-hosts" \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check root@x 2>&1)" "RUN_NEAR_MIN is no setting of a host but of this program: the line belongs in $work/mis-deploy.conf"
# shellcheck disable=SC2317,SC2329
(
    eval "$(sed -n '/^program_keys() {/,/^}/p;/^defaults_misplaced() {/,/^}/p;/^defaults_move_misplaced() {/,/^}/p;/^defaults_check() {/,/^}/p;/^defaults_list() {/,/^}/p;/^defaults_file() {/,/^}/p;/^defaults_schedule() {/,/^}/p;/^deploy_conf_str() {/,/^}/p;/^deploy_conf_set() {/,/^}/p;/^known_keys() {/,/^}/p;/^center_preflight() {/,/^}/p;/^fail() {/,/^}/p' "$top/tools/deploy.sh")"
    stage=$work
    deploy_conf=$work/mis-deploy.conf
    DEPLOY_DEFAULTS=$work/mis-defaults.conf
    no_defaults=0
    S_WARN=""
    S_OFF=""
    c_msg=""
    ui_modal_confirm() { printf '%s\n' "$@" >"$work/pf.box"; }
    ui_modal() { printf '%s\n' "$@" >"$work/pf.box2"; }
    center_preflight && pf_rc=0 || pf_rc=$?
    printf 'rc=%s %s\n' "$pf_rc" "$c_msg" >"$work/pf.out"
    printf 'FOO=1\n' >>"$work/mis-defaults.conf"
    center_preflight && pf_rc=0 || pf_rc=$?
    printf 'rc=%s\n' "$pf_rc" >"$work/pf.out2"
) >/dev/null 2>&1
assert_contains "preflight asks to move it" "$(cat "$work/pf.box" 2>/dev/null)" "Move it there now?"
assert_contains "preflight moved it" "$(cat "$work/pf.out" 2>/dev/null)" "rc=0 RUN_NEAR_MIN moved from $work/mis-defaults.conf to $work/mis-deploy.conf"
assert_eq "preflight program setting where it belongs" "RUN_NEAR_MIN=45" "$(grep -v '^#' "$work/mis-deploy.conf" 2>/dev/null)"
assert_eq "preflight common settings without it" "MAIL_TO=\"a@example.org\"|FOO=1" "$(paste -s -d '|' "$work/mis-defaults.conf")"
assert_contains "preflight says what stops a deploy" "$(cat "$work/pf.box2" 2>/dev/null)" "unknown key(s) FOO"
assert_eq "preflight does not start then" "rc=1" "$(cat "$work/pf.out2" 2>/dev/null)"

# --- Xen guest kernels ---------------------------------------------------

# u32le N - four bytes, little endian
u32le() {
    for _u_shift in 0 8 16 24; do
        printf '%b' "\\0$(printf '%03o' $((($1 >> _u_shift) & 255)))"
    done
}

# make_bzimage FORMAT OUT - a bzImage like the kernel build makes it: boot
# header with setup_sects, payload_offset and payload_length, the payload
# compressed with FORMAT followed by the uncompressed size
make_bzimage() {
    _mb_elf="$work/kimg.elf"
    {
        printf '\177ELF'
        i=0

        while [ $i -lt 4000 ]; do
            echo "fake kernel line $i"
            i=$((i + 1))
        done
    } >"$_mb_elf"
    _mb_size=$(wc -c <"$_mb_elf" | tr -d ' ')

    case "$1" in
    gzip) gzip -9c "$_mb_elf" ;;
    xz) xz -c --check=crc32 "$_mb_elf" ;;
    zstd) zstd -qc "$_mb_elf" ;;
    lz4) printf '\002!L\030payload' ;;
    junk) printf '\037\213\010junk-that-is-no-gzip' ;;
    esac >"$work/kimg.payload"
    u32le "$_mb_size" >>"$work/kimg.payload"
    _mb_len=$(wc -c <"$work/kimg.payload" | tr -d ' ')
    {
        # 0..496, setup_sects=1 at 497, filler up to "HdrS" at 514
        head -c 497 /dev/zero
        printf '\001'
        head -c 16 /dev/zero
        printf 'HdrS'
        # up to payload_offset (584) and payload_length (588)
        head -c 66 /dev/zero
        u32le 16
        u32le "$_mb_len"
        # rest of the 1024 byte setup, then 16 bytes before the payload
        head -c 432 /dev/zero
        head -c 16 /dev/zero
        cat "$work/kimg.payload"
    } >"$2"
}

for fmt in gzip xz zstd; do

    if ! command -v "$fmt" >/dev/null 2>&1; then
        echo "== $fmt not installed, kernel unpack test skipped"
        continue
    fi

    make_bzimage "$fmt" "$work/vmlinuz-$fmt"
    assert_eq "kimg $fmt detected" "$fmt" "$(kimg_payload "$work/vmlinuz-$fmt" | awk '{ print $3 }')"
    out=$(kimg_decompress "$work/vmlinuz-$fmt")
    rc=$?
    assert_rc "kimg $fmt unpack exit" 0
    assert_eq "kimg $fmt unpack format" "$fmt" "$out"
    assert_eq "kimg $fmt unpacked is the kernel" "$(cksum <"$work/kimg.elf")" "$(cksum <"$work/vmlinuz-$fmt")"
    assert_eq "kimg $fmt no temp file" "" "$(find "$work" -maxdepth 1 -name '*autoupgrade-tmp')"
done

# An uncompressed kernel stays as it is
cp "$work/kimg.elf" "$work/vmlinuz-elf"
out=$(kimg_decompress "$work/vmlinuz-elf")
rc=$?
assert_rc "kimg elf exit" 0
assert_eq "kimg elf nothing done" "" "$out"

# A broken payload changes nothing
make_bzimage junk "$work/vmlinuz-junk"
before=$(cksum <"$work/vmlinuz-junk")
out=$(kimg_decompress "$work/vmlinuz-junk")
rc=$?
assert_rc "kimg junk exit" 1
assert_contains "kimg junk reason" "$out" "unpacking the gzip payload failed"
assert_eq "kimg junk unchanged" "$before" "$(cksum <"$work/vmlinuz-junk")"

# A missing unpacker is named with its package
if ! command -v lz4 >/dev/null 2>&1; then
    make_bzimage lz4 "$work/vmlinuz-lz4"
    out=$(kimg_decompress "$work/vmlinuz-lz4")
    assert_contains "kimg missing tool" "$out" "lz4 is not installed (package lz4)"
fi

# Not a kernel at all
echo "hello" >"$work/vmlinuz-text"
out=$(kimg_decompress "$work/vmlinuz-text")
assert_contains "kimg unknown" "$out" "not a kernel image with a known compression"

# Which systems unpack (XEN_GUEST_KERNEL); auto is for x86 guests
# shellcheck disable=SC2317,SC2329
uname() {
    if [ "${1:-}" = -m ]; then
        echo x86_64
    else
        command uname "$@"
    fi
}
xg="$work/xenguest"
mkdir -p "$xg/proc/xen" "$xg/sys/hypervisor"
: >"$xg/proc/xen/capabilities"
xen_wanted() {
    (
        AU_ROOT=$1
        XEN_GUEST_KERNEL=$2
        xen_kernel_wanted && echo yes || echo no
    )
}

for gt in PV PVH HVM; do
    echo "$gt" >"$xg/sys/hypervisor/guest_type"
    want=yes

    if [ "$gt" = HVM ]; then
        want=no
    fi

    assert_eq "xen kernel auto $gt" "$want" "$(xen_wanted "$xg" auto)"
done

# A PVH guest booted by grub keeps the bzImage: grub cannot load an ELF
echo PVH >"$xg/sys/hypervisor/guest_type"
echo 'BOOT_IMAGE=/boot/vmlinuz-lts root=/dev/xvda1 modules=ext4' >"$xg/proc/cmdline"
assert_eq "xen kernel auto PVH grub" no "$(xen_wanted "$xg" auto)"
assert_eq "xen kernel decompress PVH grub" yes "$(xen_wanted "$xg" decompress)"
echo PV >"$xg/sys/hypervisor/guest_type"
assert_eq "xen kernel auto PV grub" yes "$(xen_wanted "$xg" auto)"
rm -f "$xg/proc/cmdline"

echo PV >"$xg/sys/hypervisor/guest_type"
assert_eq "xen kernel keep" no "$(xen_wanted "$xg" keep)"
assert_eq "xen kernel auto bare metal" no "$(xen_wanted "$work/no-such-root" auto)"
assert_eq "xen kernel decompress bare metal" yes "$(xen_wanted "$work/no-such-root" decompress)"

# The verification before a reboot unpacks it, --check only reports
if command -v xz >/dev/null 2>&1; then
    make_bzimage xz "$work/vmlinuz-verify"
    out=$(
        AU_ROOT=$xg
        AU_MODE=check
        xen_kernel_verify 6.12.0-1-amd64 "$work/vmlinuz-verify"
    )
    assert_contains "xen verify check reports" "$out" "is xz compressed, it is unpacked before a reboot"
    assert_eq "xen verify check leaves it" xz "$(kimg_payload "$work/vmlinuz-verify" | awk '{ print $3 }')"
    out=$(
        AU_ROOT=$xg
        AU_MODE=run
        xen_kernel_verify 6.12.0-1-amd64 "$work/vmlinuz-verify"
    )
    assert_contains "xen verify run unpacks" "$out" "kernel image for Xen (PV) unpacked (xz)"
    make_bzimage junk "$work/vmlinuz-verify"
    out=$(
        AU_ROOT=$xg
        AU_MODE=run
        xen_kernel_verify 6.12.0-1-amd64 "$work/vmlinuz-verify"
    )
    rc=$?
    assert_rc "xen verify failure blocks" 1
    assert_contains "xen verify failure reason" "$out" "[FAIL] 6.12.0-1-amd64: kernel image for Xen (PV): unpacking the gzip payload failed"
    echo "not a bzImage" >"$work/vmlinuz-verify"
    out=$(
        AU_ROOT=$xg
        AU_MODE=run
        xen_kernel_verify 6.12.0-1-amd64 "$work/vmlinuz-verify"
    )
    rc=$?
    assert_rc "xen verify unknown format does not block" 0
    assert_contains "xen verify unknown format" "$out" "unknown format, left as it is"

    # PVH booted by grub: an unpacked image is put back from its package
    echo PVH >"$xg/sys/hypervisor/guest_type"
    echo 'BOOT_IMAGE=/boot/vmlinuz-lts root=/dev/xvda1' >"$xg/proc/cmdline"
    make_bzimage xz "$work/vmlinuz-pvh.bz"
    cp "$work/kimg.elf" "$work/vmlinuz-pvh"
    out=$(
        AU_ROOT=$xg
        AU_MODE=check
        XEN_GUEST_KERNEL=auto
        xen_kernel_verify 6.18.65-0-lts "$work/vmlinuz-pvh"
    )
    assert_contains "xen pvh grub check" "$out" "[FAIL] 6.18.65-0-lts: kernel image for Xen (PVH booted by grub) is uncompressed, grub cannot load it"
    assert_eq "xen pvh grub check leaves it" yes "$(kimg_is_elf "$work/vmlinuz-pvh" && echo yes || echo no)"
    out=$(
        # shellcheck disable=SC2317,SC2329
        apk() {
            case "$1 $2" in
            "info -W") echo "$3 is owned by linux-lts-6.18.65-r0" ;;
            "fix -q") echo "apk fix $3" >"$work/pvh.log" && cp "$work/vmlinuz-pvh.bz" "$work/vmlinuz-pvh" ;;
            esac
        }
        AU_ROOT=$xg
        AU_MODE=run
        AU_BACKEND=alpine-sys
        AU_TMP=$work
        XEN_GUEST_KERNEL=auto
        xen_kernel_verify 6.18.65-0-lts "$work/vmlinuz-pvh"
    )
    rc=$?
    assert_rc "xen pvh grub run repairs" 0
    assert_contains "xen pvh grub reinstalled" "$out" "[ok]   6.18.65-0-lts: kernel image for Xen (PVH booted by grub) was uncompressed, grub cannot load that: linux-lts reinstalled"
    assert_eq "xen pvh grub apk fix" "apk fix linux-lts" "$(cat "$work/pvh.log")"
    assert_eq "xen pvh grub bzImage back" xz "$(kimg_payload "$work/vmlinuz-pvh" | awk '{ print $3 }')"
    out=$(
        AU_ROOT=$xg
        AU_MODE=run
        XEN_GUEST_KERNEL=auto
        xen_kernel_verify 6.18.65-0-lts "$work/vmlinuz-pvh"
    )
    assert_eq "xen pvh grub bzImage left alone" "" "$out"
    cp "$work/kimg.elf" "$work/vmlinuz-pvh"
    out=$(
        # shellcheck disable=SC2317,SC2329
        apk() {
            :
        }
        AU_ROOT=$xg
        AU_MODE=run
        AU_BACKEND=alpine-sys
        AU_TMP=$work
        XEN_GUEST_KERNEL=auto
        xen_kernel_verify 6.18.65-0-lts "$work/vmlinuz-pvh"
    )
    rc=$?
    assert_rc "xen pvh grub unrepaired blocks" 1
    assert_contains "xen pvh grub unrepaired" "$out" "no package owns $work/vmlinuz-pvh"

    # Diskless: the image comes from the package of the set's release
    mkdir -p "$work/pvh-pkg/boot"
    cp "$work/vmlinuz-pvh.bz" "$work/pvh-pkg/boot/vmlinuz-virt"
    tar -czf "$work/pvh-pkg.apk" -C "$work/pvh-pkg" boot/vmlinuz-virt
    cp "$work/kimg.elf" "$work/vmlinuz-pvh"
    out=$(
        # shellcheck disable=SC2317,SC2329
        apk() {
            if [ "$1" = fetch ]; then
                echo "apk $*" >"$work/pvh.log"
                cp "$work/pvh-pkg.apk" "$4/linux-virt-6.18.65-r0.apk"
            fi
        }
        AU_ROOT=$xg
        AU_MODE=run
        AU_BACKEND=alpine-diskless
        AU_TMP=$work
        XEN_GUEST_KERNEL=auto
        xen_kernel_verify 6.18.65-0-virt "$work/vmlinuz-pvh"
    )
    rc=$?
    assert_rc "xen pvh grub diskless repairs" 0
    assert_contains "xen pvh grub diskless fetch" "$(cat "$work/pvh.log")" "fetch -q -o $work/kimg-fetch linux-virt=6.18.65-r0"
    assert_contains "xen pvh grub diskless item" "$out" "was uncompressed, grub cannot load that: the image from linux-virt=6.18.65-r0 put back"
    assert_eq "xen pvh grub diskless bzImage" xz "$(kimg_payload "$work/vmlinuz-pvh" | awk '{ print $3 }')"
    rm -f "$xg/proc/cmdline"
    echo PV >"$xg/sys/hypervisor/guest_type"

    # The hook mode of the built script
    make_bzimage xz "$work/vmlinuz-hook"
    printf 'MAIL_TO=""\n' >"$work/hook.conf"
    chmod 644 "$work/hook.conf"
    out=$(AU_TEST_SOURCE=0 AU_ALLOW_NONROOT=1 AU_ROOT=$xg $AU_TEST_SHELL "$AU_BIN" --config "$work/hook.conf" --decompress-kernel "$work/vmlinuz-hook" 2>&1)
    rc=$?
    assert_rc "xen hook exit" 0
    assert_contains "xen hook message" "$out" "unpacked (xz) for Xen"
    assert_eq "xen hook unpacked" "$(cksum <"$work/kimg.elf")" "$(cksum <"$work/vmlinuz-hook")"
fi

# A dom0 knows which kernel compressions its loader unpacks: the libraries
# libxenguest is linked against
xd="$work/xendom0"
mkdir -p "$xd/proc/xen" "$xd/usr/lib" "$xd/sys/hypervisor/version" "$xd/sys/hypervisor/compilation" "$xd/sys/hypervisor/properties"
echo control_d >"$xd/proc/xen/capabilities"
assert_eq "xen loader: no libxenguest" "rc 1" "$(AU_ROOT=$xd xen_loader_formats; echo "rc $?")"
printf 'ELF\0libxenctrl.so.4.19\0libz.so.1\0liblzma.so.5\0libzstd.so.1\0libc.musl-x86_64.so.1\0' >"$xd/usr/lib/libxenguest.so.4.19"
assert_eq "xen loader formats" "gzip,xz,lzma,zstd" "$(AU_ROOT=$xd xen_loader_formats)"
printf 'ELF\0libxenctrl.so.4.17\0libc.so.6\0' >"$xd/usr/lib/libxenguest.so.4.19"
assert_eq "xen loader: linked against none" "none" "$(AU_ROOT=$xd xen_loader_formats)"
printf 'ELF\0libz.so.1\0libbz2.so.1.0\0liblzo2.so.2\0' >"$xd/usr/lib/libxenguest.so.4.19"
assert_eq "xen loader: without zstd" "gzip,bzip2,lzo" "$(AU_ROOT=$xd xen_loader_formats)"
printf 'ELF\0libz.so.1\0liblzma.so.5\0libzstd.so.1\0' >"$xd/usr/lib/libxenguest.so.4.19"
assert_eq "xen hypervisor: not known" "rc 1" "$(AU_ROOT=$xd xen_hv_id; echo "rc $?")"
echo 4 >"$xd/sys/hypervisor/version/major"
echo 19 >"$xd/sys/hypervisor/version/minor"
echo .1 >"$xd/sys/hypervisor/version/extra"
echo 'Tue Oct 14 10:00:00 UTC 2026' >"$xd/sys/hypervisor/compilation/compile_date"
echo 'Mon Oct 13 git:abcdef' >"$xd/sys/hypervisor/properties/changeset"
xd_id=$(AU_ROOT=$xd xen_hv_id)
assert_eq "xen hypervisor id" "4.19.1-$(cat "$xd/sys/hypervisor/compilation/compile_date" "$xd/sys/hypervisor/properties/changeset" | cksum | awk '{ print $1 }')" "$xd_id"
out=$(
    AU_ROOT=$xd
    AU_BACKEND=alpine
    AU_MODE=check
    # shellcheck disable=SC2317,SC2329
    xen_check_auto() { :; }
    # shellcheck disable=SC2317,SC2329
    xen_check_shutdown() { :; }
    check_xen
)
assert_contains "check on a dom0: what its loader unpacks" "$out" "Xen dom0: guest kernels its loader unpacks itself: gzip, xz, lzma, zstd (/usr/lib/libxenguest.so.4.19, hypervisor $xd_id)"

# A guest that was told so keeps a kernel of such a compression as it is
# packaged: only with auto, not when grub in the guest loads it, and only
# while the hypervisor is the one it was told for
if command -v xz >/dev/null 2>&1; then
    cp -r "$xd/sys/hypervisor/version" "$xd/sys/hypervisor/compilation" "$xd/sys/hypervisor/properties" "$xg/sys/hypervisor/"
    echo PV >"$xg/sys/hypervisor/guest_type"
    mkdir -p "$xg/etc/autoupgrade"
    xt="$xg/etc/autoupgrade/xen-dom0"
    # dom0_loads MODE - yes when the xz kernel stays as packaged
    dom0_loads() {
        (
            AU_ROOT=$xg
            AU_XEN_DOM0=$xt
            XEN_GUEST_KERNEL=$1
            xen_kernel_dom0_loads "$work/vmlinuz-told" && echo yes || echo no
        )
    }
    make_bzimage xz "$work/vmlinuz-told"
    rm -f "$xt"
    assert_eq "xen guest not told: unpacks" no "$(dom0_loads auto)"
    echo "dabomb gzip,xz,lzma,zstd $xd_id" >"$xt"
    chmod 644 "$xt"
    # A PV guest may be booted by grub in the guest (pvgrub2), which leaves
    # no BOOT_IMAGE= behind and reads no zstd: its kernels are unpacked
    # whatever its dom0 unpacks ("error: not xen image" otherwise)
    assert_eq "xen PV guest told: unpacks all the same" no "$(dom0_loads auto)"
    out=$(
        AU_ROOT=$xg
        AU_XEN_DOM0=$xt
        XEN_GUEST_KERNEL=auto
        check_xen_guest_kernel
    )
    assert_contains "check: a PV guest" "$out" "a PV guest may be booted by grub in the guest, which reads no zstd, so what the dom0 dabomb unpacks (gzip, xz, lzma, zstd) does not count"
    out=$(
        AU_ROOT=$xg
        AU_XEN_DOM0=$xt
        AU_MODE=run
        XEN_GUEST_KERNEL=auto
        cp "$work/vmlinuz-told" "$work/vmlinuz-pv"
        xen_kernel_verify 6.12.0-1-amd64 "$work/vmlinuz-pv"
    )
    assert_contains "xen verify on a PV guest that was told: unpacked" "$out" "kernel image for Xen (PV) unpacked (xz"
    echo PVH >"$xg/sys/hypervisor/guest_type"
    assert_eq "xen PVH guest told: the dom0 loads it" yes "$(dom0_loads auto)"
    assert_eq "xen guest told, decompress says always" no "$(dom0_loads decompress)"
    echo 'BOOT_IMAGE=/boot/vmlinuz root=/dev/xvda2' >"$xg/proc/cmdline"
    assert_eq "xen guest told, grub in the guest loads it" no "$(dom0_loads auto)"
    out=$(
        AU_ROOT=$xg
        AU_XEN_DOM0=$xt
        XEN_GUEST_KERNEL=auto
        check_xen_guest_kernel
    )
    assert_contains "check: grub in the guest" "$out" "grub in the guest loads them, so what the dom0 dabomb unpacks (gzip, xz, lzma, zstd) does not count"
    rm -f "$xg/proc/cmdline"
    echo "dabomb gzip,zstd $xd_id" >"$xt"
    assert_eq "xen guest told, not this compression" no "$(dom0_loads auto)"
    echo "dabomb gzip,xz,lzma,zstd 4.17.5-1" >"$xt"
    assert_eq "xen guest told for another hypervisor" no "$(dom0_loads auto)"
    out=$(
        AU_ROOT=$xg
        AU_XEN_DOM0=$xt
        XEN_GUEST_KERNEL=auto
        check_xen_guest_kernel
    )
    assert_contains "check: another hypervisor" "$out" "the hypervisor here ($xd_id) is not the one the control center told about (dabomb: 4.17.5-1), so nothing is kept as packaged until a deploy tells again"
    echo "dabomb gzip,xz \$(touch $work/told-pwned) $xd_id" >"$xt"
    assert_eq "xen guest told: a line that is not one" no "$(dom0_loads auto)"
    assert_eq "xen guest told: nothing ran" no "$([ -e "$work/told-pwned" ] && echo yes || echo no)"
    echo "dabomb gzip,xz,lzma,zstd $xd_id" >"$xt"
    chmod 666 "$xt"
    assert_eq "xen guest told by a file others can write" no "$(dom0_loads auto)"
    chmod 644 "$xt"
    out=$(
        AU_ROOT=$xg
        AU_XEN_DOM0=$xt
        XEN_GUEST_KERNEL=auto
        check_xen_guest_kernel
    )
    assert_contains "check: told" "$out" "Xen guest: its dom0 dabomb unpacks gzip, xz, lzma, zstd kernels itself (told by the control center), a new kernel of such a compression stays as packaged"
    out=$(
        AU_ROOT=$xg
        AU_XEN_DOM0=$xt
        XEN_GUEST_KERNEL=decompress
        check_xen_guest_kernel
    )
    assert_contains "check: decompress" "$out" "new kernels are unpacked so the dom0 can load them (XEN_GUEST_KERNEL=decompress)"
    # The verification before a reboot leaves it, and so does the hook
    before=$(cksum <"$work/vmlinuz-told")
    out=$(
        AU_ROOT=$xg
        AU_XEN_DOM0=$xt
        AU_MODE=run
        XEN_GUEST_KERNEL=auto
        xen_kernel_verify 6.12.0-1-amd64 "$work/vmlinuz-told"
    )
    assert_contains "xen verify: stays as packaged" "$out" "stays as packaged (xz): its dom0 dabomb loads that itself"
    assert_eq "xen verify: the image is untouched" "$before" "$(cksum <"$work/vmlinuz-told")"
    printf 'MAIL_TO=""\n' >"$work/told.conf"
    chmod 644 "$work/told.conf"
    out=$(AU_TEST_SOURCE=0 AU_ALLOW_NONROOT=1 AU_ROOT=$xg $AU_TEST_SHELL "$AU_BIN" --config "$work/told.conf" --decompress-kernel "$work/vmlinuz-told" 2>&1)
    rc=$?
    assert_rc "xen hook told exit" 0
    assert_contains "xen hook told message" "$out" "stays as packaged (xz): the dom0 dabomb loads that itself"
    assert_eq "xen hook told: the image is untouched" "$before" "$(cksum <"$work/vmlinuz-told")"
    # Told for another hypervisor: unpacked as before
    echo "dabomb gzip,xz,lzma,zstd 4.17.5-1" >"$xt"
    out=$(AU_TEST_SOURCE=0 AU_ALLOW_NONROOT=1 AU_ROOT=$xg $AU_TEST_SHELL "$AU_BIN" --config "$work/told.conf" --decompress-kernel "$work/vmlinuz-told" 2>&1)
    assert_contains "xen hook told for another hypervisor" "$out" "unpacked (xz) for Xen"
    rm -f "$xt"
    echo PV >"$xg/sys/hypervisor/guest_type"
fi

unset -f uname

# DISKLESS_STAGING takes auto, ram, media or an absolute path
staging_ok() {
    if (
        config_defaults
        DISKLESS_STAGING=$1
        config_validate
    ) >/dev/null 2>&1; then
        echo yes
    else
        echo no
    fi
}
assert_eq "smtp url default" "smtps://smtp.gmail.com:465" "$(
    config_defaults
    printf '%s' "$SMTP_URL"
)"
assert_eq "staging auto valid" yes "$(staging_ok auto)"
assert_eq "staging path valid" yes "$(staging_ok /mnt/data)"
assert_eq "staging relative path refused" no "$(staging_ok data)"

# The md arrays and ZFS pools of a host, found by themselves
mkdir -p "$work/droot/proc" "$work/droot/dev" "$work/dbin"
cat >"$work/dbin/zpool" <<'STUB'
#!/bin/sh
case "$1" in
list) cat "$ZP_DIR/list" 2>/dev/null; exit "$(cat "$ZP_DIR/rc" 2>/dev/null || echo 0)" ;;
status) [ -z "$3" ] && cat "$ZP_DIR"/*.status || cat "$ZP_DIR/$3.status" ;;
esac
STUB
chmod +x "$work/dbin/zpool"
dstate() {
    (
        PATH="$work/dbin:$PATH"
        ZP_DIR="$work/zp"
        AU_ROOT="$work/droot"
        export ZP_DIR
        "$@"
    )
}
rm -rf "$work/zp"
mkdir -p "$work/zp"
assert_eq "disks: none here, nothing said" "" "$(dstate disks_state)"
cat >"$work/droot/proc/mdstat" <<'MDSTAT'
Personalities : [raid1] [raid6] [raid5] [raid4] [raid0]
md0 : active raid1 sdb1[1] sda1[0]
      976630464 blocks super 1.2 [2/2] [UU]
      bitmap: 0/8 pages [0KB], 65536KB chunk

md1 : active raid1 sdb2[1](F) sda2[0]
      976630464 blocks super 1.2 [2/1] [U_]

md2 : active (auto-read-only) raid5 sdc1[3] sdb3[1] sda3[0]
      1953259520 blocks super 1.2 level 5, 512k chunk, algorithm 2 [3/2] [UU_]
      [==>..................]  recovery = 12.6% (37043392/292945152) finish=127.5min speed=33440K/sec

md3 : inactive sdd1[0](S)
      976630464 blocks super 1.2

md4 : active raid0 sdf1[1] sde1[0]
      1953259520 blocks super 1.2 512k chunks

md5 : active raid1 sdh1[2] sdg1[1](F) sdg2[0]
      976630464 blocks super 1.2 [2/2] [UU]
      	resync=DELAYED

md6 : broken raid0 sdj1[1] sdi1[0]
      1953259520 blocks super 1.2 512k chunks

md126 : active raid1 sda[1] sdb[0]
      976630464 blocks super external:/md127/0 [2/2] [UU]

md127 : inactive sdb[1](S) sda[0](S)
      6306 blocks super external:imsm

md99 : active raid1 sdz1[0]
      976630464 blocks super 1.2 [2/1] [U_]

unused devices: <none>
MDSTAT

for dn in 0 1 2 3 4 5 6 126 127; do
    : >"$work/droot/dev/md$dn"
done

mkdir -p "$work/droot/sys/block/md0/md/dev-sda1" "$work/droot/sys/block/md0/md/dev-sdb1" "$work/droot/sys/block/md2/md"
echo 0 >"$work/droot/sys/block/md0/md/dev-sda1/errors"
echo 12 >"$work/droot/sys/block/md0/md/dev-sdb1/errors"
echo raid1 >"$work/droot/sys/block/md0/md/level"
echo 128 >"$work/droot/sys/block/md0/md/mismatch_cnt"
echo raid5 >"$work/droot/sys/block/md2/md/level"
echo 8 >"$work/droot/sys/block/md2/md/mismatch_cnt"
dout=$(dstate disks_md)
assert_contains "md: in order" "$dout" "ok md0 (raid1): all 2 disks"
assert_contains "md: read errors are a sign" "$dout" "warn md0: sdb1 had 12 read error(s), put right from the other disks"
assert_not_contains "md: places that differ on a mirror are not one" "$dout" "md0: 128"
assert_contains "md: degraded, with the disk that failed" "$dout" "fail md1 (raid1): degraded, 1 of 2 disks, failed: sdb2"
assert_contains "md: rebuilding" "$dout" "fail md2 (raid5): degraded, 2 of 3 disks, rebuilding 12.6%"
assert_contains "md: places that differ on a raid5" "$dout" "warn md2: 8 sectors do not match, by its last check"
assert_contains "md: not running" "$dout" "fail md3: not running, it has only sdd1"
assert_contains "md: without redundancy" "$dout" "ok md4 (raid0): running"
assert_contains "md: a spare took over" "$dout" "fail md5 (raid1): failed: sdg1, another disk took its place"
assert_contains "md: broken" "$dout" "fail md6 (raid0): broken"
assert_contains "md: firmware RAID" "$dout" "ok md126 (raid1): all 2 disks"
assert_not_contains "md: the container of a firmware RAID is never active" "$dout" "md127"
assert_not_contains "md: that of the host of a container is not ours" "$dout" "md99"

# ZFS: healthy, a disk gone, errors put right, data lost, a word of its own
printf 'tank\tONLINE\nbad\tDEGRADED\nerrs\tONLINE\nlost\tONLINE\nword\tONLINE\nbusy\tONLINE\n' >"$work/zp/list"
echo "pool 'tank' is healthy" >"$work/zp/tank.status"
cat >"$work/zp/bad.status" <<'ZP'
  pool: bad
 state: DEGRADED
status: One or more devices could not be used because the label is missing or
	invalid.  Sufficient replicas exist for the pool to continue
	functioning in a degraded state.
action: Replace the device using 'zpool replace'.
  scan: resilver in progress since Mon Dec 28 01:00:00 2026
	1.20T / 2.00T scanned at 1G/s, 600G / 2.00T issued at 500M/s
	600G resilvered, 29.30% done, 00:47:00 to go
config:

	NAME                      STATE     READ WRITE CKSUM
	bad                       DEGRADED     0     0     0
	  mirror-0                DEGRADED     0     0     0
	    ata-WDC_WD40-1        ONLINE       0     0     0
	    1234567890123456789   UNAVAIL      0     0     0  was /dev/sdb1
	spares
	  sdx                     AVAIL

errors: No known data errors
ZP
cat >"$work/zp/errs.status" <<'ZP'
  pool: errs
 state: ONLINE
status: One or more devices has experienced an unrecoverable error.  An
	attempt was made to correct the error.  Applications are unaffected.
action: Determine if the device needs to be replaced
config:

	NAME        STATE     READ WRITE CKSUM
	errs        ONLINE       0     0     0
	  raidz1-0  ONLINE       0     0     0
	    sdc     ONLINE       0     0     0
	    sdd     ONLINE       3     0  1.2K

errors: No known data errors
ZP
cat >"$work/zp/lost.status" <<'ZP'
  pool: lost
 state: ONLINE
status: One or more devices has experienced an error resulting in data
	corruption.  Applications may be affected.
config:

	NAME        STATE     READ WRITE CKSUM
	lost        ONLINE       0     0     0
	  sde       ONLINE       0     0     2

errors: 1 data errors, use '-v' for a list
ZP
cat >"$work/zp/word.status" <<'ZP'
  pool: word
 state: ONLINE
status: Mismatch between pool hostid and system hostid on imported pool.
action: Export this pool on all systems on which it is imported.
config:

	NAME        STATE     READ WRITE CKSUM
	word        ONLINE       0     0     0
	  sdf       ONLINE       0     0     0

errors: No known data errors
ZP
cat >"$work/zp/busy.status" <<'ZP'
  pool: busy
 state: ONLINE
status: One or more devices is currently being resilvered.  The pool will
	continue to function, possibly in a degraded state.
  scan: resilver in progress since Mon Dec 28 01:00:00 2026
	600G resilvered, 29.30% done, 00:47:00 to go
config:

	NAME        STATE     READ WRITE CKSUM
	busy        ONLINE       0     0     0
	  sdg       ONLINE       0     0     0

errors: No known data errors
ZP
dout=$(dstate disks_zfs)
assert_contains "zfs: healthy" "$dout" "ok ZFS pool tank: healthy"
assert_contains "zfs: a disk gone, by the name it had" "$dout" "fail ZFS pool bad: DEGRADED, sdb1 UNAVAIL, rebuilding 29.30%"
assert_contains "zfs: errors put right are a sign" "$dout" "warn ZFS pool errs: works, but sdd (errors: 3 read, 0 write, 1.2K checksum)"
assert_contains "zfs: data lost" "$dout" "fail ZFS pool lost: has lost data, sde (errors: 0 read, 0 write, 2 checksum)"
assert_contains "zfs: what zpool says else" "$dout" "warn ZFS pool word: Mismatch between pool hostid and system hostid on imported pool."
assert_contains "zfs: rebuilding with all disks" "$dout" "ok ZFS pool busy: healthy, rebuilding 29.30%"
assert_eq "zfs: one line for a pool" 6 "$(printf '%s\n' "$dout" | grep -c .)"
echo 124 >"$work/zp/rc"
assert_eq "zfs: no answer" "fail zpool gives no answer: a pool may be waiting for its disks" "$(dstate disks_zfs)"
rm -f "$work/zp/rc"

# SNAPSHOT: the snapshots autoupgrade --snapshot and a release upgrade take
mkdir -p "$work/snapbin" "$work/sroot/run" "$work/sroot/img"
cat >"$work/snapbin/zfs" <<'STUB'
#!/bin/sh
echo "zfs $*" >>"$SNAP_LOG"
eval "last=\${$#}"

case "$1" in
snapshot)
    shift

    # Several at once only within one pool, as zfs has it
    if [ "$(printf '%s\n' "$@" | cut -d / -f 1 | sort -u | grep -c .)" -gt 1 ]; then
        echo "cannot create snapshots : multiple snapshots of same fs not allowed" >&2
        exit 1
    fi

    case "${SNAP_FAIL:-}" in
    '') ;;
    1 | "${1%%/*}")
        echo "cannot create snapshots: boom" >&2
        exit 1
        ;;
    esac
    ;;
list)
    case "$*" in
    *"-t snapshot"*)
        printf '%s@autoupgrade-20260101-000000\n%s@manual\n%s@autoupgrade-20260201-000000\n' "$last" "$last" "$last"
        printf '%s@autoupgrade-20260301-000000\n%s@autoupgrade-20260401-000000\n' "$last" "$last"
        ;;
    */img/*) echo tank/images ;;
    *"name zpool/"*)
        # SNAP_NOZFS: a container, which has the name and no ZFS
        [ -z "${SNAP_NOZFS:-}" ] || exit 1
        echo "$last"
        ;;
    *" tank") echo tank ;;
    *) exit 1 ;;
    esac
    ;;
esac
STUB
cat >"$work/snapbin/qm" <<'STUB'
#!/bin/sh
echo "qm $*" >>"$SNAP_LOG"

case "$1" in
list) printf '      VMID NAME       STATUS     MEM(MB)\n       100 win11      running    8192\n' ;;
listsnapshot) printf '`-> autoupgrade_20260101_000000 x\n `-> autoupgrade_20260201_000000 x\n  `-> byhand x\n  `-> autoupgrade_20260301_000000 x\n   `-> autoupgrade_20260401_000000 x\n    `-> current\n' ;;
esac
STUB
cat >"$work/snapbin/pct" <<'STUB'
#!/bin/sh
echo "pct $*" >>"$SNAP_LOG"

case "$1" in
list) printf 'VMID       Status     Lock         Name\n200        running                 dns\n' ;;
esac
STUB
cat >"$work/snapbin/xl" <<'STUB'
#!/bin/sh
case "$1 $2" in
"domid web") echo 5 ;;
"list ") printf 'Name ID Mem VCPUs State Time\nDomain-0 0 1024 1 r 1\nweb 5 512 1 b 1\n' ;;
*) exit 1 ;;
esac
STUB
cat >"$work/snapbin/xenstore-ls" <<'STUB'
#!/bin/sh
cat <<'OUT'
/local/domain/5/device/vbd/51712/backend = "/local/domain/0/backend/vbd/5/51712"
/local/domain/5/device/vbd/51712/backend-id = "0"
/local/domain/5/device/vbd/51728/backend = "/local/domain/2/backend/vbd/5/51728"
/local/domain/5/device/vbd/51728/backend-id = "2"
OUT
STUB
cat >"$work/snapbin/xenstore-read" <<'STUB'
#!/bin/sh
case "$1" in
/local/domain/0/backend/vbd/5/51712/params) echo /dev/zvol/tank/vm/web ;;
/local/domain/2/backend/vbd/5/51728/params) echo /dev/zvol/pool2/web-data ;;
/local/domain/2/name) echo zfshost ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' >"$work/snapbin/xenstore-list"
chmod +x "$work/snapbin"/*
: >"$work/sroot/img/disk.img"
# snap CMD ARGS... - a snapshot function with the stubs, its calls logged
snap() {
    (
        PATH="$work/snapbin:$PATH"
        SNAP_LOG="$work/snap.log"
        AU_ROOT="$work/sroot"
        AU_LOG_FILE=""
        export SNAP_LOG SNAP_FAIL SNAP_NOZFS
        "$@"
    ) 2>&1
}
rm -f "$work/snap.log"
sout=$(SNAPSHOT_KEEP=3 snap snapshot_zfs tank/a tank/b)
assert_contains "snapshot said" "$sout" "snapshot tank/a@autoupgrade-20"
assert_eq "snapshot together" 1 "$(grep -c '^zfs snapshot tank/a@autoupgrade-[0-9-]* tank/b@autoupgrade-[0-9-]*$' "$work/snap.log")"
assert_eq "snapshot prune oldest" "zfs destroy tank/a@autoupgrade-20260101-000000" "$(grep '^zfs destroy tank/a' "$work/snap.log")"
assert_not_contains "snapshot prune only its own" "$(cat "$work/snap.log")" "@manual"
# SNAPSHOT_KEEP_DAYS: younger ones stay whatever their number
rm -f "$work/snap.log"
SNAPSHOT_KEEP=1 SNAPSHOT_KEEP_DAYS=36500 snap snapshot_zfs tank/a >/dev/null
assert_eq "snapshot prune: young ones stay" 0 "$(grep -c '^zfs destroy' "$work/snap.log")"
rm -f "$work/snap.log"
SNAPSHOT_KEEP=1 SNAPSHOT_KEEP_DAYS=0 snap snapshot_zfs tank/a >/dev/null
assert_eq "snapshot prune: by number alone" 3 "$(grep -c '^zfs destroy tank/a@autoupgrade-2026' "$work/snap.log")"
assert_eq "snapshot old ones: by stamp and number" "x@autoupgrade-20000101-000000" "$(printf 'x@autoupgrade-20000101-000000\nx@autoupgrade-%s\nx@autoupgrade-%s\n' "$(date -u +%Y%m%d-%H%M%S)" "$(date -u +%Y%m%d-%H%M%S)" | SNAPSHOT_KEEP=1 SNAPSHOT_KEEP_DAYS=2 snapshot_old_ones -)"
assert_eq "snapshot old ones: proxmox names" "autoupgrade_20000101_000000" "$(printf 'autoupgrade_20000101_000000\nautoupgrade_%s\n' "$(date -u +%Y%m%d_%H%M%S)" | SNAPSHOT_KEEP=0 SNAPSHOT_KEEP_DAYS=1 snapshot_old_ones _)"
assert_contains "snapshot failed" "$(SNAP_FAIL=1 snap snapshot_zfs tank/a; echo "rc=$?")" "rc=1"
# Two pools: a zfs snapshot of each (zfs takes several at once in one pool
# only); one that fails takes the others back, all or none
rm -f "$work/snap.log"
sout=$(snap snapshot_zfs zpool-1/vm/disk zpool-2/vm/data zpool-1/vm/boot; echo "rc=$?")
assert_contains "snapshot pools: done" "$sout" "rc=0"
assert_eq "snapshot pools: one zfs snapshot per pool" "zpool-1/vm/disk zpool-1/vm/boot|zpool-2/vm/data" "$(sed -n 's/^zfs snapshot //p' "$work/snap.log" | sed 's/@[a-z0-9-]*//g' | paste -s -d '|' -)"
rm -f "$work/snap.log"
sout=$(SNAP_FAIL=zpool-2 snap snapshot_zfs zpool-1/vm/disk zpool-2/vm/data; echo "rc=$?")
assert_contains "snapshot pools: one failed" "$sout" "rc=1"
assert_eq "snapshot pools: the other taken back" 1 "$(grep -c '^zfs destroy zpool-1/vm/disk@autoupgrade-[0-9-]*$' "$work/snap.log")"
assert_eq "snapshot volume of a device" tank/vm/ha "$(snap snapshot_path_dataset /dev/zvol/tank/vm/ha-part2)"
assert_eq "snapshot dataset of a file" tank/images "$(snap snapshot_path_dataset "$work/sroot/img/disk.img")"
# --snapshot: datasets, devices, files and guests by their names
rm -f "$work/snap.log"
sout=$(snap snapshot_main tank/data /dev/zvol/tank/vm/x "$work/sroot/img/disk.img")
assert_eq "snapshot main mixed" 1 "$(grep -c '^zfs snapshot tank/data@[a-z0-9-]* tank/vm/x@[a-z0-9-]* tank/images@[a-z0-9-]*$' "$work/snap.log")"
rm -f "$work/snap.log"
sout=$(SNAPSHOT_KEEP=3 snap snapshot_main win11)
assert_contains "snapshot proxmox vm" "$sout" "snapshot qm 100 (win11) autoupgrade_20"
assert_contains "snapshot proxmox vm call" "$(cat "$work/snap.log")" "qm snapshot 100 autoupgrade_20"
assert_eq "snapshot proxmox prune" "qm delsnapshot 100 autoupgrade_20260101_000000" "$(grep '^qm delsnapshot' "$work/snap.log")"
assert_contains "snapshot proxmox container" "$(snap snapshot_main dns)" "snapshot pct 200 (dns) autoupgrade_20"
# A Xen guest: the volume this host serves; a driver domain's is named
rm -f "$work/snap.log" "$work/snapbin/qm" "$work/snapbin/pct"
sout=$(snap snapshot_main web)
assert_contains "snapshot xen own disk" "$sout" "snapshot tank/vm/web@autoupgrade-20"
assert_contains "snapshot xen disk elsewhere" "$sout" "elsewhere zfshost /dev/zvol/pool2/web-data"
assert_contains "snapshot unknown" "$(snap snapshot_main nosuch; echo "rc=$?")" "rc=1"
# A disk of the machine passed through whole (its device in /sys): left
# out, no failure; anything else not on ZFS still is one
mkdir -p "$work/sroot/dev/disk/by-id" "$work/sroot/sys/class/block/sdz/device"
: >"$work/sroot/dev/sdz"
ln -sf ../../sdz "$work/sroot/dev/disk/by-id/wwn-0x5000c500ed45685b"
: >"$work/sroot/dev/notzfs"
sout=$(snap snapshot_main /dev/disk/by-id/wwn-0x5000c500ed45685b; echo "rc=$?")
assert_contains "snapshot passthrough: left out" "$sout" "passthrough /dev/disk/by-id/wwn-0x5000c500ed45685b"
assert_contains "snapshot passthrough: no failure" "$sout" "rc=0"
assert_contains "snapshot not on zfs: a failure" "$(snap snapshot_main /dev/notzfs; echo "rc=$?")" "rc=1"
rm -rf "$work/sroot/dev/disk" "$work/sroot/sys" "$work/sroot/dev/sdz" "$work/sroot/dev/notzfs"
# SNAPSHOT_EXCLUDE: a volume found for a guest or behind a device whose
# name matches is left out (swap by default); a dataset named as such never
assert_eq "exclude: swap by default" yes "$(config_defaults; snapshot_excluded root/ROOT/vm-swaps/fw && echo yes || echo no)"
assert_eq "exclude: upper and lower case the same" yes "$(SNAPSHOT_EXCLUDE='*swap*' snapshot_excluded tank/vm/web-SWAP && echo yes || echo no)"
assert_eq "exclude: a disk is none" no "$(SNAPSHOT_EXCLUDE='*swap*' snapshot_excluded root/ROOT/vm-disks/fw && echo yes || echo no)"
assert_eq "exclude: empty leaves none out" no "$(SNAPSHOT_EXCLUDE='' snapshot_excluded tank/swap && echo yes || echo no)"
assert_eq "exclude: several patterns" yes "$(SNAPSHOT_EXCLUDE='*swap* tank/scratch/*' snapshot_excluded tank/scratch/x && echo yes || echo no)"
assert_eq "exclude: a pattern is no file name here" no "$(cd "$work" && : >swapfile-here && SNAPSHOT_EXCLUDE='*swap*' snapshot_excluded tank/vm/web && echo yes || echo no)"
rm -f "$work/snap.log" "$work/swapfile-here"
sout=$(SNAPSHOT_EXCLUDE='*swap*' snap snapshot_main /dev/zvol/tank/vm/x /dev/zvol/tank/vm-swaps/x; echo "rc=$?")
assert_contains "exclude: a device behind swap is skipped" "$sout" "skipped tank/vm-swaps/x"
assert_contains "exclude: the other one is taken" "$sout" "snapshot tank/vm/x@autoupgrade-20"
assert_contains "exclude: no failure" "$sout" "rc=0"
assert_not_contains "exclude: zfs was not asked for the swap" "$(grep '^zfs snapshot' "$work/snap.log")" "vm-swaps"
rm -f "$work/snap.log"
sout=$(SNAPSHOT_EXCLUDE='*swap*' snap snapshot_main /dev/zvol/tank/vm-swaps/x; echo "rc=$?")
assert_eq "exclude: only swap asked for, nothing taken and no failure" "skipped tank/vm-swaps/x|rc=0" "$(printf '%s\n' "$sout" | grep -v INFO | paste -s -d '|' -)"
rm -f "$work/snap.log"
sout=$(SNAPSHOT_EXCLUDE='*swap*' snap snapshot_main tank/swap)
assert_contains "exclude: a dataset named as such is taken" "$sout" "snapshot tank/swap@autoupgrade-20"
rm -f "$work/snap.log"
sout=$(SNAPSHOT_EXCLUDE='*web' snap snapshot_main web)
assert_contains "exclude: a disk of a Xen guest here" "$sout" "skipped tank/vm/web"
assert_contains "exclude: the disk elsewhere is for the host there" "$sout" "elsewhere zfshost /dev/zvol/pool2/web-data"
assert_eq "exclude takes patterns only" no "$( (config_defaults; SNAPSHOT_EXCLUDE='*swap*;rm'; config_validate) >/dev/null 2>&1 && echo yes || echo no)"
# --snapshot-plan: what is in it and what not, by the same rules, and
# nothing is taken. Own datasets, those mounted besides, the Xen guests
mkdir -p "$work/sroot/proc"
printf 'zpool/ROOT/a / zfs rw 0 0\nzpool/home /home zfs rw 0 0\n/dev/sda1 /boot ext4 rw 0 0\n' >"$work/sroot/proc/mounts"
rm -f "$work/snap.log"
sout=$(SNAPSHOT_DATASETS="" SNAPSHOT_EXCLUDE='*swap* *web' snap eval 'xen_role() { echo dom0; }; snapshot_plan')
assert_contains "snapshot plan: the rules" "$sout" ".	rule	*swap*"
assert_contains "snapshot plan: its own" "$sout" ".	take	zpool/ROOT/a"
assert_contains "snapshot plan: mounted and not in it" "$sout" ".	not	zpool/home	/home"
assert_contains "snapshot plan: a disk left out, by which pattern" "$sout" "web	skip	tank/vm/web	*web"
assert_contains "snapshot plan: a disk elsewhere" "$sout" "web	elsewhere	/dev/zvol/pool2/web-data	zfshost"
assert_eq "snapshot plan: nothing is taken" "" "$(grep '^zfs snapshot' "$work/snap.log")"
rm -f "$work/sroot/proc/mounts"
# The snapshots autoupgrade has here are kept as a list, for the overview
mkdir -p "$work/snapstate/state"
rm -f "$work/snap.log"
printf 'tank/old@autoupgrade-20250101-000000\ntank/a@autoupgrade-20250101-000000\n' >"$work/snapstate/state/snapshots"
AU_STATE_DIR="$work/snapstate" SNAPSHOT_KEEP=3 snap snapshot_zfs tank/a >/dev/null
assert_eq "snapshot list: this dataset as zfs has it, the others kept" \
    "tank/old@autoupgrade-20250101-000000|tank/a@autoupgrade-20260101-000000|tank/a@autoupgrade-20260201-000000|tank/a@autoupgrade-20260301-000000|tank/a@autoupgrade-20260401-000000" \
    "$(paste -s -d '|' "$work/snapstate/state/snapshots")"
# Before a release upgrade
rm -f "$work/snap.log"
assert_contains "release snapshot off" "$(SNAPSHOT=no snap snapshot_before_release; echo "rc=$?")" "rc=0"
assert_eq "release snapshot off does nothing" no "$([ -f "$work/snap.log" ] && echo yes || echo no)"
sout=$(SNAPSHOT=release SNAPSHOT_DATASETS="rpool/ROOT rpool/var" snap snapshot_before_release; echo "rc=$?")
assert_contains "release snapshot own" "$sout" "Snapshot before the release upgrade: rpool/ROOT@autoupgrade-20"
assert_contains "release snapshot own ok" "$sout" "rc=0"
assert_contains "release snapshot failed stops" "$(SNAP_FAIL=1 SNAPSHOT=release SNAPSHOT_DATASETS=rpool/ROOT SNAPSHOT_REQUIRED=yes snap snapshot_before_release; echo "rc=$?")" "rc=1"
assert_contains "release snapshot failed goes on" "$(SNAP_FAIL=1 SNAPSHOT=release SNAPSHOT_DATASETS=rpool/ROOT SNAPSHOT_REQUIRED=no snap snapshot_before_release; echo "rc=$?")" "rc=0"
# A guest: the deploy host had it taken and left a note; without one the
# release upgrade stops, goes on with a warning, or asks on a terminal
echo "tank/vm/web@autoupgrade-20261130-101500 (on zfshost)" >"$work/sroot/run/autoupgrade-snapshot-done"
sout=$(SNAPSHOT=release SNAPSHOT_DATASETS="" snap snapshot_before_release; echo "rc=$?")
assert_contains "release snapshot note" "$sout" "Snapshot before the release upgrade: tank/vm/web@autoupgrade-20261130-101500 (on zfshost)"
assert_contains "release snapshot note ok" "$sout" "rc=0"
assert_eq "release snapshot note used once" no "$([ -f "$work/sroot/run/autoupgrade-snapshot-done" ] && echo yes || echo no)"
assert_contains "release no snapshot stops" "$(SNAPSHOT=release SNAPSHOT_DATASETS="" SNAPSHOT_REQUIRED=yes snap snapshot_before_release </dev/null; echo "rc=$?")" "rc=1"
assert_contains "release no snapshot goes on" "$(SNAPSHOT=release SNAPSHOT_DATASETS="" SNAPSHOT_REQUIRED=no snap snapshot_before_release </dev/null; echo "rc=$?")" "rc=0"
# / on its own ZFS and none named: found, the system only. The last one
# mounted on a place counts, data and a name with odd signs do not
mkdir -p "$work/sroot/proc"
cat >"$work/sroot/proc/mounts" <<'MOUNTS'
rootfs / rootfs rw 0 0
zpool/ROOT/root-a / zfs rw,relatime,xattr,posixacl 0 0
/dev/sda1 /boot/efi vfat rw 0 0
zpool/home /home zfs rw 0 0
zpool/var /var zfs rw 0 0
zpool/log /var/log zfs rw 0 0
zpool/old /opt zfs rw 0 0
/dev/sdb1 /opt ext4 rw 0 0
MOUNTS
assert_eq "snapshot own: the system is found" "zpool/ROOT/root-a zpool/var" "$(SNAPSHOT_DATASETS="" snap snapshot_own)"
assert_eq "snapshot own: what is named goes before" "rpool/x" "$(SNAPSHOT_DATASETS="rpool/x" snap snapshot_own)"
assert_eq "snapshot own: a container has none" "" "$(SNAP_NOZFS=1 SNAPSHOT_DATASETS="" snap snapshot_own)"
rm -f "$work/snap.log"
sout=$(SNAPSHOT=release SNAPSHOT_DATASETS="" snap snapshot_before_release </dev/null; echo "rc=$?")
assert_contains "release snapshot found" "$sout" "Snapshot before the release upgrade: zpool/ROOT/root-a@autoupgrade-20"
assert_contains "release snapshot found ok" "$sout" "rc=0"
assert_not_contains "release snapshot found: no data" "$(grep '^zfs snapshot' "$work/snap.log")" "home"
assert_contains "--snapshot found" "$(SNAPSHOT_DATASETS="" snap snapshot_main; echo "rc=$?")" "snapshot zpool/var@autoupgrade-20"
# Taken elsewhere because its line says so: not again here
echo "tank/vm/web@autoupgrade-20261130-101500 (on zfshost)" >"$work/sroot/run/autoupgrade-snapshot-done"
rm -f "$work/snap.log"
assert_contains "release snapshot found: a note goes before" "$(SNAPSHOT=release SNAPSHOT_DATASETS="" snap snapshot_before_release; echo "rc=$?")" "tank/vm/web@autoupgrade-20261130-101500 (on zfshost)"
assert_eq "release snapshot found: none here then" 0 "$(grep -c '^zfs snapshot' "$work/snap.log")"
sed -i 's|^zpool/ROOT/root-a / zfs|/dev/sda2 / ext4|' "$work/sroot/proc/mounts"
assert_eq "snapshot own: / on another file system" "" "$(SNAPSHOT_DATASETS="" snap snapshot_own)"
rm -rf "${work:?}/sroot/proc"
snap_asked() {
    (
        # shellcheck disable=SC2317,SC2329
        snapshot_on_terminal() {
            return 0
        }
        SNAPSHOT=release
        SNAPSHOT_DATASETS=""
        AU_ROOT="$work/sroot"
        AU_LOG_FILE=""
        printf '%s\n' "$1" | snapshot_before_release
        echo "rc=$?"
    ) 2>&1
}
sout=$(snap_asked "")
assert_contains "release snapshot asks" "$sout" "Continue anyway? [Y/n]"
assert_contains "release snapshot Enter goes on" "$sout" "rc=0"
assert_contains "release snapshot n stops" "$(snap_asked n)" "rc=1"
assert_contains "release snapshot y goes on" "$(snap_asked y)" "rc=0"
# The settings
snap_conf_ok() {
    if (
        config_defaults
        eval "$1"
        config_validate
    ) >/dev/null 2>&1; then
        echo yes
    else
        echo no
    fi
}
assert_eq "snapshot conf default" yes "$(snap_conf_ok :)"
assert_eq "snapshot conf release" yes "$(snap_conf_ok 'SNAPSHOT=release; SNAPSHOT_DATASETS="rpool/ROOT tank"')"
assert_eq "snapshot conf bad mode" no "$(snap_conf_ok 'SNAPSHOT=always')"
assert_eq "snapshot conf bad keep" no "$(snap_conf_ok 'SNAPSHOT_KEEP=0')"
assert_eq "snapshot conf bad dataset" no "$(snap_conf_ok 'SNAPSHOT_DATASETS="/dev/zvol/x"')"

# A storage driver domain's reboot through the dom0: a xenstore of files
# ($XB, a domain's own paths under its id $XB_SELF) and an xl that stops
# and creates domains in it
mkdir -p "$work/xbbin" "$work/xbroot/etc/xen/auto" "$work/xbroot/proc/xen"
cat >"$work/xbbin/xenstore-read" <<'STUB'
#!/bin/sh
case "$1" in
/*) f=$XB$1 ;;
*) f=$XB/local/domain/$XB_SELF/$1 ;;
esac
[ -f "$f" ] && cat "$f"
STUB
cat >"$work/xbbin/xenstore-list" <<'STUB'
#!/bin/sh
[ -d "$XB$1" ] && ls "$XB$1"
STUB
cat >"$work/xbbin/xenstore-rm" <<'STUB'
#!/bin/sh
case "$1" in
/*) rm -rf "$XB$1" ;;
*) rm -rf "$XB/local/domain/$XB_SELF/$1" ;;
esac
STUB
cat >"$work/xbbin/xenstore-write" <<'STUB'
#!/bin/sh
case "$1" in
/*) f=$XB$1 ;;
*) f=$XB/local/domain/$XB_SELF/$1 ;;
esac
mkdir -p "${f%/*}"
printf '%s\n' "$2" >"$f"
echo "write ${f#"$XB"} $2" >>"$XB_LOG"

# The dom0 said ok: the domain reboots, a new id and "ready"
case "$1:$2" in
/local/domain/*/data/autoupgrade/reboot-ack:ok*)
    d=${f%/data/autoupgrade/reboot-ack}
    name=$(cat "$d/name")

    case " ${XB_NOREBOOT:-} " in
    *" $name "*) exit 0 ;;
    esac

    rm -rf "$d"
    n=$(($(ls "$XB/local/domain" | sort -n | tail -n 1) + 1))
    mkdir -p "$XB/local/domain/$n/data/autoupgrade"
    echo "$name" >"$XB/local/domain/$n/name"
    echo "boot 1" >"$XB/local/domain/$n/data/autoupgrade/ready"
    ;;
esac

# A guest asked: the dom0 this test plays answers at once
case "$1" in
data/autoupgrade/reboot)
    if [ -n "${XB_ANSWER:-}" ]; then
        printf '%s\n' "$XB_ANSWER" >"$XB/local/domain/$XB_SELF/data/autoupgrade/reboot-ack"
    fi
    ;;
esac
STUB
cat >"$work/xbbin/xl" <<'STUB'
#!/bin/sh
echo "xl $*" >>"$XB_LOG"

case "$1" in
shutdown)
    case " ${XB_STUCK:-} " in
    *" $2 "*) exit 0 ;;
    esac

    for d in "$XB"/local/domain/*; do

        if [ "$(cat "$d/name" 2>/dev/null)" = "$2" ]; then
            rm -rf "$d"
        fi
    done
    ;;
create)
    name=$(sed -n 's/^name = "\(.*\)"$/\1/p' "$2")

    case " ${XB_NOSTART:-} " in
    *" $name "*) exit 1 ;;
    esac

    n=$(($(ls "$XB/local/domain" | sort -n | tail -n 1) + 1))
    mkdir -p "$XB/local/domain/$n/data/autoupgrade"
    echo "$name" >"$XB/local/domain/$n/name"
    echo "boot 1" >"$XB/local/domain/$n/data/autoupgrade/ready"
    ;;
esac
STUB
chmod +x "$work/xbbin"/*
echo control_d >"$work/xbroot/proc/xen/capabilities"

for xbn in nvme zfs net app plain; do
    printf 'name = "%s"\n' "$xbn" >"$work/xbroot/etc/xen/auto/$xbn.cfg"
done

# xb_store - the domains: zfs on nvme's disk, net and app on zfs's (app's
# network on net), plain on the dom0's
xb_store() {
    rm -rf "$work/xb" "$work/xb.log" "$work/xbstate"
    mkdir -p "$work/xbstate/state" "$work/xbtmp"

    for xbd in "0 Domain-0" "1 nvme" "2 zfs:1" "3 net:2" "5 app:2" "6 plain:0"; do
        xbi=${xbd%% *}
        xbn=${xbd#* }
        mkdir -p "$work/xb/local/domain/$xbi/data"
        echo "${xbn%%:*}" >"$work/xb/local/domain/$xbi/name"

        case "$xbn" in
        *:*)
            mkdir -p "$work/xb/local/domain/$xbi/device/vbd/51712"
            echo "${xbn#*:}" >"$work/xb/local/domain/$xbi/device/vbd/51712/backend-id"
            ;;
        esac
    done

    mkdir -p "$work/xb/local/domain/5/device/vif/0"
    echo 3 >"$work/xb/local/domain/5/device/vif/0/backend-id"
}
# xb CMD ARGS... - a function with that xenstore, short waits
xb() {
    (
        PATH="$work/xbbin:$PATH"
        XB="$work/xb"
        XB_LOG="$work/xb.log"
        export XB XB_LOG XB_SELF XB_ANSWER XB_STUCK XB_NOSTART XB_NOREBOOT
        AU_ROOT="$work/xbroot"
        AU_TMP="$work/xbtmp"
        AU_STATE_DIR="$work/xbstate"
        AU_LOCK_FILE="$work/xb-nolock"
        AU_LOG_FILE=/dev/null
        AU_XEN_POLL=1
        AU_XB_RETRY=1
        AU_XB_ANSWER=${XB_T_ANSWER:-2}
        AU_XB_RUNS=2
        AU_XB_BOOT=3
        AU_XB_READY=3
        AU_XB_START=${XB_T_START:-0}
        XEN_SHUTDOWN_TIMEOUT=2
        "$@"
    ) 2>&1
}
# --guest-start: guests by name, one that another uses before it, and what
# is not to be started said with its reason
xb_store
rm -rf "$work/xb/local/domain/2" "$work/xb/local/domain/5" "$work/xb/local/domain/6"
printf 'name = "app"\ndisk = [ "phy:/dev/zvol/x,xvda,w,backend=zfs" ]\n' >"$work/xbroot/etc/xen/auto/app.cfg"
printf 'name = "byhand"\n' >"$work/xbroot/etc/xen/byhand.cfg"
printf "name = 'lost'\nvif = [ 'mac=1,backend=gone' ]\n" >"$work/xbroot/etc/xen/lost.cfg"
xout=$(AU_GS_SILENT=0 xb guest_start_main app zfs byhand net; echo "rc=$?")
assert_eq "guest start: what is used before what uses it, the one that runs left alone" \
    "xl create $work/xbroot/etc/xen/auto/zfs.cfg|xl create $work/xbroot/etc/xen/byhand.cfg|xl create $work/xbroot/etc/xen/auto/app.cfg" \
    "$(grep '^xl create' "$work/xb.log" | paste -s -d '|' -)"
assert_contains "guest start: said" "$xout" "[ok]   app started"
assert_contains "guest start: one that runs" "$xout" "net runs already"
assert_contains "guest start: went well" "$xout" "rc=0"
rm -f "$work/xb.log"
xout=$(XB_NOSTART=plain xb guest_start_main lost nothere plain; echo "rc=$?")
assert_contains "guest start: its driver domain does not run" "$xout" "lost not started: it uses gone, which does not run: start that one first"
assert_contains "guest start: no such guest" "$xout" "nothere not started: no configuration with that name"
assert_contains "guest start: xl did not start it" "$xout" "plain not started"
assert_not_contains "guest start: not all of them, no success" "$xout" "rc=0"
xout=$(xb guest_start_main "../x"; echo "rc=$?")
assert_contains "guest start: a name, no path" "$xout" "is not the name of a guest"
printf 'name = "app"\n' >"$work/xbroot/etc/xen/auto/app.cfg"
rm -f "$work/xbroot/etc/xen/byhand.cfg" "$work/xbroot/etc/xen/lost.cfg"
xb_store
# Proxmox VE: a VM and a container by name
mkdir -p "$work/gpbin"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "qm $*" >>"%s/gp.log"\n[ "$1" = list ] && printf " VMID NAME STATUS MEM\\n 100 win11 running 1\\n 101 old stopped 1\\n"\nexit 0\n' "$work" >"$work/gpbin/qm"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "pct $*" >>"%s/gp.log"\n[ "$1" = list ] && printf "VMID Status Lock Name\\n200 stopped  dns\\n"\n[ "$1" = start ] && { echo "CT is locked"; exit 1; }\nexit 0\n' "$work" >"$work/gpbin/pct"
chmod +x "$work/gpbin/qm" "$work/gpbin/pct"
rm -f "$work/gp.log"
xout=$( (
    PATH="$work/gpbin:$PATH"
    AU_ROOT="$work/none"
    AU_LOG_FILE=/dev/null
    guest_start_main old win11 dns other
) 2>&1)
assert_eq "guest start: Proxmox VE, by the number that goes with the name" "qm start 101|pct start 200" "$(grep ' start ' "$work/gp.log" | paste -s -d '|' -)"
assert_contains "guest start: Proxmox VE, a VM" "$xout" "old started (qm 101)"
assert_contains "guest start: Proxmox VE, why not" "$xout" "dns not started: CT is locked"
assert_contains "guest start: Proxmox VE, one that runs" "$xout" "win11 runs already"
assert_contains "guest start: Proxmox VE, none of that name" "$xout" "other not started: no guest of that name here"

# The dom0's service tells of the guests what only root sees, for the
# live measurements: a file everybody reads and only root writes
mkdir -p "$work/xgbin"
cat >"$work/xgbin/xl" <<'STUB'
#!/bin/sh
case "$1" in
info)
    printf 'host                   : dom0\nnr_cpus                : 16\ntotal_memory           : 65415\nfree_memory            : 2210\n'
    ;;
list)
    [ -z "${XG_NOXL:-}" ] || exit 1
    printf 'Name                                        ID   Mem VCPUs\tState\tTime(s)\n'
    printf 'Domain-0                                     0  4096     4     r-----    1234.5\n'
    printf 'zfs                                          2  6144     2     -b----     300.0\n'
    printf 'app                                          5  2048     2     --p---      77.7\n'
    printf 'bad;name                                     6  2048     2     -b----      77.7\n'
    ;;
esac
STUB
chmod +x "$work/xgbin/xl"
# xg ARGS... - a function of the program with that xl, as the service or not
xg() {
    (
        PATH="$work/xgbin:$PATH"
        AU_ROOT="$work/xgroot"
        AU_LOG_FILE=/dev/null
        "$@"
    ) 2>&1
}
mkdir -p "$work/xgroot"
xg xen_guests_write
assert_eq "guests file: only the dom0's service writes it" no "$([ -e "$work/xgroot/run/autoupgrade-xen/guests" ] && echo yes || echo no)"
AU_MODE=xen-watch xg xen_guests_write
xgf="$work/xgroot/run/autoupgrade-xen/guests"
assert_contains "guests file: the time" "$(sed -n 1p "$xgf")" "at 1"
assert_eq "guests file: the host" "host 16 65415 2210" "$(sed -n 2p "$xgf")"
assert_eq "guests file: the domains" "dom Domain-0 0 4096 4 r----- 1234.5|dom zfs 2 6144 2 -b---- 300.0|dom app 5 2048 2 --p--- 77.7" "$(grep '^dom ' "$xgf" | paste -s -d '|' -)"
assert_eq "guests file: everybody reads it" "644" "$(stat -c %a "$xgf")"
assert_eq "guests file: nobody else writes there" "755" "$(stat -c %a "$work/xgroot/run/autoupgrade-xen")"
# Without an answer of xl the file stays, and its time says how old it is
cp "$xgf" "$work/xg.keep"
XG_NOXL=1 AU_MODE=xen-watch xg xen_guests_write
assert_eq "guests file: kept when xl does not answer" "" "$(diff "$xgf" "$work/xg.keep")"

# The measurements read it: the guests, and the processor time each used
# between two looks of the service
mkdir -p "$work/xw/proc/net" "$work/xw/run/autoupgrade-xen" "$work/xw/sys/bus/xen-backend/devices/vbd-5-51712/statistics" \
    "$work/xw/sys/bus/xen-backend/devices/vbd-5-51728/statistics" "$work/xw/sys/bus/xen-backend/devices/vif-5-0"
printf 'cpu  100 0 100 800 0 0 0 0 0 0\n' >"$work/xw/proc/stat"
printf '0.42 0.30 0.20 1/100 999\n' >"$work/xw/proc/loadavg"
printf 'MemTotal:       1000 kB\nMemAvailable:    370 kB\n' >"$work/xw/proc/meminfo"
echo 1000 >"$work/xw/sys/bus/xen-backend/devices/vbd-5-51712/statistics/rd_sect"
echo 2000 >"$work/xw/sys/bus/xen-backend/devices/vbd-5-51712/statistics/wr_sect"
echo 10 >"$work/xw/sys/bus/xen-backend/devices/vbd-5-51728/statistics/rd_sect"
echo 20 >"$work/xw/sys/bus/xen-backend/devices/vbd-5-51728/statistics/wr_sect"
# xw_step N - the files as they are at the Nth look: time goes on, the
# guests use their processors, and guest 5 sends, receives, reads, writes
# (the time of the first look is fixed here: two looks are 2 s apart
# whatever the clock does between them)
printf 'xw=%s\nxbase=%s\n' "$work/xw" "$(date +%s)" >"$work/xw/step.sh"
cat >>"$work/xw/step.sh" <<'STEP'
xw_step() {
    printf '%s.00 4000.00\n' "$((5000 + $1 * 2))" >"$xw/proc/uptime"
    printf 'Inter-|   Receive\n face |bytes\n  eth0: 1000 5 0 0 0 0 0 0 2000 5 0 0 0 0 0 0\nvif5.0: %s 1 0 0 0 0 0 0 %s 1 0 0 0 0 0 0\nvif5.1: 100 1 0 0 0 0 0 0 100 1 0 0 0 0 0 0\nvif7.0-emu: 9 1 0 0 0 0 0 0 9 1 0 0 0 0 0 0\n' \
        "$((1000 + $1 * 400))" "$((5000 + $1 * 8000))" >"$xw/proc/net/dev"
    echo "$((1000 + $1 * 100))" >"$xw/sys/bus/xen-backend/devices/vbd-5-51712/statistics/rd_sect"
    printf 'at %s\nhost 16 65415 2210\ndom Domain-0 0 4096 4 r----- %s.0\ndom app 5 2048 2 -b---- %s.0\ndom old 6 1024 1 --p--- 50.0\n' \
        "$((xbase - 3 + $1 * 2))" "$((100 + $1))" "$((500 + $1 * 3))" >"$xw/run/autoupgrade-xen/guests"
}
STEP
# A sleep that moves the files on instead of waiting
cat >"$work/xgbin/sleep" <<STUB
#!/bin/sh
n=\$(cat "$work/xw/n" 2>/dev/null || echo 0)
n=\$((n + 1))
echo "\$n" >"$work/xw/n"
. "$work/xw/step.sh"
xw_step "\$n"
STUB
chmod +x "$work/xgbin/sleep"
# shellcheck disable=SC1091
. "$work/xw/step.sh"
xw_step 0
xwout=$(PATH="$work/xgbin:$PATH" ROOT="$work/xw" HOST_WATCH_LINES=2 $AU_TEST_SHELL "$top/extras/gate/autoupgrade-host-watch" 2 2>&1)
xw1=$(printf '%s\n' "$xwout" | sed -n 1p)
xw2=$(printf '%s\n' "$xwout" | sed -n 2p)
assert_contains "watch guests: the host" "$xw1" " xcpus=16 xtot=65415 xfree=2210"
assert_contains "watch guests: a guest, its id, state, processors and memory" "$xw1" " xid:app=5 xst:app=2 xvc:app=2 xmem:app=2048"
assert_contains "watch guests: the dom0 is one of them" "$xw1" " xid:Domain-0=0 xst:Domain-0=1 xvc:Domain-0=4 xmem:Domain-0=4096"
assert_contains "watch guests: a paused one" "$xw1" " xst:old=3 "
assert_not_contains "watch guests: no processor time from one look" "$xw1" "xcpu:"
assert_contains "watch guests: 3 s of one processor in 2 s" "$xw2" " xcpu:app=150.0"
assert_contains "watch guests: 1 s in 2 s" "$xw2" " xcpu:Domain-0=50.0"
assert_contains "watch guests: none used" "$xw2" " xcpu:old=0.0"
# What the guest sends is what this end receives: 400 bytes in 2 s out,
# 8000 in; the second device stands still, the -emu one is not counted
assert_contains "watch guests: its network devices here, as it sees them" "$xw2" " vrx:5=4000 vtx:5=200"
assert_not_contains "watch guests: no device of an emulator" "$xwout" "vrx:7"
assert_contains "watch guests: its disks here: 100 sectors read in 2 s" "$xw2" " vrd:5=25600 vwr:5=0"
assert_not_contains "watch guests: a guest's device is no interface of the host" "$xwout" "rx:vif"
# The service stopped telling: after half a minute the guests are not
# told any more
printf 'at %s\ndom app 5 2048 2 -b---- 500.0\n' "$(($(date +%s) - 100))" >"$work/xw/run/autoupgrade-xen/guests"
printf '#!/bin/sh\nexit 0\n' >"$work/xgbin/sleep"
assert_not_contains "watch guests: an old file tells nothing" "$(PATH="$work/xgbin:$PATH" ROOT="$work/xw" HOST_WATCH_LINES=1 $AU_TEST_SHELL "$top/extras/gate/autoupgrade-host-watch" 2 2>&1)" "xid:"

xb_store
assert_eq "broker users of a disk" "3 net|5 app" "$(xb xen_disk_users 2 | tr '\t' ' ' | paste -s -d '|')"
assert_eq "broker hosts of a disk" "2|1" "$(xb xen_disk_hosts 5 | paste -s -d '|')"
xbdeps=$(xb xen_dependents 1 | tr '\t' ' ')
assert_eq "broker chain last is the driver domain" "2 zfs 1" "$(printf '%s\n' "$xbdeps" | tail -n 1)"
assert_eq "broker chain all" "app net zfs" "$(printf '%s\n' "$xbdeps" | awk '{ print $2 }' | sort | paste -s -d ' ')"
assert_eq "broker config of a guest" "$work/xbroot/etc/xen/auto/zfs.cfg" "$(xb xen_cfg_of zfs)"
# The guest's side: no answer, refused, ok
assert_contains "request no answer" "$(XB_SELF=2 xb xen_backend_reboot; echo "rc=$?")" "the dom0 did not answer the reboot request within 2 s"
assert_eq "request taken back" no "$([ -f "$work/xb/local/domain/2/data/autoupgrade/reboot" ] && echo yes || echo no)"
assert_contains "request refused" "$(XB_SELF=2 XB_ANSWER="refused app did not shut down" xb xen_backend_reboot; echo "rc=$?")" "the dom0 refused the reboot: app did not shut down"
xbout=$(XB_SELF=2 XB_ANSWER="ok 1" xb xen_backend_reboot; echo "rc=$?")
assert_contains "request ok" "$xbout" "the dom0 stopped the guests on this host's disks"
assert_contains "request ok rc" "$xbout" "rc=0"
# A dom0 that says what it is at, and takes its time: shown as it comes,
# and again when nothing new came for a while
xbout=$(
    AU_XB_SAY=1
    AU_XB_TOTAL=3
    XB_SELF=2
    XB_ANSWER="working 1 shutting down app (1 of 2)"
    xb xen_backend_reboot
    echo "rc=$?"
)
assert_contains "request: the answer of the dom0 is said" "$xbout" "the dom0 answered: it stops the guests on this host's disks"
assert_contains "request: what the dom0 is at" "$xbout" "the dom0: shutting down app (1 of 2)"
assert_contains "request: still at it, with the time" "$xbout" "still at it: shutting down app (1 of 2) ("
assert_contains "request: given up in the end" "$xbout" "the dom0 did not finish stopping the guests within 3 s"
xbout=$(
    AU_XB_SAY=1
    AU_XB_TOTAL=3
    XB_SELF=2
    XB_ANSWER="working 1"
    xb xen_backend_reboot
)
assert_contains "request: a dom0 that only says it works" "$xbout" "still at it ("
# The dom0's side: zfs asks; its guests stop, it reboots, they start
xb_store
mkdir -p "$work/xb/local/domain/2/data/autoupgrade"
echo "run 1" >"$work/xb/local/domain/2/data/autoupgrade/reboot"
xbout=$(xb xen_broker_scan; echo "rc=$?")
xblog=$(cat "$work/xb.log")
assert_contains "broker working first" "$xblog" "write /local/domain/2/data/autoupgrade/reboot-ack working"
assert_contains "broker stops a guest" "$xblog" "xl shutdown app"
assert_contains "broker says which guest it stops, of how many" "$(printf '%s\n' "$xblog" | grep 'reboot-ack working [0-9]* shutting down app')" "of 2)"
assert_contains "broker stops the other" "$xblog" "xl shutdown net"
assert_not_contains "broker leaves the others" "$xblog" "xl shutdown plain"
assert_not_contains "broker leaves what it is on" "$xblog" "xl shutdown nvme"
assert_contains "broker says ok" "$xblog" "write /local/domain/2/data/autoupgrade/reboot-ack ok"
assert_contains "broker starts a guest" "$xblog" "xl create $work/xbroot/etc/xen/auto/app.cfg"
assert_contains "broker back and ready" "$xbout" "zfs is back and ready"
assert_contains "broker result" "$xbout" "Result: OK - driver domain zfs rebooted, 2 guest(s) stopped for it"
assert_eq "broker nothing waits" no "$([ -f "$work/xbstate/state/xen_waiting" ] && echo yes || echo no)"
assert_eq "broker stop before ok before start" "stop ok start" "$(printf '%s\n' "$xblog" | awk '/xl shutdown app/ { print "stop" } /reboot-ack ok/ { print "ok" } /xl create.*app.cfg/ { print "start" }' | paste -s -d ' ')"
# Both ask: the one below takes the other along, its guests go down once
xb_store
mkdir -p "$work/xb/local/domain/1/data/autoupgrade" "$work/xb/local/domain/2/data/autoupgrade"
echo "run 1" >"$work/xb/local/domain/1/data/autoupgrade/reboot"
echo "run 2" >"$work/xb/local/domain/2/data/autoupgrade/reboot"
date +%s >"$work/xb/local/domain/2/data/autoupgrade/running"
xbout=$(xb xen_broker_scan; echo "rc=$?")
xblog=$(cat "$work/xb.log")
assert_contains "chain both get working" "$xblog" "write /local/domain/2/data/autoupgrade/reboot-ack working"
assert_contains "chain ok to the lower one" "$xblog" "write /local/domain/1/data/autoupgrade/reboot-ack ok"
assert_not_contains "chain no ok to the upper one" "$xblog" "write /local/domain/2/data/autoupgrade/reboot-ack ok"
assert_eq "chain guests once" 1 "$(printf '%s\n' "$xblog" | grep -c 'xl shutdown app')"
assert_eq "chain order" "app zfs | zfs app" "$(printf '%s\n' "$xblog" | awk '/xl shutdown (app|zfs)/ { s = s " " $3 } /xl create/ { n = $3; sub(/.*\//, "", n); sub(/\.cfg/, "", n); if (n == "app" || n == "zfs") c = c " " n } END { print substr(s, 2) " |" c }')"
assert_contains "chain driver domain ready" "$xbout" "Xen driver domain zfs started and ready"
assert_contains "chain result" "$xbout" "Result: OK - driver domain nvme rebooted, 3 guest(s) stopped for it"
assert_contains "chain nothing more to do" "$(xb xen_broker_scan; echo "rc=$?")" "rc=1"
# A guest in a run of its own: refused after the wait
xb_store
mkdir -p "$work/xb/local/domain/2/data/autoupgrade" "$work/xb/local/domain/5/data/autoupgrade"
echo "run 1" >"$work/xb/local/domain/2/data/autoupgrade/reboot"
date +%s >"$work/xb/local/domain/5/data/autoupgrade/running"
xbout=$(xb xen_broker_scan)
assert_contains "broker guest in a run" "$xbout" "refused: app is in an autoupgrade run of its own"
assert_contains "broker guest in a run ack" "$(cat "$work/xb/local/domain/2/data/autoupgrade/reboot-ack")" "refused app is in an autoupgrade run"
assert_not_contains "broker guest in a run stops nothing" "$(cat "$work/xb.log")" "xl shutdown"
# A guest that does not stop: refused, what was stopped starts again
xb_store
mkdir -p "$work/xb/local/domain/2/data/autoupgrade"
echo "run 1" >"$work/xb/local/domain/2/data/autoupgrade/reboot"
xbout=$(XB_STUCK=app XEN_SHUTDOWN_FAIL=abort xb xen_broker_scan)
assert_contains "broker stuck refused" "$(cat "$work/xb/local/domain/2/data/autoupgrade/reboot-ack")" "refused app did not shut down"
assert_eq "broker stuck not rebooted" zfs "$(cat "$work/xb/local/domain/2/name")"
assert_eq "broker stuck nothing waits" no "$([ -s "$work/xbstate/state/xen_waiting" ] && echo yes || echo no)"
# A guest that does not start (its disk not there yet): it waits, and
# --xen-start-waiting starts it later
xb_store
mkdir -p "$work/xb/local/domain/2/data/autoupgrade"
echo "run 1" >"$work/xb/local/domain/2/data/autoupgrade/reboot"
xbout=$(XB_NOSTART=app xb xen_broker_scan)
assert_contains "broker not started said" "$xbout" "not started (the disk not there yet?"
assert_contains "broker not started result" "$xbout" "Result: ACTION NEEDED - driver domain zfs rebooted"
assert_eq "broker waiting list" app "$(cat "$work/xbstate/state/xen_waiting" 2>/dev/null)"
xbout=$(xb xen_start_waiting_main; echo "rc=$?")
assert_contains "start waiting" "$xbout" "Xen domain app started"
assert_contains "start waiting rc" "$xbout" "rc=0"
assert_eq "start waiting done" no "$([ -f "$work/xbstate/state/xen_waiting" ] && echo yes || echo no)"
assert_contains "start waiting none" "$(xb xen_start_waiting_main)" "No guest waits to be started."
# The dom0 does not do it: refused
xb_store
mkdir -p "$work/xb/local/domain/2/data/autoupgrade"
echo "run 1" >"$work/xb/local/domain/2/data/autoupgrade/reboot"
xbout=$(XEN_BACKEND_BROKER=no xb xen_broker_scan)
assert_contains "broker off" "$(cat "$work/xb/local/domain/2/data/autoupgrade/reboot-ack")" "refused the dom0 does not do it"
# A guest serves disks when its blkback has devices
mkdir -p "$work/xbguest/sys/bus/xen-backend/devices/vbd-5-51712"
assert_eq "serves disks" yes "$(AU_ROOT="$work/xbguest" xen_serves_disks && echo yes || echo no)"
assert_eq "serves no disks" no "$(AU_ROOT="$work/xbroot" xen_serves_disks && echo yes || echo no)"

# BACKUP_PATHS takes absolute paths
paths_ok() {
    if (
        config_defaults
        BACKUP_PATHS=$1
        config_validate
    ) >/dev/null 2>&1; then
        echo yes
    else
        echo no
    fi
}
assert_eq "backup paths empty valid" yes "$(paths_ok "")"
assert_eq "backup paths valid" yes "$(paths_ok "/etc /usr/local/etc")"
assert_eq "backup paths relative refused" no "$(paths_ok "/etc local")"
# BACKUP_EXTRA: absolute paths of plain characters, a word each
extra_ok() {
    if (
        config_defaults
        BACKUP_EXTRA=$1
        config_validate
    ) >/dev/null 2>&1; then
        echo yes
    else
        echo no
    fi
}
assert_eq "backup extra valid" "yes yes" "$(extra_ok "") $(extra_ok "/srv/www /root /var/lib/app-1")"
assert_eq "backup extra refused" "no no no no" "$(extra_ok "srv") $(extra_ok "/srv/../etc") $(extra_ok "/srv/a'b") $(extra_ok "/srv;id")"
assert_eq "backup paths dots refused" no "$(paths_ok "/etc/../root")"

# A hosts file in the checkout is not used by the deploy tests
DEPLOY_HOSTS="$work/no-hosts.conf"
export DEPLOY_HOSTS

# Deploy --configure: menus over the host's values; invalid answers are
# refused, only the changes are sent, the daily run time is kept or changed
droot="$work/droot"
rm -rf "$droot"
mkdir -p "$droot/etc/autoupgrade" "$droot/etc/crontabs"
sed 's/^MAIL_TO=.*/MAIL_TO="old@example.org"/; s/^REBOOT=.*/REBOOT="auto"/' \
    "$top/etc/autoupgrade.conf.example" >"$droot/etc/autoupgrade/autoupgrade.conf"
printf 'SMTP_PASSWORD="old"\n' >"$droot/etc/autoupgrade/secrets"
echo '20 4 * * * /usr/local/sbin/autoupgrade >/dev/null 2>&1' >"$droot/etc/crontabs/root"
deploy_configure() {
    deploy_configure_name root@test
}

# deploy_configure_name HOST - the same for another host argument
deploy_configure_name() {
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_TTY="$work/answers" DEPLOY_REMOTE_ROOT="$droot" \
        DESTDIR="$droot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --configure "$1" 2>&1
}

# Leaving without applying changes nothing
printf '2\n1\n2\nb\nq\n' >"$work/answers"
dout=$(deploy_configure)
rc=$?
assert_rc "deploy configure quit exit" 0
assert_contains "deploy configure quit" "$dout" "Nothing done."
assert_eq "deploy configure quit unchanged" 'REBOOT="auto"' "$(grep '^REBOOT=' "$droot/etc/autoupgrade/autoupgrade.conf")"
# What it read is the host's row in the status cache, also when nothing
# is applied
printf '2\n1\n2\nb\nq\n' >"$work/answers"
rm -f "$work/cfg-status.cache"
DEPLOY_STATUS="$work/cfg-status.cache" deploy_configure >/dev/null
crow=$(grep '^root@test	' "$work/cfg-status.cache" 2>/dev/null)
assert_contains "deploy configure quit updates the status cache" "$crow" "root@test	"
assert_contains "deploy configure status schedule" "$(printf '%s' "$crow" | cut -f 6)" "daily 04:20"
assert_contains "deploy configure status info" "$(printf '%s' "$crow" | cut -f 7)" "next="
assert_not_contains "deploy configure refresh lines are no secrets" "$dout" "#refresh"

# The end of the answers is a quit too
printf '2\n1\n2\n' >"$work/answers"
dout=$(deploy_configure)
rc=$?
assert_rc "deploy configure input ended exit" 1
assert_contains "deploy configure input ended" "$dout" "Input ended, nothing done."

# Schedule and reboots > REBOOT: refused value, then a choice by number;
# the daily run time; then a setting by name
printf '2\n1\nmaybe\n2\ns\n05:30\nb\nip_version\n4\na\n' >"$work/answers"
dout=$(deploy_configure)
rc=$?
assert_rc "deploy configure exit" 0
assert_contains "deploy configure shows current value" "$dout" "(now)"
assert_contains "deploy configure shows the daily run" "$dout" "Daily run time"
assert_contains "deploy configure refuses invalid value" "$dout" "not accepted: REBOOT must be one of"
assert_contains "deploy configure lists changes" "$dout" "REBOOT: auto -> notify"
assert_contains "deploy configure lists schedule" "$dout" "daily run: 04:20 -> 05:30"
assert_eq "deploy configure applied change" 'REBOOT="notify"' "$(grep '^REBOOT=' "$droot/etc/autoupgrade/autoupgrade.conf")"
assert_eq "deploy configure setting by name" 'IP_VERSION="4"' "$(grep '^IP_VERSION=' "$droot/etc/autoupgrade/autoupgrade.conf")"
assert_eq "deploy configure kept other value" 'MAIL_TO="old@example.org"' "$(grep '^MAIL_TO=' "$droot/etc/autoupgrade/autoupgrade.conf")"
# shellcheck source=/dev/null
assert_eq "deploy configure kept secret" old "$(. "$droot/etc/autoupgrade/secrets"; printf '%s' "$SMTP_PASSWORD")"
assert_eq "deploy configure new schedule" "30 5 * * * /usr/local/sbin/autoupgrade 2>&1 | logger -t autoupgrade-cron" \
    "$(grep autoupgrade "$droot/etc/crontabs/root")"

# The common settings: filled in where the host has none (MAIL_FROM is
# empty there), not where it has its own (MAIL_TO), tags filled in
printf '# mine\nMAIL_FROM="<host>@valitron.net"\nMAIL_TO="all@example.org"\n' >"$work/defaults.conf"
printf 'a\n' >"$work/answers"
dout=$(DEPLOY_DEFAULTS="$work/defaults.conf" deploy_configure)
rc=$?
assert_rc "configure common settings exit" 0
assert_contains "configure common settings note" "$dout" "1 setting(s) filled in from $work/defaults.conf"
assert_eq "configure common setting with tag" 'MAIL_FROM="test@valitron.net"' "$(grep '^MAIL_FROM=' "$droot/etc/autoupgrade/autoupgrade.conf")"
assert_eq "configure host's own setting kept" 'MAIL_TO="old@example.org"' "$(grep '^MAIL_TO=' "$droot/etc/autoupgrade/autoupgrade.conf")"
printf 'q\n' >"$work/answers"
dout=$(SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_TTY="$work/answers" DEPLOY_REMOTE_ROOT="$droot" DESTDIR="$droot" \
    INIT=openrc DEPLOY_DEFAULTS="$work/defaults.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-defaults --configure root@test 2>&1)
assert_not_contains "configure no defaults" "$dout" "filled in from"
sed -i 's/^MAIL_FROM=.*/MAIL_FROM=""/' "$droot/etc/autoupgrade/autoupgrade.conf"

# Reporting > Mail server > SMTP_PASSWORD, spaces removed
printf '1\n2\n3\nab cd\nb\nb\na\n' >"$work/answers"
dout=$(deploy_configure)
rc=$?
assert_rc "deploy configure password exit" 0
assert_contains "deploy configure password hidden" "$dout" "SMTP_PASSWORD: new value (hidden)"
# shellcheck source=/dev/null
assert_eq "deploy configure password" abcd "$(. "$droot/etc/autoupgrade/secrets"; printf '%s' "$SMTP_PASSWORD")"

# The menu tells whether the program on the host differs from this build
printf 'q\n' >"$work/answers"
dout=$(deploy_configure)
assert_contains "configure program same" "$dout" "Program:   $(sed -n 's/^AU_VERSION="\(.*\)"$/\1/p' "$top/dist/autoupgrade")"
assert_contains "configure program same note" "$dout" "the same as this build"
sed -i 's/^AU_VERSION=.*/AU_VERSION="0.0.1"/; s/^AU_GITREV=.*/AU_GITREV="abc1234"/' "$droot/usr/local/sbin/autoupgrade"
dout=$(deploy_configure)
assert_contains "configure program update" "$dout" "Program:   0.0.1 (abc1234) installed, will be updated to "
mv "$droot/usr/local/sbin/autoupgrade" "$work/autoupgrade.keep"
dout=$(deploy_configure)
assert_contains "configure program not installed" "$dout" "Program:   not installed yet, "
cp "$top/dist/autoupgrade" "$droot/usr/local/sbin/autoupgrade"

# The menu header shows the email and schedule state, with pending changes
printf 'q\n' >"$work/answers"
dout=$(deploy_configure)
assert_contains "configure status email" "$dout" "Email:     to old@example.org via smtp.gmail.com, level "
assert_contains "configure status schedule" "$dout" "Schedule:  daily at 05:30, no automatic reboot (REBOOT=notify)"
printf 'REBOOT\nauto\nREBOOT_WINDOW\n03:00-05:00\nq\n' >"$work/answers"
dout=$(deploy_configure)
assert_contains "configure status outside window" "$dout" \
    "Schedule:  daily at 05:30, outside REBOOT_WINDOW 03:00-05:00, so it never reboots"
printf 'REBOOT\nauto\nREBOOT_WINDOW\n5:00-6:00\nq\n' >"$work/answers"
dout=$(deploy_configure)
assert_contains "configure status auto reboot" "$dout" \
    "Schedule:  daily at 05:30, reboots automatically within 05:00-06:00"
# A window that is closed: said, and off is kept as closed
printf 'REBOOT\nauto\nREBOOT_WINDOW\noff\nq\n' >"$work/answers"
dout=$(deploy_configure)
assert_contains "configure status closed window" "$dout" \
    "Schedule:  daily at 05:30, REBOOT_WINDOW is closed, so it never reboots by itself"
eval "$(sed -n '/^window_norm() {/,/^}/p; /^in_window() {/,/^}/p' "$top/tools/deploy.sh")"
assert_eq "configure: off is kept as closed" "closed 03:00-05:00 always" "$(window_norm off) $(window_norm 3:00-5:00) $(window_norm always)"
assert_eq "configure: a closed window holds no time" "1 1 0 1" \
    "$(in_window 03:15 closed; printf '%s ' $?; in_window 03:15 off; printf '%s ' $?; in_window 03:15 always; printf '%s ' $?; in_window 03:15 03:15-03:15; printf '%s' $?)"
assert_not_contains "configure: closed is a valid value" "$dout" "must look like"
# The same start and end is never open on the host: the status says so too
printf 'REBOOT\nauto\nREBOOT_WINDOW\n05:30-05:30\nq\n' >"$work/answers"
dout=$(deploy_configure)
assert_contains "configure status window of no length" "$dout" \
    "Schedule:  daily at 05:30, outside REBOOT_WINDOW 05:30-05:30, so it never reboots"
printf 'SMTP_PASSWORD\n-\nq\n' >"$work/answers"
dout=$(deploy_configure)
assert_contains "configure status mx" "$dout" "Email:     to old@example.org straight to the MX servers, no SMTP_PASSWORD set"
printf 'MAIL_TO\n-\nq\n' >"$work/answers"
dout=$(deploy_configure)
assert_contains "configure status email off" "$dout" "Email:     off, MAIL_TO is empty"
printf 'MAIL_TRANSPORT\nsubmission\nSMTP_PASSWORD\n-\nq\n' >"$work/answers"
dout=$(deploy_configure)
assert_contains "configure status no password" "$dout" "Email:     incomplete, to old@example.org via submission but SMTP_PASSWORD is not set"

# A plain redeploy keeps the daily run time
SSH="$AU_FIXTURES/bin/tools/fakessh" DESTDIR="$droot" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" root@test >/dev/null 2>&1
assert_eq "redeploy keeps schedule" "30 5 * * * /usr/local/sbin/autoupgrade 2>&1 | logger -t autoupgrade-cron" \
    "$(grep autoupgrade "$droot/etc/crontabs/root")"

# Diskless Alpine: the deploy ends with lbu commit, unless told not to
lroot="$work/lroot"
rm -rf "$lroot"
mkdir -p "$lroot/proc" "$work/lbubin"
printf 'tmpfs / tmpfs rw 0 0\n' >"$lroot/proc/mounts"
ln -sf "$AU_FIXTURES/bin/tools/record" "$work/lbubin/lbu"
: >"$work/lbu.log"
dout=$(PATH="$work/lbubin:$PATH" AU_CMD_LOG="$work/lbu.log" SSH="$AU_FIXTURES/bin/tools/fakessh" \
    DESTDIR="$lroot" DEPLOY_REMOTE_ROOT="$lroot" INIT=openrc DEPLOY_LOG="$work/lbu-deploy.log" \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --set MAIL_TO=ops@example.org root@test 2>&1)
assert_contains "deploy diskless lbu commit said" "$dout" "diskless: lbu commit"
assert_eq "deploy diskless lbu commit" "lbu commit" "$(cat "$work/lbu.log")"
: >"$work/lbu.log"
PATH="$work/lbubin:$PATH" AU_CMD_LOG="$work/lbu.log" SSH="$AU_FIXTURES/bin/tools/fakessh" \
    DESTDIR="$lroot" DEPLOY_REMOTE_ROOT="$lroot" INIT=openrc DEPLOY_LOG="$work/lbu-deploy.log" \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --no-lbu-commit root@test >/dev/null 2>&1
assert_eq "deploy diskless no lbu commit" "" "$(cat "$work/lbu.log")"
: >"$work/lbu.log"
PATH="$work/lbubin:$PATH" AU_CMD_LOG="$work/lbu.log" SSH="$AU_FIXTURES/bin/tools/fakessh" \
    DESTDIR="$droot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" root@test >/dev/null 2>&1
assert_eq "deploy disk no lbu commit" "" "$(cat "$work/lbu.log")"

# After an install the check runs; by default only its problems are shown,
# with their section and details, and listed again at the end
cat >"$work/fakecheck" <<'CHECKEOF'
#!/bin/sh
cat <<'REPORT'
autoupgrade 0.0 check on test
Pre-flight
  [ok]   boot media mounted
Packages
  [info] 2 package change(s) pending
         upgrade   a   1 -> 2
Boot target
  [FAIL] 6.1: modules needed for the root filesystem do not exist: foo
  [warn] no fallback kernel
         saved before the next kernel upgrade
  [ok]   critical modules available

Result: 1 failure(s), 1 warning(s). Log: /var/log/autoupgrade/x.log
REPORT
CHECKEOF
chmod 755 "$work/fakecheck"
check_deploy() {
    SSH="$AU_FIXTURES/bin/tools/fakessh" DESTDIR="$droot" INIT=openrc DEPLOY_CHECK_CMD="$work/fakecheck" \
        DEPLOY_LOG="$work/check-deploy.log" $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" root@test 2>&1
}
dout=$(check_deploy)
assert_contains "deploy check section" "$dout" "  Boot target"
assert_contains "deploy check fail" "$dout" "    [FAIL] 6.1: modules needed for the root filesystem do not exist: foo"
assert_contains "deploy check warn details" "$dout" "           saved before the next kernel upgrade"
assert_not_contains "deploy check no ok lines" "$dout" "critical modules available"
assert_not_contains "deploy check no info details" "$dout" "upgrade   a"
assert_not_contains "deploy check marker hidden" "$dout" "#check"
assert_contains "deploy check summary" "$dout" "Check found problems on:
  root@test: 1 failure(s), 1 warning(s)"
esc=$(printf '\033')
assert_not_contains "deploy check no colours when not a terminal" "$dout" "$esc"
dout=$(DEPLOY_COLOR=always check_deploy)
assert_contains "deploy check colour fail" "$dout" "    ${esc}[31m[FAIL]${esc}[0m 6.1: modules needed"
assert_contains "deploy check colour warn" "$dout" "    ${esc}[33m[warn]${esc}[0m no fallback kernel"
assert_contains "deploy check colour result" "$dout" "${esc}[31mResult: 1 failure(s), 1 warning(s)"
assert_contains "deploy check colour summary" "$dout" "  ${esc}[31mroot@test: 1 failure(s), 1 warning(s), log on the host: "
assert_contains "deploy colour done" "$dout" "==> root@test: ${esc}[32mdone${esc}[0m"
dout=$(check_deploy --check)
assert_contains "deploy full check" "$dout" "critical modules available"
dout=$(check_deploy --no-check)
assert_not_contains "deploy no check" "$dout" "Checks after the install"
printf '#!/bin/sh\nprintf "Pre-flight\\n  [ok]   fine\\nResult: 0 failure(s), 0 warning(s). Log: x\\n"\n' >"$work/fakecheck"
dout=$(check_deploy)
assert_contains "deploy check clean" "$dout" "  no problems found"
assert_not_contains "deploy check clean summary" "$dout" "Check found problems"

# Before installing, the deploy shows the version on the host: red none,
# green the same as this build, yellow another one; --list colours it alike
vroot="$work/vdeploy"
rm -rf "$vroot"
mkdir -p "$vroot"
vdeploy() {
    DEPLOY_COLOR=always SSH="$AU_FIXTURES/bin/tools/fakessh" DESTDIR="$vroot" INIT=openrc \
        DEPLOY_LOG="$work/vdeploy.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check root@test 2>&1
}
esc=$(printf '\033')
vbuild="$(cat "$top/VERSION") ($(git -C "$top" rev-parse --short HEAD 2>/dev/null || echo nogit))"
dout=$(vdeploy)
assert_contains "deploy version not installed" "$dout" "on the host: ${esc}[31mnot installed${esc}[0m, deploying $(cat "$top/VERSION")"
dout=$(vdeploy)
assert_contains "deploy version same" "$dout" "on the host: ${esc}[32m$(cat "$top/VERSION")"
assert_contains "deploy version same note" "$dout" ", the same as this build"
sed -i 's/^AU_VERSION=.*/AU_VERSION="0.0.1"/; s/^AU_GITREV=.*/AU_GITREV="abc1234"/' "$vroot/usr/local/sbin/autoupgrade"
dout=$(vdeploy)
assert_contains "deploy version older" "$dout" "on the host: ${esc}[33m0.0.1 (abc1234)${esc}[0m, deploying "
dout=$(SSH="$AU_FIXTURES/bin/tools/fakessh" DESTDIR="$vroot" INIT=openrc DEPLOY_LOG="$work/vdeploy.log" \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check root@test 2>&1)
assert_not_contains "deploy version plain without terminal" "$dout" "$esc"
assert_not_contains "deploy version line hidden" "$dout" "#installed"
printf '2026-11-22 01:00 UTC\told@host\tuninstall\tok\t0.4.30 (1111111)\tdebian\n' >>"$work/vdeploy.log"
printf '2026-11-22 01:01 UTC\tolder@host\tinstall\tok\t0.4.30 (1111111)\tdebian\n' >>"$work/vdeploy.log"
lout=$(DEPLOY_COLOR=always DEPLOY_LOG="$work/vdeploy.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --list)
assert_contains "list version same" "$lout" "${esc}[32m$vbuild"
assert_contains "list version removed" "$lout" "${esc}[31m0.4.30 (1111111)"
assert_contains "list version older" "$(printf '%s\n' "$lout" | grep older@host)" "${esc}[33m0.4.30 (1111111)"

# Full screen menus on a terminal (arrow keys), through script(1): Down to
# Schedule and reboots, Down to REBOOT, Down to notify, q back, "/" and a
# setting name for the password, End and Up to Apply, y in the box
if script -qec true /dev/null >/dev/null 2>&1; then
    printf 'REBOOT="auto"\n' >"$work/tui.conf"
    sed -i 's/^REBOOT=.*/REBOOT="auto"/' "$droot/etc/autoupgrade/autoupgrade.conf"

    # Keys come in steps, as typed: a key typed ahead of a line read may
    # be taken by some shells' read
    (
        sleep 1
        printf '\033[B\r\033[B\r\033[B\rq/'
        sleep 1
        printf 'smtp_password\n'
        sleep 1
        printf 'xy z\r'
        sleep 1
        printf '\033[F\033[A\r'
        sleep 1
        printf 'y'
        sleep 1
        printf '\r'
    ) | DEPLOY_ASCII=1 TERM=xterm SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$droot" DESTDIR="$droot" \
        INIT=openrc timeout 60 script -qec "stty rows 30 cols 100; $AU_TEST_SHELL $top/tools/deploy.sh --configure root@test" \
        /dev/null >"$work/tui.out" 2>&1
    tui_plain=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$work/tui.out")
    assert_contains "tui frame title" "$tui_plain" "+- autoupgrade on root@test --"
    assert_contains "tui changed count in title" "$tui_plain" "Reboots [1 changed]"
    assert_contains "tui confirm box" "$tui_plain" "y to confirm, n or Esc to cancel"
    assert_contains "tui password masked" "$tui_plain" "SMTP password, now set on the host (Enter keeps it, - removes it): ****"
    assert_not_contains "tui password not echoed" "$tui_plain" "xy z"
    assert_contains "tui applied" "$tui_plain" "REBOOT: auto -> notify"

    # The value stands in the line: End, four times Left, Delete one
    # character and type another, 03:00-05:00 becomes 03:00-06:00
    sed -i 's/^REBOOT_WINDOW=.*/REBOOT_WINDOW="03:00-05:00"/' "$droot/etc/autoupgrade/autoupgrade.conf"
    (
        sleep 1
        printf '\033[B\r'
        sleep 1
        printf '\033[B\033[B\r'
        sleep 1
        printf '\033[F\033[D\033[D\033[D\033[D'
        sleep 1
        printf '\033[3~6\r'
        sleep 1
        printf 'q'
        sleep 1
        printf '\033[F\033[A\r'
        sleep 1
        printf 'y'
        sleep 1
        printf '\r'
    ) | DEPLOY_ASCII=1 TERM=xterm SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$droot" DESTDIR="$droot" \
        INIT=openrc timeout 60 script -qec "stty rows 30 cols 100; $AU_TEST_SHELL $top/tools/deploy.sh --configure root@test" \
        /dev/null >"$work/tui-edit.out" 2>&1
    assert_eq "tui edit one character" 'REBOOT_WINDOW="03:00-06:00"' \
        "$(grep '^REBOOT_WINDOW=' "$droot/etc/autoupgrade/autoupgrade.conf")"

    # Esc while typing a value goes back, nothing changed
    (
        sleep 1
        printf '\r'
        sleep 1
        printf '\r'
        sleep 1
        printf '\r'
        sleep 1
        printf 'abc'
        sleep 1
        printf '\033'
        sleep 1
        printf 'qqq'
    ) | DEPLOY_ASCII=1 TERM=xterm SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$droot" DESTDIR="$droot" \
        INIT=openrc timeout 60 script -qec "stty rows 30 cols 100; $AU_TEST_SHELL $top/tools/deploy.sh --configure root@test" \
        /dev/null >"$work/tui-esc.out" 2>&1
    tui_plain=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$work/tui-esc.out")
    assert_contains "tui program row green" "$(cat "$work/tui-esc.out")" "$(printf '\033')[32m     Program:   $(printf '\033')[1m"
    assert_contains "tui email row" "$tui_plain" "Email:     "
    assert_contains "tui schedule row coloured" "$(cat "$work/tui-esc.out")" "$(printf '\033')[33m     Schedule:  daily at $(printf '\033')[1m"
    assert_contains "tui esc prompt" "$tui_plain" "Esc goes back"
    assert_contains "tui esc nothing done" "$tui_plain" "Nothing done."
    assert_not_contains "tui esc no change" "$tui_plain" "[1 changed]"
    assert_eq "tui reboot" 'REBOOT="notify"' "$(grep '^REBOOT=' "$droot/etc/autoupgrade/autoupgrade.conf")"
    # shellcheck source=/dev/null
    assert_eq "tui password" xyz "$(. "$droot/etc/autoupgrade/secrets"; printf '%s' "$SMTP_PASSWORD")"

    # After the install, the run box: what the notifications need and the
    # Xen helpers come checked; two Down to the run, Space, two Down to
    # "No reboot", Space, Enter; the run gets --no-reboot
    # shellcheck disable=SC2016
    printf '#!/bin/sh\necho "stub autoupgrade $*"\necho "Result: REBOOT PENDING - test"\nexit 20\n' >"$work/au-stub"
    chmod +x "$work/au-stub"
    (
        sleep 1
        printf '\033[F\033[A\r'
        sleep 1
        printf 'y'
        sleep 1
        printf '\033[B\033[B\033[B \033[B\033[B '
        sleep 1
        printf '\r'
    ) | DEPLOY_ASCII=1 TERM=xterm SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$droot" DESTDIR="$droot" \
        DEPLOY_RUN_CMD="$work/au-stub" INIT=openrc timeout 60 \
        script -qec "stty rows 30 cols 100; $AU_TEST_SHELL $top/tools/deploy.sh --no-check --configure root@test" \
        /dev/null >"$work/tui-run.out" 2>&1
    tui_plain=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$work/tui-run.out")
    assert_contains "tui run box" "$tui_plain" "With the install on the host:"
    assert_contains "tui run box deps checked" "$tui_plain" "[x] Install what the notifications need (curl, a DNS tool)"
    assert_contains "tui run options" "$tui_plain" "[x] Run autoupgrade now"
    assert_contains "tui test notify off" "$tui_plain" "[ ] Send a test notification (email, webhook) from the host"
    assert_contains "tui run started" "$tui_plain" "stub autoupgrade --no-reboot"
    assert_contains "tui run result" "$tui_plain" "==> root@test: done, autoupgrade: reboot pending"
else
    echo "== script(1) not available, full screen menu test skipped"
fi

# The menus leave out what cannot apply: an installed Alpine Xen guest
# shows no diskless or dom0 settings, and says so
hroot="$work/hroot"
rm -rf "$hroot"
mkdir -p "$hroot/etc/autoupgrade" "$hroot/proc/xen" "$hroot/sys/hypervisor"
cp "$top/etc/autoupgrade.conf.example" "$hroot/etc/autoupgrade/autoupgrade.conf"
printf 'ID=alpine\nPRETTY_NAME="Alpine Linux v3.24"\n' >"$hroot/etc/os-release"
echo '/dev/xvda1 / ext4 rw 0 0' >"$hroot/proc/mounts"
echo PVH >"$hroot/sys/hypervisor/guest_type"
printf '4\nb\nq\n' >"$work/answers"
dout=$(
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_TTY="$work/answers" DEPLOY_REMOTE_ROOT="$hroot" \
        DESTDIR="$hroot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --configure root@test 2>&1
)
assert_contains "configure host kind" "$dout" "This host: Alpine Linux v3.24, root on disk, Xen guest (PVH)"
assert_contains "configure left out" "$dout" "Not shown: Xen dom0, Diskless Alpine (they do not apply here)"
assert_contains "configure guest section" "$dout" "Xen guest"
assert_not_contains "configure no diskless section" "$dout" ") Diskless Alpine"
assert_not_contains "configure no dom0 section" "$dout" ") Xen dom0"

# Every install and uninstall is noted with the host's kind; --list shows
# the latest run per host. A staged install notes nothing without DEPLOY_LOG
dlog="$work/deployments.log"
rm -f "$dlog"
DEPLOY_LOG="$dlog" SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" \
    INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" root@guest >/dev/null 2>&1
DEPLOY_LOG="$dlog" SSH=false DESTDIR="$hroot" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" root@gone >/dev/null 2>&1
DEPLOY_LOG="$dlog" SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" \
    INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --uninstall root@old >/dev/null 2>&1
assert_eq "deploy log lines" 3 "$(wc -l <"$dlog" | tr -d ' ')"
assert_contains "deploy log install" "$(sed -n 1p "$dlog")" "$(printf 'root@guest\tinstall\tok\t')"
assert_contains "deploy log host kind" "$(sed -n 1p "$dlog")" "Alpine Linux v3.24, root on disk, Xen guest (PVH)"
assert_contains "deploy log failure" "$(sed -n 2p "$dlog")" "$(printf 'root@gone\tinstall\tFAILED')"
dout=$(DEPLOY_LOG="$dlog" $AU_TEST_SHELL "$top/tools/deploy.sh" --list)
assert_contains "deploy list header" "$dout" "HOST"
assert_contains "deploy list removed" "$dout" "uninstall          removed"
assert_eq "deploy list order" "root@guest root@gone root@old" "$(printf '%s\n' "$dout" | awk 'NR > 1 && /^root@/ { printf "%s%s", s, $1; s = " " }')"
assert_eq "deploy staged not noted" no "$([ -e "$top/hosts/deployments.log" ] && echo yes || echo no)"

# --all without a hosts file: the hosts of the log, not the uninstalled one
cp "$dlog" "$work/all.log"
dout=$(DEPLOY_LOG="$work/all.log" SSH=false DESTDIR="$hroot" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --all --no-check 2>&1)
assert_contains "deploy all from log" "$dout" "==> root@guest"
assert_contains "deploy all from log failed host" "$dout" "==> root@gone"
assert_not_contains "deploy all skips removed" "$dout" "==> root@old"
dout=$($AU_TEST_SHELL "$top/tools/deploy.sh" --all root@guest 2>&1)
assert_contains "deploy all with names refused" "$dout" "--all and --outdated cannot be combined with host names"

# A hosts file: names, the same address behind two jump hosts through ssh
# -L forwards, host keys and the log under the name
cat >"$work/hosts.conf" <<'HOSTS'
# Test hosts
vpn-a   root@10.99.0.1  via=root@192.168.132.253
vpn-b   root@10.99.0.1  via=admin@192.168.140.1:2222 port=2200   # second site
plain   root@guest
HOSTS
rm -f "$work/ssh.log" "$work/inv.log"
dout=$(DEPLOY_HOSTS="$work/hosts.conf" DEPLOY_LOG="$work/inv.log" FAKESSH_LOG="$work/ssh.log" \
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --all --jobs 1 --no-check 2>&1)
rc=$?
assert_rc "deploy hosts file exit" 0
assert_contains "deploy hosts label" "$dout" "==> vpn-a (root@10.99.0.1 via root@192.168.132.253)"
assert_contains "deploy hosts plain label" "$dout" "==> plain (root@guest)"
sshlog=$(cat "$work/ssh.log")
assert_contains "deploy tunnel forward" "$sshlog" "-o ExitOnForwardFailure=yes -L 127.0.0.1:"
assert_contains "deploy tunnel target" "$sshlog" ":10.99.0.1:22 root@192.168.132.253"
assert_contains "deploy tunnel jump port" "$sshlog" "-p 2222 -L 127.0.0.1:"
assert_contains "deploy tunnel host port" "$sshlog" ":10.99.0.1:2200 admin@192.168.140.1"
assert_contains "deploy tunnel host key a" "$sshlog" "-o HostKeyAlias=vpn-a root@127.0.0.1"
assert_contains "deploy tunnel host key b" "$sshlog" "-o HostKeyAlias=vpn-b root@127.0.0.1"
assert_contains "deploy tunnel closed" "$sshlog" "-O exit root@192.168.132.253"
assert_not_contains "deploy plain no alias" "$(grep 'root@guest' "$work/ssh.log")" "HostKeyAlias"
assert_eq "deploy hosts log names" "vpn-a vpn-b plain" "$(cut -f 2 "$work/inv.log" | tr '\n' ' ' | sed 's/ $//')"

# --list shows a host of the file never deployed to
printf 'never root@nowhere\n' >>"$work/hosts.conf"
dout=$(DEPLOY_HOSTS="$work/hosts.conf" DEPLOY_LOG="$work/inv.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --list)
assert_contains "deploy list never deployed" "$(printf '%s\n' "$dout" | grep '^never ')" "not installed"
assert_eq "deploy list order with file" "vpn-a vpn-b plain never" \
    "$(printf '%s\n' "$dout" | awk 'NR > 1 && NF > 1 && $1 != "Every" { printf "%s%s", s, $1; s = " " }')"

# A tunnel that cannot be opened fails that host only
rm -f "$work/inv.log"
dout=$(DEPLOY_HOSTS="$work/hosts.conf" DEPLOY_LOG="$work/inv.log" FAKESSH_FAIL_N=1 \
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check vpn-a plain 2>&1)
rc=$?
assert_rc "deploy tunnel failure exit" 1
assert_contains "deploy tunnel failure message" "$dout" "cannot open the tunnel to 10.99.0.1 via root@192.168.132.253"
assert_contains "deploy tunnel failure ssh error" "$dout" "Connection refused"
assert_eq "deploy tunnel failure log" "plain ok vpn-a FAILED" \
    "$(sort -t "$(printf '\t')" -k 2,2 "$work/inv.log" | awk -F '\t' '{ printf "%s%s %s", s, $2, $4; s = " " }')"

# --run: autoupgrade right after the install, with the options asked for;
# its exit status in words, problems in the summary
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "stub autoupgrade $*"\nexit ${STUB_RC:-20}\n' >"$work/run-stub"
chmod +x "$work/run-stub"

# deploy_run ARGS... - a deploy with the stub as autoupgrade
deploy_run() {
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_RUN_CMD="$work/run-stub" DEPLOY_REMOTE_ROOT="$hroot" \
        DESTDIR="$hroot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check "$@" 2>&1
}

# A run in waves: the hosts under another one (a dom0's guests) first,
# then that one; a plain deploy all at once. One at a time: all of them
# install into the same test root
cat >"$work/w-hosts.conf" <<'HOSTS'
d0      root@guest
g1      root@guest   on=d0
g2      root@guest   on=g1
x       root@guest
HOSTS
wout=$(STUB_RC=0 DEPLOY_HOSTS="$work/w-hosts.conf" deploy_run -j 1 --run d0 g1 g2 x)
assert_contains "waves first" "$wout" "Wave 1 of 3: g2 x"
assert_contains "waves second" "$wout" "Wave 2 of 3: g1"
assert_contains "waves last" "$wout" "Wave 3 of 3: d0"
assert_eq "waves every host done" 4 "$(printf '%s\n' "$wout" | grep -c 'done, autoupgrade: ok')"
assert_not_contains "waves for a run only" "$(DEPLOY_HOSTS="$work/w-hosts.conf" deploy_run -j 1 d0 g1)" "Wave"
# For the overview's list of the hosts of a run: every host of every wave
# has its line with an ID of its own, also the one that is alone in its
# wave (the dom0), and nobody waits or is at work once it is over
rm -rf "$work/w-res"
wout=$(STUB_RC=0 DEPLOY_HOSTS="$work/w-hosts.conf" DEPLOY_RESULTS="$work/w-res" FAKESSH_LOCK="$work/w-ssh.lock" deploy_run -j 2 --run d0 g1 g2 x)
assert_contains "waves, listed: still in waves" "$wout" "Wave 3 of 3: d0"
assert_eq "waves, listed: every host with an ID of its own" "wave-1-1 g2|wave-1-2 x|wave-2-1 g1|wave-3-1 d0" \
    "$(cut -f 1,2 "$work/w-res/hosts" | tr '\t' ' ' | sort | paste -s -d '|' -)"
assert_eq "waves, listed: what each said, kept apart" 4 "$(find "$work/w-res" -name '*.out' | wc -l | tr -d ' ')"
assert_eq "waves, listed: a list, and nobody left in it" "yes no no" \
    "$([ -e "$work/w-res/list" ] && echo yes || echo no) $([ -e "$work/w-res/live" ] && echo yes || echo no) $([ -e "$work/w-res/todo" ] && echo yes || echo no)"
assert_not_contains "no waves without the dom0" "$(STUB_RC=0 DEPLOY_HOSTS="$work/w-hosts.conf" deploy_run -j 1 --run g2 x)" "Wave"

# --config-from: the settings of another host for this one; two names
# with one address are warned of
mkdir -p "$hroot/etc/autoupgrade"
printf 'MAIL_TO="copied@example.org"\n' >>"$hroot/etc/autoupgrade/autoupgrade.conf"
cout=$(DEPLOY_HOSTS="$work/w-hosts.conf" deploy_run -j 1 --config-from g1 x)
assert_contains "config from" "$cout" "the settings of g1: autoupgrade.conf"
assert_contains "config from installed" "$(grep '^MAIL_TO=' "$hroot/etc/autoupgrade/autoupgrade.conf")" "copied@example.org"
assert_contains "config from unknown" "$(DEPLOY_HOSTS="$work/w-hosts.conf" FAKESSH_DOWN=nowhere deploy_run --config-from root@nowhere x)" "--config-from: "
assert_contains "same address warned" "$cout" "warning: x has the same address (guest) as d0, g1, g2 in the hosts file"

# A run whose reboot waits: named for --center (DEPLOY_REBOOTS), and
# --cancel-reboot reaches autoupgrade on the host without a deploy
printf '#!/bin/sh\necho "Result: REBOOT PENDING"\necho "To cancel the reboot: autoupgrade --cancel-reboot"\nexit 0\n' >"$work/delay-stub"
chmod +x "$work/delay-stub"
rm -f "$work/reboots"
cp "$work/run-stub" "$work/run-stub.keep"
cp "$work/delay-stub" "$work/run-stub"
# The name column as wide as the longest name: the line of each host
# lines up after it
eval "$(sed -n '/^jobs_width() {/,/^}/p;/^jobs_summary() {/,/^}/p;/^phase_color() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/jw/1" "$work/jw/2"
echo root@nvmehost-st101.valitron.net >"$work/jw/1/name"
echo root@g2 >"$work/jw/2/name"
echo "done" >"$work/jw/1/phase"
echo "done" >"$work/jw/2/phase"
jobs_width root@nvmehost-st101.valitron.net root@g2
wout=$(o_green="" o_red="" o_yellow="" o_off="" jobs_summary "$work/jw")
assert_contains "jobs long name column" "$wout" "  root@nvmehost-st101.valitron.net done"
assert_contains "jobs short name padded to it" "$wout" "  root@g2                          done"
jobs_width a b
# shellcheck disable=SC2154
assert_eq "jobs name column at least 20" 20 "$jobs_w"
printf 'fw-st101.valitron.net root@10.9.9.1\nnvmehost-st101.valitron.net root@10.9.9.2 on=fw-st101.valitron.net\n' >"$work/jw-hosts.conf"
wout=$(DEPLOY_HOSTS="$work/jw-hosts.conf" DEPLOY_STATUS="$work/jw-status" DEPLOY_LOG="$work/jw.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --status 2>&1)
assert_contains "status long name column" "$wout" "  nvmehost-st101.valitron.net unknown"
assert_contains "status heading padded to it" "$wout" "HOST                          VERSION"
DEPLOY_REBOOTS="$work/reboots" deploy_run --run root@guest >/dev/null 2>&1
assert_eq "delayed reboot named" root@guest "$(cat "$work/reboots" 2>/dev/null)"
# With the minutes the host waits: when it reboots
sed -i 's/--cancel-reboot"/--cancel-reboot (it is in 2 min)"/' "$work/run-stub"
DEPLOY_REBOOTS="$work/reboots" deploy_run --run root@guest >/dev/null 2>&1
rnow=$(date +%s)
rat=$(awk '{ print $2 }' "$work/reboots" 2>/dev/null)
assert_eq "delayed reboot time" yes "$([ "${rat:-0}" -ge $((rnow + 100)) ] && [ "${rat:-0}" -le $((rnow + 120)) ] && echo yes || echo no)"
assert_contains "delayed reboot said" "$(deploy_run --run root@guest </dev/null)" \
    "A reboot waits on: root@guest (tools/deploy.sh --cancel-reboot NAME cancels it)"
cp "$work/run-stub.keep" "$work/run-stub"
cout=$(deploy_run --cancel-reboot root@guest)
assert_contains "cancel reboot reaches the host" "$cout" "==> root@guest"
assert_contains "cancel reboot answer" "$cout" "
--> "
assert_contains "cancel reboot needs hosts" "$(deploy_run --cancel-reboot)" "--cancel-reboot needs the hosts by name"

# --test-notify: a test message sent from the host; a failure is a problem
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "stub test notification $*"\nexit ${STUB_NOTIFY_RC:-0}\n' >"$work/notify-stub"
chmod +x "$work/notify-stub"
dout=$(DEPLOY_NOTIFY_CMD="$work/notify-stub --test-notify" deploy_run --test-notify root@guest)
assert_contains "test notify sent" "$dout" "stub test notification --test-notify"
assert_not_contains "test notify ok no problem" "$dout" "test notification failed"
assert_not_contains "test notify marker hidden" "$dout" "#notify-rc"
dout=$(STUB_NOTIFY_RC=1 DEPLOY_NOTIFY_CMD="$work/notify-stub --test-notify" deploy_run --test-notify root@guest)
assert_contains "test notify failed problem" "$dout" "root@guest: test notification failed (exit 1), autoupgrade --test-notify on the host shows why"
assert_not_contains "no test notify unasked" "$(DEPLOY_NOTIFY_CMD="$work/notify-stub --test-notify" deploy_run root@guest)" "stub test notification"

dout=$(deploy_run --run=dry-run,no-reboot root@guest)
rc=$?
assert_rc "run exit" 0
assert_contains "run command" "$dout" "autoupgrade --dry-run --no-reboot"
assert_contains "run stub called" "$dout" "stub autoupgrade --dry-run --no-reboot"
assert_contains "run result" "$dout" "==> root@guest: done, autoupgrade: reboot pending"
assert_not_contains "run marker hidden" "$dout" "#run-rc"
dout=$(deploy_run root@guest)
assert_not_contains "no run without the option" "$dout" "stub autoupgrade"
dout=$(STUB_RC=30 deploy_run --run root@guest)
rc=$?
assert_rc "run action needed exit" 0
assert_contains "run action needed" "$dout" "done, autoupgrade: action needed"
assert_contains "run action needed summary" "$dout" "root@guest: autoupgrade: action needed"
dout=$(STUB_RC=1 deploy_run --run root@guest)
rc=$?
assert_rc "run failed exit" 1
assert_contains "run failed" "$dout" "done, autoupgrade: failed (exit 1)"

# A run that reboots: the connection ends after "Result: REBOOTING", which
# is no failure
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "Result: REBOOTING - 1 pkgs."\nkill -9 $PPID\n' >"$work/reboot-stub"
chmod +x "$work/reboot-stub"
dout=$(DEPLOY_LOG="$work/reboot.log" SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_RUN_CMD="$work/reboot-stub" \
    DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check --run root@guest 2>&1)
rc=$?
assert_rc "run rebooting exit" 0
assert_contains "run rebooting" "$dout" "==> root@guest: done, autoupgrade: rebooting (the connection ended with the shutdown)"
assert_eq "run rebooting logged ok" ok "$(cut -f 4 "$work/reboot.log")"

# "wait": the host comes back with another boot id and writes its
# post-boot report, which is shown; a host that stays away is reported
mkdir -p "$hroot/proc/sys/kernel/random" "$work/pblogs"
echo old-boot >"$hroot/proc/sys/kernel/random/boot_id"
rm -f "$work/pblogs"/*
cat >"$work/wait-stub" <<STUB
#!/bin/sh
echo 'Result: REBOOTING - 1 pkgs. Log: $work/pblogs/20261124-100000-1.log'
echo new-boot >'$hroot/proc/sys/kernel/random/boot_id'
cat >'$work/pblogs/20261124-101000-2.log' <<'LOG'
2026-11-24 10:10:00 [INFO] autoupgrade 9 run 2 mode post-boot
autoupgrade 9 post-boot report on h
Boot
  [ok]   running the expected kernel 6.18.65
2026-11-24 10:10:01 [INFO] noise
Result: BOOT OK - 6.18.65. Log: x
LOG
kill -9 \$PPID
STUB
chmod +x "$work/wait-stub"
dout=$(DEPLOY_LOG="$work/reboot.log" SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_RUN_CMD="$work/wait-stub" DEPLOY_WAIT_STEP=1 \
    DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check --run=wait root@guest 2>&1)
rc=$?
assert_rc "run wait exit" 0
assert_contains "run wait waits" "$dout" "waiting for root@guest to reboot and come back (at most 30 min)"
assert_contains "run wait back" "$dout" "root@guest is back after"
assert_contains "run wait report" "$dout" "  [ok]   running the expected kernel 6.18.65"
assert_not_contains "run wait report without log lines" "$dout" "[INFO] noise"
assert_contains "run wait result" "$dout" "==> root@guest: rebooted, BOOT OK"
assert_not_contains "run wait not passed on" "$dout" "autoupgrade --wait"
cat >"$work/away-stub" <<STUB
#!/bin/sh
echo 'Result: REBOOTING - 1 pkgs. Log: $work/pblogs/20261124-110000-1.log'
kill -9 \$PPID
STUB
chmod +x "$work/away-stub"
dout=$(DEPLOY_LOG="$work/reboot.log" SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_RUN_CMD="$work/away-stub" DEPLOY_WAIT_STEP=1 \
    DEPLOY_WAIT_LIMIT_SEC=3 DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check --run=wait --reboot-wait 5 root@guest 2>&1)
rc=$?
assert_rc "run wait away exit" 1
assert_contains "run wait away" "$dout" "==> root@guest: not back after 5 min"
assert_contains "run bad option" "$(deploy_run --run=fast root@guest)" "--run: unknown option 'fast'"
assert_contains "run conflicting options" "$(deploy_run --run=no-reboot,reboot-if-needed root@guest)" \
    "--run: no-reboot and reboot-if-needed exclude each other"
assert_contains "run with uninstall" "$(deploy_run --run --uninstall root@guest)" "--run cannot be combined with --uninstall"
printf 'ra root@10.99.0.1 via=root@jump1\nrb root@10.99.0.2 via=root@jump2\nrc root@guest\n' >"$work/run-hosts.conf"
dout=$(DEPLOY_HOSTS="$work/run-hosts.conf" DEPLOY_STATUS="$work/run-status" FAKESSH_LOCK="$work/ssh.lock" \
    deploy_run --run --all -v)
assert_contains "run parallel timeout" "$dout" "(at most 3600s each)"
assert_eq "run parallel summary" 3 "$(printf '%s\n' "$dout" | sed -n '/^Summary:/,$p' | grep -c 'done, autoupgrade: reboot pending$')"

# The deploy installs what the notifications need, quietly when nothing
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "install-deps: ${DEPS_SAY:-nothing needed}"\n' >"$work/deps-stub"
chmod +x "$work/deps-stub"
dout=$(DEPS_SAY="installed curl (needed by the notifications)" DEPLOY_DEPS_CMD="$work/deps-stub" deploy_run root@guest)
assert_contains "deploy installs deps" "$dout" "install-deps: installed curl (needed by the notifications)"
dout=$(DEPLOY_DEPS_CMD="$work/deps-stub" deploy_run root@guest)
assert_not_contains "deploy deps quiet" "$dout" "install-deps"
dout=$(DEPS_SAY="installed curl" DEPLOY_DEPS_CMD="$work/deps-stub" deploy_run --no-deps root@guest)
assert_not_contains "deploy no deps" "$dout" "install-deps"

# The deploy adds the fallback kernel's boot entry where it is missing
printf '#!/bin/sh\necho "  [ok]   fallback kernel 6.18.64-0-virt: boot entry in the hand written /boot/grub/grub.cfg"\n' >"$work/entry-stub"
chmod +x "$work/entry-stub"
dout=$(DEPLOY_ENTRY_CMD="$work/entry-stub" deploy_run root@guest)
assert_contains "deploy fallback entry" "$dout" "boot entry in the hand written /boot/grub/grub.cfg"
assert_not_contains "deploy fallback entry not on uninstall" "$(DEPLOY_ENTRY_CMD="$work/entry-stub" deploy_run --uninstall root@guest)" "boot entry"

# --configure takes a name of the file and reads through the tunnel
printf 'cfg root@test via=root@jump\n' >"$work/cfg-hosts.conf"
printf 'q\n' >"$work/answers"
rm -f "$work/ssh.log"
dout=$(DEPLOY_HOSTS="$work/cfg-hosts.conf" FAKESSH_LOG="$work/ssh.log" deploy_configure_name cfg)
assert_contains "configure by name" "$dout" "Email:     to old@example.org"
assert_contains "configure by name tunnel" "$(cat "$work/ssh.log")" "-o HostKeyAlias=cfg root@127.0.0.1"
assert_contains "configure by name reading" "$dout" "Reading the current configuration of cfg (root@test via root@jump) ..."
assert_contains "configure by name title" "$dout" "autoupgrade on cfg (root@test via root@jump)"
assert_contains "configure by name closed" "$(cat "$work/ssh.log")" "-O exit root@jump"

# --via for a host not in the file; an unknown option in the file is refused
rm -f "$work/ssh.log"
dout=$(SSH="$AU_FIXTURES/bin/tools/fakessh" FAKESSH_LOG="$work/ssh.log" DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" \
    INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check --via jump.example root@10.99.0.1 2>&1)
assert_contains "deploy via label" "$dout" "==> root@10.99.0.1 via jump.example"
assert_contains "deploy via option" "$(cat "$work/ssh.log")" ":10.99.0.1:22 jump.example"
assert_contains "deploy via host key" "$(cat "$work/ssh.log")" "-o HostKeyAlias=10.99.0.1-via-jump.example root@127.0.0.1"
rm -f "$work/ssh.log"
SSH="$AU_FIXTURES/bin/tools/fakessh" FAKESSH_LOG="$work/ssh.log" DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" \
    INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check --via root@jump2.example:2222 root@10.99.0.1 >/dev/null 2>&1
assert_contains "deploy via other jump host key" "$(cat "$work/ssh.log")" \
    "-o HostKeyAlias=10.99.0.1-via-jump2.example-2222 root@127.0.0.1"
printf 'bad root@x tunnel=1\n' >"$work/bad-hosts.conf"
dout=$(DEPLOY_HOSTS="$work/bad-hosts.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check bad 2>&1)
assert_contains "deploy hosts unknown option" "$dout" "unknown option 'tunnel=1' for bad"

# The client install: deploy.sh under a prefix, hosts and caches in the
# user's own directories, an old hosts/ copied there; no build to deploy
cpfx="$work/client"
rm -rf "$cpfx" "$work/xc" "$work/xs" "$work/oldhosts"
mkdir -p "$work/oldhosts"
printf 'cabin root@guest group=home\n' >"$work/oldhosts/hosts.conf"
: >"$work/oldhosts/routes.cache"
cout=$(XDG_CONFIG_HOME="$work/xc" XDG_STATE_HOME="$work/xs" $AU_TEST_SHELL "$top/tools/install-client.sh" \
    --prefix "$cpfx" --from "$work/oldhosts" 2>&1)
assert_contains "client installed" "$cout" "Installed autoupgrade-deploy $(cat "$top/VERSION")"
assert_eq "client hosts copied" "cabin root@guest group=home" "$(cat "$work/xc/autoupgrade/hosts.conf" 2>/dev/null)"
assert_eq "client hosts private" 600 "$(stat -c %a "$work/xc/autoupgrade/hosts.conf" 2>/dev/null)"
assert_eq "client cache copied" yes "$([ -f "$work/xs/autoupgrade/routes.cache" ] && echo yes || echo no)"
assert_eq "client revision" "$(git -C "$top" rev-parse --short HEAD 2>/dev/null || echo nogit)" \
    "$(cat "$cpfx/share/autoupgrade/REVISION" 2>/dev/null)"
assert_contains "client usage" "$("$cpfx/bin/autoupgrade-deploy" --help 2>&1)" "Usage: autoupgrade-deploy [options]"
cout=$(DEPLOY_HOSTS="" DEPLOY_STATUS="" DEPLOY_LOG="" XDG_CONFIG_HOME="$work/xc" XDG_STATE_HOME="$work/xs" \
    "$cpfx/bin/autoupgrade-deploy" --status 2>&1)
assert_contains "client reads the user's hosts" "$cout" "[home]"
assert_contains "client cache in the user's state" "$cout" "$work/xs/autoupgrade/status.cache"
dout=$(DEPLOY_HOSTS="" XDG_CONFIG_HOME="$work/xc" XDG_STATE_HOME="$work/xs" SSH="$AU_FIXTURES/bin/tools/fakessh" \
    DEPLOY_REMOTE_ROOT="$hroot" DESTDIR="$hroot" INIT=openrc "$cpfx/bin/autoupgrade-deploy" --no-check cabin 2>&1)
assert_contains "client deploys" "$dout" "==> cabin: done"
assert_not_contains "client does not build" "$dout" "built "
cout=$(XDG_CONFIG_HOME="$work/xc" XDG_STATE_HOME="$work/xs" $AU_TEST_SHELL "$top/tools/install-client.sh" \
    --prefix "$cpfx" --from "$work/oldhosts" 2>&1)
assert_not_contains "client keeps the user's files" "$cout" "copied "
cout=$($AU_TEST_SHELL "$top/tools/install-client.sh" --prefix "$cpfx" --uninstall 2>&1)
assert_eq "client removed" "no no" "$([ -e "$cpfx/share/autoupgrade" ] && echo yes || echo no) $([ -e "$cpfx/bin/autoupgrade-deploy" ] && echo yes || echo no)"
assert_eq "client uninstall keeps the hosts" yes "$([ -f "$work/xc/autoupgrade/hosts.conf" ] && echo yes || echo no)"
# --service: the web control center as an OpenRC service, run as the
# user who installs it; its settings are kept at the next install, the
# service goes with an uninstall and its settings stay
rm -rf "$work/cdest"
csvc() {
    DESTDIR="$work/cdest" XDG_CONFIG_HOME="$work/xc" XDG_STATE_HOME="$work/xs" $AU_TEST_SHELL "$top/tools/install-client.sh" \
        --prefix /opt/au --no-migrate "$@" 2>&1
}
cout=$(csvc --service)
assert_contains "service installed" "$cout" "Installed the service: $work/cdest/etc/init.d/autoupgrade-web"
assert_eq "service runs the installed command" 'command="/opt/au/bin/autoupgrade-web"' "$(grep '^command=' "$work/cdest/etc/init.d/autoupgrade-web" 2>/dev/null)"
assert_eq "service script executable" 755 "$(stat -c %a "$work/cdest/etc/init.d/autoupgrade-web" 2>/dev/null)"
svc_user=$(id -un)

if [ "$(id -u)" = 0 ]; then
    svc_user=""
fi

assert_eq "service runs as who installed it" "AUTOUPGRADE_WEB_USER=\"$svc_user\"" "$(grep '^AUTOUPGRADE_WEB_USER=' "$work/cdest/etc/conf.d/autoupgrade-web" 2>/dev/null)"
printf 'AUTOUPGRADE_WEB_USER="mine"\n' >"$work/cdest/etc/conf.d/autoupgrade-web"
assert_contains "service settings kept" "$(csvc --service)" "Kept its settings"
assert_eq "service settings untouched" 'AUTOUPGRADE_WEB_USER="mine"' "$(cat "$work/cdest/etc/conf.d/autoupgrade-web")"
cout=$(csvc --uninstall)
assert_eq "service gone, settings stay" "no yes" \
    "$([ -e "$work/cdest/etc/init.d/autoupgrade-web" ] && echo yes || echo no) $([ -e "$work/cdest/etc/conf.d/autoupgrade-web" ] && echo yes || echo no)"
# What the service checks before it starts: a user that is not root and
# exists, an account for the page; then the daemon gets that user's home
svc_pre() {
    (
        RC_SVCNAME=autoupgrade-web
        eerror() { echo "E: $*"; }
        checkpath() { echo "checkpath $*"; }
        # shellcheck disable=SC1091
        . "$top/extras/openrc/autoupgrade-web.initd"
        start_pre && echo "args: $supervise_daemon_args"
    ) 2>&1
}
assert_contains "service needs a user" "$(AUTOUPGRADE_WEB_USER='' svc_pre)" "E: AUTOUPGRADE_WEB_USER is not set"
assert_contains "service not as root" "$(AUTOUPGRADE_WEB_USER=root svc_pre)" "does not run as root"
assert_contains "service a user that exists" "$(AUTOUPGRADE_WEB_USER=no-such-user-here svc_pre)" "E: no user no-such-user-here"
assert_contains "service needs an account" "$(AUTOUPGRADE_WEB_USER=nobody AUTOUPGRADE_WEB_USERS="$work/none" svc_pre)" "no account for the page yet"
printf 'ann:scrypt:15:8:1:00:00\n' >"$work/svc-users"
assert_contains "service access setting" "$(AUTOUPGRADE_WEB_USER=nobody AUTOUPGRADE_WEB_USERS="$work/svc-users" AUTOUPGRADE_WEB_ACCESS=maybe svc_pre)" "AUTOUPGRADE_WEB_ACCESS is root, gate or empty"
sout=$(AUTOUPGRADE_WEB_USER=nobody AUTOUPGRADE_WEB_USERS="$work/svc-users" AUTOUPGRADE_WEB_ACCESS=gate AUTOUPGRADE_WEB_LOG="$work/svc.log" svc_pre)
assert_contains "service log for the user" "$sout" "checkpath --file --owner nobody --mode 0640 $work/svc.log"
assert_contains "service the user's home" "$sout" "args: --env HOME=$(awk -F: '$1 == "nobody" { print $6 }' /etc/passwd) --env USER=nobody --env LOGNAME=nobody --env AU_WEB_USERS=$work/svc-users --env DEPLOY_ACCESS=gate"

# Several hosts run in parallel, each one's output kept together, with a
# summary; ssh never asks then. Every deploy notes the host in the status
# cache. The test hosts share one root, so fakessh runs them one at a time
pbuild="$(cat "$top/VERSION") ($(git -C "$top" rev-parse --short HEAD 2>/dev/null || echo nogit))"
cat >"$work/p-hosts.conf" <<'HOSTS'
pa   root@10.99.0.1  via=root@jump1
pb   root@10.99.0.1  via=root@jump2
pc   root@guest
HOSTS
pstatus="$work/p-status.cache"
rm -f "$pstatus" "$work/ssh.log"

# deploy_par ARGS... - deploy.sh with the parallel test hosts
deploy_par() {
    DEPLOY_HOSTS="$work/p-hosts.conf" DEPLOY_STATUS="$pstatus" DEPLOY_LOG="$work/p.log" \
        FAKESSH_LOG="$work/ssh.log" FAKESSH_LOCK="$work/ssh.lock" SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$hroot" \
        DESTDIR="$hroot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}

# By default a host that went well gets one line
dout=$(deploy_par --all --no-check)
rc=$?
assert_rc "parallel deploy short exit" 0
assert_contains "parallel deploy header" "$dout" "Deploying $pbuild to 3 hosts, 8 at a time (at most 900s each)"
assert_eq "parallel deploy one line each" 3 "$(printf '%s\n' "$dout" | grep -c '^  p[abc]  *done, ')"
assert_not_contains "parallel deploy short no output" "$dout" "on the host:"
assert_contains "parallel deploy count" "$dout" "3 host(s): 3 done"

# A host that does not get through: one line with the last thing it said
# among the others, everything it said after all of them; and for the
# overview's list (DEPLOY_RESULTS) a line per host with what to open
rm -rf "$work/p-results"
dout=$(FAKESSH_DOWN="jump2" DEPLOY_RESULTS="$work/p-results" deploy_par --all --no-check)
assert_eq "parallel deploy: a failed host has one line among the others" 1 "$(printf '%s\n' "$dout" | sed -n '1,/host(s): /p' | grep -c '^  pb  *FAILED (no tunnel): cannot open the tunnel to 10.99.0.1 via root@jump2$')"
assert_eq "parallel deploy: nothing else of it there" 0 "$(printf '%s\n' "$dout" | sed -n '1,/host(s): /p' | grep -c '^==> pb')"
assert_contains "parallel deploy: all it said after the hosts" "$(printf '%s\n' "$dout" | sed -n '/^What the hosts that did not get through said:/,$p')" "==> pb (root@10.99.0.1 via root@jump2)"
assert_eq "results: a line a host, how it ended" "pa 0|pb 2|pc 0" "$(cut -f 2,3 "$work/p-results/hosts" | tr '\t' ' ' | sort | paste -s -d '|' -)"
pb_n=$(awk -F '\t' '$2 == "pb" { print $1 }' "$work/p-results/hosts")
assert_contains "results: what the failed one said, to open" "$(cat "$work/p-results/$pb_n")" "cannot open the tunnel"
assert_contains "results: its line" "$(awk -F '\t' '$2 == "pb" { print $4 }' "$work/p-results/hosts")" "FAILED (no tunnel): cannot open the tunnel"

# A host whose check found nothing is fine there (green), with nothing
# to open; one with a warning is not
cat >"$work/check-fine" <<'STUB'
#!/bin/sh
echo '  [ok]   all fine here'
echo 'Result: 0 failure(s), 0 warning(s). Log: /var/log/autoupgrade/x.log'
STUB
cat >"$work/check-warn" <<'STUB'
#!/bin/sh
echo '  [warn] the clock is off'
echo 'Result: 0 failure(s), 1 warning(s). Log: /var/log/autoupgrade/x.log'
STUB
chmod +x "$work/check-fine" "$work/check-warn"
rm -rf "$work/p-fine" "$work/p-warn"
DEPLOY_CHECK_CMD="$work/check-fine" DEPLOY_RESULTS="$work/p-fine" deploy_par pa pc >/dev/null
assert_eq "results: a check that found nothing is fine" "pa 0|pc 0" "$(cut -f 2,3 "$work/p-fine/hosts" | tr '\t' ' ' | sort | paste -s -d '|' -)"
assert_eq "results: and has nothing to open" 0 "$(find "$work/p-fine" -type f ! -name hosts ! -name list ! -name '*.out' | wc -l | tr -d ' ')"
# For the overview's list of a run that goes on: there is one (several
# hosts), nobody waits or is at work once it is over, and each host has
# an ID of its own
assert_eq "results: a run of several hosts has a list" yes "$([ -e "$work/p-fine/list" ] && echo yes || echo no)"
assert_eq "results: nobody at work or waiting after it" "no no" "$([ -e "$work/p-fine/live" ] && echo yes || echo no) $([ -e "$work/p-fine/todo" ] && echo yes || echo no)"
assert_eq "results: an ID each" "deploy-jobs-1 deploy-jobs-2" "$(cut -f 1 "$work/p-fine/hosts" | sort | paste -s -d ' ' -)"
# Who is at work on what while it goes on: the hosts that have not ended,
# with the ID their result will have, their step and how long
eval "$(sed -n '/^result_id() {/,/^}/p; /^jobs_live() {/,/^}/p' "$top/tools/deploy.sh")"
rm -rf "$work/jl" "$work/jl-res"
mkdir -p "$work/jl/wave-2/1" "$work/jl/wave-2/2" "$work/jl/wave-2/3"
echo h1 >"$work/jl/wave-2/1/name"
echo h2 >"$work/jl/wave-2/2/name"
echo h3 >"$work/jl/wave-2/3/name"
echo "$(($(date +%s) - 75))" >"$work/jl/wave-2/1/start"
echo "upgrading packages" >"$work/jl/wave-2/1/phase"
date +%s >"$work/jl/wave-2/3/start"
: >"$work/jl/wave-2/3/end"
# shellcheck disable=SC2317,SC2329
jl_run() (
    DEPLOY_RESULTS="$work/jl-res"
    jobs_live "$work/jl/wave-2" 3
)
echo "it says this" >"$work/jl/wave-2/1/out"
jl_run
assert_eq "live: what the one at work says" "it says this" "$(cat "$work/jl-res/wave-2-1.live")"
assert_eq "live: not of the one that waits" no "$([ -e "$work/jl-res/wave-2-2.live" ] && echo yes || echo no)"
assert_eq "live: the one at work, its step" "wave-2-1|h1|run|upgrading packages" "$(sed -n 1p "$work/jl-res/live" | cut -f 1-4 | tr '\t' '|')"
assert_eq "live: how long it has been at it" yes "$(awk -F '\t' 'NR == 1 { print ($5 >= 75 && $5 <= 80 ? "yes" : "no: " $5) }' "$work/jl-res/live")"
assert_eq "live: the one that waits" "wave-2-2|h2|wait||0" "$(sed -n 2p "$work/jl-res/live" | tr '\t' '|')"
assert_eq "live: not the one that ended" 2 "$(grep -c . "$work/jl-res/live")"

# What a host says is there to look at while it is at work, on any awk:
# this one says a line and goes on when that was seen (or after 30 s)
cat >"$work/live-run" <<STUB
#!/bin/sh
echo "Upgrading the first package"
_i=0

while [ ! -e "$work/live-seen" ] && [ "\$_i" -lt 30 ]; do
    sleep 1
    _i=\$((_i + 1))
done

echo "Result: OK"
STUB
chmod +x "$work/live-run"
rm -rf "$work/live-seen" "$work/p-live"
DEPLOY_RUN_CMD="$work/live-run" DEPLOY_RESULTS="$work/p-live" deploy_par --run --no-check pa pc >"$work/p-live.out" 2>&1 &
live_pid=$!
live_got=no
live_i=0

while kill -0 "$live_pid" 2>/dev/null && [ "$live_i" -lt 250 ]; do

    if cat "$work/p-live/"*.live 2>/dev/null | grep -q "Upgrading the first package"; then
        live_got=yes
        break
    fi

    sleep 0.1
    live_i=$((live_i + 1))
done

: >"$work/live-seen"
wait "$live_pid"
assert_eq "live: a line is there while the host is at work" yes "$live_got"
assert_eq "live: over, all it said is kept, nothing to follow" "2 0" \
    "$(cat "$work/p-live/"*.out | grep -c 'Upgrading the first package') $(find "$work/p-live" -name '*.live' | grep -c .)"

DEPLOY_CHECK_CMD="$work/check-warn" DEPLOY_RESULTS="$work/p-warn" deploy_par pa pc >/dev/null
assert_eq "results: a warning is one" "pa 1|pc 1" "$(cut -f 2,3 "$work/p-warn/hosts" | tr '\t' ' ' | sort | paste -s -d '|' -)"
assert_contains "results: with what was found, to open" "$(cat "$work/p-warn/$(awk -F '\t' '$2 == "pa" { print $1 }' "$work/p-warn/hosts")")" "[warn] the clock is off"

# The overview's list of them: the failed one first, opened with Right
# shellcheck disable=SC2317,SC2329
cres() {
    printf '%s\n' "$1" | tr ' ' '\n' >"$work/cres.keys"
    : >"$work/cres.rows"
    (
        eval "$(sed -n '/^center_results() {/,/^}/p; /^center_results_rows() {/,/^}/p; /^center_results_host() {/,/^}/p' "$top/tools/deploy.sh")"
        stage=$work
        TERM_ROWS=${CRES_ROWS:-30}
        TERM_COLS=60
        M_WARN=W
        M_GOOD=G
        M_BAD=B
        mkdir -p "$work/cres-runs"
        rm -rf "$work/cres-runs/r1.d"
        cp -R "$work/p-results" "$work/cres-runs/r1.d"
        rm -f "$work/cres-runs/r1.d/"*.live

        # CRES_LIVE: the run goes on, with these two files of it
        if [ -n "${CRES_LIVE:-}" ]; then
            cp "$work/cres.live" "$work/cres-runs/r1.d/live"
            cp "$work/cres.todo" "$work/cres-runs/r1.d/todo"
            cp "$work/cres.says" "$work/cres-runs/r1.d/wave-1-7.live"
        fi

        echo "deploy.sh pa pb pc" >"$work/cres-runs/r1.cmd"
        center_runs_dir() { echo "$work/cres-runs"; }
        # It goes on until the key "over" was read
        center_run_alive() { [ -n "${CRES_LIVE:-}" ] && [ ! -e "$work/cres.over" ]; }
        center_run_stop() { echo "stopped $1" >>"$work/cres.did"; : >"$work/cres.over"; }
        center_run_output() { echo "output $1" >>"$work/cres.did"; }
        ui_invalidate() { echo "drawn anew" >>"$work/cres.all"; }
        ui_modal_confirm() { echo "asked: $1" >>"$work/cres.did"; }
        ui_term_raw() { :; }
        ui_measure() { :; }
        ui_rows_reset() { : >"$work/cres.rows"; }
        ui_row_set() { printf '%s\n' "$2" >>"$work/cres.rows"; }
        ui_flush() {
            cp "$work/cres.rows" "$work/cres.screen"
            { echo "== $1"; cat "$work/cres.rows"; } >>"$work/cres.all"
        }
        clip_copy() { cp "$1" "$work/cres.clip"; clip_how=stub; }
        tui_key() {
            _tk_k=$(head -n 1 "$work/cres.keys")
            sed 1d "$work/cres.keys" >"$work/cres.keys.new"
            mv "$work/cres.keys.new" "$work/cres.keys"

            # "over": the run ends now, and a second passes
            if [ "$_tk_k" = over ]; then
                : >"$work/cres.over"
                _tk_k=tick
            elif [ "$_tk_k" = more ]; then
                # The host at work says one more line, and a second passes
                echo "one more line" >>"$work/cres-runs/r1.d/wave-1-7.live"
                _tk_k=tick
            fi

            printf '%s\n' "$_tk_k"
        }
        rm -f "$work/cres.over" "$work/cres.did" "$work/cres.all"
        center_results r1
        echo "over=${cr_over:-}" >>"$work/cres.screen"
    ) >/dev/null 2>&1
    cat "$work/cres.screen"
}
cout=$(cres q)
assert_eq "results list: drawn anew, whatever was on the terminal" "drawn anew" "$(sed -n 1p "$work/cres.all")"
assert_contains "results list: how many of which" "$cout" "3 host(s): 1 failed, 0 with warnings, 2 fine"
assert_contains "results list: the failed one first, with the cursor" "$(printf '%s\n' "$cout" | sed -n 2p)" "B>+ pb  FAILED (no tunnel): "
assert_contains "results list: a fine one, nothing to open" "$cout" "G   pa  done"
assert_not_contains "results list: closed at first" "$cout" "       deploy.sh: cannot open the tunnel"
assert_contains "results list: opened with Right" "$(cres 'right q')" "       deploy.sh: cannot open the tunnel"
assert_contains "results list: the marker of an open one" "$(cres 'right q')" "B>- pb  FAILED (no tunnel): "
assert_not_contains "results list: closed with Left" "$(cres 'right left q')" "       deploy.sh: cannot open the tunnel"
assert_contains "results list: * opens all that have something" "$(cres 'down * q')" "       deploy.sh: cannot open the tunnel"
assert_contains "results list: nothing to open on a fine one" "$(cres 'down right q')" "nothing more to say about this one"
assert_contains "results list: left, not ended" "$(cres q)" "over=0"
# While the run goes on: the ones at work with their step and how long,
# the ones that wait (also those of a wave to come), between the ones
# with something wrong and the fine ones
printf 'wave-1-7\tpd\trun\trebooting, gone for 0:15\t221\nwave-1-8\tpe\twait\t\t0\n' >"$work/cres.live"
printf 'pf\t2\n' >"$work/cres.todo"
printf '\033[32m==>\033[0m pd (root@pd)\r\n  [ 10%%] one\r  [ 99%%] Setting up sudo\n  [warn] a warning\n' >"$work/cres.says"
cout=$(CRES_LIVE=1 cres q)
assert_contains "run list: how many of which" "$cout" "6 host(s): 1 at work, 2 waiting, 1 failed, 0 with warnings, 2 fine"
assert_contains "run list: the failed one first" "$(printf '%s\n' "$cout" | sed -n 2p)" "B>+ pb  FAILED (no tunnel): "
assert_contains "run list: the one at work, its step and its time" "$(printf '%s\n' "$cout" | sed -n 3p)" "pd  rebooting, gone for 0:15  3:41"
assert_contains "run list: the one that waits" "$(printf '%s\n' "$cout" | sed -n 4p)" "pe  waits"
assert_contains "run list: the one of a wave to come" "$(printf '%s\n' "$cout" | sed -n 5p)" "pf  waits for wave 2"
assert_contains "run list: the fine ones last" "$(printf '%s\n' "$cout" | sed -n 6p)" "G   pa  done"
# One host of it: what it says as it comes, and on to the next and the one
# before with the arrows, in the order of the list
CRES_LIVE=1 cres 'down enter esc q' >/dev/null
cout=$(cat "$work/cres.all")
assert_contains "run host: Enter on one at work shows its output" "$cout" "== Output of pd"
assert_contains "run host: which of how many, and its step" "$cout" "pd (2 of 6)  rebooting, gone for 0:15  3:41"
assert_contains "run host: without colours" "$cout" "
==> pd (root@pd)
"
assert_contains "run host: a line written over is its last state" "$cout" "
  [ 99%] Setting up sudo
"
assert_contains "run host: a warning in its colour" "$cout" "W  [warn] a warning"
assert_contains "run host: back in the list, the cursor on it" "$(tail -n 7 "$work/cres.all")" ">  pd  "
CRES_LIVE=1 cres 'down l more esc q' >/dev/null
assert_contains "run host: a line more a second later" "$(cat "$work/cres.all")" "one more line"
CRES_LIVE=1 cres 'down l right right esc q' >/dev/null
assert_eq "run host: Right goes on" "pd pe pf" "$(sed -n 's/^== Output of //p' "$work/cres.all" | paste -s -d ' ' -)"
assert_contains "run host: one that waits" "$(cat "$work/cres.all")" "It waits for its turn. What it says comes here when it starts."
assert_contains "run host: the cursor goes along" "$(tail -n 7 "$work/cres.all")" ">  pf  "
CRES_LIVE=1 cres 'l left left esc q' >/dev/null
assert_eq "run host: Left from the first is the last" "pb pc pa" "$(sed -n 's/^== Output of //p' "$work/cres.all" | paste -s -d ' ' -)"
assert_contains "run host: one that ended, all it said" "$(cat "$work/cres.all")" "B""pb (1 of 6)  FAILED (no tunnel)"
CRES_LIVE=1 cres 'down l over tick esc tick q' >/dev/null
assert_contains "run host: a run that ends while one is watched" "$(cat "$work/cres.screen")" "over=1"
cres 'l c esc q' >/dev/null
assert_contains "run host: of a run that is over" "$(cat "$work/cres.all")" "== Output of pb"
assert_contains "run host: copied" "$(cat "$work/cres.clip")" "cannot open the tunnel"

# More than a page: the end of it, Up stands still while more comes, End
# follows again; a line too long goes on in the next row
cp "$work/cres.says" "$work/cres.says.keep"
awk 'BEGIN { for (i = 1; i <= 30; i++) print "line " i; for (i = 0; i < 70; i++) printf "x"; print "END" }' >"$work/cres.says"
CRES_ROWS=17 CRES_LIVE=1 cres 'down l up more more end esc q' >/dev/null
assert_eq "run host: follows, stands still, follows" "23-32 of 32, following|22-31 of 32, stands still (End follows again)|22-31 of 33, stands still (End follows again)|22-31 of 34, stands still (End follows again)|25-34 of 34, following" \
    "$(sed -n 's/^lines //p' "$work/cres.all" | paste -s -d '|' -)"
assert_contains "run host: a long line goes on" "$(cat "$work/cres.all")" "
xxxxxxxxxxxxxxxxEND
"
mv "$work/cres.says.keep" "$work/cres.says"
assert_contains "run list: a second passes, it is still there" "$(CRES_LIVE=1 cres 'tick tick q')" "1 at work, 2 waiting"
CRES_LIVE=1 cres 'o q' >/dev/null
assert_eq "run list: o shows what the run writes" "output r1" "$(cat "$work/cres.did")"
# Aborted from the list, asked once more; the run is over then, which the
# list says to who called it (the reboots it left are asked about)
cout=$(CRES_LIVE=1 cres 'a q')
assert_eq "run list: a asks, then stops the run" "asked: Abort the run|stopped r1" "$(paste -s -d '|' "$work/cres.did")"
assert_contains "run list: an aborted run is over" "$cout" "over=1"
assert_contains "run list: a run that ends while it is shown" "$(CRES_LIVE=1 cres 'over q')" "over=1"
# Over: not aborted any more, and no output as it comes
assert_contains "results list: a is for a run that goes on" "$(cres 'a q')" "the run is over"
assert_eq "results list: nothing was stopped" no "$([ -e "$work/cres.did" ] && echo yes || echo no)"
# Shift with Up or Down: ten at once, to the ends and no further
assert_contains "results list: Shift+Down goes ten on, to the last" "$(cres 'down10 q' | sed -n 4p)" ">  pc"
assert_contains "results list: Shift+Up back to the first" "$(cres 'down10 up10 q' | sed -n 2p)" ">+ pb"
# tseq BYTES - the name of the key with these bytes after ESC, and what is
# left of them
tseq() (
    eval "$(sed -n '/^tui_seq() {/,/^}/p' "$top/tools/deploy.sh")"
    _tk_rest=$1
    _tk_name=""
    tui_seq
    echo "$_tk_name:$_tk_rest"
)
assert_eq "keys: Shift+Up" "up10:" "$(tseq "5b 31 3b 32 41")"
assert_eq "keys: Shift+Down, a key after it" "down10:71" "$(tseq "5b 31 3b 32 42 71")"
assert_eq "keys: Shift+Up in rxvt" "up10:" "$(tseq "5b 61")"
assert_eq "keys: Up is Up" "up:" "$(tseq "5b 41")"
assert_eq "keys: Ctrl+Up is none of them" "other:" "$(tseq "5b 31 3b 35 41")"
# A run that ends while its list is shown, with a reboot it left: asked
# about, and what the hosts answered stays until Enter. After n nothing
# was answered and the list comes at once
crl() (
    eval "$(sed -n '/^center_run_list() {/,/^}/p' "$top/tools/deploy.sh")"
    stage=$work
    # shellcheck disable=SC2034
    E=""
    rm -rf "$work/crl"
    mkdir -p "$work/crl"
    echo "pa 1" >"$work/crl/r1.reboots"
    # shellcheck disable=SC2317,SC2329
    center_runs_dir() { echo "$work/crl"; }
    # shellcheck disable=SC2317,SC2329
    center_run_alive() { return 1; }
    # shellcheck disable=SC2317,SC2329
    center_results() {
        printf 'list '
        cr_over=1

        if [ -e "$work/crl/second" ]; then
            cr_over=0
        fi

        : >"$work/crl/second"
    }
    # shellcheck disable=SC2317,SC2329
    ui_term_restore() { :; }
    # shellcheck disable=SC2317,SC2329
    ui_term_raw() { :; }
    # shellcheck disable=SC2317,SC2329
    ui_invalidate() { :; }
    # shellcheck disable=SC2317,SC2329
    center_load() { :; }
    eval "center_reboot_ask() { printf 'asked '; return $1; }"
    printf 'x\nleft\n' >"$work/crl/keys"
    exec 4<"$work/crl/keys"
    center_run_list r1 2>"$work/crl/err"
    read -r crl_rest <&4
    echo "next key line: $crl_rest"
)
assert_eq "run list: a reboot answered, read before the list" "list asked list next key line: left" "$(crl 0)"
assert_contains "run list: a reboot answered, says so" "$(cat "$work/crl/err")" "Enter shows the hosts one by one"
assert_eq "run list: a reboot left to wait, the list at once" "list asked list next key line: x" "$(crl 1)"
# The question is written over itself every second: one line, however many
# hosts there are
cra() (
    eval "$(sed -n '/^center_reboot_ask() {/,/^}/p' "$top/tools/deploy.sh")"
    stage=$work
    # shellcheck disable=SC2034
    E="" ui_saved="" TERM_COLS=$1
    shift
    cra_at=$(($(date +%s) + 299))

    for cra_h in "$@"; do
        echo "$cra_h $cra_at"
    done >"$work/c.reboots"

    # shellcheck disable=SC2317,SC2329
    stty() { :; }
    # shellcheck disable=SC2317,SC2329
    tui_key() { echo n; }
    exec 4</dev/null
    center_reboot_ask 2>&1
)
assert_contains "reboot question: the hosts by name" "$(cra 200 pa pb)" "Reboot scheduled: pa in 4m 5"
assert_contains "reboot question: too many for a line" "$(cra 104 host-one host-two host-three)" "Reboot: host-one in 4m 5"
assert_contains "reboot question: far too many for a line" "$(cra 72 host-one host-two host-three)" "Reboot: 3 hosts, the first in 4m 5"
# cra_fits COLS HOST... - the question is shorter than the line
cra_fits() {
    cra "$@" | tr '\r' '\n' | sed 's/^\[K//' | awk -v w="$1" 'length($0) > w { bad = 1 } END { print (bad ? "no" : "yes") }'
}
assert_eq "reboot question: fits the line" "yes yes yes" \
    "$(cra_fits 104 host-one host-two host-three) $(cra_fits 72 host-one host-two host-three) $(cra_fits 80 host-one)"
# The lines as they are put in order: each kind, with its text
eval "$(sed -n '/^center_results_rows() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/crr"
printf 'deploy-jobs-1\tzz\t0\tdone\ndeploy-jobs-2\taa\t0\tdone\ndeploy-jobs-3\tmm\t1\tdone, check: 1 warning\n' >"$work/crr/hosts"
printf 'deploy-jobs-3\tmm\trun\tchecking\t5\ndeploy-jobs-4\tbb\trun\t\t62\n' >"$work/crr/live"
rm -f "$work/crr/todo"
# shellcheck disable=SC2317,SC2329
crr() (
    stage=$work
    center_results_rows "$work/crr" "$1"
)
assert_eq "rows: over, by how they went and by name" "mm:1:end aa:0:end zz:0:end" \
    "$(crr 0 | awk -F '\t' '{ printf "%s%s:%s:%s", (NR > 1 ? " " : ""), $2, $3, $5 }')"
assert_eq "rows: going on, one that ended since is there once" "mm:end bb:run aa:end zz:end" \
    "$(crr 1 | awk -F '\t' '{ printf "%s%s:%s", (NR > 1 ? " " : ""), $2, $5 }')"
assert_eq "rows: at work without a step yet" "at work  1:02" "$(crr 1 | awk -F '\t' '$2 == "bb" { print $4 }')"

# A run is going on there and holds the lock: not checked, and no failure
cat >"$work/check-held" <<'STUB'
#!/bin/sh
echo '2026-12-28 14:03:01 [WARN] another autoupgrade run holds /run/autoupgrade.lock'
exit 2
STUB
chmod +x "$work/check-held"
dout=$(DEPLOY_CHECK_CMD="$work/check-held" DEPLOY_RESULTS="$work/p-held" deploy_par pa pc)
assert_contains "check while a run is going on" "$dout" "done, reinstalled, not checked, a run is going on there"
assert_not_contains "check while a run is going on: nothing claimed" "$dout" "no problems found"
assert_not_contains "check while a run is going on: no failure" "$dout" "did not finish"
assert_eq "check while a run is going on: a warning" "1 1" "$(awk -F '\t' '{ printf "%s%s", (NR > 1 ? " " : ""), $3 }' "$work/p-held/hosts")"
# A check that finds something: the host's line, its items and the log
cat >"$work/check-stub" <<'STUB'
#!/bin/sh
echo 'Pre-flight'
echo '  [FAIL] package manager problems:'
echo '         apt-get check failed:'
echo '         E: Could not get lock /var/lib/dpkg/lock-frontend'
echo '  [ok]   all fine here'
echo 'Result: 1 failure(s), 0 warning(s). Log: /var/log/autoupgrade/x.log'
STUB
chmod +x "$work/check-stub"
dout=$(DEPLOY_CHECK_CMD="$work/check-stub" deploy_par pc)
dout=$(DEPLOY_CHECK_CMD="$work/check-stub" deploy_par pa pc)
assert_contains "parallel check problem line" "$dout" "  pa                   done, reinstalled, check: 1 failure(s), 0 warning(s)"
assert_contains "parallel check problem item" "$dout" "    [FAIL] package manager problems:"
assert_contains "parallel check problem detail" "$dout" "           E: Could not get lock /var/lib/dpkg/lock-frontend"
assert_not_contains "parallel check problem no ok items" "$dout" "all fine here"
assert_not_contains "parallel check problem log once" "$dout" "    log on the host: /var/log/autoupgrade/x.log"
assert_contains "parallel check problem summary" "$dout" "  pa: 1 failure(s), 0 warning(s), log on the host: /var/log/autoupgrade/x.log"
assert_eq "parallel check problem items after all hosts" "" "$(printf '%s\n' "$dout" | sed -n '/^Check found problems on:/q; /\[FAIL\]/p')"
assert_eq "parallel check problem items under their host" "pa: [FAIL] pc: [FAIL]" "$(printf '%s\n' "$dout" | sed "s/$(printf '\033')\\[[0-9;]*m//g" |
    sed -n '/^Check found problems on:/,$p' | awk '/^  p[ac]: / || /^    \[FAIL\]/ { printf "%s ", $1 }' | sed 's/ $//')"
assert_not_contains "parallel check problem no whole output" "$dout" "on the host: 0."

assert_contains "parallel check log hint" "$dout" "A host's latest log: tools/deploy.sh --log NAME"

# A name not in the hosts file: a note, with the names one typo away
dout=$(deploy_par --status st001.valitron.net pa 2>&1)
assert_contains "unknown host note" "$dout" "note: st001.valitron.net is not in"
assert_not_contains "known host no note" "$dout" "note: pa "
printf 'st101.valitron.net root@10.0.0.9\n' >>"$work/p-hosts.conf"
assert_contains "unknown host like" "$(deploy_par --status st001.valitron.net 2>&1)" "used as the ssh address as it is (in the file: st101.valitron.net)"
sed -i '/^st101/d' "$work/p-hosts.conf"
assert_not_contains "address no note" "$(deploy_par --status root@10.0.0.9 2>&1)" "note:"

# --log: the latest run log, the Nth, by name, a full path, the list
rm -rf "$hroot/var/log/autoupgrade"
mkdir -p "$hroot/var/log/autoupgrade" "$hroot/etc/xen"
echo "older run" >"$hroot/var/log/autoupgrade/20261123-031500-11.log"
echo "newest run" >"$hroot/var/log/autoupgrade/20261124-031500-22.log"
echo "name = x" >"$hroot/etc/xen/x.cfg"
dout=$(deploy_par --log pa)
rc=$?
assert_rc "log exit" 0
assert_contains "log latest header" "$dout" "==> pa: $hroot/var/log/autoupgrade/20261124-031500-22.log"
assert_contains "log latest" "$dout" "newest run"
assert_not_contains "log only one" "$dout" "older run"
assert_contains "log second newest" "$(deploy_par --log=2 pa)" "older run"
assert_contains "log by name" "$(deploy_par --log=20261123-031500-11.log pa)" "older run"
assert_contains "log full path" "$(deploy_par --log=/etc/xen/x.cfg pa)" "name = x"
assert_eq "log listing: the files as data" "#logs $hroot/var/log/autoupgrade" "$(deploy_par --log=listing pa | sed -n '1p')"
assert_contains "log listing: epoch, size, name" "$(deploy_par --log=listing pa | sed '1d; s/^[0-9]* //')" " 20261123-031500-11.log"
dout=$(deploy_par --log=list pa pb)
assert_contains "log list" "$dout" "==> pb: run logs in $hroot/var/log/autoupgrade, newest first"
assert_eq "log list newest first" "20261124-031500-22.log 20261123-031500-11.log" "$(printf '%s\n' "$dout" | sed -n '/==> pa/,/==> pb/p' | awk '/\.log$/ { printf "%s ", $NF }' | sed 's/ $//')"
dout=$(deploy_par --log=/etc/nothing pa)
rc=$?
assert_rc "log missing exit" 1
assert_contains "log missing" "$dout" "$hroot/etc/nothing: no such file"
assert_contains "log bad name" "$(deploy_par --log='a;b' pa)" "--log takes N, list"
assert_contains "log needs hosts" "$(deploy_par --log)" "--log needs the hosts by name"

# deploy.conf: the defaults of -j and --timeout; the options win
printf '# mine\nJOBS="3"\nTIMEOUT=45\n' >"$work/dc.conf"
assert_contains "deploy.conf read" "$(DEPLOY_CONF="$work/dc.conf" deploy_par --refresh pa)" "3 at a time (at most 45s each)"
assert_contains "options win over deploy.conf" "$(DEPLOY_CONF="$work/dc.conf" deploy_par -j 2 --timeout 20 --refresh pa)" "2 at a time (at most 20s each)"

# --log=follow: the newest log as it grows, until the run says it finished
(
    sleep 2
    echo "a later line" >>"$hroot/var/log/autoupgrade/20261124-031500-22.log"
    sleep 1
    echo "run finished: OK" >>"$hroot/var/log/autoupgrade/20261124-031500-22.log"
) &
dout=$(deploy_par --log=follow pa)
wait
assert_contains "log follow header" "$dout" "20261124-031500-22.log (live, until the run ends"
assert_contains "log follow from the start" "$dout" "newest run"
assert_contains "log follow later lines" "$dout" "a later line"
assert_contains "log follow end" "$dout" "==> pa: the run has ended"
rm -rf "$hroot/var/log/autoupgrade"

# -v: every output, and the summary
dout=$(deploy_par --all --no-check -v)
rc=$?
assert_rc "parallel deploy exit" 0
assert_contains "parallel deploy summary" "$dout" "Summary:"
assert_eq "parallel deploy all done" 3 "$(printf '%s\n' "$dout" | sed -n '/^Summary:/,$p' | grep -c ' done$')"
assert_eq "parallel deploy output kept together" ok "$(printf '%s\n' "$dout" | awk '
    /^==> p[abc] \(/ { if (cur != "") bad = 1; cur = $2; next }
    /^==> p[abc]: / { if ($2 != cur ":") bad = 1; cur = ""; next }
    END { print (bad ? "mixed" : "ok") }')"
assert_contains "parallel deploy batch mode" "$(cat "$work/ssh.log")" "-o BatchMode=yes"
assert_eq "parallel deploy status cache" "pa ok pb ok pc ok" \
    "$(sort "$pstatus" | awk -F '\t' '{ printf "%s%s %s", s, $1, $3; s = " " }')"
assert_eq "parallel deploy cached version" "$pbuild" "$(awk -F '\t' '$1 == "pc" { print $4 }' "$pstatus")"
assert_contains "parallel deploy cached info" "$(awk -F '\t' '$1 == "pc" { print $7 }' "$pstatus")" "next="
assert_not_contains "deploy info line hidden" "$dout" "#info"

# --status: from the cache, coloured, not asking the hosts
rm -f "$work/ssh.log"
dout=$(DEPLOY_COLOR=always deploy_par --status)
assert_contains "status green" "$(printf '%s\n' "$dout" | grep '^pa ')" "${esc}[32m$pbuild"
assert_contains "status note" "$dout" "Cached state, not asked now ($pstatus)"
assert_eq "status asks nobody" no "$([ -s "$work/ssh.log" ] && echo yes || echo no)"

# The schedule each host reported, in its own time zone
assert_contains "status schedule header" "$dout" "DAILY RUN (HOST TIME)"
assert_contains "status schedule cached" "$(awk -F '\t' '$1 == "pc" { print $6 }' "$pstatus")" "daily 03:15"
assert_contains "status schedule shown" "$(printf '%s\n' "$dout" | grep '^pc ')" "daily 03:15"

# The schedule script: timer (with its random delay), crontab, none
eval "$(sed -n '/^remote_sched_script() {/,/^}/p' "$top/tools/deploy.sh")"
sroot="$work/sched-root"
rm -rf "$sroot"
mkdir -p "$sroot/etc/systemd/system/timers.target.wants" "$sroot/etc/crontabs"
sched_of() {
    (
        ROOT=$sroot
        TZ=UTC
        export TZ
        eval "$(remote_sched_script)"
    )
}
assert_eq "sched none" "#sched none" "$(sched_of)"
printf '0 5 * * * run-parts\n15 4 * * 0 /usr/local/sbin/autoupgrade\n' >"$sroot/etc/crontabs/root"
assert_eq "sched cron weekday" "#sched Sun 04:15 UTC" "$(sched_of)"
printf '# 15 3 * * * /usr/local/sbin/autoupgrade\n' >"$sroot/etc/crontabs/root"
assert_eq "sched cron commented" "#sched none" "$(sched_of)"
printf '[Timer]\nOnCalendar=*-*-* 03:15:00\nRandomizedDelaySec=30min\n' >"$sroot/etc/systemd/system/autoupgrade.timer"
assert_eq "sched timer disabled" "#sched none" "$(sched_of)"
ln -s ../autoupgrade.timer "$sroot/etc/systemd/system/timers.target.wants/autoupgrade.timer"
assert_eq "sched timer" "#sched daily 03:15 UTC ~30min" "$(sched_of)"
rm -rf "$sroot"

# The info script: next run from the schedule, boot, autoupgrade's notes,
# the package database's time, a dom0's guests
eval "$(sed -n '/^remote_info_script() {/,/^}/p; /^remote_own_zfs_script() {/,/^}/p; /^remote_disks_script() {/,/^}/p' "$top/tools/deploy.sh")"
iroot="$work/info-root"
rm -rf "$iroot"
mkdir -p "$iroot/proc" "$iroot/var/lib/autoupgrade/state" "$iroot/lib/apk/db" "$work/infobin"
printf 'cpu 1 2 3\nbtime 1764000000\n' >"$iroot/proc/stat"
printf '1764100000 REBOOT PENDING\n' >"$iroot/var/lib/autoupgrade/state/last_run"
printf '1764099000 6\n' >"$iroot/var/lib/autoupgrade/state/last_upgrade"
echo 'x' >"$iroot/var/lib/autoupgrade/state/pending_reboot"
: >"$iroot/lib/apk/db/installed"
touch -d '@1764098000' "$iroot/lib/apk/db/installed"
printf '#!/bin/sh\nprintf "Name ID\\nDomain-0 0\\nweb 1\\ndb 2\\n"\n' >"$work/infobin/xl"
chmod +x "$work/infobin/xl"
info_of() {
    (
        ROOT=$iroot
        TZ=UTC
        PATH="$work/infobin:$AU_FIXTURES/bin/tools/sudo-stub:$PATH"
        export TZ
        sched=$1
        xen=$2
        eval "$(remote_info_script)"
    )
}
iout=$(info_of "daily 03:15 UTC" dom0)
assert_contains "info boot" "$iout" " boot=1764000000 "
assert_contains "info last run" "$iout" " run=1764100000:REBOOT_PENDING "
assert_contains "info last upgrade" "$iout" " upg=1764099000:6 "
assert_contains "info packages" "$iout" " pkgs=1764098000 "
assert_contains "info pending" "$iout" " pending=1 "
mkdir -p "$iroot/proc/sys/kernel/random"
echo boot-now >"$iroot/proc/sys/kernel/random/boot_id"
echo boot-now >"$iroot/var/lib/autoupgrade/state/pending_reboot_boot_id"
assert_contains "info pending in this boot" "$(info_of none domU)" " pending=1 "
echo boot-before >"$iroot/var/lib/autoupgrade/state/pending_reboot_boot_id"
assert_contains "info pending done by a reboot" "$(info_of none domU)" " pending=0 "
assert_contains "info domus" "$iout" " domus=web,db"
inext=$(printf '%s\n' "$iout" | tr ' ' '\n' | sed -n 's/^next=//p')
inow=$(date +%s)
assert_eq "info next within a day" yes "$([ "$inext" -gt "$inow" ] && [ "$inext" -le $((inow + 86400)) ] && echo yes || echo no)"
assert_eq "info next at 03:15" 11700 "$((inext % 86400))"
inext=$(info_of "Sun 04:15 UTC" domU | tr ' ' '\n' | sed -n 's/^next=//p')
assert_eq "info next on a Sunday" "Sun 04:15" "$(TZ=UTC date -d "@$inext" '+%a %H:%M' 2>/dev/null || echo "Sun 04:15")"
assert_contains "info no schedule" "$(info_of none domU)" "#info next=- "
assert_contains "info no guests" "$(info_of none domU)" " domus=-"
assert_contains "info no reboot waits" "$(info_of none domU)" " rsched=0 rat=- "
# A dom0 says which guest uses which driver domain, from xenstore: the
# disks' domains first, one that only serves its network marked ~
cat >"$work/infobin/xenstore-ls" <<'XS'
#!/bin/sh
cat <<'OUT'
/local/domain/0/name = "Domain-0"
/local/domain/1/name = "nvmehost"
/local/domain/2/name = "zfshost"
/local/domain/2/device/vbd/51712/backend-id = "1"
/local/domain/2/device/vbd/51712/state = "4"
/local/domain/3/name = "netdriver"
/local/domain/3/device/vbd/51712/backend-id = "2"
/local/domain/5/name = "app"
/local/domain/5/device/vif/0/backend-id = "3"
/local/domain/5/device/vbd/51712/backend-id = "2"
/local/domain/5/device/vbd/51728/backend-id = "2"
/local/domain/6/name = "plain"
/local/domain/6/device/vbd/51712/backend-id = "0"
/local/domain/6/device/vif/0/backend-id = "0"
OUT
XS
chmod +x "$work/infobin/xenstore-ls"
assert_contains "info deps" "$(info_of none dom0)" " deps=zfshost:nvmehost,netdriver:zfshost,app:zfshost+~netdriver"
assert_contains "info deps only on a dom0" "$(info_of none domU)" " deps=-"
rm -f "$work/infobin/xenstore-ls"
assert_contains "info no deps" "$(info_of none dom0)" " deps=-"
# The guests a dom0 could not start again after a driver domain's reboot
printf 'app\nweb\n' >"$iroot/var/lib/autoupgrade/state/xen_waiting"
assert_contains "info waiting guests" "$(info_of none dom0)" " waiting=app,web"
assert_contains "info waiting only on a dom0" "$(info_of none domU)" " waiting=-"
rm -f "$iroot/var/lib/autoupgrade/state/xen_waiting"
assert_contains "info nothing waits" "$(info_of none dom0)" " waiting=-"
# The arrays and pools in the "#info" line: found by the code of the build
printf 'Personalities : [raid1]\nmd1 : active raid1 sdb2[1](F) sda2[0]\n      9 blocks super 1.2 [2/1] [U_]\n\n' >"$iroot/proc/mdstat"
mkdir -p "$iroot/dev"
: >"$iroot/dev/md1"
assert_contains "info: a broken array" "$(info_of none none)" " disks=2:md1~(raid1):~degraded;~1~of~2~disks;~failed:~sdb2 "
printf 'Personalities : [raid1]\nmd1 : active raid1 sdb2[1] sda2[0]\n      9 blocks super 1.2 [2/2] [UU]\n\n' >"$iroot/proc/mdstat"
assert_contains "info: an array in order" "$(info_of none none)" " disks=ok "
rm -f "$iroot/proc/mdstat" "$iroot/dev/md1"
assert_contains "info: no array and no pool" "$(info_of none none)" " disks=- "
# Snapshots: the setting, the datasets of its own, the ones autoupgrade has
cp "$iroot/proc/mounts" "$work/imounts.keep" 2>/dev/null || true
printf 'zpool/ROOT/root-a / zfs rw 0 0\nzpool/var /var zfs rw 0 0\nzpool/home /home zfs rw 0 0\n' >"$iroot/proc/mounts"
# shellcheck disable=SC2016
printf '#!/bin/sh\nexit "${ZFS_RC:-0}"\n' >"$work/infobin/zfs"
chmod +x "$work/infobin/zfs"
iout=$(info_of none none)
assert_contains "info: / on its own ZFS is found" "$iout" " snapown=2 "
assert_contains "info: and said to be found" "$iout" " snapauto=1 "
export ZFS_RC=1
assert_contains "info: a container has no ZFS of its own" "$(info_of none none)" " snapown=0 "
unset ZFS_RC
rm -f "$work/infobin/zfs" "$iroot/proc/mounts"

if [ -f "$work/imounts.keep" ]; then
    mv "$work/imounts.keep" "$iroot/proc/mounts"
fi

# The guests that do not run though there is a configuration: "!" for one
# that is to start with the host
mkdir -p "$iroot/etc/xen/auto"
printf 'name = "web"\n' >"$iroot/etc/xen/auto/web.cfg"
printf 'name = "mail"\n' >"$iroot/etc/xen/auto/mail"
printf '  name="mail"\n' >"$iroot/etc/xen/mail.cfg"
printf "name = 'byhand'\n" >"$iroot/etc/xen/byhand.cfg"
assert_contains "info: guests of a dom0 that do not run" "$(info_of none dom0)" " offs=!mail,byhand "
rm -rf "$iroot/etc/xen"
assert_contains "info: no snapshot setting, none here" "$(info_of none none)" " snap=- snapown=0 snaps=-"
mkdir -p "$iroot/etc/autoupgrade"
cp "$iroot/etc/autoupgrade/autoupgrade.conf" "$work/iconf.keep" 2>/dev/null || true
printf 'MAIL_TO=""\nSNAPSHOT="release"\nSNAPSHOT_DATASETS="rpool/ROOT rpool/var"\nSNAPSHOT_KEEP=3\n' >"$iroot/etc/autoupgrade/autoupgrade.conf"
printf 'rpool/ROOT@autoupgrade-20261130-120000\nrpool/var@autoupgrade-20261130-120000\n' >"$iroot/var/lib/autoupgrade/state/snapshots"
assert_contains "info: the snapshot setting and what is here" "$(info_of none none)" \
    " snap=release snapown=2 snaps=rpool/ROOT@autoupgrade-20261130-120000,rpool/var@autoupgrade-20261130-120000"
rm -f "$iroot/var/lib/autoupgrade/state/snapshots" "$iroot/etc/autoupgrade/autoupgrade.conf"
if [ -f "$work/iconf.keep" ]; then
    cp "$work/iconf.keep" "$iroot/etc/autoupgrade/autoupgrade.conf"
fi
# Xen: the hypervisor as it is seen, on a dom0 what its loader unpacks
# itself, on a guest what a deploy told it about its dom0
assert_contains "info of a dom0 without libxenguest" "$(info_of none dom0)" " xhv=- xload=? xtold=-"
assert_contains "info of a host without Xen" "$(info_of none none)" " xhv=- xload=- xtold=-"
mkdir -p "$iroot/usr/lib/x86_64-linux-gnu" "$iroot/sys/hypervisor/version" "$iroot/sys/hypervisor/compilation" "$iroot/sys/hypervisor/properties" "$iroot/etc/autoupgrade"
printf 'ELF\0libz.so.1\0liblzma.so.5\0libzstd.so.1\0' >"$iroot/usr/lib/x86_64-linux-gnu/libxenguest.so.4.17"
echo 4 >"$iroot/sys/hypervisor/version/major"
echo 17 >"$iroot/sys/hypervisor/version/minor"
echo '.5-pre' >"$iroot/sys/hypervisor/version/extra"
echo 'Tue Oct 14 10:00:00 UTC 2026' >"$iroot/sys/hypervisor/compilation/compile_date"
echo 'git:abcdef' >"$iroot/sys/hypervisor/properties/changeset"
ihv="4.17.5_pre-$(cat "$iroot/sys/hypervisor/compilation/compile_date" "$iroot/sys/hypervisor/properties/changeset" | cksum | awk '{ print $1 }')"
assert_contains "info of a dom0: what its loader unpacks" "$(info_of none dom0)" " xhv=$ihv xload=gzip,xz,lzma,zstd xtold=-"
assert_eq "info: the hypervisor as autoupgrade names it" "$ihv" "$(AU_ROOT=$iroot xen_hv_id)"
assert_eq "info: the formats as autoupgrade names them" "gzip,xz,lzma,zstd" "$(AU_ROOT=$iroot xen_loader_formats)"
echo "dabomb gzip,zstd $ihv" >"$iroot/etc/autoupgrade/xen-dom0"
assert_contains "info of a guest: what it was told" "$(info_of none domU)" " xhv=$ihv xload=- xtold=dabomb/gzip,zstd/$ihv"
rm -rf "$iroot/usr/lib/x86_64-linux-gnu" "$iroot/sys/hypervisor" "$iroot/etc/autoupgrade/xen-dom0"
# A reboot that waits in autoupgrade's own script: when it comes
mkdir -p "$iroot/run/autoupgrade"
echo "$$" >"$iroot/run/autoupgrade/reboot.pid"
printf '#!/bin/sh\nsleep 120\nsync\nreboot\n' >"$iroot/run/autoupgrade/autoupgrade-reboot"
touch -d '@1764100000' "$iroot/run/autoupgrade/autoupgrade-reboot"
assert_contains "info reboot at" "$(info_of none domU)" " rsched=1 rat=1764100120 "
rm -rf "$iroot/run/autoupgrade"
# The release: Alpine's whole number, Debian's point release
mkdir -p "$iroot/etc"
mkdir -p "$iroot/etc"
echo 3.23.2 >"$iroot/etc/alpine-release"
assert_contains "info alpine release" "$(os=alpine info_of none none)" " os=alpine osver=3.23.2 pve=-"
rm -f "$iroot/etc/alpine-release"
printf 'ID=debian\nVERSION_ID="13"\n' >"$iroot/etc/os-release"
echo 13.2 >"$iroot/etc/debian_version"
assert_contains "info debian release" "$(os=debian info_of none none)" " osver=13.2 "
# Proxmox VE: its version, and the VMs and containers running there
mkdir -p "$iroot/var/lib/dpkg"
printf 'Package: libc6\nVersion: 2.41\n\nPackage: pve-manager\nStatus: install ok installed\nVersion: 9.0.3\n\n' >"$iroot/var/lib/dpkg/status"
printf '#!/bin/sh\nprintf "      VMID NAME       STATUS     MEM(MB)\\n       100 win11      running    8192\\n       101 old        stopped    2048\\n"\n' >"$work/infobin/qm"
printf '#!/bin/sh\nprintf "VMID       Status     Lock         Name\\n200        running                 dns\\n201        running    backup       mail\\n202        stopped                 test\\n"\n' >"$work/infobin/pct"
chmod +x "$work/infobin/qm" "$work/infobin/pct"
iout=$(os=debian info_of none none)
assert_contains "info proxmox guests" "$iout" " domus=win11,dns,mail "
assert_contains "info proxmox guests that do not run" "$iout" " offs=old,test "
mkdir -p "$iroot/etc/pve/qemu-server" "$iroot/etc/pve/lxc"
printf 'template: 1\n' >"$iroot/etc/pve/qemu-server/101.conf"
printf 'onboot: 1\n[snap]\ntemplate: 1\n' >"$iroot/etc/pve/lxc/202.conf"
assert_contains "info proxmox: no template, and one that starts with the host" "$(os=debian info_of none none)" " offs=!test "
rm -rf "$iroot/etc/pve"
assert_contains "info proxmox version" "$iout" " pve=9.0.3"
rm -rf "$iroot" "$work/infobin/qm" "$work/infobin/pct"

# The release data of endoflife.date as a table: newest first, when its
# support ends and whether it did
mkdir -p "$work/eolstate/eol"
cat >"$work/eolstate/eol/alpine-linux.json" <<'JSON'
{
  "result": {
    "name": "alpine-linux",
    "links": {"html": "https://endoflife.date/alpine-linux"},
    "releases": [
      {
        "name": "3.24",
        "releaseDate": "2026-06-09",
        "isEol": false,
        "eolFrom": "2028-06-01",
        "latest": {"name": "3.24.4", "date": "2026-11-01"}
      },
      {"name":"3.23","isEol":false,"eolFrom":"2027-11-01","latest":{"name":"3.23.8"}},
      {"name":"3.20","isEol":true,"eolFrom":"2026-04-01","latest":{"name":"3.20.10"}}
    ]
  }
}
JSON
eval "$(sed -n '/^eol_dir() {/,/^}/p;/^eol_table() {/,/^}/p' "$top/tools/deploy.sh")"
# The web has no overview that fetches it: --export does, in the
# background, when a file of it is older than a day, one at a time
eval "$(sed -n '/^eol_products=/p;/^eol_fetch() {/,/^}/p;/^eol_fetch_bg() {/,/^}/p;/^deploy_conf_str() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/eolbg/eol" "$work/eolbin"
# shellcheck disable=SC2016
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do\n    case "$1" in -o) o=$2; shift ;; esac\n    shift\ndone\nprintf "{\\"releases\\": []}\\n" >"$o"\n' >"$work/eolbin/curl"
chmod +x "$work/eolbin/curl"
PATH="$work/eolbin:$PATH" state_dir="$work/eolbg" eol_fetch_bg
sleep 1
assert_eq "eol fetched in the background, OpenWrt too" 5 "$(find "$work/eolbg/eol" -name '*.json' | grep -c .)"
assert_eq "eol fetch: its lock gone" no "$([ -d "$work/eolbg/eol/.fetching" ] && echo yes || echo no)"
mkdir "$work/eolbg/eol/.fetching"
rm -f "$work/eolbg/eol/debian.json"
PATH="$work/eolbin:$PATH" state_dir="$work/eolbg" eol_fetch_bg
sleep 1
assert_eq "eol fetch: one at a time" no "$([ -f "$work/eolbg/eol/debian.json" ] && echo yes || echo no)"
etab=$(state_dir="$work/eolstate" eol_table)
assert_contains "eol newest" "$etab" "alpine-linux	3.24	2028-06-01	0	1"
assert_contains "eol supported" "$etab" "alpine-linux	3.23	2027-11-01	0	2"
assert_contains "eol ended" "$etab" "alpine-linux	3.20	2026-04-01	1	3"
assert_contains "eol the newest version of a release" "$etab" "alpine-linux	3.24	2028-06-01	0	1	0	3.24.4"
assert_eq "eol only releases" 3 "$(printf '%s\n' "$etab" | grep -c .)"
# Ubuntu: a long term release is current until the next one is out,
# whatever interim releases come after it
cat >"$work/eolstate/eol/ubuntu.json" <<'JSON'
{"result":{"releases":[
  {"name":"25.10","isLts":false,"isEol":false,"eolFrom":"2026-07-09"},
  {"name":"25.04","isLts":false,"isEol":true,"eolFrom":"2026-01-15"},
  {"name":"24.04","isLts":true,"isEol":false,"eolFrom":"2029-05-31"},
  {"name":"22.04","isLts":true,"isEol":false,"eolFrom":"2027-06-01"}
]}}
JSON
etab=$(state_dir="$work/eolstate" eol_table)
assert_contains "eol lts" "$etab" "ubuntu	24.04	2029-05-31	0	3	1"
assert_contains "eol interim" "$etab" "ubuntu	25.10	2026-07-09	0	1	0"
# In the overview (the export has the colour as ossev: -1 green, 3 a newer
# one is out)
mkdir -p "$work/eolstate/autoupgrade"
cp -R "$work/eolstate/eol" "$work/eolstate/autoupgrade/"
printf 'u24 root@10.1.0.1\nu22 root@10.1.0.2\nu25 root@10.1.0.3\n' >"$work/eol-hosts.conf"
for eh in u24:24.04 u22:22.04 u25:25.04; do
    printf '%s\t2026-12-04 01:00 UTC\tok\t0.9.54 (abc)\tUbuntu\tdaily 03:15 +07\tnext=- os=ubuntu osver=%s\n' "${eh%%:*}" "${eh#*:}"
done >"$work/eol-status.cache"
eexp=$(XDG_STATE_HOME="$work/eolstate" DEPLOY_HOSTS="$work/eol-hosts.conf" DEPLOY_STATUS="$work/eol-status.cache" DEPLOY_LOG="$work/t.log" \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --export 2>&1)
# eos KEY - the OS cell and its colour of that host
eos() {
    printf '%s\n' "$eexp" | awk -F '\t' -v k="$1" '$1 == "fields" { for (i = 2; i <= NF; i++) f[$i] = i } $1 == "row" && $2 == k { print $(f["os"]) "|" $(f["ossev"]) }'
}
assert_eq "eol: the newest LTS is green, though an interim one is newer" "ubu 24.04|-1" "$(eos u24)"
assert_eq "eol: an older LTS is not" "ubu 22.04|3" "$(eos u22)"
assert_eq "eol: an interim one that ended" "ubu 25.04|2" "$(eos u25)"

# Support that ends soon is no warning for the newest release: there is
# nothing to go to. OpenWrt supports that until the next one is out, also
# past the day that was planned for it
eol_soon=$(date -d "@$(($(date +%s) + 2592000))" +%Y-%m-%d)
printf '{"result":{"releases":[{"name":"25.12","isEol":true,"eolFrom":"2026-01-01"},{"name":"24.10","isEol":true,"eolFrom":"2026-09-01"}]}}' \
    >"$work/eolstate/autoupgrade/eol/openwrt.json"
printf '{"result":{"releases":[{"name":"13","isEol":false,"eolFrom":"%s"},{"name":"12","isEol":false,"eolFrom":"%s"}]}}' "$eol_soon" "$eol_soon" \
    >"$work/eolstate/autoupgrade/eol/debian.json"
printf 'o25 root@10.1.0.1\no24 root@10.1.0.2\nd13 root@10.1.0.3\nd12 root@10.1.0.4\n' >"$work/eol-hosts.conf"
for eh in o25:openwrt:25.12.7 o24:openwrt:24.10.8 d13:debian:13.2 d12:debian:12.9; do
    eh_os=${eh#*:}
    printf '%s\t2026-12-04 01:00 UTC\tok\t0.9.54 (abc)\tX\tdaily 03:15 +07\tnext=- os=%s osver=%s\n' "${eh%%:*}" "${eh_os%%:*}" "${eh##*:}"
done >"$work/eol-status.cache"
eexp=$(XDG_STATE_HOME="$work/eolstate" DEPLOY_HOSTS="$work/eol-hosts.conf" DEPLOY_STATUS="$work/eol-status.cache" DEPLOY_LOG="$work/t.log" \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --export 2>&1)
assert_eq "eol: the newest OpenWrt is supported until the next" "owrt 25.12|-1" "$(eos o25)"
assert_eq "eol: an older OpenWrt that ended" "owrt 24.10|2" "$(eos o24)"
assert_eq "eol: the newest release that ends soon" "deb 13.2|-1" "$(eos d13)"
assert_eq "eol: an older release that ends soon" "deb 12.9|1" "$(eos d12)"
# In the details, with the day that is planned
eval "$(sed -n '/^center_os_line() {/,/^}/p' "$top/tools/deploy.sh")"
eol_line=$(
    # shellcheck disable=SC2317,SC2329
    center_info_v() {
        case "$1" in
        os) echo openwrt ;;
        osver) echo 25.12.7 ;;
        *) echo - ;;
        esac
    }
    # shellcheck disable=SC2034
    stage="$work/eolstate" S_ERR="" S_OFF="" S_GOOD="" S_INFO="" _ci_dim=""
    printf 'openwrt\t25.12\t2027-02-28\t0\t1\t0\t25.12.7\n' >"$stage/c.eol"
    center_os_line
)
assert_eq "eol: OpenWrt in the details" "OpenWrt 25.12  the newest release, supported until the next one is out (planned for 2027-02-28)" "$eol_line"

# --refresh asks every host in parallel; an older program shows yellow
sed -i 's/^AU_VERSION=.*/AU_VERSION="0.0.1"/; s/^AU_GITREV=.*/AU_GITREV="abc1234"/' "$hroot/usr/local/sbin/autoupgrade"
dout=$(DEPLOY_COLOR=always deploy_par --refresh)
assert_contains "refresh asked" "$dout" "Asking 3 host(s), 8 at a time (at most 30s each)"
assert_contains "refresh reply" "$dout" "==> pb: ${esc}[33m0.0.1 (abc1234)"
assert_contains "refresh status yellow" "$(printf '%s\n' "$dout" | grep '^pc ')" "${esc}[33m0.0.1 (abc1234)"
assert_eq "refresh cached" "0.0.1 (abc1234)" "$(awk -F '\t' '$1 == "pa" { print $4 }' "$pstatus")"
assert_contains "refresh info cached" "$(awk -F '\t' '$1 == "pa" { print $7 }' "$pstatus")" " boot="

# --outdated updates the hosts with an older version, without the excluded
dout=$(deploy_par --outdated --exclude pb --no-check)
rc=$?
assert_rc "outdated exit" 0
assert_contains "outdated chosen" "$dout" "Outdated: pa pc"
assert_not_contains "outdated excluded" "$dout" "==> pb"
assert_eq "outdated cache" "pa=$pbuild pb=0.0.1 (abc1234) pc=$pbuild" \
    "$(sort "$pstatus" | awk -F '\t' '{ printf "%s%s=%s", s, $1, $4; s = " " }')"

# Unreachable hosts keep their last version in the cache and are left out
dout=$(FAKESSH_FAIL_N=1 deploy_par --refresh)
assert_contains "refresh unreachable" "$dout" "==> pa: unreachable (ssh: connect to host jump port 22: Connection refused: is sshd running there"
assert_contains "status unreachable" "$(printf '%s\n' "$dout" | grep '^pa ')" "last seen: $pbuild"
assert_contains "unreachable keeps info" "$(awk -F '\t' '$1 == "pa" { print $7 }' "$pstatus")" " boot="
assert_contains "unreachable reason kept" "$(awk -F '\t' '$1 == "pa" { print $8 }' "$pstatus")" "Connection refused"
assert_contains "unreachable reason hint" "$(awk -F '\t' '$1 == "pa" { print $8 }' "$pstatus")" "is sshd running there"
eval "$(sed -n '/^ssh_why() {/,/^}/p' "$top/tools/deploy.sh")"
assert_contains "ssh why host key" "$(me=deploy.sh h_name=x ssh_why 'Host key verification failed.')" "host key not known yet: accept it once"
assert_contains "ssh why key changed" "$(me=deploy.sh h_name=x ssh_why '@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @')" "its host key changed"
assert_eq "ssh why other" "something else" "$(ssh_why 'something else')"
dout=$(deploy_par --outdated)
assert_contains "outdated left out" "$dout" "Left out: pa (unreachable), pb (unreachable)"
assert_contains "outdated none" "$dout" "Every host has $pbuild."
dout=$(deploy_par --status --exclude nosuch)
assert_contains "exclude unknown" "$dout" "--exclude: nosuch is not one of the hosts"

# The overview's tree: group= at the top, on= and the guests a dom0
# reported under it (by name, any case, or by the address), on=- not
cat >"$work/t-hosts.conf" <<'HOSTS'
dabomb  root@10.0.0.1      group=lab
web     root@web.lan
db      root@10.0.0.7      on=dabomb
fw      root@10.0.0.8
nas     root@storage.lan
solo    root@10.0.0.9      on=-
other   root@10.0.0.10     group=lab
loopa   root@10.0.0.11     on=loopb
loopb   root@10.0.0.12     on=loopa
ha-dabomb root@10.0.0.13
HOSTS
printf 'dabomb\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine, Xen dom0\tdaily 03:15 +07\tnext=- domus=web,FW,storage,solo,stray,ha\n' >"$work/t-status.cache"
tree_of() {
    DEPLOY_HOSTS="$work/t-hosts.conf" DEPLOY_STATUS="$work/t-status.cache" DEPLOY_LOG="$work/t.log" \
        $AU_TEST_SHELL "$top/tools/deploy.sh" --status 2>&1
}
tree_of_center() {
    DEPLOY_HOSTS="$work/t-hosts.conf" DEPLOY_STATUS="$work/t-status.cache" DEPLOY_LOG="$work/t.log" \
        $AU_TEST_SHELL "$top/tools/deploy.sh" --center 2>&1
}
tout=$(tree_of)
assert_contains "tree group" "$tout" "[lab]"
assert_eq "tree order" "[lab] dabomb web db fw nas ha-dabomb stray other solo loopa loopb" \
    "$(printf '%s\n' "$tout" | sed -n '2,/^$/p' | awk 'NF { printf "%s%s", s, $1; s = " " }')"
assert_contains "tree dom0 in group" "$tout" "
  dabomb "
assert_contains "tree guest by name" "$tout" "
    web "
assert_contains "tree guest by address" "$tout" "
    nas "
assert_contains "tree guest not a host" "$tout" "    stray            -"
assert_contains "tree on=- at the top" "$tout" "
solo "
assert_contains "tree loop broken" "$tout" "
  loopb "
# Groups inside groups: a/b is b in a, each once, with its hosts and
# groups in the order of the file; a host may be next to a group
cat >"$work/g-hosts.conf" <<'HOSTS'
kvm-fra1  root@10.2.0.1      group=eu/fra1
kvm-bkk1  root@10.2.0.2      group=asia/bkk1
vm-bkk1   root@10.2.0.3      on=kvm-bkk1
web-fra1  root@10.2.0.4      group=eu/fra1
jump      root@10.2.0.5      group=eu
kvm-ams1  root@10.2.0.6      group=eu/ams1
alone     root@10.2.0.7
HOSTS
g_deploy() {
    DEPLOY_HOSTS="$work/g-hosts.conf" DEPLOY_STATUS="$work/g-status.cache" DEPLOY_LOG="$work/g.log" \
        DEPLOY_BACKUPS="$work/g-store" DEPLOY_CONF="$work/g-deploy.conf" XDG_STATE_HOME="$work/g-state" EOL_CHECK=no \
        $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
gout=$(g_deploy --export)
assert_eq "groups inside groups: the tree" \
    "0 [eu] 4|1 [fra1] 2|2 kvm-fra1|2 web-fra1|1 jump|1 [ams1] 1|2 kvm-ams1|0 [asia] 1|1 [bkk1] 1|2 kvm-bkk1|3 vm-bkk1|0 alone" \
    "$(printf '%s\n' "$gout" | awk -F '\t' '$1 == "row" { print $4, ($3 == "group" ? "[" $5 "] " $7 : $5) }' | paste -s -d '|' -)"
assert_eq "groups inside groups: the way to a host" "group:asia group:asia/bkk1 kvm-bkk1" \
    "$(printf '%s\n' "$gout" | awk -F '\t' '$1 == "row" && $2 == "vm-bkk1" { print $6 }')"
assert_contains "groups inside groups: --status" "$(g_deploy --status)" "
  [bkk1]
    kvm-bkk1 "
for gbad in /eu eu/ eu//fra1 'eu,fra1'; do
    printf 'x root@10.2.0.9 group=%s\n' "$gbad" >"$work/g-bad.conf"
    assert_contains "group refused: $gbad" "$(DEPLOY_HOSTS="$work/g-bad.conf" DEPLOY_LOG="$work/g.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check x 2>&1)" "takes a group, or groups inside each other"
done
# Tags go across the groups: @TAG and @GROUP stand for the hosts, each
# once, and the overview shows only those of a tag, in their groups
cat >"$work/g-hosts.conf" <<'HOSTS'
kvm-fra1  root@10.2.0.1      group=eu/fra1 tags=kvm,prod
kvm-bkk1  root@10.2.0.2      group=asia/bkk1 tags=kvm
vm-bkk1   root@10.2.0.3      on=kvm-bkk1 tags=prod
web-fra1  root@10.2.0.4      group=eu/fra1
nest-bkk1 root@10.2.0.5      on=vm-bkk1 tags=kvm
alone     root@10.2.0.7
HOSTS
eval "$(sed -n '/^hosts_tags() {/,/^}/p; /^at_names() {/,/^}/p; /^center_shown() {/,/^}/p; /^center_under() {/,/^}/p' "$top/tools/deploy.sh")"

# at_of WORD... - at_names, with the tree of the hosts file above
# shellcheck disable=SC2317,SC2329
at_of() (
    g_deploy --export | awk -F '\t' -v OFS='\t' '$1 == "row" { sub(/^row\t/, ""); print $2, $3, $1, $4, $5, $6 }' >"$work/g.tree"
    hosts_lines() { cat "$work/g-hosts.conf"; }
    hosts_tree() { cat "$work/g.tree"; }
    all_targets() { awk '{ print $1 }' "$work/g-hosts.conf"; }
    hosts_file() { echo hosts.conf; }
    fail() {
        echo "deploy.sh: $*"
        exit 1
    }
    "$@"
)
assert_eq "@tag: its hosts" " kvm-fra1 kvm-bkk1 nest-bkk1" "$(at_of at_names @kvm)"
assert_eq "@group: all that is in it, the guests too" " kvm-bkk1 vm-bkk1 nest-bkk1" "$(at_of at_names @asia)"
assert_eq "@group inside a group" " kvm-fra1 web-fra1" "$(at_of at_names @eu/fra1)"
assert_eq "@tag and a name: each host once" " alone kvm-fra1 vm-bkk1 kvm-bkk1 nest-bkk1" "$(at_of at_names alone @prod @kvm alone)"
assert_eq "no @: the words as they are" "a root@b" "$(at_of at_names a root@b)"
assert_contains "@ of nothing" "$(at_of at_names @kvn)" "@kvn: no host in a group or with a tag of that name in hosts.conf (tags: @kvm @prod)"
assert_contains "@tag on the command line" "$(g_deploy --status @asia)" "nest-bkk1 "
assert_not_contains "@tag on the command line: only those" "$(g_deploy --status @asia)" "web-fra1"
assert_not_contains "@tag for --exclude" "$(g_deploy --status --exclude @kvm)" "kvm-fra1"
assert_contains "@ of nothing on the command line" "$(g_deploy --status @kvn; echo "rc=$?")" "rc=1"

# shown_of TAG - the rows of the overview with that tag: depth, name (how
# many hosts are in it, for a group)
# shellcheck disable=SC2034,SC2317,SC2329
shown_of() (
    c_tag=$1
    stage="$work/g-stage"
    mkdir -p "$stage"
    at_of hosts_tree >"$stage/c.tree"
    hosts_lines() { cat "$work/g-hosts.conf"; }
    center_shown
    awk -F '\t' '{ print $2 " " $4 ($1 == "group" ? ":" $6 : "") }' "$stage/c.shown" | paste -s -d '|' -
    center_under "group:@$1"
)
assert_eq "overview of a tag: its hosts in their groups" \
    "0 @kvm:3|1 eu:1|2 fra1:1|3 kvm-fra1|1 asia:2|2 bkk1:2|3 kvm-bkk1|4 nest-bkk1
kvm-fra1 kvm-bkk1 nest-bkk1 " "$(shown_of kvm)"
assert_eq "overview of a tag: a guest whose dom0 has it not" \
    "0 @prod:2|1 eu:1|2 fra1:1|3 kvm-fra1|1 asia:1|2 bkk1:1|3 vm-bkk1
kvm-fra1 vm-bkk1 " "$(shown_of prod)"
printf 'x root@10.2.0.9 tags=a,,b\n' >"$work/g-bad.conf"
assert_contains "tags refused" "$(DEPLOY_HOSTS="$work/g-bad.conf" DEPLOY_LOG="$work/g.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check x 2>&1)" "takes tags with commas between them"
# A wrong line in the hosts file: said, and not waited for without end
printf 'x root@10.2.0.9 on=e,u\ny root@10.2.0.8\n' >"$work/g-bad.conf"
# The shell may be two words (busybox ash)
# shellcheck disable=SC2086
gout=$(DEPLOY_HOSTS="$work/g-bad.conf" DEPLOY_LOG="$work/g.log" DEPLOY_STATUS="$work/g-bad.cache" SSH=false EOL_CHECK=no \
    timeout 60 $AU_TEST_SHELL "$top/tools/deploy.sh" --refresh 2>&1 </dev/null; echo "rc=$?")
assert_contains "refresh with a wrong line: said" "$gout" "'on=e,u' for x takes a name"
assert_not_contains "refresh with a wrong line: not without end" "$gout" "rc=124"
# A guest under the driver domain it uses, the deepest of several: dom0,
# nvmehost, zfshost, netdriver, guest. on= the dom0 does not keep a host
# from going deeper; a guest that is no host is a row in the chain too
cat >"$work/d-hosts.conf" <<'HOSTS'
d0        root@10.1.0.1
nvmehost  root@10.1.0.2
zfshost   root@10.1.0.3   on=d0
app       root@10.1.0.5
plain     root@10.1.0.6
away      root@10.1.0.7   on=plain
HOSTS
printf 'd0\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine, Xen dom0\tdaily 03:15 +07\tnext=- domus=nvmehost,zfshost,netdriver,app,plain,ghost,away deps=zfshost:nvmehost,netdriver:zfshost,app:zfshost+~netdriver,ghost:~netdriver,away:zfshost\n' >"$work/d-status.cache"
tout=$(DEPLOY_HOSTS="$work/d-hosts.conf" DEPLOY_STATUS="$work/d-status.cache" DEPLOY_LOG="$work/d.log" \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --status 2>&1)
assert_eq "tree driver domains order" "d0 nvmehost zfshost netdriver app ghost plain away" \
    "$(printf '%s\n' "$tout" | sed -n '2,/^$/p' | awk 'NF { printf "%s%s", s, $1; s = " " }')"
assert_contains "tree driver domain" "$tout" "
  nvmehost "
assert_contains "tree driver domain on a driver domain" "$tout" "
    zfshost "
assert_contains "tree guest row in the chain" "$tout" "
      netdriver "
assert_contains "tree guest under the deepest" "$tout" "
        app "
assert_contains "tree guest row under a guest row" "$tout" "
        ghost "
assert_contains "tree on= elsewhere wins" "$tout" "
    away "
assert_contains "center needs a terminal" "$(DEPLOY_TTY=/dev/null tree_of_center)" "--center needs a terminal"
# --center on a terminal, through script(1): a row whose note has an
# apostrophe (the rows go to the shell in quotes), every row opened, an
# arrow key, the details of that host, a key sequence that is no key
# here (Ctrl-Right), quit
if script -qec true /dev/null >/dev/null 2>&1; then
    cnow=$(date +%s)
    {
        printf 'd0\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine, Xen dom0\tdaily 03:15 UTC\tnext=%s boot=- run=- upg=- pkgs=- pending=0 rsched=0 rat=- running=0 kernel=x domus=zfshost os=alpine osver=3.24.1 pve=- deps=-\n' "$((cnow + 7200))"
        printf 'zfshost\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine, Xen domU\tdaily 03:16 UTC\tnext=%s boot=- run=- upg=- pkgs=- pending=0 rsched=0 rat=- running=0 kernel=x domus=- os=alpine osver=3.24.1 pve=- deps=-\n' "$((cnow + 7260))"
    } >"$work/c-status.cache"
    (
        sleep 4
        printf '*'
        sleep 1
        printf '\033[B'
        sleep 1
        printf 'i'
        sleep 1
        printf 'x'
        sleep 1
        printf '\033[1;5C'
        sleep 1
        printf 'q'
    ) | DEPLOY_HOSTS="$work/d-hosts.conf" DEPLOY_STATUS="$work/c-status.cache" DEPLOY_LOG="$work/c.log" \
        DEPLOY_ROUTES="$work/c-routes" DEPLOY_BACKUPS="$work/c-store" DEPLOY_CONF="$work/c-deploy.conf" \
        XDG_STATE_HOME="$work/c-state" EOL_CHECK=no TERM=xterm \
        timeout 60 script -qec "stty rows 30 cols 150; $AU_TEST_SHELL $top/tools/deploy.sh --center" \
        /dev/null >"$work/center.out" 2>&1
    cplain=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]/\n/g' "$work/center.out")
    assert_contains "center row with an apostrophe" "$cplain" "near d0's run"
    assert_contains "center arrow key and details" "$cplain" "Address      root@10.1.0.3"
    assert_not_contains "center unknown key sequence is no key" "$cplain" "Cancel the reboot"
    assert_not_contains "center no shell error" "$cplain" "syntax error"
    # The way in is in the title; T tries the gate (here without a key for
    # it, which is said), Enter goes back
    (
        sleep 4
        printf 'T'
        sleep 3
        printf '\r'
        sleep 2
        printf 'q'
    ) | DEPLOY_HOSTS="$work/d-hosts.conf" DEPLOY_STATUS="$work/c-status.cache" DEPLOY_LOG="$work/c.log" \
        DEPLOY_ROUTES="$work/c-routes" DEPLOY_BACKUPS="$work/c-store" DEPLOY_CONF="$work/c-deploy.conf" \
        XDG_STATE_HOME="$work/c-state" EOL_CHECK=no TERM=xterm \
        timeout 60 script -qec "stty rows 30 cols 150; $AU_TEST_SHELL $top/tools/deploy.sh --center" \
        /dev/null >"$work/center-t.out" 2>&1
    cplain=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]/\n/g' "$work/center-t.out")
    assert_contains "center title says the way in" "$cplain" "autoupgrade $(cat "$top/VERSION") hosts, as root"
    assert_not_contains "center no GATE column where the gate is not used" "$cplain" "GATE"
    assert_contains "center version without the commit" "$cplain" "0.5.3   "
    assert_not_contains "center no commit in the rows" "$cplain" "0.5.3 abc"
    assert_contains "center T tries the gate" "$cplain" "no key for the gate here"
    assert_not_contains "center T no shell error" "$cplain" "syntax error"
    # F: a menu of the tags, then only the hosts with it, and all again
    (
        sleep 4
        printf 'F'
        sleep 2
        printf '\033[B'
        sleep 1
        printf '\r'
        sleep 2
        printf 'q'
    ) | DEPLOY_HOSTS="$work/g-hosts.conf" DEPLOY_STATUS="$work/c-status.cache" DEPLOY_LOG="$work/c.log" \
        DEPLOY_ROUTES="$work/c-routes" DEPLOY_BACKUPS="$work/c-store" DEPLOY_CONF="$work/c-deploy.conf" \
        XDG_STATE_HOME="$work/c-state" EOL_CHECK=no TERM=xterm \
        timeout 60 script -qec "stty rows 30 cols 150; $AU_TEST_SHELL $top/tools/deploy.sh --center" \
        /dev/null >"$work/center-f.out" 2>&1
    cplain=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]/\n/g' "$work/center-f.out")
    assert_contains "center F: the tags" "$cplain" "@kvm                         3 host(s)"
    assert_contains "center F: only those, in the title" "$cplain" "only @kvm (F shows all)"
    assert_contains "center F: in one group" "$cplain" "[@kvm]"
    assert_not_contains "center F: no shell error" "$cplain" "syntax error"
fi
# The details box: a host's times in its own zone too, when it is another
eval "$(sed -n '/^tz_min() {/,/^}/p;/^ep_there() {/,/^}/p;/^sched_here() {/,/^}/p;/^ep_date() {/,/^}/p' "$top/tools/deploy.sh")"
assert_eq "tz offset east" 420 "$(tz_min +0700)"
assert_eq "tz offset west half" -570 "$(tz_min -0930)"
assert_eq "tz offset 08 is no octal" 480 "$(tz_min +0800)"
assert_eq "tz offset none" "" "$(tz_min -)"
_ci_dim=""
S_OFF=""
_ci_tz=ICT
_ci_tzoff=+0700
assert_eq "time there" "10:15 ICT there" "$(TZ=UTC0 ep_there 1796008500)"
assert_eq "time there another day" "2026-11-30 03:15 ICT there" "$(TZ=UTC0 ep_there 1795983300)"
assert_eq "schedule here" "  (20:15 UTC here)" "$(TZ=UTC0 sched_here 'daily 03:15 ICT ~30m')"
assert_eq "time there same zone" "" "$(TZ=ICT-7 ep_there 1796008500)"
_ci_tzoff=-
assert_eq "time there unknown zone" "" "$(TZ=UTC0 ep_there 1796008500)"
unset _ci_tz _ci_tzoff _ci_dim

# RUN_NEAR_MIN: how near a guest's daily run to its dom0's is marked
eval "$(sed -n '/^deploy_conf_get() {/,/^}/p;/^run_near() {/,/^}/p' "$top/tools/deploy.sh")"
deploy_conf="$work/near-deploy.conf"
rm -f "$deploy_conf"
assert_eq "run near default" 30 "$(run_near)"
printf 'RUN_NEAR_MIN=10\n' >"$deploy_conf"
assert_eq "run near set" 10 "$(run_near)"
printf 'RUN_NEAR_MIN=0\n' >"$deploy_conf"
assert_eq "run near never" 0 "$(run_near)"
unset deploy_conf
# Two dom0s with a guest of the same name: each is the host named for the
# guest and its dom0, though both have an address that starts the same,
# and goes under the driver domain it uses there
cat >"$work/m-hosts.conf" <<'HOSTS'
dabomb           root@dabomb.example.org
ha-dabomb        root@ha.dabomb.example.org      on=dabomb
minibomb         root@minibomb.example.org
ha-minibomb      root@ha.minibomb.example.org    on=minibomb
backup-minibomb  root@backup.minibomb.example.org
netdriver        root@netdriver.minibomb.example.org
HOSTS
{
    printf 'dabomb\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine, Xen dom0\tnone\tnext=- domus=zfshost,ha deps=ha:zfshost\n'
    printf 'minibomb\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine, Xen dom0\tnone\tnext=- domus=nvmehost,netdriver,ha,backup deps=netdriver:nvmehost,ha:nvmehost+~netdriver,backup:nvmehost\n'
} >"$work/m-status.cache"
# tree_m HOSTSFILE - the names of the overview's rows, in their order
tree_m() {
    DEPLOY_HOSTS="$1" DEPLOY_STATUS="$work/m-status.cache" DEPLOY_LOG="$work/m.log" \
        $AU_TEST_SHELL "$top/tools/deploy.sh" --status 2>&1 | sed -n '2,/^$/p' | awk 'NF { printf "%s%s", s, $1; s = " " }'
}
assert_eq "tree same guest name on two dom0s" \
    "dabomb zfshost ha-dabomb minibomb nvmehost backup-minibomb netdriver ha-minibomb" "$(tree_m "$work/m-hosts.conf")"
# The same with names that say nothing: the address, and of the two hosts
# with it the one that says on= this dom0; a host named as the guest
# that says on= the other dom0 is not this one's
sed 's/^ha-dabomb  /hass       /; s/^ha-minibomb    /homeassistant  /' "$work/m-hosts.conf" >"$work/m2-hosts.conf"
assert_eq "tree same address, on= says which" \
    "dabomb zfshost hass minibomb nvmehost backup-minibomb netdriver homeassistant" "$(tree_m "$work/m2-hosts.conf")"
sed 's/^ha-dabomb  /ha         /; s/^ha-minibomb    /homeassistant  /' "$work/m-hosts.conf" >"$work/m3-hosts.conf"
assert_eq "tree host named as the guest is on the other dom0" \
    "dabomb zfshost ha minibomb nvmehost backup-minibomb netdriver homeassistant" "$(tree_m "$work/m3-hosts.conf")"
# The details say where a guest runs and what its disks and network need
eval "$(sed -n '/^center_guest_line() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/cg"
printf 'host\t0\tminibomb\tminibomb\t\t1\t\nhost\t3\tha-minibomb\tha-minibomb\tminibomb\t0\tminibomb:ha\n' >"$work/cg/c.tree"
printf 'minibomb\t-\tok\t-\t-\tcache\t-\tnext=- domus=nvmehost,netdriver,ha deps=netdriver:nvmehost,ha:nvmehost+~netdriver waiting=-\t\n' >"$work/cg/c.rows"
assert_eq "center guest line" "minibomb as ha; disks from nvmehost; network through netdriver" "$(stage="$work/cg" center_guest_line ha-minibomb)"
assert_eq "center guest line of a dom0" "" "$(stage="$work/cg" center_guest_line minibomb)"
# The details of a dom0 say which guest kernels its loader unpacks itself,
# the details of a guest what it was told
eval "$(sed -n '/^center_xen_line() {/,/^}/p; /^center_info_v() {/,/^}/p' "$top/tools/deploy.sh")"
assert_eq "center: what a dom0 loads itself" "unpacks gzip, xz, lzma, zstd guest kernels itself (Xen 4.19.1); guests keep those as packaged" \
    "$(_ci_info='next=- xhv=4.19.1-77 xload=gzip,xz,lzma,zstd xtold=-' center_xen_line)"
assert_eq "center: a dom0 without libxenguest" "not known which guest kernels it unpacks itself (libxenguest not found); guests unpack theirs" \
    "$(_ci_info='next=- xhv=4.19.1-77 xload=? xtold=-' center_xen_line)"
assert_eq "center: a dom0 that unpacks none" "unpacks no guest kernel itself; guests unpack theirs" "$(_ci_info='xhv=4.19.1-77 xload=none xtold=-' center_xen_line)"
assert_eq "center: what a guest was told" "of dabomb unpacks gzip, zstd: such kernels stay as packaged here" \
    "$(_ci_info='next=- xhv=4.19.1-77 xload=- xtold=dabomb/gzip,zstd/4.19.1-77' center_xen_line)"
assert_eq "center: a guest told for another hypervisor" "of dabomb was Xen 4.17.5 when a deploy told, it is 4.19.1 now: kernels are unpacked here until the next deploy" \
    "$(_ci_info='next=- xhv=4.19.1-77 xload=- xtold=dabomb/gzip,zstd/4.17.5-3' center_xen_line)"
assert_eq "center: no Xen, no line" "" "$(_ci_info='next=- xhv=- xload=- xtold=-' center_xen_line)"
assert_eq "center: a host from before, no line" "" "$(_ci_info='next=- domus=a' center_xen_line)"
# --reboot: autoupgrade --reboot on the host, nothing deployed; what goes
# down with it is named first: the guests on a driver domain's disks and
# on theirs (not one with only a vif there), a dom0's guests
cp "$hroot/usr/local/sbin/autoupgrade" "$work/au.keep"
cat >"$hroot/usr/local/sbin/autoupgrade" <<'STUB'
#!/bin/sh
case "$1" in
--reboot)
    echo "Result: ${STUB_RESULT:-REBOOTING} - reboot asked for by hand. Log: /x"

    if [ -n "${STUB_DELAY:-}" ]; then
        echo "To cancel the reboot: autoupgrade --cancel-reboot (it is in 2 min)"
    fi

    exit "${STUB_AU_RC:-20}"
    ;;
--xen-start-waiting)
    echo "  [ok]   Xen domain app started"
    exit 0
    ;;
--reboot-now)
    echo "rebooting now instead of after the delay"
    exit 0
    ;;
esac
STUB
chmod +x "$hroot/usr/local/sbin/autoupgrade"
# reboot_run ARGS - deploy.sh ARGS with the driver domain hosts
reboot_run() {
    cp "$work/d-status.cache" "$work/rb-status.cache"
    DEPLOY_HOSTS="$work/d-hosts.conf" DEPLOY_STATUS="$work/rb-status.cache" DEPLOY_LOG="$work/d.log" deploy_run "$@"
}
rout=$(reboot_run --reboot zfshost)
rc=$?
assert_rc "reboot exit" 0
assert_contains "reboot names the guests on its disks" "$rout" \
    "zfshost: the guests on its disks go down with it: netdriver app away (d0 stops them first and starts them again after)"
assert_contains "reboot reaches the host" "$rout" "==> zfshost"
assert_contains "reboot answer" "$rout" "--> rebooting"
assert_not_contains "reboot at once waits for nothing" "$rout" "A reboot waits on"
assert_contains "reboot of the lowest takes the chain" "$(reboot_run --reboot nvmehost)" \
    "nvmehost: the guests on its disks go down with it: zfshost netdriver app away"
assert_contains "reboot of a dom0 names its guests" "$(reboot_run --reboot d0)" \
    "d0: its guests go down with it: nvmehost zfshost netdriver app plain ghost away"
assert_not_contains "reboot of a plain guest names nothing" "$(reboot_run --reboot plain)" "go down with it"
rm -f "$work/rb-reboots"
rout=$(STUB_DELAY=1 DEPLOY_REBOOTS="$work/rb-reboots" reboot_run --reboot plain)
rnow=$(date +%s)
rat=$(awk '$1 == "plain" { print $2 }' "$work/rb-reboots" 2>/dev/null)
assert_eq "reboot that waits is named with its time" yes "$([ "${rat:-0}" -ge $((rnow + 100)) ] && [ "${rat:-0}" -le $((rnow + 120)) ] && echo yes || echo no)"
assert_contains "reboot that waits said" "$(STUB_DELAY=1 reboot_run --reboot plain)" \
    "A reboot waits on: plain (tools/deploy.sh --cancel-reboot NAME cancels it)"
rout=$(STUB_RESULT="REBOOT PENDING" reboot_run --reboot zfshost)
rc=$?
assert_rc "reboot refused exit" 1
assert_contains "reboot refused answer" "$rout" "--> not rebooting: reboot pending"
assert_contains "reboot refused named" "$rout" "Not rebooting: zfshost"
rout=$(STUB_RESULT="ACTION NEEDED" STUB_AU_RC=30 reboot_run --reboot zfshost plain)
assert_contains "reboot failed answer" "$rout" "--> FAILED (exit 30)"
assert_contains "reboot failed named" "$rout" "Not rebooting: zfshost plain"
assert_contains "reboot needs hosts" "$(reboot_run --reboot)" "--reboot needs the hosts by name"
# --reboot-now: the reboot that waits, at once
rout=$(reboot_run --reboot-now plain)
rc=$?
assert_rc "reboot at once exit" 0
assert_contains "reboot at once reaches the host" "$rout" "==> plain"
assert_contains "reboot at once answer" "$rout" "rebooting now instead of after the delay"
assert_contains "reboot at once needs hosts" "$(reboot_run --reboot-now)" "--reboot-now needs the hosts by name"
# A host told to reboot now is noted next to the status cache: the
# overview says "rebooting..." instead of counting down to its reboot
rbmark="$work/rb-status.cache.rebooting"
assert_eq "reboot at once: the host is noted" "plain -" "$(awk -F '\t' '$1 == "plain" { print $1, $3 }' "$rbmark")"
rm -f "$rbmark"
reboot_run --reboot zfshost >/dev/null
assert_eq "reboot without a delay: the host is noted" "zfshost" "$(awk -F '\t' '{ print $1 }' "$rbmark")"
rm -f "$rbmark"
STUB_DELAY=1 reboot_run --reboot plain >/dev/null
assert_eq "reboot that waits its delay: not noted" no "$([ -s "$rbmark" ] && echo yes || echo no)"
STUB_RESULT="REBOOT PENDING" reboot_run --reboot zfshost >/dev/null
assert_eq "reboot refused: not noted" no "$([ -s "$rbmark" ] && echo yes || echo no)"
# rb_status ARGS - the overview with a status cache where plain waits for
# a reboot, and what is noted
rb_status() {
    cp "$work/d-status.cache" "$work/rb-status.cache"
    printf 'plain\t2026-12-02 01:00 UTC\tok\t0.5.3 (abc)\tAlpine\tdaily 03:15 UTC\tnext=- boot=1000 run=- pending=0 rsched=1 rat=9999999999 running=0\n' >>"$work/rb-status.cache"
    DEPLOY_HOSTS="$work/d-hosts.conf" DEPLOY_STATUS="$work/rb-status.cache" DEPLOY_LOG="$work/d.log" deploy_run "$@"
}
rm -f "$rbmark"
assert_contains "overview: a reboot that waits counts down" "$(rb_status --export | grep '^row	plain	')" "reboot in "
printf 'plain\t%s\t1000\n' "$(($(date +%s) - 40))" >"$rbmark"
rout=$(rb_status --export | grep '^row	plain	')
assert_contains "overview: a host that reboots now says so" "$rout" "rebooting... 4"
assert_not_contains "overview: a host that reboots now counts down to nothing" "$rout" "reboot in "
assert_contains "export: the hosts that reboot" "$(rb_status --export | grep '^rebooting')" "rebooting	plain	"
# --reboots-check: asked until it answers with another boot time; then
# its line of the status cache is the new one and it is no longer asked
mkdir -p "$hroot/proc"
cp "$hroot/proc/stat" "$work/stat.keep" 2>/dev/null || true
printf 'cpu 1 2 3\nbtime 1000\n' >"$hroot/proc/stat"
rout=$(rb_status --reboots-check)
assert_contains "reboots check: the same boot, not back" "$rout" "plain: rebooting, not back yet (4"
assert_eq "reboots check: still noted" plain "$(awk -F '\t' '{ print $1 }' "$rbmark")"
assert_contains "reboots check: its line stays as it was" "$(grep '^plain' "$work/rb-status.cache")" "boot=1000 run=- pending=0 rsched=1 rat=9999999999"
printf 'cpu 1 2 3\nbtime 2000\n' >"$hroot/proc/stat"
rout=$(rb_status --reboots-check)
assert_contains "reboots check: another boot, back" "$rout" "plain: back after 4"
assert_eq "reboots check: no longer noted" "" "$(cat "$rbmark")"
assert_contains "reboots check: its line is the new one" "$(grep '^plain' "$work/rb-status.cache")" " boot=2000 "
assert_not_contains "reboots check: the reboot waits no more" "$(grep '^plain' "$work/rb-status.cache")" "rat=9999999999"
assert_eq "reboots check: none noted, nothing asked" "" "$(rb_status --reboots-check)"
# A host whose boot time was not known: back when it booted after it was told
printf 'plain\t%s\t-\n' "$(($(date +%s) - 5))" >"$rbmark"
assert_contains "reboots check: boot not known, booted long before" "$(rb_status --reboots-check)" "plain: rebooting, not back yet"
printf 'cpu 1 2 3\nbtime %s\n' "$(date +%s)" >"$hroot/proc/stat"
assert_contains "reboots check: boot not known, booted now" "$(rb_status --reboots-check)" "plain: back after "
# One that does not come back is given up, with the state it has
printf 'cpu 1 2 3\nbtime 1000\n' >"$hroot/proc/stat"
printf 'plain\t%s\t1000\n' "$(($(date +%s) - 100))" >"$rbmark"
assert_contains "reboots check: given up" "$(REBOOT_GIVE_UP=60 rb_status --reboots-check)" "plain: not back after 1m 4"
assert_eq "reboots check: given up, no longer noted" "" "$(cat "$rbmark")"
rm -f "$rbmark" "$rbmark.tmp."*
if [ -f "$work/stat.keep" ]; then
    cp "$work/stat.keep" "$hroot/proc/stat"
else
    rm -f "$hroot/proc/stat"
fi
# --start-waiting: the guests a dom0 could not start again
rout=$(reboot_run --start-waiting d0)
rc=$?
assert_rc "start waiting exit" 0
assert_contains "start waiting reaches the dom0" "$rout" "==> d0"
assert_contains "start waiting answer" "$rout" "Xen domain app started"
assert_contains "start waiting needs hosts" "$(reboot_run --start-waiting)" "--start-waiting needs the Xen dom0s by name"
cp "$work/au.keep" "$hroot/usr/local/sbin/autoupgrade"
# The overview's list of the dom0s with guests that wait
eval "$(sed -n '/^center_waiting() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/cw"
printf 'd0\t-\tok\t-\t-\tcache\t-\tnext=- domus=a waiting=app,web\t\nd1\t-\tok\t-\t-\tcache\t-\tnext=- waiting=-\t\n' >"$work/cw/c.rows"
assert_eq "center waiting guests" "d0: app, web" "$(stage="$work/cw" center_waiting)"
assert_contains "no options off a terminal is the usage" "$($AU_TEST_SHELL "$top/tools/deploy.sh" </dev/null 2>&1)" "Usage: tools/deploy.sh"
# --tidy-hosts: columns, a host right after the one its on= names, comments
# along with their host; says the same, and a second tidy changes nothing
cat >"$work/tidy.conf" <<'HOSTS'
# head

dom0 root@10.0.0.1   alt=10.9.0.1
other root@10.0.0.9 alt-wait=3 wait=1
many root@10.0.0.8 on=dom0 alt=10.9.0.8 alt-wait=2 alt=10.0.0.8 alt-via=root@gw port=22
# the guest
g1  root@10.0.0.2  on=dom0 port=2222 # a note
HOSTS
tout=$(DEPLOY_HOSTS="$work/tidy.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --tidy-hosts 2>&1)
assert_contains "tidy says so" "$tout" "hosts file tidied"
assert_eq "tidy result: the routes of a host stay in their order" "# head||dom0   root@10.0.0.1  alt=10.9.0.1|many   root@10.0.0.8  port=22 alt=10.9.0.8 alt-wait=2 alt=10.0.0.8 alt-via=root@gw  on=dom0|# the guest|g1     root@10.0.0.2  port=2222                                                     on=dom0  # a note||other  root@10.0.0.9  wait=1 alt-wait=3" \
    "$(paste -s -d '|' "$work/tidy.conf")"
assert_eq "tidy keeps the old" yes "$([ -f "$work/tidy.conf.bak" ] && echo yes || echo no)"
cp "$work/tidy.conf" "$work/tidy.again"
DEPLOY_HOSTS="$work/tidy.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --tidy-hosts >/dev/null 2>&1
assert_eq "tidy twice the same" same "$(cmp -s "$work/tidy.conf" "$work/tidy.again" && echo same || echo differs)"

# --rename: the line, on= of the hosts under it, the caches, the log and a
# host key kept under the name
cp "$work/t-hosts.conf" "$work/r-hosts.conf"
cp "$work/t-status.cache" "$work/r-status.cache"
printf '2026-11-27 01:00\tdabomb\tinstall\tok\t0.6.0\tx\n' >"$work/r.log"
mkdir -p "$work/rhome/.ssh"
printf 'dabomb ssh-ed25519 AAAAkey\n|1|hashed ssh-ed25519 AAAA\n' >"$work/rhome/.ssh/known_hosts"
rename_run() {
    HOME="$work/rhome" DEPLOY_HOSTS="$work/r-hosts.conf" DEPLOY_STATUS="$work/r-status.cache" DEPLOY_LOG="$work/r.log" \
        DEPLOY_ROUTES="$work/r-routes" $AU_TEST_SHELL "$top/tools/deploy.sh" --rename "$@" 2>&1
}
rout=$(rename_run dabomb minibomb)
assert_contains "rename done" "$rout" "hosts file: dabomb is minibomb now"
assert_eq "rename line" "minibomb root@10.0.0.1 group=lab" "$(awk '$1 == "minibomb" { $1 = $1; print }' "$work/r-hosts.conf")"
assert_eq "rename on=" "db root@10.0.0.7 on=minibomb" "$(awk '$1 == "db" { $1 = $1; print }' "$work/r-hosts.conf")"
assert_eq "rename status" minibomb "$(cut -f 1 "$work/r-status.cache")"
assert_eq "rename log" minibomb "$(cut -f 2 "$work/r.log")"
assert_eq "rename host key" "minibomb ssh-ed25519 AAAAkey" "$(tail -n 1 "$work/rhome/.ssh/known_hosts")"
assert_contains "rename to a name in use" "$(rename_run db solo)" "solo is in $work/r-hosts.conf already"
assert_contains "rename unknown" "$(rename_run nosuch x)" "nosuch is not in"
assert_contains "rename bad name" "$(rename_run db 'a/b')" "is not a valid name"

# A name on several lines, each with on= another host: NAME-ON here, the
# name as written shown in the overview; renamed, a host whose name here
# changes with it (the other ha is plain ha again) takes its state along
cat >"$work/n-hosts.conf" <<'HOSTS'
minibomb  root@10.0.1.1
ha        root@10.0.1.10   on=minibomb
dabomb    root@10.0.2.1
ha        root@10.0.2.10   on=dabomb
solo      root@10.0.3.1
HOSTS
eval "$(sed -n '/^hosts_scan() {/,/^}/p' "$top/tools/deploy.sh")"
# nscan lines|keys - hosts_scan on that hosts file
nscan() {
    # shellcheck disable=SC2317,SC2329
    hosts_file() {
        printf '%s' "$work/n-hosts.conf"
    }
    hosts_scan "$1"
}
assert_eq "names several lines keys" "ha-minibomb ha-dabomb" "$(nscan keys | awk -F '\t' '$3 == "ha" { printf "%s%s", s, $2; s = " " }')"
assert_contains "names several lines as=" "$(nscan lines)" "ha-dabomb root@10.0.2.10 on=dabomb as=ha"
assert_contains "names once stays" "$(nscan lines)" "solo root@10.0.3.1"
printf 'minibomb\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine, Xen dom0\tnone\tnext=- domus=ha\nha-dabomb\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tDebian, Xen domU\tnone\tnext=-\n' >"$work/n-status.cache"
nrun() {
    HOME="$work/rhome" DEPLOY_HOSTS="$work/n-hosts.conf" DEPLOY_STATUS="$work/n-status.cache" DEPLOY_LOG="$work/n.log" \
        DEPLOY_ROUTES="$work/n-routes" DEPLOY_BACKUPS="$work/n-store" $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
nout=$(nrun --status)
assert_contains "names several lines under their host" "$nout" "  ha-minibomb"
assert_contains "names several lines the other" "$(printf '%s\n' "$nout" | sed -n '/^dabomb/,$p')" "  ha-dabomb"
assert_contains "names several lines by the name" "$(nrun --run ha)" "ha is several hosts, one for each on=: say which (ha-minibomb, ha-dabomb)"
mkdir -p "$work/n-store/ha-dabomb"
nout=$(nrun --rename ha-minibomb hass)
assert_contains "names rename one of them" "$nout" "hosts file: ha-minibomb is hass now"
assert_contains "names rename the other follows" "$nout" "status, routes and the deployment log of ha-dabomb follow to ha"
assert_eq "names rename the other status" "minibomb ha" "$(cut -f 1 "$work/n-status.cache" | tr '\n' ' ' | sed 's/ $//')"
# A guest keeps NAME-ON for its backups whether its name is on two lines
# or one: nothing to move
assert_eq "names rename the other backups" yes "$([ -d "$work/n-store/ha-dabomb" ] && [ ! -e "$work/n-store/ha" ] && echo yes || echo no)"
assert_eq "names rename the line" "hass root@10.0.1.10 on=minibomb" "$(awk '$1 == "hass" { $1 = $1; print }' "$work/n-hosts.conf")"
printf 'ha root@10.0.4.1\nha root@10.0.4.2\n' >"$work/n2-hosts.conf"
assert_contains "names twice without on=" "$(DEPLOY_HOSTS="$work/n2-hosts.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check ha 2>&1)" \
    "ha is on more than one line; a name may be there again only with on= another host on each line"

printf 'x root@h port=22x\n' >"$work/t-bad.conf"
assert_contains "port= takes a number" "$(DEPLOY_HOSTS="$work/t-bad.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check x 2>&1)" "'port=22x' for x takes a number"
printf 'x root@h on=bad/name\n' >"$work/t-bad.conf"
assert_contains "tree bad on=" "$(DEPLOY_HOSTS="$work/t-bad.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check x 2>&1)" "'on=bad/name' for x takes a name"

# Two routes: the usual one, or alt= (directly, or through alt-via=) when
# it does not answer; the one that worked is tried first next time
cat >"$work/r-hosts.conf" <<'HOSTS'
ra   root@10.99.0.1  via=root@jump1  alt=10.8.0.5
rb   root@10.99.0.2  alt=root@10.8.0.6 alt-via=root@relay
HOSTS
mkdir -p "$work/fstate"
rm -f "$work/routes.cache"

# deploy_routes ARGS... - deploy.sh with the two-route test hosts
deploy_routes() {
    DEPLOY_HOSTS="$work/r-hosts.conf" DEPLOY_ROUTES="$work/routes.cache" DEPLOY_STATUS="$work/r-status.cache" \
        DEPLOY_LOG="$work/r.log" FAKESSH_LOG="$work/ssh.log" FAKESSH_STATE="$work/fstate" \
        FAKESSH_LOCK="$work/ssh.lock" SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$hroot" \
        DESTDIR="$hroot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}

rm -f "$work/ssh.log"
dout=$(deploy_routes --refresh)
assert_not_contains "routes office" "$dout" "route: "
assert_contains "routes probe" "$(cat "$work/ssh.log")" "-o BatchMode=yes -o ConnectTimeout=5"
assert_eq "routes office cache" "ra primary rb primary" "$(sort "$work/routes.cache" | tr '\t\n' '  ' | sed 's/ $//')"
dout=$(FAKESSH_DOWN="jump1 10.99.0.2" deploy_routes --refresh)
assert_contains "routes away first fails" "$dout" \
    "route: root@10.99.0.1 via root@jump1 does not answer (ssh: connect to host jump port 22: Connection refused)"
assert_contains "routes away reason" "$dout" \
    "route: root@10.99.0.2 does not answer (ssh: connect to host 10.99.0.2 port 22: Connection timed out)"
assert_contains "routes away alt" "$dout" "route: the alternative, root@10.8.0.5"
assert_contains "routes away alt via" "$dout" "route: the alternative, root@10.8.0.6 via root@relay"
assert_contains "routes away version" "$dout" "==> rb: $pbuild"
assert_contains "routes alt host key" "$(cat "$work/ssh.log")" "-o HostKeyAlias=ra root@10.8.0.5"
assert_eq "routes away cache" "ra alt rb alt" "$(sort "$work/routes.cache" | tr '\t\n' '  ' | sed 's/ $//')"
# The status lines of a parallel run on a terminal: written over in
# their place, never cleared first (that flashed), and gone at the end
cp "$work/routes.cache" "$work/routes.keep"
cp "$work/r-status.cache" "$work/r-status.keep"
dout=$(DEPLOY_BOARD=1 deploy_routes --refresh)
cp "$work/routes.keep" "$work/routes.cache"
cp "$work/r-status.keep" "$work/r-status.cache"
besc=$(printf '\033')
assert_eq "board: nothing cleared before it is drawn" 0 "$(printf '%s\n' "$dout" | grep -c "${besc}\[[0-9]*A${besc}\[J")"
assert_contains "board: what the hosts said" "$dout" "==> rb: $pbuild"
assert_eq "board: no status line left at the end" 0 "$(printf '%s\n' "$dout" | tr '\r' '\n' | sed -n '/^HOST /,$p' | grep -c "${besc}\[K")"
# Neither route: the note of the host has each route and why, not only
# the lines above it
cp "$work/routes.cache" "$work/routes.keep"
cp "$work/r-status.cache" "$work/r-status.keep"
dout=$(FAKESSH_DOWN="10.99.0.2 relay" deploy_routes --refresh rb)
cp "$work/routes.keep" "$work/routes.cache"
cp "$work/r-status.keep" "$work/r-status.cache"
assert_contains "routes: neither, each with its reason" "$dout" \
    "==> rb: unreachable (neither route answered: root@10.8.0.6 via root@relay: ssh: connect to host jump port 22: Connection refused; root@10.99.0.2: ssh: connect to host 10.99.0.2 port 22: Connection timed out)"
# Through the gate the user that is named is the one it is taken as, and
# an ssh that ends without a word is not one that was too slow
dout=$(DEPLOY_ACCESS=gate FAKESSH_DOWN="relay" FAKESSH_SILENT="10.99.0.2" deploy_routes --refresh rb)
cp "$work/routes.keep" "$work/routes.cache"
cp "$work/r-status.keep" "$work/r-status.cache"
assert_contains "routes: the user of the gate, and no word" "$dout" \
    "autoupgrade@10.99.0.2: ssh ended with 1 and said nothing"
assert_not_contains "routes: not the user of the hosts file" "$dout" "root@10.99.0.2"
rm -f "$work/ssh.log"
dout=$(FAKESSH_DOWN="jump1 10.99.0.2" deploy_routes --no-check -j 1 ra)
rc=$?
assert_rc "routes deploy exit" 0
assert_contains "routes deploy label" "$dout" "==> ra (root@10.99.0.1 via root@jump1, or root@10.8.0.5)"
assert_not_contains "routes last one first" "$dout" "does not answer"
assert_not_contains "routes no tunnel tried" "$(cat "$work/ssh.log")" "jump1"
dout=$(FAKESSH_DOWN="jump1 10.99.0.2" deploy_routes --refresh --route primary ra)
assert_contains "routes forced primary" "$dout" "==> ra: unreachable"
dout=$(FAKESSH_DOWN="jump1 10.8.0.5" deploy_routes --refresh ra)
assert_contains "routes both down" "$dout" "==> ra: unreachable"
assert_eq "routes kept when none answers" "ra alt rb alt" "$(sort "$work/routes.cache" | tr '\t\n' '  ' | sed 's/ $//')"
# A jump host that will not forward: its own words are shown
dout=$(FAKESSH_PROHIBIT=1 deploy_routes --no-check --route primary ra)
rc=$?
assert_rc "tunnel prohibited exit" 1
assert_contains "tunnel prohibited reason" "$dout" "tunnel via root@jump1:"
assert_contains "tunnel prohibited message" "$dout" "    channel 2: open failed: administratively prohibited"
# A key not accepted yet: the reason without its carriage return, and how
# to accept it
dout=$(FAKESSH_NEWKEY="10.99.0.2" deploy_routes --refresh --route primary rb)
assert_contains "refresh new host key" "$dout" \
    "==> rb: unreachable (host key not known yet: accept it once in a shell to it (s in --center, or tools/deploy.sh --configure rb))"
assert_not_contains "refresh no carriage return" "$dout" "$(printf '\r')"
dout=$(deploy_routes --route nowhere --status)
assert_contains "routes bad value" "$dout" "--route takes auto, primary, alt, or alt2, alt3... for a further route of the host"
# wait= and alt-wait=: how long each route may take to connect
printf 'rc   root@10.99.0.3  wait=1  alt=10.8.0.7  alt-wait=3\n' >>"$work/r-hosts.conf"
rm -f "$work/ssh.log"
dout=$(FAKESSH_DOWN="10.99.0.3" deploy_routes --refresh --route auto rc)
assert_contains "wait primary" "$(grep 'root@10.99.0.3' "$work/ssh.log")" "-o BatchMode=yes -o ConnectTimeout=1 "
assert_contains "alt-wait alternative" "$(grep 'root@10.8.0.7' "$work/ssh.log")" "-o BatchMode=yes -o ConnectTimeout=3 "
assert_contains "wait alternative taken" "$dout" "route: the alternative, root@10.8.0.7"
# More routes than two: every alt= starts the next one, with the alt-via=
# and alt-wait= that follow it; tried in the order of the line
printf 'rm   root@10.99.0.4  wait=1  alt=10.8.0.4  alt-wait=2  alt=10.8.0.44 alt-via=root@relay alt-wait=4\n' >>"$work/r-hosts.conf"
rm -f "$work/ssh.log"
dout=$(FAKESSH_DOWN="10.99.0.4 10.8.0.4" deploy_routes --refresh --route auto rm)
assert_contains "three routes: the first said" "$dout" "route: root@10.99.0.4 does not answer"
assert_contains "three routes: the second said" "$dout" "route: root@10.8.0.4 does not answer"
assert_contains "three routes: the third taken" "$dout" "route: the alternative, root@10.8.0.44 via root@relay"
assert_contains "three routes: the wait of the second" "$(grep 'root@10.8.0.4 ' "$work/ssh.log")" "ConnectTimeout=2 "
assert_eq "three routes: the one that worked is kept by its name" "alt2" "$(awk -F '\t' '$1 == "rm" { print $2 }' "$work/routes.cache")"
# ... and tried first the next time: nothing is said about the others
dout=$(FAKESSH_DOWN="10.99.0.4 10.8.0.4" deploy_routes --refresh --route auto rm)
assert_not_contains "three routes: the last one that worked first" "$dout" "does not answer"
assert_contains "three routes: and it is the alternative" "$dout" "route: the alternative, root@10.8.0.44 via root@relay"
# When that one is gone the others follow in the order of the line, each once
dout=$(FAKESSH_DOWN="10.99.0.4 10.8.0.4 10.8.0.44" deploy_routes --refresh --route auto rm)
assert_contains "three routes: none answers" "$dout" "none of the 3 routes answered"
assert_eq "three routes: each tried once, the last that worked first" "root@10.8.0.44 via root@relay|root@10.99.0.4|root@10.8.0.4" \
    "$(printf '%s\n' "$dout" | sed -n 's/^route: \(.*\) does not answer.*/\1/p' | paste -s -d '|' -)"
# One of them by its name, and a name the host does not have
dout=$(FAKESSH_DOWN="10.99.0.4" deploy_routes --refresh --route alt rm)
assert_contains "three routes: --route alt is the second" "$dout" "route: the alternative, root@10.8.0.4"
assert_contains "three routes: --route alt9" "$(deploy_routes --refresh --route alt9 rm)" "rm has no route alt9 (its routes: primary alt alt2)"
# Written the old way round, one other route is still one
printf 'ro   root@10.99.0.5  alt-via=root@relay  alt=10.8.0.5\n' >>"$work/r-hosts.conf"
dout=$(FAKESSH_DOWN="10.99.0.5" deploy_routes --refresh --route auto ro)
assert_contains "alt-via before alt: one route" "$dout" "route: the alternative, root@10.8.0.5 via root@relay"
printf 'x root@h alt-via=a alt-via=b\n' >"$work/t-bad.conf"
assert_contains "alt-via twice for one route" "$(DEPLOY_HOSTS="$work/t-bad.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check x 2>&1)" "x has alt-via= twice for one route: each further route starts with its alt="
sed -i '/^rm  \|^ro  /d' "$work/r-hosts.conf"
printf 'x root@h wait=x\n' >"$work/t-bad.conf"
assert_contains "wait= takes seconds" "$(DEPLOY_HOSTS="$work/t-bad.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check x 2>&1)" "'wait=x' for x takes seconds"
# Several jump hosts: a forward through the first to the second's sshd,
# through that one to the host; the second's key under its own address
printf 'rn   root@10.99.0.9  via=root@jump1,admin@jump2:2222  alt=10.8.0.9  alt-via=root@relay,relay2\n' >>"$work/r-hosts.conf"
rm -f "$work/ssh.log" "$work/routes.cache"
dout=$(deploy_routes --refresh --route primary rn)
assert_contains "nested via reached" "$dout" "==> rn: "
assert_not_contains "nested via not unreachable" "$dout" "unreachable"
nlog=$(grep -e ' -N ' "$work/ssh.log")
assert_contains "nested via first hop" "$nlog" ":jump2:2222 root@jump1"
nport=$(printf '%s\n' "$nlog" | sed -n 's/.* -L 127\.0\.0\.1:\([0-9]*\):jump2:2222 root@jump1$/\1/p' | head -n 1)
assert_contains "nested via second hop" "$nlog" "-p $nport -o HostKeyAlias=[jump2]:2222 -L 127.0.0.1:"
assert_contains "nested via second hop target" "$nlog" ":10.99.0.9:22 admin@127.0.0.1"
# The second jump host down: said, and the alternative chain is taken
rm -f "$work/routes.cache"
dout=$(FAKESSH_DOWN="jump2" deploy_routes --refresh --route auto rn)
assert_contains "nested via second hop down" "$dout" "route: root@10.99.0.9 via root@jump1,admin@jump2:2222 does not answer"
assert_contains "nested alt-via taken" "$dout" "route: the alternative, root@10.8.0.9 via root@relay,relay2"
printf 'x root@h via=a,,b\n' >"$work/t-bad.conf"
assert_contains "via= no empty jump host" "$(DEPLOY_HOSTS="$work/t-bad.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check x 2>&1)" "'via=a,,b' for x takes [USER@]JUMP[:PORT]"

# --backup: /etc as a tar.gz kept per host, a new one only when it changed
broot="$work/b-root"
mkdir -p "$broot/etc/autoupgrade" "$broot/usr/local/etc"
echo bhost >"$broot/etc/hostname"
echo 'ID=debian' >"$broot/etc/os-release"
echo one >"$broot/etc/motd"
echo local >"$broot/usr/local/etc/x.conf"
ln -s motd "$broot/etc/motd.link"
printf 'b1 root@10.0.0.1\nb2 root@10.0.0.2\n' >"$work/b-hosts.conf"
deploy_backup() {
    DEPLOY_HOSTS="$work/b-hosts.conf" DEPLOY_BACKUPS="$work/b-store" DEPLOY_STATUS="$work/b-status" \
        DEPLOY_LOG="$work/b.log" DEPLOY_ROUTES="$work/b-routes" DEPLOY_CONF="$work/b-deploy.conf" \
        SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_REMOTE_ROOT="$broot" \
        $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
# backups_of NAME - how many runs of it are kept
backups_of() {
    find "$work/b-store/$1/self" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' | grep -c .
}
bout=$(deploy_backup --backup b1)
rc=$?
assert_rc "backup exit" 0
assert_contains "backup saved" "$bout" "==> b1: system saved "
bfile=$(find "$work/b-store/b1/self/latest/" -maxdepth 1 -name 'system.*')
assert_contains "backup holds etc" "$(tar -tzf "$bfile")" "etc/motd.link"
assert_eq "backup private" "700 600" "$(stat -c %a "$work/b-store/b1/self/state") $(stat -c %a "$bfile")"
assert_eq "backup: nothing waits in state/ after its run" 0 "$(find "$work/b-store/b1/self/state" -name '*.gz' | grep -c .)"
assert_contains "backup state" "$(cat "$work/b-store/b1/self/state/state")" "kind=tar"
bout=$(deploy_backup --backup b1)
assert_contains "backup unchanged" "$bout" "==> b1: unchanged since 20"
assert_eq "backup unchanged keeps one" 1 "$(backups_of b1)"
touch "$broot/etc/motd"
assert_contains "backup times do not count" "$(deploy_backup --backup b1)" "unchanged since"
chmod 600 "$broot/etc/motd"
assert_contains "backup mode counts" "$(deploy_backup --backup b1)" "==> b1: system saved "
echo two >"$broot/etc/motd"
bout=$(deploy_backup --backup)
assert_contains "backup content counts" "$bout" "==> b1: system saved "
assert_contains "backup all hosts" "$bout" "==> b2: system saved "
assert_eq "backup kept" 3 "$(backups_of b1)"
# BACKUP_KEEP: the older ones go; BACKUP_PATHS names what is fetched
echo 'BACKUP_KEEP=2' >"$work/b-deploy.conf"
echo 'BACKUP_PATHS="/etc /usr/local/etc /nowhere"' >"$broot/etc/autoupgrade/autoupgrade.conf"
bout=$(deploy_backup --backup b1)
assert_contains "backup paths note" "$bout" "(not there: /nowhere)"
assert_eq "backup keep" 2 "$(backups_of b1)"
assert_contains "backup paths" "$(tar -tzf "$work/b-store/b1/self/latest/system.tar.gz")" "usr/local/etc/x.conf"
# The copy gone from the newest run: fetched again though nothing changed
# there
rm -f "$work/b-store/b1/self/latest/"system.*
assert_contains "backup again when lost" "$(deploy_backup --backup b1)" "==> b1: system saved "
# --backups lists them; --restore sends one back, into a directory of
# its own, the host's files left alone
bout=$(deploy_backup --backups b1)
assert_contains "backups list" "$bout" "    1  20"
assert_contains "backups list file" "$bout" ".tar.gz"
assert_contains "backups none" "$(DEPLOY_HOSTS="$work/b-hosts.conf" DEPLOY_BACKUPS="$work/b-none" $AU_TEST_SHELL "$top/tools/deploy.sh" --backups 2>&1)" "No backups in $work/b-none yet"
mkdir -p "$broot/var/tmp"
echo three >"$broot/etc/motd"
bout=$(deploy_backup --restore b1)
rc=$?
assert_rc "restore exit" 0
bstamp=$(readlink "$work/b-store/b1/self/latest")
assert_contains "restore said" "$bout" "unpacked on b1 in /var/tmp/autoupgrade-restore/$bstamp"
assert_eq "restore unpacked" two "$(cat "$broot/var/tmp/autoupgrade-restore/$bstamp/etc/motd" 2>/dev/null)"
assert_eq "restore leaves the host alone" three "$(cat "$broot/etc/motd")"
assert_contains "restore unknown" "$(deploy_backup --restore=7 b1)" "no backup '7' of b1"
assert_contains "restore one host" "$(deploy_backup --restore b1 b2)" "--restore takes one host"
echo two >"$broot/etc/motd"
rm -rf "$broot/var/tmp"
# --queue: the backup waits for its turn, a run of the overview takes the
# queue (its ID printed) and ends when it is empty
bq_dir="$XDG_STATE_HOME/autoupgrade/backup-queue"
# bq_wait ID - until the run ID is over (30 s at most)
bq_wait() {
    _bqw=0
    [ -n "$1" ] || return 0

    while [ ! -f "$XDG_STATE_HOME/autoupgrade/runs/$1.rc" ] && [ "$_bqw" -lt 300 ]; do
        sleep 0.1
        _bqw=$((_bqw + 1))
    done
}
bout=$(deploy_backup --backup --queue --only=b1:-system --keep=b1:5,b2:4 b1)
rc=$?
assert_rc "queue exit" 0
bq_id=$(printf '%s\n' "$bout" | tail -n 1)
assert_contains "queue prints the run" "$bq_id" "-"
bq_wait "$bq_id"
assert_eq "queue run ended well" 0 "$(cat "$XDG_STATE_HOME/autoupgrade/runs/$bq_id.rc")"
assert_contains "queue run took it" "$(cat "$XDG_STATE_HOME/autoupgrade/runs/$bq_id.log")" "Backup from the queue: --backup --only=b1:-system --keep=b1:5 b1"
assert_eq "queue empty after" "no no no" "$([ -s "$bq_dir/queue" ] && echo yes || echo no) $([ -e "$bq_dir/running" ] && echo yes || echo no) $([ -d "$bq_dir/worker" ] && echo yes || echo no)"
# What waits: a line per host, its items with its name; queued again, the
# line of the host is replaced. A run that takes the queue is there (a
# stopped one here, so that nothing is taken)
mkdir -p "$bq_dir/worker"
echo 20000101-000000-1 >"$bq_dir/worker/run"
echo 99999999 >"$XDG_STATE_HOME/autoupgrade/runs/20000101-000000-1.pid"
: >"$XDG_STATE_HOME/autoupgrade/runs/20000101-000000-1.log"
touch -d '2000-01-01' "$XDG_STATE_HOME/autoupgrade/runs/20000101-000000-1.log"
deploy_backup --backup --queue --only=medium,b2:vg/lv,b1:/srv,-system b1 b2 >/dev/null
assert_eq "queue lines" "$(printf 'b1\tauto\t1\tb1:medium,b1:/srv,b1:-system\t\nb2\tauto\t1\tb2:medium,b2:vg/lv,b2:-system\t')" "$(cat "$bq_dir/queue")"
bq_run=$(cat "$bq_dir/worker/run")
assert_eq "queue started a run when the one there was gone" yes "$([ "$bq_run" != 20000101-000000-1 ] && echo yes || echo no)"
bq_wait "$bq_run"
deploy_backup --backup-queue-stop=all >/dev/null
rm -rf "$bq_dir"
mkdir -p "$bq_dir/worker"
echo 20000101-000000-1 >"$bq_dir/worker/run"
deploy_backup --bg --backup --preset --keep=b1:9 b1 >/dev/null
bq_id=$(cat "$bq_dir/worker/run")
deploy_backup --backup --queue b2 >/dev/null
bq_wait "$bq_id"
# b2 may have come after that run ended: a run of its own then
bq_wait "$(cat "$bq_dir/worker/run" 2>/dev/null)"
bq_log=$(grep -l -e --backup-queue-run "$XDG_STATE_HOME/autoupgrade/runs/"*.cmd | sed 's/cmd$/log/' | xargs cat)
assert_contains "--bg --backup queued" "$bq_log" "Backup from the queue: --backup --preset --keep=b1:9 b1"
assert_contains "queue: other options, a backup of their own" "$bq_log" "Backup from the queue: --backup b2"
assert_contains "queue command" "$(cat "$XDG_STATE_HOME/autoupgrade/runs/$bq_id.cmd")" "--backup-queue-run"
# Stopped: the run and what it started go, the queue stays unless =all
mkdir -p "$bq_dir/worker"
sh -c 'sleep 30 & echo "$!" >"$1"; wait' sh "$work/bq.child" &
bq_pid=$!
sleep 0.2
echo 20990101-000000-9 >"$bq_dir/worker/run"
echo "$bq_pid" >"$XDG_STATE_HOME/autoupgrade/runs/20990101-000000-9.pid"
: >"$XDG_STATE_HOME/autoupgrade/runs/20990101-000000-9.log"
printf 'b2\tauto\t0\t\t\n' >"$bq_dir/queue"
deploy_backup --backup-queue-stop >/dev/null
wait "$bq_pid" 2>/dev/null || true
assert_eq "queue stop: the run gone, the queue kept" "no no yes" "$(kill -0 "$bq_pid" 2>/dev/null && echo yes || echo no) $([ -d "$bq_dir/worker" ] && echo yes || echo no) $([ -s "$bq_dir/queue" ] && echo yes || echo no)"
kill "$(cat "$work/bq.child")" 2>/dev/null || true
deploy_backup --backup-queue-stop=all >/dev/null
assert_eq "queue stop all: empty" no "$([ -e "$bq_dir/queue" ] && echo yes || echo no)"
rm -f "$XDG_STATE_HOME/autoupgrade/runs/2000"* "$XDG_STATE_HOME/autoupgrade/runs/2099"*
# While its backup goes on a host is left out of a deploy or a run:
# nothing changes what is being copied
mkdir -p "$bq_dir/worker"
echo 20990101-000000-8 >"$bq_dir/worker/run"
echo "$$" >"$XDG_STATE_HOME/autoupgrade/runs/20990101-000000-8.pid"
: >"$XDG_STATE_HOME/autoupgrade/runs/20990101-000000-8.log"
printf 'b1\tauto\t0\t\t\n' >"$bq_dir/running"
bout=$(deploy_backup --run b1 2>&1)
assert_contains "backup going on: the host left out" "$bout" "b1: left out: its backup goes on"
assert_not_contains "backup going on: not connected" "$bout" "Running: autoupgrade"
rm -rf "$bq_dir"
rm -f "$XDG_STATE_HOME/autoupgrade/runs/2099"*
# A deploy at a host: its backup waits for it
eval "$(sed -n '/^host_busy_dir() {/,/^}/p;/^host_busy() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/hb/busy"
echo "$$" >"$work/hb/busy/b1"
echo 99999999 >"$work/hb/busy/b2"
assert_eq "host busy: a deploy at it, one gone" "yes no no" "$(for hb_h in b1 b2 b3; do state_dir=$work/hb host_busy "$hb_h" && printf 'yes ' || printf 'no '; done | sed 's/ $//')"
# A host not reached: said, the others still done, exit 1
bout=$(FAKESSH_DOWN=10.0.0.2 deploy_backup --backup)
rc=$?
assert_rc "backup failed exit" 1
assert_contains "backup not reached" "$bout" "==> b2: no backup: not reached"
assert_contains "backup others done" "$bout" "==> b1: unchanged"
assert_contains "backup error kept" "$(cat "$work/b-store/b2/self/state/state")" "error=not reached"
# What came is checked: a broken stream is not kept
printf '#!/bin/sh\nprintf "#kind tar\\n#name tar.gz\\n#sum abc\\n#data\\nnot a gzip"\n' >"$work/b-badssh"
chmod +x "$work/b-badssh"
bout=$(SSH="$work/b-badssh" DEPLOY_HOSTS="$work/b-hosts.conf" DEPLOY_BACKUPS="$work/b-store" DEPLOY_ROUTES="$work/b-routes" \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --backup b2 2>&1)
assert_contains "backup broken refused" "$bout" "==> b2: no backup: what came is not whole"
assert_eq "backup broken not kept" "" "$(find "$work/b-store/b2/self/state" -name '.incoming')"
# Diskless Alpine: the apkovl of the last lbu commit, as it is
cp -R "$AU_FIXTURES/roots/alpine-diskless" "$work/b-diskless"
echo dl >"$work/b-diskless/etc/hostname"
broot="$work/b-diskless"
bout=$(deploy_backup --backup b2)
assert_contains "backup no apkovl" "$bout" "==> b2: no backup: no dl.apkovl.tar.gz in /media/usb"
printf 'apkovl bytes' >"$work/b-diskless/media/usb/dl.apkovl.tar.gz"
bout=$(deploy_backup --backup b2)
assert_contains "backup apkovl saved" "$bout" "==> b2: system saved "
bfile=$(find "$work/b-store/b2/self/latest/" -maxdepth 1 -name 'system.apkovl.tar.gz')
assert_eq "backup apkovl as it is" "apkovl bytes" "$(cat "$bfile")"
assert_contains "backup apkovl unchanged" "$(deploy_backup --backup b2)" "==> b2: unchanged since"
bout=$(deploy_backup --restore b2)
assert_contains "restore apkovl" "$bout" "on b2 as /var/tmp/autoupgrade-restore/"
assert_eq "restore apkovl file" "apkovl bytes" "$(cat "$broot"/var/tmp/autoupgrade-restore/*/*.apkovl.tar.gz 2>/dev/null)"

# A diskless host: its whole boot medium too, what a new stick that boots
# is written from. The device is a file here, and the tools that ask the
# kernel about it are stand-ins
mkdir -p "$broot/sys/block/sdb/sdb1" "$broot/sys/block/sdb/sdb2" "$broot/sys/class/block" "$broot/dev" "$broot/media/usb/boot/syslinux" "$work/mbin"
ln -s ../../block/sdb "$broot/sys/class/block/sdb"
ln -s ../../block/sdb/sdb1 "$broot/sys/class/block/sdb1"
ln -s ../../block/sdb/sdb2 "$broot/sys/class/block/sdb2"
echo 62500000 >"$broot/sys/block/sdb/size"
echo 1 >"$broot/sys/block/sdb/sdb1/partition"
echo 2048 >"$broot/sys/block/sdb/sdb1/start"
echo 2097152 >"$broot/sys/block/sdb/sdb1/size"
echo 2 >"$broot/sys/block/sdb/sdb2/partition"
echo 2099200 >"$broot/sys/block/sdb/sdb2/start"
echo 60000000 >"$broot/sys/block/sdb/sdb2/size"
{
    printf 'MBR code'
    dd if=/dev/zero bs=512 count=2048 2>/dev/null
} >"$broot/dev/sdb"
{
    dd if=/dev/zero bs=1 count=82 2>/dev/null
    printf 'FAT32   '
} >"$broot/dev/sdb1"
echo kernel >"$broot/media/usb/boot/vmlinuz-lts"
echo ldlinux >"$broot/media/usb/boot/syslinux/ldlinux.sys"
cat >"$work/mbin/sfdisk" <<'STUB'
#!/bin/sh
printf 'label: dos\nlabel-id: 0x1234abcd\ndevice: %s\nunit: sectors\n\n%s1 : start=2048, size=2097152, type=c, bootable\n%s2 : start=2099200, size=60000000, type=8e\n' "$2" "$2" "$2"
STUB
cat >"$work/mbin/blkid" <<'STUB'
#!/bin/sh
case "${1:-}" in
/dev/sdb1) echo '/dev/sdb1: LABEL="ALPINE USB" UUID="1A2B-3C4D" TYPE="vfat"' ;;
/dev/sdb2) echo '/dev/sdb2: UUID="pv-uuid" TYPE="LVM2_member"' ;;
/dev/vg0/lv_images) echo '/dev/vg0/lv_images: LABEL="images" UUID="u1" TYPE="ext4"' ;;
/dev/vg0/lv_backup) echo '/dev/vg0/lv_backup: UUID="u2" TYPE="xfs"' ;;
/dev/vg0/lv_swap) echo '/dev/vg0/lv_swap: UUID="u3" TYPE="swap"' ;;
'') printf '/dev/sdb1: LABEL="ALPINE USB" UUID="1A2B-3C4D" TYPE="vfat"\n/dev/sdb2: UUID="pv-uuid" TYPE="LVM2_member"\n' ;;
esac
STUB
printf '#!/bin/sh\necho "  vgs says"\n' >"$work/mbin/vgs"
cat >"$work/mbin/pvs" <<'STUB'
#!/bin/sh
case "$*" in
*noheadings*) printf '  %s vg0\n  /dev/nvme0n1p3 vgdata\n' "${PVS_NAME:-/dev/sdb2}" ;;
*) printf '  PV         PV UUID  VG  PSize\n  /dev/sdb2 pv-uuid vg0 28.61g\n' ;;
esac
STUB
cat >"$work/mbin/lvs" <<'STUB'
#!/bin/sh
case "$*" in
*noheadings*vg0) printf '  lv_images|21474836480|-wi-ao----\n  lv_backup|2147483648|-wi-a-----\n  lv_swap|1073741824|-wi-ao----\n  autoupgrade-backup-99|1073741824|swi-a-s---\n' ;;
*) echo "  lvs says" ;;
esac
STUB
# partclone: the image is a line that names what it read
cat >"$work/mbin/partclone.extfs" <<'STUB'
#!/bin/sh
# How far it is goes to the error output, as partclone does it
if [ -n "${PC_FAIL:-}" ]; then
    echo "partclone: bitmap of the file system is broken" >&2
    printf 'Elapsed: 00:00:01, Remaining: 00:00:09, Completed:  10.00%%,   1.00GB/min,\r' >&2
    exit 1
fi
printf 'Elapsed: 00:00:01, Remaining: 00:00:00, Completed: 100.00%%,   1.00GB/min,\r' >&2
echo "IMAGE of $3"
STUB
cat >"$work/mbin/lvcreate" <<'STUB'
#!/bin/sh
echo "lvcreate $*" >>"$LVLOG"
if [ -n "${LV_NOSNAP:-}" ]; then
    echo "  Volume group vg0 has insufficient free space" >&2
    exit 5
fi
STUB
cat >"$work/mbin/lvremove" <<'STUB'
#!/bin/sh
echo "lvremove $*" >>"$LVLOG"
STUB
printf '#!/bin/sh\necho 21474836480\n' >"$work/mbin/blockdev"
LVLOG="$work/lv.log"
export LVLOG
mkdir -p "$broot/dev/vg0"
: >"$broot/dev/vg0/lv_images"
: >"$broot/dev/vg0/lv_backup"
cat >"$work/mbin/vgcfgbackup" <<'STUB'
#!/bin/sh
echo "vg0 { }" >"$(printf '%s' "$2" | sed 's/%s/vg0/')"
STUB
chmod +x "$work/mbin"/*
bout=$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)
assert_contains "medium saved" "$bout" "==> b2: boot medium saved ("
assert_contains "medium what it is" "$bout" "sdb1 (vfat, FAT32) on sdb, 2 partition(s), boot loader: syslinux; restore-usb.sh in medium/ of the run writes a new stick from it"
assert_contains "medium what is in no backup, said every time" "$bout" "==> b2: in no backup: the LVM volumes vg0/lv_backup (partclone.xfs is not on the host: apk add partclone), vg0/lv_swap (swap); the volume group(s) on other disks: vgdata on /dev/nvme0n1p3 (their layout is saved, their contents are not)"
assert_not_contains "medium: the partition of the volumes is taken care of" "$bout" "the other partitions"
# The LVM volumes on the boot device: partclone of a snapshot, the first
# time without being asked
assert_contains "volume saved" "$bout" "==> b2: volume vg0/lv_images saved ("
assert_contains "volume saved: what and how" "$bout" " of 20.0G, ext4, partclone.extfs)"
bvol=$(find "$work/b-store/b2/self/latest/volumes/" -name 'vg0__lv_images.ext4.ptcl.gz')
assert_contains "volume: the image, read from the snapshot" "$(gzip -dc "$bvol")" "IMAGE of /dev/vg0/autoupgrade-backup-"
assert_contains "volume: the snapshot was made" "$(cat "$work/lv.log")" "lvcreate -s -L 1024m -n autoupgrade-backup-"
assert_contains "volume: and removed" "$(cat "$work/lv.log")" "lvremove -fy vg0/autoupgrade-backup-"
assert_eq "volume private" "700 600" "$(stat -c %a "$work/b-store/b2/self/latest/") $(stat -c %a "$bvol")"
assert_eq "volumes: the list, a snapshot is none of them" "vg0/lv_images 21474836480 ext4 partclone.extfs|vg0/lv_backup 2147483648 xfs !partclone.xfs|vg0/lv_swap 1073741824 swap -" "$(tr '\t' ' ' <"$work/b-store/b2/self/state/volumes/list" | paste -s -d '|' -)"
# A physical volume pvs names otherwise than the kernel does (by-id, or a
# name from when the stick was another sdX): found by its device number
echo 8:18 >"$broot/sys/block/sdb/sdb2/dev"
mkdir -p "$broot/dev/disk/by-id"
: >"$broot/dev/disk/by-id/usb-stick-part2"
cat >"$work/mbin/stat" <<'STUB'
#!/bin/sh
case "$*" in
"-L -c %t %T "*/dev/disk/by-id/usb-stick-part2)
    echo "8 12"
    exit 0
    ;;
esac
for s in /usr/bin/stat /bin/stat; do
    if [ -x "$s" ]; then
        exec "$s" "$@"
    fi
done
exit 1
STUB
chmod +x "$work/mbin/stat"
PVS_NAME=/dev/disk/by-id/usb-stick-part2 PATH="$work/mbin:$PATH" deploy_backup --backup-look b2 >/dev/null
assert_contains "volumes: a physical volume by another name" "$(cat "$work/b-store/b2/self/state/volumes/list")" "vg0/lv_images	21474836480	ext4	partclone.extfs"
assert_not_contains "volumes: and not on another disk" "$(cat "$work/b-store/b2/self/state/medium/look")" "vg0 on"
assert_contains "volumes: such a volume is fetched too" "$(PVS_NAME=/dev/disk/by-id/usb-stick-part2 PATH="$work/mbin:$PATH" deploy_backup --backup --only=b2:vg0/lv_images b2)" "==> b2: volume vg0/lv_images saved ("
PVS_NAME=/dev/sda2 PATH="$work/mbin:$PATH" deploy_backup --backup-look b2 >/dev/null
assert_contains "volumes: one that is not on the stick says where it is" "$(cat "$work/b-store/b2/self/state/medium/look")" "the volume group(s) on other disks: vg0 on /dev/sda2, vgdata on /dev/nvme0n1p3"
rm -f "$work/mbin/stat" "$broot/sys/block/sdb/sdb2/dev"
PATH="$work/mbin:$PATH" deploy_backup --backup-look b2 >/dev/null
bmed=$(find "$work/b-store/b2/self/latest/" -maxdepth 1 -type d -name medium)
assert_eq "medium the files" "./boot/syslinux/ldlinux.sys|./boot/vmlinuz-lts|./dl.apkovl.tar.gz" "$(tar -tf "$bmed/medium.tar" | grep -v '/$' | grep -v 'keep$' | LC_ALL=C sort | paste -s -d '|' -)"
assert_eq "medium the apkovl is in it" "apkovl bytes" "$(tar -xOf "$bmed/medium.tar" ./dl.apkovl.tar.gz)"
assert_eq "medium the first sectors up to the first partition" "$((2048 * 512))" "$(wc -c <"$bmed/meta/head.bin" | tr -d ' ')"
assert_eq "medium the boot code" "MBR code" "$(head -c 8 "$bmed/meta/head.bin")"
assert_eq "medium the boot sector of the boot partition, as it was" "FAT32" "$(dd if="$bmed/meta/partboot.bin" bs=1 skip=82 count=5 2>/dev/null)"
assert_contains "medium the partition table" "$(cat "$bmed/meta/sfdisk.dump")" "/dev/sdb1 : start=2048, size=2097152, type=c, bootable"
assert_eq "medium the partitions" "sdb1 1 2048 2097152 vfat 1A2B-3C4D ALPINE USB|sdb2 2 2099200 60000000 LVM2_member pv-uuid " "$(tr '\t' ' ' <"$bmed/meta/parts" | paste -s -d '|' -)"
minfo=$(cat "$bmed/meta/info")
assert_contains "medium info: the device" "$minfo" "disk=sdb"
assert_contains "medium info: the partition" "$minfo" "partnum=1"
assert_contains "medium info: the table" "$minfo" "table=dos"
assert_contains "medium info: FAT" "$minfo" "fat=32"
assert_contains "medium info: the UUID" "$minfo" "uuid=1A2B-3C4D"
assert_contains "medium info: a label with a space" "$minfo" "label=ALPINE USB"
assert_contains "medium info: the boot loader and where" "$minfo" "loaderdir=boot/syslinux"
assert_eq "medium the layout of the volumes" "vg0 { }" "$(cat "$bmed/meta/lvm/vg0.vgcfg")"
assert_contains "medium lvs" "$(cat "$bmed/meta/lvm/lvs.txt")" "lvs says"
assert_eq "medium private" "700 600 700" "$(stat -c %a "$bmed") $(stat -c %a "$bmed/medium.tar") $(stat -c %a "$bmed/restore-usb.sh")"
mreadme=$(cat "$bmed/README.txt")
assert_contains "medium readme: what is not in it" "$mreadme" "the LVM volumes vg0/lv_backup (partclone.xfs is not on the host: apk add partclone), vg0/lv_swap (swap)"
assert_contains "medium readme: the volumes" "$mreadme" "  vg0/lv_images  ext4, 20480 MiB"
assert_contains "medium readme: a volume that is not taken" "$mreadme" "  vg0/lv_swap  swap, 1024 MiB  (not taken: no file system partclone reads)"
assert_contains "medium readme: where the images are" "$mreadme" "gzip -dc ../../volumes/VG__LV/NEWEST.ptcl.gz | partclone.restore -s - -o /dev/VG/LV"
assert_contains "medium readme: the file system with its UUID and label" "$mreadme" "mkfs.fat -F 32 -i 1A2B3C4D -n ALPINE USB /dev/sdX1"
assert_contains "medium readme: the boot loader" "$mreadme" "syslinux --install -d boot/syslinux /dev/sdX1"
assert_eq "medium checksums" "" "$(cd "$bmed" && sha256sum -c SHA256SUMS 2>&1 | grep -v ': OK$')"
# The script in it: whole, and it refuses what is no stick
assert_eq "restore-usb.sh: a script" "" "$($AU_TEST_SHELL -n "$bmed/restore-usb.sh" 2>&1)"
assert_contains "restore-usb.sh: no device" "$($AU_TEST_SHELL "$bmed/restore-usb.sh" 2>&1)" "which device?"
assert_contains "restore-usb.sh: not a block device" "$($AU_TEST_SHELL "$bmed/restore-usb.sh" "$bmed/medium.tar" 2>&1)" "is no block device"
assert_contains "restore-usb.sh: help" "$($AU_TEST_SHELL "$bmed/restore-usb.sh" --help 2>&1)" "EVERYTHING on it is lost"
# Only when it changed
mkept=$(find "$work/b-store/b2/self" -path '*/medium/medium.tar' -exec stat -c %i {} + | sort -u | grep -c .)
bout=$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)
assert_contains "medium unchanged" "$bout" "==> b2: boot medium unchanged since"
assert_contains "medium unchanged: still said what is in no backup" "$bout" "==> b2: in no backup: the LVM volumes vg0/lv_backup"
assert_contains "volume: not again within BACKUP_VOLUME_DAYS" "$bout" "==> b2: volume vg0/lv_images (ext4, 20.0G): not taken now, its backup is 0 day(s) old"
# The control center reads the medium with a head that reads on past what
# it prints, as busybox's does: the tar after it must not be lost
mkdir -p "$work/bbhead"
cat >"$work/bbhead/head" <<'STUB'
#!/bin/sh
case "$1" in
-c)
    cat >/dev/null
    exit 0
    ;;
esac
PATH=${PATH#*:}
exec head "$@"
STUB
chmod +x "$work/bbhead/head"
echo kernel1b >"$broot/media/usb/boot/vmlinuz-lts"
assert_contains "medium: no head -c on the stream" "$(PATH="$work/bbhead:$work/mbin:$PATH" deploy_backup --backup b2)" "==> b2: boot medium saved ("
# The disk here is full while the medium comes: the reason is that, said
# with where and how much room is left, not the exit code of the host
# that was cut off by it (141). The writer of the medium fails as a full
# disk makes it; every other cat is the real one
mkdir -p "$work/bfull"
cat >"$work/bfull/cat" <<'STUB'
#!/bin/sh
case "$(readlink "/proc/$$/fd/1" 2>/dev/null)" in
*/medium/.incoming/medium.tar)
    echo "cat: write error: No space left on device" >&2
    exit 1
    ;;
esac
PATH=${PATH#*:}
exec cat "$@"
STUB
chmod +x "$work/bfull/cat"
echo kernel1c >"$broot/media/usb/boot/vmlinuz-lts"
bout=$(PATH="$work/bfull:$work/mbin:$PATH" deploy_backup --backup b2)
assert_contains "medium, disk full here: the reason" "$bout" "==> b2: no backup of the boot medium: it could not be written here: No space left on device ($work/b-store/b2/self/state/medium, "
assert_contains "medium, disk full here: the room left" "$bout" " MB free)"
assert_not_contains "medium, disk full here: not an exit code" "$bout" "it ended with exit"
assert_not_contains "medium, disk full here: nothing is called saved" "$bout" "boot medium saved"
assert_eq "medium, disk full here: nothing half left behind" no "$([ -e "$work/b-store/b2/self/state/medium/.incoming" ] && echo yes || echo no)"
# With room again it is taken
assert_contains "medium, room again: taken" "$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)" "==> b2: boot medium saved ("
# What the writer said, in words: the name of the program is left out, a
# writer that said nothing is still a failure, and one that wrote is none
eval "$(sed -n '/^backup_write() {/,/^}/p; /^backup_write_why() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/bk"
printf 'abc' | backup_write "$work/bk/out" "$work/bk/note"
assert_eq "keep: written, and no failure" "abc " "$(cat "$work/bk/out") $(backup_write_why "$work/bk/note" "$work/bk")"
printf 'abc' | backup_write "$work/bk/out.gz" "$work/bk/note" gzip -1
assert_eq "keep: through a packer" abc "$(gzip -dc "$work/bk/out.gz")"
printf 'abc' | backup_write "$work/bk/none/out" "$work/bk/note"
assert_contains "keep: a place that is not there" "$(backup_write_why "$work/bk/note" "$work/bk")" "it could not be written here: "
printf 'abc' | backup_write /dev/full "$work/bk/note"
assert_contains "keep: a full disk" "$(backup_write_why "$work/bk/note" "$work/bk")" "it could not be written here: No space left on device ($work/bk, "
printf 'abc' | backup_write "$work/bk/out" "$work/bk/note" false
assert_contains "keep: a writer that failed without a word" "$(backup_write_why "$work/bk/note" "$work/bk")" "it could not be written here: the writing failed ($work/bk"
printf 'abc' | backup_write "$work/bk/out" "$work/bk/note"
assert_eq "keep: written again, the old failure is gone" "" "$(backup_write_why "$work/bk/note" "$work/bk")"
# Which volumes: all, none, the named ones
assert_contains "volumes: --volumes takes them now" "$(PATH="$work/mbin:$PATH" deploy_backup --backup --volumes b2)" "==> b2: volume vg0/lv_images saved"
assert_not_contains "volumes: --no-volumes" "$(PATH="$work/mbin:$PATH" deploy_backup --backup --no-volumes b2)" "volume vg0/lv_images saved"
assert_contains "volumes: named with its host" "$(PATH="$work/mbin:$PATH" deploy_backup --backup --volumes=b2:vg0/lv_images b2)" "==> b2: volume vg0/lv_images saved"
assert_contains "volumes: named" "$(PATH="$work/mbin:$PATH" deploy_backup --backup --volumes=vg0/lv_images b2)" "==> b2: volume vg0/lv_images saved"
assert_not_contains "volumes: another host's" "$(PATH="$work/mbin:$PATH" deploy_backup --backup --volumes=b1:vg0/lv_images b2)" "volume vg0/lv_images saved"
assert_contains "volumes: what the option takes" "$(deploy_backup --backup '--volumes=a b' b2)" "--volumes= takes VG/LV or HOST:VG/LV"
# The images in the runs that have them, none in state/, no more than the
# runs kept
assert_eq "volumes: none in state/" 0 "$(find "$work/b-store/b2/self/state" -name '*.ptcl.gz' | grep -c .)"
bimg=$(find "$work/b-store/b2/self" -path '*/volumes/*' -name '*.ptcl.gz' -exec stat -c %i {} + | sort -u | grep -c .)
assert_eq "volumes: no more images than the runs kept" yes "$([ "$bimg" -ge 1 ] && [ "$bimg" -le 3 ] && echo yes || echo "no: $bimg")"
# No room for a snapshot: from the volume as it is, and said
bout=$(LV_NOSNAP=1 PATH="$work/mbin:$PATH" deploy_backup --backup --volumes b2)
assert_contains "volume without a snapshot" "$bout" "(no snapshot (Volume group vg0 has insufficient free space): taken from the volume as it is)"
assert_contains "volume without a snapshot: the volume itself" "$(gzip -dc "$work/b-store/b2/self/latest/volumes/vg0__lv_images.ext4.ptcl.gz")" "IMAGE of /dev/vg0/lv_images"
# partclone fails: no backup of it, the host's backup failed, the older
# images stay
bout=$(PC_FAIL=1 PATH="$work/mbin:$PATH" deploy_backup --backup --volumes b2)
rc=$?
assert_contains "volume failed: said" "$bout" "==> b2: no backup of the volume vg0/lv_images: partclone: bitmap of the file system is broken"
assert_rc "volume failed: the backup failed" 1
assert_contains "volume failed: in the state of the host" "$(cat "$work/b-store/b2/self/state/state")" "error=volume vg0/lv_images: partclone: bitmap"
assert_eq "volume failed: the older image stays" yes "$([ -s "$work/b-store/b2/self/latest/volumes/vg0__lv_images.ext4.ptcl.gz" ] && echo yes || echo no)"
assert_contains "volume failed: said in the newest run" "$(cat "$work/b-store/b2/self/latest/MANIFEST")" "volume:vg0/lv_images failed: partclone"
PATH="$work/mbin:$PATH" deploy_backup --backup --volumes b2 >/dev/null
assert_eq "volume there again: no error left" "" "$(sed -n 's/^error=//p' "$work/b-store/b2/self/state/state")"
# A look: what is on the boot device, nothing fetched (what p does before
# it asks). Of a host that is not diskless nothing is noted
mkept=$(find "$work/b-store/b2/self" -path '*/medium/medium.tar' -exec stat -c %i {} + | sort -u | grep -c .)
vkept=$(find "$work/b-store/b2/self" -name '*.ptcl.gz' -exec stat -c %i {} + | sort -u | grep -c .)
echo kernel-look >"$broot/media/usb/boot/vmlinuz-lts"
rm -f "$work/b-store/b2/self/state/volumes/list"
PATH="$work/mbin:$PATH" deploy_backup --backup-look b2 b1 >/dev/null
assert_eq "look: nothing fetched" "$mkept $vkept" "$(find "$work/b-store/b2/self" -path '*/medium/medium.tar' -exec stat -c %i {} + | sort -u | grep -c .) $(find "$work/b-store/b2/self" -name '*.ptcl.gz' -exec stat -c %i {} + | sort -u | grep -c .)"
assert_contains "look: the volumes" "$(cat "$work/b-store/b2/self/state/volumes/list")" "vg0/lv_images"
assert_contains "look: the medium and its size" "$(cat "$work/b-store/b2/self/state/medium/look")" "desc=sdb1 (vfat, FAT32) on sdb"
assert_contains "look: the size is a number" "$(grep '^kb=[0-9][0-9]*$' "$work/b-store/b2/self/state/medium/look")" "kb="
assert_contains "look: what is in no backup, for the dialog" "$(cat "$work/b-store/b2/self/state/medium/look")" "miss=the LVM volumes vg0/lv_backup (partclone.xfs is not on the host: apk add partclone), vg0/lv_swap (swap)"
# A host that is not reached: the look ends all the same
assert_eq "look: a host not reached does not hold it up" 0 "$(FAKESSH_DOWN=10.0.0.1 deploy_backup --backup-look b1 b2 >/dev/null; echo $?)"
# A host that is not diskless has nothing there
cp "$broot/etc/os-release" "$work/osr.keep"
echo 'ID=debian' >"$broot/etc/os-release"
PATH="$work/mbin:$PATH" deploy_backup --backup-look b2 >/dev/null
assert_eq "look: not diskless, nothing noted" "no no" "$([ -e "$work/b-store/b2/self/state/medium/look" ] && echo yes || echo no) $([ -e "$work/b-store/b2/self/state/volumes/list" ] && echo yes || echo no)"
cp "$work/osr.keep" "$broot/etc/os-release"
PATH="$work/mbin:$PATH" deploy_backup --backup-look b2 >/dev/null
# --backup-tools: what backups need, installed as root when it lacks
mkdir -p "$work/tbin"
cat >"$work/tbin/apk" <<'STUB'
#!/bin/sh
echo "apk $*" >>"$TOOLS_LOG"
if [ -n "${APK_FAIL:-}" ]; then
    echo "ERROR: unable to select packages:"
    echo "  partclone (no such package):"
    exit 1
fi
STUB
cat >"$work/tbin/lbu" <<'STUB'
#!/bin/sh
echo "lbu $*" >>"$TOOLS_LOG"
STUB
chmod +x "$work/tbin/apk" "$work/tbin/lbu"
TOOLS_LOG="$work/tools.log"
export TOOLS_LOG
assert_contains "tools: all there" "$(PATH="$work/tbin:$work/mbin:$PATH" deploy_backup --backup-tools b2)" "==> b2: partclone and sfdisk are there"
assert_eq "tools: nothing installed" no "$([ -e "$work/tools.log" ] && echo yes || echo no)"
tout=$(PATH="$work/tbin:$PATH" deploy_backup --backup-tools b2)
assert_contains "tools: partclone installed, lbu commit" "$tout" "==> b2: installed partclone"
assert_contains "tools: lbu commit done" "$tout" ", lbu commit done"
assert_contains "tools: what ran" "$(cat "$work/tools.log")" "apk add partclone"
assert_contains "tools: lbu" "$(cat "$work/tools.log")" "lbu commit"
rm -f "$work/tools.log"
assert_not_contains "tools: --no-lbu-commit" "$(PATH="$work/tbin:$PATH" deploy_backup --backup-tools --no-lbu-commit b2)" "lbu commit done"
assert_eq "tools: no lbu then" "" "$(grep lbu "$work/tools.log")"
tout=$(APK_FAIL=1 PATH="$work/tbin:$PATH" deploy_backup --backup-tools b2)
rc=$?
assert_contains "tools: apk fails" "$tout" "==> b2: not installed: apk add partclone"
assert_contains "tools: the repository" "$tout" "partclone is in the community repository: is it in /etc/apk/repositories?"
assert_rc "tools: failed" 1
rm -f "$work/tools.log"

# --only: besides the settings what is named, and nothing else
bout=$(PATH="$work/mbin:$PATH" deploy_backup --backup --only=b2:vg0/lv_images b2)
assert_contains "only: the volume" "$bout" "==> b2: volume vg0/lv_images saved"
assert_contains "only: the medium is left out, and that it changed is said" "$bout" "==> b2: boot medium left out; it changed since its backup of"
assert_eq "only: no medium fetched" "$mkept" "$(find "$work/b-store/b2/self" -path '*/medium/medium.tar' -exec stat -c %i {} + | sort -u | grep -c .)"
bout=$(PATH="$work/mbin:$PATH" deploy_backup --backup --only=b2:medium b2)
assert_contains "only: the medium" "$bout" "==> b2: boot medium saved ("
assert_not_contains "only: no volume" "$bout" "volume vg0/lv_images saved"
bout=$(PATH="$work/mbin:$PATH" deploy_backup --backup --only= b2)
assert_not_contains "only nothing: the settings alone" "$bout" "boot medium saved"
assert_contains "only: what it takes" "$(deploy_backup --backup '--only=a b' b2)" "--only= takes medium, VG/LV, a path of BACKUP_EXTRA, -system (the system left out), each also as HOST:..."
# The preset of a host: after how many days each part is taken again by
# a backup that was not told what to take (d in the dialog of p sets it)
printf 'days vg0/lv_images never\n' >"$work/b-store/b2/self/state/preset"
bout=$(PATH="$work/mbin:$PATH" deploy_backup --backup --preset b2)
assert_contains "preset: a volume that is never taken by itself" "$bout" "==> b2: volume vg0/lv_images (ext4, 20.0G): never taken by the preset of the host; its backup is 0 day(s) old"
assert_not_contains "preset: it is not taken" "$bout" "volume vg0/lv_images saved"
assert_contains "preset: the medium at every backup" "$bout" "==> b2: boot medium unchanged since"
rm -rf "$work/b-store/b2/self/state/volumes/vg0__lv_images"
assert_contains "preset: never, and no backup of it at all" "$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)" "==> b2: in no backup: the volume vg0/lv_images (ext4, 20.0G) is never taken by the preset of the host, and was never taken"
printf 'days vg0/lv_images 30\n' >"$work/b-store/b2/self/state/preset"
assert_contains "preset: never taken is due" "$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)" "==> b2: volume vg0/lv_images saved"
assert_contains "preset: not again within its days" "$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)" "not taken now, its backup is 0 day(s) old (every 30 by the preset)"
# Its days are over: 31 days ago
vstate="$work/b-store/b2/self/state/volumes/vg0__lv_images/state"
sed "s/^at=.*/at=$(($(date +%s) - 31 * 86400))/" "$vstate" >"$vstate.new" && mv "$vstate.new" "$vstate"
assert_contains "preset: taken again after its days" "$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)" "==> b2: volume vg0/lv_images saved"
printf 'days vg0/lv_images 0\n' >"$work/b-store/b2/self/state/preset"
assert_contains "preset: 0 days is every backup" "$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)" "==> b2: volume vg0/lv_images saved"
# The medium has days as well: not fetched before they are over, though
# it changed, and that is said
printf 'days medium 5\ndays vg0/lv_images never\n' >"$work/b-store/b2/self/state/preset"
echo kernel-preset >"$broot/media/usb/boot/vmlinuz-lts"
bout=$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)
assert_contains "preset: the medium within its days" "$bout" "==> b2: boot medium left out (by the preset: every 5 day(s)); it changed since its backup of"
printf 'days medium never\n' >"$work/b-store/b2/self/state/preset"
assert_contains "preset: the medium never by itself" "$(PATH="$work/mbin:$PATH" deploy_backup --backup b2)" "==> b2: boot medium left out (by the preset: never); it changed"
assert_contains "preset: named all the same" "$(PATH="$work/mbin:$PATH" deploy_backup --backup --only=medium b2)" "==> b2: boot medium saved ("
rm -f "$work/b-store/b2/self/state/preset"
echo kernel-nopreset >"$broot/media/usb/boot/vmlinuz-lts"
assert_contains "no preset: the medium at every backup" "$(PATH="$work/mbin:$PATH" deploy_backup --backup b2 | paste -s -d '|' -)" "boot medium saved ("
# The tree of backups: HOST/self, HOST/vm/NAME for a guest, whether its
# name is on one line or more; kept as before (under its key) is moved
# there once, and made runs
cp "$work/b-hosts.conf" "$work/b-hosts.keep"
printf 'g1 root@10.0.0.1 on=b1\nha root@10.0.0.1 on=b1\nha root@10.0.0.2 on=b2\n' >>"$work/b-hosts.conf"
mkdir -p "$work/b-store/g1"
echo old >"$work/b-store/g1/marker"
echo "file=20261201-000000.tar.gz" >"$work/b-store/g1/state"
cp "$work/b-store/b1/self/latest/system.tar.gz" "$work/b-store/g1/20261201-000000.tar.gz"
assert_eq "backup tree: where each host has its backups" "b1 b1/self|b2 b2/self|g1 b1/vm/g1|ha-b1 b1/vm/ha|ha-b2 b2/vm/ha" \
    "$(deploy_backup --export | sed -n 's/^bkdir\t//p' | cut -f 1,2 | tr '\t' ' ' | sort | paste -s -d '|' -)"
assert_eq "backup tree: an old one moved" "old" "$(cat "$work/b-store/b1/vm/g1/state/marker" 2>/dev/null)"
assert_eq "backup tree: not kept under the name" no "$([ -e "$work/b-store/g1" ] && echo yes || echo no)"
assert_contains "backup tree: an old one made a run" "$(cat "$work/b-store/b1/vm/g1/20261201-000000/MANIFEST")" "system.tar.gz	migrated	20261201-000000"
deploy_backup --backup g1 >/dev/null
assert_eq "backup tree: a guest's run there" 2 "$(find "$work/b-store/b1/vm/g1" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' | grep -c .)"
assert_eq "backup tree: latest" yes "$([ -f "$work/b-store/b1/vm/g1/latest/MANIFEST" ] && echo yes || echo no)"
# A guest on another host now: its backups along
sed 's/^g1 root@10.0.0.1 on=b1$/g1 root@10.0.0.1 on=b2/' "$work/b-hosts.conf" >"$work/b-hosts.new"
deploy_backup --hosts-put - <"$work/b-hosts.new" >/dev/null
assert_eq "backup tree: moved with its host" yes "$([ -d "$work/b-store/b2/vm/g1/state" ] && [ ! -e "$work/b-store/b1/vm/g1" ] && echo yes || echo no)"
rm -rf "$work/b-store/b1/vm" "$work/b-store/b2/vm"
cp "$work/b-hosts.keep" "$work/b-hosts.conf"
# BACKUP_EXTRA: each path a tar.gz of its own, looked at by the look before
# a backup, fetched only when it changed; one that is not there is said
mkdir -p "$broot/srv/www/img"
echo page >"$broot/srv/www/index.html"
echo logo >"$broot/srv/www/img/logo.png"
mkdir -p "$broot/etc/autoupgrade"
echo 'BACKUP_EXTRA="/srv/www /nothere"' >"$broot/etc/autoupgrade/autoupgrade.conf"
deploy_backup --backup-look b1 >/dev/null
assert_eq "extra: the look lists the paths, one that is not there with -" "/srv/www|/nothere	-" \
    "$(cut -f 1 "$work/b-store/b1/self/state/extra/list" | head -n 1)|$(tail -n 1 "$work/b-store/b1/self/state/extra/list")"
bout=$(deploy_backup --backup b1)
rc=$?
assert_contains "extra: saved on its own" "$bout" "==> b1: /srv/www saved ("
assert_contains "extra: one that is not there is no backup" "$bout" "==> b1: no backup of /nothere: BACKUP_EXTRA names it, and it is not there on the host"
assert_rc "extra: a path not there fails the backup" 1
xfile=$(find "$work/b-store/b1/self/latest/extra/" -name 'srv__www.tar.gz')
assert_contains "extra: what it holds" "$(tar -tzf "$xfile")" "srv/www/img/logo.png"
assert_eq "extra: only that path" 0 "$(tar -tzf "$xfile" | grep -vc '^srv/www')"
assert_eq "extra: private" "600" "$(stat -c %a "$xfile")"
echo 'BACKUP_EXTRA="/srv/www"' >>"$broot/etc/autoupgrade/autoupgrade.conf"
assert_contains "extra: unchanged, nothing sent" "$(deploy_backup --backup b1)" "==> b1: /srv/www unchanged since"
echo page2 >"$broot/srv/www/index.html"
assert_contains "extra: changed, fetched" "$(deploy_backup --backup b1)" "==> b1: /srv/www saved ("
assert_eq "extra: both in the runs" 2 "$(find "$work/b-store/b1/self" -path '*/extra/srv__www.tar.gz' -exec stat -c %i {} + | sort -u | grep -c .)"
# The runs kept: --keep for this backup, the oldest go
echo page3 >"$broot/srv/www/index.html"
deploy_backup --backup --keep=b1:1 b1 >/dev/null
assert_eq "extra: one run kept" 1 "$(backups_of b1)"
assert_eq "extra: and its copy only" 1 "$(find "$work/b-store/b1/self" -path '*/extra/srv__www.tar.gz' -exec stat -c %i {} + | sort -u | grep -c .)"
# Named or not with --only, its days in the preset
echo page4 >"$broot/srv/www/index.html"
assert_contains "extra: left out by --only" "$(deploy_backup --backup --only=b1:medium b1)" "==> b1: /srv/www: not taken now"
assert_contains "extra: named by --only" "$(deploy_backup --backup --only=b1:/srv/www b1)" "==> b1: /srv/www saved"
printf 'days /srv/www never\n' >"$work/b-store/b1/self/state/preset"
echo page5 >"$broot/srv/www/index.html"
assert_contains "extra: never by the preset" "$(deploy_backup --backup b1)" "==> b1: /srv/www: never taken by the preset of the host"
rm -f "$work/b-store/b1/self/state/preset"
assert_contains "extra: in the list of backups" "$(deploy_backup --backups b1)" "extra/srv__www.tar.gz"
# The host reads no path its own settings do not name, whatever it is asked
eval "$(sed -n '/^remote_ssh_code() {/,/^SCRIPT$/p' "$top/tools/deploy.sh"; echo '}')"
xout=$(eval "$(sed -n '/^remote_extra_script() {/,/^SCRIPT$/p' "$top/tools/deploy.sh"; echo '}')"; remote_extra_script | ROOT="$broot" MODE=take XPATH=/etc LAST="" sh 2>&1)
assert_contains "extra: a path not named is not read" "$xout" "#error /etc is not named in BACKUP_EXTRA of this host"
# Root's .ssh is in every backup, whatever BACKUP_PATHS says: with its keys
# for a control center that is root there, and through the gate (KEYS not
# set) only the lists. Taken here by the scripts of the host themselves
sr="$work/sshroot"
mkdir -p "$sr/etc/autoupgrade" "$sr/root/.ssh/sockets" "$sr/proc"
echo shost >"$sr/etc/hostname"
echo 'ID=debian' >"$sr/etc/os-release"
printf '/dev/sda1 / ext4 rw 0 0\n' >"$sr/proc/mounts"
echo "ssh-ed25519 AAAA me@laptop" >"$sr/root/.ssh/authorized_keys"
echo "10.0.0.1 ssh-ed25519 AAAA" >"$sr/root/.ssh/known_hosts"
echo "Host x" >"$sr/root/.ssh/config"
echo other >"$sr/root/notes"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nSECRET-ONE\n' >"$sr/root/.ssh/id_ed25519"
echo "ssh-ed25519 AAAA root@shost" >"$sr/root/.ssh/id_ed25519.pub"
printf -- '-----BEGIN RSA PRIVATE KEY-----\nSECRET-TWO\n' >"$sr/root/.ssh/old key (1)"
printf 'SECRET-THREE\n' >"$sr/root/.ssh/.hidden"
printf 'SECRET-FOUR\n' >"$sr/root/.ssh/sockets/x"
mkfifo "$sr/root/.ssh/master"

# ssh_take SCRIPT KEYS [PATH [LAST]] - what the host sends, its head in
# ssh.head and the names of the archive in ssh.names, all of it unpacked
ssh_take() {
    (
        eval "$(sed -n "/^remote_$1_script() {/,/^SCRIPT\$/p" "$top/tools/deploy.sh"; echo '}')"
        # The shell may be two words (busybox ash)
        # shellcheck disable=SC2086
        "remote_$1_script" | env ${2:+KEYS="$2"} ROOT="$sr" MODE=take XPATH="${3:-}" LAST="${4:-}" $AU_TEST_SHELL >"$work/ssh.out" 2>"$work/ssh.err"
    )
    sed '/^#data$/q' "$work/ssh.out" >"$work/ssh.head" 2>/dev/null
    rm -rf "$work/ssh.un"
    mkdir -p "$work/ssh.un"
    sed '1,/^#data$/d' "$work/ssh.out" >"$work/ssh.tgz"
    tar -tzf "$work/ssh.tgz" 2>/dev/null | grep '\.ssh/.' | sed 's|^\./||; s|/$||' | LC_ALL=C sort | paste -s -d '|' - >"$work/ssh.names"
    tar -C "$work/ssh.un" -xzf "$work/ssh.tgz" 2>/dev/null
}

# ssh_secrets - how many files with a secret came
ssh_secrets() {
    grep -r -l SECRET "$work/ssh.un" 2>/dev/null | grep -c .
}
ssh_take backup 1
assert_eq "root's .ssh: all of it to a control center that is root" \
    "root/.ssh/.hidden|root/.ssh/authorized_keys|root/.ssh/config|root/.ssh/id_ed25519|root/.ssh/id_ed25519.pub|root/.ssh/known_hosts|root/.ssh/old key (1)|root/.ssh/sockets|root/.ssh/sockets/x" "$(cat "$work/ssh.names")"
assert_not_contains "root's .ssh: nothing to tell then" "$(cat "$work/ssh.head")" "#note"
assert_eq "root's .ssh: not the rest of /root" no "$([ -e "$work/ssh.un/root/notes" ] && echo yes || echo no)"
ssh_sum=$(sed -n 's/^#sum //p' "$work/ssh.head")
ssh_take backup ""
assert_eq "root's .ssh through the gate: the lists only" "root/.ssh/authorized_keys|root/.ssh/config|root/.ssh/known_hosts" "$(cat "$work/ssh.names")"
assert_eq "root's .ssh through the gate: no secret" 0 "$(ssh_secrets)"
assert_contains "root's .ssh through the gate: told" "$(cat "$work/ssh.head")" "#note of root's .ssh not in it, keys are not sent through the gate:"
assert_contains "root's .ssh through the gate: which" "$(cat "$work/ssh.head")" " id_ed25519 "
assert_not_contains "root's .ssh through the gate: not its public half" "$(cat "$work/ssh.head")" "id_ed25519.pub"
assert_contains "root's .ssh through the gate: kept to know them by" "$(cat "$work/ssh.un/run/autoupgrade-backup/root-ssh.left-out")" "id_ed25519 "
assert_eq "root's .ssh: another sum than with the keys" yes "$([ "$ssh_sum" != "$(sed -n 's/^#sum //p' "$work/ssh.head")" ] && echo yes || echo no)"
ssh_take backup "" "" "$(sed -n 's/^#sum //p' "$work/ssh.head")"
assert_contains "root's .ssh through the gate: unchanged" "$(cat "$work/ssh.out")" "#same"

# A list that has a key in it is none
cp "$sr/root/.ssh/config" "$work/ssh.config"
printf -- '-----BEGIN PRIVATE KEY-----\nSECRET-FIVE\n' >>"$sr/root/.ssh/config"
ssh_take backup ""
assert_eq "root's .ssh through the gate: a key in a list" "0 root/.ssh/authorized_keys|root/.ssh/known_hosts" "$(ssh_secrets) $(cat "$work/ssh.names")"
cp "$work/ssh.config" "$sr/root/.ssh/config"

# Named by the settings of the host: the keys stay there all the same
echo 'BACKUP_PATHS="/etc /root"' >"$sr/etc/autoupgrade/autoupgrade.conf"
ssh_take backup ""
assert_eq "root's .ssh through the gate: /root in BACKUP_PATHS" "0 yes" "$(ssh_secrets) $([ -e "$work/ssh.un/root/notes" ] && echo yes || echo no)"
echo 'BACKUP_PATHS="/etc /root/.ssh/id_ed25519"' >"$sr/etc/autoupgrade/autoupgrade.conf"
ssh_take backup ""
assert_eq "root's .ssh through the gate: a key in BACKUP_PATHS" 0 "$(ssh_secrets)"
echo 'BACKUP_EXTRA="/ /root /root/.ssh /root/.ssh/id_ed25519"' >"$sr/etc/autoupgrade/autoupgrade.conf"

for ssh_p in / /root /root/.ssh; do
    ssh_take extra "" "$ssh_p"
    assert_eq "root's .ssh through the gate: $ssh_p of BACKUP_EXTRA" "0 1" "$(ssh_secrets) $(find "$work/ssh.un" -name authorized_keys | grep -c .)"
    ssh_take extra 1 "$ssh_p"
    assert_eq "root's .ssh as root: $ssh_p of BACKUP_EXTRA" 4 "$(ssh_secrets)"
done

ssh_take extra "" /root/.ssh/id_ed25519
assert_contains "root's .ssh through the gate: a key of BACKUP_EXTRA" "$(cat "$work/ssh.out")" "#error /root/.ssh/id_ed25519 is a key of root's ssh: it is not sent through the gate"
assert_not_contains "root's .ssh through the gate: nor its content" "$(cat "$work/ssh.out")" "SECRET"
rm -rf "$sr/root/.ssh"
rm -f "$sr/etc/autoupgrade/autoupgrade.conf"
ssh_take backup ""
assert_eq "no .ssh of root: a backup as ever" "tar" "$(sed -n 's/^#kind //p' "$work/ssh.head")"
assert_not_contains "no .ssh of root: nothing told" "$(cat "$work/ssh.head")" "#note"
# / as a path of BACKUP_EXTRA: the file system of / alone, without what
# is no state of the system
xr="$work/xroot"
mkdir -p "$xr/etc/autoupgrade" "$xr/proc" "$xr/tmp" "$xr/usr/local/bin" "$xr/var/cache/apk" "$xr/home/u/a b" "$xr/dev" "$xr/var/tmp" "$xr/lost+found"
echo 'BACKUP_EXTRA="/ /usr/local /nothere"' >"$xr/etc/autoupgrade/autoupgrade.conf"
echo x >"$xr/tmp/junk"
echo y >"$xr/usr/local/bin/tool"
echo z >"$xr/home/u/a b/a file"
echo c >"$xr/var/cache/apk/pkg.apk"
echo s >"$xr/swapfile"
printf 'Filename Type Size Used Priority\n/swapfile file 4 0 -2\n' >"$xr/proc/swaps"
printf '/dev/sda1 / ext4 rw 0 0\n/dev/sda2 /home ext4 rw 0 0\nproc /proc proc rw 0 0\n' >"$xr/proc/mounts"
# xextra MODE [PATH [LAST]] - the script of the host on that root
xextra() {
    (
        eval "$(sed -n '/^remote_extra_script() {/,/^SCRIPT$/p' "$top/tools/deploy.sh"; echo '}')"
        remote_extra_script | ROOT="$xr" MODE="$1" XPATH="${2:-}" LAST="${3:-}" sh 2>/dev/null
    )
}
xout=$(xextra look)
assert_contains "extra /: looked at, by what its file system uses" "$xout" "#extra / "
assert_contains "extra /: a path on its file system is in it" "$xout" "#skip /usr/local it is in the backup of /"
assert_contains "extra /: a path that is not there is still said" "$xout" "#extra /nothere -"
xextra take / >"$work/xroot.out"
xlist=$(sed '1,/^#data$/d' "$work/xroot.out" | tar -tzf - 2>/dev/null | sort | tr '\n' ' ')
assert_contains "extra /: a file of the system" "$xlist" "./usr/local/bin/tool"
assert_contains "extra /: a name with a space" "$xlist" "./home/u/a b/a file"
assert_contains "extra /: a directory left out is there itself" "$xlist" " ./tmp"
assert_not_contains "extra /: not what is in /tmp" "$xlist" "junk"
assert_not_contains "extra /: not the package cache" "$xlist" "pkg.apk"
assert_not_contains "extra /: not a swap file" "$xlist" "swapfile"
assert_not_contains "extra /: not what is in /proc" "$xlist" "proc/swaps"
assert_contains "extra /: the other file systems are named" "$(sed -n '/^#data$/q;p' "$work/xroot.out")" "#others /home"
xsum=$(sed -n 's/^#sum //p' "$work/xroot.out" | head -n 1)
assert_contains "extra /: unchanged, by names, sizes and times" "$(xextra take / "$xsum" | head -n 3)" "#same"
echo more >"$xr/tmp/junk2"
assert_contains "extra /: what is left out does not count" "$(xextra take / "$xsum" | head -n 3)" "#same"
echo new >"$xr/etc/new.conf"
assert_not_contains "extra /: a new file counts" "$(xextra take / "$xsum" | head -n 3)" "#same"
rm -f "$xr/etc/new.conf" "$xr/tmp/junk2"
# A df that breaks the line after a long device name (/ on a volume): the
# size is still read, the path is not dropped
mkdir -p "$work/xdf"
cat >"$work/xdf/df" <<'STUB'
#!/bin/sh
# Stand-in: one line with -P, the name on a line of its own without
case " $* " in
*" -kP "* | *" -P "*) printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/mapper/vg_md0-lv_nvmehost--disk 6061632 1234567 4500000 22%% /\n' ;;
*) printf 'Filesystem           1K-blocks      Used Available Use%% Mounted on\n/dev/mapper/vg_md0-lv_nvmehost--disk\n                       6061632   1234567   4500000  22%% /\n' ;;
esac
STUB
chmod +x "$work/xdf/df"
assert_contains "extra /: its size from a df that breaks lines" "$(PATH="$work/xdf:$PATH" xextra look)" "#extra / 1234567"
# A tar that cannot stay on one file system (busybox) is given the names
mkdir -p "$work/xtar"
cat >"$work/xtar/tar" <<STUB
#!/bin/sh
# Stand-in: the tar there is, without --one-file-system, --xattrs, --acls
for a in "\$@"; do

    case "\$a" in
    --one-file-system | --xattrs | --acls)
        echo "tar: unrecognized option \$a" >&2
        exit 1
        ;;
    esac
done

exec "$(command -v tar)" "\$@"
STUB
chmod +x "$work/xtar/tar"
xlist2=$(PATH="$work/xtar:$PATH" xextra take / | sed '1,/^#data$/d' | tar -tzf - 2>/dev/null | sort | tr '\n' ' ')
assert_eq "extra /: the same from a tar that is given the names" "$xlist" "$xlist2"
# A system that runs in memory has no / to take
printf 'tmpfs / tmpfs rw 0 0\n' >"$xr/proc/mounts"
xout=$(xextra look)
assert_contains "extra /: not on a diskless system" "$xout" "#skip / the root of this system is in memory (diskless): its boot medium is its backup"
assert_contains "extra /: its other paths are taken as before" "$xout" "#extra /usr/local "
assert_contains "extra /: asked for all the same" "$(xextra take /)" "#error the root of this system is in memory"
# / alone there: /usr/local is taken as when nothing is named
echo 'BACKUP_EXTRA="/"' >"$xr/etc/autoupgrade/autoupgrade.conf"
assert_contains "extra /: alone on a diskless system, /usr/local as by default" "$(xextra look)" "#extra /usr/local "
assert_contains "extra /: and that one is read then" "$(xextra take /usr/local | head -n 1)" "#sum "
echo 'BACKUP_EXTRA="/ /usr/local /nothere"' >"$xr/etc/autoupgrade/autoupgrade.conf"
printf '/dev/sda1 / ext4 rw 0 0\n/dev/sda2 /home ext4 rw 0 0\n' >"$xr/proc/mounts"
# Fetched: a part of its own, the paths it holds said, the other file
# systems noted
echo 'BACKUP_EXTRA="/ /usr/local"' >"$xr/etc/autoupgrade/autoupgrade.conf"
bout=$(
    broot="$xr"
    deploy_backup --backup --only=/,-system b1
)
assert_contains "extra /: saved" "$bout" "==> b1: / saved"
assert_contains "extra /: the file systems that are not in it" "$bout" "not in it, file systems of their own: /home"
assert_contains "extra /: a path in it is not taken on its own" "$bout" "==> b1: /usr/local: not taken on its own: it is in the backup of /"
assert_contains "extra /: in the list of backups" "$(deploy_backup --backups b1)" "extra/_root.tar.gz"
assert_eq "extra /: what is named and not taken is kept for the dialog" "/usr/local	it is in the backup of /" "$(cat "$work/b-store/b1/self/state/extra/skip" 2>/dev/null)"
# The system left out: the host is still asked what it is, nothing comes
bsys=$(backups_of b1)
assert_contains "system left out by --only" "$(deploy_backup --backup --only=b1:-system b1)" "==> b1: system: not taken now, its backup is 0 day(s) old"
printf 'days system never\n' >"$work/b-store/b1/self/state/preset"
assert_contains "system never by the preset" "$(deploy_backup --backup b1)" "==> b1: system: never taken by the preset of the host"
assert_eq "system: no run made" "$bsys" "$(backups_of b1)"
assert_contains "system: named by --only, taken whatever the preset" "$(deploy_backup --backup --only=b1:medium b1)" "==> b1: unchanged since"
rm -f "$work/b-store/b1/self/state/preset"
# Without BACKUP_EXTRA: /usr/local when it is there; "" takes none
echo 'REBOOT=no' >"$broot/etc/autoupgrade/autoupgrade.conf"
mkdir -p "$broot/usr/local/bin"
echo tool >"$broot/usr/local/bin/tool"
deploy_backup --backup-look b1 >/dev/null
assert_eq "extra: /usr/local by default" "/usr/local" "$(cut -f 1 "$work/b-store/b1/self/state/extra/list")"
rm -rf "${broot:?}/usr/local"
deploy_backup --backup-look b1 >/dev/null
assert_eq "extra: the default not there is no error" no "$([ -f "$work/b-store/b1/self/state/extra/list" ] && echo yes || echo no)"
mkdir -p "$broot/usr/local/bin"
echo 'BACKUP_EXTRA=""' >"$broot/etc/autoupgrade/autoupgrade.conf"
deploy_backup --backup-look b1 >/dev/null
assert_eq "extra: none when set empty" no "$([ -f "$work/b-store/b1/self/state/extra/list" ] && echo yes || echo no)"
rm -rf "${broot:?}/usr/local"
rm -f "$broot/etc/autoupgrade/autoupgrade.conf"
rm -rf "$work/b-store/b1/self/state/extra"

# The snapshot of a guest before its release upgrade (SNAPSHOT=release in
# its settings, no datasets of its own): asked of the host it is a guest
# of, of the driver domain a disk is served by, or where snap= says; the
# guest is told with a note
cat >"$work/s-hosts.conf" <<'HOSTS'
sd0     root@10.2.0.1
szfs    root@10.2.0.2
sweb    root@10.2.0.3
sapp    root@10.2.0.4   snap=szfs:tank/vm/app,tank/vm/app-data
salone  root@10.2.0.5
HOSTS
printf 'sd0\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine, Xen dom0\tdaily 03:15 +07\tnext=- domus=szfs,sweb deps=sweb:szfs\n' >"$work/s-status.cache"
sroot="$work/s-root"
mkdir -p "$sroot"
cat >"$work/s-snap" <<STUB
#!/bin/sh
echo "\$*" >>"$work/s-snap.log"

case "\$*" in
sweb) echo "elsewhere szfs /dev/zvol/tank/vm/sweb" ;;
/dev/zvol/tank/vm/sweb) echo "snapshot tank/vm/sweb@autoupgrade-1" ;;
"tank/vm/app tank/vm/app-data") printf 'snapshot tank/vm/app@autoupgrade-1\nsnapshot tank/vm/app-data@autoupgrade-1\n' ;;
*) exit 1 ;;
esac
STUB
cat >"$work/s-run" <<STUB
#!/bin/sh
echo "note: \$(cat "$sroot/run/autoupgrade-snapshot-done" 2>/dev/null)"
rm -f "$sroot/run/autoupgrade-snapshot-done"
echo "Result: OK - stub"
STUB
chmod +x "$work/s-snap" "$work/s-run"
deploy_snap() {
    DEPLOY_HOSTS="$work/s-hosts.conf" DEPLOY_STATUS="${SNAP_STATUS:-$work/s-status.cache}" DEPLOY_LOG="$work/s.log" DEPLOY_ROUTES="$work/s-routes" \
        SSH="${SNAP_SSH:-$AU_FIXTURES/bin/tools/fakessh}" DEPLOY_RUN_CMD="$work/s-run" DEPLOY_SNAPSHOT_CMD="${SNAP_CMD:-$work/s-snap}" \
        DEPLOY_REMOTE_ROOT="$sroot" DESTDIR="$sroot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check "$@" 2>&1
}
rm -f "$work/s-snap.log"
dout=$(deploy_snap --run=release-upgrade --set SNAPSHOT=release sweb)
assert_contains "snapshot before said" "$dout" "Snapshot before the release upgrade"
assert_contains "snapshot on the driver domain" "$dout" "  tank/vm/sweb@autoupgrade-1 (on szfs)"
assert_contains "snapshot note for the guest" "$dout" "note: tank/vm/sweb@autoupgrade-1 (on szfs)"
assert_eq "snapshot asked the dom0, then the driver domain" "sweb|/dev/zvol/tank/vm/sweb" "$(paste -s -d '|' "$work/s-snap.log")"
assert_eq "snapshot noted for the guest" "sweb szfs tank/vm/sweb@autoupgrade-1" "$(awk -F '\t' '{ print $2, $3, $4 }' "$work/s-status.cache.snapshots")"
# A volume the holder leaves out (swap): said, and no failure
cat >"$work/s-snap2" <<STUB
#!/bin/sh
case "\$*" in
sweb) printf 'elsewhere szfs /dev/zvol/tank/vm/sweb\nelsewhere szfs /dev/zvol/tank/swaps/sweb\n' ;;
/dev/zvol/tank/vm/sweb) echo "snapshot tank/vm/sweb@autoupgrade-2" ;;
/dev/zvol/tank/swaps/sweb) echo "skipped tank/swaps/sweb" ;;
*) exit 1 ;;
esac
STUB
chmod +x "$work/s-snap2"
dout=$(SNAP_CMD="$work/s-snap2" deploy_snap --run=release-upgrade sweb)
assert_contains "snapshot: the swap is left out" "$dout" "  tank/swaps/sweb left out (SNAPSHOT_EXCLUDE on szfs)"
assert_contains "snapshot: the disk is taken" "$dout" "  tank/vm/sweb@autoupgrade-2 (on szfs)"
assert_not_contains "snapshot: a volume left out is no failure" "$dout" "no snapshot was taken"
assert_eq "snapshot noted: not the one left out" "tank/vm/sweb@autoupgrade-1|tank/vm/sweb@autoupgrade-2" \
    "$(awk -F '\t' '{ print $4 }' "$work/s-status.cache.snapshots" | paste -s -d '|' -)"
# Disks of the machine passed through whole, on the dom0 and on the driver
# domain: left out, said, no failure
cat >"$work/s-snap3" <<STUB
#!/bin/sh
case "\$*" in
sweb) printf 'passthrough /dev/disk/by-id/wwn-1\nelsewhere szfs /dev/zvol/tank/vm/sweb\nelsewhere szfs /dev/disk/by-id/wwn-2\n' ;;
/dev/zvol/tank/vm/sweb) echo "snapshot tank/vm/sweb@autoupgrade-3" ;;
/dev/disk/by-id/wwn-2) echo "passthrough /dev/disk/by-id/wwn-2" ;;
*) exit 1 ;;
esac
STUB
chmod +x "$work/s-snap3"
dout=$(SNAP_CMD="$work/s-snap3" deploy_snap --run=release-upgrade sweb)
assert_contains "snapshot passthrough: on the dom0" "$dout" "/dev/disk/by-id/wwn-1 left out: a disk of its own on "
assert_contains "snapshot passthrough: on the driver domain" "$dout" "/dev/disk/by-id/wwn-2 left out: a disk of its own on szfs, passed through whole (no snapshot of it there)"
assert_contains "snapshot passthrough: the rest taken" "$dout" "  tank/vm/sweb@autoupgrade-3 (on szfs)"
assert_not_contains "snapshot passthrough: no failure" "$dout" "no snapshot was taken"
# The details: whether a release upgrade takes one, the latest, the way back
eval "$(sed -n '/^center_snap_table() {/,/^}/p; /^center_snap_parts() {/,/^}/p; /^snapshots_file() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/cs"
{
    printf 'gfw\t-\tok\t-\t-\tcache\t-\tnext=- snap=release snapown=0 snaps=-\t\n'
    printf 'gzfs\t-\tok\t-\t-\tcache\t-\tnext=- snap=no snapown=0 snaps=root/vm/fw@autoupgrade-20261201-101500,root/vm/fw@autoupgrade-20261202-181312 logat=1796300000\t\n'
    printf 'gown\t-\tok\t-\t-\tcache\t-\tnext=- snap=release snapown=2 snaps=rpool/ROOT@autoupgrade-20261101-000000,rpool/ROOT@autoupgrade-20261130-120000,rpool/var@autoupgrade-20261130-120000\t\n'
    printf 'gold\t-\tok\t-\t-\tcache\t-\tnext=- domus=a\t\n'
} >"$work/cs/c.rows"
{
    printf '1796000000\tgfw\tgzfs\troot/vm/fw@autoupgrade-20261125-090000\n'
    printf '1796227992\tgfw\tgzfs\troot/vm/fw@autoupgrade-20261202-181312\n'
    printf '1796227994\tgfw\tgzfs\troot/vm/fw-data@autoupgrade-20261202-181314\n'
} >"$work/cs/status.snapshots"
snap_table() {
    stage="$work/cs" DEPLOY_STATUS="$work/cs/status" center_snap_table | awk -F '\t' -v n="$1" '$1 == n { print $2 ": " $3 }' | paste -s -d '|' -
}
# shellcheck disable=SC2317,SC2329
status_used() { :; }
# shellcheck disable=SC2317,SC2329
status_file() { printf '%s' "$DEPLOY_STATUS"; }
assert_eq "details: a guest, the latest taken for it and the way back" \
    "Taken: before a release upgrade, on the host that holds its disks|Latest: 2026-12-02 18:13 UTC  root/vm/fw@autoupgrade-20261202-181312 on gzfs|: 2026-12-02 18:13 UTC  root/vm/fw-data@autoupgrade-20261202-181314 on gzfs (no longer there)|Roll back: on gzfs, with gfw stopped: zfs rollback root/vm/fw@autoupgrade-20261202-181312" \
    "$(snap_table gfw)"
# The holder asked before it was taken cannot say it is gone
sed -i 's/logat=1796300000/logat=1796227000/' "$work/cs/c.rows"
assert_not_contains "details: an answer from before it is no gone" "$(snap_table gfw)" "no longer there"
sed -i 's/logat=1796227000/logat=1796300000/' "$work/cs/c.rows"
assert_eq "details: the host that holds them" \
    "Taken: not before a release upgrade (SNAPSHOT=no in its settings)|Held here: 2 of autoupgrade, the newest of 2026-12-02 18:13 UTC" "$(snap_table gzfs)"
assert_eq "details: a host with datasets of its own" \
    "Taken: before a release upgrade, of its own datasets (2)|In it: it says which with autoupgrade 0.9.173 or newer: deploy to it, then r|Held here: 3 of autoupgrade, the newest of 2026-11-30 12:00 UTC|Latest: 2026-11-30 12:00 UTC  rpool/ROOT@autoupgrade-20261130-120000|: 2026-11-30 12:00 UTC  rpool/var@autoupgrade-20261130-120000|Roll back: on gown: zfs rollback rpool/ROOT@autoupgrade-20261130-120000" \
    "$(snap_table gown)"
assert_eq "details: a host from before says nothing" "" "$(snap_table gold)"
unset -f status_used status_file
# The overview's SNAP column: on (green when it is known who takes the
# snapshot, yellow with a note when not), off, or not said
{
    printf 'sd0\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine, Xen dom0\tdaily 03:15 +07\tnext=- domus=szfs,sweb deps=sweb:szfs snap=release snapown=1 snaps=-\n'
    printf 'szfs\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine\tnone\tnext=- snap=no snapown=0 snaps=-\n'
    printf 'sweb\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine\tnone\tnext=- snap=release snapown=0 snaps=-\n'
    printf 'sapp\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine\tnone\tnext=- snap=release snapown=0 snaps=-\n'
    printf 'salone\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\tAlpine\tnone\tnext=- snap=release snapown=0 snaps=-\n'
} >"$work/sc-status.cache"
snap_col() {
    DEPLOY_HOSTS="$work/s-hosts.conf" DEPLOY_STATUS="$work/sc-status.cache" DEPLOY_LOG="$work/s.log" \
        $AU_TEST_SHELL "$top/tools/deploy.sh" --export 2>&1 | awk -F '\t' -v n="$1" '$1 == "row" && $2 == n { print $(NF - 1), $NF }'
}
assert_eq "SNAP: a host with datasets of its own" "on -1" "$(snap_col sd0)"
assert_eq "SNAP: off" "off 0" "$(snap_col szfs)"
assert_eq "SNAP: a guest of a host here" "on -1" "$(snap_col sweb)"
assert_eq "SNAP: snap= says where its disks are" "on -1" "$(snap_col sapp)"
assert_eq "SNAP: on, but nobody to take it" "on 1" "$(snap_col salone)"
# A guest that was down when its dom0 was asked (started by hand later):
# on= says whose it is; under a host that holds no guests it says nothing
cp "$work/s-hosts.conf" "$work/s-hosts.keep"
sed -i 's/^salone .*/& on=sd0/' "$work/s-hosts.conf"
assert_eq "SNAP: on= a dom0 that did not name it" "on -1" "$(snap_col salone)"
sed -i 's/on=sd0/on=szfs/' "$work/s-hosts.conf"
assert_eq "SNAP: on= a driver domain of a dom0" "on -1" "$(snap_col salone)"
sed -i 's/on=szfs/on=sapp/' "$work/s-hosts.conf"
assert_eq "SNAP: on= a host that holds no guests" "on 1" "$(snap_col salone)"
mv "$work/s-hosts.keep" "$work/s-hosts.conf"
# A backup that failed: when, as it stays until one went well
mkdir -p "$work/bf-store/salone/self/state"
printf 'checked=1764000000\nerror=no way in\ntried=%s\n' "$(($(date +%s) - 10900))" >"$work/bf-store/salone/self/state/state"
assert_contains "backup failed: when, and what to do" \
    "$(DEPLOY_BACKUPS="$work/bf-store" DEPLOY_HOSTS="$work/s-hosts.conf" DEPLOY_STATUS="$work/sc-status.cache" DEPLOY_LOG="$work/s.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --export 2>&1 | grep '^row	salone	')" \
    "backup failed 3h ago (p tries again): no way in"
assert_contains "SNAP: on, but nobody to take it: said" \
    "$(DEPLOY_HOSTS="$work/s-hosts.conf" DEPLOY_STATUS="$work/sc-status.cache" DEPLOY_LOG="$work/s.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --export 2>&1 | grep '^row	salone	')" \
    "snapshot is on, but no host is known that holds its disks"
# What is in it and what is left out, by which rule: as the host itself
# says it, or the one that holds its disks, and on to a driver domain
mkdir -p "$work/cp"
{
    printf 'd0\t-\tok\t-\t-\tcache\t-\tnext=- snap=no snapown=0 splan=.|=|@swap@|;db|+|tank/vm/db|;DB|-|tank/swap/db|@swap@;db|~|/dev/sdb|;db|0|tank/vm/gone|;db|!|/dev/vg/x|;web|>|/dev/zvol/pool//web|zfs;web|>|/dev/zvol/pool/scratch/web|zfs;web|>|/dev/x|other\t\n'
    printf 'zfs\t-\tok\t-\t-\tcache\t-\tnext=- snap=release snapown=1 snapauto=1 splan=.|=|@/scratch/@|;.|+|zroot/ROOT/a|;.|.|zroot/home|/home\t\n'

    for cp_h in db web down named; do
        printf '%s\t-\tok\t-\t-\tcache\t-\tnext=- snap=release snapown=0\t\n' "$cp_h"
    done

    printf 'off\t-\tok\t-\t-\tcache\t-\tnext=- snap=no snapown=0\t\n'
    printf 'pve\t-\tok\t-\t-\tcache\t-\tnext=- pve=8.4.1\t\nvm\t-\tok\t-\t-\tcache\t-\tnext=- snap=release snapown=0\t\n'
    printf 'olddom\t-\tok\t-\t-\tcache\t-\tnext=-\t\nonold\t-\tok\t-\t-\tcache\t-\tnext=- snap=release snapown=0\t\n'
} >"$work/cp/c.rows"
{
    printf 'host\t0\td0\td0\t-\t-\t\n'
    printf 'host\t1\tzfs\tzfs\t-\t-\td0:zfs\nhost\t1\tdb\tdb\t-\t-\td0:db\nhost\t1\tweb\tweb\t-\t-\td0:web\nhost\t1\tdown\tdown\t-\t-\td0:down\n'
    printf 'host\t1\tvm\tvm\t-\t-\tpve:vm\nhost\t1\tonold\tonold\t-\t-\tolddom:onold\n'
} >"$work/cp/c.tree"
snap_parts() (
    stage="$work/cp"
    # shellcheck disable=SC2317,SC2329
    hosts_scan() { printf 'named root@10.5.0.4 snap=d0:tank/vm/n,/dev/zvol/tank/swap/n\n'; }
    center_snap_parts | awk -F '\t' -v n="$1" '$1 == n { print $2 ": " $3 }' | paste -s -d '|' -
)
assert_eq "snapshot parts: a guest of a dom0" \
    "in: tank/vm/db on d0|out: tank/swap/db on d0 (SNAPSHOT_EXCLUDE there: *swap*)|out: /dev/sdb on d0 (a disk of its own, passed through whole)|bad: tank/vm/gone on d0 does not exist: the snapshot fails|bad: /dev/vg/x on d0 is not on ZFS: the snapshot fails" \
    "$(snap_parts db)"
assert_eq "snapshot parts: disks of a driver domain, by its rules" \
    "in: pool/web on zfs|out: pool/scratch/web on zfs (SNAPSHOT_EXCLUDE there: */scratch/*)|bad: /dev/x is served by other, which is not in the hosts file: snap= on the line of web says where it is" \
    "$(snap_parts web)"
assert_eq "snapshot parts: a host of its own" "in: zroot/ROOT/a|not: zroot/home, mounted on /home" "$(snap_parts zfs)"
assert_eq "snapshot parts: a guest that was down" "unknown: it did not run when d0 was last asked: r on d0 asks again" "$(snap_parts down)"
assert_eq "snapshot parts: named in the hosts file" "in: tank/vm/n on d0 (named by snap=)|out: tank/swap/n on d0 (SNAPSHOT_EXCLUDE there: *swap*)" "$(snap_parts named)"
assert_eq "snapshot parts: a VM of Proxmox" "in: all its disks and its configuration, with qm or pct snapshot on pve" "$(snap_parts vm)"
assert_eq "snapshot parts: a dom0 from before" "unknown: olddom says which with autoupgrade 0.9.173 or newer: deploy to it, then r" "$(snap_parts onold)"
assert_eq "snapshot parts: none where none is taken" "" "$(snap_parts off)"
rm -f "$work/cp/status.snapshots"
cp_table=$(stage="$work/cp" DEPLOY_STATUS="$work/cp/status" center_snap_table | awk -F '\t' '$1 == "db" { print $2 ": " $3 }')
assert_contains "details: what is in it" "$cp_table" "In it: tank/vm/db on d0"
assert_contains "details: what is left out, the label once" "$cp_table" "Left out: tank/swap/db on d0 (SNAPSHOT_EXCLUDE there: *swap*)
: /dev/sdb on d0"
assert_contains "details: what makes it fail" "$cp_table" "Problem: tank/vm/gone on d0 does not exist"
# Guests that do not run: under their host, said with where, and not when
# they answered after that host did. A configuration left on a host the
# guest moved from counts for nothing
printf 'o0 root@10.3.0.1\no1 root@10.3.0.2\noff1 root@10.3.0.3\noff2 root@10.3.0.4\nmoved root@10.3.0.5\n' >"$work/o-hosts.conf"
o_row() {
    printf '%s\t2026-12-29 %s UTC\t%s\t0.9.181 (a)\t%s\tnone\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "${6:-}"
}
{
    o_row o0 10:00 ok "Alpine, Xen dom0" "next=- domus=- offs=!off1,off2,moved"
    o_row o1 10:00 ok "Alpine, Xen dom0" "next=- domus=moved offs=-"
    o_row off1 10:05 unreachable "Alpine, Xen guest (PV)" "next=-" "no answer"
    o_row off2 10:05 ok "Alpine, Xen guest (PV)" "next=-"
    o_row moved 10:05 unreachable "Alpine, Xen guest (PV)" "next=-" "no answer"
} >"$work/o-status.cache"
o_deploy() {
    DEPLOY_HOSTS="$work/o-hosts.conf" DEPLOY_STATUS="$work/o-status.cache" DEPLOY_LOG="$work/s.log" DEPLOY_REMOTE_ROOT="$work/o-root" \
        SSH="$AU_FIXTURES/bin/tools/fakessh" EOL_CHECK=no $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
oout=$(o_deploy --export)
o_notes() {
    printf '%s\n' "$oout" | awk -F '\t' -v n="$1" '$1 == "row" && $2 == n { print $6 "|" $26 "|" $(NF - 2) }'
}
assert_eq "off: under its host, and said" "o0|1:not running on o0 (W starts it)|o0" "$(o_notes off1 | sed 's/ || .*|/|/')"
assert_eq "off: not one that answered since" "o0|" "$(o_notes off2 | cut -d '|' -f 1)|$(o_notes off2 | sed 's/.*|//')"
assert_contains "off: one that moved is as it was" "$(o_notes moved)" "2:unreachable: no answer"
assert_contains "off: its host says which of those that start with it" "$(o_notes o0)" "1:of the guests that start with it these do not run: off1"
# --guest-start NAME: the host it is on is asked, by the name it has there
mkdir -p "$work/o-root/usr/local/sbin"
cat >"$work/o-root/usr/local/sbin/autoupgrade" <<STUB
#!/bin/sh
echo "\$*" >>"$work/o-au.log"
echo "Guests to start"
echo "  [ok]   off1 started"
STUB
chmod +x "$work/o-root/usr/local/sbin/autoupgrade"
rm -f "$work/o-au.log"
oout=$(o_deploy --guest-start off1; echo "rc=$?")
assert_eq "guest start: asked of its host" "--guest-start off1" "$(head -n 1 "$work/o-au.log")"
assert_contains "guest start: went well" "$oout" "rc=0"
assert_eq "guest start: asked until it is up" "off1 start" "$(awk -F '\t' '{ print $1, $4 }' "$work/o-status.cache.rebooting")"
assert_contains "guest start: shown so meanwhile" "$(o_deploy --export | grep '^row	off1	')" "1:starting... "
rm -f "$work/o-au.log" "$work/o-status.cache.rebooting"
oout=$(o_deploy --guest-start moved o1; echo "rc=$?")
assert_contains "guest start: one that runs" "$oout" "moved: it runs on o1:moved"
assert_contains "guest start: no guest" "$oout" "o1: FAILED: no host here says that it has it"
assert_contains "guest start: that is no success" "$oout" "rc=1"
assert_eq "guest start: nobody was asked" no "$([ -e "$work/o-au.log" ] && echo yes || echo no)"
# The box that asks before a release upgrade says host by host whether a
# snapshot is taken first
eval "$(sed -n "/^center_snap_plan() {/,/^}/p; /^awk_newer='/,/^}'\$/p; /^version_newer() {/,/^}/p" "$top/tools/deploy.sh")"
mkdir -p "$work/sp"
awk -F '\t' -v OFS='\t' '{ print $1, $2, $3, $4, $5, "cache", $6, $7, "" }' "$work/sc-status.cache" >"$work/sp/c.rows"
printf 'sold\t-\tok\t-\t-\tcache\t-\tnext=-\t\n' >>"$work/sp/c.rows"
{
    printf 'host\t0\tsd0\tsd0\t-\t-\t\n'
    printf 'host\t1\tsweb\tsweb\t-\t-\tsd0:sweb\n'
    printf 'host\t0\tsalone\tsalone\t-\t-\t\n'
} >"$work/sp/c.tree"
snap_plan() {
    (
        stage="$work/sp"
        access=${PLAN_ACCESS:-root}
        c_build=${PLAN_BUILD:-0.9.29 (abc)}
        S_GOOD="<g>"
        S_WARN="<w>"
        S_OFF="</>"
        # shellcheck disable=SC2317,SC2329
        hosts_scan() { printf 'sapp root@10.5.0.4 snap=szfs:tank/vm/sapp\n'; }
        center_snap_plan "$@" | paste -s -d '|' -
    )
}
assert_eq "plan: yes for a guest of a host here and for own datasets, no where it is off" \
    "Snapshot first:|  <w>no   </>szfs: it is off there (z turns it on)|  <g>yes  </>sd0, its own datasets|  <g>yes  </>sweb, on the host that holds its disks" \
    "$(snap_plan sd0 szfs sweb)"
assert_eq "plan: snap= on its line" "Snapshot first:|  <g>yes  </>sapp, on the host that holds its disks|       in it     tank/vm/sapp on szfs (named by snap=)" "$(snap_plan sapp)"
assert_eq "plan: on, but nobody to take it" "Snapshot first:|  <w>?    </>salone: on, but no host is known that holds its disks: asked again first" "$(snap_plan salone)"
assert_eq "plan: a host that has not said" "Snapshot first:|  <w>?    </>sold: the host has not said (r asks)" "$(snap_plan sold)"
assert_eq "plan: through the gate with a signed build from before" "Snapshot first:|  <w>no   </>sweb: the signed build here is from before 0.9.28" \
    "$(PLAN_ACCESS=gate PLAN_BUILD='0.9.23 (cdc2424)' snap_plan sweb)"
assert_eq "plan: through the gate with a build that knows" "Snapshot first:|  <g>yes  </>sweb, on the host that holds its disks" \
    "$(PLAN_ACCESS=gate PLAN_BUILD='0.9.28 (93062e7)' snap_plan sweb)"
# And what is in it: for a few hosts each volume, for more how many
cp "$work/sp/c.rows" "$work/sp/c.rows.keep"
sed -i 's/^\(sd0\t.*next=-\)/\1 splan=sweb|+|tank\/a|;sweb|-|tank\/swap|@swap@/' "$work/sp/c.rows"
assert_eq "plan: what is in it, for a few hosts" \
    "Snapshot first:|  <g>yes  </>sweb, on the host that holds its disks|       in it     tank/a on sd0|       left out  tank/swap on sd0 (SNAPSHOT_EXCLUDE there: *swap*)" "$(snap_plan sweb)"
assert_contains "plan: what is in it, for many hosts" "$(snap_plan sweb sd0 szfs salone)" "sweb, on the host that holds its disks, 1 in it and 1 left out"
mv "$work/sp/c.rows.keep" "$work/sp/c.rows"
# A host with a newer version than the build deployed from here is not
# one with an older version
eval "$(sed -n "/^awk_newer='/,/^}'\$/p; /^version_newer() {/,/^}/p" "$top/tools/deploy.sh")"
assert_eq "version newer" yes "$(version_newer '0.9.26 (17ae2fc)' '0.9.23 (cdc2424)' && echo yes || echo no)"
assert_eq "version older" no "$(version_newer '0.9.23 (cdc2424)' '0.9.26 (17ae2fc)' && echo yes || echo no)"
assert_eq "version the same, another build" no "$(version_newer '0.9.26 (aaa)' '0.9.26 (bbb)' && echo yes || echo no)"
assert_eq "version by numbers, not by letters" yes "$(version_newer '0.10.0' '0.9.99' && echo yes || echo no)"
assert_eq "version with more parts" yes "$(version_newer '1.0.1' '1.0' && echo yes || echo no)"
sed 's/^salone\t\([^\t]*\)\tok\t0.5.3 (abc)/salone\t\1\tok\t99.1.0 (zzz)/' "$work/sc-status.cache" >"$work/sn-status.cache"
nout=$(DEPLOY_HOSTS="$work/s-hosts.conf" DEPLOY_STATUS="$work/sn-status.cache" DEPLOY_LOG="$work/s.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --export 2>&1)
assert_eq "export: a newer host is not marked older" "99.1.0 0" "$(printf '%s\n' "$nout" | awk -F '\t' '$1 == "row" && $2 == "salone" { print $11, $12 }')"
assert_contains "export: a newer host says so" "$(printf '%s\n' "$nout" | grep '^row	salone	')" "0:newer version than the one deployed from here"
assert_eq "export: an older host is" "0.5.3 1" "$(printf '%s\n' "$nout" | awk -F '\t' '$1 == "row" && $2 == "sweb" { print $11, $12 }')"
assert_contains "export: the version of the program itself" "$(printf '%s\n' "$nout" | grep '^meta	program	')" "$(cat "$top/VERSION") ("
nout=$(DEPLOY_HOSTS="$work/s-hosts.conf" DEPLOY_STATUS="$work/sn-status.cache" DEPLOY_LOG="$work/s.log" SSH="$AU_FIXTURES/bin/tools/fakessh" \
    DEPLOY_REMOTE_ROOT="$sroot" DESTDIR="$sroot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check --outdated --exclude sd0 --exclude szfs --exclude sweb --exclude sapp 2>&1)
assert_contains "outdated: a newer host is left out" "$nout" "Left out, they have a newer version than $(cat "$top/VERSION") ("
assert_contains "outdated: and named" "$nout" "): salone"
assert_not_contains "outdated: a newer host is not deployed to" "$nout" "==> salone"
# snap= names the host and the datasets; the setting is the host's by now
rm -f "$work/s-snap.log"
dout=$(deploy_snap --run=release-upgrade sapp)
assert_contains "snapshot by snap=" "$dout" "  tank/vm/app-data@autoupgrade-1 (on szfs)"
assert_eq "snapshot by snap= asked" "tank/vm/app tank/vm/app-data" "$(cat "$work/s-snap.log")"
# No host known that holds its disks: the hosts that can hold guests are
# asked again first (a guest that was down when its host last answered is
# not in what that one said); still nobody: said, the host decides. The
# dom0 answers as this stub says, the others as the test root does
cat >"$work/s-ssh" <<STUB
#!/bin/sh
case "\$*" in
*root@10.2.0.1*'s=\$(cat)'*)
    # A long script comes over stdin: a refresh, or one for the other stub
    cat >"$work/s-ssh.in"

    if grep -q '#installed' "$work/s-ssh.in"; then
        echo 1 >>"$work/s-ssh.asked"
        cat "$work/s-ssh.reply"
        exit 0
    fi

    exec "$AU_FIXTURES/bin/tools/fakessh" "\$@" <"$work/s-ssh.in"
    ;;
esac

exec "$AU_FIXTURES/bin/tools/fakessh" "\$@"
STUB
chmod +x "$work/s-ssh"
# A cache line of a host: NAME KIND INFO
s_row() {
    printf '%s\t2026-11-27 01:00 UTC\tok\t0.5.3 (abc)\t%s\tdaily 03:15 +07\t%s\n' "$1" "$2" "$3"
}
# What the dom0 says now: GUESTS
s_reply() {
    printf '#installed 0.5.3 abc\n#host os=alpine mode=sys xen=dom0 guest= name=Alpine\n#info next=- domus=%s deps=sweb:szfs\n' "$1" >"$work/s-ssh.reply"
}
{
    s_row sd0 "Alpine, Xen dom0" "next=- domus=szfs deps=-"
    s_row szfs "Alpine, Xen guest (PV)" "next=- domus=-"
    s_row sweb "Alpine, Xen guest (PV)" "next=- domus=- snap=release snapown=0"
    s_row sapp "Alpine, Xen guest (PV)" "next=- domus=-"
    s_row salone "Alpine" "next=- domus=- snap=release snapown=0"
} >"$work/sa-status.cache"
cp "$work/sa-status.cache" "$work/sa1.cache"
s_reply szfs,sweb
rm -f "$work/s-snap.log" "$work/s-ssh.asked"
dout=$(SNAP_SSH="$work/s-ssh" SNAP_STATUS="$work/sa1.cache" deploy_snap --run=release-upgrade sweb)
assert_contains "guest not known: said, and its host asked again" "$dout" "Not known as a guest of a host: sweb. Asking the hosts that can hold guests again, for the snapshot:"
assert_contains "guest not known: the dom0 answered" "$dout" "==> sd0: "
assert_eq "guest not known: only the host that can hold guests was asked" 1 "$(grep -c . "$work/s-ssh.asked")"
assert_contains "guest not known: the snapshot is taken after the answer" "$dout" "  tank/vm/sweb@autoupgrade-1 (on szfs)"
assert_not_contains "guest not known: no failure about it" "$dout" "is not known as a guest of a host of"
assert_contains "guest not known: the answer is kept" "$(grep '^sd0	' "$work/sa1.cache")" "domus=szfs,sweb"
# Known by now: nobody is asked
rm -f "$work/s-ssh.asked"
dout=$(SNAP_SSH="$work/s-ssh" SNAP_STATUS="$work/sa1.cache" deploy_snap --run=release-upgrade sweb)
assert_not_contains "guest known: nobody asked" "$dout" "Asking the hosts that can hold guests"
assert_eq "guest known: no question to the dom0" no "$([ -f "$work/s-ssh.asked" ] && echo yes || echo no)"
# Not a guest of anyone: asked, and the message says who was
cp "$work/sa-status.cache" "$work/sa2.cache"
s_reply szfs
dout=$(SNAP_SSH="$work/s-ssh" SNAP_STATUS="$work/sa2.cache" deploy_snap --run=release-upgrade salone)
assert_contains "snapshot nowhere" "$dout" "salone is not known as a guest of a host"
assert_contains "snapshot nowhere: after asking, and whom" "$dout" "also after asking sd0 again just now"
assert_contains "snapshot nowhere warns" "$dout" "no snapshot was taken: SNAPSHOT_REQUIRED on salone decides"
assert_eq "snapshot nowhere no note" 1 "$(printf '%s\n' "$dout" | grep -c '^note: *$')"
# The snapshot turned on with a deploy (z), and a host that is new here:
# the hosts that can hold guests are asked after it, once
cp "$work/sa-status.cache" "$work/sa3.cache"
s_reply szfs,sweb
rm -f "$work/s-ssh.asked"
dout=$(SNAP_SSH="$work/s-ssh" SNAP_STATUS="$work/sa3.cache" deploy_snap --set SNAPSHOT=release sweb)
assert_contains "z: its host is asked after the deploy" "$dout" "Not known as a guest of a host: sweb. Asking the hosts that can hold guests again (they are only read, nothing is installed on them):"
assert_eq "z: one question to the dom0" 1 "$(grep -c . "$work/s-ssh.asked")"
assert_contains "z: what its host said is kept" "$(grep '^sd0	' "$work/sa3.cache")" "domus=szfs,sweb"
grep -v '^sweb	' "$work/sa-status.cache" >"$work/sa4.cache"
rm -f "$work/s-ssh.asked"
dout=$(SNAP_SSH="$work/s-ssh" SNAP_STATUS="$work/sa4.cache" deploy_snap sweb)
assert_contains "new host: the hosts that can hold guests are asked" "$dout" "Not known as a guest of a host: sweb. Asking the hosts that can hold guests again (they are only read, nothing is installed on them):"
assert_contains "new host: what its host said is kept" "$(grep '^sd0	' "$work/sa4.cache")" "domus=szfs,sweb"
rm -f "$work/s-ssh.asked"
dout=$(SNAP_SSH="$work/s-ssh" SNAP_STATUS="$work/sa4.cache" deploy_snap sweb)
assert_not_contains "known host, no snapshot setting: nobody asked" "$dout" "Asking the hosts that can hold guests"
# Which hosts can hold guests: a dom0, a Proxmox VE host, one that named
# guests; one never asked only before a release upgrade; none of those left out
eval "$(sed -n '/^guests_holders() {/,/^}/p' "$top/tools/deploy.sh")"
# shellcheck disable=SC2317
gh_run() (
    stage="$work/gh-stage"
    mkdir -p "$stage"
    status_file() { printf '%s' "$work/gh.cache"; }
    hosts_own() { printf 'd0 a\npve1 b\nplain c\nnamed d\nfresh e\n'; }
    guests_holders "$@" | paste -s -d ' ' -
)
{
    s_row d0 "Alpine, Xen dom0" "next=- domus=-"
    s_row pve1 "Debian" "next=- domus=- pve=8.2.4"
    s_row plain "Debian" "next=- domus=- pve=-"
    s_row named "Debian" "next=- domus=vm1"
} >"$work/gh.cache"
assert_eq "holders: the ones that can, as the cache has them" "d0 pve1 named" "$(gh_run 0)"
assert_eq "holders: with the ones never asked" "d0 pve1 named fresh" "$(gh_run 1)"
assert_eq "holders: none of those left out" "pve1 fresh" "$(gh_run 1 d0 named)"
# Not for a plain run
assert_not_contains "snapshot only for a release upgrade" "$(deploy_snap --run sweb)" "Snapshot before"
# / on its own ZFS: the host takes it, unless its line says who (snap=)
mkdir -p "$sroot/proc" "$work/s-bin"
echo 'zpool/ROOT/root-a / zfs rw 0 0' >"$sroot/proc/mounts"
printf '#!/bin/sh\nexit 0\n' >"$work/s-bin/zfs"
chmod +x "$work/s-bin/zfs"
assert_not_contains "snapshot: / on its own ZFS, nobody else asked" "$(PATH="$work/s-bin:$PATH" deploy_snap --run=release-upgrade --set SNAPSHOT=release sweb)" "Snapshot before"
assert_contains "snapshot: / on its own ZFS, but snap= says who" "$(PATH="$work/s-bin:$PATH" deploy_snap --run=release-upgrade --set SNAPSHOT=release sapp)" "Snapshot before"
rm -rf "${sroot:?}/proc" "${work:?}/s-bin"
# Nor for a host with datasets of its own named
assert_not_contains "snapshot own datasets" "$(deploy_snap --run=release-upgrade --set SNAPSHOT_DATASETS=rpool/ROOT sweb)" "Snapshot before"
printf 'x root@h snap=nowhere\n' >"$work/t-bad.conf"
assert_contains "snap= takes host and datasets" "$(DEPLOY_HOSTS="$work/t-bad.conf" $AU_TEST_SHELL "$top/tools/deploy.sh" --no-check x 2>&1)" "'snap=nowhere' for x takes NAME:DATASET"

# A host that takes too long is stopped and reported, the others go on
dout=$(FAKESSH_SLEEP=4 deploy_par --no-check --timeout 2 pa pc)
rc=$?
assert_rc "timeout exit" 1
assert_contains "timeout message" "$dout" "timed out after 2s"
assert_contains "timeout count" "$dout" "2 host(s): 2 timed out"

# Times may be typed as H:MM; they are written as HH:MM
printf '2\n2\n0:00-9:00\ns\n4:05\nb\na\n' >"$work/answers"
dout=$(deploy_configure)
assert_eq "configure window H:MM" 'REBOOT_WINDOW="00:00-09:00"' \
    "$(grep '^REBOOT_WINDOW=' "$droot/etc/autoupgrade/autoupgrade.conf")"
assert_eq "configure schedule H:MM" "5 4 * * * /usr/local/sbin/autoupgrade 2>&1 | logger -t autoupgrade-cron" \
    "$(grep autoupgrade "$droot/etc/crontabs/root")"

# The SMTP login and the sender can be picked from the addresses already
# entered: the sender, the recipients, or typed
proot="$work/proot"
rm -rf "$proot"
mkdir -p "$proot/etc/autoupgrade"
sed 's/^MAIL_FROM=.*/MAIL_FROM="Magnus <me@gmail.com>"/; s/^MAIL_TO=.*/MAIL_TO="ops@example.org, me@gmail.com"/' \
    "$top/etc/autoupgrade.conf.example" >"$proot/etc/autoupgrade/autoupgrade.conf"
pick_run() {
    printf '%b' "$1" >"$work/answers"
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_TTY="$work/answers" DEPLOY_REMOTE_ROOT="$proot" \
        DESTDIR="$proot" INIT=openrc $AU_TEST_SHELL "$top/tools/deploy.sh" --configure root@test 2>&1
}
dout=$(pick_run '1\n2\n2\n2\nb\nb\na\n')
assert_contains "pick login sender" "$dout" "Same as MAIL_FROM            me@gmail.com (now)"
assert_contains "pick login recipient" "$dout" "ops@example.org              a MAIL_TO recipient"
assert_eq "pick login no duplicate" 1 "$(printf '%s\n' "$dout" | grep -c 'a MAIL_TO recipient')"
assert_eq "pick login applied" 'SMTP_USER="ops@example.org"' "$(grep '^SMTP_USER=' "$proot/etc/autoupgrade/autoupgrade.conf")"
dout=$(pick_run '1\n2\n2\nt\nlogin@example.org\nb\nb\na\n')
assert_contains "pick login recipient now" "$dout" "a MAIL_TO recipient (now)"
assert_eq "pick login typed" 'SMTP_USER="login@example.org"' "$(grep '^SMTP_USER=' "$proot/etc/autoupgrade/autoupgrade.conf")"
dout=$(pick_run '1\n2\n2\n1\nb\nb\na\n')
assert_eq "pick login back to sender" 'SMTP_USER=""' "$(grep '^SMTP_USER=' "$proot/etc/autoupgrade/autoupgrade.conf")"
dout=$(pick_run '1\n1\n2\n2\nb\nb\na\n')
assert_eq "pick sender recipient" 'MAIL_FROM="ops@example.org"' "$(grep '^MAIL_FROM=' "$proot/etc/autoupgrade/autoupgrade.conf")"

# DISKLESS_STAGING offers auto, ram, media and the writable disks mounted
# on the host
sroot="$work/sroot"
rm -rf "$sroot"
mkdir -p "$sroot/etc/autoupgrade" "$sroot/proc" "$sroot/mnt" "$sroot/data"
printf 'ID=alpine\nPRETTY_NAME="Alpine"\n' >"$sroot/etc/os-release"
printf 'tmpfs / tmpfs rw 0 0\n/dev/sdb1 /mnt ext4 rw,relatime 0 0\n/dev/sdc1 /data xfs ro 0 0\n' >"$sroot/proc/mounts"
cp "$top/etc/autoupgrade.conf.example" "$sroot/etc/autoupgrade/autoupgrade.conf"
staging_run() {
    printf '%b' "$1" >"$work/answers"
    SSH="$AU_FIXTURES/bin/tools/fakessh" DEPLOY_TTY="$work/answers" DEPLOY_REMOTE_ROOT="$sroot" \
        DESTDIR="$sroot" INIT=openrc DEPLOY_LOG="$work/staging.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --configure root@test 2>&1
}
dout=$(staging_run '4\n2\n3\n4\nb\nb\na\n')
assert_contains "staging auto now" "$dout" "1) auto                         RAM when it has room, otherwise the boot media (now)"
assert_contains "staging mounted disk" "$dout" "4) /mnt                         a mounted disk (ext4,"
assert_not_contains "staging read-only disk" "$dout" "/data "
assert_contains "staging type a path" "$dout" "t) Type a path..."
assert_eq "staging picked" 'DISKLESS_STAGING="/mnt"' "$(grep '^DISKLESS_STAGING=' "$sroot/etc/autoupgrade/autoupgrade.conf")"
dout=$(staging_run '4\n2\n3\nt\n/srv/build\nb\nb\na\n')
assert_eq "staging typed" 'DISKLESS_STAGING="/srv/build"' "$(grep '^DISKLESS_STAGING=' "$sroot/etc/autoupgrade/autoupgrade.conf")"

# Deploy removes spaces from an entered SMTP password
SSH="$AU_FIXTURES/bin/tools/fakessh" DESTDIR="$droot" INIT=openrc \
    $AU_TEST_SHELL "$top/tools/deploy.sh" --secret "SMTP_PASSWORD=abcd efgh ijkl mnop" root@test >/dev/null 2>&1
# shellcheck source=/dev/null
assert_eq "deploy strips password spaces" abcdefghijklmnop "$(. "$droot/etc/autoupgrade/secrets"; printf '%s' "$SMTP_PASSWORD")"

# A held lock makes a second run exit with code 2
(
    exec 9>"$AU_LOCK_FILE"
    flock -n 9
    e2e debian debian --check
    echo "$rc" >"$work/locked-rc"
    e2e debian debian --status
    printf '%s\n' "$out" >"$work/locked-status"
)
assert_eq "second run is locked out" 2 "$(cat "$work/locked-rc")"
assert_contains "status sees the lock" "$(cat "$work/locked-status")" "Run lock:      held"

e2e proxmox debian --release-upgrade
assert_rc "proxmox release upgrade refused" 1
assert_contains "proxmox release upgrade message" "$out" "pveXtoY checklist"

e2e debian debian --test-watchdog
assert_rc "unimplemented mode exit" 1
assert_contains "unimplemented mode message" "$out" "is not implemented in this build"

# ---- upgrade runs ----
# run_e2e ROOT STUBDIR CONF args... - a run with its own state, commands in $cmds
run_e2e() {
    re_root=$1
    re_stubs=$2
    re_conf=$3
    shift 3
    rm -rf "$work/rs" "$work/cmd.log"*
    out=$(
        case "$re_root" in
        /*) ;;
        *) re_root="$AU_FIXTURES/roots/$re_root" ;;
        esac

        AU_NOW_HHMM=${RUN_NOW:-1200} AU_TEST_SOURCE=0 AU_ROOT="$re_root" \
            PATH="$AU_FIXTURES/bin/$re_stubs:$AU_FIXTURES/bin/notify:$AU_FIXTURES/bin/debian:$PATH" \
            AU_CMD_LOG="$work/cmd.log" AU_CURL_LOG="$work/curl.log" AU_DIG_DIR="$work/dig" \
            AU_MOUNT_CMD="$AU_FIXTURES/bin/tools/mount-stub" AU_RW_CMD="$AU_FIXTURES/bin/tools/rw-stub" \
            AU_RO_CMD="$AU_FIXTURES/bin/tools/ro-stub" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$re_conf" "$@" 2>&1
    )
    rc=$?
    cmds=$(cat "$work/cmd.log" 2>/dev/null)
}

printf 'ROOT_MIN_MB=1\nBOOT_MIN_MB=1\nLOG_MIN_MB=1\nWEBHOOK_URL="https://hook.example/h"\nWEBHOOK_LEVEL=info\n' >"$work/run.conf"
chmod 644 "$work/run.conf"
rm -f "$work/curl.log"*

run_e2e debian debian "$work/run.conf"
assert_rc "debian run exit" 20
assert_contains "debian run upgrade options" "$cmds" "-o Dpkg::Options::=--force-confold -o DPkg::Lock::Timeout=600"
assert_contains "debian run holds docker" "$(cat "$work/cmd.log.prefs" 2>/dev/null)" "Package: docker-ce
Pin: version 5:29.9.3-1~debian.12~bookworm
Pin-Priority: 1001"
assert_contains "debian run reports hold" "$out" "held until the 03:00-05:00 window: docker-ce"
assert_contains "debian run reboot pending" "$out" "Result: REBOOT PENDING - 6 pkgs, kernel change, 1 held"
assert_contains "debian run notified" "$(cat "$work/curl.log.upload.1" 2>/dev/null)" '"status":"REBOOT PENDING"'
assert_eq "debian run pending state" yes "$([ -f "$work/rs/state/pending_reboot" ] && echo yes || echo no)"
assert_contains "debian run last run noted" "$(cat "$work/rs/state/last_run" 2>/dev/null)" " REBOOT PENDING"
assert_eq "debian run last upgrade noted" 6 "$(cut -d ' ' -f 2 "$work/rs/state/last_upgrade" 2>/dev/null)"

# Colours only on a terminal: off when the output is not one, and with
# AU_COLOR=always the log and the notification still get plain lines
esc=$(printf '\033')
assert_not_contains "no colours when not a terminal" "$out" "$esc"
rm -f "$work/curl.log"*
AU_COLOR=always
export AU_COLOR
run_e2e debian debian "$work/run.conf"
unset AU_COLOR
assert_contains "colour ok tag" "$out" "  ${esc}[32m[ok]${esc}[0m"
assert_contains "colour result" "$out" "${esc}[33mResult: REBOOT PENDING"
assert_contains "colour heading" "$out" "${esc}[1mPackages${esc}[0m"
assert_eq "colour not in the log" 0 "$(cat "$work"/rs/log/*.log | grep -c "$esc")"
assert_not_contains "colour not in the notification" "$(cat "$work/curl.log.upload.1" 2>/dev/null)" "$esc"

# The result line takes the colour of the outcome
rcol() {
    (
        C_GREEN="<g>"
        C_YELLOW="<y>"
        C_RED="<r>"
        C_BOLD="<b>"
        C_OFF="</>"
        report_colored "$1"
    )
}

assert_eq "colour check clean" "<g>Result: 0 failure(s), 0 warning(s). Log: x</>" "$(rcol "Result: 0 failure(s), 0 warning(s). Log: x")"
assert_eq "colour check warnings" "<y>Result: 0 failure(s), 2 warning(s). Log: x</>" "$(rcol "Result: 0 failure(s), 2 warning(s). Log: x")"
assert_eq "colour check failures" "<r>Result: 12 failure(s), 0 warning(s). Log: x</>" "$(rcol "Result: 12 failure(s), 0 warning(s). Log: x")"
assert_eq "colour run ok" "<g>Result: OK - 3 pkgs. Log: x</>" "$(rcol "Result: OK - 3 pkgs. Log: x")"
assert_eq "colour run action needed" "<r>Result: ACTION NEEDED - x</>" "$(rcol "Result: ACTION NEEDED - x")"
assert_eq "colour run failed" "<r>Result: FAILED - upgrade failed</>" "$(rcol "Result: FAILED - upgrade failed")"
assert_eq "colour run rebooting" "<y>Result: REBOOTING - x</>" "$(rcol "Result: REBOOTING - x")"
assert_eq "colour warn tag" "  <y>[warn]</> low space" "$(rcol "  [warn] low space")"
assert_eq "colour fail tag" "  <r>[FAIL]</> broken" "$(rcol "  [FAIL] broken")"
assert_eq "colour info plain" "  [info] note" "$(rcol "  [info] note")"
assert_eq "colour detail plain" "         upgrade a 1 -> 2" "$(rcol "         upgrade a 1 -> 2")"
assert_eq "colour header line plain" "Platform: debian - Debian 12" "$(rcol "Platform: debian - Debian 12")"
assert_eq "colour heading bold" "<b>Boot target</>" "$(rcol "Boot target")"

RUN_NOW=0330 run_e2e debian debian "$work/run.conf"
case "$cmds" in
*Preferences*) assert_eq "debian run in window holds nothing" none held ;;
*) assert_eq "debian run in window holds nothing" none none ;;
esac

AU_APT_FAIL=1
export AU_APT_FAIL
run_e2e debian debian "$work/run.conf"
unset AU_APT_FAIL
assert_rc "debian failed upgrade exit" 1
assert_contains "debian failed upgrade result" "$out" "Result: FAILED - upgrade failed"
assert_contains "failed run noted" "$(cat "$work/rs/state/last_run" 2>/dev/null)" " FAILED"
assert_eq "failed run is no upgrade" no "$([ -f "$work/rs/state/last_upgrade" ] && echo yes || echo no)"

run_e2e debian debian "$work/run.conf" --dry-run
assert_rc "dry run exit" 0
assert_contains "dry run message" "$out" "dry run: would upgrade now, holding docker-ce"
assert_eq "dry run changes nothing" "" "$cmds"
assert_eq "dry run notes no run" no "$([ -f "$work/rs/state/last_run" ] && echo yes || echo no)"

# An array with a disk gone: the run does its work and ends ACTION NEEDED,
# which is a mail also when there was nothing to upgrade
rm -rf "$work/dk"
cp -R "$AU_FIXTURES/roots/alpine-sys" "$work/dk"
mkdir -p "$work/dk/proc" "$work/dk/dev" "$work/dk/sys/block/md1/md/dev-sda2" "$work/dk/lib/modules/$(uname -r)"
: >"$work/dk/dev/md1"
dk_md() {
    printf 'Personalities : [raid1]\nmd1 : active raid1 %s\n      976630464 blocks super 1.2 %s\n\nunused devices: <none>\n' "$1" "$2" >"$work/dk/proc/mdstat"
}
echo "OK: 232 MiB in 152 packages" >"$work/zsim"
APK_SIMULATE="$work/zsim"
export APK_SIMULATE
dk_md "sdb2[1] sda2[0]" "[2/2] [UU]"
rm -f "$work/curl.log"*
run_e2e "$work/dk" alpine "$work/run.conf"
assert_rc "disks run: in order, exit" 0
assert_contains "disks run: in order" "$out" "[ok]   md1 (raid1): all 2 disks"
assert_contains "disks run: in order, the result" "$out" "Result: OK - nothing to upgrade"
assert_eq "disks run: in order, no mail" no "$([ -f "$work/curl.log.upload.1" ] && echo yes || echo no)"
dk_md "sdb2[1](F) sda2[0]" "[2/1] [U_]"
run_e2e "$work/dk" alpine "$work/run.conf"
assert_rc "disks run: broken, exit" 30
assert_contains "disks run: broken" "$out" "[FAIL] md1 (raid1): degraded, 1 of 2 disks, failed: sdb2"
assert_contains "disks run: broken, what the kernel says" "$out" "         md1 : active raid1 sdb2[1](F) sda2[0]"
assert_contains "disks run: broken, the upgrade is not stopped" "$out" "nothing to upgrade"
assert_contains "disks run: broken, the result" "$out" "Result: ACTION NEEDED - nothing to upgrade; md1 (raid1): degraded, 1 of 2 disks, failed: sdb2"
assert_contains "disks run: broken, told" "$(cat "$work/curl.log.upload.1" 2>/dev/null)" '"status":"ACTION NEEDED"'
assert_contains "disks run: broken, for the overview" "$(cat "$work/rs/state/last_run")" " ACTION NEEDED"
rm -f "$work/curl.log"*
run_e2e "$work/dk" alpine "$work/run.conf" --dry-run
assert_rc "disks dry run: exit" 0
assert_contains "disks dry run: said" "$out" "[FAIL] md1 (raid1): degraded"
assert_eq "disks dry run: no mail" no "$([ -f "$work/curl.log.upload.1" ] && echo yes || echo no)"
run_e2e "$work/dk" alpine "$work/run.conf" --check
assert_rc "disks check: exit" 30
unset APK_SIMULATE
# With a reboot to come: told as ACTION NEEDED, the reboot stays pending
rmdir "$work/dk/lib/modules/$(uname -r)"
rm -f "$work/curl.log"*
run_e2e "$work/dk" alpine "$work/run.conf"
assert_contains "disks run: with a reboot pending" "$out" "Result: REBOOT PENDING - "
assert_contains "disks run: with a reboot pending, in the result" "$out" "; md1 (raid1): degraded, 1 of 2 disks"
assert_contains "disks run: with a reboot pending, told" "$(cat "$work/curl.log.upload.1" 2>/dev/null)" '"status":"ACTION NEEDED"'
assert_contains "disks run: with a reboot pending, for the overview" "$(cat "$work/rs/state/last_run")" " REBOOT PENDING"
# A sign of it is told once, and again when there is more of it
dk_told() {
    (
        AU_ROOT="$work/dk"
        AU_STATE_DIR="$work/dkstate"
        AU_TMP="$work/dkstate"
        AU_LOG_FILE=""
        AU_DRY_RUN=0
        AU_MODE=run
        AU_CHECK_WARNS=0
        check_disks >/dev/null
        printf '%s|%s\n' "$AU_DISKS_BAD" "$AU_DISKS_NEW"
    )
}
rm -rf "$work/dkstate"
mkdir -p "$work/dkstate/state"
dk_md "sdb2[1] sda2[0]" "[2/2] [UU]"
echo 4 >"$work/dk/sys/block/md1/md/dev-sda2/errors"
assert_eq "disks: a sign is told" "|md1: sda2 had 4 read error(s), put right from the other disks" "$(dk_told)"
assert_eq "disks: once" "|" "$(dk_told)"
echo 9 >"$work/dk/sys/block/md1/md/dev-sda2/errors"
assert_eq "disks: again when there is more" "|md1: sda2 had 9 read error(s), put right from the other disks" "$(dk_told)"

cp "$work/run.conf" "$work/run-protected.conf"
printf 'PROTECTED_PKGS="oldthing"\n' >>"$work/run-protected.conf"
run_e2e debian debian "$work/run-protected.conf"
assert_rc "protected removal exit" 30
assert_contains "protected removal message" "$out" "[FAIL] the upgrade would remove protected package(s): oldthing"
assert_eq "protected removal no upgrade" "" "$cmds"

cp "$work/run.conf" "$work/run-maxrm.conf"
printf 'MAX_REMOVALS=0\n' >>"$work/run-maxrm.conf"
run_e2e debian debian "$work/run-maxrm.conf"
assert_rc "max removals exit" 30

run_e2e alpine-sys-noboot alpine "$work/run.conf"
assert_rc "preflight failure exit" 30
assert_contains "preflight failure result" "$out" "Result: ACTION NEEDED - pre-flight checks failed"

run_e2e alpine-sys alpine "$work/run.conf"
assert_rc "alpine run exit" 20
assert_contains "alpine run full upgrade" "$cmds" "apk upgrade"
# How far the upgrade is, now and then on the output while it runs: apk's
# "(N/M)", apt's Unpacking/Setting up of the planned packages
gprog() {
    (
        eval "$(sed -n '/^upgrade_progress_start() {/,/^}/p;/^upgrade_progress_stop() {/,/^}/p' "$top/src/lib/run.sh")"
        AU_LOG_FILE=$work/gprog.log
        AU_PROGRESS_EVERY=0.2
        printf 'before\n' >"$AU_LOG_FILE"
        upgrade_progress_start "$1"
        sleep 0.5
        printf '%s\n' "$2" >>"$AU_LOG_FILE"
        sleep 0.7
        upgrade_progress_stop
    )
}
assert_eq "progress: apk" "  [ 50%] ( 76/152) Upgrading cryptsetup-libs (2.8.1-r0 -> 2.8.6-r0)" "$(gprog 152 '( 76/152) Upgrading cryptsetup-libs (2.8.1-r0 -> 2.8.6-r0)')"
assert_eq "progress: apt" "  [ 50%] Setting up zstd (1.5.7)" "$(gprog 2 "$(printf 'Unpacking zstd (1.5.7) over (1.5.4) ...\nSetting up zstd (1.5.7)')")"
assert_eq "progress: neither, what it said last" "  [ ...] Reading package lists..." "$(gprog 3 'Reading package lists...')"
# The trigger of mkinitfs failed in a full /tmp, apk's only error: apk fix
# runs it again with /tmp on the disk (in a mount namespace of its own),
# which builds the initramfs and clears apk's mark; the run goes on
mkdir -p "$AU_FIXTURES/roots/alpine-sys/var/tmp"
APK_TRIGGER_FAIL="1 error" run_e2e alpine-sys alpine "$work/run.conf"
assert_rc "mkinitfs repair: the run goes on" 20
assert_contains "mkinitfs repair: apk fix with /tmp on the disk" "$cmds" "unshare -m sh -c"
assert_contains "mkinitfs repair: apk fix" "$cmds" "apk fix"
assert_contains "mkinitfs repair: said" "$out" "[warn] apk's trigger of mkinitfs failed in /tmp: run again with /tmp on the disk (apk fix), the initramfs built"
assert_not_contains "mkinitfs repair: no mkinitfs of its own then" "$cmds" "mkinitfs -t"
# apk fix failing: mkinitfs -t on the disk
APK_FIX_FAIL=1 APK_TRIGGER_FAIL="1 error" run_e2e alpine-sys alpine "$work/run.conf"
assert_rc "mkinitfs repair: then too" 20
assert_contains "mkinitfs repair: built on the disk" "$cmds" "mkinitfs -t $AU_FIXTURES/roots/alpine-sys/var/tmp/autoupgrade-mkinitfs."
assert_contains "mkinitfs repair: the same file and kernel" "$cmds" " -o /boot/initramfs-lts 6.18.66-0-lts"
assert_contains "mkinitfs repair: said" "$out" "[warn] the initramfs of 6.18.66-0-lts was built again on the disk: apk's trigger of mkinitfs failed in /tmp"
assert_eq "mkinitfs repair: its scratch gone" "" "$(find "$AU_FIXTURES/roots/alpine-sys/var/tmp" -mindepth 1 2>/dev/null)"
# Another error besides it, or mkinitfs failing on the disk too: failed
APK_TRIGGER_FAIL="2 errors" run_e2e alpine-sys alpine "$work/run.conf"
assert_contains "mkinitfs repair: not with other errors" "$out" "Result: FAILED - upgrade failed"
assert_not_contains "mkinitfs repair: nothing built then" "$cmds" "mkinitfs -t"
APK_FIX_FAIL=1 APK_TRIGGER_FAIL="1 error" MKINITFS_FAIL=1 run_e2e alpine-sys alpine "$work/run.conf"
assert_contains "mkinitfs repair: failed on the disk too" "$out" "Result: FAILED - upgrade failed"
# What apk marked in an earlier run (its count of errors and nothing else):
# --check says what it is, a run has apk fix clear it, then upgrades
APK_MARK="$work/apk-mark"
export APK_MARK
: >"$APK_MARK"
run_e2e alpine-sys alpine "$work/run.conf" --check
assert_contains "apk marked: the check says what" "$out" "apk counts 1 error(s) of an earlier run (a script or trigger that failed"
assert_not_contains "apk marked: the check fixes nothing" "$cmds" "apk fix"
run_e2e alpine-sys alpine "$work/run.conf"
assert_rc "apk marked: a run clears it and upgrades" 20
assert_contains "apk marked: apk fix" "$cmds" "apk fix"
assert_contains "apk marked: said" "$out" "[warn] apk had packages marked by a script or trigger that failed earlier: apk fix ran them again"
unset APK_MARK
rm -rf "$AU_FIXTURES/roots/alpine-sys/var/tmp"

cp "$work/run.conf" "$work/run-nokernel.conf"
printf 'DISKLESS_KERNEL=no\n' >>"$work/run-nokernel.conf"
run_e2e alpine-diskless alpine "$work/run-nokernel.conf"
assert_rc "diskless run exit" 20
assert_contains "diskless musl needs reboot" "$out" "upgraded packages that need a reboot: musl"
assert_contains "diskless media rw" "$cmds" "mount-stub -o remount,rw /media/usb"
assert_contains "diskless cache download" "$cmds" "apk cache download"
assert_contains "diskless lbu commit" "$cmds" "lbu commit"
# Committed: the files of versions no longer installed leave the cache
assert_contains "diskless cache cleaned after the commit" "$cmds" "apk cache clean"
assert_contains "diskless media ro afterwards" "$cmds" "mount-stub -o remount,ro /media/usb"
assert_contains "diskless kernel note" "$out" "DISKLESS_KERNEL=no, the boot media keeps its kernel set"

AU_LBU_STATUS="U etc/hosts"
export AU_LBU_STATUS
run_e2e alpine-diskless alpine "$work/run-nokernel.conf"
unset AU_LBU_STATUS
case "$cmds" in
*"lbu commit"*) assert_eq "diskless dirty lbu not committed" no yes ;;
*) assert_eq "diskless dirty lbu not committed" no no ;;
esac
assert_contains "diskless dirty lbu warning" "$out" "lbu had uncommitted changes before the upgrade"
assert_not_contains "diskless dirty lbu: the cache is left alone" "$cmds" "apk cache clean"
assert_contains "diskless dirty lbu: who commits" "$out" "so nothing was committed: you have to run lbu commit yourself"
# No reboot: it would bring back the system of the last commit
assert_contains "diskless dirty lbu: no reboot" "$out" "[FAIL] lbu has changes that are not saved (etc/hosts): a reboot would bring back the system of the last lbu commit"
assert_contains "diskless dirty lbu: the result" "$out" "Result: ACTION NEEDED - "
assert_contains "diskless dirty lbu: not rebooting" "$out" ", not rebooting"
assert_not_contains "diskless dirty lbu: no reboot command" "$cmds" "reboot"

# With a new kernel set to build, or a release upgrade: nothing is
# upgraded at all
AU_LBU_STATUS="U etc/hosts
A etc/local.d/x.start
U etc/fstab
U etc/apk/world
"
export AU_LBU_STATUS
run_e2e alpine-diskless alpine "$work/run.conf"
unset AU_LBU_STATUS
assert_contains "diskless dirty lbu, kernel: stopped" "$out" "[FAIL] lbu has changes that are not saved (etc/hosts etc/local.d/x.start etc/fstab and 1 more): an upgrade with a new kernel set would not be committed"
assert_contains "diskless dirty lbu, kernel: blocked" "$out" "Result: ACTION NEEDED - upgrade blocked by checks"
assert_not_contains "diskless dirty lbu, kernel: no upgrade" "$cmds" "apk upgrade"
assert_not_contains "diskless dirty lbu, kernel: no kernel set" "$cmds" "update-kernel"
# LBU_COMMIT=yes commits whatever there is: no guard then
cp "$work/run.conf" "$work/run-lbuyes.conf"
printf 'LBU_COMMIT=yes\n' >>"$work/run-lbuyes.conf"
AU_LBU_STATUS="U etc/hosts"
export AU_LBU_STATUS
run_e2e alpine-diskless alpine "$work/run-lbuyes.conf"
unset AU_LBU_STATUS
assert_not_contains "diskless dirty lbu, LBU_COMMIT=yes: no guard" "$out" "an upgrade with a new kernel set would not be committed"
assert_contains "diskless dirty lbu, LBU_COMMIT=yes: committed" "$cmds" "lbu commit"

# A release upgrade on a diskless host, with an lbu that behaves as lbu
# does: the switch of the package sources is a change of the run itself.
# It is no reason not to commit (0.9.113 refused the upgrade for it, and
# before that the upgrade was not committed and rebooted away)
mkdir -p "$work/lbuc" "$work/rcurl"
cat >"$work/rcurl/curl" <<'STUB'
#!/bin/sh
# The mirror: v3.23 is the latest stable branch; everything else is taken
case "$*" in
*latest-releases.yaml*) printf -- '-\n  branch: v3.23\n' ;;
*"/v3.23/"*) exit 0 ;;
*dl-cdn.alpinelinux.org*) exit 22 ;;
esac

exit 0
STUB
cat >"$work/rcurl/apk" <<STUB
#!/bin/sh
# apk that has nothing left to do once it upgraded on the branch the
# package sources name
branch=\$(sed -n 's|.*/\\(v[0-9.]*\\)/main.*|\\1|p' "\$AU_ROOT/etc/apk/repositories" | head -n 1)

case " \$* " in
*" upgrade "*"--simulate "*)

    if [ "\$(cat "$work/apk-done" 2>/dev/null)" = "\$branch" ]; then
        echo "OK: 232 MiB in 152 packages"
        exit 0
    fi
    ;;
" upgrade "*) printf '%s\\n' "\$branch" >"$work/apk-done" ;;
esac

exec "$AU_FIXTURES/bin/alpine/apk" "\$@"
STUB
chmod +x "$work/rcurl/curl" "$work/rcurl/apk"
# dlr_run - a release upgrade of a copy of the diskless host
dlr_run() {
    rm -rf "$work/dlr" "$work/rs" "$work/cmd.log" "$work/apk-done"
    cp -a "$AU_FIXTURES/roots/alpine-diskless" "$work/dlr"
    cp "$work/dlr/etc/apk/repositories" "$work/lbuc/repositories"
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$work/dlr" AU_LBU_COMMITTED="$work/lbuc" \
            PATH="$work/rcurl:$AU_FIXTURES/bin/alpine:$AU_FIXTURES/bin/notify:$PATH" \
            AU_CMD_LOG="$work/cmd.log" AU_CURL_LOG="$work/curl.log" AU_MOUNT_CMD="$AU_FIXTURES/bin/tools/mount-stub" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/run-nokernel.conf" --release-upgrade 2>&1
    )
    rc=$?
    cmds=$(cat "$work/cmd.log" 2>/dev/null)
}
dlr_run
assert_contains "diskless release upgrade: done" "$out" "Result: REBOOT PENDING - release upgrade to v3.23"
assert_not_contains "diskless release upgrade: its own switch is no unsaved change" "$out" "lbu has changes that are not saved"
assert_not_contains "diskless release upgrade: nor a reason not to commit" "$out" "lbu had uncommitted changes"
assert_contains "diskless release upgrade: the upgrade" "$cmds" "apk upgrade --available"
assert_eq "diskless release upgrade: committed after it" "lbu commit" "$(printf '%s\n' "$cmds" | sed -n '/apk upgrade --available/,$p' | grep -x 'lbu commit')"
assert_contains "diskless release upgrade: the next boot has the new sources" "$(cat "$work/lbuc/repositories")" "/v3.23/main"
# A change of somebody else that lbu has not saved: nothing is done, the
# upgrades within the current release that would come first included
AU_LBU_STATUS="U etc/hosts
"
export AU_LBU_STATUS
dlr_run
unset AU_LBU_STATUS
assert_contains "diskless release upgrade, unsaved change: stopped" "$out" "[FAIL] lbu has changes that are not saved (etc/hosts): the release upgrade would not be committed"
assert_not_contains "diskless release upgrade, unsaved change: nothing upgraded" "$cmds" "apk upgrade"
assert_contains "diskless release upgrade, unsaved change: the sources stay" "$(cat "$work/dlr/etc/apk/repositories")" "/v3.22/main"

# The modloop gets the packages of loaded out-of-tree modules also when
# they are not installed
mkdir -p "$work/mp/proc" "$work/mpbin"
printf 'zfs 1 0 - Live 0\nspl 1 1 zfs, Live 0\ncompat_xtables 1 0 - Live 0\nloop 1 0 - Live 0\n' >"$work/mp/proc/modules"
printf '#!/bin/sh\necho linux-lts\necho xtables-addons-lts\n' >"$work/mpbin/apk"
chmod +x "$work/mpbin/apk"
assert_eq "diskless module pkgs from loaded modules" "xtables-addons-lts zfs-lts rtl8821ce-lts" "$(
    AU_ROOT="$work/mp"
    PATH="$work/mpbin:$PATH"
    DISKLESS_MODULE_PKGS="rtl8821ce-lts"
    alpine_diskless_module_pkgs lts | awk 'NF && !seen[$0]++' | tr '\n' ' ' | sed 's/ $//'
)"

# Diskless kernel set update on a copy of the fixture root
if have cpio; then
    dl="$work/roots/diskless-copy"
    rm -rf "$work/roots"
    mkdir -p "$work/roots"
    cp -R "$AU_FIXTURES/roots/alpine-diskless" "$dl"
    mkdir -p "$dl/media/usb/boot/syslinux" "$work/modloop/modules/6.12.52-0-lts/kernel"
    for f in vmlinuz initramfs modloop System.map; do
        echo "$f old" >"$dl/media/usb/boot/$f-lts"
    done

    echo "xen old" >"$dl/media/usb/boot/xen.gz"
    printf 'DEFAULT lts\nLABEL lts\n  MENU LABEL Linux lts\n  KERNEL /boot/vmlinuz-lts\n  INITRD /boot/initramfs-lts\n  APPEND modules=loop,squashfs modloop=/boot/modloop-lts quiet\n' \
        >"$dl/media/usb/boot/syslinux/syslinux.cfg"
    printf 'kernel/fs/fat/vfat.ko.gz: kernel/fs/fat/fat.ko.gz\nkernel/fs/fat/fat.ko.gz:\nkernel/drivers/block/loop.ko.gz:\nkernel/fs/squashfs/squashfs.ko.gz:\n' \
        >"$work/modloop/modules/6.12.52-0-lts/modules.dep"
    : >"$work/modloop/modules/6.12.52-0-lts/modules.builtin"
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$dl" AU_TEST_UNAME_R=6.12.48-0-lts \
            AU_TEST_MODLOOP_DIR="$work/modloop" \
            PATH="$AU_FIXTURES/bin/alpine:$AU_FIXTURES/bin/notify:$PATH" \
            AU_CMD_LOG="$work/cmd.log" AU_MOUNT_CMD="$AU_FIXTURES/bin/tools/mount-stub" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/run.conf" 2>&1
    )
    rc=$?
    assert_rc "diskless kernel run exit" 20
    assert_contains "diskless update-kernel packages" "$(cat "$work/cmd.log")" "update-kernel -f lts -p zfs-lts"
    assert_contains "diskless: the media takes one new set" "$out" ", new kernel set, "
    assert_not_contains "diskless: no fallback copy to count" "$out" "fallback copy"
    assert_contains "diskless update-kernel own cache" "$(cat "$work/cmd.log")" "-p zfs-lts -c "
    assert_contains "diskless update-kernel cache in staging" "$(cat "$work/cmd.log")" "/work/cache"
    assert_contains "diskless set installed" "$out" "[ok]   kernel set 6.12.52-0-lts installed on the boot media"
    assert_eq "diskless new kernel in place" "kernel new" "$(cat "$dl/media/usb/boot/vmlinuz-lts")"
    assert_eq "diskless old kernel in backup" "vmlinuz old" "$(cat "$dl/media/usb/boot/backup/vmlinuz-lts")"
    assert_eq "diskless backup release" "release=6.12.48-0-lts" "$(cat "$dl/media/usb/boot/backup/autoupgrade-set.info")"
    assert_eq "diskless xen kept without a new one" "xen old" "$(cat "$dl/media/usb/boot/xen.gz")"
    assert_eq "diskless xen in backup" "xen old" "$(cat "$dl/media/usb/boot/backup/xen.gz")"
    assert_contains "diskless previous entry" "$(cat "$dl/media/usb/boot/syslinux/syslinux.cfg")" "LABEL autoupgrade-previous
  MENU LABEL Previous kernel (6.12.48-0-lts)
  KERNEL /boot/backup/vmlinuz-lts
  INITRD /boot/backup/initramfs-lts
  APPEND modules=loop,squashfs modloop=/boot/backup/modloop-lts quiet"
    assert_contains "diskless default entry kept" "$(cat "$dl/media/usb/boot/syslinux/syslinux.cfg")" "DEFAULT lts"
    assert_eq "diskless no temporary files left" no "$(set -- "$dl/media/usb/boot"/*.autoupgrade-new && [ -e "$1" ] && echo yes || echo no)"
    assert_eq "diskless boot config backup kept" yes "$([ -f "$dl/media/usb/boot/syslinux/syslinux.cfg.autoupgrade-bak" ] && echo yes || echo no)"
    assert_contains "diskless boot target verified" "$out" "6.12.52-0-lts: kernel set on the boot media was verified when it was built"
    assert_contains "diskless reboot pending" "$out" "Result: REBOOT PENDING"
    assert_contains "diskless update-kernel scratch in staging" "$(cat "$work/cmd.log")" "/kernel/work"
    assert_contains "diskless set: what it was built with" "$(cat "$dl/media/usb/boot/autoupgrade-set.info")" "modules=zfs-lts"

    # After the reboot into it: the newest kernel, nothing to upgrade, and
    # DISKLESS_MODULE_PKGS names a package the set was built without. The
    # set is built again with the same kernel, and the host needs a reboot
    printf 'OK: 912 MiB in 301 packages\n' >"$work/apk-nothing.txt"
    printf 'linux-lts policy:\n  6.12.52-r0:\n    http://dl-cdn.alpinelinux.org/alpine/v3.22/main\n' >"$work/policy-52"
    cp "$work/run.conf" "$work/run-mods.conf"
    printf 'DISKLESS_MODULE_PKGS="rtl8821ce-lts"\n' >>"$work/run-mods.conf"
    # The modules of the kernel that runs then
    mkdir -p "$dl/lib/modules"
    cp -R "$work/modloop/modules/6.12.52-0-lts" "$dl/lib/modules/"
    # dlm_run - a run after the reboot into the new set
    dlm_run() {
        : >"$work/cmd.log"
        rm -rf "$work/rs2"
        out=$(
            AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$dl" AU_TEST_UNAME_R=6.12.52-0-lts \
                AU_TEST_MODLOOP_DIR="$work/modloop" APK_SIMULATE="$work/apk-nothing.txt" AU_TEST_POLICY="$work/policy-52" \
                PATH="$AU_FIXTURES/bin/alpine:$AU_FIXTURES/bin/notify:$PATH" \
                AU_CMD_LOG="$work/cmd.log" AU_MOUNT_CMD="$AU_FIXTURES/bin/tools/mount-stub" \
                AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs2" AU_LOG_DIR="$work/rs2/log" \
                AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
                $AU_TEST_SHELL "$AU_BIN" --config "$work/run-mods.conf" 2>&1
        )
        rc=$?
    }
    dlm_run
    assert_contains "diskless modules: said" "$out" "the kernel set on the boot media was built without rtl8821ce-lts (DISKLESS_MODULE_PKGS): a run builds it again with the same kernel (reboot needed)"
    assert_contains "diskless modules: built with it" "$(cat "$work/cmd.log")" "update-kernel -f lts -p zfs-lts -p rtl8821ce-lts"
    assert_contains "diskless modules: installed" "$out" "[ok]   kernel set 6.12.52-0-lts installed on the boot media"
    assert_contains "diskless modules: recorded" "$(cat "$dl/media/usb/boot/autoupgrade-set.info")" "modules=zfs-lts rtl8821ce-lts"
    assert_contains "diskless modules: the reboot" "$out" "kernel set built again with rtl8821ce-lts: its modules come with the next boot"
    assert_contains "diskless modules: pending" "$out" "Result: REBOOT PENDING"
    # Once built with it, nothing more
    dlm_run
    assert_contains "diskless modules: then nothing" "$out" "Result: OK - nothing to upgrade"
    assert_not_contains "diskless modules: then no build" "$(cat "$work/cmd.log")" "update-kernel"
    rm -rf "$dl/lib/modules"

    # A modloop without zfs while zfs is loaded must stop before the media
    printf 'zfs 1 0 - Live\n' >"$dl/proc/modules"
    echo "kernel old" >"$dl/media/usb/boot/vmlinuz-lts"
    rm -f "$dl/media/usb/boot/autoupgrade-set.info"
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$dl" AU_TEST_UNAME_R=6.12.48-0-lts \
            AU_TEST_MODLOOP_DIR="$work/modloop" \
            PATH="$AU_FIXTURES/bin/alpine:$AU_FIXTURES/bin/notify:$PATH" \
            AU_CMD_LOG="$work/cmd.log" AU_MOUNT_CMD="$AU_FIXTURES/bin/tools/mount-stub" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/run.conf" 2>&1
    )
    rc=$?
    assert_rc "diskless missing zfs exit" 30
    assert_contains "diskless missing zfs" "$out" "critical modules are missing: zfs"
    assert_eq "diskless media unchanged" "kernel old" "$(cat "$dl/media/usb/boot/vmlinuz-lts")"

    # dom0 with xen-hypervisor in RAM: the new xen.gz replaces the old one
    : >"$dl/proc/modules"
    mkdir -p "$dl/boot"
    echo "xen new" >"$dl/boot/xen.gz"
    rm -rf "$dl/media/usb/boot/backup"*
    echo "initramfs old" >"$dl/media/usb/boot/initramfs-lts"
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$dl" AU_TEST_UNAME_R=6.12.48-0-lts \
            AU_TEST_MODLOOP_DIR="$work/modloop" \
            PATH="$AU_FIXTURES/bin/alpine:$AU_FIXTURES/bin/notify:$PATH" \
            AU_CMD_LOG="$work/cmd.log" AU_MOUNT_CMD="$AU_FIXTURES/bin/tools/mount-stub" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/run.conf" 2>&1
    )
    rc=$?
    assert_rc "diskless dom0 run exit" 20
    assert_eq "diskless dom0 new xen" "xen new" "$(cat "$dl/media/usb/boot/xen.gz")"
    assert_eq "diskless dom0 old xen in backup" "xen old" "$(cat "$dl/media/usb/boot/backup/xen.gz")"

    # DISKLESS_STAGING on a disk: update-kernel works there, cleaned up after
    mkdir -p "$dl/data"
    cp "$work/run.conf" "$work/run-staging.conf"
    printf 'DISKLESS_STAGING="/data"\n' >>"$work/run-staging.conf"
    cp "$dl/proc/mounts" "$work/mounts.keep"
    printf '/dev/sdb1 /data ext4 rw 0 0\n' >>"$dl/proc/mounts"
    echo "kernel old" >"$dl/media/usb/boot/vmlinuz-lts"
    rm -f "$dl/media/usb/boot/autoupgrade-set.info"
    : >"$work/cmd.log"
    diskless_staging_run() {
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$dl" AU_TEST_UNAME_R=6.12.48-0-lts \
            AU_TEST_MODLOOP_DIR="$work/modloop" \
            PATH="$AU_FIXTURES/bin/alpine:$AU_FIXTURES/bin/notify:$PATH" \
            AU_CMD_LOG="$work/cmd.log" AU_MOUNT_CMD="$AU_FIXTURES/bin/tools/mount-stub" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/run-staging.conf" 2>&1
    }
    out=$(diskless_staging_run)
    rc=$?
    assert_rc "diskless staging dir exit" 20
    assert_contains "diskless staging dir used" "$out" "building the new kernel set in /data"
    assert_contains "diskless staging dir scratch" "$(cat "$work/cmd.log")" "TMPDIR=$dl/data/.autoupgrade-kernel."
    assert_eq "diskless staging dir cleaned" "" "$(ls -A "$dl/data")"
    assert_eq "diskless staging dir new kernel" "kernel new" "$(cat "$dl/media/usb/boot/vmlinuz-lts")"

    # Staging on the boot media: the new set must survive the modloop check
    printf 'DISKLESS_STAGING="media"\n' >>"$work/run-staging.conf"
    echo "kernel old" >"$dl/media/usb/boot/vmlinuz-lts"
    rm -f "$dl/media/usb/boot/autoupgrade-set.info"
    out=$(diskless_staging_run)
    rc=$?
    assert_rc "diskless staging media exit" 20
    assert_contains "diskless staging media used" "$out" "building the new kernel set in /media/usb"
    assert_eq "diskless staging media new kernel" "kernel new" "$(cat "$dl/media/usb/boot/vmlinuz-lts")"
    assert_eq "diskless staging media cleaned" "" "$(find "$dl/media/usb" -name '.autoupgrade-*')"
    printf 'DISKLESS_STAGING="/data"\n' >>"$work/run-staging.conf"

    # A missing staging directory stops before the media is touched
    rmdir "$dl/data"
    echo "kernel old" >"$dl/media/usb/boot/vmlinuz-lts"
    rm -f "$dl/media/usb/boot/autoupgrade-set.info"
    out=$(diskless_staging_run)
    rc=$?
    assert_contains "diskless staging dir missing" "$out" "DISKLESS_STAGING directory /data does not exist"
    assert_eq "diskless staging dir missing media unchanged" "kernel old" "$(cat "$dl/media/usb/boot/vmlinuz-lts")"

    # A staging directory whose disk is not mounted is on the RAM root: the
    # update stops instead of filling RAM
    mkdir -p "$dl/data"
    cp "$work/mounts.keep" "$dl/proc/mounts"
    out=$(diskless_staging_run)
    rc=$?
    assert_contains "diskless staging not mounted" "$out" "DISKLESS_STAGING /data is not on a mounted disk (it would fill RAM): is its filesystem mounted?"
    assert_eq "diskless staging not mounted media unchanged" "kernel old" "$(cat "$dl/media/usb/boot/vmlinuz-lts")"

    # The same directory with a line in fstab (noauto): made, mounted for
    # the build and unmounted after it
    rmdir "$dl/data"
    printf '/dev/vg_usb/lv_build /data ext4 noauto,noatime 0 0\n' >"$dl/etc/fstab"
    cat >"$work/mnt-stub" <<STUB
#!/bin/sh
# mount and umount of the staging directory: /proc/mounts follows
printf '%s %s\\n' "\${0##*/}" "\$*" >>"$work/cmd.log"

case "\${0##*/} \$*" in
"mnt-stub /data") printf '/dev/mapper/vg_usb-lv_build /data ext4 rw 0 0\\n' >>"$dl/proc/mounts" ;;
"umnt-stub /data") cp "$work/mounts.keep" "$dl/proc/mounts" ;;
esac
STUB
    chmod +x "$work/mnt-stub"
    ln -sf mnt-stub "$work/umnt-stub"
    : >"$work/cmd.log"
    diskless_ondemand_run() {
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$dl" AU_TEST_UNAME_R=6.12.48-0-lts \
            AU_TEST_MODLOOP_DIR="$work/modloop" \
            PATH="${1:+$1:}$AU_FIXTURES/bin/alpine:$AU_FIXTURES/bin/notify:$PATH" \
            AU_CMD_LOG="$work/cmd.log" AU_MOUNT_CMD="$work/mnt-stub" AU_UMOUNT_CMD="$work/umnt-stub" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/run-staging.conf" 2>&1
    }
    out=$(diskless_ondemand_run)
    rc=$?
    assert_rc "diskless staging on demand exit" 20
    assert_contains "diskless staging on demand: mounted" "$out" "[info] /data mounted for the build (as fstab says), unmounted after it"
    assert_contains "diskless staging on demand: built there" "$out" "building the new kernel set in /data ("
    assert_contains "diskless staging on demand: the room is said" "$out" "MB needed); this takes minutes"
    assert_contains "diskless staging on demand: mount by fstab" "$(cat "$work/cmd.log")" "mnt-stub /data"
    assert_contains "diskless staging on demand: unmounted" "$(cat "$work/cmd.log")" "umnt-stub /data"
    assert_eq "diskless staging on demand: new kernel" "kernel new" "$(cat "$dl/media/usb/boot/vmlinuz-lts")"
    assert_eq "diskless staging on demand: cleaned" "" "$(ls -A "$dl/data")"

    # update-kernel that runs out of room says so, the media is unchanged
    mkdir -p "$work/ukfull"
    cat >"$work/ukfull/update-kernel" <<'STUB'
#!/bin/sh
case "$1" in
-h) exit 1 ;;
esac

echo "==> initramfs: creating /tmp/x/boot/initramfs-lts for 6.12.52-0-lts"
echo "pigz: abort: write error on <stdout> (No space left on device)"
exit 1
STUB
    chmod +x "$work/ukfull/update-kernel"
    echo "kernel old" >"$dl/media/usb/boot/vmlinuz-lts"
    rm -f "$dl/media/usb/boot/autoupgrade-set.info"
    out=$(diskless_ondemand_run "$work/ukfull")
    rc=$?
    assert_contains "diskless no room: said" "$out" "[FAIL] update-kernel ran out of room in /data ("
    assert_contains "diskless no room: what to do" "$out" "the boot media is unchanged. Give the build more room (DISKLESS_STAGING: a directory on a disk"
    assert_eq "diskless no room: media unchanged" "kernel old" "$(cat "$dl/media/usb/boot/vmlinuz-lts")"
    assert_contains "diskless no room: result" "$out" "new kernel set not installed"
    # Another failure: its last words are shown
    sed -i 's/^echo "pigz.*/echo "mkinitfs: cannot find the modules"/' "$work/ukfull/update-kernel"
    out=$(diskless_ondemand_run "$work/ukfull")
    assert_contains "diskless build failed: its last words" "$out" "         | mkinitfs: cannot find the modules"
    assert_contains "diskless build failed: said" "$out" "[FAIL] update-kernel failed, see"
    rm -f "$dl/etc/fstab"

    # A media short of room with a previous set older than the newest: the
    # check counts on it, and the run makes the room before the upgrade
    # (here the room is there in truth: nothing goes, the entries are
    # written anew)
    mkdir -p "$dl/media/usb/boot/backup" "$dl/media/usb/boot/backup.2"
    echo "release=6.12.40-0-lts" >"$dl/media/usb/boot/backup.2/autoupgrade-set.info"
    dd if=/dev/zero of="$dl/media/usb/boot/backup.2/modloop-lts" bs=1024 count=4096 2>/dev/null
    cp "$work/run.conf" "$work/run-room.conf"
    printf 'SPACE_MARGIN_MB="1"\n' >>"$work/run-room.conf"
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$dl" AU_TEST_UNAME_R=6.12.48-0-lts \
            AU_TEST_MODLOOP_DIR="$work/modloop" AU_TEST_SPACE_FREE_KB=600 \
            PATH="$AU_FIXTURES/bin/alpine:$AU_FIXTURES/bin/notify:$PATH" \
            AU_CMD_LOG="$work/cmd.log" AU_MOUNT_CMD="$AU_FIXTURES/bin/tools/mount-stub" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/run-room.conf" 2>&1
    )
    assert_contains "diskless media room: counted on" "$out" "MB without the previous kernel sets older than the newest: a run removes them as far as needed, before the upgrade"
    assert_contains "diskless media room: made before the upgrade" "$(printf '%s\n' "$out" | sed -n '/^Upgrade$/,/upgraded$/p')" "boot entries for "
    assert_not_contains "diskless media room: not a failure" "$out" "could not make the room"
    rm -rf "$dl/media/usb/boot/backup.2"
else
    echo "(cpio not installed, diskless kernel set tests skipped)"
fi

run_e2e pikvm pikvm "$work/run.conf"
assert_rc "pikvm run exit" 20
assert_contains "pikvm rw before" "$cmds" "rw-stub"
assert_contains "pikvm pacman ignores held" "$cmds" "pacman -Syu --noconfirm --ignore kvmd"
assert_contains "pikvm ro after" "$cmds" "ro-stub"

# The upgrade installs from the plan's databases; a 404 from a mirror that
# lags them is tried again with fresh databases, then explained
pk_up() {
    (
        # shellcheck disable=SC2317,SC2329
        pacman() {
            echo "pacman $*" >>"$work/pk.log"
            pk_n=$(($(wc -l <"$work/pk.log")))

            if [ -n "${PK_CONFLICT:-}" ]; then
                echo ":: kvmd-4.239-1 and wpa_supplicant-pikvm-2:2.10-9 are in conflict. Remove wpa_supplicant-pikvm? [y/N] error: unresolvable package conflicts detected"
                echo ":: kvmd-4.239-1 and wpa_supplicant-pikvm-2:2.10-9 are in conflict"
                return 1
            fi

            if [ -n "${PK_REPLACE:-}" ]; then
                # Without upgrading the one pacman kept, the new one
                # replaces it
                case "${PK_SWAP_OK:-}:$*" in
                1:*wiringpi-pikvm*) return 0 ;;
                esac

                echo "warning: kvmd: ignoring package upgrade (4.144-1 => 4.241-1)"
                echo "warning: removing 'wiringpi-1:3.19-1' from target list because it conflicts with 'wiringpi-pikvm-1:3.18-1'"
                echo "error: failed to prepare transaction (could not satisfy dependencies)"
                echo ":: unable to satisfy dependency 'wiringpi>=1:3.19' required by kvmd-fan"
                return 1
            fi

            if [ -n "${PK_DEPS:-}" ]; then
                echo "error: failed to prepare transaction (could not satisfy dependencies)"
                echo ":: installing python-dateutil (4.0.0-1) breaks dependency 'python-dateutil<3' required by kvmd"
                return 1
            fi

            if [ -n "${PK_SIG:-}" ]; then
                case "$*" in
                *keyring*) return 0 ;;
                esac

                echo "error: glibc: signature from \"Some Packager <p@archlinux.org>\" is unknown trust"
                echo "error: failed to commit transaction (invalid or corrupted package (PGP signature))"
                return 1
            fi

            if [ "$pk_n" -le "${PK_FAILS:-0}" ]; then
                echo "error: failed retrieving file 'cryptsetup-2.8.9-1-aarch64.pkg.tar.xz' from mirror.archlinuxarm.org : The requested URL returned error: 404"
                echo "warning: failed to retrieve some files"
                echo "error: failed to commit transaction (failed to retrieve some files)"
                return 1
            fi
        }
        AU_ROOT="$work/pkroot"
        AU_RUN_DIR="$work/pkrun"
        AU_TMP="$work/pktmp"
        AU_LOG_FILE="$work/pk.out"
        AU_RW_CMD=true
        AU_RO_CMD=true
        AU_PIKVM_RETRY_SLEEP=0
        pikvm_upgrade "kvmd kvmd-platform" "${PK_PLAN:-}" 2>/dev/null
        echo "rc=$?"
        cat "$AU_TMP/upgrade-why"
    )
}
rm -rf "$work/pkroot" "$work/pkrun" "$work/pktmp" "$work/pk.log"
mkdir -p "$work/pkroot/var/lib/pacman/sync" "$work/pkrun/pacdb/sync" "$work/pktmp"
echo plan-db >"$work/pkrun/pacdb/sync/core.db"
assert_contains "pikvm upgrade ok" "$(PK_FAILS=0 pk_up)" "rc=0"
assert_eq "pikvm upgrade from plan dbs" "pacman -Su --noconfirm --ignore kvmd,kvmd-platform" "$(cat "$work/pk.log")"
assert_eq "pikvm plan dbs copied" plan-db "$(cat "$work/pkroot/var/lib/pacman/sync/core.db")"
rm -f "$work/pk.log"
pout=$(PK_FAILS=1 pk_up)
assert_contains "pikvm 404 retried ok" "$pout" "rc=0"
assert_eq "pikvm 404 retry same dbs" "pacman -Su --noconfirm --ignore kvmd,kvmd-platform
pacman -Su --noconfirm --ignore kvmd,kvmd-platform" "$(cat "$work/pk.log")"
rm -f "$work/pk.log"
pout=$(PK_FAILS=9 pk_up)
assert_contains "pikvm 404 gives up" "$pout" "rc=1"
assert_eq "pikvm 404 tries" 6 "$(wc -l <"$work/pk.log" | tr -d ' ')"
assert_contains "pikvm 404 why" "$pout" "download failed: cryptsetup-2.8.9-1-aarch64.pkg.tar.xz from mirror.archlinuxarm.org (The requested URL returned error: 404)
the mirrors lag the package database; tried 6 time(s), the next run tries again"

# A conflict: said which, and what to do; PIKVM_CONFLICTS=remove answers yes
rm -f "$work/pk.log"
pout=$(PK_CONFLICT=1 pk_up)
assert_contains "pikvm conflict fails" "$pout" "rc=1"
assert_contains "pikvm conflict which" "$pout" "
kvmd-4.239-1 and wpa_supplicant-pikvm-2:2.10-9 are in conflict
unattended, pacman keeps the installed package and stops; by hand: rw; pacman -Syu (y to remove it); ro"
assert_eq "pikvm conflict tried once" 1 "$(wc -l <"$work/pk.log" | tr -d ' ')"
rm -f "$work/pk.log"
PIKVM_CONFLICTS=remove PK_FAILS=0 pk_up >/dev/null
assert_eq "pikvm conflicts removed" "pacman -Su --noconfirm --ask=4 --ignore kvmd,kvmd-platform" "$(cat "$work/pk.log")"

# The keyrings go first when the plan has them; any other failure is
# said in pacman's own words, with what a held package or an old keyring
# means
rm -f "$work/pk.log"
printf 'upgrade\tacl\t1\t2\nupgrade\tarchlinux-keyring\t1\t2\nupgrade\tarchlinuxarm-keyring\t1\t2\n' >"$work/pk.plan"
PK_PLAN="$work/pk.plan" PK_FAILS=0 pk_up >/dev/null
assert_eq "pikvm keyrings first" "pacman -S --needed --noconfirm archlinux-keyring archlinuxarm-keyring
pacman -Su --noconfirm --ignore kvmd,kvmd-platform" "$(cat "$work/pk.log")"
rm -f "$work/pk.log"
pout=$(PK_DEPS=1 pk_up)
assert_contains "pikvm other failure in pacman's words" "$pout" "rc=1
error: failed to prepare transaction (could not satisfy dependencies)
:: installing python-dateutil (4.0.0-1) breaks dependency 'python-dateutil<3' required by kvmd
held back in this run: kvmd kvmd-platform. pacman does not upgrade around a package that is held"
rm -f "$work/pk.log"
pout=$(PK_REPLACE=1 pk_up)
assert_contains "pikvm replacement dropped: which, and what to do" "$pout" "rc=1
pacman dropped wiringpi-1:3.19-1 from the upgrade: wiringpi-pikvm-1:3.18-1, upgraded with it, stands in for it
unable to satisfy dependency 'wiringpi>=1:3.19' required by kvmd-fan
unattended, pacman keeps the installed package and stops; by hand: rw; pacman -Syu (y to remove it); ro - or PIKVM_CONFLICTS=remove lets autoupgrade answer yes
with PIKVM_CONFLICTS=remove autoupgrade also tries once more without upgrading wiringpi-pikvm, so that the new package replaces it
held back in this run: kvmd kvmd-platform."
assert_eq "pikvm replacement dropped: one try without the setting" 1 "$(wc -l <"$work/pk.log" | tr -d ' ')"
# With PIKVM_CONFLICTS=remove: once more without upgrading the package
# pacman kept, so that the new one replaces it
rm -f "$work/pk.log"
pout=$(PIKVM_CONFLICTS=remove PK_REPLACE=1 PK_SWAP_OK=1 pk_up)
assert_contains "pikvm replacement: second try goes through" "$pout" "rc=0"
assert_eq "pikvm replacement: second try leaves the kept one out" "pacman -Su --noconfirm --ask=4 --ignore kvmd,kvmd-platform
pacman -Su --noconfirm --ask=4 --ignore kvmd,kvmd-platform,wiringpi-pikvm" "$(cat "$work/pk.log")"
rm -f "$work/pk.log"
pout=$(PIKVM_CONFLICTS=remove PK_REPLACE=1 pk_up)
assert_contains "pikvm replacement: still not possible is said" "$pout" "PIKVM_CONFLICTS=remove is set, and pacman still cannot put this upgrade together"
assert_eq "pikvm replacement: tried twice, not more" 2 "$(wc -l <"$work/pk.log" | tr -d ' ')"
# Both kinds in one failure, as a PiKVM had them: only the dropped one
# whose replacement is needed is left out
printf '%s\n' "warning: removing 'wiringpi-1:3.19-1' from target list because it conflicts with 'wiringpi-pikvm-1:3.18-1'" \
    ":: kvmd-4.241-1 and wpa_supplicant-pikvm-2:2.10-15 are in conflict. Remove wpa_supplicant-pikvm? [y/N]" \
    "error: failed to prepare transaction (could not satisfy dependencies)" \
    ":: unable to satisfy dependency 'wpa_supplicant' required by kvmd" \
    ":: unable to satisfy dependency 'wiringpi>=1:3.19' required by kvmd-fan" >"$work/pk.sample"
assert_eq "pikvm kept instead of its replacement" "wiringpi-pikvm " "$(pikvm_kept_instead "$work/pk.sample")"
# pikvm-update, PiKVM's own updater, does the upgrade where it is
# installed: with --no-reboot when it knows that, never with it for the
# version that powers off then; the reboot it asks for at its end is kept
# from happening; PIKVM_UPDATER=pacman is the way of before
PKU_LOG="$work/pku.log"
export PKU_LOG
# pkupd_make FILE END - a stand-in for pikvm-update [--no-reboot]
# [--power-off] whose end is END: as 0.45 has it (new: a power off when
# asked, else a reboot, and with --no-reboot neither and exit 100; exit
# 101 when kvmd -m fails) or as the version that powers off with
# --no-reboot (old)
pkupd_make() {
    cat >"$1" <<'STUB'
#!/bin/sh
echo "pikvm-update $*" >>"$PKU_LOG"
_opt_no_reboot=""
_opt_power_off=""

while test "$#" != 0; do

    case "$1" in
    --no-reboot) _opt_no_reboot=1 ;;
    --power-off) _opt_power_off=1 ;;
    esac

    shift
done

if [ -e "$PKU_LOG.fail" ]; then
    echo "error: failed to commit transaction (conflicting files)"
    echo "An unexpected error occurred during the update."
    exit 1
fi

# The real commands only where autoupgrade's stand first in the PATH
guarded() {
    case "$(command -v "$1")" in
    */pikvm-bin/"$1") "$1" ;;
    *) echo "$1 NOT KEPT" ;;
    esac
}

STUB

    if [ "$2" = new ]; then
        cat >>"$1" <<'STUB'
if [ -e "$PKU_LOG.kvmd" ]; then
    exit 101
fi

if [ -n "$_opt_power_off" ]; then
    guarded poweroff
elif [ -z "$_opt_no_reboot" ]; then
    guarded reboot
else
    echo "Reboot required. Please perform it manually."
    exit 100
fi
STUB
    else
        cat >>"$1" <<'STUB'
if [ -z "$_opt_no_reboot" ]; then
    guarded reboot
elif [ -z "$_opt_power_off" ]; then
    guarded poweroff
fi
STUB
    fi

    chmod +x "$1"
}
pkupd_make "$work/pkupd" new
pkupd_make "$work/pkupd-old" old
rm -f "$work/pk.log" "$work/pk.out" "$PKU_LOG" "$PKU_LOG.fail"
pout=$(AU_PIKVM_UPDATE_CMD="$work/pkupd" pk_up)
assert_contains "pikvm-update does the upgrade" "$pout" "rc=0"
assert_eq "pikvm-update without its own reboot" "pikvm-update --no-reboot" "$(cat "$PKU_LOG")"
assert_eq "pikvm-update: no pacman upgrade next to it" no "$([ -e "$work/pk.log" ] && echo yes || echo no)"
assert_contains "pikvm-update: its exit 100 is no failure" "$(cat "$work/pk.out")" "Reboot required. Please perform it manually."
: >"$PKU_LOG.kvmd"
pout=$(AU_PIKVM_UPDATE_CMD="$work/pkupd" pk_up)
rm -f "$PKU_LOG.kvmd"
assert_contains "pikvm-update: its exit 101 is said for what it is" "$pout" "rc=101
the packages are upgraded, but the KVMD configuration is no longer valid (kvmd -m fails)"
assert_contains "pikvm: no reboot with an invalid KVMD configuration" "$(AU_KVMD_CMD=false pikvm_reboot_veto && echo vetoed)" "kvmd -m fails"
assert_eq "pikvm: a valid KVMD configuration lets it reboot" free "$(AU_KVMD_CMD=true pikvm_reboot_veto || echo free)"
rm -f "$PKU_LOG" "$work/pk.out"
AU_PIKVM_UPDATE_CMD="$work/pkupd-old" pk_up >/dev/null
assert_eq "pikvm-update that powers off with --no-reboot: run without it" "pikvm-update " "$(cat "$PKU_LOG")"
assert_contains "pikvm-update: its reboot is kept from happening" "$(cat "$work/pk.out")" "autoupgrade: reboot asked for, left to autoupgrade's reboot rules"
assert_not_contains "pikvm-update: the real reboot is not reached" "$(cat "$work/pk.out")" "NOT KEPT"
rm -f "$PKU_LOG" "$work/pk.log"
PIKVM_UPDATER=pacman AU_PIKVM_UPDATE_CMD="$work/pkupd" PK_FAILS=0 pk_up >/dev/null
assert_eq "pikvm updater pacman: as before" "pacman -Su --noconfirm --ignore kvmd,kvmd-platform" "$(cat "$work/pk.log")"
assert_eq "pikvm updater pacman: pikvm-update not run" no "$([ -e "$PKU_LOG" ] && echo yes || echo no)"
: >"$PKU_LOG.fail"
pout=$(AU_PIKVM_UPDATE_CMD="$work/pkupd" pk_up)
assert_contains "pikvm-update failure in its words" "$pout" "rc=1
error: failed to commit transaction (conflicting files)
pikvm-update, PiKVM's own updater, ended with exit 1; its output is in the log"
rm -f "$PKU_LOG" "$PKU_LOG.fail" "$work/pk.log"
assert_eq "pikvm-update holds nothing" yes "$(AU_PIKVM_UPDATE_CMD="$work/pkupd" pikvm_upgrade_whole && echo yes || echo no)"
assert_eq "pacman can hold" no "$(PIKVM_UPDATER=pacman AU_PIKVM_UPDATE_CMD="$work/pkupd" pikvm_upgrade_whole && echo yes || echo no)"
rm -f "$work/pk.log"
pout=$(PK_SIG=1 PK_PLAN="$work/pk.plan" pk_up)
assert_contains "pikvm signature failure said" "$pout" "is unknown trust"
assert_contains "pikvm signature failure what to do" "$pout" "pacman-key --populate archlinux archlinuxarm"
rm -f "$work/pk.log"

# ro busy right after the upgrade: tried again; when it stays busy, a note
# and a reboot flagged
cat >"$work/ro-busy" <<'STUB'
#!/bin/sh
n=$(cat "$RO_COUNT" 2>/dev/null || echo 0)
echo $((n + 1)) >"$RO_COUNT"
[ "$n" -ge "${RO_BUSY:-0}" ] || {
    echo "mount: /: mount point is busy."
    echo "       dmesg(1) may have more information after failed mount system call."
    exit 32
}
STUB
chmod +x "$work/ro-busy"
RO_COUNT="$work/ro.n"
export RO_COUNT
mkdir -p "$work/pkroot/proc/77" "$work/pkroot/proc/78"
printf '7f00-7f01 r-xp 0 b3:02 1 /usr/lib/libssl.so.3 (deleted)\n' >"$work/pkroot/proc/77/maps"
echo nginx >"$work/pkroot/proc/77/comm"
printf '7f00-7f01 r-xp 0 b3:02 1 /usr/lib/libc.so.6\n' >"$work/pkroot/proc/78/maps"
echo sshd >"$work/pkroot/proc/78/comm"
pk_ro() {
    (
        AU_ROOT="$work/pkroot"
        AU_RUN_DIR="$work/pkrun"
        AU_TMP="$work/pktmp"
        AU_LOG_FILE="$work/pk.out"
        AU_RO_CMD="$work/ro-busy"
        AU_PIKVM_RO_SLEEP=0
        AU_RUN_NOTES=""
        pikvm_ro
        printf '%s' "$AU_RUN_NOTES"
        [ -f "$work/pkrun/pikvm-rw-left" ] && echo flagged
    )
}
rm -f "$work/ro.n"
assert_eq "pikvm ro busy once" "" "$(RO_BUSY=1 pk_ro)"
assert_eq "pikvm ro busy once tries" 2 "$(cat "$work/ro.n")"
rm -f "$work/ro.n"
assert_eq "pikvm ro stays busy" "the file systems stayed read-write: ro failed (mount: /: mount point is busy.), replaced files still in use by: nginx; a reboot makes them read-only again
flagged" "$(RO_BUSY=9 pk_ro)"
assert_eq "pikvm ro reboot flagged" yes "$(AU_RUN_DIR="$work/pkrun" AU_ROOT="$work/pkroot" pikvm_reboot_flagged && echo yes || echo no)"
rm -f "$work/ro.n"
pk_ro >/dev/null
assert_eq "pikvm ro marker cleared" no "$([ -f "$work/pkrun/pikvm-rw-left" ] && echo yes || echo no)"
rm -rf "$work/pkroot" "$work/pkrun" "$work/pktmp" "$work/pk.log" "$work/pk.out" "$work/ro-busy" "$work/ro.n"


# ---- reboot policy and post-boot ----
cat >"$work/reboot-stub" <<'STUB'
#!/bin/sh
echo "reboot-stub $*" >>"$AU_CMD_LOG"
STUB
chmod 755 "$work/reboot-stub"
cp "$work/run.conf" "$work/run-auto.conf"
printf 'REBOOT=auto\n' >>"$work/run-auto.conf"
AU_REBOOT_CMD="$work/reboot-stub"
export AU_REBOOT_CMD

RUN_NOW=0330 run_e2e debian debian "$work/run-auto.conf"
assert_rc "auto reboot exit" 20
assert_contains "auto reboot result" "$out" "Result: REBOOTING"
assert_contains "auto reboot scheduled" "$cmds" "reboot-stub 2"
assert_eq "auto reboot expected kernel recorded" yes "$([ -f "$work/rs/state/reboot_expected" ] && echo yes || echo no)"
assert_contains "auto reboot cancel hint" "$out" "To cancel the reboot: autoupgrade --cancel-reboot"

# The loop guard and a reboot that waits for its delay. reboot_phase with
# a boot target of its own (the Debian fixture has none) on a state of
# its own; RP_BOOT is the boot it runs in
# shellcheck disable=SC2317
rp_run() {
    (
        AU_STATE_DIR="$work/rp"
        AU_REPORT="$work/rp/report"
        AU_LOG_FILE=/dev/null
        AU_RUN_ID="20261211-015450-1"
        AU_REBOOT_OVERRIDE=force
        REBOOT_DELAY_MIN=2
        TRIAL_BOOT=never
        AU_REBOOT_FORCED=${RP_FORCED:-}
        kernel_section() { [ -z "${RP_KERNEL_BAD:-}" ]; }
        be_has() { [ "$1" = reboot_veto ] && [ -n "${RP_VETO:-}" ]; }
        be() {
            if [ "$1" = kernel_target ]; then
                echo "7.0.14-33-pve"
            elif [ "$1" = reboot_veto ]; then
                echo "$RP_VETO"
            fi
        }
        kernel_running() { echo "7.0.14-31-pve"; }
        boot_id() { echo "${RP_BOOT:-boot-a}"; }
        xen_role() { echo none; }
        hooks_run() { [ -z "${RP_HOOK_BAD:-}" ]; }
        report_line() { :; }
        log() { :; }
        notify() { :; }
        check_item() { echo "[$1] $2"; }
        reboot_schedule() { echo "scheduled $REBOOT_DELAY_MIN" >>"$work/rp/calls"; }
        run_finish() {
            echo "Result: $1 - $2"
            return "$3"
        }
        reboot_phase "kernel set changed: proxmox-kernel-7.0" "nothing new"
    )
}
rm -rf "$work/rp"
mkdir -p "$work/rp/state"
out=$(rp_run)
assert_contains "loop guard: first run reboots" "$out" "Result: REBOOTING"
assert_eq "loop guard: scheduled once" "scheduled 2" "$(cat "$work/rp/calls")"
assert_eq "loop guard: boot and time noted" "boot-a yes" \
    "$(cat "$work/rp/state/reboot_tried_boot_id") $([ "$(cat "$work/rp/state/reboot_due")" -gt "$(date +%s)" ] && echo yes)"
# A second run while that reboot waits: it has not happened yet, so no
# boot failed (seen on a Proxmox host: "was tried and the system came back")
out=$(rp_run)
assert_contains "loop guard: run during the delay" "$out" "[info] the reboot into 7.0.14-33-pve is scheduled already, by run 20261211-015450-1: at "
assert_contains "loop guard: run during the delay, the ways out" "$out" "(autoupgrade --reboot-now does it now, --cancel-reboot stops it)"
assert_contains "loop guard: run during the delay result" "$out" "Result: REBOOT PENDING - nothing new, the reboot into 7.0.14-33-pve is scheduled already"
assert_not_contains "loop guard: run during the delay, no failed boot" "$out" "was tried and the system came back"
assert_eq "loop guard: not scheduled twice" "scheduled 2" "$(cat "$work/rp/calls")"
# Long past its time in the same boot: stopped by hand, so once more
echo 1000 >"$work/rp/state/reboot_due"
out=$(rp_run)
assert_contains "loop guard: a reboot that did not happen" "$out" "[warn] a reboot into 7.0.14-33-pve was scheduled for "
assert_contains "loop guard: a reboot that did not happen, again" "$out" "and did not happen (stopped by hand?): scheduling it again"
assert_eq "loop guard: scheduled again" "2" "$(grep -c scheduled "$work/rp/calls")"
# Tried in another boot and back on the old kernel: that boot failed
out=$(RP_BOOT=boot-b rp_run)
assert_contains "loop guard: a boot that failed" "$out" "[fail] booting 7.0.14-33-pve was tried and the system came back on 7.0.14-31-pve; not trying again"
assert_contains "loop guard: a boot that failed result" "$out" "Result: ACTION NEEDED - nothing new, earlier boot into 7.0.14-33-pve failed"
assert_eq "loop guard: a boot that failed, no reboot" "2" "$(grep -c scheduled "$work/rp/calls")"
# State of a version that noted no boot: as before
rm -f "$work/rp/state/reboot_tried_boot_id"
assert_contains "loop guard: state without the boot" "$(rp_run)" "was tried and the system came back on"

# A forced reboot (--reboot=force): what stops a reboot only warns. Each
# of them alone stops the reboot that is not forced
# rp_fresh - no state, nothing scheduled
rp_fresh() {
    rm -rf "$work/rp"
    mkdir -p "$work/rp/state"
    : >"$work/rp/calls"
}
rp_fresh
out=$(RP_KERNEL_BAD=1 rp_run)
assert_contains "reboot: a boot target that fails stops it" "$out" "Result: ACTION NEEDED - nothing new, new kernel failed boot verification, not rebooting"
assert_eq "reboot: a boot target that fails, nothing scheduled" "" "$(cat "$work/rp/calls")"
out=$(RP_KERNEL_BAD=1 RP_FORCED=1 rp_run)
assert_contains "forced reboot: past a boot target that fails" "$out" "[warn] forced, so going on all the same: the boot target did not pass its verification (above): this system may not come up"
assert_contains "forced reboot: past a boot target that fails, result" "$out" "Result: REBOOTING"
assert_eq "forced reboot: scheduled" "scheduled 2" "$(cat "$work/rp/calls")"
assert_eq "forced reboot: no block noted" no "$([ -f "$work/rp/state/boot_blocked" ] && echo yes || echo no)"
rp_fresh
out=$(RP_VETO="lbu has changes that are not saved" rp_run)
assert_contains "reboot: a veto stops it" "$out" "[fail] lbu has changes that are not saved"
assert_eq "reboot: a veto, nothing scheduled" "" "$(cat "$work/rp/calls")"
out=$(RP_VETO="lbu has changes that are not saved" RP_FORCED=1 rp_run)
assert_contains "forced reboot: past a veto" "$out" "[warn] forced, so going on all the same: lbu has changes that are not saved"
assert_not_contains "forced reboot: a veto is no failure then" "$out" "[fail]"
assert_eq "forced reboot: past a veto, scheduled" "scheduled 2" "$(cat "$work/rp/calls")"
rp_fresh
assert_contains "reboot: a hook that fails stops it" "$(RP_HOOK_BAD=1 rp_run)" "a pre-reboot hook cancelled the reboot"
out=$(RP_HOOK_BAD=1 RP_FORCED=1 rp_run)
assert_contains "forced reboot: past a hook that fails" "$out" "[warn] forced, so going on all the same: a pre-reboot hook failed, which cancels a reboot"
assert_eq "forced reboot: past a hook, scheduled" "scheduled 2" "$(cat "$work/rp/calls")"
# The kernel that did not come up before is tried again
rp_fresh
rp_run >/dev/null
out=$(RP_BOOT=boot-b RP_FORCED=1 rp_run)
assert_contains "forced reboot: a kernel that failed before" "$out" "[warn] forced, so going on all the same: booting 7.0.14-33-pve was tried before and the system came back on 7.0.14-31-pve"
assert_eq "forced reboot: a kernel that failed before, scheduled" "2" "$(grep -c scheduled "$work/rp/calls")"
assert_eq "forced reboot: the boot it is tried in now" "boot-b" "$(cat "$work/rp/state/reboot_tried_boot_id")"
# One that waits for its delay already: forced, it is scheduled anew
rp_fresh
rp_run >/dev/null
out=$(RP_FORCED=1 rp_run)
assert_not_contains "forced reboot: not put off by the one that waits" "$out" "is scheduled already"
assert_eq "forced reboot: scheduled again" "2" "$(grep -c scheduled "$work/rp/calls")"
# Nothing in the way: a forced reboot is a reboot
rp_fresh
out=$(RP_FORCED=1 rp_run)
assert_not_contains "forced reboot: nothing to go past, nothing said" "$out" "forced, so going on"
assert_contains "forced reboot: nothing to go past, result" "$out" "Result: REBOOTING"

# --cancel-reboot stops it and forgets that the reboot was expected
cancel_run() {
    out=$(
        AU_ROOT="$AU_FIXTURES/roots/debian" PATH="$AU_FIXTURES/bin/debian:$PATH" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/run-auto.conf" --cancel-reboot 2>&1
    )
    rc=$?
}
AU_REBOOT_CANCEL_CMD=true cancel_run
assert_rc "cancel reboot exit" 0
assert_contains "cancel reboot message" "$out" "reboot cancelled; the upgrade stays installed"
assert_eq "cancel reboot forgets expected" no "$([ -f "$work/rs/state/reboot_expected" ] && echo yes || echo no)"
assert_eq "cancel reboot forgets tried" no "$([ -f "$work/rs/state/reboot_tried" ] && echo yes || echo no)"
AU_REBOOT_CANCEL_CMD=false cancel_run
assert_rc "cancel nothing exit" 1
assert_contains "cancel nothing message" "$out" "no scheduled reboot found to cancel"

# --reboot-now: the reboot that waits for its delay, at once
soon_run() {
    out=$(
        AU_ROOT="$AU_FIXTURES/roots/debian" PATH="$AU_FIXTURES/bin/debian:$PATH" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$work/soonrun" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/run-auto.conf" --reboot-now 2>&1
    )
    rc=$?
}
AU_REBOOT_NOW_CMD=true soon_run
assert_rc "reboot now waiting exit" 0
assert_contains "reboot now waiting message" "$out" "rebooting now instead of after the delay"
AU_REBOOT_NOW_CMD=false soon_run
assert_rc "reboot now nothing exit" 1
assert_contains "reboot now nothing message" "$out" "no reboot waits for its delay here (autoupgrade --reboot does one)"
# The waiting script: its sleep ends, it goes on
mkdir -p "$work/soonrun"
printf '#!/bin/sh\nsleep 30\necho rebooted >"%s"\n' "$work/soon.done" >"$work/soonrun/autoupgrade-reboot"
rm -f "$work/soon.done"
sh "$work/soonrun/autoupgrade-reboot" &
echo "$!" >"$work/soonrun/reboot.pid"
sleep 1
soon_run
assert_rc "reboot now script exit" 0
wait 2>/dev/null
assert_eq "reboot now script goes on" rebooted "$(cat "$work/soon.done" 2>/dev/null)"

# --reboot: a reboot now, the way a run does one
run_e2e debian debian "$work/run.conf" --reboot
assert_rc "reboot now exit" 20
assert_contains "reboot now result" "$out" "Result: REBOOTING - reboot asked for by hand"
assert_contains "reboot now scheduled" "$cmds" "reboot-stub 2"
assert_contains "reboot now why" "$out" "reboot needed: asked for by hand (--reboot)"
assert_not_contains "reboot now is not forced" "$out" "Forced:"
run_e2e debian debian "$work/run.conf" --reboot=force
assert_rc "forced reboot exit" 20
assert_contains "forced reboot says so at the top" "$out" "Forced:   what would stop this reboot only warns"
assert_contains "forced reboot result" "$out" "Result: REBOOTING - reboot forced by hand"
assert_contains "forced reboot why" "$out" "reboot needed: forced by hand (--reboot=force)"
assert_contains "forced reboot scheduled" "$cmds" "reboot-stub 2"
# A Xen guest that serves disks to other guests asks its dom0 first
cp -R "$AU_FIXTURES/roots/debian" "$work/xbguestroot"
mkdir -p "$work/xbguestroot/proc/xen" "$work/xbguestroot/sys/bus/xen-backend/devices/vbd-5-51712"
# run_xb ANSWER CONF - autoupgrade --reboot there, the dom0 answering so
run_xb() {
    xb_store
    rm -rf "$work/rs" "$work/cmd.log"*
    out=$(
        AU_NOW_HHMM=1200 AU_TEST_SOURCE=0 AU_ROOT="$work/xbguestroot" \
            PATH="$work/xbbin:$AU_FIXTURES/bin/debian:$AU_FIXTURES/bin/notify:$PATH" \
            XB="$work/xb" XB_LOG="$work/xb.log" XB_SELF=2 XB_ANSWER="$1" AU_XB_ANSWER=2 AU_XEN_POLL=1 \
            AU_CMD_LOG="$work/cmd.log" AU_CURL_LOG="$work/curl.log" AU_DIG_DIR="$work/dig" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$2" --reboot 2>&1
    )
    rc=$?
    cmds=$(cat "$work/cmd.log" 2>/dev/null)
}
run_xb "ok 1" "$work/run.conf"
assert_rc "driver domain reboot exit" 20
assert_contains "driver domain asks" "$out" "asking the dom0 to shut them down"
assert_contains "driver domain answered" "$out" "the dom0 stopped the guests on this host's disks"
assert_contains "driver domain reboots at once" "$cmds" "reboot-stub 0"
assert_contains "driver domain says it runs" "$(cat "$work/xb.log")" "write /local/domain/2/data/autoupgrade/reboot "
run_xb "" "$work/run.conf"
assert_rc "driver domain no answer exit" 30
assert_contains "driver domain no answer" "$out" "Result: ACTION NEEDED - not rebooted: the dom0 did not stop the guests"
assert_not_contains "driver domain no answer no reboot" "$cmds" "reboot-stub"
assert_eq "driver domain no answer not expected" no "$([ -f "$work/rs/state/reboot_expected" ] && echo yes || echo no)"
assert_eq "driver domain no answer stays pending" yes "$([ -f "$work/rs/state/pending_reboot" ] && echo yes || echo no)"
cp "$work/run.conf" "$work/run-never.conf"
printf 'XEN_BACKEND_REBOOT=never\n' >>"$work/run-never.conf"
run_xb "ok 1" "$work/run-never.conf"
assert_contains "driver domain never" "$out" "not rebooting: this host serves disks to other Xen guests"
assert_contains "driver domain never pending" "$out" "Result: REBOOT PENDING"
assert_not_contains "driver domain never no reboot" "$cmds" "reboot-stub"
cp "$work/run.conf" "$work/run-self.conf"
printf 'XEN_BACKEND_REBOOT=self\n' >>"$work/run-self.conf"
run_xb "" "$work/run-self.conf"
assert_contains "driver domain self" "$cmds" "reboot-stub 2"

# Without systemd a script of its own waits, seen in ps by its name
mkdir -p "$work/rbin"
printf '#!/bin/sh\necho rebooted >"%s"\n' "$work/rebooted" >"$work/rbin/reboot"
chmod 755 "$work/rbin/reboot"
(
    eval "$(sed -n '/^reboot_schedule() {/,/^}/p;/^reboot_pid_file() {/,/^}/p' "$top/src/lib/reboot.sh")"
    # shellcheck disable=SC2317
    log() { :; }
    AU_RUN_DIR="$work/rrun"
    AU_ROOT="$work/no-root"
    AU_REBOOT_CMD=""
    REBOOT_DELAY_MIN=0
    PATH="$work/rbin:$PATH"
    reboot_schedule
    wait
)
assert_contains "reboot waits in a script of its own" "$(cat "$work/rrun/autoupgrade-reboot" 2>/dev/null)" "autoupgrade --cancel-reboot stops it"
assert_eq "the script reboots" rebooted "$(cat "$work/rebooted" 2>/dev/null)"

# Without systemd the waiting shell is found by its pid file
sh -c 'sleep 60' &
cancel_pid=$!
echo "$cancel_pid" >"$AU_RUN_DIR/reboot.pid"
cancel_run
assert_rc "cancel by pid exit" 0
assert_eq "cancel by pid stops it" gone "$(kill -0 "$cancel_pid" 2>/dev/null && echo running || echo gone)"
wait "$cancel_pid" 2>/dev/null

run_e2e debian debian "$work/run-auto.conf"
assert_rc "auto reboot outside window exit" 20
assert_contains "auto reboot outside window" "$out" "outside the reboot window 03:00-05:00, the next run inside it reboots"
case "$cmds" in
*reboot-stub*) assert_eq "no reboot outside window" no yes ;;
*) assert_eq "no reboot outside window" no no ;;
esac

run_e2e debian debian "$work/run-auto.conf" --reboot-if-needed
assert_contains "force reboot outside window" "$cmds" "reboot-stub 2"

# A closed window: no reboot and held packages at any time of day, said in
# its own words; a run with --reboot-if-needed does both
cp "$work/run-auto.conf" "$work/run-closed.conf"
printf 'REBOOT_WINDOW=closed\n' >>"$work/run-closed.conf"
RUN_NOW=0330 run_e2e debian debian "$work/run-closed.conf"
assert_rc "closed window exit" 20
assert_contains "closed window: no reboot, and why" "$out" "REBOOT_WINDOW is closed: only a run with --reboot-if-needed reboots"
assert_contains "closed window: held, and until what" "$out" "held until a run with --reboot-if-needed (REBOOT_WINDOW is closed): docker-ce"
assert_contains "closed window: the result" "$out" "Result: REBOOT PENDING"
case "$cmds" in
*reboot-stub*) assert_eq "no reboot with a closed window" no yes ;;
*) assert_eq "no reboot with a closed window" no no ;;
esac

RUN_NOW=0330 run_e2e debian debian "$work/run-closed.conf" --reboot-if-needed
assert_contains "closed window: a run with --reboot-if-needed reboots" "$cmds" "reboot-stub 2"
assert_not_contains "closed window: that run holds nothing" "$out" "held until"
assert_contains "closed window: that run says it upgrades them" "$out" "disruptive (restart services), upgraded now (--reboot-if-needed): docker-ce"

RUN_NOW=0330 run_e2e debian debian "$work/run-auto.conf" --no-reboot
assert_contains "no-reboot overrides" "$out" "Result: REBOOT PENDING"

run_e2e debian debian "$work/run.conf"
assert_contains "notify mode does not reboot" "$out" "not rebooting (REBOOT=notify): reboot by hand"

# The terminal going away (hang-up) does not stop a run once it reboots:
# the hang-up signal is ignored from then on, which the programs it starts
# inherit (bit 0 of SigIgn in /proc/self/status is signal 1, SIGHUP)
cat >"$work/reboot-hup" <<'STUB'
#!/bin/sh
awk '$1 == "SigIgn:" { print "reboot-hup sigign " $2 }' /proc/self/status >>"$AU_CMD_LOG"
STUB
chmod 755 "$work/reboot-hup"

if [ -r /proc/self/status ]; then
    AU_REBOOT_CMD="$work/reboot-hup"
    export AU_REBOOT_CMD
    run_e2e debian debian "$work/run.conf" --reboot-if-needed
    unset AU_REBOOT_CMD
    assert_rc "reboot ignores hang-up exit" 20
    _hup_mask=$(printf '%s\n' "$cmds" | sed -n 's/^reboot-hup sigign //p')
    assert_eq "reboot ignores hang-up" 1 "$((0x${_hup_mask:-0} % 2))"
fi

# The old option name --force-reboot still works
AU_REBOOT_CMD="$work/reboot-stub"
export AU_REBOOT_CMD
run_e2e debian debian "$work/run.conf" --force-reboot
unset AU_REBOOT_CMD
assert_contains "reboot-if-needed (old name) overrides notify" "$cmds" "reboot-stub 2"
case "$(cat "$work/cmd.log.prefs" 2>/dev/null)" in
*docker-ce*) assert_eq "force reboot releases held packages" none held ;;
*) assert_eq "force reboot releases held packages" none none ;;
esac

mkdir -p "$work/hooks/pre-reboot.d"
printf '#!/bin/sh\necho "VMs still running"\nexit 1\n' >"$work/hooks/pre-reboot.d/10-guests"
chmod 755 "$work/hooks/pre-reboot.d/10-guests"
AU_HOOKS_DIR="$work/hooks"
export AU_HOOKS_DIR
RUN_NOW=0330 run_e2e debian debian "$work/run-auto.conf"
unset AU_HOOKS_DIR
assert_rc "pre-reboot hook cancels exit" 30
assert_contains "pre-reboot hook output" "$out" "VMs still running"
case "$cmds" in
*reboot-stub*) assert_eq "hook prevented reboot" no yes ;;
*) assert_eq "hook prevented reboot" no no ;;
esac

# A hook directory others can write is not run from
chmod o+w "$work/hooks/pre-reboot.d"
AU_HOOKS_DIR="$work/hooks"
export AU_HOOKS_DIR
RUN_NOW=0330 run_e2e debian debian "$work/run-auto.conf"
unset AU_HOOKS_DIR
chmod o-w "$work/hooks/pre-reboot.d"
assert_contains "hook dir writable refused" "$out" "hooks in pre-reboot.d not run: $work/hooks/pre-reboot.d must be owned by root and not group/world writable"
assert_not_contains "hook in writable dir not run" "$out" "VMs still running"
unset AU_REBOOT_CMD

# post_boot STATE_EXPECTED - run --post-boot with a prepared state
post_boot() {
    rm -rf "$work/pb"
    mkdir -p "$work/pb/state"
    printf '%s\n' "$1" >"$work/pb/state/reboot_expected"
    printf '%s\n' "$1" >"$work/pb/state/reboot_tried"

    if [ -n "${2:-}" ]; then
        printf '%s\n' "$2" >"$work/pb/state/reboot_xen_role"
    fi
    out=$(
        AU_TEST_SOURCE=0 AU_ROOT="${PB_ROOT:-$AU_FIXTURES/roots/debian}" PATH="$AU_FIXTURES/bin/debian:$PATH" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/pb" AU_LOG_DIR="$work/pb/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" --post-boot 2>&1
    )
    rc=$?
}

post_boot "$(uname -r)"
assert_rc "post-boot ok exit" 0
assert_contains "post-boot ok" "$out" "Result: BOOT OK"
assert_eq "post-boot clears state" "no no" \
    "$([ -f "$work/pb/state/reboot_expected" ] && echo yes || echo no) $([ -f "$work/pb/state/reboot_tried" ] && echo yes || echo no)"

assert_not_contains "post-boot no timing without the state" "$out" "the new kernel started"

# An array that came back without a disk: said, and no reason to take the
# new kernel for a bad one
rm -rf "$work/pbdk"
cp -R "$AU_FIXTURES/roots/debian" "$work/pbdk"
mkdir -p "$work/pbdk/proc" "$work/pbdk/dev"
: >"$work/pbdk/dev/md1"
printf 'md1 : active raid1 sda2[0]\n      9 blocks super 1.2 [2/1] [U_]\n\n' >"$work/pbdk/proc/mdstat"
PB_ROOT="$work/pbdk"
post_boot "$(uname -r)"
unset PB_ROOT
assert_rc "post-boot array without a disk: exit" 0
assert_contains "post-boot array without a disk" "$out" "Result: BOOT OK - $(uname -r); md1 (raid1): degraded, 1 of 2 disks"
assert_eq "post-boot array without a disk: the kernel is good" no "$([ -f "$work/pb/state/reboot_tried" ] && echo yes || echo no)"

# The time the reboot took: 3m05s down, then up 6m40s (as /proc/uptime says)
rm -rf "$work/pbroot"
cp -R "$AU_FIXTURES/roots/debian" "$work/pbroot"
mkdir -p "$work/pbroot/proc"
printf '400.25 1000.00\n' >"$work/pbroot/proc/uptime"
# post_boot writes the state, so the start time goes in through a wrapper
pb_at=$(($(date +%s) - 400 - 185))
PB_ROOT="$work/pbroot"
post_boot_at() {
    rm -rf "$work/pb"
    mkdir -p "$work/pb/state"
    printf '%s\n' "$(uname -r)" >"$work/pb/state/reboot_expected"
    printf '%s\n' "$1" >"$work/pb/state/reboot_at"
    out=$(
        AU_TEST_SOURCE=0 AU_ROOT="$PB_ROOT" PATH="$AU_FIXTURES/bin/debian:$PATH" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/pb" AU_LOG_DIR="$work/pb/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" --post-boot 2>&1
    )
}
post_boot_at "$pb_at"
assert_contains "post-boot timing" "$out" "the new kernel started 3m0"
assert_contains "post-boot timing boot" "$out" "this report runs 6m40s after that"
assert_eq "post-boot timing state cleared" no "$([ -f "$work/pb/state/reboot_at" ] && echo yes || echo no)"
unset PB_ROOT

post_boot "$(uname -r)" dom0
assert_rc "post-boot dom0 without xen exit" 30
assert_contains "post-boot dom0 without xen" "$out" "booted without the Xen hypervisor"
assert_contains "post-boot dom0 without xen status" "$out" "Result: BOOT PROBLEM"

post_boot 9.9.9-new
assert_rc "post-boot fell back exit" 30
assert_contains "post-boot fell back" "$out" "Result: BOOT FELL BACK - booted $(uname -r) instead of 9.9.9-new"
assert_eq "post-boot keeps loop guard" yes "$([ -f "$work/pb/state/reboot_tried" ] && echo yes || echo no)"

rm -rf "$work/pb"
out=$(
    AU_TEST_SOURCE=0 AU_ROOT="$AU_FIXTURES/roots/debian" PATH="$AU_FIXTURES/bin/debian:$PATH" \
        AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/pb" AU_LOG_DIR="$work/pb/log" \
        AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
        $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" --post-boot 2>&1
)
rc=$?
assert_rc "post-boot without pending reboot" 0
assert_eq "post-boot without pending reboot is silent" "" "$out"

# ---- OpenWrt routers ----
# A router as a host of the hosts file: what it answers to a refresh, its
# backup, and an upgrade step by step, with stand-ins for its own tools
owrt="$work/owrt"
mkdir -p "$work/owstate"

# ow_reset - the router as it was, on 25.12.5
ow_reset() {
    rm -rf "$owrt" "$work/owstate" "$work/owbackup"
    mkdir -p "$work/owstate/state/autoupgrade" "$owrt/etc/config" "$owrt/etc/apk" "$owrt/tmp/sysinfo" "$owrt/proc/sys/kernel/random" "$owrt/usr/sbin" \
        "$owrt/overlay/upper/etc/config" "$owrt/overlay/upper/root" "$owrt/dev" "$owrt/lib/apk/db" "$owrt/usr/libexec/rpcd" "$owrt/var/run"
    printf 'NAME="OpenWrt"\nID="openwrt"\nVERSION="25.12.5"\nPRETTY_NAME="OpenWrt 25.12.5"\n' >"$owrt/etc/os-release"
    printf "DISTRIB_ID='OpenWrt'\nDISTRIB_RELEASE='25.12.5'\nDISTRIB_REVISION='r33051-f5dae5ece4'\nDISTRIB_TARGET='mediatek/filogic'\n" >"$owrt/etc/openwrt_release"
    echo "Some Router AX3000" >"$owrt/tmp/sysinfo/model"
    echo "some,router-ax3000" >"$owrt/tmp/sysinfo/board_name"
    echo before-the-flash >"$owrt/proc/sys/kernel/random/boot_id"
    echo "btime 1796240000" >"$owrt/proc/stat"
    : >"$owrt/proc/mounts"
    printf 'dev:    size   erasesize  name\nmtd0: 00000010 00020000 "factory"\nmtd1: 07000000 00020000 "ubi"\n' >"$owrt/proc/mtd"
    echo calibration >"$owrt/dev/mtd0ro"
    echo everything >"$owrt/dev/mtd1ro"
    : >"$owrt/usr/sbin/dropbear"
    chmod 755 "$owrt/usr/sbin/dropbear"
    echo lan >"$owrt/overlay/upper/etc/config/network"
    echo mine >"$owrt/overlay/upper/root/my-script.sh"
    echo '{}' >"$owrt/overlay/upper/etc/board.json"
    echo old >"$owrt/overlay/upper/etc/passwd-"
    echo old >"$owrt/overlay/upper/etc/shadow-"
    mkdir -p "$owrt/overlay/upper/lib/firmware/ath10k"
    echo cal >"$owrt/overlay/upper/lib/firmware/ath10k/cal-pci-0000:00:00.0.bin"
    echo seed >"$owrt/overlay/upper/etc/urandom.seed"
    : >"$work/ow.log"
}

printf 'r1 root@10.0.0.1\n' >"$work/ow.hosts"
printf '%s' '{"result":{"releases":[{"name":"26.10","isEol":false,"latest":{"name":"26.10.0","date":"2026-10-20"}},{"name":"25.12","isEol":false,"latest":{"name":"25.12.7","date":"2026-12-21"}},{"name":"24.10","isEol":true,"latest":{"name":"24.10.8"}}]}}' >"$work/ow.eol.json"

# ow ARGS... - the control center against that router; its output in $out
ow() {
    mkdir -p "$work/owstate/state/autoupgrade/eol"

    for ow_p in alpine-linux debian ubuntu proxmox-ve openwrt; do
        cp "$work/ow.eol.json" "$work/owstate/state/autoupgrade/eol/$ow_p.json"
    done

    out=$(
        PATH="$AU_FIXTURES/bin/openwrt:$PATH" SSH="$AU_FIXTURES/bin/tools/fakessh" XDG_CONFIG_HOME="$work/owstate/config" \
            XDG_STATE_HOME="$work/owstate/state" DEPLOY_HOSTS="$work/ow.hosts" DEPLOY_STATUS="$work/owstate/status" \
            DEPLOY_LOG="$work/owstate/log" DEPLOY_REMOTE_ROOT="$owrt" DESTDIR="$work/owstate/dest" DEPLOY_BACKUPS="$work/owbackup" \
            FAKESSH_LOCK="${OW_LOCK:-}" OW_LOG="$work/ow.log" OW_NEW="${OW_NEW:-25.12.7}" DEPLOY_WAIT_STEP=0.1 DEPLOY_ROUTER_SETTLE=1 \
            DEPLOY_WAIT_LIMIT_SEC=3 RT_RETRY=0 RT_TICK=0.1 FAKESSH_MAXCMD=9000 "$top/tools/deploy.sh" "$@" 2>&1 </dev/null
    )
    rc=$?
}

ow_reset
ow --refresh r1
assert_contains "router: a refresh" "$out" "==> r1: OpenWrt 25.12.5"
assert_eq "router: its state in the cache" "r1|router|25.12.5|OpenWrt 25.12.5" "$(awk -F '\t' '{ print $1 "|" $3 "|" $4 "|" $5 }' "$work/owstate/status")"
owi=$(cut -f 7 "$work/owstate/status")
assert_contains "router: its model" "$owi" "model=Some_Router_AX3000 board=some,router-ax3000 target=mediatek/filogic"
assert_contains "router: its WireGuard peers" "$owi" "wgr=wg0:1/2"
ow --status r1
assert_contains "router: the status" "$out" "25.12.5"
# A deploy puts nothing on it
ow r1
assert_contains "router: a deploy installs nothing" "$out" "nothing is installed on it"
assert_eq "router: nothing is there" no "$([ -e "$work/owstate/dest/usr/local/sbin/autoupgrade" ] && echo yes || echo no)"

# The WireGuard watchdog on a router: what it puts there, said line by
# line, again without a change, its settings, and gone again
printf '0 4 * * * /root/mine.sh' >"$work/ow.cron"
mkdir -p "$owrt/etc/crontabs" "$owrt/etc/init.d"
cp "$work/ow.cron" "$owrt/etc/crontabs/root"
# shellcheck disable=SC2016
echo '	local loglevel="${cronloglevel:-5}"; procd_append_param command -l "${loglevel:-5}"' >"$owrt/etc/init.d/cron"
ow --set WG_WATCH=yes --set MAIL_TO=me@example.org r1
assert_rc "router watch: on" 0
assert_contains "router watch: the program" "$out" "router:   /usr/local/libexec/autoupgrade-wg-watch: created"
assert_contains "router watch: its settings" "$out" "router:   /etc/autoupgrade/wg-watch: created with interfaces= stale=180 action=both notify=no"
assert_contains "router watch: the crontab" "$out" "router:   /etc/crontabs/root: added the line: * * * * * /usr/local/libexec/autoupgrade-wg-watch >/dev/null 2>&1"
assert_contains "router watch: kept over an upgrade" "$out" "router:   /etc/sysupgrade.conf: added the line: /usr/local/libexec/autoupgrade-wg-watch"
assert_contains "router watch: the crontab too, when sysupgrade leaves it out" "$out" "router:   /etc/sysupgrade.conf: added the line: /etc/crontabs/root"
assert_contains "router watch: a cron that logs every run" "$out" "cron writes every run to the log here"
assert_contains "router watch: a setting of autoupgrade" "$out" "r1: not for a router: MAIL_TO"
assert_contains "router watch: says so" "$out" "r1: done, the WireGuard watchdog looks at its tunnels every minute"
assert_eq "router watch: what is there" "yes 2 1" "$([ -x "$owrt/usr/local/libexec/autoupgrade-wg-watch" ] && echo yes || echo no) $(grep -c . "$owrt/etc/crontabs/root") $(grep -c '^0 4 \* \* \* /root/mine.sh$' "$owrt/etc/crontabs/root")"
assert_eq "router watch: autoupgrade itself is not there" no "$([ -e "$owrt/usr/local/sbin/autoupgrade" ] || [ -e "$owrt/etc/autoupgrade/autoupgrade.conf" ] && echo yes || echo no)"
assert_contains "router watch: in the cache" "$(cat "$work/owstate/status")" " wgw=on "
ow --set WG_WATCH=yes r1
assert_contains "router watch: a second time" "$out" "router: nothing had to be changed: it is all as it was"
assert_contains "router watch: all that is there" "$out" "router: all that the WireGuard watchdog has on this router:"
ow --set WG_WATCH_ACTION=restart --set "WG_WATCH_INTERFACES=wg0 wg1" r1
assert_contains "router watch: other settings" "$out" "router:   /etc/autoupgrade/wg-watch: changed to interfaces=wg0,wg1 stale=180 action=restart notify=no"
ow --set WG_WATCH_STALE=60 r1
assert_contains "router watch: a value it cannot have" "$out" "r1: not changed: WG_WATCH_STALE is 150 or more"
assert_eq "router watch: and nothing was changed" "stale=180" "$(grep '^stale=' "$owrt/etc/autoupgrade/wg-watch")"
mkdir -p "$owrt/var/run/autoupgrade-wg-watch"
printf 'status=stuck\ncount=2\nlast=1796240000\nsince=1796241000\n' >"$owrt/var/run/autoupgrade-wg-watch/wg0.state"
ow --refresh r1
assert_contains "router watch: what it knows, at a refresh" "$(cat "$work/owstate/status")" " wgw=on,wg0:stuck:2:1796240000:1796241000:0 "
ow --set WG_WATCH=no r1
assert_contains "router watch: off" "$out" "router:   /etc/autoupgrade/wg-watch: removed"
assert_contains "router watch: off says so" "$out" "r1: done, without the WireGuard watchdog"
assert_eq "router watch: nothing of it stays" "no no no" "$([ -e "$owrt/usr/local" ] && echo yes || echo no) $([ -e "$owrt/etc/autoupgrade" ] && echo yes || echo no) $(grep -q wg-watch "$owrt/etc/sysupgrade.conf" "$owrt/etc/crontabs/root" && echo yes || echo no)"
assert_eq "router watch: the crontab of the owner stays" "0 4 * * * /root/mine.sh" "$(cat "$owrt/etc/crontabs/root")"
ow --set WG_WATCH_ACTION=rebind r1
assert_contains "router watch: a setting without it" "$out" "the WireGuard watchdog is not on this router: WG_WATCH=yes puts it there"
ow_reset
ow --refresh r1

# Its backup: what was changed on it, its settings, its calibration
ow --backup r1
assert_contains "router: backup" "$out" "r1: system saved"
owb=$(find "$work/owbackup/r1/self" -name 'system.tar.gz' | head -n 1)
owl=$(tar -tzf "$owb" 2>/dev/null)
assert_contains "router: backup has what was changed" "$owl" "overlay/upper/root/my-script.sh"
assert_contains "router: backup has the settings" "$owl" "tmp/autoupgrade-backup/config.tar.gz"
assert_contains "router: backup has the calibration" "$owl" "tmp/autoupgrade-backup/flash/factory.bin"
assert_not_contains "router: backup leaves the system partition" "$owl" "ubi.bin"
assert_eq "router: nothing stays there" no "$([ -e "$owrt/tmp/autoupgrade-backup" ] && echo yes || echo no)"
ow --backup r1
assert_contains "router: backup unchanged" "$out" "r1: unchanged"
ow --backup-look r1
assert_not_contains "router: a look before a backup" "$out" "exec request failed"

# u: backup, image, checks, and no flash
ow_reset
ow --refresh r1
ow --run r1
assert_rc "router: tried out" 0
assert_contains "router: tried out says so" "$out" "r1: ready: the router takes the image of OpenWrt 25.12.7 (it has 25.12.5). Nothing was flashed"
assert_not_contains "router: no flash" "$(cat "$work/ow.log")" "sysupgrade $owrt/tmp/firmware.bin"
assert_eq "router: the backup came before the image" "sysupgrade -b|owut download" "$(sed -n 's/^\(sysupgrade -b\|owut download\).*/\1/p' "$work/ow.log" | head -n 2 | paste -s -d '|' -)"
assert_contains "router: files that are not kept" "$out" "/root/my-script.sh"
assert_contains "router: only the files somebody put there" "$out" "[warn] 1 file(s) in no package"
assert_eq "router: image kept here" "image of OpenWrt 25.12.7" "$(cat "$work"/owbackup/r1/self/images/openwrt-25.12.7-*.bin)"
assert_eq "router: image gone there" no "$([ -e "$owrt/tmp/firmware.bin" ] && echo yes || echo no)"

# b: the same, then flashed, back, and looked at
ow --run=reboot-if-needed r1
assert_rc "router: upgraded" 0
assert_contains "router: upgraded says so" "$out" "r1: upgraded from OpenWrt 25.12.5 to 25.12.7, its network is up as before"
assert_not_contains "router: the answer that never comes is no failure" "$out" "Command failed"
assert_contains "router: within its series" "$(cat "$work/ow.log")" "owut download -v --keep -V 25.12 "
assert_contains "router: tested before the flash" "$(tail -n 3 "$work/ow.log")" "sysupgrade -T"
assert_eq "router: the cache has the new release" 25.12.7 "$(cut -f 4 "$work/owstate/status")"

# Nothing newer
OW_OWUT=nothing
export OW_OWUT
ow --run=reboot-if-needed r1
assert_contains "router: nothing newer" "$out" "r1: nothing newer"
unset OW_OWUT

# What stops it, each time with the router as it was
# ow_stops NAME TEXT [VAR=VALUE...] - b on a fresh router ends with TEXT,
# and nothing was flashed
ow_stops() {
    ows_name=$1
    ows_text=$2
    shift 2
    ow_reset
    ow --refresh r1
    ows_log=$(
        # shellcheck disable=SC2163
        export "$@"
        ow --run=reboot-if-needed r1
        printf '%s\n' "$out"
    )
    assert_contains "router: $ows_name" "$ows_log" "$ows_text"
    assert_eq "router: $ows_name, not flashed" before-the-flash "$(cat "$owrt/proc/sys/kernel/random/boot_id")"
}

ow_stops "refused for its settings" "only without its settings" \
    "OW_REFUSE=upgrade: The device is supported, but the config is incompatible to the new image (1.0->1.1). Please upgrade without keeping config (sysupgrade -n)."
# Settings of another router brought its compat_version along: the model
# itself (board.json, nothing there is 1.0) has the one of the image
OW_REFUSE="upgrade: The device is supported, but the config is incompatible to the new image (1.1->1.0). Please upgrade without keeping config (sysupgrade -n)."
export OW_REFUSE
ow_reset
echo '{ "model": { "id": "some,router-ax3000" }, "system": { "ntpserver": "" } }' >"$owrt/etc/board.json"
ow --refresh r1
ow --run=reboot-if-needed r1
assert_contains "router: settings of another router" "$out" "its settings say they are version 1.1, and this model is 1.0"
assert_contains "router: settings of another router, what to do" "$out" "uci set system.@system[0].compat_version='1.0' && uci commit system"
assert_eq "router: settings of another router, not flashed" before-the-flash "$(cat "$owrt/proc/sys/kernel/random/boot_id")"

# A model that is 1.1 itself, and an image from before that
echo '{ "system": { "compat_version": "1.1" } }' >"$owrt/etc/board.json"
ow --run=reboot-if-needed r1
assert_contains "router: a model with that version" "$out" "only without its settings"
unset OW_REFUSE
rm -f "$owrt/etc/board.json"
ow_stops "refused for its layout" "the flash layout or the boot loader of this model changed" \
    "OW_REFUSE=upgrade: The device is supported, but this image is incompatible for sysupgrade based on the image version (1.0->2.0)."
ow_stops "another board" "the image is for another board than some,router-ax3000" "OW_REFUSE=upgrade: Device some,router-ax3000 not supported by this image"
ow_stops "WireGuard not in the image" "the image lacks what this router needs to be reached again: kmod-wireguard, wireguard-tools" "OW_MANIFEST=dropbear"
ow_stops "a package that is gone" "does not have these packages of this router: luci-app-own" OW_OWUT=missing
ow_stops "older packages" "some packages would get an older version" OW_OWUT=downgrade
ow_stops "a busy build server" "no image came from the build server: Build failed with status 500" OW_OWUT=busy
assert_eq "router: asked three times" 3 "$(grep -c '^owut download' "$work/ow.log")"
ow_stops "a build that hangs" "no image came from the build server: nothing was heard for" OW_OWUT=hang RT_STALL=5
assert_eq "router: a build that hangs is asked for once" 1 "$(grep -c '^owut download' "$work/ow.log")"
assert_contains "router: how far the build server is" "$ows_log" "in the queue of the build server, 7 before this one"
ow_stops "a queue that stands still" "no step further in 0 minutes (in the queue, 7 before this one)" OW_OWUT=hang RT_STUCK=5

# A build that takes its time: each state of it once, nothing of owut's
# own lines about it, and what is said comes at once
ow_reset
ow --refresh r1
OW_OWUT=slow
export OW_OWUT
ow --run r1
unset OW_OWUT
assert_contains "router: a slow build ends well" "$out" "Nothing was flashed"
assert_eq "router: the queue is said once" 1 "$(printf '%s\n' "$out" | grep -c 'in the queue of the build server, 4 before this one')"
assert_contains "router: how far the queue is" "$out" "  [######################........] 75%  1 before it"
assert_not_contains "router: no marks of the steps" "$out" "#rt "
assert_contains "router: the build server at work" "$out" "s: started - building image"
assert_not_contains "router: not owut's own lines" "$out" "Progress: "
eval "$(sed -n '/^router_show() {/,/^}/p; /^router_queue() {/,/^}/p; /^board_show() {/,/^}/p; /^phase_set() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/owshow"

# On a terminal the bar is one line that is written over, and is gone
# when the build begins; the time left is by how fast the queue moved
ow_bar=$(printf '#rt queue 177 177 0\n#rt queue 177 118 600\nit builds\n' |
    (stage="$work/owshow" DEPLOY_BOARD=1 router_show "$work/owshow") | tr '\033\r' '^!')
assert_contains "router: the bar on a terminal" "$ow_bar" "!  [#########.....................] 33%  118 before it, about 21 min to its turn^[K"
assert_contains "router: the bar is written over" "$ow_bar" "^[1A!  [#########"
assert_contains "router: the bar goes" "$ow_bar" "^[1A^[Jit builds"
assert_eq "router: the queue as what it does" "in the queue: 118 before it, about 21 min to its turn" "$(cat "$work/owshow/phase")"
ow_bar=$(printf '#rt queue 9 x;id 1\n#rt queue 9\n#rt queue 0 0 0\n' | router_show "$work/owshow")
assert_eq "router: a queue that is no numbers" "  [##############################] 100%  0 before it" "$ow_bar"
{
    printf '** WARNING: connection is not using a post-quantum key exchange algorithm.\n** This session may be vulnerable to "store now, decrypt later" attacks.\n** The server may need to be upgraded. See https://openssh.com/pq.html\n'
    printf 'first line\n#rt step building the image: queued\n#rt result ready\n'
    sleep 3
} | router_show "$work/owshow" >"$work/owshow/out" &
ow_show_pid=$!
sleep 1
assert_eq "router: a line is shown before the next one comes" "first line" "$(cat "$work/owshow/out")"
assert_eq "router: what it does now" "building the image: queued" "$(cat "$work/owshow/phase")"
wait "$ow_show_pid"

# A handshake that takes too long is tried again, three times in all
ow_reset
ow --refresh r1
FAKESSH_SLOW="$work/ow.slow"
export FAKESSH_SLOW
echo 2 >"$FAKESSH_SLOW"
ow --run r1
assert_contains "router: slow at first" "$out" "timed out): try 3 of 3"
assert_contains "router: slow at first, ends well" "$out" "Nothing was flashed"
echo 9 >"$FAKESSH_SLOW"
ow --run=reboot-if-needed r1
unset FAKESSH_SLOW
assert_contains "router: slow for good" "$out" "the port is open, but its ssh server did not answer in time"
assert_eq "router: slow for good, three tries" 6 "$(cat "$work/ow.slow")"
ow_stops "no backup" "no upgrade without a backup: sysupgrade -b gave no copy" OW_NOBACKUP=1
assert_not_contains "router: no image without a backup" "$(cat "$work/ow.log")" "owut"

# The old system starts again, one that does not come back, an interface
# that stays down
ow_reset
ow --refresh r1
OW_SLOT=1
export OW_SLOT
ow --run=reboot-if-needed r1
unset OW_SLOT
assert_rc "router: the old slot" 1
assert_contains "router: the old slot says so" "$out" "it rebooted into OpenWrt 25.12.5 again, not 25.12.7"
ow_reset
ow --refresh r1
OW_LOST=1
export OW_LOST
ow --run=reboot-if-needed r1
unset OW_LOST
assert_rc "router: lost" 1
assert_contains "router: lost says where its backup is" "$out" "not back after the flash: its backup is in $work/owbackup/r1/self"
ow_reset
ow --refresh r1
OW_DOWN=wan
export OW_DOWN
ow --run=reboot-if-needed r1
unset OW_DOWN
assert_contains "router: an interface stays down" "$out" "upgraded to OpenWrt 25.12.7, not up as before: interface wan"

# U and B: the next series, where lower version numbers are usual
ow_reset
ow --refresh r1
OW_NEW=26.10.0
OW_OWUT=downgrade
export OW_OWUT
ow --run=release-upgrade,reboot-if-needed r1
unset OW_OWUT OW_NEW
assert_contains "router: the next series" "$out" "r1: upgraded from OpenWrt 25.12.5 to 26.10.0"
assert_contains "router: asked for the series" "$(cat "$work/ow.log")" "owut download -v --keep --force -V 26.10 "

# A dry run changes nothing and takes no backup
ow_reset
ow --refresh r1
ow --run=dry-run r1
assert_contains "router: dry run looks" "$(cat "$work/ow.log")" "owut check -v -V 25.12"
assert_not_contains "router: dry run builds nothing" "$(cat "$work/ow.log")" "download"
assert_eq "router: dry run, no backup" no "$([ -d "$work/owbackup/r1/self" ] && echo yes || echo no)"

# Not known as a router yet: nothing is put on it, then it is known
ow_reset
ow r1
assert_contains "router: found by a deploy" "$out" "an OpenWrt router, nothing is installed on it"
assert_eq "router: known from then on" router "$(cut -f 3 "$work/owstate/status")"

# A run of one that is not known yet does not go on
ow_reset
ow --run=reboot-if-needed r1
assert_contains "router: found by a run" "$out" "It is known as one from now on: run it again"
assert_eq "router: found by a run, not flashed" before-the-flash "$(cat "$owrt/proc/sys/kernel/random/boot_id")"

# Nobody is asked whose guest a new router is
ow_reset
printf 'r1 root@10.0.0.1\ndom0 root@10.0.0.9\n' >"$work/ow.hosts"
printf 'dom0\t2026-12-23T00:00:00Z\tok\t0.9.136 (x)\tAlpine, Xen dom0\tdaily\tos=alpine xen=dom0 domus=web\n' >"$work/owstate/status"
ow r1
assert_not_contains "router: no host is asked whose guest it is" "$out" "that can hold guests"
assert_not_contains "router: no host is asked at all" "$out" "dom0"
printf 'r1 root@10.0.0.1\n' >"$work/ow.hosts"

# The overview: a newer release of its series, a newer series, WireGuard
ow_reset
ow --refresh r1
ow --export
owx=$(printf '%s\n' "$out" | grep -a 'r1' | grep -a 'OpenWrt 25.12.7 is out')
assert_contains "router: the overview says what is out" "$owx" "OpenWrt 25.12.7 is out: b upgrades it"
assert_contains "router: and the newer series" "$owx" "a newer OS release is out: 26.10"
assert_contains "router: its OS" "$owx" "owrt 25.12"
assert_not_contains "router: no daily run is no fault" "$owx" "no daily run"
assert_not_contains "router: nor that nothing is installed" "$owx" "not installed"
sed -i 's/ wgr=[^ ]*/ wgr=wg0:0\/2/; s/ ovl=[^ ]*/ ovl=95/' "$work/owstate/status"
ow --export
assert_contains "router: nobody on WireGuard" "$out" "wg0: no peer with a handshake"
assert_contains "router: its flash is full" "$out" "its writable flash is 95% full"

# A WireGuard server, none of whose peers has an endpoint in the settings:
# clients come and go, that nobody is there is no fault
OW_WGSERVER=1
export OW_WGSERVER
ow --refresh r1
unset OW_WGSERVER
assert_contains "router: a WireGuard server" "$(grep '^r1	' "$work/owstate/status")" "wgr=wg0:1/2:in"
sed -i 's/ wgr=[^ ]*/ wgr=wg0:0\/2:in/' "$work/owstate/status"
ow --export
assert_not_contains "router: a WireGuard server with nobody on it" "$out" "no peer with a handshake"

# One from before 24.10: an image of OpenWrt's own, one series at a time.
# The list of the images of a target is one line, as OpenWrt has it
ow_old() {
    ow_reset
    sed -i "s/25\.12\.5/21.02.0/g" "$owrt/etc/openwrt_release" "$owrt/etc/os-release"
    printf '%s' '{"result":{"releases":[{"name":"25.12","isEol":false,"latest":{"name":"25.12.7"}},{"name":"24.10","isEol":true,"latest":{"name":"24.10.8"}},{"name":"23.05","isEol":true,"latest":{"name":"23.05.6"}},{"name":"22.03","isEol":true,"latest":{"name":"22.03.7"}},{"name":"21.02","isEol":true,"latest":{"name":"21.02.7"}}]}}' >"$work/ow.eol.json"
    rm -rf "$work/owweb"

    for owo_v in 21.02.7 22.03.7 23.05.6; do
        owo_d="$work/owweb/$owo_v/targets/mediatek/filogic"
        owo_i="openwrt-$owo_v-mediatek-filogic-some_router-ax3000"
        mkdir -p "$owo_d"
        echo "image of OpenWrt $owo_v" >"$owo_d/$owo_i-squashfs-sysupgrade.bin"
        owo_s=$(sha256sum "$owo_d/$owo_i-squashfs-sysupgrade.bin" | cut -d ' ' -f 1)
        printf '%s' '{"arch_packages":"x","default_packages":["base-files","dropbear"],"metadata_version":1,"profiles":{"other_some_router-ax3000":{"device_packages":[],"image_prefix":"o","images":[{"name":"wrong.bin","sha256":"00","type":"sysupgrade"}],"supported_devices":["o"],"titles":[{"model":"O"}]},"some_router-ax3000":{"device_packages":['"${OW_DEVPKG:-}"'],"image_prefix":"'"$owo_i"'","images":[{"filesystem":"squashfs","name":"'"$owo_i"'-factory.bin","sha256":"11","sha256_unsigned":"11","type":"factory"},{"filesystem":"squashfs","name":"'"$owo_i"'-squashfs-sysupgrade.bin","sha256":"'"$owo_s"'","sha256_unsigned":"22","type":"sysupgrade"}],"supported_devices":["some,router-ax3000"],"titles":[{"model":"AX3000","vendor":"Some"}]}},"target":"mediatek/filogic","version_number":"'"$owo_v"'"}' >"$owo_d/profiles.json"
    done

    mkdir -p "$owrt/overlay/upper/usr/lib/opkg/info" "$owrt/usr/lib/opkg"
    : >"$owrt/overlay/upper/usr/lib/opkg/info/tcpdump.control"
    : >"$owrt/overlay/upper/usr/lib/opkg/info/libpcap1.control"
    printf 'Package: base-files\nStatus: install user installed\n\nPackage: tcpdump\nVersion: 4\nStatus: install user installed\n\nPackage: libpcap1\nStatus: install ok installed\n' >"$owrt/usr/lib/opkg/status"
    ow --refresh r1
}
# How it is, and that nothing was flashed or was
ow_is() { sed -n "s/^DISTRIB_RELEASE='\(.*\)'/\1/p" "$owrt/etc/openwrt_release"; }
cp "$work/ow.eol.json" "$work/ow.eol.json.keep"
OW_DEVPKG='"kmod-wireguard","wireguard-tools"'
DEPLOY_OPENWRT_URL="file://$work/owweb"
export DEPLOY_OPENWRT_URL
ow_old
ow --export
owx=$(printf '%s\n' "$out" | grep -a '^row	r1	')
assert_contains "router: an old one" "$owx" "too old: B takes it one series further, to 22.03"
assert_not_contains "router: an old one is not for b" "$owx" "b upgrades it"
ow --run=release-upgrade r1
assert_contains "router: an old one, tried" "$out" "the router takes the image of OpenWrt 22.03.7 (it has 21.02.0). Nothing was flashed: B does that"
assert_contains "router: an old one, what is gone after it" "$out" "are gone after this: tcpdump"
assert_not_contains "router: an old one, not what came with it" "$out" "libpcap1"
assert_eq "router: an old one, not flashed" 21.02.0 "$(ow_is)"
assert_eq "router: an old one, nothing left in its memory" no "$([ -e "$owrt/tmp/firmware.bin" ] && echo yes || echo no)"
assert_not_contains "router: an old one is not for the build server" "$(cat "$work/ow.log")" "owut download -v --keep -V 22"
ow --run=release-upgrade,reboot-if-needed r1
assert_contains "router: an old one, one series further" "$out" "from OpenWrt 21.02.0 to 22.03.7, its network is up as before"
assert_contains "router: an old one, the next step" "$out" "the next step is OpenWrt 23.05"
assert_eq "router: an old one, flashed" 22.03.7 "$(ow_is)"
assert_eq "router: an old one, its image is kept" "image of OpenWrt 22.03.7" "$(find "$work/owbackup/r1" -name 'openwrt-22.03.7-2*.bin' -exec cat {} + | sort -u)"
ow --run=release-upgrade,reboot-if-needed r1
assert_eq "router: an old one, and further" 23.05.6 "$(ow_is)"
ow_old
FAKESSH_SAYS="** WARNING: connection is not using a post-quantum key exchange algorithm."
export FAKESSH_SAYS
ow --run=reboot-if-needed r1
unset FAKESSH_SAYS
assert_eq "router: an old one, within its series" 21.02.7 "$(ow_is)"
assert_not_contains "router: an old one, not what ssh says of its server" "$out" "post-quantum"
ow --run=reboot-if-needed r1
assert_contains "router: an old one, nothing newer there" "$out" "nothing newer"
ow --run=dry-run r1
assert_contains "router: an old one, looked at" "$out" "the newest release of 21.02: 21.02.7"

# What stops it: each time as it was
ow_old_stops() {
    assert_contains "router: an old one, $1" "$out" "$2"
    assert_eq "router: an old one, $1, not flashed" 21.02.0 "$(ow_is)"
}
ow_old
echo changed >>"$work/owweb/22.03.7/targets/mediatek/filogic/openwrt-22.03.7-mediatek-filogic-some_router-ax3000-squashfs-sysupgrade.bin"
ow --run=release-upgrade,reboot-if-needed r1
ow_old_stops "a wrong checksum" "the image is not what OpenWrt's list says"
ow_old
OW_REFUSE="upgrade: The device is supported, but the config is incompatible to the new image (1.0->1.1)."
export OW_REFUSE
ow --run=release-upgrade,reboot-if-needed r1
unset OW_REFUSE
ow_old_stops "refused by the router" "only without its settings"
ow_old
rm -rf "$work/owweb/22.03.7"
ow --run=release-upgrade,reboot-if-needed r1
ow_old_stops "not to be had" "not fetched: file://"
ow_old
echo "some,other" >"$owrt/tmp/sysinfo/board_name"
ow --run=release-upgrade,reboot-if-needed r1
ow_old_stops "a model without an image" "has no image to upgrade this model with (some_other)"
OW_DEVPKG=""
ow_old
ow --run=release-upgrade,reboot-if-needed r1
ow_old_stops "WireGuard not in the image" "lacks what this router needs to be reached again: kmod-wireguard wireguard-tools"
unset DEPLOY_OPENWRT_URL OW_DEVPKG
mv "$work/ow.eol.json.keep" "$work/ow.eol.json"
ow_reset
ow --refresh r1

# An older version than here is what --outdated looks for: no router
ow --outdated
assert_contains "router: not outdated" "$out" "Every host has"

# Routers last, one by one, one that others are reached through after the
# other; nothing changes without a router
printf 'dom root@10.0.0.9\nr1 root@10.0.0.1\nweb root@10.0.0.5 via=root@10.0.0.1\nr2 root@10.0.0.2\n' >"$work/ow.hosts2"
sed 's/^r1/r2/' "$work/owstate/status" >"$work/ow.status2"
cat "$work/ow.status2" >>"$work/owstate/status"
ow_waves() {
    (
        eval "$(sed -n '/^router_waves() {/,/^}/p;/^routers_among() {/,/^}/p' "$top/tools/deploy.sh")"
        # shellcheck disable=SC2034
        stage=$work
        # shellcheck disable=SC2317,SC2329
        status_used() { :; }
        # shellcheck disable=SC2317,SC2329
        status_file() { echo "$work/owstate/status"; }
        # shellcheck disable=SC2317,SC2329
        hosts_lines() { cat "$work/ow.hosts2"; }
        router_waves "$@"
    )
}
assert_eq "router: waves" "web|dom|r2|r1" "$(printf 'web r1 r2\ndom\n' | ow_waves dom web r1 r2 | paste -s -d '|' -)"
# The way to another router is its second address, as over a VPN
cp "$work/ow.hosts2" "$work/ow.hosts2.keep"
printf 'r1 root@192.168.29.1 wait=1 alt=root@10.99.90.9 group=g\nr2 root@192.168.29.2 wait=1 alt-via=root@10.99.90.9 group=g\n' >"$work/ow.hosts2"
assert_eq "router: waves, reached through the second address" "r2|r1" "$(printf 'r1 r2\n' | ow_waves r1 r2 | paste -s -d '|' -)"
mv "$work/ow.hosts2.keep" "$work/ow.hosts2"
assert_eq "router: waves without one" "web x|dom" "$(printf 'web x\ndom\n' | ow_waves dom web x | paste -s -d '|' -)"

# Two routers in one run: one that does not come back stops the next
printf 'r1 root@10.0.0.1\nr2 root@10.0.0.2\n' >"$work/ow.hosts"
OW_LOST=1
OW_LOCK=$work/owlock
export OW_LOST
ow --run=reboot-if-needed r1 r2
unset OW_LOST OW_LOCK
assert_contains "router: the next one is left alone" "$out" "r1 did not come back, so no other router is touched now"
assert_eq "router: one flash only" 1 "$(grep -c "^sysupgrade $owrt/tmp/firmware.bin" "$work/ow.log")"
printf 'r1 root@10.0.0.1\n' >"$work/ow.hosts"

# The measurements with root: the program goes along
ow_reset
ow --refresh r1
printf 'cpu 10 0 10 80 0 0 0 0\n' >"$owrt/proc/stat"
echo "100.0 90.0" >"$owrt/proc/uptime"
echo "0.42 0.1 0.1 1/50 99" >"$owrt/proc/loadavg"
HOST_WATCH_LINES=1
export HOST_WATCH_LINES
ow --watch r1 1
unset HOST_WATCH_LINES
assert_contains "router: measured" "$out" "load1=0.42"

# --gate: a control center without root can look at it, and no more
printf 'root:x:0:0:root:/root:/bin/ash\n' >"$owrt/etc/passwd"
printf 'root:x:0:\n' >"$owrt/etc/group"
printf 'root:x1x:0:0:99999:7:::\n' >"$owrt/etc/shadow"
printf '/bin/ash\n' >"$owrt/etc/shells"
printf '## files to keep\n' >"$owrt/etc/sysupgrade.conf"
mkdir -p "$owrt/etc/ssh" "$work/owstate/config/autoupgrade"
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIRouterHostKeyRouterHostKeyRouterHostKey0123 r1" >"$owrt/etc/ssh/ssh_host_ed25519_key.pub"
owk="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIWebClientKeyWebClientKeyWebClientKey012345 web@center"
printf 'GATE_PUBKEY="%s"\nSIGN_PUBKEY="%s"\n' "$owk" "$owk" >"$work/owstate/config/autoupgrade/deploy.conf"
ow_gate() {
    DEPLOY_ACCESS=${OW_ACCESS:-root}
    export DEPLOY_ACCESS
    out=$(
        PATH="$AU_FIXTURES/bin/openwrt:$PATH" SSH="$AU_FIXTURES/bin/tools/fakessh" XDG_CONFIG_HOME="$work/owstate/config" HOME="$work/owstate" \
            XDG_STATE_HOME="$work/owstate/state" DEPLOY_HOSTS="$work/ow.hosts" DEPLOY_STATUS="$work/owstate/status" \
            DEPLOY_LOG="$work/owstate/log" DEPLOY_REMOTE_ROOT="$owrt" DESTDIR="$owrt" DEPLOY_BACKUPS="$work/owbackup" JS_SERVER=dropbear JS_DROPBEAR=2025.89 FAKESSH_MAXCMD=9000 \
            "$top/tools/deploy.sh" "$@" 2>&1 </dev/null
    )
    unset DEPLOY_ACCESS
}
# On several at once: each is said to be done, and the run goes to its end
cp "$work/ow.hosts" "$work/ow.hosts.keep"
cp -a "$owrt" "$work/owrt.keep"
cp -a "$work/owstate" "$work/owstate.keep"
printf 'r1 root@10.0.0.1\nr2 root@10.0.0.2 alt=root@10.9.0.2\n' >"$work/ow.hosts"
FAKESSH_LOCK="$work/ow.lock"
export FAKESSH_LOCK
ow_gate --gate r1 r2
assert_contains "router gate: several, the first" "$out" "  r1                   done, a control center can look at it"
assert_contains "router gate: several, the second" "$out" "  r2                   done, a control center can look at it"
assert_contains "router gate: several, to the end" "$out" "The gate is set up."
assert_not_contains "router gate: several, nothing goes on after it" "$out" "cannot create"

# The same for a run that is started from the overview or the web, which
# has a list of its hosts
rm -rf "$work/ow.results"
mkdir -p "$work/ow.results"
DEPLOY_RESULTS="$work/ow.results"
export DEPLOY_RESULTS
ow --run r1 r2
unset DEPLOY_RESULTS
assert_eq "routers: a listed run goes to its end" 2 "$(printf '%s\n' "$out" | grep -c '^  r[12]  .*OpenWrt 25.12.7 can be flashed (b)')"
unset FAKESSH_LOCK
mv "$work/ow.hosts.keep" "$work/ow.hosts"
rm -rf "$owrt" "$work/owstate"
mv "$work/owrt.keep" "$owrt"
mv "$work/owstate.keep" "$work/owstate"
# Also on one that was never asked, in one go
rm -f "$work/owstate/status"
ow_gate --gate r1
assert_contains "router gate: said" "$out" "jump: a key looks at this router, takes its backup and does nothing else (web@center)"
assert_contains "router gate: what was changed" "$out" "jump:   /etc/autoupgrade-jump/gate: created, owned by root"
assert_contains "router gate: the text for the center" "$out" "au-host v=1 name=r1 addr=10.0.0.1 port=22 user=autoupgrade hostkey=ssh-ed25519:AAAAC3"
assert_eq "router gate: the key only looks" "no-pty,no-agent-forwarding,no-X11-forwarding,no-port-forwarding,command=\"/etc/autoupgrade-jump/gate\" $owk" \
    "$(cat "$owrt/etc/autoupgrade-jump/.ssh/authorized_keys")"
assert_eq "router gate: kept over an upgrade" "/etc/autoupgrade-jump/|/usr/libexec/rpcd/autoupgrade|/usr/share/acl.d/autoupgrade.json" "$(grep autoupgrade "$owrt/etc/sysupgrade.conf" | paste -s -d '|' -)"
assert_contains "router gate: the root part is said" "$out" "jump:   /usr/libexec/rpcd/autoupgrade: created, owned by root"
assert_contains "router gate: who may ask for it is said" "$out" "jump:   /usr/share/acl.d/autoupgrade.json: created, owned by root"
assert_contains "router gate: what was told to read it is said" "$out" "jump:   rpcd and ubusd: told to read their files again (no restart)"
assert_contains "router gate: what is in a backup is said" "$out" "its keys and passwords are in it"
assert_eq "router gate: the user may ask for the backup only" '{"user":"autoupgrade","access":{"autoupgrade":{"methods":["backup"]}}}' \
    "$(tr -d ' \t\n' <"$owrt/usr/share/acl.d/autoupgrade.json")"
assert_eq "router gate: only root writes that list" 644 "$(stat -c %a "$owrt/usr/share/acl.d/autoupgrade.json")"
assert_contains "router gate: the overview has its user" "$(cut -f 7 "$work/owstate/status")" "gate=autoupgrade "
ow_gate --gate r1
assert_contains "router gate twice: nothing changed" "$out" "nothing had to be changed on this machine"

# What the key can ask for
owg() {
    owg_stage
    SSH_ORIGINAL_COMMAND="$1" "$work/ow.gate" 2>&1 </dev/null
}
# The gate and its root part, staged: with the root of the test router and
# its tools, run by the shell under test
owg_stage() {
    ow_path="PATH=\"$AU_FIXTURES/bin/openwrt:$PATH\""
    ow_sh=$(command -v "${AU_TEST_SHELL%% *}")
    sed "1s|.*|#!$ow_sh${AU_TEST_SHELL#"${AU_TEST_SHELL%% *}"}|; s|^GATE_ROOT=\"\"|GATE_ROOT=\"$owrt\"|; s|^PATH=.*|$ow_path|" "$owrt/etc/autoupgrade-jump/gate" >"$work/ow.gate"
    OW_HALF="$work/ow.half"
    export OW_HALF
    sed "1s|.*|#!$ow_sh${AU_TEST_SHELL#"${AU_TEST_SHELL%% *}"}|; s|^RB_ROOT=\"\"|RB_ROOT=\"$owrt\"|; s|^PATH=.*|$ow_path|" "$owrt/usr/libexec/rpcd/autoupgrade" >"$OW_HALF"
    chmod 755 "$work/ow.gate" "$OW_HALF"
}
assert_eq "router gate: caps" "gate=1 caps=caps,info,watch,backup" "$(owg caps)"
assert_contains "router gate: info" "$(owg info)" "#router 25.12.5"
assert_contains "router gate: watch" "$(HOST_WATCH_LINES=1 owg 'watch 1')" "load1=0.42"
for ow_r in "" sh "info x" "watch 0" "watch 61" "watch 1;id" "backup settings" "backup settings x" "backup settings abc" \
    "backup settings - x" "backup medium -" "backup settings -;id" "au --reboot" "install"; do
    assert_contains "router gate: refuses '$ow_r'" "$(owg "$ow_r")" "gate: refused: "
done
assert_contains "router gate: says who can" "$(owg 'au --reboot')" "comes from a machine with root on it"

# The backup through the gate: root makes it, told nothing, and it goes
# through a pipe; what the center has already is not sent
owg "backup settings -" >"$work/ow.bk"
assert_eq "router gate backup: what it is" "#router|#kind tar|#name tar.gz" "$(sed -n 1,3p "$work/ow.bk" | paste -s -d '|' -)"
ow_sum=$(sed -n 's/^#sum //p;/^#data/q' "$work/ow.bk")
assert_eq "router gate backup: its sum" 64 "${#ow_sum}"
sed '1,/^#data$/d' "$work/ow.bk" >"$work/ow.tgz"
ow_tar=$(tar -tzf "$work/ow.tgz" 2>&1)
assert_contains "router gate backup: the changes" "$ow_tar" "overlay/upper/etc/config/network"
assert_contains "router gate backup: the calibration" "$ow_tar" "tmp/autoupgrade-backup/flash/factory.bin"
assert_eq "router gate backup: nothing of it is left" "no no" \
    "$([ -e "$owrt/tmp/autoupgrade-backup" ] && echo yes || echo no) $(find "$owrt/var/run/autoupgrade-backup" -type f -size +1k | grep -q . && echo yes || echo no)"
assert_eq "router gate backup: the pipe is for the user of the gate" "640 750" "$(stat -c %a "$owrt/var/run/autoupgrade-backup/out") $(stat -c %a "$owrt/var/run/autoupgrade-backup")"
ow_bk=$(owg "backup settings $ow_sum")
assert_contains "router gate backup: the same as before" "$ow_bk" "#same"
assert_not_contains "router gate backup: not sent again" "$ow_bk" "#data"
ow_bk=$(owg "backup settings skip")
assert_contains "router gate backup: only what it is" "$ow_bk" "#skipped"
assert_not_contains "router gate backup: left out" "$ow_bk" "#data"
assert_contains "router gate backup: rpcd that does not answer" "$(OW_NO_RPCD=1 owg 'backup settings -')" "#error the router did not begin its backup (Command failed: Not found)"

# One at a time, and the root part does nothing but that
sleep 30 &
ow_busy=$!
echo "$ow_busy" >"$owrt/var/run/autoupgrade-backup/pid"
: >"$owrt/var/run/autoupgrade-backup/rc"
assert_contains "router gate backup: one at a time" "$(owg 'backup settings -')" "#error a backup of this router goes on already"
kill "$ow_busy"
wait "$ow_busy" 2>/dev/null
assert_contains "router gate backup: again after it" "$(owg 'backup settings skip')" "#skipped"
assert_eq "router gate backup: its methods" '{ "backup": {} }' "$("$OW_HALF" list)"
assert_eq "router gate backup: no other method" 1 "$("$OW_HALF" call reboot >/dev/null 2>&1; echo $?)"

# From a control center that has the gate only
ow_center() {
    rm -rf "$work/owcenter"
    mkdir -p "$work/owcenter/config/autoupgrade"
    echo "private" >"$work/owcenter/config/autoupgrade/gate_key"
    cp -a "$work/owstate/status" "$work/owcenter/status"
    out=$(
        SSH="$AU_FIXTURES/bin/tools/fakessh" FAKESSH_GATE="$work/ow.gate" FAKESSH_LOG="$work/ow.ssh" DEPLOY_ACCESS=gate XDG_CONFIG_HOME="$work/owcenter/config" \
            HOME="$work/owcenter" XDG_STATE_HOME="$work/owcenter/state" DEPLOY_HOSTS="$work/ow.hosts" DEPLOY_STATUS="$work/owcenter/status" \
            DEPLOY_LOG="$work/owcenter/log" DEPLOY_BACKUPS="$work/owcenter/backups" "$top/tools/deploy.sh" "$@" 2>&1 </dev/null
    )
}
owg_stage
: >"$work/ow.ssh"
ow_center --backup r1
assert_contains "router: a backup from a center with the gate" "$out" "==> r1: system saved"
assert_eq "router: a backup from a center, the whole of it" 1 "$(find "$work/owcenter/backups" -name system.tar.gz -exec tar -tzf {} + 2>/dev/null | grep -c '^overlay/upper/etc/config/network$')"
assert_contains "router: a backup from a center, as the user of the gate" "$(cat "$work/ow.ssh")" "autoupgrade@10.0.0.1 backup settings -"
sed 's/^backup)$/nobackup)/; s/^\*) refuse .*/*) refuse "a router is only looked at through this key: its backup and its upgrade come from a machine with root on it" ;;/' "$work/ow.gate" >"$work/ow.gate.old"
chmod 755 "$work/ow.gate.old"
mv "$work/ow.gate.old" "$work/ow.gate"
ow_center --backup r1
assert_contains "router: a gate from before backups" "$out" "its gate only looks at it: renew it from the machine with root on it (autoupgrade-deploy --gate r1"

# Without rpcd it is looked at and no more
mv "$owrt/usr/share/acl.d/autoupgrade.json" "$work/ow.acl"
assert_eq "router gate: no rpcd, no backup" "gate=1 caps=caps,info,watch" "$(owg caps)"
assert_contains "router gate: no rpcd, said" "$(owg 'backup settings -')" "gate: refused: this router serves no backup: rpcd was not on it"
mv "$work/ow.acl" "$owrt/usr/share/acl.d/autoupgrade.json"

# The other jump host setup leaves the look at it as it is
printf 'r1 root@10.0.0.1\nweb root@10.0.0.5 via=root@10.0.0.1\n' >"$work/ow.hosts"
ow_gate --jump-setup
assert_contains "router gate: a jump host as well" "$(cat "$owrt/etc/autoupgrade-jump/.ssh/authorized_keys")" \
    "no-X11-forwarding,permitopen=\"10.0.0.5:22\",command=\"/etc/autoupgrade-jump/gate\" "
printf 'r1 root@10.0.0.1\n' >"$work/ow.hosts"

# All of it goes again
cp -a "$owrt" "$work/owrt.keep"
DESTDIR="$owrt" JS_REMOVE=1 JS_USER=autoupgrade $AU_TEST_SHELL "$top/tools/jump-setup.sh" >"$work/ow.gone" 2>&1
assert_contains "router gate removed: said" "$(cat "$work/ow.gone")" "jump:   /usr/libexec/rpcd/autoupgrade: removed"
assert_contains "router gate removed: nothing is left" "$(cat "$work/ow.gone")" "jump: nothing of this setup is on this machine"
assert_eq "router gate removed: the files" "" "$(find "$owrt/usr" "$owrt/etc" -name '*autoupgrade*')$(grep autoupgrade "$owrt/etc/sysupgrade.conf")"
rm -rf "$owrt"
mv "$work/owrt.keep" "$owrt"

# Through the gate nothing is upgraded, and O reboots the router itself
OW_ACCESS=root ow_gate --reboot r1
assert_contains "router: rebooted" "$out" "Result: REBOOTING - the router, by its own reboot"
ow_gate --cancel-reboot r1
assert_contains "router: nothing else of autoupgrade" "$out" "a router has no autoupgrade"

# ---- Xen domain shutdown ----
# xs_reset - five domains: two driver domains, two guests, a stub domain
xs_reset() {
    rm -rf "$work/xs" "$work/cmd.log"
    mkdir -p "$work/xs" "$work/xenroot/etc/xen/auto" "$work/xenroot/etc/conf.d"
    echo Domain-0 >"$work/xs/0"
    echo netdd >"$work/xs/1"
    echo storedd >"$work/xs/2"
    echo web >"$work/xs/3"
    echo db >"$work/xs/4"
    echo web-dm >"$work/xs/5"
}

# xen_env CMD... - run with the Xen stubs
xen_env() {
    (
        PATH="$AU_FIXTURES/bin/xen:$PATH"
        AU_ROOT="$work/xenroot"
        AU_XS_DIR="$work/xs"
        AU_CMD_LOG="$work/cmd.log"
        AU_LOG_FILE="$work/xen.log"
        AU_XEN_POLL=1
        export AU_XS_DIR AU_CMD_LOG AU_XL_BROKEN AU_XS_STUCK
        AU_CHECK_FAILS=0
        AU_CHECK_WARNS=0
        XEN_DRIVER_DOMAINS=${XDD:-storedd netdd}
        XEN_SHUTDOWN_TIMEOUT=1
        "$@"
    )
}

xs_reset
printf 'name = "web"\nmemory = 1024\n' >"$work/xenroot/etc/xen/auto/web.cfg"
printf "name='netdd'\n" >"$work/xenroot/etc/xen/auto/netdd.cfg"
printf 'name = "storedd"\n' >"$work/xenroot/etc/xen/auto/storedd.cfg"
AU_XL_BROKEN=0
AU_XS_STUCK=""
assert_eq "xen running skips dom0 and stub domains" "netdd storedd web db" "$(xen_env xen_running | cut -f2 | words_line)"
assert_eq "xen auto names" "netdd storedd web" "$(xen_env xen_auto_names | words_line)"
assert_contains "xen domain not in auto dir" "$(xen_env xen_check_auto)" "[warn] Xen domain(s) running but not in /etc/xen/auto, not started again after a reboot: db"
xc_out=$(XEN_MANUAL_DOMAINS="db other" xen_env xen_check_auto)
assert_not_contains "xen manual domain no warning" "$xc_out" "[warn]"
assert_contains "xen manual domain note" "$xc_out" "(XEN_MANUAL_DOMAINS), not started by the reboot: db"
echo 'XENDOMAINS_AUTO="/etc/xen/boot"' >"$work/xenroot/etc/conf.d/xendomains"
assert_eq "xen auto dir from xendomains config" "/etc/xen/boot" "$(xen_env xen_auto_dir)"
rm -f "$work/xenroot/etc/conf.d/xendomains"
assert_eq "xen shutdown plan" "domains: web db; then driver domains in order: storedd netdd" "$(xen_env xen_shutdown_plan)"
assert_eq "xen check shows the shutdown order" "  [info] Xen: a reboot first shuts down domains: web db; then driver domains in order: storedd netdd" \
    "$(XEN_SHUTDOWN=yes xen_env xen_check_shutdown)"
assert_contains "xen check misspelled driver domain" "$(XEN_SHUTDOWN=yes XDD="storedd netdrivver" xen_env xen_check_shutdown)" \
    "[warn] XEN_DRIVER_DOMAINS names domain(s) that are not running: netdrivver (spelling as in xl list?)"
assert_eq "xen check shutdown off" "  [info] Xen: domains are not shut down before a reboot (XEN_SHUTDOWN=no)" \
    "$(XEN_SHUTDOWN=no xen_env xen_check_shutdown)"

xen_env xen_domains_shutdown >/dev/null
assert_eq "xen shutdown order with xl" "xl shutdown web|xl shutdown db|xl shutdown storedd|xl shutdown netdd" \
    "$(paste -s -d '|' "$work/cmd.log")"

xs_reset
xout=$(AU_XL_BROKEN=1 xen_env xen_domains_shutdown)
assert_eq "xen shutdown through xenstore" "xenstore-write /local/domain/3/control/shutdown poweroff|xenstore-write /local/domain/4/control/shutdown poweroff|xenstore-write /local/domain/2/control/shutdown poweroff|xenstore-write /local/domain/1/control/shutdown poweroff" \
    "$(paste -s -d '|' "$work/cmd.log")"
assert_contains "xen xenstore fallback reported" "$xout" "xl was not usable (upgraded tools), shutdown requests went through xenstore"

xs_reset
xout=$(
    AU_XS_STUCK=db xen_env xen_domains_shutdown
    echo "rc=$?"
)
assert_contains "xen stuck domain" "$xout" "[FAIL] Xen domain db still running after 1 s"
assert_contains "xen stuck domain aborts" "$xout" "rc=1"
assert_eq "xen driver domains left running on abort" "yes yes" \
    "$([ -f "$work/xs/1" ] && echo yes) $([ -f "$work/xs/2" ] && echo yes)"

# A run on a dom0 that reboots: warning, ordered shutdown, immediate reboot
xs_reset
rm -rf "$work/dom0root" "$work/rs"
cp -R "$AU_FIXTURES/roots/debian" "$work/dom0root"
mkdir -p "$work/dom0root/proc/xen" "$work/dom0root/etc/xen"
echo control_d >"$work/dom0root/proc/xen/capabilities"
cp -R "$work/xenroot/etc/xen/auto" "$work/dom0root/etc/xen/auto"
cp "$work/run-auto.conf" "$work/run-xen.conf"
printf 'XEN_DRIVER_DOMAINS="storedd netdd"\n' >>"$work/run-xen.conf"
out=$(
    AU_NOW_HHMM=0330 AU_TEST_SOURCE=0 AU_ROOT="$work/dom0root" AU_XS_DIR="$work/xs" \
        PATH="$AU_FIXTURES/bin/xen:$AU_FIXTURES/bin/notify:$AU_FIXTURES/bin/debian:$PATH" \
        AU_CMD_LOG="$work/cmd.log" AU_CURL_LOG="$work/curl.log" AU_REBOOT_CMD="$work/reboot-stub" \
        AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
        AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
        $AU_TEST_SHELL "$AU_BIN" --config "$work/run-xen.conf" 2>&1
)
rc=$?
assert_rc "dom0 reboot run exit" 20
assert_contains "dom0 run warns about db" "$out" "not started again after a reboot: db"
assert_contains "dom0 run plan" "$out" "Xen: shutting down domains: web db; then driver domains in order: storedd netdd"
assert_contains "dom0 run order, then reboot at once" "$(paste -s -d '|' "$work/cmd.log")" \
    "xl shutdown web|xl shutdown db|xl shutdown storedd|xl shutdown netdd|reboot-stub 0"

# ---- kernel changed outside autoupgrade ----
dlr="$work/dlroot"
rm -rf "$dlr"
cp -R "$AU_FIXTURES/roots/alpine-diskless" "$dlr"
mkdir -p "$dlr/sys/block/loop0/loop"
echo "/media/usb/boot/modloop-lts" >"$dlr/sys/block/loop0/loop/backing_file"
replaced() {
    (
        AU_ROOT="$dlr"
        AU_ALPINE_MEDIA=usb
        AU_TEST_UNAME_R=6.12.48-0-lts
        alpine_diskless_modloop_replaced && echo yes || echo no
    )
}
assert_eq "modloop in place" no "$(replaced)"
echo "/media/usb/boot/modloop-lts (deleted)" >"$dlr/sys/block/loop0/loop/backing_file"
assert_eq "modloop replaced outside autoupgrade" yes "$(replaced)"
mkdir -p "$dlr/media/usb/boot"
printf 'release=6.12.52-0-lts\nverified=yes\n' >"$dlr/media/usb/boot/autoupgrade-set.info"
assert_eq "modloop replaced by autoupgrade itself" no "$(replaced)"

if have cpio; then
    xk="$work/extroot"
    rm -rf "$xk" "$work/rs"
    cp -R "$AU_FIXTURES/roots/proxmox8-norepo" "$xk"
    mkdir -p "$xk/boot" "$xk/lib/modules/9.9.9-pve"
    echo kernel >"$xk/boot/vmlinuz-9.9.9-pve"
    cp "$AU_FIXTURES/output/initrd-sample.gz" "$xk/boot/initrd.img-9.9.9-pve"
    : >"$xk/lib/modules/9.9.9-pve/modules.dep"
    echo kernel/fs/ext4/ext4.ko >"$xk/lib/modules/9.9.9-pve/modules.builtin"

    # ext_run args... - a run on a Proxmox node with a manually installed kernel
    ext_run() {
        rm -f "$work/cmd.log"
        out=$(
            AU_NOW_HHMM=0330 AU_TEST_SOURCE=0 AU_ROOT="$xk" AU_TEST_UNAME_R=6.8.12-9-pve \
                AU_TEST_REQUIRED_MODULES=ext4 AU_TEST_NO_LSINITRAMFS=1 \
                PATH="$AU_FIXTURES/bin/proxmox:$AU_FIXTURES/bin/notify:$AU_FIXTURES/bin/debian:$PATH" \
                AU_CMD_LOG="$work/cmd.log" AU_CURL_LOG="$work/curl.log" AU_REBOOT_CMD="$work/reboot-stub" \
                AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
                AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
                $AU_TEST_SHELL "$AU_BIN" --config "$work/run-auto.conf" "$@" 2>&1
        )
        rc=$?
    }

    ext_run
    assert_rc "external kernel exit" 20
    assert_contains "external kernel detected" "$out" "kernel 9.9.9-pve was installed outside autoupgrade and has not been booted (running 6.8.12-9-pve)"
    assert_contains "external kernel verified" "$out" "9.9.9-pve: root filesystem modules available: ext4"
    assert_contains "external kernel no auto reboot" "$out" "the pending kernel was not installed by autoupgrade: no automatic reboot"
    case "$(cat "$work/cmd.log" 2>/dev/null)" in
    *reboot-stub*) assert_eq "external kernel not rebooted" no yes ;;
    *) assert_eq "external kernel not rebooted" no no ;;
    esac

    ext_run --reboot-if-needed
    assert_contains "external kernel force reboot" "$(cat "$work/cmd.log" 2>/dev/null)" "reboot-stub"
    assert_eq "pending reason keeps one run id" 1 \
        "$(grep -o '[0-9]\{8\}-[0-9]\{6\}-[0-9]*:' "$work/rs/state/pending_reboot" | wc -l | tr -d ' ')"

    out=$(
        AU_TEST_SOURCE=0 AU_ROOT="$xk" AU_TEST_UNAME_R=6.8.12-9-pve AU_TEST_REQUIRED_MODULES=ext4 \
            AU_TEST_NO_LSINITRAMFS=1 PATH="$AU_FIXTURES/bin/proxmox:$AU_FIXTURES/bin/debian:$PATH" \
            AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs2" AU_LOG_DIR="$work/rs2/log" \
            AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
            $AU_TEST_SHELL "$AU_BIN" --config "$work/test.conf" --check 2>&1
    )
    assert_contains "check shows external kernel" "$out" "[warn] kernel 9.9.9-pve was installed outside autoupgrade"
fi

# A run with no package updates that updates containers
docker_reset
cp "$work/run.conf" "$work/run-docker.conf"
printf 'DOCKER_COMPOSE_DIRS="%s"\nDOCKER_SETTLE=0\nDOCKER_HEALTH_TIMEOUT=1\n' "$work/stacks/web" >>"$work/run-docker.conf"
rm -rf "$work/rs"
out=$(
    AU_NOW_HHMM=0330 AU_TEST_SOURCE=0 AU_ROOT="$AU_FIXTURES/roots/proxmox8-norepo" AU_DOCKER_DIR="$work/dk" \
        AU_DOCKER_POLL=1 PATH="$AU_FIXTURES/bin/docker:$AU_FIXTURES/bin/proxmox:$AU_FIXTURES/bin/notify:$AU_FIXTURES/bin/debian:$PATH" \
        AU_CMD_LOG="$work/cmd.log" AU_CURL_LOG="$work/curl-docker.log" \
        AU_SYSLOG=0 AU_ALLOW_NONROOT=1 AU_STATE_DIR="$work/rs" AU_LOG_DIR="$work/rs/log" \
        AU_RUN_DIR="$AU_RUN_DIR" AU_LOCK_FILE="$AU_LOCK_FILE" AU_SECRETS="$work/no-secrets" \
        $AU_TEST_SHELL "$AU_BIN" --config "$work/run-docker.conf" 2>&1
)
rc=$?
assert_rc "docker only run exit" 10
assert_contains "docker only run result" "$out" "Result: OK - 2 containers updated"
assert_contains "docker only run notified" "$(cat "$work/curl-docker.log.upload.1" 2>/dev/null)" '"summary":"2 containers updated"'

rm -f "$work/curl.log"*
run_e2e proxmox8-norepo proxmox "$work/run.conf"
assert_rc "nothing to upgrade exit" 0
assert_eq "nothing to upgrade no notification" no "$([ -f "$work/curl.log" ] && echo yes || echo no)"

chmod 666 "$work/test.conf"
e2e debian debian --check
assert_rc "world writable config exit" 1
assert_contains "world writable config message" "$out" "not group/world writable"

# The gate: a host is set up by a root deploy (--gate) and reached after
# it as a restricted user that can only run autoupgrade-gate. The test
# ssh runs the gate as command= of authorized_keys would (FAKESSH_GATE).
# Signatures: the real ssh-keygen when it is installed, else a stand-in
# that fits a signature to the data and the key
groot="$work/groot"
ghome="$work/ghome"
mkdir -p "$groot/etc/ssh" "$groot/gate-test-bin" "$ghome/conf" "$ghome/data" "$work/gbin"
echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyOfTheTestHostHostKeyOfTheTestHost01 root@host" >"$groot/etc/ssh/ssh_host_ed25519_key.pub"
gate_real=0

if command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -q -t ed25519 -N '' -f "$ghome/sign_key" >/dev/null 2>&1 &&
    ssh-keygen -q -t ed25519 -N '' -f "$ghome/other_key" >/dev/null 2>&1 &&
    ssh-keygen -q -t ed25519 -N '' -f "$ghome/conf/gate_key" >/dev/null 2>&1; then
    gate_real=1
else
    echo "== ssh-keygen not installed: build signatures are tested with a stand-in"

    for gk in sign_key other_key conf/gate_key; do
        echo "private $gk" >"$ghome/$gk"
        echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI$(printf '%s' "$gk" | cksum | tr -d ' ')StandInKeyStandInKeyStandInKey0123456789 ${gk##*/}@test" >"$ghome/$gk.pub"
    done

    cat >"$work/gbin/ssh-keygen" <<'STUB'
#!/bin/sh
# Stand-in: a signature is the checksum of the data and the public key
mode="" key="" signers="" sig="" gen=0 comment=""

while [ $# -gt 0 ]; do

    case "$1" in
    -Y) mode=$2; shift ;;
    -f) key=$2; signers=$2; shift ;;
    -s) sig=$2; shift ;;
    -n | -I | -N) shift ;;
    -t) gen=1; shift ;;
    -C) comment=$2; shift ;;
    esac

    shift
done

# A new key: -t, no -Y
if [ -z "$mode" ] && [ "$gen" = 1 ]; then
    echo "private" >"$key"
    echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI$(printf '%s' "$key" | cksum | tr -d ' ')StandInKeyStandInKeyStandInKey0123456789 ${comment:-made@test}" >"$key.pub"
    exit 0
fi

case "$mode" in
sign)
    echo "STANDIN $(awk '{ print $2 }' "$key.pub") $(cksum | tr -d ' ')"
    ;;
verify)
    sum=$(cksum | tr -d ' ')
    read -r tag pub want <"$sig" || exit 255
    [ "$tag" = STANDIN ] && [ "$want" = "$sum" ] && grep -q " $pub" "$signers"
    ;;
*) exit 1 ;;
esac
STUB
    chmod +x "$work/gbin/ssh-keygen"
    cp "$work/gbin/ssh-keygen" "$groot/gate-test-bin/ssh-keygen"
fi

cat >"$ghome/conf/laptop.conf" <<CONF
SIGN_KEY="$ghome/sign_key"
GATE_PUBKEY="$(cat "$ghome/conf/gate_key.pub")"
GATE_FROM="10.0.0.5,10.99.90.0/24"
CONF
printf 'ACCESS=gate\nGATE_KEY="%s"\n' "$ghome/conf/gate_key" >"$ghome/conf/server.conf"
# gate_own - the staged host's files are this user's again: where the
# suite does not run as root, an install goes through sudo and leaves
# files of root that the tests then could not read or change
gate_own() {
    if [ "$(id -u)" != 0 ]; then
        sudo -n chown -R "$(id -u)" "$groot" 2>/dev/null || true
    fi
}
# gate_laptop ARGS - deploy.sh as the laptop has it: root on the hosts,
# the signing key
gate_laptop() {
    PATH="$work/gbin:$PATH" HOME="$ghome" XDG_DATA_HOME="$ghome/data" DEPLOY_CONF="${GATE_CONF:-$ghome/conf/laptop.conf}" \
        DEPLOY_HOSTS="$ghome/laptop-hosts.conf" DEPLOY_STATUS="$ghome/laptop-status" DEPLOY_LOG="$ghome/laptop.log" \
        SSH="${GATE_SSH:-$AU_FIXTURES/bin/tools/fakessh}" DEPLOY_REMOTE_ROOT="$groot" DESTDIR="$groot" INIT=openrc AU_GATE_STAGED=1 \
        HD_GATE_HOW="${GATE_HOW:-doas}" $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
    gate_own
}
# gate_server ARGS - deploy.sh as the control center has it: the
# restricted key only, every ssh ends in the gate
gate_server() {
    PATH="$work/gbin:$PATH" HOME="$ghome" XDG_DATA_HOME="$ghome/data" DEPLOY_CONF="${GATE_CONF:-$ghome/conf/server.conf}" \
        DEPLOY_HOSTS="$ghome/server-hosts.conf" DEPLOY_STATUS="$ghome/server-status" DEPLOY_LOG="$ghome/server.log" DEPLOY_KEYS_REFRESH=no \
        SSH="$AU_FIXTURES/bin/tools/fakessh" FAKESSH_GATE="$groot/usr/local/libexec/autoupgrade-gate" \
        FAKESSH_LOG="$work/gate-ssh.log" $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
    gate_own
}
# gate_ask REQUEST - the gate, asked as sshd would
gate_ask() {
    out=$(SSH_ORIGINAL_COMMAND="$1" "$groot/usr/local/libexec/autoupgrade-gate" 2>&1 </dev/null)
    rc=$?
}

# The first deploy, as root: the gate's files, the key, the rule, the
# signing key, and a text for the control center
gout=$(gate_laptop --no-check --gate root@10.0.0.7)
assert_contains "gate setup key" "$gout" "gate: a key from 10.0.0.5,10.99.90.0/24 runs the gate only"
assert_contains "gate setup rule" "$gout" "gate: doas lets autoupgrade run the gate as root, nothing else"
assert_eq "gate setup authorized_keys" \
    "restrict,from=\"10.0.0.5,10.99.90.0/24\",command=\"/usr/local/libexec/autoupgrade-gate\" $(cat "$ghome/conf/gate_key.pub")" \
    "$(cat "$groot/etc/autoupgrade/gate/.ssh/authorized_keys")"
assert_eq "gate setup doas rule" "permit nopass autoupgrade as root cmd /usr/local/libexec/autoupgrade-gate-root" "$(cat "$groot/etc/doas.conf")"
assert_eq "gate setup signers" "autoupgrade namespaces=\"autoupgrade-build\" $(cat "$ghome/sign_key.pub")" "$(cat "$groot/etc/autoupgrade/allowed_signers")"
assert_eq "gate setup marker" autoupgrade "$(cat "$groot/etc/autoupgrade/gate-user")"
assert_eq "gate files installed" yes "$([ -x "$groot/usr/local/libexec/autoupgrade-gate" ] && [ -x "$groot/usr/local/libexec/autoupgrade-gate-root" ] && [ -f "$groot/usr/local/libexec/autoupgrade-host-info" ] && echo yes || echo no)"
# The restricted user can reach the gate: its directory is not root's
# alone, though the deploy runs with umask 077
assert_eq "gate directory readable by all" 755 "$(stat -c %a "$groot/usr/local/libexec" 2>/dev/null || echo none)"
gtext=$(printf '%s\n' "$gout" | grep '^au-host v=1 ')
assert_contains "gate activation text" "$gtext" "au-host v=1 name=10.0.0.7 addr=10.0.0.7 port=22 user=autoupgrade hostkey=ssh-ed25519:AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyOfTheTestHostHostKeyOfTheTestHost01 sum="
# The rule is kept whole when doas.conf has other lines, and a second
# set-up does not double it; sudo gets a file of its own
printf 'permit persist :wheel\n' >"$groot/etc/doas.conf"
gate_laptop --no-check --gate root@10.0.0.7 >/dev/null
gate_laptop --no-check --gate root@10.0.0.7 >/dev/null
assert_eq "gate setup doas rule kept with others" "permit persist :wheel|permit nopass autoupgrade as root cmd /usr/local/libexec/autoupgrade-gate-root" "$(paste -s -d '|' "$groot/etc/doas.conf")"
gout=$(GATE_HOW=sudo gate_laptop --no-check --gate root@10.0.0.7)
assert_eq "gate setup sudo rule" "autoupgrade ALL=(root) NOPASSWD: /usr/local/libexec/autoupgrade-gate-root" "$(cat "$groot/etc/sudoers.d/autoupgrade-gate")"
assert_eq "gate setup sudo takes the doas rule away" "permit persist :wheel" "$(cat "$groot/etc/doas.conf")"
# Another user name: per host, and one the gate did not make is refused
printf 'web root@10.0.0.7 gate-user=aupg\n' >"$ghome/laptop-hosts.conf"
gout=$(gate_laptop --no-check --gate web)
assert_contains "gate setup user per host" "$(cat "$groot/etc/autoupgrade/gate-user")" "aupg"
assert_contains "gate setup old user said" "$gout" "gate: the user autoupgrade of before is removed"
assert_contains "gate activation other user" "$gout" "name=web addr=10.0.0.7 port=22 user=aupg "
printf 'daemon:x:2:2::/:/sbin/nologin\n' >"$groot/etc/passwd"
printf 'web root@10.0.0.7 gate-user=daemon\n' >"$ghome/laptop-hosts.conf"
assert_contains "gate setup foreign user refused" "$(gate_laptop --no-check --gate web)" "the user daemon exists here and is not the gate's"
rm -f "$groot/etc/passwd" "$ghome/laptop-hosts.conf"
gout=$(gate_laptop --no-check --gate root@10.0.0.7)
gtext=$(printf '%s\n' "$gout" | grep '^au-host v=1 ')
# More clients: a line each in a file, each key with its own addresses.
# The same key again is no second line, the file alone is enough, and a
# line that is no client is said
gkey2="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAISecondClientKeySecondClientKeySecondClient01 me@laptop"
{
    printf '# the laptop\n\n'
    printf '  192.168.1.20,10.8.0.0/24   %s\n' "$gkey2"
    printf '10.0.0.6 %s\n' "$(cat "$ghome/conf/gate_key.pub")"
} >"$ghome/conf/clients"
{
    cat "$ghome/conf/laptop.conf"
    printf 'GATE_CLIENTS="%s"\n' "$ghome/conf/clients"
} >"$ghome/conf/laptop2.conf"
gout=$(GATE_CONF="$ghome/conf/laptop2.conf" gate_laptop --no-check --gate root@10.0.0.7)
assert_contains "gate setup second key" "$gout" "gate: a key from 192.168.1.20,10.8.0.0/24 runs the gate only (me@laptop)"
assert_eq "gate setup two keys" \
    "restrict,from=\"10.0.0.5,10.99.90.0/24\",command=\"/usr/local/libexec/autoupgrade-gate\" $(cat "$ghome/conf/gate_key.pub")|restrict,from=\"192.168.1.20,10.8.0.0/24\",command=\"/usr/local/libexec/autoupgrade-gate\" $gkey2" \
    "$(paste -s -d '|' "$groot/etc/autoupgrade/gate/.ssh/authorized_keys")"
# No addresses given (GATE_FROM is not set, a line of the file is a key
# alone): the key is let in from anywhere, which a firewall may narrow
{
    printf 'SIGN_KEY="%s"\nGATE_PUBKEY="%s"\n' "$ghome/sign_key" "$(cat "$ghome/conf/gate_key.pub")"
    printf 'GATE_CLIENTS="%s"\n' "$ghome/conf/clients-any"
} >"$ghome/conf/laptop-any.conf"
printf '%s\n' "$gkey2" >"$ghome/conf/clients-any"
gout=$(GATE_CONF="$ghome/conf/laptop-any.conf" gate_laptop --no-check --gate root@10.0.0.7)
assert_contains "gate setup key without addresses" "$gout" "gate: a key runs the gate only (me@laptop)"
assert_eq "gate setup keys without from=" \
    "restrict,command=\"/usr/local/libexec/autoupgrade-gate\" $(cat "$ghome/conf/gate_key.pub")|restrict,command=\"/usr/local/libexec/autoupgrade-gate\" $gkey2" \
    "$(paste -s -d '|' "$groot/etc/autoupgrade/gate/.ssh/authorized_keys")"
# --hosts-get, --hosts-put, --host-put: the hosts file for the web page;
# nothing is saved that would not do as a hosts file
mkdir -p "$work/hp"
hp() {
    HOME="$work/hp" DEPLOY_HOSTS="$work/hp/hosts.conf" DEPLOY_CONF="$work/hp/deploy.conf" XDG_STATE_HOME="$work/hp/state" EOL_CHECK=no \
        $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
printf '# mine\nd0 root@10.4.0.1\ng1 root@10.4.0.2 on=d0 # the mail\n' >"$work/hp/hosts.conf"
hout=$(hp --hosts-get)
hsum=$(printf '%s\n' "$hout" | sed -n '1s/^hosts	\([0-9]*\)	.*/\1/p')
assert_eq "hosts get" "hosts	$hsum	$work/hp/hosts.conf|# mine|d0 root@10.4.0.1" "$(printf '%s\n' "$hout" | sed -n '1,3p' | paste -s -d '|' -)"
assert_contains "hosts put: an option nobody knows" "$(printf 'd0 root@10.4.0.1 colour=red\n' | hp --hosts-put "$hsum")" "not saved: the hosts file: unknown option 'colour=red' for d0"
assert_contains "hosts put: no address" "$(printf 'd0 root@10.4.0.1\nlonely\n' | hp --hosts-put "$hsum")" "not saved: line 2: lonely has no address"
assert_contains "hosts put: a name twice" "$(printf 'd0 root@10.4.0.1\nd0 root@10.4.0.9\n' | hp --hosts-put "$hsum")" "not saved: d0 is there 2 times"
assert_contains "hosts put: changed meanwhile" "$(printf 'd0 root@10.4.0.1\n' | hp --hosts-put 12345)" "was changed by someone else meanwhile"
assert_eq "hosts put: nothing saved so far" "$hsum" "$(cksum <"$work/hp/hosts.conf" | cut -d ' ' -f 1)"
assert_contains "hosts put" "$(printf '# mine\r\nd0 root@10.4.0.1\r\ng1 root@10.4.0.2 on=d0\r\ng2 10.4.0.3 port=2200 on=d0' | hp --hosts-put "$hsum")" "saved $work/hp/hosts.conf: 3 host(s)"
assert_eq "hosts put: the file, and the one before" "g2 10.4.0.3 port=2200 on=d0|g1 root@10.4.0.2 on=d0 # the mail" \
    "$(tail -n 1 "$work/hp/hosts.conf" | tr -s ' ')|$(tail -n 1 "$work/hp/hosts.conf.bak")"
assert_contains "host put" "$(printf 'admin@10.4.0.22 wait=5 alt=10.5.0.22\n' | hp --host-put g1)" "saved the line of g1"
assert_eq "host put: its line" "g1 admin@10.4.0.22 wait=5 alt=10.5.0.22" "$(grep '^g1 ' "$work/hp/hosts.conf" | tr -s ' ' | sed 's/ *$//')"
assert_contains "host put: what would not do" "$(printf '10.4.0.22 port=ssh\n' | hp --host-put g1)" "not saved: the hosts file: 'port=ssh' for g1 takes a number"
assert_contains "host put: no such host" "$(printf '10.4.0.22\n' | hp --host-put nobody)" "nobody is not in"
assert_eq "host put: the line as it was" "g1 admin@10.4.0.22 wait=5 alt=10.5.0.22" "$(grep '^g1 ' "$work/hp/hosts.conf" | tr -s ' ' | sed 's/ *$//')"
# --jump-setup: on a jump host that is no host of the hosts file, a user
# the keys of the gate forward through to the hosts behind it, no more
jroot="$work/jroot"
mkdir -p "$jroot/etc"
printf 'root:x:0:0:root:/root:/bin/ash\nntp:x:123:123:ntp:/var/run/ntp:/bin/false\n' >"$jroot/etc/passwd"
printf 'root:x:0:\nntp:x:123:\ndnsmasq:x:200:\n' >"$jroot/etc/group"
printf 'root:x1x:0:0:99999:7:::\n' >"$jroot/etc/shadow"
printf '/bin/ash\n' >"$jroot/etc/shells"
printf '## files to keep\n' >"$jroot/etc/sysupgrade.conf"
cp "$ghome/laptop-hosts.conf" "$ghome/laptop-hosts.keep" 2>/dev/null || : >"$ghome/laptop-hosts.keep"
{
    printf 'jh root@10.0.0.7 alt=10.9.9.7\n'
    printf 'b1 root@10.1.1.1 via=root@10.0.0.7\n'
    printf 'b2 root@10.1.1.2 port=2200 alt-via=root@10.5.5.5\n'
    printf 'b3 root@10.1.1.3 via=admin@10.5.5.5\n'
} >"$ghome/laptop-hosts.conf"
jump_laptop() {
    PATH="$work/gbin:$PATH" HOME="$ghome" XDG_DATA_HOME="$ghome/data" DEPLOY_CONF="$ghome/conf/laptop-any.conf" \
        DEPLOY_HOSTS="$ghome/laptop-hosts.conf" DEPLOY_STATUS="$ghome/laptop-status" DEPLOY_LOG="$ghome/laptop.log" \
        SSH="$AU_FIXTURES/bin/tools/fakessh" DESTDIR="$jroot" JS_SERVER="${JS_SERVER:-dropbear}" JS_DROPBEAR="${JS_DROPBEAR:-2024.86}" \
        $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
assert_contains "jump setup: an old dropbear" "$(JS_DROPBEAR=2022.82 jump_laptop --jump-setup)" "Dropbear 2022.82 here cannot keep a key to the hosts behind it"
: >"$work/gate-ssh.log"
gout=$(FAKESSH_LOG="$work/gate-ssh.log" jump_laptop --jump-setup)
assert_contains "jump setup: the router, as via= names it" "$gout" "==> root@10.5.5.5"
assert_contains "jump setup: the user" "$gout" "jump: user autoupgrade created"
assert_contains "jump setup said" "$gout" "jump: a key forwards to 10.1.1.2:2200 10.1.1.3:22 and does nothing else (me@laptop)"
assert_contains "jump setup: kept over an upgrade" "$gout" "jump: /etc/autoupgrade-jump is kept over a sysupgrade"
assert_contains "jump setup: what follows" "$gout" "goes through 10.5.5.5 as autoupgrade now"
# Every file it changed on the router, and how
assert_contains "jump setup: what was changed" "$gout" "jump: changed on this machine, and nothing else:
jump:   /etc/passwd: added the line: autoupgrade:x:201:201:autoupgrade jump:/etc/autoupgrade-jump:/bin/ash
jump:   /etc/group: added the line: autoupgrade:x:201:
jump:   /etc/shadow: added the line: autoupgrade:*:0:0:99999:7:::
jump:   /etc/autoupgrade-jump/ and /etc/autoupgrade-jump/.ssh/: created, owned by root, for all to read
jump:   /etc/autoupgrade-jump/.ssh/authorized_keys: created, with these lines:
jump:       no-pty,no-agent-forwarding,no-X11-forwarding,permitopen=\"10.1.1.2:2200\",permitopen=\"10.1.1.3:22\",command=\"/bin/false\" "
assert_contains "jump setup: what was changed, the last of it" "$gout" "jump:   /etc/sysupgrade.conf: added the line: /etc/autoupgrade-jump/
jump: no service was restarted and nothing was installed; --jump-remove takes all of it away again"
assert_eq "jump setup: not the host of the hosts file" 0 "$(printf '%s\n' "$gout" | grep -c '10.0.0.7')"
assert_eq "jump setup: the user's lines" "autoupgrade:x:201:201:autoupgrade jump:/etc/autoupgrade-jump:/bin/ash|autoupgrade:x:201:|autoupgrade:*:0:0:99999:7:::|/etc/autoupgrade-jump/" \
    "$(tail -n 1 "$jroot/etc/passwd")|$(tail -n 1 "$jroot/etc/group")|$(tail -n 1 "$jroot/etc/shadow")|$(tail -n 1 "$jroot/etc/sysupgrade.conf")"
assert_eq "jump setup: a dropbear key that only forwards" \
    "no-pty,no-agent-forwarding,no-X11-forwarding,permitopen=\"10.1.1.2:2200\",permitopen=\"10.1.1.3:22\",command=\"/bin/false\" $gkey2" \
    "$(tail -n 1 "$jroot/etc/autoupgrade-jump/.ssh/authorized_keys")"
gout=$(jump_laptop --jump-setup)
assert_contains "jump setup twice: nothing changed" "$gout" "jump: nothing had to be changed on this machine: it is all as it was"
# What is there from the run before is said all the same
assert_contains "jump setup twice: what is there" "$gout" "jump: all that this setup has on this machine, from this run and the ones before:
jump:   /etc/passwd: the line: autoupgrade:x:201:201:autoupgrade jump:/etc/autoupgrade-jump:/bin/ash
jump:   /etc/group: the line: autoupgrade:x:201:
jump:   /etc/shadow: the line: autoupgrade:*:0:0:99999:7:::
jump:   /etc/autoupgrade-jump/ and /etc/autoupgrade-jump/.ssh/, owned by root
jump:   /etc/autoupgrade-jump/.ssh/authorized_keys, with these lines:
jump:       no-pty,no-agent-forwarding,no-X11-forwarding,permitopen=\"10.1.1.2:2200\","
assert_contains "jump setup twice: the keep list too" "$gout" "jump:   /etc/sysupgrade.conf: the line: /etc/autoupgrade-jump/"
assert_eq "jump setup twice: one user, the keys once" "1 2" "$(grep -c '^autoupgrade:' "$jroot/etc/passwd") $(wc -l <"$jroot/etc/autoupgrade-jump/.ssh/authorized_keys" | tr -d ' ')"
JS_SERVER=openssh jump_laptop --jump-setup admin@10.5.5.5:2022 >/dev/null
assert_eq "jump setup: an openssh key that only forwards" 2 \
    "$(grep -c '^restrict,port-forwarding,.*permitopen="10.1.1.2:2200",permitopen="10.1.1.3:22",command="/bin/false" ' "$jroot/etc/autoupgrade-jump/.ssh/authorized_keys")"
assert_contains "jump setup: a host of the hosts file has its gate for it" "$(jump_laptop --jump-setup root@10.9.9.7)" \
    "10.9.9.7 is jh of the hosts file: a host forwards through its gate, set up by a deploy: "
assert_contains "jump setup: and the command for it" "$(jump_laptop --jump-setup root@10.0.0.7)" " --gate jh"
assert_contains "jump setup: nothing behind it" "$(jump_laptop --jump-setup root@10.7.7.7)" "no host of $ghome/laptop-hosts.conf is behind it"
gout=$(jump_laptop --jump-remove)
assert_contains "jump remove" "$gout" "jump: user autoupgrade and its keys removed"
assert_contains "jump remove: what was changed" "$gout" "jump:   /etc/autoupgrade-jump/: removed, with the keys in it
jump:   /etc/passwd: removed the line: autoupgrade:x:201:201:autoupgrade jump:/etc/autoupgrade-jump:/bin/ash"
assert_contains "jump remove: nothing left" "$gout" "jump: nothing of this setup is on this machine"
assert_contains "jump remove: the keep list too" "$gout" "jump:   /etc/sysupgrade.conf: removed the line: /etc/autoupgrade-jump/"
assert_eq "jump remove: gone" "0 0 no" "$(grep -c '^autoupgrade:' "$jroot/etc/passwd") $(grep -c 'autoupgrade-jump' "$jroot/etc/sysupgrade.conf") $([ -d "$jroot/etc/autoupgrade-jump" ] && echo yes || echo no)"
cp "$ghome/laptop-hosts.keep" "$ghome/laptop-hosts.conf"
# --bundle: the signed build as one text; --build-take takes it on a
# control center, whole and no older than the one there
bt() {
    PATH="$work/gbin:$PATH" HOME="$work/bt" XDG_DATA_HOME="$work/bt/data" XDG_STATE_HOME="$work/bt/state" DEPLOY_CONF="$work/bt/deploy.conf" \
        DEPLOY_HOSTS="$work/bt/hosts.conf" EOL_CHECK=no $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
mkdir -p "$work/bt"
assert_contains "no build to show" "$(bt --build-show)" "build	-	-	-	0"
gout=$(GATE_CONF="$ghome/conf/laptop-any.conf" gate_laptop --bundle)
gfile=$(printf '%s\n' "$gout" | sed -n 's/^the build as a text: \(.*\.aubuild\) (.*/\1/p')
assert_contains "bundle said" "$gout" "Choose that file in Build on the web page"
assert_eq "bundle starts as one" "-----BEGIN AUTOUPGRADE BUILD-----" "$(sed -n 1p "$gfile")"
assert_contains "bundle cut off" "$(sed -n '1,20p' "$gfile" | bt --build-take -)" "no whole build there"
# The control center takes only a build whose signature verifies against
# the key builds are signed with, and has to know that key
assert_contains "bundle: no key to check it against" "$(bt --build-take "$gfile")" "is not taken: neither SIGN_PUBKEY nor SIGN_KEY"
printf 'SIGN_PUBKEY="%s"\n' "$(cat "$ghome/other_key.pub")" >"$work/bt/deploy.conf"
assert_contains "bundle: signed with another key" "$(bt --build-take "$gfile")" "its signature does not verify against the key builds are signed with"
assert_eq "bundle: nothing taken" 0 "$(find "$work/bt/data/autoupgrade/builds" -name 'autoupgrade-*' 2>/dev/null | wc -l | tr -d ' ')"
printf 'SIGN_PUBKEY="%s"\n' "$(cat "$ghome/sign_key.pub")" >"$work/bt/deploy.conf"
assert_contains "bundle damaged" "$(sed '5s/^..../AAAA/' "$gfile" | bt --build-take -)" "damaged or cut off"
gout=$( (echo "pasted from a mail:"; sed 's/$/\r/' "$gfile"; echo "bye") | bt --build-take -)
gname=$(basename "$gfile" .aubuild).tar
assert_contains "bundle taken" "$gout" "took the build $gname ("
assert_eq "bundle taken: the build and its signature as they were" "same same $gname" \
    "$(cmp -s "${gfile%.aubuild}.tar" "$work/bt/data/autoupgrade/builds/$gname" && echo same) $(cmp -s "${gfile%.aubuild}.tar.sig" "$work/bt/data/autoupgrade/builds/$gname.sig" && echo same) $(cat "$work/bt/data/autoupgrade/builds/current")"
assert_contains "build shown" "$(bt --build-show)" "build	$gname	$(cat "$top/VERSION")	"
cp "$gfile" "$work/bt/old.aubuild"
sleep 1
GATE_CONF="$ghome/conf/laptop-any.conf" gate_laptop --bundle >/dev/null
assert_contains "newer bundle taken from its file" "$(bt --build-take "$gfile")" "took the build"
assert_contains "older bundle not taken" "$(bt --build-take "$work/bt/old.aubuild")" "was signed later than this one"
# Through the gate the version a deploy installs, and that hosts are
# measured by, is the signed build's in use, not this checkout's
mkdir -p "$work/bt/fake"
printf 'version=7.7.7\nrev=abc1234\nstamp=%s\n' "$(($(date +%s) + 5))" >"$work/bt/fake/BUILD"
(cd "$work/bt/fake" && tar -cf autoupgrade-7.7.7-abc1234.tar BUILD && echo sig >autoupgrade-7.7.7-abc1234.tar.sig)
# Not signed: its stamp is not even read, so it cannot hold back later
# builds
assert_contains "build with a bad signature not taken" "$(bt --build-take "$work/bt/fake/autoupgrade-7.7.7-abc1234.tar")" "its signature does not verify"
PATH="$work/gbin:$PATH" ssh-keygen -Y sign -f "$ghome/sign_key" -n autoupgrade-build \
    <"$work/bt/fake/autoupgrade-7.7.7-abc1234.tar" >"$work/bt/fake/autoupgrade-7.7.7-abc1234.tar.sig"
bt --build-take "$work/bt/fake/autoupgrade-7.7.7-abc1234.tar" >/dev/null
printf 'h1 10.6.0.1\n' >"$work/bt/hosts.conf"
assert_eq "gate: the version deployed is the build's in use" "7.7.7 (abc1234)" "$(DEPLOY_ACCESS=gate bt --export | awk -F '\t' '$1 == "meta" && $2 == "version" { print $3 }')"
assert_eq "root: the version deployed is this checkout's" "$(cat "$top/VERSION")" "$(bt --export | awk -F '\t' '$1 == "meta" && $2 == "version" { print $3 }' | cut -d ' ' -f 1)"
bt --build-drop autoupgrade-7.7.7-abc1234.tar >/dev/null
# The builds of a control center: listed, one chosen, removed; a build
# taken as its .tar with its signature next to it
gnew=$(basename "$gfile" .aubuild).tar
gother=autoupgrade-0.0.1-other.tar
cp "${gfile%.aubuild}.tar" "$work/bt/$gother"
cp "${gfile%.aubuild}.tar.sig" "$work/bt/$gother.sig"
assert_contains "build taken as its tar" "$(bt --build-take "$work/bt/$gother")" "took the build $gother ("
assert_eq "build list: the one deployed marked" "$gother yes yes|$gnew yes no" \
    "$(bt --build-list | awk -F '\t' '{ print $2, $7, $8 }' | sort | paste -s -d '|' -)"
assert_contains "build use" "$(bt --build-use "$gnew")" "the build $gnew ($(cat "$top/VERSION"), "
assert_eq "build use: deployed now" "$gnew" "$(cat "$work/bt/data/autoupgrade/builds/current")"
assert_contains "build use: no such build" "$(bt --build-use autoupgrade-0.0.0-none.tar)" "no build autoupgrade-0.0.0-none.tar with its signature"
assert_contains "build drop: not a name" "$(bt --build-drop ../../etc/passwd)" "is no name of a build"
assert_contains "build drop: the one deployed" "$(bt --build-drop "$gnew")" "removed the build $gnew; $gother is the one that is deployed from here now"
assert_contains "build drop: the last" "$(bt --build-drop "$gother")" "no signed build is left here"
# --conf-list and --conf-set: the settings of the program that are numbers
# or choices, for the web page; nothing that names a file or a key
mkdir -p "$work/cs"
: >"$work/cs/hosts"
# cs ARGS... - deploy.sh with a deploy.conf of its own
cs() {
    DEPLOY_CONF="$work/cs/deploy.conf" DEPLOY_HOSTS="$work/cs/hosts" HOME="$work/cs" $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
cout=$(cs --conf-list)
assert_contains "conf list: a number with its default and limits" "$cout" "conf	WATCH_MAX	8	8	1	64	Live	Hosts measured at once for the rows of the live view	default"
assert_contains "conf list: a choice" "$cout" "conf	EOL_CHECK	yes	yes	yes|no	-	Overview	Look up when a release reaches its end of life	default"
assert_contains "conf list: what is only shown" "$cout" "fixed	ACCESS	root	How this control center reaches the hosts"
assert_contains "conf list: the file" "$cout" "file	$work/cs/deploy.conf"
assert_not_contains "conf list: no key or path to change" "$(printf '%s\n' "$cout" | grep '^conf')" "SIGN_KEY"
assert_contains "conf set: several at once" "$(cs --conf-set WATCH_MAX=20 --conf-set EOL_CHECK=no --conf-set TIMEOUT=600 | paste -s -d '|' -)" "WATCH_MAX is 20 now|EOL_CHECK is no now|TIMEOUT is 600 now"
assert_eq "conf set: in the file" "WATCH_MAX=20|EOL_CHECK=no|TIMEOUT=600" "$(grep -v '^#' "$work/cs/deploy.conf" | paste -s -d '|' -)"
assert_contains "conf list: what is set" "$(cs --conf-list)" "conf	WATCH_MAX	20	8	1	64	Live	Hosts measured at once for the rows of the live view	set"
assert_contains "conf set: above its limit" "$(cs --conf-set WATCH_MAX=99)" "WATCH_MAX takes a number from 1 to 64, not '99'"
assert_contains "conf set: not a word of the choice" "$(cs --conf-set EOL_CHECK=maybe)" "EOL_CHECK takes yes or no, not 'maybe'"
assert_contains "conf set: a path is no value" "$(cs --conf-set BACKUP_KEEP=/etc)" "has a character no setting here takes"
assert_contains "conf set: nothing to run" "$(cs --conf-set 'JOBS=4;id')" "has a character no setting here takes"
assert_contains "conf set: a key is not changed this way" "$(cs --conf-set SIGN_KEY=abc)" "SIGN_KEY is no setting that is changed this way"
assert_contains "conf set: how the hosts are reached is not either" "$(cs --conf-set ACCESS=root)" "ACCESS is no setting that is changed this way"
# All of them or none: one bad value and nothing is written
assert_contains "conf set: one bad value" "$(cs --conf-set WATCH_MAX=5 --conf-set JOBS=0)" "JOBS takes a number from 1 to 64, not '0'"
assert_eq "conf set: and the good one was not written" "WATCH_MAX=20" "$(grep '^WATCH_MAX' "$work/cs/deploy.conf")"
assert_contains "conf set: empty is the default again" "$(cs --conf-set WATCH_MAX= --conf-set TIMEOUT=0 | paste -s -d '|' -)" "WATCH_MAX is 8 (the default) now|TIMEOUT is 0 (the default) now"
assert_eq "conf set: the lines are gone" "EOL_CHECK=no" "$(grep -v '^#' "$work/cs/deploy.conf" | paste -s -d '|' -)"

# No more builds than BUILDS_KEEP: when a new one comes the oldest go,
# but never the one that is deployed
eval "$(sed -n '/^builds_prune() {/,/^}/p; /^build_name_ok() {/,/^}/p' "$top/tools/deploy.sh")"
# bp_run KEEP - the builds left of five (b5 the newest, b2 the one
# deployed) after a prune that keeps KEEP, and what it says
bp_run() {
    (
        mkdir -p "$work/bp"
        rm -f "$work/bp/"*

        for bp_n in 1 2 3 4 5; do
            : >"$work/bp/autoupgrade-0.0.$bp_n-b$bp_n.tar"
            : >"$work/bp/autoupgrade-0.0.$bp_n-b$bp_n.tar.sig"
        done

        # shellcheck disable=SC2317,SC2329
        builds_dir() { printf '%s' "$work/bp"; }
        # shellcheck disable=SC2317,SC2329
        conf_number() { printf '%s' "$BP_KEEP"; }
        # shellcheck disable=SC2317,SC2329
        build_list() {
            for bp_n in 5 4 3 2 1; do
                printf 'build\tautoupgrade-0.0.%s-b%s.tar\t0.0.%s\tb%s\t%s\t10\tyes\t%s\n' "$bp_n" "$bp_n" "$bp_n" "$bp_n" "$bp_n" "$([ "$bp_n" = 2 ] && echo yes || echo no)"
            done
        }
        BP_KEEP=$1
        builds_prune
        find "$work/bp" -name '*.tar' | wc -l | tr -d ' '
    )
}
assert_contains "builds kept: the oldest go" "$(bp_run 3)" "removed 1 older build(s), the newest 3 are kept (BUILDS_KEEP): autoupgrade-0.0.1-b1.tar"
assert_contains "builds kept: but not the one that is deployed" "$(bp_run 3)" "4"
assert_eq "builds kept: 0 keeps all" "5" "$(bp_run 0)"
assert_eq "builds kept: enough room, nothing goes" "5" "$(bp_run 5)"
assert_eq "build drop: all gone" "" "$(ls "$work/bt/data/autoupgrade/builds")"
rm -f "$work/bt/$gother.sig"
assert_contains "build as a tar: its signature is needed" "$(bt --build-take "$work/bt/$gother")" "are both needed"
rm -rf "$ghome/data/autoupgrade/builds"
# A jump host: its gate lets the keys forward to the hosts right behind
# it (via= and alt-via= at one of its addresses), and nowhere else
cp "$ghome/laptop-hosts.conf" "$ghome/laptop-hosts.keep" 2>/dev/null || : >"$ghome/laptop-hosts.keep"
{
    printf 'jh root@10.0.0.7 alt=10.9.9.7\n'
    printf 'b1 root@10.1.1.1 via=root@10.0.0.7\n'
    printf 'b2 root@10.1.1.2 port=2200 alt=10.2.2.2 alt-via=root@10.9.9.7\n'
    printf 'b3 root@10.1.1.3 via=root@10.5.5.5\n'
    printf 'b4 root@10.1.1.4 via=root@10.9.9.7,root@10.6.6.6:2022\n'
} >"$ghome/laptop-hosts.conf"
gout=$(GATE_CONF="$ghome/conf/laptop-any.conf" gate_laptop --no-check --gate jh)
cp "$ghome/laptop-hosts.keep" "$ghome/laptop-hosts.conf"
assert_contains "gate of a jump host said" "$gout" "gate: a key runs the gate only and forwards to 10.1.1.1:22 10.2.2.2:2200 10.6.6.6:2022 (me@laptop)"
assert_eq "gate of a jump host: what it forwards to is written down" "10.1.1.1:22,10.2.2.2:2200,10.6.6.6:2022" "$(cat "$groot/etc/autoupgrade/gate-open")"
assert_eq "gate of a jump host: where its keys forward to" "2 2 2 2 0" \
    "$(f="$groot/etc/autoupgrade/gate/.ssh/authorized_keys"; echo "$(grep -c '^restrict,port-forwarding,' "$f") $(grep -c 'permitopen="10.1.1.1:22",permitopen="10.2.2.2:2200",permitopen="10.6.6.6:2022",command=' "$f") $(grep -c 'permitlisten="localhost:1"' "$f") $(grep -c 'command="/usr/local/libexec/autoupgrade-gate" ' "$f") $(grep -c '10.1.1.3' "$f")")"
printf 'SIGN_KEY="%s"\nGATE_CLIENTS="%s"\n' "$ghome/sign_key" "$ghome/conf/clients" >"$ghome/conf/laptop3.conf"
GATE_CONF="$ghome/conf/laptop3.conf" gate_laptop --no-check --gate root@10.0.0.7 >/dev/null
assert_eq "gate setup clients of the file alone" "192.168.1.20,10.8.0.0/24|10.0.0.6" \
    "$(sed 's/^restrict,from="\([^"]*\)".*/\1/' "$groot/etc/autoupgrade/gate/.ssh/authorized_keys" | paste -s -d '|')"
printf 'ssh-ed25519 AAAA\n' >>"$ghome/conf/clients"
assert_contains "gate setup a line that is no client" "$(GATE_CONF="$ghome/conf/laptop2.conf" gate_laptop --no-check --gate root@10.0.0.7)" \
    "--gate: a client is 'KEYTYPE KEY [NAME]'"
gout=$(gate_laptop --no-check --gate root@10.0.0.7)
assert_eq "gate setup a key no longer named is gone" 1 "$(grep -c . "$groot/etc/autoupgrade/gate/.ssh/authorized_keys")"
# The same from the overview (A): the question names the keys, a yes
# starts the deploy with --gate, and what is missing is said in a box
printf '192.168.1.20,10.8.0.0/24 %s\n' "$gkey2" >"$ghome/conf/clients2"
{
    cat "$ghome/conf/laptop.conf"
    printf 'GATE_CLIENTS="%s"\n' "$ghome/conf/clients2"
} >"$ghome/conf/laptop4.conf"
printf 'SIGN_KEY="%s"\n' "$ghome/sign_key" >"$ghome/conf/half2.conf"
rm -f "$work/gc.bg" "$work/gc.bg1"
# shellcheck disable=SC2317,SC2329
(
    eval "$(sed -n '/^center_gate() {/,/^}/p;/^center_gate_ready() {/,/^}/p;/^gate_setup_env() {/,/^}/p;/^gate_only_root() {/,/^}/p;/^deploy_conf_str() {/,/^}/p;/^gate_key() {/,/^}/p;/^gate_clients_file() {/,/^}/p;/^gate_clients_more() {/,/^}/p;/^pubkey_of() {/,/^}/p;/^sign_pubkey() {/,/^}/p;/^fail() {/,/^}/p' "$top/tools/deploy.sh")"
    stage=$work
    access=root
    S_WARN=""
    S_OFF=""
    center_hosts() { echo "web db"; }
    ui_modal_confirm() { printf '%s\n' "$@" >"$work/gc.box"; }
    ui_modal() { printf '%s\n' "$@" >"$work/gc.box"; }
    center_bg() { printf '%s\n' "$*" >"$work/gc.bg"; }
    center_shell() { printf '%s\n' "$*" >"$work/gc.shell"; }
    center_preflight() { :; }
    c_msg=""
    conf_dir=$ghome/conf
    deploy_conf=$ghome/conf/laptop4.conf
    center_gate
    mv "$work/gc.box" "$work/gc.box1"
    mv "$work/gc.bg" "$work/gc.bg1"
    conf_dir=$work/nohome
    deploy_conf=$ghome/conf/half2.conf
    center_gate
    printf '%s\n' "$c_msg" >"$work/gc.msg"
    mv "$work/gc.shell" "$work/gc.shell2"
    access=gate
    deploy_conf=$ghome/conf/laptop4.conf
    mv "$work/gc.box" "$work/gc.box2"
    center_gate
) >/dev/null 2>&1
gbox=$(cat "$work/gc.box1" 2>/dev/null)
assert_contains "center gate question" "$gbox" "Deploy $(cat "$top/VERSION") and set up the gate on 2 host(s)?"
assert_contains "center gate hosts" "$gbox" "  web db"
assert_contains "center gate first key" "$gbox" " from 10.0.0.5,10.99.90.0/24 only"
assert_contains "center gate second key" "$gbox" "  me@laptop from 192.168.1.20,10.8.0.0/24 only"
assert_eq "center gate starts the deploy" "$top/tools/deploy.sh --gate web db" "$(cat "$work/gc.bg1" 2>/dev/null)"
assert_contains "center gate what is missing" "$(cat "$work/gc.box2" 2>/dev/null)" "GATE_PUBKEY is not set"
assert_contains "center gate offers to go through it" "$(cat "$work/gc.box2" 2>/dev/null)" "Go through what is missing now"
assert_eq "center gate runs the set-up on the terminal" "wait $top/tools/deploy.sh --gate-setup" "$(cat "$work/gc.shell2" 2>/dev/null)"
assert_contains "center gate still missing after it" "$(cat "$work/gc.msg" 2>/dev/null)" "the gate: GATE_PUBKEY is not set"
assert_eq "center gate no set-up through the gate" no "$([ -e "$work/gc.shell" ] && echo yes || echo no)"
assert_contains "center gate not through the gate" "$(cat "$work/gc.box" 2>/dev/null)" "--gate is not possible through the gate"
assert_eq "center gate nothing started then" no "$([ -e "$work/gc.bg" ] && echo yes || echo no)"
# The question before d, u, b, U and B has the gate as a box to tick:
# ticked when a host of these does not have it and this machine has what
# it takes, g changes it, and no box through the gate
mkdir -p "$work/gact"
{
    printf 'web\tt\tok\t0.8.0 (abc)\tAlpine\t-\tdaily 03:15 UTC\tnext=1 tz=UTC tzoff=+0000 gate=-\n'
    printf 'db\tt\tok\t0.8.0 (abc)\tAlpine\t-\tdaily 03:15 UTC\tnext=1 tz=UTC tzoff=+0000 gate=autoupgrade\n'
    printf 'old\tt\tok\t0.7.0 (abc)\tAlpine\t-\tdaily 03:15 UTC\tnext=1 tz=UTC tzoff=+0000\n'
    # Jump hosts: one whose gate forwards to what is behind it, one from
    # before that was written down, one that forwards to less
    printf 'j1\tt\tok\t0.8.0 (abc)\tAlpine\t-\tdaily 03:15 UTC\tnext=1 gate=autoupgrade gopen=10.1.1.1:22,10.2.2.2:2200\n'
    printf 'j2\tt\tok\t0.8.0 (abc)\tAlpine\t-\tdaily 03:15 UTC\tnext=1 gate=autoupgrade gopen=?\n'
    printf 'j3\tt\tok\t0.8.0 (abc)\tAlpine\t-\tdaily 03:15 UTC\tnext=1 gate=autoupgrade gopen=10.3.3.3:22\n'
} >"$work/gact/c.rows"
{
    printf 'web root@10.0.0.2\ndb root@10.0.0.3\nold root@10.0.0.4\n'
    printf 'j1 root@10.0.1.1 alt=10.9.1.1\nj2 root@10.0.1.2\nj3 root@10.0.1.3\n'
    printf 'b1 root@10.1.1.1 via=root@10.0.1.1\nb2 root@10.2.2.2 port=2200 alt-via=root@10.9.1.1\n'
    printf 'b3 root@10.1.1.3 via=root@10.0.1.2\n'
    printf 'b4 root@10.3.3.3 via=root@10.0.1.3\nb5 root@10.3.3.4 via=root@10.0.1.3\n'
} >"$work/gact/hostlines"
# gact KEYS HOSTS ACT ACCESS CONF - center_act for ACT on HOSTS with the
# keys pressed (a line each); the box in gact/box, the run in gact/bg
# shellcheck disable=SC2317,SC2329
gact() {
    rm -f "$work/gact/box" "$work/gact/bg"
    printf '%s\n' "$1" | tr ' ' '\n' >"$work/gact/keys"
    (
        eval "$(sed -n '/^gate_opens_all() {/,/^}/p;/^center_act() {/,/^}/p;/^center_gate_lacking() {/,/^}/p;/^center_gate_ready() {/,/^}/p;/^gate_setup_env() {/,/^}/p;/^gate_only_root() {/,/^}/p;/^deploy_conf_str() {/,/^}/p;/^gate_key() {/,/^}/p;/^gate_clients_file() {/,/^}/p;/^gate_clients_more() {/,/^}/p;/^pubkey_of() {/,/^}/p;/^sign_pubkey() {/,/^}/p;/^ui_cut() {/,/^}/p;/^fail() {/,/^}/p' "$top/tools/deploy.sh")"
        stage=$work/gact
        me=deploy.sh
        access=$4
        c_act=$3
        c_msg=""
        S_WARN=""
        S_OFF=""
        conf_dir=$work/nohome
        deploy_conf=$5
        gact_hosts=$2
        center_hosts() { echo "$gact_hosts"; }
        hosts_lines() { cat "$work/gact/hostlines"; }
        hosts_own() { cat "$work/gact/hostlines"; }
        c_act_hosts=${GACT_HOSTS:-}
        c_act_note=${GACT_NOTE:-}
        c_act_note2=""
        center_preflight() { :; }
        center_backup_guard() { :; }
        routers_among() {
            for ga_r in ${GACT_ROUTERS:-}; do

                case " $* " in
                *" $ga_r "*) echo "$ga_r" ;;
                esac
            done
        }
        center_snap_plan() { [ $# = 0 ] || echo "snapshot plan of: $*"; }
        ui_term_raw() { :; }
        ui_measure() { :; }
        ui_box_draw() { printf '%s\n' "$@" >"$work/gact/box"; }
        ui_modal() { printf '%s\n' "$@" >"$work/gact/modal"; }
        ui_modal_confirm() { return 1; }
        tui_key() {
            head -n 1 "$work/gact/keys"
            sed 1d "$work/gact/keys" >"$work/gact/keys.new"
            mv "$work/gact/keys.new" "$work/gact/keys"
        }
        center_bg() { printf '%s\n' "$*" >"$work/gact/bg"; }
        center_act
    ) >/dev/null 2>&1
}
# Marking a host does not make the whole view anew: the check boxes are
# put into the rows there are
cboxes() {
    (
        eval "$(sed -n '/^center_boxes() {/,/^}/p;/^center_mark() {/,/^}/p' "$top/tools/deploy.sh")"
        M_WARN=$(printf '\001')
        M_GOOD=$(printf '\002')
        M_SKIP=$(printf '\003')
        M_BAD=$(printf '\005')
        C_WARN=$(printf '\016')
        C_BAD=$(printf '\017')
        C_GOOD=$(printf '\022')
        C_INFO=$(printf '\024')
        V_ON=$(printf '\006')
        c_lines=4
        c_dirty=0
        c_boxes=0
        c_marks=""
        CV_1_1=dom1
        CV_T_1="${C_WARN}[ ] - dom1"
        CV_1_2=ga1
        CV_T_2="${M_WARN}[ ]     ga1"
        CV_1_3=guest:dom1:other
        CV_T_3="          other"
        CV_1_4=gb1
        CV_T_4=${CBOX_ROW4:-"[x]     gb1"}
        # shellcheck disable=SC2317,SC2329
        center_box_marks() { printf ' dom1:- ga1:x gb1:_ '; }
        # shellcheck disable=SC2317,SC2329
        center_view() { echo "the whole view"; }
        center_mark ga1
        center_mark ga1 gb1
        center_mark gb1
        echo "marks=$c_marks boxes=$c_boxes"
        center_boxes
        printf '%s|%s|%s|%s|%s\n' "$CV_T_1" "$CV_T_2" "$CV_T_3" "$CV_T_4" "$c_boxes" | tr -d '\001\016'
    )
}
cout=$(cboxes)
assert_contains "mark: one more, then all of them, one off again" "$cout" "marks= ga1 boxes=1"
assert_contains "mark: the boxes into the rows, after what colours them" "$cout" "[-] - dom1|[x]     ga1|          other|[ ]     gb1|0"
assert_not_contains "mark: the view is not made anew" "$cout" "the whole view"
assert_contains "mark: a row that is not as expected makes the view anew" "$(CBOX_ROW4="gb1 without a box" cboxes)" "the whole view"
# cmnote MARKS KIND KEY - center_marks_note with those marks and the
# cursor on a row of that kind and key
cmnote() {
    (
        eval "$(sed -n '/^center_marks_note() {/,/^}/p' "$top/tools/deploy.sh")"
        c_marks=$1
        cm_kind=$2
        cm_key=$3
        S_WARN=""
        S_OFF=""
        # shellcheck disable=SC2317,SC2329
        center_marked() { printf '%s' "$c_marks"; }
        # shellcheck disable=SC2317,SC2329
        center_field() {
            case "$1" in
            1) echo "$cm_key" ;;
            2) echo "$cm_kind" ;;
            esac
        }
        center_marks_note
    )
}
assert_contains "marks: a key on a row that is not marked says whom it is about" "$(cmnote "grok homevpn-wg" host zfshost)" "These are the marked hosts, not the row of the cursor (zfshost)."
assert_eq "marks: the row is one of them" "" "$(cmnote "grok zfshost" host zfshost)"
assert_eq "marks: none" "" "$(cmnote "" host zfshost)"
assert_eq "marks: the cursor on a group" "" "$(cmnote "grok" group edge)"
gact y "web db" d root "$ghome/conf/laptop4.conf"
assert_contains "gate box ticked where a host lacks it" "$(cat "$work/gact/box" 2>/dev/null)" "[x] Set up the gate on the host"
assert_contains "gate box names the hosts without it" "$(cat "$work/gact/box" 2>/dev/null)" "(missing or to renew on: web)"
assert_eq "gate box ticked: the deploy sets it up" "$top/tools/deploy.sh --gate web db" "$(cat "$work/gact/bg" 2>/dev/null)"
gact "g y" "web db" u root "$ghome/conf/laptop4.conf"
assert_contains "gate box unticked with g" "$(cat "$work/gact/box" 2>/dev/null)" "[ ] Set up the gate on the host"
assert_eq "gate box unticked: a plain run" "$top/tools/deploy.sh --run web db" "$(cat "$work/gact/bg" 2>/dev/null)"
gact y db d root "$ghome/conf/laptop4.conf"
assert_contains "gate box not ticked where it is there" "$(cat "$work/gact/box" 2>/dev/null)" "[ ] Set up the gate on the host"
assert_contains "gate box says it is there" "$(cat "$work/gact/box" 2>/dev/null)" "(there and as it should be on all of these)"
assert_eq "gate box not ticked: a plain deploy" "$top/tools/deploy.sh db" "$(cat "$work/gact/bg" 2>/dev/null)"
# Routers alone: only what is so for them. With other hosts both
GACT_ROUTERS="old"
gact y old U root "$ghome/conf/laptop4.conf"
gbox=$(cat "$work/gact/box" 2>/dev/null)
assert_contains "router box: what is done" "$gbox" "The next release series tried out on 1 host(s)?"
assert_contains "router box: not flashed" "$gbox" "Routers (old): backup, new image tried out, NOT flashed."
assert_not_contains "router box: no pending upgrades" "$gbox" "refuses: u or b first"
assert_not_contains "router box: no snapshots" "$gbox" "snapshot plan"
gact y old B root "$ghome/conf/laptop4.conf"
assert_contains "router box: flashed" "$(cat "$work/gact/box" 2>/dev/null)" "The next release series flashed on 1 host(s)?"
gact y "web old" U root "$ghome/conf/laptop4.conf"
gbox=$(cat "$work/gact/box" 2>/dev/null)
assert_contains "router box: with another host" "$gbox" "One release further (then a run; reboots as REBOOT says) on 2 host(s)?"
assert_contains "router box: with another host, what that one refuses" "$gbox" "refuses: u or b first"
assert_contains "router box: only the other host has a snapshot" "$gbox" "snapshot plan of: web"
assert_not_contains "router box: the router has none" "$gbox" "snapshot plan of: web old"
GACT_ROUTERS=""
# A jump host: its gate is to renew when it does not forward to what the
# hosts file has behind it now, or never said what it forwards to
gact y "db j1" d root "$ghome/conf/laptop4.conf"
assert_contains "gate box: a jump host that forwards as it should" "$(cat "$work/gact/box" 2>/dev/null)" "[ ] Set up the gate on the host"
gact y "db j1 j2 j3" d root "$ghome/conf/laptop4.conf"
assert_contains "gate box: jump hosts to renew" "$(cat "$work/gact/box" 2>/dev/null)" "(missing or to renew on: j2 j3)"
assert_contains "gate box: ticked for them" "$(cat "$work/gact/box" 2>/dev/null)" "[x] Set up the gate on the host"
# D asks the same, for the hosts it chose itself
GACT_HOSTS="web j1" GACT_NOTE="Already there, left out: db" gact y "ignored" d root "$ghome/conf/laptop4.conf"
assert_contains "D: the same box" "$(cat "$work/gact/box" 2>/dev/null)" "[x] Set up the gate on the host"
assert_contains "D: its hosts and what is left out" "$(cat "$work/gact/box" 2>/dev/null)" "web j1
Already there, left out: db"
assert_eq "D: the deploy with the gate" "$top/tools/deploy.sh --gate web j1" "$(cat "$work/gact/bg" 2>/dev/null)"
gact "g y" db b root "$ghome/conf/laptop4.conf"
assert_eq "gate box ticked by hand" "$top/tools/deploy.sh --run=reboot-if-needed --gate db" "$(cat "$work/gact/bg" 2>/dev/null)"
# a, n and the address of a host: what is not taken is said in a dialog
# with all of the reason, Enter there goes back to what was typed, Esc
# leaves the hosts file as it was
# shellcheck disable=SC2317,SC2329
hfix() {
    (
        eval "$(sed -n '/^line_takes=/p; /^ui_modal_fix() {/,/^}/p; /^center_add_host() {/,/^}/p; /^center_add() {/,/^}/p; /^center_address_set() {/,/^}/p; /^center_address() {/,/^}/p; /^center_rename() {/,/^}/p' "$top/tools/deploy.sh")"
        eval "$(sed -n '/^hosts_scan() {/,/^}/p; /^hosts_twice() {/,/^}/p; /^hosts_line_of() {/,/^}/p' "$top/tools/deploy.sh")"
        stage=$work/hfix
        c_msg=""
        c_open=""
        S_ERR=""
        S_OFF=""
        TERM_COLS=60
        hosts_file() { echo "$work/hfix/hosts.conf"; }
        host_resolve() {
            if grep -q 'prot=' "$work/hfix/hosts.conf"; then
                echo "deploy.sh: $work/hfix/hosts.conf: unknown option 'prot=22' for $1" >&2
                exit 1
            fi
        }
        host_rename() {
            echo "deploy.sh: '$2' is taken" >&2
            [ "$2" != www ]
        }
        center_field() { echo "$hf_row"; }
        center_theirs() { return 1; }
        center_load() { :; }
        hosts_rekey() { :; }
        hosts_tidy_file() { :; }
        ui_term_raw() { :; }
        ui_measure() { :; }
        ui_invalidate() { :; }
        # The next line of the file typed; "esc" goes back
        ui_prompt() {
            printf 'ask %s\n' "$2" >>"$work/hfix/seen"
            answer=$(sed -n 1p "$work/hfix/typed")
            sed 1d "$work/hfix/typed" >"$work/hfix/typed.new"
            mv "$work/hfix/typed.new" "$work/hfix/typed"
            [ "$answer" != esc ]
        }
        ui_box_draw() { printf 'box %s\n' "$@" >>"$work/hfix/seen"; }
        tui_key() { echo "$hf_key"; }
        : >"$work/hfix/seen"
        "$@"
        echo "msg $c_msg" >>"$work/hfix/seen"
        cat "$work/hfix/seen"
    )
}
mkdir -p "$work/hfix"
printf 'dom0 root@10.0.0.1\nwww root@10.0.0.2 on=dom0\n' >"$work/hfix/hosts.conf"
cp "$work/hfix/hosts.conf" "$work/hfix/hosts.was"
hf_row="guest:dom0:ddns"
hf_key=enter
printf 'ddns\nroot@10.0.0.3 prot=22\nddns\nroot@10.0.0.3 port=22\n' >"$work/hfix/typed"
hout=$(hfix center_add)
assert_contains "add fails: a dialog" "$hout" "box ddns was not added"
assert_contains "add fails: the reason, without the file's name" "$hout" "box unknown option 'prot=22' for ddns"
assert_contains "add fails: what was typed" "$hout" "box   ddns root@10.0.0.3 prot=22"
assert_contains "add fails: what goes there" "$hout" "box After the name: [USER@]ADDRESS"
assert_contains "add fails: Enter goes back to the address as typed" "$hout" "ask root@10.0.0.3 prot=22"
assert_contains "add fails: added after it was corrected" "$(cat "$work/hfix/hosts.conf")" "ddns root@10.0.0.3 port=22 on=dom0"
assert_not_contains "add fails: the wrong line is gone" "$(cat "$work/hfix/hosts.conf")" "prot="
cp "$work/hfix/hosts.was" "$work/hfix/hosts.conf"
hf_key=esc
printf 'www\nroot@10.0.0.3\n' >"$work/hfix/typed"
hout=$(hfix center_add)
assert_contains "add fails: the name is there already" "$hout" "www is in the hosts file already."
assert_contains "add fails: left" "$hout" "msg ddns was not added"
printf 'dd ns\n' >"$work/hfix/typed"
hout=$(hfix center_add)
assert_contains "add fails: not a name" "$hout" "box A name takes letters, digits, . _ - only."
assert_not_contains "add fails: not a name, nothing about addresses" "$hout" "After the name"
printf 'ddns\n \n' >"$work/hfix/typed"
assert_contains "add fails: no address" "$(hfix center_add)" "box No address was typed."
printf 'ddns\nroot@10.0.0.3 # mine\n' >"$work/hfix/typed"
assert_contains "add fails: a comment" "$(hfix center_add)" "box No tabs or # in the address, please."
printf 'ddns\nesc\n' >"$work/hfix/typed"
assert_not_contains "add: Esc says nothing" "$(hfix center_add)" "box "
printf 'root@10.0.0.9 prot=22\n' >"$work/hfix/typed"
hout=$(hfix center_address www)
assert_contains "address not taken: a dialog" "$hout" "box The address of www was not changed"
assert_contains "address not taken: the reason" "$hout" "box unknown option 'prot=22' for www"
assert_eq "add, address: the hosts file is as it was" "$(cat "$work/hfix/hosts.was")" "$(cat "$work/hfix/hosts.conf")"
hf_row=dom0
hf_key=enter
printf 'www\nxen1\n' >"$work/hfix/typed"
hout=$(hfix center_rename)
assert_contains "rename not taken: a dialog" "$hout" "box 'www' is taken"
assert_contains "rename not taken: back to what was typed" "$hout" "ask www"
assert_contains "rename: done after that" "$hout" "msg dom0 is xen1 now"
# The p dialog, e: a path more for BACKUP_EXTRA, set with a deploy as
# root; through the gate it is not
# shellcheck disable=SC2317,SC2329
gextra() {
    (
        eval "$(sed -n '/^center_extra_add() {/,/^}/p' "$top/tools/deploy.sh")"
        access=$1
        answer=$2
        stage=$work/gextra
        top=$work/gextra/top
        backup_store() { echo "$work/gextra/store"; }
        ui_prompt() { :; }
        ui_modal() { printf '%s\n' "$@" >"$work/gextra/modal"; }
        ui_modal_confirm() { printf '%s\n' "$@" >"$work/gextra/modal"; }
        ui_box_draw() { :; }
        ui_pager() { :; }
        c_take_path=""
        center_extra_add mini && echo "added $c_take_path" || echo "not added"
    )
}
mkdir -p "$work/gextra/store/extra" "$work/gextra/top/tools"
printf '#!/bin/sh\nprintf "%%s|" "$@" >"%s/gextra/args"\n' "$work" >"$work/gextra/top/tools/deploy.sh"
chmod +x "$work/gextra/top/tools/deploy.sh"
printf '/usr/local\t120\n/srv/www\t-\n' >"$work/gextra/store/extra/list"
assert_eq "extra add: as root" "added /opt/app" "$(gextra root /opt/app/)"
assert_eq "extra add: the deploy" "--set|BACKUP_EXTRA=/usr/local /srv/www /opt/app|mini|" "$(cat "$work/gextra/args")"
assert_contains "extra add: says what it becomes" "$(cat "$work/gextra/modal")" "  /usr/local /srv/www /opt/app"
# Several at once, one deploy: the ones it has already said, left out
assert_eq "extra add: several" "added /opt/app" "$(gextra root '/opt/app /var/www/ /srv/www /opt/app')"
assert_eq "extra add: several, one deploy" "--set|BACKUP_EXTRA=/usr/local /srv/www /opt/app /var/www|mini|" "$(cat "$work/gextra/args")"
assert_contains "extra add: several, what was there" "$(cat "$work/gextra/modal")" "(added: /opt/app /var/www; there already: /srv/www)"
assert_eq "extra add: all there already" "not added" "$(gextra root '/srv/www /usr/local')"
rm -f "$work/gextra/args"
assert_eq "extra add: there already" "not added" "$(gextra root /srv/www)"
assert_eq "extra add: not a path" "not added" "$(gextra root 'srv x')"
assert_eq "extra add: a strange character" "not added" "$(gextra root '/srv/a b')"
assert_eq "extra add: through the gate" "not added" "$(gextra gate /opt/app)"
assert_contains "extra add: the gate says why" "$(cat "$work/gextra/modal")" "only changed as root"
assert_eq "extra add: nothing deployed" no "$([ -e "$work/gextra/args" ] && echo yes || echo no)"
# A run going on: what the title says of it; stopping it stops all it
# started (its own session)
gruns() {
    (
        eval "$(sed -n '/^center_runs_status() {/,/^}/p;/^center_run_what() {/,/^}/p;/^center_run_stop() {/,/^}/p;/^center_run_alive() {/,/^}/p;/^backup_worker_run() {/,/^}/p' "$top/tools/deploy.sh")"
        state_dir=$work/gruns
        c_bq_run=20260101-000000-9
        eval "$1"
    )
}
mkdir -p "$work/gruns/runs"
echo "autoupgrade-deploy --gate --run=release-upgrade,reboot-if-needed eaglesoft" >"$work/gruns/runs/20260101-000000-1.cmd"
: >"$work/gruns/runs/20260101-000000-1.log"
printf '0 1\neaglesoft\trunning autoupgrade\n' >"$work/gruns/runs/20260101-000000-1.progress"
setsid sh -c 'sleep 57 & sleep 58' &
gr_pid=$!
gr_i=0

# Its session, with both of its sleeps, is there before it is stopped.
# Only that session is looked at: a sleep of somebody else on this
# machine is not this run's
while [ "$gr_i" -lt 50 ] && [ "$(pgrep -s "$gr_pid" -x sleep | wc -l)" -lt 2 ]; do
    gr_i=$((gr_i + 1))
    sleep 0.1
done

assert_eq "runs: a session of its own" 2 "$(pgrep -s "$gr_pid" -x sleep | wc -l | tr -d ' ')"
echo "$gr_pid" >"$work/gruns/runs/20260101-000000-1.pid"
# shellcheck disable=SC2016
assert_eq "runs: what the title says" "1 run=release-upgrade,reboot-if-needed 0/1, eaglesoft running autoupgrade (v)" "$(gruns 'center_runs_status; echo "$c_rs_n $c_rs"')"
gruns 'center_run_stop 20260101-000000-1'
gr_i=0

# They go within moments, but not at once on a busy machine
# Of its session, by command line: a killed process that nobody has
# collected yet (in a container whose first process is not an init) is
# still listed in the session, but without its command line
while [ "$gr_i" -lt 20 ] && pgrep -s "$gr_pid" -f 'sleep 5[78]' >/dev/null; do
    gr_i=$((gr_i + 1))
    sleep 0.2
done

assert_eq "runs: stopped, all it started" "stopped gone" "$(cat "$work/gruns/runs/20260101-000000-1.rc") $(pgrep -s "$gr_pid" -f 'sleep 5[78]' >/dev/null && echo there || echo gone)"
# shellcheck disable=SC2016
assert_eq "runs: none going on" "0 " "$(gruns 'center_runs_status; echo "$c_rs_n $c_rs"')"
# What was being backed up when its run went (the machine stopped): first
# in the queue again, unless the host was queued anew meanwhile
grecover() {
    (
        eval "$(sed -n '/^backup_queue_recover() {/,/^}/p;/^backup_queue_dir() {/,/^}/p;/^backup_worker_run() {/,/^}/p;/^center_run_alive() {/,/^}/p' "$top/tools/deploy.sh")"
        state_dir=$work/grec
        backup_queue_recover
    )
}
mkdir -p "$work/grec/backup-queue/worker" "$work/grec/runs"
printf 'a\tauto\t1\ta:medium\t\nb\tauto\t1\t\t\n' >"$work/grec/backup-queue/running"
printf 'b\tpreset\t0\t\t\nc\tauto\t0\t\t\n' >"$work/grec/backup-queue/queue"
echo 20260101-000000-5 >"$work/grec/backup-queue/worker/run"
echo "$$" >"$work/grec/runs/20260101-000000-5.pid"
: >"$work/grec/runs/20260101-000000-5.log"
grecover
assert_eq "queue recover: not while its run goes on" yes "$([ -s "$work/grec/backup-queue/running" ] && echo yes || echo no)"
echo "?" >"$work/grec/runs/20260101-000000-5.rc"
grecover
assert_eq "queue recover: first again, the newer request kept" "a b c" "$(cut -f 1 "$work/grec/backup-queue/queue" | paste -s -d ' ' -)"
assert_eq "queue recover: b as queued anew" "preset" "$(awk -F '\t' '$1 == "b" { print $2 }' "$work/grec/backup-queue/queue")"
assert_eq "queue recover: running gone" no "$([ -e "$work/grec/backup-queue/running" ] && echo yes || echo no)"
# stall_limited: a large backup over a slow line goes on as long as what
# it writes grows; given up (124) when nothing came for BACKUP_STALL
gstall() {
    (
        eval "$(sed -n '/^stall_limited() {/,/^}/p;/^file_bytes() {/,/^}/p' "$top/tools/deploy.sh")"
        # shellcheck disable=SC2317,SC2329
        conf_number() { echo 5; }
        stall_limited "$work/stall.out" -- "$@"
        echo "rc=$?"
    )
}
rm -f "$work/stall.out"
assert_eq "stall: what ends ends" "rc=3" "$(gstall sh -c 'sleep 1; exit 3')"
# shellcheck disable=SC2016
assert_eq "stall: growing goes on" "rc=0" "$(gstall sh -c 'for i in 1 2 3 4; do echo x >>"$1"; sleep 3; done' sh "$work/stall.out")"
assert_eq "stall: nothing comes, given up" "rc=124" "$(gstall sleep 60)"
# ui_box_rows: the lines of a box that changed only, each in its place
gbox() {
    (
        eval "$(sed -n '/^ui_box_rows() {/,/^}/p;/^ui_vislen() {/,/^}/p;/^ui_cut() {/,/^}/p' "$top/tools/deploy.sh")"
        E=@
        G_V='|'
        S_OFF=""
        _bx_n=3
        _bx_top=5
        _bx_left=2
        _bx_in=12
        ui_box_rows one two three 2>&1
        echo
        ui_box_rows one TWO three 2>&1
        echo
        ui_box_rows one TWO three 2>&1
        echo
    )
}
assert_eq "box rows: all, then what changed, then nothing" "@[6;2H| one        |@[7;2H| two        |@[8;2H| three      ||@[7;2H| TWO        ||" "$(gbox | paste -s -d '|' -)"
# jobs_progress: each file with its speed and time left, each host by the
# parts it takes weighted by their bytes, the whole run weighted by the
# hosts' bytes (one whose plan is not known weighs as the mean)
jprog() {
    (
        eval "$(sed -n '/^jobs_progress() {/,/^}/p;/^file_bytes() {/,/^}/p' "$top/tools/deploy.sh")"
        # shellcheck disable=SC2317,SC2329
        date() { cat "$work/jp/now"; }
        jobs_progress "$work/jp/root" 3 1
    )
}
mkdir -p "$work/jp/root/1" "$work/jp/root/2" "$work/jp/root/3"
echo 1000 >"$work/jp/now"
for jp_i in 1 2 3; do echo "h$jp_i" >"$work/jp/root/$jp_i/name"; done
: >"$work/jp/root/1/start"
: >"$work/jp/root/1/end"
echo 100 >"$work/jp/root/1/weight"
: >"$work/jp/root/2/start"
printf 'system\t100\npath:/a\t300\n' >"$work/jp/root/2/plan"
echo 400 >"$work/jp/root/2/weight"
printf 'system\tnew\t\n' >"$work/jp/root/2/parts"
echo "path:/a" >"$work/jp/root/2/cur"
echo "fetching /a" >"$work/jp/root/2/phase"
echo "$work/jp/a.tar" >"$work/jp/root/2/watch"
echo 300 >"$work/jp/root/2/total"
head -c 150 /dev/zero >"$work/jp/a.tar"
assert_eq "progress: the run and the file at first" "1 3 46 - 0|h2	fetching /a	50	150B of 300B	62			2/2" "$(jprog | paste -s -d '|' -)"
# 4 s on: 25 bytes a second, the time left of the file by the mean since
# it started; of the run: that, and the host not started (as the mean of
# the others, 250 bytes) at 25 bytes a second
echo 1004 >"$work/jp/now"
head -c 250 /dev/zero >"$work/jp/a.tar"
assert_eq "progress: speed and time left" "h2	fetching /a	83	250B of 300B	87	25	2	2/2" "$(jprog | sed 1d)"
assert_eq "progress: the run's percent, time left and speed" "1 3 59 12 25" "$(jprog | head -n 1)"
# A volume: what partclone says it has in use is its weight, not the
# guess of the plan (1000 bytes here, 50 blocks of 4096 in use)
rm -rf "$work/jp/root/2/rate"
printf 'system\t100\nvolume:vg/lv\t1000\n' >"$work/jp/root/2/plan"
echo "volume:vg/lv" >"$work/jp/root/2/cur"
rm -f "$work/jp/root/2/total"
printf 'Partclone v0.3.27\nSpace in use:  204.8 KB = 50 Blocks\nBlock size:   4096 Byte\n\rElapsed: 00:00:01, Remaining: 00:00:09, Completed:  10.00%%, Rate: 1.00MB/min,\n' >"$work/jp/pc.err"
echo "$work/jp/pc.err" >"$work/jp/root/2/pcent"
assert_eq "progress: a volume by what is in use" 10 "$(jprog | sed 1d | cut -f 5)"
rm -f "$work/jp/root/2/pcent"
# What reboots or upgrades the release asks first while the backup of a
# host goes on or waits in the queue
gguard() {
    (
        eval "$(sed -n '/^backup_queue_marks() {/,/^}/p;/^backup_worker_run() {/,/^}/p;/^center_run_alive() {/,/^}/p;/^center_backup_guard() {/,/^}/p' "$top/tools/deploy.sh")"
        state_dir=$work/gguard
        # shellcheck disable=SC2317,SC2329
        ui_modal_confirm() {
            printf '%s\n' "$@" >"$work/gguard/box"
            return 1
        }
        center_backup_guard "$@" && echo go || echo stop
    )
}
mkdir -p "$work/gguard/backup-queue/worker" "$work/gguard/runs"
printf 'db\tauto\t0\t\t\n' >"$work/gguard/backup-queue/queue"
printf 'web\tauto\t0\t\t\n' >"$work/gguard/backup-queue/running"
echo 20260101-000000-1 >"$work/gguard/backup-queue/worker/run"
echo "$$" >"$work/gguard/runs/20260101-000000-1.pid"
: >"$work/gguard/runs/20260101-000000-1.log"
assert_eq "backup guard: none of these" go "$(gguard old j1)"
assert_eq "backup guard: one waits, one goes on" stop "$(gguard web db old)"
assert_contains "backup guard: says which" "$(cat "$work/gguard/box")" "Their backup goes on now (they are left out until it is done): web"
assert_contains "backup guard: and which wait" "$(cat "$work/gguard/box")" "Their backup waits in the queue (it waits for this then): db"
# The run that took it gone: what it ran goes on no more
echo "?" >"$work/gguard/runs/20260101-000000-1.rc"
assert_eq "backup guard: the run is over" go "$(gguard web)"
gact y old d root "$ghome/conf/laptop4.conf"
assert_contains "gate box ticked for a host that never said" "$(cat "$work/gact/box" 2>/dev/null)" "[x] Set up the gate on the host"
gact y web d root "$ghome/conf/half2.conf"
assert_contains "gate box not ticked when this machine is not set up" "$(cat "$work/gact/box" 2>/dev/null)" "[ ] Set up the gate on the host"
assert_eq "gate box then: a plain deploy" "$top/tools/deploy.sh web" "$(cat "$work/gact/bg" 2>/dev/null)"
gact "g y" web d root "$ghome/conf/half2.conf"
assert_contains "gate box ticked without the set-up: what is missing" "$(cat "$work/gact/modal" 2>/dev/null)$(cat "$work/gact/box" 2>/dev/null)" "Set up the gate"
assert_eq "gate box ticked without the set-up: nothing started" no "$([ -e "$work/gact/bg" ] && echo yes || echo no)"
gact y web d gate "$ghome/conf/laptop4.conf"
assert_not_contains "no gate box through the gate" "$(cat "$work/gact/box" 2>/dev/null)" "Set up the gate"
assert_eq "through the gate: a plain deploy" "$top/tools/deploy.sh web" "$(cat "$work/gact/bg" 2>/dev/null)"
gact n web d root "$ghome/conf/laptop4.conf"
assert_eq "gate box: n starts nothing" no "$([ -e "$work/gact/bg" ] && echo yes || echo no)"
# --gate-setup: what is missing is asked for step by step, a key is made
# only on a yes. This machine as the control center: the signing key
# without a passphrase, its own key, its addresses
gsetup() {
    mkdir -p "$work/$1/autoupgrade"
    : >>"$work/$1/autoupgrade/hosts.conf"
    PATH="$work/gbin:$PATH" HOME="$work/$1" XDG_CONFIG_HOME="$work/$1" XDG_DATA_HOME="$work/$1/data" \
        DEPLOY_CONF="$work/$1/autoupgrade/deploy.conf" SSH="$AU_FIXTURES/bin/tools/fakessh" \
        $AU_TEST_SHELL "$top/tools/deploy.sh" --gate-setup 2>&1
}
gout=$(gsetup gs0 </dev/null)
assert_contains "gate setup guide nothing answered" "$gout" "Not ready yet: GATE_PUBKEY is not set"
assert_eq "gate setup guide makes no key unasked" no "$([ -e "$work/gs0/autoupgrade/sign_key" ] || [ -e "$work/gs0/autoupgrade/gate_key" ] && echo yes || echo no)"
gout=$(printf '%s\n' y n '' y | gsetup gs1)
assert_contains "gate setup guide ready" "$gout" "Ready. A deploy with --gate lets these keys in"
assert_not_contains "gate setup guide asks for no addresses" "$gout" "addresses it reaches"
assert_contains "gate setup guide names the key" "$gout" "  autoupgrade@"
assert_eq "gate setup guide made the keys" yes "$([ -s "$work/gs1/autoupgrade/sign_key.pub" ] && [ -s "$work/gs1/autoupgrade/gate_key.pub" ] && echo yes || echo no)"
assert_eq "gate setup guide settings" "SIGN_KEY=\"$work/gs1/autoupgrade/sign_key\"" \
    "$(grep -v '^#' "$work/gs1/autoupgrade/deploy.conf" | sort | paste -s -d '|')"
assert_contains "gate setup guide again shows what is there" "$(gsetup gs1 </dev/null)" "   there: $work/gs1/autoupgrade/sign_key"
# Another machine as the control center: asked over ssh, a key made there
# on a yes
gout=$(printf '%s\n' y n 'cc@10.0.0.5' y | gsetup gs2)
assert_contains "gate setup guide key made there" "$gout" "cc@10.0.0.5: its key is "
assert_contains "gate setup guide remote ready" "$gout" "Ready. A deploy with --gate"
assert_not_contains "gate setup guide sets no addresses" "$(cat "$work/gs2/autoupgrade/deploy.conf")" "GATE_FROM"
assert_not_contains "gate setup guide leaves GATE_PUBKEY alone" "$(cat "$work/gs2/autoupgrade/deploy.conf")" "GATE_PUBKEY"
assert_contains "gate setup guide remote key among the keys" "$(printf '\n' | gsetup gs2)" "$(awk '{ print $3 }' "$work/gs2/autoupgrade/gate_key.pub")"
assert_contains "gate setup guide no host name" "$(printf '%s\n' n 'a b' | gsetup gs3)" "'a b' is no [user@]host"
# What --gate needs is said when it is missing
printf 'SIGN_KEY="%s"\n' "$ghome/sign_key" >"$ghome/conf/half.conf"
assert_contains "gate setup needs the key" "$(DEPLOY_CONF="$ghome/conf/half.conf" HOME="$work/nohome" SSH="$AU_FIXTURES/bin/tools/fakessh" $AU_TEST_SHELL "$top/tools/deploy.sh" --gate root@10.0.0.7 2>&1)" \
    "--gate: GATE_PUBKEY is not set"

# The gate itself: a few words from a list, nothing else
gate_ask caps
assert_rc "gate caps exit" 0
assert_eq "gate caps" "gate=1 caps=caps,info,au,install,snapshot,watch,backup,wg,log" "$out"
gate_ask info
assert_rc "gate info exit" 0
assert_contains "gate info installed" "$out" "#installed $AU_VERSION"
assert_contains "gate info line" "$out" "#info next="
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "stub autoupgrade $* env=${AU_REBOOT_NOW_CMD:-none}"\nexit 7\n' >"$groot/usr/local/sbin/autoupgrade"
AU_REBOOT_NOW_CMD=true
export AU_REBOOT_NOW_CMD
gate_ask "au --cancel-reboot"
unset AU_REBOOT_NOW_CMD
assert_rc "gate au exit is autoupgrade's" 7
assert_eq "gate au runs the mode with a clean environment" "stub autoupgrade --cancel-reboot env=none" "$out"

# shellcheck disable=SC2016
for greq in "" "id" "sh -c id" "au" "au --run" "au --config=/tmp/x" "au --cancel-reboot --config /tmp/x" "au --cancel-reboot; id" \
    'au $(id)' 'au `id`' "au --check | cat" "info x" "info > /tmp/x" "au '--check'" "install ../x" "caps && id" "au --snapshot"; do
    rm -f "$work/gate-pwned"
    gate_ask "$greq"
    assert_rc "gate refuses: $greq" 64
    assert_contains "gate refuses and says so: $greq" "$out" "gate: refused: "
done

assert_not_contains "gate refusal does not run anything" "$out" "stub autoupgrade"
# The control center: the text adds the host, with its ssh host key
gout=$(gate_server --activate "$gtext")
assert_contains "gate activate" "$gout" "10.0.0.7 (10.0.0.7, user autoupgrade) added to $ghome/server-hosts.conf"
assert_eq "gate activate hosts line" "10.0.0.7 10.0.0.7" "$(awk '{ $1 = $1; print }' "$ghome/server-hosts.conf")"
assert_eq "gate activate known_hosts" "10.0.0.7 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyOfTheTestHostHostKeyOfTheTestHost01" "$(cat "$ghome/.ssh/known_hosts")"
assert_contains "gate activate twice" "$(gate_server --activate "$gtext")" "is in $ghome/server-hosts.conf already"
assert_contains "gate activate damaged" "$(gate_server --activate "$(printf '%s' "$gtext" | sed 's/addr=10.0.0.7/addr=10.0.0.8/')")" "the text is damaged"
assert_contains "gate activate no text" "$(gate_server --activate "hello")" "no text of a host or of a host key there"
# A host that is in the hosts file already (a copy of the laptop's) keeps
# its line and gets its ssh host key; another address under that name is
# refused; several texts at once, also from standard input
printf '10.0.0.7 root@10.0.0.7 group=dmz\n' >"$ghome/server-hosts.conf"
: >"$ghome/.ssh/known_hosts"
gout=$(gate_server --activate "$gtext")
assert_contains "gate activate a host that is there" "$gout" "10.0.0.7 is in $ghome/server-hosts.conf already: its line stays"
assert_eq "gate activate keeps its line" "10.0.0.7 root@10.0.0.7 group=dmz" "$(awk '{ $1 = $1; print }' "$ghome/server-hosts.conf")"
assert_contains "gate activate its host key all the same" "$(cat "$ghome/.ssh/known_hosts")" "10.0.0.7 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyOfTheTestHost"
printf '10.0.0.7 root@10.0.0.9\n' >"$ghome/server-hosts.conf"
assert_contains "gate activate another address refused" "$(gate_server --activate "$gtext")" "already, with another address (10.0.0.9 22)"
: >"$ghome/server-hosts.conf"
gtext2="au-host v=1 name=db addr=10.0.0.8 port=2222 user=autoupgrade hostkey=ssh-ed25519:AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyOfTheTestHostHostKeyOfTheTestHost02"
gtext2="$gtext2 sum=$(printf '%s' "$gtext2" | cksum | cut -d ' ' -f 1)"
gout=$(printf 'The gate is set up. On the control center, for each host:\n\n%s\n%s\n' "$gtext" "$gtext2" | gate_server --activate -)
assert_eq "gate activate several" "10.0.0.7 10.0.0.7|db 10.0.0.8 port=2222" "$(awk '{ $1 = $1; print }' "$ghome/server-hosts.conf" | paste -s -d '|')"
assert_contains "gate activate several, port in known_hosts" "$(cat "$ghome/.ssh/known_hosts")" "[10.0.0.8]:2222 ssh-ed25519 "
printf 'gw 10.0.0.7\n' >"$ghome/server-hosts.conf"

# Through the gate: a refresh, a single mode, as the restricted user with
# the control center's key
: >"$work/gate-ssh.log"
gout=$(gate_server --refresh gw)
assert_contains "gate refresh" "$gout" "==> gw: "
assert_contains "gate refresh status" "$(cut -f 1,3 "$ghome/server-status")" "gw	ok"
# The host says it has the gate (gate=USER), as the overview needs it
assert_contains "gate: the host says it has the gate" "$(cut -f 7 "$ghome/server-status")" " gate=autoupgrade"
# --gate-test: the key, the user half and the root half tried, nothing
# changed; also from a machine that reaches the hosts as root, and what
# fails is said
gout=$(gate_server --gate-test gw)
assert_contains "gate test works" "$gout" "==> gw (autoupgrade@10.0.0.7): the gate works: the key, the user half and the root half answer (gate=1 caps="
assert_contains "gate test sum" "$gout" "The gate works on all 1 host(s)."
assert_eq "gate test result kept" "gw ok" "$(awk -F '\t' '$1 == "gw" { print $1, $3 }' "$XDG_STATE_HOME/autoupgrade/gate-tests")"
printf 'GATE_KEY="%s"\n' "$ghome/conf/gate_key" >"$ghome/conf/rootish.conf"
gout=$(GATE_CONF="$ghome/conf/rootish.conf" gate_server --gate-test gw)
assert_contains "gate test from a root machine" "$gout" "the gate works"
assert_contains "gate test needs this machine's key" "$(GATE_CONF="$ghome/conf/half2.conf" gate_server --gate-test gw)" "no key for the gate here"
printf 'gw 10.0.0.7 via=root@10.0.0.1\n' >"$ghome/server-hosts.conf"
gout=$(gate_server --gate-test gw)
assert_contains "gate test behind a jump host" "$gout" "the gate works"
# The jump host is no host of the hosts file (a router): as the
# restricted user there too (--jump-setup), with the key of the gate
assert_eq "gate behind a jump host: the forward" 1 \
    "$(grep -c -- "-i $ghome/conf/gate_key -o IdentitiesOnly=yes -L 127.0.0.1:[0-9]*:10.0.0.7:22 autoupgrade@10.0.0.1\$" "$work/gate-ssh.log")"
assert_eq "gate behind a jump host: the host" 1 \
    "$(grep -c -- "-p [0-9]* -o HostKeyAlias=gw -i $ghome/conf/gate_key -o IdentitiesOnly=yes autoupgrade@127.0.0.1 " "$work/gate-ssh.log" | sed 's/^[1-9][0-9]*$/1/')"
# A jump host that is a host here: as its restricted user, its key under
# the name it is kept by
printf 'jh 10.0.0.1 alt=10.9.9.1 gate-user=upg\ngw 10.0.0.7 via=root@10.9.9.1\n' >"$ghome/server-hosts.conf"
: >"$work/gate-ssh.log"
gate_server --gate-test gw >/dev/null
assert_eq "gate behind a jump host of the hosts file" 1 \
    "$(grep -c -- "-o HostKeyAlias=jh -i $ghome/conf/gate_key -o IdentitiesOnly=yes -L 127.0.0.1:[0-9]*:10.0.0.7:22 upg@10.9.9.1\$" "$work/gate-ssh.log")"
printf 'gw 10.0.0.7 via=root@10.0.0.1\n' >"$ghome/server-hosts.conf"
gout=$(FAKESSH_FAIL_N=1 gate_server --gate-test gw)
printf 'gw 10.0.0.7\n' >"$ghome/server-hosts.conf"
assert_contains "gate test failure said" "$gout" "==> gw (autoupgrade@10.0.0.7): the gate does not answer ("
assert_contains "gate test failure sum" "$gout" "The gate does not work on 1 of 1 host(s)"
# The keys of the gate: listed, one added (a name asked for when it has
# none), one removed, and what to do next is said
printf 'SIGN_KEY="%s"\nGATE_KEY="%s"\nGATE_CLIENTS="%s"\n' "$ghome/sign_key" "$ghome/conf/gate_key" "$work/gk-clients" >"$ghome/conf/keys.conf"
rm -f "$work/gk-clients"
gout=$(GATE_CONF="$ghome/conf/keys.conf" gate_laptop --gate-keys)
assert_contains "gate keys: this machine's own" "$gout" "this machine's own"
gkweb="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIWebUiKeyWebUiKeyWebUiKeyWebUiKeyWebUiKey0123 web@vm"
gout=$(GATE_CONF="$ghome/conf/keys.conf" gate_laptop --gate-key-add "$gkweb")
assert_contains "gate key added" "$gout" "added to $work/gk-clients: web@vm"
assert_contains "gate key listed" "$gout" "web@vm"
assert_contains "gate key next step" "$gout" "--gate"
assert_eq "gate key kept in the file" "$gkweb" "$(grep -v '^#' "$work/gk-clients")"
assert_contains "gate key twice refused" "$(GATE_CONF="$ghome/conf/keys.conf" gate_laptop --gate-key-add "$gkweb")" "among the keys of the gate already"
assert_contains "gate key not a key" "$(GATE_CONF="$ghome/conf/keys.conf" gate_laptop --gate-key-add "hello world")" "not one public ssh key"
gout=$(GATE_CONF="$ghome/conf/keys.conf" gate_laptop --gate-key-remove web@vm)
assert_contains "gate key removed" "$gout" "removed from $work/gk-clients: web@vm"
assert_eq "gate key gone from the file" "" "$(grep -v '^#' "$work/gk-clients")"
assert_contains "gate key remove unknown" "$(GATE_CONF="$ghome/conf/keys.conf" gate_laptop --gate-key-remove nobody)" "no key named nobody"
gout=$(gate_server --cancel-reboot gw)
assert_contains "gate cancel reboot reaches autoupgrade" "$gout" "stub autoupgrade --cancel-reboot env=none"
assert_contains "gate cancel reboot failure said" "$gout" "--> FAILED (exit 7)"
# A forced reboot is a mode the gate runs; the control center says what
# it goes past
gout=$(gate_server --reboot=force gw)
assert_contains "gate forced reboot reaches autoupgrade" "$gout" "stub autoupgrade --reboot=force env=none"
assert_contains "forced reboot: the control center says what it is" "$gout" "Forced: what would stop a reboot on the host only warns"
gate_ask "au --reboot=now"
assert_contains "gate: no other word after --reboot" "$out" "gate: refused: not a mode the gate runs"
# For one call: --access, whatever deploy.conf says
printf 'GATE_KEY="%s"\n' "$ghome/conf/gate_key" >"$ghome/conf/both.conf"
assert_contains "gate for one call" "$(GATE_CONF="$ghome/conf/both.conf" gate_server --access gate --cancel-reboot gw)" "stub autoupgrade --cancel-reboot env=none"
assert_contains "gate for one call said" "$(GATE_CONF="$ghome/conf/both.conf" gate_server --access gate --restore gw)" "is not possible through the gate"
assert_contains "access takes two words" "$(gate_server --access maybe --refresh gw)" "--access takes root or gate"
assert_contains "no installing through the gate" "$(gate_server --backup-tools gw)" "--backup-tools is not possible through the gate"
# Backups through the gate: the control center without root asks for the
# settings of a host, its boot medium, a volume; the gate runs files of
# the build for it and nothing of the request
gate_ask "backup settings -"
assert_rc "gate backup settings" 0
assert_contains "gate backup settings: what kind" "$(printf '%s\n' "$out" | head -n 3)" "#kind tar"
assert_contains "gate backup settings: the data follows" "$out" "#data"
# The gate itself: a key of root stays there, whatever asks for it
mkdir -p "$groot/root/.ssh"
echo "ssh-ed25519 AAAA me" >"$groot/root/.ssh/authorized_keys"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nx\n' >"$groot/root/.ssh/id_rsa"
gate_ask "backup settings -"
assert_contains "gate backup settings: the key of root is left out" "$out" "keys are not sent through the gate: id_rsa"
rm -rf "$groot/root/.ssh"
gate_ask "backup settings -"
gsum=$(printf '%s\n' "$out" | sed -n 's/^#sum //p' | head -n 1)
gate_ask "backup settings $gsum"
assert_contains "gate backup settings: nothing when its sum is known" "$out" "#same"
gate_ask "backup medium - 1"
assert_eq "gate backup medium: a look at a host that is not diskless" "#nothing" "$out"
gate_ask "backup volume vg0/lv_images 1024"
assert_contains "gate backup volume: only a volume of the boot device" "$out" "#error vg0/lv_images is no volume of the boot device of this host"
for greq in "backup" "backup everything" "backup settings" "backup settings nosum" "backup settings abc" "backup settings - more" \
    "backup medium -" "backup medium - 2" "backup volume vg0 100" "backup volume vg0/lv 1" "backup volume ../etc/x 100" \
    "backup volume vg0/lv/x 100" "backup volume vg0/lv 99999999" "backup volume -x/lv 100"; do
    gate_ask "$greq"
    assert_rc "gate refuses: $greq" 64
done
gout=$(DEPLOY_BACKUPS="$work/g-store" gate_server --backup gw)
assert_contains "backup through the gate: saved" "$gout" "==> gw: system saved "
assert_eq "backup through the gate: kept here" 1 "$(find "$work/g-store/gw/self/latest/" -maxdepth 1 -name 'system.*' | grep -c .)"
assert_contains "backup through the gate: what it asked" "$(tail -n 5 "$work/gate-ssh.log")" "backup settings -"
assert_contains "backup through the gate: unchanged" "$(DEPLOY_BACKUPS="$work/g-store" gate_server --backup gw)" "==> gw: unchanged since"
# A path BACKUP_EXTRA names in the host's own settings: that one only, as
# a tar.gz of its own
mkdir -p "$groot/srv/www"
echo page >"$groot/srv/www/index.html"
cp "$groot/etc/autoupgrade/autoupgrade.conf" "$work/gconf.keep"
echo 'BACKUP_EXTRA="/srv/www"' >>"$groot/etc/autoupgrade/autoupgrade.conf"
gate_ask "backup extra look"
assert_contains "gate backup extra: the paths" "$out" "#extra /srv/www "
gate_ask "backup settings skip"
assert_contains "gate backup settings skip: what it is" "$out" "#skipped"
assert_not_contains "gate backup settings skip: no data" "$out" "#data"
gate_ask "backup extra take /etc -"
assert_contains "gate backup extra: no path the host does not name" "$out" "#error /etc is not named in BACKUP_EXTRA of this host"
for greq in "backup extra" "backup extra take" "backup extra look more" "backup extra take srv -" "backup extra take /srv/../etc -" \
    "backup extra take /srv/www abc" "backup extra take /srv/www - more"; do
    gate_ask "$greq"
    assert_rc "gate refuses: $greq" 64
done
gout=$(DEPLOY_BACKUPS="$work/g-store" gate_server --backup gw)
assert_contains "backup extra through the gate: saved" "$gout" "==> gw: /srv/www saved ("
assert_contains "backup extra through the gate: what it holds" "$(tar -tzf "$work/g-store/gw/self/latest/extra/srv__www.tar.gz")" "srv/www/index.html"
assert_contains "backup extra through the gate: unchanged" "$(DEPLOY_BACKUPS="$work/g-store" gate_server --backup gw)" "==> gw: /srv/www unchanged since"
cp "$work/gconf.keep" "$groot/etc/autoupgrade/autoupgrade.conf"
# A host whose build is older than this: said, with what to do
mv "$groot/usr/local/libexec/autoupgrade-host-backup-settings" "$work/hbs.keep"
gout=$(DEPLOY_BACKUPS="$work/g-store" gate_server --backup gw)
assert_contains "backup through an older gate" "$gout" "==> gw: no backup: its gate serves no backups yet: deploy 0.9.50 or newer to it"
mv "$work/hbs.keep" "$groot/usr/local/libexec/autoupgrade-host-backup-settings"
assert_contains "gate with a jump host" "$(printf 'gw 10.0.0.7 via=root@10.0.0.1\n' >"$ghome/server-hosts.conf"; gate_server --cancel-reboot gw; printf 'gw 10.0.0.7\n' >"$ghome/server-hosts.conf")" \
    "stub autoupgrade --cancel-reboot env=none"

# What the gate cannot do says so before anything is tried
for gmode in "--restore gw" "--configure gw" "--uninstall gw" "--config-from gw gw" "--gate gw"; do
    # shellcheck disable=SC2086
    assert_contains "gate cannot: $gmode" "$(gate_server $gmode)" "is not possible through the gate"
done

# The logs through the gate: the files of autoupgrade's log directory,
# the newest first, and one of them by its name. Nothing else of the host
glog="$groot/var/log/autoupgrade"
mkdir -p "$glog/sub"
printf 'first run\n' >"$glog/20261210-010000-11.log"
printf 'second run\nResult: OK - nothing to do\n' >"$glog/20261211-013000-22.log"
printf 'the watcher\n' >"$glog/xen-watch.txt"
printf 'x\n' >"$glog/a name.log"
printf 'x\n' >"$glog/.hidden"
printf 'x\n' >"$glog/sub/inside.log"
ln -s /etc/passwd "$glog/link.log"
touch -d '2026-12-10 01:00:00' "$glog/20261210-010000-11.log"
touch -d '2026-12-11 01:30:00' "$glog/20261211-013000-22.log"
touch -d '2026-12-11 02:00:00' "$glog/xen-watch.txt"
gate_ask "log list"
assert_rc "gate log list exit" 0
assert_eq "gate log list: plain files with plain names, the newest first" \
    "#logs /var/log/autoupgrade|12 xen-watch.txt|38 20261211-013000-22.log|10 20261210-010000-11.log" \
    "$(printf '%s\n' "$out" | sed '1!s/^[0-9]* //' | paste -s -d '|' -)"
assert_eq "gate log list: with the time" "$(date -d '2026-12-11 02:00:00' +%s)" "$(printf '%s\n' "$out" | sed -n '2s/ .*//p')"
gate_ask "log get 20261211-013000-22.log"
assert_rc "gate log get exit" 0
assert_eq "gate log get" "second run|Result: OK - nothing to do" "$(printf '%s\n' "$out" | paste -s -d '|' -)"
gate_ask "log get xen-watch.txt"
assert_eq "gate log get: any file of the directory" "the watcher" "$out"
gate_ask "log get link.log"
assert_rc "gate log get: a link exit" 3
assert_eq "gate log get: a link is not followed" "gate: no log link.log in /var/log/autoupgrade" "$out"
gate_ask "log get sub"
assert_rc "gate log get: a directory" 3
gate_ask "log get nosuch.log"
assert_rc "gate log get: no such file" 3

for gbad in "log get ../../etc/passwd" "log get /etc/passwd" "log get sub/inside.log" "log get .hidden"; do
    gate_ask "$gbad"
    assert_rc "gate refuses: $gbad" 64
    assert_contains "gate refuses: $gbad, says why" "$out" "gate: refused: log get takes a name of the log directory, no path"
done

gate_ask "log"
assert_contains "gate log alone" "$out" "gate: refused: log takes list, or get and a name"
gate_ask "log list more"
assert_contains "gate log list with more" "$out" "gate: refused: log list takes nothing else"
gate_ask "log get a b"
assert_contains "gate log get two names" "$out" "gate: refused: log get takes the name of one log"
# The control center without root
gout=$(gate_server --log=list gw)
assert_contains "log through the gate: list" "$gout" "==> gw: logs in /var/log/autoupgrade, newest first (--log=N or --log=NAME shows one)"
assert_contains "log through the gate: list, time, size and name" "$gout" "2026-12-11 01:30         38  20261211-013000-22.log"
assert_contains "log through the gate: list has every file" "$gout" "xen-watch.txt"
assert_not_contains "log through the gate: list has no link" "$gout" "link.log"
gout=$(gate_server --log gw)
assert_eq "log through the gate: the newest run log" "==> gw: 20261211-013000-22.log|second run|Result: OK - nothing to do" "$(printf '%s\n' "$gout" | paste -s -d '|' -)"
assert_contains "log through the gate: the second newest" "$(gate_server --log=2 gw)" "first run"
assert_contains "log through the gate: by name" "$(gate_server --log=xen-watch.txt gw)" "the watcher"
assert_eq "log through the gate: the list as data" "#logs /var/log/autoupgrade|38 20261211-013000-22.log" \
    "$(gate_server --log=listing gw | sed -n '1p; /22\.log$/s/^[0-9]* //p' | paste -s -d '|' -)"
assert_contains "log through the gate: no such log" "$(gate_server --log=nosuch.log gw)" "==> gw: no log (no log nosuch.log in /var/log/autoupgrade)"
assert_contains "log through the gate: no ninth run log" "$(gate_server --log=9 gw)" "==> gw: no such run log in /var/log/autoupgrade"
assert_contains "log through the gate: no path" "$(gate_server --log=/etc/passwd gw)" "--log through the gate takes a name of the host's log directory, no path"
assert_contains "log through the gate: not live" "$(gate_server --log=follow gw)" "--log=follow is not possible through the gate yet"
assert_not_contains "log through the gate: nothing but the gate was asked" "$(grep 'log ' "$work/gate-ssh.log" 2>/dev/null)" "sh -s"
rm -rf "$glog/sub" "$glog/link.log" "$glog/a name.log" "$glog/.hidden"

# A deploy through the gate needs a signed build: none here yet
assert_contains "gate deploy without a build" "$(gate_server --no-check gw)" "no signed build in $ghome/data/autoupgrade/builds"
gout=$(gate_laptop --sign)
assert_contains "gate sign" "$gout" "signed $ghome/data/autoupgrade/builds/autoupgrade-$AU_VERSION-"
gbuild="$ghome/data/autoupgrade/builds/$(cat "$ghome/data/autoupgrade/builds/current")"
assert_eq "gate sign files" yes "$([ -s "$gbuild" ] && [ -s "$gbuild.sig" ] && echo yes || echo no)"
assert_contains "gate sign stamp" "$(tar -xOf "$gbuild" BUILD)" "stamp="
assert_contains "gate sign without a key" "$(DEPLOY_CONF="$ghome/conf/server.conf" HOME="$ghome" $AU_TEST_SHELL "$top/tools/deploy.sh" --sign 2>&1)" "SIGN_KEY is not set"
# --publish into a directory (the control center's builds directory)
mkdir -p "$work/gpub"
assert_contains "gate publish" "$(gate_laptop --publish "$work/gpub")" "published to $work/gpub"
assert_eq "gate publish files" yes "$([ -s "$work/gpub/${gbuild##*/}" ] && [ -s "$work/gpub/${gbuild##*/}.sig" ] && [ -s "$work/gpub/current" ] && echo yes || echo no)"
# --publish over ssh: the control center takes the key builds are signed
# with when it has none, and keeps one it has
mkdir -p "$work/gpubh"
cat >"$work/gbin/pubssh" <<'STUB'
#!/bin/sh
# Stand-in for ssh: the last word runs as the user of the control center
eval "last=\${$#}"
exec env -u XDG_DATA_HOME -u XDG_CONFIG_HOME HOME="$PUBSSH_HOME" sh -c "$last"
STUB
chmod +x "$work/gbin/pubssh"
gout=$(GATE_SSH="$work/gbin/pubssh" PUBSSH_HOME="$work/gpubh" gate_laptop --publish cc@center)
assert_contains "gate publish over ssh" "$gout" "published to cc@center: $work/gpubh/.local/share/autoupgrade/builds"
assert_contains "gate publish: the signing key set there" "$gout" "SIGN_PUBKEY set in $work/gpubh/.config/autoupgrade/deploy.conf"
assert_eq "gate publish: its public key, type and key" "SIGN_PUBKEY=\"$(awk '{ print $1, $2 }' "$ghome/sign_key.pub")\"" "$(cat "$work/gpubh/.config/autoupgrade/deploy.conf")"
gout=$(GATE_SSH="$work/gbin/pubssh" PUBSSH_HOME="$work/gpubh" gate_laptop --publish cc@center)
assert_not_contains "gate publish again: the key is kept" "$gout" "SIGN_PUBKEY set"
assert_eq "gate publish again: once" 1 "$(grep -c SIGN_PUBKEY "$work/gpubh/.config/autoupgrade/deploy.conf")"

# The deploy: the build is verified on the host, a setting is written by
# the host, and a value that tries to be a command stays a value
rm -f "$work/gate-pwned"
gout=$(gate_server --no-check --set MAIL_TO=ops@example.org --set "MAIL_FROM=x\$(touch $work/gate-pwned)\`touch $work/gate-pwned\`\";touch $work/gate-pwned;\"" gw)
assert_contains "gate: the header names the restricted user" "$gout" "==> gw (autoupgrade@10.0.0.7)"
assert_contains "gate deploy uses the signed build" "$gout" "the signed build ${gbuild##*/}"
assert_contains "gate deploy done" "$gout" "==> gw: done"
assert_contains "gate deploy installed" "$gout" "installed autoupgrade $AU_VERSION"
assert_contains "gate deploy setting" "$(cat "$groot/etc/autoupgrade/autoupgrade.conf")" 'MAIL_TO="ops@example.org"'
gconf=$(sh -c ". '$groot/etc/autoupgrade/autoupgrade.conf'; printf '%s' \"\$MAIL_FROM\"")
assert_eq "gate deploy a value stays a value" "x\$(touch $work/gate-pwned)\`touch $work/gate-pwned\`\";touch $work/gate-pwned;\"" "$gconf"
assert_eq "gate deploy no command ran" no "$([ -e "$work/gate-pwned" ] && echo yes || echo no)"
assert_eq "gate deploy keeps the gate staged" yes "$(grep -c "^GATE_ROOT=\"$groot\"" "$groot/usr/local/libexec/autoupgrade-gate-root" | sed 's/1/yes/')"
assert_eq "gate deploy stamp kept" "$(tar -xOf "$gbuild" BUILD | grep '^stamp=')" "$(grep '^stamp=' "$groot/etc/autoupgrade/gate-build")"
# With a run: its flags as words, the stand-in of the staged gate
printf '#!/bin/sh\necho "stand-in run $*"\necho "Result: OK - nothing to do"\nexit 0\n' >"$groot/gate-test-bin/autoupgrade-run"
chmod +x "$groot/gate-test-bin/autoupgrade-run"
gout=$(gate_server --no-check --run=dry-run,no-notify gw)
assert_contains "gate run flags" "$gout" "stand-in run --dry-run --no-notify"
assert_contains "gate run done" "$gout" "==> gw: done, autoupgrade: "
# A guest of a Xen dom0: what the dom0 said its loader unpacks goes along
# with the deploy, and the host writes it down for autoupgrade
cp "$ghome/server-hosts.conf" "$ghome/server-hosts.keep"
cp "$ghome/server-status" "$ghome/server-status.keep"
printf 'xd0 10.0.0.1\ngw 10.0.0.7\n' >"$ghome/server-hosts.conf"
printf 'xd0\t2026-12-02 01:00 UTC\tok\t0.9.25 (abc)\tAlpine, Xen dom0\tnone\tnext=- domus=gw xhv=4.19.1-123456 xload=gzip,xz,lzma,zstd xtold=-\n' >>"$ghome/server-status"
gout=$(gate_server --no-check gw)
assert_contains "gate deploy to a guest: told what its dom0 loads" "$gout" "Xen guest: its dom0 xd0 loads gzip, xz, lzma, zstd kernels itself; noted in /etc/autoupgrade/xen-dom0"
assert_eq "gate deploy to a guest: written down" "xd0 gzip,xz,lzma,zstd 4.19.1-123456" "$(cat "$groot/etc/autoupgrade/xen-dom0")"
assert_contains "gate deploy to a guest: the word" "$(cat "$work/gate-ssh.log")" " dom0=xd0:gzip,xz,lzma,zstd:4.19.1-123456"
gout=$(gate_server --no-check gw)
assert_eq "gate deploy to a guest again: nothing new to note" 0 "$(printf '%s\n' "$gout" | grep -c 'Xen guest: its dom0')"
# A dom0 that did not say (an autoupgrade from before): nothing goes along
sed 's/ xhv=4.19.1-123456 xload=gzip,xz,lzma,zstd xtold=-//' "$ghome/server-status" >"$ghome/server-status.new"
mv "$ghome/server-status.new" "$ghome/server-status"
: >"$work/gate-ssh.log"
gout=$(gate_server --no-check gw)
assert_contains "gate deploy to a guest of a dom0 that did not say" "$gout" "==> gw: done"
assert_eq "gate deploy to a guest of a dom0 that did not say: no word" 0 "$(grep -c 'dom0=' "$work/gate-ssh.log")"
assert_eq "gate deploy: what was noted before stays" "xd0 gzip,xz,lzma,zstd 4.19.1-123456" "$(cat "$groot/etc/autoupgrade/xen-dom0")"
cp "$ghome/server-hosts.keep" "$ghome/server-hosts.conf"
cp "$ghome/server-status.keep" "$ghome/server-status"
# The same with a root deploy, in its environment
cp "$ghome/laptop-hosts.conf" "$ghome/laptop-hosts.keep" 2>/dev/null || : >"$ghome/laptop-hosts.keep"
cp "$ghome/laptop-status" "$ghome/laptop-status.keep" 2>/dev/null || : >"$ghome/laptop-status.keep"
printf 'xd0 root@10.0.0.1\ngw root@10.0.0.7\n' >"$ghome/laptop-hosts.conf"
printf 'xd0\t2026-12-02 01:00 UTC\tok\t0.9.25 (abc)\tAlpine, Xen dom0\tnone\tnext=- domus=gw xhv=4.20.0-9 xload=gzip,zstd xtold=-\n' >"$ghome/laptop-status"
gout=$(gate_laptop --no-check gw)
assert_contains "root deploy to a guest: told what its dom0 loads" "$gout" "Xen guest: its dom0 xd0 loads gzip, zstd kernels itself"
assert_eq "root deploy to a guest: written down" "xd0 gzip,zstd 4.20.0-9" "$(cat "$groot/etc/autoupgrade/xen-dom0")"
cp "$ghome/laptop-hosts.keep" "$ghome/laptop-hosts.conf"
cp "$ghome/laptop-status.keep" "$ghome/laptop-status"

# Snapshots through the gate: the gate runs autoupgrade --snapshot with
# what to snapshot, and takes nothing that is no dataset, device or guest
gate_ask caps
assert_contains "gate caps: snapshot" "$out" ",snapshot"
cp "$groot/usr/local/sbin/autoupgrade" "$work/gau.keep"
cat >"$groot/usr/local/sbin/autoupgrade" <<'STUB'
#!/bin/sh
echo "stub $*"

case "$*" in
"--snapshot gw") echo "snapshot tank/vm/gw@autoupgrade-9" ;;
esac
STUB
chmod +x "$groot/usr/local/sbin/autoupgrade"
gate_ask "au --snapshot tank/vm/x /dev/zvol/tank/y"
assert_contains "gate snapshot: asked with its words" "$out" "stub --snapshot tank/vm/x /dev/zvol/tank/y"
gate_ask "au --snapshot"
assert_contains "gate snapshot: of nothing" "$out" "snapshot takes what to snapshot"
gate_ask "au --snapshot -r"
assert_contains "gate snapshot: no option" "$out" "not a dataset, a device or a guest"
gate_ask "au --snapshot tank/vm/x@now"
assert_contains "gate snapshot: no name of a snapshot" "$out" "not a dataset, a device or a guest"
gate_ask "au --guest-start gw ha"
assert_contains "gate guest start: asked with the names" "$out" "stub --guest-start gw ha"
gate_ask "au --guest-start"
assert_contains "gate guest start: of nobody" "$out" "guest-start takes the names of guests"
gate_ask "au --guest-start /etc/xen/gw.cfg"
assert_contains "gate guest start: no file" "$out" "not the name of a guest"
gate_ask "au --guest-start gw --reboot"
assert_contains "gate guest start: no option" "$out" "not the name of a guest"
gate_ask "au --check tank/vm/x"
assert_contains "gate: another mode still takes nothing with it" "$out" "au takes one mode"
# A release upgrade of a guest through the gate: the snapshot is taken on
# the host it is a guest of, through that one's gate, and the guest is
# told with the install
cp "$ghome/server-hosts.conf" "$ghome/server-hosts.keep"
cp "$ghome/server-status" "$ghome/server-status.keep"
printf 'xd0 10.0.0.1\ngw 10.0.0.7\n' >"$ghome/server-hosts.conf"
printf 'xd0\t2026-12-02 01:00 UTC\tok\t0.9.28 (abc)\tAlpine, Xen dom0\tnone\tnext=- domus=gw\n' >>"$ghome/server-status"
rm -f "$groot/run/autoupgrade-snapshot-done"
: >"$work/gate-ssh.log"
gout=$(gate_server --no-check --set SNAPSHOT=release --run=release-upgrade gw)
assert_contains "gate release upgrade: the snapshot first" "$gout" "Snapshot before the release upgrade"
assert_contains "gate release upgrade: taken on its host" "$gout" "  tank/vm/gw@autoupgrade-9 (on xd0)"
assert_contains "gate release upgrade: asked through the gate there" "$(cat "$work/gate-ssh.log")" "au --snapshot gw"
assert_contains "gate release upgrade: the word for the guest" "$(cat "$work/gate-ssh.log")" " snapshot=tank/vm/gw@autoupgrade-9+xd0"
assert_eq "gate release upgrade: the note for the run" "tank/vm/gw@autoupgrade-9 (on xd0)" "$(cat "$groot/run/autoupgrade-snapshot-done" 2>/dev/null)"
assert_contains "gate release upgrade: done" "$gout" "==> gw: done"
assert_eq "gate release upgrade: noted here" "gw xd0 tank/vm/gw@autoupgrade-9" "$(awk -F '\t' '{ print $2, $3, $4 }' "$ghome/server-status.snapshots" | tail -n 1)"
rm -f "$groot/run/autoupgrade-snapshot-done" "$ghome/server-status.snapshots"
cp "$ghome/server-hosts.keep" "$ghome/server-hosts.conf"
cp "$ghome/server-status.keep" "$ghome/server-status"
cp "$work/gau.keep" "$groot/usr/local/sbin/autoupgrade"

# The measurements for the live view: the gate serves "watch STEP" itself,
# as the restricted user, and takes one number from 1 to 60 with it
mkdir -p "$groot/proc/net" "$groot/run/autoupgrade-wg-watch"
printf 'cpu  100 0 100 800 0 0 0 0 0 0\n' >"$groot/proc/stat"
printf '5000.25 4000.00\n' >"$groot/proc/uptime"
printf '0.42 0.30 0.20 1/100 999\n' >"$groot/proc/loadavg"
printf 'MemTotal:       1000 kB\nMemFree:         100 kB\nMemAvailable:    370 kB\nSwapTotal:       200 kB\nSwapFree:        150 kB\n' >"$groot/proc/meminfo"
printf 'Inter-|   Receive\n face |bytes\n    lo: 500 5 0 0 0 0 0 0 500 5 0 0 0 0 0 0\n  eth0: 1000 5 0 0 0 0 0 0 2000 5 0 0 0 0 0 0\nvif3.0: 9 1 0 0 0 0 0 0 9 1 0 0 0 0 0 0\n' >"$groot/proc/net/dev"
printf 'Inter-|   Receive\n face |bytes\n    lo: 500 5 0 0 0 0 0 0 500 5 0 0 0 0 0 0\n  eth0: 1000 5 0 0 0 0 0 0 2000 5 0 0 0 0 0 0\nvif3.0: 9 1 0 0 0 0 0 0 9 1 0 0 0 0 0 0\n   wg0: 1 1 0 0 0 0 0 0 1 1 0 0 0 0 0 0\n   wg1: 1 1 0 0 0 0 0 0 1 1 0 0 0 0 0 0\n' >"$groot/proc/net/dev"
mkdir -p "$groot/sys/class/net/wg0" "$groot/sys/class/net/wg1" "$groot/sys/class/net/eth0"
printf 'DEVTYPE=wireguard\nINTERFACE=wg0\n' >"$groot/sys/class/net/wg0/uevent"
printf '0x10c1\n' >"$groot/sys/class/net/wg0/flags"
printf 'DEVTYPE=wireguard\nINTERFACE=wg1\n' >"$groot/sys/class/net/wg1/uevent"
printf '0x1080\n' >"$groot/sys/class/net/wg1/flags"
printf 'INTERFACE=eth0\n' >"$groot/sys/class/net/eth0/uevent"
printf 'status=ok\nhs=%s\nstatus=partly\npeers=3\nfresh=2\n' "$(($(date +%s) - 34))" >"$groot/run/autoupgrade-wg-watch/wg0.state"
HOST_WATCH_LINES=1 gate_ask "watch 1"
assert_contains "gate watch: a line of measurements" "$out" " up=5000 load1=0.42 mem=63 swap=25 "
assert_contains "gate watch: the network, not lo nor a guest's interface" "$out" " rx:eth0=0 tx:eth0=0"
assert_not_contains "gate watch: no lo" "$out" "rx:lo="
assert_not_contains "gate watch: no vif" "$out" "rx:vif"
assert_contains "gate watch: the handshake the watchdog saw" "$(printf '%s' "$out" | grep -c ' wg:wg0=3[4-9]')" 1
assert_contains "gate watch: a WireGuard interface that is up, one that is down" "$out" " wgup:wg0=1"
assert_contains "gate watch: the one that is down" "$out" " wgup:wg1=0"
assert_not_contains "gate watch: eth0 is no WireGuard interface" "$out" "wgup:eth0"
assert_contains "gate watch: what the watchdog says of it, its peers and how many answer" "$out" " wgs:wg0=1 wgp:wg0=3 wgf:wg0=2"
assert_contains "gate watch: a disk" "$(printf '%s' "$out" | grep -c ' disk:[^ ]*=[0-9]')" 1
assert_contains "gate watch: its size, what is used and what is free" "$(printf '%s' "$out" | grep -c ' dsize:[^ ]*=[0-9][0-9]* dused:[^ ]*=[0-9][0-9]* dfree:[^ ]*=[0-9]')" 1
assert_contains "gate watch: the time" "$(printf '%s' "$out" | grep -c '^ts=[0-9][0-9]* ')" 1
gate_ask "watch 0"
assert_contains "gate watch: not zero" "$out" "watch takes the seconds between two lines, 1 to 60"
gate_ask "watch 61"
assert_contains "gate watch: not above 60" "$out" "watch takes the seconds between two lines, 1 to 60"
gate_ask "watch 2x"
assert_contains "gate watch: a number" "$out" "watch takes the seconds between two lines, 1 to 60"
gate_ask "watch 2 /etc/shadow"
assert_contains "gate watch: nothing else" "$out" "watch takes the seconds between two lines and nothing else"
# The file systems: a root in memory counts, an image that is full by its
# making does not, and one mounted read-only is told as that
mkdir -p "$work/dfbin"
cat >"$work/dfbin/df" <<'DFEOF'
#!/bin/sh
cat <<'OUT'
Filesystem     1024-blocks    Used Available Capacity Mounted on
devtmpfs             10240       0     10240       0% /dev
tmpfs              4000000  400000   3600000      10% /
tmpfs               800000     100    799900       1% /run
/dev/sda1          1000000  990000     10000      99% /media/sda1
/dev/loop0          150000  150000         0     100% /.modloop
/dev/loop1           60000   60000         0     100% /snap/core/1
/dev/vg/data       9000000 4500000   4500000      50% /srv
OUT
DFEOF
chmod +x "$work/dfbin/df"
printf 'tmpfs / tmpfs rw,relatime 0 0\n/dev/sda1 /media/sda1 vfat ro,relatime,fmask=0022 0 0\n/dev/loop0 /.modloop squashfs ro,relatime 0 0\n/dev/loop1 /snap/core/1 squashfs ro,nodev 0 0\n/dev/vg/data /srv ext4 rw,errors=remount-ro 0 0\n' >"$groot/proc/mounts"
dout=$(PATH="$work/dfbin:$PATH" ROOT="$groot" HOST_WATCH_LINES=1 $AU_TEST_SHELL "$top/extras/gate/autoupgrade-host-watch" 1 2>&1)
assert_contains "watch: a root in memory is a disk" "$dout" " disk:/=10 dsize:/=4000000 "
assert_not_contains "watch: another tmpfs is none" "$dout" "disk:/run="
assert_not_contains "watch: the modloop is full by its making" "$dout" "modloop"
assert_not_contains "watch: a snap too" "$dout" "/snap/"
assert_contains "watch: the boot medium, read-only" "$dout" " disk:/media/sda1=99 dsize:/media/sda1=1000000 dused:/media/sda1=990000 dfree:/media/sda1=10000 dro:/media/sda1=1"
assert_contains "watch: a disk that is written to" "$dout" " disk:/srv=50 "
assert_not_contains "watch: errors=remount-ro is not read-only" "$dout" "dro:/srv"
assert_not_contains "watch: nor is the root" "$dout" "dro:/="
rm -f "$groot/proc/mounts"
# CPU and rates come from two readings: here the files stand still
assert_not_contains "watch: no CPU from one reading" "$out" " cpu="
# deploy.sh --watch NAME STEP: the same lines through the control center
gout=$(HOST_WATCH_LINES=1 gate_server --watch gw 1)
assert_contains "watch through the gate" "$gout" " up=5000 load1=0.42 mem=63 swap=25 "
assert_contains "watch through the gate: the request" "$(cat "$work/gate-ssh.log")" "watch 1"
gout=$(HOST_WATCH_LINES=1 gate_laptop --watch gw 1)
assert_contains "watch as root: the same script" "$gout" " up=5000 load1=0.42 mem=63 swap=25 "
assert_contains "watch: the step is a number" "$(gate_server --watch gw soon)" "the seconds between two lines are a number from 1 to 60"
assert_contains "watch: one host" "$(gate_server --watch)" "--watch takes one host"
# The peers of the WireGuard interfaces, as the watchdog last saw them:
# the gate serves "wg" without root, and passes on only what is well formed
gk1=$(printf 'A%.0s' $(seq 1 43))=
gk2=$(printf 'B%.0s' $(seq 1 43))=
{
    printf 'if\t%s\t51820\n' "$gk1"
    printf 'peer\t%s\t192.0.2.1:51820\t10.0.0.0/24,fd00::/64\t1796000000\t1000\t2000\t25\n' "$gk2"
    printf 'peer\t%s\t(none)\t(none)\t0\t0\t0\toff\n' "$gk1"
    # shellcheck disable=SC2016
    printf 'peer\t%s\t$(id)\t10.0.0.0/24\t0\t0\t0\toff\n' "$gk2"
    printf 'peer\tshort\t(none)\t(none)\t0\t0\t0\toff\n'
} >"$groot/run/autoupgrade-wg-watch/wg0.show"
gate_ask "wg"
assert_contains "gate wg: the time" "$(printf '%s' "$out" | grep -c '^at	[0-9][0-9]*$')" 1
assert_contains "gate wg: the interface" "$out" "if	wg0	"
assert_contains "gate wg: its key and port" "$out" "	$gk1	51820"
assert_contains "gate wg: a peer as wg shows it" "$out" "peer	wg0	$gk2	192.0.2.1:51820	10.0.0.0/24,fd00::/64	1796000000	1000	2000	25"
assert_contains "gate wg: one without an endpoint" "$out" "peer	wg0	$gk1	(none)	(none)	0	0	0	off"
assert_eq "gate wg: nothing that is not well formed" 2 "$(printf '%s\n' "$out" | grep -c '^peer')"
gate_ask "wg wg0"
assert_contains "gate wg: nothing else" "$out" "wg takes nothing else"
gout=$(gate_server --wg-peers gw)
assert_contains "wg peers through the gate" "$gout" "peer	wg0	$gk2	192.0.2.1:51820"
assert_contains "wg peers through the gate: the request" "$(tail -n 1 "$work/gate-ssh.log")" "wg"
assert_contains "wg peers as root: the same" "$(gate_laptop --wg-peers gw)" "peer	wg0	$gk2	192.0.2.1:51820"
assert_contains "wg peers: one host" "$(gate_server --wg-peers)" "--wg-peers takes one host"
rm -rf "$groot/proc/stat" "$groot/proc/uptime" "$groot/proc/loadavg" "$groot/proc/meminfo" "$groot/proc/net" "$groot/run/autoupgrade-wg-watch"

# Settings the gate does not take, asked for directly
# gate_install SETTINGS WORDS - an install with these settings and words
gate_install() {
    mkdir -p "$work/gin"
    cp "$gbuild" "$work/gin/build.tar"
    cp "$gbuild.sig" "$work/gin/build.tar.sig"
    printf '%s\n' "$1" >"$work/gin/settings"
    out=$( (cd "$work/gin" && tar -cf - build.tar build.tar.sig settings) | SSH_ORIGINAL_COMMAND="install $2" "$groot/usr/local/libexec/autoupgrade-gate" 2>&1)
    rc=$?
    gate_own
}
gate_install "setting BACKUP_PATHS /etc/shadow" ""
assert_rc "gate install root only setting exit" 64
assert_contains "gate install root only setting" "$out" "BACKUP_PATHS is set by a root deploy only"
gate_install "setting BACKUP_EXTRA /" ""
assert_contains "gate install: BACKUP_EXTRA is root only too" "$out" "BACKUP_EXTRA is set by a root deploy only"
gate_install "setting NO_SUCH_KEY 1" ""
assert_contains "gate install unknown setting" "$out" "NO_SUCH_KEY is not a setting of this build"
gate_install "setting lower 1" ""
assert_contains "gate install bad setting name" "$out" "not the name of a setting"
gate_install "weird MAIL_TO x" ""
assert_contains "gate install bad kind" "$out" "not a kind of setting"
gate_install "" "uninstall=1"
assert_contains "gate install no uninstall" "$out" "not a word of an install"
gate_install "" "run=dry-run,config=/tmp/x"
assert_contains "gate install bad run flag" "$out" "not a flag of a run"
gate_install "" "dom0=xd0:gzip"
assert_contains "gate install: a dom0 word that is not one" "$out" "dom0 takes NAME:FORMATS:HV"
gate_install "" "dom0=xd0:gzip:4.19.1-1:more"
assert_contains "gate install: a dom0 word with more" "$out" "dom0 takes NAME:FORMATS:HV"
gate_install "" "snapshot=tank/vm/x@autoupgrade-1+szfs;rm"
assert_contains "gate install: a snapshot word that is none" "$out" "a character no request has"
gate_install "" "snapshot="
assert_contains "gate install: a snapshot word without one" "$out" "snapshot takes NAME+HOST,NAME+HOST"
gate_install "" "sched=25:00"
assert_contains "gate install bad time" "$out" "sched takes HH:MM, on or off"
gate_install "" "sched=04:30"
assert_rc "gate install schedule exit" 0
assert_contains "gate install schedule" "$out" "scheduled daily at 04:30"
# A build that was changed after it was signed, one signed with another
# key, and an older one are refused before anything is unpacked
cp "$gbuild" "$work/gbuild.keep"
cp "$gbuild.sig" "$work/gbuild.sig.keep"
printf 'x' >>"$gbuild"
gout=$(gate_server --no-check gw)
assert_contains "gate changed build refused" "$gout" "gate: refused: the signature of the build does not verify"
assert_contains "gate changed build failed" "$gout" "==> gw: FAILED"
cp "$work/gbuild.keep" "$gbuild"
PATH="$work/gbin:$PATH" ssh-keygen -Y sign -f "$ghome/other_key" -n autoupgrade-build <"$gbuild" >"$gbuild.sig" 2>/dev/null
assert_contains "gate build of another key refused" "$(gate_server --no-check gw)" "gate: refused: the signature of the build does not verify"
cp "$work/gbuild.sig.keep" "$gbuild.sig"
printf 'version=9\nrev=x\nstamp=99999999999\n' >"$groot/etc/autoupgrade/gate-build"
assert_contains "gate older build refused" "$(gate_server --no-check gw)" "gate: refused: the build is older than the one this host has"
rm -f "$groot/etc/autoupgrade/gate-build"
mv "$groot/etc/autoupgrade/allowed_signers" "$groot/etc/autoupgrade/allowed_signers.keep"
assert_contains "gate without a signing key refused" "$(gate_server --no-check gw)" "this host accepts no build through the gate"
mv "$groot/etc/autoupgrade/allowed_signers.keep" "$groot/etc/autoupgrade/allowed_signers"
gate_ask "install"
assert_contains "gate install without a build" "$out" "not a build for the gate"
# Removing autoupgrade as root takes the gate along
gout=$(gate_laptop --no-check --uninstall root@10.0.0.7)
assert_contains "gate removed with autoupgrade" "$gout" "gate: removed (the user autoupgrade, its key, its rule)"
gleft=""

for gf in usr/local/libexec/autoupgrade-gate usr/local/libexec/autoupgrade-gate-root usr/local/libexec/autoupgrade-host-info \
    usr/local/libexec/autoupgrade-host-watch \
    etc/autoupgrade/gate etc/sudoers.d/autoupgrade-gate etc/autoupgrade/allowed_signers etc/autoupgrade/gate-user \
    etc/autoupgrade/xen-dom0; do

    if [ -e "$groot/$gf" ]; then
        gleft="$gleft $gf"
    fi
done

assert_eq "gate removed files" "" "$gleft"

# --export: the overview as data, for the web control center. The tree,
# each host's cells with their colours as numbers, its notes with theirs,
# what the host said, and the lines of the hosts file
mkdir -p "$work/ex"
printf 'dom0 root@10.0.0.1 group=rack\nweb root@10.0.0.2 on=dom0 port=2222\ndb root@10.0.0.3\n' >"$work/ex/hosts.conf"
ex_now=$(date +%s)
{
    printf 'dom0\t2026-12-01 10:00 UTC\tok\t%s\tAlpine Linux 3.24.1\tdaily 03:15 UTC\tnext=%s run=%s:OK boot=%s gate=autoupgrade pending=1\n' \
        "$(cat "$top/VERSION") ($(git -C "$top" rev-parse --short HEAD 2>/dev/null || echo nogit))" "$((ex_now + 3600))" "$((ex_now - 7200))" "$((ex_now - 90000))"
    printf 'web\t2026-12-01 10:00 UTC\tok\t0.1.0 (0000000)\tDebian GNU/Linux 13\tdaily 03:20 UTC\tnext=%s run=%s:FAILED gate=-\n' "$((ex_now + 3900))" "$((ex_now - 7000))"
} >"$work/ex/status"
ex() {
    DEPLOY_HOSTS="$work/ex/hosts.conf" DEPLOY_STATUS="$work/ex/status" DEPLOY_CONF="$work/ex/deploy.conf" \
        XDG_STATE_HOME="$work/ex/state" DEPLOY_BACKUPS="$work/ex/store" EOL_CHECK=no \
        $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
eout=$(ex --export)
assert_contains "export meta" "$eout" "meta	access	root"
assert_contains "export runs directory" "$eout" "meta	runs_dir	$work/ex/state/autoupgrade/runs"
assert_contains "export names its fields" "$eout" "fields	key	kind	depth	name	path	sub	state	os	ossev	ver	vsev	next"
assert_eq "export the tree" "group:rack group 0|dom0 host 1|web host 2|db host 0" \
    "$(printf '%s\n' "$eout" | awk -F '\t' '$1 == "row" { print $2, $3, $4 }' | paste -s -d '|')"
assert_eq "export a host's path" "group:rack dom0" "$(printf '%s\n' "$eout" | awk -F '\t' '$1 == "row" && $2 == "web" { print $6 }')"
assert_eq "export next run and last run" "$((ex_now + 3600)) $((ex_now - 7200)) ok 0" \
    "$(printf '%s\n' "$eout" | awk -F '\t' '$1 == "row" && $2 == "dom0" { print $13, $17, $18, $19 }')"
assert_eq "export severity and notes" "2|1:older version || 2:last run failed" \
    "$(printf '%s\n' "$eout" | awk -F '\t' '$1 == "row" && $2 == "web" { print $25 "|" $26 }' | sed 's/ || 1:runs within.*//')"
assert_contains "export what the host said" "$(printf '%s\n' "$eout" | awk -F '\t' '$1 == "row" && $2 == "dom0" { print $27 }')" "gate=autoupgrade pending=1"
assert_contains "export a host never asked" "$eout" "1:never asked"
assert_contains "export the hosts file" "$eout" "hostline	web root@10.0.0.2 on=dom0 port=2222"
assert_not_contains "export without colours of a terminal" "$eout" "$(printf '\033')"
# The restricted way in of each host: ok after a test that worked, yes
# when it is there and not tried, no when the host says it has none, ?
# when it said nothing; the overview has it as GATE where the gate is
# used
mkdir -p "$work/ex/state/autoupgrade"
printf 'dom0\t%s\tok\n' "$ex_now" >"$work/ex/state/autoupgrade/gate-tests"
eout=$(ex --export)
assert_eq "export the gate of each host" "dom0 ok -1|web no 1|db ? 0" \
    "$(printf '%s\n' "$eout" | awk -F '\t' '$1 == "row" && $3 == "host" { print $2, $(NF - 4), $(NF - 3) }' | paste -s -d '|')"
: >"$work/ex/state/autoupgrade/gate-tests"
assert_contains "export a gate not tried" "$(ex --export | awk -F '\t' '$1 == "row" && $2 == "dom0" { print $(NF - 4) }')" "yes"
printf 'dom0\t%s\tfail\n' "$ex_now" >"$work/ex/state/autoupgrade/gate-tests"
assert_eq "export a gate that failed its test" "fail 2" "$(ex --export | awk -F '\t' '$1 == "row" && $2 == "dom0" { print $(NF - 4), $(NF - 3) }')"
rm -f "$work/ex/state/autoupgrade/gate-tests"
# The keys hosts are known by. --host-key-scan: what a host shows now
# (ssh-keyscan) and whether it is known here; --host-key-trust: a key
# compared elsewhere, by its fingerprint, into known_hosts under the name
# ssh looks it up by; never one that replaces a known key. --host-keys: a
# text per host for --activate on a control center, with the key known
# here, which --activate keeps under the same name
mkdir -p "$work/kh/bin" "$work/kh/home" "$work/kh/home2"
cat >"$work/kh/bin/ssh-keyscan" <<'STUB'
#!/bin/sh
# Stand-in: the key in $KH_SHOWN for the address (the last argument)
for a; do :; done
port=22
prev=""

for o; do
    if [ "$prev" = -p ]; then
        port=$o
    fi

    prev=$o
done

at=$a

# An address that does not answer
if grep -qxF "$a" "$KH_SHOWN.down" 2>/dev/null; then
    exit 0
fi

if [ "$port" != 22 ]; then
    at="[$a]:$port"
fi

printf '# %s SSH-2.0-OpenSSH\n' "$at"
printf '%s ssh-ed25519 %s\n' "$at" "$(cat "$KH_SHOWN")"
STUB
chmod +x "$work/kh/bin/ssh-keyscan"
kh_a="AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
kh_b="AAAAC3NzaC1lZDI1NTE5AAAAIBkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJlOMqq"
printf '%s' "$kh_a" >"$work/kh/shown"
{
    printf 'kh1 root@10.9.0.1\n'
    printf 'kh2 root@10.9.0.2 port=2222\n'
    printf 'kh3 root@10.9.0.3 alt=root@10.9.1.3\n'
    printf 'kh4 root@10.9.0.4 via=root@10.9.9.9\n'
} >"$work/kh/hosts.conf"
hk() {
    PATH="$work/kh/bin:$PATH" HOME="${KH_HOME:-$work/kh/home}" KH_SHOWN="$work/kh/shown" DEPLOY_HOSTS="${KH_HOSTS:-$work/kh/hosts.conf}" \
        DEPLOY_STATUS="$work/kh/status" DEPLOY_CONF="$work/kh/deploy.conf" XDG_STATE_HOME="$work/kh/state" EOL_CHECK=no \
        DEPLOY_KEYS_REFRESH="${KH_REFRESH:-no}" \
        SSH="$AU_FIXTURES/bin/tools/fakessh" $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
hout=$(hk --host-key-scan kh1)
kh_fp=$(printf '%s\n' "$hout" | awk -F '\t' '$1 == "key" && $4 == "scan" { print $3 }')
assert_contains "host key scan, not known" "$hout" "as	10.9.0.1
state	unknown
address	10.9.0.1
port	22
key	ssh-ed25519	SHA256:"
assert_eq "host key fingerprint form" yes "$(printf '%s' "$kh_fp" | grep -Eq '^SHA256:[A-Za-z0-9+/]{43}$' && echo yes || echo "no: $kh_fp")"

if command -v ssh-keygen >/dev/null 2>&1; then
    assert_eq "host key fingerprint as ssh-keygen has it" "$(printf 'ssh-ed25519 %s\n' "$kh_a" | ssh-keygen -lf - | awk '{ print $2 }')" "$kh_fp"
fi

assert_contains "host key trust, another fingerprint" "$(hk --host-key-trust kh1 "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")" "does not show a key with the fingerprint"
assert_contains "host key trust, no fingerprint" "$(hk --host-key-trust kh1 nothing)" "the fingerprint is SHA256:"
# A host not reached for want of its key is asked again by itself, in the
# background, so that the overview does not keep the old answer
printf 'kh1\t2026-12-05 02:08\tunreachable\t-\t-\t-\t-\thost key not known yet: accept it\n' >"$work/kh/status"
hout=$(KH_REFRESH=yes hk --host-key-trust kh1 "$kh_fp")
assert_contains "host key trusted" "$hout" "kh1: its key $kh_fp is trusted here now, kept under 10.9.0.1"
assert_contains "host key trusted: asked again" "$hout" "asked again now, in the background (run "
assert_contains "host key trusted: the run" "$(cat "$work/kh/state"/autoupgrade/runs/*.cmd 2>/dev/null)" "--refresh kh1"
# Over before what comes next
for _ in $(seq 1 60); do
    if ls "$work/kh/state"/autoupgrade/runs/*.rc >/dev/null 2>&1; then
        break
    fi

    sleep 0.5
done
assert_eq "host key in known_hosts" "10.9.0.1 ssh-ed25519 $kh_a" "$(cat "$work/kh/home/.ssh/known_hosts")"
assert_contains "host key known then" "$(hk --host-key-scan kh1)" "state	known"
assert_contains "host key trusted twice" "$(hk --host-key-trust kh1 "$kh_fp")" "its key is known here already"
printf '%s' "$kh_b" >"$work/kh/shown"
hout=$(hk --host-key-scan kh1)
assert_contains "host key changed" "$hout" "state	changed"
assert_eq "host key changed shows both" "scan known" "$(printf '%s\n' "$hout" | awk -F '\t' '$1 == "key" { print $4 }' | paste -s -d ' ')"
hout=$(hk --host-key-trust kh1 "$(printf '%s\n' "$hout" | awk -F '\t' '$1 == "key" && $4 == "scan" { print $3 }')")
assert_contains "host key changed not taken" "$hout" "shows another key than the one known here for 10.9.0.1: not taken"
assert_eq "host key known_hosts untouched" 1 "$(wc -l <"$work/kh/home/.ssh/known_hosts" | tr -d ' ')"
printf '%s' "$kh_a" >"$work/kh/shown"
hk --host-key-trust kh2 "$kh_fp" >/dev/null
hk --host-key-trust kh3 "$kh_fp" >/dev/null
assert_eq "host key names: a port, two routes" "[10.9.0.2]:2222|kh3" "$(sed -n '2,$p' "$work/kh/home/.ssh/known_hosts" | cut -d ' ' -f 1 | paste -s -d '|')"
# Behind a jump host: through its forward, when it opens
assert_contains "host key behind a jump host" "$(hk --host-key-scan kh4)" "as	kh4
state	unknown
address	10.9.0.4"
assert_contains "host key behind a jump host that does not forward" "$(FAKESSH_FAIL_N=1 hk --host-key-scan kh4)" \
    "kh4 (10.9.0.4 via 10.9.9.9 port 22) shows no host key"
hout=$(hk --host-keys)
assert_contains "host keys: a text per host" "$hout" "au-host v=1 name=kh1 addr=10.9.0.1 port=22 user=autoupgrade hostkey=ssh-ed25519:$kh_a sum="
assert_contains "host keys: with a port" "$hout" "name=kh2 addr=10.9.0.2 port=2222 "
assert_contains "host keys: kept under the name" "$hout" "name=kh3 addr=10.9.0.3 port=22 user=autoupgrade hostkey=ssh-ed25519:$kh_a as=kh3 sum="
assert_contains "host keys: none known" "$hout" "# kh4: no host key for kh4 in known_hosts here"
assert_contains "host keys: what to do with them" "$hout" "--activate - (paste, then Ctrl-D), or Add hosts in the web page"
# On the control center: the same names, the lines of its hosts file kept
cp "$work/kh/hosts.conf" "$work/kh/hosts2.conf"
hout=$(printf '%s\n' "$hout" | KH_HOME="$work/kh/home2" KH_HOSTS="$work/kh/hosts2.conf" hk --activate -)
assert_contains "host keys taken on a control center" "$hout" "kh3 is in $work/kh/hosts2.conf already: its line stays"
assert_eq "host keys under the same names there" "10.9.0.1|[10.9.0.2]:2222|kh3" "$(cut -d ' ' -f 1 "$work/kh/home2/.ssh/known_hosts" | paste -s -d '|')"
assert_eq "host keys there: the hosts file as it was" "$(cat "$work/kh/hosts.conf")" "$(cat "$work/kh/hosts2.conf")"
# --host-key-check: every host at once, for the page; --host-key-trust -
# takes pairs from standard input, never a changed key
mkdir -p "$work/kh/home4"
hout=$(KH_HOME="$work/kh/home4" hk --host-key-check)
assert_eq "host key check: all of them" "host kh1 unknown 10.9.0.1|key kh1 ssh-ed25519 $kh_fp scan|host kh2 unknown [10.9.0.2]:2222" \
    "$(printf '%s\n' "$hout" | sed -n '1,3p' | tr '\t' ' ' | sed 's/ *$//' | paste -s -d '|')"
assert_contains "host key check: behind a jump host" "$hout" "host	kh4	unknown	kh4"
hout=$(printf 'kh1 %s\nkh3 %s\nkh2 SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n' "$kh_fp" "$kh_fp" | KH_HOME="$work/kh/home4" hk --host-key-trust -; echo "rc=$?")
assert_contains "host keys trusted from a list" "$hout" "kh3: its key $kh_fp is trusted here now"
assert_contains "host keys from a list: a wrong one fails" "$hout" "kh2 does not show a key with the fingerprint"
assert_contains "host keys from a list: exit" "$hout" "rc=1"
assert_eq "host keys from a list in known_hosts" "10.9.0.1|kh3" "$(cut -d ' ' -f 1 "$work/kh/home4/.ssh/known_hosts" | paste -s -d '|')"
printf '%s' "$kh_b" >"$work/kh/shown"
assert_contains "host key check: changed" "$(KH_HOME="$work/kh/home4" hk --host-key-check kh1)" "host	kh1	changed	10.9.0.1"
assert_contains "host keys from a list: not a changed one" "$(printf 'kh1 %s\n' "$(KH_HOME="$work/kh/home4" hk --host-key-scan kh1 | awk -F '\t' '$1 == "key" && $4 == "scan" { print $3 }')" | KH_HOME="$work/kh/home4" hk --host-key-trust -)" "shows another key than the one known here"
printf '%s' "$kh_a" >"$work/kh/shown"
# The alt= address when the usual one does not answer
printf '10.9.0.5\n' >"$work/kh/shown.down"
printf 'kh5 root@10.9.0.5 alt=10.9.1.5\nkh6 root@10.9.0.6\n' >"$work/kh/hosts5.conf"
hout=$(KH_HOSTS="$work/kh/hosts5.conf" hk --host-key-scan kh5)
assert_contains "host key from the alt address" "$hout" "as	kh5
state	unknown
address	10.9.1.5"
printf '10.9.0.6\n' >"$work/kh/shown.down"
assert_contains "host key: no answer" "$(KH_HOSTS="$work/kh/hosts5.conf" hk --host-key-scan kh6)" "kh6 (10.9.0.6 port 22) shows no host key"
rm -f "$work/kh/shown.down"
# A host new there gets a line of its own (no alt=): its key under the
# address that line makes ssh use, and under the name of the text too
mkdir -p "$work/kh/home3"
hk --host-keys kh3 2>/dev/null | KH_HOME="$work/kh/home3" KH_HOSTS="$work/kh/hosts3.conf" hk --activate - >/dev/null
# A host key alone as a text: the scan ends with it, as a command for the
# terminal of a control center and as the text for its page; --activate
# takes it, and never next to another key for the name
hk --host-key-trust 10.9.9.9 "$kh_fp" >/dev/null
hout=$(hk --host-key-scan 10.9.9.9)
ktext=$(printf '%s\n' "$hout" | grep '^au-key v=1 ')
assert_contains "host key scan: a known key to pass on" "$hout" "To trust this key (ssh-ed25519 $kh_fp, the one known here) on a control center"
assert_eq "host key scan: its text" "au-key v=1 as=10.9.9.9 hostkey=ssh-ed25519:$kh_a sum=" "$(printf '%s' "$ktext" | sed 's/sum=[0-9]*$/sum=/')"
assert_contains "host key scan: the command with it" "$hout" "autoupgrade-deploy --activate '$ktext'"
assert_contains "host key scan: a key not known here" "$(KH_HOME="$work/kh/home6" hk --host-key-scan 10.9.9.9)" "is not known here either: compare it before you pass it on"
mkdir -p "$work/kh/home6"
assert_contains "host key text taken" "$(KH_HOME="$work/kh/home6" hk --activate "junk $ktext more")" "the key of 10.9.9.9 (ssh-ed25519 $kh_fp) is trusted here now"
assert_eq "host key text in known_hosts" "10.9.9.9 ssh-ed25519 $kh_a" "$(cat "$work/kh/home6/.ssh/known_hosts")"
assert_contains "host key text twice" "$(printf '%s\n' "$ktext" | KH_HOME="$work/kh/home6" hk --activate -)" "is known here already"
assert_contains "host key text damaged" "$(KH_HOME="$work/kh/home6" hk --activate "$(printf '%s' "$ktext" | sed 's/as=10.9.9.9/as=10.9.9.8/')")" "is damaged"
ktext2="au-key v=1 as=10.9.9.9 hostkey=ssh-ed25519:$kh_b"
ktext2="$ktext2 sum=$(printf '%s' "$ktext2" | cksum | cut -d ' ' -f 1)"
assert_contains "host key text: another key is known" "$(KH_HOME="$work/kh/home6" hk --activate "$ktext2")" "another ssh-ed25519 key is known here for 10.9.9.9: not taken"
assert_eq "host key text: known_hosts as it was" 1 "$(wc -l <"$work/kh/home6/.ssh/known_hosts" | tr -d ' ')"
assert_contains "host keys: the router's too" "$(hk --host-keys 2>/dev/null)" "$ktext"
printf '%s' "$kh_b" >"$work/kh/shown"
assert_contains "host key scan: changed, nothing to pass on" "$(hk --host-key-scan 10.9.9.9)" "nothing to pass on before that is cleared up"
printf '%s' "$kh_a" >"$work/kh/shown"
assert_eq "host key of a new host under its address there" "10.9.0.3|kh3" "$(cut -d ' ' -f 1 "$work/kh/home3/.ssh/known_hosts" | paste -s -d '|')"

# --bg: a run in the background as the overview starts them; its ID is
# printed, its files are in the runs directory, and the list is kept
eid=$(ex --bg --export)
assert_eq "bg prints the run's id" yes "$(printf '%s' "$eid" | grep -Eq '^[0-9]{8}-[0-9]{6}-[0-9]+$' && echo yes || echo "no: $eid")"
ex_n=0

while [ ! -f "$work/ex/state/autoupgrade/runs/$eid.rc" ] && [ "$ex_n" -lt 50 ]; do
    sleep 0.2
    ex_n=$((ex_n + 1))
done

assert_eq "bg run ended well" 0 "$(cat "$work/ex/state/autoupgrade/runs/$eid.rc" 2>/dev/null)"
assert_contains "bg run command kept" "$(cat "$work/ex/state/autoupgrade/runs/$eid.cmd" 2>/dev/null)" "--export"
assert_contains "bg run log" "$(cat "$work/ex/state/autoupgrade/runs/$eid.log" 2>/dev/null)" "hostline"
assert_contains "bg needs something to run" "$(ex --bg)" "--bg needs what to run"

# --- The WireGuard watchdog (extras/wg-watch) ---------------------------
# Stand-ins: wg answers from files and notes what it is told, and so do
# the ways to restart an interface and autoupgrade --event
ww="$work/wgw"
mkdir -p "$ww/bin" "$ww/root/etc/autoupgrade" "$ww/root/etc/wireguard" "$ww/root/usr/local/sbin" "$ww/run"
cat >"$ww/bin/wg" <<STUB
#!/bin/sh
case "\$1 \$2 \${3:-}" in
"show interfaces ") cat "$ww/interfaces" ;;
"show "*" dump") cat "$ww/\$2.dump" ;;
"show "*" listen-port") cat "$ww/port" ;;
"set "*" listen-port")
    echo "wg \$*" >>"$ww/log"
    # 0: the kernel picks one
    if [ "\$4" = 0 ]; then echo 40000; else echo "\$4"; fi >"$ww/port"
    ;;
esac
STUB
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "wg-quick $*" >>"%s/log"\n' "$ww" >"$ww/bin/wg-quick"
# shellcheck disable=SC2016
printf '#!/bin/sh\nshift 3\necho "syslog: $*" >>"%s/log"\n' "$ww" >"$ww/bin/logger"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "event: $2" >>"%s/log"\n' "$ww" >"$ww/root/usr/local/sbin/autoupgrade"
chmod +x "$ww/bin/wg" "$ww/bin/wg-quick" "$ww/bin/logger" "$ww/root/usr/local/sbin/autoupgrade"
echo wg0 >"$ww/interfaces"
: >"$ww/root/etc/wireguard/wg0.conf"
# wg_dump HANDSHAKE RX TX KEEPALIVE [ENDPOINT] - the one peer of wg0
wg_dump() {
    printf 'priv\tpub\t51820\toff\npeerA\t(none)\t%s\t10.0.0.0/24\t%s\t%s\t%s\t%s\n' "${5:-192.0.2.1:51820}" "$1" "$2" "$3" "$4" >"$ww/wg0.dump"
}
# wg_look NOW - one run of the watchdog at that time
wg_look() {
    PATH="$ww/bin:$PATH" ROOT="$ww/root" WG_WATCH_RUN="$ww/run" WG_WATCH_NOW="$1" $AU_TEST_SHELL "$top/extras/wg-watch/wg-watch" >/dev/null 2>&1
    sleep 0.1
}
wg_state() {
    sed -n "s/^$1=//p" "$ww/run/wg0.state" 2>/dev/null | tail -n 1
}
wg_reset() {
    rm -f "$ww/run/"* "$ww/log"
    : >"$ww/log"
    printf 'interfaces=\nstale=180\naction=%s\nnotify=%s\n' "${1:-both}" "${2:-failed}" >"$ww/root/etc/autoupgrade/wg-watch"
}
# A quiet tunnel without a keepalive: an old handshake alone is nothing
wg_reset
wg_dump 1000 500 600 off
wg_look 5000
wg_look 5060
assert_eq "wg-watch: a quiet tunnel is left alone" 0 "$(grep -c '^wg set\|^wg-quick' "$ww/log")"
assert_eq "wg-watch: a quiet tunnel is ok" ok "$(wg_state status)"
assert_eq "wg-watch: a peer with an endpoint and no keepalive is counted" 1 "$(wg_state nokeep)"
assert_eq "wg-watch: and said once a day" 1 "$(grep -c 'syslog: wg0: 1 peer(s) with an endpoint have no keepalive' "$ww/log")"
: >"$ww/log"
# Without a keepalive: sent grew, received did not, the handshake is old
wg_dump 1000 500 900 off
wg_look 5120
assert_contains "wg-watch: sent without an answer is stuck" "$(cat "$ww/log")" "wg set wg0 listen-port 0"
assert_contains "wg-watch: says what it did" "$(cat "$ww/log")" "syslog: wg0: no handshake for 1h 08m: a new source port (step 1)"
# Named interfaces only: what it kept of one left out (the one of the
# office) goes, so nothing is said of it any more
wg_reset
printf 'status=failed\n' >"$ww/run/wg9.state"
: >"$ww/run/wg9.show"
sed -i 's/^interfaces=$/interfaces=wg0/' "$ww/root/etc/autoupgrade/wg-watch"
wg_dump 4900 500 600 25
wg_look 5000
assert_eq "wg-watch: one left out is forgotten" "no yes" "$([ -e "$ww/run/wg9.state" ] || [ -e "$ww/run/wg9.show" ] && echo yes || echo no) $([ -e "$ww/run/wg0.state" ] && echo yes || echo no)"
# With a keepalive an old handshake is enough; a fresh one is fine
wg_reset
wg_dump 4900 500 600 25
wg_look 5000
assert_eq "wg-watch: a fresh handshake, nothing done" "" "$(cat "$ww/log")"
assert_eq "wg-watch: the peers and how many answer are kept for the live view" "1 1" "$(wg_state peers) $(wg_state fresh)"
assert_eq "wg-watch: what wg shows, for the control center, without the private key" "if	pub	51820|peer	peerA	192.0.2.1:51820	10.0.0.0/24	4900	500	600	25" \
    "$(paste -s -d '|' "$ww/run/wg0.show")"
assert_eq "wg-watch: readable without root" 644 "$(stat -c %a "$ww/run/wg0.show")"
assert_eq "wg-watch: with a keepalive none is counted" "" "$(wg_state nokeep)"
wg_dump 4000 500 600 25
wg_look 5000
assert_contains "wg-watch: step 1 is a new source port" "$(cat "$ww/log")" "wg set wg0 listen-port 0"
assert_eq "wg-watch: stuck" "stuck 1" "$(wg_state status) $(wg_state tries)"
wg_look 5030
assert_eq "wg-watch: not twice within the minute" 1 "$(grep -c 'wg set' "$ww/log")"
# A minute later still nothing: down and up by what manages it
wg_look 5060
assert_contains "wg-watch: step 2 is a restart" "$(cat "$ww/log")" "wg-quick down wg0"
assert_contains "wg-watch: step 2 brings it up again" "$(cat "$ww/log")" "wg-quick up wg0"
assert_contains "wg-watch: step 2 says so" "$(cat "$ww/log")" "a restart (wg-quick) (step 2)"
# The handshake comes: it is back, counted, and not told (notify=failed)
wg_dump 5100 10 20 25
wg_look 5120
assert_contains "wg-watch: back" "$(cat "$ww/log")" "syslog: wg0 is back after"
assert_eq "wg-watch: back, counted" "ok 0 1 5120" "$(wg_state status) $(wg_state tries) $(wg_state count) $(wg_state last)"
assert_eq "wg-watch: the newest handshake is kept for the live view" 5100 "$(wg_state hs)"
assert_eq "wg-watch: back is not told with notify=failed" 0 "$(grep -c '^event:' "$ww/log")"
# It does not come: after the second step it says once that it failed, and
# goes on at longer and longer intervals
wg_reset
wg_dump 4000 500 600 25
wg_look 5000
wg_look 5060
: >"$ww/log"
wg_look 5120
assert_eq "wg-watch: five minutes to the third step" "" "$(cat "$ww/log")"
wg_look 5400
assert_contains "wg-watch: step 3" "$(cat "$ww/log")" "(step 3)"
assert_contains "wg-watch: failed, told" "$(cat "$ww/log")" "event: WireGuard: wg0 has no handshake for"
assert_eq "wg-watch: failed" "failed 1" "$(wg_state status) $(wg_state failed)"
: >"$ww/log"
wg_look 5460
wg_look 5900
assert_eq "wg-watch: ten minutes to the next step" "" "$(cat "$ww/log")"
wg_look 6010
assert_contains "wg-watch: step 4" "$(cat "$ww/log")" "(step 4)"
assert_eq "wg-watch: failed is told once" 0 "$(grep -c '^event:' "$ww/log")"
# notify=always tells when it is back; rebind never restarts, restart
# never changes the port
wg_reset rebind always
wg_dump 4000 500 600 25
wg_look 5000
wg_look 5060
assert_eq "wg-watch: rebind only" "2 0" "$(grep -c '^wg set' "$ww/log") $(grep -c '^wg-quick' "$ww/log")"
wg_dump 5100 510 620 25
wg_look 5120
assert_contains "wg-watch: back is told with notify=always" "$(cat "$ww/log")" "event: WireGuard: wg0 is back after"
wg_reset restart
wg_dump 4000 500 600 25
wg_look 5000
assert_eq "wg-watch: restart only" "0 2" "$(grep -c '^wg set' "$ww/log") $(grep -c '^wg-quick' "$ww/log")"
# A peer without an endpoint is for the other side to start
wg_reset
wg_dump 1000 500 600 25 "(none)"
wg_look 5000
assert_eq "wg-watch: a peer without an endpoint is never stuck" "" "$(cat "$ww/log")"
# One stuck peer among working ones: only said, nothing cut off
wg_reset
printf 'priv\tpub\t51820\toff\npeerA\t(none)\t192.0.2.1:51820\t10.0.0.0/24\t4000\t500\t600\t25\npeerB\t(none)\t(none)\t10.0.1.0/24\t4950\t5\t6\toff\n' >"$ww/wg0.dump"
wg_look 5000
assert_contains "wg-watch: a working peer is not cut off" "$(cat "$ww/log")" "1 peer(s) without a handshake for 16m, others work: left alone"
assert_eq "wg-watch: a working peer, nothing done" "0 partly" "$(grep -c '^wg set\|^wg-quick' "$ww/log") $(wg_state status)"

# A port of its own comes back when the new one did not help, also when
# nothing is sent any more and no further step comes
printf '[Interface]\nPrivateKey = x\nListenPort = 51820\n[Peer]\nPublicKey = y\nEndpoint = vpn.example.net:51820\n' >"$ww/root/etc/wireguard/wg0.conf"
echo 51820 >"$ww/port"
wg_reset
wg_dump 4000 500 600 off
wg_look 4900
wg_dump 4000 500 900 off
wg_look 4960
assert_contains "wg-watch: its own port, step 1 is a new one" "$(cat "$ww/log")" "wg set wg0 listen-port 0"
assert_eq "wg-watch: its own port, on another one" 40000 "$(cat "$ww/port")"
: >"$ww/log"
wg_look 5020
assert_contains "wg-watch: its own port comes back, with nothing sent" "$(cat "$ww/log")" "wg set wg0 listen-port 51820"
assert_contains "wg-watch: and says so" "$(cat "$ww/log")" "syslog: wg0: back on its own port 51820 (it was on 40000"
: >"$ww/log"
wg_look 5080
assert_eq "wg-watch: its own port, only once" "" "$(cat "$ww/log")"
wg_reset
wg_dump 4000 500 600 25
wg_look 5000
wg_dump 5030 700 900 25
wg_look 5060
assert_eq "wg-watch: a new port that helps stays" 40000 "$(cat "$ww/port")"

# A server: a port, and no peer with an endpoint in its settings. wg knows
# where the client came from last, which is no endpoint of ours
printf '[Interface]\nListenPort=51820 # ours\n[Peer]\nPublicKey = y\n#Endpoint = old.example.net:1\n' >"$ww/root/etc/wireguard/wg0.conf"
echo 51820 >"$ww/port"
wg_reset
wg_dump 4000 500 600 25
wg_look 5000
wg_dump 4000 500 900 off
wg_look 5060
assert_eq "wg-watch: a server without clients is left alone" "" "$(cat "$ww/log")"
assert_eq "wg-watch: a server without clients is ok" ok "$(wg_state status)"
echo 40000 >"$ww/port"
wg_look 5120
assert_eq "wg-watch: a server left on another port gets its own back" 51820 "$(cat "$ww/port")"

# The same from the files of systemd-networkd and NetworkManager, and uci
mv "$ww/root/etc/wireguard/wg0.conf" "$ww/wg0.conf.kept"
wg_settings() {
    (
        ROOT=$ww/root
        PATH="$ww/uci:$PATH"
        eval "$(sed -n '/^settings_of() {/,/^}/p' "$top/extras/wg-watch/wg-watch")"
        settings_of "$1"
    )
}
assert_eq "wg-watch: settings that are nowhere" "" "$(wg_settings wg0)"
mkdir -p "$ww/root/etc/systemd/network" "$ww/root/etc/NetworkManager/system-connections" "$ww/uci"
printf '[NetDev]\nName=wg0\nKind=wireguard\n[WireGuard]\nListenPort=1111\n[WireGuardPeer]\nEndpoint=a:1\n' >"$ww/root/etc/systemd/network/a.netdev"
printf '[connection]\nid=home\ninterface-name=wg1\n[wireguard]\nlisten-port=2222\n[wireguard-peer.abc=]\nallowed-ips=0.0.0.0/0;\n' >"$ww/root/etc/NetworkManager/system-connections/home.nmconnection"
assert_eq "wg-watch: settings of systemd-networkd" "1111 1" "$(wg_settings wg0)"
assert_eq "wg-watch: settings of NetworkManager" "2222 0" "$(wg_settings wg1)"
cat >"$ww/uci/uci" <<'STUB'
#!/bin/sh
case "$*" in
"-q get network.wg0.proto" | "-q get network.wg1.proto") echo wireguard ;;
"-q show network")
    cat <<'NET'
network.wg0=interface
network.wg0.proto='wireguard'
network.wg0.listen_port='3333'
network.@wireguard_wg0[0]=wireguard_wg0
network.@wireguard_wg0[0].endpoint_host='a.example.net'
network.@wireguard_wg0[1]=wireguard_wg0
network.@wireguard_wg0[1].endpoint_host='b.example.net'
network.@wireguard_wg0[1].disabled='1'
network.wg1.proto='wireguard'
network.wg1.listen_port='4444'
network.laptop=wireguard_wg1
network.laptop.persistent_keepalive='25'
NET
    ;;
*) exit 1 ;;
esac
STUB
chmod +x "$ww/uci/uci"
assert_eq "wg-watch: settings of OpenWrt" "3333 1|4444 0" "$(wg_settings wg0)|$(wg_settings wg1)"
# On a router ifup of netifd does the restart, and what is kept is in
# /var/run when there is no /run
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "ifup $*" >>"%s/log"\n' "$ww" >"$ww/uci/ifup"
chmod +x "$ww/uci/ifup"
wg_reset restart
wg_dump 4000 500 600 25
PATH="$ww/uci:$ww/bin:$PATH" ROOT="$ww/root" WG_WATCH_NOW=5000 $AU_TEST_SHELL "$top/extras/wg-watch/wg-watch" >/dev/null 2>&1
assert_contains "wg-watch: a restart on OpenWrt" "$(cat "$ww/log")" "ifup wg0"
assert_contains "wg-watch: a restart on OpenWrt, said" "$(cat "$ww/log")" "a restart (netifd) (step 1)"
assert_eq "wg-watch: no /run, so /var/run" "no yes" "$([ -e "$ww/root/run" ] && echo yes || echo no) $([ -f "$ww/root/var/run/autoupgrade-wg-watch/wg0.state" ] && echo yes || echo no)"
rm -rf "$ww/root/etc/systemd" "$ww/root/etc/NetworkManager"
: >"$ww/root/etc/wireguard/wg0.conf"
# The setup: installed, renewed and taken away as the settings say
wsr="$work/wgsetup"
mkdir -p "$wsr/etc/autoupgrade"
wg_setup() {
    ROOT="$wsr" INIT="${WG_INIT:-openrc}" $AU_TEST_SHELL "$top/tools/wg-watch-setup.sh" "$@" "$top/extras/wg-watch" 2>&1
}
printf 'MAIL_TO=""\n' >"$wsr/etc/autoupgrade/autoupgrade.conf"
assert_eq "wg setup: off and nothing there says nothing" "" "$(wg_setup)"
printf 'WG_WATCH="yes"\nWG_WATCH_INTERFACES="wg0 wg1"\nWG_WATCH_ACTION="restart"\n' >"$wsr/etc/autoupgrade/autoupgrade.conf"
wout=$(wg_setup)
assert_contains "wg setup: on" "$wout" "[ok]   on for wg0,wg1, every minute (root's crontab): no handshake for 180 s while something is sent gets a restart of the interface"
assert_eq "wg setup: the watchdog" yes "$([ -x "$wsr/usr/local/libexec/autoupgrade-wg-watch" ] && echo yes || echo no)"
assert_eq "wg setup: its settings" "interfaces=wg0,wg1|stale=180|action=restart|notify=failed" "$(paste -s -d '|' "$wsr/etc/autoupgrade/wg-watch")"
wg_setup >/dev/null
assert_eq "wg setup: one line in the crontab, also after a second run" 1 "$(grep -c 'autoupgrade-wg-watch' "$wsr/etc/crontabs/root")"
printf 'WG_WATCH="yes"\nWG_WATCH_STALE="soon"\n' >"$wsr/etc/autoupgrade/autoupgrade.conf"
assert_contains "wg setup: a value that is none" "$(wg_setup)" "[warn] WG_WATCH_STALE has a value it cannot have: not set up"
printf 'WG_WATCH="no"\n' >"$wsr/etc/autoupgrade/autoupgrade.conf"
assert_contains "wg setup: off takes it away" "$(wg_setup)" "[ok]   removed (WG_WATCH is not yes)"
assert_eq "wg setup: gone" "no no 0" "$([ -e "$wsr/usr/local/libexec/autoupgrade-wg-watch" ] && echo yes || echo no) $([ -e "$wsr/etc/autoupgrade/wg-watch" ] && echo yes || echo no) $(grep -c 'autoupgrade-wg-watch' "$wsr/etc/crontabs/root")"
printf 'WG_WATCH="yes"\n' >"$wsr/etc/autoupgrade/autoupgrade.conf"
wout=$(WG_INIT=systemd wg_setup)
assert_contains "wg setup: a timer with systemd" "$wout" "on for every WireGuard interface, every minute (autoupgrade-wg-watch.timer)"
assert_contains "wg setup: the timer" "$(cat "$wsr/etc/systemd/system/autoupgrade-wg-watch.timer")" "OnUnitActiveSec=1min"
assert_contains "wg setup: the service" "$(cat "$wsr/etc/systemd/system/autoupgrade-wg-watch.service")" "ExecStart=/usr/local/libexec/autoupgrade-wg-watch"
assert_contains "wg setup: --remove" "$(WG_INIT=systemd wg_setup --remove)" "removed"
assert_eq "wg setup: --remove takes the units" no "$([ -e "$wsr/etc/systemd/system/autoupgrade-wg-watch.timer" ] && echo yes || echo no)"
# The settings are checked by autoupgrade too
assert_eq "WG_WATCH_STALE below 150 is refused" no "$( (config_defaults; WG_WATCH_STALE=100; config_validate) >/dev/null 2>&1 && echo yes || echo no)"
assert_eq "WG_WATCH defaults pass" yes "$( (config_defaults; config_validate) >/dev/null 2>&1 && echo yes || echo no)"
assert_eq "WG_WATCH_ACTION takes its three" no "$( (config_defaults; WG_WATCH_ACTION=reboot; config_validate) >/dev/null 2>&1 && echo yes || echo no)"
# The control center: the "#info" line, the note of the overview, the details
assert_contains "info: no watchdog" "$(info_of none none)" " wgw=-"
mkdir -p "$iroot/etc/autoupgrade" "$iroot/run/autoupgrade-wg-watch"
: >"$iroot/etc/autoupgrade/wg-watch"
assert_contains "info: a watchdog that has not looked yet" "$(info_of none none)" " wgw=on"
printf 'status=ok\ncount=3\nlast=1796240000\nsince=0\nnokeep=2\n' >"$iroot/run/autoupgrade-wg-watch/wg0.state"
printf 'status=failed\ncount=0\nsince=1796230000\nfailed=1\n' >"$iroot/run/autoupgrade-wg-watch/wg1.state"
assert_contains "info: what the watchdog knows" "$(info_of none none)" " wgw=on,wg0:ok:3:1796240000:0:2,wg1:failed:0:0:1796230000:0"
rm -rf "$iroot/etc/autoupgrade/wg-watch" "$iroot/run/autoupgrade-wg-watch"
eval "$(sed -n '/^center_wg_line() {/,/^}/p; /^center_info_v() {/,/^}/p' "$top/tools/deploy.sh")"
wnow=$(date +%s)
assert_eq "details: the watchdog" \
    "on, wg0: works, brought back 3 time(s) since the boot (last 2h 00m ago); wg1: no handshake for 40m, could not be brought back" \
    "$(_ci_info="next=- wgw=on,wg0:ok:3:$((wnow - 7200)):0,wg1:failed:0:0:$((wnow - 2400))" center_wg_line)"
assert_eq "details: peers without a keepalive" "on, wg0: works, 2 peer(s) without a keepalive" "$(_ci_info='next=- wgw=on,wg0:ok:0:0:0:2' center_wg_line)"
assert_eq "details: a watchdog that has not looked yet" "on, no interface looked at yet" "$(_ci_info='next=- wgw=on' center_wg_line)"
assert_eq "details: no watchdog, no line" "" "$(_ci_info='next=- wgw=-' center_wg_line)"
sed "s/^salone\t\(.*\)\$/salone\t\1 wgw=on,wg0:ok:2:$((wnow - 600)):0,wg1:failed:0:0:$((wnow - 2400)),wg2:stuck:0:0:$((wnow - 300)),wg3:ok:0:0:0:1/" "$work/sc-status.cache" >"$work/sw-status.cache"
wout=$(DEPLOY_HOSTS="$work/s-hosts.conf" DEPLOY_STATUS="$work/sw-status.cache" DEPLOY_LOG="$work/s.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --export 2>&1 | grep '^row	salone	')
assert_contains "overview: a tunnel the watchdog could not bring back" "$wout" "2:wg1: no handshake for 40m"
assert_contains "overview: a tunnel the watchdog is at" "$wout" "1:wg2: no handshake, the watchdog is at it"
assert_contains "overview: a tunnel it brought back" "$wout" "0:wg0 brought back 2 time(s), last 10m"
assert_contains "overview: a peer without a keepalive" "$wout" "1:wg3: 1 peer(s) without a keepalive, a stuck tunnel is only noticed when used"
assert_not_contains "overview: no such note where every peer has one" "$wout" "wg0: 0 peer(s)"
# The size of the logs: in the "#info" line, the earlier answer kept next
# to it by the status cache, and how fast they grow in the overview
mkdir -p "$iroot/var/log"
dd if=/dev/zero of="$iroot/var/log/big" bs=1024 count=300 2>/dev/null
linfo=$(info_of none none)
# What a snapshot takes, from the program itself
mkdir -p "$iroot/usr/local/sbin"
cat >"$iroot/usr/local/sbin/autoupgrade" <<'STUB'
#!/bin/sh
# --snapshot-plan
printf '.\trule\t*swap*\t\nweb\ttake\ttank/web\t\nweb\tskip\ttank/a b\t*sw?p*\nweb\todd\tx\ty\n'
STUB
chmod +x "$iroot/usr/local/sbin/autoupgrade"
assert_contains "info: what a snapshot takes" "$(info_of none dom0)" " splan=.|=|@swap@|;web|+|tank/web|;web|-|tank/a_b|@sw%p@ "
sed -i '/^# --snap/d' "$iroot/usr/local/sbin/autoupgrade"
assert_contains "info: a program from before is not asked" "$(info_of none dom0)" " splan=- "
rm -f "$iroot/usr/local/sbin/autoupgrade"
assert_contains "info: the size of the logs" "$linfo" " logkb=3"
assert_contains "info: when, and what is free" "$(printf '%s' "$linfo" | grep -c ' logfree=[0-9][0-9]* logat=[0-9][0-9]*')" 1
rm -f "$iroot/var/log/big"
eval "$(sed -n '/^status_merge() {/,/^}/p' "$top/tools/deploy.sh")"
mkdir -p "$work/lm/jobs/1" "$work/lm/stage"
# lm_merge OLDINFO NEWINFO - the info of host h after a new answer
lm_merge() {
    (
        stage="$work/lm/stage"
        # shellcheck disable=SC2317,SC2329
        routes_merge() { :; }
        # shellcheck disable=SC2317,SC2329
        status_used() { :; }
        # shellcheck disable=SC2317,SC2329
        status_file() { printf '%s' "$work/lm/cache"; }
        printf 'h\tt0\tok\t1\tAlpine\tnone\t%s\n' "$1" >"$work/lm/cache"
        printf 'h\tt1\tok\t1\tAlpine\tnone\t%s\n' "$2" >"$work/lm/jobs/1/status"
        status_merge "$work/lm/jobs"
        cut -f 7 "$work/lm/cache"
    )
}
assert_eq "logs: the answer before goes along, and is the first point of the week" "next=- logkb=2000 logat=10000 logkb0=1000 logat0=5000 logh=5000:1000" \
    "$(lm_merge 'next=- logkb=1000 logat=5000' 'next=- logkb=2000 logat=10000')"
assert_eq "logs: an answer minutes later keeps the earlier one" "next=- logkb=2100 logat=10300 logkb0=1000 logat0=5000 logh=5000:1000" \
    "$(lm_merge 'next=- logkb=2000 logat=10000 logkb0=1000 logat0=5000 logh=5000:1000' 'next=- logkb=2100 logat=10300')"
assert_eq "logs: half an hour later the one before is the earlier one" "next=- logkb=2100 logat=12000 logkb0=2000 logat0=10000 logh=5000:1000" \
    "$(lm_merge 'next=- logkb=2000 logat=10000 logkb0=1000 logat0=5000 logh=5000:1000' 'next=- logkb=2100 logat=12000')"
assert_eq "logs: a point a day, not one an hour" "next=- logkb=2200 logat=95000 logkb0=2100 logat0=91000 logh=5000:1000,91000:2100" \
    "$(lm_merge 'next=- logkb=2100 logat=91000 logkb0=2000 logat0=87000 logh=5000:1000' 'next=- logkb=2200 logat=95000')"
assert_eq "logs: points older than eight days go" "next=- logkb=2200 logat=800000 logkb0=2100 logat0=790000 logh=200000:1500,790000:2100" \
    "$(lm_merge 'next=- logkb=2100 logat=790000 logkb0=2000 logat0=780000 logh=5000:1000,200000:1500' 'next=- logkb=2200 logat=800000')"
assert_eq "logs: a host from before says none" "next=-" "$(lm_merge 'next=-' 'next=-')"
assert_eq "logs: the first answer with a size" "next=- logkb=5 logat=100" "$(lm_merge 'next=-' 'next=- logkb=5 logat=100')"
assert_contains "guests: what a snapshot of them takes is kept with them" \
    "$(lm_merge "next=- boot=5000 running=0 domus=web splan=web|+|tank/web|" "next=- boot=5000 running=1 domus=- splan=.|=|@swap@|")" "splan=web|+|tank/web|"
# A dom0 asked while it stops its guests to reboot has none, or some: they
# are its guests all the same, until it answers from its next boot
lm_now=$(date +%s)
lm_old="next=- boot=5000 run=100:OK running=0 domus=web,fw deps=web:~fw"
assert_eq "guests: kept while the host reboots" "next=- boot=5000 run=$lm_now:REBOOTING running=0 domus=web,fw deps=web:~fw" \
    "$(lm_merge "$lm_old" "next=- boot=5000 run=$lm_now:REBOOTING running=0 domus=- deps=-")"
assert_eq "guests: kept while some are stopped, the run not over" "next=- boot=5001 run=100:OK running=1 domus=web,fw deps=web:~fw x=1" \
    "$(lm_merge "$lm_old" "next=- boot=5001 run=100:OK running=1 domus=fw deps=- x=1")"
assert_eq "guests: as it says after the reboot" "next=- boot=9000 run=$lm_now:REBOOTING running=0 domus=fw deps=-" \
    "$(lm_merge "$lm_old" "next=- boot=9000 run=$lm_now:REBOOTING running=0 domus=fw deps=-")"
assert_eq "guests: as it says when no reboot came" "next=- boot=5000 run=$((lm_now - 4000)):REBOOTING running=0 domus=- deps=-" \
    "$(lm_merge "$lm_old" "next=- boot=5000 run=$((lm_now - 4000)):REBOOTING running=0 domus=- deps=-")"
assert_eq "guests: as it says at any other time" "next=- boot=5000 run=100:OK running=0 domus=web deps=-" \
    "$(lm_merge "$lm_old" "next=- boot=5000 run=100:OK running=0 domus=web deps=-")"
# The connection went with the reboot before the host said how it is
assert_eq "a host that went down before it answered keeps what was known" "$lm_old" "$(lm_merge "$lm_old" "-")"
assert_eq "one that was never known has nothing" "-" "$(lm_merge "-" "-")"
eval "$(sed -n '/^center_logs_line() {/,/^}/p' "$top/tools/deploy.sh")"
assert_eq "details: the logs and what they gained over a week" "1000 MB, +100 MB a day over the last 7 days (log rotation counted in), their disk is full in 20 day(s) at that rate" \
    "$(_ci_info='next=- logkb=1024000 logfree=2048000 logat=704800 logkb0=1020000 logat0=700000 logh=100000:307200,190000:400000' center_logs_line)"
assert_eq "details: the logs before a week of answers" "412 MB, +50 MB an hour now; what they gain in a week, log rotation counted in, is known in 6 day(s)" \
    "$(_ci_info='next=- logkb=421888 logfree=2048000 logat=186400 logkb0=319488 logat0=179200 logh=100000:300000' center_logs_line)"
assert_eq "details: the logs after one answer" "412 MB, how fast they grow is known after a second answer half an hour later" \
    "$(_ci_info='next=- logkb=421888 logfree=2048000 logat=186400' center_logs_line)"
assert_eq "details: no size, no line" "" "$(_ci_info='next=- logkb=-' center_logs_line)"
lg_note() {
    sed "s/^salone\t\(.*\)\$/salone\t\1 $1/" "$work/sc-status.cache" >"$work/sl-status.cache"
    DEPLOY_CONF="${2:-$work/none.conf}" DEPLOY_HOSTS="$work/s-hosts.conf" DEPLOY_STATUS="$work/sl-status.cache" DEPLOY_LOG="$work/s.log" \
        $AU_TEST_SHELL "$top/tools/deploy.sh" --export 2>&1 | grep '^row	salone	'
}
# What logs gain in an hour says nothing where they are rotated: the note
# is about the last week
assert_not_contains "overview: logs that grow fast for an hour say nothing" "$(lg_note 'logkb=2048000 logfree=900000000 logat=186400 logkb0=1024000 logat0=100000 logh=100000:1024000')" "logs "
assert_contains "overview: logs that grew fast over a week" "$(lg_note 'logkb=8192000 logfree=900000000 logat=704800 logkb0=8190000 logat0=700000 logh=100000:1024000')" "1:logs grow 1000 MB a day over the last week"
assert_not_contains "overview: logs that are rotated and gained little over the week say nothing" "$(lg_note 'logkb=1100000 logfree=900000000 logat=704800 logkb0=600000 logat0=700000 logh=100000:1024000')" "logs "
assert_contains "overview: logs that fill their disk within a week" "$(lg_note 'logkb=1724000 logfree=300000 logat=704800 logkb0=1720000 logat0=700000 logh=100000:1024000')" "2:logs fill their disk in 3 day(s) (+97 MB a day over the last week)"
assert_contains "overview: logs that fill their disk today are said at once" "$(lg_note 'logkb=2048000 logfree=500000 logat=186400 logkb0=1024000 logat0=100000')" "2:logs fill their disk in less than a day as they grow now (+41 MB an hour)"
# The arrays and pools: broken in red, a sign of it in yellow
assert_contains "overview: a broken array in red" "$(lg_note 'disks=2:md1~(raid1):~degraded;~1~of~2~disks;~failed:~sdb2,1:md0:~sdb1~had~12~read~error(s)')" "2:md1 (raid1): degraded, 1 of 2 disks, failed: sdb2 || 1:md0: sdb1 had 12 read error(s)"
assert_not_contains "overview: arrays in order say nothing" "$(lg_note 'disks=ok')" ":md"
printf 'LOG_GROWTH_WARN_MB=5\nREFRESH_EVERY_MIN=30\nWATCH_STEP=1\n' >"$work/lg.conf"
assert_contains "overview: the limit is a setting" "$(lg_note 'logkb=1094000 logfree=900000000 logat=704800 logkb0=1090000 logat0=700000 logh=100000:1024000' "$work/lg.conf")" "1:logs grow 9 MB a day over the last week"
lmeta=$(DEPLOY_CONF="$work/lg.conf" DEPLOY_HOSTS="$work/s-hosts.conf" DEPLOY_STATUS="$work/sc-status.cache" DEPLOY_LOG="$work/s.log" $AU_TEST_SHELL "$top/tools/deploy.sh" --export 2>&1 | grep '^meta	' | tr '\t' ' ')
assert_contains "export: the refresh by itself, set" "$lmeta" "meta refresh_every 30"
assert_contains "export: the refresh when a page opens, by default" "$lmeta" "meta refresh_on_open 45"
assert_contains "export: the step of the measurements" "$lmeta" "meta watch_step 1"
assert_contains "export: the defaults of the rest" "$lmeta" "meta watch_step_rows 5"
# autoupgrade --event: what a helper found, through the channels of the reports
printf 'MAIL_TO=""\n' >"$work/event.conf"
chmod 644 "$work/event.conf"
out=$(AU_TEST_SOURCE=0 AU_ALLOW_NONROOT=1 $AU_TEST_SHELL "$AU_BIN" --config "$work/event.conf" --event 2>&1)
assert_contains "event: needs what happened" "$out" "--event takes what happened"
out=$(AU_TEST_SOURCE=0 AU_ALLOW_NONROOT=1 $AU_TEST_SHELL "$AU_BIN" --config "$work/event.conf" --event "WireGuard: wg0 is back" 2>&1)
rc=$?
assert_rc "event: without a channel nothing fails" 0

# The packet filter through an upgrade: what loads the rules at the next
# boot is still there, and takes them
mkdir -p "$work/fw/bin" "$work/fw/keep" "$work/fw/root/etc/conf.d" "$work/fw/root/etc/iptables" "$work/fw/tmp" "$work/fw/state"
cat >"$work/fw/bin/iptables-save" <<STUB
#!/bin/sh
# Stand-in: the legacy one sees the rules, the one of nftables none
if [ -f "$work/fw/nft" ]; then
    echo "# Warning: iptables-legacy tables present, use iptables-legacy-save to see them"
    exit 0
fi

printf '*filter\n:INPUT DROP [0:0]\n-A INPUT -i lo -j ACCEPT\n-A INPUT -p tcp --dport 22 -j ACCEPT\nCOMMIT\n'
STUB
cat >"$work/fw/bin/iptables" <<STUB
#!/bin/sh
if [ -f "$work/fw/nft" ]; then
    echo "iptables v1.8.10 (nf_tables)"
else
    echo "iptables v1.8.9 (legacy)"
fi
STUB
cat >"$work/fw/keep/iptables-restore" <<STUB
#!/bin/sh
cat >/dev/null

if [ -f "$work/fw/bad" ]; then
    echo "iptables-restore v1.8.10 (nf_tables): Couldn't load match 'weird'" >&2
    exit 2
fi

echo "restore \$*" >>"$work/fw/log"
STUB
cat >"$work/fw/bin/rc-service" <<STUB
#!/bin/sh
echo "rc-service \$*" >>"$work/fw/log"

case "\$2" in
status) [ -f "$work/fw/started.\$1" ] ;;
zap) rm -f "$work/fw/started.\$1" ;;
esac
STUB
cat >"$work/fw/bin/apk" <<STUB
#!/bin/sh
echo "apk \$*" >>"$work/fw/log"

if [ "\$1" = add ]; then
    cp "$work/fw/keep/iptables-restore" "$work/fw/bin/iptables-restore"
fi
STUB
chmod +x "$work/fw/bin/"* "$work/fw/keep/iptables-restore"
# fwt FUNCTION - one of them with the stand-ins, and what it leaves to say
fwt() {
    (
        PATH="$work/fw/bin:/usr/bin:/bin"
        AU_ROOT="$work/fw/root"
        AU_TMP="$work/fw/tmp"
        AU_STATE_DIR="$work/fw/state"
        AU_LOG_FILE="$work/fw/logfile"
        AU_RUN_ID=20261207-120000-1
        AU_BACKEND=alpine
        AU_BACKEND_PREFIXES=alpine
        AU_REPORT="$work/fw/report"
        AU_CHECK_FAILS=0
        FIREWALL_KEEP=${FW_KEEP:-yes}
        : >"$AU_REPORT"
        "$@"
        cat "$AU_REPORT"
        echo "veto=[${AU_FIREWALL_VETO:-}]"
    ) 2>&1
}
cp "$work/fw/keep/iptables-restore" "$work/fw/bin/iptables-restore"
echo "saved before" >"$work/fw/root/etc/iptables/rules-save"
: >"$work/fw/started.iptables"
fwt firewall_before >/dev/null
assert_eq "firewall: the rules loaded before the upgrade are counted" "iptables 2 legacy" "$(cut -f 1-3 "$work/fw/tmp/fw-before" | tr '\t' ' ')"
assert_contains "firewall: and kept" "$(cat "$work/fw/state/firewall/iptables.20261207-120000-1")" "-A INPUT -p tcp --dport 22 -j ACCEPT"
assert_eq "firewall: nothing changed, nothing said" "veto=[]" "$(fwt firewall_after)"
# The upgrade took the commands away and brought those of nftables
rm -f "$work/fw/bin/iptables-restore" "$work/fw/log"
: >"$work/fw/nft"
fout=$(FW_KEEP=report fwt firewall_after)
assert_contains "firewall report: commands gone is said" "$fout" "[FAIL] iptables: 2 rule(s) are loaded and the upgrade took its commands away"
assert_contains "firewall report: no reboot by itself" "$fout" "veto=[the commands of iptables are gone]"
assert_eq "firewall report: nothing installed" no "$([ -f "$work/fw/log" ] && grep -q '^apk' "$work/fw/log" && echo yes || echo no)"
fout=$(fwt firewall_after)
assert_contains "firewall: commands gone are installed again" "$fout" "[ok]   iptables: 2 rule(s) are loaded and the upgrade took its commands away: installed again"
assert_contains "firewall: the saved rules are kept through the change to nftables" "$fout" "The rules loaded now are written to /etc/iptables/rules-save"
assert_contains "firewall: nothing stands against the reboot" "$fout" "veto=[]"
assert_contains "firewall: the file the service loads has the rules loaded now" "$(cat "$work/fw/root/etc/iptables/rules-save")" "-A INPUT -i lo -j ACCEPT"
assert_eq "firewall: what was saved before is kept next to it" "saved before" "$(cat "$work/fw/root/etc/iptables/rules-save.before-20261207-120000-1")"
assert_eq "firewall: tried with the new commands, then the service marked stopped" "apk add iptables|restore --test|rc-service iptables status|rc-service iptables zap|rc-service iptables status" "$(paste -s -d '|' "$work/fw/log")"
: >"$work/fw/started.iptables"
fout=$(FW_KEEP=report fwt firewall_after)
assert_contains "firewall report: the saved rules would be lost" "$fout" "an empty rule set over /etc/iptables/rules-save"
assert_contains "firewall report: no reboot by itself then" "$fout" "veto=[the saved rules of iptables would be lost at the reboot]"
: >"$work/fw/bad"
fout=$(fwt firewall_after)
assert_contains "firewall: rules the new commands do not take" "$fout" "they do not take the 2 rule(s) loaded now (iptables-restore v1.8.10 (nf_tables): Couldn't load match 'weird')"
assert_contains "firewall: no reboot by itself with those" "$fout" "veto=[the rules of iptables do not load with its new commands]"
rm -f "$work/fw/bad"
echo 'SAVE_ON_STOP="no"' >"$work/fw/root/etc/conf.d/iptables"
fout=$(fwt firewall_after)
assert_contains "firewall: a service that saves nothing at its stop is left alone" "$fout" "[info] iptables: its commands use nftables from this release on; they take the 2 rule(s) loaded now (tried), and its service loads /etc/iptables/rules-save at boot as before"
assert_eq "firewall: still started then" yes "$([ -f "$work/fw/started.iptables" ] && echo yes || echo no)"
rm -f "$work/fw/bin/iptables-save"
fwt firewall_before >/dev/null
assert_eq "firewall: no rules loaded, nothing to look after" 0 "$(wc -c <"$work/fw/tmp/fw-before" | tr -d ' ')"
assert_contains "config: FIREWALL_KEEP" "$(printf 'FIREWALL_KEEP=maybe\n' >"$work/fw/bad.conf"; AU_CONFIG="$work/fw/bad.conf" sh "$AU_BIN" --check 2>&1 | head -n 3)" "FIREWALL_KEEP must be one of: yes report, got 'maybe'"
# Several control centers: a center "B" with three hosts behind a stand-in
# for their gate, another control center ("central") that reaches B with a
# key B ties to --center-serve, and one that may only look and back up
mkdir -p "$work/cen/b/conf" "$work/cen/b/state" "$work/cen/c/conf" "$work/cen/c/state" "$work/cen/b/home"
cat >"$work/cen/hostgate" <<'STUB'
#!/bin/sh
# Stand-in for the gate of a host: answers the few requests the tests ask
echo "$SSH_ORIGINAL_COMMAND" >>"${HOSTGATE_LOG:-/dev/null}"
set -f
# shellcheck disable=SC2086
set -- $SSH_ORIGINAL_COMMAND

case "$1" in
caps) echo "gate=1 caps=caps,info,au,install,snapshot,watch,backup,wg" ;;
info)
    echo "#installed 0.9.95 abc1234"
    echo "#host os=alpine"
    ;;
backup) printf 'DATA of %s\n' "$*" ;;
au) echo "au did $2" ;;
*)
    echo "gate: refused: unknown request" >&2
    exit 64
    ;;
esac
STUB
chmod +x "$work/cen/hostgate"
printf 'ACCESS=gate\nCENTER_NAME=B\n' >"$work/cen/b/conf/deploy.conf"
printf 'dabomb root@10.1.0.1\nwww root@10.1.0.2 on=dabomb\nfw root@10.1.0.3 group=edge snap=dabomb:tank/fw\n' >"$work/cen/b/conf/hosts.conf"
# cen_env WHO - what deploy.sh of the center B (b) or of the central (c)
# runs with
cen_env() {
    printf 'HOME=%s DEPLOY_CONF=%s DEPLOY_HOSTS=%s DEPLOY_CENTER_CLIENTS=%s DEPLOY_CENTERS=%s XDG_STATE_HOME=%s DEPLOY_STATUS=%s DEPLOY_LOG=%s DEPLOY_KEYS_REFRESH=no DEPLOY_FOLLOW_STEP=1 SSH=%s' \
        "$work/cen/$1/home" "$work/cen/$1/conf/deploy.conf" "$work/cen/$1/conf/hosts.conf" "$work/cen/$1/conf/center_clients" "$work/cen/$1/conf/centers.conf" \
        "$work/cen/$1/state" "$work/cen/$1/status" "$work/cen/$1/log" "$AU_FIXTURES/bin/tools/fakessh"
}
# The center B as its authorized_keys starts it for a client (CEN_AS)
cat >"$work/cen/serve-b" <<STUB
#!/bin/sh
exec env $(cen_env b) FAKESSH_GATE="$work/cen/hostgate" HOSTGATE_LOG="$work/cen/hostgate.log" \\
    $AU_TEST_SHELL "$top/tools/deploy.sh" --center-serve "\${CEN_AS:-central}"
STUB
chmod +x "$work/cen/serve-b"
# cen_b ARGS - deploy.sh on the center B; cen_c ARGS - on the central
cen_b() {
    # shellcheck disable=SC2046,SC2086
    env $(cen_env b) FAKESSH_GATE="$work/cen/hostgate" $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
cen_c() {
    # shellcheck disable=SC2046,SC2086
    env $(cen_env c) FAKESSH_GATE="$work/cen/serve-b" FAKESSH_LOG="$work/cen/c-ssh.log" $AU_TEST_SHELL "$top/tools/deploy.sh" "$@" 2>&1
}
# cen_ask REQUEST - B asked as sshd would, by the client CEN_AS
cen_ask() {
    out=$(SSH_ORIGINAL_COMMAND="$1" "$work/cen/serve-b" 2>&1 </dev/null)
    rc=$?
}
cen_key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIStandInKeyStandInKeyStandInKeyStandInKey0123456789"
assert_contains "center: nobody may ask yet" "$(cen_b --center-clients)" "No other control center may ask this one (B)"
cen_ask caps
assert_rc "center: a key without a client exit" 64
assert_contains "center: a key without a client" "$out" "central is no client of this control center"
assert_contains "center client: needs three things" "$(cen_b --center-client-add "central all")" "takes 'NAME RIGHTS KEY'"
assert_contains "center client: rights from the list" "$(cen_b --center-client-add "central root $cen_key")" "the rights are all, or of view, backup, act, edit and store"
assert_contains "center client: a key" "$(cen_b --center-client-add "central all ssh-ed25519 short")" "not a public ssh key"
assert_contains "center client added" "$(DEPLOY_CENTER_PROGRAM=/usr/local/bin/autoupgrade-deploy cen_b --center-client-add "central all $cen_key")" "central may ask this control center (B): all"
DEPLOY_CENTER_PROGRAM=/usr/local/bin/autoupgrade-deploy cen_b --center-client-add "partner backup $cen_key" >/dev/null
assert_eq "center client: its key runs the gate of the center only" \
    "restrict,command=\"/usr/local/bin/autoupgrade-deploy --center-serve partner\" $cen_key center-partner" \
    "$(grep 'serve partner' "$work/cen/b/home/.ssh/authorized_keys")"
echo "ssh-ed25519 AAAAmine me@laptop" >>"$work/cen/b/home/.ssh/authorized_keys"
DEPLOY_CENTER_PROGRAM=/usr/local/bin/autoupgrade-deploy cen_b --center-client-add "gone view $cen_key" >/dev/null
assert_contains "center client removed" "$(cen_b --center-client-remove gone)" "gone is no client of this control center any more"
assert_eq "center clients: other keys of the file stay, ours once" "1 2 0" \
    "$(grep -c 'me@laptop' "$work/cen/b/home/.ssh/authorized_keys") $(grep -c 'center-serve' "$work/cen/b/home/.ssh/authorized_keys") $(grep -c 'serve gone' "$work/cen/b/home/.ssh/authorized_keys")"
assert_contains "center clients listed" "$(cen_b --center-clients)" "partner          backup"
# What a client may ask
cen_ask caps
assert_eq "center caps" "center=B version=$(cat "$top/VERSION") access=gate rights=view,backup,act,edit,store" "$out"
cen_ask hosts
assert_contains "center hosts: who" "$out" "#center B "
assert_contains "center hosts: a line" "$out" "line www root@10.1.0.2 on=dabomb"
assert_contains "center hosts: where its backups are" "$out" "dir www dabomb/vm/www"
cen_ask "to www info"
assert_contains "center passes a request on" "$out" "#installed 0.9.95 abc1234"
assert_eq "center: the host's gate got the request alone" "info" "$(tail -n 1 "$work/cen/hostgate.log")"
cen_ask "to www log get 20261211-013000-22.log"
assert_eq "center: a log of a host is asked of its gate" "log get 20261211-013000-22.log" "$(tail -n 1 "$work/cen/hostgate.log")"
cen_ask "to nohost info"
assert_contains "center: only its own hosts" "$out" "center: refused: no host nohost here"
cen_ask "to www rm -rf"
assert_contains "center: only requests of the gate" "$out" "center: refused: unknown request for a host"
cen_ask 'to www info;id'
assert_contains "center: no character a request does not have" "$out" "center: refused: a character no request has"
cen_ask "shell"
assert_contains "center: unknown request" "$out" "center: refused: unknown request"
CEN_AS=partner cen_ask caps
assert_contains "center: backup comes with view" "$out" "rights=view,backup"
CEN_AS=partner cen_ask "to www backup settings -"
assert_eq "center: a backup passed on" "DATA of backup settings -" "$out"
assert_contains "center: who fetched what is noted" "$(cat "$work/cen/b/state/autoupgrade/fetched/www")" "	partner	settings	0"
CEN_AS=partner cen_ask "to www au reboot"
assert_rc "center: no act without the right exit" 64
assert_contains "center: no act without the right" "$out" "partner may not ask that here (it has: view backup; this takes act)"
CEN_AS=partner cen_ask "do --run www"
assert_contains "center: no run without the right" "$out" "this takes act"
cen_ask "do"
assert_contains "center do: needs hosts" "$out" "do takes the hosts it is about"
cen_ask "do --uninstall www"
assert_contains "center do: options from the list" "$out" "--uninstall is no option of a run asked for from another control center"
cen_ask "do --set lower=1 www"
assert_contains "center do: a setting by its name" "$out" "--set takes KEY=VALUE"
cen_ask "do --run www elsewhere"
assert_contains "center do: hosts of here" "$out" "no host elsewhere here"
cen_ask "follow 1234"
assert_contains "center follow: an ID" "$out" "follow takes the ID of a run"
cen_ask "follow 20200101-000000-1"
assert_contains "center follow: a run of here" "$out" "no run 20200101-000000-1 here"
printf 'ACCESS=root\nCENTER_NAME=B\n' >"$work/cen/b/conf/deploy.conf"
cen_ask "to www info"
assert_contains "center: passes on through its gate key only" "$out" "reaches its hosts as root: it passes nothing on"
printf 'ACCESS=gate\nCENTER_NAME=B\n' >"$work/cen/b/conf/deploy.conf"
cen_ask "do --refresh www fw"
cen_run=$out
cen_ask "follow $cen_run"
assert_contains "center follow: the output of the run" "$out" "==> fw: "
assert_contains "center follow: how it ended" "$(printf '%s\n' "$out" | tail -n 1)" "#au-center end 0"
cen_ask "stop $cen_run"
assert_contains "center stop: a run that ended" "$out" "$cen_run had ended"
# The central: B in its centers.conf, the hosts of B next to its own
printf 'ACCESS=root\n' >"$work/cen/c/conf/deploy.conf"
printf 'own root@10.9.0.1\nwww root@10.9.0.2\n' >"$work/cen/c/conf/hosts.conf"
assert_contains "centers: none yet" "$(cen_c --centers)" "No other control center in $work/cen/c/conf/centers.conf"
assert_contains "center add: a name" "$(cen_c --center-add "B.x cc@10.1.0.250")" "is not a name for a center"
assert_contains "center add: not the name of a host" "$(cen_c --center-add "own cc@10.1.0.250")" "a center needs a name no host has"
assert_contains "center add: its options" "$(cen_c --center-add "B cc@10.1.0.250 alt=x")" "unknown option 'alt=x' for B"
assert_contains "center add: a line that does not hold is not kept" "$(cen_c --centers)" "No other control center in"
cout=$(cen_c --center-add "B cc@10.1.0.250 port=2222")
assert_contains "center add" "$cout" "it answers: 3 host(s), shown here as NAME@B"
assert_contains "centers shown" "$(cen_c --centers)" "3 host(s)  center=B version="
cout=$(cen_c --refresh --all)
assert_contains "central: a host of the center asked through it" "$cout" "==> www@B: "
assert_contains "central: its own host of the same name is another" "$cout" "==> www: "
assert_contains "central: to the center, the host named in the request" "$(grep 'to www info' "$work/cen/c-ssh.log" | tail -n 1)" "-p 2222 cc@10.1.0.250 to www info"
cout=$(cen_c --status)
assert_contains "central: the hosts of a center are a group" "$cout" "[B]"
assert_contains "central: a guest under its dom0 there" "$(printf '%s\n' "$cout" | grep -A 1 '  dabomb@B')" "    www@B"
assert_contains "central: a group of the center" "$cout" "
  [edge]"
cexp=$(cen_c --export)
assert_contains "central export: the hosts of the center" "$cexp" "hostline	fw@B root@10.1.0.3 center=B snap=dabomb@B:tank/fw group=B/edge"
assert_contains "central export: where their backups are kept here" "$cexp" "bkdir	www@B	_center_B/dabomb/vm/www"
assert_contains "central: configure is done there" "$(cen_c --configure www@B)" "www@B is a host of the control center B: the configuration of a host is done there"
assert_contains "central: uninstall is done there" "$(cen_c --uninstall www@B)" "an uninstall is done there"
assert_contains "central: its line is the center's" "$(printf 'root@1.2.3.4\n' | cen_c --host-put www@B)" "www@B is not in"
# A run of hosts of the center is the center's run, shown here
cout=$(cen_c --no-check --run www@B fw@B)
assert_contains "central: a run is asked of the center" "$cout" "==> center B: asked for: --run --no-check www fw"
assert_contains "central: the center's run, as it says it" "$cout" "no signed build in"
assert_contains "central: how the center's run ended" "$cout" "==> center B: FAILED (its run "
cen_c --no-check --run www@B >/dev/null
assert_eq "central: a run that failed there failed here" 1 "$?"
# The center does not answer: its hosts stay as it last said them
cout=$(FAKESSH_DOWN=10.1.0.250 cen_c --refresh www@B own)
assert_contains "central: a center that does not answer is said" "$cout" "center B does not answer (ssh: connect to host 10.1.0.250 port 22: Connection timed out): its hosts as it last said them"
assert_contains "central: its host is unreachable then" "$cout" "==> www@B: unreachable"
assert_contains "central: the hosts it had said stay" "$(cen_c --status)" "fw@B"
# Where a backup is kept: here, or at a control center that takes it as
# a run of its own
cen_c --center-add "B cc@10.1.0.250 port=2222" >/dev/null
cout=$(cen_c --backup www@B)
assert_contains "backup of a center's host: asked of its center as a rule" "$cout" "==> center B: asked for: --backup www"
assert_contains "backup at a center: hosts that failed there failed" "$cout" "==> center B: FAILED (its run "
cout=$(cen_c --backup)
assert_contains "backup of every host: those kept elsewhere are left out" "$cout" "3 host(s) of other control centers left out: their backups are kept there"
assert_contains "backup of every host: the own ones" "$cout" "Backup of 2 host(s) into"
cout=$(cen_c --backup --at here www@B)
assert_contains "backup --at here: fetched through the center" "$cout" "==> www@B: run "
assert_contains "backup --at here: kept under the center" "$cout" "_center_B/dabomb/vm/www/"
assert_contains "backup --at: a center of centers.conf" "$(cen_c --backup --at X www@B)" "--at takes here or a control center of"
assert_contains "backup --at: an own host is kept here" "$(cen_c --backup --at B own)" "own is a host of this control center: B does not reach it"
assert_contains "--at goes with --backup" "$(cen_c --at B www@B)" "--at says where a backup is kept: it goes with --backup"
cen_run=$(cen_c --bg --backup www@B fw@B | tail -n 1)
assert_contains "backup from the overview: a run here that has the center take it" "$(cat "$work/cen/c/state/autoupgrade/runs/$cen_run.cmd" 2>/dev/null)" \
    "deploy.sh --backup --at B www@B fw@B"
cen_n=0

while [ ! -f "$work/cen/c/state/autoupgrade/runs/$cen_run.rc" ] && [ "$cen_n" -lt 60 ]; do
    sleep 1
    cen_n=$((cen_n + 1))
done

assert_contains "backup from the overview: the center's run in ours" "$(cat "$work/cen/c/state/autoupgrade/runs/$cen_run.log" 2>/dev/null)" "==> center B: its run "
# backup=yes: the backups of that center's hosts are kept here, and it
# says so to those who ask it
printf 'B cc@10.1.0.250 port=2222 backup=yes\n' >"$work/cen/c/conf/centers.conf"
assert_contains "backup=yes: kept here as a rule" "$(cen_c --backup www@B)" "Backup of 1 host(s) into"
printf 'A cc@10.2.0.250 backup=yes\n' >"$work/cen/b/conf/centers.conf"
cen_ask hosts
assert_contains "center hosts: whose backups it takes" "$out" "takes A"
rm -f "$work/cen/b/conf/centers.conf"
printf 'B cc@10.1.0.250 port=2222\n' >"$work/cen/c/conf/centers.conf"
# The center shows a backup another control center fetched
printf '%s\tpartner\tsettings\t0\n' 1700000000 >"$work/cen/b/state/autoupgrade/fetched/fw"
assert_contains "center: a backup fetched by another counts" "$(cen_b --export | awk -F '\t' '$1 == "row" && $2 == "fw"')" "1700000000"
# The backups by schedule, for cron
assert_contains "backup-due: off" "$(cen_b --backup-due)" "no backups by schedule: BACKUP_AUTO_DAYS is 0"
printf 'ACCESS=gate\nCENTER_NAME=B\nBACKUP_AUTO_DAYS=1\nBACKUP_AUTO_HOUR=%s\n' "$(date +%H | sed 's/^0//')" >"$work/cen/b/conf/deploy.conf"
assert_contains "backup-due: in its hour" "$(cen_b --backup-due)" "backups by schedule (every 1 day(s), at "
assert_eq "backup-due: once" "" "$(cen_b --backup-due)"
printf 'ACCESS=gate\nCENTER_NAME=B\nBACKUP_AUTO_DAYS=1\nBACKUP_AUTO_HOUR=%s\n' "$(( ($(date +%H | sed 's/^0//') + 5) % 24 ))" >"$work/cen/b/conf/deploy.conf"
rm -f "$work/cen/b/state/autoupgrade/web-backup-auto"
assert_eq "backup-due: not in another hour" "" "$(cen_b --backup-due)"
printf 'ACCESS=gate\nCENTER_NAME=B\n' >"$work/cen/b/conf/deploy.conf"
# The question of the overview: where the backups of a center's hosts go
mkdir -p "$work/cwh/centers"
printf 'B cc@10.1.0.250\nA cc@10.2.0.250\n' >"$work/cwh/centers.conf"
printf '#center A 1\ntakes B\n' >"$work/cwh/centers/A.hosts"
# cwhere KEYS HOW NAME... - center_backup_where with those keys pressed
cwhere() {
    printf '%s\n' "$1" | tr ' ' '\n' >"$work/cwh/keys"
    rm -f "$work/cwh/bg" "$work/cwh/box"
    shift
    (
        eval "$(sed -n '/^center_backup_where() {/,/^}/p;/^backup_place() {/,/^}/p;/^backup_takers() {/,/^}/p;/^host_center() {/,/^}/p;/^centers_lines() {/,/^}/p;/^centers_names() {/,/^}/p' "$top/tools/deploy.sh")"
        stage=$work/cwh
        c_msg=""
        # shellcheck disable=SC2317,SC2329
        centers_file() { echo "$work/cwh/centers.conf"; }
        # shellcheck disable=SC2317,SC2329
        centers_dir() { echo "$work/cwh/centers"; }
        # shellcheck disable=SC2317,SC2329
        backup_dir() { echo /store; }
        # shellcheck disable=SC2317,SC2329
        ui_box_draw() { printf '%s\n' "$@" >"$work/cwh/box"; }
        # shellcheck disable=SC2317,SC2329
        ui_invalidate() { :; }
        # shellcheck disable=SC2317,SC2329
        tui_key() {
            head -n 1 "$work/cwh/keys"
            sed 1d "$work/cwh/keys" >"$work/cwh/keys.new"
            mv "$work/cwh/keys.new" "$work/cwh/keys"
        }
        # shellcheck disable=SC2317,SC2329
        bg_start() { printf '%s\n' "$*" >>"$work/cwh/bg"; }
        center_backup_where "$@"
        # shellcheck disable=SC2154
        echo "here=$c_bw_here msg=$c_msg"
    ) 2>&1
}
assert_eq "where: own hosts are not asked about" "here=own msg=" "$(cwhere "" ask own)"
cout=$(cwhere enter ask own www@B fw@B)
assert_contains "where: the places of a center's hosts" "$(cat "$work/cwh/box")" "3  at A, which takes the backups of B (as usual)"
assert_contains "where: its own center is one" "$(cat "$work/cwh/box")" "2  at B, their own control center"
assert_eq "where: Enter is as usual" "here=own msg=backup asked for: 2 of B at A (v shows it)" "$cout"
assert_eq "where: started there" "$top/tools/deploy.sh --backup --at A www@B fw@B" "$(cat "$work/cwh/bg")"
assert_eq "where: 1 keeps them here" "here=own www@B msg=" "$(cwhere 1 ask own www@B)"
assert_eq "where: Esc leaves them out" "here=own msg=" "$(cwhere esc ask own www@B)"
assert_eq "where: 2 is their own center" "$top/tools/deploy.sh --backup --at B www@B" "$(cwhere 2 ask www@B >/dev/null; cat "$work/cwh/bg")"
assert_eq "where: every host (P) goes as usual, unasked" "here=own msg=backup asked for: 1 of B at A (v shows it)" "$(cwhere "" preset own www@B)"
# The hosts file, the settings and the builds of a center, from here
cout=$(cen_c --center-ask B hosts-get)
assert_contains "center ask: its hosts file" "$cout" "www root@10.1.0.2 on=dabomb"
cen_sum=$(printf '%s\n' "$cout" | sed -n '1s/^hosts	\([^	]*\)	.*/\1/p')
assert_contains "center ask: a hosts file changed meanwhile is not saved" "$(printf 'x root@1.1.1.1\n' | cen_c --center-ask B hosts-put 123)" "the hosts file was changed by someone else meanwhile"
assert_contains "center ask: the center checks the file as its own" "$(printf 'x\n' | cen_c --center-ask B hosts-put "$cen_sum")" "not saved: line 1: x has no address"
cout=$({ cat "$work/cen/b/conf/hosts.conf"; echo "new root@10.1.0.9"; } | cen_c --center-ask B hosts-put "$cen_sum")
assert_contains "center ask: its hosts file saved there" "$cout" "saved $work/cen/b/conf/hosts.conf: 4 host(s)"
assert_contains "center ask: the line of one host" "$(printf 'root@10.1.0.99 group=edge\n' | cen_c --center-ask B host-put new)" "saved the line of new"
assert_eq "center ask: that line, there" "new root@10.1.0.99 group=edge" "$(awk '$1 == "new" { $1 = $1; print }' "$work/cen/b/conf/hosts.conf")"
grep -v '^new' "$work/cen/b/conf/hosts.conf" >"$work/cen/b/conf/hosts.new" && mv "$work/cen/b/conf/hosts.new" "$work/cen/b/conf/hosts.conf"
assert_contains "center ask: its settings" "$(cen_c --center-ask B conf-list)" "conf	JOBS	"
assert_contains "center ask: a setting" "$(cen_c --center-ask B conf-set JOBS=4)" "JOBS is 4 now"
assert_contains "center ask: not what decides whom it reaches" "$(cen_c --center-ask B conf-set ACCESS=root)" "ACCESS is no setting that is changed this way"
assert_contains "center ask: no character a request does not have" "$(cen_c --center-ask B conf-set 'JOBS=4;id')" "a character no request has"
assert_contains "center ask: the backups it keeps of a host" "$(cen_c --center-ask B backups www)" "dabomb/vm/www"
assert_contains "center ask: a text that activates nothing" "$(echo "au-host v=1 nonsense" | cen_c --center-ask B activate)" "--activate: "
assert_contains "center ask: an unknown center" "$(cen_c --center-ask X caps)" "no center X in"
CEN_AS=partner cen_ask hosts-get
assert_contains "center: its hosts file only with the right edit" "$out" "this takes edit"
CEN_AS=partner cen_ask "backups www"
assert_contains "center: its backups only with the right store" "$out" "this takes store"
CEN_AS=partner cen_ask publish
assert_contains "center: a build only with edit or act" "$out" "this takes edit"
assert_contains "center publish: needs a signed build here" "$(cen_c --center-publish B)" "no signed build in"
assert_contains "center remove" "$(cen_c --center-remove B)" "center B is out of"
assert_not_contains "central: no hosts of a center that is gone" "$(cen_c --status)" "@B"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
