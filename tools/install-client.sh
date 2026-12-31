#!/bin/sh
# install-client.sh - install tools/deploy.sh for the users of this machine
#
# Usage: tools/install-client.sh [--prefix DIR] [--migrate|--no-migrate]
#                                [--from DIR] [--service]
#        tools/install-client.sh [--prefix DIR] --uninstall
#
# Builds autoupgrade here and installs, under PREFIX (/usr/local):
#   share/autoupgrade/     deploy.sh with all it sends to the hosts, built
#   bin/autoupgrade-deploy the command (tools/deploy.sh of the copy)
#   bin/autoupgrade-web    the control center as a web page (docs/web.md)
#   share/bash-completion/completions/autoupgrade-deploy
#
# Each user keeps the hosts file in ~/.config/autoupgrade/hosts.conf and
# the caches and the deployment log in ~/.local/state/autoupgrade
# (XDG_CONFIG_HOME and XDG_STATE_HOME move them). Run it as yourself: it
# uses sudo for PREFIX when that is not writable, and offers to copy the
# hosts/ directory of this checkout to your own directories (--migrate
# without asking, --no-migrate not at all); files already there are kept.
#
#   --prefix DIR   install under DIR (PREFIX does it too); DESTDIR stages
#   --from DIR     copy the hosts file and caches from DIR, not hosts/
#   --service      also the OpenRC service of the web control center:
#                  /etc/init.d/autoupgrade-web, and
#                  /etc/conf.d/autoupgrade-web (kept when it is there)
#                  running it as you
#   --uninstall    remove what an install put under PREFIX (your own
#                  files stay)

set -eu

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
prefix=${PREFIX:-/usr/local}
dest=${DESTDIR:-}
migrate=ask
uninstall=0
service=0
old=$top/hosts

# Print the usage and exit
usage() {
    awk 'NR > 1 && !/^#/ { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

# Die with a message
fail() {
    echo "install-client.sh: $*" >&2
    exit 1
}

while [ $# -gt 0 ]; do

    case "$1" in
    --prefix)
        [ $# -ge 2 ] || fail "--prefix needs a directory"
        prefix=$2
        shift
        ;;
    --migrate) migrate=yes ;;
    --from)
        [ $# -ge 2 ] || fail "--from needs a directory"
        old=$2
        migrate=yes
        shift
        ;;
    --no-migrate) migrate=no ;;
    --uninstall) uninstall=1 ;;
    --service) service=1 ;;
    -h | --help) usage 0 ;;
    *) fail "unknown option $1 (see --help)" ;;
    esac

    shift
done

