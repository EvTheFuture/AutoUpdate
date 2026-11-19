#!/bin/sh
# space.sh - disk space checks (baseline floors; plan based estimates follow)

# space_free_mb PATH - free space in MiB of the filesystem holding PATH
space_free_mb() {
    df -Pk "$AU_ROOT$1" 2>/dev/null | awk 'NR == 2 { print int($4 / 1024) }'
}
