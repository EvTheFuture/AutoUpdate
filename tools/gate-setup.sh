#!/bin/sh
# gate-setup.sh - set up the restricted way in to this host (the gate)
#
# Usage: sh tools/gate-setup.sh          (as root, in the unpacked build)
#        sh tools/gate-setup.sh --remove
#
# Run by tools/host-deploy.sh in a root deploy with HD_GATE=1. After it the
# control center reaches this host as a user that can only run
# /usr/local/libexec/autoupgrade-gate (installed by install.sh). In the
# environment:
#
#   HD_GATE_USER     the restricted user (autoupgrade)
#   HD_GATE_KEYS     the clients that may come in, with ";" between
#                    them: the addresses a key may come from (from="...")
#                    or - for any, then that public ssh key (type, key,
#                    comment)
#   HD_GATE_SIGNER   the public key builds must be signed with, one line
#   HD_GATE_OPEN     on a jump host: ADDRESS:PORT of the hosts behind it,
#                    with commas between. The keys may forward to those
#                    (ssh -L, -W, -J) and nowhere else; without it they
#                    forward nowhere
#
# It makes, and says so in lines that start with "gate:":
#   - the user, without a password, its home /etc/autoupgrade/gate owned by
#     root (the user cannot change its own authorized_keys; /etc is kept
#     on diskless Alpine and on PiKVM)
#   - one line per key in its authorized_keys: restrict, command=, and
#     from= where addresses are given; on a jump host also
#     port-forwarding with a permitopen= per host behind it
#   - one doas or sudo rule: that user may run autoupgrade-gate-root as
#     root without a password, nothing else; doas or sudo is installed
#     when the host has neither
#   - /etc/autoupgrade/allowed_signers with the signing key
# and ends with a "#gate" line for deploy.sh (the user, the host's ssh host
# key). DESTDIR stages it for tests: nothing is installed and no user made.

set -eu
LC_ALL=C
export LC_ALL

DESTDIR=${DESTDIR:-}
conf_dir="$DESTDIR/etc/autoupgrade"
home="$conf_dir/gate"
gate="/usr/local/libexec/autoupgrade-gate"
gate_root="/usr/local/libexec/autoupgrade-gate-root"
marker="$conf_dir/gate-user"
doas_rule="$DESTDIR/etc/doas.d/autoupgrade-gate.conf"
sudo_rule="$DESTDIR/etc/sudoers.d/autoupgrade-gate"

# die TEXT - say why and stop
die() {
    echo "gate-setup: $*" >&2
    exit 1
}

# have COMMAND - it is installed
have() {
    command -v "$1" >/dev/null 2>&1
}

# user_exists NAME
user_exists() {
    grep -q "^$1:" "$DESTDIR/etc/passwd" 2>/dev/null
}

# doas_conf - the file the doas rule goes into: one of its own where doas
# reads /etc/doas.d, else /etc/doas.conf
doas_conf() {
    if [ -d "$DESTDIR/etc/doas.d" ]; then
        printf '%s' "$doas_rule"
    else
        printf '%s' "$DESTDIR/etc/doas.conf"
    fi
}

# rule_remove - the doas and sudo rules of the gate, gone
rule_remove() {
    rm -f "$doas_rule" "$sudo_rule"

    if [ -f "$DESTDIR/etc/doas.conf" ] && grep -q 'autoupgrade-gate-root' "$DESTDIR/etc/doas.conf"; then
        grep -v 'autoupgrade-gate-root' "$DESTDIR/etc/doas.conf" >"$DESTDIR/etc/doas.conf.gate-new" || true
        cat "$DESTDIR/etc/doas.conf.gate-new" >"$DESTDIR/etc/doas.conf"
        rm -f "$DESTDIR/etc/doas.conf.gate-new"
    fi
}

if [ "${1:-}" = --remove ]; then
    old=""

    if [ -f "$marker" ]; then
        read -r old <"$marker" || true
    fi

    rule_remove
    rm -rf "$home"
    rm -f "$marker" "$conf_dir/gate-open" "$conf_dir/gate-root" "$conf_dir/allowed_signers" "$conf_dir/gate-build"

    case "$old" in
    '' | *[!a-z0-9_-]*) ;;
    *)
        if [ -z "$DESTDIR" ] && user_exists "$old"; then
            deluser "$old" >/dev/null 2>&1 || userdel "$old" >/dev/null 2>&1 || true
        fi

        echo "gate: removed (the user $old, its key, its rule)"
        ;;
    esac

    exit 0
fi

user=${HD_GATE_USER:-autoupgrade}
keys=${HD_GATE_KEYS:-}
signer=${HD_GATE_SIGNER:-}
open=${HD_GATE_OPEN:-}

if [ "$(id -u)" != 0 ] && [ -z "$DESTDIR" ]; then
    die "must run as root"
