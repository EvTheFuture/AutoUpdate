#!/bin/sh
# router.sh - the steps of an upgrade on an OpenWrt router
#
# Usage: RT_MODE=MODE [RT_...] sh -s <tools/router.sh
#        (as root on the router; run by tools/deploy.sh over ssh, nothing
#        of it stays there)
#
# OpenWrt is upgraded by flashing a whole image, made by OpenWrt's build
# server from the packages the router has (owut does the asking). The
# control center decides what comes when; this does one step at a time:
#
#   facts    what the router is and how it stands: "#rt NAME VALUE" lines
#   prepare  owut there (installed when it is missing), what is newer, the
#            image built and downloaded to /tmp, and every check that can
#            be made without flashing. RT_SERIES is the release series to
#            go to (25.12), RT_NEXT=1 says it is another one than now,
#            RT_DRY=1 looks at what is newer and stops there
#   official an image of OpenWrt's own, put to /tmp by the control center,
#            in place of prepare for a release before 24.10: the checks
#            that need no flashing. RT_SHA is what it has to be, RT_VERSION
#            its release
#   image    the image on stdout
#   clean    what the steps before left in /tmp goes
#   flash    the checks of the image once more (RT_SHA is what it has to
#            be), then sysupgrade with it: the settings are kept, the
#            router reboots
#
# The end of prepare is one line (newer: with RT_DRY only):
#   #rt result newer            there is something to upgrade
#   #rt result nothing          no newer package and no newer release
#   #rt result ready            the image passed every check
#   #rt result refused WHY      it cannot be upgraded like this
#
# Only what a router has: busybox (no stat, paste or hostname), uci, ubus,
# jsonfilter. ROOT prefixes the paths that are read (tests).
set -u
LC_ALL=C
export LC_ALL

ROOT=${ROOT:-}
mode=${RT_MODE:-facts}
image=${RT_IMAGE:-$ROOT/tmp/firmware.bin}
# Where owut writes what the build server answered: its "manifest" has
# every package of the image
manifest=${RT_MANIFEST:-$ROOT/tmp/firmware-manifest.json}
out=$ROOT/tmp/autoupgrade-router.out

# rt NAME VALUE - one line for the control center
rt() {
    printf '#rt %s %s\n' "$1" "$2"
}

# clean_up - the files of these steps, which take memory
clean_up() {
    rm -f "$out" "$out".* "$image" "$image".* "$manifest"
}

# refused WHY - the end of a step that cannot go on; nothing was flashed
refused() {
    rt result "refused $1"
    clean_up
    exit 0
}

# have COMMAND
have() {
    command -v "$1" >/dev/null 2>&1
}

# release_get KEY - a value of /etc/openwrt_release
release_get() {
    sed -n "s/^$1=//p" "$ROOT/etc/openwrt_release" 2>/dev/null | head -n 1 | tr -d "\"'"
}

# uptime_s - seconds since the start of the router: no clock that is set
# in between changes them
uptime_s() {
    read -r up_s _ </proc/uptime
    echo "${up_s%%.*}"
}

# owut_end - an owut that still runs is ended
owut_end() {
    if [ -s "$out.pid" ] && [ ! -s "$out.rc" ]; then
        kill "$(cat "$out.pid")" 2>/dev/null
    fi
}

# owut_queue N - so many builds are before this one: the control center is
# told the place it began at, the one now and the seconds in between,
# when it changes and every ten seconds
owut_queue() {
    ow_q=$(uptime_s)

    if [ -z "$ow_first" ]; then
        ow_q0=$ow_q
        echo "  in the queue of the build server, $1 before this one"
    fi

    if [ "$1" -gt "${ow_first:--1}" ]; then
        ow_first=$1
    fi

    if [ "$1" != "$ow_place" ]; then
        ow_place=$1
        ow_moved=$ow_q
        ow_status="in the queue, $1 before this one"
    elif [ $((ow_q - ow_said)) -lt 10 ]; then
        return 0
    fi

    ow_said=$ow_q
    rt queue "$ow_first $1 $((ow_q - ow_q0))"
}

