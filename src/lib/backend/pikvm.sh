#!/bin/sh
# pikvm.sh - PiKVM OS backend: Arch Linux ARM, pacman, read-only root

# One line description of the installed release
pikvm_release() {
    _pr_kvmd=$(pacman -Q kvmd 2>/dev/null | awk '{ print $2 }')
    printf 'PiKVM OS (Arch Linux ARM), kvmd %s\n' "${_pr_kvmd:-unknown}"
}

# Directory with a private copy of the sync databases
pikvm_dbpath() {
    printf '%s\n' "$AU_RUN_DIR/pacdb"
}

# Refresh the sync databases into a private dbpath on tmpfs. The system
# databases stay untouched: no remount of the read-only root is needed and
# the system is never left in a "synced but not upgraded" state.
pikvm_refresh() {
    _pf_db=$(pikvm_dbpath)
    mkdir -p "$_pf_db" || return 1
    ln -sfn /var/lib/pacman/local "$_pf_db/local" || return 1
    pacman -Sy --dbpath "$_pf_db" --logfile /dev/null >>"$AU_LOG_FILE" 2>&1
}

# Package manager sanity checks, problems on stdout
pikvm_health() {
    if [ -e "$AU_ROOT/var/lib/pacman/db.lck" ] && ! pgrep -x pacman >/dev/null 2>&1; then
        printf 'stale pacman lock: /var/lib/pacman/db.lck\n'
        return 1
    fi

    return 0
}

# Turn "pacman -Qu" output into plan lines: action<TAB>name<TAB>old<TAB>new
pikvm_parse_qu() {
    awk -v OFS='\t' '$3 == "->" && $5 != "[ignored]" { print "upgrade", $1, $2, $4 }'
}

# Print the pending changes as plan lines. pacman -Qu exits 1 when there
# is nothing to upgrade, so its exit code is not an error signal.
pikvm_plan() {
    pacman -Qu --dbpath "$(pikvm_dbpath)" 2>>"$AU_LOG_FILE" | pikvm_parse_qu
}

# Packages whose removal must stop an upgrade
pikvm_protected_default() {
    echo "kvmd kvmd-platform-* openssh pacman systemd linux-rpi*"
}

# The package for a need of notify_needs
pikvm_dep_pkg() {
    case "$1" in
    dns) echo bind ;;
    *) echo "$1" ;;
    esac
}

# pikvm_install_pkgs PKG... - install packages, the root read-write meanwhile
pikvm_install_pkgs() {
    if ! ${AU_RW_CMD:-rw} >>"$AU_LOG_FILE" 2>&1; then
        log ERROR "cannot remount the root filesystem read-write (rw)"
        return 1
    fi

    LC_ALL=C pacman -S --needed --noconfirm "$@" >>"$AU_LOG_FILE" 2>&1
    _pi_rc=$?
    sync
    ${AU_RO_CMD:-ro} >>"$AU_LOG_FILE" 2>&1
    return "$_pi_rc"
}

# pikvm_updater - what upgrades this host: pikvm-update, PiKVM's own
# updater, where it is installed (it answers yes where a package replaces
# another one and knows PiKVM's own transitions), or pacman
# (PIKVM_UPDATER=pacman, or no pikvm-update there)
pikvm_updater() {
    if [ "${PIKVM_UPDATER:-auto}" != pacman ] && command -v "${AU_PIKVM_UPDATE_CMD:-pikvm-update}" >/dev/null 2>&1; then
        echo pikvm-update
    else
        echo pacman
    fi
}

# pikvm_upgrade_whole - true when the upgrade is everything or nothing:
# pikvm-update holds no package back
pikvm_upgrade_whole() {
    [ "$(pikvm_updater)" = pikvm-update ]
}

