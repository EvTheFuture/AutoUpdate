# Installation

autoupgrade is one POSIX shell script. It is not a daemon: the system's
scheduler starts it once a day, it does its work and exits. Nothing stays in
memory between runs, a hung or crashed run cannot affect the next one, and
systemd timers and cron already handle missed runs, random delays and
logging.

## Requirements

| Platform | Needs | Optional |
|---|---|---|
| Alpine (installed or diskless) | busybox, apk, OpenRC, curl | dig/drill (else busybox nslookup), sha256sum (busybox), update-kernel and mkinitfs (diskless kernel sets) |
| Debian | apt, dpkg, systemd, curl | needrestart, dnsutils |
| Ubuntu | as Debian; do-release-upgrade (ubuntu-release-upgrader-core) for a release upgrade | needrestart, dnsutils |
| Proxmox VE | as Debian, proxmox-boot-tool | |
| PiKVM | pacman, systemd, curl, the `rw`/`ro` commands | |

curl is only needed for email and webhooks. The script refuses Raspberry Pi
OS and other Debian derivatives.

Ubuntu is upgraded as Debian is, with apt (phased updates are left to
apt: a package held back by its phase comes when apt lets it). What
differs:

- A release upgrade (`--release-upgrade`, `U` in the overview) is done
  by `do-release-upgrade -f DistUpgradeViewNonInteractive`, the tool
  Ubuntu supports for it: it switches the sources, disables third-party
  ones and keeps changed config files. Where it goes is what
  `/etc/update-manager/release-upgrades` says (`Prompt=lts` by default:
  from one LTS to the next, once its first point release is out;
  `Prompt=never`: none). autoupgrade does the rest as on Debian: the
  updates of the current release first, the snapshot (`SNAPSHOT=release`),
  the fallback kernel, the hooks, the reboot. A release upgrade that
  ended without error but left the system on its old release counts as
  failed. Its own log is `/var/log/dist-upgrade/main.log`.
- `--check` says when unattended-upgrades is on (it is by default): it
  upgrades too, and the two wait for each other on the apt lock.
- Snaps are not touched: snapd refreshes them by itself.
- In the overview the OS of an Ubuntu host is green on the newest LTS
  release until the next LTS is out, whatever interim releases come
  after it (endoflife.date says which are LTS); on an interim release it
  is green while that is the newest release.

## Deploy from your workstation

`tools/deploy.sh` builds once, then installs and configures one or more
hosts over ssh:

```sh
tools/deploy.sh root@10.0.0.5
tools/deploy.sh --check --no-schedule root@10.0.0.5 root@pikvm.lan
make deploy HOST="root@10.0.0.5" ARGS="--check"
```

| Option | Effect |
|---|---|
| `--schedule-time HH:MM` | daily run at this time, default 03:15; keep it inside `REBOOT_WINDOW` |
| `--no-schedule` | no daily timer / cron entry, an existing one is removed (good while testing) |
| `--check` | show the whole `autoupgrade --check` report afterwards |
| `--no-check` | no check after the install |
| `--no-lbu-commit` | diskless Alpine: leave the changes uncommitted |
| `--uninstall` | remove autoupgrade from the host |
| `-p`, `--port N` | ssh port |
| `--config FILE` | install FILE as `/etc/autoupgrade/autoupgrade.conf` |
| `--set KEY=VALUE` | set one key in `autoupgrade.conf`, repeatable |
| `--secrets FILE` | install FILE as `/etc/autoupgrade/secrets` |
| `--secret KEY=VALUE` | set one key in the secrets file, repeatable |
| `--ask-secret KEY` | prompt for a secret without echo, repeatable |

Configuration is applied in that order: whole files first, then single keys.

After every install `autoupgrade --check` runs on the host. Only its
failures and warnings are shown, under their section, with the result
line; a run over several hosts lists the hosts with problems again at the
end. `--check` shows the whole report instead.
A key that already exists is replaced in place (its comment stays), a
missing one is appended; unknown keys are refused before anything is sent.
Afterwards both files are owned by root, `autoupgrade.conf` gets mode 600
(it can hold `WEBHOOK_URL`) and `secrets` 600, the syntax is checked and autoupgrade loads the
configuration once; on any error the previous files are put back. Without
configuration options an existing configuration is not touched.

```sh
tools/deploy.sh --no-schedule --check \
    --set MAIL_TO="you@example.com" \
    --set MAIL_FROM="autoupgrade@host.example.com" \
    --set SMTP_URL="smtps://smtp.gmail.com:465" \
    --set SMTP_USER="you@gmail.com" \
    --ask-secret SMTP_PASSWORD \
    root@10.0.0.5
```

Values travel inside the tar stream, never on a command line on the host.
`--secret KEY=VALUE` leaves the value in your shell history and the local
process list; prefer `--ask-secret` or a file. Spaces are removed from
`SMTP_PASSWORD` however it is entered, so a Gmail app password can be
pasted as shown (`abcd efgh ijkl mnop`); autoupgrade drops them too when
it reads the secrets file.

### Installing deploy.sh on your workstation

```sh
tools/install-client.sh        # or: make install-client [PREFIX=...]
```

run as yourself from the checkout, builds autoupgrade and installs
`deploy.sh` with all it sends to the hosts in `/usr/local/share/autoupgrade`
and the command `autoupgrade-deploy` in `/usr/local/bin` (with its bash
completion), using `sudo` for `/usr/local` when needed. `autoupgrade-deploy`
takes the same options as `tools/deploy.sh`; it does not build, it deploys
the version it was installed with, so install again after `git pull`. It
offers to copy the checkout's `hosts/` to `~/.config/autoupgrade` and
`~/.local/state/autoupgrade` (`--migrate` without asking, `--from DIR` from
another directory); files already there are kept, and from then on the
checkout uses them too. `--prefix DIR` installs elsewhere, `--uninstall`
removes it again and leaves your files.

### Program settings

`~/.config/autoupgrade/deploy.conf` (`DEPLOY_CONF` moves it) holds the
defaults of the options that are about the deploy itself; the options
still win:

```sh
JOBS=8           # hosts at a time (-j)
TIMEOUT=1200     # seconds a host may take (--timeout; unset: 900 for a
                 # deploy, 3600 with --run, 30 for --refresh)
REBOOT_WAIT=30   # minutes "wait" waits for a host after its reboot
BACKUP_DIR=~/.local/share/autoupgrade/backups   # where --backup keeps them
BACKUP_KEEP=3    # runs (whole backups) kept per host, when its preset does not say
BACKUP_STALL=900 # a boot medium, volume or path is given up when nothing came for this long
CENTER_NAME=B    # the name of this control center for the others (centers.md)
BACKUP_VOLUME_DAYS=7   # a backup that was not told which volumes takes one
                       # again after this many days (0: every time)
BACKUP_SNAPSHOT_MB=1024   # room for the LVM snapshot a volume is read from
BACKUP_AUTO_DAYS=0     # the web control center takes a backup by itself
                       # every so many days (0: never), what is due by the
                       # presets
BACKUP_AUTO_HOUR=3     # in this hour of the day, on its machine's clock
BACKUP_WARN_DAYS=7   # the overview shows an older backup yellow (0: never)
BUILDS_KEEP=5    # signed builds kept; the oldest go when a new one is signed or taken (0: all)
ACCESS=root      # gate: reach the hosts as a restricted user, see gate.md
RUN_NEAR_MIN=30  # a guest's daily run this near its dom0's is yellow (0: never)
EOL_CHECK=yes    # no: the overview does not fetch the release support data
LOG_GROWTH_WARN_MB=500   # logs that gained more a day over the last week are noted in the overview (0: never)
REFRESH_EVERY_MIN=60     # the web page asks all hosts by itself this often (0: never)
REFRESH_ON_OPEN_MIN=45   # and when the page is opened on answers older than this (0: never)
WATCH_STEP=2             # seconds between two live measurements of the host a page has open (1 to 60)
WATCH_STEP_ROWS=5        # the same for the rows of the page's live view
WATCH_MAX=8              # hosts measured at once at most
```

`S` in the overview edits them, and opens the hosts file and the common
settings in your editor.

### Common settings for every host

`~/.config/autoupgrade/defaults.conf` (`DEPLOY_DEFAULTS` moves it) holds
settings you want on every host, as lines of `autoupgrade.conf`;
`SMTP_PASSWORD` goes there too and into each host's secrets file (keep the
file `chmod 600`):

```sh
MAIL_TO="ops@example.org"
MAIL_FROM="<host>@valitron.net"
SMTP_USER="autoupgrade@valitron.net"
REBOOT_WINDOW="03:00-05:00"
SCHEDULE="off"             # the daily run of a new install: HH:MM or off
```

