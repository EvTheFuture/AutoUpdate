# Xen: guests get their network back after a driver domain restarts

When a network driver domain (a guest that serves other guests' vifs, for
example a firewall or `netdriver`) restarts, it gets a new domain ID. The
vifs of the guests it serves still point at the old ID and stay dead until
they are detached and attached again, and the guests then have to bring
their interface up again. `tools/deploy.sh` sets up what each host needs
for that to happen by itself; `--no-xen-net` leaves it out.

The same setup covers a PV guest that is given PCI devices (the network
card of a network driver domain, the controller of a storage one) and
boots without them: see
[A guest that boots without its PCI devices](#a-guest-that-boots-without-its-pci-devices).

## What each host gets

`tools/xen-net-setup.sh` runs on every host during a deploy (after the
install and configuration, before `lbu commit`) and looks at what the host
is. On a host without Xen it does nothing and prints nothing.

| Host | How it is recognised | What it gets |
|---|---|---|
| dom0 | `control_d` in `/proc/xen/capabilities`, and a guest cfg in `/etc/xen/auto` or `/etc/xen` with `backend=` in a vif line | `/usr/local/sbin/xen-vif-reattach` and its service (OpenRC `/etc/init.d/xen-vif-reattach` with `/etc/conf.d/xen-vif-reattach`, or systemd `xen-vif-reattach.service` with `/etc/default/xen-vif-reattach`), started now and at boot; on diskless Alpine the script is added to lbu |
| dom0 | a cfg of a PV guest (no `type =`, or `type = "pv"`) with `pci = [ ... ]` | the same `xen-vif-reattach`, here for the PCI devices of those guests |
| dom0 | a guest cfg with `backend=` in a disk line, and autoupgrade installed | the `autoupgrade-xen` service (OpenRC `/etc/init.d/autoupgrade-xen` or systemd `autoupgrade-xen.service`), `autoupgrade --xen-watch`: see [Reboot of a storage driver domain](#reboot-of-a-storage-driver-domain) |
| dom0 | a guest of the auto start directory names another one there with `backend=` (vif or disk) | the service `xen-driver-start`, before `xendomains`: see [The start at boot](#the-start-at-boot) (since 0.9.180) |
| driver domain | a guest with the `xendriverdomain` service | `/usr/local/sbin/xen-driver-online` and its service: tells dom0 at the end of the boot that it is up. Not where something of its own writes `driver-online` |
| network driver domain | a guest with the `xendriverdomain` service | the service in the boot runlevel (moved there from default), a warning unless exactly one `xl devd` runs |
| PV guest with PCI devices, a driver domain or not | `/sys/hypervisor/guest_type` is not HVM or PVH, and the guest has a PCI frontend (`/sys/bus/xen/devices/pci-0`), PCI devices, or `device/pci/0` in xenstore | `/usr/local/sbin/xen-pci-wait` and its service: OpenRC `/etc/init.d/xen-pci-wait` in the boot runlevel, before `networking` (`sysinit` where `zfs-import` or `lvm` is in that one; not started by the deploy), or systemd `xen-pci-wait.service` before `network-pre.target`; on diskless Alpine both files are added to lbu |
| Alpine guest | any other Alpine guest | `/etc/network/vif-reup` and the rule that runs it when a vif comes back: line 1 of `/etc/mdev.conf` with mdev, `/etc/udev/rules.d/90-xen-vif-reup.rules` with eudev |
| Debian guest | any other guest that is not Alpine | `/etc/network/vif-reup` and `/etc/udev/rules.d/90-xen-vif-reup.rules`, which runs it when a vif comes back (through `systemd-run` with systemd) |

Settings in `/etc/conf.d/xen-vif-reattach` or `/etc/default/xen-vif-reattach`
(`INTERVAL`, `SETTLE`, `PCI_SETTLE`, `CFG_DIRS`) are kept when the deploy
installs a new version; a setting such a file does not have keeps its
default. Warnings appear in the
deploy's output and in its list of problems (`host: Xen network: 1
warning(s)`).

`tools/deploy.sh --uninstall` also removes what the setup installed (the
settings files stay).

## How it works

1. The driver domain restarts and gets a new domain ID.
2. In dom0, `xen-vif-reattach` checks every 15 seconds (`INTERVAL`) each
   running guest whose cfg has vifs with `backend=`, and finds vifs that
   point at the old ID or are missing.
3. Once the driver domain has been up for 30 seconds (`SETTLE`), it
   detaches each such vif and attaches it again with the vif line from the
   guest's cfg, at its own position (`devid=`), so the guest's interface
   names stay the same. Vifs served by dom0 are left alone.
4. In the driver domain, `xl devd` (the `xendriverdomain` service) runs
   Xen's `vif-bridge` hotplug script for the new vif, which brings `vifX.Y`
   up and puts it on the bridge named in the vif line. No script of your
   own is needed there; every bridge a guest names must be defined in the
   driver domain's `/etc/network/interfaces`.
5. In an Alpine guest, mdev (or udev) sees the new `eth0` and runs
   `/etc/network/vif-reup eth0`, which brings the link up and runs `ifdown`
   and `ifup`. The interface appears before what is behind it is ready
   (the driver domain's bridge, a DHCP server on it), so it does that in
   the background until the interface has the address that
   `/etc/network/interfaces` gives it and its gateway (the default route on
   it, else `gateway` of its stanza) answers a ping: a vif of kernel 7.3 can
   be up with its address and carry nothing until it is taken down and up
   once more. Every 5 seconds for 2 minutes, from
   the second try on with `-f`. Each try that did not do it is in the
   system log with what `ifup` and `ifdown` said, and so is the end:
   "eth0 configured again (try N)" or "given up after 24 tries". At boot it
   does nothing ("the networking service is not started, left to it"), the
   `networking` service configures the interface then. mdev needs no
   process of its own for this: Alpine's `mdev` service either runs
   `mdev -d` or makes mdev the kernel's helper (`cat
   /proc/sys/kernel/hotplug` says `/sbin/mdev`).
6. A Debian guest has the same script, run by a udev rule
   (`/etc/udev/rules.d/90-xen-vif-reup.rules`, for `eth*` and `enX*`).
   With systemd the rule starts it through `systemd-run`, because udev
   ends whatever its rules start once the event is done. An interface
   with a stanza in `/etc/network/interfaces` (or `interfaces.d`) is
   taken down and up with `ifdown` and `ifup`, whether it is `auto` or
   `allow-hotplug`; one without, where NetworkManager runs, is connected
   with `nmcli device connect`; anything else is left alone
   (systemd-networkd brings an interface back by itself). Its lines are
   in the journal: `journalctl -t vif-reup`.

`xen-vif-reattach` also finds a vif that points at the right domain but
was never put on its bridge there, because the bridge was not up yet when
the vif came (the driver domain's log `/var/log/xen/xldevd.log` then has
"Could not find bridge device"): the vif's backend in xenstore is not
connected and its `hotplug-status` is not `connected`. Seen in two checks
in a row, the vif is detached and attached again, at most three times;
after that the log says "given up" until the guest or the driver domain
starts again. A vif that is on its bridge and only waits for the guest's
side is left alone.

A guest's config is the file in `/etc/xen/auto` or `/etc/xen` whose
`name =` is the guest's name (the first one found, `/etc/xen/auto` first).
The driver domain's own cfg needs `driver_domain = 1`; the setup warns when
it is missing (it takes effect the next time the domain is created).

## The start at boot

`xendomains` starts one guest after the other with a pause between them
(5 seconds on Alpine) and does not look whether a driver domain is ready.
`xl create` gives a guest up when its network or disk is not there within
10 seconds, and nothing tries it again. Since 0.9.180:

1. The service `xen-driver-start` runs before `xendomains`. It starts the
   driver domains among the guests of the auto start directory first, one
   that uses another (a network driver domain whose disk is on a storage
   driver domain) after that one, and waits for each until it says that it
   is up. `xendomains` then leaves alone what runs and starts the rest.
2. A driver domain says so in xenstore: `data/driver-online` is `0` from
   early in its boot (`xen-pci-wait`) and `1` at the end of it
   (`xen-driver-online`), when `xl devd` runs and none of its PCI devices
   is missing. By hand in dom0: `xenstore-read
   /local/domain/ID/data/driver-online`.
3. dom0 waits at most `DRIVER_WAIT` seconds for each (300, in
   `/etc/conf.d/xen-vif-reattach` or `/etc/default/xen-vif-reattach`), and
   60 seconds from its start for one that says nothing at all, because
   autoupgrade was never deployed to it. `sshd` of dom0 is started before.
4. A guest that did not start all the same is started again by
   `xen-vif-reattach`, once what it uses is up: in the first ten minutes
   after a boot, at most five times. One that ran since the boot and was
   stopped is left alone.

An `xendomains` that does the first part itself
(`XENDOMAINS_DRIVER_DOM_NAMES` in `/etc/conf.d/xendomains`) keeps doing it,
and so does a service of a driver domain that writes `driver-online`
itself. All of it is in the log: `grep xen-vif-reattach
/var/log/messages`.

## A guest that boots without its PCI devices

A storage driver domain that this happened to has its disks back, but not
its pool: `zpool list` there says "no pools available", and a guest whose
disk it holds stays at a blank console. In the driver domain:

```sh
zpool import
zpool import -N POOL
zfs load-key -a       # only when it is encrypted
rc-service zfs-mount restart
```

Then destroy and create the guests that wait: a disk that came late is not
noticed by a guest that was already started.

What happens:

The PCI frontend of a PV guest can fail to connect at boot. The guest's
kernel log then has

```
pcifront pci-0: xenbus: state reset occurred (xenstore state 1, local state 3, ...), reconnecting
pcifront pci-0: 22 freeing event channel 17
```

and no PCI device after it: `lspci` in the guest is empty, while
`xl pci-list GUEST` in dom0 still names the device. A network driver
domain is then up without its network card ("Cannot find device eth0",
every bridge on it fails), and its guests have no network. It is a race
in the guest's kernel (seen since Linux's change "xen/xenbus: better
handle backend crash"), so it happens at some boots and not at others. Two parts put it right without a hand:

1. In dom0, `xen-vif-reattach` looks at each running PV guest whose cfg
   has `pci = [ ... ]`. When the guest's PCI backend
   (`/local/domain/0/backend/pci/ID/0/state`) is not connected (4) 20
   seconds (`PCI_SETTLE`) after the guest started, or its frontend
   (`/local/domain/ID/device/pci/0/state`) is left at 3, where the guest's
   kernel leaves it when it drops the device, it takes the devices
   away (`xl pci-detach`, which fails in this state), removes what is left
   of the two ends in xenstore (`/local/domain/0/backend/pci/ID` and
   `/local/domain/ID/device/pci`) and gives the devices again with the
   entries of the cfg (`xl pci-attach`). While the frontend is still in
   state 1 (it has not started: a slow boot) it waits 60 seconds instead.
   At most three tries per start of the guest, each in the log, then
   "given up". `PCI_SETTLE=0` turns it off. An HVM guest is left alone: it
   gets its devices through its device model.
2. In the guest, `xen-pci-wait` runs before `networking` and holds the
   boot until the guest has as many PCI devices as xenstore says it is
   given (`num_devs` of its PCI backend; one, where the guest has no
   `xenstore-read` and its kernel has seen a PCI frontend), and then up to 15 seconds more until every network
   card among them has its interface. It waits 300 seconds at most
   (120 before 0.9.159)
   (`TIMEOUT=` in `/etc/conf.d/xen-pci-wait`, or `--timeout` in a drop-in
   of the systemd unit), then the boot goes on. With systemd the service
   counts as failed then; with OpenRC it only warns: a failed one was
   started again in the next runlevel, and the boot waited two or three
   times as long (before 0.9.171). Its lines are in the kernel log: `dmesg | grep xen-pci-wait`.
   A guest that is given no PCI device any more (xenstore has no
   `device/pci/0` for it) does not wait, and the next deploy to it removes
   `xen-pci-wait` (since 0.9.171). By hand: `rc-update -a del
   xen-pci-wait`, then delete `/usr/local/sbin/xen-pci-wait` and
   `/etc/init.d/xen-pci-wait`. A changed `pci =` line counts from the next
   `xl create`: stop the guest with `xl shutdown -w` first, a reboot from
   inside it may keep the old one.

A boot at which it happens takes about half a minute longer: dom0 acts 20
to 35 seconds after the guest started. For that `xen-vif-reattach` starts
before `xendomains` (since 0.9.159); it came after it before, and a
storage driver domain got its disk controller back only when every other
guest had been started, minutes after it had gone on without its pool. As
long as `xendomains` starts guests only their PCI devices are looked at,
their vifs after that, and nothing while they are shut down. While a driver domain is without
its PCI devices, and for `SETTLE` seconds after it got them back, the vifs
on it are left alone.

The same by hand, `fw` with the card 06:00.0 as the example:

```sh
# dom0
id=$(xl domid fw)
xl pci-detach fw 06:00.0          # "Backend ... not ready" is expected
xenstore-rm /local/domain/0/backend/pci/$id
xenstore-rm /local/domain/$id/device/pci
xl pci-attach fw '06:00.0,permissive=1'
# guest
rc-service networking restart
# dom0: the vifs of the other guests
xen-vif-reattach --once
```

## By hand

```sh
# dom0: what it would do now, without doing it
xen-vif-reattach --once --dry-run

# dom0: the service
rc-service xen-vif-reattach status
grep xen-vif-reattach /var/log/messages | tail

# driver domain: exactly one devd, the one with --pidfile
pgrep -a xl

# guest: did vif-reup run, what did each try say, is the address back
grep vif-reup /var/log/messages | tail
# guest: the same event again, to see it work (the network drops a moment)
echo add > /sys/class/net/eth0/uevent
ip -br addr
```

## Test the whole chain

Restart the driver domain once on purpose and check that every guest comes
back on its own within about a minute (15 s check interval plus 30 s
settle time):

```sh
xl shutdown -w fw
xl create /etc/xen/auto/fw.cfg
sleep 60
xl network-list vpn    # BE is the driver domain's new ID
```

## Troubleshooting

| Symptom | Check | Fix |
|---|---|---|
| nothing in dom0's log after the restart | `rc-service xen-vif-reattach status`; `xen-vif-reattach --once --dry-run` | start the service; the guest needs a cfg with `name = "<guest>"` |
| "attaching ... failed, trying again later" | `xl list` (is the driver domain up?); `pgrep -a xl` in the driver domain | it retries every 15 s; raise `SETTLE` if the driver domain needs longer for its bridges |
| `BE` is right but the guest has no network | in the guest: `ip -br addr`, `grep vif-reup /var/log/messages` | no vif-reup line: check that its rule is line 1 of `/etc/mdev.conf`; run `/etc/network/vif-reup eth0` by hand meanwhile |
| the interface came back as `eth1` | `ip -br link` in the guest | the old `eth0` was not removed; reboot the guest once |
| a guest with a PCI device boots without it ("state reset occurred" in its `dmesg`) | dom0: `grep xen-vif-reattach /var/log/messages`; guest: `dmesg \| grep xen-pci-wait` | see [A guest that boots without its PCI devices](#a-guest-that-boots-without-its-pci-devices); no line in dom0: the guest's cfg needs `name =` and `pci = [ ... ]` in `/etc/xen/auto` or `/etc/xen`, and dom0 the xenstore tools (`xenstore-read`, `xenstore-rm`) |
| "its PCI devices are still not connected after 3 tries: given up" | `xl pci-list GUEST`, `dmesg` in dom0 (pciback) and in the guest (pcifront) | the guest has no PCI frontend driver (`xen-pcifront`), or the device is not assignable (`xl pci-assignable-list`) |
| a vif is not on its bridge | dom0: `grep 'not put on its bridge' /var/log/messages`; in the driver domain: `rc-service xendriverdomain stop; xl -vvv devd -F` | dom0 attaches it again by itself, three times; the second command shows each hotplug call and why it fails; Ctrl-C, then start the service again |

A storage driver domain is another matter: a guest's disks cannot be
pulled away while it runs, so its guests are shut down first. The next
section is about that.

## Reboot of a storage driver domain

A guest that serves disks to other guests (`nvmehost`, `zfshost`) does not
reboot under them. Its autoupgrade sees that it has disk backends
(`/sys/bus/xen-backend/devices/vbd-*`) and, when a reboot is due, asks the
dom0 through xenstore; the dom0's `autoupgrade-xen` service does the rest:

1. It finds the guests on those disks, and the guests on theirs: with
   `zfshost` on `nvmehost`'s disks, a reboot of `nvmehost` takes `zfshost`
   and everything on `zfshost` along. A guest that only has a vif there is
   left alone (see above).
2. It waits while one of them is in an autoupgrade run of its own, so no
   guest is shut down in the middle of an upgrade. When two driver domains
   on top of each other both ask, the lower one is done and takes the
   other along: one outage instead of two.
3. It shuts them down, the outermost first (`XEN_SHUTDOWN_TIMEOUT` each),
   and answers "ok". With `XEN_SHUTDOWN_FAIL="abort"` a guest that does not
   stop ends it: the others are started again and the driver domain stays
   REBOOT PENDING.
4. The driver domain reboots. The dom0 waits until it is back and its
   post-boot report said "ready", then starts the guests in the opposite
   order, a driver domain among them waited for the same way.
5. A notification from the dom0 says how it went: OK, or ACTION NEEDED
   with the guests that are still down.

Guests that could not be started (their storage waits for a passphrase,
for example) stay in a list on the dom0. After unlocking,
`autoupgrade --xen-start-waiting` there starts them all, in the right
order; `W` in `deploy.sh --center` does the same from your workstation
(`tools/deploy.sh --start-waiting DOM0`), where the dom0's row says how
many wait.

| Host | Setting | Meaning |
|---|---|---|
| storage driver domain | `XEN_BACKEND_REBOOT="dom0"` (default) | ask the dom0 as described; no answer within two minutes (no autoupgrade or no service there) ends the run ACTION NEEDED without a reboot |
| | `XEN_BACKEND_REBOOT="never"` | never by itself: REBOOT PENDING until the dom0 reboots |
| | `XEN_BACKEND_REBOOT="self"` | reboot without asking (nothing important is on its disks) |
| dom0 | `XEN_BACKEND_BROKER="no"` | refuse the requests |

Whether and when the reboot happens is the driver domain's own `REBOOT`
and `REBOOT_WINDOW`, as on any host:

- Storage that comes up by itself: `REBOOT="auto"`. The whole chain goes
  down and comes back inside the window.
- Storage that needs a passphrase after a boot: `REBOOT="notify"`. The run
  reports REBOOT PENDING; reboot it when you are there to unlock, with
  `autoupgrade --reboot` on it, or `O` in `deploy.sh --center`
  (`tools/deploy.sh --reboot NAME`), which first lists every guest that
  goes down; then unlock and start the waiting guests.

The requests and answers are in the guest's own xenstore node
`data/autoupgrade/` (`xenstore-ls /local/domain/ID/data/autoupgrade` in
the dom0), the dom0's log of it in `/var/log/autoupgrade/xen-watch.txt`.
The guest needs the xenstore client tools (`xenstore-write`), which a
driver domain has with the Xen tools its `xl devd` comes from.

## The guests in the live view

The `autoupgrade-xen` service also writes what `xl list` and `xl info`
say into `/run/autoupgrade-xen/guests`, every 5 s (`AU_XG_INTERVAL` in
its environment): the time, the processors and memory of the host, and
of every domain its name, id, memory, virtual processors, state and
processor time. The directory and the file are root's, readable by
everybody on the dom0 and writable by nobody else. The live measurements
of the web control center run without root and read that file: this is
how the panel of a dom0 shows its guests (see [web.md](web.md)). When
`xl` does not answer, the file stays as it is, and after half a minute
the measurements stop telling of the guests.

What a guest sends, receives, reads and writes is counted where its
devices are served, the dom0 or a driver domain, and read there without
root: `vifID.N` of `/proc/net/dev` and
`/sys/bus/xen-backend/devices/vbd-ID-N/statistics`.

## autoupgrade settings that go with it

The dom0 must shut the driver domains down last, and a network driver
domain should not reboot by itself:

| Host | Setting | Why |
|---|---|---|
| network driver domain | `REBOOT="notify"` | its reboot cuts every guest's network for a moment; a kernel update there waits as "reboot pending" until the dom0 reboots, or `REBOOT="auto"` with a window when that is fine |
| storage driver domain | `REBOOT="auto"` or `"notify"` | see above |
| dom0 | `XEN_DRIVER_DOMAINS="netdriver nvmehost"` | shut down last, in this order (a domain that uses another comes first) |
