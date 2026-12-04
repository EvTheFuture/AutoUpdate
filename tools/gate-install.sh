#!/bin/sh
# gate-install.sh - an install asked for through the gate
#
# Usage: sh tools/gate-install.sh SETTINGS [WORD...]
#
# Run as root by autoupgrade-gate-root, in a build whose signature it has
# just verified. The words and the settings come from the control center
# and are not trusted: every word must be one of the list below, every
# setting a known one, and a value never reaches a shell: it is written
# as KEY="value" by this script, with what a shell would act on quoted.
#
# Words:
#   sched=HH:MM|on|off        the daily run (install.sh)
#   sched-default=HH:MM|off   the same, for a host without a configuration
#   defaults=1                apply the "default" settings on such a host
#   deps=1 xennet=1 lbu=1     dependencies, Xen network helpers, lbu commit
#   check=1|2                 the check (2: the whole report)
#   notify=1                  a test notification
#   run=FLAG,FLAG             a run: dry-run, no-reboot, reboot-if-needed,
#                             release-upgrade, no-notify, verbose; "now"
#                             for a run without flags
#   host=NAME fqdn=NAME address=ADDR   for <host>, <fqdn>, <address>
#   snapshot=NAME+HOST,...    the snapshots the control center had taken
#                             of this host before its release upgrade,
#                             each with the host that holds it
#   dom0=NAME:FORMATS:HV      a Xen guest: its dom0, the kernel
#                             compressions that one loads itself (comma
#                             separated) and the hypervisor it saw
#
# SETTINGS, a line each:
#   setting KEY VALUE         a setting of autoupgrade.conf
#   secret KEY VALUE          one of the secrets file
#   default KEY VALUE         a common setting (see defaults=1)
#
# Not through the gate: removing autoupgrade, whole configuration files,
# and the settings named in root_only below. A root deploy does those.

set -eu
LC_ALL=C
export LC_ALL
umask 077

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$top"

# Settings that widen what the gate reaches: which files a backup reads
root_only="BACKUP_PATHS BACKUP_EXTRA"

# refuse TEXT - say why and end; nothing was installed
refuse() {
    echo "gate: refused: $1" >&2
    exit 64
}

settings=${1:-}

if [ -z "$settings" ] || [ ! -f "$settings" ]; then
    refuse "no settings file"
fi

shift

HD_UNINSTALL=0
HD_INSTALL_ARGS=""
HD_SCHED_DEFAULT=""
HD_CONFIGURE=0
HD_DEFAULTS=0
HD_INSTALL_DEPS=0
HD_XEN_NET=0
HD_LBU_COMMIT=0
HD_RUN_CHECK=0
HD_TEST_NOTIFY=0
HD_RUN_NOW=0
HD_RUN_FLAGS=""
AU_TAG_HOST=""
AU_TAG_FQDN=""
AU_TAG_ADDRESS=""
HD_XEN_DOM0=""
HD_SNAPSHOT_NOTE=""

# is_time TEXT - HH:MM
is_time() {
    case "$1" in
    [01][0-9]:[0-5][0-9] | 2[0-3]:[0-5][0-9]) return 0 ;;
    esac

    return 1
}