# pikvm_update_guard - before pikvm-update runs: it reboots (or powers off)
# by itself at its end, and when a host reboots is for autoupgrade's
# reboot rules to say. Commands of these names in $_pu_bin, first in its
# PATH, only note that it asked ($_pu_flag). --no-reboot in $_pu_opt where
# the installed pikvm-update knows it and does not power off with it (a
# version did)
pikvm_update_guard() {
    _pu_bin=$AU_TMP/pikvm-bin
    _pu_flag=$AU_TMP/pikvm-reboot-asked
    rm -rf "$_pu_bin" "$_pu_flag"
    mkdir -p "$_pu_bin"

    for _pg_w in reboot poweroff halt shutdown; do
        printf '%s\n' '#!/bin/sh' \
            "echo \"autoupgrade: $_pg_w asked for, left to autoupgrade's reboot rules\"" \
            ": >'$_pu_flag'" 'exit 0' >"$_pu_bin/$_pg_w"
    done

    _pg_sc=$(command -v systemctl 2>/dev/null || true)

    if [ -n "$_pg_sc" ]; then
        # shellcheck disable=SC2016
        printf '%s\n' '#!/bin/sh' 'for a in "$@"; do' '    case "$a" in' '    reboot | poweroff | halt | kexec)' \
            "        echo \"autoupgrade: systemctl \$a asked for, left to autoupgrade's reboot rules\"" \
            "        : >'$_pu_flag'" '        exit 0' '        ;;' '    esac' 'done' \
            "exec '$_pg_sc' \"\$@\"" >"$_pu_bin/systemctl"
    fi

    chmod 755 "$_pu_bin"/*
    _pu_opt=""
    _pg_file=$(command -v "${AU_PIKVM_UPDATE_CMD:-pikvm-update}" 2>/dev/null || true)

    # The version that powers off with it ends in: if [ -z "$_opt_no_reboot" ]
    # ... reboot, elif [ -z "$_opt_power_off" ] ... poweroff. Later ones
    # (0.45: no reboot asked first, then reboot unless power off) have
    # the second line too, with another meaning
    # shellcheck disable=SC2016
    if [ -f "$_pg_file" ] && grep -q -e '--no-reboot)' "$_pg_file" &&
        ! { grep -q '^[[:space:]]*if \[ -z "\$_opt_no_reboot" \]' "$_pg_file" &&
            grep -q 'elif \[ -z "\$_opt_power_off" \]' "$_pg_file"; }; then
        _pu_opt=--no-reboot
    fi
}

# pikvm_reboot_veto - a reason not to reboot this host now, and true: the
# KVMD configuration is not valid (kvmd -m), so KVMD would not start
# after the boot. pikvm-update checks the same before its own reboot
pikvm_reboot_veto() {
    command -v "${AU_KVMD_CMD:-kvmd}" >/dev/null 2>&1 || return 1

    if "${AU_KVMD_CMD:-kvmd}" -m >/dev/null 2>&1; then
        return 1
    fi

    echo "the KVMD configuration is not valid (kvmd -m fails), KVMD would not start after a reboot: fix it first, kvmd -m on the host says what is wrong"
}

# pikvm_kept_instead PACMANOUT - the packages pacman kept in an upgrade in
# place of a new one it dropped ("removing 'new' from target list because
# it conflicts with 'kept'"), where something then needs the new one
# itself ("unable to satisfy dependency 'new...'"); with spaces
pikvm_kept_instead() {
    awk -F "'" '
        /^warning: removing .* from target list because it conflicts with / {
            new = $2
            old = $4
            sub(/-[^-]*-[^-]*$/, "", new)
            sub(/-[^-]*-[^-]*$/, "", old)
            kept[new] = old
        }
        /unable to satisfy dependency / {
            dep = $2
            sub(/[<>=].*/, "", dep)
            needed[dep] = 1
        }
        END {
            for (new in kept)
                if ((new in needed) && !(kept[new] in done)) {
                    done[kept[new]] = 1
                    printf "%s ", kept[new]
                }
        }' "$1"
}

# pikvm_holds_nothing - the run that upgrades the held packages too, in
# the words of a message
pikvm_holds_nothing() {
    if window_closed; then
        printf 'a run with --reboot-if-needed holds nothing (REBOOT_WINDOW is closed)'
        return 0
    fi

    printf 'the run in the %s window, or one with --reboot-if-needed, holds nothing' "${REBOOT_WINDOW:-reboot}"
}