# owut_show [end] - what owut wrote since the last time. How far the build
# server is comes every two seconds: shown when it changes only
owut_show() {
    ow_to=$(wc -l <"$out" | tr -d ' ')

    if [ "${1:-}" = end ]; then
        sed -n "$((ow_lines + 1)),\$p" "$out" | grep -v '^--$\|^Status: \|^Progress: ' | sed 's/^/  /'
    elif [ "$ow_to" -gt "$ow_lines" ]; then
        sed -n "$((ow_lines + 1)),${ow_to}p" "$out" | grep -v '^--$\|^Status: \|^Progress: ' | sed 's/^/  /'
    fi

    ow_lines=$ow_to
    ow_new=$(sed -n 's/^Status: *//p' "$out" | tail -n 1 | tr '_' ' ')

    case "$ow_new" in
    "queued - "[0-9]*" ahead of you")
        owut_queue "$(printf '%s' "${ow_new#queued - }" | tr -cd '0-9')"
        return 0
        ;;
    esac

    if [ -n "$ow_new" ] && [ "$ow_new" != "$ow_status" ]; then
        ow_status=$ow_new
        ow_said=$(uptime_s)
        ow_moved=$ow_said
        echo "  the build server, after $(((ow_said - ow_t0) / 60)) min $(((ow_said - ow_t0) % 60)) s: $ow_status"
        rt step "building the image: $ow_status"
    fi
}

# owut_run ARGS... - owut with these: its output is in $out and shown as
# it comes, with a sign of life every minute. The queue of the build
# server can be hours long: waited for as long as it moves. One that says
# nothing for RT_STALL seconds, that is as far as before for RT_STUCK, or
# not done after RT_LIMIT, is ended: ow_late says why then
owut_run() {
    ow_late=""
    ow_lines=0
    ow_size=0
    ow_status=""
    ow_first=""
    ow_place=""
    ow_t0=$(uptime_s)
    ow_said=$ow_t0
    ow_grown=$ow_t0
    ow_moved=$ow_t0
    rm -f "$out.rc" "$out.pid"
    : >"$out"

    (
        owut "$@" >"$out" 2>&1 &
        echo "$!" >"$out.pid"
        wait "$!"
        echo "$?" >"$out.rc"
    ) &

    while [ ! -s "$out.rc" ]; do
        sleep "${RT_TICK:-2}"
        owut_show
        ow_now=$(uptime_s)
        ow_was=$ow_size
        ow_size=$(wc -c <"$out" | tr -d ' ')

        if [ "$ow_size" != "$ow_was" ]; then
            ow_grown=$ow_now
        fi

        if [ $((ow_now - ow_grown)) -ge "${RT_STALL:-600}" ]; then
            ow_late="nothing was heard for $((${RT_STALL:-600} / 60)) minutes"
        elif [ $((ow_now - ow_moved)) -ge "${RT_STUCK:-2700}" ]; then
            ow_late="no step further in $((${RT_STUCK:-2700} / 60)) minutes${ow_status:+ ($ow_status)}"
        elif [ $((ow_now - ow_t0)) -ge "${RT_LIMIT:-21600}" ]; then
            ow_late="not done after $((${RT_LIMIT:-21600} / 60)) minutes${ow_status:+ ($ow_status)}"
        fi

        if [ -n "$ow_late" ]; then
            owut_end
            break
        fi

        if [ $((ow_now - ow_said)) -ge 60 ]; then
            echo "  still at it after $(((ow_now - ow_t0) / 60)) min${ow_status:+: $ow_status}"
            ow_said=$ow_now
        fi
    done

    owut_show end
    ow_rc=$(cat "$out.rc" 2>/dev/null)
    rm -f "$out.rc" "$out.pid"
    [ -z "$ow_late" ] || return 124
    return "${ow_rc:-1}"
}

# protos - the kinds of the network interfaces in the settings, a line
# each (dhcp, static, wireguard, pppoe)
protos() {
    uci -q show network 2>/dev/null | sed -n "s/^network\\.[^.]*\\.proto='\\(.*\\)'\$/\\1/p" | sort -u
}

# needed - the packages without which the router could not be reached
# again, or would have no line out: what its settings use of what a plain
# image does not have, and the ssh server it runs
needed() {
    protos | while read -r n_proto; do

        case "$n_proto" in
        wireguard) printf '%s\n' kmod-wireguard wireguard-tools ;;
        amneziawg) printf '%s\n' kmod-amneziawg amneziawg-tools ;;
        pppoe) echo ppp-mod-pppoe ;;
        qmi) echo uqmi ;;
        mbim) echo umbim ;;
        ncm) echo comgt-ncm ;;
        modemmanager) echo modemmanager ;;
        l2tp) echo xl2tpd ;;
        esac
    done

    if [ -x "$ROOT/usr/sbin/dropbear" ]; then
        echo dropbear
    fi

    if [ -x "$ROOT/usr/sbin/sshd" ]; then
        echo openssh-server
    fi
}

