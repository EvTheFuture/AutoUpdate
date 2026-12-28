#!/bin/sh
# bootcfg.sh - an owned "previous kernel" entry in syslinux/extlinux and
# hand written grub configurations (diskless boot media)
#
# The entry is a copy of the default entry with every /boot/<file> path
# pointing to /boot/backup/<file> (kernel, initramfs, modloop=, xen.gz for
# mboot.c32 or multiboot2); a modloop= is added when the default entry has
# none. It lives between marker lines; nothing else in the file is changed,
# and the default entry stays the default.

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

# awk function: point the kernel set files of a line to /boot/<dir>/ (awk
# variable dir: backup, backup.2, ...; vmlinuz-*, initramfs-*, modloop-*,
# xen*.gz, dtbs-*), nothing else
AU_AWK_BOOT='
function boot(s,    out, i, rest) {
    gsub(/\/boot\/backup(\.[0-9]+)?\//, "/boot/", s)
    out = ""
    while ((i = index(s, "/boot/")) > 0) {
        rest = substr(s, i + 6)
        out = out substr(s, 1, i + 5)
        if (rest ~ /^(vmlinuz-|initramfs-|modloop-|xen|dtbs-)/)
            out = out dir "/"
        s = rest
    }
    return out s
}
'

# bootcfg_syslinux_previous LABEL_TEXT [ID [DIR]] - print the previous
# entry for a syslinux/extlinux config read from stdin
bootcfg_syslinux_previous() {
    bootcfg_strip | awk -v text="$1" -v id="${2:-autoupgrade-previous}" -v dir="${3:-backup}" "$AU_AWK_BOOT"'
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
                sub(/[^ \t]+$/, id, line)
            else if (lc($1) == "menu" && lc($2) == "label")
                line = "  MENU LABEL " text
            else if (lc($1) == "menu" && lc($2) == "default")
                next
            print boot(line)
        }
    '
}

