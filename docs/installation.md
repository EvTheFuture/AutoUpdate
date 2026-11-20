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
| Proxmox VE | as Debian, proxmox-boot-tool | |
| PiKVM | pacman, systemd, curl, the `rw`/`ro` commands | |

curl is only needed for email and webhooks. The script refuses Raspberry Pi
OS and other Debian derivatives.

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
| `--check` | run `autoupgrade --check` on the host afterwards |
| `--uninstall` | remove autoupgrade from the host |
| `-p`, `--port N` | ssh port |
| `--config FILE` | install FILE as `/etc/autoupgrade/autoupgrade.conf` |
| `--set KEY=VALUE` | set one key in `autoupgrade.conf`, repeatable |
| `--secrets FILE` | install FILE as `/etc/autoupgrade/secrets` |
| `--secret KEY=VALUE` | set one key in the secrets file, repeatable |
| `--ask-secret KEY` | prompt for a secret without echo, repeatable |

Configuration is applied in that order: whole files first, then single keys.
A key that already exists is replaced in place (its comment stays), a
missing one is appended; unknown keys are refused before anything is sent.
Afterwards both files are owned by root, `autoupgrade.conf` gets mode 644
and `secrets` 600, the syntax is checked and autoupgrade loads the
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

### Interactive configuration

`--configure` asks for the settings instead (one host per run):

```sh
tools/deploy.sh --configure root@10.0.0.5
```

It reads the current `autoupgrade.conf` and `secrets` from the host
first, then goes through `autoupgrade.conf.example` section by section:
"Change settings in "Reboots"? [Y/n]", then every setting with its
comment and the current value as default (the example value for keys the
host has not set yet). Enter keeps the value, `-` empties it, and
`WEBHOOK_HEADERS` takes `\n` between headers. Each answer is checked with
autoupgrade's own validation and asked again when it is refused.
`SMTP_PASSWORD` is asked without echo; Enter keeps the stored one and `-`
removes it. Colors are used on a terminal unless `NO_COLOR` is set. At
the end every change is listed as old -> new and nothing is sent
until you confirm; only the changes are applied, the same way as `--set`.
Installation options such as `--schedule-time` work together with it.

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
The remote user is root or a user allowed to use sudo.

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

`/etc/autoupgrade`, `/etc/init.d/autoupgrade-postboot` and the crontab are in
`/etc` and therefore already part of the apkovl.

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
