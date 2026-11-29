#!/bin/sh
# release.sh - --release-upgrade: one release step, started by hand
#
# The package sources are switched to the next release (Alpine: next
# published branch, Debian: next codename, never beyond stable), then the
# normal run does pre-flight, plan, guards, space, upgrade, kernel and
# reboot handling. Sources are backed up first and restored when the run
# stops before the upgrade started. Proxmox VE and PiKVM are refused.

# Debian release codenames in order
AU_DEBIAN_CODENAMES="buster bullseye bookworm trixie forky duke"

# Base URL of the Alpine mirror in use
alpine_mirror_base() {
    sed -n -e 's/#.*//' -e '/^[[:space:]]*@/d' \
        -e 's|^[[:space:]]*\(https\{0,1\}://.*\)/v[0-9][0-9]*\.[0-9][0-9]*/.*|\1|p' \
        "$AU_ROOT/etc/apk/repositories" | head -n 1
}

# Machine architecture as used by Alpine
alpine_arch() {
    apk --print-arch 2>/dev/null || uname -m
}

# True if an Alpine branch exists on the mirror
alpine_branch_exists() {
    au_curl -fsSI -m 20 "$(alpine_mirror_base)/$1/main/$(alpine_arch)/APKINDEX.tar.gz" >/dev/null 2>&1
}

# Latest stable branch from the mirror (v3.24)
alpine_latest_stable() {
    au_curl -fsS -m 20 "$(alpine_mirror_base)/latest-stable/releases/$(alpine_arch)/latest-releases.yaml" 2>/dev/null |
        sed -n 's/^[[:space:]]*branch:[[:space:]]*//p' | head -n 1
}

