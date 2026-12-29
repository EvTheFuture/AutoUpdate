# The gate: reaching hosts without root

By default `tools/deploy.sh` reaches a host as root (or as a user with
sudo without a password), and whoever holds that ssh key can do anything
there. The gate is the other way: after one deploy as root, a control
center reaches the host as a user that can do nothing but run
`/usr/local/libexec/autoupgrade-gate`, which takes a few requests from a
fixed list. Such a control center can refresh, run, reboot and update
autoupgrade, but it gets no shell and cannot install code of its own.

It is meant for two machines:

| Machine | Holds | Does |
|---|---|---|
| where you build (a laptop) | root ssh keys to the hosts, the key builds are signed with | the first deploy of a host, repairs, a shell; signs builds |
| the control center (a server) | only its own key, which the hosts tie to the gate | everything else |

Both can be the same machine while trying it out.

Status: the gate carries a refresh, the single actions (reboot, cancel a
reboot, reboot now, start waiting Xen guests, test notification) and a
deploy with settings and a run, also a release upgrade with the snapshot
of a guest taken first on the host that holds its disks, and hosts behind
jump hosts (`via=`), and backups (since 0.9.50: the settings, the boot
medium of a diskless host, the LVM volumes of its boot device). Not
through the gate yet: logs, sending a backup back (`--restore`), the full
screen configure. Never through it: a shell, removing
autoupgrade, whole configuration files. `deploy.sh` says so when asked
for one of these with `ACCESS=gate`.

## What is on a host

The first deploy with `--gate` makes, and a deploy with `--uninstall`
removes:

- A user, `autoupgrade` unless named otherwise, without a password. Its
  home is `/etc/autoupgrade/gate`, owned by root: the user cannot change
  its own `authorized_keys`. `/etc` is kept on diskless Alpine (the deploy
  ends with `lbu commit`) and on PiKVM.
- One line per client in that `authorized_keys`:

  ```
  restrict,command="/usr/local/libexec/autoupgrade-gate" ssh-ed25519 AAAA... cc
  ```

  `command=` makes sshd run the gate whatever the client asks for,
  `restrict` turns off forwarding, a terminal and the agent. `from=` is
  there only when addresses are given for a key (`GATE_FROM`, or before
  the key in `gate_clients`): which address a host sees depends on the
  route to it, so by default nothing is set and a firewall on the host
  says who reaches its sshd.
- One rule for doas or sudo, whichever the host has (doas is installed on
  Alpine, sudo on Debian, Proxmox VE and PiKVM when neither is there). It
  is checked (`doas -C`, `visudo -c`) before it is put in place:

  ```
  permit nopass autoupgrade as root cmd /usr/local/libexec/autoupgrade-gate-root
  autoupgrade ALL=(root) NOPASSWD: /usr/local/libexec/autoupgrade-gate-root
  ```

  A setuid script is not possible: Linux ignores the setuid bit on
  scripts.
- `/etc/autoupgrade/allowed_signers`: the public key builds must be signed
  with.

There is no new service and no new port: sshd is the listener.

## What the gate takes

A request is the command of the ssh call, a few words:

