#!/bin/sh
# install.sh - install or remove autoupgrade on Alpine (OpenRC, sys or
# diskless), Debian/Proxmox (systemd) and PiKVM (systemd, read-only root)
#
# Usage: tools/install.sh [--uninstall] [--no-schedule] [--schedule-time HH:MM]
#
# The daily run is scheduled at 03:15 (systemd timer or root crontab) unless
# --no-schedule is given, which also removes an existing schedule.
# --schedule-time sets another time; keep it inside REBOOT_WINDOW.
# Run "make dist" first. The config is never overwritten.
# DESTDIR stages the files without enabling anything; INIT=systemd|openrc
# picks the init system for a staged install.

set -eu

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
DESTDIR=${DESTDIR:-}
PREFIX=${PREFIX:-/usr/local}
action=install
schedule=1
sched_given=0
sched_time="03:15"

while [ $# -gt 0 ]; do

    case "$1" in
    --uninstall) action=uninstall ;;
    --no-schedule)
        schedule=0
        sched_given=1
        ;;
    --schedule)
        schedule=1
        sched_given=1
        ;;
    --schedule-time)
        sched_given=1

        # H:MM is fine too, it is written as HH:MM
        case "${2:-}" in
        [0-9]:[0-5][0-9]) sched_time="0$2" ;;
        [01][0-9]:[0-5][0-9] | 2[0-3]:[0-5][0-9]) sched_time=$2 ;;
        *)
            echo "install.sh: --schedule-time needs HH:MM (00:00-23:59)" >&2
            exit 1
            ;;
        esac

        shift
        ;;
    *)
        echo "usage: $0 [--uninstall] [--no-schedule] [--schedule-time HH:MM]" >&2
        exit 1
        ;;
    esac

    shift
done

# Without a schedule option an update keeps the current schedule: the time
# of the crontab line or timer, and no schedule when there was none
old_cron="$DESTDIR/etc/crontabs/root"
old_timer="$DESTDIR/etc/systemd/system/autoupgrade.timer"

if [ "$sched_given" = 0 ] && [ -x "$DESTDIR$PREFIX/sbin/autoupgrade" ]; then

    if [ -f "$old_cron" ] && grep -q "$PREFIX/sbin/autoupgrade" "$old_cron"; then
        sched_time=$(grep "$PREFIX/sbin/autoupgrade" "$old_cron" | awk 'NR == 1 { printf "%02d:%02d", $2, $1 }')
    elif [ -f "$old_timer" ] && [ -e "$DESTDIR/etc/systemd/system/timers.target.wants/autoupgrade.timer" ]; then
        sched_time=$(sed -n 's/^OnCalendar=[^ ]* \([0-9][0-9]:[0-9][0-9]\).*/\1/p' "$old_timer")
        sched_time=${sched_time:-03:15}
    else
        schedule=0
    fi
fi

# sched_zone - the host's time zone, with a space before it, for the
# time the daily run is said to be at (the host's own clock)
sched_zone() {
    _sz=$(date +%Z 2>/dev/null | tr -d ' ')
    printf '%s' "${_sz:+ $_sz}"
}

