# WireGuard watchdog

A WireGuard tunnel behind a router whose NAT hands out source ports from
a pool can get stuck: the mapping is gone, or belongs to someone else, and
every handshake goes nowhere until this side sends from another port.
Taking the interface down and up helps, because it comes back with a new
source port. The watchdog does that for you, on the host itself, so it
also works while the control center cannot reach the host.

It is its own small script, not part of the upgrade run. autoupgrade only
installs it (with the deploy), configures it (with the host's settings)
and shows what it did (in the overview).

## Turning it on

- In the overview: `w` on the row's host or the marked ones, or the menu
  (Enter). In the web page: WireGuard watchdog: turn on, in the panel of a
  host, or `w`.
- By hand: `autoupgrade-deploy --set WG_WATCH=yes NAME...`

All of these are a deploy that sets `WG_WATCH`; the watchdog is installed
with it and looks at the tunnels every minute from then on. `WG_WATCH=no`
takes it away again, and so does removing autoupgrade.

It runs on Alpine (also diskless), Debian and PiKVM, and on
[OpenWrt routers](openwrt.md#the-wireguard-watchdog). On PiKVM it needs no
writable file system between deploys: what it remembers is in `/run`.

## Stuck or only quiet

WireGuard shakes hands only when it has something to send, so an old
handshake alone says nothing: a tunnel nobody uses looks the same. A peer
counts as stuck when its last handshake is older than `WG_WATCH_STALE`
(180 s; a tunnel in use shakes hands every two minutes) and one of these
holds:

- **It has a keepalive** (`PersistentKeepalive`). Then there is always
  something to send, and an old handshake means the handshakes fail.
- **This side sent to it since the last look and got nothing back.** The
  counters of `wg show` say so: sent grew, received did not.

A quiet tunnel without a keepalive is left alone. A peer without an
endpoint is never looked at, since only the other side can start that
tunnel.

A tunnel that must come back on its own should have a keepalive: without
one the watchdog only notices once something tries to use it. So it
reports every peer that has an endpoint and no keepalive: a yellow note in
the overview and the web page ("1 peer(s) without a keepalive"), the
details of the host, and a line in syslog once a day. The keepalive that
counts is the one set on this host (`PersistentKeepalive` of the peer in
its own configuration), not the one the other side has.

## What it does

An interface is only helped when **none** of its peers has a fresh
handshake. A new source port or a restart cuts off every peer, also the
ones that work, so with one stuck peer among working ones the watchdog
only says so (the note "a peer without a handshake, the others work").

For a stuck interface, a step each minute:

1. **A new source port:** `wg set IF listen-port 0`. The tunnel keeps its
   keys and addresses; only the socket is opened again.
2. **Down and up** by what manages the interface, the first that fits:
   `ifup` (OpenWrt), the `wg-quick@IF` service (systemd), the `wg-quick.IF` service
   (OpenRC), ifupdown (`ifdown`, `ifup`), NetworkManager, or `wg-quick`
   itself with `/etc/wireguard/IF.conf`.
3. Still stuck: it says once that it could not bring the tunnel back
   (a notification, see below), and tries again after 5, 10, 20, 40 and
   then every 60 minutes.

When the handshake comes, it says "IF is back after ..." and starts over.

**An interface with a port in its settings** (`ListenPort`) gets that port
back at the next look, a minute later, when the new one did not help. So
it can never stay on a port nobody knows.

**A server is left alone.** When the settings of an interface have a port
and none of its peers has an `Endpoint` there, only the others can start
those tunnels. No client connected is no fault then: nothing is done or
reported, and no keepalive is asked for on this side. The settings are
read from `/etc/wireguard/IF.conf`, systemd-networkd, NetworkManager or
uci (OpenWrt); an interface that has them elsewhere is treated as a
client.

`WG_WATCH_ACTION` picks the steps: `both` (the default), `rebind` (only
the new port) or `restart` (only down and up). Use `restart` for an
interface that the other side reaches through a port forward and that has
an `Endpoint` too: the new port of step 1 is there for a minute, and stays
as long as the tunnel works with it.

## Settings

In the host's `autoupgrade.conf`, applied by the next deploy:

| Setting | Default | |
|---|---|---|
| `WG_WATCH` | `no` | `yes` installs the watchdog, `no` takes it away |
| `WG_WATCH_INTERFACES` | empty | the interfaces to watch, separated by spaces; empty for every WireGuard interface. One left out is neither helped nor reported (a tunnel that only works at the office, say); what the watchdog kept of it is removed at its next look |
| `WG_WATCH_STALE` | `180` | seconds without a handshake before a peer can count as stuck; not below 150 |
| `WG_WATCH_ACTION` | `both` | `both`, `rebind` or `restart`, see above |
| `WG_WATCH_NOTIFY` | `failed` | `failed`: a notification when it could not bring a tunnel back; `always`: also every time it did; `no`: never |

Notifications go through the channels of the reports (`MAIL_TO`,
`WEBHOOK_URL`) as a warning with the status `EVENT`, sent by
`autoupgrade --event`.

## Seeing what it did

- **The overview and the web page**, after a refresh: a red note for a
  tunnel it could not bring back, a yellow one while it is at it or when
  one peer among working ones has no handshake, and for a day "wg0
  brought back 3 time(s), last 2h ago".
- **The details** (`i`, the panel in the web page): WG watchdog, with
  every interface it has looked at and how often it brought it back since
  the boot.
- **The live view** of the web page: Show peers under each interface,
  with what `wg show` says of it and its peers.
- **On the host:** syslog, tagged `wg-watch`, has every step. The state is
  in `/run/autoupgrade-wg-watch/IF.state`; `IF.show` is what `wg show`
  said at the last look, without the private and preshared keys, readable
  without root for the live view.

## What is installed

| | |
|---|---|
| `/usr/local/libexec/autoupgrade-wg-watch` | the watchdog (`extras/wg-watch/wg-watch`) |
| `/etc/autoupgrade/wg-watch` | its settings, written from the `WG_WATCH_...` ones |
| `autoupgrade-wg-watch.timer` and `.service` | with systemd (Debian, PiKVM): every minute |
| a line in root's crontab | without systemd (Alpine): every minute; crond is started and added to the default runlevel |

`tools/wg-watch-setup.sh` does this at every deploy and prints a
"WireGuard watchdog" part when something changed or is on.

## Limits

- It cannot help when the other side is down, or when the router in
  between drops everything. It then backs off and says so.
- On an OpenWrt router there are no notifications: the overview shows it.
- systemd-networkd interfaces get only the new source port: there is no
  restart for them here.
