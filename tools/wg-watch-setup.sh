#!/bin/sh
# wg-watch-setup.sh - install or remove the WireGuard watchdog of a host,
# as its autoupgrade settings say (run by host-deploy.sh at every deploy)
#
# Usage: wg-watch-setup.sh [--remove] DIR
#   DIR       the files to install (extras/wg-watch of the checkout)
#   --remove  take away what an earlier run installed
#
# With WG_WATCH="yes" in /etc/autoupgrade/autoupgrade.conf:
#   /usr/local/libexec/autoupgrade-wg-watch   the watchdog (wg-watch)
#   /etc/autoupgrade/wg-watch                 its settings, from
#       WG_WATCH_INTERFACES, WG_WATCH_STALE, WG_WATCH_ACTION and
#       WG_WATCH_NOTIFY
#   every minute: autoupgrade-wg-watch.timer with systemd (Debian, PiKVM),
#       else a line in root's crontab (Alpine; crond is started and added
#       to the default runlevel). Diskless Alpine keeps the script with lbu
# With anything else, or --remove: all of that is taken away again.
# Nothing is printed for a host that has no watchdog and wants none. The
# output is a report section ("WireGuard watchdog" and [ok]/[warn]/[info]
# items). ROOT prefixes every path, INIT=systemd|openrc picks the
# scheduler (tests).

set -u

ROOT=${ROOT:-}
remove=0

if [ "${1:-}" = --remove ]; then
    remove=1
    shift
fi

src=${1:?usage: wg-watch-setup.sh [--remove] DIR}
conf="$ROOT/etc/autoupgrade/autoupgrade.conf"
bin="$ROOT/usr/local/libexec/autoupgrade-wg-watch"
own="$ROOT/etc/autoupgrade/wg-watch"
unit_dir="$ROOT/etc/systemd/system"
crontab="$ROOT/etc/crontabs/root"
cron_line="* * * * * /usr/local/libexec/autoupgrade-wg-watch >/dev/null 2>&1"
header=0

# item TAG TEXT - a report line, the section header before the first one
item() {
    if [ "$header" = 0 ]; then
        echo "WireGuard watchdog"
        header=1
    fi

    case "$1" in
    ok) printf '  [ok]   %s\n' "$2" ;;
    warn) printf '  [warn] %s\n' "$2" ;;
    *) printf '  [info] %s\n' "$2" ;;
    esac
}

# setting KEY DEFAULT - a value of the host's settings, without its quotes
setting() {
    _st_v=$(sed -n "s/^$1=//p" "$conf" 2>/dev/null | tail -n 1 | sed 's/^"\(.*\)"$/\1/; s/[[:space:]]*$//')
    printf '%s' "${_st_v:-$2}"
}

# systemd or cron, as tools/install.sh picks it
if [ -n "${INIT:-}" ]; then
    init=$INIT
elif [ -d "$ROOT/run/systemd/system" ]; then
    init=systemd
else
    init=cron
fi

# live - true on a real system: services are told, not only files written
live() {
    [ -z "$ROOT" ]
}

# take_away - the watchdog, its settings and what runs it; true when
# something was there
take_away() {
    _ta_was=1

    if [ -e "$bin" ] || [ -e "$own" ] || [ -e "$unit_dir/autoupgrade-wg-watch.timer" ]; then
        _ta_was=0
    fi

    if live && [ -e "$unit_dir/autoupgrade-wg-watch.timer" ]; then
        systemctl disable --now autoupgrade-wg-watch.timer >/dev/null 2>&1 || true
    fi

    rm -f "$bin" "$own" "$unit_dir/autoupgrade-wg-watch.timer" "$unit_dir/autoupgrade-wg-watch.service" \
        "$unit_dir/timers.target.wants/autoupgrade-wg-watch.timer"

    if [ -f "$crontab" ] && grep -q 'autoupgrade-wg-watch' "$crontab"; then
        _ta_was=0
        grep -v 'autoupgrade-wg-watch' "$crontab" >"$crontab.tmp" || true
        cat "$crontab.tmp" >"$crontab"
        rm -f "$crontab.tmp"
    fi

    if live && [ "$init" = systemd ]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi

    rm -rf "$ROOT/run/autoupgrade-wg-watch"
    return "$_ta_was"
}

