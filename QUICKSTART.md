<!--
Keep this file in step with the code: a change to a command, option, key,
file or default named here updates this file in the same commit.
-->

# Quickstart

Three setups, each built on the one before. Pick the one you need and stop
there:

| | Setup | You get |
|---|---|---|
| A | [Terminal only](#a-terminal-only) | every host upgrades itself; you watch and act from a terminal on your laptop |
| B | [Terminal and web](#b-terminal-and-web) | a small control center (a VM) with the web page, reaching the hosts without root |
| C | [Several sites, one central web page](#c-several-sites-one-central-web-page) | a control center per site, all shown and commanded from one central web page, backups kept at each site |

The commands are for Alpine; on Debian use `apt install` and `sudo`.
[docs/getting-started.md](docs/getting-started.md) explains A and B at
more length, [docs/centers.md](docs/centers.md) explains C.

## A. Terminal only

```
laptop (root over ssh) ---> host, host, host ...
```

**1. Install on the laptop**, as yourself:

```sh
doas apk add git make openssh-client openssh-keygen python3
git clone https://github.com/EvTheFuture/AutoUpdate.git
cd AutoUpdate
tools/install-client.sh
```

This gives you `autoupgrade-deploy` and `autoupgrade-web` in
`/usr/local/bin`. The laptop needs root on the hosts over ssh with a key
(`ssh root@HOST` works without a password).

**2. Name the hosts** in `~/.config/autoupgrade/hosts.conf`, one a line:

```
# NAME       ADDRESS            OPTIONS
dom0         root@10.0.0.10     group=xen
ha           root@10.0.0.21     on=dom0
nas          root@10.0.0.30
```

`group=` groups hosts in the overview (`group=eu/fra1`: a group inside a
group), `on=` puts a guest under its host. `tags=kvm` marks what goes
across the groups: `F` shows only those, and `@kvm` or `@eu` stands for
the hosts on the command line.

**3. Settings every host gets**, in `~/.config/autoupgrade/defaults.conf`:

```
MAIL_TO="you@example.org"
SCHEDULE="03:15"
REBOOT_WINDOW="03:00-05:00"
REBOOT="notify"
```

`SCHEDULE` is the time of the daily run. With `REBOOT="notify"` a host
tells you a reboot is due and waits; `auto` reboots by itself inside
`REBOOT_WINDOW` (`always` is any time, `closed` never: then only `b` in
the control center reboots). Every setting is in
[etc/autoupgrade.conf.example](etc/autoupgrade.conf.example).

**4. Deploy to one host and read its first report**, then to all:

```sh
autoupgrade-deploy --run nas
autoupgrade-deploy --all
```

**5. The overview:**

```sh
autoupgrade-deploy --center
```

| Key | |
|---|---|
| arrows, Space | move, mark hosts |
| `i` | details of a host |
| `R` | ask every host again |
| `d` | deploy |
| `u` | run now (reboots only as the host's `REBOOT` says) |
| `b` | run now and reboot if needed |
| `U`, `B` | release upgrade, and with a reboot |
| `p`, `P` | backup of the marked hosts, of every host |
| `v` | the runs started here and their output; with several hosts a list of them: Enter on one shows its live output, Left and Right there go to the other hosts |
| `S` | hosts file, common settings, program settings |
| `?` | every key |

Done: every host upgrades itself once a day and mails you when something
needs you. Release upgrades happen only when you press `U` or `B`.

**An OpenWrt router** goes into the hosts file too.
Nothing is installed on it and it never upgrades by itself:

```
ap001        root@10.0.0.1      group=net
```

`r` asks it, `u` takes a backup, has a new image built and tries it out,
`b` does the same and flashes it. Press `u` first: when the router refuses
the image it says why, and nothing has happened. One from before 24.10 is
taken from one release series to the next by `B`. For the web, run
`autoupgrade-deploy --gate ap001` on the laptop and give the `au-host` line
it ends with to the web: it then sees the router and takes its backups;
upgrades stay on the laptop. More, and what to have
ready before the first `b`: [docs/openwrt.md](docs/openwrt.md).

## B. Terminal and web

```
laptop (root, signs builds)
   |  first deploys, signed builds
   v
control center VM (web page, ACCESS=gate) ---> host, host, host ...
                                   restricted user "autoupgrade", no shell
```

The laptop keeps root and the signing key. The VM reaches the hosts only
through [the gate](docs/gate.md): it can refresh, run, reboot and deploy
builds you signed, never get a shell.

Start with A done.

**1. Laptop: the signing key and the gate**, once:

```sh
autoupgrade-deploy --gate-setup
```

It makes each key only after you say yes.

**2. VM, as your admin user:** a user for the control center and the
program with its service:

```sh
doas apk add git openssh-client openssh-keygen python3
doas adduser -D -s /bin/sh auweb
echo 'auweb:*' | doas chpasswd -e
git clone https://github.com/EvTheFuture/AutoUpdate.git
cd AutoUpdate
tools/install-client.sh --service
doas sed -i 's/^AUTOUPGRADE_WEB_USER=.*/AUTOUPGRADE_WEB_USER="auweb"/' /etc/conf.d/autoupgrade-web
```

**3. VM, as `auweb`** (`doas su -s /bin/sh - auweb`): its key for the
gate, without a passphrase (the service has no ssh agent):

```sh
mkdir -p ~/.config/autoupgrade ~/.ssh
chmod 700 ~/.config/autoupgrade ~/.ssh
ssh-keygen -t ed25519 -N '' -C "auweb@$(hostname)" -f ~/.config/autoupgrade/gate_key
echo 'ACCESS=gate' >>~/.config/autoupgrade/deploy.conf
```

Put the laptop's own public key in `~auweb/.ssh/authorized_keys`
(`chmod 600`), so the laptop can hand things over.

**4. Laptop:** the hosts file, the host keys, a signed build (it adds the
VM's key to the keys of the gate), then the keys onto the hosts:

```sh
scp ~/.config/autoupgrade/hosts.conf auweb@vm:.config/autoupgrade/
autoupgrade-deploy --host-keys | ssh auweb@vm autoupgrade-deploy --activate -
autoupgrade-deploy --publish auweb@vm
```

Then in the overview: `S`, Keys of the gate, Put them on the hosts (`g`
takes along the hosts that have no gate yet).

**5. VM, as `auweb`:** test, refresh, an account for the page:

```sh
autoupgrade-deploy --gate-test
autoupgrade-deploy --refresh
autoupgrade-web --add-user masa
```

**6. VM, as your admin user:** start the page:

```sh
doas rc-update add autoupgrade-web default
doas rc-service autoupgrade-web start
```

**7. Open it.** The page listens on the VM itself only. From the laptop
or the phone:

```sh
ssh -L 8480:127.0.0.1:8480 you@vm
```

then `http://localhost:8480/`. On the VM, `autoupgrade-deploy --center`
as `auweb` is the same overview in a terminal.

**What the VM's backups do not have:** root's private ssh keys. Through the
gate only `authorized_keys`, `known_hosts` and `config` of `/root/.ssh` are
sent; a backup from the laptop has all of it.

**Backups by schedule**, in the VM's `~auweb/.config/autoupgrade/deploy.conf`:

```
BACKUP_AUTO_DAYS=1
BACKUP_AUTO_HOUR=3
```

**A new version:** on the laptop `git pull`, `tools/install-client.sh`,
`autoupgrade-deploy --publish auweb@vm`; then deploy it from the page or
the VM's overview (`d`).

**A new host:** its line in the laptop's `hosts.conf`, `d` on it from the
laptop with `[x] Set up the gate on the host` ticked, and the `au-host ...`
line the deploy ends with goes to the VM: `autoupgrade-deploy --activate
'au-host ...'` there, or Add hosts on the page.

Just to try the page on the laptop instead: `autoupgrade-web --add-user
masa`, then `autoupgrade-web`, and `http://127.0.0.1:8480/`.

## C. Several sites, one central web page

```
                     laptop (root, signs builds, first deploys)
                        |
                 central VM (web page, ACCESS=gate)
                 hosts of the sites without a center
                        |  ssh, one key, a forced command per center
          +-------------+-------------+
          |                           |
     center A (gate)  <--- VPN --->  center B (gate)
          |                           |
     hosts of site A             hosts of site B
     backups kept at A           backups kept at B
```

| Machine | Role |
|---|---|
| laptop | keeps root and the signing key; does the first deploy of every host (it sets up the gate) |
| central VM | the web page; reaches its own hosts through the gate and every center through its center gate; keeps the backups of its own hosts |
| center A, B | a control center per site: its own hosts file, settings, builds, backups; no web page needed |

A site's hosts are reached only through that site's center. Large backups
stay at the site. Nothing takes over by itself when a center is down.

This has been tested against stand-ins for ssh only, not yet between real
machines: set up one center first and check it (step 6) before the next.

**1. Laptop:** A done, and `autoupgrade-deploy --gate-setup`.

**2. Central VM:** as B, steps 2 to 7, but in step 4 copy only the lines
of the hosts whose site has no center of their own, and give
`--host-keys` their names. A host must not be both in the central VM's
hosts file and at a center: it would be shown twice. Name it, in
`~auweb/.config/autoupgrade/deploy.conf`:

```
ACCESS=gate
CENTER_NAME=central
```

**3. Each site center** (here A), as your admin user: a user `cc` that
you reach with your own key, then:

```sh
doas apk add git openssh-client openssh-keygen python3
git clone https://github.com/EvTheFuture/AutoUpdate.git
cd AutoUpdate
tools/install-client.sh --no-migrate
```

As `cc`:

```sh
mkdir -p ~/.config/autoupgrade ~/.ssh
chmod 700 ~/.config/autoupgrade ~/.ssh
ssh-keygen -t ed25519 -N '' -f ~/.config/autoupgrade/gate_key
printf 'ACCESS=gate\nCENTER_NAME=A\nBACKUP_AUTO_DAYS=1\nBACKUP_AUTO_HOUR=3\n' >>~/.config/autoupgrade/deploy.conf
```

and in `cc`'s crontab, for the backups by schedule:

```
7 * * * *  /usr/local/bin/autoupgrade-deploy --backup-due
```

**4. Laptop:** a signed build to the center (it adds the center's key to
the keys of the gate), then the gate on that site's hosts:

```sh
autoupgrade-deploy --publish cc@center-a
autoupgrade-deploy --gate HOST1 HOST2
```

or in the overview `A` on the marked hosts. Keep the `au-host ...` lines it
ends with.

Every key in the keys of the gate goes onto every host, so center A's key
is also on site B's hosts. Your firewall on each host decides who gets in;
or write the center's address before its key in
`~/.config/autoupgrade/gate_clients` (`10.1.0.250 ssh-ed25519 AAAA...`) and
put the keys on the hosts again.

**5. Center A, as `cc`:** the lines of site A's hosts from the laptop's
`hosts.conf` into `~/.config/autoupgrade/hosts.conf`, then the `au-host`
lines (paste, then Ctrl-D):

```sh
autoupgrade-deploy --activate -
autoupgrade-deploy --gate-test
autoupgrade-deploy --refresh
```

**6. Let the central VM in.** On center A, as `cc`, with the content of
the central VM's `~auweb/.config/autoupgrade/gate_key.pub`:

```sh
autoupgrade-deploy --center-client-add 'central all ssh-ed25519 AAAA...'
```

The key gets a forced command there: no shell, no forwarding. On the
central VM, as `auweb`, accept center A's host key once (compare the
fingerprint with the one on center A) and see the answer, then add it:

```sh
ssh -o IdentitiesOnly=yes -i ~/.config/autoupgrade/gate_key cc@center-a caps
autoupgrade-deploy --center-add 'A cc@center-a'
autoupgrade-deploy --centers
autoupgrade-deploy --refresh
```

The page and the overview now show site A's hosts as `NAME@A` in the group
`[A]`. Check, in this order: details of one (`i`), then `u` on one (it
runs at A, its output comes here), then a backup (`p`: it asks where to
keep it; as a rule at A).

**7. Builds from then on:** the laptop gives each new build to the central
VM, the central VM passes it on:

```sh
autoupgrade-deploy --publish auweb@central            # laptop
autoupgrade-deploy --center-publish all               # central VM, as auweb
```

**8. Optional: two centers that keep each other's backups.** On A:

```sh
autoupgrade-deploy --center-client-add 'B view,backup <gate_key.pub of B>'
autoupgrade-deploy --center-add 'B cc@center-b backup=yes'
```

and the same on B for A.

**What runs where**, from the central VM:

| | |
|---|---|
| details, refresh, live measurements, WireGuard peers, reboot | asked of the host through its center |
| deploy, run, upgrade, release upgrade, a setting | a run of the center, its output followed here |
| configure (`e`), rename, address, shell, uninstall, first deploy with the gate | at the center itself, or as root from the laptop |
| the center's hosts file | `S`, Hosts file of center A |

**A new host at a site:** its line in the laptop's `hosts.conf`, the gate
deploy from the laptop, the `au-host` line to the center:

```sh
echo 'au-host ...' | autoupgrade-deploy --center-ask A activate     # central VM
```

**Not there yet:** browsing a center's backups from the central VM (the
list is: `--center-ask A backups NAME`), updating a center's own program
from the central VM (`git pull` and `tools/install-client.sh --no-migrate`
on the center), the hosts file of a center and the choice of where a
backup is kept in the web page.
