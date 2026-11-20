#!/bin/sh
# deploy.sh - build autoupgrade, install and configure it on hosts over ssh
#
# Usage: tools/deploy.sh [options] [user@]host [[user@]host ...]
#
# Installation:
#   --schedule-time HH:MM  daily run at this time (keep it inside
#                          REBOOT_WINDOW); without it a new install runs at
#                          03:15 and an update keeps the current schedule
#   --no-schedule          no daily timer / cron entry, removes an existing one
#   --uninstall            remove autoupgrade from the host instead
#   --check                run "autoupgrade --check" afterwards
#   -p, --port N           ssh port
#
# Interactive:
#   --configure            menus over the host's current settings: pick a
#                          topic (Reporting, Schedule and reboots, ...),
#                          then a setting, or type a setting name. Values
#                          are checked before anything is sent; the
#                          password is typed without echo. "a" applies
#                          the changes and installs, "q" quits. One host.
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

    if ! IFS= read -r answer <&4; then
        answer_eof=1
    fi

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
# U<TAB>subsection, C<TAB>comment line, K<TAB>key
example_records() {
    awk -v OFS='\t' '
        /^# =+$/ { rule++; next }
        rule % 2 == 1 && /^# / { title = substr($0, 3); print "S", title; in_desc = 1; next }
        /^# --- .* ---$/ { name = $0; sub(/^# --- /, "", name); sub(/ ---$/, "", name); print "U", name; n = 0; in_desc = 0; next }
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
# Daily run: root crontab line (OpenRC) or the enabled systemd timer
cron=$ROOT/etc/crontabs/root
timer=$ROOT/etc/systemd/system/autoupgrade.timer
sched=""
if [ -f "$cron" ] && grep -q "$PREFIX/sbin/autoupgrade" "$cron"; then
    sched=$(grep "$PREFIX/sbin/autoupgrade" "$cron" | awk 'NR == 1 { printf "%02d:%02d", $2, $1 }')
elif [ -e "$ROOT/etc/systemd/system/timers.target.wants/autoupgrade.timer" ]; then
    sched=$(sed -n 's/^OnCalendar=[^ ]* \([0-9][0-9]:[0-9][0-9]\).*/\1/p' "$timer")
elif [ -x "$ROOT$PREFIX/sbin/autoupgrade" ]; then
    sched=off
fi
echo "#schedule $sched"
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

# Menu of the configuration: categories, each with the sections of the
# example config; sections with "# --- Name ---" markers get a submenu
category_of() {
    case "$1" in
    Notifications*) echo "Reporting" ;;
    Reboots*) echo "Schedule and reboots" ;;
    Packages* | Service* | Docker* | Release*) echo "Updates" ;;
    Kernel* | Diskless* | Xen*) echo "Kernel and boot" ;;
    Disk*) echo "Disk space and logs" ;;
    *) echo "Other" ;;
    esac
}

# Short description of a category for the main menu
category_hint() {
    case "$1" in
    Reporting) echo "email, mail server, webhook" ;;
    "Schedule and reboots") echo "daily run time, reboot policy and window" ;;
    Updates) echo "packages, service restarts, Docker, release upgrades" ;;
    "Kernel and boot") echo "kernel checks, fallback, diskless, Xen" ;;
    "Disk space and logs") echo "free space limits, log retention" ;;
    esac
}

# menu_load - turn the example config into the files the menus read:
# sections (index, title, category), subs (section, name), keys (key,
# section, sub), help/KEY (comments) and desc/INDEX (section text)
menu_load() {
    mkdir -p "$stage/help" "$stage/desc" "$stage/pending"
    : >"$stage/sections"
    : >"$stage/subs"
    : >"$stage/keys"
    sec=0
    sub=""
    tab=$(printf '\t')

    while IFS="$tab" read -r kind text; do

        case "$kind" in
        S)
            sec=$((sec + 1))
            sub=""
            printf '%s\t%s\t%s\n' "$sec" "$text" "$(category_of "$text")" >>"$stage/sections"
            : >"$stage/desc/$sec"
            : >"$stage/help.next"
            ;;
        D) printf '%s\n' "$text" >>"$stage/desc/$sec" ;;
        U)
            sub=$text
            printf '%s\t%s\n' "$sec" "$sub" >>"$stage/subs"
            ;;
        C) printf '%s\n' "$text" >>"$stage/help.next" ;;
        K)
            mv "$stage/help.next" "$stage/help/$text"
            : >"$stage/help.next"
            printf '%s\t%s\t%s\n' "$text" "$sec" "$sub" >>"$stage/keys"

            # The SMTP password belongs next to the login, kept in secrets
            if [ "$text" = SMTP_USER ]; then
                printf 'Password for the submission login (secrets file, never shown)\n' \
                    >"$stage/help/SMTP_PASSWORD"
                printf 'SMTP_PASSWORD\t%s\t%s\n' "$sec" "$sub" >>"$stage/keys"
            fi
            ;;
        esac
    done <"$stage/records"
}