# wg_state - "IF WORKING/ALL" for every WireGuard interface: its peers
# with a handshake in the last five minutes, and all of them
wg_state() {
    have wg || return 0
    wg show all latest-handshakes 2>/dev/null | awk -v now="$(date +%s)" '
        NF >= 3 {
            if (!($1 in all))
                name[++n] = $1
            all[$1]++
            if (now - $NF <= 300)
                ok[$1]++
        }
        END {
            for (i = 1; i <= n; i++)
                print name[i] " " ok[name[i]] + 0 "/" all[name[i]]
        }'
}

# not_kept - the files somebody put on the router that are in no package
# and not among what an upgrade keeps (sysupgrade -l): they are gone after
# it. Only where there is an overlay to look at. What the system makes
# itself is none of them: the same files that sysupgrade -o leaves out,
# the copies passwd- and shadow- of who adds a user, and the calibration
# of the wifi, read from its partition at every boot
not_kept() {
    [ -d "$ROOT/overlay/upper" ] || return 0

    {
        sysupgrade -l 2>/dev/null
        cat "$ROOT"/usr/lib/opkg/info/*.list 2>/dev/null

        # apk: "F:" is a directory, the "R:" after it are files in it
        awk '/^F:/ { d = substr($0, 3); next } /^R:/ { print "/" d (d == "" ? "" : "/") substr($0, 3) }' \
            "$ROOT/lib/apk/db/installed" 2>/dev/null
    } | sort -u >"$out.kept"

    find "$ROOT/overlay/upper" -type f 2>/dev/null | sed "s|^$ROOT/overlay/upper||" |
        grep -v '^/\(tmp\|var\|run\|lib/apk\|usr/lib/opkg\|etc/apk\|etc/uci-defaults\|etc/rc\.d\|root/\.ash_history\)' |
        grep -v '^/etc/\(board\.json\|board-base\.json\|urandom\.seed\|passwd-\|shadow-\|group-\|gshadow-\|luci-uploads/\.placeholder\)$\|-opkg$\|\.apk-new$' |
        grep -v '^/lib/firmware/ath1[0-9]k/\(pre-\)\{0,1\}cal-[a-z]*-[^/]*\.bin$' |
        sort -u >"$out.there"
    awk 'NR == FNR { kept[$0] = 1; next } !($0 in kept)' "$out.kept" "$out.there"
    rm -f "$out.kept" "$out.there"
}

# image_check - what sysupgrade says of the image without flashing it;
# false, and why in ic_why, when it would refuse it
image_check() {
    ic_why=""

    if sysupgrade -T "$image" >"$out.test" 2>&1; then
        rm -f "$out.test"
        return 0
    fi

    sed 's/^/  sysupgrade: /' "$out.test"

    # "(1.1->1.0)": the version its settings say they are, and that of the
    # image. When the model itself (board.json) has the one of the image,
    # the settings brought another one along from another router
    ic_v=$(sed -n 's/.*config is incompatible.*(\([0-9.]*\)->\([0-9.]*\)).*/\1 \2/p' "$out.test" | head -n 1)
    ic_own=$(jsonfilter -i "$ROOT/etc/board.json" -e '@.system.compat_version' 2>/dev/null)

    if [ -n "$ic_v" ] && [ -f "$ROOT/etc/board.json" ] && [ "${ic_own:-1.0}" = "${ic_v#* }" ]; then
        ic_why="its settings say they are version ${ic_v% *}, and this model is ${ic_v#* }: that line came with settings from another router. When its network works as it should, on the router: uci set system.@system[0].compat_version='${ic_v#* }' && uci commit system, then try again"
    elif grep -q 'config is incompatible' "$out.test"; then
        ic_why="this router can take the image only without its settings (network ports are named differently in it): upgrade it by hand, on site"
    elif grep -q 'image is incompatible' "$out.test"; then
        ic_why="the flash layout or the boot loader of this model changed: it takes the steps of its page on openwrt.org, once, by hand"
    elif grep -q 'not supported by this image' "$out.test"; then
        ic_why="the image is for another board than $(cat "$ROOT/tmp/sysinfo/board_name" 2>/dev/null)"
    elif grep -q 'metadata not present' "$out.test"; then
        ic_why="the image is not whole, or no image to upgrade with"
    else
        ic_why=$(grep -v '^ *$' "$out.test" | tail -n 1)
        ic_why="sysupgrade refuses the image${ic_why:+: $ic_why}"
    fi

    rm -f "$out.test"
    return 1
}

# added - the packages somebody put on the router by name (opkg): they are
# not in an image of OpenWrt's own
added() {
    for ad_f in "$ROOT"/overlay/upper/usr/lib/opkg/info/*.control; do
        [ -f "$ad_f" ] || continue
        ad_p=${ad_f##*/}
        awk -v p="${ad_p%.control}" '
            /^Package: / { on = ($2 == p) }
            on && /^Status: .* user/ { print p; exit }' "$ROOT/usr/lib/opkg/status" 2>/dev/null
    done
}