sched_hour=${sched_time%:*}
sched_min=${sched_time#*:}

if [ "$(id -u)" != 0 ] && [ -z "$DESTDIR" ]; then
    echo "install.sh: run as root" >&2
    exit 1
fi

if [ ! -f "$top/dist/autoupgrade" ]; then
    echo "install.sh: dist/autoupgrade missing, run: make dist" >&2
    exit 1
fi

# systemd or OpenRC, INIT=systemd|openrc overrides (packaging, tests)
if [ -n "${INIT:-}" ]; then
    init=$INIT
elif [ -d /run/systemd/system ]; then
    init=systemd
elif command -v rc-service >/dev/null 2>&1; then
    init=openrc
else
    init=none
fi

pikvm=0

if [ -d /etc/kvmd ] && [ -z "$DESTDIR" ]; then
    pikvm=1
fi

diskless=0

if [ "$(awk '$2 == "/" { t = $3 } END { print t }' /proc/mounts 2>/dev/null)" = tmpfs ] && [ -z "$DESTDIR" ]; then
    diskless=1
fi

# PiKVM: the root filesystem is read-only outside of rw ... ro. A deploy
# keeps it writable for all its steps (AU_PIKVM_RW=held)
if [ "$pikvm" = 1 ] && [ "${AU_PIKVM_RW:-}" != held ]; then
    rw
    trap 'ro' EXIT
fi

bin="$DESTDIR$PREFIX/sbin/autoupgrade"
# The gate (extras/gate): what the control center's restricted ssh key
# runs, and what a refresh asks. Harmless until a root deploy sets the
# gate up (tools/gate-setup.sh)
libexec="$DESTDIR$PREFIX/libexec"
gate_files="autoupgrade-gate autoupgrade-gate-root autoupgrade-host-info autoupgrade-host-watch"
# Bash completion: where bash-completion always looks; the copy versions
# before 0.4.43 put under PREFIX (not searched everywhere) is removed
completion="$DESTDIR/usr/share/bash-completion/completions/autoupgrade"
completion_old="$DESTDIR$PREFIX/share/bash-completion/completions/autoupgrade"
conf_dir="$DESTDIR/etc/autoupgrade"
unit_dir="$DESTDIR/etc/systemd/system"
crontab="$DESTDIR/etc/crontabs/root"
# What a run prints goes to syslog: a broken configuration or a stuck lock
# is seen there (the run's own log and notifications have the rest)
cron_line="$((1$sched_min - 100)) $((1$sched_hour - 100)) * * * $PREFIX/sbin/autoupgrade 2>&1 | logger -t autoupgrade-cron"

if [ "$action" = uninstall ]; then

    if [ "$init" = systemd ] && [ -z "$DESTDIR" ]; then
        systemctl disable --now autoupgrade.timer autoupgrade-postboot.service 2>/dev/null || true
    fi

    if [ "$init" = openrc ] && [ -z "$DESTDIR" ]; then
        rc-update del autoupgrade-postboot default >/dev/null 2>&1 || true
    fi

    rm -f "$bin" "$completion" "$completion_old" "$unit_dir/autoupgrade.service" "$unit_dir/autoupgrade.timer" \
        "$unit_dir/autoupgrade-postboot.service" "$DESTDIR/etc/local.d/autoupgrade.start" \
        "$DESTDIR/etc/init.d/autoupgrade-postboot" "$DESTDIR/etc/conf.d/autoupgrade-postboot" \
        "$DESTDIR/etc/kernel/postinst.d/zz-autoupgrade-xen-kernel"

    if [ -f "$crontab" ]; then
        grep -v "$PREFIX/sbin/autoupgrade" "$crontab" >"$crontab.tmp" || true
        cat "$crontab.tmp" >"$crontab"
        rm -f "$crontab.tmp"
    fi

    if [ "$diskless" = 1 ]; then
        lbu exclude "$PREFIX/sbin/autoupgrade" 2>/dev/null || true
        lbu exclude /usr/share/bash-completion/completions/autoupgrade 2>/dev/null || true
        lbu exclude "$PREFIX/share/bash-completion/completions/autoupgrade" 2>/dev/null || true
    fi

    for gate_file in $gate_files; do
        rm -f "$libexec/$gate_file"

        if [ "$diskless" = 1 ]; then
            lbu exclude "$PREFIX/libexec/$gate_file" 2>/dev/null || true
        fi
    done

    echo "removed autoupgrade; config and state kept in /etc/autoupgrade and /var/lib/autoupgrade"
    exit 0
fi

install -D -m 755 "$top/dist/autoupgrade" "$bin" 2>/dev/null || {
    mkdir -p "${bin%/*}"
    cp "$top/dist/autoupgrade" "$bin"
    chmod 755 "$bin"
}

# The gate, when the build has it (see above)
if [ -f "$top/extras/gate/autoupgrade-gate" ]; then
    mkdir -p "$libexec"

    # The restricted user runs the gate from there: a directory made
    # under the deploy's umask (077) was root's alone, and sshd could
    # not start the gate ("autoupgrade-gate: Permission denied")
    chmod a+rx "$libexec"

    for gate_file in autoupgrade-gate autoupgrade-gate-root; do
        cp "$top/extras/gate/$gate_file" "$libexec/$gate_file.new"

        # A staged install for tests: the gate works on that root
        if [ -n "${AU_GATE_STAGED:-}" ] && [ -n "$DESTDIR" ]; then
            sed -e "s|^GATE_ROOT=\"\"\$|GATE_ROOT=\"$DESTDIR\"|" -e "s|^GATE_INIT=\"\"\$|GATE_INIT=\"$init\"|" \
                "$top/extras/gate/$gate_file" >"$libexec/$gate_file.new"
        fi

        chmod 755 "$libexec/$gate_file.new"
        mv -f "$libexec/$gate_file.new" "$libexec/$gate_file"
    done

    if [ -f "$top/tools/host-info.sh" ]; then
        cp "$top/tools/host-info.sh" "$libexec/autoupgrade-host-info.new"
        chmod 755 "$libexec/autoupgrade-host-info.new"
        mv -f "$libexec/autoupgrade-host-info.new" "$libexec/autoupgrade-host-info"
    fi

    # What a backup of this host is made with (written into the build by
    # the control center, as host-info.sh is): the gate's "backup" runs
    # them as root
    for backup_part in settings medium volume extra; do

        if [ -f "$top/tools/host-backup-$backup_part.sh" ]; then
            cp "$top/tools/host-backup-$backup_part.sh" "$libexec/autoupgrade-host-backup-$backup_part.new"
            chmod 755 "$libexec/autoupgrade-host-backup-$backup_part.new"
            mv -f "$libexec/autoupgrade-host-backup-$backup_part.new" "$libexec/autoupgrade-host-backup-$backup_part"
        fi
    done

    # The measurements for the live view of the control center: run
    # without root, by the gate's "watch" or over ssh
    if [ -f "$top/extras/gate/autoupgrade-host-watch" ]; then
        cp "$top/extras/gate/autoupgrade-host-watch" "$libexec/autoupgrade-host-watch.new"
        chmod 755 "$libexec/autoupgrade-host-watch.new"
        mv -f "$libexec/autoupgrade-host-watch.new" "$libexec/autoupgrade-host-watch"
    fi
fi

# Bash completion, loaded by bash-completion when autoupgrade is completed
mkdir -p "${completion%/*}"
cp "$top/etc/bash-completion/autoupgrade" "$completion"
chmod 644 "$completion"

if [ "$completion_old" != "$completion" ] && [ -e "$completion_old" ]; then
    rm -f "$completion_old"

    if [ "$diskless" = 1 ]; then
        lbu exclude "$PREFIX/share/bash-completion/completions/autoupgrade" 2>/dev/null || true
    fi
fi

# Directories are only created; existing ones keep their mode
for dir in "$conf_dir" "$conf_dir/hooks" "$conf_dir/hooks/pre-upgrade.d" "$conf_dir/hooks/post-upgrade.d" \
    "$conf_dir/hooks/pre-reboot.d" "$conf_dir/hooks/post-boot.d"; do

    if [ ! -d "$dir" ]; then
        mkdir -p "$dir"
        chmod 755 "$dir"
    fi
done

# The example files are always refreshed, they belong to autoupgrade
cp "$top/etc/autoupgrade.conf.example" "$conf_dir/autoupgrade.conf.example"
chmod 644 "$conf_dir/autoupgrade.conf.example"
cp "$top/etc/secrets.example" "$conf_dir/secrets.example"
chmod 600 "$conf_dir/secrets.example"

# The configuration is created once and its content never touched again.
# It is readable by root only: WEBHOOK_URL is the credential for Home
# Assistant; an older one readable by others is made so too
if [ -e "$conf_dir/autoupgrade.conf" ]; then
    echo "kept $conf_dir/autoupgrade.conf (compare with autoupgrade.conf.example for new settings)"

    if [ -n "$(find "$conf_dir/autoupgrade.conf" -prune -perm -004 2>/dev/null)$(find "$conf_dir/autoupgrade.conf" -prune -perm -040 2>/dev/null)" ]; then
        chmod go-rwx "$conf_dir/autoupgrade.conf"
        echo "made $conf_dir/autoupgrade.conf readable by root only (it can hold WEBHOOK_URL)"
    fi
else
    cp "$top/etc/autoupgrade.conf.example" "$conf_dir/autoupgrade.conf"
    chmod 600 "$conf_dir/autoupgrade.conf"
    echo "created $conf_dir/autoupgrade.conf, edit it (MAIL_TO, REBOOT, ...)"
fi

case "$init" in
systemd)
    mkdir -p "$unit_dir"

    for unit in autoupgrade.service autoupgrade.timer autoupgrade-postboot.service; do
        cp "$top/etc/systemd/$unit" "$unit_dir/$unit"
        sed -i "s|/usr/local/sbin/autoupgrade|$PREFIX/sbin/autoupgrade|" "$unit_dir/$unit"
        chmod 644 "$unit_dir/$unit"
    done

    sed -i "s|^OnCalendar=.*|OnCalendar=*-*-* $sched_time:00|" "$unit_dir/autoupgrade.timer"

    if [ -z "$DESTDIR" ]; then
        # Not running while systemd reads the units again: that works out the
        # next run anew, and a daily run missed while the host was down would
        # start in the middle of the deploy
        systemctl stop autoupgrade.timer >/dev/null 2>&1 || true
        systemctl daemon-reload
        systemctl enable autoupgrade-postboot.service

        if [ "$schedule" = 1 ]; then
            # A timer that was stopped over 03:15 would catch up at once
            # (Persistent=true), and the deploy would race with a real
            # run: the stamp says it ran now
            mkdir -p /var/lib/systemd/timers
            touch /var/lib/systemd/timers/stamp-autoupgrade.timer
            systemctl enable autoupgrade.timer
            systemctl restart autoupgrade.timer
            echo "scheduled daily at $sched_time$(sched_zone) (autoupgrade.timer)"
        else
            systemctl disable --now autoupgrade.timer >/dev/null 2>&1 || true
            echo "not scheduled (--no-schedule)"
        fi
    fi
    ;;