if [ "$remove" = 1 ] || [ "$(setting WG_WATCH no)" != yes ]; then

    if take_away; then
        item ok "removed (WG_WATCH is not yes)"
    fi

    exit 0
fi

interfaces=$(setting WG_WATCH_INTERFACES "" | tr -s ' ' ',')
stale=$(setting WG_WATCH_STALE 180)
action=$(setting WG_WATCH_ACTION both)
notify=$(setting WG_WATCH_NOTIFY failed)

# autoupgrade checks its settings too; nothing is installed from a value
# that is none
case "$interfaces" in
*[!A-Za-z0-9_.,-]*)
    item warn "WG_WATCH_INTERFACES takes interface names separated by spaces: not set up"
    exit 0
    ;;
esac

bad=""

case "$stale" in
'' | *[!0-9]*) bad=WG_WATCH_STALE ;;
esac

case "$action" in
both | rebind | restart) ;;
*) bad=WG_WATCH_ACTION ;;
esac

case "$notify" in
failed | always | no) ;;
*) bad=WG_WATCH_NOTIFY ;;
esac

if [ -n "$bad" ]; then
    item warn "$bad has a value it cannot have: not set up"
    exit 0
fi

mkdir -p "${bin%/*}" "${own%/*}"
cp "$src/wg-watch" "$bin"
chmod 755 "$bin"
printf 'interfaces=%s\nstale=%s\naction=%s\nnotify=%s\n' "$interfaces" "$stale" "$action" "$notify" >"$own"
chmod 644 "$own"

if [ "$init" = systemd ]; then
    mkdir -p "$unit_dir"
    cat >"$unit_dir/autoupgrade-wg-watch.service" <<'UNIT'
[Unit]
Description=autoupgrade: bring a stuck WireGuard tunnel back

[Service]
Type=oneshot
ExecStart=/usr/local/libexec/autoupgrade-wg-watch
UNIT
    cat >"$unit_dir/autoupgrade-wg-watch.timer" <<'UNIT'
[Unit]
Description=autoupgrade: look at the WireGuard tunnels every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
AccuracySec=5s

[Install]
WantedBy=timers.target
UNIT

    if live; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable --now autoupgrade-wg-watch.timer >/dev/null 2>&1 ||
            item warn "systemctl could not start autoupgrade-wg-watch.timer"
    fi

    how="autoupgrade-wg-watch.timer"
else
    mkdir -p "${crontab%/*}"
    touch "$crontab"

    if ! grep -qF "$cron_line" "$crontab"; then
        grep -v 'autoupgrade-wg-watch' "$crontab" >"$crontab.tmp" || true
        cat "$crontab.tmp" >"$crontab"
        rm -f "$crontab.tmp"
        printf '%s\n' "$cron_line" >>"$crontab"
    fi

    if live && command -v rc-service >/dev/null 2>&1; then
        rc-update add crond default >/dev/null 2>&1 || true
        rc-service crond start >/dev/null 2>&1 || true
    fi

    # Diskless Alpine: /usr/local is not kept by itself
    if live && command -v lbu >/dev/null 2>&1 && [ "$(awk '$2 == "/" { t = $3 } END { print t }' /proc/mounts 2>/dev/null)" = tmpfs ]; then
        lbu include "$bin" >/dev/null 2>&1 || true
    fi

    how="root's crontab"
fi

case "$action" in
both) does="a new source port, then a restart of the interface" ;;
rebind) does="a new source port" ;;
*) does="a restart of the interface" ;;
esac

item ok "on for ${interfaces:-every WireGuard interface}, every minute ($how): no handshake for $stale s while something is sent gets $does"

if live && ! command -v wg >/dev/null 2>&1; then
    item warn "wg is not installed (wireguard-tools): the watchdog has nothing to look with"
fi

exit 0