for word in "$@"; do

    case "$word" in
    sched=on) HD_INSTALL_ARGS="--schedule" ;;
    sched=off) HD_INSTALL_ARGS="--no-schedule" ;;
    sched=*)
        is_time "${word#sched=}" || refuse "sched takes HH:MM, on or off"
        HD_INSTALL_ARGS="--schedule-time ${word#sched=}"
        ;;
    sched-default=off) HD_SCHED_DEFAULT="--no-schedule" ;;
    sched-default=*)
        is_time "${word#sched-default=}" || refuse "sched-default takes HH:MM or off"
        HD_SCHED_DEFAULT="--schedule-time ${word#sched-default=}"
        ;;
    defaults=1) HD_DEFAULTS=1 ;;
    deps=1) HD_INSTALL_DEPS=1 ;;
    xennet=1) HD_XEN_NET=1 ;;
    lbu=1) HD_LBU_COMMIT=1 ;;
    check=1 | check=2) HD_RUN_CHECK=${word#check=} ;;
    notify=1) HD_TEST_NOTIFY=1 ;;
    run=*)
        HD_RUN_NOW=1
        flags=${word#run=}

        while [ -n "$flags" ]; do
            flag=${flags%%,*}

            case "$flags" in
            *,*) flags=${flags#*,} ;;
            *) flags="" ;;
            esac

            case "$flag" in
            now) ;;
            dry-run | no-reboot | reboot-if-needed | release-upgrade | no-notify | verbose)
                HD_RUN_FLAGS="${HD_RUN_FLAGS:+$HD_RUN_FLAGS }--$flag"
                ;;
            *) refuse "not a flag of a run" ;;
            esac
        done
        ;;
    host=*) AU_TAG_HOST=${word#host=} ;;
    fqdn=*) AU_TAG_FQDN=${word#fqdn=} ;;
    address=*) AU_TAG_ADDRESS=${word#address=} ;;
    snapshot=*)
        case "${word#snapshot=}" in
        '' | *[!A-Za-z0-9._:/@+,-]*) refuse "snapshot takes NAME+HOST,NAME+HOST" ;;
        esac

        HD_SNAPSHOT_NOTE=${word#snapshot=}
        ;;
    dom0=*)
        case "${word#dom0=}" in
        *[!A-Za-z0-9._,:-]* | *:*:*:* | :* | *: | *::*) refuse "dom0 takes NAME:FORMATS:HV" ;;
        *:*:*) HD_XEN_DOM0=$(printf '%s' "${word#dom0=}" | tr ':' ' ') ;;
        *) refuse "dom0 takes NAME:FORMATS:HV" ;;
        esac
        ;;
    *) refuse "not a word of an install" ;;
    esac
done

# The settings: known names only, written here
if [ "$(wc -c <"$settings")" -gt 65536 ]; then
    refuse "the settings are too long"
fi

# known KEY - a setting this build has
known() {
    [ "$1" = SMTP_PASSWORD ] || grep -q "^$1=" etc/autoupgrade.conf.example
}

rm -rf deploy
mkdir -p deploy/settings deploy/secret deploy/defaults

while IFS= read -r line || [ -n "$line" ]; do

    if [ -z "$line" ]; then
        continue
    fi

    kind=${line%% *}
    rest=${line#* }
    key=${rest%% *}

    case "$rest" in
    *" "*) value=${rest#* } ;;
    *) value="" ;;
    esac

    case "$key" in
    '' | *[!A-Z0-9_]* | [!A-Z]*) refuse "not the name of a setting" ;;
    esac

    if ! known "$key"; then
        refuse "$key is not a setting of this build"
    fi

    case " $root_only " in
    *" $key "*) refuse "$key is set by a root deploy only" ;;
    esac

    # No control characters: a value is one line of text
    if [ "$(printf '%s' "$value" | tr -d '[:cntrl:]')" != "$value" ]; then
        refuse "the value of $key has control characters"
    fi

    case "$kind" in
    setting)
        dir=settings
        HD_CONFIGURE=1
        ;;
    secret)
        dir=secret
        HD_CONFIGURE=1
        ;;
    default) dir=defaults ;;
    *) refuse "not a kind of setting" ;;
    esac

    # In double quotes, with all a shell would act on there quoted
    printf '%s="%s"\n' "$key" "$(printf '%s' "$value" | sed 's/[\\"$`]/\\&/g')" >"deploy/$dir/$key"
done <"$settings"

export HD_UNINSTALL HD_INSTALL_ARGS HD_SCHED_DEFAULT HD_CONFIGURE HD_DEFAULTS HD_INSTALL_DEPS HD_XEN_NET
export HD_LBU_COMMIT HD_RUN_CHECK HD_TEST_NOTIFY HD_RUN_NOW HD_RUN_FLAGS AU_TAG_HOST AU_TAG_FQDN AU_TAG_ADDRESS HD_XEN_DOM0 HD_SNAPSHOT_NOTE
# Stand-ins and a set-up of the gate are a root deploy's
unset HD_DEPS_CMD HD_ENTRY_CMD HD_CHECK_CMD HD_NOTIFY_CMD HD_RUN_CMD HD_GATE

# A staged gate (tests): a stand-in for the run, when one is there
if [ -n "${AU_GATE_STAGED:-}" ] && [ -n "${DESTDIR:-}" ] && [ -x "$DESTDIR/gate-test-bin/autoupgrade-run" ]; then
    HD_RUN_CMD="$DESTDIR/gate-test-bin/autoupgrade-run"
    export HD_RUN_CMD
fi

exec sh tools/host-deploy.sh
