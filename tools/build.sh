#!/bin/sh
# build.sh - merge src/autoupgrade.sh and src/lib into dist/autoupgrade

set -eu

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
version=${VERSION:-$(cat "$top/VERSION")}
rev=$(git -C "$top" rev-parse --short HEAD 2>/dev/null || echo nogit)
out="$top/dist/autoupgrade"

# Print every library in load order, without its shebang line
emit_libs() {
    while IFS= read -r lib; do

        case "$lib" in
        '' | '#'*) continue ;;
        esac

        printf '# ---- lib/%s ----\n' "$lib"
        awk 'NR == 1 && /^#!/ { next } { print }' "$top/src/lib/$lib"
        printf '\n'
    done <"$top/src/lib/ORDER"
}

# Copy the main script, replacing the development loader block
merge() {
    in_block=0

    while IFS= read -r line; do

        case "$line" in
        '# @@LIBS_BEGIN@@')
            in_block=1
            emit_libs
            ;;
        '# @@LIBS_END@@')
            in_block=0
            ;;
        *)

            if [ "$in_block" = 0 ]; then
                printf '%s\n' "$line"
            fi
            ;;
        esac
    done <"$top/src/autoupgrade.sh"
}

mkdir -p "$top/dist"
merge | sed -e "s/@VERSION@/$version/" -e "s/@GITREV@/$rev/" >"$out.tmp"

# Refuse to publish a file with syntax errors
sh -n "$out.tmp"
chmod 755 "$out.tmp"
mv -f "$out.tmp" "$out"
printf 'built %s (%s, %s)\n' "$out" "$version" "$rev"
