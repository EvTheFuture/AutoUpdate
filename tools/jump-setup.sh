#!/bin/sh
# jump-setup.sh - a user on a jump host that can forward to the hosts
# behind it and do nothing else
#
# Usage: sh -s <tools/jump-setup.sh     (as root on the jump host; run by
#        tools/deploy.sh --jump-setup over ssh)
#        JS_REMOVE=1 takes the user and its keys away again
#
# For a jump host that is no autoupgrade host: a router (OpenWrt with
# Dropbear) or any machine with OpenSSH. A control center without root
# then goes through it as this user, not as root. In the environment:
#
#   JS_USER   the user (autoupgrade)
#   JS_KEYS   the public ssh keys that may come in, with ";" between them
#             (type, key, comment)
#   JS_OPEN   ADDRESS:PORT of the hosts behind this jump host, with commas
#             between: the keys forward to those and nowhere else
#   JS_FILES  a directory with gate, host-info.sh, host-watch, backup.sh
#             and rpcd-backup: the keys can also look at this router (its
#             release, its load, its network) and take its backup, for a
#             control center without root. The backup needs rpcd, which
#             comes with LuCI: root makes it, asked over ubus.
#             JS_OPEN may be empty then: no forwarding at all. Once set up
#             it stays when this runs again without JS_FILES
#
# It makes, and says so in lines that start with "jump:":
#   - the user, without a password, its home /etc/autoupgrade-jump owned
#     by root (the user cannot change its own authorized_keys)
#   - a line per key in its authorized_keys: a command that does nothing
#     (or, with JS_FILES, one that only looks), no terminal, no agent or
#     X11 forwarding, a permitopen= per host
#   - with JS_FILES: those files in its home, owned by root, and where
#     rpcd is /usr/libexec/rpcd/autoupgrade (rpcd-backup, what root does)
#     and /usr/share/acl.d/autoupgrade.json (that this user may ask for
#     it, and for nothing else)
#   - on OpenWrt: all of it in /etc/sysupgrade.conf, kept over an upgrade
# and ends with every file it changed on this machine and how, or says
# that nothing had to be changed, and then with all that this setup has
# on this machine, whichever run made it.
# DESTDIR stages it for tests: no user tool is run, the files are written.
set -eu
LC_ALL=C
export LC_ALL

DESTDIR=${DESTDIR:-}
user=${JS_USER:-autoupgrade}
keys=${JS_KEYS:-}
open=${JS_OPEN:-}
files=${JS_FILES:-}
home_dir="/etc/autoupgrade-jump"
home="$DESTDIR$home_dir"
passwd="$DESTDIR/etc/passwd"
root_half="/usr/libexec/rpcd/autoupgrade"
root_acl="/usr/share/acl.d/autoupgrade.json"
kept="$DESTDIR/etc/sysupgrade.conf"

# die TEXT - say why and stop
die() {
    echo "jump-setup: $*" >&2
    exit 1
}

# did TEXT - one more thing that was changed here, for the list at the end
changes=""

did() {
    changes="$changes
jump:   $*"
}

# did_show WHAT - the list of what was changed, or that nothing was
did_show() {
    if [ -z "$changes" ]; then
        echo "jump: nothing had to be changed on this machine: it is all as it was"
    else
        echo "jump: changed on this machine, and nothing else:$changes"
        echo "jump: $1"
    fi
}

# has_show - all that this setup has on this machine now, from this run
# or an earlier one: the lines of the user, its keys, the line that keeps
# them over an upgrade
has_show() {
    has=""

    for f in passwd group shadow; do
        if [ -f "$DESTDIR/etc/$f" ] && grep -q "^$user:" "$DESTDIR/etc/$f"; then
            has="$has
jump:   /etc/$f: the line: $(grep "^$user:" "$DESTDIR/etc/$f" | head -n 1)"
        fi
    done

    if [ -d "$home" ]; then
        has="$has
jump:   $home_dir/ and $home_dir/.ssh/, owned by root"
    fi

    for f in "$home_dir/gate" "$home_dir/host-info.sh" "$home_dir/host-watch" "$home_dir/backup.sh" "$root_half" "$root_acl"; do
        if [ -f "$DESTDIR$f" ]; then
            has="$has
jump:   $f"
        fi
    done

    if [ -f "$home/.ssh/authorized_keys" ]; then
        has="$has
jump:   $home_dir/.ssh/authorized_keys, with these lines:
$(sed 's/^/jump:       /' "$home/.ssh/authorized_keys")"
    fi

    for f in "$home_dir/" "$root_half" "$root_acl"; do
        if [ -f "$kept" ] && grep -qxF "$f" "$kept"; then
            has="$has
jump:   /etc/sysupgrade.conf: the line: $f"
        fi
    done

    if [ -z "$has" ]; then
        echo "jump: nothing of this setup is on this machine"
    else
        echo "jump: all that this setup has on this machine, from this run and the ones before:$has"
    fi
}

