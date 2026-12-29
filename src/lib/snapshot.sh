#!/bin/sh
# snapshot.sh - ZFS snapshots before a release upgrade (SNAPSHOT=release)
#
# "autoupgrade --snapshot [WHAT...]" takes them on the host that holds the
# data: its own datasets (SNAPSHOT_DATASETS, or found: snapshot_own)
# without arguments, else each
# WHAT: a dataset (pool/data), a device or file (/dev/zvol/pool/vm) or a
# guest by its name. A Proxmox VE guest is snapshotted with qm or pct (all
# its disks and its configuration), a Xen guest by the volumes its disks
# are on; a disk another domain serves is only reported ("elsewhere DOMAIN
# DEVICE"), for whoever asked to go there. Every snapshot made is printed
# as "snapshot NAME"; of the ones made here the newest SNAPSHOT_KEEP stay
# per dataset or guest. Only names with autoupgrade in them are removed.
#
# A volume found as the disk of a guest, or behind a device, whose name
# matches SNAPSHOT_EXCLUDE (swap by default) is left out and printed as
# "skipped NAME"; a dataset named as such is always taken. The ZFS
# snapshots autoupgrade has here are kept as a list in the state
# directory (snapshots), for the overview of tools/deploy.sh.
#
# A release upgrade takes the host's own snapshot first. A host whose
# disks are held elsewhere (a guest) cannot: tools/deploy.sh has the
# snapshot taken on that host and leaves a note here; without it the
# release upgrade asks on a terminal, and otherwise stops
# (SNAPSHOT_REQUIRED=yes) or goes on with a warning.
#
# "autoupgrade --snapshot-plan" says what is in such a snapshot and what is
# left out, by which rule, for this host and the Xen guests on it.

# Left by tools/deploy.sh when it had the snapshot taken elsewhere
AU_SNAPSHOT_NOTE="/run/autoupgrade-snapshot-done"

# snapshot_stamp - the time in the names of this call's snapshots (UTC)
snapshot_stamp() {
    date -u +%Y%m%d-%H%M%S
}

# snapshot_young_since - the stamp (YYYYMMDD-HHMMSS, UTC) from which on a
# snapshot is younger than SNAPSHOT_KEEP_DAYS: those stay whatever their
# number. Nothing when it is 0
snapshot_young_since() {
    if [ "${SNAPSHOT_KEEP_DAYS:-0}" -gt 0 ]; then
        date -u -d "@$(($(date +%s) - SNAPSHOT_KEEP_DAYS * 86400))" +%Y%m%d-%H%M%S 2>/dev/null
    fi
}

# snapshot_old_ones STAMPSEP - of the names on stdin (oldest first, each
# with a stamp: autoupgrade-YYYYMMDD-HHMMSS, or with STAMPSEP "_" the
# autoupgrade_YYYYMMDD_HHMMSS of Proxmox VE) the ones to remove: all but
# the newest SNAPSHOT_KEEP, and of those none younger than
# SNAPSHOT_KEEP_DAYS
snapshot_old_ones() {
    awk -v keep="$SNAPSHOT_KEEP" -v since="$(snapshot_young_since)" -v sep="$1" '
        { l[++n] = $0 }
        END {
            for (i = 1; i <= n - keep; i++) {
                stamp = l[i]
                sub(/.*autoupgrade[-_]/, "", stamp)
                gsub(sep, "-", stamp)

                # Young enough: kept, however many there are
                if (since != "" && stamp >= since)
                    continue

                print l[i]
            }
        }'
}

