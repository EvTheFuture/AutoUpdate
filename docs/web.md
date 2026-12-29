# The web control center

`autoupgrade-web` shows the overview of `deploy.sh --center` as a web page,
for a phone and a computer: the tree of hosts with their state, the details
of a host, the runs with their logs as they grow, and the actions on one
host or on those picked. The page never loads again: it asks over `/api`
and listens to an event stream, so a change shows within a second or two.

It is a first step. What is there and what is not yet is said under
[Security](#security) and [Not yet](#not-yet).

## How it works

- A small daemon, Python 3 with its standard library alone (no packages),
  and three hand-written files for the page. Nothing is loaded from
  elsewhere.
- It shows what `deploy.sh --export` says, so the cells, colours and notes
  are those of the terminal. It asks again when the hosts file, the status
  cache or the settings changed, and every half minute.
- An action starts `deploy.sh --bg ...` with options from a fixed list. That
  is a background run as `u`, `b` and `d` start them in the terminal: `v`
  there shows the runs started in the page, and the page those of the
  terminal.
- It never builds an ssh command itself, and how the hosts are reached is
  what `ACCESS` in `deploy.conf` says: as root, or through
  [the gate](gate.md). The bar at the top says which.

## Starting it

On the machine that has the hosts file (the laptop to try it, the control
center later):

```
web/autoupgrade-web --add-user masa      # asks for a password, 10 characters or more
web/autoupgrade-web                      # http://127.0.0.1:8480/
```

After `tools/install-client.sh` the command is `autoupgrade-web`.

It binds to this machine only. From another one, through ssh:

```
ssh -L 8480:127.0.0.1:8480 you@controlcenter
```

and then `http://localhost:8480/` in the browser there.

| Option | |
|---|---|
| `--add-user NAME` | an account, or a new password for one |
| `--remove-user NAME` | that account away |
| `--users` | the accounts there are |
| `--port N` | the port (8480) |
| `--deploy PATH` | the `deploy.sh` to use (the one next to it) |
| `--verbose` | a line per request |

## As a service (OpenRC)

On Alpine, as yourself (not root), from the checkout:

```
tools/install-client.sh --service
autoupgrade-web --add-user masa
doas rc-update add autoupgrade-web default
doas rc-service autoupgrade-web start
```

`--service` installs `/etc/init.d/autoupgrade-web` and, when it is not
there yet, `/etc/conf.d/autoupgrade-web` with you as the user it runs
as. It runs under `supervise-daemon`, which starts it again when it
ends, and writes to `/var/log/autoupgrade-web.log`.

| In `/etc/conf.d/autoupgrade-web` | |
|---|---|
| `AUTOUPGRADE_WEB_USER` | the user it runs as: whose `~/.config/autoupgrade` has the hosts file, settings, keys and the accounts of the page. Root is refused |
| `AUTOUPGRADE_WEB_PORT` | the port on 127.0.0.1 (8480) |
| `AUTOUPGRADE_WEB_ACCESS` | `root` or `gate`; empty: what `ACCESS` in that user's `deploy.conf` says |
| `AUTOUPGRADE_WEB_OPTS` | more options (`--verbose`) |
| `AUTOUPGRADE_WEB_LOG` | where its output goes |

Before it starts it checks that the user is set, is not root and exists,
and that the page has an account, and says what is missing.

A service has no ssh agent: the key it reaches the hosts with must work
without one. The gate's key does (it has no passphrase); root keys that
live in an agent do not, so on the laptop a service is for the gate, or
start it by hand in a terminal where the agent is.

`tools/install-client.sh --uninstall` removes the service script and
leaves its settings; stop it first (`rc-service autoupgrade-web stop`,
`rc-update del autoupgrade-web`).

## A control center of its own, through the gate

The machine with the page does not need root on the hosts:

1. On it: `tools/install-client.sh`, `ACCESS=gate` in
   `~/.config/autoupgrade/deploy.conf`, and a key:
   `ssh-keygen -t ed25519 -N '' -f ~/.config/autoupgrade/gate_key`.
2. Where you deploy as root (the laptop): add that key (`S`, Keys of the
   gate, in the overview, or `--gate-key-add`), put the keys on the hosts,
   and `tools/deploy.sh --publish you@controlcenter` for a signed build
   (it adds the control center's key to the keys of the gate too).
3. On the control center: `autoupgrade-deploy --activate -` with the texts
   the deploy ended with, or a copy of the hosts file and the host keys
   from the laptop (`autoupgrade-deploy --host-keys | ssh auweb@vm
   autoupgrade-deploy --activate -`), then `autoupgrade-deploy --gate-test`.
4. `autoupgrade-web --add-user NAME`, then `autoupgrade-web`, or the
   service above (`tools/install-client.sh --service`).

## The page

- The hosts as a tree: a line runs down from a host to what runs on it. The
  shape of a host's mark says its state, not only its colour: a disc is
  fine, a ring wants a look, a diamond needs you, a dashed ring was never
  asked. It pulses while autoupgrade runs there.
- The OS column has the colours of the overview: green the newest
  release, blue supported with a newer one out, yellow its support ends
  within 90 days, red it ended (the mouse over it says which). The release
  data is fetched in the background by the export when it is older than a
  day (`EOL_CHECK=no` in deploy.conf leaves it; the web needs to reach
  endoflife.date for it).
- The chips above filter (need attention, problems, reboot waiting, older
  version), the field finds a host by name, system or note.
- A click on a host opens its details at the side, with the actions for it.
  The boxes pick several; the bar at the bottom acts on those picked.
- A right click on a host (a long press on a phone, `x` or the menu key
  with the keys) opens its menu, in the overview and on the dashboard: the
  system, the version, the last and the next run, the uptime, the backup
  and the notes of the host, then what can be done with it, each with its
  key: details, its line of the hosts file, the backups kept, pick it, and
  the actions its details offer, Reboot last. On a host that is one of
  several picked ones the actions are for all of them (Reboot never is).
  Arrows move in it, Enter takes an entry, Esc or a click elsewhere closes
  it. With Shift the right click is the browser's own menu. On a phone it
  comes up from the bottom.
- Runs lists the background runs by what they do ("Deploy kvm4", "Refresh
  all hosts"), a failed one with the last line of its log; one of them
  opens its log, which is followed while the run goes on. It is a
  history: a run that failed stays in it after the host is fine again.
- While a run goes on, each of its hosts shows a turning ring in place of
  its state and what it is doing first among its notes ("refreshing",
  "deploying"); the bar counts the runs going on, and a line says how
  each ended, with its log one press away when it failed.
- Hosts file (`E`) is the hosts file as a text to edit; a host's details
  have Edit its line of the hosts file (`e`): its address and every
  option (`port= wait= via= alt= alt-via= alt-wait= gate-user= on=
  group= tags= snap=`) as a field. Either is saved with the password again and
  only when it would do as a hosts file (`--hosts-put`, `--host-put`
  check every line as the terminal does, and the whole file is refused
  when someone else changed it meanwhile); the file before is kept as
  `hosts.conf.bak`, and the audit log has the line that was written. A
  host's name is changed in the file itself or with `--rename`. What a
  host is set to do (its `autoupgrade.conf`, `e` in the terminal) is not
  edited on the page.
- The version in the bar ("deploys ...") is what a deploy from the page
  installs and what "older version" is measured by: through the gate the
  signed build in use (Builds), as root this checkout. Deploy to the N
  with an older version, next to the filters (`D`), deploys it to every
  host that has an older one, as `D` in the terminal and `--outdated` do.
- A reboot that a run left waiting (a run with "reboot if needed" waits
  a while before it reboots) shows as a bar at the top with the time
  left, as the terminal asks about it: Cancel it (`--cancel-reboot`),
  Reboot now (`--reboot-now`, asked once more, with the password) or
  Wait, which only puts the bar away.
- Snapshots before a release upgrade: the Snap column says on, off or
  `-` (the host has not said yet; on is yellow when no host is known that
  holds its disks: a release upgrade asks the hosts that can hold guests
  again first, as does turning the snapshot on). The panel of a host has Snapshot: turn on or off (`z`,
  also for the picked hosts: off when all of them have it on, else on),
  and under Snapshots the setting, the latest ones with their time and
  the host they are on, and the command that goes back to one. Release
  upgrade (`U`) and Release upgrade, reboot if needed (`B`) are in the
  panel too, and the question before one says for each host whether a
  snapshot is taken first (green) or not (yellow, with why); the
  snapshot of a guest is taken first on the host that
  holds its disks, through that host's gate. That needs 0.9.28 on both
  hosts and as the signed build in use here.
- The [WireGuard watchdog](wg-watch.md): WireGuard watchdog: turn on or
  off in the panel of a host (`w`, also for the picked hosts). What it
  did shows in the notes of the host and under WireGuard watchdog in its
  panel, as of the last refresh.
- The hosts are asked without anybody pressing Refresh: all of them
  when the last time is older than `REFRESH_EVERY_MIN` (60), whether a
  page is open or not, and at once when a page is opened or comes back
  to the foreground and it is older than `REFRESH_ON_OPEN_MIN` (45).
  Both are settings of deploy.conf; 0 turns one off. Not while a run is
  going on. The bar says "asked 12m ago", and a host whose answer is
  older than three such intervals says so in its notes.
- The logs of a host: its panel shows the size of `/var/log` and how fast
  it grows. Logs are rotated, so an hour of growing says little: the
  rate is what they gained over the last week ("412 MB, +3 MB a day over
  the last 7 days"), from a point a day the control center keeps. Until
  a week of answers is there the panel says what they gain an hour now
  and when the week is known. The overview has a yellow note above
  `LOG_GROWTH_WARN_MB` (500) a day over the week and a red one when the
  file system the logs are on would be full within a week at that rate,
  or within a day at the rate of now.
- The logs of autoupgrade on a host: "Logs" in the menu of a host, `l`,
  or "Browse, copy and download" in its panel. The host is asked for
  every file of its log directory (`/var/log/autoupgrade`: the run logs,
  also of the nightly runs nobody started from here, and
  `xen-watch.txt`), the newest first, with time and size. One press opens
  a log: Copy puts it on the clipboard, Download saves it as
  `HOST-NAME`. Of a log over 2 MB the page shows and copies the end; the
  download has all of it. Only files of that directory can be read, by
  their name: the page sends a name, the daemon and the gate of the host
  each refuse anything that is not a plain name. Reading and downloading
  a log is in the audit log; it needs no password again, as it changes
  nothing. A host whose gate is older says "its gate has no logs yet"
  until a deploy reached it. Hosts of another control center are read
  through that center (it needs 0.9.126 and gives it to a client that
  may `view`).
- Live measurements. The details of a host have a part Live: CPU and
  memory as lines of the last five minutes that move on every
  `WATCH_STEP` seconds (2), the load, how full the disks are (with what
  is used and free of their size, from a host with 0.9.36), what goes in
  and out of each network interface as two lines of the last five minutes
  (by name; of many the four busiest, all of them on a click), and every
  WireGuard interface with whether it is up (from a host with 0.9.41).
  Where the WireGuard watchdog is on it also says how many of its peers
  answer, what the watchdog makes of it and the age of the newest
  handshake, with a small line of the last hour, and Show peers opens
  what `wg show` says of the interface: its public key and port, and of
  each peer its public key, endpoint, allowed IPs, latest handshake,
  transfer and keepalive (from a host with 0.9.57, `--wg-peers NAME` in
  the terminal). The watchdog writes that down at each look, once a
  minute, without the private and preshared keys; the page asks for it
  again every 30 s while it is open. Without the watchdog none of it is
  known, because `wg` needs root. Live view in the bar (`L`) puts CPU, memory and
  the fullest disk into the rows of the overview, for the first
  `WATCH_MAX` (8) hosts on screen, every `WATCH_STEP_ROWS` seconds (5);
  not on a phone, where the details have it. A host is measured only
  while a page shows it: the control center opens one stream to it
  (`deploy.sh --watch`), keeps the last hour in memory and nowhere else,
  and ends the stream half a minute after the last page stopped looking
  (or went to the background). On the host nothing runs as root for
  it: through the gate the request `watch` is served as the restricted
  user. The host needs 0.9.34 or newer; the part says so otherwise, and
  "no measurements for 40s" when a host went silent.
- The dashboard (Dashboard in the bar, `M`): a tile for each host you
  chose, with its state, CPU and memory as lines that go back up to an
  hour, the busiest network interface with what goes in and out, the
  fullest disk with what is used and free, and its notes. Choose hosts
  opens the list with a box per host; as many as you want, each has one
  connection open while the dashboard is shown (`WATCH_MAX` is for the
  rows of the live view only). They are measured every `WATCH_STEP_ROWS`
  seconds. A click on a name opens the details of the host at the side,
  with its actions. "Open it after logging in" makes it the first thing
  shown. The choice is kept per user in
  `~/.config/autoupgrade/web-dashboards.json`. The session rules are the
  same as everywhere: it ends after 30 minutes without use.
- Settings (in the bar, `S`): the settings of the control center that
  are numbers or choices, in groups: hosts at a time, time limits, when
  the overview refreshes itself, the steps and limits of the live
  measurements, how many backups and builds are kept. Each shows its
  limits and its default; an empty field is the default again. Saving
  asks for the password and is written to the audit log. `deploy.sh
  --conf-set` does the writing and decides what a setting takes. What
  names a file or a key, and how the hosts are reached (`ACCESS`,
  `BACKUP_DIR`, the `GATE_` and `SIGN_` settings), is shown and not
  changed from the web: that is done in the file or with `S` in the
  terminal.
- The panel of a Xen dom0 has its guests in the live part: in a sentence
  how many there are, how many processors they use together and how
  much of the memory is given and free; under it, folded, the three that
  use the most processor time and every one that is paused, shut down,
  crashed or dying. "all N" shows every guest and the dom0 itself: how
  busy its processors are (of its own virtual ones; the pointer says the
  percent of one processor), its memory, what it receives and sends over
  the network and reads from and writes to its disks.
  The numbers of the guests need root on the dom0, and the measurements
  have none: the dom0's `autoupgrade-xen` service, which is root anyway,
  writes what `xl list` says into `/run/autoupgrade-xen/guests` every
  5 s, and the measurements read that file. So this shows on a dom0
  where that service runs (guests with disks on a driver domain), with
  0.9.46 there. Network and disks of a guest are counted by the host
  that serves them, the dom0 or a driver domain, without root: the
  driver domains of the dom0 that are hosts here are measured along
  while its panel is open (not counted in `WATCH_MAX`), and the page
  says which driver domain is no host here.
  A dom0 on the dashboard has that sentence in its tile.
- A file system that is mounted read-only (the boot medium of a diskless
  Alpine, the root of a PiKVM) is shown with "read-only", without colour,
  and is never the fullest one of a row or a tile: it does not fill. The
  images that are full by their making (the modloop of a diskless Alpine,
  a snap, an ISO) are not shown at all, and the root in memory of a
  diskless host is. That needs 0.9.45 on the host.
- After an update of the control center, a page that is still open has
  the old files. The server names the version of the page's files; a page
  that finds another one loads itself anew right after the next login,
  and otherwise shows "updated: reload" in the bar (a click does it).
- The log of a run is shown as a terminal would show it: the progress
  board of a deploy changes in place instead of filling the log with a
  line per host and second.
- A host that was told to reboot now (Reboot now, or Reboot) says
  "rebooting..." in its notes and in the bar at the top, with the seconds
  since. The control center asks it again every 10 s (`--reboots-check`)
  and says when it is back: it answered with another boot time, and its
  row is the new one. One that is not back after 15 min is no longer
  asked and shows the state it has.
- Builds (`g`) lists the signed builds here (version, when signed,
  size) and which one is in use: the one a deploy from the page
  installs. Use makes another one that; Delete removes a build and its
  signature (when it was the one in use, the newest that is left takes
  its place). Upload a build takes a new one: choose the build and its
  signature as they lie in `~/.local/share/autoupgrade/builds` where
  the signing key is (both files at once, `autoupgrade-....tar` and its
  `.tar.sig`), or the one `.aubuild` file that `Y` in the overview of
  the terminal (`autoupgrade-deploy --bundle`) writes, or paste that
  text. The control center takes a build only when its signature
  verifies against the key builds are signed with (`SIGN_PUBKEY` in its
  `deploy.conf`, which `--publish` sets when it is not there, or the
  `.pub` next to `SIGN_KEY`), before anything in it is read, and only
  when it is no older than the one in use. So an upload needs no
  password again; Use and Delete do, and all of it is in the audit log.
  Each host checks the signature again when the build is deployed. In the terminal: `--build-list`, `--build-use
  NAME`, `--build-drop NAME`, `--build-take FILE` (a `.tar` with its
  `.sig` next to it, or a `.aubuild`).
- Host keys asks every host for its ssh host key at once
  (`--host-key-check`): which are known here, not known yet, changed, or
  could not be asked and why. The keys not known yet are picked; Trust the
  picked keys takes them (password again), each host asked once more and
  only the key with the same fingerprint taken. A changed key is never
  taken from the page (see [gate.md](gate.md#host-keys)). Below it, Add
  hosts and keys by their texts takes the `au-host` texts of a deploy with
  the gate or of `--host-keys`, and the `au-key` text that
  `--host-key-scan` ends with (the key of a machine that is no host, a
  router say), pasted whole (`--activate -`).
- A host's details have Check host key, the same for that host alone.
- The box in the head of the table picks every host shown (with the
  filter, the search and the folds), or none of them when all are; on a
  phone the button under the search does it.
- `?` shows the keyboard shortcuts: arrows to move, Enter for the details,
  `x` for the menu of the host, Space to pick, `m` to pick it with
  everything under it, `a` all shown, `1` to `5` the filters, `/` to
  search, `r` `d` `u` `b` `p` `C` `W` `O` for the actions as in the
  overview of the
  terminal (on the picked hosts, else the one with the focus), `k` host
  keys, `v` runs, `L` the live view, `M` the dashboard, `S` the settings.
- On a phone every host is a card.

| Action | What is started | Asks for the password |
|---|---|---|
| Refresh | `--refresh` | no |
| Deploy | a deploy | yes |
| Run now | `--run` | yes |
| Run, reboot if needed | `--run=reboot-if-needed` | yes |
| Reboot (one host) | `--reboot` | yes |
| Reboot, forced (one host): what would stop the reboot on the host only warns; the question says so | `--reboot=force` | yes |
| Cancel reboot | `--cancel-reboot` | no |
| Start waiting guests | `--start-waiting` | yes |
| Start guest (a guest that does not run) | `--guest-start` | yes |
| Back up (settings; of a diskless host the whole boot medium too) | `--backup` | no |
| Add hosts by their texts | `--activate -` | yes |
| Trust host keys | `--host-key-trust` | yes |
| Reboot now (a reboot that waits) | `--reboot-now` | yes |
| Upload a build | `--build-take` | yes |
| Use or delete a build | `--build-use`, `--build-drop` | yes |
| Save the hosts file | `--hosts-put` | yes |
| Save a host's line | `--host-put` | yes |
| Release upgrade | `--run=release-upgrade` | yes |
| Release upgrade, reboot if needed | `--run=release-upgrade,reboot-if-needed` | yes |
| Snapshot: turn on or off | `--set SNAPSHOT=release`, `--set SNAPSHOT=no` | yes |
| WireGuard watchdog: turn on or off | `--set WG_WATCH=yes`, `--set WG_WATCH=no` | yes |

What changes a host is asked about first, with the hosts named, and wants
the password again; for two minutes after it was given it is not asked
again. Through the gate, what the gate cannot do (`--configure`,
`--restore`) ends with what `deploy.sh` says in the log of the run.

The tags of the hosts file (`tags=kvm,prod` on a host's line) are above the
list as `@kvm`, `@prod`: one shows only the hosts with it, in their groups,
and a second press all of them again. What was picked is let go then.

In the list of hosts a group has a box: it picks every host of the
group, folded or not, or none when all are picked. A host with others
under it, a dom0 with its guests, has "all 5" next to its name: it picks
the host and all of those, or none when all are picked. The same is `m`
(as in the terminal) and a line in the menu of the host. The guests of a dom0
that are not in the hosts file are one line under it ("5 guests not in
the hosts file"), folded until it is opened; the page remembers which
are open.

A guest that is not in the hosts file has "Ignore": it is not shown any
more (the line under its dom0 then says "Show 2 ignored", which shows
the ignored ones of every dom0, struck through, with "Show again").
The list is the file `guests-ignored` next to the hosts file, the same
for the web and the terminal (there: `I` on the guest, `H` shows the
ignored ones; `deploy.sh --ignore guest:HOST:NAME`, `--unignore`).

Backups work through the gate (0.9.50 on the hosts, for an OpenWrt router
`--gate` of 0.9.154, [openwrt.md](openwrt.md)) and are kept on the
machine the web runs on, in its `BACKUP_DIR`, readable by the user of
the daemon only.

A backup the web starts (and the one of `BACKUP_AUTO_DAYS`) goes into the
queue of backups that the overview of the control center uses too: one
run takes it in the background, so a backup started here while another
goes on waits for its turn, and a host that waits already gets the new
request instead of a second one. The run shows as "Back up (the queue)"
with the host it backs up and how many wait; a host that waits shows
"backup queued". Its bars show each file with its speed, the time it
still takes and which file of the host it is, and above them all of the
run: percent, speed and time left.

"Back up" (`p`) first asks the chosen hosts what is on their boot
devices and which paths their `BACKUP_EXTRA` names; nothing is
fetched. Then a dialog shows every part: the system of each host (`/etc`
and the package lists, or the apkovl), the boot medium and each LVM
volume of the boot device of a diskless one, each path of `BACKUP_EXTRA`
of any host (the system and the paths by default taken at every backup
and sent only when they changed; a path that is not there is shown with
that): a tick,
its size, the days its backup may get old, and what this backup does
with it ("taken: no backup yet", "taken: backup 9 days old", "skipped:
backup 2 days old", "left out"). A volume that cannot be taken is
shown all the same, without a box, with the reason ("no partclone on
the host (apk add partclone)", "swap"); the web goes through the gate
and does not install it. Under the list comes what
each host said is in no backup (volume groups on other disks, say).
Ticks and days start from the preset
of the host and can be changed for this backup; 0 days takes a part
now. "All" and "None" tick everything or nothing. With "Remember this"
ticked they become the preset of the hosts shown, an unticked part as
never taken by itself. The row of the system of a host also has the runs
it keeps (3 by default, `BACKUP_KEEP`): the oldest go past them.
"Start the backup" takes what is ticked and old enough.

While a run fetches a boot medium or a volume, its panel has a bar for
every host: percent, how much came and of how much.

The web takes a backup by itself when `BACKUP_AUTO_DAYS` is not 0 (in
Settings, "Backups and builds"): every so many days, in the hour
`BACKUP_AUTO_HOUR` on the clock of its machine, of every host what is
due by its preset. The audit log has it with the user `schedule`.

The panel of a host has "Backups kept: Browse and download":

- its runs, the newest first, each a whole backup of the host, with how
  many it keeps; under each its parts as its `MANIFEST` has them: what
  was done with each (new, unchanged, not due, left out, failed), the
  run its copy is from, its size; and what is in no backup;
- "Files" shows the names of the files in a part that is a tar (the
  system, a path, the `medium.tar` of a boot medium; names, nothing of
  their contents);
- "Download all (tar)" sends a run as one tar, "Download" a part as the
  file it is, a boot medium as one tar of its directory (`medium.tar`,
  `restore-usb.sh`, `README.txt`, `meta/`).

Before the first download of a session the password is asked for again;
after that the session downloads without asking. Every download is in
the audit log with the user, the address and what was taken. The daemon
sends only what it found itself in the directory of that host: files
and directories with the names the control center gives them, never a
path from the request, never a link.

## Security

What is there:

- It listens on 127.0.0.1 (or ::1) only and refuses another address.
- Accounts are made on the machine, not in the page. Passwords are kept as
  scrypt hashes in `~/.config/autoupgrade/web-users`, a file for its owner
  alone.
- After five failed logins in a row for a name or an address, none for
  five minutes, then longer each time.
- A session is a random token in a cookie the page's scripts cannot read
  (`HttpOnly`, `SameSite=Strict`); it ends after 30 minutes without use and
  after 12 hours at the latest.
- A changing request must come from the page itself: the right `Origin`,
  `Sec-Fetch-Site`, a token of the session, JSON only. Every request must
  name the daemon as `localhost` or its address (no other name that
  resolves to this machine).
- The page allows itself nothing from elsewhere and no inline script or
  style (`Content-Security-Policy`), and puts what hosts say into the page
  as text.
- Actions are names of a fixed list and hosts must be in the overview;
  `deploy.sh` is started without a shell.
- `~/.local/state/autoupgrade/web-audit.log` has a line for every login,
  failed login, logout and action: who, from where, what, on which hosts,
  and every host key trusted and host text taken.
- No host key is accepted by itself: one is trusted by its fingerprint,
  with the password, never one that replaces a known key.
- The live measurements: a page names the hosts it shows, which must be
  in the overview; of what a host sends, only known names with a number
  are passed on, no more than two lines a second, and at most `WATCH_MAX`
  hosts are measured at once. Looking on is no use of a session: a page
  that is left open is logged out as without.

## Not yet

- TLS with client certificates and the addresses a device may come from,
  which is what it takes to listen on another address than this machine.
- Passkeys (WebAuthn) next to the password.
- The daemon as two processes, so that the part that talks HTTP has no
  access to the ssh key.
- Configuring a host and the hosts file; restoring a backup. (The
  settings of the control center and release upgrades are there.)
- A service for systemd (Debian); OpenRC has one.
