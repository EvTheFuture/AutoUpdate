#!/bin/sh
# firewall.sh - the packet filter through an upgrade
#
# The rules loaded in the kernel go on until the reboot whatever an
# upgrade does. What loads them at the next boot is what an upgrade can
# break:
#   - the commands of iptables or ip6tables are gone (a package that is no
#     longer there under its name, or that nothing pulls in any more)
#   - they are other commands that do not see the rules loaded. Alpine
#     3.19: iptables and ip6tables use nftables, not the legacy tables.
#     The service of the package then saves at the reboot what the new
#     commands see (SAVE_ON_STOP=yes, its default): an empty rule set,
#     over the saved rules. After the boot nothing is filtered
#
# Before the upgrade the loaded rules are counted and kept in a file;
# after it, before any reboot, what is broken is put right
# (FIREWALL_KEEP=yes) or said, and the run does not reboot by itself
# while it is not right.

# firewall_rules CMD - the rules the commands of CMD (iptables, ip6tables)
# see now, a number; 0 when they are not there
firewall_rules() {
    if ! command -v "$1-save" >/dev/null 2>&1; then
        echo 0
        return 0
    fi

    "$1-save" 2>/dev/null | grep -c '^-A' || true
}

# firewall_backend CMD - what CMD works on: legacy, nf_tables, or - when
# it is not there
firewall_backend() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo -
        return 0
    fi

    _fb=$("$1" -V 2>/dev/null | sed -n 's/.*(\([a-z_]*\)).*/\1/p' | head -n 1)
    # An old one says no backend: it has only the legacy tables
    printf '%s\n' "${_fb:-legacy}"
}

# firewall_before - before the upgrade: for iptables and ip6tables with
# rules loaded, how many, the backend, and the rules themselves in a file
# of the state directory (the last few runs' are kept)
firewall_before() {
    : >"$AU_TMP/fw-before"

    for _fw_c in iptables ip6tables; do
        _fw_n=$(firewall_rules "$_fw_c")

        case "$_fw_n" in
        '' | 0 | *[!0-9]*) continue ;;
        esac

        mkdir -p "$AU_STATE_DIR/firewall"
        chmod 700 "$AU_STATE_DIR/firewall" 2>/dev/null || true
        _fw_dump="$AU_STATE_DIR/firewall/$_fw_c.$AU_RUN_ID"
        (
            umask 077
            "$_fw_c-save" >"$_fw_dump" 2>/dev/null
        ) || true
        printf '%s\t%s\t%s\t%s\n' "$_fw_c" "$_fw_n" "$(firewall_backend "$_fw_c")" "$_fw_dump" >>"$AU_TMP/fw-before"

        # Those of older runs: the last six stay
        # shellcheck disable=SC2012
        ls -1t "$AU_STATE_DIR/firewall/$_fw_c".* 2>/dev/null | sed '1,6d' | while IFS= read -r _fw_old; do
            rm -f "$_fw_old"
        done
    done
}

# firewall_hint CMD - how its commands are installed here
firewall_hint() {
    case "$AU_BACKEND" in
    alpine*) echo "apk add iptables" ;;
    *) echo "apt-get install iptables" ;;
    esac
}