# Next published branch after the current one, empty when up to date
alpine_release_next() {
    _an_cur=$(alpine_repo_branches)

    case "$_an_cur" in
    v[0-9]*.[0-9]*) ;;
    *) return 1 ;;
    esac

    _an_latest=$(alpine_latest_stable)

    if [ -z "$_an_latest" ] || [ "$_an_latest" = "$_an_cur" ]; then
        return 0
    fi

    _an_major=${_an_cur#v}
    _an_major=${_an_major%%.*}
    _an_minor=${_an_cur##*.}

    for _an_try in "v$_an_major.$((_an_minor + 1))" "v$((_an_major + 1)).0"; do

        if alpine_branch_exists "$_an_try"; then
            printf '%s\n' "$_an_try"
            return 0
        fi
    done
}

# alpine_release_switch TARGET - point the untagged repositories to TARGET
alpine_release_switch() {
    _as_file="$AU_ROOT/etc/apk/repositories"
    _as_cur=$(alpine_repo_branches)
    sed "/^[[:space:]]*@/!s|/$_as_cur/|/$1/|" "$_as_file" >"$_as_file.tmp" && mv -f "$_as_file.tmp" "$_as_file"
}

# Paths backed up before switching
alpine_release_paths() {
    echo etc/apk
}

# Debian stable codename from the archive
debian_stable_codename() {
    au_curl -fsS -m 20 https://deb.debian.org/debian/dists/stable/Release 2>/dev/null |
        sed -n 's/^Codename:[[:space:]]*//p' | head -n 1
}

# Position of a codename in AU_DEBIAN_CODENAMES, 0 if unknown
debian_codename_index() {
    _dc_i=0

    for _dc_name in $AU_DEBIAN_CODENAMES; do
        _dc_i=$((_dc_i + 1))

        if [ "$_dc_name" = "$1" ]; then
            echo "$_dc_i"
            return 0
        fi
    done

    echo 0
}

# Next codename, never beyond stable; empty when up to date
debian_release_next() {
    _dn_cur=$AU_OS_CODENAME
    _dn_stable=$(debian_stable_codename)
    _dn_ci=$(debian_codename_index "$_dn_cur")
    _dn_si=$(debian_codename_index "$_dn_stable")

    if [ "$_dn_ci" = 0 ] || [ "$_dn_si" = 0 ] || [ "$_dn_ci" -ge "$_dn_si" ]; then
        return 0
    fi

    printf '%s\n' "$AU_DEBIAN_CODENAMES" | awk -v i="$((_dn_ci + 1))" '{ print $i }'
}

# True if an apt source line or file refers to a Debian archive
debian_origin_re='(deb|security|ftp[.a-z0-9]*)\.debian\.org'

# debian_release_switch TARGET - rewrite the codename for Debian origins;
# third-party sources are disabled or kept (THIRD_PARTY_REPOS)
debian_release_switch() {
    _ds_cur=$AU_OS_CODENAME

    for _ds_file in "$AU_ROOT/etc/apt/sources.list" "$AU_ROOT"/etc/apt/sources.list.d/*.list \
        "$AU_ROOT"/etc/apt/sources.list.d/*.sources; do

        if [ ! -f "$_ds_file" ]; then
            continue
        fi

        if grep -Eq "$debian_origin_re" "$_ds_file"; then
            # Twice, as neighbouring matches share the separating blank
            sed -E -e "/$debian_origin_re|^[[:space:]]*Suites:/s/(^|[[:space:]])$_ds_cur(-[a-z]+)?([[:space:]]|\$)/\\1$1\\2\\3/g" \
                -e "/$debian_origin_re|^[[:space:]]*Suites:/s/(^|[[:space:]])$_ds_cur(-[a-z]+)?([[:space:]]|\$)/\\1$1\\2\\3/g" \
                "$_ds_file" >"$_ds_file.tmp" && mv -f "$_ds_file.tmp" "$_ds_file"
            log INFO "switched ${_ds_file#"$AU_ROOT"} to $1"
        elif [ "$THIRD_PARTY_REPOS" = disable ] && grep -Eq '^[[:space:]]*(deb|Types:)' "$_ds_file"; then
            mv -- "$_ds_file" "$_ds_file.autoupgrade-disabled"
            check_item warn "third-party source ${_ds_file#"$AU_ROOT"} disabled for the release upgrade (re-enable it for $1 by hand)"
        fi
    done
}

# Paths backed up before switching
debian_release_paths() {
    echo etc/apt
}

# Held packages not allowed by HOLD_ALLOW stop a Debian release upgrade
debian_release_blockers() {
    for _db_pkg in $(apt-mark showhold 2>/dev/null); do

        if ! pkg_in_list "$_db_pkg" "$HOLD_ALLOW"; then
            printf 'held package %s\n' "$_db_pkg"
        fi
    done
}

# --check: is a newer release available
release_check() {
    case "$AU_BACKEND" in
    pikvm)
        check_item info "rolling release: no release upgrades, the daily upgrade keeps it current"
        return 0
        ;;
    esac

    # Needs the network; test roots stay offline
    if ! be_has release_next || [ -n "$AU_ROOT" ]; then
        return 0
    fi

    _rc_next=$(be release_next 2>/dev/null)

    if [ -n "$_rc_next" ] && [ "$AU_BACKEND" = proxmox ]; then
        check_item info "newer release available: $_rc_next (Proxmox VE: by hand with the pveXtoY checklist)"
    elif [ -n "$_rc_next" ]; then
        check_item info "newer release available: $_rc_next (autoupgrade --release-upgrade, by hand)"
    else
        check_item ok "on the newest release this tool upgrades to"
    fi
}

# release_restore BACKUP - the package sources from before the switch.
# Extracted aside first, so a failing tar leaves the current ones in place
release_restore() {
    # Next to the sources, so putting them in place is a rename
    _rr_new="${AU_ROOT:-}/etc/.autoupgrade-restore"
    rm -rf "$_rr_new"
    mkdir -m 700 "$_rr_new" || return 1

    if ! tar -xzf "$1" -C "$_rr_new" 2>>"$AU_LOG_FILE"; then
        log ERROR "cannot read the backup $1, the package sources are left as they are"
        return 1
    fi

    for _rr_path in $(be release_paths); do

        if [ ! -e "$_rr_new/$_rr_path" ]; then
            log ERROR "the backup $1 has no $_rr_path, the package sources are left as they are"
            return 1
        fi
    done

    for _rr_path in $(be release_paths); do
        rm -rf -- "${AU_ROOT:-}/${_rr_path:?}.autoupgrade-old"
        mv -- "${AU_ROOT:-}/$_rr_path" "${AU_ROOT:-}/$_rr_path.autoupgrade-old" &&
            mv -- "$_rr_new/$_rr_path" "${AU_ROOT:-}/$_rr_path" &&
            rm -rf -- "${AU_ROOT:-}/${_rr_path:?}.autoupgrade-old"
    done

    rm -rf -- "$_rr_new"
    state_clear release_switched
    log INFO "package sources restored from $1"
}

# On any exit of --release-upgrade (also Ctrl-C, TERM, HUP): sources that
# were switched while nothing was upgraded go back
release_restore_unless_started() {
    if [ "${AU_UPGRADE_STARTED:-0}" = 0 ] && _rs_backup=$(state_get release_switched 2>/dev/null); then
        log WARN "release upgrade stopped before the upgrade, restoring the package sources"
        release_restore "$_rs_backup" && be refresh >/dev/null 2>&1
    fi
}

# The --release-upgrade mode
release_main() {
    case "$AU_BACKEND" in
    proxmox) die "release upgrades of Proxmox VE are done by hand with the pveXtoY checklist" ;;
    pikvm) die "PiKVM is rolling, there are no release upgrades" ;;
    esac

    be_has release_next || die "release upgrades are not supported on $AU_BACKEND"
    AU_CHECK_FAILS=0
    _rl_next=$(be release_next) || die "cannot determine the current release"

    if [ -z "$_rl_next" ]; then
        printf 'Already on the newest release this tool upgrades to.\n'
        return "$AU_EXIT_OK"
    fi

    if run_pending_reboot >/dev/null; then
        die "a reboot is pending, reboot first"
    fi

    if be_has release_blockers; then
        _rl_block=$(be release_blockers)

        if [ -n "$_rl_block" ]; then
            die "release upgrade blocked: $(printf '%s\n' "$_rl_block" | words_line)"
        fi
    fi

    # Everything within the current release must be done first
    be refresh || die "package metadata refresh failed"
    be plan >"$AU_TMP/pre-plan" || die "upgrade simulation failed"

    if [ -s "$AU_TMP/pre-plan" ]; then
        die "upgrades within the current release are pending, run autoupgrade first"
    fi

    # SNAPSHOT=release: the state to go back to, before anything changes
    snapshot_before_release || die "release upgrade not started: no snapshot"

    _rl_backup="$AU_STATE_DIR/backup/$AU_RUN_ID.tar.gz"
    mkdir -p "$AU_STATE_DIR/backup"
    # shellcheck disable=SC2046
    tar -czf "$_rl_backup" -C "$AU_ROOT/" $(be release_paths) || die "cannot back up the package sources"
    log INFO "package sources backed up to $_rl_backup"
    AU_RELEASE_TARGET=$_rl_next
    AU_UPGRADE_STARTED=0

    # Switched sources stay marked until the upgrade starts: an interrupted
    # switch is put back on exit, and a scheduled run will not go on with it
    state_set release_switched "$_rl_backup"
    cleanup_add release_restore_unless_started
    be release_switch "$_rl_next"
    run_main
    _rl_rc=$?
    release_restore_unless_started

    return "$_rl_rc"
}
