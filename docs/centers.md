# Several control centers

One control center per site, and one that shows and commands them all.
A backup then travels from a host to the control center next to it, not
over the line between the sites.

```
laptop or central web node
        |  ssh: a key tied to "--center-serve" on each center
   +----+-----------+
   |                |
center A  <---->  center B       each: its own hosts file, settings,
   |                |             builds, store; ACCESS=gate
hosts of A       hosts of B      a host knows its own center only
```

Nothing changes on the hosts. A host is reached by its own control
center and by no other; the others ask that center.

## What a center is

A control center as before: `autoupgrade-deploy` with its hosts file, its
`deploy.conf` with `ACCESS=gate`, its key for the [gate](gate.md), the
signed builds published to it. It works when no other control center is
there. Give it a name:

```
# deploy.conf of the center
ACCESS=gate
CENTER_NAME=B
```

Without `CENTER_NAME` it is the name of the machine up to its first dot.

## Letting another control center in

On the center, for each control center that may ask it:

```
autoupgrade-deploy --center-client-add 'central all ssh-ed25519 AAAA...'
autoupgrade-deploy --center-client-add 'A view,backup ssh-ed25519 AAAA...'
autoupgrade-deploy --center-clients
autoupgrade-deploy --center-client-remove A
```

The key is the public key of the control center that asks: its key for
the gate (`~/.config/autoupgrade/gate_key.pub` there), or the one
`CENTER_KEY` in its `deploy.conf` names. The clients are kept in
`~/.config/autoupgrade/center_clients` (`NAME RIGHTS KEY`), and their
keys in `~/.ssh/authorized_keys` of the user the center runs as, between
two lines of autoupgrade's. Each is there as

```
restrict,command="/usr/local/bin/autoupgrade-deploy --center-serve central" ssh-ed25519 AAAA...
```

so that key gets no shell, no terminal and no forwarding: whatever it
asks for, sshd starts `--center-serve`, and that compares the request
word for word with a short list. Your own key in that file is not
touched and keeps its shell.

| Right | What the client may ask |
|---|---|
| `view` | who the center is, its hosts, the output of a run, and of a host: its state (a refresh), its live measurements, its WireGuard peers |
| `backup` | a backup of a host, fetched through the center (the client keeps it); a backup run of the center |
| `act` | everything else a host's gate does (a signed build, a run, a reboot), and runs of the center: deploy, upgrade, release upgrade, settings |
| `all` | all of these |

`backup` and `act` come with `view`. `edit` and `store` are names kept
for what is to come (the hosts file and the settings of a center, and
the backups it keeps, from another control center).

## Reaching a center

On the control center that asks (the central one, or the neighbour that
takes the backups):

```
autoupgrade-deploy --center-add 'B cc@10.1.0.250'
autoupgrade-deploy --center-add 'C cc@c.example.net port=2222 via=jump.example.net backup=yes'
autoupgrade-deploy --centers
autoupgrade-deploy --center-remove C
```

They are kept in `~/.config/autoupgrade/centers.conf`:

```
# NAME [USER@]ADDRESS [port=N] [via=[USER@]JUMP[:PORT][,...]] [backup=yes]
B  cc@10.1.0.250
```

`USER` is the user the center runs as there. `via=` is ssh's `-J`: the
jump hosts have to let this key through themselves. The name of a
center has letters, digits, `_` and `-`, and is not the name of a host.

## Its hosts, here

A host of the center B is shown as `NAME@B`, in the group `[B]` (a host
with `group=edge` there in `[B.edge]`), under its dom0 as there. The
same name at two sites is two hosts: `www@A` and `www@B`, next to a
`www` of this control center's own file.

The centers are asked for their hosts whenever every host is asked again
(`R`, `--refresh`, the web by itself), and those of the hosts named
otherwise. A center that does not answer is said, and its hosts stay as
it last said them; each of them is unreachable until it answers again.

What happens where:

| | |
|---|---|
| refresh, details, live measurements, WireGuard peers, reboot, cancel a reboot, start the waiting guests, test notification | asked of the host through its center, which passes the request on to the host's gate with its own key and passes the answer back |
| deploy, run, upgrade, release upgrade, a setting (`--set`, the snapshot and the watchdog switches) | a run of the center: its signed build, its common settings, its log. This control center starts it there (`do`), shows its output as it comes and ends as it ended. When the connection is lost the run goes on there |
| configure (`e`), rename, the address, a shell, an uninstall, the first deploy with the gate | at the center itself, or as root from the laptop: said so here |

A run of hosts of several centers, or of those and own hosts, takes the
centers one after the other and then the own hosts. It fails when one of
them failed. Stopping it (Ctrl-C, abort in `v`) stops the runs it
started at the centers.

A center needs its own signed build for a deploy: `--publish` to it from
where builds are signed, as to any control center with `ACCESS=gate`.

While a backup of a host is passed on, the center starts no deploy and
no upgrade at that host ("another control center fetches its backup
now"), and a backup that is asked for while a deploy is at the host
waits for it. What was fetched by whom is noted at the center
(`fetched/NAME` in its state directory).

## What is not there yet

- The choice of where a backup is kept, and backups by schedule on a
  center without the web (the next step).
- The hosts file and the settings of a center edited from another
  control center, and the backups a center keeps browsed from there.
- A host that is in the laptop's own hosts file (for root) and comes
  from a center too is shown twice there.
