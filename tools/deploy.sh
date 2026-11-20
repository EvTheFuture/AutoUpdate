#!/bin/sh
# deploy.sh - build autoupgrade, install and configure it on hosts over ssh
#
# Usage: tools/deploy.sh [options] [user@]host [[user@]host ...]
#
# Installation:
#   --schedule-time HH:MM  daily run at this time (default 03:15, keep it
#                          inside REBOOT_WINDOW); replaces an earlier entry
#   --no-schedule          no daily timer / cron entry, removes an existing one
#   --uninstall            remove autoupgrade from the host instead
#   --check                run "autoupgrade --check" afterwards
#   -p, --port N           ssh port
#
# Configuration (applied in this order, then mode 644 / 600, owner root):
#   --config FILE          install FILE as /etc/autoupgrade/autoupgrade.conf
#   --set KEY=VALUE        set one key in autoupgrade.conf (repeatable)
#   --secrets FILE         install FILE as /etc/autoupgrade/secrets
#   --secret KEY=VALUE     set one key in the secrets file (repeatable)
#   --ask-secret KEY       prompt for a secret without echo (repeatable)
#
# Without configuration options an existing configuration is left alone.
# Values travel inside the tar stream, never on a command line on the
# host. --secret puts the value in your shell history and the local process
# list; prefer --ask-secret or --secrets FILE.
#
# Everything is streamed as one tar archive through one ssh connection into
# a temporary directory on the host, installed there and removed. The
# remote user is root or a user allowed to use sudo; the host needs only sh
# and tar. DESTDIR and INIT, when set, stage the files instead.

set -eu

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
ssh_cmd=${SSH:-ssh}
install_args=""
run_check=0
uninstall=0
port=""
hosts=""
configure=0

# Local staging area for the configuration, readable by us only
umask 077
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/deploy/settings" "$stage/deploy/secret"

# Print the usage and exit
usage() {
    sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

# Die with a message
fail() {
    echo "deploy.sh: $*" >&2
    exit 1
}

# Keys the configuration knows, from the example file
known_keys() {
    sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' "$top/etc/autoupgrade.conf.example"
    echo SMTP_PASSWORD
}

# stage_key DIR KEY VALUE - write KEY="value" with shell quoting
stage_key() {
    case "$2" in
    '' | *[!A-Z0-9_]* | [!A-Z]*) fail "invalid key '$2'" ;;
    esac

    if ! known_keys | grep -qx "$2"; then
        fail "unknown key '$2' (see etc/autoupgrade.conf.example)"
    fi

    printf '%s="%s"\n' "$2" "$(printf '%s' "$3" | sed 's/[\\"$`]/\\&/g')" >"$stage/deploy/$1/$2"
    configure=1
}

# Split KEY=VALUE into stage_key
stage_pair() {
    case "$2" in
    *=*) stage_key "$1" "${2%%=*}" "${2#*=}" ;;
    *) fail "expected KEY=VALUE, got '$2'" ;;
    esac
}

# Read a secret from the terminal without echo
ask_secret() {
    if [ ! -t 0 ]; then
        fail "--ask-secret needs a terminal"
    fi

    printf '%s: ' "$1" >&2
    stty -echo
    IFS= read -r value || true
    stty echo
    printf '\n' >&2
    stage_key secret "$1" "$value"
}

# Next argument of an option, or fail
need_arg() {
    if [ "$1" -lt 2 ]; then
        fail "$2 needs an argument"
    fi
}

while [ $# -gt 0 ]; do

    case "$1" in
    --no-schedule) install_args="$install_args $1" ;;
    --schedule-time)
        need_arg $# "$1"

        case "$2" in
        [0-2][0-9]:[0-5][0-9]) install_args="$install_args --schedule-time $2" ;;
        *) fail "--schedule-time needs HH:MM" ;;
        esac

        shift
        ;;
    --uninstall)
        install_args="$install_args $1"
        uninstall=1
        ;;
    --check) run_check=1 ;;
    -p | --port)
        need_arg $# "$1"
        port=$2
        shift
        ;;
    --config)
        need_arg $# "$1"
        [ -f "$2" ] || fail "config file $2 not found"
        cp "$2" "$stage/deploy/autoupgrade.conf"
        configure=1
        shift
        ;;
    --secrets)
        need_arg $# "$1"
        [ -f "$2" ] || fail "secrets file $2 not found"
        cp "$2" "$stage/deploy/secrets"
        configure=1
        shift
        ;;
    --set)
        need_arg $# "$1"
        stage_pair settings "$2"
        shift
        ;;
    --secret)
        need_arg $# "$1"
        stage_pair secret "$2"
        shift
        ;;
    --ask-secret)
        need_arg $# "$1"
        ask_secret "$2"
        shift
        ;;
    -h | --help) usage 0 ;;
    -*) fail "unknown option $1 (see --help)" ;;
    *) hosts="$hosts $1" ;;
    esac

    shift
done

if [ -z "$hosts" ]; then
    usage 1
fi

if [ "$uninstall" = 1 ] && [ "$configure" = 1 ]; then
    fail "--uninstall cannot be combined with configuration options"
fi

# Build once for all hosts
"$top/tools/build.sh"
mkdir -p "$stage/dist" "$stage/tools"
cp "$top/dist/autoupgrade" "$stage/dist/"
cp -R "$top/etc" "$stage/"
cp "$top/tools/install.sh" "$top/tools/configure.sh" "$stage/tools/"

# Environment for a staged install, only when set by the caller
remote_env=""

if [ -n "${DESTDIR:-}" ]; then
    remote_env="$remote_env DESTDIR='$DESTDIR'"
fi

if [ -n "${INIT:-}" ]; then
    remote_env="$remote_env INIT='$INIT'"
fi

# Runs on the host: unpack stdin into a private temporary directory,
# install, configure, check, clean up. sudo when the user is not root.
remote_script="set -e
umask 077
if [ \"\$(id -u)\" = 0 ]; then as_root=''; else as_root='sudo'; fi
tmp=\$(mktemp -d)
trap 'rm -rf \"\$tmp\"' EXIT
tar -xf - -C \"\$tmp\"
cd \"\$tmp\"
\$as_root env $remote_env sh tools/install.sh $install_args
if [ $configure = 1 ]; then
    \$as_root env $remote_env sh tools/configure.sh \"\$tmp/deploy\"
fi
if [ $run_check = 1 ] && [ $uninstall = 0 ] && [ -z '${DESTDIR:-}' ]; then
    echo
    \$as_root /usr/local/sbin/autoupgrade --check || true
fi"

set --

if [ -n "$port" ]; then
    set -- -p "$port"
fi

rc=0

for host in $hosts; do
    echo "==> $host"

    if (cd "$stage" && tar -cf - dist etc tools deploy) | $ssh_cmd "$@" "$host" "$remote_script"; then
        echo "==> $host: done"
    else
        echo "==> $host: FAILED" >&2
        rc=1
    fi
done

exit "$rc"