# have COMMAND - it is installed (never in a staged run)
have() {
    [ -z "$DESTDIR" ] && command -v "$1" >/dev/null 2>&1
}

# read_again - ubusd and rpcd take what changed in their directories: both
# read them again on a HUP, and nothing that is connected is cut off
read_again() {
    if [ -z "$DESTDIR" ]; then
        killall -HUP ubusd 2>/dev/null || true
        /etc/init.d/rpcd reload >/dev/null 2>&1 || true
    fi

    did "rpcd and ubusd: told to read their files again (no restart)"
}

# put_file FROM TO MODE - a file of ours at its place, said when it is new
put_file() {
    if cmp -s "$1" "$DESTDIR$2"; then
        return 1
    fi

    if [ -f "$DESTDIR$2" ]; then
        did "$2: replaced by the one of this version"
    else
        did "$2: created, owned by root"
    fi

    # A directory that was not there: for all to read, as the others
    if [ ! -d "$(dirname "$DESTDIR$2")" ]; then
        mkdir -p "$(dirname "$DESTDIR$2")"
        chmod 755 "$(dirname "$DESTDIR$2")"
    fi

    cp "$1" "$DESTDIR$2.new"
    chmod "$3" "$DESTDIR$2.new"

    if [ -z "$DESTDIR" ]; then
        chown 0:0 "$2.new"
    fi

    mv -f "$DESTDIR$2.new" "$DESTDIR$2"
}

case "$user" in
"" | *[!a-z0-9_-]* | [!a-z_]*) die "JS_USER '$user' is no user name" ;;
esac

if [ -z "$DESTDIR" ] && [ "$(id -u)" != 0 ]; then
    die "this needs root on the jump host"
fi

[ -f "$passwd" ] || die "no $passwd here"

# A user of that name that this did not make is left alone
has_home=$(awk -F : -v u="$user" '$1 == u { print $6 }' "$passwd")

if [ -n "$has_home" ] && [ "$has_home" != "$home_dir" ]; then
    die "a user $user is here already, with the home $has_home: not made by this, left alone"
fi

# JS_REMOVE=1: the keys first, then the user
if [ "${JS_REMOVE:-}" = 1 ]; then
    if [ -d "$home" ]; then
        rm -rf "$home"
        did "$home_dir/: removed, with the keys in it"
    fi

    half=0

    for f in "$root_half" "$root_acl"; do
        if [ -f "$DESTDIR$f" ]; then
            rm -f "$DESTDIR$f"
            did "$f: removed"
            half=1
        fi
    done

    if [ "$half" = 1 ]; then
        read_again
    fi

    if [ -n "$has_home" ]; then
        if have userdel; then
            userdel "$user" 2>/dev/null || true
        elif have deluser; then
            deluser "$user" 2>/dev/null || true
        fi

        for f in passwd shadow group; do
            if [ -f "$DESTDIR/etc/$f" ] && grep -q "^$user:" "$DESTDIR/etc/$f"; then
                did "/etc/$f: removed the line: $(grep "^$user:" "$DESTDIR/etc/$f" | head -n 1)"
                grep -v "^$user:" "$DESTDIR/etc/$f" >"$DESTDIR/etc/$f.jump" || true
                cat "$DESTDIR/etc/$f.jump" >"$DESTDIR/etc/$f"
                rm -f "$DESTDIR/etc/$f.jump"
            fi
        done
    fi

    for f in "$home_dir/" "$root_half" "$root_acl"; do
        if [ -f "$kept" ] && grep -qxF "$f" "$kept"; then
            did "/etc/sysupgrade.conf: removed the line: $f"
            grep -vxF "$f" "$kept" >"$kept.jump" || true
            cat "$kept.jump" >"$kept"
            rm -f "$kept.jump"
        fi
    done

    echo "jump: user $user and its keys removed"
    did_show "--jump-setup makes it again"
    has_show
    exit 0
fi

# Looking at this router: from now on, or set up by an earlier run
look=0

if [ -n "$files" ] || [ -x "$home/gate" ]; then
    look=1
fi

case "$open" in
"")
    if [ "$look" = 0 ]; then
        die "JS_OPEN is empty: nothing is behind this jump host"
    fi
    ;;
*[!A-Za-z0-9.:,_-]*) die "JS_OPEN: ADDRESS:PORT with commas between, not '$open'" ;;
esac

# keys_lines - the keys, a line each
keys_lines() {
    printf '%s\n' "$keys" | tr ';' '\n' | sed 's/^[ \t]*//; s/[ \t]*$//; /^$/d'
}