# snapshot_passthrough DEV - DEV is a disk of the machine (or a partition
# of one), not a volume: what the kernel has a device of the hardware for
snapshot_passthrough() {
    _spt_real=$(readlink -f "$AU_ROOT$1" 2>/dev/null)

    if [ -z "$_spt_real" ] || [ ! -e "$_spt_real" ]; then
        return 1
    fi

    _spt_name=${_spt_real##*/}
    [ -e "$AU_ROOT/sys/class/block/$_spt_name/device" ] || [ -e "$AU_ROOT/sys/class/block/$_spt_name/partition" ]
}

# snapshot_path_dataset PATH - the ZFS dataset behind a device or a file,
# nothing when it is not on ZFS here
snapshot_path_dataset() {
    # A path may have // in it (a guest's configuration), a dataset not
    case "$1" in
    *//*)
        set -- "$(printf '%s\n' "$1" | tr -s /)"
        ;;
    esac

    case "$1" in
    /dev/zvol/*)
        _sp_ds=${1#/dev/zvol/}
        # A partition of the volume
        printf '%s\n' "${_sp_ds%-part[0-9]*}"
        return 0
        ;;
    esac

    _sp_real=$(readlink -f "$1" 2>/dev/null)

    if [ -z "$_sp_real" ] || [ ! -e "$_sp_real" ]; then
        return 1
    fi

    # /dev/zdN: the name under /dev/zvol that leads to it
    if [ -b "$_sp_real" ]; then
        _sp_ds=$(find "$AU_ROOT/dev/zvol" -type l 2>/dev/null | while IFS= read -r _sp_link; do

            if [ "$(readlink -f "$_sp_link")" = "$_sp_real" ]; then
                printf '%s\n' "${_sp_link#"$AU_ROOT/dev/zvol/"}"
                break
            fi
        done)

        if [ -z "$_sp_ds" ]; then
            return 1
        fi

        printf '%s\n' "${_sp_ds%-part[0-9]*}"
        return 0
    fi

    # A file (a disk image): the filesystem it is in
    _sp_ds=$(zfs list -H -o name "$_sp_real" 2>/dev/null | head -n 1)

    if [ -z "$_sp_ds" ]; then
        return 1
    fi

    printf '%s\n' "$_sp_ds"
}

# snapshot_excluded DATASET - true when SNAPSHOT_EXCLUDE leaves DATASET
# out: its name matches one of the patterns (* and ? as in a shell), upper
# and lower case the same
snapshot_excluded() {
    _se_name=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    _se_hit=1
    _se_by=""
    # The patterns as they are, not as the names of files here
    set -f

    for _se_pat in $(printf '%s' "$SNAPSHOT_EXCLUDE" | tr '[:upper:]' '[:lower:]'); do

        # shellcheck disable=SC2254
        case "$_se_name" in
        $_se_pat)
            _se_hit=0
            _se_by=${_se_by:-$_se_pat}
            ;;
        esac
    done

    set +f
    return "$_se_hit"
}

# snapshot_record DATASET - the autoupgrade snapshots DATASET has now, in
# the list of this host's (the state directory, a snapshot a line, the
# oldest first): what tools/deploy.sh shows for it
snapshot_record() {
    _sr_f="$AU_STATE_DIR/state/snapshots"

    if [ ! -d "$AU_STATE_DIR/state" ]; then
        return 0
    fi

    {
        if [ -f "$_sr_f" ]; then
            awk -v p="$1@" 'index($0, p) != 1' "$_sr_f"
        fi

        zfs list -H -t snapshot -o name -s creation -d 1 "$1" 2>/dev/null |
            awk -v p="$1@autoupgrade-" 'index($0, p) == 1'
    } >"$_sr_f.tmp" 2>/dev/null && mv -f -- "$_sr_f.tmp" "$_sr_f"
}

# snapshot_zfs_prune DATASET - of its autoupgrade snapshots the newest
# SNAPSHOT_KEEP stay
snapshot_zfs_prune() {
    zfs list -H -t snapshot -o name -s creation -d 1 "$1" 2>/dev/null |
        awk -v p="$1@autoupgrade-" 'index($0, p) == 1' | snapshot_old_ones - |
        while IFS= read -r _sz_old; do

            # Never anything but one of our own snapshots
            case "$_sz_old" in
            *@autoupgrade-*)
                if zfs destroy "$_sz_old" 2>/dev/null; then
                    log INFO "old snapshot $_sz_old removed"
                else
                    log WARN "could not remove the old snapshot $_sz_old"
                fi
                ;;
            esac
        done
}

# snapshot_zfs DATASET... - one snapshot of them all at the same moment:
# zfs takes several at once within one pool only, so one zfs snapshot per
# pool, right after each other. When one fails, those already taken are
# removed again: all of them or none
snapshot_zfs() {
    _sz_tag="autoupgrade-$(snapshot_stamp)"
    _sz_names=""

    for _sz_ds in "$@"; do
        _sz_names="$_sz_names $_sz_ds@$_sz_tag"
    done

    if [ "$AU_DRY_RUN" = 1 ]; then
        log INFO "dry run: would snapshot$_sz_names"
        return 0
    fi

    _sz_pools=$(printf '%s\n' "$@" | cut -d / -f 1 | awk '!seen[$0]++')
    _sz_done=""

    for _sz_pool in $_sz_pools; do
        _sz_some=""

        for _sz_ds in "$@"; do

            if [ "${_sz_ds%%/*}" = "$_sz_pool" ]; then
                _sz_some="$_sz_some $_sz_ds@$_sz_tag"
            fi
        done

        # shellcheck disable=SC2086
        if ! _sz_err=$(zfs snapshot $_sz_some 2>&1); then
            log ERROR "zfs snapshot$_sz_some failed: $(printf '%s\n' "$_sz_err" | words_line)"

            for _sz_old in $_sz_done; do

                case "$_sz_old" in
                *@autoupgrade-*)
                    zfs destroy "$_sz_old" 2>/dev/null || log WARN "could not remove $_sz_old again"
                    ;;
                esac
            done

            return 1
        fi

        _sz_done="$_sz_done$_sz_some"
    done

    for _sz_ds in "$@"; do
        printf 'snapshot %s@%s\n' "$_sz_ds" "$_sz_tag"
        log DEBUG "snapshot $_sz_ds@$_sz_tag"
        snapshot_zfs_prune "$_sz_ds"
        snapshot_record "$_sz_ds" || true
    done
}

# snapshot_pve NAME - a Proxmox VE guest by its name or number, with qm
# (a VM) or pct (a container); 2 when there is no such guest
snapshot_pve() {
    _sv=""

    if have qm; then
        _sv=$(qm list 2>/dev/null | awk -v n="$1" 'NR > 1 && ($2 == n || $1 == n) { print "qm " $1; exit }')
    fi

    if [ -z "$_sv" ] && have pct; then
        _sv=$(pct list 2>/dev/null | awk -v n="$1" 'NR > 1 && ($NF == n || $1 == n) { print "pct " $1; exit }')
    fi

    if [ -z "$_sv" ]; then
        return 2
    fi

    _sv_tool=${_sv% *}
    _sv_id=${_sv#* }
    # Their names take letters, digits and _ only
    _sv_name="autoupgrade_$(snapshot_stamp | tr '-' '_')"

    if [ "$AU_DRY_RUN" = 1 ]; then
        log INFO "dry run: would run $_sv_tool snapshot $_sv_id $_sv_name"
        return 0
    fi

    if ! _sv_err=$("$_sv_tool" snapshot "$_sv_id" "$_sv_name" --description "autoupgrade: before the release upgrade" 2>&1); then
        log ERROR "$_sv_tool snapshot $_sv_id failed: $(printf '%s\n' "$_sv_err" | words_line)"
        return 1
    fi

    printf 'snapshot %s %s (%s) %s\n' "$_sv_tool" "$_sv_id" "$1" "$_sv_name"
    "$_sv_tool" listsnapshot "$_sv_id" 2>/dev/null | grep -o 'autoupgrade_[0-9_]*' | sort | snapshot_old_ones _ |
        while IFS= read -r _sv_old; do

            if "$_sv_tool" delsnapshot "$_sv_id" "$_sv_old" >/dev/null 2>&1; then
                log INFO "old snapshot $_sv_old of $_sv_tool $_sv_id removed"
            else
                log WARN "could not remove the old snapshot $_sv_old of $_sv_tool $_sv_id"
            fi
        done
}

# snapshot_kind PATH - what a snapshot does with a device or a file, on one
# line with tabs: "take DATASET", "skip DATASET PATTERN" (SNAPSHOT_EXCLUDE:
# swap and the like, nothing to go back to), "own PATH" (a disk of the
# machine passed through whole: its data is the guest's to look after), or
# "bad PATH" (not on ZFS here)
snapshot_kind() {
    if _sk_ds=$(snapshot_path_dataset "$1") && [ -n "$_sk_ds" ]; then

        if snapshot_excluded "$_sk_ds"; then
            printf 'skip\t%s\t%s\n' "$_sk_ds" "$_se_by"
        else
            printf 'take\t%s\n' "$_sk_ds"
        fi
    elif snapshot_passthrough "$1"; then
        printf 'own\t%s\n' "$1"
    else
        printf 'bad\t%s\n' "$1"
    fi
}

# snapshot_xen_disks GUEST - each disk of a running Xen guest as
# snapshot_kind says it, or "elsewhere DEVICE DOMAIN" for one a driver
# domain serves. 2 when there is no such guest, 1 when it has no disk
snapshot_xen_disks() {
    if ! have xl || ! xs_available; then
        return 2
    fi

    _sx_id=$(xl domid "$1" 2>/dev/null) || return 2

    case "$_sx_id" in
    '' | *[!0-9]*) return 2 ;;
    esac

    _sx_any=0

    # Each disk: the domain that serves it and what it serves it from
    for _sx_be in $(xs ls -f "/local/domain/$_sx_id/device/vbd" 2>/dev/null |
        awk '$1 ~ /\/backend$/ { gsub(/"/, "", $3); print $3 }'); do
        _sx_any=1
        _sx_beid=$(printf '%s\n' "$_sx_be" | awk -F / '{ print $4 }')
        _sx_dev=$(xs read "$_sx_be/params" 2>/dev/null)

        # aio:/path, qcow2:/path and the like
        case "$_sx_dev" in
        /*) ;;
        *:/*) _sx_dev=${_sx_dev#*:} ;;
        esac

        if [ -z "$_sx_dev" ]; then
            continue
        fi

        if [ "$_sx_beid" != 0 ]; then
            printf 'elsewhere\t%s\t%s\n' "$_sx_dev" "$(xs read "/local/domain/$_sx_beid/name" 2>/dev/null)"
        else
            snapshot_kind "$_sx_dev"
        fi
    done

    [ "$_sx_any" = 1 ]
}

# snapshot_xen GUEST - a Xen guest that runs here: its volumes that this
# host serves; "elsewhere DOMAIN DEVICE" for a disk a driver domain
# serves. 2 when there is no such guest
snapshot_xen() {
    _sx_rc=0
    _sx_disks=$(snapshot_xen_disks "$1") || _sx_rc=$?

    if [ "$_sx_rc" = 2 ]; then
        return 2
    fi

    if [ "$_sx_rc" != 0 ]; then
        log ERROR "no disk of $1 found in xenstore"
        return 1
    fi

    _sx_list=""

    while IFS="$AU_TAB" read -r _sx_kind _sx_what _sx_dom; do

        case "$_sx_kind" in
        take)

            case " $_sx_list " in
            *" $_sx_what "*) ;;
            *) _sx_list="$_sx_list $_sx_what" ;;
            esac
            ;;
        skip)
            printf 'skipped %s\n' "$_sx_what"
            log INFO "$_sx_what of $1 left out (SNAPSHOT_EXCLUDE)"
            ;;
        own)
            printf 'passthrough %s\n' "$_sx_what"
            log INFO "the disk $_sx_what of $1 is a disk of its own passed through, left out: no snapshot of it here"
            ;;
        elsewhere) printf 'elsewhere %s %s\n' "$_sx_dom" "$_sx_what" ;;
        bad)
            log ERROR "the disk $_sx_what of $1 is not on ZFS here, no snapshot of it"
            _sx_rc=1
            ;;
        esac
    done <<EOF
$_sx_disks
EOF

    if [ -n "$_sx_list" ]; then
        # shellcheck disable=SC2086
        snapshot_zfs $_sx_list || _sx_rc=1
    fi

    return "$_sx_rc"
}

# snapshot_own - this host's own datasets, on one line: SNAPSHOT_DATASETS,
# or with that empty on a host whose / is ZFS the dataset of / and those
# mounted where an upgrade writes too. Data (/home, /srv and the like) is
# not among them. Nothing where zfs does not know the dataset: a container
# sees the one of its host as its / (tools/deploy.sh looks the same way:
# remote_own_zfs_script)
snapshot_own() {
    if [ -n "$SNAPSHOT_DATASETS" ]; then
        printf '%s\n' "$SNAPSHOT_DATASETS"
        return 0
    fi

    have zfs || return 0

    _so_all=$(awk '
        BEGIN {
            n = split("/ /boot /etc /usr /opt /var /var/lib /var/lib/apt /var/lib/dpkg", want, " ")
        }

        # The last one mounted on a place is the one seen there
        { fs[$2] = ($3 == "zfs" && $1 ~ /^[A-Za-z0-9._:\/+-]+$/) ? $1 : "" }

        END {
            if (fs["/"] == "")
                exit

            for (i = 1; i <= n; i++)
                if (fs[want[i]] != "" && !seen[fs[want[i]]]++)
                    print fs[want[i]]
        }' "$AU_ROOT/proc/mounts" 2>/dev/null)

    for _so_ds in $_so_all; do

        if ! zfs list -H -o name "$_so_ds" >/dev/null 2>&1; then
            return 0
        fi
    done

    printf '%s\n' "$_so_all" | words_line
}

# snapshot_main WHAT... - --snapshot: see the top of this file
snapshot_main() {
    if [ $# = 0 ]; then
        _sm_own=$(snapshot_own)

        if [ -z "$_sm_own" ]; then
            die "nothing to snapshot: / is not on ZFS here, SNAPSHOT_DATASETS is empty, and no dataset, device or guest was named"
        fi

        # shellcheck disable=SC2086
        snapshot_zfs $_sm_own
        return
    fi

    _sm_list=""
    _sm_rc=0

    for _sm_w in "$@"; do

        case "$_sm_w" in
        /*)
            _sm_k=$(snapshot_kind "$_sm_w")
            _sm_ds=$(printf '%s\n' "$_sm_k" | cut -f 2)

            case "$_sm_k" in
            take*) _sm_list="$_sm_list $_sm_ds" ;;
            skip*)
                printf 'skipped %s\n' "$_sm_ds"
                log INFO "$_sm_ds left out (SNAPSHOT_EXCLUDE)"
                ;;
            own*)
                printf 'passthrough %s\n' "$_sm_w"
                log INFO "$_sm_w is a disk of its own passed through, left out: no snapshot of it here"
                ;;
            *)
                log ERROR "$_sm_w is not on ZFS here, no snapshot of it"
                _sm_rc=1
                ;;
            esac
            ;;
        */*) _sm_list="$_sm_list $_sm_w" ;;
        *)
            snapshot_pve "$_sm_w" && continue
            _sm_g=$?

            if [ "$_sm_g" = 2 ]; then
                snapshot_xen "$_sm_w" && continue
                _sm_g=$?
            fi

            # Not a guest: a pool by its name
            if [ "$_sm_g" = 2 ] && zfs list -H -o name "$_sm_w" >/dev/null 2>&1; then
                _sm_list="$_sm_list $_sm_w"
                continue
            fi

            if [ "$_sm_g" = 2 ]; then
                log ERROR "no guest and no dataset $_sm_w here"
            fi

            _sm_rc=1
            ;;
        esac
    done

    if [ -n "$_sm_list" ]; then
        # shellcheck disable=SC2086
        snapshot_zfs $_sm_list || _sm_rc=1
    fi

    return "$_sm_rc"
}