fi

case "$user" in
'' | *[!a-z0-9_-]* | [!a-z_]*) die "'$user' is no user name (a-z, 0-9, _ and -, a letter first)" ;;
root) die "the restricted user cannot be root" ;;
esac

if [ "${#user}" -gt 31 ]; then
    die "the user name is too long"
fi

# key_ok LINE - one public key: its type, the key, perhaps a comment
key_ok() {
    printf '%s\n' "$1" | awk '
        NR > 1 { bad = 1 }
        {
            if ($1 !~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)$/)
                bad = 1
            if ($2 !~ /^[A-Za-z0-9+\/]+=*$/ || length($2) < 60)
                bad = 1
            for (i = 3; i <= NF; i++)
                if ($i !~ /^[A-Za-z0-9._@:+-]+$/)
                    bad = 1
        }
        END { exit (bad || NR != 1) }'
}

# keys_lines - the clients of HD_GATE_KEYS, one per line
keys_lines() {
    printf '%s\n' "$keys" | tr ';' '\n' | sed 's/^[ \t]*//; s/[ \t]*$//; /^$/d'
}

key_ok "$signer" || die "HD_GATE_SIGNER is not one public ssh key (type, key, comment)"

case "$open" in
*[!A-Za-z0-9.:,_-]*) die "HD_GATE_OPEN: ADDRESS:PORT with commas between, not '$open'" ;;
esac
[ -n "$(keys_lines)" ] || die "HD_GATE_KEYS is empty: the keys that may come in, each after its addresses"

while read -r k_from k_key; do
    case "$k_from" in
    *[!A-Za-z0-9.:,*?/-]*) die "HD_GATE_KEYS: '$k_from' has a character no address list has" ;;
    esac

    key_ok "$k_key" || die "HD_GATE_KEYS: no public ssh key (type, key, comment) after the addresses $k_from"
done <<KEYS
$(keys_lines)
KEYS

# A user of that name that the gate did not make is left alone
owned=""

if [ -f "$marker" ]; then
    read -r owned <"$marker" || true
fi

if user_exists "$user" && [ "$owned" != "$user" ]; then
    die "the user $user exists here and is not the gate's: another name (GATE_USER, gate-user=)"
fi

# Another name than last time: the old user goes
if [ -n "$owned" ] && [ "$owned" != "$user" ]; then

    case "$owned" in
    *[!a-z0-9_-]*) ;;
    *)
        if [ -z "$DESTDIR" ] && user_exists "$owned"; then
            deluser "$owned" >/dev/null 2>&1 || userdel "$owned" >/dev/null 2>&1 || true
        fi

        echo "gate: the user $owned of before is removed"
        ;;
    esac
fi

# doas or sudo: what the host has, else what its system offers
how=""

if have doas; then
    how=doas
elif have sudo; then
    how=sudo
elif [ -z "$DESTDIR" ]; then

    if have apk; then
        apk add --quiet doas >/dev/null 2>&1 && how=doas
    elif have apt-get; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q sudo >/dev/null 2>&1 && how=sudo
    elif have pacman; then
        pacman -S --noconfirm --needed sudo >/dev/null 2>&1 && how=sudo
    fi

    if [ -n "$how" ]; then
        echo "gate: installed $how"
    fi
fi

# A staged set-up (tests) says which
if [ -n "$DESTDIR" ] && [ -n "${HD_GATE_HOW:-}" ]; then
    how=$HD_GATE_HOW
fi

if [ -z "$how" ]; then
    die "neither doas nor sudo is here and none could be installed"
fi

# The home: root's, so the user cannot change what its key may do
mkdir -p "$conf_dir" "$home/.ssh"

if [ "$(id -u)" = 0 ]; then
    chown 0:0 "$home" "$home/.ssh"
fi

chmod 755 "$home" "$home/.ssh"

if ! user_exists "$user" && [ -z "$DESTDIR" ]; then

    if have useradd; then
        useradd --system --home-dir /etc/autoupgrade/gate --no-create-home --shell /bin/sh \
            --comment "autoupgrade gate" "$user"
    else
        adduser -S -D -H -h /etc/autoupgrade/gate -s /bin/sh -g "autoupgrade gate" "$user"
    fi

    # No password, and not locked: sshd without PAM turns a locked user
    # away also with a key
    if have usermod; then
        usermod -p '*' "$user"
    else
        echo "$user:*" | chpasswd -e 2>/dev/null
    fi

    echo "gate: user $user created"
fi

printf '%s\n' "$user" >"$marker"
# What the keys may forward to (a jump host), for the control center to
# see whether that is still what its hosts file wants
printf '%s\n' "$open" >"$conf_dir/gate-open"
chmod 644 "$marker"