# host_value KEY - the value the host uses now (example default if unset),
# newlines as \n
host_value() {
    if grep -q "^$1=" "$stage/current"; then
        sed -n "s/^$1=//p" "$stage/current" | head -n 1
    else
        example_value "$1" | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }'
    fi
}

# value_of KEY - the value after this session's changes
value_of() {
    if [ -f "$stage/pending/$1" ]; then
        cat "$stage/pending/$1"
    else
        host_value "$1"
    fi
}

# Display of a value in a list: changed mark, secrets hidden, long values cut
value_cell() {
    _vc_mark=" "

    if [ -f "$stage/pending/$1" ]; then
        _vc_mark="${c_ok}*${c_off}"
    fi

    if [ "$1" = SMTP_PASSWORD ]; then

        if [ -s "$stage/pending/$1" ]; then
            _vc_val="(new, hidden)"
        elif [ -f "$stage/pending/$1" ]; then
            _vc_val="(removed)"
        elif grep -qx SMTP_PASSWORD "$stage/current-secrets"; then
            _vc_val="(set)"
        else
            _vc_val=""
        fi
    else
        _vc_val=$(value_of "$1")
    fi

    if [ "${#_vc_val}" -gt 44 ]; then
        _vc_val="$(printf '%s' "$_vc_val" | cut -c1-41)..."
    fi

    printf '%s %s' "$_vc_mark" "$(show_value "$_vc_val")"
}

# menu_header TITLE - a coloured title line
menu_header() {
    printf '\n%s== %s %s%s\n' "$c_head" "$1" \
        "$(printf '%*s' $((60 - ${#1})) '' | tr ' ' '=')" "$c_off" >&2
}

# menu_item KEY TEXT [HINT]
menu_item() {
    if [ -n "${3:-}" ]; then
        printf '  %s%3s)%s %-28s %s%s%s\n' "$c_bold" "$1" "$c_off" "$2" "$c_dim" "$3" "$c_off" >&2
    else
        printf '  %s%3s)%s %s\n' "$c_bold" "$1" "$c_off" "$2" >&2
    fi
}

# fit TEXT MAX - TEXT cut at a word boundary to MAX characters
fit() {
    printf '%s\n' "$1" | awk -v max="$2" '{
        sub(/ +$/, "")
        if (length($0) <= max) { print; exit }
        out = ""
        for (i = 1; i <= NF; i++) {
            if (length(out) + length($i) + 4 > max) break
            out = out (out == "" ? "" : " ") $i
        }
        print out " ..."
    }'
}

# enum_values KEY - the allowed values of a setting with a fixed choice
enum_values() {
    sed -n "s/^ *config_check_enum $1 \"\\\$$1\" //p" "$top/dist/autoupgrade" | head -n 1
}

# show_desc SECTION - the section text, once per session
show_desc() {
    if [ -s "$stage/desc/$1" ] && [ ! -f "$stage/desc/$1.shown" ]; then
        sed 's/^/  /; s/^  $//' "$stage/desc/$1" >&2
        printf '\n' >&2
        : >"$stage/desc/$1.shown"
    fi
}

# menu_choose PROMPT - read a menu choice into $answer; the end of the
# input (a closed terminal or answer file) quits without changes
menu_choose() {
    ask "$1"

    if [ "$answer_eof" = 1 ]; then
        printf '\nInput ended, nothing done.\n' >&2
        exit 1
    fi
}

# count_changes [SECTION...] - changed settings, all or in these sections
count_changes() {
    if [ $# = 0 ]; then
        _cc=$(find "$stage/pending" -type f | wc -l | tr -d ' ')
    else
        _cc=0

        for _cc_file in "$stage/pending"/*; do
            [ -f "$_cc_file" ] || continue
            _cc_key=${_cc_file##*/}
            _cc_sec=$(awk -F '\t' -v k="$_cc_key" '$1 == k { print $2 }' "$stage/keys")

            case " $* " in
            *" $_cc_sec "*) _cc=$((_cc + 1)) ;;
            esac
        done
    fi

    # The daily run time counts with the reboot settings
    if [ "${schedule_new:-}" != "${schedule_now:-}" ]; then

        case " ${*:-$schedule_section} " in
        *" $schedule_section "*) _cc=$((_cc + 1)) ;;
        esac
    fi

    if [ "$_cc" -gt 0 ]; then
        printf '(%s changed)' "$_cc"
    fi
}

