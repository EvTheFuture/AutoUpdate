# OpenWrt routers

A router is a host of the hosts file like any other, but autoupgrade is
not installed on it: the control center does all of it over ssh, as root.
The [WireGuard watchdog](#the-wireguard-watchdog) is there only when you
turn it on. An
upgrade is a new image with the packages the router has, not an upgrade of
packages in place (OpenWrt advises against `apk upgrade` and
`opkg upgrade`: the kernel and its modules never change that way).

```
# NAME   ADDRESS          OPTIONS
ap001    root@10.0.0.1    group=net
```

Then `autoupgrade-deploy --refresh ap001`, or `r` in the overview: its
answer makes it known as a router. One from before 24.10 is taken further
[one series at a time](#an-old-router).

## What the keys do

| Key | Command | On a router |
|---|---|---|
| `r` | `--refresh` | release, model, target, WireGuard peers, how full its flash is |
| `p` | `--backup` | a backup of everything that is this router (below) |
| `u` | `--run` | backup, new image built and tried out, **nothing flashed** |
| `b` | `--run=reboot-if-needed` | the same, then **flashed**: gone for some minutes |
| `U`, `B` | `--run=release-upgrade[,reboot-if-needed]` | as `u` and `b`, to the next release series (25.12 to the one after it) |
| `O` | `--reboot` | reboot |
| `w` | `--set WG_WATCH=yes`, `=no` | the [WireGuard watchdog](#the-wireguard-watchdog) on or off |
| `d` | | nothing; with the gate ticked, see [Without root](#looking-at-it-without-root) |
| | `--run=dry-run` | only looks at what is newer, no backup, no image |

`u` and `b` stay within the release series and take its newest release. The
overview notes when there is a newer one, and when a newer series is out.
Nothing on a router ever happens by a schedule.

In a run with other hosts the routers come last, each on its own, the ones
that other hosts are reached through (`via=`) after the others. When one
does not come back, no other router is touched.

A WireGuard interface on which no peer had a handshake in the last five
minutes gets a note in the overview. Not a server: when none of its peers
has an `endpoint_host` in the settings, only the others can start those
tunnels, and nobody being there is no fault. Nothing restarts a tunnel on
a router unless the [WireGuard watchdog](#the-wireguard-watchdog) is on.

## An old router

Settings are only taken over from one release series to the next, and
before 24.10 there is no `owut` to ask for an image. So `B` takes a router
on 21.02 to 22.03, the next `B` to 23.05, then to 24.10 and from there to
25.12. `U` before each one tries the image out without flashing it, and
`b` stays in the series.

It is an image of OpenWrt's own then, fetched by the control center with
its checksum. All the rest is as below, with one difference: packages that
were added to the router are not in it. They are listed, and can be put on
again after the last step. A router that needs one of them to be reached
(WireGuard) is refused.

Look between two steps that everything works, wifi too. Every step is a
flash: have somebody on site.

## What happens in an upgrade

1. **Backup**, always, whatever the preset says. No backup, no upgrade.
2. **What is newer**, asked by `owut` on the router. When it is missing it
   is installed, and that is said.
3. **The image**, built by OpenWrt's build server from the packages of the
   router (three tries when it is busy). It takes some minutes, and hours
   when many are before you: a bar shows how far its queue is and about
   how long it takes. Given up when nothing is heard for 10 minutes,
   when it is no step further in 45, or after 6 hours. A build keeps its
   place at the server and a finished image is kept there for a day or
   more: aborted and started again later, the same one is found.
4. **Tried out** without flashing:
   - `sysupgrade -T` takes it
   - every package without which the router could not be reached again is
     in it: WireGuard, PPPoE, a mobile modem, as its network settings use
     them, and its ssh server
   - on a PC: the settings to keep fit on `/boot`
   - files you put there that an upgrade does not keep are listed (a line
     in `/etc/sysupgrade.conf` keeps one)
5. **The image is kept** next to the backups, in `images/`, the newest two.
6. **Flashed** (`b` only), and waited for, `--reboot-wait` minutes (30).
7. **Looked at**: the new release really runs, and the network interfaces
   and WireGuard are up as before (three minutes to come up).

Whatever stops it before step 6 leaves the router as it was, and is shown
as a warning with the reason.

| It says | |
|---|---|
| takes the image only without its settings | network ports have other names in the new release: by hand, on site |
| its settings say they are another version than this model is | a backup of another router was restored on it, and its `compat_version` came along: every image is refused. Set it right with the two commands of the message |
| the flash layout or the boot loader changed | the steps on the page of the model on openwrt.org, once, by hand |
| does not have these packages | they are from another feed, or gone: remove them, or upgrade by hand |
| some packages would get an older version | the build server is behind: the next day |
| no image came from the build server | busy or behind: later |
| rebooted into the old release again | a router with two slots went back because the new one did not start |

**There is no automatic return** on most routers: they have one place for
the system. Before the first `b` on a model, have a way to it that does not
depend on it: reach it from its LAN side through a server at that site
(`via=`), not through a tunnel that ends on the router itself.

## The backup

One `system.tar.gz` a run, kept like that of every host. It has

- `overlay/upper/`: every file that was ever changed or installed there
- `tmp/autoupgrade-backup/config.tar.gz`: the settings, as `sysupgrade -r`
  takes them
- `tmp/autoupgrade-backup/packages`, `release`, `model`, `flash.layout`
- `tmp/autoupgrade-backup/flash/`: the small partitions that a factory
  writes for each single device (calibration of the radios, addresses, the
  environment of the boot loader). No image has them

It has the keys and passwords of the router in it.

**To go back**, on the router, with the image of before from `images/` (or
the Firmware Selector of OpenWrt) and `config.tar.gz` copied to `/tmp`:

```sh
sysupgrade -f /tmp/config.tar.gz /tmp/openwrt-25.12.5-....bin
```

Only the settings: `sysupgrade -r /tmp/config.tar.gz`, then a reboot. A
partition of `flash/` is only written back when it is damaged, by the page
of the model.

## The WireGuard watchdog

`w` in the overview, or `autoupgrade-deploy --set WG_WATCH=yes ap001`. It
takes root on the router, so not from the web or through the gate. What it
does with a tunnel that is stuck is in [wg-watch.md](wg-watch.md); the
restart is `ifup` of the interface here. It puts there, and lists each
time what it changed:

| | |
|---|---|
| `/usr/local/libexec/autoupgrade-wg-watch` | the watchdog |
| `/etc/autoupgrade/wg-watch` | its settings: `WG_WATCH_INTERFACES`, `WG_WATCH_STALE` and `WG_WATCH_ACTION`, given with `--set` |
| `/etc/crontabs/root` | a line that runs it every minute |
| `/etc/sysupgrade.conf` | lines that keep the two files over an upgrade, and the crontab where `sysupgrade` does not keep it anyway |

The overview and the details show how it goes with the next refresh. On
the router: `logread -e wg-watch`. A router sends no mail of its own.
`w` once more, or `--set WG_WATCH=no`, takes it all away again.

It helps a tunnel, not a router that hangs: that one runs no cron either.

## The web: looking at it and its backup, without root

The web page and every control center without root reach hosts through the
[gate](gate.md). A router gets a smaller one: a user whose keys look at it
and take its backup, and can do nothing else:

```sh
autoupgrade-deploy --gate ap001
```

(or `d` with the gate ticked). It ends with every file it changed on the
router, and with the text for `--activate` on the control center. From then
on the router is in that overview, with the live view of its load, memory,
network and disks, and its backup is taken there as that of any host
(by hand, and with `BACKUP_AUTO_DAYS` by itself). Upgrades stay with the
machine that has root. The user is that of
`--jump-setup`, so a router that is a jump host as well goes on forwarding
to the hosts behind it. The WireGuard peers are not shown there: reading
them takes root.

A backup takes root, which that user has not. On OpenWrt a program without
root asks one of root over `ubus`, and `rpcd` (it comes with LuCI) runs it.
Two files do that here:

| File on the router | What it is |
|---|---|
| `/usr/libexec/rpcd/autoupgrade` | what root does: take the backup, and nothing else. It is told nothing: no option, no path, no text |
| `/usr/share/acl.d/autoupgrade.json` | lets that one user ask for that one thing |

The backup goes to the gate through a pipe only root and that user can
open; no copy of it stays on the router. It has the keys and passwords of
the router in it, so with this they are on the machine the web runs on, in
its `BACKUP_DIR`, as those of the other hosts are.

`--gate` lists both files and has `rpcd` and `ubusd` read their files
again; neither is restarted. A router without `rpcd` is only looked at,
and says so. After an update to 0.9.154 or newer run `--gate` on each
router once more: until then the web says "its gate only looks at it".

`autoupgrade-deploy --jump-remove root@ADDRESS` takes all of it away.