case "$prefix" in
/*) ;;
*) fail "--prefix needs an absolute path" ;;
esac

# Under sudo the hosts would be copied to root's directories
if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$uninstall" = 0 ]; then
    fail "run it as yourself ($SUDO_USER), it uses sudo for $prefix by itself"
fi

# root_cmd - what makes a command root here: nothing for root, else sudo
# or doas, whichever there is
root_cmd() {
    if [ "$(id -u)" = 0 ]; then
        return 0
    fi

    if command -v sudo >/dev/null 2>&1; then
        echo sudo
    elif command -v doas >/dev/null 2>&1; then
        echo doas
    else
        fail "root is needed for $1, and there is neither sudo nor doas"
    fi
}

# writable DIR - true when DIR, or the nearest directory above it that
# exists, can be written to
writable() {
    _wr=$1

    while [ ! -d "$_wr" ]; do
        _wr=$(dirname "$_wr")
    done

    [ -w "$_wr" ]
}

root=$dest$prefix
etc=$dest/etc
initd=$etc/init.d/autoupgrade-web
confd=$etc/conf.d/autoupgrade-web
share=$root/share/autoupgrade
bin=$root/bin/autoupgrade-deploy
comp=$root/share/bash-completion/completions/autoupgrade-deploy

# The nearest directory that exists decides whether sudo is needed
as_root=""
_ar_dir=$root

while [ ! -d "$_ar_dir" ]; do
    _ar_dir=$(dirname "$_ar_dir")
done

if [ ! -w "$_ar_dir" ] || { [ -d "$share" ] && [ ! -w "$share" ]; } || { [ -d "$root/bin" ] && [ ! -w "$root/bin" ]; }; then

    as_root=$(root_cmd "$root")

    if [ -n "$as_root" ]; then
        echo "$root is not writable, using $as_root"
    fi
fi

if [ "$uninstall" = 1 ]; then
    $as_root rm -rf "$share" "$share.new"
    $as_root rm -f "$bin" "${bin%-deploy}-web" "$comp"
    echo "Removed autoupgrade-deploy from $root."

    # The service, when it is the one an install put there; its settings
    # stay
    if [ -f "$initd" ] && grep -q '^# autoupgrade-web - the web control center' "$initd"; then
        _er=""

        if ! writable "$etc/init.d" || [ ! -w "$initd" ]; then
            _er=$(root_cmd "$initd")
        fi

        $_er rm -f "$initd"
        echo "Removed $initd (stop it first: rc-service autoupgrade-web stop; rc-update del autoupgrade-web); $confd stays."
    fi

    echo "Your hosts file and caches stay in ~/.config/autoupgrade and ~/.local/state/autoupgrade."
    exit 0
fi

[ -f "$top/src/autoupgrade.sh" ] || fail "run it from a checkout of autoupgrade (no src/ in $top)"

"$top/tools/build.sh"
version=$(cat "$top/VERSION")
rev=$(git -C "$top" rev-parse --short HEAD 2>/dev/null || echo nogit)

# Everything is put together here first, then moved into place
umask 022
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
s=$work/share
mkdir -p "$s/dist" "$s/tools" "$s/extras" "$work/bin"
cp "$top/VERSION" "$top/README.md" "$s/"
printf '%s\n' "$rev" >"$s/REVISION"
cp "$top/dist/autoupgrade" "$s/dist/"
cp -R "$top/etc" "$s/"
cp -R "$top/extras/xen-net" "$top/extras/gate" "$top/extras/openrc" "$top/extras/wg-watch" "$s/extras/"

for _t in deploy.sh install.sh configure.sh check-report.sh xen-net-setup.sh host-deploy.sh gate-install.sh gate-setup.sh jump-setup.sh router.sh router-watch.sh wg-watch-setup.sh deploy-completion.bash; do
    cp "$top/tools/$_t" "$s/tools/"
done

cp -R "$top/web" "$s/"
rm -rf "$s/web/__pycache__"
chmod 755 "$s/tools/deploy.sh" "$s/dist/autoupgrade" "$s/web/autoupgrade-web"

cat >"$work/bin/autoupgrade-deploy" <<WRAPPER
#!/bin/sh
# autoupgrade-deploy - deploy.sh of autoupgrade $version ($rev), installed
# by tools/install-client.sh
DEPLOY_NAME=autoupgrade-deploy
export DEPLOY_NAME
exec /bin/sh '$prefix/share/autoupgrade/tools/deploy.sh' "\$@"
WRAPPER
chmod 755 "$work/bin/autoupgrade-deploy"

cat >"$work/bin/autoupgrade-web" <<WRAPPER
#!/bin/sh
# autoupgrade-web - the web control center of autoupgrade $version ($rev),
# installed by tools/install-client.sh
DEPLOY_NAME=autoupgrade-deploy
export DEPLOY_NAME
exec python3 '$prefix/share/autoupgrade/web/autoupgrade-web' "\$@"
WRAPPER
chmod 755 "$work/bin/autoupgrade-web"

# Whether this user may become root at all, before anything is changed
if [ -n "$as_root" ] && ! $as_root true; then
    fail "installing in $root needs root, and $(id -un) may not use $as_root: run it as a user who may (it installs for every user, the service account included), or with --prefix \$HOME/.local for $(id -un) alone"
fi

$as_root mkdir -p "$root/share" "$root/bin" "$(dirname "$comp")"
$as_root rm -rf "$share.new"
$as_root cp -R "$s" "$share.new"
$as_root rm -rf "$share"
$as_root mv "$share.new" "$share"
$as_root cp "$work/bin/autoupgrade-deploy" "$bin"
$as_root cp "$work/bin/autoupgrade-web" "${bin%-deploy}-web"
$as_root cp "$top/tools/deploy-completion.bash" "$comp"
echo "Installed autoupgrade-deploy $version ($rev) in $root."

# --service: the web control center as an OpenRC service, run as the
# user who installs it
if [ "$service" = 1 ]; then
    if [ -z "$dest" ] && [ ! -x /sbin/openrc-run ]; then
        fail "--service is for OpenRC, and there is no /sbin/openrc-run here (docs/web.md says how to start it otherwise)"
    fi

    _svc_user=$(id -un)

    if [ "$(id -u)" = 0 ]; then
        _svc_user=""
    fi

    sed "s|@PREFIX@|$prefix|g" "$top/extras/openrc/autoupgrade-web.initd" >"$work/initd"
    sed "s|@USER@|$_svc_user|" "$top/extras/openrc/autoupgrade-web.confd" >"$work/confd"
    chmod 755 "$work/initd"
    chmod 644 "$work/confd"
    _er=""

    if ! writable "$etc/init.d" || ! writable "$etc/conf.d" || { [ -e "$initd" ] && [ ! -w "$initd" ]; }; then
        _er=$(root_cmd "$etc")
    fi

    $_er mkdir -p "$etc/init.d" "$etc/conf.d"
    $_er cp "$work/initd" "$initd"
    echo "Installed the service: $initd"

    if [ -e "$confd" ]; then
        echo "Kept its settings: $confd"
    else
        $_er cp "$work/confd" "$confd"
        echo "Its settings: $confd (it runs as ${_svc_user:-the user you set there})"
    fi

    echo "Then: autoupgrade-web --add-user NAME (as ${_svc_user:-that user}), rc-update add autoupgrade-web default, rc-service autoupgrade-web start"
fi

# The user's own directories, and the hosts/ of this checkout copied there
conf=${XDG_CONFIG_HOME:-${HOME:-.}/.config}/autoupgrade
state=${XDG_STATE_HOME:-${HOME:-.}/.local/state}/autoupgrade
_mg_files=""

for _f in hosts.conf status.cache routes.cache deployments.log center.open; do
    _to=$state/$_f

    if [ "$_f" = hosts.conf ]; then
        _to=$conf/$_f
    fi

    if [ -f "$old/$_f" ] && [ ! -e "$_to" ]; then
        _mg_files="$_mg_files $_f"
    fi
done

if [ -n "$_mg_files" ] && [ "$migrate" = ask ]; then
    migrate=no

    if [ -t 0 ]; then
        printf 'Copy%s from %s to your own directories? [Y/n] ' "$_mg_files" "$old"
        read -r _mg_answer || _mg_answer=n

        case "$_mg_answer" in
        '' | [Yy]*) migrate=yes ;;
        esac
    else
        echo "Not copied:$_mg_files from $old (--migrate copies them)"
    fi
fi

if [ -n "$_mg_files" ] && [ "$migrate" = yes ]; then
    (umask 077 && mkdir -p "$conf" "$state")

    for _f in $_mg_files; do
        _to=$state/$_f

        if [ "$_f" = hosts.conf ]; then
            _to=$conf/$_f
        fi

        # Only the content and the time: cp -p fails where the target
        # cannot take the source's ACLs. A copy that fails leaves nothing
        if ! cp "$old/$_f" "$_to.new" || ! chmod 600 "$_to.new"; then
            rm -f "$_to.new"
            fail "could not copy $old/$_f to $_to"
        fi

        touch -r "$old/$_f" "$_to.new" 2>/dev/null || true
        mv -f "$_to.new" "$_to"
        echo "copied $old/$_f to $_to"
    done

    echo "tools/deploy.sh of the checkout uses them too now that $conf/hosts.conf exists."
fi

if [ ! -f "$conf/hosts.conf" ]; then
    echo "Your hosts go in $conf/hosts.conf (autoupgrade-deploy --help: Hosts file)."
fi