| Request | Does |
|---|---|
| `caps` | says what this gate knows (`gate=1 caps=caps,info,au,install,snapshot,watch,backup,wg,log`); needs no root |
| `watch STEP` | the measurements of the host for the live view, a line every STEP seconds (1 to 60); needs no root |
| `wg` | its WireGuard interfaces and their peers as the WireGuard watchdog last wrote them down (`IF.show`, without the private and preshared keys), each field checked; needs no root |
| `backup settings SUM` | the settings of the host on stdout, as `--backup` keeps them: `/etc` and the package lists, what `BACKUP_PATHS` names, or the apkovl of a diskless one. SUM is the sum of the backup the control center has (64 hex digits, `-` for none): the same means nothing is sent |
| `backup medium SUM LOOK` | the boot medium of a diskless Alpine and what is known of its device; LOOK `1` only says what is there (the medium, the volumes), `0` sends it |
| `backup extra look`, `backup extra take PATH SUM` | the paths `BACKUP_EXTRA` names in the host's own settings with their size, or one of them as a `tar.gz` (nothing when its sum is SUM, `-` for none). A path that setting does not name is not read |
| `backup volume VG/LV MB` | one LVM volume as partclone reads it, from a snapshot of MB MiB (16 to 1048576) that is removed after. Only a volume whose volume group has a physical volume on the boot device: nothing else of the host is read this way |
| `info` | what a refresh asks: the version, the kind of host, the schedule, the `#info` line |
| `log list`, `log get NAME` | the files of autoupgrade's own log directory (`/var/log/autoupgrade`, or `/run/autoupgrade/log` where the logs are kept there): `#logs DIR` and a line `EPOCH BYTES NAME` each, the newest first, or one of them. Plain files with names of letters, digits and `. _ -` only: a path, a hidden file, a directory and a link are refused, so no other file of the host can be read this way. The logs hold what a run printed (packages, checks, the address the report was mailed to), no passwords |
| `au MODE` | one mode of autoupgrade: `--check`, `--status`, `--test-notify`, `--install-deps`, `--fallback-entry`, `--reboot`, `--reboot=force`, `--cancel-reboot`, `--reboot-now`, `--xen-start-waiting` |
| `au --guest-start NAME...` | guests of this host started by name (letters, digits and `. _ -` only, at most 32), nothing else: the host finds the configuration that has the name itself, and leaves one that runs alone |
| `au --snapshot [WHAT...]` | a snapshot of what is named: datasets, devices or guests (letters, digits and `. _ : / -` only, at least one and at most 16). It makes snapshots named `autoupgrade-...` and removes none but older ones of that name beyond `SNAPSHOT_KEEP`. This is how a release upgrade from the control center has the snapshot of a guest taken on the host that holds its disks |
| `watch [STEP]` | the measurements of the host, a line every STEP seconds (1 to 60): time, load, CPU, memory, disks (percent used, size, used and free, read-only or not; not the images that are always full), network rates, the WireGuard interfaces (up or not from `/sys`; handshake age, peers and the watchdog's word from the watchdog's state), on a Xen dom0 its guests (state, processors, memory, from the file its `autoupgrade-xen` service writes) and on a host that serves devices to guests what each sends, receives, reads and writes there (`/proc/net/dev`, `/sys/bus/xen-backend`). Served by the gate itself as the restricted user, without root; it reads `/proc`, `/sys`, `df`, a file of the WireGuard watchdog and one of the dom0's service. Ends after ten minutes. For the live view of the web page and `autoupgrade-deploy --watch NAME` |

The three `backup` requests run files of the installed build as root
(`/usr/local/libexec/autoupgrade-host-backup-settings`, `-medium`,
`-volume`), the same scripts a control center with root sends. They
read; the only thing they change on a host is the LVM snapshot of a
volume, which they remove. What they send holds the secrets of the
host (`/etc`, the apkovl): whoever has the gate's key can fetch them,
which is what a control center that keeps the backups needs. Root's
private ssh keys are not among them (`/root/.ssh`: only `authorized_keys`,
`known_hosts` and `config`), except in the apkovl and the boot medium of a
diskless Alpine, which are sent as they are. A host
with an older build answers that its gate serves no backups yet.
| `install WORD...` | a signed build on stdin, installed when its signature verifies |

The gate has two halves. `autoupgrade-gate` runs as the restricted user,
refuses a request with any character outside letters, digits and
`. _ : = , @ / + -`, and hands the rest to `autoupgrade-gate-root`
through doas or sudo. That half runs as root, checks every word again and
starts what was asked for with an environment of its own. Nothing of a
request is evaluated by a shell. A refusal ends with exit code 64 and a
line that starts with `gate: refused:`.

### An install

Whoever can replace a program that runs as root is root. So an update
through the gate is only possible with a build you signed:

1. `deploy.sh --sign` (where you build) makes an archive of the build
   with a `BUILD` file (version, a time stamp) and signs it with
   `ssh-keygen -Y sign`, namespace `autoupgrade-build`.
2. The control center sends that archive as it is, its signature, the
   settings as plain text and what to do as words (`check=1`,
   `run=dry-run`, `sched=04:30` ...).
3. On the host the root half checks the signature against
   `allowed_signers` (`ssh-keygen -Y verify`) before anything is
   unpacked, and refuses a build that is older than the one the host has
   (an old build, signed once, may have faults that were mended since).
4. `tools/gate-install.sh` of the verified build checks the words and the
   settings and starts the normal install.

Settings: only names the build knows, and the host writes them itself as
`KEY="value"` with everything a shell would act on quoted. This matters
because `autoupgrade.conf` is read by a shell, as root: a value like
`$(command)` stays a value. `BACKUP_PATHS` and `BACKUP_EXTRA` (which
files a backup reads) are changed by a root deploy only.

