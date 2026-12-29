# How it works

## A run

`autoupgrade` without options:

1. **Start**: takes the lock (a second run exits with 2), loads config and
   secrets, detects the platform, resends spooled notifications.
2. **Pre-flight**: `/boot` (and `/boot/efi`, `/boot/firmware`) mounted as in
   fstab, or the diskless boot media and modloop; package manager healthy;
   free space floors; platform extras (Proxmox: repositories, subscription,
   ESPs). A failure ends the run with ACTION NEEDED before anything changed.
   The md arrays and ZFS pools are looked at too, but a broken one does not
   stop the run ([below](#disks)).
3. **Plan**: package lists refreshed, the upgrade simulated. Nothing to do:
   OK, no notification unless `NOTIFY_NOOP=yes`.
4. **Guards**: a planned removal of a protected package, or more than
   `MAX_REMOVALS` removals, stops the run.
5. **Disk space**: downloads, installed size growth plus a margin, a new
   kernel set and its fallback copy, summed per filesystem (a diskless
   host: one new set on the boot media, the current one becomes the
   fallback by a rename; when the media is short, the previous sets older
   than the newest count as room and a run removes them first).
6. **Hooks**: `pre-upgrade.d`; a failure stops the run.
7. **Fallback kernel** when the kernel set changes (see below).
8. **Upgrade**, non-interactive, keeping existing config files.
   `DISRUPTIVE_PKGS` are held back outside the reboot window. While it
   runs, a line now and then says how far it is (`[ 45%] ( 68/152)
   Upgrading ...` with apk or pacman, apt by its `Unpacking` and `Setting
   up` lines of the planned packages), and every minute without a change
   how long it has been at the same step, so a hang shows. These lines go
   to the output only (the control center's run shows them), the log has
   the package manager's own. Alpine with
   its root on disk: apk's trigger of mkinitfs builds the initramfs in
   `/tmp`, on a VM with little RAM a small tmpfs. When that trigger was
   apk's only error, `apk fix` runs it again with `/tmp` a directory under
   `/var/tmp` (on the disk) in a mount namespace of its own (`unshare`),
   which builds the initramfs and clears apk's mark of the failure; if
   that fails, `mkinitfs -t` builds it there (apk then keeps its mark).
   The run goes on with a warning; the boot target is verified before a
   reboot as always. A mark left by an earlier run (apk's "1 error" with
   nothing else wrong) is cleared the same way at the start of a run;
   `--check` says what it is. Disk space says so
   beforehand when `/tmp` looks too small, and counts `/var/tmp` for it.
   Diskless hosts are not touched by this: their kernel set is built in
   `DISKLESS_STAGING`.
9. **After**: new config files to merge are listed; diskless hosts get a
   new kernel set on the boot media; services running replaced code are
   restarted; `post-upgrade.d` hooks.
10. **Reboot** if needed: the next kernel is verified, then the reboot
    policy decides.
11. **Report**: printed, logged and sent as the notification body.

`--dry-run` goes through steps 1-5 and stops. `--check` reports everything
including the boot target and the fallback without changing anything.

| Platform | Upgrade command |
|---|---|
| Debian, Proxmox VE | `apt-get full-upgrade` with `--force-confdef --force-confold`; held packages pinned at their version in a temporary preferences file |
| Alpine | `apk upgrade` (only the other packages named when holding some) |
| Alpine diskless | the boot media is remounted read-write, `apk upgrade`, `apk cache download`, `lbu commit` (see `LBU_COMMIT`), after a commit `apk cache clean` (the files of versions that are no longer installed leave the cache on the media), read-only again |
| PiKVM | `rw`, `pacman -Syu --noconfirm --ignore <held>`, `ro` |

### Colours

On a terminal the report shows `[ok]` in green, `[warn]` in yellow and
`[FAIL]` in red, section headings in bold, and the result line in the
colour of the outcome (green OK, yellow warnings or a pending reboot, red
failures or ACTION NEEDED); warnings and errors in the log lines on the
terminal are yellow and red. The log file and the notifications always get
plain text. `NO_COLOR` (any value) or `AU_COLOR=never` turns colours off,
`AU_COLOR=always` forces them; `tools/deploy.sh` colours the check results
it shows the same way.

### Diskless Alpine: when the kernel is updated

A diskless host boots its kernel from the boot media and usually has no
kernel package installed, so `apk upgrade` never lists a new kernel. Every
check and run therefore compares the kernel set on the media with the
newest `linux-<flavor>` in the untagged repositories (`apk policy`). A
newer one appears in the report as a line `kernel linux-lts 6.18.63-r0 ->
6.18.64-r0`; a run then builds a new kernel set with `update-kernel`, which
fetches the kernel package itself, verifies the set and installs it on the
media. With the newest kernel, a set built without a package that
`DISKLESS_MODULE_PKGS` names (`zfs-lts` for ZFS on a dom0, say) is built
again: the line is then `kernel linux-lts 6.18.64-r0 -> 6.18.64-r0`, and the
host needs a reboot for the modules. A set records the module packages it
was built with (`modules=` in `boot/autoupgrade-set.info`); for an older set
without that record the modules of the running kernel tell for ZFS and
xtables-addons, other packages count as missing once. `DISKLESS_KERNEL="no"`
turns this off. Building the set takes a while on
slow media: on a terminal (or with `--verbose`) update-kernel's output is
shown as it comes, and every minute and at each change the step it is in
(packages, modules, modloop, initramfs) with the time taken; the log gets
the steps and all of the output. update-kernel calls mkinitfs with `-q`,
so the initramfs step itself prints nothing. Upgraded module packages
that are installed (`zfs-lts`, ...) trigger a new set as before.

### Diskless Alpine: previous kernel sets

When a new set goes onto the media, the current one becomes the newest
fallback in `boot/backup/`, and older ones move to `boot/backup.2/`,
`boot/backup.3/` and so on, up to `DISKLESS_KEEP_SETS` (default 3). The
oldest ones are removed when the media would have less room left than the
next kernel update needs. Each kept set gets a boot entry, "Previous kernel
(release)", "Previous kernel 2 (release)", ..., in the syslinux and grub
configs on the media; each entry names its own `modloop=`, because the
initramfs otherwise mounts the default `/boot/modloop-<flavor>`, which is
the new kernel's.

The current set only becomes a fallback when it is what runs: its recorded
release must be the running kernel, and its kernel image, initramfs and
modloop must all be of that release. A modloop of another release (left by
an earlier manual update) is replaced by the running one, which is read
back from the loop device of `/.modloop`. A set whose kernel or initramfs
does not fit is not kept, and the existing fallbacks stay. `--check` reads
every kept set the same way and warns about one that would not boot, and
older "Previous kernel" entries (without `modloop=`) are reported by
`--check` and rewritten by the next run.

### Diskless Alpine: what the next boot needs

A diskless host is installed again at every boot: the initramfs runs
`apk add --no-network` with the world of the apkovl, the repositories on
the boot media (directories with a `.boot_repository` file, usually
`apks/`) and the apk cache. Pre-flight checks that this can work for what is
installed now, by apk's own rules. A package needs

- nothing, when its installed size is 0 (a metapackage such as
  `alpine-base`): apk never opens its file and never caches it
- its file in a repository on the media: apk does not cache what a local
  repository has, and `apk cache` removes such copies
- otherwise its file in the apk cache

So packages that are not in the cache are normal on a host that still boots
with the `apks/` of its install image. Only a package that is in none of
the three places is reported; a run then calls `apk cache download` first.
The check also warns when `/etc/apk/world` has uncommitted changes and
fails when LVM volumes are active but `lvm2` is not installed. It warns of
services the next boot would lose: lbu saves only symbolic links of
`/etc/init.d`, so a script put there by hand (from no package) and not
named with `lbu include` is gone after a reboot, and of runlevel links
whose script is gone already.

A diskless host boots into its last `lbu commit`. So while lbu has changes
that are not saved, a run never reboots it, and with `LBU_COMMIT=auto` a
release upgrade or an upgrade that builds a new kernel set does not start:
the new kernel set (with a Xen host's hypervisor) would be on the boot
media while the reboot brings back the old system. What counts is what lbu
had not saved before the run began: the run's own changes (the package
sources of a release upgrade) are committed with the upgrade.

## Disks

Every run, `--check` and the report after a reboot look at the md arrays
(`/proc/mdstat`) and the imported ZFS pools (`zpool status`) of the host.
They are found by themselves, there is no setting. A host without any has
no such section.

| Found | Shown as |
|---|---|
| an array that misses a disk, has a failed one or is not running; a pool that is not ONLINE or has lost data; `zpool` gives no answer | `[FAIL]`, red in the overview |
| read errors an array put right from its other disks; places that differ on a raid4, 5 or 6; errors a pool put right; anything else `zpool status -x` has against a pool | `[warn]`, yellow in the overview |

- The upgrade goes on. The run then ends ACTION NEEDED instead of OK, also
  with nothing to upgrade, so a mail goes out with what the kernel and
  `zpool` say. With a reboot to come the mail says ACTION NEEDED too.
- What is broken is told by every run until it is repaired. Of a sign in
  yellow a mail goes out once, and again when there is more of it.
- A pool keeps its error counts until `zpool clear POOL`.
- The overviews (terminal and web) have it from every refresh, not only
  from the last run, also through the gate.
- A disk passed through to a guest is looked at in that guest. In a
  container nothing is said: the arrays there are those of its host.

## When is a reboot needed

- the kernel set changed (kernel, module packages such as `zfs-lts`, Xen,
  firmware, initramfs tools)
- a package in `REBOOT_IF_UPGRADED` was upgraded (musl, libc6, glibc, systemd)
- Debian/Proxmox: `/run/reboot-required` exists
- Alpine installed and PiKVM: the running kernel's modules were removed
- `RESTART_FAIL_ACTION=reboot` and a restart failed

## Boot verification

Before any reboot the kernel that boots next is checked:

- its modules directory and kernel image exist
- the modules needed for the root filesystem exist for it and are in its
  initramfs. They are found from the filesystem type and the block device
  stack in sysfs: partitions, dm-crypt, LVM, md RAID levels, ZFS pool
  vdevs, and the driver of every disk (ahci, nvme, virtio, usb-storage,
  ...). Dependencies come from `modules.dep`, built-in modules from
  `modules.builtin`.
- the type the initramfs mounts `/` with is served: its init takes what
  blkid says of the device unless `rootfstype=` is on the command line,
  and an ext4 without a journal says `ext2`. When that is not the type it
  is mounted with now, the module that `fs-TYPE` is an alias of
  (`modules.alias`) must be built in or in the initramfs. Else, before a
  reboot, `rootfstype=` with the type it is mounted with now is added to
  where the command line of the next boot is kept (the `linux` lines of a
  grub.cfg written by hand, `default_kernel_opts` of
  `/etc/update-extlinux.conf` then `update-extlinux`, `GRUB_CMDLINE_LINUX`
  of `/etc/default/grub` then `update-grub` or `grub-mkconfig`), each file
  saved to `/var/lib/autoupgrade/backup/` first, with a warning that a
  journal (`tune2fs -j DEV`; Alpine: `apk add e2fsprogs-extra`) makes it
  that type again for blkid too. Where there is no such place the reboot
  is blocked with that way out; `--check` says what a run would do.
- every module loaded now exists for the new kernel. Missing ZFS, device
  mapper, md or Xen backend modules (and `CRITICAL_MODULES`) block the
  reboot, others give a warning.
- the ZFS module version equals the installed ZFS tools

With `INITRAMFS_FIX=yes` missing initramfs modules are added (Debian:
`/etc/initramfs-tools/modules`, Alpine: mkinitfs features `lvm`,
`cryptsetup`, `zfs`, `raid` or a feature `autoupgrade` listing the modules)
and the initramfs is rebuilt once. Any remaining failure ends the run with
ACTION NEEDED and no reboot.

## Fallback kernel

Before a kernel upgrade the running kernel, which is proven to boot, is kept:

| Platform | How |
|---|---|
| Alpine installed | `vmlinuz`, `initramfs`, `System.map` and `config` of the running flavor copied to `*-<flavor>-lkg` in `/boot`. update-extlinux and grub-mkconfig list them as their own entry; a hand written `/boot/grub/grub.cfg` (the one a Xen PVH guest's grub reads) gets an owned "Previous kernel" entry, a copy of its first menuentry, added by every run and every deploy where it is missing (or now: `autoupgrade --fallback-entry`). The modules directory, which apk deletes, is copied and put back after the upgrade, so modules still load until the reboot and the fallback entry has its modules. |
| PiKVM | kernel images, device trees, overlays, `cmdline.txt`, `config.txt` to `/boot/backup` (usable with `os_prefix=backup/`), modules as on Alpine |
| Debian, Proxmox VE | apt keeps old kernels; the running one is added to `APT::NeverAutoRemove` in `/etc/apt/apt.conf.d/50autoupgrade-lkg` |

**ZFSBootMenu** (an installed Alpine with `/` on ZFS) finds the kernels in
`/boot` by itself, so the saved one is in its list of kernels without an
entry of autoupgrade's. But it boots the last kernel in version order, and
`vmlinuz-<flavor>-lkg` comes after `vmlinuz-<flavor>`: with nothing said it
starts the saved kernel at every boot, and a new kernel never runs. So
autoupgrade sets `org.zfsbootmenu:kernel=/vmlinuz-<flavor>$` on the root
filesystem (the property is a regular expression; closed at its end it names
the regular kernel only): when it saves a kernel, in every run and deploy
where it is missing, before a reboot of its own, or now with
`autoupgrade --fallback-entry`. A value that somebody else set is left as it
is; when that one leads to the saved kernel, `--check` warns and autoupgrade
does not reboot by itself (`--reboot=force` does). ZFSBootMenu is recognised
by a property of its own on the root filesystem or by its files under
`/boot/efi/EFI`. There is no trial boot with an automatic return here: the
saved kernel is picked by hand in ZFSBootMenu's list of kernels.

The fallback is never taken while a reboot is pending, so a kernel that never
booted cannot replace it. `/boot/autoupgrade-lkg.info` records release, date
and checksums; `--check` verifies them.

## Diskless Alpine kernel sets

apk does not touch the kernel, initramfs and modloop on the boot media. When
kernel packages changed:

1. `update-kernel -f <flavor> -p <installed *-<flavor> packages>` builds a
   new set in `DISKLESS_STAGING` (RAM when it has room, else the media, or
   a directory on a disk, mounted for the build when fstab has it as
   `noauto`), with update-kernel's scratch files and the packages it
   downloads there too; a line per step and per minute says where it is
   and how much room is left, and a build that runs out of room says so;
   `xen.gz` is copied from the installed xen-hypervisor package when the
   media boots Xen.
2. The new modloop is mounted and checked: every loaded module and every
   critical one (ZFS, LVM, Xen backends) must be in it. The new initramfs
   must hold what is needed to reach the boot media (vfat and codepages, the
   USB driver chain, loop, squashfs). Missing initramfs modules turn on the
   matching mkinitfs feature and the set is built again once.
3. Only then is the media remounted read-write. The set is copied and
   checksummed, the current set moves to `boot/backup/` (only if it is the
   one running), the new set takes its place and
   `boot/autoupgrade-set.info` records release and verification.
4. Every syslinux/extlinux/grub configuration on the media gets an entry
   "Previous kernel (<release>)" pointing to `boot/backup/` (kernel,
   initramfs, `modloop=`, `xen.gz` for mboot.c32 or multiboot2). It sits
   between marker lines, the default entry stays the default, nothing else
   in the file changes.

Any failure leaves the media as it was.

## Reboots

| `REBOOT` | Behaviour |
|---|---|
| `notify` (default) | REBOOT PENDING is reported, you reboot |
| `auto` | inside `REBOOT_WINDOW` (or with `--reboot-if-needed`): REBOOTING is sent, `pre-reboot.d` hooks run (a failure cancels), the reboot follows after `REBOOT_DELAY_MIN` minutes. Outside the window the next run inside it reboots, also when nothing new is pending. With `REBOOT_WINDOW="closed"` the window never opens: only a run with `--reboot-if-needed` reboots. |
| `never` | the pending reboot is only recorded |

`--no-reboot` turns a run into `never`. `--reboot-if-needed` turns it into
`auto` with the window open: when a reboot is needed it happens now, even
with `REBOOT=notify`, and held packages and container updates are done now
as well. Verification, the loop guard, hooks and the Xen domain shutdown
still apply; without a needed reboot nothing is rebooted.

**Kernels installed outside autoupgrade**: every run and `--check` compares
the kernel that boots next with the running one even when autoupgrade did
not record a reboot. A kernel installed by hand (or by another tool) and not
booted yet, a modloop replaced on diskless boot media, or a pending reboot
flag (`/run/reboot-required`, missing modules of the running kernel) is
reported as REBOOT PENDING and verified like any other boot target. It is
never rebooted into automatically, as it may be a kernel the admin chose not
to boot: reboot by hand or run `autoupgrade --reboot-if-needed`. If the running
kernel's files were already overwritten before autoupgrade could save them
(Alpine, PiKVM), the report says that no fallback kernel exists.

**Loop guard**: when the system comes back on another kernel than the one it
rebooted into, that kernel is not tried again automatically. Remove
`/var/lib/autoupgrade/state/reboot_tried` to allow another attempt.
A run that comes while the reboot still waits for its `REBOOT_DELAY_MIN`
is not that: the system has not been down yet. It ends REBOOT PENDING with
"the reboot into ... is scheduled already" and leaves the waiting reboot
alone. A reboot that is more than five minutes late in the same boot was
stopped by hand (`shutdown -c`); the run says so and schedules it again.

**A forced reboot** (`autoupgrade --reboot=force`; from a control center
`--reboot=force NAME`, "Reboot now, forced" in the menu of a host, "Reboot,
forced" in the web page) is `--reboot` with one difference: what would
stop the reboot only warns, and the report names each thing it went past
(`[warn] forced, so going on all the same: ...`). These are:

- a boot target that did not pass its verification;
- the loop guard: a kernel that was tried and did not come up;
- what the platform holds against a reboot: changes that are not saved on
  a diskless Alpine (they are lost with it), a KVMD configuration that
  does not fit on PiKVM;
- a packet filter the next boot would not load;
- a pre-reboot hook that fails;
- a reboot that waits for its delay already: it is scheduled anew.

Not passed, forced or not: guests are stopped first. A dom0 whose guest
does not shut down (`XEN_SHUTDOWN_FAIL=abort`), a storage driver domain
whose dom0 does not stop the guests on its disks, and
`XEN_BACKEND_REBOOT=never` still end without a reboot, because those
protect other machines' disks. `REBOOT_DELAY_MIN` applies as always, so
`--cancel-reboot` can still stop it. It is for a host you have looked at
and want down and up again anyway; after a boot target that failed its
verification the host may not come back by itself.

**Trial boot** (Proxmox VE): the running kernel is pinned as default and the
new one pinned for one boot (`proxmox-boot-tool kernel pin <new>
--next-boot`). BOOT OK unpins, so the newest kernel is the default again. A
panic, or a reset from the console after a hang, returns to the old kernel.

**After the reboot** `--post-boot` compares the running kernel with the
expected one, lists failed services, checks `CONFIRM_SERVICES` and the ZFS
pools that were imported before, runs `post-boot.d` hooks and reports:

| Status | Meaning |
|---|---|
| BOOT OK | the expected kernel runs, no problems |
| BOOT FELL BACK | another kernel runs (e.g. the previous entry was chosen) |
| BOOT PROBLEM | expected kernel, but failed services, missing pools or hook failures |

The report also says how long the reboot took, in two parts: from the
run's decision until the new kernel started (shutting the Xen domains down,
the shutdown, the firmware and the boot loader), and from the kernel start
until the report (which waits `POSTBOOT_DELAY` seconds, 60 by default, on
OpenRC).

## Xen

autoupgrade detects whether it runs in a Xen dom0 (`control_d` in
`/proc/xen/capabilities`) or a guest (`/proc/xen` without it, or `xen` in
`/sys/hypervisor/type`) and shows it in the pre-flight section.

**dom0** (Alpine installed or diskless, Debian): the hypervisor belongs to
the kernel set.
- an upgrade of `xen-hypervisor` (Alpine) or `xen-hypervisor-*` (Debian)
  counts as a kernel set change and needs a reboot
- Alpine installed and Debian: the hypervisor that booted (`xen*.gz`) is
  kept as `*-lkg.gz` before the upgrade; grub-mkconfig/update-grub list it
  as its own Xen entry. Debian's hypervisor package replaces its file in
  place, so this is the only older hypervisor left.
- diskless Alpine: `xen.gz` is copied from the installed xen-hypervisor
  package into the new set when the media boots Xen. The old one is copied
  to `boot/backup/` and the "Previous kernel" entry uses it (mboot.c32 or
  multiboot2). When the package is not installed in RAM the current
  `xen.gz` stays in place.
- the Xen backend modules (`xen_blkback`, `xen_netback`, `xen_gntdev`,
  `xen_evtchn`, `xen_privcmd`, `xenfs`) are critical when loaded
- `xenstored`, `xenconsoled`, `xendomains`, `xencommons` and the dom0
  QEMU services are never restarted after an upgrade (restarting xenstored
  cuts running guests off); they take effect with the next reboot
- guests are shut down in order before an automatic reboot, see below
- a dom0 that grub-mkconfig's entries start: the boot target is only good
  when grub's default is a Xen entry (`/boot/grub/grub.cfg`, `grubenv` for a
  saved one). A default that is a number moves: `GRUB_DEFAULT=1` is Xen with
  one kernel in `/boot`, and Linux without Xen once the fallback kernel is
  saved beside it. That is a warning as long as the number still fits and a
  failure (no reboot) when it does not; both name the title to put there
- after the reboot `--post-boot` reports BOOT PROBLEM when the host came up
  as plain Linux instead of dom0 (the boot menu picked a non-Xen entry)

**Domain shutdown before a dom0 reboot** (`XEN_SHUTDOWN=yes`):

1. Every run (and `--check`) compares the running domains with the configs
   in the auto start directory (`XEN_AUTO_DIR`, else `XENDOMAINS_AUTO` or
   `AUTODIR` from `/etc/conf.d/xendomains` or `/etc/default/xendomains`,
   else `/etc/xen/auto`). A running domain without a config there gets a
   warning in the report and the email: it will not come back by itself.
2. The REBOOTING notification is sent first, because a driver domain may
   carry the network.
3. All normal domains are asked to shut down and each one is waited for.
4. The driver domains in `XEN_DRIVER_DOMAINS` are shut down one at a time,
   in the listed order, each waited for before the next. List one that uses
   another first (a network driver domain on a storage driver domain's disk
   before the storage one). Starting them after the boot is left to
   xendomains, which goes through its auto directory in sorted order.
5. The reboot follows at once (no `REBOOT_DELAY_MIN` wait with guests down).

Domains are listed and watched through xenstore. The request is sent with
`xl shutdown`; when that fails, as it can after the Xen tools were upgraded
under a still running older hypervisor, `poweroff` is written to
`/local/domain/<id>/control/shutdown` in xenstore, which is what xl does
itself. The report says when that path was used.

A domain that is still there after `XEN_SHUTDOWN_TIMEOUT` seconds either
cancels the reboot (`XEN_SHUTDOWN_FAIL=abort`: ACTION NEEDED, the remaining
domains keep running, the ones already stopped stay down) or is ignored
(`continue`). Device model stub domains (`<name>-dm`) go away with their
guest and are not handled separately.

**Guest (domU)**, installed or diskless:
- the disk and network drivers `xen_blkfront` and `xen_netfront` are
  critical when loaded as modules; the disk driver is found in sysfs and
  must be in the initramfs like any other disk driver
- kernel updates only take effect when the guest boots the kernel from its
  own disk: PV with pvgrub/pygrub, or PVH/HVM with grub or syslinux in the
  guest. When dom0 starts the guest with `kernel=` from its own
  filesystem, update that kernel on dom0; inside the guest set
  `REBOOT="never"`, because a reboot brings back the dom0-supplied kernel
  (reported as BOOT FELL BACK)
- a reboot from inside the guest is a normal guest reboot (dom0 restarts it
  with `on_reboot = "restart"`)

### Xen guests: uncompressed kernels

Xen starts a PV or PVH guest's kernel itself, also with pygrub (which only
takes the kernel and initrd out of the guest's disk) and grub-xen. A dom0
whose Xen tools were built without zstd cannot unpack a zstd compressed
kernel, so a Debian trixie guest stops booting after a kernel update. The
fix is done inside the guest, with standard tools only:

- the Debian kernel install hook `/etc/kernel/postinst.d/zz-autoupgrade-xen-kernel`
  runs `autoupgrade --decompress-kernel /boot/vmlinuz-<version>` for every
  installed kernel, also for a manual `apt upgrade`; it never fails the
  installation
- before a reboot into a new kernel (also one installed by hand, and on
  Alpine guests) the verification unpacks it again if needed; when that
  fails, the reboot is blocked (ACTION NEEDED)

The payload is found from the bzImage boot header, unpacked with the
matching tool (`gzip`, `xz`, `bzip2`, `lzop`, `lz4` or `zstd`; install the
one the kernel uses, `zstd` on trixie) and accepted only when the result
is an ELF kernel of exactly the size recorded in the image. The image is
replaced in place (about 40-70 MB instead of 10). `XEN_GUEST_KERNEL=auto`
does this on x86 PV and PVH guests (`/sys/hypervisor/guest_type`), not on
HVM guests or other systems. `--check` shows whether a kernel would be
unpacked.

A dom0 whose loader unpacks the compression itself needs none of this, and
for a PVH guest that the dom0 loads `auto` then leaves the kernel as
packaged. A PV guest always unpacks: it may be booted by grub inside the
guest (pvgrub2: grub's Xen build as the guest's kernel), it cannot tell
that from being loaded by the dom0, and that grub reads no zstd ("error:
not xen image" with the kernel of Debian 13). An unpacked kernel loads
either way. The PVH guest cannot see what its dom0 unpacks by itself, so
it is told:

1. The dom0 looks at the libraries its `libxenguest` is linked against
   (`libzstd` for zstd, `liblzma` for xz and lzma, `libz` for gzip,
   `libbz2`, `liblzo2`). `autoupgrade --check` on the dom0 shows the result
   ("guest kernels its loader unpacks itself"), and so do the details of
   the dom0 in the control center ("Xen loader").
2. At a deploy to a guest that this dom0 reported as running, the control
   center passes the list on, with the dom0's name and its hypervisor
   (version and build). The guest keeps it in `/etc/autoupgrade/xen-dom0`.
3. A PVH guest leaves a new kernel as packaged when its compression is in
   that list, the dom0 is what loads the kernel (pygrub or `kernel=` in the
   domain's configuration, not grub in the guest), and the hypervisor it
   runs on is still the one it was told for. A guest that was moved to
   another dom0, or whose dom0 got another Xen, unpacks again until the
   next deploy tells it anew.

The dom0 has to be asked once with this version (a deploy to it, or a
refresh after one) before its guests are told, so the first deploy to all
hosts brings the detection and the next one the result. A guest whose dom0
is not a host of the control center goes on unpacking; `XEN_GUEST_KERNEL="keep"`
leaves kernels as packaged by hand, also on a PV guest that you know the
dom0 loads. Kernels that were unpacked earlier stay as they are. On Debian
a deploy also goes through the kernels in `/boot` that are installed
already and unpacks those the guest needs unpacked.

## Docker containers

### After an upgrade of Docker itself

An upgrade of `docker-ce`, `containerd.io` or `docker.io` restarts the
Docker daemon, and that stops every container. The ones with a restart
policy come back; the others stay down until somebody starts them. Of a
Home Assistant Supervised installation that is often Home Assistant itself
and its add-ons: the supervisor runs, the web page and every automation
are gone. Docker is a disruptive package, so this happens inside
`REBOOT_WINDOW` only, but it happens.

So a run notes the containers that run before it upgrades, in the order
they were started, and looks again after the upgrade (not when the run
reboots right away, and not in a dry run):

1. Docker was not restarted (the same daemon process; where that is not
   known: a container still runs since the same moment): nothing is done
   or said. A container that ended on its own meanwhile is not touched.
2. The daemon does not answer: it is waited for (60 s), then started by
   its service. An upgrade of containerd alone can leave it stopped.
3. The containers get `DOCKER_HEALTH_TIMEOUT` seconds (120) to come back
   by themselves, which is the time restart policies and the Home
   Assistant Supervisor need. All back: one `[ok]` line.
4. What is still down is started with `docker start`, in the order it was
   started before (`DOCKER_RESTORE=report`: only named). A `[warn]` names
   what was started, a `[fail]` what did not stay up (`docker logs NAME`),
   and a container that no longer exists (started with `--rm`) is named
   too.

It restores what ran, nothing else: no image is pulled and no container is
recreated. When a new Docker release does not work with what runs on it
(it has happened with Home Assistant Supervised), the `[fail]` line is how
you learn of it; `apt-mark hold docker-ce docker-ce-cli containerd.io`
keeps the old one until that is sorted out.

A host that should rather start clean after every upgrade of Docker gets
`REBOOT="auto"` and Docker among the packages that need a reboot:
`REBOOT_IF_UPGRADED="musl libc6 glibc systemd docker-ce containerd.io"`.

### Container images

Container images are updated only for what is opted in:

- the Compose projects in `DOCKER_COMPOSE_DIRS`
- the Compose projects of containers labelled `<DOCKER_LABEL>=true` (found
  through their `com.docker.compose.project.working_dir` label)
- labelled plain `docker run` containers are only checked: a newer image is
  pulled and reported, the container is not recreated, because its options
  cannot be reproduced safely
- containers of the Home Assistant Supervisor (`io.hass.*` labels) are never
  touched, the Supervisor updates them itself

By default this happens inside `REBOOT_WINDOW` only, after the package
upgrade (a held docker-ce update comes first). Per project:

1. `docker compose pull` for the running services
2. services whose image reference now points to another image are changed;
   their previous image is tagged `autoupgrade/rollback:<project>-<service>`
3. `docker compose up -d --no-deps <changed services>`
4. after `DOCKER_SETTLE` seconds each service must be running, and healthy
   when it has a health check, within `DOCKER_HEALTH_TIMEOUT`; restarting,
   exited or unhealthy fails at once
5. a failed service gets its previous image back under the same reference
   and is recreated; the run reports ACTION NEEDED
6. dangling images are pruned (`DOCKER_PRUNE`); the rollback tags keep the
   previous image of every updated service

The report lists every updated service with old and new image ids; a run
with only container updates ends as OK "N containers updated" (exit 10).
`--check` lists the managed projects without pulling anything.

## Service restarts

After the upgrade every process whose executable or a mapped library under
`/usr`, `/lib`, `/bin`, `/sbin` or `/opt` was replaced is mapped to its
owner: systemd unit from the cgroup; OpenRC service from the cgroup or a
pidfile in `/run`. On Debian `needrestart -b` adds its findings.

- services are restarted one at a time and checked after `RESTART_SETTLE`
  seconds
- VMs (`qemu.slice`), LXC and Docker containers and login sessions are
  reported, never restarted
- the deny list (dbus, logind, udev, getty, display managers, networking,
  docker, containerd, pve-cluster, corosync, pve-ha-*) plus `RESTART_DENY`
  is reported instead
- restarts are skipped when a reboot follows right away

## Release upgrades

Only by hand: `autoupgrade --release-upgrade` does one step and then a normal
run.

| Platform | Step |
|---|---|
| Alpine | next published branch (vX.Y+1, else vX+1.0, never beyond latest-stable; the mirror in use is asked which that is, and `dl-cdn.alpinelinux.org` when it does not know a newer one; no answer from either, or a mirror without the next branch, is an error and not "on the newest") for the untagged repository lines; tagged lines (`@edge ...`) stay; apk-tools first, then `apk upgrade --available` |
| Debian | next codename, never beyond stable; the Debian sources in `.list` and `.sources` files (with -updates, -security, -backports), on Debian's hosts or on a mirror whose Release file says `Origin: Debian`; third-party sources turned off or kept (`THIRD_PARTY_REPOS`); held packages stop it unless in `HOLD_ALLOW`; `apt-get upgrade --without-new-pkgs`, then `full-upgrade` |
| Proxmox VE, PiKVM | refused |

It refuses to start while a reboot from an earlier run is pending. Upgrades
within the current release that are pending are done first, as a run of
their own that does not reboot and sends no notification of its own (the
report of the release upgrade says "First: within the current release:
..."); a reboot they need is left to the reboot after the release upgrade.
When something is still pending after that run (held back), it stops
there. A dry run says that they would be done first. `/etc/apk` or `/etc/apt` is saved to `/var/lib/autoupgrade/backup/`
first and restored if the run stops before the upgrade began. Run it again
for the next step.

`autoupgrade --release-upgrade --dry-run` goes as far as the plan (what
would be installed and removed, the checks, the space) and puts the
package sources back.

The number of removals is not limited in a release upgrade (`MAX_REMOVALS`
is for the daily run): libraries get new names from one release to the
next. The report says how many go and names those that are no libraries;
a protected package (`PROTECTED_PKGS`) among them stops it as ever.

### Debian: what else is done

Along the release notes of the release it goes to. Before the packages
come (a `[FAIL]` stops it and the package sources are put back):

- `APT::Default-Release` set to another release than the new one: stops.
- APT pinning in `/etc/apt/preferences` or `preferences.d`: a warning to
  check it.
- Kernels installed by version without a kernel metapackage
  (`linux-image-amd64`): a warning, the kernel would stay the old one.
- Third-party sources are turned off for the upgrade: a file of them as a
  whole (`NAME.autoupgrade-disabled`), single ones in a file with Debian
  sources by a comment or `Enabled: no`. Turning them on for the new
  release is yours.
- No Debian source found at all: it does not start.

To Debian 13 (trixie):

- i386 is not upgraded, and an `openssh-server` older than
  `1:9.2p1-2+deb12u7` stops it (an interrupted upgrade over ssh could
  lock you out; the fixed one is in bookworm-updates).
- MariaDB, Dovecot, RabbitMQ, libvirt, Samba as a domain controller,
  strongSwan, Bacula director and slapd get a warning each, with what the
  release notes say about them, when they are installed. Dovecot's
  configuration does not fit the new version and RabbitMQ cannot be
  upgraded directly: read those before you start.

`autoupgrade --check` says the same already while the new release is
only offered ("for the release upgrade to trixie: ..."), so it can be
read in the control center before anybody starts.

When `full-upgrade` fails, what is unpacked is configured
(`dpkg --configure -a`), apt repairs (`apt-get -f install`) and the
upgrade is tried once more with `APT::Immediate-Configure=0`. When that
fails too the run ends FAILED; the report names each package dpkg stopped
at with what its script said (`bind9: /etc/bind/named.conf:11: parsing
failed: file not found`). When everything of the new release is in and
only such packages are left unconfigured (a service whose old
configuration no longer fits), the steps below are still done, so the
host can be rebooted once the cause is fixed and `dpkg --configure -a`
has run; autoupgrade does not reboot it by itself in that run. Otherwise
the snapshot is the way back.

After the upgrade, before any reboot (Debian 13):

- `/etc/sysctl.conf` is no longer read. When it has settings, the link
  `/etc/sysctl.d/99-sysctl.conf` to it (which Debian 12 had) is made
  again, so forwarding on a router stays on. The report says so.
- `/etc/crypttab` in use: `systemd-cryptsetup` is installed when it is
  missing.
- Network interfaces of hardware whose name would change with the reboot
  (`udevadm test-builtin net_setup_link`) are named, and autoupgrade does
  not reboot by itself until that is settled (the names pinned with a
  `.link` file, or the network configuration changed) or the mark
  `/var/lib/autoupgrade/state/release_done` is removed. The same holds
  while `systemd-cryptsetup` is missing with a crypttab in use.
- Told: installed packages that are not part of the new release
  (`apt list '?obsolete'`), `/tmp` becoming a tmpfs with the reboot,
  `linux-sysctl-defaults` missing (ping for users).
- Packages no longer needed are listed; the next daily run removes them
  with `AUTOREMOVE=yes` (or `purge`).

Not done: a clean stop of services before the upgrade, purging removed
packages, `apt modernize-sources`. It has run against stand-ins only, not
yet on a real Debian 12: try it on a host that does not matter first,
with a snapshot (`SNAPSHOT=release`) where the disks allow it.