# pikvm_upgrade HELD PLANFILE - the root filesystem is read-only, so it is
# remounted with rw for the upgrade and back with ro afterwards (also on
# errors through the exit cleanup)
pikvm_upgrade() {
    if ! ${AU_RW_CMD:-rw} >>"$AU_LOG_FILE" 2>&1; then
        log ERROR "cannot remount the root filesystem read-write (rw)"
        return 1
    fi

    # Read-only again also when the run is aborted; the normal way is
    # pikvm_ro below, which tries harder and reports
    rm -f "$AU_TMP/ro-done"
    cleanup_add "[ -f '$AU_TMP/ro-done' ] || { sync; ${AU_RO_CMD:-ro} >>'$AU_LOG_FILE' 2>&1; }"
    _pu_ignore=""

    if [ -n "$1" ]; then
        _pu_ignore=$(printf '%s\n' "$1" | awk '{ $1 = $1; gsub(/ /, ","); print }')
    fi

    # The databases the plan was made from: the upgrade installs exactly
    # that. Syncing again could reach a mirror at another state (the
    # archlinuxarm.org redirector sends each request to some mirror)
    _pu_sync=-Syu

    if ls "$(pikvm_dbpath)"/sync/*.db >/dev/null 2>&1 &&
        cp -f "$(pikvm_dbpath)"/sync/*.db "$AU_ROOT/var/lib/pacman/sync/" 2>>"$AU_LOG_FILE"; then
        _pu_sync=-Su
    fi

    # The keyrings first: a package signed with a key that is newer than
    # the installed keyring is refused, as after months without an
    # upgrade. Not fatal: the upgrade itself says what is wrong
    _pu_keys=""

    if [ -n "${2:-}" ] && [ -f "$2" ]; then
        _pu_keys=$(awk -F '\t' '$2 ~ /^(archlinux|archlinuxarm)-keyring$/ { printf "%s ", $2 }' "$2")
    fi

    if [ -n "$_pu_keys" ]; then
        _pu_ksync=-S

        if [ "$_pu_sync" = -Syu ]; then
            _pu_ksync=-Sy
        fi

        # shellcheck disable=SC2086
        if LC_ALL=C pacman "$_pu_ksync" --needed --noconfirm $_pu_keys >>"$AU_LOG_FILE" 2>&1; then
            log INFO "the keyrings first: $_pu_keys"
        else
            log WARN "the keyrings could not be upgraded first ($_pu_keys), going on"
        fi
    fi

    # A package the database lists can still be missing on the mirror a
    # download is sent to (404). The redirector picks a mirror per file and
    # what was fetched stays in the cache, so each try with the same
    # databases gets further; syncing again could reach older ones
    _pu_try=1
    : >"$AU_TMP/upgrade-why"

    # A new package that conflicts with an installed one: pacman asks
    # whether to remove the old one, and --noconfirm says no. --ask=4 says
    # yes, with PIKVM_CONFLICTS=remove
    _pu_ask=""

    if [ "${PIKVM_CONFLICTS:-ask}" = remove ]; then
        _pu_ask=--ask=4
    fi

    _pu_swapped=""
    _pu_how=$(pikvm_updater)

    # PiKVM's own updater: everything or nothing (nothing is held, the
    # caller knows from pikvm_upgrade_whole), and yes to every removal
    if [ "$_pu_how" = pikvm-update ]; then
        pikvm_update_guard
        log INFO "upgrading with pikvm-update${_pu_opt:+ $_pu_opt}, PiKVM's own updater"
    fi

    while :; do
        if [ "$_pu_how" = pikvm-update ]; then
            # shellcheck disable=SC2086
            PATH="$_pu_bin:$PATH" LC_ALL=C "${AU_PIKVM_UPDATE_CMD:-pikvm-update}" $_pu_opt </dev/null >"$AU_TMP/pacman.out" 2>&1
            _pu_rc=$?

            # Its exit 100 is no error: done, and with --no-reboot it
            # leaves the reboot it wants to whoever called it
            if [ "$_pu_rc" = 100 ]; then
                : >"$_pu_flag"
                _pu_rc=0
            fi
        else
            LC_ALL=C pacman "$_pu_sync" --noconfirm $_pu_ask ${_pu_ignore:+--ignore "$_pu_ignore"} >"$AU_TMP/pacman.out" 2>&1
            _pu_rc=$?
        fi

        cat "$AU_TMP/pacman.out" >>"$AU_LOG_FILE"

        # pacman dropped a new package because the new version of an
        # installed one stands in for it, and then something needs the new
        # one itself (wiringpi, with wiringpi-pikvm in the same upgrade).
        # There is no question to answer. With PIKVM_CONFLICTS=remove:
        # once more without upgrading the installed one, so that the new
        # one conflicts with it and replaces it
        if [ "$_pu_rc" != 0 ] && [ "$_pu_how" = pacman ] && [ -n "$_pu_ask" ] && [ -z "$_pu_swapped" ]; then
            _pu_swapped=$(pikvm_kept_instead "$AU_TMP/pacman.out")

            if [ -n "$_pu_swapped" ]; then
                log WARN "pacman kept $_pu_swapped and dropped what something needs in its place; once more, without upgrading it, so that it is replaced"
                _pu_ignore="${_pu_ignore:+$_pu_ignore,}$(printf '%s' "$_pu_swapped" | sed 's/ $//; s/ /,/g')"
                _pu_sync=-Su
                continue
            fi
        fi

        if [ "$_pu_rc" = 0 ] || ! grep -q 'failed to retrieve some files' "$AU_TMP/pacman.out" ||
            [ "$_pu_try" -ge "${AU_PIKVM_TRIES:-6}" ]; then
            break
        fi

        log WARN "download failed (try $_pu_try), the mirrors may be out of step; trying again"
        sleep "${AU_PIKVM_RETRY_SLEEP:-30}"
        _pu_try=$((_pu_try + 1))
        _pu_sync=-Su
    done

    if [ "$_pu_how" = pikvm-update ] && [ -f "$_pu_flag" ]; then
        log INFO "pikvm-update asked for a reboot; autoupgrade's reboot rules say when"
    fi

    # Its exit 101: the packages are upgraded, and the KVMD configuration
    # is no longer valid (kvmd -m). It says not to reboot then, and
    # pikvm_reboot_veto keeps autoupgrade from it
    if [ "$_pu_how" = pikvm-update ] && [ "$_pu_rc" = 101 ]; then
        printf '%s\n' "the packages are upgraded, but the KVMD configuration is no longer valid (kvmd -m fails): KVMD would not start after a reboot" \
            "do not reboot before it is fixed: kvmd -m on the host says what is wrong, and autoupgrade does not reboot this host while it fails" >"$AU_TMP/upgrade-why"
    fi

    if [ "$_pu_rc" != 0 ] && grep -q 'failed retrieving file' "$AU_TMP/pacman.out"; then
        sed -n "s/^error: failed retrieving file '\([^']*\)' from \([^ ]*\) : \(.*\)/download failed: \1 from \2 (\3)/p" \
            "$AU_TMP/pacman.out" | head -n 3 >"$AU_TMP/upgrade-why"
        echo "the mirrors lag the package database; tried $_pu_try time(s), the next run tries again (more Server lines in /etc/pacman.d/mirrorlist let pacman fall back)" >>"$AU_TMP/upgrade-why"
    fi

    # Packages that cannot be there together. A conflict with an installed
    # one is a question, and --noconfirm says no. A new package that
    # conflicts with another one of the same upgrade is dropped without a
    # question when that one stands in for it (provides it). Which, what
    # needs them, and what to do
    if [ "$_pu_rc" != 0 ] && grep -q -e ' are in conflict' -e 'because it conflicts with' "$AU_TMP/pacman.out"; then
        {
            sed -n 's/^:: \(.*\) and \(.*\) are in conflict.*/\1 and \2 are in conflict/p' "$AU_TMP/pacman.out" |
                sort -u | head -n 3
            sed -n "s/^warning: removing '\([^']*\)' from target list because it conflicts with '\([^']*\)'.*/pacman dropped \1 from the upgrade: \2, upgraded with it, stands in for it/p" \
                "$AU_TMP/pacman.out" | awk '!seen[$0]++' | head -n 3
            sed -n 's/^:: \(unable to satisfy dependency .*\)/\1/p' "$AU_TMP/pacman.out" | awk '!seen[$0]++' | head -n 4

            if [ "$_pu_how" = pikvm-update ]; then
                echo "pikvm-update, PiKVM's own updater, stopped at this; by hand on the host it shows where: pikvm-update"
            elif [ -n "$_pu_ask" ]; then
                echo "PIKVM_CONFLICTS=remove is set, and pacman still cannot put this upgrade together; by hand: rw; pacman -Syu; ro, or PiKVM's own pikvm-update"
            else
                echo "unattended, pacman keeps the installed package and stops; by hand: rw; pacman -Syu (y to remove it); ro - or PIKVM_CONFLICTS=remove lets autoupgrade answer yes"

                if [ -n "$(pikvm_kept_instead "$AU_TMP/pacman.out")" ]; then
                    echo "with PIKVM_CONFLICTS=remove autoupgrade also tries once more without upgrading $(pikvm_kept_instead "$AU_TMP/pacman.out" | sed 's/ $//'), so that the new package replaces it"
                fi
            fi
        } >"$AU_TMP/upgrade-why"

        if [ -n "$1" ] && [ "$_pu_how" = pacman ]; then
            echo "held back in this run: $1. Should it fail again with a dependency of these: $(pikvm_holds_nothing)" >>"$AU_TMP/upgrade-why"
        fi
    fi

    # Anything else: pacman's own words, so the report says why
    if [ "$_pu_rc" != 0 ] && [ ! -s "$AU_TMP/upgrade-why" ]; then
        grep -E '^error: |breaks dependency|unable to satisfy dependency|exists in filesystem|unknown trust' "$AU_TMP/pacman.out" |
            awk '!seen[$0]++' | head -n 6 | cut -c 1-200 >"$AU_TMP/upgrade-why"

        if [ "$_pu_how" = pikvm-update ]; then
            echo "pikvm-update, PiKVM's own updater, ended with exit $_pu_rc; its output is in the log" >>"$AU_TMP/upgrade-why"
        fi

        if grep -q -e 'breaks dependency' -e 'unable to satisfy dependency' "$AU_TMP/pacman.out" && [ -n "$1" ] && [ "$_pu_how" = pacman ]; then
            echo "held back in this run: $1. pacman does not upgrade around a package that is held when another one depends on it: $(pikvm_holds_nothing)" >>"$AU_TMP/upgrade-why"
        fi

        if grep -q -e 'PGP signature' -e 'unknown trust' "$AU_TMP/pacman.out"; then
            echo "the keyring here does not know the key a package is signed with; by hand: rw; pacman -Sy archlinux-keyring archlinuxarm-keyring; pacman-key --populate archlinux archlinuxarm; ro" >>"$AU_TMP/upgrade-why"
        fi
    fi

    pikvm_ro
    cleanup_run
    return "$_pu_rc"
}