The host needs `ssh-keygen` for the check (`openssh-keygen` on Alpine,
`openssh-client` on Debian); it is there wherever the OpenSSH server is.

## Setting it up

The short way, where you build:

```
tools/deploy.sh --gate-setup
```

It shows what is there and asks for what is missing, one step after
the other: the key builds are signed with (made on a yes, with or
without a passphrase) and the control center (asked over ssh for its
key; one is made there on a yes, or this machine's own to try it out).
Nothing is made without a yes, and running it again goes on where it
stopped. `--gate` on a terminal offers it when something is missing, and
so does `A` in the overview. A control center's key it fetches joins the
keys of the gate (`gate_clients`), next to this machine's own; so does the
one `--publish` finds there.

The same by hand:

On the control center, once: its key.

```
ssh-keygen -t ed25519 -N '' -f ~/.config/autoupgrade/gate_key
```

`~/.config/autoupgrade/deploy.conf` there:

```
ACCESS=gate
```

Where you build, once: a key to sign with (it can have a passphrase or be
a hardware key), and `deploy.conf`:

```
ssh-keygen -t ed25519 -f ~/.config/autoupgrade/sign_key
```

```
SIGN_KEY="/home/you/.config/autoupgrade/sign_key"
GATE_PUBKEY="ssh-ed25519 AAAA... you@cc"
```

`GATE_PUBKEY` is the content of `gate_key.pub` of the control center;
without it, this machine's own `gate_key.pub` is let in. Other keys go
in `gate_clients` (see [More than one client](#more-than-one-client)).
`deploy.sh --publish you@cc` signs the build, copies it to the control
center's builds directory (`~/.local/share/autoupgrade/builds`) and
adds the control center's key to `gate_clients` when it is not among
the keys yet.

Then, for each host, where you build (this is the deploy as root):

```
tools/deploy.sh --gate root@192.168.30.10
```

Or in the overview (`tools/deploy.sh --center`): `A` on the row's host,
or on the marked ones (also in the menu, Enter or `x`). The question
names the keys that get in and from where; what `deploy.conf` still
lacks is said instead. The run goes on in the background like `d`, and
`v` shows its output again.

The question before an ordinary deploy or run there (`d`, `u`, `b`, `U`,
`B`) has the same as a box to tick, `[x] Set up the gate on the host`:
ticked when one of the hosts does not have it yet (a refresh tells) and
this machine has what it takes, not ticked when all of them have it;
`g` changes it. The details of a host (`i`) say when it has the gate.
After a change of the keys that get in, tick it by hand or use `A`.

Either way it ends with one line per host:

```
au-host v=1 name=192.168.30.10 addr=192.168.30.10 port=22 user=autoupgrade hostkey=ssh-ed25519:AAAA... sum=1243403577
```

On the control center:

```
autoupgrade-deploy --activate 'au-host v=1 name=...'
```

adds the host to its hosts file and the host's ssh host key to
`known_hosts`, so the first connection asks nothing. The line holds
nothing secret; its last word is a checksum against copy errors. A host
already in the laptop's hosts file keeps its name in the text; `--rename`
on the control center gives it another.

From then on, on the control center:

```
autoupgrade-deploy --refresh
autoupgrade-deploy --center
```

and after each `--publish` of a new build, `d` or `D` there updates the
hosts with it.

## Hosts that are deployed already

The same steps: a `--gate` deploy is an ordinary deploy (the settings of
a host stay) that also sets the gate up, so it can be done host by host,
and root keeps working as before on every one of them.

1. The control center: its key and `deploy.conf` as above, and a copy of
   your hosts file (`~/.config/autoupgrade/hosts.conf`), so groups, `on=`
   and the other options come along. A user in an address (`root@`) does
   not matter there: through the gate it is the restricted user.
2. Where you build: `--publish`, then `--gate` on the hosts (`A` in the
   overview on the marked ones). Try one first.
3. The control center: the texts, all at once. A host that is in its
   hosts file already keeps its line and gets its ssh host key:

   ```
   autoupgrade-deploy --activate -
   ```

   (paste the end of the deploy, then Ctrl-D), and `autoupgrade-deploy
   --refresh` asks them all through the gate.

## Jump hosts

A host behind a jump host (`via=`, `alt-via=`) is reached through the
gate too, with the same key on every hop:

- The jump host is a host of the hosts file, deployed with `--gate`. Its
  gate then lets the keys forward to the hosts right behind it, and
  nowhere else: the deploy works that out from the hosts file (every host
  whose `via=` or `alt-via=` names one of its addresses, `alt=` included)
  and says "forwards to ...". In `authorized_keys` that is
  `restrict,port-forwarding,permitopen="ADDRESS:PORT",...,command=...`:
  still no shell, no command but the gate, no listening.
- So after a host was put behind a jump host, or its address changed:
  deploy the jump host again with the gate (from the machine with root).
  The overview knows when: a host says what its gate forwards to, and
  the question before `d`, `u`, `b` and `D` has the gate box ticked, with
  the host named ("missing or to renew on: ..."), when that is not what
  the hosts file has behind it now, or when its gate is from before this
  was written down. `D` with that box brings every host up to date
  without finding out which ones need it.
- Its sshd has to allow forwarding (`AllowTcpForwarding yes` or `local`;
  Alpine's sshd_config says no).
- The control center comes in as the restricted user of the jump host,
  not as the user that `via=` names.
- A jump host that is no host of the hosts file (a router, OpenWrt say)
  gets a user of its own, so that the control center does not go through
  it as root. From the machine with root:

  ```
  autoupgrade-deploy --jump-setup            # every such jump host of the hosts file
  autoupgrade-deploy --jump-setup root@10.99.90.9
  ```

  It logs in as `via=` names it (root) and runs `tools/jump-setup.sh`
  there: the user `autoupgrade` without a password, its home
  `/etc/autoupgrade-jump` owned by root, and a line per key of the gate
  in its `authorized_keys` that forwards to the hosts behind that jump
  host and does nothing else (a command that does nothing, no terminal,
  a `permitopen=` per host). Dropbear (2022.83 or newer, for
  `permitopen`) and OpenSSH are known; on OpenWrt the home is added to
  `/etc/sysupgrade.conf`. A router that is in the hosts file itself (for
  its upgrades, [openwrt.md](openwrt.md)) is set up the same way. Run it
  again after a host was put behind the
  jump host or a key of the gate changed; `--jump-remove` takes the user
  away.

  It ends with every file it changed on the router and how (the lines
  added to `/etc/passwd`, `/etc/group`, `/etc/shadow` and
  `/etc/sysupgrade.conf`, the `authorized_keys` it wrote), or says that
  nothing had to be changed, and then with all that the setup has on the
  router, whichever run made it; no service is restarted, nothing
  installed. `--gate` on an OpenWrt router sets up the same user and lets
  its keys look at the router and take its backup as well
  ([openwrt.md](openwrt.md)).

  The router's host key gets to the control center as a text: on the
  machine that knows it, `autoupgrade-deploy --host-key-scan ADDRESS` ends
  with a command to paste into the terminal of the control center
  (`autoupgrade-deploy --activate 'au-key v=1 ...'`) and the same text
  alone for its web page (Host keys, Add hosts and keys by their texts).
  `--host-keys` has the texts of all such jump hosts next to the hosts'.

## Host keys

The control center has to know each host's ssh host key before it can
ask it anything (it never accepts one by itself). Two ways:

- From the machine that knows them already (the laptop):

  ```
  autoupgrade-deploy --host-keys [HOST...] | ssh auweb@vm autoupgrade-deploy --activate -
  ```

  A host key alone travels as an `au-key` text (`as=` the name ssh looks
  it up by, the key, a checksum); `--activate` takes it unless another
  key of that kind is known for the name.
  `--host-keys` writes an `au-host` text per host with the key that
  `known_hosts` there has for it, under the name ssh looks it up by
  (`as=` when that is not the address: a host with `alt=`, a host behind
  a jump host). The output can as well be pasted into Add hosts on the
  page, or into `--activate -`.
- On the control center's page: Host keys asks every host at once and
  trusts the keys not known yet that you leave picked (the first key a
  host shows is taken: on a network that is yours). `--host-key-check`
  is the same in the terminal, `--host-key-trust -` takes `HOST SHA256:...`
  lines.
- On the control center itself, host by host: `--host-key-scan HOST`
  shows the keys the host shows now with their fingerprints (SHA256) and whether one is
  known; `--host-key-trust HOST SHA256:...` takes the one with that
  fingerprint after you compared it on the host
  (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`). The page has the
  same as Check host key in a host's details.

A key that differs from the one known is never taken that way: the host
was reinstalled, or it is not the host. Compare, then `ssh-keygen -R NAME`
and take it again. A host behind a jump host is asked through that jump
host, once its gate forwards there; `--host-keys` brings its key along
before that.

## Testing it, and which way is used

`tools/deploy.sh --gate-test [HOST...]` (`T` in the overview) tries the
restricted way in with this machine's key for the gate, whatever
`ACCESS` says: the key and the user half (`caps`), then the root half
(`info`). It says per host what answers and what does not, and changes
nothing.

The GATE column of the overview has the result per host: `ok` after a
test that worked, `fail` after one that did not, `yes` when the host has
the gate and it was not tested from here, `no` when it has none yet, `?`
when the host has not said (refresh it). `no` is what still needs a
deploy with the gate.

The overview's title says how the hosts are reached (`as root`, or
`through the gate as autoupgrade`), the details of a host (`i`) say it
for that host, and so does the `==>` line of a deploy or run. Under `S`,
Hosts are reached, switches the way for the rest of the session without
changing `ACCESS` in `deploy.conf`; `--access gate` does the same for one
call.

## More than one client

The laptop still reaches every host as root, with the keys it has: that
is another user and another `authorized_keys`, which the gate does not
touch. For more keys on the restricted user (a second control center,
or the laptop when it shall also come in the restricted way), where you
build, in `~/.config/autoupgrade/gate_clients`, a line each: the public
key. Addresses before it (`192.168.1.20,10.8.0.0/24 ssh-ed25519 ...`)
let that key in from those only.

```
# the laptop
ssh-ed25519 AAAA... me@laptop
```

In the overview: `S`, Keys of the gate. It lists them, adds one (paste
the web UI's public key; a key without a name gets one), removes one,
and puts them on the hosts: a deploy with `--gate` to every host that
has the gate as the status cache knows it, `g` adds those without it.
On the command line: `--gate-keys`, `--gate-key-add 'ssh-ed25519 AAAA...
web@vm'`, `--gate-key-remove web@vm`; after a change they print the
deploy that puts the keys on the hosts with the gate.

`--gate` installs `GATE_PUBKEY` and then these. The
file is written whole on the host: a key that is no longer named is
gone after the next `--gate` deploy. That deploy needs root: keys
cannot be changed through the gate.

A machine with `ACCESS=root` uses the gate for one call with `--access
gate` (its key is `GATE_KEY`), and the other way round with `--access
root`:

```
tools/deploy.sh --access gate --center
```

## Settings

In `deploy.conf` of a control center:

| Setting | Default | Meaning |
|---|---|---|
| `ACCESS` | `root` | `gate`: reach the hosts through the gate, with `GATE_KEY` and no other key |
| `GATE_KEY` | `~/.config/autoupgrade/gate_key` | this control center's private key |
| `GATE_USER` | `autoupgrade` | the restricted user on the hosts; `gate-user=NAME` on a host's line of the hosts file for one host |
| `GATE_PUBKEY` | the `.pub` of `GATE_KEY` | for `--gate`: the public key of the control center that shall reach the hosts |
| `GATE_FROM` | none | for `--gate`, when wanted: the addresses that key is let in from on every host, with commas (`10.0.0.5,10.99.90.0/24`), as `from=` on its line. Not set: from anywhere, and a firewall on the host narrows it |
| `GATE_CLIENTS` | `gate_clients` next to `deploy.conf` | for `--gate`: a file with more clients, a line each: a public key, with its addresses before it when wanted |
| `SIGN_KEY` | none | the private key builds are signed with; its `.pub` goes to the hosts with `--gate` |
| `SIGN_PUBKEY` | the `.pub` of `SIGN_KEY` | the public key builds are signed with, where the private key is not: a control center checks every build it is given (`--build-take`, Upload on the web page) against it. `--publish` over ssh sets it there when neither is set |

Another user name later is a `--gate` deploy again: it needs root, and
removes the user of before. A name that exists on the host and is not the
gate's is refused.

## What a control center with the gate can still do

It can upgrade and reboot the hosts, change autoupgrade's settings, send
test notifications, and install any build you ever signed that is not
older than the one a host has. It cannot get a shell, run a command of
its own, or read and write files outside what autoupgrade does.

Keep the signing key off the control center: with it, the limit is gone.
