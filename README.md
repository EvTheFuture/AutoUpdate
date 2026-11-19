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

Version 0.2.0:

- runs upgrade within the current release on every platform: pre-flight
  checks, plan, guards (protected packages, maximum removals), disk space
  estimates, disruptive packages held until the reboot window, report and
  notification; a needed reboot is recorded and reported but not done yet
- `--dry-run`, `--check`, `--status`, `--test-notify`
- email (direct MX delivery or SMTP submission with discovery) and JSON
  webhook notifications with a retry spool

Not yet: automatic reboot and trial boot, fallback kernel, initramfs and
modloop verification, kernel set updates on diskless boot media, service
restarts, release upgrades.

## Build and test

```sh
make dist        # writes dist/autoupgrade
make test        # test suite under dash, busybox ash and bash --posix
make lint        # shellcheck on the merged script
make install     # /usr/local/sbin/autoupgrade + example config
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
```

Configuration: `/etc/autoupgrade/autoupgrade.conf` (see
`etc/autoupgrade.conf.example`). The file must be owned by root and not
writable by group or others.

Exit codes: 0 ok, 10 upgraded without reboot, 20 reboot scheduled, 30 action
needed, 1 failure, 2 another run holds the lock.

## License

GPL-3.0, see `LICENSE`.
