#!/bin/sh
# check-report.sh - run "autoupgrade --check" on a host after a deploy
#
# Usage: check-report.sh full|problems COMMAND [ARG ...]
#
#   full      the whole check report
#   problems  only the failures and warnings, under the name of their
#             section, and the result line
#
# Ends with a "#check <result>" line for tools/deploy.sh. Always exits 0:
# the install itself went through, the report tells what to fix.

mode=$1
shift
out=$(mktemp)
trap 'rm -f "$out"' EXIT
"$@" >"$out" 2>&1
result=$(grep '^Result:' "$out" | tail -n 1)

# An upgrade run is going on there and holds the lock: not a problem of
# the host, only no check now
if [ -z "$result" ] && grep -q 'another autoupgrade run holds ' "$out"; then
    echo "Checks after the install:"
    echo "  not checked: an autoupgrade run is going on there right now"
    echo "#check not checked, a run is going on there"
    exit 0
fi

if [ "$mode" = full ]; then
    cat "$out"
else
    echo "Checks after the install:"

    # Sections are the lines without indent; an item's details follow it
    # indented further than the tag
    awk '
        /^Result:/ { finished = 1; next }
        /^[^ ]/ { section = $0; shown = 0; keep = 0; next }
        /^  \[(FAIL|warn)\]/ {
            if (!shown) {
                print "  " section
                shown = 1
            }
            print "  " $0
            keep = 1
            problems++
            next
        }
        /^  \[/ { keep = 0; next }
        keep && /^         / { print "  " $0 }
        END { if (finished && !problems) print "  no problems found" }
    ' "$out"
fi

if [ -z "$result" ]; then
    echo "  the check did not finish, output:"
    sed 's/^/    /' "$out" | tail -n 20
    result="Result: the check did not finish"
fi

if [ "$mode" != full ]; then
    printf '  %s\n' "$result"
fi

printf '#check %s\n' "${result#Result: }"
exit 0
