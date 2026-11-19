#!/bin/sh
# bootcfg.sh - an owned "previous kernel" entry in syslinux/extlinux and
# hand written grub configurations (diskless boot media)
#
# The entry is a copy of the default entry with every /boot/<file> path
# pointing to /boot/backup/<file> (kernel, initramfs, modloop=, xen.gz for
# mboot.c32 or multiboot2). It lives between marker lines; nothing else in
# the file is changed, and the default entry stays the default.

AU_CFG_BEGIN="# BEGIN autoupgrade previous kernel (generated, do not edit)"
AU_CFG_END="# END autoupgrade previous kernel"

# Remove the owned block from a config (stdin to stdout)
bootcfg_strip() {
    awk -v b="$AU_CFG_BEGIN" -v e="$AU_CFG_END" '
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        !skip { print }
    '
}

# awk function: point the kernel set files of a line to /boot/backup/
# (vmlinuz-*, initramfs-*, modloop-*, xen*.gz, dtbs-*), nothing else
AU_AWK_BOOT='
function boot(s,    out, i, rest) {
    gsub(/\/boot\/backup\//, "/boot/", s)
    out = ""
    while ((i = index(s, "/boot/")) > 0) {
        rest = substr(s, i + 6)
        out = out substr(s, 1, i + 5)
        if (rest ~ /^(vmlinuz-|initramfs-|modloop-|xen|dtbs-)/)
            out = out "backup/"
        s = rest
    }
    return out s
}
'

# bootcfg_syslinux_previous LABEL_TEXT - print the previous entry for a
# syslinux/extlinux config read from stdin
bootcfg_syslinux_previous() {
    bootcfg_strip | awk -v text="$1" "$AU_AWK_BOOT"'
        function lc(s) { return tolower(s) }

        lc($1) == "default" && def == "" { def = $2 }

        lc($1) == "label" {
            in_entry = ($2 == def || (def == "" && first == ""))
            if (in_entry && first == "")
                first = $2
            if (in_entry)
                found = 1
            if (!in_entry && found)
                done = 1
        }

        found && !done && lc($1) != "default" {
            line = $0
            if (lc($1) == "label")
                sub(/[^ \t]+$/, "autoupgrade-previous", line)
            else if (lc($1) == "menu" && lc($2) == "label")
                line = "  MENU LABEL " text
            else if (lc($1) == "menu" && lc($2) == "default")
                next
            print boot(line)
        }
    '
}

# bootcfg_grub_previous TITLE - print the previous menuentry for a grub
# config read from stdin (a copy of the first menuentry)
bootcfg_grub_previous() {
    bootcfg_strip | awk -v text="$1" "$AU_AWK_BOOT"'
        {
            if (done)
                next

            if (!started) {
                if ($0 !~ /^[ \t]*menuentry[ \t]/)
                    next
                started = 1
                line = $0
                sub(/menuentry[ \t]+"[^"]*"/, "menuentry \"" text "\"", line)
                sub(/--id[ \t]+[^ \t]+/, "--id autoupgrade-previous", line)
            } else {
                line = $0
            }

            print boot(line)
            depth += gsub(/\{/, "{", line) - gsub(/\}/, "}", line)

            if (depth <= 0)
                done = 1
        }
    '
}

# bootcfg_update FILE TYPE TEXT - write the owned block (previous entry)
# into a syslinux (TYPE syslinux) or grub (TYPE grub) config
bootcfg_update() {
    _bu_file=$1

    if [ "$2" = grub ]; then
        bootcfg_grub_previous "$3" <"$_bu_file" >"$AU_TMP/bootcfg-entry"
    else
        bootcfg_syslinux_previous "$3" <"$_bu_file" >"$AU_TMP/bootcfg-entry"
    fi

    if [ ! -s "$AU_TMP/bootcfg-entry" ]; then
        log WARN "no default entry found in ${_bu_file#"$AU_ROOT"}"
        return 1
    fi

    {
        bootcfg_strip <"$_bu_file"
        printf '%s\n' "$AU_CFG_BEGIN"
        cat "$AU_TMP/bootcfg-entry"
        printf '%s\n' "$AU_CFG_END"
    } >"$_bu_file.autoupgrade.tmp" && mv -f "$_bu_file.autoupgrade.tmp" "$_bu_file"
}
