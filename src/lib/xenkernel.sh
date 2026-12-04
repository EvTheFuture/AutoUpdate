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
# A dom0 knows what its loader unpacks (the libraries libxenguest is
# linked against). The control center reads that from the dom0 and tells
# its guests at a deploy; a PVH guest that was told, and that the dom0
# loads, keeps a kernel of such a compression as it is packaged
# (xen_kernel_dom0_loads). A PV guest always unpacks: it may be booted by
# grub (pvgrub2) without a way to know, and that grub reads no zstd.
#
# Only standard tools are used: od, head, tail and the unpacker of the
# payload (gzip, xz, bzip2, lzop, lz4 or zstd).
#
# A PVH guest booted by grub (grub's xen_pvh build as the guest's kernel,
# reading the guest's grub.cfg) is different: grub's linux command loads
# only a bzImage ("invalid magic number" for an ELF), and the kernel then
# unpacks itself. Its kernel stays as packaged, and one that was unpacked
# before is put back by reinstalling its package.

# Xen guest type from the hypervisor: PV, PVH, HVM or empty
xen_guest_type() {
    cat "$AU_ROOT/sys/hypervisor/guest_type" 2>/dev/null
}

# True when grub in the guest started the running kernel: grub's linux
# command adds BOOT_IMAGE= to the command line, pygrub and direct kernel
# boot do not
xen_guest_grub() {
    grep -q 'BOOT_IMAGE=' "$AU_ROOT/proc/cmdline" 2>/dev/null
}

# True for a PVH guest booted by grub, which needs bzImage kernels
xen_guest_pvh_grub() {
    [ "$XEN_GUEST_KERNEL" = auto ] && [ "$(xen_role)" = domU ] &&
        [ "$(xen_guest_type)" = PVH ] && xen_guest_grub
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
    PVH)
        # grub's linux command needs the bzImage
        if xen_guest_grub; then
            return 1
        fi

        return 0
        ;;
    # PV, and old PV kernels without guest_type
    *) return 0 ;;
    esac
}