Tags are filled in per host: `<host>` the name in the hosts file without
its domain (`fw-st101` for `fw-st101.valitron.net`; for a host given on
the command line its address without the user, an IP address whole),
`<fqdn>` that name in full, `<address>` the address without the user,
`<hostname>` the host's own host name. A new install (a host without `autoupgrade.conf`) gets them all;
`--set` and `--secret` still win. `SCHEDULE` is not a setting of
autoupgrade but the daily run deploy installs: `HH:MM` or `off`, for a new
install only (`--schedule-time` and `--no-schedule` win; a host that has
autoupgrade keeps its schedule). On a host that has a configuration they
are not sent by a plain deploy: `--configure` shows them as changes for
every setting the host leaves empty (or all of them on a host without a
configuration), to look at before applying. `--no-defaults` leaves them
out; an unknown key stops the deploy.

### Hosts file, jump hosts and updating all of them

`~/.config/autoupgrade/hosts.conf` (`XDG_CONFIG_HOME` and `DEPLOY_HOSTS`
move it) names the hosts, one per line:

```
# NAME     [USER@]ADDRESS     [port=N] [wait=S] [via=[USER@]JUMP[:PORT]]
#                             [alt=[USER@]ADDRESS] [alt-via=[USER@]JUMP[:PORT]] [alt-wait=S]
#                             [group=GROUP[/GROUP...]] [on=NAME|-] [tags=TAG[,TAG...]]
#                             [snap=NAME:DATASET[,DATASET]]
gurkhost   root@gurkhost
dabomb     root@192.168.139.20 group=home
minibomb   root@192.168.139.21 port=2222
vpn-home   root@10.99.0.1     via=root@192.168.132.253  alt=10.8.0.5
vpn-cabin  root@10.99.0.1     via=root@192.168.140.1:2222  alt-via=root@relay.example.org group=cabin
ddns       root@192.168.30.30 wait=1 alt-via=root@10.99.90.21
wg-1-th    root@192.168.31.20 wait=1 alt=10.99.91.101 alt-wait=2 alt=192.168.31.20 alt-via=root@10.99.90.9 on=minibomb
```

The caches (`status.cache`, `routes.cache`, `center.open`) and the
deployment log are in `~/.local/state/autoupgrade` (`XDG_STATE_HOME`). A
checkout that has a `hosts/` directory (git ignores it) keeps all of them
there instead, as long as there is no `~/.config/autoupgrade/hosts.conf`;
the client install above copies `hosts/` over.

`tools/deploy.sh --tidy-hosts` (or "Tidy the hosts file" under `S` in
`--center`) lays the file out in columns, each host with the hosts `on=` it
right after it, a blank line around such a block, the way there (`port=`
`wait=` `via=` `alt=` `alt-via=` `alt-wait=`) before where it is shown (`group=` `on=` `tags=`).
Comment lines go along with the host below them; `hosts.conf.bak` keeps the
file as it was, and nothing is written unless the tidy file says the same.
`--center` tidies it after a change of its own (adding, renaming, a new
address).

`group=` and `on=` only change where `--center` and `--status` show a
host: `group=` puts a host into a group, `on=NAME` under
another host. Groups go inside groups: `group=eu/fra1` is the group
`fra1` in the group `eu`, as deep as wanted, and a box ticked on `eu`
takes everything in it. `tags=kvm,prod` is for what goes across the
groups: `F` in `--center` (and `@kvm` above the list on the web page)
shows only the hosts with a tag, each in its group, all of them under one
row `[@kvm]` to tick.

```
kvm-fra1   root@10.1.0.10   group=eu/fra1     tags=kvm
kvm-bkk1   root@10.2.0.10   group=asia/bkk1   tags=kvm
web-bkk1   root@10.2.0.20   group=asia/bkk1
```

On the command line `@kvm` stands for every host with that tag, and
`@asia` or `@asia/bkk1` for every host in that group with the guests under
them (`tools/deploy.sh --run @kvm`, also for `--exclude`). A name cannot
be both a group and a tag there. A Xen guest goes under its dom0 by itself, and a Proxmox VE
VM or container under its host: the dom0 reports its running guests (`xl
list`), the Proxmox VE host its running VMs and containers (`qm list`,
`pct list`, by their names), and the host that is such a guest is shown under
it (any case): the host named `GUEST-DOM0` first (`ha-minibomb` for the
guest `ha` of `minibomb`), else the one named as the guest, else one
whose address starts with the guest's name. When two dom0s each have a
guest `ha`, a host that says `on=` the other dom0 is left to that one,
and of several hosts with such an address the one that says `on=` this
dom0 is taken. `on=-` keeps a host at the top. Guests that are no host of
the file are listed under the dom0 or Proxmox VE host as such. The
details of a host (`i`) say whose guest it is taken for, and which driver
domains its disks and its network come from.

A Xen guest that uses a driver domain goes under that one, not straight
under the dom0: the dom0 reports from xenstore which guest has a disk or
a network device served by another guest, and a guest that uses several
goes under the deepest of them. A storage chain shows as it is:

```
  - dom0
    - nvmehost
      - zfshost
        - netdriver
            guest
```

`on=` the dom0 does not keep a host from going deeper this way; `on=`
another host, or `on=-`, still wins. A guest that is not running is not
reported and shows where `on=` puts it. In a run the order follows the
tree: a guest before the driver domain it is under, the dom0 last. A run of a host and its guests does the
guests first, and the host only when they are done and back.

Guests of the same name on different dom0s (an `ha` on each) can keep it
in the hosts file, when each of those lines has `on=` its own dom0:

```
ha   root@192.168.30.10   on=minibomb
ha   root@192.168.1.10    on=dabomb
```

The overview shows them as `ha`, each under its dom0. Everywhere else
each is `NAME-DOM0`: `tools/deploy.sh ha-minibomb`, `--configure
ha-dabomb`, the status cache, the backups, `on=ha-minibomb` for a host
under one of them. `ha` alone is refused there with that list, as it
could be either. Lines with the same name and no `on=` (or `on=-`, or the
same `on=`) are refused, and the overview marks them. `a` takes such a
name too: the host of that name already there is `ha-minibomb` from then
on, and its status and backups go along.

`--rename OLD NEW` gives a host another name here (the host itself is not
touched): its line in the hosts file and `on=OLD` of the hosts under it,
the caches, the deployment log and the backups follow, and a host key that
ssh keeps under the name (with `via=` or `alt=`) is added under the new
name too, unless `known_hosts` is hashed; then ssh asks once. A host whose
name here changes with it (the other `ha` is plain `ha` again) takes its
state along the same way. A change by hand in the hosts file does not:
the next `r` asks such a host anew, and its backups stay under the old
name.

A name works wherever a host does (`tools/deploy.sh vpn-home`,
`--configure vpn-home`), and

```sh
tools/deploy.sh --all
```

deploys to every host in the file, one after the other, with the same
options as for one host. A host that fails does not stop the others; the
exit status is 1 when any failed. Without a hosts file `--all` takes every
host of the deployment log whose last successful action was not an
uninstall.

With several hosts deploy works on 8 at a time (`-j N` changes it, `-j 1`
runs them one after the other). On a terminal each host has a status line
saying what it is doing (queued, connecting, installing, configuring, lbu
commit, checking) and for how long. A host that went well then gets one
line (`done, updated from 0.4.67 (3e95380), check ok`). One whose check or
run found something gets its line in yellow or red with the failures and
warnings under it and the path of the log on the host. One on which an
upgrade run was going on says `not checked, a run is going on there` in
yellow: the new version is installed, `autoupgrade --check` on the host
checks it afterwards. One that failed
gets a red line with the last thing it said, and everything it said comes
after all hosts ("What the hosts that did not get through said:"). A
count ends the run (`9 host(s): 9 done`). `-v`
shows every host's whole output and a summary instead. In
parallel ssh runs with `BatchMode=yes`: it cannot ask for a password or
accept a new host key, so connect to a new host once on its own (or with
`-j 1`). A host taking longer than `--timeout` seconds (900 by default in
parallel runs) is stopped and reported as `timed out`; ssh also gives up
when a host does not answer for 15 seconds or stops answering for a
minute.

### Overview of the hosts

```sh
tools/deploy.sh             # on a terminal, the same as --center
```