# count_keys_changed KEY... - "(N changed)" for these settings
count_keys_changed() {
    _ck=0

    for _ck_key in "$@"; do

        if [ -f "$stage/pending/$_ck_key" ]; then
            _ck=$((_ck + 1))
        fi
    done

    if [ "$_ck" -gt 0 ]; then
        printf '(%s changed)' "$_ck"
    fi
}

# edit_key KEY - show the help and ask for a new value until it is accepted
edit_key() {
    menu_header "$1"
    sed 's/^/  /' "$stage/help/$1" | sed "s/^/$c_dim/; s/\$/$c_off/" >&2

    if [ "$1" = SMTP_PASSWORD ]; then
        printf '  Typing is not shown; spaces are removed (app passwords).\n' >&2
        ask_hidden "  New password (Enter keeps it, - removes it): "

        case "$answer" in
        '') ;;
        -) : >"$stage/pending/$1" ;;
        *) printf '%s' "$answer" | tr -d ' \t' >"$stage/pending/$1" ;;
        esac

        return 0
    fi

    printf '\n  Now: %s\n' "$(show_value "$(value_of "$1")")" >&2
    _ek_enum=$(enum_values "$1")
    _ek_prompt="  New value (Enter keeps it, - empties it): "

    # A fixed choice is picked by number (or typed)
    if [ -n "$_ek_enum" ]; then
        _ek_n=0

        for _ek_val in $_ek_enum; do
            _ek_n=$((_ek_n + 1))
            menu_item "$_ek_n" "$_ek_val"
        done

        _ek_prompt="  Choose (Enter keeps it): "
    fi

    while :; do
        menu_choose "$_ek_prompt"

        case "$answer" in
        '') return 0 ;;
        -) new="" ;;
        *) new=$answer ;;
        esac

        # A number picks from the list, unless it is a value itself (IP_VERSION)
        if [ -n "$_ek_enum" ]; then

            case " $_ek_enum " in
            *" $answer "*) ;;
            *)
                case "$answer" in
                *[!0-9]* | -) ;;
                *) new=$(printf '%s\n' "$_ek_enum" | tr ' ' '\n' | sed -n "${answer}p") ;;
                esac
                ;;
            esac
        fi

        # Multi-line values are typed with \n
        if [ "$1" = WEBHOOK_HEADERS ]; then
            new=$(printf '%s' "$new" | sed 's/\\n/\
/g')
        fi

        if reason=$(valid_value "$1" "$new"); then
            break
        fi

        printf '  %snot accepted: %s%s\n' "$c_err" "$reason" "$c_off" >&2
    done

    # Back to the host's value: no change any more
    if [ "$new" = "$(host_value "$1" | sed 's/\\n/\
/g')" ]; then
        rm -f "$stage/pending/$1"
    else
        printf '%s' "$new" >"$stage/pending/$1"
    fi
}

# edit_schedule - the daily run time (installation option)
edit_schedule() {
    menu_header "Daily run"
    printf '  %sWhen the daily run starts (systemd timer or root crontab). Keep it\n' "$c_dim" >&2
    printf '  inside REBOOT_WINDOW, or reboots wait for the next run in it.%s\n' "$c_off" >&2
    printf '\n  Now: %s\n' "$(show_value "$schedule_new")" >&2

    while :; do
        menu_choose "  New time HH:MM, or off (Enter keeps it): "

        case "$answer" in
        '') return 0 ;;
        off | OFF)
            schedule_new=off
            return 0
            ;;
        [0-2][0-9]:[0-5][0-9])
            schedule_new=$answer
            return 0
            ;;
        esac

        printf '  %snot accepted: use HH:MM, e.g. 03:15, or off%s\n' "$c_err" "$c_off" >&2
    done
}

