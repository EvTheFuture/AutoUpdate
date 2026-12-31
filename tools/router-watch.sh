#!/bin/sh
# router-watch.sh - put the WireGuard watchdog on an OpenWrt router, or
# take it away (run there as root by tools/deploy.sh --set WG_WATCH=...)
#
# Usage: router-watch.sh FILE
#   FILE   the watchdog (extras/wg-watch/wg-watch)
#
# In the environment, each only when it is to be changed:
#   RW_WATCH        yes: put it there, no: take it away
#   RW_INTERFACES   the interfaces to watch, with spaces between; empty
#                   for all of them
#   RW_STALE        seconds without a handshake before one can be stuck
#   RW_ACTION       both, rebind or restart
# Without RW_WATCH the others are changed on a router that has it.
#
# It makes, and nothing else:
#   /usr/local/libexec/autoupgrade-wg-watch   the watchdog
#   /etc/autoupgrade/wg-watch                 its settings
#   /etc/crontabs/root       a line that runs it every minute
#   /etc/sysupgrade.conf     a line for each of the two files, and for the
#                            crontab when sysupgrade does not keep it
#                            anyway: all of it stays over an upgrade
# and ends with every file it changed and how, or says that nothing had to
# be changed, and then with all that it has on the router. ROOT prefixes
# every path (tests).
set -eu
LC_ALL=C
export LC_ALL

ROOT=${ROOT:-}
src=${1:?usage: router-watch.sh FILE}
bin=/usr/local/libexec/autoupgrade-wg-watch
own=/etc/autoupgrade/wg-watch
tab=/etc/crontabs/root
kept=/etc/sysupgrade.conf
line="* * * * * $bin >/dev/null 2>&1"
changes=""

# die TEXT - say why and stop
die() {
    echo "router-watch: $*" >&2
    exit 1
}

# did TEXT - one more thing that was changed here, for the list at the end
did() {
    changes="$changes
router:   $*"
}

# live - on a real router: services are told, not only files written
live() {
    [ -z "$ROOT" ]
}

# has_line FILE LINE - FILE has exactly that line
has_line() {
    [ -f "$ROOT$1" ] && grep -qxF -- "$2" "$ROOT$1"
}

# add_line FILE LINE - at the end of FILE, when it is not there
add_line() {
    if has_line "$1" "$2"; then
        return 0
    fi

    mkdir -p "$(dirname "$ROOT$1")"

    # A last line without its newline would take the new one with it
    if [ -s "$ROOT$1" ] && [ -n "$(tail -c 1 "$ROOT$1")" ]; then
        echo >>"$ROOT$1"
    fi

    printf '%s\n' "$2" >>"$ROOT$1"
    did "$1: added the line: $2"
}

# drop_line FILE LINE - that line out of FILE, the rest as it is
drop_line() {
    if ! has_line "$1" "$2"; then
        return 0
    fi

    grep -vxF -- "$2" "$ROOT$1" >"$ROOT$1.rw" || true
    cat "$ROOT$1.rw" >"$ROOT$1"
    rm -f "$ROOT$1.rw"
    did "$1: removed the line: $2"
}

# setting KEY DEFAULT - a value of the watchdog's settings here now
setting() {
    if [ -f "$ROOT$own" ] && grep -q "^$1=" "$ROOT$own"; then
        sed -n "s/^$1=//p" "$ROOT$own" | tail -n 1
    else
        echo "$2"
    fi
}

# cron_again - cron reads its table when it starts
cron_again() {
    if live; then
        /etc/init.d/cron enable >/dev/null 2>&1 || true
        /etc/init.d/cron restart >/dev/null 2>&1 || true
    fi

    did "cron: started again, so that it reads its table"
}

# show - what was changed, and all that this has here now
show() {
    if [ -z "$changes" ]; then
        echo "router: nothing had to be changed: it is all as it was"
    else
        echo "router: changed on this router, and nothing else:$changes"
    fi

    has=""

    for f in "$bin" "$own"; do

        if [ -f "$ROOT$f" ]; then
            has="$has
router:   $f"
        fi

        if has_line "$kept" "$f"; then
            has="$has
router:   $kept: the line: $f"
        fi
    done

    if has_line "$tab" "$line"; then
        has="$has
router:   $tab: the line: $line"
    fi

    if [ -n "$has" ]; then
        echo "router: all that the WireGuard watchdog has on this router:$has"
    else
        echo "router: nothing of the WireGuard watchdog is on this router"
    fi
}

