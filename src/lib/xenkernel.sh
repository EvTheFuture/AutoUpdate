#!/bin/sh
# xenkernel.sh - uncompressed kernels for Xen PV and PVH guests
#
#
# Xen's domain builder (used by pygrub, direct kernel boot and grub-xen)
# cannot unpack every kernel compression: a dom0 built without zstd cannot
# start a zstd compressed guest kernel (Debian trixie). An uncompressed
# kernel (ELF) always loads, so the guest unpacks its own kernel image:
# from the kernel install hook and again before a reboot into it.
#
# Only standard tools are used: od, head, tail and the unpacker of the
# payload (gzip, xz, bzip2, lzop, lz4 or zstd).

# Xen guest type from the hypervisor: PV, PVH, HVM or empty
xen_guest_type() {
    cat "$AU_ROOT/sys/hypervisor/guest_type" 2>/dev/null
}

# Whether this system needs uncompressed kernels (XEN_GUEST_KERNEL)
xen_kernel_wanted() {
    case "$XEN_GUEST_KERNEL" in
    decompress) return 0 ;;
    keep) return 1 ;;
    esac

    if [ "$(xen_role)" != domU ]; then
        return 1
    fi

    # PV and the bzImage format are x86 only; Arm guests boot Image files
    case "$(uname -m)" in
    x86_64 | i?86) ;;
    *) return 1 ;;
    esac

    case "$(xen_guest_type)" in
    HVM) return 1 ;;
    # PV, PVH, and old PV kernels without guest_type
    *) return 0 ;;
    esac
}

# kimg_bytes FILE OFFSET COUNT - bytes as lowercase hex without spaces
kimg_bytes() {
    od -An -tx1 -v -j "$2" -N "$3" "$1" 2>/dev/null | tr -d ' \n'
}

# kimg_u32 FILE OFFSET - little endian 32 bit number
kimg_u32() {
    od -An -tu1 -v -j "$2" -N 4 "$1" 2>/dev/null |
        awk '{ for (i = 1; i <= NF; i++) b[i] = $i } END { print b[1] + b[2] * 256 + b[3] * 65536 + b[4] * 16777216 }'
}

# kimg_version FILE - the release of an x86 bzImage (the version string the
# setup header points to), e.g. 6.18.64-0-lts; returns 1 for other images
kimg_version() {
    # "HdrS" at 0x202
    if [ "$(kimg_bytes "$1" 514 4)" != 48647253 ]; then
        return 1
    fi

    _kg_ptr=$(kimg_bytes "$1" 526 2)
    _kg_ptr=$((0x${_kg_ptr#??} * 256 + 0x${_kg_ptr%??} + 512))
    dd if="$1" bs=1 skip="$_kg_ptr" count=80 2>/dev/null | tr '\000' '\n' | head -n 1 | awk '{ print $1 }'
}

# kimg_is_elf FILE - an uncompressed kernel
kimg_is_elf() {
    [ "$(kimg_bytes "$1" 0 4)" = 7f454c46 ]
}

# kimg_payload FILE - "offset length format tool" of a bzImage payload,
# from the boot protocol header (setup_sects, payload_offset/_length)
kimg_payload() {
    if [ "$(kimg_bytes "$1" 514 4)" != 48647253 ]; then
        return 1
    fi

    _kp_setup=$(od -An -tu1 -j 497 -N 1 "$1" | tr -d ' ')

    if [ "${_kp_setup:-0}" = 0 ]; then
        _kp_setup=4
    fi

    _kp_off=$(((_kp_setup + 1) * 512 + $(kimg_u32 "$1" 584)))
    _kp_len=$(kimg_u32 "$1" 588)

    if [ "$_kp_len" -le 4 ]; then
        return 1
    fi

    _kp_magic=$(kimg_bytes "$1" "$_kp_off" 6)

    case "$_kp_magic" in
    1f8b*) printf '%s %s gzip gzip\n' "$_kp_off" "$_kp_len" ;;
    fd377a585a00) printf '%s %s xz xz\n' "$_kp_off" "$_kp_len" ;;
    425a68*) printf '%s %s bzip2 bzip2\n' "$_kp_off" "$_kp_len" ;;
    5d000000*) printf '%s %s lzma xz\n' "$_kp_off" "$_kp_len" ;;
    894c5a*) printf '%s %s lzo lzop\n' "$_kp_off" "$_kp_len" ;;
    02214c18*) printf '%s %s lz4 lz4\n' "$_kp_off" "$_kp_len" ;;
    28b52ffd*) printf '%s %s zstd zstd\n' "$_kp_off" "$_kp_len" ;;
    *) return 1 ;;
    esac
}

