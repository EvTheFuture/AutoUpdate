# Configuration

The configuration is `/etc/autoupgrade/autoupgrade.conf`, shell syntax
(`KEY="value"`). Every key is optional. The installed
`autoupgrade.conf.example` lists all of them with their defaults and an
explanation; this page explains how to choose values.

The file must be owned by root and not writable by group or others,
otherwise autoupgrade refuses to run (it is loaded as root).

Check the effect of a change with `autoupgrade --check`. Use another file
with `--config FILE`.

## Secrets

Passwords and tokens go in `/etc/autoupgrade/secrets`, mode 600, owned by
root. autoupgrade refuses to run when the file is readable by anyone else.

```sh
install -m 600 /etc/autoupgrade/secrets.example /etc/autoupgrade/secrets
```

| Key | Use |
|---|---|
| `SMTP_PASSWORD` | SMTP submission login; setting it switches `MAIL_TRANSPORT=auto` to submission |
| `WEBHOOK_HEADERS` | e.g. `Authorization: Bearer ...` |

## Settings by topic

### Notifications

`MAIL_TO`, `MAIL_FROM`, `MAIL_LEVEL`, `MAIL_TRANSPORT`, `WEBHOOK_URL`,
`WEBHOOK_LEVEL`, `REPORT_ADDRESS`. See [notifications.md](notifications.md).

### Reboots

