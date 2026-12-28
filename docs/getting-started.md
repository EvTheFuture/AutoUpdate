# Getting started

From nothing to every host upgrading itself, watched from a terminal and
from a web page. It follows one setup: a laptop that has root on the hosts
over ssh, and later a small control center (a VM) that reaches them
without root. Each part stands on its own: stop after part 2 and you have
unattended upgrades; parts 3 to 6 add the restricted way in and the web.

1. [The laptop](#1-the-laptop)
2. [The first hosts](#2-the-first-hosts)
3. [The overview](#3-the-overview)
4. [The restricted way in (the gate)](#4-the-restricted-way-in-the-gate)
5. [The web page on the laptop](#5-the-web-page-on-the-laptop)
6. [A control center of its own](#6-a-control-center-of-its-own)
7. [Day to day](#7-day-to-day)
8. [When something is wrong](#8-when-something-is-wrong)

The short version of this, and of several sites with a central web page,
is [QUICKSTART.md](../QUICKSTART.md). The other documents go deeper:
[installation](installation.md),
[configuration](configuration.md), [the gate](gate.md), [the web](web.md),
[how it works](how-it-works.md).

## 1. The laptop

Alpine here; on Debian `apt install` the same tools and `sudo` for `doas`.

```sh
doas apk add git make openssh-client openssh-keygen python3
git clone https://github.com/EvTheFuture/AutoUpdate.git
cd AutoUpdate
tools/install-client.sh
```

`install-client.sh` installs `autoupgrade-deploy` (the deploy tool and its
overview) and `autoupgrade-web` under `/usr/local`, run as yourself. Your
own files live in:

| File | What it is |
|---|---|
| `~/.config/autoupgrade/hosts.conf` | the hosts, one a line |
| `~/.config/autoupgrade/defaults.conf` | settings every host gets (mail, schedule, ...) |
| `~/.config/autoupgrade/deploy.conf` | settings of the deploy tool itself |
| `~/.local/state/autoupgrade/` | what it learned: status, backups, runs, logs |

The laptop needs root on the hosts over ssh with a key, as today
(`ssh root@host` works without a password).

## 2. The first hosts

Name the hosts in `~/.config/autoupgrade/hosts.conf`:

```
# NAME                 ADDRESS               OPTIONS
nvmehost.valitron.net  root@10.99.90.10      group=xen
ha                     root@10.99.90.21      on=nvmehost.valitron.net
kvm4.valitron.net      root@10.99.90.104     group=kvm
```

`group=` puts hosts together in the overview, `on=` puts a guest under the
host it runs on (Xen and Proxmox guests are also found by themselves).
[installation.md](installation.md#hosts-file-jump-hosts-and-updating-all-of-them)
has the other options (ports, jump hosts, a second address).

What every host should get, in `~/.config/autoupgrade/defaults.conf`, for
example:

```
MAIL_TO="you@example.org"
SCHEDULE="03:15"
REBOOT_WINDOW="03:00-05:00"
```

[configuration.md](configuration.md) lists every setting. Then deploy to
one host and look at its first report:

```sh
autoupgrade-deploy --run kvm4.valitron.net
```

It builds autoupgrade, installs it there with your settings, schedules the
daily run and runs it once now, with what it would upgrade, the disk space
it needs and whether a reboot is coming. When that looks right, all of them:

```sh
autoupgrade-deploy --all
```

From now on every host upgrades itself once a day and mails you when
something needs you.

## 3. The overview

```sh
autoupgrade-deploy --center
```

The hosts as a tree with their state: system, version, the next and the
last run, uptime, backup, and notes in yellow (a look) or red (needs you).
`?` lists every key; the ones used most:

| Key | |
|---|---|
| arrows, Space | move, mark hosts |
| `i` | the details of a host |
| `r`, `R` | ask the row's (or marked) hosts again, or all of them |
| `d` | deploy |
| `u`, `b` | run now; `b` reboots afterwards when needed |
| `e` | the settings of a host |
| `v` | the runs started from here, and their output; with several hosts a list of them: Enter on one shows its live output, Left and Right there go to the other hosts |
| `S` | the hosts file, the common settings, the program's settings |

A run started with `d`, `u` or `b` goes on in the background; `v` shows it
again.

## 4. The restricted way in (the gate)

So far everything reaches the hosts as root. The gate lets a control
center reach them as a user that can only do what autoupgrade does
(refresh, run, reboot, deploy builds you signed), never get a shell. The
laptop keeps root. [gate.md](gate.md) has the details.

**Once, on the laptop:**

```sh
autoupgrade-deploy --gate-setup
```

It makes the key builds are signed with and the laptop's own key for the
gate, each only after you say yes, and stores them in `deploy.conf`.

**Per host:** in the overview, mark the hosts and press `d`. The question
has a box, `[x] Set up the gate on the host`, ticked for hosts that do not
have it yet. Or `A` for the gate alone (with a deploy).

**Check it:** mark the hosts and press `T`. The GATE column says per host:

| GATE | |
|---|---|
| `ok` | its test from here worked |
| `fail` | it did not: `T` says why |
| `yes` | set up, not tested from here yet |
| `no` | not set up: deploy it with the box ticked |
| `?` | the host has not said yet: `R` |

## 5. The web page on the laptop

```sh
autoupgrade-web --add-user masa        # once; a password of 10 characters or more
autoupgrade-web                        # then http://127.0.0.1:8480/
```

The page shows the overview live (no reloads), the details of a host, the
runs with their output, and starts refresh, deploy, run, reboot and
backup; what changes a host asks for your password again. It uses the
laptop's hosts file and reaches the hosts as the laptop does. Ctrl-C stops
it. To try it through the gate instead:

```sh
DEPLOY_ACCESS=gate autoupgrade-web
```

Then only hosts with `ok` in the GATE column can be reached.

## 6. A control center of its own

A VM that runs the page all the time and reaches the hosts only through
the gate. It never gets root keys. Here it runs as its own user, `auweb`;
any user but root will do.

**On the VM, as your admin user:**

```sh
doas apk add git openssh-client openssh-keygen python3
doas adduser -D -s /bin/sh auweb
echo 'auweb:*' | doas chpasswd -e       # no password, but not locked for ssh keys
git clone https://github.com/EvTheFuture/AutoUpdate.git
cd AutoUpdate
tools/install-client.sh --service
doas sed -i 's/^AUTOUPGRADE_WEB_USER=.*/AUTOUPGRADE_WEB_USER="auweb"/' /etc/conf.d/autoupgrade-web
```

**On the VM, as `auweb`** (`doas su -s /bin/sh - auweb`):

```sh
mkdir -p ~/.config/autoupgrade ~/.ssh
chmod 700 ~/.config/autoupgrade ~/.ssh
ssh-keygen -t ed25519 -N '' -C "auweb@$(hostname)" -f ~/.config/autoupgrade/gate_key
echo 'ACCESS=gate' >>~/.config/autoupgrade/deploy.conf
```

Let the laptop in, so it can hand over the hosts and the builds: append the
laptop's public key (`~/.ssh/id_ed25519.pub` there) to `~auweb/.ssh/authorized_keys`
and `chmod 600` it.

**On the laptop:** the hosts file, the host keys it trusts (only those
of the hosts, under the names ssh looks them up by), then a signed build,
which also takes the VM's gate key along:

```sh
scp ~/.config/autoupgrade/hosts.conf auweb@vm:.config/autoupgrade/
autoupgrade-deploy --host-keys | ssh auweb@vm autoupgrade-deploy --activate -
autoupgrade-deploy --publish auweb@vm
```

`--publish` adds the VM's key to the keys of the gate, next to the
laptop's own. Put the keys on the hosts: in the overview `S`, Keys of the
gate, Put them on the hosts (`g` takes the hosts without the gate along).

**On the VM, as `auweb`:**

```sh
autoupgrade-deploy --gate-test          # "the gate works" for every host
autoupgrade-deploy --refresh
autoupgrade-web --add-user masa
```

**On the VM, as your admin user:**

```sh
doas rc-update add autoupgrade-web default
doas rc-service autoupgrade-web start
```

It listens on the VM itself only for now. From the laptop or the phone:

```sh
ssh -L 8480:127.0.0.1:8480 you@vm       # then http://localhost:8480/
```

Hosts behind a jump host (`via=`, `alt-via=`): deploy the jump host itself
with the gate box ticked from the laptop, after the hosts behind it are in
its hosts file; its gate then forwards to those hosts and nowhere else.
A jump host that is no autoupgrade host (an OpenWrt router):
`autoupgrade-deploy --jump-setup` on the laptop makes a user there that
can only forward to the hosts behind it ([gate.md](gate.md#jump-hosts)).

## 7. Day to day

- **Nothing to do** most days: the hosts upgrade themselves and mail what
  needs you. The overview or the page shows the state of all of them.
- **A reboot waiting**: autoupgrade reboots in the reboot window, or `b` /
  Run, reboot if needed, or Reboot on the page.
- **A new version of autoupgrade**: on the laptop `git pull`,
  `tools/install-client.sh`, then `d` on the hosts (every version number
  is new; the overview shows hosts with an older one). For the control
  center: `autoupgrade-deploy --publish auweb@vm`, after which it can
  deploy that build through the gate too. Without ssh to it: `Y` in the
  overview signs the version and copies it as one text, and Build on the
  page takes it (paste, or choose the `.aubuild` file); then filter Older
  version, pick all shown, deploy.
- **A new host**: add its line to `hosts.conf` on the laptop, `d` it with
  the gate box ticked, copy the `au-host ...` line the deploy ends with,
  and on the VM `autoupgrade-deploy --activate 'au-host ...'`, or paste it
  in Add hosts on the page.
- **A release upgrade** (Alpine 3.24 to 3.25, Debian 13 to 14): never by
  itself; `U` in the overview when you choose.

## 8. When something is wrong

| What you see | What to do |
|---|---|
| `unreachable` | the host is down, or ssh to it does not work from this machine: `ssh root@ADDRESS` |
| `s` gives a shell, but `d` ends with "Timeout, server ... not responding" | packets of some sizes are lost, often an MTU that is not the same everywhere: [how to find it](reference.md#a-shell-works-a-deploy-does-not) |
| a deploy stops at once with a setting | the box says which and offers to move a setting of the tool out of `defaults.conf` |
| `fail` in GATE | `T` says why: the key is not let in (deploy with the box ticked), or the gate cannot start (deploy this version) |
| "host key not known yet" on the VM | Host keys on the page: trust the keys it lists, then Refresh. Or from the laptop: `autoupgrade-deploy --host-keys \| ssh auweb@vm autoupgrade-deploy --activate -` (the VM's autoupgrade-deploy must be this version) |
| `install-client.sh`: may not use sudo | run it as your admin user: it installs for every user, the service account included |
| "changed" host key | the host was reinstalled, or it is not the host: compare on the host itself, then `ssh-keygen -R NAME` where it was known; the page never replaces a key |
| the page says "the control center does not answer" | `autoupgrade-web` is not running, or the ssh tunnel is closed |
| the page asks for the password again | for anything that changes a host; for two minutes after it is not asked again |
| a run failed | `l` in the overview, or the log on the page: the report names what failed and what to do |
| PiKVM upgrade failed | it is upgraded with `pikvm-update`; its own words are in the report |

The audit log of the page is `~/.local/state/autoupgrade/web-audit.log`,
the log of every deploy `~/.local/state/autoupgrade/deployments.log`.