openrc)
    mkdir -p "$DESTDIR/etc/init.d" "$DESTDIR/etc/conf.d"
    sed "s|/usr/local/sbin/autoupgrade|$PREFIX/sbin/autoupgrade|" \
        "$top/etc/openrc/autoupgrade-postboot.initd" >"$DESTDIR/etc/init.d/autoupgrade-postboot"
    chmod 755 "$DESTDIR/etc/init.d/autoupgrade-postboot"

    if [ ! -f "$DESTDIR/etc/conf.d/autoupgrade-postboot" ]; then
        cp "$top/etc/openrc/autoupgrade-postboot.confd" "$DESTDIR/etc/conf.d/autoupgrade-postboot"
    fi

    # Replaced by the init script in 0.3.1
    rm -f "$DESTDIR/etc/local.d/autoupgrade.start"

    if [ -z "$DESTDIR" ]; then
        rc-update add autoupgrade-postboot default >/dev/null 2>&1 || true
    fi

    # Any earlier autoupgrade line is replaced, so the time can change
    if [ -f "$crontab" ]; then
        grep -v "$PREFIX/sbin/autoupgrade" "$crontab" >"$crontab.tmp" || true
        cat "$crontab.tmp" >"$crontab"
        rm -f "$crontab.tmp"
    fi

    if [ "$schedule" = 1 ]; then
        mkdir -p "${crontab%/*}"
        touch "$crontab"
        printf '%s\n' "$cron_line" >>"$crontab"
        echo "scheduled daily at $sched_time$(sched_zone) (root crontab)"

        if [ -z "$DESTDIR" ]; then
            rc-update add crond default >/dev/null 2>&1 || true
            rc-service crond start >/dev/null 2>&1 || true
        fi
    else
        echo "not scheduled (--no-schedule)"
    fi
    ;;