# kimg_unpack FORMAT - unpack stdin to stdout with the format's tool
kimg_unpack() {
    case "$1" in
    gzip) gzip -dc ;;
    xz) xz -dc ;;
    bzip2) bzip2 -dc ;;
    lzma) xz -dc --format=lzma ;;
    lzo) lzop -dc ;;
    lz4) lz4 -dc ;;
    zstd) zstd -dcq ;;
    esac
}

# Package that provides the tool of a format
kimg_tool_package() {
    case "$1" in
    xz | lzma) echo "xz-utils (Debian) / xz (Alpine)" ;;
    lzo) echo lzop ;;
    *) echo "$1" ;;
    esac
}

# kimg_decompress IMAGE - replace IMAGE with its uncompressed kernel; the
# reason is printed when it cannot be done, nothing is changed then
kimg_decompress() {
    _kd_img=$1

    if kimg_is_elf "$_kd_img"; then
        return 0
    fi

    if ! _kd_info=$(kimg_payload "$_kd_img"); then
        echo "not a kernel image with a known compression"
        return 1
    fi

    # shellcheck disable=SC2086
    set -- $_kd_info
    _kd_off=$1
    _kd_len=$2
    _kd_fmt=$3
    _kd_tool=$4

    if ! command -v "$_kd_tool" >/dev/null 2>&1; then
        echo "the kernel is $_kd_fmt compressed and $_kd_tool is not installed (package $(kimg_tool_package "$_kd_fmt"))"
        return 1
    fi

    # The build appends the uncompressed size to the payload
    _kd_size=$(kimg_u32 "$_kd_img" $((_kd_off + _kd_len - 4)))
    _kd_free=$(df -Pk "${_kd_img%/*}" 2>/dev/null | awk 'NR == 2 { print $4 }')

    if [ "$((${_kd_free:-0} * 1024))" -lt "$_kd_size" ]; then
        echo "not enough space in ${_kd_img%/*}: $((_kd_size / 1048576)) MB needed"
        return 1
    fi

    _kd_tmp="$_kd_img.autoupgrade-tmp"

    # The trailing size makes some tools complain after the data; the
    # result is checked instead of their exit code
    tail -c +$((_kd_off + 1)) "$_kd_img" | head -c "$_kd_len" | kimg_unpack "$_kd_fmt" >"$_kd_tmp" 2>/dev/null

    _kd_got=$(wc -c <"$_kd_tmp" 2>/dev/null | tr -d ' ')

    if ! kimg_is_elf "$_kd_tmp" || [ "${_kd_got:-0}" != "$_kd_size" ]; then
        rm -f -- "$_kd_tmp"
        echo "unpacking the $_kd_fmt payload failed (${_kd_got:-0} of $_kd_size bytes)"
        return 1
    fi

    chmod 644 "$_kd_tmp"

    if ! mv -f -- "$_kd_tmp" "$_kd_img"; then
        rm -f -- "$_kd_tmp"
        echo "cannot replace $_kd_img"
        return 1
    fi

    echo "$_kd_fmt"
    return 0
}

# xen_kernel_verify KVER IMAGE - check item for a guest kernel image; the
# image is unpacked unless this is --check or --dry-run
xen_kernel_verify() {
    if ! xen_kernel_wanted; then
        return 0
    fi

    _xv_label="$1: kernel image for Xen ($(xen_guest_type || true))"

    if kimg_is_elf "$2"; then
        check_item ok "$_xv_label is uncompressed"
        return 0
    fi

    if [ "$AU_MODE" = check ] || [ "${AU_DRY_RUN:-0}" = 1 ]; then
        if _xv_info=$(kimg_payload "$2"); then
            check_item info "$_xv_label is ${_xv_info##* } compressed, it is unpacked before a reboot"
        else
            check_item warn "$_xv_label: unknown format, Xen may not load it"
        fi

        return 0
    fi

    # Not a bzImage: leave it, Xen may well load it
    if ! kimg_payload "$2" >/dev/null; then
        check_item warn "$_xv_label: unknown format, left as it is"
        return 0
    fi

    if _xv_out=$(kimg_decompress "$2"); then
        check_item ok "$_xv_label unpacked ($_xv_out)"
        return 0
    fi

    check_item fail "$_xv_label: $_xv_out; Xen may not start this kernel"
    return 1
}

# Mode --decompress-kernel IMAGE, for the kernel install hook
xen_kernel_hook() {
    if ! xen_kernel_wanted; then
        return 0
    fi

    if [ ! -s "$1" ]; then
        printf 'autoupgrade: %s missing\n' "$1" >&2
        return 1
    fi

    if _xh_out=$(kimg_decompress "$1"); then
        if [ -n "$_xh_out" ]; then
            printf 'autoupgrade: %s unpacked (%s) for Xen\n' "$1" "$_xh_out" >&2
        fi

        return 0
    fi

    printf 'autoupgrade: WARNING: %s: %s; Xen may not start this kernel\n' "$1" "$_xh_out" >&2
    return 1
}