# The keys: nothing but the gate, and from its own addresses only where
# some are given.
# The file is written whole: a key that is no longer named is gone
: >"$home/.ssh/authorized_keys.new"

# A jump host: forwarding to the hosts behind it, to nothing else, and
# no listening here (permitlisten: a port nobody but root could take)
k_opts="restrict"
also=""

if [ -n "$open" ]; then
    k_opts="restrict,port-forwarding"

    # permitlisten is known since OpenSSH 7.8; an option sshd does not
    # know would turn the key away
    case "$(ssh -V 2>&1 | sed -n 's/^OpenSSH_\([0-9]*\)\.\([0-9]*\).*/\1.\2/p')" in
    [1-6].* | 7.[0-7]) ;;
    *) k_opts="$k_opts,permitlisten=\"localhost:1\"" ;;
    esac

    for o in $(printf '%s' "$open" | tr ',' ' '); do
        k_opts="$k_opts,permitopen=\"$o\""
    done

    also=" and forwards to $(printf '%s' "$open" | tr ',' ' ')"
fi

while read -r k_from k_type k_key k_name; do
    if [ "$k_from" = - ]; then
        printf '%s,command="%s" %s\n' "$k_opts" "$gate" "$k_type $k_key${k_name:+ $k_name}" >>"$home/.ssh/authorized_keys.new"
        echo "gate: a key runs the gate only$also (${k_name:-$k_type})"
    else
        printf '%s,from="%s",command="%s" %s\n' "$k_opts" "$k_from" "$gate" "$k_type $k_key${k_name:+ $k_name}" >>"$home/.ssh/authorized_keys.new"
        echo "gate: a key from $k_from runs the gate only$also (${k_name:-$k_type})"
    fi
done <<KEYS
$(keys_lines)
KEYS

chmod 644 "$home/.ssh/authorized_keys.new"
mv -f "$home/.ssh/authorized_keys.new" "$home/.ssh/authorized_keys"

# The rule: checked before it is put in place
rule_remove

if [ "$how" = doas ]; then
    conf=$(doas_conf)
    mkdir -p "${conf%/*}"
    {
        if [ "$conf" != "$doas_rule" ] && [ -f "$conf" ]; then
            cat "$conf"
        fi

        printf 'permit nopass %s as root cmd %s\n' "$user" "$gate_root"
    } >"$conf.gate-new"

    if [ -z "$DESTDIR" ] && ! doas -C "$conf.gate-new" >/dev/null 2>&1; then
        rm -f "$conf.gate-new"
        die "doas does not take the rule: nothing changed"
    fi

    chmod 600 "$conf.gate-new" 2>/dev/null || true
    mv -f "$conf.gate-new" "$conf"
else
    mkdir -p "${sudo_rule%/*}"
    printf '%s ALL=(root) NOPASSWD: %s\n' "$user" "$gate_root" >"$sudo_rule.gate-new"
    chmod 440 "$sudo_rule.gate-new"

    if [ -z "$DESTDIR" ] && have visudo && ! visudo -cf "$sudo_rule.gate-new" >/dev/null 2>&1; then
        rm -f "$sudo_rule.gate-new"
        die "sudo does not take the rule: nothing changed"
    fi

    # Without a dot in its name: sudo skips such files of sudoers.d
    mv -f "$sudo_rule.gate-new" "$sudo_rule"
fi

printf '%s\n' "$how" >"$conf_dir/gate-root"
chmod 644 "$conf_dir/gate-root"
echo "gate: $how lets $user run the gate as root, nothing else"

# The key builds are signed with
printf 'autoupgrade namespaces="autoupgrade-build" %s\n' "$signer" >"$conf_dir/allowed_signers.new"
chmod 644 "$conf_dir/allowed_signers.new"
mv -f "$conf_dir/allowed_signers.new" "$conf_dir/allowed_signers"
echo "gate: builds must be signed with $(printf '%s' "$signer" | awk '{ print $1, substr($2, length($2) - 11) ($3 != "" ? " (" $3 ")" : "") }')"

if ! have ssh-keygen && [ -z "$DESTDIR" ]; then
    echo "gate: warning: ssh-keygen is missing here, so no build can be verified: install it (openssh-keygen, openssh-client)"
fi

# For deploy.sh: what the control center needs to know of this host
hostkey=""

for f in "$DESTDIR/etc/ssh/ssh_host_ed25519_key.pub" "$DESTDIR/etc/ssh/ssh_host_ecdsa_key.pub" "$DESTDIR/etc/ssh/ssh_host_rsa_key.pub"; do

    if [ -f "$f" ]; then
        hostkey=$(awk 'NR == 1 { print $1 ":" $2 }' "$f")
        break
    fi
done

echo "#gate user=$user root=$how hostkey=${hostkey:--}"