| Key | Default | Notes |
|---|---|---|
| `REBOOT` | `notify` | `auto` reboots inside the window after the new kernel passed verification |
| `REBOOT_WINDOW` | `03:00-05:00` | also when held packages are upgraded; `always`, `00:00-24:00` or empty = any time; `closed` (or `off`) = never: reboots, held packages and container updates then wait for a run with `--reboot-if-needed`; H:MM works too, may wrap midnight (`22:00-2:00`) |
| `REBOOT_DELAY_MIN` | `2` | time between the REBOOTING notification and the reboot; `autoupgrade --cancel-reboot` stops it meanwhile (from your workstation `deploy.sh --cancel-reboot NAME`, or `C` in `--center`; a deploy with `--run` that leaves one asks on a terminal); without systemd `ps` shows the wait as `sh /run/autoupgrade/autoupgrade-reboot`, with systemd it is `shutdown -r` (`shutdown --show`) |
| `TRIAL_BOOT` | `auto` | Proxmox VE only for now |
| `CONFIRM_SERVICES` | empty | must run after the reboot for BOOT OK |
| `XEN_SHUTDOWN` | `yes` | dom0: shut the domains down before an automatic reboot |
| `XEN_DRIVER_DOMAINS` | empty | driver domains, shut down last, one at a time in this order; one that uses another comes before it |
| `XEN_SHUTDOWN_TIMEOUT` | `300` | seconds per domain |
| `XEN_SHUTDOWN_FAIL` | `abort` | `continue` reboots although a domain did not stop |
| `XEN_AUTO_DIR` | empty | auto start directory, default from the xendomains config or `/etc/xen/auto` |
| `XEN_MANUAL_DOMAINS` | empty | domains started another way on purpose (e.g. after unlocking encryption): a note instead of the missing-from-auto warning |
| `XEN_BACKEND_REBOOT` | `dom0` | guest that serves disks to other guests (a storage driver domain): its reboot asks the dom0 to stop those guests first and to start them after; `self` reboots without asking, `never` leaves it REBOOT PENDING. See [xen-network](xen-network.md#reboot-of-a-storage-driver-domain) While it waits, the run says what the dom0 is at (which guest it shuts down, of how many; a dom0 with an older version only that it works) and, every 30 s without news, that it still goes on |
| `XEN_BACKEND_BROKER` | `yes` | dom0: answer such requests (the `autoupgrade-xen` service); `no` refuses them |
| `XEN_GUEST_KERNEL` | `auto` | guest: unpack new kernels so the dom0 can load them; `auto` on x86 PV/PVH guests except a PVH guest booted by grub (it needs the bzImage; one unpacked earlier is put back), and on a PVH guest not a kernel whose compression the dom0 unpacks itself, as the control center told at a deploy (see [how it works](how-it-works.md#xen-guests-uncompressed-kernels)); `decompress` always, `keep` never |

Schedule the daily run inside `REBOOT_WINDOW` (the installed timer and cron
entry run at 03:15), otherwise `REBOOT=auto` never finds the window open.

### Packages

| Key | Default | Notes |
|---|---|---|
| `DISRUPTIVE_PKGS` | `auto` | held back outside the window: Docker, kvmd |
| `AUTOREMOVE` | `no` | Debian/Proxmox packages no longer needed (old kernels, leftover dependencies): `no` lists them, `yes` removes them after the upgrade, `purge` also their configuration |
| `PROTECTED_PKGS` | `auto` | a run that would remove one stops |
| `MAX_REMOVALS` | `5` | more removals stop the run (not a release upgrade, which says how many it removes) |
| `REBOOT_IF_UPGRADED` | `musl libc6 glibc systemd` | these need a reboot rather than restarts. The Xen hypervisor (`xen-hypervisor`, `xen-hypervisor-*`) always does, listed or not: its new tools cannot talk to the running one |
| `PIKVM_UPDATER` | `auto` | PiKVM: what does the upgrade. `auto`: `pikvm-update`, PiKVM's own updater, where it is installed: everything or nothing (no package is held until the reboot window), yes where a package replaces another one, PiKVM's own transitions. Its reboot at the end is kept from happening: the reboot rules here say when. `pacman`: `pacman -Su` by autoupgrade itself, as on a host without `pikvm-update` |
| `PIKVM_CONFLICTS` | `ask` | PiKVM: a new package conflicting with an installed one or replacing it (kvmd and `wpa_supplicant-pikvm`, `wiringpi` for `wiringpi-pikvm`): `ask` stops the run and says which and what to do by hand, `remove` lets pacman remove the installed one (`--ask=4`), as answering yes by hand; it also tries once more when pacman dropped a new package in favour of the new version of an installed one that cannot stand in for it (then without upgrading that one, so that it is replaced) |

### Service restarts

| Key | Default | Notes |
|---|---|---|
| `RESTART_SERVICES` | `yes` | `report` only lists, `no` skips |
| `RESTART_DENY` / `RESTART_ALLOW` | empty | add to / except from the built-in deny list |
| `RESTART_SETTLE` | `5` | seconds before the status check |
| `RESTART_FAIL_ACTION` | `report` | `reboot` turns a failed restart into a reboot |

### Docker containers

| Key | Default | Notes |
|---|---|---|
| `DOCKER_COMPOSE_DIRS` | empty | Compose project directories to update |
| `DOCKER_LABEL` | empty | e.g. `autoupgrade.enable`: containers with `autoupgrade.enable=true` opt in |
| `DOCKER_IN_WINDOW` | `yes` | recreate only inside `REBOOT_WINDOW` |
| `DOCKER_SETTLE` / `DOCKER_HEALTH_TIMEOUT` | `10` / `120` | seconds before / limit for running and healthy |
| `DOCKER_PRUNE` | `yes` | remove dangling images after updates |
| `DOCKER_RESTORE` | `yes` | after an upgrade that restarted the Docker daemon: `yes` starts the containers that ran before and are still down after `DOCKER_HEALTH_TIMEOUT` seconds, `report` only names them, `no` does not look. Works without the settings above; see [how it works](how-it-works.md#after-an-upgrade-of-docker-itself) |

In a compose file:

```yaml
services:
  app:
    image: nginx:1
    labels:
      autoupgrade.enable: "true"
```

### Kernel and boot safety

| Key | Default | Notes |
|---|---|---|
| `INITRAMFS_FIX` | `yes` | add missing modules to the initramfs config and rebuild once |
| `INITRAMFS_EXTRA_MODULES` | empty | modules that must be in the initramfs |
| `CRITICAL_MODULES` | empty | more modules whose absence blocks a reboot |
| `FALLBACK` | `yes` | keep the running kernel bootable |
| `FALLBACK_DIR` | `/boot/backup` | PiKVM fallback location |

### Diskless Alpine

| Key | Default | Notes |
|---|---|---|
| `DISKLESS_KERNEL` | `yes` | build and install new kernel sets on the boot media |
| `DISKLESS_STAGING` | `auto` | where update-kernel builds the new set. It downloads and unpacks the kernel, the module packages and all of linux-firmware there: about 13x the current set, close to 3 GB for linux-lts (what a build took is kept with the set on the media, the next space check goes by that). `auto` (RAM if it has room, else the boot media when that has room and is not vfat, which has no symbolic links), `ram`, `media` or a directory on a disk such as `/mnt/data`. A directory that has a line in fstab and is not mounted (`noauto`) is created, mounted for the build and unmounted after it. While it builds, a line per step and per minute says where it is and how much room is left |
| `DISKLESS_KEEP_SETS` | `3` | previous kernel sets kept on the media (`boot/backup/`, `boot/backup.2/`, ...), each with a boot entry; fewer when the media is short of room (1-9) |
| `DISKLESS_MODULE_PKGS` | empty | extra modloop packages besides the installed `*-<flavor>` ones and those of loaded ZFS (`zfs-<flavor>`) and xtables-addons modules. A set on the boot media built without one of them is built again by the next run (`u`, `b` or the daily run), also when the kernel is the newest, and the host then needs a reboot. The set records what it was built with (`modules=` in `boot/autoupgrade-set.info`) |
| `LBU_COMMIT` | `auto` | commit only when nothing else was uncommitted. With `auto` and changes lbu has not saved, a release upgrade and an upgrade that builds a new kernel set are not started at all; whatever the setting, a diskless host does not reboot while lbu has changes that are not saved (the reboot would bring back the last commit) |
| `DISKLESS_XEN_HYPERVISOR` | `report` | Xen dom0 without xen-hypervisor: `report` shows the fix, `install` installs it in a run (xen.gz on the media is renewed from it) |

### Release upgrades

`THIRD_PARTY_REPOS` (`disable`/`keep`) and `HOLD_ALLOW`, used only by
`--release-upgrade`.

| Key | Default | Notes |
|---|---|---|
| `SNAPSHOT` | `no` | `release`: a ZFS snapshot before a release upgrade |
| `SNAPSHOT_DATASETS` | empty | this host's own datasets to snapshot, separated by spaces. Empty on a host whose `/` is on ZFS: the dataset of `/` and those mounted on `/boot`, `/etc`, `/usr`, `/opt`, `/var` and `/var/lib` (since 0.9.156). Empty on a guest without ZFS of its own: another host holds its disks |
| `SNAPSHOT_KEEP` | `3` | autoupgrade's snapshots kept of each dataset or guest |
| `SNAPSHOT_KEEP_DAYS` | `7` | days each of them is kept whatever `SNAPSHOT_KEEP` says (several release upgrades in a day, a fault found later); `0` for none |
| `FIREWALL_KEEP` | `yes` | the packet filter through an upgrade. Before one, the rules `iptables` and `ip6tables` have loaded are counted and kept (`firewall/` in the state directory). After it, before any reboot: when their commands are gone though rules are loaded, they are installed again; when they use nftables now and do not see the rules the old ones loaded (Alpine 3.19), the rules loaded now are written to the file the service of the package loads at boot (what was there is kept next to it) and the service is marked stopped (`rc-service NAME zap`), because it would otherwise save an empty rule set over them at the reboot (`SAVE_ON_STOP=yes`, its default); the new commands are tried on the rules first. `report`: only said. Whenever it is not right the run ends with ACTION NEEDED and does not reboot by itself |
| `SNAPSHOT_EXCLUDE` | `*swap*` | on the host that holds a guest's disks: volumes left out of the guest's snapshot, as patterns for their dataset names separated by spaces (upper and lower case the same); empty leaves none out. A dataset named as such is always taken |
| `SNAPSHOT_REQUIRED` | `yes` | no snapshot stops the release upgrade; `no` goes on with a warning |

With `SNAPSHOT="release"` a host with ZFS of its own snapshots
`SNAPSHOT_DATASETS`, or the system itself (together, as `pool/data@autoupgrade-YYYYMMDD-HHMMSS`)
before the package sources are switched. A guest cannot snapshot its own
disks: `tools/deploy.sh --run=release-upgrade` (`U` and `B` in its
overview) has it done on the host that holds them and tells the guest, see
[installation](installation.md#snapshots-before-a-release-upgrade).
`autoupgrade --release-upgrade` typed on such a guest says that no
snapshot will be taken and asks `Continue anyway? [Y/n]`; without a
terminal `SNAPSHOT_REQUIRED` decides. `autoupgrade --snapshot` takes the
same snapshot at any time; rolling back is done by hand (`zfs rollback`,
`qm rollback`).

### Disk space and logs

`ROOT_MIN_MB`, `BOOT_MIN_MB`, `LOG_MIN_MB` are floors checked before
anything else; `SPACE_MARGIN_MB` and `MIN_FREE_INODES` apply to the plan
based estimate; `LOG_KEEP` run logs are kept.

### Backup

| Key | Default | Notes |
|---|---|---|
| `BACKUP_PATHS` | empty | what `deploy.sh --backup` fetches from this host: absolute paths separated by spaces. Empty: `/etc` with the list of installed packages; from a diskless Alpine the apkovl of the last `lbu commit`. The whole boot medium of a diskless Alpine is fetched besides, whatever this names |
| `BACKUP_EXTRA` | `/usr/local` (when it is there) | paths `deploy.sh --backup` fetches from this host each on its own, as a `tar.gz` of their own, besides `BACKUP_PATHS` (or `/etc`), the apkovl and the boot medium: absolute paths separated by spaces, of letters, digits and `. _ @ + / -`. Each is taken at every backup and sent only when it changed, unless the preset of the host gives it days; one that is named and not there fails the backup. `/` is the whole system: the file system of `/` alone, without what is in `/tmp`, the package caches and swap files (see [installation.md](installation.md)); not on a diskless Alpine. `""` takes none. Set by a root deploy only, not through the gate |

autoupgrade itself does nothing with it; the backups are fetched by and
kept on the machine `deploy.sh` runs on, see
[installation](installation.md#backups).

### WireGuard watchdog

Brings a stuck WireGuard tunnel back; see [wg-watch.md](wg-watch.md).

| Setting | Default | |
|---|---|---|
| `WG_WATCH` | `no` | `yes` installs the watchdog with the next deploy, `no` takes it away |
| `WG_WATCH_INTERFACES` | empty | the interfaces to watch, separated by spaces; empty for all |
| `WG_WATCH_STALE` | `180` | seconds without a handshake before a peer can count as stuck; not below 150 |
| `WG_WATCH_ACTION` | `both` | `both` (a new source port, then a restart), `rebind`, `restart` |
| `WG_WATCH_NOTIFY` | `failed` | `failed`, `always` or `no` |

## Examples

### Diskless Alpine with Xen, ZFS and LVM

```sh
MAIL_TO="admin@example.com"
REBOOT="notify"
# Guests first, then the driver domains in this order: netdd has its
# disk from storedd, so it stops first
XEN_DRIVER_DOMAINS="netdd storedd"
XEN_SHUTDOWN_TIMEOUT=300
DISKLESS_KERNEL="yes"
LBU_COMMIT="auto"
CONFIRM_SERVICES="xenstored xenconsoled"
```

### Xen guest (domU) booted with pvgrub or its own grub

```sh
MAIL_TO="admin@example.com"
REBOOT="auto"
REBOOT_WINDOW="03:30-04:30"
```

Stagger the guests' windows after dom0's, so dom0 reboots first. A guest
started with a kernel from dom0 (`kernel=` in its config) gets
`REBOOT="never"`.

### Proxmox VE node

```sh
MAIL_TO="admin@example.com"
REBOOT="auto"
REBOOT_WINDOW="03:00-05:00"
TRIAL_BOOT="auto"
CONFIRM_SERVICES="pveproxy pvedaemon"
```

Running VMs keep their old QEMU binary after a `pve-qemu-kvm` upgrade; the
report lists them by VMID.

### Debian host running Docker (e.g. Home Assistant)

```sh
MAIL_TO="admin@example.com"
WEBHOOK_URL="http://homeassistant.lan:8123/api/webhook/autoupgrade-xyz"
DISRUPTIVE_PKGS="auto"
REBOOT="notify"
# An upgrade of Docker itself stops every container: the ones that do not
# come back by themselves are started again (the default)
DOCKER_RESTORE="yes"
# Your own Compose stacks; a Home Assistant Supervised installation keeps
# updating its own containers and is never touched
DOCKER_COMPOSE_DIRS="/opt/stacks/monitoring /opt/stacks/mqtt"
DOCKER_LABEL="autoupgrade.enable"
```

### PiKVM

```sh
MAIL_TO="admin@example.com"
REBOOT="notify"
DISRUPTIVE_PKGS="auto"
```
