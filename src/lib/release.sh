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

# True if an Alpine branch exists on the mirror (-L: some mirrors only
# redirect to another, which apk follows as well)
alpine_branch_exists() {
    au_curl -fsSIL -m 20 "$(alpine_mirror_base)/$1/main/$(alpine_arch)/APKINDEX.tar.gz" >/dev/null 2>&1
}

# The mirror that has every branch
AU_ALPINE_OFFICIAL=https://dl-cdn.alpinelinux.org/alpine

# alpine_latest_stable BASE - the latest stable branch (v3.24) as the
# mirror at BASE has it, nothing when it does not say
alpine_latest_stable() {
    au_curl -fsSL -m 20 "$1/latest-stable/releases/$(alpine_arch)/latest-releases.yaml" 2>/dev/null |
        sed -n 's/^[[:space:]]*branch:[[:space:]]*//p' | head -n 1
}

# release_why TEXT - why the next release could not be found out, for who
# asked (in a subshell)
release_why() {
    printf '%s\n' "$1" >"$AU_TMP/release-why"
}

# release_why_not DEFAULT - what release_why said last, or DEFAULT
release_why_not() {
    if [ -s "$AU_TMP/release-why" ]; then
        cat "$AU_TMP/release-why"
    else
        printf '%s\n' "$1"
    fi
}

# alpine_branch_newer A B - true when the branch A (v3.25) is above B
alpine_branch_newer() {
    awk -v a="${1#v}" -v b="${2#v}" 'BEGIN {
        split(a, x, ".")
        split(b, y, ".")
        exit !(x[1] + 0 > y[1] + 0 || (x[1] + 0 == y[1] + 0 && x[2] + 0 > y[2] + 0))
    }'
}

# Next published branch after the current one, empty when up to date.
# False, with release_why, when that cannot be found out: no answer is not
# the same as being on the newest
alpine_release_next() {
    rm -f "$AU_TMP/release-why"
    _an_cur=$(alpine_repo_branches)

    case "$_an_cur" in
    v[0-9]*.[0-9]*) ;;
    *) return 1 ;;
    esac

    _an_base=$(alpine_mirror_base)
    _an_latest=$(alpine_latest_stable "$_an_base")

    # A mirror that does not say, or one that stopped being updated and
    # takes the branch in use for the newest: the official one knows
    if [ "$_an_base" != "$AU_ALPINE_OFFICIAL" ] && ! alpine_branch_newer "${_an_latest:-v0.0}" "$_an_cur"; then
        _an_off=$(alpine_latest_stable "$AU_ALPINE_OFFICIAL")

        if [ -z "$_an_latest" ] || { [ -n "$_an_off" ] && alpine_branch_newer "$_an_off" "$_an_latest"; }; then
            _an_latest=$_an_off
        fi
    fi

    if [ -z "$_an_latest" ]; then
        release_why "cannot find out the newest Alpine release: neither the mirror in /etc/apk/repositories (${_an_base:-none found}) nor $AU_ALPINE_OFFICIAL answers"
        return 1
    fi

    if ! alpine_branch_newer "$_an_latest" "$_an_cur"; then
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

    release_why "the newest Alpine release is $_an_latest, but the mirror $_an_base has none after $_an_cur (or does not answer): put another in /etc/apk/repositories, $AU_ALPINE_OFFICIAL has them all"
    return 1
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
    au_curl -fsSL -m 20 https://deb.debian.org/debian/dists/stable/Release 2>/dev/null |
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

# Next codename, never beyond stable; empty when up to date, false with
# release_why when that cannot be found out
debian_release_next() {
    rm -f "$AU_TMP/release-why"
    _dn_cur=$AU_OS_CODENAME
    _dn_stable=$(debian_stable_codename)

    if [ -z "$_dn_stable" ]; then
        release_why "cannot find out the stable Debian release: deb.debian.org does not answer"
        return 1
    fi

    _dn_ci=$(debian_codename_index "$_dn_cur")
    _dn_si=$(debian_codename_index "$_dn_stable")

    if [ "$_dn_ci" = 0 ] || [ "$_dn_si" = 0 ] || [ "$_dn_ci" -ge "$_dn_si" ]; then
        return 0
    fi

    printf '%s\n' "$AU_DEBIAN_CODENAMES" | awk -v i="$((_dn_ci + 1))" '{ print $i }'
}