# settings_menu SECTION SUB - the settings of a section (or subsection)
settings_menu() {
    _sm_title=$(awk -F '\t' -v s="$1" '$1 == s { print $2 }' "$stage/sections")

    while :; do
        menu_header "$_sm_title${2:+ / $2}"

        if [ -z "$2" ]; then
            show_desc "$1"
        fi

        awk -F '\t' -v s="$1" -v u="$2" '$2 == s && $3 == u { print $1 }' "$stage/keys" >"$stage/menu"
        _sm_n=0

        if [ "$1" = "$schedule_section" ] && [ -z "$2" ]; then
            menu_item s "Daily run time" "$([ "$schedule_new" != "$schedule_now" ] && printf '%s* %s' "$c_ok" "$c_off")$(show_value "$schedule_new")"
        fi

        while IFS= read -r _sm_key; do
            _sm_n=$((_sm_n + 1))
            menu_item "$_sm_n" "$_sm_key" "$(value_cell "$_sm_key")"
        done <"$stage/menu"

        menu_item b "Back"
        menu_choose "Choose: "

        case "$answer" in
        b | B) return 0 ;;
        s | S)
            if [ "$1" = "$schedule_section" ]; then
                edit_schedule
            fi
            ;;
        *[!0-9]*) ;;
        *)
            _sm_key=$(sed -n "${answer}p" "$stage/menu")

            if [ -n "$_sm_key" ]; then
                edit_key "$_sm_key"
            fi
            ;;
        esac
    done
}

# section_menu SECTION - subsections when the section has them
section_menu() {
    if ! awk -F '\t' -v s="$1" '$1 == s { found = 1 } END { exit !found }' "$stage/subs"; then
        settings_menu "$1" ""
        return 0
    fi

    _se_title=$(awk -F '\t' -v s="$1" '$1 == s { print $2 }' "$stage/sections")

    while :; do
        menu_header "$_se_title"

        show_desc "$1"
        awk -F '\t' -v s="$1" '$1 == s { print $2 }' "$stage/subs" >"$stage/submenu"
        _se_n=0

        while IFS= read -r _se_sub; do
            _se_n=$((_se_n + 1))
            _se_keys=$(awk -F '\t' -v s="$1" -v u="$_se_sub" '$2 == s && $3 == u { printf "%s ", $1 }' "$stage/keys")
            # The key names are words on purpose
            # shellcheck disable=SC2086
            _se_changed=$(count_keys_changed $_se_keys)
            menu_item "$_se_n" "$_se_sub" "${_se_changed:-$(fit "$_se_keys" 44)}"
        done <"$stage/submenu"

        menu_item b "Back"
        menu_choose "Choose: "

        case "$answer" in
        b | B) return 0 ;;
        *[!0-9]*) ;;
        *)
            _se_sub=$(sed -n "${answer}p" "$stage/submenu")

            if [ -n "$_se_sub" ]; then
                settings_menu "$1" "$_se_sub"
            fi
            ;;
        esac
    done
}

# category_menu CATEGORY - its sections; a single section opens directly
category_menu() {
    awk -F '\t' -v c="$1" '$3 == c { print $1 }' "$stage/sections" >"$stage/catmenu.$$"

    if [ "$(wc -l <"$stage/catmenu.$$" | tr -d ' ')" = 1 ]; then
        section_menu "$(cat "$stage/catmenu.$$")"
        return 0
    fi

    while :; do
        menu_header "$1"
        _cm_n=0

        while IFS= read -r _cm_sec; do
            _cm_n=$((_cm_n + 1))
            _cm_title=$(awk -F '\t' -v s="$_cm_sec" '$1 == s { print $2 }' "$stage/sections")
            menu_item "$_cm_n" "$(printf '%s' "$_cm_title" | sed 's/ (.*//')" "$(count_changes "$_cm_sec")"
        done <"$stage/catmenu.$$"

        menu_item b "Back"
        menu_choose "Choose: "

        case "$answer" in
        b | B) return 0 ;;
        *[!0-9]*) ;;
        *)
            _cm_sec=$(sed -n "${answer}p" "$stage/catmenu.$$")

            if [ -n "$_cm_sec" ]; then
                section_menu "$_cm_sec"
            fi
            ;;
        esac
    done
}

# review_changes - every change as old -> new
review_changes() {
    : >"$stage/changes"

    for _rc_file in "$stage/pending"/*; do
        [ -f "$_rc_file" ] || continue
        _rc_key=${_rc_file##*/}

        if [ "$_rc_key" = SMTP_PASSWORD ]; then
            _rc_new="removed"

            if [ -s "$_rc_file" ]; then
                _rc_new="new value (hidden)"
            fi

            printf '  SMTP_PASSWORD: %s\n' "$_rc_new" >>"$stage/changes"
        else
            printf '  %s: %s -> %s\n' "$_rc_key" "$(show_value "$(host_value "$_rc_key")")" \
                "$(show_value "$(cat "$stage/pending/$_rc_key")")" >>"$stage/changes"
        fi
    done

    if [ "$schedule_new" != "$schedule_now" ]; then
        printf '  daily run: %s -> %s\n' "$(show_value "$schedule_now")" "$(show_value "$schedule_new")" >>"$stage/changes"
    fi

    if [ -s "$stage/changes" ]; then
        cat "$stage/changes" >&2
    else
        printf '  No changes yet.\n' >&2
    fi
}