# Marker of a root that ro could not make read-only (gone with the reboot)
pikvm_rw_marker() {
    printf '%s\n' "$AU_RUN_DIR/pikvm-rw-left"
}

# pikvm_ro_holders - processes still running files the upgrade replaced:
# ext4 cannot become read-only while such deleted files are in use
pikvm_ro_holders() {
    for _ph_dir in "$AU_ROOT"/proc/[0-9]*; do

        if grep -q ' (deleted)$' "$_ph_dir/maps" 2>/dev/null; then
            cat "$_ph_dir/comm" 2>/dev/null
        fi
    done | sort -u | head -n 8 | awk '{ printf "%s%s", (NR > 1 ? " " : ""), $0 }'
}

# pikvm_ro - the file systems read-only again after the upgrade. Right
# after it, a process may still hold a file open for writing and the
# remount is busy for a moment, so it is tried a few times. When they stay
# writable: a note in the report, and a reboot is flagged (it mounts them
# read-only)
pikvm_ro() {
    sync
    _pr_try=1

    while ! ${AU_RO_CMD:-ro} >"$AU_TMP/ro.out" 2>&1; do
        cat "$AU_TMP/ro.out" >>"$AU_LOG_FILE"

        if [ "$_pr_try" -ge "${AU_PIKVM_RO_TRIES:-4}" ]; then
            # "mount: /: mount point is busy." rather than the dmesg hint
            _pr_why=$(grep -i 'busy' "$AU_TMP/ro.out" | head -n 1)
            _pr_why=${_pr_why:-$(grep '^mount' "$AU_TMP/ro.out" | head -n 1)}
            _pr_why=$(printf '%s' "$_pr_why" | sed 's/^ *//')
            _pr_held=$(pikvm_ro_holders)
            : >"$(pikvm_rw_marker)"
            : >"$AU_TMP/ro-done"
            AU_RUN_NOTES="${AU_RUN_NOTES:-}the file systems stayed read-write: ro failed${_pr_why:+ ($_pr_why)}${_pr_held:+, replaced files still in use by: $_pr_held}; a reboot makes them read-only again
"
            return 0
        fi

        sleep "${AU_PIKVM_RO_SLEEP:-5}"
        _pr_try=$((_pr_try + 1))
    done

    cat "$AU_TMP/ro.out" >>"$AU_LOG_FILE"
    rm -f "$(pikvm_rw_marker)"
    : >"$AU_TMP/ro-done"
}

