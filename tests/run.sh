#!/bin/sh
# run.sh - run the test suite under every POSIX shell found on this machine

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
rc=0
ran=0

if [ ! -x "$top/dist/autoupgrade" ]; then
    echo "dist/autoupgrade missing, run: make dist" >&2
    exit 1
fi

for shell in dash "busybox ash" "bash --posix"; do

    if ! command -v "${shell%% *}" >/dev/null 2>&1; then
        echo "== $shell: not installed, skipped"
        continue
    fi

    # busybox ash runs its own applets before PATH, so on a non-Alpine host
    # busybox dpkg/apk would shadow the test stubs. It is only tested where
    # it is the system shell.
    if [ "$shell" = "busybox ash" ] && [ ! -f /etc/alpine-release ]; then
        echo "== $shell: only tested on Alpine, skipped"
        continue
    fi

    echo "== $shell"
    ran=$((ran + 1))

    # The unquoted variable is split on purpose into command and argument
    if ! AU_TEST_SHELL="$shell" $shell "$top/tests/suite.sh"; then
        rc=1
    fi
done

# The web control center, where there is a Python for it
if command -v python3 >/dev/null 2>&1; then
    echo "== web (python3)"

    if ! python3 -B "$top/tests/web_test.py"; then
        rc=1
    fi
else
    echo "== web: no python3, skipped"
fi

# The page's own logic, where there is a node for it
if command -v node >/dev/null 2>&1; then
    echo "== page (node)"

    if ! node "$top/tests/page_test.js"; then
        rc=1
    fi
else
    echo "== page: no node, skipped"
fi

if [ "$ran" = 0 ]; then
    echo "no shell to test with" >&2
    exit 1
fi

exit "$rc"