# image_ready VERSION - the checks of the image in /tmp that every one goes
# through, and what the control center has to know of it
image_ready() {

    # On a PC the settings are put on /boot for the time of the upgrade,
    # and are cut off without a word when they do not fit there
    if awk '$2 == "/boot" { found = 1 } END { exit !found }' "$ROOT/proc/mounts" 2>/dev/null; then

        if sysupgrade -b "$out.tgz" >/dev/null 2>&1; then
            kb=$((($(wc -c <"$out.tgz") + 1023) / 1024))
            free=$(df -Pk "$ROOT/boot" 2>/dev/null | awk 'NR == 2 { print $4 }')

            if [ $((kb + 2048)) -gt "${free:-0}" ]; then
                rm -f "$out.tgz"
                refused "the settings to keep are $kb KB and /boot has ${free:-0} KB free: take large files out of /etc/sysupgrade.conf"
            fi
        fi

        rm -f "$out.tgz"
    fi

    not_kept >"$out.lost"

    if [ -s "$out.lost" ]; then
        echo "  [warn] $(wc -l <"$out.lost" | tr -d ' ') file(s) in no package that an upgrade does not keep (they are in the backup; a line in /etc/sysupgrade.conf keeps one):"
        head -n 10 "$out.lost" | sed 's/^/           /'
    fi

    rm -f "$out" "$out.lost"
    rt version "$1"
    rt size "$(wc -c <"$image" | tr -d ' ')"
    rt sha "$(sha256sum "$image" | cut -d ' ' -f 1)"
    rt result ready
}

if [ "$(sed -n 's/^ID=//p' "$ROOT/etc/os-release" 2>/dev/null | tr -d "\"'")" != openwrt ]; then
    echo "router.sh: this is no OpenWrt" >&2
    exit 1
fi

if [ -z "$ROOT" ] && [ "$(id -u)" != 0 ]; then
    echo "router.sh: this needs root on the router" >&2
    exit 1
fi

release=$(release_get DISTRIB_RELEASE)

case "$mode" in
facts)
    rt release "$release"
    rt revision "$(release_get DISTRIB_REVISION)"
    rt target "$(release_get DISTRIB_TARGET)"
    rt board "$(cat "$ROOT/tmp/sysinfo/board_name" 2>/dev/null)"
    rt model "$(cat "$ROOT/tmp/sysinfo/model" 2>/dev/null)"
    rt kernel "$(uname -r)"
    rt bootid "$(cat "$ROOT/proc/sys/kernel/random/boot_id" 2>/dev/null)"
    wg_state | sed 's/^/#rt wg /'
    needed | sort -u | sed 's/^/#rt needs /'
    added | sed 's/^/#rt added /'

    # The network interfaces that are up, by their names in the settings
    ubus call network.interface dump 2>/dev/null | jsonfilter -e '@.interface[@.up=true].interface' 2>/dev/null |
        sed 's/^/#rt up /'
    ;;
