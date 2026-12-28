# autoupgrade

Unattended system upgrades for Alpine Linux (installed and diskless),
Debian, Ubuntu, Proxmox VE and PiKVM, written in POSIX `sh` and shipped as one
self-contained script.

- upgrades within the current release every day; release upgrades only when
  started by hand
- checks before it changes anything: boot mounts, package manager health,
  disk space per filesystem, protected packages, number of removals
- finds the md arrays and ZFS pools of a host by itself and tells of a
  broken one, by mail and in red in the control center
- verifies the next kernel before any reboot: root filesystem modules (LVM,
  dm-crypt, md, ZFS, disk drivers) in its initramfs, every loaded and every
  critical module available, ZFS module matching the tools
- keeps the running kernel as a bootable fallback; on diskless Alpine builds
  and verifies the new kernel set before it touches the boot media and adds
  a "Previous kernel" boot entry
- restarts services that still run replaced code, holds Docker and kvmd
  updates until the reboot window, reboots only when and where allowed and
  reports how the next boot went
- updates opted-in Docker Compose projects with health checks and rollback
  to the previous image; Home Assistant Supervisor containers are left alone
- reports by email (direct MX delivery or discovered SMTP submission) and
  JSON webhook

It runs from the system scheduler once a day (systemd timer or cron), not as
a daemon.

## Quick start

New here? [QUICKSTART.md](QUICKSTART.md) has three setups to pick from:
terminal only, terminal and web, several sites with one central web page.
[docs/getting-started.md](docs/getting-started.md) goes through the first
two at more length.

```sh
make dist                       # build dist/autoupgrade
make install                    # as root: script, config, timer or cron
tools/deploy.sh root@HOST       # or: build here, install there over ssh
tools/deploy.sh                 # the hosts as a tree: next run, last run, uptime, ...
tools/deploy.sh --backup        # fetch /etc (or a diskless host's apkovl) from every host
vi /etc/autoupgrade/autoupgrade.conf
autoupgrade --check             # report, change nothing
autoupgrade --test-notify       # test email / webhook
autoupgrade --dry-run           # a full run without the upgrade
```

## Documentation

| Page | Content |
|---|---|
| [QUICKSTART.md](QUICKSTART.md) | three setups, short: terminal only, terminal and web, several sites with a central web page |
| [docs/getting-started.md](docs/getting-started.md) | step by step: the laptop, the first hosts, the overview, the gate, the web page, a control center of its own |
| [docs/installation.md](docs/installation.md) | requirements, install, scheduling, PiKVM and diskless notes, first steps |
| [docs/configuration.md](docs/configuration.md) | settings by topic, secrets, example configurations |
| [docs/how-it-works.md](docs/how-it-works.md) | the run, boot verification, fallback kernel, diskless kernel sets, reboots, restarts, release upgrades |
| [docs/notifications.md](docs/notifications.md) | statuses and levels, email transports, webhook payload, Home Assistant example, spool |
| [docs/reference.md](docs/reference.md) | command line, exit codes, files, state, hooks, troubleshooting |
| [docs/gate.md](docs/gate.md) | reaching hosts without root: a restricted user, a fixed list of requests, signed builds |
| [docs/web.md](docs/web.md) | the control center as a web page, for a phone and a computer: live overview, runs with their logs, actions |
| [docs/centers.md](docs/centers.md) | several control centers: one per site, their hosts shown and commanded from a central one, backups kept next to the hosts |
| [docs/xen-network.md](docs/xen-network.md) | Xen: guests get their network back after a network driver domain restarts, and a PV guest the PCI devices it lost at boot (set up by the deploy) |
| [docs/openwrt.md](docs/openwrt.md) | OpenWrt routers: backup, a new image built, tried out and flashed, all from the control center |
| [docs/wg-watch.md](docs/wg-watch.md) | a watchdog that brings a stuck WireGuard tunnel back (a new source port, then a restart), installed and shown by the control center |
| [etc/autoupgrade.conf.example](etc/autoupgrade.conf.example) | every setting with its default |

## Platforms

| Platform | Detected by | Notes |
|---|---|---|
| Alpine (installed) | `ID=alpine`, root on disk | apk, OpenRC |
| Alpine (diskless) | `ID=alpine`, root on tmpfs | boot media from `LBU_MEDIA` |
| Debian | `ID=debian` | Raspberry Pi OS and derivatives are refused |
| Proxmox VE | `ID=debian` + `pveversion` | repository and subscription check, trial boot; no release upgrades |
| PiKVM | `/etc/kvmd` + `kvmd` | pacman, read-only root |

## Status

Version 0.3.x. Tested against fixture systems and stubbed package managers in
CI (shellcheck; dash, bash --posix, busybox ash). `--check` is tested on real
Alpine diskless, Debian, Proxmox VE and PiKVM hosts. The upgrade runs, the
diskless kernel set flow, fallback entries and reboots still need testing on
real hardware; keep `REBOOT="notify"` until they are.

Not implemented yet: trial boot for grub, syslinux and the Pi, the PiKVM
reset watchdog, booting the previous kernel set on request.

## Development

```sh
make test        # test suite under every POSIX shell found
make lint        # shellcheck on the merged script and the tools
```

The source is split into libraries under `src/lib` (order in
`src/lib/ORDER`); `tools/build.sh` merges them into `dist/autoupgrade`. In a
checkout `src/autoupgrade.sh` runs directly from the libraries.

## License

GPL-3.0, see `LICENSE`.
