#!/bin/sh
# disks.sh - the md arrays and the ZFS pools of this host
#
# Found by themselves, nothing is to be set. A run and --check look at
# them (check_disks), and so does every refresh of tools/deploy.sh: it
# takes this file out of the build, up to disks_details, and has the host
# run it. So the first two functions need $AU_ROOT and nothing else of
# autoupgrade.

# disks_md - the md arrays as the kernel has them, a line each:
#   ok TEXT     all of its disks are there
#   warn TEXT   it works, but a disk had read errors, or its last check
#               found places that differ
#   fail TEXT   a disk is missing or failed, or it is not running
# An array whose device is not here belongs to the host of a container
disks_md() {
    awk '
        function out(    miss, t) {
            if (name == "")
                return

            t = name (level != "" ? " (" level ")" : "")

            # What holds the disks of a firmware RAID: never active
            if (ext && state == "inactive")
                t = ""
            else if (state == "inactive")
                print name, "fail", t ": not running" (devs != "" ? ", it has only " devs : "")
            else if (state != "active")
                print name, "fail", t ": " state (failed != "" ? ", failed: " failed : "")
            else if (have < want)
                print name, "fail", t ": degraded, " have " of " want " disks" (failed != "" ? ", failed: " failed : "") (work != "" ? ", " work : "")
            else if (failed != "")
                print name, "fail", t ": failed: " failed ", another disk took its place"
            else
                print name, "ok", t ": " (want > 0 ? "all " want " disks" : "running") (work != "" ? ", " work : "")

            name = ""
        }

        /^md[^ ]* : / {
            out()
            name = $1
            state = $3
            level = failed = devs = work = ""
            have = want = ext = 0

            for (i = 4; i <= NF; i++) {
                if ($i ~ /^\(/)
                    continue

                if ($i !~ /\[[0-9]+\]/) {
                    level = $i
                    continue
                }

                d = $i
                sub(/\[.*/, "", d)
                devs = devs (devs != "" ? " " : "") d

                if ($i ~ /\(F\)/)
                    failed = failed (failed != "" ? " " : "") d
            }

            next
        }

        name == "" { next }

        / super external:/ { ext = 1 }

        match($0, /\[[0-9]+\/[0-9]+\]/) {
            split(substr($0, RSTART + 1, RLENGTH - 2), n, "/")
            want = n[1]
            have = n[2]
        }

        match($0, /(recovery|resync|reshape) *= *[0-9.]+%/) {
            work = substr($0, RSTART, RLENGTH)
            sub(/ *= */, " ", work)
            sub(/^recovery/, "rebuilding", work)
        }

        /^[^ \t]/ || /^$/ { out() }
        END { out() }' "$AU_ROOT/proc/mdstat" 2>/dev/null |
        while read -r _dm_md _dm_sev _dm_text; do

            if [ ! -e "$AU_ROOT/dev/$_dm_md" ]; then
                continue
            fi

            printf '%s %s\n' "$_dm_sev" "$_dm_text"
            _dm_dir=$AU_ROOT/sys/block/$_dm_md/md

            # Read errors that were put right from the other disks: the
            # count is kept on the disk and only grows
            for _dm_f in "$_dm_dir"/dev-*/errors; do
                _dm_n=$(cat "$_dm_f" 2>/dev/null)

                case "$_dm_n" in
                '' | 0 | *[!0-9]*) continue ;;
                esac

                _dm_d=${_dm_f%/errors}
                printf 'warn %s: %s had %s read error(s), put right from the other disks\n' "$_dm_md" "${_dm_d##*/dev-}" "$_dm_n"
            done

            # Not for mirrors: swap on one makes places that differ by itself
            case "$(cat "$_dm_dir/level" 2>/dev/null)" in
            raid[456])
                _dm_n=$(cat "$_dm_dir/mismatch_cnt" 2>/dev/null)

                case "$_dm_n" in
                '' | 0 | *[!0-9]*) ;;
                *) printf 'warn %s: %s sectors do not match, by its last check\n' "$_dm_md" "$_dm_n" ;;
                esac
                ;;
            esac
        done
}