# snapshot_plan_lines WHO - the lines of snapshot_kind on stdin, WHO in
# front of each; a dataset that is not there is said to be so
snapshot_plan_lines() {
    while IFS="$AU_TAB" read -r _sl_kind _sl_what _sl_why; do

        if [ "$_sl_kind" = take ] && ! zfs list -H -o name "$_sl_what" >/dev/null 2>&1; then
            _sl_kind=gone
        fi

        if [ -n "$_sl_kind" ]; then
            printf '%s\t%s\t%s\t%s\n' "$1" "$_sl_kind" "$_sl_what" "$_sl_why"
        fi
    done
}

# snapshot_plan - --snapshot-plan: what a snapshot takes and what it leaves
# out, by the same rules, nothing done. A line each, with tabs: WHO (. is
# this host, else a Xen guest running here), KIND, WHAT, WHY. The kinds of
# snapshot_kind, and "gone DATASET" (named, but not there), "not DATASET
# MOUNTPOINT" (mounted here and not in the snapshot of this host), "rule
# PATTERN" (each of SNAPSHOT_EXCLUDE: another host asks for a device here)
snapshot_plan() {
    set -f

    for _sl_pat in $SNAPSHOT_EXCLUDE; do
        printf '.\trule\t%s\t\n' "$_sl_pat"
    done

    set +f
    _sl_own=$(snapshot_own)

    if [ -n "$_sl_own" ]; then
        printf '%s\n' "$_sl_own" | tr ' ' '\n' | sed "/^\$/d; s/^/take$AU_TAB/" | snapshot_plan_lines .
        awk -v own=" $_sl_own " '
            $3 == "zfs" && $1 ~ /^[A-Za-z0-9._:\/+-]+$/ && !index(own, " " $1 " ") && !seen[$1]++ && n++ < 20 {
                printf ".\tnot\t%s\t%s\n", $1, $2
            }' "$AU_ROOT/proc/mounts" 2>/dev/null
    fi

    if [ "$(xen_role)" = dom0 ] && have xl; then

        for _sl_g in $(xl list 2>/dev/null | awk 'NR > 1 && $1 != "Domain-0" { print $1 }'); do
            snapshot_xen_disks "$_sl_g" | snapshot_plan_lines "$_sl_g"
        done
    fi

    return 0
}