if live && [ "$(id -u)" != 0 ]; then
    die "this needs root on the router"
fi

if [ "${RW_WATCH-}" = no ]; then
    had=0

    if has_line "$tab" "$line"; then
        drop_line "$tab" "$line"
        cron_again
    fi

    for f in "$bin" "$own"; do

        if [ -f "$ROOT$f" ]; then
            rm -f "$ROOT$f"
            did "$f: removed"
            had=1
        fi

        drop_line "$kept" "$f"

        # The directory was made for it, when nothing else is in it
        if [ "$had" = 1 ]; then
            rmdir "$(dirname "$ROOT$f")" 2>/dev/null || true
        fi
    done

    if [ "$had" = 1 ]; then
        rmdir "$ROOT/usr/local" 2>/dev/null || true
    fi

    rm -rf "$ROOT/run/autoupgrade-wg-watch" "$ROOT/var/run/autoupgrade-wg-watch"
    show
    exit 0
fi

if [ "${RW_WATCH-}" != yes ] && [ ! -f "$ROOT$own" ]; then
    die "the WireGuard watchdog is not on this router: WG_WATCH=yes puts it there"
fi

if live && ! command -v wg >/dev/null 2>&1; then
    die "wg is not on this router (the package wireguard-tools): there is nothing to watch"
fi

interfaces=${RW_INTERFACES-$(setting interfaces "")}
interfaces=$(printf '%s' "$interfaces" | tr -s ' ,' ',,' | sed 's/^,//; s/,$//')
stale=${RW_STALE-$(setting stale 180)}
action=${RW_ACTION-$(setting action both)}

case "$interfaces" in
*[!A-Za-z0-9_.,-]*) die "WG_WATCH_INTERFACES takes the names of interfaces with spaces between" ;;
esac

case "$stale" in
'' | *[!0-9]*) die "WG_WATCH_STALE takes a number of seconds" ;;
esac

if [ "$stale" -lt 150 ]; then
    die "WG_WATCH_STALE is 150 or more: a tunnel in use shakes hands every two minutes"
fi

case "$action" in
both | rebind | restart) ;;
*) die "WG_WATCH_ACTION is both, rebind or restart" ;;
esac

# The files, written beside and moved: cron may run it at any time
new=$(printf 'interfaces=%s\nstale=%s\naction=%s\nnotify=no' "$interfaces" "$stale" "$action")

if ! cmp -s "$src" "$ROOT$bin"; then

    if [ -f "$ROOT$bin" ]; then
        did "$bin: replaced by the one of this version"
    else
        did "$bin: created"
    fi

    mkdir -p "$(dirname "$ROOT$bin")"
    cp "$src" "$ROOT$bin.new"
    chmod 755 "$ROOT$bin.new"
    mv -f "$ROOT$bin.new" "$ROOT$bin"
fi

if [ "$(cat "$ROOT$own" 2>/dev/null)" != "$new" ]; then

    if [ -f "$ROOT$own" ]; then
        did "$own: changed to $(printf '%s' "$new" | tr '\n' ' ')"
    else
        did "$own: created with $(printf '%s' "$new" | tr '\n' ' ')"
    fi

    mkdir -p "$(dirname "$ROOT$own")"
    printf '%s\n' "$new" >"$ROOT$own.new"
    chmod 644 "$ROOT$own.new"
    mv -f "$ROOT$own.new" "$ROOT$own"
fi

add_line "$kept" "$bin"
add_line "$kept" "$own"

if ! has_line "$tab" "$line"; then
    add_line "$tab" "$line"
    cron_again
fi

if command -v sysupgrade >/dev/null 2>&1 && ! sysupgrade -l 2>/dev/null | grep -qx "$tab"; then
    add_line "$kept" "$tab"
fi

show

# At level 5 and below cron writes a line to the log for every run, and
# the log of a router is small
level=$(uci -q get "system.@system[0].cronloglevel" 2>/dev/null || true)

if [ -z "$level" ]; then
    level=$(sed -n 's/.*loglevel:-\([0-9][0-9]*\).*/\1/p' "$ROOT/etc/init.d/cron" 2>/dev/null | head -n 1)
fi

case "$level" in
'' | *[!0-9]*) ;;
*)
    if [ "$level" -le 5 ]; then
        echo "router: cron writes every run to the log here, a line a minute. Quieter, if you want: uci set system.@system[0].cronloglevel=7; uci commit system; /etc/init.d/cron restart"
    fi
    ;;
esac
