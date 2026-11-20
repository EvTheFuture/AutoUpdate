# autoupgrade

Unattended system upgrades for Alpine Linux (installed and diskless), Debian,
Proxmox VE and PiKVM, written in POSIX `sh` and shipped as one self-contained script.

Goals (see the design plan for details):

- upgrade within the current release; release upgrades only when started by
  hand (`--release-upgrade`)
- check disk space, boot mounts and package manager health before changing
  anything
- keep a last known good kernel set in `/boot/backup` with its own boot entry
- verify initramfs and modloop contents (LVM, ZFS, Xen modules) before any
  reboot, and trial boot new kernels so a failed boot falls back
- restart services running outdated code, reboot only inside a time window
- optional email (direct MX delivery or SMTP submission) and webhook reports

## Platforms

| Platform | Detected by | Notes |
|---|---|---|
| Alpine (installed) | `ID=alpine`, root on disk | apk, OpenRC |
| Alpine (diskless) | `ID=alpine`, root on tmpfs | boot media from `LBU_MEDIA` |
| Debian | `ID=debian` | Raspberry Pi OS and derivatives are refused |
| Proxmox VE | `ID=debian` + `pveversion` | Debian backend plus enterprise repository and subscription check, proxmox-boot-tool status, running guests; no release upgrades |
| PiKVM | `/etc/kvmd` + `kvmd` | pacman, read-only root |

## Status

Version 0.3.0. Implemented, tested against fixture systems and stubs in CI
(dash, bash --posix, busybox ash), partly tested on real hosts (`--check`
on Alpine diskless, Debian, Proxmox VE, PiKVM):

- upgrade runs within the current release: pre-flight checks, plan,
  guards (protected packages, maximum removals), plan based disk space,
  disruptive packages (Docker, kvmd) held until the reboot window,
  conffile report, hooks
- boot verification of the next kernel: root filesystem modules from
  sysfs (LVM, dm-crypt, md, ZFS, disk drivers) in modules.dep and the
  initramfs, loaded and critical modules, ZFS module vs tools; optional
  initramfs fix
- fallback kernel: Alpine `*-lkg` boot entry and modules restore, PiKVM
  copy to /boot/backup, Debian/Proxmox autoremove pin
- diskless Alpine: new kernel set with update-kernel, modloop and
  initramfs verified before the media is touched, current set moved to
  boot/backup, "Previous kernel" entry in syslinux/grub configs, guarded
  lbu commit
- service restarts for processes running replaced code (VMs, containers,
  sessions and a deny list are only reported)
- reboot policy (default notify), window, loop guard, `--post-boot`
  report, trial boot on Proxmox VE
- manual `--release-upgrade` for Alpine and Debian
- email (MX delivery or discovered SMTP submission) and JSON webhook with
  a retry spool; installer with systemd units and OpenRC integration

Needs testing on real hardware before REBOOT=auto: the upgrade runs, the
diskless kernel set flow (update-kernel, modloop mount, syslinux/grub on
the stick), fallback entries, restarts. Not implemented: trial boot for
grub/syslinux/Pi tryboot, the PiKVM dead man's switch, --boot-previous.

## Build and test

```sh
make dist        # writes dist/autoupgrade
make test        # test suite under dash, busybox ash and bash --posix
make lint        # shellcheck on the merged script
make install     # script, config, systemd timer or OpenRC cron + boot hook
make uninstall
```

The source is split into libraries under `src/lib`; `tools/build.sh` merges
them into `dist/autoupgrade`. In a source checkout `src/autoupgrade.sh` can be
run directly and loads the libraries from `src/lib`.

## Usage

```sh
autoupgrade             # upgrade run (schedule this)
autoupgrade --dry-run   # the same without changing anything
autoupgrade --check     # report only, exit 0 or 30 when action is needed
autoupgrade --status    # read-only status, no lock, no writes
autoupgrade --test-notify  # send a test email/webhook, show each step
autoupgrade --post-boot    # boot report after an autoupgrade reboot
autoupgrade --release-upgrade   # one release step, by hand only
```

Configuration: `/etc/autoupgrade/autoupgrade.conf` (see
`etc/autoupgrade.conf.example`). The file must be owned by root and not
writable by group or others.

Exit codes: 0 ok, 10 upgraded without reboot, 20 reboot scheduled, 30 action
needed, 1 failure, 2 another run holds the lock.

## License

GPL-3.0, see `LICENSE`.