# Kernel the machine boots next: the installed kernel's modules directory
# (pacman removes the running one on upgrade, so the newest remaining one)
pikvm_kernel_target() {
    for _pt_dir in "$AU_ROOT"/usr/lib/modules/*/; do

        if [ -f "$_pt_dir/modules.dep" ]; then
            _pt_dir=${_pt_dir%/}
            printf '%s\n' "${_pt_dir##*/}"
        fi
    done | sort -V | tail -n 1
}

# pikvm_initramfs_file KVER - only when config.txt loads one
pikvm_initramfs_file() {
    _pf_name=$(sed -n 's/^[[:space:]]*initramfs[[:space:]]\{1,\}\([^[:space:]]*\).*/\1/p' "$AU_ROOT/boot/config.txt" 2>/dev/null | head -n 1)

    if [ -n "$_pf_name" ]; then
        printf '%s/boot/%s\n' "$AU_ROOT" "$_pf_name"
    fi
}

# Name patterns of config files a package upgrade left for merging
pikvm_conffile_patterns() {
    echo "*.pacnew"
}

# True if the running kernel's modules were removed by the upgrade, or an
# upgrade left the file systems read-write
pikvm_reboot_flagged() {
    if [ -f "$(pikvm_rw_marker)" ]; then
        return 0
    fi

    [ ! -d "$AU_ROOT/lib/modules/$(kernel_running)" ] && [ ! -d "$AU_ROOT/usr/lib/modules/$(kernel_running)" ]
}

