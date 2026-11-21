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

if [ "$mode" = full ]; then
    cat "$out"
else
    echo "Checks after the install:"

    # Sections are the lines without indent; an item's details follow it
    # indented further than the tag
    awk '
        /^Result:/ { next }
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
        END { if (!problems) print "  no problems found" }
    ' "$out"
fi

result=$(grep '^Result:' "$out" | tail -n 1)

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