# xen_loader_lib - the library the dom0's tools load a guest kernel with
# (xl and pygrub): libxenguest
xen_loader_lib() {
    for _xl_f in "$AU_ROOT"/usr/lib/libxenguest.so.* "$AU_ROOT"/usr/lib/*-linux-gnu/libxenguest.so.* \
        "$AU_ROOT"/usr/lib64/libxenguest.so.* "$AU_ROOT"/usr/local/lib/libxenguest.so.*; do

        if [ -f "$_xl_f" ]; then
            echo "$_xl_f"
            return 0
        fi
    done

    return 1
}

# xen_loader_formats - the kernel compressions that library unpacks itself,
# comma separated ("none" for none of them), by the libraries it is linked
# against (their names are in the file): gzip with libz, bzip2 with
# libbz2, xz and lzma with liblzma, lzo with liblzo2, zstd with libzstd.
# Returns 1 when the library is not found. The same test is in the
# "#info" line of tools/deploy.sh
xen_loader_formats() {
    _xf_lib=$(xen_loader_lib) || return 1
    _xf_out=""

    for _xf_p in libz.so:gzip libbz2.so:bzip2 liblzma.so:xz liblzma.so:lzma liblzo2.so:lzo libzstd.so:zstd; do

        if LC_ALL=C grep -qF "${_xf_p%%:*}" "$_xf_lib" 2>/dev/null; then
            _xf_out="$_xf_out,${_xf_p#*:}"
        fi
    done

    _xf_out=${_xf_out#,}
    echo "${_xf_out:-none}"
}

# xen_hv_id - the hypervisor as this system sees it: its version, and a
# sum over when and from which source it was built. A guest sees the same
# as its dom0, so it can tell the dom0 it was told about from another one.
# The same is in the "#info" line of tools/deploy.sh
xen_hv_id() {
    _xi_d="$AU_ROOT/sys/hypervisor"
    _xi_v="$(cat "$_xi_d/version/major" 2>/dev/null).$(cat "$_xi_d/version/minor" 2>/dev/null)$(cat "$_xi_d/version/extra" 2>/dev/null)"

    if [ "$_xi_v" = . ]; then
        return 1
    fi

    printf '%s-%s\n' "$(printf '%s' "$_xi_v" | tr -c 'A-Za-z0-9._' '_')" \
        "$(cat "$_xi_d/compilation/compile_date" "$_xi_d/properties/changeset" 2>/dev/null | cksum | awk '{ print $1 }')"
}

# xen_dom0_told - what the control center told this guest about its dom0
# at a deploy (AU_XEN_DOM0, /etc/autoupgrade/xen-dom0): "NAME FORMATS HV",
# the kernel compressions the dom0's loader unpacks itself and the
# hypervisor as the dom0 saw it. Returns 1 without it, and for a file that
# is not root's own
xen_dom0_told() {
    if [ ! -s "$AU_XEN_DOM0" ] || ! file_is_trusted "$AU_XEN_DOM0"; then
        return 1
    fi

    awk 'NR == 1 && NF == 3 && $0 !~ /[^A-Za-z0-9._, -]/ { print; ok = 1 } END { exit !ok }' "$AU_XEN_DOM0"
}

# xen_dom0_current - true when the hypervisor is still the one the dom0
# was told about with: a guest that was moved, or a dom0 with another Xen,
# is not taken at the old word
xen_dom0_current() {
    _xc_told=$(xen_dom0_told) || return 1
    [ "${_xc_told##* }" = "$(xen_hv_id)" ]
}

# xen_kernel_dom0_loads IMAGE - true when the dom0 loads IMAGE as it is
# packaged, so it need not be unpacked: XEN_GUEST_KERNEL=auto, the dom0
# loads the kernel (pygrub or kernel= in the guest's configuration; grub
# in the guest loads it itself), it said it unpacks the compression of
# IMAGE, and the hypervisor is still the one it said that for.
#
# Never for a PV guest: grub's loader for PV guests (pvgrub2) leaves no
# BOOT_IMAGE= on the command line, so such a guest cannot tell grub from
# the dom0, and that grub reads no zstd ("error: not xen image" with the
# kernel of Debian 13). An unpacked kernel loads either way
xen_kernel_dom0_loads() {
    if [ "$XEN_GUEST_KERNEL" != auto ] || [ "$(xen_guest_type)" != PVH ] || xen_guest_grub || ! xen_dom0_current; then
        return 1
    fi

    _xd_info=$(kimg_payload "$1") || return 1
    _xd_told=$(xen_dom0_told) || return 1
    _xd_fmt=$(printf '%s\n' "$_xd_info" | awk '{ print $3 }')
    _xd_told=${_xd_told#* }

    case ",${_xd_told%% *}," in
    *",$_xd_fmt,"*) return 0 ;;
    esac

    return 1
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

# kimg_from_package IMAGE KVER - diskless Alpine: the kernel image of
# release KVER (6.18.65-0-virt) taken from its package (linux-virt=6.18.65-r0)
# in place of IMAGE; prints the package, or why it cannot be done
kimg_from_package() {
    _kf_flavor=${2##*-}
    _kf_rest=${2%-*}
    _kf_pkg="linux-$_kf_flavor=${_kf_rest%-*}-r${_kf_rest##*-}"
    _kf_dir="$AU_TMP/kimg-fetch"
    rm -rf "$_kf_dir"
    mkdir -p "$_kf_dir"

    if ! apk fetch -q -o "$_kf_dir" "$_kf_pkg" >"$AU_TMP/kimg-reinstall" 2>&1; then
        echo "apk fetch $_kf_pkg failed: $(tail -n 1 "$AU_TMP/kimg-reinstall")"
        return 1
    fi

    # A v2 package is a gzipped tar; apk-tools 3 also has "apk extract"
    for _kf_apk in "$_kf_dir"/*.apk; do
        tar -xzf "$_kf_apk" -C "$_kf_dir" "boot/vmlinuz-$_kf_flavor" 2>/dev/null ||
            apk extract --destination "$_kf_dir" "$_kf_apk" >/dev/null 2>&1
    done

    _kf_img="$_kf_dir/boot/vmlinuz-$_kf_flavor"

    if ! kimg_payload "$_kf_img" >/dev/null 2>&1; then
        echo "$_kf_pkg holds no bzImage boot/vmlinuz-$_kf_flavor"
        return 1
    fi

    if ! cp -- "$_kf_img" "$1.autoupgrade-tmp" || ! mv -f -- "$1.autoupgrade-tmp" "$1"; then
        rm -f -- "$1.autoupgrade-tmp"
        echo "cannot replace $1"
        return 1
    fi

    echo "the image from $_kf_pkg put back"
}

# kimg_reinstall IMAGE KVER - put the packaged kernel image back by
# reinstalling the package that owns it (diskless Alpine: from the package
# of KVER); prints what was done, or why it cannot be done
kimg_reinstall() {
    _kr_file=${1#"$AU_ROOT"}

    case "$AU_BACKEND" in
    alpine-diskless)
        kimg_from_package "$1" "$2"
        return
        ;;
    alpine-*)
        # "linux-lts-6.18.65-r0" from "... is owned by linux-lts-6.18.65-r0"
        _kr_pkg=$(apk info -W "$_kr_file" 2>/dev/null | awk '{ print $NF }' | head -n 1 |
            sed 's/-[0-9][^-]*-r[0-9]*$//')
        ;;
    debian | ubuntu | proxmox)
        _kr_pkg=$(dpkg -S "$_kr_file" 2>/dev/null | head -n 1 | cut -d: -f1)
        ;;
    *)
        echo "reinstalling the kernel package is not supported on $AU_BACKEND"
        return 1
        ;;
    esac

    if [ -z "$_kr_pkg" ]; then
        echo "no package owns $_kr_file"
        return 1
    fi

    case "$AU_BACKEND" in
    alpine-*) apk fix -q "$_kr_pkg" >"$AU_TMP/kimg-reinstall" 2>&1 ;;
    *) DEBIAN_FRONTEND=noninteractive apt-get install -y -q --reinstall "$_kr_pkg" >"$AU_TMP/kimg-reinstall" 2>&1 ;;
    esac

    if ! kimg_payload "$1" >/dev/null; then
        echo "reinstalling $_kr_pkg did not bring back a bzImage: $(tail -n 1 "$AU_TMP/kimg-reinstall" 2>/dev/null)"
        return 1
    fi

    echo "$_kr_pkg reinstalled"
}

# xen_kernel_pvh_grub_verify KVER IMAGE - a PVH guest booted by grub needs
# the bzImage: an unpacked one (by an older autoupgrade) is put back, or
# blocks the reboot
xen_kernel_pvh_grub_verify() {
    if ! kimg_is_elf "$2"; then
        return 0
    fi

    _xg_label="$1: kernel image for Xen (PVH booted by grub)"

    if [ "$AU_MODE" = check ] || [ "${AU_DRY_RUN:-0}" = 1 ]; then
        check_item fail "$_xg_label is uncompressed, grub cannot load it (\"invalid magic number\"); a run puts the packaged image back before the reboot"
        return 0
    fi

    if _xg_out=$(kimg_reinstall "$2" "$1"); then
        check_item ok "$_xg_label was uncompressed, grub cannot load that: $_xg_out"
        return 0
    fi

    check_item fail "$_xg_label is uncompressed, grub cannot load it: $_xg_out; reinstall the kernel package by hand (apk fix linux-<flavor>, apt-get install --reinstall linux-image-...)"
    return 1
}

# xen_kernel_verify KVER IMAGE - check item for a guest kernel image; the
# image is unpacked unless this is --check or --dry-run
xen_kernel_verify() {
    if xen_guest_pvh_grub; then
        xen_kernel_pvh_grub_verify "$@"
        return
    fi

    if ! xen_kernel_wanted; then
        return 0
    fi

    _xv_label="$1: kernel image for Xen ($(xen_guest_type || true))"

    if kimg_is_elf "$2"; then
        check_item ok "$_xv_label is uncompressed"
        return 0
    fi

    # The dom0 said it unpacks this compression itself
    if xen_kernel_dom0_loads "$2"; then
        _xv_told=$(xen_dom0_told)
        check_item ok "$_xv_label stays as packaged ($(kimg_payload "$2" | awk '{ print $3 }')): its dom0 ${_xv_told%% *} loads that itself"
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

    # The dom0 said it unpacks this compression itself
    if ! kimg_is_elf "$1" && xen_kernel_dom0_loads "$1"; then
        _xh_told=$(xen_dom0_told)
        printf 'autoupgrade: %s stays as packaged (%s): the dom0 %s loads that itself\n' "$1" \
            "$(kimg_payload "$1" | awk '{ print $3 }')" "${_xh_told%% *}" >&2
        return 0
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
