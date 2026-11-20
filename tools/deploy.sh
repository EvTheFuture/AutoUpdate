#!/bin/sh
# deploy.sh - build autoupgrade and install it on a remote host over ssh
#
# Usage: tools/deploy.sh [options] [user@]host [[user@]host ...]
#
#   --no-schedule   install without the daily timer / cron entry
#   --check         run "autoupgrade --check" on the host afterwards
#   --uninstall     remove autoupgrade from the host instead
#   -p, --port N    ssh port
#
# The script, the example files, the init files and the installer are
# streamed as a tar archive through one ssh connection into a temporary
# directory on the host, tools/install.sh runs there and the directory is
# removed. Nothing is left behind except the installed files, and an
# existing /etc/autoupgrade/autoupgrade.conf is never overwritten.
#
# The remote user is root, or a user that may run sudo. The host needs only
# sh and tar (busybox is enough). DESTDIR and INIT, when set, are passed to
# the installer to stage the files instead of installing them.

set -eu

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
ssh_cmd=${SSH:-ssh}
install_args=""
run_check=0
port=""
hosts=""

# Print the usage and exit
usage() {
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while [ $# -gt 0 ]; do

    case "$1" in
    --no-schedule | --uninstall) install_args="$install_args $1" ;;
    --check) run_check=1 ;;
    -p | --port)

        if [ $# -lt 2 ]; then
            usage 1
        fi

        port=$2
        shift
        ;;
    -h | --help) usage 0 ;;
    -*)
        echo "deploy.sh: unknown option $1" >&2
        usage 1
        ;;
    *) hosts="$hosts $1" ;;
    esac

    shift
done

if [ -z "$hosts" ]; then
    usage 1
fi

# Build once for all hosts
"$top/tools/build.sh"

# Environment for a staged install, only when set by the caller
remote_env=""

if [ -n "${DESTDIR:-}" ]; then
    remote_env="$remote_env DESTDIR='$DESTDIR'"
fi

if [ -n "${INIT:-}" ]; then
    remote_env="$remote_env INIT='$INIT'"
fi

# Runs on the host: unpack stdin into a temporary directory, install, clean
# up. sudo is used when the remote user is not root.
remote_script="set -e
if [ \"\$(id -u)\" = 0 ]; then as_root=''; else as_root='sudo'; fi
tmp=\$(mktemp -d)
trap 'rm -rf \"\$tmp\"' EXIT
tar -xf - -C \"\$tmp\"
cd \"\$tmp\"
\$as_root env $remote_env sh tools/install.sh $install_args
if [ $run_check = 1 ] && [ -z '${DESTDIR:-}' ]; then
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

    if (cd "$top" && tar -cf - dist/autoupgrade etc tools/install.sh) |
        $ssh_cmd "$@" "$host" "$remote_script"; then
        echo "==> $host: done"
    else
        echo "==> $host: FAILED" >&2
        rc=1
    fi
done

exit "$rc"