# firewall_switched CMD N FILE - the commands of CMD use nftables now and
# the N rules of FILE are loaded in the legacy tables
firewall_switched() {
    # The new commands must take the rules as they are loaded
    if ! "$1-restore" --test <"$3" >"$AU_TMP/fw-test" 2>&1; then
        check_item fail "$1: its commands use nftables from this release on, and they do not take the $2 rule(s) loaded now ($(grep -v '^ *$' "$AU_TMP/fw-test" | tail -n 1)). The rules are kept in $3; the legacy commands load them as before (iptables-legacy). No reboot by itself"
        AU_FIREWALL_VETO="the rules of $1 do not load with its new commands"
        return 0
    fi

    # Who loads them at boot: the service of the package, when it runs
    if ! command -v rc-service >/dev/null 2>&1 || ! rc-service "$1" status >/dev/null 2>&1; then
        check_item info "$1: its commands use nftables from this release on; they take the $2 rule(s) loaded now (tried). $1 -L shows them after the reboot only"
        return 0
    fi

    _fs_conf="$AU_ROOT/etc/conf.d/$1"

    if [ "$1" = ip6tables ]; then
        _fs_var=IP6TABLES_SAVE
        _fs_file=/etc/iptables/rules6-save
    else
        _fs_var=IPTABLES_SAVE
        _fs_file=/etc/iptables/rules-save
    fi

    _fs_stop=yes

    if [ -r "$_fs_conf" ]; then
        # The settings of the service, as the service reads them
        _fs_set=$(
            # shellcheck disable=SC1090
            . "$_fs_conf" >/dev/null 2>&1
            eval "printf '%s\t%s\n' \"\${$_fs_var:-}\" \"\${SAVE_ON_STOP:-yes}\""
        ) || _fs_set=""
        _fs_stop=${_fs_set#*"$AU_TAB"}

        case "${_fs_set%%"$AU_TAB"*}" in
        /*) _fs_file=${_fs_set%%"$AU_TAB"*} ;;
        esac
    fi

    # A diskless system boots with what was committed: what the service
    # saves at the reboot is gone with the memory
    if [ "$_fs_stop" != yes ] || [ "$AU_BACKEND" = alpine-diskless ]; then
        check_item info "$1: its commands use nftables from this release on; they take the $2 rule(s) loaded now (tried), and its service loads $_fs_file at boot as before. $1 -L shows them after the reboot only"
        return 0
    fi

    if [ "$FIREWALL_KEEP" != yes ]; then
        check_item fail "$1: its commands use nftables from this release on and do not see the $2 rule(s) the old ones loaded. At the reboot its service saves what they see (SAVE_ON_STOP=yes): an empty rule set over $_fs_file, and nothing is filtered after the boot. Before the reboot: cp $3 $_fs_file && rc-service $1 zap (FIREWALL_KEEP=yes does it). No reboot by itself"
        AU_FIREWALL_VETO="the saved rules of $1 would be lost at the reboot"
        return 0
    fi

    mkdir -p "$AU_ROOT${_fs_file%/*}"

    if [ -f "$AU_ROOT$_fs_file" ]; then
        cp -p "$AU_ROOT$_fs_file" "$AU_ROOT$_fs_file.before-$AU_RUN_ID"
    fi

    # The rules as they are loaded now, which is what the service would
    # have saved; then the service is marked stopped (its stop is not run:
    # the rules stay loaded), so that nothing is saved at this reboot
    if cp "$3" "$AU_ROOT$_fs_file.new" && chmod 600 "$AU_ROOT$_fs_file.new" && mv -f "$AU_ROOT$_fs_file.new" "$AU_ROOT$_fs_file" &&
        rc-service "$1" zap >/dev/null 2>&1 && ! rc-service "$1" status >/dev/null 2>&1; then
        log INFO "firewall: $3 written to $_fs_file, service $1 marked stopped"
        check_item ok "$1: its commands use nftables from this release on and do not see the $2 rule(s) the old ones loaded; its service would have saved an empty rule set over them at the reboot. The rules loaded now are written to $_fs_file (the new commands take them, tried; before: $_fs_file.before-$AU_RUN_ID) and the service is marked stopped, so that it saves nothing at this reboot. The rules stay loaded until then and are loaded from the file at boot"
    else
        check_item fail "$1: its commands use nftables from this release on, and the $2 rule(s) loaded now could not be kept for the next boot ($_fs_file, rc-service $1 zap). They are in $3. No reboot by itself"
        AU_FIREWALL_VETO="the saved rules of $1 would be lost at the reboot"
    fi
}

# firewall_after - after the upgrade, before any reboot: what loads the
# rules at the next boot is still there and takes them. AU_FIREWALL_VETO
# says why this system should not reboot by itself, when it should not
firewall_after() {
    AU_FIREWALL_VETO=""

    if [ ! -s "$AU_TMP/fw-before" ]; then
        return 0
    fi

    while IFS="$AU_TAB" read -r _fa_c _fa_n _fa_b _fa_dump <&7; do

        if ! command -v "$_fa_c-restore" >/dev/null 2>&1; then

            if [ "$FIREWALL_KEEP" = yes ] && be_has firewall_install && be firewall_install "$_fa_c" &&
                command -v "$_fa_c-restore" >/dev/null 2>&1; then
                check_item ok "$_fa_c: $_fa_n rule(s) are loaded and the upgrade took its commands away: installed again, so that the rules are loaded at the next boot too"
            else
                check_item fail "$_fa_c: $_fa_n rule(s) are loaded and the upgrade took its commands away: nothing loads them at the next boot. Before the reboot: $(firewall_hint "$_fa_c") (FIREWALL_KEEP=yes does it). The rules as they are now: $_fa_dump. No reboot by itself"
                AU_FIREWALL_VETO="the commands of $_fa_c are gone"
                continue
            fi
        fi

        if [ "$_fa_b" = legacy ] && [ "$(firewall_backend "$_fa_c")" = nf_tables ]; then
            firewall_switched "$_fa_c" "$_fa_n" "$_fa_dump"
        fi
    done 7<"$AU_TMP/fw-before"
}
