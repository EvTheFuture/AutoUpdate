# Xen: guests get their network back after a driver domain restarts

When a network driver domain (a guest that serves other guests' vifs, for
example a firewall or `netdriver`) restarts, it gets a new domain ID. The
vifs of the guests it serves still point at the old ID and stay dead until
they are detached and attached again, and the guests then have to bring
their interface up again. `tools/deploy.sh` sets up what each host needs
for that to happen by itself; `--no-xen-net` leaves it out.

## What each host gets

`tools/xen-net-setup.sh` runs on every host during a deploy (after the
install and configuration, before `lbu commit`) and looks at what the host
is. On a host without Xen it does nothing and prints nothing.

| Host | How it is recognised | What it gets |
|---|---|---|
| dom0 | `control_d` in `/proc/xen/capabilities`, and a guest cfg in `/etc/xen/auto` or `/etc/xen` with `backend=` in a vif line | `/usr/local/sbin/xen-vif-reattach` and its service (OpenRC `/etc/init.d/xen-vif-reattach` with `/etc/conf.d/xen-vif-reattach`, or systemd `xen-vif-reattach.service` with `/etc/default/xen-vif-reattach`), started now and at boot; on diskless Alpine the script is added to lbu |
| dom0 | a guest cfg with `backend=` in a disk line, and autoupgrade installed | the `autoupgrade-xen` service (OpenRC `/etc/init.d/autoupgrade-xen` or systemd `autoupgrade-xen.service`), `autoupgrade --xen-watch`: see [Reboot of a storage driver domain](#reboot-of-a-storage-driver-domain) |
| network driver domain | a guest with the `xendriverdomain` service | the service in the boot runlevel (moved there from default), a warning unless exactly one `xl devd` runs |
| Alpine guest | any other Alpine guest | `/etc/network/vif-reup` and the rule that runs it when a vif comes back: line 1 of `/etc/mdev.conf` with mdev, `/etc/udev/rules.d/90-xen-vif-reup.rules` with eudev |
| Debian guest | any other guest that is not Alpine | `/etc/network/vif-reup` and `/etc/udev/rules.d/90-xen-vif-reup.rules`, which runs it when a vif comes back (through `systemd-run` with systemd) |

Settings in `/etc/conf.d/xen-vif-reattach` or `/etc/default/xen-vif-reattach`
are kept when the deploy installs a new version. Warnings appear in the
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

A guest's config is the file in `/etc/xen/auto` or `/etc/xen` whose
`name =` is the guest's name (the first one found, `/etc/xen/auto` first).
The driver domain's own cfg needs `driver_domain = 1`; the setup warns when
it is missing (it takes effect the next time the domain is created).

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
| a vif is not on its bridge | in the driver domain: `rc-service xendriverdomain stop; xl -vvv devd -F` | shows each hotplug call and why it fails; Ctrl-C, then start the service again |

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