# jump_to KEY - edit a setting by name from the main menu
jump_to() {
    _jt_key=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')

    if awk -F '\t' -v k="$_jt_key" '$1 == k { found = 1 } END { exit !found }' "$stage/keys"; then
        edit_key "$_jt_key"
        return 0
    fi

    printf '  %sno menu item or setting "%s"%s\n' "$c_err" "$1" "$c_off" >&2
}

# interactive_configure HOST - menus over the host's current settings; the
# changes are staged like --set and --secret when they are applied
interactive_configure() {
    open_tty
    setup_colors
    answer_eof=0
    keys=$(known_keys | grep -vx SMTP_PASSWORD | tr '\n' ' ')
    printf 'Reading the current configuration of %s%s%s ...\n' "$c_bold" "$1" "$c_off" >&2

    # The remote command is expanded on the host, not here
    # shellcheck disable=SC2086,SC2016
    if ! { printf 'KEYS="%s"\nROOT="%s"\nPREFIX="%s"\n' "$keys" "${DEPLOY_REMOTE_ROOT:-}" "${PREFIX:-/usr/local}"; remote_read_script; } |
        $ssh_cmd ${port:+-p "$port"} "$1" 'if [ "$(id -u)" = 0 ]; then sh -s; else sudo sh -s; fi' \
            >"$stage/current" 2>"$stage/current.err"; then
        cat "$stage/current.err" >&2
        fail "cannot read the configuration of $1"
    fi

    sed -n '/^#secrets$/,$p' "$stage/current" | sed '1d; /^#/d' >"$stage/current-secrets"
    schedule_now=$(sed -n 's/^#schedule //p' "$stage/current")
    schedule_now=${schedule_now:-03:15}
    schedule_new=$schedule_now
    example_records >"$stage/records"
    menu_load
    schedule_section=$(awk -F '\t' '$3 == "Schedule and reboots" { print $1; exit }' "$stage/sections")
    : >"$stage/categories"

    for _ic_cat in Reporting "Schedule and reboots" Updates "Kernel and boot" "Disk space and logs" Other; do

        if awk -F '\t' -v c="$_ic_cat" '$3 == c { found = 1 } END { exit !found }' "$stage/sections"; then
            printf '%s\n' "$_ic_cat" >>"$stage/categories"
        fi
    done

    if ! grep -qx '#config' "$stage/current"; then
        printf 'No configuration on %s yet: the values shown are the defaults.\n' "$1" >&2
    fi

    while :; do
        menu_header "autoupgrade on $1"
        _ic_n=0

        while IFS= read -r _ic_cat; do
            _ic_n=$((_ic_n + 1))
            # shellcheck disable=SC2046
            _ic_changed=$(count_changes $(awk -F '\t' -v c="$_ic_cat" '$3 == c { print $1 }' "$stage/sections"))
            menu_item "$_ic_n" "$_ic_cat" "${_ic_changed:-$(category_hint "$_ic_cat")}"
        done <"$stage/categories"

        printf '\n' >&2
        menu_item r "Review changes" "$(count_changes)"
        menu_item a "Apply and install"
        menu_item q "Quit without changes"
        printf '  %sOr type a setting name, e.g. MAIL_TO%s\n' "$c_dim" "$c_off" >&2
        menu_choose "Choose: "

        case "$answer" in
        q | Q)
            echo "Nothing done." >&2
            exit 0
            ;;
        r | R)
            menu_header "Changes"
            review_changes
            ;;
        a | A) break ;;
        '') ;;
        *[!0-9]*) jump_to "$answer" ;;
        *)
            _ic_cat=$(sed -n "${answer}p" "$stage/categories")

            if [ -n "$_ic_cat" ]; then
                category_menu "$_ic_cat"
            fi
            ;;
        esac
    done

    menu_header "Apply on $1"
    review_changes

    # Stage the changes like --set and --secret
    for _ic_file in "$stage/pending"/*; do
        [ -f "$_ic_file" ] || continue
        _ic_key=${_ic_file##*/}

        if [ "$_ic_key" = SMTP_PASSWORD ]; then
            stage_key secret "$_ic_key" "$(cat "$stage/pending/$_ic_key")"
        else
            stage_key settings "$_ic_key" "$(cat "$stage/pending/$_ic_key")"
        fi
    done

    # The schedule is an installation option; the current one is kept
    case "$schedule_new" in
    off) install_args="$install_args --no-schedule" ;;
    *) install_args="$install_args --schedule-time $schedule_new" ;;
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