# disks_zfs - the imported ZFS pools, the same way: fail when one is not
# ONLINE or has lost data, warn when one works and zpool status has
# something against it all the same (errors that were put right)
disks_zfs() (
    # Meant for this subshell only
    # shellcheck disable=SC2030
    PATH="$PATH:/usr/sbin:/sbin"
    LC_ALL=C
    export PATH LC_ALL

    command -v zpool >/dev/null 2>&1 || exit 0
    rc=0
    list=$(timeout "${AU_DISKS_WAIT:-20}" zpool list -H -o name,health 2>/dev/null 9>&- </dev/null) || rc=$?

    # Ended by timeout (124, busybox 143): a pool that waits for its disks
    case "$rc" in
    124 | 137 | 143)
        echo "fail zpool gives no answer: a pool may be waiting for its disks"
        exit 0
        ;;
    esac

    printf '%s\n' "$list" | while read -r pool health; do

        if [ -z "$pool" ] || [ -z "$health" ]; then
            continue
        fi

        timeout "${AU_DISKS_WAIT:-20}" zpool status -x "$pool" 2>/dev/null 9>&- </dev/null | awk -v pool="$pool" -v health="$health" '
            /^pool .* is healthy$/ { fine = 1 }
            $1 == "status:" { say = $0; sub(/^ *status: */, "", say); more = 1; next }
            /^ *(action|see|scan|config|errors|state|pool):/ { more = 0 }
            more { t = $0; sub(/^[ \t]+/, "", t); say = say " " t }
            $1 == "scan:" && / (resilver|scrub) in progress/ { busy = $2 }
            / done, / || / done$/ {
                if (busy == "resilver" && match($0, /[0-9.]+% done/))
                    work = "rebuilding " substr($0, RSTART, RLENGTH - 5)
            }
            $1 == "config:" { conf = 1; next }
            $1 == "errors:" {
                conf = 0

                if ($0 !~ /No known data errors/)
                    lost = 1
            }

            # NAME STATE READ WRITE CKSUM: the disks, not what they are
            # grouped in, which says the same again
            conf && NF >= 5 && $1 != "NAME" {
                bad = ($2 != "ONLINE" && $2 != "AVAIL" && $2 != "INUSE")
                errs = ($3 != "0" || $4 != "0" || $5 != "0")

                if (!bad && !errs)
                    next

                if ($1 == pool || $1 ~ /^(mirror|raidz[0-9]*|draid[^ ]*|spare|replacing|logs|cache|spares|special|dedup)(-[0-9]+)?$/) {
                    group = 1
                    next
                }

                d = $1

                for (i = 6; i < NF; i++)
                    if ($i == "was")
                        d = $(i + 1)

                sub(/^\/dev\//, "", d)
                n++

                if (n <= 4)
                    list = list (list != "" ? ", " : "") d (bad ? " " $2 : "") (errs ? " (errors: " $3 " read, " $4 " write, " $5 " checksum)" : "")
            }

            END {
                if (n > 4)
                    list = list " and " n - 4 " more"

                t = "ZFS pool " pool

                if (health != "ONLINE" || lost)
                    print "fail " t ": " (health != "ONLINE" ? health : "has lost data") (health != "ONLINE" && lost ? ", has lost data" : "") (list != "" ? ", " list : "") (work != "" ? ", " work : "")
                else if (list != "")
                    print "warn " t ": works, but " list (work != "" ? ", " work : "")
                else if (fine || say == "" || busy != "")
                    print "ok " t ": healthy" (work != "" ? ", " work : "")
                else
                    print "warn " t ": " substr(say, 1, 160)
            }'
    done
)

# disks_state - both
disks_state() {
    disks_md
    disks_zfs
}

# disks_details - what the kernel and zpool say themselves of what is not
# in order, for the report
disks_details() {
    if disks_md | grep -q '^\(warn\|fail\)'; then
        grep -v '^unused devices' "$AU_ROOT/proc/mdstat"
    fi

    if disks_zfs | grep -q '^\(warn\|fail\) ZFS pool '; then
        # The PATH of disks_zfs is its own, so given here again
        # shellcheck disable=SC2031
        PATH="$PATH:/usr/sbin:/sbin" timeout 20 zpool status -x 2>/dev/null 9>&- </dev/null
    fi
}

# check_disks - the section "Disks" of a run and of --check, nothing on a
# host that has neither. It does not count as a failed check: a run goes
# on, and says it at its end (run_finish). Sets AU_DISKS_BAD, what is
# broken, and AU_DISKS_NEW, what is only a sign of it and was not there at
# the last run
check_disks() {
    AU_DISKS_BAD=""
    AU_DISKS_NEW=""
    _cd_signs=""
    disks_state >"$AU_TMP/disks" 2>/dev/null

    if [ ! -s "$AU_TMP/disks" ]; then
        return 0
    fi

    report_line ""
    report_line "Disks"

    while read -r _cd_sev _cd_text; do

        case "$_cd_sev" in
        ok) check_item ok "$_cd_text" ;;
        warn)
            check_item warn "$_cd_text"
            _cd_signs="${_cd_signs:+$_cd_signs; }$_cd_text"
            ;;
        *)
            report_line "  [FAIL] $_cd_text"
            AU_DISKS_BAD="${AU_DISKS_BAD:+$AU_DISKS_BAD; }$_cd_text"
            ;;
        esac
    done <"$AU_TMP/disks"

    if [ -n "$AU_DISKS_BAD$_cd_signs" ]; then
        disks_details | head -n 60 >"$AU_TMP/disks-details"

        while IFS= read -r _cd_line; do
            report_line "         $_cd_line"
        done <"$AU_TMP/disks-details"
    fi

    # Signs are told once: again when there are others or more of them
    if [ -n "$_cd_signs" ] && [ "$(state_get disks_told 2>/dev/null)" != "$_cd_signs" ]; then
        AU_DISKS_NEW=$_cd_signs
    fi

    if [ "$AU_DRY_RUN" != 1 ] && [ "$AU_MODE" != check ]; then

        if [ -n "$_cd_signs" ]; then
            state_set disks_told "$_cd_signs" 2>/dev/null || true
        else
            state_clear disks_told 2>/dev/null || true
        fi
    fi
}