shows the hosts as a tree on a full screen: groups, dom0s and Proxmox VE
hosts that open to their guests, and for each host OS, its system and
release (`alp 3.23.2`, `deb 13.2`, `ubu 24.04`, `pve 9.0.3`): green the
newest release, blue still supported but not the newest, yellow its
support ends within 90 days, red it ended (as
[endoflife.date](https://endoflife.date) has it, fetched once a day in the
background into `~/.local/state/autoupgrade/eol/`; `EOL_CHECK=no` in
deploy.conf leaves it, and without it the column is plain). VERSION is
autoupgrade's (yellow when older than this
checkout), NEXT, the time left until its next daily run (`~` with the
timer's random delay), RUN AT, the time of day of that run in your own
time zone, so hosts in other zones compare directly (a guest whose run
starts within 30 minutes of its dom0's is yellow there, `near dabomb's run`; `RUN_NEAR_MIN` in deploy.conf, or `S` in the overview, sets the minutes, 0 turns it off), LAST RUN, how long ago autoupgrade last ran and how
it ended (`ok`, `reboot due`, `reboot wait` while the reboot it set up
still waits, `rebooted`, `not rebooted` when it never came, `action`,
`failed`), UP, the time since the host
booted, PKGS, the time since its installed packages last changed (by
autoupgrade or anyone else), BACKUP, the time since the host's backup
here was last checked against it (yellow with `backup 9d old` after
`BACKUP_WARN_DAYS`, 7, or when the last try failed; `-` for a host never
backed up), and notes: reboot pending, or `reboot in
4m 20s` counting down (the overview is drawn again every 10 seconds then),
running now, no daily run, unreachable. The cell with the problem is red
(needs you) or yellow (wants a look), and so is the host's name; a host
that is fine is green, a group green when all inside are; a closed
group or dom0 counts the problems inside (`1 problem inside, 3 warnings
inside`). The line under the rows says in words why the selected row is
coloured; for a closed row it names each host inside and its problem. The
times come from the cache, so they are as old as the last deploy or
refresh; `r` asks again.

| Key | |
|---|---|
| Up, Down, PgUp, PgDn, Home, End | move; Shift with Up or Down: ten at once, here and in every list, menu and output (not on the console of Linux itself, which does not tell the two apart) |
| Right or `+`, Left or `-` | open or close a group or a dom0; Left on a host goes to the row above it |
| Enter | on a host: a menu of everything for it (details, live and latest log, shell, refresh, deploy, run, release upgrade, test notification, copy settings from another host, configure, change the address, rename), the key of each in brackets; on a group: open or close |
| `i` | all that is known of the host: address, system, schedule, the dates of the next and last run, the last upgrade, the last package change and the boot, the kernel, the guests |
| `*` | open every row |
| `F` | show only the hosts with a tag (`tags=` on their lines), or every host again; the marks go. `R`, `D` and `P` are for the hosts shown then |
| Space | tick the host's box (on a group row: all of the group, or none again) and go to the next row; the title counts the marked hosts. Each row has its box: `[x]` marked, `[ ]` not; a group, or a dom0 with guests, `[x]` when all of it is marked and `[-]` when some is |
| `m` | tick the row and everything under it: a dom0 with its guests (all of them, or none again) |
| `c` | no host marked any more |
| `x` | a menu of the commands below for the marked hosts |
| `r`, `R` | ask again; `R` every host |
| `d`, `D` | deploy; `D` to every host with an older version (as `--outdated`), with the same question and gate box as `d` |
| `u` | deploy and run autoupgrade (`--run`) |
| `b` | as `u`, rebooting when the upgrade needs it (`--run=reboot-if-needed`), whatever `REBOOT` says |
| `U`, `B` | release upgrade: one release further, then a run (`--run=release-upgrade`); `B` reboots when needed too. A host with upgrades or a reboot pending refuses, so `u` or `b` first |
| GATE | the restricted way in of each host, shown where this machine uses the gate or has a key for it: `ok` (green) its last test from here (`T`) worked, `fail` (red) it did not, `yes` set up and not tested from here yet, `no` (yellow) not set up (`A`, or the box of `d`), `?` the host has not said (older than 0.8.1, or not asked since) |
| `Y` | sign this version and write it as one text (`--bundle`): a `.aubuild` file, on the clipboard when possible, for Build on the web page of a control center |
| `T` | test the gate on the marked hosts or the row's: this machine's key as the restricted user, then the gate's root half (`--gate-test`); changes nothing. The title says how the hosts are reached (`as root` or `through the gate as autoupgrade`), and `S` has it to switch for the session and the keys of the gate (add, remove, put on the hosts) |
| the gate box | the question of `d`, `D`, `u`, `b`, `U` and `B` has a box `[x] Set up the gate on the host` where this machine has root on the hosts: ticked when a host of these does not have the gate yet, or is a jump host whose gate does not forward to what the hosts file has behind it now (the box names them: "missing or to renew on: ..."), `g` changes it; with it the deploy runs with `--gate`. `D` has it too |
| `A` | deploy and set up the gate (`--gate`): the restricted way in for a control center that has no root on the hosts. The question names the keys that get in; the run ends with a text per host for `--activate` there. What this machine still lacks for it (keys, the control center's addresses) is named, and gone through on the plain terminal on a yes (`--gate-setup`), where keys are made when wanted. See [gate.md](gate.md) |
| before a deploy | what would stop it at once is said in a box with what to do, before it starts: a key in the common settings that autoupgrade does not know, or a setting of the program itself (`RUN_NEAR_MIN`, `JOBS` and the like, which belong in `deploy.conf`) that got into them. Such a line is moved to `deploy.conf` on a yes; a deploy on a terminal asks the same |
| `z` | the snapshot before a release upgrade on or off on the row's host or the marked ones (a deploy that sets `SNAPSHOT`); the SNAP column and the details (`i`) show it, see [snapshots](#snapshots-before-a-release-upgrade) |
| `w` | the [WireGuard watchdog](wg-watch.md) on or off on the row's host or the marked ones (a deploy that sets `WG_WATCH`) |
| `C` | cancel the reboot autoupgrade waits to do (`autoupgrade --cancel-reboot` over ssh, as `--cancel-reboot`); after a run (`u`, `b`, `U`, `B`) that left such a reboot, the prompt under its output counts down to it: `y` cancels it, `r` reboots now instead of after the delay (`autoupgrade --reboot-now` over ssh, as `--reboot-now NAME`), Enter lets it wait; on one host whose reboot waits, the menu (Enter) has it first and the details (`i`) take `C`. A host that was told to reboot now (`r` there, `O`, or `--reboot`) shows "rebooting..." with the seconds since instead of a countdown; the overview asks it again every 10 s in the background (`--reboots-check`) until it answers with another boot time, says "back after ..." under the rows, and gives up after 15 min |
| `O` | reboot the row's host now (`autoupgrade --reboot` over ssh, as `--reboot NAME`; nothing deployed). The menu of the host (Enter) also has "Reboot now, forced" (`--reboot=force NAME`): the same, but what would stop the reboot on the host only warns, see [how it works](how-it-works.md#reboots). The box first names what goes down with it, as the last refresh knows it: a dom0's guests, or the guests on a storage driver domain's disks and on theirs, which its dom0 stops first and starts again after (see [xen-network](xen-network.md#reboot-of-a-storage-driver-domain)). The host reboots the way a run does it: boot target verified, hooks, `REBOOT_DELAY_MIN` (the prompt under the output counts down, `y` cancels, `r` reboots now); with guests to stop, right when they are down |
| `I` | on a guest that is not in the hosts file: ignore it, it is not shown any more; on an ignored one (`H` shows them): take it back |
| `H` | show the ignored guests too, marked as such; again: hide them |
| `W` | on a guest that does not run (NOTES: "not running on DOM0"), or several marked ones: start it; also in the menu of the host (Enter: "Start guest"). See [Guests that do not run](#guests-that-do-not-run). Elsewhere: start the guests a Xen dom0 could not start again after a driver domain's reboot, on every dom0 that has some (`autoupgrade --xen-start-waiting` over ssh, as `--start-waiting DOM0`): after unlocking storage that waits for a passphrase, for example. The dom0's row says how many wait, its details (`i`) which |
| `t` | a test notification (`autoupgrade --test-notify` over ssh, nothing deployed); the answers in the pager |
| `v` | the deploy or run going on (or the last one). `d`, `D`, `u`, `b`, `U`, `B` and copying settings run in the background (state directory `runs/`). A run of several hosts is shown as a list of them that follows it, every second: the ones that failed first, then those with warnings, then the ones at work with the step they are at and how long they have been at it, the ones that wait (those of a later wave say which), then the ones that went fine. The keys are named at the bottom: Enter opens a host that ended to what was found there; on a host at work Enter (and `l`) shows what it says, as it comes. There Left and Right go to the host before and after it, Up, Down, PgUp and PgDn scroll (it stands still then; End follows again), `c` copies all of it, Esc goes back to the list with the cursor on the host looked at last. `l` on a host that ended shows all it said, with the same keys. `o` shows what the whole run writes (Ctrl-C there goes back to the list), `a` aborts the run (asks once more: a host it is at work on is cut off where it is), Esc goes back to the overview and the run goes on. A run of one host shows what it writes; Ctrl-C there asks: `c` back to the overview (the run goes on), `a` abort it, Esc goes on watching. The run goes on when you quit the overview or the terminal closes; `q` or Ctrl-C in the overview asks the same (`r` too while a backup goes on). With more than one run going on `v` asks which. The title says what a run does and how far it is (hosts done of all, the first host at work and its step), or how many go on; when one ends the line under the rows says so, with any reboot it left. ssh never asks anything in such a run, so accept a new host key with `s` first When a deploy or run is over, `v` (and Enter at the end of its output) shows how each host ended as a list, the ones that failed first, then those with warnings: Up and Down move, Right or Enter opens a host to what was found there (its failures and warnings, or all it said when it failed), Left closes it, `*` opens every host that has something, `c` closes them all, `l` shows everything the host said (Left and Right there: the other hosts) |
| `p`, `P` | fetch a backup (`--backup`, see [Backups](#backups)); `P` from every host. After the dialog the backup goes into the queue and runs in the background: the title says how far it is, BACKUP says now or queued, `v` shows it (Esc goes back, it goes on) |
| `l` | the host's latest run log; `c` there copies it all to the clipboard (`wl-copy`, `xclip`, `xsel` or `pbcopy`, else the terminal's own OSC 52). While the host shows "running now", the log live instead, as `f` |
| `f` | the latest run log live, as it grows (`--log=follow`), until the run ends or Ctrl-C; then the host is asked again |
| `s` | a shell on the host over its route |
| `e` | `--configure` the host |
| `a` | on a guest (Xen, Proxmox VE) that is not in the hosts file: add it under the name you type (`GUEST-DOM0` to start with) at the address you type (`root@GUEST`, options like `port=` after it), with `on=` its dom0; then `d` deploys to it. When it cannot be added a box says why and what you typed: Enter goes back to it to correct it, Esc leaves it (the same for `n` and for the address of a host in the menu) |
| `n` | rename the host here, as `--rename` |
| `S` | settings: edit the hosts file and the common settings (`defaults.conf`) in `$VISUAL` or `$EDITOR` (`vi`), checked when you are done; hosts at a time, the time limit of a host and the wait after a reboot, kept in `deploy.conf` |
| `?`, `q` | the keys; quit |

Moving in the list starts as few programs as the shell allows. The rows
are kept as they were drawn, and the terminal's size is asked for only
when it changed. A key is read by the shell itself where its `read` can
take a single key and wait a tenth of a second (busybox ash, bash 4 and
later): no program at all. Other shells (dash, the bash 3 of macOS) need
one `dd` and one `od` per key. A busybox ash whose `read` never comes back
after a trap ran (1.38 does that) is noticed at the start and treated as
those. `DEPLOY_KEYS=dd` in the environment forces the `dd` way.

An unreachable host says why, in ssh's words with what to do: a host key
not accepted yet (`s` opens a shell to it, where ssh asks once), a changed
host key, a key not authorized, sshd not answering, no route. The overview
shows it after `unreachable`, the line under the rows in full, and `t`
says it for each host it could not reach.

Two hosts of the hosts file with the same address (port and jump host
too) are red with `same address as ...`, and a deploy to one of them warns
first: both names reach one machine. To fix a mistyped address, use
"Address" in the host's menu (or `S`, the hosts file); "Copy settings from"
then deploys the settings and secrets of another host to it, as
`--config-from NAME` does on the command line (the whole
`autoupgrade.conf` and `secrets` of that host, so names in them such as
`MAIL_FROM` are its own: `e` changes them after).

`r`, `d`, `u`, `b`, `U`, `B` and `t` act on the marked hosts; with none marked on
the host of the row alone, so on a dom0 without its guests (`m` marks
them all), and on a group row on all hosts of the group. They ask first.
A run (`u`, `b`, `--run`) of a host together with hosts under it goes in
waves: the guests first, back from their reboots (as with `wait`), then
the dom0, so a dom0 never reboots while its guests still upgrade. `r`
shows how many hosts answered and which ones it still waits for.

The rows that were open are opened again next time. Not on a terminal
`deploy.sh` without arguments prints the usage.

```sh
tools/deploy.sh --status
```

lists every host of `--all` with the version last known: green this
checkout's, yellow an older one, red not installed, unreachable or not
known yet, in the order of the tree, guests indented under their dom0.
Nothing is asked; the data comes from `status.cache` (`DEPLOY_STATUS`
moves it), which every deploy updates, and the output says so. A host the cache does not know yet is taken from the deployment
log, marked `*`.

The DAILY RUN column is when the host's daily run starts, in the host's
own time zone: `daily 03:15 +07` from the root crontab, with `~30min` when
it is the systemd timer (its random delay), `none` (yellow) when it is not
scheduled, `-` until a deploy or `--refresh` has asked the host.

```sh
tools/deploy.sh --refresh
```

asks every host in parallel (30 seconds at most each, `--timeout` changes
it) which version it has, what kind of system it is, when its daily run
starts and the times `--center` shows (a user that is not root needs
`sudo` without a password for autoupgrade's state), keeps the answers and
shows the overview. An unreachable host keeps the version it was last
seen with. Both take host names to look at only those, and `--exclude`.

```sh
tools/deploy.sh --outdated --exclude nas,cabin
tools/deploy.sh --refresh --outdated
```

update the hosts whose version is older than this checkout, in parallel,
leaving out the excluded ones and those not installed, unreachable or not
known (it says which). With `--refresh` the hosts are asked first.

A host's logs, fetched over the same route:

```sh
tools/deploy.sh --log daburk                      # the latest run log
tools/deploy.sh --log=follow daburk               # the latest, live until the run ends
tools/deploy.sh --log=list daburk                 # the 20 newest, with time and size
tools/deploy.sh --log=2 daburk                    # the second newest
tools/deploy.sh --log=20261124-181636-19888.log daburk
tools/deploy.sh --log=/var/log/messages daburk    # any file
tools/deploy.sh --log=listing daburk              # every file of the log directory, as data
```

One host goes through `PAGER` (`less`) on a terminal; several are shown
one after the other. A deploy that found problems ends with this hint.

Through the gate (`ACCESS=gate`) a control center reads the files of
autoupgrade's own log directory and nothing else of a host: `--log`,
`--log=N` and `--log=NAME` as above, `--log=list` every file of the
directory (also `xen-watch.txt`) with time and size, the newest first.
A full path and `--log=follow` are refused there. A host whose gate is
older says "its gate has no logs yet": a deploy brings the new one.

`via=` reaches a host through a jump host: deploy first opens a local port
forward (`ssh -f -N -L 127.0.0.1:PORT:ADDRESS:22 JUMP`, on a free port, as
a control master so it can be closed again), then connects through it, and
closes it after that host. `port=` is the ssh port of the host itself, the
`:PORT` after the jump host that of the jump host. `--via JUMP` does the
same for a host given on the command line; its host key is kept under
`ADDRESS-via-JUMP` (for example `10.99.0.1-via-192.168.132.253`), so the
same address behind two jump hosts does not clash there either.

`alt=` and `alt-via=` give a host a second route, for instance over a VPN
when you are not in the office: the `alt` address (or the usual one when
only `alt-via` is given), through the `alt-via` jump host or directly. The
usual route is tried first; when ssh gets no answer there within a few
seconds the alternative is taken, and the output says so (`route: the
alternative, ...`). The route that worked is kept in `routes.cache`
(`DEPLOY_ROUTES` moves it) and tried first next time, so away from the
office no time is lost on the office address. `--route primary` or
`--route alt` (or `DEPLOY_ROUTE`) takes one route without trying.

A host can have more routes than two. Every `alt=` starts a further one,
and the `alt-via=` and `alt-wait=` that follow it belong to it; they are
tried in the order of the line, after the one that worked last:

```
wg-1-th   root@192.168.31.20 wait=1 alt=10.99.91.101 alt-wait=2 alt=192.168.31.20 alt-via=root@10.99.90.9
```

tries `192.168.31.20` for a second, then `10.99.91.101` directly for two,
then `192.168.31.20` through `10.99.90.9`. A route through a jump host to
the usual address names that address in its `alt=`. `--route alt2` takes
the third one without trying (`alt` the second, `alt3` the fourth). Tidying
the hosts file keeps the routes in their order. In the web page the second
route has its fields and the further ones are one field, Further routes,
with the same words.

`via=` and `alt-via=` take more than one jump host, separated by commas, in
the order they are passed:

```
deep   root@10.20.0.5   via=root@gw.example.org,admin@10.10.0.1:2222
```

goes through `gw.example.org` to `10.10.0.1` (as `admin`, port 2222) and
from there to the host. Each jump host must allow forwarding
(`AllowTcpForwarding`), and its host key is the one ssh already knows from
`ssh -J` or a direct connection to it.

`wait=` and `alt-wait=` are the seconds the usual and the alternative route
may take to connect before the other one is tried (5 when not given). A
host that answers at once whenever it can be reached does well with
`wait=1`: away from home its usual route is given up after a second.

Through a tunnel the host key is kept under the name (`HostKeyAlias`), so
`vpn-home` and `vpn-cabin` do not clash in `known_hosts` although both are
10.99.0.1; the first connection asks to accept the key under the new
name. The deployment log and `--list` use the name too, and `--list` shows
the hosts of the file not deployed to yet as `not installed`. A host
with two routes also keeps its key under the name, so both addresses use
the same entry.

When a connection through a tunnel fails, deploy shows what the forward
itself reported under `tunnel via JUMP:`. `channel N: open failed:
administratively prohibited` means the jump host does not allow
forwarding (OpenSSH `AllowTcpForwarding`, `DisableForwarding`; dropbear
started with `-j`); `open failed: connect failed: ...` means the jump host
cannot reach the host's ssh port. On the client side both show as
`kex_exchange_identification: ... Connection reset by peer`.

### Backups

```sh
tools/deploy.sh --backup                 # every host of the hosts file
tools/deploy.sh --backup fw vpn          # these two
tools/deploy.sh --backup --all --exclude st101
```

`--backup` fetches a backup of each host's configuration over the same ssh
routes a deploy uses and keeps it on the machine `deploy.sh` runs on;
nothing is installed or changed on the host, and it needs no access to
your machine. What it fetches:

- `/etc` as a `tar.gz`, with the list of installed packages in
  `run/autoupgrade-backup/packages` (and `packages.manual` on Debian and
  PiKVM, the ones installed by hand). `/etc/pve` on Proxmox and
  `/etc/kvmd` on PiKVM are part of it.
- `BACKUP_PATHS` in the host's `autoupgrade.conf` names other paths
  (`BACKUP_PATHS="/etc /root /usr/local/bin"`).
- root's `.ssh` goes along with either, without a setting. A control
  center that reaches the host as root gets all of it. Through the gate
  only `authorized_keys`, `known_hosts` and `config` are sent: a private
  key of root opens other machines, and a control center without root (the
  web page's) is not to get one that way. The rest stays on the host, also
  when `BACKUP_PATHS` or `BACKUP_EXTRA` (`/root`, `/`) hold it: the backup
  says which, and has their fingerprints in
  `run/autoupgrade-backup/root-ssh.left-out`, to make new keys after a
  restore and take the old ones off the other hosts. Not so for what is
  one piece: the apkovl and the boot medium of a diskless Alpine are sent
  as they are, with the keys that `lbu` was told to keep, and so is the
  backup of an OpenWrt router.
- `BACKUP_EXTRA` in the host's `autoupgrade.conf` names paths that are
  backed up each on its own, besides all of the above, from any host
  (`BACKUP_EXTRA="/usr/local /srv/www /root"`):
  `extra/srv__www.tar.gz` in a run. Without the line it is `/usr/local`
  (when it is there); `BACKUP_EXTRA=""` takes none.
  The look before a backup lists them with their size, the dialog (`p`
  in the overview, Back up in the web page) shows each with its tick and
  days, and by default every backup takes each one: it is sent only when
  something in it changed (content, owner, mode; not times). One that is
  named and not there on the host fails the backup, so it is not missed.
  The host reads no
  path its own setting does not name, through the gate as well, and the
  setting is changed by a root deploy only
  (`deploy.sh --set 'BACKUP_EXTRA=/srv/www /root' NAME`).
- `/` as a path of `BACKUP_EXTRA` (`BACKUP_EXTRA="/"`, or `/` typed at
  `e` in the dialog of `p`) is the whole system: `extra/_root.tar.gz` in
  a run. It holds the file system of `/` and nothing mounted below it,
  so `/proc`, `/sys`, `/dev`, `/run` and other disks are not in it; the
  other disks and datasets mounted below `/` (`/boot`, `/home` on a
  partition of its own) are named with the backup, and are taken when
  `BACKUP_EXTRA` names them as well (`BACKUP_EXTRA="/ /boot /home"`).
  Left out though they are on the file system of `/`: what is in `/tmp`,
  `/var/tmp`, `/var/cache/apk`, `/var/cache/apt/archives` and
  `lost+found`, and swap files. The directories themselves are in it,
  empty. A path of `BACKUP_EXTRA` that is on the file system of `/` is
  in that backup and not taken on its own any more; `/etc` stays in the
  system part as well, which is small and what a look at one setting
  needs.
  Whether it changed is told by the names, sizes, times, owners and
  modes of its files, not by reading them all; on a system that runs it
  always did (logs), so its days in the preset (the dialog of `p`) say
  how often it is taken. Capabilities and ACLs go along where the host
  has GNU tar; with the tar of busybox they do not.
  On a diskless Alpine `/` is in memory: it is not taken, the backup
  and the dialog of `p` say so (a row that cannot be ticked, with the
  reason, as for a path that is in the backup of `/`), and the boot
  medium is the backup of such a host. With `/` as the only path there,
  `/usr/local` is taken as when nothing is named.
  To put it back: a new file system, mounted, then
  `tar -xzpf _root.tar.gz --numeric-owner -C /mnt` (with `--xattrs
  --acls` when the backup has them), and the boot loader as for a new
  install; a guest that a dom0 boots with its own kernel needs none.
- From a diskless Alpine the apkovl of its last `lbu commit`, as it is on
  the boot media (encrypted when lbu encrypts it). Changes not committed
  yet are not in it; the backup says how many there are.
- From a diskless Alpine also its whole boot medium (`LBU_MEDIA` of
  `/etc/lbu/lbu.conf`), into a directory of its own, `medium/` in a run:
  what a new stick that boots is written
  from. In it:
  - `medium.tar`: every file of the medium, so the apkovl, the kernels,
    modloop, the apk cache and the boot loader files;
  - `meta/`: the first sectors of the device up to its first partition
    (`head.bin`: boot code and, of an MBR, the table), the partition
    table (`sfdisk.dump`, when `sfdisk` is on the host: `apk add sfdisk`),
    every partition with start, size, file system, UUID and label
    (`parts`), what `blkid`, `fdisk -l`, `lsblk`, `df` and the mounts
    say, and the layout of LVM (`pvs`, `vgs`, `lvs`, a `vgcfgbackup` of
    every volume group) and ZFS (`zpool list`, `zpool status`,
    `zfs list`) when the host has them;
  - `restore-usb.sh`, `README.txt` and `SHA256SUMS`.

  `sudo ./restore-usb.sh /dev/sdX` on any Linux machine writes a new
  stick: the first sectors and the partition table, the file system of
  the boot partition with its old UUID and label (the boot loader and
  the apkovl find the medium by them), the files, and the boot loader
  again (`syslinux --install`, which a new file system needs). It
  refuses a device that is mounted or not removable (`--force`), asks
  before it writes, and `README.txt` has the same steps by hand.
  It is fetched only when the medium changed: the names, sizes and times
  of its files, the partitions and the first sectors, not every byte of
  the stick. Each copy is as large as what is on the stick.
  `meta/partboot.bin` is the boot sector of the boot partition as it
  was; it is not written back, a new file system has its own.
- From a diskless Alpine the LVM volumes on its boot device (the volume
  groups with a physical volume on a partition of the stick), each as
  `volumes/VG__LV.ext4.ptcl.gz` in a run: `partclone` reads
  only the blocks in use, from an LVM snapshot
  (`lvcreate -s -L 1024m`, `BACKUP_SNAPSHOT_MB`) that is removed after;
  from the volume itself, and said, when there is no room for a
  snapshot. The image is compressed here (`pigz -1` or `gzip -1`) and
  checked (`gzip -t`). It needs `partclone` on the host (`apk add partclone`).
  A volume with swap, without a file system `blkid` knows, or with one
  partclone does not read is not taken, and that is said.
  What a backup takes of a diskless host besides its settings goes by
  the preset of the host: for the boot medium and for every volume the
  days its backup may get old before it is taken again, or that it is
  never taken by itself. Without a preset the medium is looked at at
  every backup (0 days; it is sent only when it changed) and a volume is
  taken every `BACKUP_VOLUME_DAYS` (7). The preset is the file
  `preset` in `state/` of the host (`days medium 0`,
  `days vg0/lv_images 30`, `days vg0/lv_scratch never`, and `keep 5`:
  the runs kept of it).
  - `p` in the overview first asks the hosts what is on their boot
    devices (nothing is fetched), then shows it: every part, the system
    of each host first (`/etc` and the package lists, or the apkovl;
    `days system N` in the preset, 0 by default: at every backup, sent
    only when it changed), with its
    tick, size, days and what this backup does with it ("TAKEN: no
    backup yet", "TAKEN: backup 9 days old", "skipped: backup 2 days
    old", "left out"; a volume that cannot be taken with the reason,
    "cannot: no partclone on the host (apk add partclone)", and under
    the list what each host said is in no backup). When partclone is
    missing on a host the control center reaches as root, `p` first
    asks whether to install it (`--backup-tools`: `apk add partclone`,
    and `sfdisk` when that is missing too, then `lbu commit` on a
    diskless Alpine, which also saves the other changes not committed
    yet), and looks again. Through the gate it cannot: the host then
    needs `apk add partclone` by hand. Space
    ticks, `a` all, `n` none, `d` sets the days
    of the part under the cursor (0 takes it now and at every backup),
    `K` the runs kept of its host, `e` adds paths (several separated by spaces, one deploy) to `BACKUP_EXTRA` of
    its host (as root only: a deploy with `--set BACKUP_EXTRA="..."`,
    the new value shown first; then that host is looked at again and the
    dialog comes back as it was, with the path in it; through the gate
    it says that it cannot), Enter starts, Esc calls the backup off. Ticks and days hold for this
    backup; with "Remember this" ticked (`r`, or Space on it) they
    become the preset of the hosts shown.
  - `P` in the overview and `--backup` on the command line (a timer)
    take of every host what is due by its preset, without asking, and
    say of each part whether it was taken or why not.
  - `--backup --only=medium,VG/LV,HOST:VG/LV`: besides the system just
    these, now; `HOST:-system` (or `-system`) leaves the system out. `--backup --volumes`: every volume now;
    `--volumes=VG/LV,HOST:VG/LV`: the ones named; `--no-volumes`: none.
    `--backup-look`: only ask what is there.
  `restore-usb.sh` asks, after the stick is written, whether to make the
  volume groups again (`pvcreate --uuid ... --restorefile`,
  `vgcfgrestore`) and write the newest images back
  (`partclone.restore`); `README.txt` has it by hand.
  **What is not in a backup is said at every backup**, in the list of
  `--backups` and in the details of the host: the other partitions of
  the device, the volumes that cannot be taken, a volume that was left
  out and never taken, the volume groups on other disks, the ZFS pools.
  A diskless host whose boot medium or a volume that was wanted could
  not be fetched counts as having no backup: the BACKUP column shows it
  and the exit status is 1.
  While a medium or a volume is fetched, the box of the overview has a
  bar for it: percent, how much came and of how much (the medium by its
  size, a volume by what partclone says of its progress).

A host first says what it has as a checksum (every file's content, owner,
mode and link target; times do not count, an apkovl by its sha256). When
that is what the newest backup here already holds, nothing is sent and
the host shows as `unchanged since ...`. So `--backup` from cron every
night keeps a new file only when something changed:

```
15 4 * * * autoupgrade-deploy --backup >/dev/null
```

The backups are in `~/.local/share/autoupgrade/backups/` (`BACKUP_DIR`
in deploy.conf or `DEPLOY_BACKUPS` moves them; a checkout with a `hosts/`
directory keeps them in `hosts/backups/`), as a tree of the hosts:

```
minibomb/self/20261205-001801/     a run of minibomb: a whole backup
minibomb/self/latest               the newest run
minibomb/self/state/               what is known: preset, last look, states
minibomb/vm/backup/20261205-001801/  a run of its guest backup (on=minibomb)
minibomb/vm/ha/...                 a guest of the same name elsewhere is apart
```

Each backup of a host is a run, a directory named by when it began (UTC,
one name for every host of the backup) with every part of the host:
`system.tar.gz` (or `system.apkovl.tar.gz`), `extra/usr__local.tar.gz`,
`medium/`, `volumes/vg0__lv_images.ext4.ptcl.gz`. A part that was not
taken in it (it had not changed, its days had not come, it was left out,
it failed) is the very file of the run it was taken in, a hard link, so it
takes no room again; `MANIFEST` says of each part what was done with it
(new, unchanged, not due, left out, not taken, cannot, failed) and the run
its copy is from, and `sha256sum -c SHA256SUMS` checks them all. Any run
is a whole backup to restore from. A backup that brings nothing new makes
no run: the newest one gets a line in its `MANIFEST`. The newest
`BACKUP_KEEP` (3) runs of a host are kept, or what its preset says
(`keep N`, set in the dialog of a backup, K in the terminal); a copy goes
with the last run that has it. The backups are only in the runs: a new
run links what was not taken from the newest one. `state/` of the host
holds what is known, small files only: its preset, what the last look
found, the state of each part (when it was last checked, the sum it had,
the last error); a part fetched now waits there until its run is made.
Backups kept by 0.9.64 and before (`NAME/`, `NAME-ON/`) are moved into the
tree once and made runs; `.parts` of 0.9.65 to 0.9.67 becomes `state/`. A guest
whose `on=` changes (in the hosts file of the web page) or a host that is
renamed takes its backups along.
They hold the hosts' secrets (`/etc/shadow`, ssh host keys, the
`secrets` file): the directories are readable by you only, and the place
to put them is an encrypted filesystem. The remote user must be root or
allowed to use sudo without a password, as for a deploy. The exit status
is 1 when a host gave no backup.

```sh
tools/deploy.sh --backups fw             # what is kept of fw, the newest first
tools/deploy.sh --restore fw             # its newest backup back to fw
tools/deploy.sh --restore=3 fw           # the third newest (or a name of --backups)
```

`--restore` never replaces anything on the host: the backup is sent back
and unpacked as root in a directory of its own,
`/var/tmp/autoupgrade-restore/20261129-141500/` (an apkovl is put there as
the file it is), and the command says how to compare it with what is there
now (`diff -r .../etc /etc`), copy a file back, and remove it again.

In the overview `p` fetches the backup of the marked hosts (or the row's),
`P` of every host. Either goes into the queue of backups
(`--backup --queue`), and one run in the background takes the queue, the
hosts with the same options in one backup, until it is empty; the
overview can be used meanwhile, and `p` on more hosts queues them after
the one going on. A host that waits already is not queued twice: `p`
asks whether to update what waits for it. The title of the overview
says how far the backup is (hosts done, percent of all of it, speed and
time left), BACKUP says `now` or `queued`, and `v` shows it (Esc goes
back, `l` its output, `a` aborts it): a bar per file with its speed and
time left, and which file of how many of the host it is. The percent
weighs each part by its bytes as the last backup and look knew them (a
part never taken yet as what the look said, a volume as a quarter of
its size until partclone says what it has in use), and a host not
started yet as the others. The speed shown is the one of now; the time
left is by the mean speed since each file started (the speed comes and
goes): for the run, the time left of the files going on, then what
comes after them at the mean speed of all of them. `q` or Ctrl-C while
it goes on asks: quit and let it go on, abort it (what waits stays), or
abort it and empty the queue (Esc stays). The backup is a run of its own:
it goes on when the overview is quit or the terminal goes, and an
overview started later shows it again (title, `v`), also after the
control center was upgraded meanwhile (the next batch of the queue runs
the new version). When this machine stopped, the backup that was going
on is first in the queue again; when the overview starts with backups
waiting and nothing taking them, it asks whether to start them, remove
them or leave them. A host whose backup goes on is left out of any deploy or run
(`d`, `u`, `b`, `U`, `B`, the web, the command line: "left out: its
backup goes on"), as that would change what is being copied; the
overview asks first when a host it is given has its backup going on or
waiting. The other way round, a backup of a host that a deploy or an
upgrade is at waits for it to end (3 hours at most). The web queues its backups the same
way (`--bg --backup` is `--queue`), `--backup-queue-stop[=all]` stops it.
The BACKUP column and the details (`i`) show what is
kept, and `S` sets the directory, how many are kept and after how many
days a backup counts as old. Enter on a host has Backups: the ones kept of
it as a list, Enter on one sends it back as `--restore` does.

### Guests that do not run

A Xen dom0 and a Proxmox VE host also say which of their guests do not run
(since 0.9.181): on a dom0 every configuration of the auto start directory
and of `/etc/xen/*.cfg` whose guest is not there, on Proxmox VE the stopped
VMs and containers that are no templates. Such a guest that is in the hosts
file says "not running on DOM0" instead of "unreachable", and the host's own
row names those that are to start with it. A guest without a line in the
hosts file is not listed when it does not run.

`W`, the menu, the web ("Start guest") and `deploy.sh --guest-start NAME...`
have the host start it: `autoupgrade --guest-start NAME...` there, over ssh
or through its gate (`au --guest-start NAME...`). Only names are taken. The
host looks the configuration up itself, starts only what does not run, and
starts a guest that another of them uses (`backend=` of a vif or a disk)
first, waiting until that one says that it is up. One whose driver domain
does not run, or whose disk is not there yet (an encrypted dataset without
its passphrase), is not started, and the output says why. After that the
guest says "starting..." and is asked every 10 seconds until it answers. The
host needs 0.9.181, and so does a guest's host at another control center,
where this is done at that center. Nothing here ever stops a guest.

### Snapshots before a release upgrade

A host can have a ZFS snapshot taken before its release upgrade (`U`, `B`
in the overview, `--run=release-upgrade`): `SNAPSHOT="release"` in its
settings.

- A host whose `/` is on ZFS takes it itself, also when the release
  upgrade is started by hand on it: of the dataset of `/` and those
  mounted on `/boot`, `/etc`, `/usr`, `/opt`, `/var` and `/var/lib`.
  Nothing is to be set for that (since 0.9.156; `r` on the host once
  after the update). Data such as `/home` is not among them: name what
  you want instead in `SNAPSHOT_DATASETS`, the system's own too. A
  `snap=` on the host's line goes before what is found.
- A guest has no ZFS of its own as a rule. With `SNAPSHOT_DATASETS` empty,
  `deploy.sh` has the snapshot taken on the host that holds them before
  it starts the upgrade, and leaves the guest a note that says so:
  - a Proxmox VE VM or container: on its Proxmox VE host, with `qm
    snapshot` or `pct snapshot` (all its disks and its configuration);
  - a Xen guest: on its dom0, the ZFS volumes its disks are on; a disk a
    driver domain serves on that driver domain, when it is a host of the
    hosts file;
  - anywhere else: `snap=NAME:DATASET[,DATASET]` on the guest's line in
    the hosts file names the host and the datasets (or devices) there.

```
web   root@10.0.0.20   snap=zfshost:tank/vm/web,tank/vm/web-data
```

Which host a guest is on is what the overview shows, from what each host
said when it was last asked (`--refresh`, `r`): the guests running there
at that moment. A host that is stopping its guests to reboot keeps those
it had until it answers from its next boot (since 0.9.170). A guest that
was down then, or was made since, is not
known as its guest. So `deploy.sh` asks the hosts that can hold guests (a
Xen dom0, a Proxmox VE host, a host that named guests) again by itself
when it matters and a host of the run is not known as a guest of any:

- before a release upgrade of a host that wants a snapshot it does not
  take itself (here also the hosts that were never asked yet);
- after a deploy that turns the snapshot on (`z`);
- after the first deploy to a host that is new here.

The output says so ("Not known as a guest of a host: NAME. Asking the
hosts that can hold guests again"). That only reads their status, nothing is
installed on them, and it is not done for a router. A guest is found by its name: the
host is named like the guest there, like `GUEST-HOST`, or has the guest's
name as the first label of its address. One that is called something
else there is still not found, and the message names who was asked:
`snap=NAME:GUEST` on its line then names the host and what the guest is
called there. `on=-` on a line says the host is no guest of a host here,
and nobody is asked for it.

The snapshots are named `autoupgrade-YYYYMMDD-HHMMSS` (UTC), the
newest `SNAPSHOT_KEEP` (3) of each dataset or guest stay, and every one
younger than `SNAPSHOT_KEEP_DAYS` (7) however many there are (several
release upgrades in a day each make one, and a fault found after the
last may have come with the first; 0 for none), nothing else is
ever removed. When no snapshot could be taken the output says why, and
`SNAPSHOT_REQUIRED` on the guest decides: `yes` (the default) stops the
release upgrade, `no` goes on with a warning. `autoupgrade
--release-upgrade` typed on a guest in a terminal says that no snapshot
will be taken and asks `Continue anyway? [Y/n]`.

Through the gate (a control center without root, the web) it is the
same: the host that holds the disks is asked through its gate (`au
--snapshot`), and the guest is told with the install. All three need
0.9.28: the guest, the host that holds its disks, and the signed build
that is deployed from the control center.

Swap is left out: a volume found as a guest's disk whose dataset name
has `swap` in it gets no snapshot, and the output says "left out
(SNAPSHOT_EXCLUDE on HOST)". `SNAPSHOT_EXCLUDE` on the host that holds
the disks changes the patterns (`*swap*` by default, empty for none). A
dataset named as such, in `SNAPSHOT_DATASETS` or with `snap=`, is always
taken.

A disk of the machine given to the guest whole (`phy:/dev/disk/by-id/...`,
a pool of the guest's own on it, say) is left out too: it is no volume
the host could snapshot, and the output says "left out: a disk of its own
on HOST, passed through whole". The other disks are taken; the guest
looks after what is on such a disk. A disk that is neither on ZFS nor a
disk of the machine (an LVM volume, a file elsewhere) is still a failure.

In the overview:

- The SNAP column says `on`, `off` or `-` (the host has not said yet). On
  is green when it is known who takes the snapshot: the host itself (it
  names datasets), the host it is a guest of (also one that `on=` puts
  under a Xen dom0 or a Proxmox VE host), or the one `snap=` names.
  It is yellow, with a note, when nobody is.
- The details of a host (`i`, or its panel in the web) say what is in
  such a snapshot and what is not, as all the rules together give it:
  "In it" each dataset and the host it is on, "Left out" with the pattern
  of `SNAPSHOT_EXCLUDE` that leaves it out or as a disk passed through
  whole, "Not in it" what else is mounted from ZFS on a host that takes
  its own, and "Problem" what makes the snapshot fail (a dataset that is
  not there, a disk that is not on ZFS). The box before a release upgrade
  has the same under each host, with more than three hosts only how many.
  Since 0.9.173, on the host that holds the disks too: deploy to it, then
  `r`. `autoupgrade --snapshot-plan` on a host prints it there.
- `z` turns it on or off on the row's host or the marked ones (a deploy
  that sets `SNAPSHOT`): off when all of them have it on, else on.
- The box that asks before a release upgrade (`U`, `B`) says host by
  host whether a snapshot is taken first: yes in green, no or not known
  in yellow with the reason (off there, nobody known to take it, the host
  has not said, or a signed build from before 0.9.28 through the gate).
- The details (`i`) have a Snapshots part: whether a release upgrade
  takes one, the latest ones with their time (those this control center
  had taken for a guest, with the host they are on, or the host's own),
  the command that goes back to it, and on a host that holds snapshots
  how many of autoupgrade it has. A snapshot the holder no longer lists
  says so.

Rolling back is done by hand, on the host with the snapshot: `zfs rollback
tank/vm/web@autoupgrade-...` with the guest stopped, or `qm rollback`.
`autoupgrade --snapshot [DATASET | DEVICE | GUEST]...` on that host takes
the same snapshot at any time.

### A test notification

```sh
tools/deploy.sh --test-notify st101.valitron.net
tools/deploy.sh --set MAIL_TO=me@example.com --test-notify --all
```

`--test-notify` runs `autoupgrade --test-notify` on the host after the
install and the check: a test email and webhook with the host's current
settings, so it also confirms a `--set` or `--configure` change. When it
does not get through, the closing summary lists the host.

### Running autoupgrade right after the install

```sh
tools/deploy.sh --run vpn-home
tools/deploy.sh --run=dry-run --outdated
tools/deploy.sh --run=reboot-if-needed,no-notify daburk
```

`--run` starts `autoupgrade` on the host as soon as it is installed (after
the check), with any of its options: `dry-run` (all checks, no changes),
`no-reboot`, `reboot-if-needed` (maintenance now: reboot if one is needed,
also outside `REBOOT_WINDOW`), `no-notify`, `verbose`. `--run` alone is an
ordinary run, rebooting as `REBOOT` says. Its report is shown with the
deploy's output and the end line says how it went: `done, autoupgrade:
upgraded`, `reboot pending` (scheduled, or left for you with
`no-reboot`), `ok, nothing to do`, `action needed`
(listed with the problems at the end) or `failed` (the deploy then exits 1).
A run that reboots the host ends the connection, often in the middle of
shutting the Xen domains down when a driver domain carries the network;
once it said `Result: REBOOTING` that counts as `done, autoupgrade:
rebooting`, not as a failure.

`--run=...,wait` follows the host through that reboot: deploy asks every
15 seconds until the host answers with a new boot id, then until its
post-boot report is written, shows the report and ends with `rebooted,
BOOT OK` (or BOOT PROBLEM / BOOT FELL BACK, which count as problems). A
host whose firmware takes long to start is waited for up to
`--reboot-wait` minutes (30 by default). The waiting needs ssh to log in
with a key, as nobody is asked for a password meanwhile.
With several hosts the runs go in parallel like the installs, 3600 seconds
at most each unless `--timeout` says otherwise.

`--configure` asks after **Apply and install** is confirmed: a box with
"Install what the notifications need" (checked), "Run autoupgrade now" and
its options to check (Up and Down to move, Space to check, Enter to go on,
Esc to install without a run).

### Tools the notifications need

Email (other than `MAIL_TRANSPORT=sendmail`) and webhooks need `curl`;
email straight to the MX servers without `DOH_URL` also needs a DNS tool.
After the install and configuration deploy runs `autoupgrade
--install-deps`, which installs what is missing with the platform's package
manager (`apk add curl bind-tools`, `apt-get install curl dnsutils`,
`pacman -S curl bind` with the PiKVM root remounted read-write; on diskless
Alpine also into the apk cache, and the deploy's `lbu commit` keeps it). It
says nothing when nothing is missing. `--no-deps` leaves it out; on a host
`autoupgrade --install-deps` does the same by hand.

### Where it is installed

Every install and uninstall from `tools/deploy.sh` is noted in
`deployments.log` next to the caches (above; set `DEPLOY_LOG` to keep it
elsewhere): the time in UTC, the host, the action
(install, install+configure, uninstall), ok or FAILED, the version, and the
kind of system ("Alpine Linux v3.24, root on disk, Xen guest (PVH)").

```sh
tools/deploy.sh --list
```

shows the latest run of every host, the ones whose last successful run
removed autoupgrade as `removed`. On a terminal the version is green when
it is this checkout's, yellow when it is an older one and red for a removed
host.

The `--configure` menu shows the same in its "Program:" line. Before
installing, each deploy also prints the version found on the host:
green when it is the same as the build being deployed, yellow for another
one, red when autoupgrade is not installed there yet.

### Interactive configuration

The first page of `--configure` starts with an overview of the host,
updated as settings are changed in the session:

- Program: the installed version (colours as above)
- Email: green when mail is set up (MAIL_TO, and for submission an
  SMTP_PASSWORD), yellow when something is missing or mail goes straight
  to the MX servers because no password is set, red when MAIL_TO is empty
- Schedule: green when it runs daily and reboots by itself inside
  REBOOT_WINDOW, yellow when REBOOT is notify or never, the run time is
  outside the window or the window is closed (it then never reboots by
  itself), red when not scheduled

`--configure` opens menus over the host's current settings (one host per
run):

```sh
tools/deploy.sh --configure root@10.0.0.5
```

```
== autoupgrade on root@10.0.0.5 ================================
    1) Reporting                    email, mail server, webhook
    2) Schedule and reboots         daily run time, reboot policy and window
    3) Updates                      packages, service restarts, Docker, release upgrades
    4) Kernel and boot              kernel checks, fallback, diskless, Xen
    5) Disk space and logs          free space limits, log retention

    r) Review changes
    a) Apply and install
    q) Quit without changes
```

On a terminal the menus are drawn in a full screen frame, in the same style
as the f5rbac BIG-IP tool: the title sits in the top border (with
`[2 changed]` once something is changed), the key help in the footer, the
selected row in reverse video and changed settings in green. Up/Down,
PgUp/PgDn and Home/End move, Enter opens, `q` or Esc goes back (quits in
the main menu), `/` jumps to a setting by name. A value opens with its current
text in the line: Left/Right and Home/End (Ctrl-A/Ctrl-E) move the cursor,
so a single character can be changed, Backspace and Delete remove, Ctrl-U
clears, Ctrl-K cuts to the end; Enter saves, Esc goes back without
changing it. The same editing works in every question, also in the
numbered menus on a terminal. Times can be typed as `3:15` or `03:15`,
windows as `0:00-9:00`; they are written as HH:MM. Questions such as Apply and
Quit come up as boxes answered with `y` or `n`. Only the rows that changed
are written to the terminal, so it stays quick over a slow link. Box
drawing characters are used in a UTF-8 locale, plain ASCII otherwise or
with `DEPLOY_ASCII=1`; `NO_COLOR` drops the colours and keeps bold.

When the input is not a terminal (or with `DEPLOY_PLAIN=1`) the same menus
are numbered lists read line by line, which also makes them scriptable; `a`
applies there without a question.

- the host is looked at first: the main screen says what it is (for
  example "Alpine Linux v3.24, root on disk, Xen guest (PVH)") and leaves
  out the settings that cannot apply there, the Diskless Alpine section
  on a host with its root on disk, Xen dom0 on a guest or bare metal, Xen
  guest on a dom0 or bare metal, and lists what it left out
- the current values are read from the host first (example defaults for
  keys it has not set); every list shows them, changed ones with `*`
- Reporting has submenus (Email, Mail server with the password, Webhook,
  Network and delivery); topics with one section open it directly
- choosing a setting shows its explanation; Enter keeps the value, `-`
  empties it, fixed choices (`REBOOT`, `MAIL_LEVEL`, ...) are a list of
  their values with the current one selected, `WEBHOOK_HEADERS` takes `\n` between headers. Values are checked
  with autoupgrade's own validation and asked again when refused
- the main menu and the question before installing show whether the
  program on the host is older than this build, the same, or not installed
- `DISKLESS_STAGING` offers `auto`, `ram`, `media` and the writable disk
  filesystems mounted on the host, with their free space, or "Type a path..."
- `SMTP_USER` and `MAIL_FROM` offer the addresses already entered: the
  login can be the same as `MAIL_FROM` (empty) or any `MAIL_TO` recipient,
  the sender any recipient, or "Type another..."
- `SMTP_PASSWORD` is typed without echo, spaces are removed
- "Daily run time" (under Schedule and reboots) changes the cron/timer
  time or turns it off
- `r` lists the changes as old -> new; `a` applies only the changes (like
  `--set`) and installs; `q`, or the end of the input, changes nothing

Colors are used on a terminal unless `NO_COLOR` is set.

Per-host files work well for several hosts. The repository ignores
`hosts/`, so they are never committed:

```sh
mkdir -p hosts && chmod 700 hosts
# hosts/eaglesoft.conf      full autoupgrade.conf for that host
# hosts/eaglesoft.secrets   SMTP_PASSWORD="..."  (chmod 600)
tools/deploy.sh --config hosts/eaglesoft.conf --secrets hosts/eaglesoft.secrets root@eaglesoft
```

The script, example files, init files and the tools go as a tar stream
through one ssh connection into a private temporary directory on the host,
where `tools/install.sh` and `tools/configure.sh` run; the directory is
removed afterwards. The host only needs `sh` and `tar` (busybox is enough).
The remote user is root or a user allowed to use sudo. The deploy runs
without a terminal, so that user needs NOPASSWD sudo: that is as good as
root on the host, so give it only to a key-only account kept for this.

## Build by hand

On any machine with the repository:

```sh
make dist          # writes dist/autoupgrade (one self-contained file)
make test          # optional: the test suite
```

Copy `dist/autoupgrade` and the repository's `etc/` and `tools/` to the
host, or run the install from a checkout on the host itself.

## Install

As root, from the repository:

```sh
make install       # same as tools/install.sh
```

This installs:

| File | Purpose |
|---|---|
| `/usr/local/sbin/autoupgrade` | the script |
| `/etc/autoupgrade/autoupgrade.conf` | your configuration, created once from the example, never overwritten |
| `/etc/autoupgrade/autoupgrade.conf.example` | all settings with their defaults, refreshed on every install |
| `/etc/autoupgrade/secrets.example` | template for passwords and tokens |
| `/etc/autoupgrade/hooks/*.d/` | empty hook directories |

and, depending on the init system:

**systemd (Debian, Proxmox VE, PiKVM)**

| Unit | What it does |
|---|---|
| `autoupgrade.timer` | starts `autoupgrade.service` daily at 03:15 plus up to 30 random minutes; runs missed while the host was off are made up at the next boot |
| `autoupgrade.service` | one run; exit codes 10, 20 and 30 count as success because they are results, not errors |
| `autoupgrade-postboot.service` | `autoupgrade --post-boot` once per boot after the network is up |

**OpenRC (Alpine)**

| File | What it does |
|---|---|
| `/etc/crontabs/root` | `15 3 * * * /usr/local/sbin/autoupgrade`; crond is added to the default runlevel |
| `/etc/init.d/autoupgrade-postboot` | runs `--post-boot` in the background after `POSTBOOT_DELAY` seconds, added to the default runlevel |
| `/etc/conf.d/autoupgrade-postboot` | `POSTBOOT_DELAY` (default 60) |

`--post-boot` does nothing on an ordinary boot except send notifications that
are still waiting in the spool.

Options:

```sh
tools/install.sh --no-schedule     # install, but no timer / cron entry
tools/install.sh --uninstall       # remove script, units, init script, cron line
DESTDIR=/tmp/stage INIT=openrc tools/install.sh   # stage files only
```

Uninstalling keeps `/etc/autoupgrade` and `/var/lib/autoupgrade`.

### PiKVM

The root filesystem is read-only. The installer runs `rw` before and `ro`
after. During runs autoupgrade does the same around the upgrade; `--check`
works without remounting.

### Diskless Alpine

The installer adds the script to lbu (`lbu include`). Commit once so it
survives a reboot:

```sh
lbu commit
```

`tools/deploy.sh` does this for you: on a diskless host every install,
configuration change and uninstall ends with `lbu commit`. That commits
all pending changes on the host, not only the ones made by the deploy;
`--no-lbu-commit` leaves them uncommitted.

`/etc/autoupgrade`, `/etc/init.d/autoupgrade-postboot` and the crontab are in
`/etc` and therefore already part of the apkovl.

### Bash completion

The installer puts a completion file into
`/usr/share/bash-completion/completions/autoupgrade` (on diskless Alpine it
is added to lbu), so a deploy brings it too. It needs the
`bash-completion` package on the host and completes the options and the
file after `--config` and `--decompress-kernel`.

For `tools/deploy.sh` on your own machine there is
`tools/deploy-completion.bash` (the client install puts it in place for
`autoupgrade-deploy`). Load it from `~/.bashrc`:

```sh
. ~/git/EvTheFuture/AutoUpdate/tools/deploy-completion.bash
```

or link it where bash-completion loads it on demand:

```sh
ln -s "$PWD/tools/deploy-completion.bash" ~/.local/share/bash-completion/completions/deploy.sh
```

It completes the options (read from `deploy.sh --help`, so new ones come
along), the host names of the hosts file and the deployment log, the
`--run=` options as a comma list, `--route`, `--exclude`, the setting names
after `--set`, the secrets after `--secret` and `--ask-secret`, and files
after `--config` and `--secrets`.

## First steps

1. Edit `/etc/autoupgrade/autoupgrade.conf`: at least `MAIL_TO` if you want
   email, see [configuration.md](configuration.md).
2. `autoupgrade --check` - everything is reported, nothing is changed.
3. `autoupgrade --test-notify` - sends a test email/webhook and shows each
   step.
4. `autoupgrade --dry-run` - a full run that stops before the upgrade.
5. Leave `REBOOT="notify"` until a few runs went well, then consider
   `REBOOT="auto"` per host.

## Scheduling without the installer

Any scheduler works. The script takes its own lock, so overlapping starts
simply exit with code 2. Schedule the run inside `REBOOT_WINDOW` if it should
also reboot, and run `autoupgrade --post-boot` once after each boot.
