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
# Interactive:
#   --configure            read the host's current settings and ask for every
#                          setting, section by section, with the current
#                          value as default (Enter keeps it, "-" empties
#                          it). Answers are checked before anything is
#                          sent; secrets are asked without echo and kept
#                          when left empty. Shows the changes and asks
#                          before installing. One host only.
#
# Configuration (applied in this order, then mode 644 / 600, owner root):
#   --config FILE          install FILE as /etc/autoupgrade/autoupgrade.conf
#   --set KEY=VALUE        set one key in autoupgrade.conf (repeatable)
#   --secrets FILE         install FILE as /etc/autoupgrade/secrets
#   --secret KEY=VALUE     set one key in the secrets file (repeatable)
#   --ask-secret KEY       prompt for a secret without echo (repeatable)
#                          Spaces are removed from SMTP_PASSWORD.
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
interactive=0

# Local staging area for the configuration, readable by us only
umask 077
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/deploy/settings" "$stage/deploy/secret"

# Print the usage and exit
usage() {
    sed -n '2,39p' "$0" | sed 's/^# \{0,1\}//'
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

    value=$3

    # Passwords never contain spaces; app passwords are shown in groups
    if [ "$2" = SMTP_PASSWORD ]; then
        value=$(printf '%s' "$value" | tr -d ' \t')
    fi

    printf '%s="%s"\n' "$2" "$(printf '%s' "$value" | sed 's/[\\"$`]/\\&/g')" >"$stage/deploy/$1/$2"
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

# The input for questions: the terminal, or DEPLOY_TTY (tests)
open_tty() {
    if [ -n "${DEPLOY_TTY:-}" ]; then
        exec 4<"$DEPLOY_TTY"
    elif [ -r /dev/tty ]; then
        exec 4</dev/tty
    else
        fail "--configure needs a terminal"
    fi
}

# Colors for the questions, only on a terminal and without NO_COLOR
setup_colors() {
    c_head=""
    c_bold=""
    c_dim=""
    c_val=""
    c_err=""
    c_ok=""
    c_off=""

    if [ -t 2 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
        esc=$(printf '\033')
        c_head="${esc}[1;36m"
        c_bold="${esc}[1m"
        c_dim="${esc}[2m"
        c_val="${esc}[33m"
        c_err="${esc}[31m"
        c_ok="${esc}[32m"
        c_off="${esc}[0m"
    fi
}

# show_value VALUE - a value for display; empty shows as (empty)
show_value() {
    if [ -z "$1" ]; then
        printf '%s(empty)%s' "$c_dim" "$c_off"
    else
        printf '%s%s%s' "$c_val" "$1" "$c_off"
    fi
}

# ask PROMPT - read one answer from the terminal into $answer
ask() {
    printf '%s' "$1" >&2
    answer=""
    IFS= read -r answer <&4 || true

    # Answers from a file are not echoed, end the line ourselves
    if [ ! -t 4 ]; then
        printf '\n' >&2
    fi
}

# ask_hidden PROMPT - like ask, without echo on a terminal
ask_hidden() {
    printf '%s' "$1" >&2

    if [ -t 4 ]; then
        stty -echo <&4
    fi

    answer=""
    IFS= read -r answer <&4 || true

    if [ -t 4 ]; then
        stty echo <&4
    fi

    printf '\n' >&2
}

# The example config as records: S<TAB>section title, D<TAB>section text,
# C<TAB>comment line, K<TAB>key
example_records() {
    awk -v OFS='\t' '
        /^# =+$/ { rule++; next }
        rule % 2 == 1 && /^# / { title = substr($0, 3); print "S", title; in_desc = 1; next }
        /^$/ { n = 0; in_desc = 0; next }
        /^#/ {
            line = $0
            sub(/^# ?/, "", line)
            if (in_desc)
                print "D", line
            else
                buf[++n] = line
            next
        }
        /^[A-Z][A-Z0-9_]*=/ {
            key = $0
            sub(/=.*/, "", key)
            for (i = 1; i <= n; i++)
                print "C", buf[i]
            print "K", key
            n = 0
            in_desc = 0
        }
    ' "$top/etc/autoupgrade.conf.example" | awk -F '\t' '!(NR == 1 && $1 == "D")'
}

# Script run on the host: current values (newlines as \n) and the names
# of the keys in the secrets file
remote_read_script() {
    cat <<'SCRIPT'
conf=$ROOT/etc/autoupgrade/autoupgrade.conf
secrets=$ROOT/etc/autoupgrade/secrets
if [ -f "$conf" ]; then
    echo "#config"
    . "$conf"
fi
for k in $KEYS; do
    eval "isset=\${$k+x}"
    if [ "$isset" = x ]; then
        eval "v=\$$k"
        printf '%s=%s\n' "$k" "$(printf '%s' "$v" | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }')"
    fi
done
echo "#secrets"
if [ -f "$secrets" ]; then
    sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/\1/p' "$secrets"
fi
SCRIPT
}

# The default value of KEY from the example file
example_value() {
    (
        # shellcheck source=/dev/null
        . "$top/etc/autoupgrade.conf.example"
        eval "printf '%s' \"\${$1}\""
    )
}

# valid_value KEY VALUE - check one value with autoupgrade's own rules;
# prints the reason when it is refused
valid_value() {
    (
        # Load the functions only, no logging to syslog or a file
        export AU_TEST_SOURCE=1 AU_SYSLOG=0 AU_LOG_FILE=""
        # shellcheck source=/dev/null
        . "$top/dist/autoupgrade"
        config_defaults
        eval "$1=\$2"
        config_validate
    ) 2>&1 | sed -n 's/.*\[ERROR\] //p' | grep . && return 1
    return 0
}

# interactive_configure HOST - ask for every setting and stage the changes
interactive_configure() {
    open_tty
    setup_colors
    keys=$(known_keys | grep -vx SMTP_PASSWORD | tr '\n' ' ')
    printf 'Reading the current configuration of %s%s%s ...\n' "$c_bold" "$1" "$c_off" >&2

    # The remote command is expanded on the host, not here
    # shellcheck disable=SC2086,SC2016
    if ! { printf 'KEYS="%s"\nROOT="%s"\n' "$keys" "${DEPLOY_REMOTE_ROOT:-}"; remote_read_script; } |
        $ssh_cmd ${port:+-p "$port"} "$1" 'if [ "$(id -u)" = 0 ]; then sh -s; else sudo sh -s; fi' \
            >"$stage/current" 2>"$stage/current.err"; then
        cat "$stage/current.err" >&2
        fail "cannot read the configuration of $1"
    fi

    if grep -qx '#config' "$stage/current"; then
        printf '\nThe value in [brackets] is what the host uses now.\n' >&2
    else
        printf '\nNo configuration on %s yet: [brackets] show the defaults.\n' "$1" >&2
    fi

    printf '%sEnter%s keeps it, %s-%s empties it, anything else replaces it.\n' \
        "$c_bold" "$c_off" "$c_bold" "$c_off" >&2

    sed -n '/^#secrets$/,$p' "$stage/current" | sed 1d >"$stage/current-secrets"
    example_records >"$stage/records"
    asked=0
    skip=0
    fresh=1
    section=""
    changes=""
    : >"$stage/changes"

    while IFS="$(printf '\t')" read -r kind text; do

        case "$kind" in
        S)
            printf '\n\n%s== %s %s%s\n' "$c_head" "$text" \
                "$(printf '%*s' $((60 - ${#text})) '' | tr ' ' '=')" "$c_off" >&2
            section=$text
            asked=0
            skip=0
            continue
            ;;
        D)
            printf '%s\n' "${text:+  $text}" >&2
            continue
            ;;
        esac

        # The section question comes before its first setting
        if [ "$asked" = 0 ]; then
            asked=1
            fresh=1
            printf '\n' >&2
            ask "${c_bold}Change settings in \"$section\"? [Y/n]${c_off} "

            case "$answer" in
            n | N | no) skip=1 ;;
            esac
        fi

        if [ "$skip" = 1 ]; then
            continue
        fi

        # A blank line before each setting and its comment
        if [ "$fresh" = 1 ]; then
            printf '\n' >&2
            fresh=0
        fi

        if [ "$kind" = C ]; then
            printf '  %s%s%s\n' "$c_dim" "$text" "$c_off" >&2
            continue
        fi

        fresh=1

        current=$(sed -n "s/^$text=//p" "$stage/current" | head -n 1)

        if ! grep -q "^$text=" "$stage/current"; then
            current=$(example_value "$text" | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }')
        fi

        while :; do
            ask "  ${c_bold}$text${c_off} [$(show_value "$current")]: "

            case "$answer" in
            '')
                new=$current
                break
                ;;
            -) new="" ;;
            *) new=$answer ;;
            esac

            # Multi-line values are typed with \n
            if [ "$text" = WEBHOOK_HEADERS ]; then
                new=$(printf '%s' "$new" | sed 's/\\n/\
/g')
            fi

            if reason=$(valid_value "$text" "$new"); then
                break
            fi

            printf '  %snot accepted: %s%s\n' "$c_err" "$reason" "$c_off" >&2
        done

        if [ "$new" != "$current" ]; then
            stage_key settings "$text" "$new"
            changes="$changes $text"
            printf '  %s: %s -> %s\n' "$text" "$(show_value "$current")" "$(show_value "$new")" >>"$stage/changes"
        fi
    done <"$stage/records"

    printf '\n\n%s== Secrets %s%s\n' "$c_head" "$(printf '%*s' 53 '' | tr ' ' '=')" "$c_off" >&2
    printf '  Stored in /etc/autoupgrade/secrets (mode 600). Typing is not shown;\n' >&2
    printf '  spaces are removed, so an app password can be pasted as shown.\n\n' >&2
    printf '  %sPassword for SMTP_USER at SMTP_URL (submission)%s\n' "$c_dim" "$c_off" >&2

    if grep -qx SMTP_PASSWORD "$stage/current-secrets"; then
        ask_hidden "  ${c_bold}SMTP_PASSWORD${c_off} [${c_val}set${c_off}, Enter keeps it, - removes it]: "
    else
        ask_hidden "  ${c_bold}SMTP_PASSWORD${c_off} [$(show_value "")]: "
    fi

    case "$answer" in
    '') ;;
    -)
        stage_key secret SMTP_PASSWORD ""
        changes="$changes SMTP_PASSWORD"
        printf '  SMTP_PASSWORD: removed\n' >>"$stage/changes"
        ;;
    *)
        stage_key secret SMTP_PASSWORD "$answer"
        changes="$changes SMTP_PASSWORD"
        printf '  SMTP_PASSWORD: new value (hidden)\n' >>"$stage/changes"
        ;;
    esac

    printf '\n\n%s== Summary %s%s\n' "$c_head" "$(printf '%*s' 53 '' | tr ' ' '=')" "$c_off" >&2

    if [ -z "$changes" ]; then
        printf '  No changes; the configuration on %s stays as it is.\n' "$1" >&2
    else
        printf '  %sChanges:%s\n' "$c_ok" "$c_off" >&2
        sed 's/^/  /' "$stage/changes" >&2
    fi

    printf '\n' >&2
    ask "${c_bold}Install and apply on $1 now? [Y/n]${c_off} "

    case "$answer" in
    n | N | no)
        echo "Nothing done." >&2
        exit 0
        ;;
    esac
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
    --configure) interactive=1 ;;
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

if [ "$interactive" = 1 ]; then
    # shellcheck disable=SC2086
    set -- $hosts

    if [ $# -ne 1 ]; then
        fail "--configure works on one host at a time"
    fi

    "$top/tools/build.sh" >/dev/null
    interactive_configure "$1"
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
