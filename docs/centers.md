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
| `view` | who the center is, its hosts, the output of a run, and of a host: its state (a refresh), its live measurements, its WireGuard peers, the files of its autoupgrade log directory |
| `backup` | a backup of a host, fetched through the center (the client keeps it); a backup run of the center |
| `act` | everything else a host's gate does (a signed build, a run, a reboot), and runs of the center: deploy, upgrade, release upgrade, settings |
| `all` | all of these |

| `edit` | the hosts file and the settings of the center read and changed, hosts activated there, a signed build given to it |
| `store` | the list of the backups the center keeps of a host |

`backup` and `act` come with `view`; `all` has `edit` and `store` too.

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
with `group=edge` there in `[edge]` inside it), under its dom0 as there. The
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

## The center's own files, from here

With the right `edit` (it is part of `all`):

```
autoupgrade-deploy --center-ask B hosts-get              # its hosts file, with a checksum first
autoupgrade-deploy --center-ask B hosts-put SUM <FILE    # the whole file back (SUM from hosts-get, or -)
autoupgrade-deploy --center-ask B host-put www <LINE     # the address and options of one host
autoupgrade-deploy --center-ask B conf-list              # its settings
autoupgrade-deploy --center-ask B conf-set JOBS=4
autoupgrade-deploy --center-ask B activate <TEXTS        # the texts a first deploy printed
autoupgrade-deploy --center-publish B                    # the signed build in use here; or: all
autoupgrade-deploy --center-ask B backups www            # with store: what it keeps of a host
```

In the overview, `S` (settings) has "Hosts file of center B" for each
center: the file is fetched, opened in the editor, and sent back when it
was changed. The center checks it as it checks its own (a file that does
not hold is not saved and says why; what you wrote is kept here), keeps
the file before as `.bak`, and refuses it when somebody changed the file
there meanwhile.

These are the same doors the web page has for its own control center:
the settings are numbers within their limits and choices among words;
`ACCESS`, `BACKUP_DIR` and the `GATE_` and `SIGN_` settings are not
changed this way. A build is taken only when its signature verifies
against the signing key the center has, and no older one than it has.

## Where a backup is kept

A backup is kept by the control center that takes it, in its own store,
with its own presets. As a rule that is:

- here, for the hosts of this control center's own file, and for the
  hosts of a center that has `backup=yes` in `centers.conf` here (they
  are fetched through that center and kept under `_center_NAME/` in
  `BACKUP_DIR`);
- else at the first center that says it takes the backups of the host's
  center (it has `backup=yes` for it);
- else at the host's own center.

For two sites A and B that back each other up: `B ... backup=yes` in the
`centers.conf` of A, and `A ... backup=yes` in that of B, with the right
`backup` for each at the other. The central control center has both
without `backup=yes`; it takes none of their backups itself.

`p` in the overview asks, for the hosts of each center among those
chosen, where the backup is kept this time: here, at their own center,
or at a center that takes their backups; Enter is as usual. `P` (every
host) takes each as usual without asking. On the command line:

```
autoupgrade-deploy --backup www@B               # as a rule
autoupgrade-deploy --backup --at B www@B        # at its own center, this time
autoupgrade-deploy --backup --at here www@B     # fetched here
autoupgrade-deploy --backup                     # every host whose backups are kept here
```

A backup kept at another control center is a run of that one: it takes
what is due by its presets, and this control center shows its output and
its progress (`v`). What to take part by part (the dialog of `p`,
`--only=`) is said where the backup is kept.

When center A cannot take the backups of B's hosts (A is down, the line
is), `p` on them from the central control center with "at B", or `p` on
B itself, keeps them at B meanwhile. Nothing takes over by itself.

The center of a host shows a backup another control center fetched of it
like one of its own: the BACKUP column counts from when it was fetched,
the details say `kept at A`, and the warning for an old backup
(`BACKUP_WARN_DAYS`) comes when nobody fetched one for that long. So a
control center that stopped taking backups is seen at the hosts' own
center and at the central one.

### By schedule

The web page takes backups by itself (`BACKUP_AUTO_DAYS`,
`BACKUP_AUTO_HOUR`). A center without the web page does the same from
cron, every hour:

```
7 * * * *  /usr/local/bin/autoupgrade-deploy --backup-due
```

In the hour `BACKUP_AUTO_HOUR`, when the last time is `BACKUP_AUTO_DAYS`
days ago, it queues every host whose backups are kept there, each for
what is due by its preset. Both keep the time in the same file, so a
machine with the web page and the cron line takes one, not two.

## What is not there yet

- The backups a center keeps browsed and downloaded from another
  control center (the list is there: `--center-ask B backups NAME`).
- The program of a center itself updated from another control center
  (`install-client.sh` there does it).
- In the web page: the choice of where a backup is kept (it goes as a
  rule there), and the hosts file of a center.
- A host that is in the laptop's own hosts file (for root) and comes
  from a center too is shown twice there.
- Nothing of it has run between real machines yet: it is tried against
  stand-ins for ssh and for the gate of a host.