[ -n "$(keys_lines)" ] || die "JS_KEYS is empty: the keys that may come in"

while read -r k_type k_key k_rest; do
    case "$k_type" in
    ssh-* | ecdsa-* | sk-*) ;;
    *) die "JS_KEYS: '$k_type' is no type of a public ssh key" ;;
    esac

    case "$k_key$k_rest" in
    "" | *[!A-Za-z0-9+/=@._\ -]*) die "JS_KEYS: a key or its comment has a character none has" ;;
    esac
done <<KEYS
$(keys_lines)
KEYS

# Which ssh server lets them in: its words for a key that only forwards
server=${JS_SERVER:-}

if [ -z "$server" ]; then
    if have sshd || [ -x /usr/sbin/sshd ]; then
        server=openssh
    elif have dropbear || [ -x /usr/sbin/dropbear ]; then
        server=dropbear
    else
        die "neither sshd nor dropbear here"
    fi
fi

case "$server" in
openssh)
    # No command but one that does nothing, forwarding to the hosts only,
    # no listening (permitlisten is known since OpenSSH 7.8)
    opts="restrict${open:+,port-forwarding}"

    case "$(ssh -V 2>&1 | sed -n 's/^OpenSSH_\([0-9]*\)\.\([0-9]*\).*/\1.\2/p')" in
    [1-6].* | 7.[0-7]) ;;
    *) [ -z "$open" ] || opts="$opts,permitlisten=\"localhost:1\"" ;;
    esac
    ;;
dropbear)
    # permitopen came with Dropbear 2022.83; an older one would turn the
    # key away, or forward anywhere
    version=${JS_DROPBEAR:-$(dropbear -V 2>&1 | sed -n 's/^Dropbear v\([0-9]*\.[0-9]*\).*/\1/p' | head -n 1)}

    case "$version" in
    20[01]?.* | 202[01].* | 2022.[0-7]* | 2022.8[0-2]) die "Dropbear $version here cannot keep a key to the hosts behind it (permitopen, since 2022.83): a newer OpenWrt has it" ;;
    20??.*) ;;
    *) die "the version of Dropbear here is not known (dropbear -V)" ;;
    esac

    # restrict would switch forwarding off as well: each of the others
    opts="no-pty,no-agent-forwarding,no-X11-forwarding"

    if [ -z "$open" ]; then
        opts="$opts,no-port-forwarding"
    fi
    ;;
*) die "JS_SERVER is openssh or dropbear" ;;
esac

for o in $(printf '%s' "$open" | tr ',' ' '); do
    opts="$opts,permitopen=\"$o\""
done

if [ "$look" = 1 ]; then
    opts="$opts,command=\"$home_dir/gate\""
else
    opts="$opts,command=\"/bin/false\""
fi

# The shell: one the ssh server takes for a login (/etc/shells), never
# reached, since every key has its command
shell=/bin/sh

if [ -f "$DESTDIR/etc/shells" ]; then
    shell=$(awk '/^\/bin\/(a|da|ba)?sh$/ { print; exit }' "$DESTDIR/etc/shells")
    [ -n "$shell" ] || shell=$(sed -n '/^\//{p;q;}' "$DESTDIR/etc/shells")
    [ -n "$shell" ] || shell=/bin/sh
fi