# bootcfg_grub_previous TITLE [ID [DIR]] - print the previous menuentry for
# a grub config read from stdin (a copy of the first menuentry)
bootcfg_grub_previous() {
    bootcfg_strip | awk -v text="$1" -v id="${2:-autoupgrade-previous}" -v dir="${3:-backup}" "$AU_AWK_BOOT"'
        {
            if (done)
                next

            if (!started) {
                if ($0 !~ /^[ \t]*menuentry[ \t]/)
                    next
                started = 1
                line = $0
                sub(/menuentry[ \t]+"[^"]*"/, "menuentry \"" text "\"", line)
                sub(/--id[ \t]+[^ \t]+/, "--id " id, line)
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

# bootcfg_add_modloop TYPE [DIR] - an entry (stdin to stdout) that boots
# the kernel in /boot/DIR/ without naming a modloop gets modloop=/boot/DIR/
# modloop-<flavor>: without it the initramfs mounts the default
# /boot/modloop-<flavor>, which belongs to the new kernel. The option goes
# right after the kernel path (multiboot2/module2, linux, mboot.c32
# APPEND), or into the APPEND line when a syslinux KERNEL/LINUX line names
# the kernel
bootcfg_add_modloop() {
    awk -v type="$1" -v dir="${2:-backup}" '
        { lines[++n] = $0 }
        /modloop=/ { has = 1 }

        END {
            prefix = "/boot/" dir "/vmlinuz-"

            for (i = 1; i <= n; i++) {
                line = lines[i]
                first = tolower(line)
                sub(/^[ \t]+/, "", first)
                sub(/[ \t].*/, "", first)
                at = index(line, prefix)

                if (!has && !added && at > 0) {
                    rest = substr(line, at + length(prefix))
                    flavor = rest
                    sub(/[ \t].*/, "", flavor)
                    after = substr(rest, length(flavor) + 1)
                    opt = "modloop=/boot/" dir "/modloop-" flavor

                    if (type == "syslinux" && (first == "kernel" || first == "linux")) {
                        pending = opt
                    } else {
                        line = substr(line, 1, at - 1) prefix flavor " " opt after
                        added = 1
                    }
                } else if (!has && !added && pending != "" && first == "append") {
                    match(line, /^[ \t]*[Aa][Pp][Pp][Ee][Nn][Dd][ \t]+/)
                    line = substr(line, 1, RLENGTH) pending " " substr(line, RLENGTH + 1)
                    added = 1
                }

                print line
            }

            if (!has && !added && pending != "")
                print "  APPEND " pending
        }
    '
}

# bootcfg_entry FILE TYPE TEXT [ID [DIR]] - print the previous entry for a
# config, booting the set in /boot/DIR/ (default backup)
bootcfg_entry() {
    if [ "$2" = grub ]; then
        bootcfg_grub_previous "$3" "${4:-}" "${5:-}" <"$1"
    else
        bootcfg_syslinux_previous "$3" "${4:-}" "${5:-}" <"$1"
    fi | bootcfg_add_modloop "$2" "${5:-backup}"
}

# bootcfg_want FILE TYPE LIST - the entries for every line "DIR<TAB>ID<TAB>
# TEXT" of the file LIST, in its order
bootcfg_want() {
    while IFS="$AU_TAB" read -r _bw_dir _bw_id _bw_text; do
        bootcfg_entry "$1" "$2" "$_bw_text" "$_bw_id" "$_bw_dir"
    done <"$3"
}

# bootcfg_block FILE - the owned block of a config, without the markers
bootcfg_block() {
    awk -v b="$AU_CFG_BEGIN" -v e="$AU_CFG_END" '
        $0 == b { on = 1; next }
        $0 == e { on = 0; next }
        on { print }
    ' "$1"
}

# bootcfg_write FILE TYPE LIST - write the owned block with the entries of
# LIST (see bootcfg_want) into a syslinux (TYPE syslinux) or grub (TYPE
# grub) config
bootcfg_write() {
    _bu_file=$1
    bootcfg_want "$_bu_file" "$2" "$3" >"$AU_TMP/bootcfg-entry"

    if [ ! -s "$AU_TMP/bootcfg-entry" ]; then
        log WARN "no default entry found in ${_bu_file#"$AU_ROOT"}"
        return 1
    fi

    {
        bootcfg_strip <"$_bu_file"
        printf '%s\n' "$AU_CFG_BEGIN"
        cat "$AU_TMP/bootcfg-entry"
        printf '%s\n' "$AU_CFG_END"
    } >"$_bu_file.autoupgrade.tmp" && file_replace "$_bu_file.autoupgrade.tmp" "$_bu_file"
}

# bootcfg_update FILE TYPE TEXT - the owned block with one entry for the
# set in /boot/backup/
bootcfg_update() {
    printf 'backup%sautoupgrade-previous%s%s\n' "$AU_TAB" "$AU_TAB" "$3" >"$AU_TMP/bootcfg-list"
    bootcfg_write "$1" "$2" "$AU_TMP/bootcfg-list"
}

# bootcfg_grub_default FILE DEFAULT - the entry a grub.cfg starts when its
# default is DEFAULT (a number, a title, an ID, or a way through submenus
# with > between them): "KIND<TAB>TITLE", KIND xen, linux, xen-lkg or
# linux-lkg (with the saved fallback kernel or hypervisor), other or
# submenu. A default that is not there is the first entry, as grub does it.
# With DEFAULT "?xen": the first Xen entry at the top without a fallback
bootcfg_grub_default() {
    awk -v want="$2" '
        # The quoted text after the start of a line
        function quoted(text,   q, i, c, out) {
            q = substr(text, 1, 1)
            if (q != "\047" && q != "\"")
                return ""
            out = ""
            for (i = 2; i <= length(text); i++) {
                c = substr(text, i, 1)
                if (c == q) {
                    # A single quote in a title is written as four signs
                    if (q == "\047" && substr(text, i, 4) == "\047\\\047\047") {
                        out = out q
                        i += 3
                        continue
                    }
                    break
                }
                out = out c
            }
            return out
        }
        /^[ \t]*(menuentry|submenu)[ \t]/ {
            line = $0
            sub(/^[ \t]*/, "", line)
            sort = (line ~ /^submenu/ ? "submenu" : "other")
            sub(/^[a-z]+[ \t]+/, "", line)
            n++
            up[n] = inside[depth] + 0
            place[n] = count[up[n]]++
            title[n] = quoted(line)
            kind[n] = sort
            if (match(line, /(menuentry_id_option|--id)[ \t]+/))
                id[n] = quoted(substr(line, RSTART + RLENGTH))
            depth++
            inside[depth] = n
            now = n
            next
        }
        /\{[ \t]*$/ {
            inside[depth + 1] = inside[depth]
            depth++
            next
        }
        /^[ \t]*\}[ \t]*$/ {
            if (depth > 0)
                depth--
            now = inside[depth] + 0
            next
        }
        now && kind[now] != "submenu" && $1 ~ /^(multiboot2?|xen_hypervisor)$/ {
            kind[now] = "xen"
            if ($2 ~ /-lkg/)
                old[now] = 1
        }
        now && kind[now] != "submenu" && $1 ~ /^(linux(16|efi)?|module2?|xen_module)$/ {
            if (kind[now] == "other")
                kind[now] = "linux"
            if ($0 ~ /\/vmlinu[xz][^ \t]*-lkg/)
                old[now] = 1
        }
        END {
            at = 0
            if (want == "?xen") {
                for (i = 1; i <= n && !at; i++)
                    if (!up[i] && kind[i] == "xen" && !old[i])
                        at = i
            } else {
                parts = split(want, part, ">")
                if (!parts)
                    part[parts = 1] = "0"
                for (p = 1; p <= parts; p++) {
                    found = first = 0
                    for (i = 1; i <= n && !found; i++) {
                        if (up[i] != at)
                            continue
                        if (!first)
                            first = i
                        if (part[p] ~ /^[0-9]+$/ ? place[i] == part[p] + 0 : (title[i] == part[p] || id[i] == part[p]))
                            found = i
                    }
                    if (!found && p > 1)
                        break
                    at = (found ? found : first)
                }
            }
            if (at)
                printf "%s%s\t%s\n", kind[at], (old[at] ? "-lkg" : ""), title[at]
        }
    ' "$1"
}

# grub_xen_check - on a dom0 that grub-mkconfig entries started: grub must
# start a Xen entry again. Its default is often a number, and a kernel more
# in /boot (the saved fallback) moves the entries: number 1, Xen until
# then, is Linux without Xen after it. Returns 1 when it would be that
grub_xen_check() {
    _gx_cfg="$AU_ROOT/boot/grub/grub.cfg"

    # "placeholder" is what grub-mkconfig puts first on the kernel line of a
    # Xen entry: without it something else booted this system, and a
    # grub.cfg here says nothing about the next boot
    if [ "$(xen_role)" != dom0 ] || [ ! -r "$_gx_cfg" ]; then
        return 0
    fi

    case "$(cat "$AU_ROOT/proc/cmdline" 2>/dev/null)" in
    placeholder*) ;;
    *) return 0 ;;
    esac

    if ! grep -q '^### BEGIN /etc/grub.d/' "$_gx_cfg"; then
        return 0
    fi

    # shellcheck disable=SC2016
    _gx_def=$(sed -n 's/^[ \t]*set default="\([^"]*\)".*/\1/p' "$_gx_cfg" | grep -v '^\${next_entry}$' | tail -n 1)

    # shellcheck disable=SC2016
    if [ "$_gx_def" = '${saved_entry}' ]; then
        _gx_env="$AU_ROOT/boot/grub/grubenv"

        # One boot with another entry was asked for (grub-reboot)
        if grep -q '^next_entry=.' "$_gx_env" 2>/dev/null; then
            return 0
        fi

        _gx_def=$(sed -n 's/^saved_entry=//p' "$_gx_env" 2>/dev/null | tail -n 1)
    fi

    case "$_gx_def" in
    *'$'*) return 0 ;;
    esac

    _gx_what=$(bootcfg_grub_default "$_gx_cfg" "${_gx_def:-0}")
    _gx_title=${_gx_what#*"$AU_TAB"}
    _gx_xen=$(bootcfg_grub_default "$_gx_cfg" '?xen')
    _gx_xen=${_gx_xen#*"$AU_TAB"}
    _gx_fix="name the Xen entry in /etc/default/grub, then run update-grub"

    if [ -n "$_gx_xen" ]; then
        _gx_fix="GRUB_DEFAULT='$_gx_xen' in /etc/default/grub, then update-grub"
    fi

    case "${_gx_what%%"$AU_TAB"*}" in
    linux | linux-lkg)
        check_item fail "grub starts '$_gx_title' next, Linux without Xen (its default is ${_gx_def:-0}); fix: $_gx_fix"
        return 1
        ;;
    xen-lkg)
        check_item warn "grub starts '$_gx_title' next, the saved fallback and not what is installed (its default is ${_gx_def:-0}); fix: $_gx_fix"
        ;;
    xen)

        # A number that the next saved fallback kernel moves
        case "$_gx_def" in
        "" | 0 | *[!0-9]*) check_item ok "grub starts a Xen entry next: $_gx_title" ;;
        *)
            check_item warn "grub starts entry number $_gx_def next, '$_gx_title': right now, but a kernel more in /boot (a saved fallback) moves the numbers and it is Linux without Xen then; fix: $_gx_fix"
            ;;
        esac
        ;;
    esac

    return 0
}