# A kvmd upgrade restarts kvmd and drops open remote console sessions
pikvm_disruptive_default() {
    echo "kvmd kvmd-platform-*"
}

# pikvm_parse_sizes FIELD - sum a "Download Size" or "Installed Size"
# field of pacman -Si/-Qi output (stdin) in KiB
pikvm_parse_sizes() {
    awk -v field="$1" '
        index($0, field) == 1 {
            n = $(NF - 1)
            u = $NF
            if (u == "B") n = n / 1024
            else if (u == "MiB") n = n * 1024
            else if (u == "GiB") n = n * 1048576
            sum += n
        }
        END { printf "%d\n", sum }
    '
}

# pikvm_space_estimate PLANFILE - "download_kb delta_kb"
pikvm_space_estimate() {
    _pe_names=$(awk -F '\t' '$1 != "remove" { print $2 }' "$1")

    if [ -z "$_pe_names" ]; then
        echo "0 0"
        return 0
    fi

    # shellcheck disable=SC2086
    LC_ALL=C pacman -Si --dbpath "$(pikvm_dbpath)" $_pe_names 2>/dev/null >"$AU_TMP/pacman-si"
    # shellcheck disable=SC2086
    LC_ALL=C pacman -Qi $_pe_names 2>/dev/null >"$AU_TMP/pacman-qi"
    _pe_dl=$(pikvm_parse_sizes "Download Size" <"$AU_TMP/pacman-si")
    _pe_new=$(pikvm_parse_sizes "Installed Size" <"$AU_TMP/pacman-si")
    _pe_old=$(pikvm_parse_sizes "Installed Size" <"$AU_TMP/pacman-qi")
    printf '%s %s\n' "$_pe_dl" "$((_pe_new - _pe_old))"
}

# Size of the kernel set (kernel images, device trees, overlays) in KiB
pikvm_kernel_set_kb() {
    du -ck "$AU_ROOT"/boot/kernel*.img "$AU_ROOT"/boot/initramfs* "$AU_ROOT"/boot/*.dtb \
        "$AU_ROOT/boot/overlays" 2>/dev/null | awk '$2 == "total" { print $1 }'
}

# True if a change of this package changes the kernel set
pikvm_is_kernel_pkg() {
    case "$1" in
    linux-rpi* | linux-firmware* | raspberrypi-bootloader* | raspberrypi-firmware*) return 0 ;;
    mkinitcpio*) return 0 ;;
    esac

    return 1
}