prepare)
    case "$release" in
    2[4-9].* | [3-9][0-9].*) ;;
    *) refused "OpenWrt $release: the tool that asks for an image (owut) works from 24.10 on" ;;
    esac

    series=${RT_SERIES:-${release%.*}}
    clean_up

    if ! have owut && [ "${RT_DRY:-0}" = 1 ]; then
        refused "the tool that asks for an image (owut) is not on this router: a run that is no dry run installs it"
    fi

    if ! have owut; then
        echo "owut is not on this router: installing it"

        if have apk; then
            apk -U add owut >"$out" 2>&1
        else
            { opkg update && opkg install owut; } >"$out" 2>&1
        fi

        if ! have owut; then
            tail -n 5 "$out" | sed 's/^/  /'
            refused "owut could not be installed (see above)"
        fi

        echo "changed on this router: the package owut was installed (with what it needs); it stays, also in the new image"
    fi

    # When the connection ends, owut does too, and not some time later
    trap owut_end EXIT
    trap 'exit 1' HUP INT PIPE TERM

    # What is newer. owut ends with an error when something is in the way
    echo "looking for what is newer in OpenWrt $series ..."
    rt step "looking for what is newer"
    owut_run check -v -V "$series" && rc=0 || rc=$?
    missing=$(awk '/ missing to-version/ { printf "%s%s", (n++ ? ", " : ""), $1 }' "$out")

    if [ -n "$ow_late" ]; then
        refused "owut did not get to an end: $ow_late. Try again later"
    fi

    if [ -n "$missing" ]; then
        refused "OpenWrt $series does not have these packages of this router: $missing. Remove them (or put them on again after an upgrade by hand)"
    fi

    if [ "$rc" != 0 ]; then
        why=$(grep -i 'error' "$out" | tail -n 1 | sed 's/^ERROR: *//')
        refused "owut finds something in the way${why:+: $why}"
    fi

    if grep -q 'There are no changes' "$out"; then
        rm -f "$out"
        rt result nothing
        exit 0
    fi

    if [ "${RT_DRY:-0}" = 1 ]; then
        rm -f "$out"
        rt result newer
        exit 0
    fi

    # Older versions of some packages in the new image. From one series to
    # the next that is a matter of how they are numbered; within one it is
    # something to look at first
    force=""

    if grep -q 'package downgrades' "$out"; then

        if [ "${RT_NEXT:-0}" != 1 ]; then
            refused "some packages would get an older version (see above, downgrade): the build server may not have caught up yet, try again tomorrow"
        fi

        echo "some packages have a lower version number in the new series: that is usual, going on"
        force=--force
    fi

    # The build server is often busy, or a little behind the packages:
    # three times, then it is said
    try=1

    while :; do
        echo "asking the build server for an image (try $try of 3): some minutes, much longer when others are before this one ..."
        rt step "building the image"
        # shellcheck disable=SC2086
        owut_run download -v --keep $force -V "$series" -i "$image" && rc=0 || rc=$?

        if [ -n "$ow_late" ]; then
            refused "no image came from the build server: $ow_late. Try again later: a build keeps its place there, and is often ready then"
        fi

        # An image that came and that the router refuses is not built
        # another way the next time
        if [ "$rc" = 0 ] || [ -s "$image" ] || [ "$try" -ge 3 ]; then
            break
        fi

        try=$((try + 1))
        sleep "${RT_RETRY:-60}"
    done

    if [ ! -s "$image" ]; then
        why=$(grep -i 'error' "$out" | grep -v '^Traceback' | head -n 1 | sed 's/^ERROR: *//')
        refused "no image came from the build server${why:+: $why}. It may be busy or behind: try again later"
    fi

    echo "trying the image out, without flashing it ..."
    rt step "checking the image"

    if ! image_check; then
        refused "$ic_why"
    fi

    if [ "$rc" != 0 ]; then
        why=$(grep -i 'error' "$out" | head -n 1 | sed 's/^ERROR: *//')
        refused "the image is not what was asked for${why:+: $why}"
    fi

    # What the way back to this router needs has to be in the image: from
    # the list of the build server, not from what was asked of it
    lacks=""

    for pkg in $(needed | sort -u); do

        if [ -z "$(jsonfilter -i "$manifest" -e "@.manifest['$pkg']" 2>/dev/null)" ]; then
            lacks="$lacks${lacks:+, }$pkg"
        fi
    done

    if [ -n "$lacks" ]; then
        refused "the image lacks what this router needs to be reached again: $lacks"
    fi

    image_ready "$(jsonfilter -i "$manifest" -e '@.version_number' 2>/dev/null)"
    ;;
official)
    if [ "$(sha256sum "$image" 2>/dev/null | cut -d ' ' -f 1)" != "${RT_SHA:-none}" ]; then
        refused "the image did not get to the router whole (is there room in /tmp?)"
    fi

    echo "trying the image out, without flashing it ..."
    rt step "checking the image"

    if ! image_check; then
        refused "$ic_why"
    fi

    image_ready "${RT_VERSION:-}"
    ;;
image)
    cat "$image"
    ;;
clean)
    clean_up
    ;;
flash)
    if [ "$(sha256sum "$image" 2>/dev/null | cut -d ' ' -f 1)" != "${RT_SHA:-none}" ]; then
        refused "the image in /tmp is not the one that was checked"
    fi

    if ! image_check; then
        refused "$ic_why"
    fi

    # The connection ends with this one: the line says it got here. The
    # service that flashes ends all others first, ubus among them, so its
    # answer never comes: that is no failure
    rt result flashing
    sysupgrade "$image" 2>&1 | sed '/^Command failed: ubus call system sysupgrade .*(Connection failed)$/d; s/^/  /'
    ;;
*)
    echo "router.sh: RT_MODE is facts, prepare, official, image, clean or flash" >&2
    exit 1
    ;;
esac