if [ -z "$has_home" ]; then
    if have useradd; then
        useradd --system --home-dir "$home_dir" --no-create-home --shell "$shell" --comment "autoupgrade jump" "$user"
        usermod -p '*' "$user"
    elif have adduser && adduser --help 2>&1 | grep -q -- '-S'; then
        adduser -S -D -H -h "$home_dir" -s "$shell" -g "autoupgrade jump" "$user"
        echo "$user:*" | chpasswd -e 2>/dev/null || true
    else
        # No tool for it (OpenWrt): the lines themselves, with the first
        # free number of a system user
        id=$(cat "$passwd" "$DESTDIR/etc/group" 2>/dev/null | awk -F : '
            { used[$3] = 1 }
            END {
                for (i = 200; i < 1000; i++)
                    if (!(i in used)) {
                        print i
                        exit
                    }
            }')
        [ -n "$id" ] || die "no free number for a user between 200 and 999"
        printf '%s:x:%s:%s:autoupgrade jump:%s:%s\n' "$user" "$id" "$id" "$home_dir" "$shell" >>"$passwd"

        if [ -f "$DESTDIR/etc/group" ]; then
            printf '%s:x:%s:\n' "$user" "$id" >>"$DESTDIR/etc/group"
        fi

        # No password, and not locked: a locked user is turned away also
        # with a key
        if [ -f "$DESTDIR/etc/shadow" ]; then
            printf '%s:*:0:0:99999:7:::\n' "$user" >>"$DESTDIR/etc/shadow"
        fi
    fi

    echo "jump: user $user created"

    for f in passwd group shadow; do
        if [ -f "$DESTDIR/etc/$f" ] && grep -q "^$user:" "$DESTDIR/etc/$f"; then
            did "/etc/$f: added the line: $(grep "^$user:" "$DESTDIR/etc/$f" | head -n 1)"
        fi
    done
fi

# Its home and keys belong to root: the user reads them, no more
if [ ! -d "$home/.ssh" ]; then
    did "$home_dir/ and $home_dir/.ssh/: created, owned by root, for all to read"
fi

mkdir -p "$home/.ssh"

# What the keys can look with: before the keys that name it
if [ -n "$files" ]; then

    for f in host-info.sh host-watch backup.sh rpcd-backup gate; do
        [ -s "$files/$f" ] || die "JS_FILES has no $f"
    done

    for f in host-info.sh host-watch backup.sh gate; do
        put_file "$files/$f" "$home_dir/$f" 755 || true
    done

    # What root does for this user, and that it may ask for it. ubusd takes
    # a list only when it is root's and nobody else can write it
    if [ -d "$DESTDIR/usr/libexec/rpcd" ] || [ -x "$DESTDIR/sbin/rpcd" ]; then
        half=0
        printf '{\n\t"user": "%s",\n\t"access": {\n\t\t"autoupgrade": {\n\t\t\t"methods": [ "backup" ]\n\t\t}\n\t}\n}\n' "$user" >"$files/acl"

        if put_file "$files/rpcd-backup" "$root_half" 755; then
            half=1
        fi

        if put_file "$files/acl" "$root_acl" 644; then
            half=1
        fi

        if [ "$half" = 1 ]; then
            read_again
        fi
    else
        echo "jump: no rpcd on this router (it comes with LuCI): it is looked at, and its backup comes from a machine with root on it"
    fi
fi

# Whether the keys take its backup too
backup=0

if [ "$look" = 1 ] && [ -f "$DESTDIR$root_half" ] && [ -f "$DESTDIR$root_acl" ]; then
    backup=1
fi

: >"$home/.ssh/authorized_keys.new"

while read -r k_line; do
    printf '%s %s\n' "$opts" "$k_line" >>"$home/.ssh/authorized_keys.new"
    echo "jump: a key ${open:+forwards to $(printf '%s' "$open" | tr ',' ' ')}$([ -n "$open" ] && [ "$look" = 1 ] && echo ', ')$([ "$look" = 0 ] || echo 'looks at this router')$([ "$backup" = 0 ] || echo ', takes its backup') and does nothing else ($(printf '%s' "$k_line" | awk '{ print ($3 == "" ? $1 : $3) }'))"
done <<KEYS
$(keys_lines)
KEYS

if [ -f "$home/.ssh/authorized_keys" ] && cmp -s "$home/.ssh/authorized_keys.new" "$home/.ssh/authorized_keys"; then
    :
else
    if [ -f "$home/.ssh/authorized_keys" ]; then
        did "$home_dir/.ssh/authorized_keys: written anew, with these lines:"
    else
        did "$home_dir/.ssh/authorized_keys: created, with these lines:"
    fi

    while read -r k_line; do
        did "    $k_line"
    done <"$home/.ssh/authorized_keys.new"
fi

mv -f "$home/.ssh/authorized_keys.new" "$home/.ssh/authorized_keys"
chmod 755 "$home" "$home/.ssh"
chmod 644 "$home/.ssh/authorized_keys"

if [ -z "$DESTDIR" ]; then
    chown -R 0:0 "$home"
fi

# OpenWrt: kept over a sysupgrade, as /etc/passwd and the like are
for f in "$home_dir/" "$root_half" "$root_acl"; do
    if [ -f "$kept" ] && [ -e "$DESTDIR$f" ] && ! grep -qxF "$f" "$kept"; then
        printf '%s\n' "$f" >>"$kept"
        echo "jump: ${f%/} is kept over a sysupgrade (/etc/sysupgrade.conf)"
        did "/etc/sysupgrade.conf: added the line: $f"
    fi
done

if [ -n "$open" ]; then
    echo "jump: $user@this host forwards for $(keys_lines | wc -l | tr -d ' ') key(s), as $server lets it"
fi

if [ "$look" = 1 ]; then
    echo "jump: $(keys_lines | wc -l | tr -d ' ') key(s) can look at this router as $user, without root"
fi

if [ "$backup" = 1 ]; then
    echo "jump: they can take its backup as well, which root makes for them; its keys and passwords are in it"
fi
did_show "no service was restarted and nothing was installed; --jump-remove takes all of it away again"
has_show