# snapshot_on_terminal - true when somebody is there to ask
snapshot_on_terminal() {
    [ -t 0 ] && [ -t 1 ]
}

# snapshot_before_release - SNAPSHOT=release: the snapshot before the
# package sources are switched. False stops the release upgrade
snapshot_before_release() {
    if [ "$SNAPSHOT" != release ]; then
        return 0
    fi

    _sb_note=$AU_ROOT$AU_SNAPSHOT_NOTE
    _sb_own=$(snapshot_own)

    # A note goes before datasets that were only found: snap= on the line
    # of this host had it taken elsewhere
    if [ -z "$SNAPSHOT_DATASETS" ] && [ -f "$_sb_note" ]; then
        _sb_own=""
    fi

    if [ -n "$_sb_own" ]; then
        # shellcheck disable=SC2086
        if _sb_out=$(snapshot_zfs $_sb_own); then
            report_line "Snapshot before the release upgrade: $(printf '%s\n' "$_sb_out" | sed 's/^snapshot //' | words_line)"
            return 0
        fi

        if [ "$SNAPSHOT_REQUIRED" = yes ]; then
            log ERROR "no snapshot, the release upgrade does not start (SNAPSHOT_REQUIRED=yes)"
            return 1
        fi

        log WARN "no snapshot was taken, the release upgrade goes on (SNAPSHOT_REQUIRED=no)"
        return 0
    fi

    # The disks are held elsewhere: tools/deploy.sh had the snapshot taken
    # there and says so here, not long ago
    if [ -f "$_sb_note" ] && [ $(($(date +%s) - $(date -r "$_sb_note" +%s 2>/dev/null || echo 0))) -lt 7200 ]; then
        report_line "Snapshot before the release upgrade: $(words_line <"$_sb_note")"
        rm -f "$_sb_note"
        return 0
    fi

    rm -f "$_sb_note"

    if [ "$AU_DRY_RUN" = 1 ]; then
        log INFO "dry run: no snapshot can be taken from here (the disks are held elsewhere)"
        return 0
    fi

    if snapshot_on_terminal; then
        printf '%sNo snapshot will be taken:%s this host does not hold its own disks (SNAPSHOT_DATASETS is empty),\n' "$C_YELLOW" "$C_OFF"
        printf 'and the host that does was not asked. tools/deploy.sh --run=release-upgrade (U in its overview) asks it first.\n'
        printf 'Continue anyway? [Y/n] '
        read -r _sb_ans || _sb_ans=n

        case "$_sb_ans" in
        [nN]*)
            log INFO "the release upgrade was not started: no snapshot"
            return 1
            ;;
        esac

        log WARN "no snapshot was taken, the release upgrade goes on as asked"
        return 0
    fi

    if [ "$SNAPSHOT_REQUIRED" = yes ]; then
        log ERROR "no snapshot: this host does not hold its own disks, start the release upgrade with tools/deploy.sh (it asks the host that does), or set SNAPSHOT_REQUIRED=no"
        return 1
    fi

    log WARN "no snapshot was taken (the disks are held elsewhere), the release upgrade goes on (SNAPSHOT_REQUIRED=no)"
    return 0
}
