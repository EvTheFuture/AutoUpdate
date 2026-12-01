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

## A control center of its own, through the gate

The machine with the page does not need root on the hosts:

1. On it: `tools/install-client.sh`, `ACCESS=gate` in
   `~/.config/autoupgrade/deploy.conf`, and a key:
   `ssh-keygen -t ed25519 -N '' -f ~/.config/autoupgrade/gate_key`.
2. Where you deploy as root (the laptop): add that key (`S`, Keys of the
   gate, in the overview, or `--gate-key-add`), put the keys on the hosts,
   and `tools/deploy.sh --publish you@controlcenter` for a signed build.
3. On the control center: `autoupgrade-deploy --activate -` with the texts
   the deploy ended with (or a copy of the hosts file), then
   `autoupgrade-deploy --gate-test`.
4. `autoupgrade-web --add-user NAME`, then `autoupgrade-web`.

## The page

- The hosts as a tree: a line runs down from a host to what runs on it. The
  shape of a host's mark says its state, not only its colour: a disc is
  fine, a ring wants a look, a diamond needs you, a dashed ring was never
  asked. It pulses while autoupgrade runs there.
- The chips above filter (need attention, problems, reboot waiting, older
  version), the field finds a host by name, system or note.
- A click on a host opens its details at the side, with the actions for it.
  The boxes pick several; the bar at the bottom acts on those picked.
- Runs lists the background runs; one of them opens its log, which is
  followed while the run goes on.
- On a phone every host is a card.

| Action | What is started | Asks for the password |
|---|---|---|
| Refresh | `--refresh` | no |
| Deploy | a deploy | yes |
| Run now | `--run` | yes |
| Run, reboot if needed | `--run=reboot-if-needed` | yes |
| Reboot (one host) | `--reboot` | yes |
| Cancel reboot | `--cancel-reboot` | no |
| Start waiting guests | `--start-waiting` | yes |
| Back up settings | `--backup` | no |

What changes a host is asked about first, with the hosts named, and wants
the password again; for two minutes after it was given it is not asked
again. Through the gate, what the gate cannot do yet (backups, say) ends
with what `deploy.sh` says in the log of the run.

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
  failed login, logout and action: who, from where, what, on which hosts.

## Not yet

- TLS with client certificates and the addresses a device may come from,
  which is what it takes to listen on another address than this machine.
- Passkeys (WebAuthn) next to the password.
- The daemon as two processes, so that the part that talks HTTP has no
  access to the ssh key.
- Configuring a host, the hosts file and the settings; release upgrades;
  restoring a backup; adding a host by its activation text.
- A service file to start it at boot.