*)
    echo "no systemd or OpenRC found, schedule $PREFIX/sbin/autoupgrade yourself"
    ;;
esac

# Debian kernel install hook: unpacks new kernels on Xen PV/PVH guests
# (does nothing elsewhere)
hook="$DESTDIR/etc/kernel/postinst.d/zz-autoupgrade-xen-kernel"

if [ -d "$DESTDIR/etc/kernel/postinst.d" ] || { [ -z "$DESTDIR" ] && [ -f /etc/debian_version ]; }; then
    mkdir -p "${hook%/*}"
    sed "s|/usr/local/sbin/autoupgrade|$PREFIX/sbin/autoupgrade|" \
        "$top/etc/kernel/zz-autoupgrade-xen-kernel" >"$hook"
    chmod 755 "$hook"

    # The kernels that are installed already, as the hook would have left
    # them: one that an earlier version left as packaged for a guest that
    # needs it unpacked is unpacked now, before the guest boots into it.
    # Does nothing where kernels are not unpacked
    if [ -z "$DESTDIR" ] && [ -d /sys/hypervisor ]; then

        for image in /boot/vmlinuz-*; do

            if [ -f "$image" ]; then
                "$PREFIX/sbin/autoupgrade" --decompress-kernel "$image" || true
            fi
        done
    fi
fi

# Diskless Alpine: keep the script in the apkovl. /etc is kept already, but
# of /etc/init.d only symbolic links: the service of the report after a
# boot is named too, or the next boot has its runlevel link and no script
if [ "$diskless" = 1 ]; then
    lbu include "$PREFIX/sbin/autoupgrade"

    if [ -f /etc/init.d/autoupgrade-postboot ]; then
        lbu include /etc/init.d/autoupgrade-postboot
    fi

    for gate_file in $gate_files; do

        if [ -f "$libexec/$gate_file" ]; then
            lbu include "$PREFIX/libexec/$gate_file"
        fi
    done

    lbu include /usr/share/bash-completion/completions/autoupgrade
    echo "diskless: added to lbu, run 'lbu commit' to keep it after a reboot"
fi

echo "installed $("$bin" --version)"
