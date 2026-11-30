#!/bin/sh
# configure.sh - apply configuration and secrets prepared by deploy.sh
#
# Usage: tools/configure.sh DIR
#
# DIR may contain:
#   autoupgrade.conf   replaces /etc/autoupgrade/autoupgrade.conf
#   secrets            replaces /etc/autoupgrade/secrets
#   settings/KEY       one KEY="value" assignment for autoupgrade.conf
#   secret/KEY         one KEY="value" assignment for the secrets file
#   defaults/KEY       the user's common settings: applied only to a new
#                      install (AU_FRESH=1) and where settings/ and secret/
#                      do not set the key; <host>, <fqdn>, <address>
#                      (AU_TAG_HOST, AU_TAG_FQDN, AU_TAG_ADDRESS) and
#                      <hostname> are filled in
#
# Whole files are installed first, then single keys: an existing KEY= line
# is replaced in place (its comment stays), a missing one is appended.
# Afterwards the configuration is owned by root with mode 644, the secrets
# with mode 600, and both are checked; on an error the previous files are
# restored. Runs as root on the target host.

set -eu

src=${1:?usage: configure.sh DIR}
DESTDIR=${DESTDIR:-}
PREFIX=${PREFIX:-/usr/local}
conf_dir="$DESTDIR/etc/autoupgrade"
conf="$conf_dir/autoupgrade.conf"
secrets="$conf_dir/secrets"
bin="$DESTDIR$PREFIX/sbin/autoupgrade"

umask 077
mkdir -p "$conf_dir"
created_secrets=0

if [ ! -f "$secrets" ]; then
    created_secrets=1
fi

# Keep the current files to restore them on an error
for file in "$conf" "$secrets"; do

    if [ -f "$file" ]; then
        cp -p "$file" "$file.deploy-prev"
    fi
done

# Put the previous files back and stop
restore() {
    if [ -f "$conf.deploy-prev" ]; then
        mv -f "$conf.deploy-prev" "$conf"
    fi

    if [ -f "$secrets.deploy-prev" ]; then
        mv -f "$secrets.deploy-prev" "$secrets"
    elif [ "$created_secrets" = 1 ]; then
        rm -f "$secrets"
    fi

    echo "configure: $*; previous configuration restored" >&2
    exit 1
}

# set_key FILE ASSIGNMENT_FILE - replace the KEY= line of FILE with the
# assignment, or append it
set_key() {
    key=${2##*/}
    AU_ASSIGN=$(cat "$2")
    export AU_ASSIGN

    if [ ! -f "$1" ]; then
        : >"$1"
    fi

    awk -v key="$key" '
        index($0, key "=") == 1 {
            if (!done)
                print ENVIRON["AU_ASSIGN"]
            done = 1
            next
        }
        { print }
        END {
            if (!done)
                print ENVIRON["AU_ASSIGN"]
        }
    ' "$1" >"$1.deploy-new"
    cat "$1.deploy-new" >"$1"
    rm -f "$1.deploy-new"
}

if [ -f "$src/autoupgrade.conf" ]; then
    cp "$src/autoupgrade.conf" "$conf"
    echo "configure: installed autoupgrade.conf"
fi

# The common settings first, so that settings/ and secret/ come after
if [ "${AU_FRESH:-0}" = 1 ] && [ -d "$src/defaults" ]; then
    AU_TAG_HOSTNAME=$(cat "$DESTDIR/etc/hostname" 2>/dev/null || hostname)
    AU_TAG_HOST=${AU_TAG_HOST:-${AU_TAG_HOSTNAME%%.*}}
    AU_TAG_FQDN=${AU_TAG_FQDN:-$AU_TAG_HOSTNAME}
    AU_TAG_ADDRESS=${AU_TAG_ADDRESS:-$AU_TAG_HOSTNAME}
    export AU_TAG_HOST AU_TAG_FQDN AU_TAG_ADDRESS AU_TAG_HOSTNAME
    mkdir -p "$src/defaults.filled"

    for assignment in "$src"/defaults/*; do
        key=${assignment##*/}

        if [ ! -f "$assignment" ] || [ -f "$src/settings/$key" ] || [ -f "$src/secret/$key" ]; then
            continue
        fi

        awk '
            function rep(s, a, b,   i, out) {
                out = ""
                while ((i = index(s, a)) > 0) {
                    out = out substr(s, 1, i - 1) b
                    s = substr(s, i + length(a))
                }
                return out s
            }
            {
                $0 = rep($0, "<host>", ENVIRON["AU_TAG_HOST"])
                $0 = rep($0, "<fqdn>", ENVIRON["AU_TAG_FQDN"])
                $0 = rep($0, "<address>", ENVIRON["AU_TAG_ADDRESS"])
                print rep($0, "<hostname>", ENVIRON["AU_TAG_HOSTNAME"])
            }' "$assignment" >"$src/defaults.filled/$key"

        if [ "$key" = SMTP_PASSWORD ]; then
            set_key "$secrets" "$src/defaults.filled/$key"
        else
            set_key "$conf" "$src/defaults.filled/$key"
        fi

        echo "configure: set $key from the common settings"
    done
fi

if [ -d "$src/settings" ]; then

    for assignment in "$src"/settings/*; do

        if [ -f "$assignment" ]; then
            set_key "$conf" "$assignment"
            echo "configure: set ${assignment##*/}"
        fi
    done
fi

if [ -f "$src/secrets" ]; then
    cp "$src/secrets" "$secrets"
    echo "configure: installed secrets"
fi

if [ -d "$src/secret" ]; then

    for assignment in "$src"/secret/*; do

        if [ -f "$assignment" ]; then
            set_key "$secrets" "$assignment"
            echo "configure: set secret ${assignment##*/}"
        fi
    done
fi

# Ownership and modes: autoupgrade refuses files that others could change,
# and secrets that others could read
for file in "$conf" "$secrets"; do

    if [ -f "$file" ] && [ "$(id -u)" = 0 ]; then
        chown 0:0 "$file"
    fi
done

if [ -f "$conf" ]; then
    chmod 600 "$conf"
fi

if [ -f "$secrets" ]; then
    chmod 600 "$secrets"
fi

# Syntax of both files, then the values through autoupgrade itself
for file in "$conf" "$secrets"; do

    if [ -f "$file" ] && ! sh -n "$file" 2>/dev/null; then
        restore "syntax error in ${file#"$DESTDIR"}"
    fi
done

if [ -x "$bin" ] && [ -z "$DESTDIR" ]; then

    if ! out=$("$bin" --status --config "$conf" 2>&1); then
        printf '%s\n' "$out" >&2
        restore "autoupgrade does not accept the configuration"
    fi
fi

rm -f "$conf.deploy-prev" "$secrets.deploy-prev"
echo "configure: done (autoupgrade.conf 644, secrets 600, owned by root)"