# A package source on a host of Debian itself
debian_origin_re='(deb|security|ftp[.a-z0-9]*)\.debian\.org'

# debian_source_is_debian URI SUITE - true if this package source is a
# Debian archive: on a host of Debian, or a mirror whose Release file (as
# apt has it from its last update) says Origin: Debian
debian_source_is_debian() {
    if printf '%s\n' "$1" | grep -Eq "$debian_origin_re"; then
        return 0
    fi

    _di_name=$(printf '%s\n' "${1#*://}" | sed -e 's|/*$||' -e 's|/|_|g')

    for _di_file in "$AU_ROOT/var/lib/apt/lists/${_di_name}_dists_$2_InRelease" \
        "$AU_ROOT/var/lib/apt/lists/${_di_name}_dists_$2_Release"; do

        if grep -q '^Origin: Debian' "$_di_file" 2>/dev/null; then
            return 0
        fi
    done

    return 1
}

# debian_sources_awk - the awk program that reads a sources file (kind:
# list or sources). With pairs=1 it prints "URI SUITE" for every source in
# it. Otherwise it prints the file with the suites of the Debian sources
# (uris: their URIs, one a line) moved from cur to target, the other
# sources turned off when disable=1, and says to the file side what it
# did: "switched<TAB>URI SUITE", "other<TAB>URI"
debian_sources_awk() {
    cat <<'AWK'
# take RE - the start of rest that matches RE, taken off rest
function take(re,    got) {
    if (!match(rest, re))
        return ""

    got = substr(rest, 1, RLENGTH)
    rest = substr(rest, RLENGTH + 1)
    return got
}

# moved SUITE - the suite of the next release, or the suite as it is
function moved(suite) {
    if (suite == cur || index(suite, cur "-") == 1)
        return target substr(suite, length(cur) + 1)

    return suite
}

# flush - a stanza of a .sources file is complete
function flush(    i, j, n, t, field, debian, uris_n, suites_n, line, out, tok, has, off) {
    if (count == 0)
        return

    field = ""
    uris_n = 0
    suites_n = 0
    has = 0

    for (i = 1; i <= count; i++) {
        line = buf[i]

        if (line ~ /^#/)
            continue

        if (line ~ /^[A-Za-z0-9-]+:/) {
            field = tolower(line)
            sub(/:.*/, "", field)
            sub(/^[^:]*:/, "", line)
            has = 1
        }

        if (field == "suites")
            at_suites[i] = 1

        if (field != "uris" && field != "suites")
            continue

        n = split(line, t, " ")

        for (j = 1; j <= n; j++) {
            if (field == "uris")
                uri[++uris_n] = t[j]
            else
                suite[++suites_n] = t[j]
        }
    }

    debian = 0

    for (i = 1; i <= uris_n; i++) {
        if (pairs) {
            for (j = 1; j <= suites_n; j++)
                print uri[i], suite[j]
        } else if (uri[i] in deb)
            debian = 1
    }

    if (!pairs) {
        off = (has && !debian && disable && uris_n > 0)

        if (off) {
            print "# autoupgrade: turned off for the release upgrade to " target
            print "Enabled: no"
            print "other\t" uri[1] > side
        }

        for (i = 1; i <= count; i++) {
            line = buf[i]

            if (off && tolower(line) ~ /^enabled:/)
                continue

            if (debian && (i in at_suites)) {
                out = ""

                while (match(line, /[^ \t]+/)) {
                    tok = substr(line, RSTART, RLENGTH)
                    out = out substr(line, 1, RSTART - 1)
                    line = substr(line, RSTART + RLENGTH)

                    if (moved(tok) != tok)
                        print "switched\t" uri[1] " " moved(tok) > side

                    out = out moved(tok)
                }

                line = out line
            }

            print line
        }
    }

    for (i in at_suites)
        delete at_suites[i]

    count = 0
}

BEGIN {
    n = split(uris, u, "\n")

    for (i = 1; i <= n; i++)
        if (u[i] != "")
            deb[u[i]] = 1
}

kind == "sources" {
    if ($0 ~ /^[ \t]*$/) {
        flush()

        if (!pairs)
            print

        next
    }

    buf[++count] = $0
    next
}

# A line of a .list file: deb [OPTIONS] URI SUITE COMPONENTS
{
    if ($0 !~ /^[ \t]*deb(-src)?[ \t]/) {
        if (!pairs)
            print

        next
    }

    # An installation medium has no next release on it
    if ($0 ~ /^[ \t]*deb(-src)?[ \t]+cdrom:/) {
        if (!pairs) {
            print "# autoupgrade, release upgrade to " target ": " $0
            print "other\tthe-installation-medium" > side
        }

        next
    }

    rest = $0
    head = take("^[ \t]*deb(-src)?[ \t]+")

    if (rest ~ /^\[/) {
        head = head take("^[^]]*\\]")
        head = head take("^[ \t]+")
    }

    one = take("^[^ \t]+")
    gap = take("^[ \t]+")
    suite_now = take("^[^ \t]+")

    if (pairs) {
        print one, suite_now
        next
    }

    if (one in deb) {
        if (moved(suite_now) != suite_now)
            print "switched\t" one " " moved(suite_now) > side

        print head one gap moved(suite_now) rest
    } else if (disable) {
        print "# autoupgrade, release upgrade to " target ": " $0
        print "other\t" one > side
    } else
        print
}

END {
    if (kind == "sources")
        flush()
}
AWK
}

# debian_release_switch TARGET - the Debian sources (in .list and .sources
# files) move from this release to TARGET, with their -updates, -security
# and -backports; third-party sources are turned off or kept
# (THIRD_PARTY_REPOS). False when there was no Debian source to move
debian_release_switch() {
    _ds_cur=$AU_OS_CODENAME
    _ds_prog=$(debian_sources_awk)
    _ds_side="${AU_TMP:-${TMPDIR:-/tmp}}/release-switch.$$"
    _ds_moved=0
    _ds_disable=0

    if [ "$THIRD_PARTY_REPOS" = disable ]; then
        _ds_disable=1
    fi

    for _ds_file in "$AU_ROOT/etc/apt/sources.list" "$AU_ROOT"/etc/apt/sources.list.d/*.list \
        "$AU_ROOT"/etc/apt/sources.list.d/*.sources; do

        if [ ! -f "$_ds_file" ]; then
            continue
        fi

        case "$_ds_file" in
        *.sources) _ds_kind=sources ;;
        *) _ds_kind=list ;;
        esac

        # Which of its sources are Debian's
        _ds_uris=""
        _ds_any=0
        awk -v kind="$_ds_kind" -v pairs=1 "$_ds_prog" "$_ds_file" >"$_ds_side"

        while read -r _ds_uri _ds_suite; do
            _ds_any=1

            if debian_source_is_debian "$_ds_uri" "$_ds_suite"; then
                _ds_uris="$_ds_uris$_ds_uri
"
            fi
        done <"$_ds_side"

        if [ "$_ds_any" = 0 ]; then
            continue
        fi

        if [ -z "$_ds_uris" ]; then

            # A file of third-party sources only: aside as a whole
            if [ "$_ds_disable" = 1 ]; then
                mv -- "$_ds_file" "$_ds_file.autoupgrade-disabled"
                check_item warn "third-party source ${_ds_file#"$AU_ROOT"} disabled for the release upgrade (re-enable it for $1 by hand)"
            fi

            continue
        fi

        : >"$_ds_side"
        awk -v kind="$_ds_kind" -v pairs=0 -v cur="$_ds_cur" -v target="$1" -v uris="$_ds_uris" \
            -v disable="$_ds_disable" -v side="$_ds_side" "$_ds_prog" "$_ds_file" >"$_ds_file.tmp" &&
            mv -f "$_ds_file.tmp" "$_ds_file"

        if grep -q '^switched' "$_ds_side"; then
            _ds_moved=1
            log INFO "switched ${_ds_file#"$AU_ROOT"} to $1"
        fi

        _ds_others=$(sed -n 's/^other	//p' "$_ds_side" | sort -u | words_line)

        if [ -n "$_ds_others" ]; then
            check_item warn "third-party source(s) in ${_ds_file#"$AU_ROOT"} turned off for the release upgrade: $_ds_others (turn them on for $1 by hand)"
        fi
    done

    rm -f "$_ds_side"

    if [ "$_ds_moved" = 0 ]; then
        log ERROR "no package source of Debian $_ds_cur found in /etc/apt (a mirror is known by its Release file saying Origin: Debian)"
        return 1
    fi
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

    if ! _rc_next=$(be release_next 2>/dev/null); then
        check_item warn "$(release_why_not "cannot determine the current release")"
        return 0
    fi

    if [ -n "$_rc_next" ] && [ "$AU_BACKEND" = proxmox ]; then
        check_item info "newer release available: $_rc_next (Proxmox VE: by hand with the pveXtoY checklist)"
    elif [ -n "$_rc_next" ]; then
        check_item info "newer release available: $_rc_next (autoupgrade --release-upgrade, by hand)"

        # What that upgrade would stop at or warn about, to know before
        if be_has release_preflight; then
            AU_RELEASE_TELL=1
            AU_RELEASE_TELL_TARGET=$_rc_next
            be release_preflight "$_rc_next"
            AU_RELEASE_TELL=0
        fi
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

    # What the backend reads before anything is changed (the package
    # sources are switched below)
    if be_has run_begin; then
        be run_begin
    fi

    # The upgrades within the current release that are done first belong
    # to the release upgrade: what stops it stops them
    AU_RELEASE_INTENT=1
    AU_CHECK_FAILS=0
    _rl_next=$(be release_next) || die "$(release_why_not "cannot determine the current release")"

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

    # Everything within the current release is done first: a run of its
    # own here, that does not reboot (the release upgrade decides that,
    # with the reboot it leaves pending) and sends no notification of
    # its own (the report of the release upgrade says it)
    packages_refresh || die "the package sources could not be asked (package metadata refresh failed $AU_REFRESH_WHY)"
    be plan >"$AU_TMP/pre-plan" || die "upgrade simulation failed"

    if [ -s "$AU_TMP/pre-plan" ] && [ "$AU_DRY_RUN" = 1 ]; then
        printf 'dry run: the upgrades within the current release (%s package(s)) would be done first\n' "$(grep -c . "$AU_TMP/pre-plan")"
    elif [ -s "$AU_TMP/pre-plan" ]; then
        log INFO "upgrades within the current release are pending: they are done first"
        printf 'Upgrades within the current release first (%s package(s)):\n' "$(grep -c . "$AU_TMP/pre-plan")"
        _rl_override=$AU_REBOOT_OVERRIDE
        AU_REBOOT_OVERRIDE=no
        AU_NOTIFY_HOLD=1
        run_main && _rl_pre=0 || _rl_pre=$?
        AU_REBOOT_OVERRIDE=$_rl_override
        AU_NOTIFY_HOLD=0

        case "$_rl_pre" in
        "$AU_EXIT_OK" | "$AU_EXIT_UPGRADED" | "$AU_EXIT_REBOOT") ;;
        *) die "release upgrade not started: the upgrades within the current release did not end well (exit $_rl_pre), see $AU_LOG_FILE" ;;
        esac

        AU_RELEASE_PRE=${AU_LAST_SUMMARY:-upgraded}
        be plan >"$AU_TMP/pre-plan" || die "upgrade simulation failed"

        # What is still pending (held back, say) is left to be seen to
        if [ -s "$AU_TMP/pre-plan" ]; then
            die "upgrades within the current release are still pending after a run (held back?): $(cut -f 1 "$AU_TMP/pre-plan" | words_line)"
        fi

        printf '\nThe release upgrade:\n'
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

    if ! be release_switch "$_rl_next"; then
        die "release upgrade not started: no package source to switch to $_rl_next, see $AU_LOG_FILE"
    fi

    run_main
    _rl_rc=$?
    release_restore_unless_started

    return "$_rl_rc"
}
