#!/bin/sh
# deploy.sh - build autoupgrade, install and configure it on hosts over ssh
#
# Usage: tools/deploy.sh [options] [user@]host|name [...]
#        tools/deploy.sh [options] --all | --outdated
#        tools/deploy.sh [--center]
#        tools/deploy.sh --status | --refresh [name ...]
#        tools/deploy.sh --log[=WHICH] name [...]
#
# Installation:
#   --schedule-time HH:MM  daily run at this time (keep it inside
#                          REBOOT_WINDOW); without it a new install runs at
#                          03:15 and an update keeps the current schedule
#   --no-schedule          no daily timer / cron entry, removes an existing one
#   --uninstall            remove autoupgrade from the host instead
#   --check                show the whole "autoupgrade --check" report
#                          afterwards (by default only its failures and
#                          warnings are shown)
#   --no-check             no check after the install
#   --no-deps              do not install what the configured notifications
#                          need (curl, a DNS tool; autoupgrade --install-deps
#                          does it by default after the install)
#   --no-xen-net           leave out the Xen network helpers. By default a
#                          Xen host gets what its role needs so guests get
#                          their network back after a network driver domain
#                          restarts: dom0 xen-vif-reattach, a driver domain
#                          its xl devd service, an Alpine guest vif-reup;
#                          and a PV guest that is given PCI devices
#                          xen-pci-wait, for a boot at which they did not
#                          connect (tools/xen-net-setup.sh,
#                          docs/xen-network.md)
#   --test-notify          send a test notification from the host after the
#                          install (autoupgrade --test-notify): checks
#                          MAIL_TO, the SMTP settings and the webhook
#   --run[=OPTION,...]     run autoupgrade on the host right after the
#                          install, with these of its options: dry-run,
#                          no-reboot, reboot-if-needed, release-upgrade
#                          (one release further, then the run), no-notify,
#                          verbose
#                          (--run alone: an ordinary run, which reboots as
#                          REBOOT says); and "wait": when the run reboots
#                          the host, wait until it is back and show its
#                          post-boot report. --configure asks on the full
#                          screen. Hosts under another one in the same run
#                          (a dom0's guests) go first, in waves, each back
#                          from its reboot before the next wave
#   --reboot-wait MINUTES  how long "wait" waits for the host (30)
#                          On an OpenWrt router nothing is installed: --run
#                          takes a backup, has a new image built and tries
#                          it out, --run=reboot-if-needed flashes it, with
#                          release-upgrade the next release series; routers
#                          come last, one by one (docs/openwrt.md)
#   --no-lbu-commit        diskless Alpine: leave the changes uncommitted
#                          (by default "lbu commit" runs at the end)
#   --list                 the machines it was installed on: the latest run
#                          of each host from deployments.log (every
#                          install and uninstall is noted there, with the
#                          version and the kind of system; DEPLOY_LOG
#                          moves the file)
#   -p, --port N           ssh port
#   --via [USER@]JUMP[:PORT]
#                          reach the host through JUMP: a local port forward
#                          (ssh -L) to it is opened first, the host key is
#                          kept under "ADDRESS-via-JUMP"
#   --route auto|primary|alt|altN
#                          the route for hosts with more than one (auto:
#                          the one that answers; alt2, alt3... a further
#                          one; DEPLOY_ROUTE sets it too)
#   --all                  every host of the hosts file; without one, every
#                          host of the deployment log not uninstalled
#   --outdated             the hosts of --all with an older version than
#                          this checkout, as last known (see --status)
#   --exclude NAME[,NAME]  leave these hosts out (repeatable)
#   -j, --jobs N           hosts at a time when there are several (8). In
#                          parallel ssh never asks for a password or a new
#                          host key (BatchMode); -j 1 runs them one after
#                          the other and may ask
#   -v, --verbose          parallel runs: the whole output of every host (by
#                          default a host that went well gets one line, the
#                          others their whole output)
#   --timeout SECONDS      a host taking longer is stopped (parallel runs:
#                          900 for a deploy, 3600 with --run, 30 for
#                          --refresh); ssh itself
#                          gives up on a host not answering for a minute
#
# Overview:
#   --center               the hosts as a tree on a full screen (also
#                          deploy.sh alone on a terminal): version, next
#                          run and its time of day here (a guest's within
#                          RUN_NEAR_MIN of its dom0's, 30, in yellow; 0
#                          never; in deploy.conf or S), last run, time since boot
#                          and since the packages changed, reboot
#                          pending; a dom0 opens to its guests. Space
#                          marks hosts (m a row and all under it), x is a
#                          menu of the commands for them; with none
#                          marked a command is for the row's host alone
#                          (a dom0 without its guests) or for all of a
#                          group: r refresh, d deploy, D deploy to all
#                          older ones, u deploy and run, b the same with
#                          reboot-if-needed, U release upgrade, B the same
#                          with reboot-if-needed, t test notification, p
#                          fetch a backup, after asking what to take of
#                          the diskless ones (P from every host with the
#                          preset of each, without asking). And l log,
#                          s ssh, e configure, a add a guest, n
#                          rename, Enter a menu of all for a host, ? help.
#                          O reboots the row's host now, after naming
#                          every guest that goes down with it; W starts
#                          the guests a Xen dom0 could not start again
#                          after a driver domain's reboot
#   --cancel-reboot        the reboot autoupgrade waits to do on the hosts
#                          named, cancelled (autoupgrade --cancel-reboot
#                          over ssh); nothing deployed. A deploy whose run
#                          left such a reboot offers it on a terminal
#   --gate                 with a deploy as root: also set up the restricted
#                          way in to the host (the gate): a user that can
#                          only run /usr/local/libexec/autoupgrade-gate,
#                          the control center's key (GATE_PUBKEY) tied
#                          to it, more keys from the file gate_clients
#                          next to deploy.conf (a line each: a key),
#                          one doas or sudo rule, and the key builds
#                          must be signed with (SIGN_KEY). Ends with a
#                          text for each host that --activate takes on
#                          the control center. See docs/gate.md
#   --gate-setup           what this machine needs before --gate, step by
#                          step on the terminal: the key builds are
#                          signed with, the control center's key. What
#                          is there is shown; what is
#                          missing is asked for, and a key is made (here,
#                          or on the control center over ssh) only on a
#                          yes. --gate on a terminal offers it, and so
#                          does A in --center
#   --gate-test            the restricted way in to the hosts named (or
#                          all), tried: this machine's key for the gate
#                          as the restricted user, then the root half of
#                          the gate; what fails is said. Changes nothing
#   --gate-keys            the keys a deploy with --gate lets in
#   --gate-key-add KEY     one more of them (a public key, the web UI's
#                          say), kept in gate_clients next to
#                          deploy.conf; the next deploy with --gate puts
#                          it on a host
#   --gate-key-remove NAME that one out of gate_clients again
#   --export               the overview as data (lines of fields with
#                          tabs between them), what the web control
#                          center shows: the tree, each host's cells
#                          with their colours, notes and times
#   --bg ARGS...           first of all: this program with ARGS in the
#                          background, as a run of the overview (v
#                          there shows it); prints the run's ID. A
#                          --backup is queued so (--queue)
#   --queue                with --backup: the hosts wait for their turn
#                          in the queue of backups instead (a host that
#                          waits already, with these options instead);
#                          one run of the overview takes the queue, its
#                          ID is printed
#   --backup-queue-stop[=all]  the backup of the queue going on stopped;
#                          =all: the queue emptied too
#   --access root|gate     how the hosts are reached in this call (and
#                          in what --center starts), whatever ACCESS in
#                          deploy.conf says: gate is the restricted
#                          way, with GATE_KEY
#   --host-keys [HOST...]  the host keys this machine trusts, as texts
#                          for --activate on another one (a control
#                          center): each host with its key, from
#                          known_hosts here, under the name ssh looks
#                          it up by
#   --host-key-scan HOST   the host keys HOST shows now (ssh-keyscan),
#                          with their fingerprints, and whether they are
#                          known here, not known yet, or changed
#   --hosts-get            the hosts file as it is, after a line with its
#                          checksum and where it is (for the web page)
#   --hosts-put SUM|-      the hosts file from standard input in its
#                          place, when every line of it would do and the
#                          file still has that checksum; the one before
#                          is kept as hosts.conf.bak
#   --host-put NAME        the line of one host: its address and options
#                          from standard input, the name and a comment
#                          on the line stay
#   --jump-setup [[USER@]ADDRESS[:PORT]...]
#                          from the machine with root: on a jump host that
#                          is no host of the hosts file (a router), a user
#                          that the keys of the gate can forward through
#                          to the hosts behind it, and do nothing else
#                          (tools/jump-setup.sh; OpenWrt with Dropbear, or
#                          OpenSSH). None named: every such jump host of
#                          the hosts file. A control center without root
#                          goes through it as that user, not as root
#   --jump-remove [[USER@]ADDRESS[:PORT]...]
#                          take that user away again
#   --host-key-check [HOST...]
#                          --host-key-scan of every host at once, a
#                          line per host and per key (for the web page)
#   --host-key-trust HOST SHA256:FP
#                          the key of HOST with that fingerprint into
#                          known_hosts, after it was compared with one
#                          from a place you trust; never a key that
#                          replaces a known one. With - for HOST: such
#                          pairs from standard input, a line each
#   --activate TEXT        on a control center with ACCESS=gate: add the
#                          host of that text (from --gate) to the hosts
#                          file and its ssh host key to known_hosts.
#                          Several texts at once are fine, and - reads
#                          them from standard input. A host that is in
#                          the hosts file already keeps its line
#   --at CENTER|here       with --backup: where the backups of the
#                          hosts named are kept this time: here (fetched
#                          through the host's center), or at a control
#                          center of centers.conf, which takes them as a
#                          run of its own. Without it: as a rule (here
#                          for own hosts and those of a center with
#                          backup=yes, else at the center that takes
#                          them, else at the host's own)
#   --backup-due           for cron (every hour): the backups by
#                          schedule, as the web page does them by itself
#                          (BACKUP_AUTO_DAYS, BACKUP_AUTO_HOUR)
#   --centers              the other control centers this one reaches
#                          (centers.conf) and what each says; their
#                          hosts are shown here as NAME@CENTER and
#                          reached through them (docs/centers.md)
#   --center-add 'NAME [USER@]ADDRESS [port=N] [via=JUMP] [backup=yes]'
#                          one more of them, or one changed
#   --center-remove NAME   no longer one
#   --center-ask CENTER REQUEST...
#                          one request to that control center, its
#                          answer printed (what is read on standard
#                          input goes along): hosts-get, hosts-put SUM,
#                          host-put NAME, conf-list, conf-set KEY=VALUE,
#                          activate, publish, backups NAME, caps, hosts
#   --center-publish CENTER|all
#                          the signed build in use here to that control
#                          center, which checks its signature itself
#   --center-clients       the control centers that may ask this one
#   --center-client-add 'NAME RIGHTS KEY'
#                          let one in: RIGHTS is all, or of view, backup
#                          and act those it has, with commas; KEY its
#                          public key. The key is tied to --center-serve
#                          in authorized_keys and gets nothing else
#   --center-client-remove NAME
#   --center-serve NAME    what that key runs: a request of the client
#                          NAME from a fixed list (not for a terminal)
#   --sign                 build, and sign the build with SIGN_KEY
#                          (ssh-keygen -Y sign) into the builds directory:
#                          what a control center with ACCESS=gate deploys
#   --bundle               (Y in the overview) --sign, then the signed
#                          build as one text in a
#                          file next to it (.aubuild), copied to the
#                          clipboard when that is possible: for Build on
#                          the web page, or --build-take there
#   --build-take FILE|-    on a control center: take the build of such a
#                          text into the builds directory: only when its
#                          signature verifies against SIGN_PUBKEY (or the
#                          .pub of SIGN_KEY), no older one than the one
#                          there
#                          FILE may be the build itself (its .tar,
#                          with its .tar.sig next to it)
#   --build-show           the signed build here: name, version, commit
#                          and when it was signed
#   --build-list           every build here, the newest first, and which
#                          one is deployed
#   --conf-list            the settings of this program (deploy.conf) with
#                          their values, defaults and limits, a line each
#   --conf-set KEY=VALUE   set one of them (repeatable); an empty VALUE is
#                          its default again. Numbers and choices only:
#                          paths, keys and ACCESS are set in the file or
#                          in the S menu
#   --build-use NAME       deploy that one from here
#   --build-drop NAME      remove a build and its signature
#   --publish DEST         --sign, then copy the signed build to the builds
#                          directory of the control center DEST
#                          ([user@]host over ssh, or a directory); its
#                          public key for the gate joins the keys of the
#                          gate here (gate_clients), and it gets the key
#                          builds are checked against (SIGN_PUBKEY)
#   --reboot-now           the reboot autoupgrade waits to do on the hosts
#                          named, now instead of after REBOOT_DELAY_MIN
#                          (autoupgrade --reboot-now over ssh)
#   --watch NAME [STEP]    the measurements of one host as they come, a
#                          line every STEP seconds (WATCH_STEP of
#                          deploy.conf, 2): time, load, CPU, memory, disks,
#                          network rates, WireGuard handshake ages. Without
#                          root on the host (the gate's "watch"). The web
#                          page shows them live; ends with Ctrl-C, or when
#                          the host ends it after ten minutes
#   --wg-peers NAME        the WireGuard interfaces of one host and their
#                          peers (public key, endpoint, allowed IPs,
#                          newest handshake, transfer, keepalive) as its
#                          WireGuard watchdog last saw them, a line each
#                          with tabs; nothing secret. Without root on the
#                          host (the gate's "wg")
#   --reboots-check        ask the hosts that were told to reboot now
#                          from here whether they are back (another boot
#                          time): the overview and the web say
#                          "rebooting..." for them and ask this every 10 s.
#                          One that is not back after 15 min is no longer
#                          asked
#   --reboot               the hosts named reboot now, one after the
#                          other (autoupgrade --reboot over ssh; nothing
#                          deployed): the way a run does it, after its
#                          REBOOT_DELAY_MIN. A Xen dom0 shuts its guests
#                          down first; a guest that serves disks to other
#                          guests has its dom0 stop those first and start
#                          them again when it is back
#   --reboot=force         the same, but what would stop the reboot on
#                          the host only warns (autoupgrade
#                          --reboot=force): a boot target that failed its
#                          verification, a kernel that was tried and did
#                          not come up, changes not saved (diskless), a
#                          pre-reboot hook that fails. Guests are stopped
#                          first all the same. Asked about on a terminal
#   --guest-start          the hosts named are guests (Xen, Proxmox VE) that
#                          do not run: their dom0 or Proxmox VE host starts
#                          them (autoupgrade --guest-start there), one that
#                          others use first; nothing deployed
#   --start-waiting        on the Xen dom0s named: start the guests that
#                          were stopped for a driver domain's reboot and
#                          could not be started again, for example
#                          because their storage waited for a passphrase
#                          (autoupgrade --xen-start-waiting over ssh)
#   --tidy-hosts           the hosts file in columns, each host with the
#                          ones on= it right after it (comments go along;
#                          hosts.conf.bak keeps the one before). --center
#                          tidies it after a change of its own
#   --rename OLD NEW       call a host of the hosts file NEW from now on:
#                          its line, on= under it, the caches, the log,
#                          the backups and a host key kept under the name
#                          follow; the host itself is not changed. A name
#                          on several lines (each with on= another host) is
#                          NAME-ON here: ha with on=minibomb is ha-minibomb
#   --status               every host of --all (or the ones named) with the
#                          version last known, from status.cache
#                          (DEPLOY_STATUS moves it): green this checkout's,
#                          yellow older, red not installed or unreachable.
#                          Nothing is asked
#   --refresh              ask the hosts in parallel first, then the same;
#                          with --outdated, before choosing the hosts
#   --log=follow           the latest run log as it grows, until the run
#                          ends
#   --log[=WHICH]          show a log of the hosts named: the latest
#                          autoupgrade run log, or WHICH: N (the Nth newest),
#                          a log's name (20261124-181636-19888.log), any
#                          file by its full path, or "list" (the 20 newest
#                          with time and size). One host goes through PAGER
#                          (less) on a terminal. "listing": every file of
#                          the log directory as data ("#logs DIR", then
#                          "EPOCH BYTES NAME" lines, the newest first).
#                          Through the gate (ACCESS=gate): the files of
#                          autoupgrade's log directory only, "list" all of
#                          them; no path, no "follow"
#
# Backup:
#   --backup               fetch a backup from the hosts named (all of
#                          them without names) and keep it here; nothing
#                          is deployed. /etc and the list of installed
#                          packages as a tar.gz, or the paths BACKUP_PATHS
#                          in the host's autoupgrade.conf names; from a
#                          diskless Alpine the apkovl of its last lbu
#                          commit. A host whose files did not change since
#                          its last backup sends nothing. Kept per host
#                          in ~/.local/share/autoupgrade/backups
#                          (BACKUP_DIR in deploy.conf, or DEPLOY_BACKUPS),
#                          the newest 10 (BACKUP_KEEP); they hold the
#                          hosts' secrets and are readable by you only.
#                          Of a diskless Alpine also its whole boot medium
#                          (NAME/medium/STAMP with restore-usb.sh) and the
#                          LVM volumes on its boot device, read with
#                          partclone from a snapshot (NAME/volumes)
#   --volumes[=LIST]       with --backup: take every such volume now, or
#                          the ones of LIST (VG/LV or HOST:VG/LV, commas).
#                          Without it: the ones due by the preset
#   --no-volumes           with --backup: no volumes
#   --preset               with --backup: what is due by the preset of
#                          each host, which is also what --backup alone
#                          takes (P in the overview). The preset has the
#                          days after which a part is taken again, set
#                          with d where p asks: 0 at every backup, never
#                          only when ticked there. Without one: the
#                          medium at every backup, a volume every
#                          BACKUP_VOLUME_DAYS (7)
#   --keep=HOST:N,...      with --backup: the runs (whole backups) kept of
#                          these hosts, the oldest go; else what their
#                          preset says (keep N), else BACKUP_KEEP (3)
#   --only=LIST            with --backup: besides the system (/etc and the
#                          package lists, or the apkovl) only the things
#                          of LIST: medium, VG/LV, a path of BACKUP_EXTRA,
#                          each also as HOST:ITEM; -system (HOST:-system)
#                          leaves the system out
#   --ignore guest:HOST:NAME
#                          leave a guest that HOST reported, and that is
#                          not in the hosts file, out of the overview (H
#                          there shows the ignored ones); repeatable
#   --unignore guest:HOST:NAME
#                          show it again
#   --backup-tools         install what backups of the hosts need and
#                          they lack, as root: partclone (the LVM volumes
#                          of a boot device) and sfdisk (the partition
#                          table of a boot medium), and lbu commit on a
#                          diskless Alpine (not with --no-lbu-commit).
#                          p in the overview asks for it when it is missing
#   --backup-look          ask the hosts what is on their boot devices
#                          and fetch nothing (what p does before it asks)
#   --backups              list the backups kept of the hosts named (all
#                          without names), the newest first
#   --restore[=WHICH]      send a backup of the host named back to it,
#                          into a directory of its own there
#                          (/var/tmp/autoupgrade-restore/...); nothing on
#                          the host is replaced, what to compare and copy
#                          is said. WHICH: N (the Nth newest of --backups)
#                          or a backup's name; the newest without it
#
# Files: the hosts file is ~/.config/autoupgrade/hosts.conf, the caches
# (status.cache, routes.cache, center.open) and deployments.log are in
# ~/.local/state/autoupgrade (XDG_CONFIG_HOME, XDG_STATE_HOME move them).
# A checkout with a hosts/ directory keeps them all there as long as there
# is no ~/.config/autoupgrade/hosts.conf. tools/install-client.sh installs
# this as autoupgrade-deploy and copies hosts/ over.
#
# Program settings (~/.config/autoupgrade/deploy.conf, DEPLOY_CONF):
# JOBS, TIMEOUT and REBOOT_WAIT, numbers, the defaults of -j, --timeout and
# --reboot-wait. --center edits them under "Settings" (key S).
#
# Common settings (~/.config/autoupgrade/defaults.conf, DEPLOY_DEFAULTS):
# lines of autoupgrade.conf (and SMTP_PASSWORD) for every host. A new
# install gets them; --configure shows them as changes where the host has
# no value of its own. <host> is the name here without its domain
# (fw-st101 of fw-st101.example.org; an IP address stays whole), <fqdn> the
# name here in full, <address> the address without the user, <hostname>
# the host's own name, so MAIL_FROM="<host>@example.org" gives each host
# its sender. SCHEDULE
# (HH:MM or off) is the daily run of a new install.
#
# Hosts file (DEPLOY_HOSTS moves it): one host per line,
#   NAME [USER@]ADDRESS [port=N] [wait=S] [via=[USER@]JUMP[:PORT]]
#        [alt=[USER@]ADDRESS] [alt-via=[USER@]JUMP[:PORT]] [alt-wait=S]
#        [group=GROUP[/GROUP...]] [on=NAME|-] [tags=TAG[,TAG...]]
#        [snap=NAME:DATASET[,DATASET]]
# A NAME given on the command line is looked up there; @GROUP stands for
# every host in that group (@eu, @eu/fra1) and @TAG for every host with
# that tag, also for --exclude. alt= and alt-via=
# give a second route (the alt address, or the usual one, through alt-via
# or directly), taken when the first does not answer; the one that worked
# is tried first next time (routes.cache). alt= again starts a further
# route, with the alt-via= and alt-wait= that follow it: as many as
# wanted, tried in the order of the line. via= and alt-via= take more
# than one jump host, separated by commas, in the order they are passed
# (via=root@gw,root@inner:2222: through gw to inner, from there to the
# host). wait= and alt-wait= are the
# seconds the usual and the alternative route may take to connect before
# the other is tried (5); wait=1 for a host that answers at once when it
# can be reached. group= and on= only place
# the host in --center and --status: in a group (group=eu/fra1: the group
# fra1 in the group eu, as deep as wanted), under another host (a
# Xen guest goes under the dom0 that runs it by itself (a Proxmox VE VM or
# container under its host), on=- keeps it at
# the top). tags= is for what goes across the groups (tags=kvm,prod): F in
# --center shows the hosts with one of them. Hosts with the same address behind different jump hosts get
# their own name each; the deployment log and the host keys use the name.
# snap= names where the host's disks are for the snapshot before a
# release upgrade (SNAPSHOT=release in its settings): the host NAME of
# this file and the ZFS datasets (or devices) there. Without it the host
# it is a guest of is asked (a Proxmox VE host, a Xen dom0 and through it
# the driver domain that serves the disk).
#
# Interactive:
#   --configure            menus over the host's current settings, a full
#                          screen frame on a terminal (numbered lists when
#                          the input is not one, or DEPLOY_PLAIN=1; plain
#                          ASCII frame with DEPLOY_ASCII=1). Values are
#                          checked before anything is sent; Apply asks
#                          before it installs. One host.
#
# Configuration (applied in this order, then mode 644 / 600, owner root):
#   --config FILE          install FILE as /etc/autoupgrade/autoupgrade.conf
#   --set KEY=VALUE        set one key in autoupgrade.conf (repeatable)
#   --config-from NAME     the settings of the host NAME (its
#                          autoupgrade.conf and secrets) for these hosts, as
#                          --config and --secrets with its files
#   --secrets FILE         install FILE as /etc/autoupgrade/secrets
#   --secret KEY=VALUE     set one key in the secrets file (repeatable)
#   --ask-secret KEY       prompt for a secret without echo (repeatable)
#   --no-defaults          leave out the common settings (defaults.conf)
#                          Spaces are removed from SMTP_PASSWORD.
#
# Without configuration options an existing configuration is left alone.
# Values travel inside the tar stream, never on a command line on the
# host. --secret puts the value in your shell history and the local process
# list; prefer --ask-secret or --secrets FILE.
#
# Everything is streamed as one tar archive through one ssh connection into
# a temporary directory on the host, installed there and removed. The
# remote user is root or a user allowed to use sudo; the host needs only sh
# and tar. DESTDIR and INIT, when set, stage the files instead.

set -eu

top=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# The command in messages: autoupgrade-deploy when installed
me=${DEPLOY_NAME:-tools/deploy.sh}
# The hosts file and the caches: the user's own directories, or hosts/ of
# a checkout that has it while the user has no hosts file of their own. An
# installed copy (tools/install-client.sh) has no sources and comes built
conf_dir=${XDG_CONFIG_HOME:-${HOME:-.}/.config}/autoupgrade
state_dir=${XDG_STATE_HOME:-${HOME:-.}/.local/state}/autoupgrade
data_dir=${XDG_DATA_HOME:-${HOME:-.}/.local/share}/autoupgrade

if [ -f "$top/src/autoupgrade.sh" ] && [ -d "$top/hosts" ] && [ ! -f "$conf_dir/hosts.conf" ]; then
    conf_dir=$top/hosts
    state_dir=$top/hosts
    data_dir=$top/hosts
fi
ssh_cmd=${SSH:-ssh}
install_args=""
run_check=1
install_deps=1
xen_net=1
run_now=0
test_notify=0
run_list=""
verbose=0
reboot_wait=30
lbu_commit=1
uninstall=0
port=""
via=""
all_hosts=0
status_mode=0
log_mode=0
log_which=""
refresh=0
outdated=0
excludes=""
jobs=8
route_mode=${DEPLOY_ROUTE:-auto}
job_timeout=""
job_limit=0

# The program's own settings (deploy.conf next to the hosts file, or
# DEPLOY_CONF): JOBS, TIMEOUT and REBOOT_WAIT as defaults for -j,
# --timeout and --reboot-wait, which still win
deploy_conf=${DEPLOY_CONF:-$conf_dir/deploy.conf}
# How the hosts are reached: root or gate (ACCESS in deploy.conf, read
# once the options are; --access for one call)
access=root
access_opt=""

# deploy_conf_get KEY - a number from deploy.conf, quotes or not
deploy_conf_get() {
    if [ -f "$deploy_conf" ]; then
        sed -n "s/^[ \t]*$1=[\"']\{0,1\}\([0-9][0-9]*\)[\"']\{0,1\}[ \t]*\$/\1/p" "$deploy_conf" | tail -n 1
    fi
}

# deploy_conf_str KEY - a text from deploy.conf, quotes or not
deploy_conf_str() {
    if [ -f "$deploy_conf" ]; then
        sed -n "s/^[ \t]*$1=//p" "$deploy_conf" | tail -n 1 | sed "s/^[\"']//; s/[\"'][ \t]*\$//"
    fi
}

_dc_v=$(deploy_conf_get JOBS)

if [ -n "$_dc_v" ] && [ "$_dc_v" -gt 0 ]; then
    jobs=$_dc_v
fi

_dc_v=$(deploy_conf_get TIMEOUT)

if [ -n "$_dc_v" ] && [ "$_dc_v" -gt 0 ]; then
    job_timeout=$_dc_v
fi

_dc_v=$(deploy_conf_get REBOOT_WAIT)

if [ -n "$_dc_v" ] && [ "$_dc_v" -gt 0 ]; then
    reboot_wait=$_dc_v
fi

# ssh gives up on a host that does not answer; in parallel runs it never
# waits for a password or a host key either
ssh_interactive="-o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"
ssh_batch="-o BatchMode=yes $ssh_interactive"
ssh_extra=$ssh_interactive

# DEPLOY_BATCH=1 (a run --center keeps going in the background): nobody to
# answer a password or host key question even for one host
if [ "${DEPLOY_BATCH:-}" = 1 ]; then
    ssh_interactive="-o BatchMode=yes $ssh_interactive"
    ssh_extra=$ssh_interactive
fi

hosts=""
configure=0
interactive=0
no_defaults=0
rename=0
tidy_hosts=0
cancel_reboot=0
reboot_soon=0
reboots_check=0
watch_host=0
wg_peers=0
# --queue (with --backup): the backups wait for their turn; --backup-queue-run
# takes them, --backup-queue-stop[=all] stops it (all: the queue emptied too)
backup_queue=0
queue_run=0
queue_stop=""
gate_setup=0
gate_guide=0
gate_test=0
gate_keys_list=0
centers_mode=""
centers_arg=""
centers_words=""
set_words=""
delegated_rc=0
backup_at=""
backup_due=0
config_local=0
gate_key_add=""
gate_key_remove=""
sign_only=0
bundle=0
build_from=""
build_show=0
build_from_name=""
publish_to=""
activate_text=""
host_keys_list=0
host_key_scan=""
host_key_trust=""
host_keys_check=0
jump_mode=""
hosts_mode=""
conf_mode=""
conf_sets=""
hosts_arg=""
host_key_fp=""
reboot_now=0
reboot_force=0
start_waiting=0
guest_start=0
backup_mode=0
# The volumes a backup takes: auto, all, none, or a list of VG/LV and
# HOST:VG/LV
backup_volumes=auto
# --only=LIST: what a backup takes besides the system, "medium", VG/LV
# and paths, each also as HOST:ITEM; "-system" leaves the system out.
# --backup-look: only ask the hosts what
# is on their boot devices
backup_only=""
backup_keep_for=""
backup_look=0
# 1 while a deploy takes the backup of the host it is at
busy_own=0
# --backup-tools: install what backups need on the hosts
backup_tools=0
backup_list=0
restore=0
restore_which=""
config_from=""
V_ON=""
V_OFF=""

# Local staging area for the configuration, readable by us only
umask 077
stage=$(mktemp -d)
# deploy_cleanup also closes the ssh forwards; until it is defined only
# the staging area goes
trap 'deploy_cleanup 2>/dev/null || rm -rf "$stage"' EXIT
trap 'deploy_abort 2>/dev/null || exit 1' INT TERM HUP
mkdir -p "$stage/deploy/settings" "$stage/deploy/secret"

# Print the usage and exit
usage() {
    awk 'NR > 1 && !/^#/ { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//' | sed "s|tools/deploy\.sh|$me|g"
    exit "${1:-0}"
}

# Die with a message
fail() {
    echo "deploy.sh: $*" >&2
    exit 1
}

# yes_no QUESTION - a yes or no from standard input; its end is a no
yes_no() {
    printf '%s [y/N] ' "$1"
    read -r _yn_a || _yn_a=""

    if [ ! -t 0 ]; then
        echo
    fi

    case "$_yn_a" in
    y | Y | yes) return 0 ;;
    esac

    return 1
}

# Keys the configuration knows, from the example file
known_keys() {
    sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' "$top/etc/autoupgrade.conf.example"
    echo SMTP_PASSWORD
}

# stage_key DIR KEY VALUE - write KEY="value" with shell quoting
stage_key() {
    case "$2" in
    '' | *[!A-Z0-9_]* | [!A-Z]*) fail "invalid key '$2'" ;;
    esac

    if ! known_keys | grep -qx "$2"; then
        fail "unknown key '$2' (see etc/autoupgrade.conf.example)"
    fi

    value=$3

    # Passwords never contain spaces; app passwords are shown in groups
    if [ "$2" = SMTP_PASSWORD ]; then
        value=$(printf '%s' "$value" | tr -d ' \t')
    fi

    printf '%s="%s"\n' "$2" "$(printf '%s' "$value" | sed 's/[\\"$`]/\\&/g')" >"$stage/deploy/$1/$2"
    # As it is, for a host reached through the gate: it does the quoting
    mkdir -p "$stage/raw/$1"
    printf '%s\n' "$value" >"$stage/raw/$1/$2"
    configure=1
}

# Split KEY=VALUE into stage_key
stage_pair() {
    case "$2" in
    *=*) stage_key "$1" "${2%%=*}" "${2#*=}" ;;
    *) fail "expected KEY=VALUE, got '$2'" ;;
    esac
}

# Read a secret from the terminal without echo
ask_secret() {
    if [ ! -t 0 ]; then
        fail "--ask-secret needs a terminal"
    fi

    printf '%s: ' "$1" >&2
    stty -echo
    IFS= read -r value || true
    stty echo
    printf '\n' >&2
    stage_key secret "$1" "$value"
}

# The input for questions: the terminal, or DEPLOY_TTY (tests)
open_tty() {
    if [ -n "${DEPLOY_TTY:-}" ]; then
        exec 4<"$DEPLOY_TTY"
    elif [ -r /dev/tty ]; then
        exec 4</dev/tty
    else
        fail "--configure needs a terminal"
    fi

    # The line editor needs these on a terminal, in every kind of menu
    E=$(printf '\033')
    K_CR=$(printf '\r')
    K_DEL=$(printf '\177')
    K_BS=$(printf '\010')
    ui_saved=""

    if [ -t 4 ]; then
        ui_saved=$(stty -g <&4)
    fi

    # Some shells never come back from their own read once a trap has
    # run: they spin (busybox ash 1.38). Tried in a shell of its own, so
    # that this one stays as it is; a shell that passes is done at once
    ui_trapsafe=1
    (
        trap ':' USR1
        kill -USR1 "$(exec sh -c 'echo "$PPID"')"
        read -r _ot_x </dev/null
    ) 2>/dev/null &
    _ot_p=$!
    _ot_n=0

    while [ "$_ot_n" -lt 6 ] && kill -0 "$_ot_p" 2>/dev/null; do
        sleep 0.05 2>/dev/null || sleep 1
        _ot_n=$((_ot_n + 1))
    done

    if kill -0 "$_ot_p" 2>/dev/null; then
        kill "$_ot_p" 2>/dev/null || true
        ui_trapsafe=0
    fi

    { wait "$_ot_p" || true; } 2>/dev/null

    # The shell's own read can take one key (-n) and wait a part of a
    # second for it (-t 0.1): busybox ash and bash 4 can, dash cannot.
    # With it no program is started for a key; DEPLOY_KEYS=dd keeps the
    # other way (a dd and an od for each key)
    tui_builtin=0

    # shellcheck disable=SC3045
    if [ "$ui_trapsafe" = 1 ] && [ "${DEPLOY_KEYS:-}" != dd ] && (printf 'ab' | {
        IFS= read -r -n 1 _ot_x && [ "$_ot_x" = a ]
    }) 2>/dev/null && [ -z "$({ read -r -t 0.1 _ot_x </dev/null; } 2>&1 || true)" ]; then
        tui_builtin=1
    fi

    # The terminal says when its size changed: asked for only then, not
    # at every key. A shell without that signal, or one that a trap
    # breaks, asks every time
    ui_winch=0
    ui_resized=1

    if [ "$ui_trapsafe" = 1 ] && trap 'ui_resized=1' WINCH 2>/dev/null; then
        ui_winch=1
    fi
}

# Colors for the questions, only on a terminal and without NO_COLOR
setup_colors() {
    c_head=""
    c_bold=""
    c_dim=""
    c_val=""
    c_err=""
    c_ok=""
    c_unbold=""
    c_off=""

    if [ -t 2 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
        esc=$(printf '\033')
        c_head="${esc}[1;36m"
        c_bold="${esc}[1m"
        c_dim="${esc}[2m"
        c_val="${esc}[33m"
        c_err="${esc}[31m"
        c_ok="${esc}[32m"
        c_unbold="${esc}[22m"
        c_off="${esc}[0m"
    fi
}

# show_value VALUE - a value for display; empty shows as (empty)
show_value() {
    if [ -z "$1" ]; then
        printf '%s(empty)%s' "$c_dim" "$c_off"
    else
        printf '%s%s%s' "$c_val" "$1" "$c_off"
    fi
}

# ask PROMPT - read one answer from the terminal into $answer
ask() {
    printf '%s' "$1" >&2
    answer=""

    # On a terminal the line can be edited with the arrow keys; Esc gives
    # an empty answer
    if [ -t 4 ]; then
        ui_read_line || true
        ui_term_restore
        return 0
    fi

    if ! IFS= read -r answer <&4; then
        answer_eof=1
    fi

    # Answers from a file are not echoed, end the line ourselves
    if [ ! -t 4 ]; then
        printf '\n' >&2
    fi
}

# ask_hidden PROMPT - like ask, without echo on a terminal
ask_hidden() {
    printf '%s' "$1" >&2

    if [ -t 4 ]; then
        ui_read_line hidden || true
        ui_term_restore
        return 0
    fi

    answer=""
    IFS= read -r answer <&4 || true
    printf '\n' >&2
}

# The example config as records: S<TAB>section title, D<TAB>section text,
# U<TAB>subsection, C<TAB>comment line, K<TAB>key
example_records() {
    awk -v OFS='\t' '
        /^# =+$/ { rule++; next }
        rule % 2 == 1 && /^# / { title = substr($0, 3); print "S", title; in_desc = 1; next }
        /^# --- .* ---$/ { name = $0; sub(/^# --- /, "", name); sub(/ ---$/, "", name); print "U", name; n = 0; in_desc = 0; next }
        /^$/ { n = 0; in_desc = 0; next }
        /^#/ {
            line = $0
            sub(/^# ?/, "", line)
            if (in_desc)
                print "D", line
            else
                buf[++n] = line
            next
        }
        /^[A-Z][A-Z0-9_]*=/ {
            key = $0
            sub(/=.*/, "", key)
            for (i = 1; i <= n; i++)
                print "C", buf[i]
            print "K", key
            n = 0
            in_desc = 0
        }
    ' "$top/etc/autoupgrade.conf.example" | awk -F '\t' '!(NR == 1 && $1 == "D")'
}

# remote_host_script - shell code for the host that prints one "#host"
# line: the system, Alpine root on disk or in RAM, the Xen role and guest
# type, the same detection autoupgrade itself uses. $ROOT is a test root
remote_host_script() {
    cat <<'SCRIPT'
# What kind of host: autoupgrade's own detection, so the menus can leave out
# what does not apply (diskless Alpine, Xen dom0 or guest)
os=$(sed -n 's/^ID=//p' "$ROOT/etc/os-release" 2>/dev/null | tr -d '"')
name=$(sed -n 's/^PRETTY_NAME=//p' "$ROOT/etc/os-release" 2>/dev/null | tr -d '"')
mode=""
if [ "$os" = alpine ]; then
    mode=sys
    if [ "$(awk '$2 == "/" { t = $3 } END { print t }' "$ROOT/proc/mounts" 2>/dev/null)" = tmpfs ]; then
        mode=diskless
    fi
fi
xen=none
if grep -q control_d "$ROOT/proc/xen/capabilities" 2>/dev/null; then
    xen=dom0
elif [ -d "$ROOT/proc/xen" ] || [ "$(cat "$ROOT/sys/hypervisor/type" 2>/dev/null)" = xen ]; then
    xen=domU
fi
guest=$(cat "$ROOT/sys/hypervisor/guest_type" 2>/dev/null)
if [ -z "$os" ]; then
    xen=""
fi
echo "#host os=$os mode=$mode xen=$xen guest=$guest name=$name"
SCRIPT
}

# remote_sched_script - shell code for the host that prints its "#sched"
# line: when the daily run starts, in the host's own time zone ("daily
# 03:15 +07", "~30min" for the timer's random delay), "none" or "unknown".
# $ROOT is a test root
remote_sched_script() {
    cat <<'SCRIPT'
sched=none
tz=$(date +%Z 2>/dev/null)
timer=$ROOT/etc/systemd/system/autoupgrade.timer
cron=$ROOT/etc/crontabs/root
if [ -f "$timer" ] && [ -e "$ROOT/etc/systemd/system/timers.target.wants/autoupgrade.timer" ]; then
    sched=$(awk -F= -v tz="$tz" '
        $1 == "OnCalendar" { cal = $2 }
        $1 == "RandomizedDelaySec" { d = $2 }
        END {
            s = cal
            if (cal ~ /^\*-\*-\* [0-9][0-9]?:[0-9][0-9]/) {
                split(substr(cal, 7), t, ":")
                s = sprintf("daily %02d:%02d", t[1], t[2])
            }
            if (tz != "")
                s = s " " tz
            if (d != "" && d != "0")
                s = s " ~" d
            print s
        }' "$timer")
elif [ -f "$cron" ]; then
    if crons=$(cat "$cron" 2>/dev/null || sudo -n cat "$cron" 2>/dev/null); then
        sched=$(printf '%s\n' "$crons" | awk -v tz="$tz" '
            !/^[ \t]*#/ && /sbin\/autoupgrade/ && $1 !~ /^@/ {
                s = $1 " " $2 " " $3 " " $4 " " $5
                if ($1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 == "*" && $4 == "*") {
                    split("Sun Mon Tue Wed Thu Fri Sat Sun", day, " ")
                    days = ($5 == "*" ? "daily" : ($5 ~ /^[0-7]$/ ? day[$5 + 1] : "days " $5))
                    s = sprintf("%s %02d:%02d", days, $2, $1)
                }
                print s (tz != "" ? " " tz : "")
                exit
            }')
        sched=${sched:-none}
    else
        sched=unknown
    fi
fi
echo "#sched $sched"
SCRIPT
}

# remote_disks_script - disks_state for a script that runs on a host (it
# needs $AU_ROOT): what src/lib/disks.sh has up to disks_details, out of the
# build here. Nothing with a build from before that
remote_disks_script() {
    sed -n '/^# ---- lib\/disks\.sh ----$/,/^# disks_details - /p' "$top/dist/autoupgrade" 2>/dev/null | sed '/^# disks_details - /d'
}

# remote_info_script - shell code for the host that prints its "#info"
# line, after the "#host" and "#sched" code ($xen and $sched): times in
# seconds since 1970 ("-" not known, "?" not readable without root)
remote_info_script() {
    remote_own_zfs_script
    remote_disks_script
    cat <<'SCRIPT'
i_sudo=""
if [ "$(id -u)" != 0 ] && sudo -n true 2>/dev/null; then
    i_sudo="sudo -n"
fi
i_state=$ROOT/var/lib/autoupgrade/state
if [ ! -d "$ROOT/var/lib/autoupgrade" ] && [ -d "$ROOT/run/autoupgrade/state" ]; then
    i_state=$ROOT/run/autoupgrade/state
fi
# The time once, as seconds and as a clock: two readings can lie on both
# sides of a second, and the next run would be a second off
i_stamp=$(date '+%s %H %M %S %w')
i_now=${i_stamp%% *}
# The next daily run: the timer knows it, otherwise from the schedule
i_next=""
if [ -z "$ROOT" ] && [ -e /etc/systemd/system/timers.target.wants/autoupgrade.timer ] && command -v systemctl >/dev/null 2>&1; then
    i_v=$(systemctl show -p NextElapseUSecRealtime --value --timestamp=unix autoupgrade.timer 2>/dev/null)
    case "$i_v" in
    @[0-9]*) i_next=${i_v#@} ;;
    esac
fi
if [ -z "$i_next" ]; then
    i_next=$(printf '%s\n' "$sched" | awk -v now="$i_now" -v t="${i_stamp#* }" '
        $2 ~ /^[0-9][0-9]:[0-9][0-9]$/ {
            split(t, c, " ")
            wd = -1
            if ($1 != "daily") {
                wd = index("SunMonTueWedThuFriSat", $1)
                if (wd == 0 || wd % 3 != 1)
                    exit
                wd = (wd - 1) / 3
            }
            split($2, hm, ":")
            today = now - (c[1] * 3600 + c[2] * 60 + c[3])
            at = hm[1] * 3600 + hm[2] * 60
            for (d = 0; d <= 7; d++) {
                if (wd >= 0 && (c[4] + d) % 7 != wd)
                    continue
                if (today + d * 86400 + at > now) {
                    print today + d * 86400 + at
                    exit
                }
            }
        }')
fi
i_boot=$(awk '$1 == "btime" { print $2 }' "$ROOT/proc/stat" 2>/dev/null)
# autoupgrade's own notes; its state directory is root's
i_run="" i_upg="" i_pending=0 i_rsched=0 i_running=0
if [ -d "$ROOT/var/lib/autoupgrade" ] && ! $i_sudo ls "$i_state" >/dev/null 2>&1; then
    i_run="?" i_upg="?" i_pending="?" i_running="?"
else
    i_run=$($i_sudo cat "$i_state/last_run" 2>/dev/null | awk 'NR == 1 { e = $1; $1 = ""; sub(/^ /, ""); gsub(/ /, "_"); print e ":" $0 }')
    i_upg=$($i_sudo cat "$i_state/last_upgrade" 2>/dev/null | awk 'NR == 1 { print $1 ":" $2 }')
    # Pending only in the boot it was noted in: a reboot since has done it,
    # even before autoupgrade clears the note (its next run or post-boot)
    if $i_sudo test -f "$i_state/pending_reboot"; then
        i_pending=1
        i_pboot=$($i_sudo cat "$i_state/pending_reboot_boot_id" 2>/dev/null)
        if [ -n "$i_pboot" ] && [ "$i_pboot" != "$(cat "$ROOT/proc/sys/kernel/random/boot_id" 2>/dev/null || echo unknown)" ]; then
            i_pending=0
        fi
    fi
    if [ -e "$ROOT/run/autoupgrade.lock" ] && command -v flock >/dev/null 2>&1 && $i_sudo test -r "$ROOT/run/autoupgrade.lock"; then
        if ! $i_sudo flock -n "$ROOT/run/autoupgrade.lock" true 2>/dev/null; then
            i_running=1
        fi
    fi
fi
# A reboot that waits: shutdown -r +N, or autoupgrade's own sleep
i_pid=$($i_sudo cat "$ROOT/run/autoupgrade/reboot.pid" 2>/dev/null)
i_rat=""
if [ -e "$ROOT/run/systemd/shutdown/scheduled" ]; then
    i_rsched=1
    i_rat=$($i_sudo awk -F = '$1 == "USEC" { printf "%d", $2 / 1000000 }' "$ROOT/run/systemd/shutdown/scheduled" 2>/dev/null)
elif [ -n "$i_pid" ] && [ -d "/proc/$i_pid" ]; then
    i_rsched=1
    # autoupgrade's own wait: the script's time and its sleep
    i_w="$ROOT/run/autoupgrade/autoupgrade-reboot"
    i_s=$($i_sudo awk '$1 == "sleep" { print $2; exit }' "$i_w" 2>/dev/null)
    i_m=$($i_sudo date -r "$i_w" +%s 2>/dev/null)
    if [ -n "$i_s" ] && [ -n "$i_m" ]; then
        i_rat=$((i_m + i_s))
    fi
fi
# The last change to the installed packages, whoever made it
i_pkgs=""
for i_db in /lib/apk/db/installed /var/lib/dpkg/status /var/lib/pacman/local; do
    if [ -e "$ROOT$i_db" ]; then
        i_pkgs=$(date -r "$ROOT$i_db" +%s 2>/dev/null)
        break
    fi
done
# Proxmox VE: its version, from the package database
i_pve=$(awk '/^Package: pve-manager$/ { p = 1; next } p && /^Version: / { print $2; exit } /^$/ { p = 0 }' "$ROOT/var/lib/dpkg/status" 2>/dev/null)
# The guests running there, to put them under it: a Xen dom0's domains, a
# Proxmox VE host's VMs and containers
i_domus=""
if [ "$xen" = dom0 ]; then
    i_domus=$($i_sudo xl list 2>/dev/null | awk 'NR > 1 && $1 != "Domain-0" { printf "%s%s", s, $1; s = "," }')
elif [ -n "$i_pve" ]; then
    i_domus=$(
        {
            $i_sudo qm list 2>/dev/null | awk 'NR > 1 && $3 == "running" { print $2 }'
            $i_sudo pct list 2>/dev/null | awk 'NR > 1 && $2 == "running" { print $NF }'
        } | awk '$1 != "" { printf "%s%s", s, $1; s = "," }'
    )
fi
# The guests that do not run, though there is a configuration for them: "!"
# in front of one that is to start with the host. Xen: the auto start
# directory, then /etc/xen/*.cfg; Proxmox VE: stopped VMs and containers
# that are no templates (at most 60)
i_offs=""
if [ "$xen" = dom0 ] && $i_sudo xl list >/dev/null 2>&1; then
    i_auto=$(sed -n 's/^[[:space:]]*\(AUTODIR\|XENDOMAINS_AUTO\)=//p' "$ROOT/etc/conf.d/xendomains" "$ROOT/etc/default/xendomains" 2>/dev/null | tail -n 1 | tr -d "\"' ")
    i_offs=$(
        for i_f in "$ROOT${i_auto:-/etc/xen/auto}"/* - "$ROOT"/etc/xen/*.cfg; do
            if [ "$i_f" = - ]; then
                echo "-"
            elif [ -f "$i_f" ]; then
                $i_sudo sed -n "s/^[[:space:]]*name[[:space:]]*=[[:space:]]*[\"']\([A-Za-z0-9._-]*\)[\"'].*/\1/p" "$i_f" 2>/dev/null | head -n 1
            fi
        done | awk -v on=",$i_domus," '
            $0 == "-" { rest = 1; next }
            $0 != "" && !seen[$0]++ && !index(on, "," $0 ",") && n < 60 { n++; printf "%s%s%s", s, (rest ? "" : "!"), $0; s = "," }'
    )
elif [ -n "$i_pve" ]; then
    i_offs=$(
        {
            $i_sudo qm list 2>/dev/null | awk 'NR > 1 && $3 == "stopped" { print "qemu-server", $1, $2 }'
            $i_sudo pct list 2>/dev/null | awk 'NR > 1 && $2 == "stopped" { print "lxc", $1, $NF }'
        } | while read -r i_k i_id i_n; do
            i_c=$($i_sudo sed '/^\[/,$d' "$ROOT/etc/pve/$i_k/$i_id.conf" 2>/dev/null)
            if ! printf '%s\n' "$i_c" | grep -q '^template: *1'; then
                printf '%s%s\n' "$(printf '%s\n' "$i_c" | grep -q '^onboot: *1' && echo '!')" "$i_n"
            fi
        done | tr -c 'A-Za-z0-9._!\n-' '_' | awk 'NR <= 60 && $0 != "" { printf "%s%s", s, $0; s = "," }'
    )
fi
# Which guest uses which driver domain, from xenstore: GUEST:DOMAIN+...
# for every guest with a disk or (marked ~) only a network device served
# by another guest; the disks' domains come first
i_deps=""
if [ "$xen" = dom0 ] && command -v xenstore-ls >/dev/null 2>&1; then
    i_deps=$($i_sudo xenstore-ls -f /local/domain 2>/dev/null | awk '
        {
            n = split($1, p, "/")
            v = $3
            gsub(/"/, "", v)
        }
        n == 5 && p[2] == "local" && p[3] == "domain" && p[5] == "name" {
            gsub(/[^A-Za-z0-9._-]/, "_", v)
            name[p[4]] = v
            next
        }
        n == 8 && p[5] == "device" && (p[6] == "vbd" || p[6] == "vif") && p[8] == "backend-id" && v != "0" && v != p[4] {
            if (!(p[4] in seen))
                order[++no] = p[4]
            seen[p[4]] = 1
            if (p[6] == "vbd" && !((p[4], v) in disk)) {
                disk[p[4], v] = 1
                dl[p[4]] = dl[p[4]] " " v
            } else if (p[6] == "vif" && !((p[4], v) in net)) {
                net[p[4], v] = 1
                nl[p[4]] = nl[p[4]] " " v
            }
        }
        END {
            for (i = 1; i <= no; i++) {
                d = order[i]
                if (!(d in name))
                    continue
                out = ""
                nd = split(dl[d], a, " ")
                for (j = 1; j <= nd; j++)
                    if (a[j] in name)
                        out = out (out == "" ? "" : "+") name[a[j]]
                nn = split(nl[d], a, " ")
                for (j = 1; j <= nn; j++)
                    if ((a[j] in name) && !((d, a[j]) in disk))
                        out = out (out == "" ? "" : "+") "~" name[a[j]]
                if (out != "") {
                    printf "%s%s:%s", sep, name[d], out
                    sep = ","
                }
            }
        }')
fi
# The guests a dom0 stopped for a driver domain's reboot and could not
# start again
i_waiting=""
if [ "$xen" = dom0 ]; then
    i_waiting=$($i_sudo cat "$i_state/xen_waiting" 2>/dev/null | awk '$1 != "" { printf "%s%s", s, $1; s = "," }')
fi
# The release of the system: Alpine's whole number, Debian's point release
i_osver=$(sed -n 's/^VERSION_ID=//p' "$ROOT/etc/os-release" 2>/dev/null | tr -d '"' | head -n 1)
if [ -s "$ROOT/etc/alpine-release" ]; then
    i_osver=$(head -n 1 "$ROOT/etc/alpine-release")
elif grep -q '^[0-9][0-9]*\.[0-9]' "$ROOT/etc/debian_version" 2>/dev/null; then
    i_osver=$(head -n 1 "$ROOT/etc/debian_version")
fi
i_osver=$(printf '%s' "$i_osver" | tr -c 'A-Za-z0-9._~+-' '_')
# The restricted way in (the gate), when it is set up: its user
i_gate=$(head -n 1 "$ROOT/etc/autoupgrade/gate-user" 2>/dev/null | tr -c -d 'a-z0-9_-')
# What its gate forwards to, on a jump host; "?" when a gate from before
# that was written down is there
i_gopen=$(head -n 1 "$ROOT/etc/autoupgrade/gate-open" 2>/dev/null | tr -c -d 'A-Za-z0-9.:,_-')
if [ -n "$i_gate" ] && [ ! -f "$ROOT/etc/autoupgrade/gate-open" ]; then
    i_gopen="?"
fi
# Snapshots: whether a release upgrade takes one here (SNAPSHOT of the
# settings), how many datasets of its own the host names for it, and the
# ZFS snapshots autoupgrade has here (its list in the state directory, the
# newest 100)
i_conf=$($i_sudo cat "$ROOT/etc/autoupgrade/autoupgrade.conf" 2>/dev/null)
i_snap=$(printf '%s\n' "$i_conf" | sed -n 's/^SNAPSHOT="\{0,1\}\([a-z]*\).*/\1/p' | tail -n 1)
i_snapown=$(printf '%s\n' "$i_conf" | sed -n 's/^SNAPSHOT_DATASETS=//p' | tail -n 1 | tr -d '"' | wc -w | tr -d ' ')
# None named, but / is on ZFS here: found (own_zfs), and snapauto says so
i_snapauto=0
if [ "$i_snapown" = 0 ]; then
    i_snapown=$(own_zfs | wc -l | tr -d ' ')
    if [ "$i_snapown" -gt 0 ]; then
        i_snapauto=1
    fi
fi
i_snaps=$($i_sudo cat "$i_state/snapshots" 2>/dev/null | grep '@autoupgrade-' | tail -n 100 | tr -c 'A-Za-z0-9._:/@+\n-' '_' | awk '{ printf "%s%s", s, $0; s = "," }')
# What such a snapshot takes and leaves out, of this host and of the Xen
# guests on it, as the program itself says it (--snapshot-plan, 0.9.173):
# WHO|KIND|WHAT|WHY with ";" between them, KIND one sign: + taken, - left
# out by the pattern WHY, ~ a disk of its own, > served by the domain WHY,
# ! not on ZFS, 0 not there, . mounted on WHY and not in it, = a pattern
# of SNAPSHOT_EXCLUDE. "@" stands for * and "%" for ? in a pattern
i_splan=""
i_prog=${PROG:-$ROOT/usr/local/sbin/autoupgrade}
if { [ "$xen" = dom0 ] || [ "$i_snapown" -gt 0 ]; } && grep -q -e '--snapshot-plan' "$i_prog" 2>/dev/null; then
    i_splan=$(AU_ROOT="$ROOT" $i_sudo timeout 30 "$i_prog" --snapshot-plan 2>/dev/null </dev/null | awk -F '\t' '
        BEGIN {
            k["take"] = "+"; k["skip"] = "-"; k["own"] = "~"; k["elsewhere"] = ">"
            k["bad"] = "!"; k["gone"] = "0"; k["not"] = "."; k["rule"] = "="
        }

        NF >= 3 && ($2 in k) && n < 300 {
            gsub(/[*]/, "@")
            gsub(/[?]/, "%")
            for (i = 1; i <= 4; i++)
                gsub(/[^A-Za-z0-9._:\/@%+-]/, "_", $i)
            printf "%s%s|%s|%s|%s", (n++ ? ";" : ""), $1, k[$2], $3, $4
        }')
fi
# The md arrays and the ZFS pools: "-" none here, "ok", or what is wrong,
# each as SEV:TEXT (2 broken, 1 a sign of it), "~" for a space and ";" for
# a comma in it
i_disks=""
if command -v disks_state >/dev/null 2>&1; then
    i_disks=$(
        AU_ROOT=$ROOT
        AU_DISKS_WAIT=5
        disks_state 2>/dev/null | awk '
            { sev = $1; sub(/^[a-z]+ /, ""); any = 1 }
            sev == "ok" || n >= 8 { next }

            {
                gsub(/,/, ";")
                gsub(/ /, "~")
                gsub(/[^A-Za-z0-9._:\/()%;~+-]/, "_")
                printf "%s%d:%s", (n++ ? "," : ""), (sev == "fail" ? 2 : 1), substr($0, 1, 240)
            }

            END { if (any && !n) printf "ok" }'
    )
fi
# The logs: the size of /var/log in KiB, what is free on the file system
# they are on, and the time here. The control center keeps an earlier
# answer next to it and says how fast they grow
i_logkb=$($i_sudo du -sk "$ROOT/var/log" 2>/dev/null | awk '{ print $1; exit }')
i_logfree=$(df -Pk "$ROOT/var/log" 2>/dev/null | awk 'NR == 2 { print $4 }')
# The WireGuard watchdog (WG_WATCH): "on" with it, then for every
# interface it has looked at IF:STATUS:COUNT:LAST:SINCE:NOKEEP, as it
# keeps them in /run: ok, stuck, failed or partly; how often it brought
# the tunnel back since the boot and when last; since when it is without
# a handshake; how many peers with an endpoint have no keepalive
i_wgw=""
if [ -e "$ROOT/etc/autoupgrade/wg-watch" ]; then
    i_wgw=on
    for i_f in "$ROOT"/run/autoupgrade-wg-watch/*.state; do
        if [ -f "$i_f" ]; then
            i_n=${i_f##*/}
            i_wgw="$i_wgw,$(awk -F = -v n="${i_n%.state}" '{ v[$1] = $2 } END { printf "%s:%s:%d:%d:%d:%d", n, (v["status"] == "" ? "ok" : v["status"]), v["count"], v["last"], v["since"], v["nokeep"] }' "$i_f" | tr -c 'A-Za-z0-9_.:-' '_')"
        fi
    done
fi
# Xen: the hypervisor as it is seen here (a guest sees the same as its
# dom0): its version and a sum over its build. On a dom0 the kernel
# compressions its loader unpacks itself, by the libraries libxenguest is
# linked against ("none"; "?" when the library is not found). On a guest
# what it was told about its dom0 at a deploy (NAME/FORMATS/HYPERVISOR).
# The same tests as in autoupgrade (src/lib/xenkernel.sh)
i_xhv=""
i_xload=""
i_xtold=""
if [ "$xen" = dom0 ] || [ "$xen" = domU ]; then
    i_v="$(cat "$ROOT/sys/hypervisor/version/major" 2>/dev/null).$(cat "$ROOT/sys/hypervisor/version/minor" 2>/dev/null)$(cat "$ROOT/sys/hypervisor/version/extra" 2>/dev/null)"
    if [ "$i_v" != . ]; then
        i_xhv="$(printf '%s' "$i_v" | tr -c 'A-Za-z0-9._' '_')-$(cat "$ROOT/sys/hypervisor/compilation/compile_date" "$ROOT/sys/hypervisor/properties/changeset" 2>/dev/null | cksum | awk '{ print $1 }')"
    fi
fi
if [ "$xen" = dom0 ]; then
    i_xfound=0
    for i_f in "$ROOT"/usr/lib/libxenguest.so.* "$ROOT"/usr/lib/*-linux-gnu/libxenguest.so.* "$ROOT"/usr/lib64/libxenguest.so.* "$ROOT"/usr/local/lib/libxenguest.so.*; do
        if [ -f "$i_f" ]; then
            for i_p in libz.so:gzip libbz2.so:bzip2 liblzma.so:xz liblzma.so:lzma liblzo2.so:lzo libzstd.so:zstd; do
                if LC_ALL=C grep -qF "${i_p%%:*}" "$i_f" 2>/dev/null; then
                    i_xload="$i_xload,${i_p#*:}"
                fi
            done
            i_xload=${i_xload#,}
            i_xload=${i_xload:-none}
            i_xfound=1
            break
        fi
    done
    if [ "$i_xfound" = 0 ]; then
        i_xload="?"
    fi
fi
if [ "$xen" = domU ]; then
    i_xtold=$(head -n 1 "$ROOT/etc/autoupgrade/xen-dom0" 2>/dev/null | tr -c -d 'A-Za-z0-9._, -' | tr ' ' '/')
fi
echo "#info next=${i_next:--} boot=${i_boot:--} run=${i_run:--} upg=${i_upg:--} pkgs=${i_pkgs:--} pending=$i_pending rsched=$i_rsched rat=${i_rat:--} running=$i_running kernel=$(uname -r 2>/dev/null) domus=${i_domus:--} offs=${i_offs:--} os=${os:--} osver=${i_osver:--} pve=${i_pve:--} deps=${i_deps:--} waiting=${i_waiting:--} tz=$(date +%Z 2>/dev/null | tr -d ' ' | grep . || echo -) tzoff=$(date +%z 2>/dev/null | grep . || echo -) gate=${i_gate:--} gopen=${i_gopen:--} xhv=${i_xhv:--} xload=${i_xload:--} xtold=${i_xtold:--} snap=${i_snap:--} snapown=${i_snapown:-0} snaps=${i_snaps:--} snapauto=$i_snapauto splan=${i_splan:--} disks=${i_disks:--} wgw=${i_wgw:--} logkb=${i_logkb:--} logfree=${i_logfree:--} logat=$(date +%s)"
SCRIPT
}

# host_describe HOSTLINE - the "#host" line in words: "Alpine Linux v3.24,
# root on disk, Xen guest (PVH)"
host_describe() {
    _hd_line=${1#\#host }
    _hd_name=$(printf '%s' "$_hd_line" | sed -n 's/.* name=//p')
    _hd_os=$(printf '%s' "$_hd_line" | tr ' ' '\n' | sed -n 's/^os=//p')
    _hd_mode=$(printf '%s' "$_hd_line" | tr ' ' '\n' | sed -n 's/^mode=//p')
    _hd_xen=$(printf '%s' "$_hd_line" | tr ' ' '\n' | sed -n 's/^xen=//p')
    _hd_guest=$(printf '%s' "$_hd_line" | tr ' ' '\n' | sed -n 's/^guest=//p')
    _hd=${_hd_name:-$_hd_os}

    case "$_hd_mode" in
    sys) _hd="$_hd, root on disk" ;;
    diskless) _hd="$_hd, diskless (root in RAM)" ;;
    esac

    case "$_hd_xen" in
    dom0) _hd="$_hd, Xen dom0" ;;
    domU) _hd="$_hd, Xen guest${_hd_guest:+ ($_hd_guest)}" ;;
    esac

    printf '%s' "$_hd"
}

# Script run on the host: current values (newlines as \n) and the names
# of the keys in the secrets file, after the "#host" line
remote_read_script() {
    remote_host_script
    cat <<'SCRIPT'
conf=$ROOT/etc/autoupgrade/autoupgrade.conf
secrets=$ROOT/etc/autoupgrade/secrets
echo "#hostname $(cat "$ROOT/etc/hostname" 2>/dev/null || hostname)"
if [ -f "$conf" ]; then
    echo "#config"
    . "$conf"
fi
for k in $KEYS; do
    eval "isset=\${$k+x}"
    if [ "$isset" = x ]; then
        eval "v=\$$k"
        printf '%s=%s\n' "$k" "$(printf '%s' "$v" | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }')"
    fi
done
# Writable disk filesystems, as places to build a kernel set: path, type,
# MB free
awk '$3 ~ /^(ext[234]|xfs|btrfs|f2fs|jfs|zfs|nilfs2)$/ && $4 ~ /(^|,)rw(,|$)/ { print $2 "\t" $3 }' "$ROOT/proc/mounts" 2>/dev/null |
    while IFS='	' read -r m t; do
        case "$m" in
        / | *\\*) continue ;;
        esac
        f=$(df -Pm "$ROOT$m" 2>/dev/null | awk 'NR == 2 { print $4 }')
        printf '#mount %s\t%s\t%s\n' "$m" "$t" "$f"
    done
# Daily run: root crontab line (OpenRC) or the enabled systemd timer
cron=$ROOT/etc/crontabs/root
timer=$ROOT/etc/systemd/system/autoupgrade.timer
sched=""
if [ -f "$cron" ] && grep -q "$PREFIX/sbin/autoupgrade" "$cron"; then
    sched=$(grep "$PREFIX/sbin/autoupgrade" "$cron" | awk 'NR == 1 { printf "%02d:%02d", $2, $1 }')
elif [ -e "$ROOT/etc/systemd/system/timers.target.wants/autoupgrade.timer" ]; then
    sched=$(sed -n 's/^OnCalendar=[^ ]* \([0-9][0-9]:[0-9][0-9]\).*/\1/p' "$timer")
elif [ -x "$ROOT$PREFIX/sbin/autoupgrade" ]; then
    sched=off
fi
echo "#schedule $sched"
# The installed program: version and revision, read from the file
prog=$ROOT$PREFIX/sbin/autoupgrade
if [ -f "$prog" ]; then
    echo "#installed $(sed -n 's/^AU_VERSION="\(.*\)"$/\1/p' "$prog" | head -n 1) $(sed -n 's/^AU_GITREV="\(.*\)"$/\1/p' "$prog" | head -n 1)"
fi
echo "#secrets"
if [ -f "$secrets" ]; then
    sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/\1/p' "$secrets"
fi
SCRIPT
}

# The default value of KEY from the example file
example_value() {
    (
        # shellcheck source=/dev/null
        . "$top/etc/autoupgrade.conf.example"
        eval "printf '%s' \"\${$1}\""
    )
}

# valid_value KEY VALUE - check one value with autoupgrade's own rules;
# prints the reason when it is refused
valid_value() {
    (
        # Load the functions only, no logging to syslog or a file
        export AU_TEST_SOURCE=1 AU_SYSLOG=0 AU_LOG_FILE=""
        # shellcheck source=/dev/null
        . "$top/dist/autoupgrade"
        config_defaults
        eval "$1=\$2"
        config_validate
    ) 2>&1 | sed -n 's/.*\[ERROR\] //p' | grep . && return 1
    return 0
}

# Menu of the configuration: categories, each with the sections of the
# example config; sections with "# --- Name ---" markers get a submenu
category_of() {
    case "$1" in
    Notifications*) echo "Reporting" ;;
    Reboots*) echo "Schedule and reboots" ;;
    Packages* | Service* | Docker* | Release*) echo "Updates" ;;
    Kernel* | Diskless* | Xen*) echo "Kernel and boot" ;;
    Disk*) echo "Disk space and logs" ;;
    Backup*) echo "Backup" ;;
    *) echo "Other" ;;
    esac
}

# Short description of a category for the main menu
category_hint() {
    case "$1" in
    Reporting) echo "email, mail server, webhook" ;;
    "Schedule and reboots") echo "daily run time, reboot policy and window" ;;
    Updates) echo "packages, service restarts, Docker, release upgrades" ;;
    "Kernel and boot")
        # Only what this host shows
        _ch_hint="kernel checks, fallback"

        if grep -q '	Diskless' "$stage/sections"; then
            _ch_hint="$_ch_hint, diskless"
        fi

        if grep -q '	Xen ' "$stage/sections"; then
            _ch_hint="$_ch_hint, Xen"
        fi

        echo "$_ch_hint"
        ;;
    "Disk space and logs") echo "free space limits, log retention" ;;
    Backup) echo "what --backup fetches from this host" ;;
    esac
}

# host_field NAME - one field of the "#host" line read from the host
host_field() {
    sed -n 's/^#host //p' "$stage/current" | head -n 1 | tr ' ' '\n' | sed -n "s/^$1=//p"
}

# hl LABEL - a label of the menu header, padded so the values line up
hl() {
    printf '%-11s' "$1:"
}

# hv VALUE - a value inside a header line, in bold
hv() {
    printf '%s%s%s' "$V_ON" "$1" "$V_OFF"
}

# host_filter - leave out the sections that cannot apply to this host, and
# describe the host and what was left out in $stage/hostinfo
host_filter() {
    _hf_os=$(host_field os)
    _hf_mode=$(host_field mode)
    _hf_xen=$(host_field xen)
    : >"$stage/hostinfo"

    # Nothing known (an old or unusual host): every section stays
    if [ -z "$_hf_os" ]; then
        return 0
    fi

    # Title beginnings of the sections that cannot apply, one per line
    _hf_drop=""

    if [ "$_hf_mode" != diskless ]; then
        _hf_drop="Diskless"
    fi

    if [ "$_hf_xen" != dom0 ]; then
        _hf_drop="$_hf_drop|Xen dom0"
    fi

    if [ "$_hf_xen" != domU ]; then
        _hf_drop="$_hf_drop|Xen guest"
    fi

    _hf_desc=$(host_describe "$(sed -n 's/^#host //p' "$stage/current" | head -n 1)")

    printf '  %s%s\n' "$(hl "This host")" "$(hv "$_hf_desc")" >"$stage/hostinfo"

    # The sections left out, by the start of their title
    awk -F '\t' -v drop="$_hf_drop" '
        BEGIN { n = split(drop, d, "|") }
        {
            for (i = 1; i <= n; i++) {
                if (d[i] != "" && index($2, d[i]) == 1) {
                    t = $2
                    sub(/ \(.*/, "", t)
                    print t > "/dev/stderr"
                    next
                }
            }
            print
        }' "$stage/sections" >"$stage/sections.new" 2>"$stage/sections.gone"
    mv "$stage/sections.new" "$stage/sections"

    if [ -s "$stage/sections.gone" ]; then
        printf '  %s%s (they do not apply here)\n' "$(hl "Not shown")" \
            "$(paste -s -d ',' "$stage/sections.gone" | sed 's/,/, /g')" >>"$stage/hostinfo"
    fi
}

# menu_load - turn the example config into the files the menus read:
# sections (index, title, category), subs (section, name), keys (key,
# section, sub), help/KEY (comments) and desc/INDEX (section text)
menu_load() {
    mkdir -p "$stage/help" "$stage/desc" "$stage/pending"
    : >"$stage/sections"
    : >"$stage/subs"
    : >"$stage/keys"
    sec=0
    sub=""
    tab=$(printf '\t')

    while IFS="$tab" read -r kind text; do

        case "$kind" in
        S)
            sec=$((sec + 1))
            sub=""
            printf '%s\t%s\t%s\n' "$sec" "$text" "$(category_of "$text")" >>"$stage/sections"
            : >"$stage/desc/$sec"
            : >"$stage/help.next"
            ;;
        D) printf '%s\n' "$text" >>"$stage/desc/$sec" ;;
        U)
            sub=$text
            printf '%s\t%s\n' "$sec" "$sub" >>"$stage/subs"
            ;;
        C) printf '%s\n' "$text" >>"$stage/help.next" ;;
        K)
            mv "$stage/help.next" "$stage/help/$text"
            : >"$stage/help.next"
            printf '%s\t%s\t%s\n' "$text" "$sec" "$sub" >>"$stage/keys"

            # The SMTP password belongs next to the login, kept in secrets
            if [ "$text" = SMTP_USER ]; then
                printf 'Password for the submission login (secrets file, never shown)\n' \
                    >"$stage/help/SMTP_PASSWORD"
                printf 'SMTP_PASSWORD\t%s\t%s\n' "$sec" "$sub" >>"$stage/keys"
            fi
            ;;
        esac
    done <"$stage/records"
}

# host_value KEY - the value the host uses now (example default if unset),
# newlines as \n
host_value() {
    if grep -q "^$1=" "$stage/current"; then
        sed -n "s/^$1=//p" "$stage/current" | head -n 1
    else
        example_value "$1" | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }'
    fi
}

# value_of KEY - the value after this session's changes
value_of() {
    if [ -f "$stage/pending/$1" ]; then
        cat "$stage/pending/$1"
    else
        host_value "$1"
    fi
}

# Display of a value in a list: changed mark, secrets hidden, long values cut
value_cell() {
    _vc_mark=" "

    if [ -f "$stage/pending/$1" ]; then
        _vc_mark="${c_ok}*${c_off}"
    fi

    if [ "$1" = SMTP_PASSWORD ]; then

        if [ -s "$stage/pending/$1" ]; then
            _vc_val="(new, hidden)"
        elif [ -f "$stage/pending/$1" ]; then
            _vc_val="(removed)"
        elif grep -qx SMTP_PASSWORD "$stage/current-secrets"; then
            _vc_val="(set)"
        else
            _vc_val=""
        fi
    else
        _vc_val=$(value_of "$1")
    fi

    # An empty login is the MAIL_FROM address: say which
    if [ "$1" = SMTP_USER ] && [ -z "$_vc_val" ]; then
        _vc_from=$(value_of MAIL_FROM)
        _vc_addr=$(printf '%s' "$_vc_from" | sed -n 's/.*<\(.*\)>.*/\1/p')
        _vc_val="(same as MAIL_FROM: ${_vc_addr:-${_vc_from:-autoupgrade@<host name>}})"
    fi

    if [ "${#_vc_val}" -gt 44 ]; then
        _vc_val="$(printf '%s' "$_vc_val" | cut -c1-41)..."
    fi

    printf '%s %s' "$_vc_mark" "$(show_value "$_vc_val")"
}

# menu_header TITLE - a coloured title line
menu_header() {
    printf '\n%s== %s %s%s\n' "$c_head" "$1" \
        "$(printf '%*s' $((60 - ${#1})) '' | tr ' ' '=')" "$c_off" >&2
}

# menu_item KEY TEXT [HINT]
menu_item() {
    if [ -n "${3:-}" ]; then
        printf '  %s%3s)%s %-28s %s%s%s\n' "$c_bold" "$1" "$c_off" "$2" "$c_dim" "$3" "$c_off" >&2
    else
        printf '  %s%3s)%s %s\n' "$c_bold" "$1" "$c_off" "$2" >&2
    fi
}

# fit TEXT MAX - TEXT cut at a word boundary to MAX characters
fit() {
    printf '%s\n' "$1" | awk -v max="$2" '{
        sub(/ +$/, "")
        if (length($0) <= max) { print; exit }
        out = ""
        for (i = 1; i <= NF; i++) {
            if (length(out) + length($i) + 4 > max) break
            out = out (out == "" ? "" : " ") $i
        }
        print out " ..."
    }'
}

# enum_values KEY - the allowed values of a setting with a fixed choice
enum_values() {
    sed -n "s/^ *config_check_enum $1 \"\\\$$1\" //p" "$top/dist/autoupgrade" | head -n 1
}

# menu_choose PROMPT - read a menu choice into $answer; the end of the
# input (a closed terminal or answer file) quits without changes
menu_choose() {
    ask "$1"

    if [ "$answer_eof" = 1 ]; then
        printf '\nInput ended, nothing done.\n' >&2
        exit 1
    fi
}

# count_changes [SECTION...] - changed settings, all or in these sections
count_changes() {
    if [ $# = 0 ]; then
        _cc=$(find "$stage/pending" -type f | wc -l | tr -d ' ')
    else
        _cc=0

        for _cc_file in "$stage/pending"/*; do
            [ -f "$_cc_file" ] || continue
            _cc_key=${_cc_file##*/}
            _cc_sec=$(awk -F '\t' -v k="$_cc_key" '$1 == k { print $2 }' "$stage/keys")

            case " $* " in
            *" $_cc_sec "*) _cc=$((_cc + 1)) ;;
            esac
        done
    fi

    # The daily run time counts with the reboot settings
    if [ "${schedule_new:-}" != "${schedule_now:-}" ]; then

        case " ${*:-$schedule_section} " in
        *" $schedule_section "*) _cc=$((_cc + 1)) ;;
        esac
    fi

    if [ "$_cc" -gt 0 ]; then
        printf '(%s changed)' "$_cc"
    fi
}

# count_keys_changed KEY... - "(N changed)" for these settings
count_keys_changed() {
    _ck=0

    for _ck_key in "$@"; do

        if [ -f "$stage/pending/$_ck_key" ]; then
            _ck=$((_ck + 1))
        fi
    done

    if [ "$_ck" -gt 0 ]; then
        printf '(%s changed)' "$_ck"
    fi
}

# --- Menu engine -----------------------------------------------------------
#
# A menu is $stage/items, one item per line: key<TAB>label<TAB>hint. The
# key "-" is an empty row and "=" a line of text, neither can be chosen; a
# label may start with a colour marker (mark_label: good green, warn yellow). $stage/header holds text shown
# above the items. menu_select sets $choice to the chosen key, or to "?text"
# for a typed setting name when $menu_free is 1.
#
# On a terminal it is a full screen frame in the style of f5rbac: a box with
# the title in its top border and the key help in its footer, the selected
# row in reverse video, modal boxes for questions, and a row buffer that is
# compared with what is on screen, so a key press only writes the rows that
# changed, in one write. Without a terminal, or with DEPLOY_PLAIN=1, the
# same menus are numbered lists read line by line.

# Row markers: single control characters, removed before any width is counted
ui_marks() {
    M_WARN=$(printf '\001')
    M_GOOD=$(printf '\002')
    M_SKIP=$(printf '\003')
    M_BAD=$(printf '\005')
    # A value inside a row is shown in bold between these two
    V_ON=$(printf '\006')
    V_OFF=$(printf '\025')
    # A part of a row in yellow, red or green, up to C_END
    C_WARN=$(printf '\016')
    C_BAD=$(printf '\017')
    C_END=$(printf '\020')
    C_GOOD=$(printf '\022')
    C_INFO=$(printf '\024')
    E=$(printf '\033')
}

# Frame glyphs: box drawing in a UTF-8 locale, plain ASCII otherwise or with
# DEPLOY_ASCII=1. Written as octal escapes, so the source stays ASCII
ui_glyphs() {
    G_TL="+"
    G_TR="+"
    G_BL="+"
    G_BR="+"
    G_H="-"
    G_V="|"
    G_LT="+"
    G_RT="+"

    if [ -n "${DEPLOY_ASCII:-}" ]; then
        return 0
    fi

    case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *[Uu][Tt][Ff]-8* | *[Uu][Tt][Ff]8*) ;;
    *) return 0 ;;
    esac

    G_TL=$(printf '\342\224\214')
    G_TR=$(printf '\342\224\220')
    G_BL=$(printf '\342\224\224')
    G_BR=$(printf '\342\224\230')
    G_H=$(printf '\342\224\200')
    G_V=$(printf '\342\224\202')
    G_LT=$(printf '\342\224\234')
    G_RT=$(printf '\342\224\244')
}

# Text styles. Colour never carries meaning on its own, every coloured row
# also says what it is; NO_COLOR drops colour but keeps bold
ui_styles() {
    S_BOLD="${E}[1m"
    S_OFF="${E}[0m"
    S_ID=""
    S_WARN=""
    S_GOOD=""
    S_ERR=""
    S_INFO=""

    if [ -z "${NO_COLOR:-}" ]; then
        S_INFO="${E}[34m"
        S_ID="${E}[36m"
        S_WARN="${E}[33m"
        S_GOOD="${E}[32m"
        S_ERR="${E}[31m"
    fi
}

# ui_repeat GLYPH COUNT - the glyph COUNT times
ui_repeat() {
    awk -v g="$1" -v n="$2" 'BEGIN { for (i = 0; i < n; i++) printf "%s", g }'
}

# ui_vislen TEXT - length as printed, colour codes not counted
ui_vislen() {
    printf '%s' "$1" | sed "s/${E}\\[[0-9;]*m//g" | awk '{ n += length($0) } END { print n + 0 }'
}

# ui_cut TEXT WIDTH - at most WIDTH characters, "..." when cut
ui_cut() {
    if [ "${#1}" -le "$2" ]; then
        printf '%s' "$1"
    elif [ "$2" -le 3 ]; then
        printf '%s' "$1" | cut -c1-"$2"
    else
        printf '%s...' "$(printf '%s' "$1" | cut -c1-$(($2 - 3)))"
    fi
}

# Terminal settings: key by key without echo, cursor hidden; and back
ui_term_raw() {
    # Back from something else on the terminal: its size is asked again
    ui_resized=1
    stty -echo -icanon min 1 time 0 <&4 2>/dev/null
    printf '%s[?25l' "$E" >&2
}

ui_term_restore() {
    ui_bx_live=0
    # Keys read ahead are not for what comes now
    : >"$stage/tui.ahead"

    if [ -n "${ui_saved:-}" ]; then
        stty "$ui_saved" <&4 2>/dev/null
    fi

    printf '%s[?25h%s[0m' "$E" "$E" >&2
}

# Hand the terminal back once, with the cursor below the frame
ui_finish() {
    if [ "${ui_finished:-1}" = 1 ]; then
        return 0
    fi

    ui_finished=1
    ui_term_restore

    if [ "$ui_drew" = 1 ]; then
        printf '%s[%s;1H\n' "$E" "$TERM_ROWS" >&2
    fi
}

# Force the next flush to draw the whole frame
ui_invalidate() {
    scr_valid=0
}

# Clear the screen; nothing recorded describes it any more
ui_clear() {
    ui_bx_live=0
    printf '%s[2J%s[H' "$E" "$E" >&2
    scr_dirty=1
    ui_invalidate
}

# Terminal size into TERM_ROWS and TERM_COLS; the strings that depend on the
# width are rebuilt when it changed
ui_measure() {
    if [ "${ui_winch:-0}" = 1 ] && [ "${ui_resized:-1}" = 0 ] && [ -n "${geo_w:-}" ]; then
        return 0
    fi

    ui_resized=0
    _um=$(stty size <&4 2>/dev/null)
    _um_rows=${_um% *}
    _um_cols=${_um#* }

    case "$_um_rows$_um_cols" in
    '' | *[!0-9]*)
        _um_rows=24
        _um_cols=80
        ;;
    esac

    if [ "$_um_cols" -lt 40 ]; then
        _um_cols=80
    fi

    if [ "$_um_rows" -lt 10 ]; then
        _um_rows=24
    fi

    TERM_ROWS=$_um_rows
    TERM_COLS=$_um_cols

    if [ "$TERM_COLS" != "${geo_w:-}" ] || [ "$TERM_ROWS" != "${geo_h:-}" ]; then
        UI_HLINE=$(ui_repeat "$G_H" $((TERM_COLS - 2)))
        UI_BLANK_ROW=$(printf ' %*s%s[0m' $((TERM_COLS - 3)) '' "$E")
        geo_w=$TERM_COLS
        geo_h=$TERM_ROWS
        ui_invalidate
    fi
}

# ui_top_border TITLE - the top border with the title set into it
ui_top_border() {
    _tb_title=$(ui_cut "$1" $((TERM_COLS - 6)))
    printf '%s%s %s%s%s %s%s' "$G_TL" "$G_H" "$S_BOLD" "$_tb_title" "$S_OFF" \
        "$(ui_repeat "$G_H" $((TERM_COLS - 5 - ${#_tb_title})))" "$G_TR"
}

# ui_chrome TITLE HELP - the empty frame: borders, title and the help line
ui_chrome() {
    ui_bx_live=0
    printf '%s[2J%s[H%s' "$E" "$E" "$(ui_top_border "$1")"
    _ch_row=2

    while [ "$_ch_row" -le $((TERM_ROWS - 3)) ]; do
        printf '%s[%s;1H%s%s%s[%s;%sH%s' "$E" "$_ch_row" "$G_V" "$UI_BLANK_ROW" \
            "$E" "$_ch_row" "$TERM_COLS" "$G_V"
        _ch_row=$((_ch_row + 1))
    done

    printf '%s[%s;1H%s%s%s' "$E" $((TERM_ROWS - 2)) "$G_LT" "$UI_HLINE" "$G_RT"
    printf '%s[%s;1H%s %-*s%s' "$E" $((TERM_ROWS - 1)) "$G_V" $((TERM_COLS - 3)) \
        "$(ui_cut "$2" $((TERM_COLS - 4)))" "$G_V"
    printf '%s[%s;1H%s%s%s' "$E" "$TERM_ROWS" "$G_BL" "$UI_HLINE" "$G_BR"
}

# Start a new set of rows, all empty
ui_rows_reset() {
    _rr=1

    while [ "$_rr" -le $((TERM_ROWS - 4)) ]; do
        eval "SCR_N_$_rr=\$UI_BLANK_ROW"
        _rr=$((_rr + 1))
    done
}

# ui_row_set INDEX TEXT [highlight] - render one row into the new set; a
# leading marker picks the colour and is not counted
ui_row_set() {
    _rs_text=$2
    _rs_col=""

    while :; do

        case "$_rs_text" in
        "$M_WARN"*) _rs_col=$S_WARN ;;
        "$M_GOOD"*) _rs_col=$S_GOOD ;;
        "$M_BAD"*) _rs_col=$S_ERR ;;
        "$M_SKIP"*) ;;
        *) break ;;
        esac

        _rs_text=${_rs_text#?}
    done

    _rs_in=$((TERM_COLS - 2))
    _rs_pad=""

    # Bold and coloured parts: the markers take no room on the screen; a
    # row too long to show loses them
    case "$_rs_text" in
    *"$V_ON"* | *"$C_WARN"* | *"$C_BAD"* | *"$C_GOOD"* | *"$C_INFO"*)
        _rs_vis=$(printf '%s' "$_rs_text" | tr -d "$V_ON$V_OFF$C_WARN$C_BAD$C_GOOD$C_INFO$C_END")

        if [ "${#_rs_vis}" -gt $((_rs_in - 2)) ]; then
            _rs_text=$_rs_vis
        else
            _rs_pad=$(printf '%*s' $((_rs_in - 1 - ${#_rs_vis})) "")
            _rs_cw=$S_WARN
            _rs_cb=$S_ERR
            _rs_ce=""

            if [ -n "$S_WARN" ]; then
                _rs_ce="${E}[39m"
            fi

            if [ -n "$_rs_col" ]; then
                _rs_ce=$_rs_col
            fi

            _rs_text=$(printf '%s' "$_rs_text" | sed "s/$V_ON/${E}[1m/g; s/$V_OFF/${E}[22m/g; s/$C_WARN/$_rs_cw/g; s/$C_BAD/$_rs_cb/g; s/$C_GOOD/$S_GOOD/g; s/$C_INFO/$S_INFO/g; s/$C_END/$_rs_ce/g")
        fi
        ;;
    esac

    if [ -n "$_rs_pad" ]; then
        _rs_text="$_rs_text$_rs_pad"
    elif [ "${#_rs_text}" -gt $((_rs_in - 2)) ]; then
        _rs_text="$(printf '%s' "$_rs_text" | cut -c1-$((_rs_in - 5)))..."
    fi

    if [ -n "$_rs_pad" ] && [ "${3:-}" = highlight ]; then
        _rs_row=$(printf '%s[7m%s %s%s[0m' "$E" "$_rs_col" "$_rs_text" "$E")
    elif [ -n "$_rs_pad" ]; then
        _rs_row=$(printf '%s %s%s[0m' "$_rs_col" "$_rs_text" "$E")
    elif [ "${3:-}" = highlight ]; then
        _rs_row=$(printf '%s[7m%s %-*s%s[0m' "$E" "$_rs_col" $((_rs_in - 1)) "$_rs_text" "$E")
    else
        _rs_row=$(printf '%s %-*s%s[0m' "$_rs_col" $((_rs_in - 1)) "$_rs_text" "$E")
    fi

    eval "SCR_N_$1=\$_rs_row"
}

# ui_flush TITLE HELP - send what changed as one write: the whole frame when
# nothing on screen can be trusted, otherwise only the rows (and the title
# or help) that differ from what is there
ui_flush() {
    ui_bx_live=0
    _fl_out=""

    if [ "$scr_valid" != 1 ] || [ "$scr_w" != "$TERM_COLS" ] || [ "$scr_h" != "$TERM_ROWS" ]; then
        _fl_out=$(ui_chrome "$1" "$2")
        _fl_i=1

        while [ "$_fl_i" -le $((TERM_ROWS - 4)) ]; do
            eval "SCR_O_$_fl_i=\$UI_BLANK_ROW"
            _fl_i=$((_fl_i + 1))
        done

        scr_title=$1
        scr_help=$2
        scr_w=$TERM_COLS
        scr_h=$TERM_ROWS
        scr_valid=1
        scr_dirty=0
        ui_drew=1
    else

        if [ "$1" != "$scr_title" ]; then
            _fl_out="$_fl_out${E}[1;1H$(ui_top_border "$1")"
            scr_title=$1
        fi

        if [ "$2" != "$scr_help" ]; then
            _fl_out="$_fl_out${E}[$((TERM_ROWS - 1));2H$(printf ' %-*s' $((TERM_COLS - 3)) \
                "$(ui_cut "$2" $((TERM_COLS - 4)))")"
            scr_help=$2
        fi
    fi

    _fl_i=1

    while [ "$_fl_i" -le $((TERM_ROWS - 4)) ]; do
        _fl_new=""
        _fl_old=""
        eval "_fl_new=\${SCR_N_$_fl_i-} _fl_old=\${SCR_O_$_fl_i-}"

        if [ "$_fl_new" != "$_fl_old" ]; then
            _fl_out="$_fl_out${E}[$((_fl_i + 1));2H$_fl_new"
            eval "SCR_O_$_fl_i=\$_fl_new"
        fi

        _fl_i=$((_fl_i + 1))
    done

    if [ -n "$_fl_out" ]; then
        printf '%s' "$_fl_out" >&2
    fi
}

# Repaint the frame and the recorded rows, the backdrop of a modal box
ui_screen_repaint() {
    ui_bx_live=0
    if [ "$ui_drew" != 1 ]; then
        printf '%s[2J%s[H' "$E" "$E" >&2
        return 0
    fi

    _sr_out=$(ui_chrome "$scr_title" "$scr_help")
    _sr_i=1

    while [ "$_sr_i" -le $((TERM_ROWS - 4)) ]; do
        _sr_row=""
        eval "_sr_row=\${SCR_O_$_sr_i-}"
        _sr_out="$_sr_out${E}[$((_sr_i + 1));2H$_sr_row"
        _sr_i=$((_sr_i + 1))
    done

    printf '%s' "$_sr_out" >&2
}

# ui_box_draw TITLE FOOTER LINE... - a centred box over the frame
ui_box_draw() {
    _bx_title=$1
    _bx_foot=$2
    shift 2
    _bx_w=$((${#_bx_title} + 4))

    if [ $((${#_bx_foot} + 4)) -gt "$_bx_w" ]; then
        _bx_w=$((${#_bx_foot} + 4))
    fi

    for _bx_line in "$@"; do
        _bx_len=$(ui_vislen "$_bx_line")

        if [ $((_bx_len + 4)) -gt "$_bx_w" ]; then
            _bx_w=$((_bx_len + 4))
        fi
    done

    if [ "$_bx_w" -gt $((TERM_COLS - 4)) ]; then
        _bx_w=$((TERM_COLS - 4))
    fi

    if [ "$_bx_w" -lt 24 ]; then
        _bx_w=24
    fi

    _bx_in=$((_bx_w - 2))
    _bx_n=$#
    _bx_h=$((_bx_n + 4))

    if [ "$_bx_h" -gt $((TERM_ROWS - 2)) ]; then
        _bx_h=$((TERM_ROWS - 2))
        _bx_n=$((_bx_h - 4))
    fi

    _bx_top=$(((TERM_ROWS - _bx_h) / 2 + 1))
    _bx_left=$(((TERM_COLS - _bx_w) / 2 + 1))
    _bx_key="$_bx_title|$_bx_foot|$_bx_w|$_bx_n|$_bx_top|$_bx_left"

    # The same box as the one on the screen, nothing drawn since: only its
    # lines that changed, no repaint (that is what flickers at every key)
    if [ "${ui_bx_live:-0}" = 1 ] && [ "$_bx_key" = "${ui_bx_last:-}" ]; then
        ui_box_rows "$@"
        return 0
    fi

    # Whatever an earlier box left would show around this one
    if [ "${scr_dirty:-0}" = 1 ]; then
        ui_screen_repaint
    fi

    _bx_t=$(ui_cut "$_bx_title" $((_bx_in - 4)))
    _bx_out="${E}[${_bx_top};${_bx_left}H$G_TL$G_H $S_BOLD$_bx_t$S_OFF $(ui_repeat "$G_H" $((_bx_in - 3 - ${#_bx_t})))$G_TR"
    _bx_i=0

    for _bx_line in "$@"; do

        if [ "$_bx_i" -ge "$_bx_n" ]; then
            break
        fi

        _bx_len=$(ui_vislen "$_bx_line")

        # Styled text cannot be cut safely, an over long line loses its style
        if [ "$_bx_len" -gt $((_bx_in - 2)) ]; then
            _bx_line=$(ui_cut "$(printf '%s' "$_bx_line" | sed "s/${E}\\[[0-9;]*m//g")" $((_bx_in - 2)))
            _bx_len=${#_bx_line}
        fi

        _bx_out="$_bx_out${E}[$((_bx_top + 1 + _bx_i));${_bx_left}H$G_V $_bx_line$(printf '%*s' $((_bx_in - 1 - _bx_len)) '')$S_OFF$G_V"
        _bx_i=$((_bx_i + 1))
    done

    # The lines as they are now, for ui_box_rows
    _bx_i=0

    for _bx_line in "$@"; do
        eval "UI_BXL_$_bx_i=\$_bx_line"
        _bx_i=$((_bx_i + 1))
    done

    _bx_out="$_bx_out${E}[$((_bx_top + 1 + _bx_n));${_bx_left}H$G_LT$(ui_repeat "$G_H" "$_bx_in")$G_RT"
    _bx_out="$_bx_out${E}[$((_bx_top + 2 + _bx_n));${_bx_left}H$G_V$(printf ' %-*s' $((_bx_in - 1)) "$(ui_cut "$_bx_foot" $((_bx_in - 2)))")$G_V"
    _bx_out="$_bx_out${E}[$((_bx_top + 3 + _bx_n));${_bx_left}H$G_BL$(ui_repeat "$G_H" "$_bx_in")$G_BR"
    printf '%s' "$_bx_out" >&2

    # The box covers part of the frame, the next flush repaints it
    scr_dirty=1
    ui_invalidate
    ui_bx_last=$_bx_key
    ui_bx_live=1
}

# ui_box_rows LINE... - the lines of the box ui_box_draw drew last, in its
# places: only those that changed since the last call are written, the box
# and what is around it stay as they are (no flicker)
ui_box_rows() {
    _br_i=0
    _br_out=""

    for _br_line in "$@"; do

        if [ "$_br_i" -ge "$_bx_n" ]; then
            break
        fi

        _br_old=""
        eval "_br_old=\${UI_BXL_$_br_i-}"

        if [ "$_br_line" != "$_br_old" ]; then
            eval "UI_BXL_$_br_i=\$_br_line"
            _br_len=$(ui_vislen "$_br_line")

            if [ "$_br_len" -gt $((_bx_in - 2)) ]; then
                _br_line=$(ui_cut "$(printf '%s' "$_br_line" | sed "s/${E}\\[[0-9;]*m//g")" $((_bx_in - 2)))
                _br_len=${#_br_line}
            fi

            _br_out="$_br_out${E}[$((_bx_top + 1 + _br_i));${_bx_left}H$G_V $_br_line$(printf '%*s' $((_bx_in - 1 - _br_len)) '')$S_OFF$G_V"
        fi

        _br_i=$((_br_i + 1))
    done

    if [ -n "$_br_out" ]; then
        printf '%s' "$_br_out" >&2
    fi
}

# ui_modal TITLE LINE... - a box, any key closes it
ui_modal() {
    ui_term_raw
    ui_measure
    _md_title=$1
    shift
    ui_box_draw "$_md_title" "Press any key to continue" "$@"
    tui_key >/dev/null
}

# ui_modal_fix TITLE REASON TYPED [HINT] - what was typed was not taken: a
# box with all of the reason and the line as typed; returns 0 to correct
# it (Enter), 1 to leave it (Esc)
ui_modal_fix() {
    ui_term_raw
    ui_measure
    _mf_title=$1
    _mf_w=$((TERM_COLS - 12))

    if [ "$_mf_w" -gt 66 ]; then
        _mf_w=66
    elif [ "$_mf_w" -lt 20 ]; then
        _mf_w=20
    fi

    # Of a reason, the name of the program and of the hosts file are no help
    _mf_file=$(hosts_file)
    _mf_why=$(printf '%s\n' "$2" | while IFS= read -r _mf_l || [ -n "$_mf_l" ]; do
        _mf_l=${_mf_l#deploy.sh: }
        printf '%s\n' "${_mf_l#"$_mf_file: "}"
    done | fold -s -w "$_mf_w" | sed 's/ *$//')
    _mf_typed=$(printf '%s\n' "$3" | fold -w $((_mf_w - 2)) | sed 's/^/  /')
    _mf_hint=$(printf '%s\n' "${4:-}" | fold -s -w "$_mf_w" | sed 's/ *$//')
    set --

    while IFS= read -r _mf_l; do
        set -- "$@" "$S_ERR$_mf_l$S_OFF"
    done <<EOF
$_mf_why
EOF

    set -- "$@" "" "You typed:"

    while IFS= read -r _mf_l; do
        set -- "$@" "$_mf_l"
    done <<EOF
$_mf_typed
EOF

    if [ -n "$_mf_hint" ]; then
        set -- "$@" ""

        while IFS= read -r _mf_l; do
            set -- "$@" "$_mf_l"
        done <<EOF
$_mf_hint
EOF
    fi

    ui_box_draw "$_mf_title" "Enter to correct it, Esc to leave it" "$@"

    while :; do

        case "$(tui_key)" in
        enter | e | E) return 0 ;;
        n | N | q | esc | eof) return 1 ;;
        esac
    done
}

# ui_modal_confirm TITLE LINE... - a yes or no box; returns 0 for yes
ui_modal_confirm() {
    ui_term_raw
    ui_measure
    _mc_title=$1
    shift
    ui_box_draw "$_mc_title" "y to confirm, n or Esc to cancel" "$@"

    while :; do

        case "$(tui_key)" in
        y | Y) return 0 ;;
        n | N | q | esc | eof) return 1 ;;
        esac
    done
}

# tui_seq - the key of an escape sequence, for tui_key: the bytes after the
# ESC start _tk_rest (as hex). Its name goes to _tk_name, what comes after
# it stays in _tk_rest. Bytes that did not come along are waited for a
# moment, once: a lone ESC is told by that
tui_seq() {
    _ts_asked=0

    while :; do
        # shellcheck disable=SC2086
        set -- $_tk_rest
        _ts_len=1
        _ts_par=""
        _ts_fin=""

        case "${1-}" in
        '') ;;
        4f)
            # ESC O and one more
            _ts_len=2
            _ts_fin=${2-}
            ;;
        5b)
            # ESC [, then up to a final byte (40 to 7e)
            shift

            for _ts_b in "$@"; do
                _ts_len=$((_ts_len + 1))

                case "$_ts_b" in
                4? | 5? | 6? | 7[0-9a-e])
                    _ts_fin=$_ts_b
                    break
                    ;;
                esac

                _ts_par="$_ts_par$_ts_b"
            done
            ;;
        *)
            # ESC and a key at once (Alt and the key): one key, no name
            _ts_fin=-
            ;;
        esac

        if [ -n "$_ts_fin" ] || [ "$_ts_asked" = 1 ]; then
            break
        fi

        _ts_asked=1
        stty min 0 time 1 <&4
        _tk_rest="$_tk_rest $(dd bs=8 count=1 <&4 2>/dev/null | od -An -tx1)"
        stty min 1 time 0 <&4
    done

    # shellcheck disable=SC2086
    set -- $_tk_rest

    if [ $# = 0 ]; then
        _tk_name=esc
        return 0
    fi

    _tk_name=other

    # A sequence that never ended: all of it goes
    if [ -z "$_ts_fin" ]; then
        _tk_rest=""
        return 0
    fi

    case "${1-}:$_ts_par:$_ts_fin" in
    5b::41 | 4f::41) _tk_name=up ;;
    5b::42 | 4f::42) _tk_name=down ;;
    # With Shift: ten at once (ESC [ 1 ; 2 A, ESC [ a in rxvt)
    5b:313b32:41 | 5b::61) _tk_name=up10 ;;
    5b:313b32:42 | 5b::62) _tk_name=down10 ;;
    5b::43 | 4f::43) _tk_name=right ;;
    5b::44 | 4f::44) _tk_name=left ;;
    5b::48 | 4f::48 | 5b:31:7e | 5b:37:7e) _tk_name=home ;;
    5b::46 | 4f::46 | 5b:34:7e | 5b:38:7e) _tk_name=end ;;
    5b:33:7e) _tk_name=delete ;;
    5b:35:7e) _tk_name=pgup ;;
    5b:36:7e) _tk_name=pgdn ;;
    esac

    shift "$_ts_len"
    _tk_rest=$*
}

# tui_key_builtin - tui_key with the shell's own read (see open_tty): one
# key without another program, the wait of tui_wait without stty
# shellcheck disable=SC3045
tui_key_builtin() {
    _tk=""

    if [ -n "${tui_wait:-}" ]; then

        if ! IFS= read -r -n 1 -t "$((tui_wait / 10)).$((tui_wait % 10))" _tk <&4; then

            # No key in that time; a terminal that is gone ends it
            if [ -t 4 ]; then
                echo tick
            else
                echo eof
            fi

            return 0
        fi
    elif ! IFS= read -r -n 1 _tk <&4; then
        echo eof
        return 0
    fi

    case "$_tk" in
    '' | "$K_CR") echo enter ;;
    "$K_DEL" | "$K_BS") echo backspace ;;
    "$E")
        # An escape sequence follows at once; a lone ESC does not
        _tk=""
        _tk_par=""
        _tk_fin=""
        IFS= read -r -n 1 -t 0.1 _tk <&4 || true

        case "$_tk" in
        '')
            echo esc
            return 0
            ;;
        O) IFS= read -r -n 1 -t 0.1 _tk_fin <&4 || true ;;
        '[')
            # Numbers and the like, up to the character that ends it
            _tk_n=0

            while [ "$_tk_n" -lt 16 ]; do
                _tk_n=$((_tk_n + 1))
                _tk_c=""
                IFS= read -r -n 1 -t 0.1 _tk_c <&4 || break

                case "$_tk_c" in
                [0-9] | ';' | ':' | '<' | '=' | '>' | '?') _tk_par="$_tk_par$_tk_c" ;;
                *)
                    _tk_fin=$_tk_c
                    break
                    ;;
                esac
            done
            ;;
        esac

        case "$_tk:$_tk_par:$_tk_fin" in
        '[::A' | O::A) echo up ;;
        '[::B' | O::B) echo down ;;
        '[:1;2:A' | '[::a') echo up10 ;;
        '[:1;2:B' | '[::b') echo down10 ;;
        '[::C' | O::C) echo right ;;
        '[::D' | O::D) echo left ;;
        '[::H' | O::H | '[:1:~' | '[:7:~') echo home ;;
        '[::F' | O::F | '[:4:~' | '[:8:~') echo end ;;
        '[:3:~') echo delete ;;
        '[:5:~') echo pgup ;;
        '[:6:~') echo pgdn ;;
        *) echo other ;;
        esac
        ;;
    *) printf '%s\n' "$_tk" ;;
    esac
}

# tui_key - one key press as a name: up down left right enter home end
# pgup pgdn esc backspace eof, or the character itself
tui_key() {
    if [ "${tui_builtin:-0}" = 1 ]; then
        tui_key_builtin
        return 0
    fi

    # The bytes at hand, as hex: what the call before read too many of
    _tk_rest=""

    if [ -s "$stage/tui.ahead" ]; then
        read -r _tk_rest <"$stage/tui.ahead" || true
        : >"$stage/tui.ahead"
    fi

    # One read takes a whole key (an arrow is three bytes): one dd and one
    # od per key, and none for a key that came along with the one before
    if [ -z "$_tk_rest" ] && [ -n "${tui_wait:-}" ]; then
        stty min 0 time "$tui_wait" <&4
        _tk_rest=$(dd bs=8 count=1 <&4 2>/dev/null | od -An -tx1)
        stty min 1 time 0 <&4

        if [ -z "$_tk_rest" ] && [ -t 4 ]; then
            echo tick
            return 0
        fi
    elif [ -z "$_tk_rest" ]; then
        _tk_rest=$(dd bs=8 count=1 <&4 2>/dev/null | od -An -tx1)
    fi

    # shellcheck disable=SC2086
    set -- $_tk_rest
    _tk=${1-}

    if [ $# -gt 0 ]; then
        shift
    fi

    _tk_rest=$*

    case "$_tk" in
    '')
        # Nothing read: the terminal is gone
        if ! [ -t 4 ]; then
            _tk_name=eof
        else
            _tk_name=enter
        fi
        ;;
    0a | 0d) _tk_name=enter ;;
    7f | 08) _tk_name=backspace ;;
    1b) tui_seq ;;
    *) _tk_name=$(printf '%b' "\\0$(printf '%o' "0x$_tk")") ;;
    esac

    if [ -n "$_tk_rest" ]; then
        printf '%s\n' "$_tk_rest" >"$stage/tui.ahead"
    fi

    printf '%s\n' "$_tk_name"
}

# Position memory per menu title, so Back returns to the same item
menu_pos_file() {
    printf '%s/pos/%s' "$stage" "$(printf '%s' "$1" | cksum | cut -d ' ' -f 1)"
}

# menu_select TITLE - pick an item; see the engine description above
menu_select() {
    if [ "$tui" = 1 ]; then
        ui_menu "$1"
    else
        line_select "$1"
    fi
}

# line_select TITLE - numbered list, one answer per line
line_select() {
    menu_header "$1"

    if [ -s "$stage/header" ]; then
        cat "$stage/header" >&2
    fi

    while IFS="$(printf '\t')" read -r _ls_key _ls_label _ls_hint; do

        case "$_ls_key" in
        -) printf '\n' >&2 ;;
        =) printf '  %s\n' "$_ls_label" >&2 ;;
        *) menu_item "$_ls_key" "$_ls_label" "$_ls_hint" ;;
        esac
    done <"$stage/items"

    if [ "$menu_free" = 1 ]; then
        printf '  %sOr type a setting name, e.g. MAIL_TO%s\n' "$c_dim" "$c_off" >&2
    fi

    menu_choose "Choose: "
    choice=""

    if [ -z "$answer" ]; then
        return 0
    fi

    _ls_lower=$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')
    choice=$(awk -F '\t' -v a="$_ls_lower" '$1 != "-" && $1 != "=" && tolower($1) == a { print $1; exit }' "$stage/items")

    if [ -z "$choice" ] && [ "$menu_free" = 1 ]; then
        choice="?$answer"
    fi
}

# ui_menu TITLE - the full screen menu; the header text and the items are
# loaded once into numbered variables, then only changed rows are drawn
ui_menu() {
    _mn_n=0

    # Text above the items is shown as rows that cannot be chosen
    if [ -s "$stage/header" ]; then

        while IFS= read -r _mn_line; do
            _mn_n=$((_mn_n + 1))
            eval "MN_K_$_mn_n='=' MN_T_$_mn_n=\$M_SKIP\$_mn_line"
        done <"$stage/header"

        case "$(tail -n 1 "$stage/header")" in
        '') ;;
        *)
            _mn_n=$((_mn_n + 1))
            eval "MN_K_$_mn_n='-' MN_T_$_mn_n=\$M_SKIP"
            ;;
        esac
    fi

    while IFS="$(printf '\t')" read -r _mn_key _mn_label _mn_hint; do
        _mn_n=$((_mn_n + 1))

        case "$_mn_key" in
        - | =) _mn_text="$M_SKIP$_mn_label" ;;
        *)
            # A colour marker on the label moves to the front of the row,
            # so it does not count in the column width
            _mn_mk=""

            case "$_mn_label" in
            "$M_GOOD"* | "$M_WARN"*)
                _mn_mk=$(printf '%s' "$_mn_label" | cut -c1)
                _mn_label=${_mn_label#?}
                ;;
            esac

            _mn_text=$_mn_label

            if [ -n "$_mn_hint" ]; then
                _mn_text=$(printf '%-28s %s' "$_mn_label" "$_mn_hint")
            fi

            _mn_text="$_mn_mk$_mn_text"
            ;;
        esac

        eval "MN_K_$_mn_n=\$_mn_key MN_T_$_mn_n=\$_mn_text"
    done <"$stage/items"

    _mn_help="Up/Down move, PgUp/PgDn page, Enter select, q back"

    if [ "$menu_free" = 1 ]; then
        _mn_help="Up/Down move, PgUp/PgDn page, Enter select, / setting name, q quit"
    fi

    # Back to the row this menu was left at, on a row that can be chosen
    _mn_posf=$(menu_pos_file "$1")
    _mn_cur=1

    if [ -f "$_mn_posf" ]; then
        _mn_cur=$(cat "$_mn_posf")
    fi

    if [ "$_mn_cur" -gt "$_mn_n" ]; then
        _mn_cur=1
    fi

    if ! mn_selectable "$_mn_cur"; then
        _mn_cur=$(mn_probe "$_mn_cur" 1)
        _mn_cur=${_mn_cur:-1}
    fi

    _mn_off=1
    ui_term_raw

    while :; do
        ui_measure
        _mn_page=$((TERM_ROWS - 5))

        if [ "$_mn_cur" -lt "$_mn_off" ]; then
            _mn_off=$_mn_cur
        fi

        if [ "$_mn_cur" -ge $((_mn_off + _mn_page)) ]; then
            _mn_off=$((_mn_cur - _mn_page + 1))
        fi

        # The text on top stays in view while the list fits under it
        if [ "$_mn_n" -le "$_mn_page" ]; then
            _mn_off=1
        fi

        ui_rows_reset
        _mn_slot=1
        _mn_i=$_mn_off

        while [ "$_mn_i" -lt $((_mn_off + _mn_page)) ] && [ "$_mn_i" -le "$_mn_n" ]; do
            eval "_mn_text=\$MN_T_$_mn_i"

            if [ "$_mn_i" = "$_mn_cur" ]; then
                ui_row_set "$_mn_slot" "$(mn_prefix "$_mn_text" "> ")" highlight
            else
                ui_row_set "$_mn_slot" "$(mn_prefix "$_mn_text" "  ")"
            fi

            _mn_slot=$((_mn_slot + 1))
            _mn_i=$((_mn_i + 1))
        done

        if [ "$_mn_n" -gt "$_mn_page" ]; then
            ui_row_set $((TERM_ROWS - 4)) "$M_SKIP  $_mn_cur of $_mn_n"
        fi

        ui_flush "$1$(ui_mode_suffix)" "$_mn_help"
        _mn_key=$(tui_key)

        # Movement lands on rows that can be chosen, text is stepped over
        _mn_by=$_mn_page

        case "$_mn_key" in
        up10 | down10) _mn_by=10 ;;
        esac

        case "$_mn_key" in
        up | k) _mn_cur=$(mn_probe $((_mn_cur - 1)) -1 "$_mn_cur") ;;
        down | j) _mn_cur=$(mn_probe $((_mn_cur + 1)) 1 "$_mn_cur") ;;
        pgup | up10)
            _mn_p=$((_mn_cur - _mn_by))

            if [ "$_mn_p" -lt 1 ]; then
                _mn_p=1
            fi

            _mn_cur=$(mn_probe "$_mn_p" 1 "$_mn_cur")
            ;;
        pgdn | down10)
            _mn_p=$((_mn_cur + _mn_by))

            if [ "$_mn_p" -gt "$_mn_n" ]; then
                _mn_p=$_mn_n
            fi

            _mn_cur=$(mn_probe "$_mn_p" -1 "$_mn_cur")
            ;;
        home) _mn_cur=$(mn_probe 1 1 "$_mn_cur") ;;
        end) _mn_cur=$(mn_probe "$_mn_n" -1 "$_mn_cur") ;;
        enter | right)
            eval "choice=\$MN_K_$_mn_cur"
            echo "$_mn_cur" >"$_mn_posf"
            return 0
            ;;
        q | Q | esc | left | backspace | eof)
            echo "$_mn_cur" >"$_mn_posf"
            choice=b

            # The main menu has no Back, q there means Quit
            if [ "$menu_free" = 1 ]; then
                choice=q
            fi

            return 0
            ;;
        /)
            if [ "$menu_free" = 1 ]; then
                echo "$_mn_cur" >"$_mn_posf"
                choice=""

                if ui_prompt "Setting name" "" && [ -n "$answer" ]; then
                    choice="?$answer"
                fi

                return 0
            fi
            ;;
        esac
    done
}

# mn_selectable ITEM - whether a menu row can be chosen
mn_selectable() {
    _ms_key=""
    eval "_ms_key=\${MN_K_$1-}"

    case "$_ms_key" in
    '' | - | =) return 1 ;;
    esac

    return 0
}

# mn_probe FROM STEP [STAY] - the first row from FROM on, in the direction of
# STEP, that can be chosen; STAY when there is none
mn_probe() {
    _mp=$1

    while [ "$_mp" -ge 1 ] && [ "$_mp" -le "$_mn_n" ]; do

        if mn_selectable "$_mp"; then
            echo "$_mp"
            return 0
        fi

        _mp=$((_mp + $2))
    done

    echo "${3:-}"
}

# mn_prefix TEXT PREFIX - the cursor prefix after any leading marker
mn_prefix() {
    _mx_marks=""
    _mx_text=$1

    while :; do

        case "$_mx_text" in
        "$M_WARN"* | "$M_GOOD"* | "$M_SKIP"* | "$M_BAD"*)
            _mx_marks="$_mx_marks$(printf '%s' "$_mx_text" | cut -c1)"
            _mx_text=${_mx_text#?}
            ;;
        *) break ;;
        esac
    done

    printf '%s%s%s' "$_mx_marks" "$2" "$_mx_text"
}

# The pending changes in the frame title, like f5rbac's [DRY RUN]
ui_mode_suffix() {
    _ms_n=$(find "$stage/pending" -type f | wc -l | tr -d ' ')

    if [ "${schedule_new:-}" != "${schedule_now:-}" ]; then
        _ms_n=$((_ms_n + 1))
    fi

    if [ "$_ms_n" -gt 0 ]; then
        printf ' [%s changed]' "$_ms_n"
    fi
}

# ui_pager TITLE FILE - a block of text in a scrollable frame
ui_pager() {
    _pg_count=$(wc -l <"$2" | tr -d ' ')
    _pg_off=0
    ui_term_raw

    while :; do
        ui_measure
        _pg_page=$((TERM_ROWS - 5))
        _pg_max=$((_pg_count - _pg_page))

        if [ "$_pg_max" -lt 0 ]; then
            _pg_max=0
        fi

        if [ "$_pg_off" -gt "$_pg_max" ]; then
            _pg_off=$_pg_max
        fi

        ui_rows_reset
        _pg_slot=1

        while IFS= read -r _pg_line; do
            ui_row_set "$_pg_slot" "$_pg_line"
            _pg_slot=$((_pg_slot + 1))
        done <<EOF
$(sed -n "$((_pg_off + 1)),$((_pg_off + _pg_page))p" "$2")
EOF

        if [ -n "${_pg_msg:-}" ]; then
            ui_row_set $((TERM_ROWS - 4)) "$_pg_msg"
        elif [ "$_pg_count" -gt "$_pg_page" ]; then
            ui_row_set $((TERM_ROWS - 4)) "lines $((_pg_off + 1))-$((_pg_off + _pg_page)) of $_pg_count"
        fi

        _pg_msg=""
        ui_flush "$1$(ui_mode_suffix)" "Up/Down scroll, PgUp/PgDn page, Home/End, c copy, q back"

        case "$(tui_key)" in
        c)
            # The whole text, not only the page
            if clip_copy "$2"; then
                _pg_msg="$_pg_count line(s) copied with $clip_how"
            else
                _pg_msg="nothing to copy with: install wl-clipboard (Wayland), xclip or xsel"
            fi
            ;;
        up | k)
            if [ "$_pg_off" -gt 0 ]; then
                _pg_off=$((_pg_off - 1))
            fi
            ;;
        down | j)
            if [ "$_pg_off" -lt "$_pg_max" ]; then
                _pg_off=$((_pg_off + 1))
            fi
            ;;
        up10)
            _pg_off=$((_pg_off > 10 ? _pg_off - 10 : 0))
            ;;
        down10) _pg_off=$((_pg_off + 10)) ;;
        pgup)
            _pg_off=$((_pg_off - _pg_page))

            if [ "$_pg_off" -lt 0 ]; then
                _pg_off=0
            fi
            ;;
        pgdn) _pg_off=$((_pg_off + _pg_page)) ;;
        home) _pg_off=0 ;;
        end) _pg_off=$_pg_max ;;
        q | Q | esc | enter | left | eof) return 0 ;;
        esac
    done
}

# clip_copy FILE - FILE onto the clipboard: wl-copy under Wayland, xclip
# or xsel under X, pbcopy on macOS, otherwise the terminal's own (OSC 52,
# also over ssh where the terminal allows it). Says which in $clip_how
clip_copy() {
    clip_how=""

    if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v wl-copy >/dev/null 2>&1; then
        wl-copy <"$1" >/dev/null 2>&1 && clip_how=wl-copy
    elif [ -n "${DISPLAY:-}" ] && command -v xclip >/dev/null 2>&1; then
        xclip -selection clipboard <"$1" >/dev/null 2>&1 && clip_how=xclip
    elif [ -n "${DISPLAY:-}" ] && command -v xsel >/dev/null 2>&1; then
        xsel -b -i <"$1" >/dev/null 2>&1 && clip_how=xsel
    elif command -v pbcopy >/dev/null 2>&1; then
        pbcopy <"$1" >/dev/null 2>&1 && clip_how=pbcopy
    fi

    if [ -z "$clip_how" ] && command -v base64 >/dev/null 2>&1; then
        printf '%s]52;c;%s\007' "$E" "$(base64 <"$1" | tr -d '\n')" >&2
        clip_how="the terminal (OSC 52)"
    fi

    [ -n "$clip_how" ]
}

# ui_read_line [hidden] [TEXT] - a line typed key by key into $answer,
# starting with TEXT. Left/Right, Home/End (or Ctrl-A/Ctrl-E) move inside
# it, so one character can be changed; Backspace and Delete remove, Ctrl-U
# clears, Ctrl-K cuts to the end. Enter ends it; Esc goes back (returns 1,
# as does the end of the input, which also sets answer_eof). Hidden typing
# shows a * per character
ui_read_line() {
    _rl_hide=${1:-}
    _rl_pre=${2:-}
    _rl_post=""
    answer=""
    ui_term_raw
    printf '%s[?25h%s' "$E" "$(rl_show "$_rl_pre")" >&2

    while :; do
        _rl=$(tui_key)

        case "$_rl" in
        enter)
            answer="$_rl_pre$_rl_post"
            printf '\n' >&2
            return 0
            ;;
        esc)
            return 1
            ;;
        eof)
            answer_eof=1
            return 1
            ;;
        left)
            if [ -n "$_rl_pre" ]; then
                _rl_c=${_rl_pre#"${_rl_pre%?}"}
                _rl_pre=${_rl_pre%?}
                _rl_post="$_rl_c$_rl_post"
                printf '\b' >&2
            fi
            ;;
        right)
            if [ -n "$_rl_post" ]; then
                _rl_c=${_rl_post%"${_rl_post#?}"}
                _rl_post=${_rl_post#?}
                _rl_pre="$_rl_pre$_rl_c"
                rl_show "$_rl_c" >&2
            fi
            ;;
        home | "$(printf '\001')")
            if [ -n "$_rl_pre" ]; then
                printf '%s[%sD' "$E" "${#_rl_pre}" >&2
                _rl_post="$_rl_pre$_rl_post"
                _rl_pre=""
            fi
            ;;
        end | "$(printf '\005')")
            rl_show "$_rl_post" >&2
            _rl_pre="$_rl_pre$_rl_post"
            _rl_post=""
            ;;
        backspace)
            if [ -n "$_rl_pre" ]; then
                _rl_pre=${_rl_pre%?}
                printf '\b' >&2
                rl_tail
            fi
            ;;
        delete)
            if [ -n "$_rl_post" ]; then
                _rl_post=${_rl_post#?}
                rl_tail
            fi
            ;;
        "$(printf '\025')")
            if [ -n "$_rl_pre" ]; then
                printf '%s[%sD' "$E" "${#_rl_pre}" >&2
            fi

            _rl_pre=""
            _rl_post=""
            printf '%s[K' "$E" >&2
            ;;
        "$(printf '\013')")
            _rl_post=""
            printf '%s[K' "$E" >&2
            ;;
        up | down | up10 | down10 | pgup | pgdn | other) ;;
        *)
            # Other control keys are ignored
            case "$_rl" in
            [[:cntrl:]]) continue ;;
            esac

            _rl_pre="$_rl_pre$_rl"
            rl_show "$_rl" >&2
            rl_tail
            ;;
        esac
    done
}

# rl_show TEXT - TEXT as it is shown: itself, or a * per character
rl_show() {
    if [ "$_rl_hide" = hidden ]; then
        printf '%s' "$1" | sed 's/./*/g'
    else
        printf '%s' "$1"
    fi
}

# rl_tail - redraw what follows the cursor and put the cursor back
rl_tail() {
    printf '%s%s[K' "$(rl_show "$_rl_post")" "$E" >&2

    if [ -n "$_rl_post" ]; then
        printf '%s[%sD' "$E" "${#_rl_post}" >&2
    fi
}

# ui_prompt LABEL TEXT [HELPFILE TITLE] - a line of text on a cleared
# screen, TEXT already in it to be edited; $answer is the line as it stands
# when Enter is pressed. Returns 1 when Esc goes back
ui_prompt() {
    ui_clear

    if [ -n "${3:-}" ] && [ -s "$3" ]; then
        printf '%s\n\n' "$S_BOLD${4:-}$S_OFF" >&2
        sed 's/^/  /' "$3" >&2
        printf '\n' >&2
    fi

    printf '%sEnter saves, Esc goes back, Left/Right/Home/End move, Ctrl-U clears%s\n\n%s: ' \
        "$S_ID" "$S_OFF" "$1" >&2
    ui_read_line "" "$2"
}

# ui_prompt_secret LABEL - a password, a * per character; returns 1 when Esc
# goes back
ui_prompt_secret() {
    ui_clear
    printf '%sEnter saves, Esc goes back, Left/Right/Home/End move, Ctrl-U clears%s\n\n%s: ' \
        "$S_ID" "$S_OFF" "$1" >&2
    ui_read_line hidden
}

# mark_label LABEL good|warn - a label with the colour marker of a menu row
mark_label() {

    case "$2" in
    good) printf '%s%s' "$M_GOOD" "$1" ;;
    warn) printf '%s%s' "$M_WARN" "$1" ;;
    *) printf '%s' "$1" ;;
    esac
}

# say_error TEXT - a refused answer: a box in full screen, a line otherwise
say_error() {
    if [ "$tui" = 1 ]; then
        ui_modal "Not accepted" "$S_ERR$1$S_OFF"
    else
        printf '  %snot accepted: %s%s\n' "$c_err" "$1" "$c_off" >&2
    fi
}

# edit_key KEY - show the help and ask for a new value until it is accepted
edit_key() {
    if [ "$1" = SMTP_PASSWORD ]; then

        if [ "$tui" = 1 ]; then

            # Whether one is stored now, the typing itself is masked
            _ek_state="not set"

            if [ -s "$stage/pending/$1" ]; then
                _ek_state="changed here, not applied yet"
            elif [ -f "$stage/pending/$1" ]; then
                _ek_state="to be removed"
            elif grep -qx SMTP_PASSWORD "$stage/current-secrets"; then
                _ek_state="set on the host"
            fi

            if ! ui_prompt_secret "SMTP password, now $_ek_state (Enter keeps it, - removes it)"; then
                return 0
            fi
        else
            menu_header "$1"
            sed 's/^/  /' "$stage/help/$1" >&2
            printf '  Typing is not shown; spaces are removed (app passwords).\n\n' >&2
            ask_hidden "  New password (Enter keeps it, - removes it): "
        fi

        case "$answer" in
        '') ;;
        -) : >"$stage/pending/$1" ;;
        *) printf '%s' "$answer" | tr -d ' \t' >"$stage/pending/$1" ;;
        esac

        return 0
    fi

    _ek_now=$(value_of "$1")
    _ek_enum=$(enum_values "$1")

    # Addresses already entered elsewhere can be picked instead of typed
    if suggestions "$1" >"$stage/suggest" && [ -s "$stage/suggest" ]; then

        if ! pick_suggestion "$1"; then
            return 0
        fi

        # Picked: store it; "Type another" goes on to the line editor below
        if [ "$_ps_typed" != 1 ]; then
            new=$_ps_value
            edit_store "$1"
            return 0
        fi
    fi

    # A fixed choice is a menu of its values, the current one selected
    if [ -n "$_ek_enum" ]; then
        _ek_n=0
        : >"$stage/items"

        for _ek_val in $_ek_enum; do
            _ek_n=$((_ek_n + 1))
            _ek_mark=""

            if [ "$_ek_val" = "$_ek_now" ]; then
                _ek_mark="(now)"
                echo "$((_ek_n + $(wc -l <"$stage/help/$1") + 1))" >"$(menu_pos_file "$1")"
            fi

            printf '%s\t%s\t%s\n' "$_ek_n" "$_ek_val" "$_ek_mark" >>"$stage/items"
        done

        printf -- '-\t\t\nb\tBack\t\n' >>"$stage/items"
        sed 's/^/  /' "$stage/help/$1" >"$stage/header"
        printf '\n' >>"$stage/header"

        while :; do
            menu_free=0
            menu_select "$1"

            case "$choice" in
            b) return 0 ;;
            '')
                # Enter keeps the value; a typed value of the list is taken
                if [ -z "$answer" ] || [ "$tui" = 1 ]; then
                    return 0
                fi

                case " $_ek_enum " in
                *" $answer "*)
                    new=$answer
                    break
                    ;;
                esac

                say_error "$1 must be one of: $_ek_enum"
                : >"$stage/header"
                ;;
            *)
                new=$(sed -n "${choice}p" "$stage/items" | cut -f 2)
                break
                ;;
            esac
        done
    else
        # Full screen: the value stands in the line to be edited, newlines as
        # \n; what is there on Enter is the new value
        _ek_text=$(printf '%s' "$_ek_now" | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }')
        _ek_orig=$_ek_text

        while :; do

            if [ "$tui" = 1 ]; then

                if ! ui_prompt "$1" "$_ek_text" "$stage/help/$1" "$1"; then
                    return 0
                fi

                if [ "$answer" = "$_ek_orig" ]; then
                    return 0
                fi

                new=$answer
                _ek_text=$answer
            else
                menu_header "$1"
                sed 's/^/  /' "$stage/help/$1" | sed "s/^/$c_dim/; s/\$/$c_off/" >&2
                printf '\n  Now: %s\n\n' "$(show_value "$_ek_now")" >&2
                menu_choose "  New value (Enter keeps it, - empties it): "

                case "$answer" in
                '') return 0 ;;
                -) new="" ;;
                *) new=$answer ;;
                esac
            fi

            # Multi-line values are typed with \n
            if [ "$1" = WEBHOOK_HEADERS ]; then
                new=$(printf '%s' "$new" | sed 's/\\n/\
/g')
            fi

            if reason=$(valid_value "$1" "$new"); then

                # A window is kept as HH:MM-HH:MM, whatever way it was typed
                if [ "$1" = REBOOT_WINDOW ]; then
                    new=$(window_norm "$new")
                fi

                break
            fi

            say_error "$reason"
        done
    fi

    edit_store "$1"
}

# edit_store KEY - $new as the pending value; back to the host's value
# means no change any more
edit_store() {
    if [ "$new" = "$(host_value "$1" | sed 's/\\n/\
/g')" ]; then
        rm -f "$stage/pending/$1"
    else
        printf '%s' "$new" >"$stage/pending/$1"
    fi
}

# mail_addrs VALUE - the addresses in a recipient list or a "Name <addr>"
# sender, one per line
mail_addrs() {
    printf '%s\n' "$1" | tr ',' ' ' | tr ' ' '\n' | sed -n 's/^<*\([^<>]*@[^<>]*\)>*$/\1/p' | awk '!seen[$0]++'
}

# suggestions KEY - values that can be picked for a setting, as
# value<TAB>label<TAB>hint lines (an empty value first): the SMTP login can
# be the sender or a recipient, the sender can be a recipient
suggestions() {
    _sg_from=$(value_of MAIL_FROM)
    _sg_from_addr=$(printf '%s' "$_sg_from" | sed -n 's/.*<\(.*\)>.*/\1/p')
    _sg_from_addr=${_sg_from_addr:-$_sg_from}

    case "$1" in
    SMTP_USER)
        printf '\tSame as MAIL_FROM\t%s\n' "${_sg_from_addr:-autoupgrade@<host name>}"

        for _sg_addr in $(mail_addrs "$(value_of MAIL_TO)"); do

            if [ "$_sg_addr" != "$_sg_from_addr" ]; then
                printf '%s\t%s\t%s\n' "$_sg_addr" "$_sg_addr" "a MAIL_TO recipient"
            fi
        done
        ;;
    DISKLESS_STAGING)
        printf 'auto\tauto\tRAM when it has room, otherwise the boot media\n'
        printf 'ram\tram\talways RAM (/tmp)\n'
        printf 'media\tmedia\talways the boot media\n'

        _sg_tab=$(printf '\t')

        sed -n 's/^#mount //p' "$stage/current" | while IFS="$_sg_tab" read -r _sg_mnt _sg_type _sg_free; do
            printf '%s\t%s\ta mounted disk (%s, %s MB free)\n' "$_sg_mnt" "$_sg_mnt" "$_sg_type" "${_sg_free:-?}"
        done
        ;;
    MAIL_FROM)
        printf '\tautoupgrade@<host name>\t%s\n' "the default"

        for _sg_addr in $(mail_addrs "$(value_of MAIL_TO)"); do
            printf '%s\t%s\t%s\n' "$_sg_addr" "$_sg_addr" "a MAIL_TO recipient"
        done
        ;;
    esac
}

# pick_suggestion KEY - a menu of $stage/suggest and "Type another"; sets
# _ps_value, or _ps_typed=1 for typing. Returns 1 for Back
pick_suggestion() {
    _ps_typed=0
    _ps_now=$(value_of "$1")
    _ps_help=$(wc -l <"$stage/help/$1" | tr -d ' ')
    : >"$stage/items"
    _ps_n=0

    while IFS= read -r _ps_line; do
        _ps_n=$((_ps_n + 1))
        _ps_val=$(printf '%s' "$_ps_line" | cut -f 1)
        _ps_label=$(printf '%s' "$_ps_line" | cut -f 2)
        _ps_hint=$(printf '%s' "$_ps_line" | cut -f 3)

        if [ "$_ps_val" = "$_ps_now" ]; then
            _ps_hint="$_ps_hint (now)"
            echo "$((_ps_n + _ps_help + 1))" >"$(menu_pos_file "$1")"
        fi

        printf '%s\t%s\t%s\n' "$_ps_n" "$_ps_label" "$_ps_hint" >>"$stage/items"
    done <"$stage/suggest"

    # A value that is none of the above is shown with the typing entry
    _ps_type_hint=""

    if [ -n "$_ps_now" ] && ! cut -f 1 "$stage/suggest" | grep -qxF -- "$_ps_now"; then
        _ps_type_hint="$_ps_now (now)"
        echo "$((_ps_n + 1 + _ps_help + 1))" >"$(menu_pos_file "$1")"
    fi

    _ps_type="Type another..."

    if [ "$1" = DISKLESS_STAGING ]; then
        _ps_type="Type a path..."
    fi

    printf 't\t%s\t%s\n-\t\t\nb\tBack\t\n' "$_ps_type" "$_ps_type_hint" >>"$stage/items"

    # The help up to its table of values, the list shows those
    awk '/^  / { exit } { print "  " $0 }' "$stage/help/$1" >"$stage/header"
    printf '\n' >>"$stage/header"
    menu_free=0
    menu_select "$1"

    case "$choice" in
    b | '') return 1 ;;
    t)
        _ps_typed=1
        return 0
        ;;
    esac

    _ps_value=$(sed -n "${choice}p" "$stage/suggest" | cut -f 1)
    return 0
}

# edit_schedule - the daily run time (installation option)
edit_schedule() {
    printf 'When the daily run starts (systemd timer or root crontab).\nKeep it inside REBOOT_WINDOW, or reboots wait for the next run in it.\n' \
        >"$stage/help.schedule"

    while :; do

        if [ "$tui" = 1 ]; then

            if ! ui_prompt "Daily run time, HH:MM or off" "$schedule_new" "$stage/help.schedule" "Daily run time"; then
                return 0
            fi

            # A cleared line keeps the time
            if [ -z "$answer" ]; then
                return 0
            fi
        else
            menu_header "Daily run time"
            sed 's/^/  /' "$stage/help.schedule" >&2
            printf '\n  Now: %s\n\n' "$(show_value "$schedule_new")" >&2
            menu_choose "  New time HH:MM, or off (Enter keeps it): "
        fi

        case "$answer" in
        '' | "$schedule_new") return 0 ;;
        off | OFF)
            schedule_new=off
            return 0
            ;;
        esac

        if _es_time=$(clock_time "$answer"); then
            schedule_new=$_es_time
            return 0
        fi

        say_error "use HH:MM or H:MM, e.g. 3:15, or off"
    done
}

# section_text SECTION - its description as menu text
section_text() {
    : >"$stage/header"

    # Shown every time in full screen, once in the line by line menus
    if [ -s "$stage/desc/$1" ] && { [ "$tui" = 1 ] || [ ! -f "$stage/desc/$1.shown" ]; }; then
        sed 's/^/  /; s/^  $//' "$stage/desc/$1" >"$stage/header"
        printf '\n' >>"$stage/header"
        : >"$stage/desc/$1.shown"
    fi
}

# settings_menu SECTION SUB - the settings of a section (or subsection)
settings_menu() {
    _sm_title=$(awk -F '\t' -v s="$1" '$1 == s { print $2 }' "$stage/sections")

    while :; do
        : >"$stage/header"

        if [ -z "$2" ]; then
            section_text "$1"
        fi

        : >"$stage/items"

        if [ "$1" = "$schedule_section" ] && [ -z "$2" ]; then

            if [ "$schedule_new" != "$schedule_now" ]; then
                printf 's\t%s\t* %s\n' "$(mark_label "Daily run time" good)" "$schedule_new" >>"$stage/items"
            else
                printf 's\tDaily run time\t  %s\n' "$schedule_new" >>"$stage/items"
            fi
        fi

        awk -F '\t' -v s="$1" -v u="$2" '$2 == s && $3 == u { print $1 }' "$stage/keys" >"$stage/menu"
        _sm_n=0

        while IFS= read -r _sm_key; do
            _sm_n=$((_sm_n + 1))
            _sm_mark=""

            if [ -f "$stage/pending/$_sm_key" ]; then
                _sm_mark=good
            fi

            printf '%s\t%s\t%s\n' "$_sm_n" "$(mark_label "$_sm_key" "$_sm_mark")" \
                "$(value_cell "$_sm_key")" >>"$stage/items"
        done <"$stage/menu"

        printf -- '-\t\t\nb\tBack\t\n' >>"$stage/items"
        menu_free=0
        menu_select "$_sm_title${2:+ / $2}"

        case "$choice" in
        b) return 0 ;;
        s) edit_schedule ;;
        '') ;;
        *)
            _sm_key=$(sed -n "${choice}p" "$stage/menu")

            if [ -n "$_sm_key" ]; then
                edit_key "$_sm_key"
            fi
            ;;
        esac
    done
}

# section_menu SECTION - subsections when the section has them
section_menu() {
    if ! awk -F '\t' -v s="$1" '$1 == s { found = 1 } END { exit !found }' "$stage/subs"; then
        settings_menu "$1" ""
        return 0
    fi

    _se_title=$(awk -F '\t' -v s="$1" '$1 == s { print $2 }' "$stage/sections")

    while :; do
        section_text "$1"
        awk -F '\t' -v s="$1" '$1 == s { print $2 }' "$stage/subs" >"$stage/submenu"
        : >"$stage/items"
        _se_n=0

        while IFS= read -r _se_sub; do
            _se_n=$((_se_n + 1))
            _se_keys=$(awk -F '\t' -v s="$1" -v u="$_se_sub" '$2 == s && $3 == u { printf "%s ", $1 }' "$stage/keys")
            # The key names are words on purpose
            # shellcheck disable=SC2086
            _se_changed=$(count_keys_changed $_se_keys)
            _se_mark=""

            if [ -n "$_se_changed" ]; then
                _se_mark=good
            fi

            printf '%s\t%s\t%s\n' "$_se_n" "$(mark_label "$_se_sub" "$_se_mark")" \
                "${_se_changed:-$(fit "$_se_keys" 44)}" >>"$stage/items"
        done <"$stage/submenu"

        printf -- '-\t\t\nb\tBack\t\n' >>"$stage/items"
        menu_free=0
        menu_select "$_se_title"

        case "$choice" in
        b) return 0 ;;
        '') ;;
        *)
            _se_sub=$(sed -n "${choice}p" "$stage/submenu")

            if [ -n "$_se_sub" ]; then
                settings_menu "$1" "$_se_sub"
            fi
            ;;
        esac
    done
}

# category_menu CATEGORY - its sections; a single section opens directly
category_menu() {
    awk -F '\t' -v c="$1" '$3 == c { print $1 }' "$stage/sections" >"$stage/catmenu.$$"

    if [ "$(wc -l <"$stage/catmenu.$$" | tr -d ' ')" = 1 ]; then
        section_menu "$(cat "$stage/catmenu.$$")"
        return 0
    fi

    while :; do
        : >"$stage/header"
        : >"$stage/items"
        _cm_n=0

        while IFS= read -r _cm_sec; do
            _cm_n=$((_cm_n + 1))
            _cm_title=$(awk -F '\t' -v s="$_cm_sec" '$1 == s { print $2 }' "$stage/sections" | sed 's/ (.*//')
            _cm_changed=$(count_changes "$_cm_sec")
            _cm_mark=""

            if [ -n "$_cm_changed" ]; then
                _cm_mark=good
            fi

            printf '%s\t%s\t%s\n' "$_cm_n" "$(mark_label "$_cm_title" "$_cm_mark")" \
                "$_cm_changed" >>"$stage/items"
        done <"$stage/catmenu.$$"

        printf -- '-\t\t\nb\tBack\t\n' >>"$stage/items"
        menu_free=0
        menu_select "$1"

        case "$choice" in
        b) return 0 ;;
        '') ;;
        *)
            _cm_sec=$(sed -n "${choice}p" "$stage/catmenu.$$")

            if [ -n "$_cm_sec" ]; then
                section_menu "$_cm_sec"
            fi
            ;;
        esac
    done
}

# review_changes - every change as old -> new into $stage/changes, plain
review_changes() {
    : >"$stage/changes"

    for _rc_file in "$stage/pending"/*; do
        [ -f "$_rc_file" ] || continue
        _rc_key=${_rc_file##*/}

        if [ "$_rc_key" = SMTP_PASSWORD ]; then
            _rc_new="removed"

            if [ -s "$_rc_file" ]; then
                _rc_new="new value (hidden)"
            fi

            printf '  SMTP_PASSWORD: %s\n' "$_rc_new" >>"$stage/changes"
        else
            _rc_old=$(host_value "$_rc_key")
            _rc_val=$(cat "$_rc_file")
            printf '  %s: %s -> %s\n' "$_rc_key" "${_rc_old:-(empty)}" "${_rc_val:-(empty)}" >>"$stage/changes"
        fi
    done

    if [ "$schedule_new" != "$schedule_now" ]; then
        printf '  daily run: %s -> %s\n' "$schedule_now" "$schedule_new" >>"$stage/changes"
    fi
}

# show_changes - the review as its own screen
show_changes() {
    review_changes

    if [ ! -s "$stage/changes" ]; then
        printf '  No changes yet.\n' >"$stage/changes"
    fi

    if [ "$tui" = 1 ]; then
        ui_pager "Changes" "$stage/changes"
    else
        menu_header "Changes"
        cat "$stage/changes" >&2
    fi
}

# jump_to KEY - edit a setting by name from the main menu
jump_to() {
    _jt_key=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')

    if awk -F '\t' -v k="$_jt_key" '$1 == k { found = 1 } END { exit !found }' "$stage/keys"; then
        edit_key "$_jt_key"
        return 0
    fi

    if [ "$tui" = 1 ]; then
        ui_modal "Not found" "There is no setting named $S_ID$_jt_key$S_OFF."
    else
        printf '  %sno menu item or setting "%s"%s\n' "$c_err" "$1" "$c_off" >&2
    fi
}

# program_compare - the program on the host against this build: sets
# program_note (a sentence), program_head (the header line) and program_same (1 when version and revision
# are the same)
program_compare() {
    _pc_new=$(sed -n 's/^AU_VERSION="\(.*\)"$/\1/p' "$top/dist/autoupgrade" | head -n 1)
    _pc_rev=$(sed -n 's/^AU_GITREV="\(.*\)"$/\1/p' "$top/dist/autoupgrade" | head -n 1)
    _pc_new="$_pc_new${_pc_rev:+ ($_pc_rev)}"
    _pc_line=$(sed -n 's/^#installed //p' "$stage/current" | head -n 1)
    _pc_old=${_pc_line%% *}
    _pc_oldrev=""

    case "$_pc_line" in
    *" "*) _pc_oldrev=${_pc_line#* } ;;
    esac

    _pc_old="$_pc_old${_pc_oldrev:+ ($_pc_oldrev)}"
    program_same=0
    program_state=old

    if [ -z "$_pc_line" ]; then
        program_state=none
        program_note="Program: not installed yet, $_pc_new will be installed"
        program_head="$(hl Program)not installed yet, $(hv "$_pc_new") will be installed"
    elif [ "$_pc_old" = "$_pc_new" ]; then
        program_same=1
        program_state=same
        program_note="Program: $_pc_new, the same as this build"
        program_head="$(hl Program)$(hv "$_pc_new"), the same as this build"
    else
        program_note="Program: $_pc_old installed, will be updated to $_pc_new"
        program_head="$(hl Program)$(hv "$_pc_old") installed, will be updated to $(hv "$_pc_new")"
    fi
}

# program_row - the Program line for the menu header, in its colour: green
# the same as this build, yellow an older one, red not installed
program_row() {
    if [ "$tui" = 1 ]; then

        case "$program_state" in
        same) _pr_mark=$M_GOOD ;;
        old) _pr_mark=$M_WARN ;;
        *) _pr_mark=$M_BAD ;;
        esac

        printf '%s  %s\n' "$_pr_mark" "$program_head"
        return 0
    fi

    case "$program_state" in
    same) _pr_col=$c_ok ;;
    old) _pr_col=$c_val ;;
    *) _pr_col=$c_err ;;
    esac

    printf '  %s%s%s\n' "$_pr_col" "$program_head" "$c_off"
}

# status_row good|warn|bad TEXT - a header line in its colour
status_row() {
    if [ "$tui" = 1 ]; then

        case "$1" in
        good) _sr_mark=$M_GOOD ;;
        warn) _sr_mark=$M_WARN ;;
        *) _sr_mark=$M_BAD ;;
        esac

        printf '%s  %s\n' "$_sr_mark" "$2"
        return 0
    fi

    case "$1" in
    good) _sr_col=$c_ok ;;
    warn) _sr_col=$c_val ;;
    *) _sr_col=$c_err ;;
    esac

    printf '  %s%s%s\n' "$_sr_col" "$2" "$c_off"
}

# password_set - true when SMTP_PASSWORD is set after this session's changes
password_set() {
    if [ -f "$stage/pending/SMTP_PASSWORD" ]; then
        [ -s "$stage/pending/SMTP_PASSWORD" ]
    else
        grep -qx SMTP_PASSWORD "$stage/current-secrets"
    fi
}

# in_window TIME WINDOW - true when HH:MM is inside the reboot window
in_window() {
    case "$2" in
    "" | always) return 0 ;;
    closed | off) return 1 ;;
    esac

    awk -v t="$1" -v w="$2" '
        function min(s,    p) { split(s, p, ":"); return p[1] * 60 + p[2] }
        BEGIN {
            split(w, r, "-")
            now = min(t)
            s = min(r[1])
            e = min(r[2])

            # The same start and end: never open, as on the host
            if (s == e)
                exit 1
            if (s == 0 && e == 1440)
                exit 0
            if (s < e)
                exit !(now >= s && now < e)
            exit !(now >= s || now < e)
        }'
}

# status_rows - the Email and Schedule lines of the main menu, with this
# session's changes: green complete, yellow something missing, red off
status_rows() {
    _st_to=$(value_of MAIL_TO)
    _st_tr=$(value_of MAIL_TRANSPORT)
    _st_lvl=$(value_of MAIL_LEVEL)
    _st_e=$(hl Email)

    if [ "$_st_tr" = auto ]; then

        if password_set; then
            _st_tr=submission
        else
            _st_tr=auto-mx
        fi
    fi

    if [ -z "$_st_to" ]; then
        status_row bad "${_st_e}off, MAIL_TO is empty"
    else
        case "$_st_tr" in
        submission)
            _st_url=$(value_of SMTP_URL)
            _st_url=${_st_url#*://}
            _st_url=${_st_url%%[:/]*}

            if ! password_set; then
                status_row warn "${_st_e}incomplete, to $(hv "$_st_to") via submission but SMTP_PASSWORD is not set"
            elif [ -z "$_st_url" ] && [ -z "$(value_of MAIL_FROM)" ]; then
                status_row warn "${_st_e}incomplete, no SMTP_URL and no MAIL_FROM to find the server from"
            elif [ -z "$_st_url" ]; then
                status_row good "${_st_e}to $(hv "$_st_to") via the $(hv "$(value_of MAIL_FROM)") provider, level $(hv "$_st_lvl")"
            else
                status_row good "${_st_e}to $(hv "$_st_to") via $(hv "$_st_url"), level $(hv "$_st_lvl")"
            fi
            ;;
        auto-mx)
            status_row warn "${_st_e}to $(hv "$_st_to") straight to the MX servers, no SMTP_PASSWORD set"
            ;;
        *)
            status_row good "${_st_e}to $(hv "$_st_to") via $(hv "$_st_tr"), level $(hv "$_st_lvl")"
            ;;
        esac
    fi

    _st_s=$(hl Schedule)

    if [ "$schedule_new" = off ]; then
        status_row bad "${_st_s}not scheduled, no daily run"
        return 0
    fi

    _st_reboot=$(value_of REBOOT)
    _st_win=$(value_of REBOOT_WINDOW)
    _st_at="daily at $(hv "$schedule_new")"

    case "$_st_reboot" in
    auto)
        if [ "$_st_win" = closed ] || [ "$_st_win" = off ]; then
            status_row warn "$_st_s$_st_at, REBOOT_WINDOW is closed, so it never reboots by itself"
        elif ! in_window "$schedule_new" "$_st_win"; then
            status_row warn "$_st_s$_st_at, outside REBOOT_WINDOW $(hv "$_st_win"), so it never reboots"
        elif [ -z "$_st_win" ] || [ "$_st_win" = always ]; then
            status_row good "$_st_s$_st_at, reboots automatically at any time"
        else
            status_row good "$_st_s$_st_at, reboots automatically within $(hv "$_st_win")"
        fi
        ;;
    *)
        status_row warn "$_st_s$_st_at, no automatic reboot (REBOOT=$(hv "$_st_reboot"))"
        ;;
    esac
}

# confirm_apply HOST - the changes in a box, y applies; always yes without
# the full screen (the line by line menus confirm with "a" itself)
confirm_apply() {
    if [ "$tui" != 1 ]; then
        return 0
    fi

    _ca_host=$1
    review_changes

    if [ ! -s "$stage/changes" ]; then
        _ca_ask="Install it on $_ca_host?"

        if [ "$program_same" = 1 ]; then
            _ca_ask="Install autoupgrade on $_ca_host again anyway?"
        fi

        ui_modal_confirm "Install on $_ca_host" "No settings were changed." "$program_note." "" \
            "${S_BOLD}$_ca_ask$S_OFF"
        return $?
    fi

    set --

    while IFS= read -r _ca_line; do
        set -- "$@" "$_ca_line"
    done <"$stage/changes"

    ui_modal_confirm "Apply on $_ca_host" "These changes will be applied:" "" "$@" "" "$program_note." "" \
        "${S_BOLD}Install and apply them now?$S_OFF"
}

# tag_safe TEXT - TEXT for a single quoted shell word on the host: only
# the characters of names and addresses
tag_safe() {
    printf '%s' "$1" | tr -cd 'A-Za-z0-9._:@[]-'
}

# tag_host NAME - NAME for <host>: without a user and without its domain;
# an IP address as it is
tag_host() {
    _th=${1#*@}

    case "$_th" in
    *:* | *[[]*) printf '%s' "$_th" ;;
    *[!0-9.]*) printf '%s' "${_th%%.*}" ;;
    *) printf '%s' "$_th" ;;
    esac
}

# defaults_file - the user's common settings for every host
defaults_file() {
    printf '%s' "${DEPLOY_DEFAULTS:-$conf_dir/defaults.conf}"
}

# defaults_list - the common settings, KEY<tab>VALUE a line, the quotes of
# KEY="value" or KEY='value' taken off (none with --no-defaults)
defaults_list() {
    if [ "${no_defaults:-0}" = 1 ] || [ ! -f "$(defaults_file)" ]; then
        return 0
    fi

    awk '
        /^[ \t]*(#|$)/ || index($0, "=") == 0 { next }
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            key = substr(line, 1, index(line, "=") - 1)
            if (key !~ /^[A-Z][A-Z0-9_]*$/)
                next
            v = substr(line, index(line, "=") + 1)
            sub(/[ \t]+$/, "", v)
            if (v ~ /^".*"$/) {
                v = substr(v, 2, length(v) - 2)
                gsub(/\\\\/, "\001", v)
                gsub(/\\/, "", v)
                gsub(/\001/, "\\", v)
            } else if (v ~ /^\047.*\047$/)
                v = substr(v, 2, length(v) - 2)
            print key "\t" v
        }' "$(defaults_file)"
}

# program_keys - the settings of this program (deploy.conf): none of them
# is a setting of a host
program_keys() {
    printf '%s\n' ACCESS BACKUP_AUTO_DAYS BACKUP_AUTO_HOUR BACKUP_DIR BACKUP_KEEP BACKUP_SNAPSHOT_MB BACKUP_STALL BACKUP_VOLUME_DAYS BACKUP_WARN_DAYS BUILDS_KEEP EOL_CHECK GATE_CLIENTS GATE_FROM \
        GATE_KEY GATE_PUBKEY GATE_USER JOBS LOG_GROWTH_WARN_MB REBOOT_WAIT REFRESH_EVERY_MIN REFRESH_ON_OPEN_MIN \
        RUN_NEAR_MIN SIGN_KEY SIGN_PUBKEY TIMEOUT WATCH_MAX WATCH_STEP WATCH_STEP_ROWS CENTER_KEY CENTER_NAME
}

# defaults_misplaced - the settings of this program that are in the
# common settings, where a deploy stops at them; with spaces
defaults_misplaced() {
    defaults_list | cut -f 1 | while IFS= read -r _dmp_k; do

        if program_keys | grep -qx "$_dmp_k"; then
            printf '%s ' "$_dmp_k"
        fi
    done
}

# defaults_move_misplaced - each of them to deploy.conf, where it belongs
# (a value that is there already stays), and out of the common settings
defaults_move_misplaced() {
    _dmm_file=$(defaults_file)

    for _dmm_k in $(defaults_misplaced); do

        if [ -n "$(deploy_conf_str "$_dmm_k")" ]; then
            echo "$_dmm_k taken out of $_dmm_file: $deploy_conf has it already"
        else
            deploy_conf_set "$_dmm_k" "$(sed -n "s/^[ \t]*$_dmm_k=//p" "$_dmm_file" | tail -n 1)"
            echo "$_dmm_k moved from $_dmm_file to $deploy_conf"
        fi

        grep -v "^[ 	]*$_dmm_k=" "$_dmm_file" >"$stage/defaults.moved" || true
        cat "$stage/defaults.moved" >"$_dmm_file"
    done
}

# defaults_check - every key of the common settings is one autoupgrade
# knows (or SCHEDULE, the daily run: HH:MM or off), or the deploy stops
defaults_check() {
    _dc_bad=$(defaults_list | while IFS='	' read -r _dc_k _dc_v; do

        if [ "$_dc_k" = SCHEDULE ]; then
            continue
        fi

        if [ "$_dc_k" != SMTP_PASSWORD ] && ! known_keys | grep -qx "$_dc_k"; then
            printf '%s ' "$_dc_k"
        fi
    done)

    _dc_ours=$(defaults_misplaced)

    if [ -n "$_dc_ours" ]; then
        fail "$(defaults_file): ${_dc_ours}is no setting of a host but of this program: the line belongs in $deploy_conf (move it there; S in --center has these settings, and a deploy from --center or a terminal offers to move it)"
    fi

    if [ -n "$_dc_bad" ]; then
        fail "$(defaults_file): unknown key(s) $_dc_bad(see etc/autoupgrade.conf.example)"
    fi

    _dc_sched=$(defaults_schedule)

    case "$_dc_sched" in
    '' | off | [01][0-9]:[0-5][0-9] | 2[0-3]:[0-5][0-9]) ;;
    *) fail "$(defaults_file): SCHEDULE takes HH:MM or off, not '$_dc_sched'" ;;
    esac
}

# defaults_schedule - the daily run of the common settings (SCHEDULE),
# empty when they do not say
defaults_schedule() {
    defaults_list | awk -F '\t' '$1 == "SCHEDULE" { v = $2 } END { printf "%s", v }'
}

# tags_expand VALUE [HOSTNAME] - <host> (the name here without its
# domain), <fqdn> (the name here), <address> (the address without the
# user) and <hostname> (the host's own, when known)
tags_expand() {
    AU_TV=$1 AU_TH=$(tag_host "$h_name") AU_TF=${h_name#*@} AU_TA=${h_dest#*@} AU_TN=${2:-} awk '
        function rep(s, a, b,   i, out) {
            out = ""
            while ((i = index(s, a)) > 0) {
                out = out substr(s, 1, i - 1) b
                s = substr(s, i + length(a))
            }
            return out s
        }
        BEGIN {
            v = rep(ENVIRON["AU_TV"], "<host>", ENVIRON["AU_TH"])
            v = rep(v, "<fqdn>", ENVIRON["AU_TF"])
            v = rep(v, "<address>", ENVIRON["AU_TA"])
            if (ENVIRON["AU_TN"] != "")
                v = rep(v, "<hostname>", ENVIRON["AU_TN"])
            printf "%s", v
        }'
}

# defaults_prefill - the common settings as changes where the host has
# none of its own: all of them on a host without a configuration, else
# those the host leaves empty. How many in $prefilled
defaults_prefill() {
    prefilled=0
    _dp_hostname=$(sed -n 's/^#hostname //p' "$stage/current" | head -n 1)
    defaults_list >"$stage/defaults"

    while IFS='	' read -r _dp_k _dp_v; do

        # The daily run for a host where autoupgrade is not installed yet
        if [ "$_dp_k" = SCHEDULE ]; then

            if [ -z "$(sed -n 's/^#schedule //p' "$stage/current")" ] && [ "$schedule_new" != "$_dp_v" ]; then
                schedule_new=$_dp_v
                prefilled=$((prefilled + 1))
            fi

            continue
        fi

        if [ "$_dp_k" != SMTP_PASSWORD ] && ! known_keys | grep -qx "$_dp_k"; then
            continue
        fi

        _dp_v=$(tags_expand "$_dp_v" "$_dp_hostname")

        if [ "$_dp_k" = SMTP_PASSWORD ]; then

            if grep -qx SMTP_PASSWORD "$stage/current-secrets"; then
                continue
            fi
        elif grep -qx '#config' "$stage/current" && [ -n "$(host_value "$_dp_k")" ]; then
            continue
        elif [ "$(value_of "$_dp_k")" = "$_dp_v" ]; then
            continue
        fi

        printf '%s' "$_dp_v" >"$stage/pending/$_dp_k"
        prefilled=$((prefilled + 1))
    done <"$stage/defaults"
}

# interactive_configure HOST - menus over the host's current settings; the
# changes are staged like --set and --secret when they are applied
interactive_configure() {
    open_tty
    setup_colors

    # A tunnel is opened before the full screen, its login may ask
    host_resolve "$1"

    if ! host_connect; then
        exit 1
    fi

    answer_eof=0
    tui=0
    mkdir -p "$stage/pos" "$stage/pending"
    keys=$(known_keys | grep -vx SMTP_PASSWORD | tr '\n' ' ')
    printf 'Reading the current configuration of %s%s%s ...\n' "$c_bold" "$(host_title)" "$c_off" >&2

    # Before the full screen: ssh may ask for a password or to accept a host
    # key, on the plain terminal. The remote command is expanded on the host
    # What a refresh asks goes along, in a shell of its own (the settings
    # read above are not its business), each line as #refresh LINE: the
    # host's row in the overview is up to date also when nothing is applied
    # shellcheck disable=SC2086,SC2016
    if ! {
        printf 'KEYS="%s"\nROOT="%s"\nPREFIX="%s"\n' "$keys" "${DEPLOY_REMOTE_ROOT:-}" "${PREFIX:-/usr/local}"
        remote_read_script
        printf "sh <<'AU_REFRESH_END' 2>/dev/null | sed 's/^/#refresh /'\n"
        refresh_script
        printf 'AU_REFRESH_END\n'
    } | $ssh_cmd $h_opts "$h_target" 'if [ "$(id -u)" = 0 ]; then sh -s; else sudo sh -s; fi' \
        >"$stage/current" 2>"$stage/current.err"; then
        cat "$stage/current.err" >&2
        tunnel_report
        fail "cannot read the configuration of $(host_title)"
    fi

    sed -n 's/^#refresh //p' "$stage/current" >"$stage/current.refresh"

    if grep -q '^#installed ' "$stage/current.refresh"; then
        mkdir -p "$stage/cfgstat/host"
        status_of_reply "$stage/current.refresh" >"$stage/cfgstat/host/status"
        status_merge "$stage/cfgstat"
    fi

    # Full screen on a real terminal, numbered menus otherwise
    if [ -t 4 ] && [ -t 2 ] && [ "${TERM:-dumb}" != dumb ] && [ -z "${DEPLOY_PLAIN:-}" ]; then
        tui=1
        ui_marks
        ui_glyphs
        ui_styles
        ui_saved=$(stty -g <&4)
        ui_finished=0
        ui_drew=0
        scr_valid=0
        scr_dirty=0
        trap 'ui_finish; deploy_cleanup' EXIT
        trap 'exit 1' INT TERM HUP

        # The line by line styles are not used inside the frame
        c_head=""
        c_bold=""
        c_dim=""
        c_val=""
        c_err=""
        c_ok=""
        c_off=""
    else
        M_GOOD=""
        M_WARN=""
        V_ON=$c_bold
        V_OFF=$c_unbold
    fi


    sed -n '/^#secrets$/,$p' "$stage/current" | sed '1d; /^#/d' >"$stage/current-secrets"
    schedule_now=$(sed -n 's/^#schedule //p' "$stage/current")
    schedule_now=${schedule_now:-03:15}
    schedule_new=$schedule_now
    example_records >"$stage/records"
    menu_load
    host_filter
    program_compare
    program_row >>"$stage/hostinfo"
    schedule_section=$(awk -F '\t' '$3 == "Schedule and reboots" { print $1; exit }' "$stage/sections")
    : >"$stage/categories"

    for _ic_cat in Reporting "Schedule and reboots" Updates "Kernel and boot" "Disk space and logs" Backup Other; do

        if awk -F '\t' -v c="$_ic_cat" '$3 == c { found = 1 } END { exit !found }' "$stage/sections"; then
            printf '%s\n' "$_ic_cat" >>"$stage/categories"
        fi
    done

    _ic_note=""

    if ! grep -qx '#config' "$stage/current"; then
        _ic_note="No configuration on $1 yet: the values shown are the defaults."
    fi

    defaults_prefill

    if [ "$prefilled" -gt 0 ]; then
        _ic_note="${_ic_note:+$_ic_note }$prefilled setting(s) filled in from $(defaults_file), marked as changes."
    fi

    while :; do
        cp "$stage/hostinfo" "$stage/header"
        status_rows >>"$stage/header"

        if [ -n "$_ic_note" ]; then
            printf '  %s\n' "$_ic_note" >>"$stage/header"
        fi

        if [ -s "$stage/header" ]; then
            printf '\n' >>"$stage/header"
        fi

        : >"$stage/items"
        _ic_n=0

        while IFS= read -r _ic_cat; do
            _ic_n=$((_ic_n + 1))
            # shellcheck disable=SC2046
            _ic_changed=$(count_changes $(awk -F '\t' -v c="$_ic_cat" '$3 == c { print $1 }' "$stage/sections"))
            _ic_mark=""

            if [ -n "$_ic_changed" ]; then
                _ic_mark=good
            fi

            printf '%s\t%s\t%s\n' "$_ic_n" "$(mark_label "$_ic_cat" "$_ic_mark")" \
                "${_ic_changed:-$(category_hint "$_ic_cat")}" >>"$stage/items"
        done <"$stage/categories"

        printf -- '-\t\t\nr\tReview changes\t%s\na\tApply and install\t\nq\tQuit without changes\t\n' \
            "$(count_changes)" >>"$stage/items"
        menu_free=1
        menu_select "autoupgrade on $(host_title)"

        case "$choice" in
        q)
            _ic_pending=$(ui_mode_suffix)

            _ic_pending=${_ic_pending#*[}
            _ic_pending=${_ic_pending%% *}

            if [ "$tui" = 1 ] && [ -n "$_ic_pending" ] &&
                ! ui_modal_confirm "Quit without changes" \
                    "$_ic_pending change(s) made here will not be applied." "" \
                    "${S_BOLD}Quit and drop them?$S_OFF"; then
                continue
            fi

            if [ "$tui" = 1 ]; then
                ui_finish
            fi

            echo "Nothing done." >&2
            exit 0
            ;;
        r) show_changes ;;
        a)
            if confirm_apply "$1"; then

                if [ "$tui" = 1 ] && [ "$uninstall" = 0 ]; then
                    run_choose "$1"
                fi

                break
            fi
            ;;
        '') ;;
        \?*) jump_to "${choice#?}" ;;
        *)
            _ic_cat=$(sed -n "${choice}p" "$stage/categories")

            if [ -n "$_ic_cat" ]; then
                category_menu "$_ic_cat"
            fi
            ;;
        esac
    done

    if [ "$tui" = 1 ]; then
        ui_finish
        trap 'deploy_cleanup' EXIT
        setup_colors
    fi

    menu_header "Apply on $1"
    review_changes
    cat "$stage/changes" >&2

    # Stage the changes like --set and --secret
    for _ic_file in "$stage/pending"/*; do
        [ -f "$_ic_file" ] || continue
        _ic_key=${_ic_file##*/}

        if [ "$_ic_key" = SMTP_PASSWORD ]; then
            stage_key secret "$_ic_key" "$(cat "$stage/pending/$_ic_key")"
        else
            stage_key settings "$_ic_key" "$(cat "$stage/pending/$_ic_key")"
        fi
    done

    # The schedule is an installation option; the current one is kept
    case "$schedule_new" in
    off) install_args="$install_args --no-schedule" ;;
    *) install_args="$install_args --schedule-time $schedule_new" ;;
    esac
}

# Next argument of an option, or fail
need_arg() {
    if [ "$1" -lt 2 ]; then
        fail "$2 needs an argument"
    fi
}

# window_norm WINDOW - H:MM-H:MM as HH:MM-HH:MM, off as closed; "always",
# "closed" and empty stay
window_norm() {
    case "$1" in
    off) printf 'closed' ;;
    *-*)
        _wn_start=${1%%-*}
        _wn_end=${1#*-}

        case "$_wn_start" in
        [0-9]:*) _wn_start="0$_wn_start" ;;
        esac

        case "$_wn_end" in
        [0-9]:*) _wn_end="0$_wn_end" ;;
        esac

        printf '%s-%s' "$_wn_start" "$_wn_end"
        ;;
    *) printf '%s' "$1" ;;
    esac
}

# clock_time TIME - H:MM or HH:MM as HH:MM (00:00-23:59), 1 otherwise
clock_time() {
    case "$1" in
    [0-9]:[0-5][0-9]) printf '0%s' "$1" ;;
    [01][0-9]:[0-5][0-9] | 2[0-3]:[0-5][0-9]) printf '%s' "$1" ;;
    *) return 1 ;;
    esac
}

# The hosts file: one host per line, "NAME [USER@]ADDRESS [port=N]
# [via=[USER@]JUMP[:PORT]] [alt=[USER@]ADDRESS] [alt-via=[USER@]JUMP[:PORT]]";
# # starts a comment
hosts_file() {
    printf '%s' "${DEPLOY_HOSTS:-$conf_dir/hosts.conf}"
}

# ignored_file - the guests found on a dom0 or a Proxmox VE host that are
# not to be shown: their keys (guest:HOST:NAME), a line each, next to the
# hosts file
ignored_file() {
    printf '%s' "${DEPLOY_IGNORED:-$(dirname "$(hosts_file)")/guests-ignored}"
}

# tree_ignored - 1: the tree has the ignored guests too, marked as such
tree_ignored=0

# guest_ignore yes|no KEY... - leave these guests out of the overview, or
# show them again
guest_ignore() {
    _gi_how=$1
    shift
    _gi_file=$(ignored_file)

    for _gi_key in "$@"; do

        case "$_gi_key" in
        guest:*:*) ;;
        *) fail "'$_gi_key' is no guest: guest:HOST:NAME, as the overview has it" ;;
        esac

        if ! printf '%s' "$_gi_key" | grep -Eq '^guest:[A-Za-z0-9._@-]{1,128}:[A-Za-z0-9._@-]{1,64}$'; then
            fail "'$_gi_key' is no guest: guest:HOST:NAME, as the overview has it"
        fi
    done

    mkdir -p "$(dirname "$_gi_file")"
    : >"$stage/gi.drop"

    if [ "$_gi_how" = no ]; then
        printf '%s\n' "$@" >"$stage/gi.drop"
    fi

    {
        if [ -f "$_gi_file" ]; then
            cat "$_gi_file"
        fi

        if [ "$_gi_how" = yes ]; then
            printf '%s\n' "$@"
        fi
    } | grep -vxF -f "$stage/gi.drop" | sort -u >"$_gi_file.new" || true
    mv -f "$_gi_file.new" "$_gi_file"

    for _gi_key in "$@"; do

        if [ "$_gi_how" = yes ]; then
            echo "${_gi_key#guest:}: ignored, not shown in the overview any more"
        else
            echo "${_gi_key#guest:}: shown again"
        fi
    done
}

# hosts_scan lines|keys - the hosts of the hosts file. A name may be on
# several lines when each of them has on= another host: such a line is
# NAME-ON here (ha with on=minibomb is ha-minibomb), as a guest
# of that name on that host is found by. lines: each entry with that name
# first, as=NAME after the options of a line named so; keys: the line
# number, the name here and the one in the file, a line each
hosts_scan() {
    if [ ! -f "$(hosts_file)" ]; then
        return 0
    fi

    awk -v mode="$1" '
        # The words of a line, without its comment; their number
        function words(s) {
            sub(/#.*/, "", s)
            return split(s, w, " ")
        }
        function on_of(nw,   i, o) {
            o = ""
            for (i = 3; i <= nw; i++)
                if (w[i] ~ /^on=/)
                    o = substr(w[i], 4)
            return o
        }
        FNR == NR {
            if ((nw = words($0)) == 0)
                next
            o = on_of(nw)
            cnt[w[1]]++
            if (o == "" || o == "-" || ((w[1], o) in onc))
                bad[w[1]] = 1
            onc[w[1], o] = 1
            seen[w[1]] = 1
            next
        }
        {
            if ((nw = words($0)) == 0)
                next
            k = w[1]
            o = on_of(nw)
            made = 0
            if (cnt[k] > 1 && !(k in bad) && !((k "-" o) in seen)) {
                k = k "-" o
                made = 1
            }
            if (mode == "keys") {
                print FNR "\t" k "\t" w[1]
                next
            }
            # Where its backups are kept, worked out at the end
            if (mode == "dirs") {
                n++
                dk[n] = k
                dn[n] = w[1]
                don[n] = (o == "-" ? "" : o)
                if (!(w[1] in first))
                    first[w[1]] = n
                next
            }
            line = k
            for (i = 2; i <= nw; i++)
                line = line " " w[i]
            print line (made ? " as=" w[1] : "")
        }
        # A name as one directory
        function part(x) {
            gsub(/[^A-Za-z0-9._@-]/, "_", x)
            return (x == "" || x == "." || x == "..") ? "_" : x
        }
        # Where the guests of line i go: the host itself for a host, its
        # own directory for a guest
        function base(i, depth,    j) {
            if (don[i] == "")
                return part(dn[i])
            if (!(don[i] in first) || depth > 8)
                return part(don[i]) "/vm/" part(dn[i])
            j = first[don[i]]
            return base(j, depth + 1) "/vm/" part(dn[i])
        }
        # The tree of backups: HOST/self for a host, HOST/vm/NAME for a
        # guest; the key, the directory, and where 0.9.64 had it (NAME-ON)
        END {
            if (mode != "dirs")
                exit
            for (i = 1; i <= n; i++)
                print dk[i] "\t" (don[i] == "" ? part(dn[i]) "/self" : base(i, 0)) "\t" (don[i] == "" ? "" : part(dn[i] "-" don[i]))
        }' "$(hosts_file)" "$(hosts_file)"
}

# hosts_lines - the entries of the hosts file, without comments, each
# under its name here (see hosts_scan)
hosts_lines() {
    hosts_scan lines
    centers_virtual
}

# hosts_own - the entries of this control center's own hosts file
# (hosts_scan lines): what is edited here, and what its jump hosts and
# its gate keys are worked out from
hosts_own() {
    hosts_scan lines
}

# centers_file - the other control centers this one reaches (centers.conf
# next to deploy.conf), a line each:
#   NAME [USER@]ADDRESS [port=N] [via=[USER@]JUMP[:PORT][,...]] [backup=yes]
# Their hosts are shown here as NAME@CENTER and reached through that
# center, which passes a request on to the host (--center-serve there)
centers_file() {
    printf '%s' "${DEPLOY_CENTERS:-$conf_dir/centers.conf}"
}

# centers_lines - its lines without comments
centers_lines() {
    if [ -f "$(centers_file)" ]; then
        sed 's/#.*//; s/^[ \t]*//; s/[ \t]*$//; /^$/d' "$(centers_file)" | tr -s ' \t' ' '
    fi
}

# centers_names - the names of the centers, in the order of the file
centers_names() {
    centers_lines | awk '{ print $1 }'
}

# centers_dir - what the centers last said: NAME.hosts (their hosts),
# NAME.at (when, seconds), NAME.err (why the last question failed)
centers_dir() {
    printf '%s' "$state_dir/centers"
}

# center_name_ok NAME - a name a center can have
center_name_ok() {
    case "$1" in
    '' | *[!A-Za-z0-9_-]* | -*) return 1 ;;
    esac

    [ "${#1}" -le 32 ]
}

# center_here - the name of this control center (CENTER_NAME in
# deploy.conf, or the name of the machine up to its first dot)
center_here() {
    _ch_n=$(deploy_conf_str CENTER_NAME)

    if [ -z "$_ch_n" ]; then
        _ch_n=$(hostname 2>/dev/null | sed 's/\..*//' | tr -c 'A-Za-z0-9_\n-' '_')
    fi

    printf '%s' "${_ch_n:-center}"
}

# center_key - the private key this control center shows another one
# (CENTER_KEY; the key of the gate when there is one, else what ssh has)
center_key() {
    _ck=$(deploy_conf_str CENTER_KEY)

    if [ -z "$_ck" ] && [ -f "$(gate_key)" ]; then
        _ck=$(gate_key)
    fi

    printf '%s' "$_ck"
}

# center_of NAME - cn_dest, cn_port and cn_via of the center NAME of
# centers.conf, and cn_opts: what ssh takes to reach it, its address
# last. Not true when there is no such center
center_of() {
    cn_dest=""
    cn_port=""
    cn_via=""
    cn_opts=""
    _co_line=$(centers_lines | awk -v n="$1" '$1 == n { print; exit }')

    if [ -z "$_co_line" ]; then
        return 1
    fi

    # shellcheck disable=SC2086
    set -- $_co_line
    center_name_ok "$1" || fail "$(centers_file): '$1' is not a name for a center (letters, digits, _ -)"
    _co_name=$1

    if [ $# -lt 2 ]; then
        fail "$(centers_file): no address for $1"
    fi

    cn_dest=$2

    case "$cn_dest" in
    *[!A-Za-z0-9._@:-]* | -*) fail "$(centers_file): '$cn_dest' is not an address ([USER@]ADDRESS)" ;;
    esac

    shift 2

    for _co_opt in "$@"; do

        case "$_co_opt" in
        port=*)
            cn_port=${_co_opt#port=}

            case "$cn_port" in
            '' | *[!0-9]*) fail "$(centers_file): '$_co_opt' for $_co_name takes a number" ;;
            esac
            ;;
        via=*)
            cn_via=${_co_opt#via=}

            case "$cn_via" in
            '' | ,* | *, | *,,* | *[!A-Za-z0-9._@:,-]* | -*) fail "$(centers_file): '$_co_opt' for $_co_name takes [USER@]JUMP[:PORT], several separated by single commas" ;;
            esac
            ;;
        backup=yes | backup=no)
            # Whose backups are kept here: backup_place reads it
            ;;
        *) fail "$(centers_file): unknown option '$_co_opt' for $_co_name (port= via= backup=yes)" ;;
        esac
    done

    cn_opts=""
    _co_key=$(center_key)

    if [ -n "$_co_key" ]; then
        cn_opts="$cn_opts -i $_co_key -o IdentitiesOnly=yes"
    fi

    if [ -n "$cn_port" ]; then
        cn_opts="$cn_opts -p $cn_port"
    fi

    if [ -n "$cn_via" ]; then
        cn_opts="$cn_opts -J $cn_via"
    fi

    cn_opts="${cn_opts# } $cn_dest"
    cn_opts=${cn_opts# }
}

# center_fetch NAME - ask the center NAME for its hosts and keep the
# answer (centers_dir); what it had said before stays when it does not
# answer, with the reason next to it
# shellcheck disable=SC2317,SC2329
center_fetch() {
    _cf_d=$(centers_dir)
    mkdir -p "$_cf_d"

    if ! center_of "$1"; then
        return 1
    fi

    _cf_new=$(mktemp "$_cf_d/.$1.XXXXXX")
    _cf_rc=0
    # shellcheck disable=SC2086
    if command -v timeout >/dev/null 2>&1; then
        timeout "${centers_limit:-30}" $ssh_cmd $ssh_batch $cn_opts hosts >"$_cf_new" 2>"$_cf_new.err" </dev/null || _cf_rc=$?
    else
        $ssh_cmd $ssh_batch $cn_opts hosts >"$_cf_new" 2>"$_cf_new.err" </dev/null || _cf_rc=$?
    fi

    # Only an answer of a center is kept: its first line says so, and no
    # line has a character a hosts file does not take
    if [ "$_cf_rc" = 0 ] && sed -n 1p "$_cf_new" | grep -q '^#center [A-Za-z0-9_-]* ' &&
        [ -z "$(LC_ALL=C tr -d 'A-Za-z0-9._:=,@/+#\t\n []-' <"$_cf_new" | head -c 1)" ]; then
        mv -f "$_cf_new" "$_cf_d/$1.hosts"
        date +%s >"$_cf_d/$1.at"
        rm -f "$_cf_d/$1.err" "$_cf_new.err"
        return 0
    fi

    _cf_why=$(tr -d '\r' <"$_cf_new.err" 2>/dev/null | grep -v '^ *$' | tail -n 1)

    if [ -z "$_cf_why" ]; then

        case "$_cf_rc" in
        0) _cf_why="its answer is not that of a control center" ;;
        124) _cf_why="no answer within ${centers_limit:-30}s" ;;
        *) _cf_why="ssh ended with $_cf_rc" ;;
        esac
    fi

    printf '%s\n' "$_cf_why" >"$_cf_d/$1.err"
    rm -f "$_cf_new" "$_cf_new.err"
    return 1
}

# centers_fetch [NAME...] - ask the centers (all of centers.conf) for
# their hosts, all at once; says which did not answer
centers_fetch() {
    if [ $# = 0 ]; then
        # shellcheck disable=SC2046
        set -- $(centers_names)
    fi

    if [ $# = 0 ]; then
        return 0
    fi

    for _cfa_n in "$@"; do
        (center_fetch "$_cfa_n" || true) &
    done

    wait

    for _cfa_n in "$@"; do

        if [ -f "$(centers_dir)/$_cfa_n.err" ]; then
            echo "center $_cfa_n does not answer ($(head -n 1 "$(centers_dir)/$_cfa_n.err")): its hosts as it last said them"
        fi
    done
}

# centers_virtual - the hosts of the centers as lines of a hosts file:
# NAME@CENTER, its address there (to show; it is reached through the
# center), where the overview puts it (on= and group= with the center's
# name), snap=, and center=CENTER. The routes of the center to it are
# not ours
centers_virtual() {
    if [ ! -d "$(centers_dir)" ] || [ ! -f "$(centers_file)" ]; then
        return 0
    fi

    for _cv_c in $(centers_names); do

        if center_name_ok "$_cv_c" && [ -f "$(centers_dir)/$_cv_c.hosts" ]; then
            awk -v c="$_cv_c" '
                $1 == "line" && NF >= 3 && $2 !~ /@/ {
                    out = $2 "@" c " " $3 " center=" c
                    grp = ""
                    as = ""

                    for (i = 4; i <= NF; i++) {
                        if ($i ~ /^center=/)
                            next
                        if ($i == "on=-")
                            out = out " on=-"
                        else if ($i ~ /^on=/)
                            out = out " " $i "@" c
                        else if ($i ~ /^group=/)
                            grp = "/" substr($i, 7)
                        else if ($i ~ /^tags=/)
                            out = out " " $i
                        else if ($i ~ /^snap=/) {
                            s = substr($i, 6)
                            p = index(s, ":")
                            if (p > 1)
                                out = out " snap=" substr(s, 1, p - 1) "@" c substr(s, p)
                        } else if ($i ~ /^as=/)
                            as = " " $i "@" c
                    }

                    print out " group=" c grp as
                }' "$(centers_dir)/$_cv_c.hosts"
        fi
    done
}

# centers_dirs - where the backups of a center's hosts are kept here:
# the key, and the directory under BACKUP_DIR (_center_NAME/ and the
# directory the host has at its center)
centers_dirs() {
    if [ ! -d "$(centers_dir)" ] || [ ! -f "$(centers_file)" ]; then
        return 0
    fi

    for _cd_c in $(centers_names); do

        if center_name_ok "$_cd_c" && [ -f "$(centers_dir)/$_cd_c.hosts" ]; then
            awk -v c="$_cd_c" '$1 == "dir" && NF == 3 && $2 !~ /@/ && $3 !~ /^\/|\.\./ { print $2 "@" c "\t_center_" c "/" $3 "\t" }' "$(centers_dir)/$_cd_c.hosts"
        fi
    done
}

# host_center NAME - the center the host NAME is a host of (the part
# after its @, when centers.conf has it); nothing for a host of our own
host_center() {
    case "$1" in
    ?*@?*)
        if centers_names | grep -qx "${1##*@}"; then
            printf '%s' "${1##*@}"
        fi
        ;;
    esac
}

# center_only_there WHAT NAME... - WHAT is done at a host's own control
# center: not here for a host of another one
center_only_there() {
    _cot_what=$1
    shift

    for _cot_n in "$@"; do
        _cot_c=$(host_center "$_cot_n")

        if [ -n "$_cot_c" ]; then
            fail "$_cot_n is a host of the control center $_cot_c: $_cot_what is done there (autoupgrade-deploy on $_cot_c)"
        fi
    done
}

# hosts_twice - the names here that are on more than one line all the
# same (no on=, or the same one): NAME and how often, a line each
hosts_twice() {
    hosts_scan keys | awk -F '\t' '
        { c[$2]++ }
        END {
            for (k in c)
                if (c[k] > 1)
                    print k "\t" c[k]
        }'
}

# hosts_names - the names in the hosts file, in its order
hosts_names() {
    hosts_lines | awk '{ print $1 }'
}

# center_clients_file - who may ask this control center (center_clients
# next to deploy.conf), a line each: NAME RIGHTS KEY. RIGHTS is all, or
# of view, backup, act, edit and store those it has, with commas
center_clients_file() {
    printf '%s' "${DEPLOY_CENTER_CLIENTS:-$conf_dir/center_clients}"
}

# center_clients_lines - its lines without comments
center_clients_lines() {
    if [ -f "$(center_clients_file)" ]; then
        sed 's/^[ \t]*//; s/[ \t]*$//; /^#/d; /^$/d' "$(center_clients_file)" | tr -s ' \t' ' '
    fi
}

# center_rights_ok RIGHTS - true for all, or words of the list with commas
center_rights_ok() {
    case ",$1," in
    ,all,) return 0 ;;
    ,,) return 1 ;;
    esac

    printf '%s\n' "$1" | tr ',' '\n' | awk '
        $0 !~ /^(view|backup|act|edit|store)$/ { bad = 1 }
        END { exit bad }'
}

# center_rights NAME - what the client NAME may ask, the words with a
# space around each; nothing when center_clients has no such client
center_rights() {
    _cr=$(center_clients_lines | awk -v n="$1" '$1 == n { print $2; exit }')

    case "$_cr" in
    '') ;;
    all) printf ' view backup act edit store ' ;;
    *)
        if center_rights_ok "$_cr"; then
            # backup needs what view shows
            printf ' view %s ' "$(printf '%s' "$_cr" | tr ',' ' ')"
        fi
        ;;
    esac
}

# center_program - the control center as authorized_keys starts it
center_program() {
    if [ -n "${DEPLOY_CENTER_PROGRAM:-}" ]; then
        printf '%s' "$DEPLOY_CENTER_PROGRAM"
    elif [ -x /usr/local/bin/autoupgrade-deploy ]; then
        printf '%s' /usr/local/bin/autoupgrade-deploy
    else
        printf '%s' "$top/tools/deploy.sh"
    fi
}

# center_authorized_file - the authorized_keys of the user this control
# center runs as
center_authorized_file() {
    printf '%s' "${DEPLOY_CENTER_AUTHORIZED:-${HOME:-.}/.ssh/authorized_keys}"
}

# center_clients_apply - the keys of center_clients into authorized_keys,
# between two lines of ours: each key starts --center-serve with the name
# of its client and nothing else (restrict: no terminal, no forwarding).
# Other lines of the file stay as they are
center_clients_apply() {
    _ca_f=$(center_authorized_file)
    mkdir -p "${_ca_f%/*}"
    chmod 700 "${_ca_f%/*}" 2>/dev/null || true
    _ca_new=$(mktemp "$_ca_f.XXXXXX")

    {
        if [ -f "$_ca_f" ]; then
            awk '
                $0 == "# autoupgrade centers: begin" { skip = 1; next }
                $0 == "# autoupgrade centers: end" { skip = 0; next }
                !skip { print }' "$_ca_f"
        fi

        if [ -n "$(center_clients_lines)" ]; then
            echo "# autoupgrade centers: begin"
            center_clients_lines | awk -v p="$(center_program)" '
                NF >= 4 && $1 ~ /^[A-Za-z0-9_-]+$/ {
                    printf "restrict,command=\"%s --center-serve %s\" %s %s %s\n", p, $1, $3, $4, "center-" $1
                }'
            echo "# autoupgrade centers: end"
        fi
    } >"$_ca_new"

    chmod 600 "$_ca_new"
    mv -f "$_ca_new" "$_ca_f"
}

# center_client_add LINE - NAME RIGHTS KEY: a client of this control
# center, new or with other rights or another key
center_client_add() {
    _cca=$(printf '%s' "$1" | tr -s ' \t\r\n' ' ' | sed 's/^ //; s/ $//')
    # shellcheck disable=SC2086
    set -- $_cca

    if [ $# -lt 4 ]; then
        fail "--center-client-add takes 'NAME RIGHTS KEY': a name, all or of view,backup,act,edit,store, and a public key (ssh-ed25519 AAAA...)"
    fi

    center_name_ok "$1" || fail "'$1' is not a name for a client (letters, digits, _ -)"
    center_rights_ok "$2" || fail "'$2': the rights are all, or of view, backup, act, edit and store those it has, with commas"
    gate_key_line_ok "$3 $4" || fail "not a public ssh key: its type and the key (ssh-ed25519 AAAA...)"
    _cca_f=$(center_clients_file)
    mkdir -p "${_cca_f%/*}"

    {
        if [ -f "$_cca_f" ]; then
            awk -v n="$1" '{ l = $0; sub(/^[ \t]+/, "", l); split(l, w, /[ \t]+/); if (w[1] != n) print }' "$_cca_f"
        else
            printf '%s\n' "# Who may ask this control center, a line each: NAME RIGHTS KEY" \
                "# RIGHTS: all, or of view,backup,act,edit,store those it has"
        fi

        printf '%s %s %s %s\n' "$1" "$2" "$3" "$4"
    } >"$_cca_f.new"

    mv -f "$_cca_f.new" "$_cca_f"
    chmod 600 "$_cca_f" 2>/dev/null || true
    center_clients_apply
    echo "$1 may ask this control center ($(center_here)): $2. Its key is in $(center_authorized_file), tied to that and nothing else"
}

# center_client_remove NAME - no longer a client
center_client_remove() {
    _ccr_f=$(center_clients_file)

    if [ -z "$(center_rights "$1")" ]; then
        fail "no client $1 in $_ccr_f"
    fi

    awk -v n="$1" '{ l = $0; sub(/^[ \t]+/, "", l); split(l, w, /[ \t]+/); if (w[1] != n) print }' "$_ccr_f" >"$_ccr_f.new"
    mv -f "$_ccr_f.new" "$_ccr_f"
    chmod 600 "$_ccr_f" 2>/dev/null || true
    center_clients_apply
    echo "$1 is no client of this control center any more; its key is out of $(center_authorized_file)"
}

# center_clients_show - the clients and what each may ask
center_clients_show() {
    if [ -z "$(center_clients_lines)" ]; then
        echo "No other control center may ask this one ($(center_here)): --center-client-add 'NAME RIGHTS KEY' lets one in"
        return 0
    fi

    echo "Who may ask this control center ($(center_here)):"
    center_clients_lines | awk '{ printf "  %-16s %-28s %s %s...\n", $1, $2, $3, substr($4, 1, 24) }'
}

# pass_dir - the hosts a request of another control center is passed on
# to right now (a file each, NAME.PID), so that no deploy starts at one
# whose backup is being fetched
pass_dir() {
    printf '%s' "$state_dir/passing"
}

# pass_busy NAME - a backup of the host is being passed on now
# shellcheck disable=SC2317,SC2329
pass_busy() {
    _pb_n=$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')

    for _pb_f in "$(pass_dir)/$_pb_n".*; do

        if [ -f "$_pb_f" ] && kill -0 "${_pb_f##*.}" 2>/dev/null; then
            return 0
        fi

        rm -f "$_pb_f" 2>/dev/null || true
    done

    return 1
}

# fetched_file NAME - what other control centers fetched of the host's
# backups: when (seconds), who, what, how it ended; a line each
fetched_file() {
    printf '%s/fetched/%s' "$state_dir" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
}

# center_refuse TEXT - say why and end; nothing was done
center_refuse() {
    echo "center: refused: $1" >&2
    exit 64
}

# center_serve CLIENT - what the key of another control center runs here
# (command= in authorized_keys, whatever it asked for; what it asked for
# is in SSH_ORIGINAL_COMMAND). A request is a few words of a fixed list:
#
#   caps                 who this is and what the client may ask
#   hosts                the hosts of this control center (view)
#   do WORD...           a run here (the options of one and its hosts),
#                        started as the overview starts it; prints its ID
#   follow ID            the output of that run as it comes (view)
#   stop ID              that run stopped
#   hosts-get, hosts-put SUM, host-put NAME, conf-list,
#   conf-set KEY=VALUE, activate
#                        the hosts file and the settings of this control
#                        center, as --hosts-get and the others do them
#                        here, with their checks (edit)
#   publish              a signed build as a text, taken when its
#                        signature verifies (edit or act)
#   backups NAME         the backups kept here of a host (store)
#   to NAME REQUEST      REQUEST passed on to the gate of the host NAME
#                        with this control center's key: caps, info,
#                        watch, wg (view), backup (backup), au and
#                        install (act). The gate checks it again
#
# Nothing of a request is evaluated: its words are compared and handed on
center_serve() {
    _cs_client=$1
    _cs_req=${SSH_ORIGINAL_COMMAND:-}
    center_name_ok "$_cs_client" || center_refuse "no client"
    _cs_rights=$(center_rights "$_cs_client")

    if [ -z "$_cs_rights" ]; then
        center_refuse "$_cs_client is no client of this control center"
    fi

    case "$_cs_req" in
    '') center_refuse "no request (this key reaches the control center $(center_here) for its hosts only)" ;;
    *[!A-Za-z0-9._:=,@/+\ -]*) center_refuse "a character no request has" ;;
    esac

    set -f
    # shellcheck disable=SC2086
    set -- $_cs_req
    set +f

    case "${1:-}" in
    caps)
        [ $# = 1 ] || center_refuse "caps takes nothing else"
        echo "center=$(center_here) version=$(cat "$top/VERSION" 2>/dev/null || echo -) access=$access_own rights=$(printf '%s' "$_cs_rights" | sed 's/^ //; s/ $//' | tr ' ' ',')"
        exit 0
        ;;
    hosts)
        [ $# = 1 ] || center_refuse "hosts takes nothing else"
        printf '#center %s %s\n' "$(center_here)" "$(cat "$top/VERSION" 2>/dev/null || echo -)"
        hosts_own | sed 's/^/line /'
        hosts_scan dirs | awk -F '\t' '{ print "dir", $1, $2 }'
        # The centers whose hosts it backs up (backup=yes in its centers.conf)
        centers_lines | awk '{ for (i = 3; i <= NF; i++) if ($i == "backup=yes") print "takes", $1 }'
        exit 0
        ;;
    do)
        shift
        center_serve_do "$_cs_client" "$_cs_rights" "$@"
        # shellcheck disable=SC2317
        exit 0
        ;;
    follow | stop)
        if [ $# != 2 ] || ! center_run_id_ok "$2"; then
            center_refuse "$1 takes the ID of a run"
        fi

        if [ "$1" = follow ]; then
            center_serve_follow "$2"
            exit 0
        fi

        case "$_cs_rights" in
        *" act "* | *" backup "*) ;;
        *) center_refuse "$_cs_client may not stop a run here" ;;
        esac

        if [ ! -f "$state_dir/runs/$2.log" ]; then
            center_refuse "no run $2 here"
        fi

        if center_run_alive "$2"; then
            center_run_stop "$2"
            echo "stopped $2"
        else
            echo "$2 had ended"
        fi

        exit 0
        ;;
    hosts-get | conf-list)
        center_need edit
        [ $# = 1 ] || center_refuse "$1 takes nothing else"
        center_self "--$1"
        ;;
    hosts-put)
        center_need edit

        [ $# = 2 ] || center_refuse "hosts-put takes the checksum hosts-get gave, or -"

        case "$2" in
        -) ;;
        *[!0-9a-f]*) center_refuse "hosts-put takes the checksum hosts-get gave, or -" ;;
        esac

        center_self --hosts-put "$2"
        ;;
    host-put | backups)
        if [ "$1" = backups ]; then
            center_need store
        else
            center_need edit
        fi

        [ $# = 2 ] || center_refuse "$1 takes the name of a host"

        if ! hosts_lines | awk -v n="$2" '$1 == n { f = 1 } END { exit !f }'; then
            center_refuse "no host $2 here"
        fi

        center_self "--$1" "$2"
        ;;
    conf-set)
        center_need edit
        [ $# = 2 ] || center_refuse "conf-set takes KEY=VALUE"

        case "$2" in
        [A-Z]*=*) ;;
        *) center_refuse "conf-set takes KEY=VALUE" ;;
        esac

        center_self --conf-set "$2"
        ;;
    activate)
        center_need edit
        [ $# = 1 ] || center_refuse "activate takes the texts on standard input"
        center_self --activate -
        ;;
    publish)
        center_need edit act
        [ $# = 1 ] || center_refuse "publish takes the build as a text on standard input"
        center_self --build-take -
        ;;
    to) ;;
    *) center_refuse "unknown request" ;;
    esac

    if [ $# -lt 3 ]; then
        center_refuse "to takes a host and what is asked of it"
    fi

    _cs_name=$2

    case "$3" in
    caps | info | watch | wg | log) _cs_need=view ;;
    backup) _cs_need=backup ;;
    au | install) _cs_need=act ;;
    *) center_refuse "unknown request for a host" ;;
    esac

    case "$_cs_rights" in
    *" $_cs_need "*) ;;
    *) center_refuse "$_cs_client may not ask that here (it has:${_cs_rights% }; this takes $_cs_need)" ;;
    esac

    if ! hosts_own | awk -v n="$_cs_name" '$1 == n { f = 1 } END { exit !f }'; then
        center_refuse "no host $_cs_name here"
    fi

    if [ "$access_own" != gate ]; then
        center_refuse "this control center reaches its hosts as root: it passes nothing on (ACCESS=gate in its deploy.conf does)"
    fi

    _cs_what=$3
    _cs_part="${4:-} ${5:-}"
    shift 2
    _cs_ask="$*"
    ssh_extra=$ssh_batch
    host_resolve "$_cs_name"

    if ! host_connect >"$stage/pass.routes" 2>"$stage/pass.err"; then
        tunnel_report 2>>"$stage/pass.err" || true
        echo "center $(center_here): $_cs_name does not answer ($(tr -d '\r' <"$stage/pass.err" | grep -v '^ *$' | tail -n 1))" >&2
        exit 255
    fi

    _cs_mark=""

    if [ "$_cs_what" = backup ]; then
        # Not while a deploy or an upgrade is at the host (it would
        # change what is copied); and none starts while this goes on
        _cs_n=0

        while host_busy "$_cs_name" && [ "$_cs_n" -lt 360 ]; do
            sleep 5
            _cs_n=$((_cs_n + 1))
        done

        mkdir -p "$(pass_dir)"
        _cs_mark="$(pass_dir)/$(printf '%s' "$_cs_name" | tr -c 'A-Za-z0-9._-' '_').$$"
        : >"$_cs_mark"
    fi

    _cs_rc=0
    # shellcheck disable=SC2086
    $ssh_cmd $h_opts "$h_target" "$_cs_ask" || _cs_rc=$?

    if [ -n "$_cs_mark" ]; then
        rm -f "$_cs_mark"
        mkdir -p "$state_dir/fetched"
        _cs_ff=$(fetched_file "$_cs_name")
        printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$_cs_client" "$(printf '%s' "$_cs_part" | sed 's/ [0-9a-f-]*$//; s/ $//')" "$_cs_rc" >>"$_cs_ff"

        if [ "$(wc -l <"$_cs_ff")" -gt 400 ]; then
            tail -n 200 "$_cs_ff" >"$_cs_ff.new" && mv -f "$_cs_ff.new" "$_cs_ff"
        fi
    fi

    tunnel_close "$_cs_name"
    exit "$_cs_rc"
}

# center_run_id_ok ID - the ID of a run, as bg_start makes them
center_run_id_ok() {
    case "$1" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-*) ;;
    *) return 1 ;;
    esac

    case "${1#????????-??????-}" in
    '' | *[!0-9]*) return 1 ;;
    esac
}

# center_self ARG... - this program anew with ARGs, and its end is ours
center_self() {
    _cse_rc=0
    "$top/tools/deploy.sh" "$@" || _cse_rc=$?
    exit "$_cse_rc"
}

# center_need RIGHT... - the client of this request (center_serve) has
# one of these rights, or the request is refused
center_need() {
    for _cne_r in "$@"; do

        case "$_cs_rights" in
        *" $_cne_r "*) return 0 ;;
        esac
    done

    center_refuse "$_cs_client may not ask that here (it has:${_cs_rights% }; this takes $1)"
}

# center_serve_do CLIENT RIGHTS WORD... - "do": a run of this control
# center, started for another one as the overview starts it (--bg);
# prints its ID. The words are options of a run from a fixed list and
# names of hosts here, nothing else: a backup needs the right backup,
# a refresh view, everything else act
center_serve_do() {
    _sd_client=$1
    _sd_rights=$2
    shift 2
    _sd_need=act
    _sd_hosts=0
    _sd_set=0
    _sd_all=$(hosts_lines | awk '{ print $1 }')

    for _sd_w in "$@"; do

        if [ "$_sd_set" = 1 ]; then
            _sd_set=0

            case "$_sd_w" in
            [A-Z]*=*) ;;
            *) center_refuse "--set takes KEY=VALUE" ;;
            esac

            case "${_sd_w%%=*}" in
            *[!A-Z0-9_]*) center_refuse "--set takes KEY=VALUE" ;;
            esac

            continue
        fi

        case "$_sd_w" in
        --backup) _sd_need=backup ;;
        --refresh) _sd_need=view ;;
        --run | --check | --no-check | --preset | --volumes | --no-volumes | --all) ;;
        --run=*)
            case "${_sd_w#--run=}" in
            '' | *[!a-z,-]*) center_refuse "not the flags of a run" ;;
            esac
            ;;
        --set) _sd_set=1 ;;
        -*) center_refuse "$_sd_w is no option of a run asked for from another control center" ;;
        *)
            if ! printf '%s\n' "$_sd_all" | grep -qxF -- "$_sd_w"; then
                center_refuse "no host $_sd_w here"
            fi

            _sd_hosts=$((_sd_hosts + 1))
            ;;
        esac
    done

    if [ "$_sd_set" = 1 ]; then
        center_refuse "--set takes KEY=VALUE"
    fi

    # A backup or a refresh with something that changes a host is not one
    case " $* " in
    *" --run"* | *" --set "*) _sd_need=act ;;
    esac

    case "$_sd_rights" in
    *" $_sd_need "*) ;;
    *) center_refuse "$_sd_client may not ask that here (it has:${_sd_rights% }; this takes $_sd_need)" ;;
    esac

    case " $* " in
    *" --all "*) ;;
    *)
        if [ "$_sd_hosts" = 0 ]; then
            center_refuse "do takes the hosts it is about (or --all)"
        fi
        ;;
    esac

    center_self --bg "$@"
}

# center_serve_follow ID - the output of the run ID from its start, as it
# comes, until it ends; then "#au-center end RC". Between whole lines,
# when what the run says of its progress changed: "#au-center progress
# N" and those N lines
center_serve_follow() {
    _sf=$state_dir/runs/$1

    if [ ! -f "$_sf.log" ]; then
        center_refuse "no run $1 here"
    fi

    _sf_off=0
    _sf_sum=""

    while :; do
        _sf_done=0

        if ! center_run_alive "$1"; then
            _sf_done=1
        fi

        _sf_size=$(wc -c <"$_sf.log" | tr -d ' ')

        if [ "$_sf_size" -gt "$_sf_off" ]; then
            tail -c "+$((_sf_off + 1))" "$_sf.log" | head -c "$((_sf_size - _sf_off))"
            _sf_off=$_sf_size
        fi

        if [ -s "$_sf.progress" ] && { [ "$_sf_off" = 0 ] || [ "$(tail -c 1 "$_sf.log" | wc -l)" -eq 1 ]; }; then
            cp "$_sf.progress" "$stage/follow.progress" 2>/dev/null || : >"$stage/follow.progress"
            _sf_now=$(cksum <"$stage/follow.progress")

            if [ "$_sf_now" != "$_sf_sum" ] && [ -s "$stage/follow.progress" ]; then
                _sf_sum=$_sf_now
                printf '#au-center progress %s\n' "$(wc -l <"$stage/follow.progress" | tr -d ' ')"
                cat "$stage/follow.progress"
            fi
        fi

        if [ "$_sf_done" = 1 ]; then
            break
        fi

        sleep "${DEPLOY_FOLLOW_STEP:-2}"
    done

    if [ "$_sf_off" -gt 0 ] && [ "$(tail -c 1 "$_sf.log" | wc -l)" -ne 1 ]; then
        echo
    fi

    printf '#au-center end %s\n' "$(cat "$_sf.rc" 2>/dev/null || echo '?')"
}

# center_do CENTER WORD... - have the control center CENTER do what the
# words say (the options and hosts of a run, as it knows them): the run
# is its own, with its build and its settings; its output is shown here
# as it comes, its progress goes where ours goes. True when that run
# ended well. When the connection is lost the run goes on there
# shellcheck disable=SC2317,SC2329
center_do() {
    _cdo_c=$1
    shift

    if ! center_of "$_cdo_c"; then
        echo "==> center $_cdo_c: ${o_red}FAILED${o_off} ($(centers_file) has no such center)"
        return 1
    fi

    echo "==> center $_cdo_c: asked for: $*"
    # shellcheck disable=SC2086
    _cdo_id=$($ssh_cmd $ssh_batch $cn_opts "do $*" </dev/null 2>"$stage/do.err" | tail -n 1) || _cdo_id=""

    if ! center_run_id_ok "$_cdo_id"; then
        _cdo_why=$(tr -d '\r' <"$stage/do.err" | grep -v '^ *$' | tail -n 1)
        echo "==> center $_cdo_c: ${o_red}FAILED${o_off} (${_cdo_why:-${_cdo_id:-it started no run}})"
        return 1
    fi

    printf '%s\t%s\n' "$_cdo_c" "$_cdo_id" >>"$stage/delegated"
    echo "==> center $_cdo_c: its run $_cdo_id; it goes on there should the connection be lost"
    rm -f "$stage/do.rc" "$stage/do.failed"
    # shellcheck disable=SC2086
    $ssh_cmd $ssh_batch $cn_opts "follow $_cdo_id" </dev/null 2>>"$stage/do.err" | {
        while IFS= read -r _cdo_l; do

            case "$_cdo_l" in
            "#au-center end "*) printf '%s\n' "${_cdo_l#"#au-center end "}" >"$stage/do.rc" ;;
            "#au-center progress "*)
                _cdo_n=${_cdo_l#"#au-center progress "}
                : >"$stage/do.progress"

                case "$_cdo_n" in
                '' | *[!0-9]*) _cdo_n=0 ;;
                esac

                while [ "$_cdo_n" -gt 0 ] && IFS= read -r _cdo_l; do
                    printf '%s\n' "$_cdo_l" >>"$stage/do.progress"
                    _cdo_n=$((_cdo_n - 1))
                done

                # Its hosts under their names here
                if [ -n "${DEPLOY_PROGRESS:-}" ]; then
                    awk -F '\t' -v OFS='\t' -v c="$_cdo_c" 'NR > 1 && NF > 1 && $1 !~ /@/ { $1 = $1 "@" c } { print }' "$stage/do.progress" >"$DEPLOY_PROGRESS.new" 2>/dev/null &&
                        mv -f "$DEPLOY_PROGRESS.new" "$DEPLOY_PROGRESS"
                fi
                ;;
            *)
                printf '%s\n' "$_cdo_l"

                # A backup run ends well though hosts of it failed: its
                # last line says how many
                case "$_cdo_l" in
                *"host(s):"*" failed"*)
                    case "$(printf '%s' "$_cdo_l" | sed 's/.*[^0-9]\([0-9][0-9]*\) failed.*/\1/')" in
                    0 | *[!0-9]*) ;;
                    *) : >"$stage/do.failed" ;;
                    esac
                    ;;
                esac
                ;;
            esac
        done
    }

    grep -v "^$_cdo_c	$_cdo_id\$" "$stage/delegated" >"$stage/delegated.new" 2>/dev/null || true
    mv -f "$stage/delegated.new" "$stage/delegated"
    _cdo_rc=$(cat "$stage/do.rc" 2>/dev/null || echo lost)

    if [ "$_cdo_rc" = 0 ] && [ -f "$stage/do.failed" ]; then
        _cdo_rc="hosts that failed"
    fi

    rm -f "$stage/do.failed"

    case "$_cdo_rc" in
    0)
        echo "==> center $_cdo_c: ${o_green}done${o_off} (its run $_cdo_id)"
        return 0
        ;;
    lost)
        echo "==> center $_cdo_c: ${o_red}the connection was lost${o_off}; its run $_cdo_id goes on there (autoupgrade-deploy on $_cdo_c: v shows it)"
        ;;
    *) echo "==> center $_cdo_c: ${o_red}FAILED${o_off} (its run $_cdo_id ended with $_cdo_rc)" ;;
    esac

    return 1
}

# center_do_stop - the runs asked of other control centers that go on:
# told to stop (this program is being stopped)
# shellcheck disable=SC2317,SC2329
center_do_stop() {
    if [ ! -s "$stage/delegated" ]; then
        return 0
    fi

    while IFS='	' read -r _cds_c _cds_id; do

        if center_of "$_cds_c"; then
            # shellcheck disable=SC2086
            if command -v timeout >/dev/null 2>&1; then
                timeout 20 $ssh_cmd $ssh_batch $cn_opts "stop $_cds_id" </dev/null >/dev/null 2>&1 || true
            else
                $ssh_cmd $ssh_batch $cn_opts "stop $_cds_id" </dev/null >/dev/null 2>&1 || true
            fi
        fi
    done <"$stage/delegated"

    : >"$stage/delegated"
}

# backup_takers CENTER - the control centers that say they take the
# backups of CENTER's hosts (backup=yes for it in their centers.conf), as
# they last said; a line each
backup_takers() {
    for _bt_c in $(centers_names); do

        if [ "$_bt_c" != "$1" ] && grep -qx "takes $1" "$(centers_dir)/$_bt_c.hosts" 2>/dev/null; then
            printf '%s\n' "$_bt_c"
        fi
    done
}

# backup_place NAME - where the backups of the host NAME are kept as a
# rule: here (a host of our own, or of a center that has backup=yes
# here), else at the first center that takes those of its center, else
# at its own center
backup_place() {
    _bpl_c=$(host_center "$1")

    if [ -z "$_bpl_c" ]; then
        echo here
        return 0
    fi

    if centers_lines | awk -v n="$_bpl_c" '$1 == n { for (i = 3; i <= NF; i++) if ($i == "backup=yes") f = 1 } END { exit !f }'; then
        echo here
        return 0
    fi

    _bpl_t=$(backup_takers "$_bpl_c" | head -n 1)
    printf '%s\n' "${_bpl_t:-$_bpl_c}"
}

# backup_there NAME PLACE - the name the control center PLACE has for
# the host NAME: its own host without the @, a host of another center
# as here. Not true for a host of ours, which no other center reaches
backup_there() {
    _bth_c=$(host_center "$1")

    if [ -z "$_bth_c" ]; then
        return 1
    fi

    if [ "$_bth_c" = "$2" ]; then
        printf '%s' "${1%@*}"
    else
        printf '%s' "$1"
    fi
}

# backup_due_run - --backup-due, for cron on a control center without the
# web page (which does the same by itself): in the hour BACKUP_AUTO_HOUR,
# when the last time is BACKUP_AUTO_DAYS days ago (less half a day, so
# that it stays in its hour), every host whose backups are kept here is
# queued for what is due by its preset. The time is kept in the file the
# web keeps it in: the two never both take one
backup_due_run() {
    _bdr_days=$(conf_number BACKUP_AUTO_DAYS 0 0 365)

    if [ "$_bdr_days" = 0 ]; then
        echo "no backups by schedule: BACKUP_AUTO_DAYS is 0 in $deploy_conf"
        return 0
    fi

    _bdr_hour=$(conf_number BACKUP_AUTO_HOUR 3 0 23)

    if [ "$(date +%H | sed 's/^0//')" != "$_bdr_hour" ] && [ -z "${DEPLOY_DUE_NOW:-}" ]; then
        return 0
    fi

    _bdr_mark=$state_dir/web-backup-auto
    _bdr_last=0

    if [ -f "$_bdr_mark" ]; then
        read -r _bdr_last <"$_bdr_mark" || _bdr_last=0
    fi

    case "$_bdr_last" in
    '' | *[!0-9]*) _bdr_last=0 ;;
    esac

    _bdr_now=$(date +%s)

    if [ $((_bdr_now - _bdr_last)) -lt $((_bdr_days * 86400 - 43200)) ]; then
        return 0
    fi

    mkdir -p "$state_dir"
    printf '%s\n' "$_bdr_now" >"$_bdr_mark"
    echo "backups by schedule (every $_bdr_days day(s), at $_bdr_hour): queued"
    center_self --queue --backup
}

# center_ask CENTER REQUEST... - ask the control center CENTER one thing
# (hosts-get, hosts-put SUM, host-put NAME, conf-list, conf-set
# KEY=VALUE, activate, publish, backups NAME, caps, hosts); what this
# reads on standard input goes along, its answer is printed
center_ask() {
    _cak_c=$1
    shift

    if ! center_of "$_cak_c"; then
        fail "no center $_cak_c in $(centers_file)"
    fi

    # shellcheck disable=SC2086
    $ssh_cmd $ssh_batch $cn_opts "$*"
}

# build_text - the signed build in $signed_build as one text (what
# --bundle writes into a file, and --build-take reads)
build_text() {
    _bx_dir=${signed_build%/*}
    _bx_name=${signed_build##*/}
    command -v base64 >/dev/null 2>&1 || fail "the build as a text needs base64"
    (cd "$_bx_dir" && tar -cf - "$_bx_name" "$_bx_name.sig") | gzip -9 | base64 >"$stage/text.body"
    printf '%s\n' "-----BEGIN AUTOUPGRADE BUILD-----"
    printf 'name=%s sum=%s\n' "$_bx_name" "$(tr -d ' \t\r\n' <"$stage/text.body" | cksum | cut -d ' ' -f 1)"
    cat "$stage/text.body"
    printf '%s\n' "-----END AUTOUPGRADE BUILD-----"
}

# center_publish CENTER|all - the signed build in use here to that
# control center (or to every one of centers.conf): it takes it when the
# signature verifies against its own signing key, as --build-take does
center_publish() {
    build_current
    build_text >"$stage/publish.text"

    if [ "$1" = all ]; then
        # shellcheck disable=SC2046
        set -- $(centers_names)
    fi

    _cpb_rc=0

    for _cpb_c in "$@"; do

        if _cpb_out=$(center_ask "$_cpb_c" publish <"$stage/publish.text" 2>&1); then
            echo "$_cpb_c: $(printf '%s\n' "$_cpb_out" | tail -n 1)"
        else
            echo "$_cpb_c: not taken: $(printf '%s\n' "$_cpb_out" | grep -v '^ *$' | tail -n 1)"
            _cpb_rc=1
        fi
    done

    return "$_cpb_rc"
}

# center_hosts_edit CENTER - the hosts file of that control center in
# the editor: fetched, and when it was changed, sent back; the center
# checks it as it checks its own and keeps the file before
center_hosts_edit() {
    _che_f="$stage/hosts.$1"

    if ! center_ask "$1" hosts-get >"$_che_f.reply" 2>"$_che_f.err" </dev/null; then
        c_msg="center $1: $(grep -v '^ *$' "$_che_f.err" | tail -n 1)"
        return 0
    fi

    _che_sum=$(sed -n '1s/^hosts	\([^	]*\)	.*/\1/p' "$_che_f.reply")
    sed 1d "$_che_f.reply" >"$_che_f"
    cp "$_che_f" "$_che_f.before"
    center_edit "$_che_f" ""

    if cmp -s "$_che_f" "$_che_f.before"; then
        c_msg="the hosts file of $1 is as it was"
        return 0
    fi

    if _che_out=$(center_ask "$1" hosts-put "${_che_sum:--}" <"$_che_f" 2>&1); then
        c_msg="center $1: $(printf '%s\n' "$_che_out" | tail -n 1)"
        center_fetch "$1" || true
        c_dirty=1
    else
        cp "$_che_f" "$state_dir/centers/$1.hosts-not-saved" 2>/dev/null || true
        ui_modal "Hosts file of $1: not saved" "$(printf '%s\n' "$_che_out" | grep -v '^ *$' | tail -n 3)" "" \
            "What you wrote is kept in" "$state_dir/centers/$1.hosts-not-saved"
    fi
}

# centers_show - the centers of centers.conf: what each says of itself
# now, and how many hosts it has
centers_show() {
    if [ -z "$(centers_names)" ]; then
        echo "No other control center in $(centers_file): --center-add 'NAME [USER@]ADDRESS [port=N] [via=JUMP] [backup=yes]' names one"
        return 0
    fi

    centers_fetch >/dev/null

    for _csh_n in $(centers_names); do
        center_of "$_csh_n"
        _csh_caps=""

        if [ ! -f "$(centers_dir)/$_csh_n.err" ]; then
            # shellcheck disable=SC2086
            _csh_caps=$($ssh_cmd $ssh_batch $cn_opts caps </dev/null 2>/dev/null | head -n 1) || _csh_caps=""
        fi

        _csh_hosts=$(grep -c '^line ' "$(centers_dir)/$_csh_n.hosts" 2>/dev/null) || _csh_hosts=0

        if [ -f "$(centers_dir)/$_csh_n.err" ]; then
            printf '%-12s %-28s does not answer: %s (%s host(s) as it last said)\n' "$_csh_n" "$cn_dest" "$(head -n 1 "$(centers_dir)/$_csh_n.err")" "$_csh_hosts"
        else
            printf '%-12s %-28s %s host(s)  %s\n' "$_csh_n" "$cn_dest" "$_csh_hosts" "$_csh_caps"
        fi
    done
}

# center_add LINE - NAME ADDRESS and options: a center, new or changed
center_add_line() {
    _cal=$(printf '%s' "$1" | tr -s ' \t\r\n' ' ' | sed 's/^ //; s/ $//')
    _cal_n=${_cal%% *}
    center_name_ok "$_cal_n" || fail "'$_cal_n' is not a name for a center (letters, digits, _ -)"

    case "$_cal" in
    *" "*) ;;
    *) fail "--center-add takes 'NAME [USER@]ADDRESS [port=N] [via=JUMP] [backup=yes]'" ;;
    esac

    if hosts_own | awk -v n="$_cal_n" '$1 == n { f = 1 } END { exit !f }'; then
        fail "$_cal_n is a host of $(hosts_file): a center needs a name no host has"
    fi

    _cal_f=$(centers_file)
    mkdir -p "${_cal_f%/*}"

    {
        if [ -f "$_cal_f" ]; then
            awk -v n="$_cal_n" '{ l = $0; sub(/^[ \t]+/, "", l); split(l, w, /[ \t]+/); if (w[1] != n) print }' "$_cal_f"
        else
            printf '%s\n' "# The other control centers this one reaches, a line each:" \
                "# NAME [USER@]ADDRESS [port=N] [via=JUMP[,JUMP]] [backup=yes]"
        fi

        printf '%s\n' "$_cal"
    } >"$_cal_f.new"

    cp "$_cal_f.new" "$stage/centers.try"

    # Read as it will be: a line that does not hold is not kept
    if ! (DEPLOY_CENTERS="$stage/centers.try" center_of "$_cal_n") >/dev/null; then
        rm -f "$_cal_f.new"
        exit 1
    fi

    mv -f "$_cal_f.new" "$_cal_f"
    echo "center $_cal_n is in $_cal_f"

    if center_fetch "$_cal_n"; then
        echo "it answers: $(grep -c '^line ' "$(centers_dir)/$_cal_n.hosts") host(s), shown here as NAME@$_cal_n"
    else
        echo "it does not answer yet ($(head -n 1 "$(centers_dir)/$_cal_n.err")): there, --center-client-add '$(center_here) RIGHTS KEY' lets this control center in; its key: $(center_key | grep . || echo "what ssh has").pub"
    fi
}

# center_remove NAME - no longer a center here; what it said is forgotten
center_remove() {
    _crm_f=$(centers_file)

    if ! centers_names | grep -qx "$1"; then
        fail "no center $1 in $_crm_f"
    fi

    awk -v n="$1" '{ l = $0; sub(/^[ \t]+/, "", l); split(l, w, /[ \t]+/); if (w[1] != n) print }' "$_crm_f" >"$_crm_f.new"
    mv -f "$_crm_f.new" "$_crm_f"
    rm -f "$(centers_dir)/$1.hosts" "$(centers_dir)/$1.at" "$(centers_dir)/$1.err"
    echo "center $1 is out of $_crm_f; its hosts are no longer shown here (the backups kept of them stay)"
}

# host_resolve ARG - h_name, h_dest, h_port and h_via for a name of the
# hosts file, otherwise ARG itself with -p and --via. A host with alt= or
# alt-via= has more routes (h_alts, the first of them in h_dest2): the alt address (or the
# usual one) through alt-via (or directly)
host_resolve() {
    h_name=$1
    h_dest=$1
    h_port=$port
    h_via=$via
    h_dest2=""
    h_wait=""
    h_wait1=""
    h_alts=""
    h_snap=""
    h_named=0
    _hr_open=0
    _hr_alt=""
    _hr_altvia=""
    _hr_altwait=""
    h_gate_user=""
    h_center=""
    # A host of another control center is reached through the gate of
    # that one, whatever this one has for its own hosts
    access=${access_own:-${access:-root}}
    # In a variable, not a file: hosts are looked up in parallel jobs
    _hr_all=$(hosts_lines)
    _hr_line=$(printf '%s\n' "$_hr_all" | awk -v n="$1" '$1 == n { print; exit }')

    # A name that stands for several hosts here (ha with on=minibomb and
    # with on=dabomb) is none of them, and not an address to try
    if [ -z "$_hr_line" ]; then
        _hr_many=$(printf '%s\n' "$_hr_all" | awk -v n="$1" '$NF == "as=" n { printf "%s%s", s, $1; s = ", " }')

        if [ -n "$_hr_many" ]; then
            fail "$(hosts_file): $1 is several hosts, one for each on=: say which ($_hr_many)"
        fi
    fi

    if [ "$(printf '%s\n' "$_hr_all" | awk -v n="$1" '$1 == n { c++ } END { print c + 0 }')" -gt 1 ]; then
        fail "$(hosts_file): $1 is on more than one line; a name may be there again only with on= another host on each line"
    fi

    if [ -z "$_hr_line" ]; then
        h_dest1=$h_dest
        h_via1=$h_via
        return 0
    fi

    # shellcheck disable=SC2086
    set -- $_hr_line

    case "$1" in
    *@*)
        # NAME@CENTER, as centers_virtual made it
        case " $* " in
        *" center=${1##*@} "*) ;;
        *) fail "$(hosts_file): '$1' is not a valid name (letters, digits, . _ -)" ;;
        esac
        ;;
    *[!A-Za-z0-9._-]*) fail "$(hosts_file): '$1' is not a valid name (letters, digits, . _ -)" ;;
    esac

    if [ $# -lt 2 ]; then
        fail "$(hosts_file): no address for $1"
    fi

    h_dest=$2
    h_port=""
    h_via=""
    h_named=1
    shift 2

    for _hr_opt in "$@"; do

        case "$_hr_opt" in
        port=*)
            h_port=${_hr_opt#port=}

            case "$h_port" in
            '' | *[!0-9]*) fail "$(hosts_file): '$_hr_opt' for $h_name takes a number" ;;
            esac
            ;;
        via=* | alt-via=*)
            # One jump host, or several in the order they are passed
            case "${_hr_opt#*=}" in
            ,* | *, | *,,*) fail "$(hosts_file): '$_hr_opt' for $h_name takes [USER@]JUMP[:PORT], several separated by single commas" ;;
            esac

            case "$_hr_opt" in
            via=*) h_via=${_hr_opt#via=} ;;
            *)
                [ -z "$_hr_altvia" ] || fail "$(hosts_file): $h_name has alt-via= twice for one route: each further route starts with its alt="
                _hr_altvia=${_hr_opt#alt-via=}
                _hr_open=1
                ;;
            esac
            ;;
        wait=* | alt-wait=*)
            # Seconds a route may take to answer before the other is tried
            case "${_hr_opt#*=}" in
            '' | *[!0-9]* | 0) fail "$(hosts_file): '$_hr_opt' for $h_name takes seconds (a number above 0)" ;;
            esac

            case "$_hr_opt" in
            wait=*) h_wait1=${_hr_opt#wait=} ;;
            *)
                [ -z "$_hr_altwait" ] || fail "$(hosts_file): $h_name has alt-wait= twice for one route: each further route starts with its alt="
                _hr_altwait=${_hr_opt#alt-wait=}
                _hr_open=1
                ;;
            esac
            ;;
        alt=*)
            # Another route. One that has its address already is complete:
            # this alt= starts the next one, tried after it
            if [ -n "$_hr_alt" ]; then
                host_alt_add
            fi

            _hr_alt=${_hr_opt#alt=}
            _hr_open=1
            [ -n "$_hr_alt" ] || fail "$(hosts_file): alt= for $h_name takes an address"
            ;;
        as=*)
            # The name in the file of a host on several lines (hosts_scan)
            ;;
        center=*)
            # A host of that control center (centers_virtual)
            h_center=${_hr_opt#center=}
            access=gate
            ;;
        gate-user=*)
            h_gate_user=${_hr_opt#gate-user=}

            case "$h_gate_user" in
            '' | *[!a-z0-9_-]* | [!a-z_]*) fail "$(hosts_file): $1: gate-user= takes a user name" ;;
            esac
            ;;
        snap=*)
            # Where its disks are, for the snapshot before a release upgrade
            h_snap=${_hr_opt#snap=}

            case "$h_snap" in
            *:?*) ;;
            *) fail "$(hosts_file): '$_hr_opt' for $h_name takes NAME:DATASET[,DATASET] (the host with its disks, and the ZFS datasets there)" ;;
            esac

            case "$h_snap" in
            *[!A-Za-z0-9._:/@,+-]*) fail "$(hosts_file): '$_hr_opt' for $h_name has a character a host or dataset name does not take" ;;
            esac
            ;;
        group=*)
            # Where the overview shows the host: a group, or the way to one
            # inside others
            case "/${_hr_opt#group=}/" in
            *//* | *[!A-Za-z0-9._/-]*) fail "$(hosts_file): '$_hr_opt' for $h_name takes a group, or groups inside each other with / between them (letters, digits, . _ -)" ;;
            esac
            ;;
        tags=*)
            # What it is besides its group, for @TAG and F in the overview
            case ",${_hr_opt#tags=}," in
            *,,* | *[!A-Za-z0-9._,-]*) fail "$(hosts_file): '$_hr_opt' for $h_name takes tags with commas between them (letters, digits, . _ -)" ;;
            esac
            ;;
        on=*)
            # Under which host the overview shows it
            case "${_hr_opt#*=}" in
            ?*@"$h_center") [ -n "$h_center" ] || fail "$(hosts_file): '$_hr_opt' for $h_name takes a name (letters, digits, . _ -)" ;;
            '' | *[!A-Za-z0-9._-]*) fail "$(hosts_file): '$_hr_opt' for $h_name takes a name (letters, digits, . _ -)" ;;
            esac
            ;;
        *) fail "$(hosts_file): unknown option '$_hr_opt' for $h_name" ;;
        esac
    done

    h_dest1=$h_dest
    h_via1=$h_via
    h_wait=$h_wait1
    host_alt_add

    if [ -z "$h_alts" ]; then
        return 0
    fi

    # The first of the other routes: a host that has one has more than
    # one way to it
    route_use alt
    h_dest2=$h_dest
    route_use primary
}

# host_alt_add - the route host_resolve has read (alt= with the alt-via=
# and alt-wait= that go with it) to the other routes of the host, h_alts:
# a line each, in the order they are tried: ADDRESS, JUMP HOSTS, SECONDS,
# with - for none
host_alt_add() {
    if [ "$_hr_open" = 0 ]; then
        return 0
    fi

    # Without an address of its own it is the usual one (through alt-via);
    # the address takes the user of the usual one unless it names its own
    _ha_dest=${_hr_alt:-$h_dest}

    case "$_ha_dest" in
    *@*) ;;
    *)
        case "$h_dest" in
        *@*) _ha_dest="${h_dest%@*}@$_ha_dest" ;;
        esac
        ;;
    esac

    h_alts="$h_alts$_ha_dest ${_hr_altvia:--} ${_hr_altwait:--}
"
    _hr_open=0
    _hr_alt=""
    _hr_altvia=""
    _hr_altwait=""
}

# route_names - the routes of the host as --route and the routes cache
# name them, in the order they are tried: primary, alt, alt2, alt3...
route_names() {
    printf '%s' "$h_alts" | awk 'BEGIN { printf "primary" } { printf " alt%s", (NR == 1 ? "" : NR) } END { print "" }'
}

# hosts_tidy FILE - the hosts file in columns: a host under the one its
# on= names right after it, a blank line around a host with others under
# it, the way there (port= via= alt= alt-via=) before where it is shown
# (group= on=). Comment lines go along with the host below them, a comment
# after a host stays on its line. Prints the tidy file
hosts_tidy() {
    awk '
        function rtrim(s) {
            sub(/[ \t]+$/, "", s)
            return s
        }
        function pad(s, w) {
            return (w > length(s) ? sprintf("%-" w "s", s) : s " ")
        }
        function line(i,   l) {
            l = pad(name[i], nw) pad(addr[i], aw)
            if (place[i] != "")
                l = l (cw > 0 ? pad(conn[i], cw) : "") place[i]
            else
                l = l conn[i]
            l = rtrim(l)
            if (rem[i] != "")
                l = l "  " rem[i]
            return l
        }
        function emit(i,   j) {
            if (done[i])
                return
            done[i] = 1
            if (pre[i] != "")
                printf "%s", pre[i]
            print line(i)
            for (j = 1; j <= n; j++)
                if (par[j] == name[i])
                    emit(j)
        }
        {
            raw = $0
            if (raw ~ /^[ \t]*$/) {
                if (cbuf != "")
                    cbuf = cbuf "\n"
                next
            }
            if (raw ~ /^[ \t]*#/) {
                cbuf = cbuf rtrim(raw) "\n"
                next
            }
            n++
            pre[n] = cbuf
            cbuf = ""
            body = raw
            rem[n] = ""
            if ((k = index(body, "#")) > 0) {
                rem[n] = rtrim(substr(body, k))
                body = substr(body, 1, k - 1)
            }
            nt = split(body, t, " ")
            name[n] = t[1]
            addr[n] = t[2]
            cn = ""
            pl = ""
            # The way there first, in a fixed order, then where it is shown
            # More than one other route (alt= again): their words stay in
            # the order of the line, each alt= with what follows it
            alts = 0
            for (i = 3; i <= nt; i++)
                if (index(t[i], "alt=") == 1)
                    alts++
            for (o = 1; o <= 10; o++) {
                key = (o == 1 ? "port=" : o == 2 ? "wait=" : o == 3 ? "via=" : o == 4 ? "alt=" : o == 5 ? "alt-via=" : o == 6 ? "alt-wait=" : o == 7 ? "group=" : o == 8 ? "on=" : o == 9 ? "tags=" : "snap=")
                if (alts > 1 && (o == 5 || o == 6))
                    continue
                for (i = 3; i <= nt; i++)
                    if (index(t[i], key) == 1 || (alts > 1 && o == 4 && t[i] ~ /^alt-(via|wait)=/)) {
                        if (o <= 6)
                            cn = cn (cn == "" ? "" : " ") t[i]
                        else
                            pl = pl (pl == "" ? "" : " ") t[i]
                    }
            }
            # Anything else stays, at the end of the way there
            for (i = 3; i <= nt; i++)
                if (t[i] !~ /^(port|wait|via|alt|alt-via|alt-wait|group|on|tags|snap)=/)
                    cn = cn (cn == "" ? "" : " ") t[i]
            conn[n] = cn
            place[n] = pl
            on = ""
            if (match(pl, /(^| )on=[^ ]+/)) {
                on = substr(pl, RSTART, RLENGTH)
                sub(/^ /, "", on)
                on = substr(on, 4)
            }
            par[n] = on
            idx[t[1]] = n
        }
        END {
            # A parent that is no host here, or a loop: at the top
            for (i = 1; i <= n; i++)
                if (par[i] == "-" || !(par[i] in idx) || par[i] == name[i])
                    par[i] = ""
            for (i = 1; i <= n; i++) {
                p = par[i]
                for (k = 0; k <= n && p != ""; k++) {
                    if (p == name[i]) {
                        par[i] = ""
                        break
                    }
                    p = par[idx[p]]
                }
            }
            for (i = 1; i <= n; i++) {
                if (length(name[i]) + 2 > nw)
                    nw = length(name[i]) + 2
                if (length(addr[i]) + 2 > aw)
                    aw = length(addr[i]) + 2
                if (place[i] != "" && length(conn[i]) > 0 && length(conn[i]) + 2 > cw)
                    cw = length(conn[i]) + 2
                for (j = 1; j <= n; j++)
                    if (par[j] == name[i])
                        kids[i]++
            }
            prev = 0
            for (i = 1; i <= n; i++) {
                if (par[i] != "")
                    continue
                if (prev && (kids[i] || kids[prev] || pre[i] != ""))
                    print ""
                sub(/^\n+/, "", pre[i])
                emit(i)
                prev = i
            }
            if (cbuf != "") {
                sub(/^\n+/, "", cbuf)
                sub(/\n+$/, "\n", cbuf)
                if (n > 0)
                    print ""
                printf "%s", cbuf
            }
        }
    ' "$1"
}

# hosts_norm FILE - the hosts of FILE, each line its words sorted, for
# telling that a tidy one says the same
hosts_norm() {
    sed 's/#.*//; /^[[:space:]]*$/d' "$1" | awk '
        {
            for (i = 1; i <= NF; i++)
                w[i] = $i
            for (i = 2; i <= NF; i++)
                for (j = i; j > 1 && w[j - 1] > w[j]; j--) {
                    t = w[j]
                    w[j] = w[j - 1]
                    w[j - 1] = t
                }
            l = ""
            for (i = 1; i <= NF; i++)
                l = l " " w[i]
            print l
        }' | sort
}

# hosts_tidy_file - the hosts file tidied in place when it says the same
# after; the one before as hosts.conf.bak. Says what it did
hosts_tidy_file() {
    _ht_file=$(hosts_file)

    if [ ! -f "$_ht_file" ]; then
        return 0
    fi

    hosts_tidy "$_ht_file" >"$stage/hosts.tidy"

    if [ "$(hosts_norm "$_ht_file")" != "$(hosts_norm "$stage/hosts.tidy")" ]; then
        echo "the hosts file was left as it is: tidy, it would say something else" >&2
        return 1
    fi

    if cmp -s "$_ht_file" "$stage/hosts.tidy"; then
        return 0
    fi

    cp "$_ht_file" "$_ht_file.bak"
    cat "$stage/hosts.tidy" >"$_ht_file"
    echo "hosts file tidied ($_ht_file.bak is the one before)"
}

# hosts_sum - the checksum of the hosts file as it is (0: there is none)
hosts_sum() {
    if [ -f "$(hosts_file)" ]; then
        cksum <"$(hosts_file)" | cut -d ' ' -f 1
    else
        echo 0
    fi
}

# hosts_check FILE - whether FILE would do as the hosts file; says the
# first thing that is wrong with it otherwise, and fails
hosts_check() {
    if _hc_out=$(
        (
            DEPLOY_HOSTS=$1
            _hc_bad=$(sed 's/#.*//' "$1" | awk '
                NF == 1 { print "line " NR ": " $1 " has no address"; exit }
                NF > 1 && $1 ~ /[^A-Za-z0-9._-]/ { print "line " NR ": the name " $1 " has a character no name has (letters, digits, . _ -)"; exit }
                NF > 1 && $2 ~ /=/ { print "line " NR ": " $1 " has no address before its options"; exit }
                NF > 1 && $2 ~ /[^A-Za-z0-9._@:\[\]-]/ { print "line " NR ": the address of " $1 " has a character no address has"; exit }')

            if [ -n "$_hc_bad" ]; then
                fail "$_hc_bad"
            fi

            _hc_twice=$(hosts_twice | head -n 1)

            if [ -n "$_hc_twice" ]; then
                fail "${_hc_twice%%	*} is there ${_hc_twice##*	} times: each needs its own on=, or another name"
            fi

            for _hc_n in $(hosts_own | awk '{ print $1 }'); do
                host_resolve "$_hc_n"
            done
        ) 2>&1 >/dev/null
    ); then
        return 0
    fi

    printf '%s\n' "$_hc_out" | tail -n 1 | sed "s|^[a-z.-]*: ||; s|$1|the hosts file|g" >&2
    return 1
}

# hosts_store FILE WHAT - FILE in the place of the hosts file, in columns
# when that says the same; the one before is kept next to it
hosts_store() {
    if ! _hs_why=$(hosts_check "$1" 2>&1); then
        fail "$2: not saved: $_hs_why"
    fi

    _hs_file=$(hosts_file)
    hosts_tidy "$1" >"$stage/hosts.tidied"

    if [ "$(hosts_norm "$1")" != "$(hosts_norm "$stage/hosts.tidied")" ]; then
        cp "$1" "$stage/hosts.tidied"
    fi

    mkdir -p "${_hs_file%/*}"

    if [ -f "$_hs_file" ]; then
        cp "$_hs_file" "$_hs_file.bak"
    fi

    backup_dirs | cut -f 1,2 >"$stage/hs.where"
    cat "$stage/hosts.tidied" >"$_hs_file"
    # A host now on another one: its backups along
    backup_where_move "$stage/hs.where" key
}

# hosts_put SUM|- - --hosts-put: the hosts file from standard input
hosts_put() {
    tr -d '\r' >"$stage/hosts.put"

    if [ "$1" != - ] && [ "$(hosts_sum)" != "$1" ]; then
        fail "--hosts-put: not saved: the hosts file was changed by someone else meanwhile: load it again"
    fi

    # A last line without its end still counts
    if [ -n "$(tail -c 1 "$stage/hosts.put")" ]; then
        echo >>"$stage/hosts.put"
    fi

    hosts_store "$stage/hosts.put" "--hosts-put"
    echo "saved $(hosts_file): $(hosts_own | wc -l | tr -d ' ') host(s); the file before is $(hosts_file).bak"
}

# host_put NAME - --host-put: the address and options of one host from
# standard input, in the place of the ones on its line
host_put() {
    _hp_line=$(tr -d '\r' | sed -n '1p')
    _hp_at=$(hosts_scan keys | awk -F '\t' -v n="$1" '$2 == n { print $1; exit }')
    [ -n "$_hp_at" ] || fail "--host-put: $1 is not in $(hosts_file)"

    case "$_hp_line" in
    *"#"*) fail "--host-put: not saved: no # in the line of a host" ;;
    esac

    # shellcheck disable=SC2086
    set -- "$1" $_hp_line
    [ $# -ge 2 ] || fail "--host-put: not saved: $1 needs its address"
    shift
    awk -v at="$_hp_at" -v rest="$*" '
        FNR == at {
            note = ""

            if (match($0, /[ \t]*#.*/))
                note = substr($0, RSTART)

            print $1 " " rest note
            next
        }
        { print }' "$(hosts_file)" >"$stage/hosts.put"
    hosts_store "$stage/hosts.put" "--host-put"
    echo "saved the line of ${hosts_arg} in $(hosts_file); the file before is $(hosts_file).bak"
}

# hosts_dups - hosts of the hosts file that share their address (without
# the user), port and jump host: NAME, the others, the address a line
hosts_dups() {
    hosts_own | awk '
        {
            a = $2
            sub(/^.*@/, "", a)
            a = tolower(a)
            port = ""
            via = ""
            for (i = 3; i <= NF; i++)
                if ($i ~ /^port=/)
                    port = substr($i, 6)
                else if ($i ~ /^via=/)
                    via = substr($i, 5)
            k = a "|" port "|" via
            names[k] = names[k] (names[k] == "" ? "" : " ") $1
            n++
            name[n] = $1
            key[n] = k
            addr[n] = a
        }
        END {
            for (i = 1; i <= n; i++) {
                c = split(names[key[i]], m, " ")
                if (c < 2)
                    continue
                o = ""
                for (j = 1; j <= c; j++)
                    if (m[j] != name[i])
                        o = o (o == "" ? "" : ", ") m[j]
                print name[i] "\t" o "\t" addr[i]
            }
        }'
}

# hosts_tree NAME... - the hosts as a tree for the overview, one row each:
# kind (group, host or guest), depth, key, name, the keys of the rows above
# it (space separated) and the number of rows right under it. A host goes
# under the host on= names, or else under the dom0 that reported a guest
# it is: the host named GUEST-DOM0, else the one named as the guest, else
# one with the guest's name as its address's first label (never a host
# that says on= another dom0, or that another dom0 took; of several with
# that address the one that says on= this dom0). on=- keeps it at the top. Hosts at the top
# with group= are shown in that group; group=a/b is the group b inside a,
# a row of its own with the key group:a/b (the rows of a group: every host
# in it, however deep). A dom0's guests that are not hosts
# here are "guest" rows under it. A guest that uses a driver domain of its
# dom0 (a disk or a network device served by another guest, as the dom0
# reports them) goes under that one, under the deepest when it uses
# several: dom0, nvmehost, zfshost, netdriver, guest. A host row has a
# seventh field when the host is such a guest: HOST:GUEST, the host that
# reported it and its name there. The ninth field is the same for a guest
# that its host says does not run
hosts_tree() {
    printf '%s\n' "$@" >"$stage/tree.names"
    hosts_lines >"$stage/tree.hosts"
    : >"$stage/tree.cache"

    if status_used && [ -f "$(status_file)" ]; then
        cp "$(status_file)" "$stage/tree.cache"
    fi

    : >"$stage/tree.ignored"

    if [ -f "$(ignored_file)" ]; then
        cp "$(ignored_file)" "$stage/tree.ignored"
    fi

    awk -F '\t' -v OFS='\t' -v nf="$stage/tree.names" -v hf="$stage/tree.hosts" -v cf="$stage/tree.cache" \
        -v igf="$stage/tree.ignored" -v showig="$tree_ignored" '
        function short(a) {
            sub(/^.*@/, "", a)
            if (a ~ /^[0-9.]+$/ || a ~ /:/)
                return tolower(a)
            sub(/\..*/, "", a)
            return tolower(a)
        }
        # mine(h, d) - may the host h be a guest of d: not one that says
        # on= another host with guests, or that such a host has taken
        function mine(h, d) {
            if ((h in on) && on[h] != d && on[h] != "-" && (on[h] in domus))
                return 0
            return !((h in hd) && hd[h] != d)
        }
        # pick(d, g) - the host that is the guest g of d: the one named
        # for both (ha-minibomb), one named as the guest, then one with
        # that address, of several the one that says on= d
        function pick(d, g,   i, c, first, s, dn) {
            # The hosts of a center among themselves, ours among ours
            s = (d in cen) ? cen[d] : ""
            dn = (s == "") ? d : substr(d, 1, length(d) - length(s))
            c = tolower(g "-" dn s)
            if ((c in byname) && mine(byname[c], d))
                return byname[c]
            c = tolower(g s)
            if ((c in byname) && mine(byname[c], d))
                return byname[c]
            first = ""
            for (i = 1; i <= nba[g]; i++) {
                c = ba[g, i]
                if (((c in cen) ? cen[c] : "") != s)
                    continue
                if (!mine(c, d))
                    continue
                if ((c in on) && on[c] == d)
                    return c
                if (first == "")
                    first = c
            }
            return first
        }
        # gemit(g, depth, path) - the group g, a or a/b, with the hosts and
        # the groups in it, in the order of the hosts file
        function gemit(g, depth, path,   j, h, c, p, pre, label) {
            if (g in shown)
                return
            shown[g] = 1
            pre = g "/"
            label = g
            sub(/^.*\//, "", label)
            c = 0
            for (j = 1; j <= n; j++) {
                h = name[j]
                if (!(h in parent) && (h in grp) && index(grp[h] "/", pre) == 1)
                    c++
            }
            print "group", depth, "group:" g, label, path, c
            p = (path == "" ? "" : path " ") "group:" g
            for (j = 1; j <= n; j++) {
                h = name[j]
                if ((h in parent) || !(h in grp))
                    continue
                if (grp[h] == g)
                    emit(h, depth + 1, p)
                else if (index(grp[h], pre) == 1) {
                    label = substr(grp[h], length(pre) + 1)
                    sub(/\/.*/, "", label)
                    gemit(pre label, depth + 1, p)
                }
            }
        }
        function emit(id, depth, path,   j, p) {
            if (id in isguest)
                print "guest", depth, id, gdisp[id], path, nk[id] + 0, (id in ign ? "ignored" : "")
            else
                print "host", depth, id, id, path, nk[id] + 0, (id in hg ? hg[id] : ""), (id in written ? written[id] : ""), (id in ho ? ho[id] : "")
            p = (path == "" ? id : path " " id)
            for (j = 1; j <= nk[id]; j++)
                emit(kid[id, j], depth + 1, p)
        }
        FILENAME == igf {
            ign[$0] = 1
            next
        }
        FILENAME == nf {
            if ($1 != "" && !($1 in idx)) {
                name[++n] = $1
                idx[$1] = n
            }
            next
        }
        FILENAME == hf {
            nw = split($0, w, " ")
            addr[w[1]] = w[2]
            for (i = 3; i <= nw; i++) {
                if (w[i] ~ /^on=/)
                    on[w[1]] = substr(w[i], 4)
                else if (w[i] ~ /^group=/)
                    grp[w[1]] = substr(w[i], 7)
                else if (w[i] ~ /^as=/)
                    written[w[1]] = substr(w[i], 4)
                else if (w[i] ~ /^center=/)
                    cen[w[1]] = "@" substr(w[i], 8)
            }
            next
        }
        FILENAME == cf {
            if (match($7, /domus=[^ ]*/)) {
                d = substr($7, RSTART + 6, RLENGTH - 6)
                if (d != "-" && d != "")
                    domus[$1] = d
            }
            if (match($7, / offs=[^ ]*/)) {
                d = substr($7, RSTART + 6, RLENGTH - 6)
                gsub(/!/, "", d)
                if (d != "-" && d != "")
                    offs[$1] = d
            }
            if (match($7, /deps=[^ ]*/)) {
                d = substr($7, RSTART + 5, RLENGTH - 5)
                if (d != "-" && d != "")
                    deps[$1] = d
            }
            next
        }
        END {
            for (i = 1; i <= n; i++)
                byname[tolower(name[i])] = name[i]
            for (i = 1; i <= n; i++) {
                h = name[i]
                if (h in addr)
                    ba[short(addr[h]), ++nba[short(addr[h])]] = h
            }

            # The guests each dom0 reported: a host of that name, or a row
            # of its own. node[] is the row of a guest, by dom0 and name
            for (i = 1; i <= n; i++) {
                d = name[i]
                if (!(d in domus))
                    continue
                ngu = split(domus[d], gu, ",")
                for (j = 1; j <= ngu; j++) {
                    g = tolower(gu[j])
                    # ha on minibomb is the host ha-minibomb, though a
                    # host ha or with the address ha.lan is elsewhere
                    h = pick(d, g)
                    if (h == d)
                        continue
                    if (h != "") {
                        node[d, g] = h
                        if (!(h in hd)) {
                            hd[h] = d
                            hg[h] = d ":" gu[j]
                        }
                        continue
                    }
                    id = "guest:" d ":" gu[j]
                    # One that is ignored is left out, or marked
                    if ((id in ign) && showig != 1)
                        continue
                    node[d, g] = id
                    isguest[id] = 1
                    gdisp[id] = gu[j]
                    gd[id] = d
                    gid[++ngid] = id
                }

                # The driver domains each guest uses, and how deep each of
                # them is itself (nvmehost 0, zfshost 1, netdriver 2)
                nde = split(deps[d], de, ",")
                for (j = 1; j <= nde; j++) {
                    e = index(de[j], ":")
                    if (e == 0)
                        continue
                    g = tolower(substr(de[j], 1, e - 1))
                    uses[d, g] = tolower(substr(de[j], e + 1))
                    gsub(/~/, "", uses[d, g])
                }
                for (k = 0; k < ngu; k++)
                    for (j = 1; j <= ngu; j++) {
                        g = tolower(gu[j])
                        nu = split(uses[d, g], u, "+")
                        for (m = 1; m <= nu; m++)
                            if (((d, u[m]) in node) && u[m] != g && deep[d, u[m]] + 1 > deep[d, g] && deep[d, u[m]] < ngu)
                                deep[d, g] = deep[d, u[m]] + 1
                    }
                for (j = 1; j <= ngu; j++) {
                    g = tolower(gu[j])
                    if (!((d, g) in node))
                        continue
                    best = ""
                    nu = split(uses[d, g], u, "+")
                    for (m = 1; m <= nu; m++)
                        if (((d, u[m]) in node) && u[m] != g && (best == "" || deep[d, u[m]] > deep[d, best]))
                            best = u[m]
                    up = (best == "" ? d : node[d, best])
                    if (node[d, g] in isguest)
                        parent[node[d, g]] = up
                    else if (hd[node[d, g]] == d && !(node[d, g] in dpar))
                        dpar[node[d, g]] = up
                }
            }

            # The guests that do not run, once it is known where the others
            # do: a configuration can be left on a host a guest moved from.
            # Of several hosts that have one, the one its line names
            for (i = 1; i <= n; i++) {
                d = name[i]
                if (!(d in offs))
                    continue
                ngu = split(offs[d], gu, ",")
                for (j = 1; j <= ngu; j++) {
                    g = tolower(gu[j])
                    h = pick(d, g)
                    if (h == "" || h == d || (h in hd) || (h in ho))
                        continue
                    if ((h in on) && on[h] != d && on[h] != "-" && (on[h] in idx))
                        continue
                    ho[h] = d ":" gu[j]
                    if (!(h in dpar))
                        dpar[h] = d
                }
            }

            # on= says where a host goes; under the dom0 it names, the
            # driver domain it uses there is still closer. on=- is the top
            for (i = 1; i <= n; i++) {
                h = name[i]
                if (h in on) {
                    if (on[h] != "-" && (on[h] in idx) && on[h] != h)
                        parent[h] = ((h in dpar) && hd[h] == on[h] ? dpar[h] : on[h])
                } else if (h in dpar)
                    parent[h] = dpar[h]
            }

            # A loop (of on= options, or of guests that use each other):
            # the host that closes it goes to the top, a guest row back
            # under its dom0
            for (i = 1; i <= n + ngid; i++) {
                h = (i <= n ? name[i] : gid[i - n])
                p = h
                for (k = 0; k <= n + ngid && (p in parent); k++) {
                    p = parent[p]
                    if (p == h) {
                        if (h in isguest)
                            parent[h] = gd[h]
                        else
                            delete parent[h]
                        break
                    }
                }
            }

            # The hosts under a row first, then the guests that are none
            for (i = 1; i <= n; i++) {
                h = name[i]
                if (h in parent)
                    kid[parent[h], ++nk[parent[h]]] = h
            }

            for (i = 1; i <= ngid; i++)
                kid[parent[gid[i]], ++nk[parent[gid[i]]]] = gid[i]

            for (i = 1; i <= n; i++) {
                h = name[i]
                if (h in parent)
                    continue
                if (!(h in grp)) {
                    emit(h, 0, "")
                    continue
                }
                g = grp[h]
                sub(/\/.*/, "", g)
                gemit(g, 0, "")
            }
        }' "$stage/tree.ignored" "$stage/tree.names" "$stage/tree.hosts" "$stage/tree.cache"
}

# route_use primary|alt|altN - take that route for h_dest, h_via and
# h_wait (alt is the first of the other routes, alt2 the second...). A
# route the host does not have is its usual one
route_use() {
    h_dest=$h_dest1
    h_via=$h_via1
    h_wait=$h_wait1

    case "$1" in
    alt) _ru_n=1 ;;
    alt[1-9] | alt[1-9][0-9]) _ru_n=${1#alt} ;;
    *) return 0 ;;
    esac

    _ru_line=$(printf '%s' "$h_alts" | sed -n "${_ru_n}p")

    if [ -z "$_ru_line" ]; then
        return 0
    fi

    # shellcheck disable=SC2086
    set -- $_ru_line
    h_dest=$1
    h_via=$2
    h_wait=$3

    if [ "$h_via" = - ]; then
        h_via=""
    fi

    if [ "$h_wait" = - ]; then
        h_wait=""
    fi
}

# route_text - the route in use, for messages: with the user it is taken
# as, which through the gate is not the one of the hosts file
route_text() {
    printf '%s%s' "$(label_dest "$h_dest")" "${h_via:+ via $h_via}"
}

# The routes cache: the route that worked last for each host with two,
# tried first next time. routes.cache in the state directory, DEPLOY_ROUTES
# moves it
routes_file() {
    printf '%s' "${DEPLOY_ROUTES:-$state_dir/routes.cache}"
}

# route_last - the route that worked last for h_name (primary when unknown)
route_last() {
    _rl=""

    if status_used && [ -f "$(routes_file)" ]; then
        _rl=$(awk -F '\t' -v n="$h_name" '$1 == n { r = $2 } END { print r }' "$(routes_file)")
    fi

    printf '%s' "${_rl:-primary}"
}

# routes_merge - the routes chosen in this run into the routes cache
routes_merge() {
    if ! status_used || [ ! -d "$stage/routes" ]; then
        return 0
    fi

    cat "$stage"/routes/* >"$stage/routes.new" 2>/dev/null || true

    if [ ! -s "$stage/routes.new" ]; then
        return 0
    fi

    _rm_file=$(routes_file)
    mkdir -p "$(dirname "$_rm_file")"
    touch "$_rm_file"
    awk -F '\t' -v old="$_rm_file" '
        FILENAME == old { if (!($1 in r)) name[++n] = $1; r[$1] = $0; next }
        { if (!($1 in r)) name[++n] = $1; r[$1] = $0 }
        END { for (i = 1; i <= n; i++) print r[name[i]] }' "$_rm_file" "$stage/routes.new" >"$_rm_file.tmp"
    mv "$_rm_file.tmp" "$_rm_file"
}

# route_probe - true when ssh gets an answer from the host on the route set
# up in h_opts and h_target: logged in, or refused a login or a host key,
# which takes an answer too. Never asks, gives up after a few seconds: 5
# to connect, or what wait= (alt-wait= for the other route) says, and 7
# more to answer
route_probe() {
    _rp_err="$stage/probe-$(printf '%s' "$h_name" | tr -c 'A-Za-z0-9._-' '_').err"
    _rp_t=""
    _rp_s=$((${h_wait:-5} + 7))

    if command -v timeout >/dev/null 2>&1; then
        _rp_t="timeout $_rp_s"
    fi

    # shellcheck disable=SC2086
    if $_rp_t $ssh_cmd -o BatchMode=yes -o ConnectTimeout=${h_wait:-5} $h_opts "$h_target" "${h_probe:-true}" \
        </dev/null >/dev/null 2>"$_rp_err"; then
        return 0
    else
        _rp_rc=$?
    fi

    grep -qi 'permission denied\|host key verification failed\|host key for .* has changed' "$_rp_err"
}

# route_probe_why - why the last probe got no answer, in ssh's words, or
# whether the time was up (timeout ends with 124, that of an old busybox
# with 143) or ssh ended without a word
route_probe_why() {
    _rw=$(tr -d '\r' <"$_rp_err" 2>/dev/null | grep -v '^ *$' | grep -v '^Warning: Permanently added' | tail -n 1)

    if [ -n "$_rw" ]; then
        printf '%s' "$_rw"
        return 0
    fi

    case "${_rp_rc:-124}" in
    124 | 143) printf 'no answer within %s s' "$((${h_wait:-5} + 7))" ;;
    *) printf 'ssh ended with %s and said nothing' "$_rp_rc" ;;
    esac
}

# host_label - the host as shown in the output: the name, and where it is
# reached when that is not the name itself
host_label() {
    _hl_d1=$(label_dest "$h_dest1")
    _hl_d=$(label_dest "$h_dest")

    if [ -n "$h_dest2" ]; then
        printf '%s (%s%s' "$h_name" "$_hl_d1" "${h_via1:+ via $h_via1}"

        while read -r _hl_a _hl_v _hl_w; do
            [ -n "$_hl_a" ] || continue

            if [ "$_hl_v" = - ]; then
                _hl_v=""
            fi

            printf ', or %s%s' "$(label_dest "$_hl_a")" "${_hl_v:+ via $_hl_v}"
        done <<ALTS
$h_alts
ALTS

        printf ')'
    elif [ "$_hl_d" = "$h_name" ] && [ -z "$h_via" ]; then
        printf '%s' "$h_name"
    elif [ "$_hl_d" = "$h_name" ]; then
        printf '%s via %s' "$h_name" "$h_via"
    else
        printf '%s (%s%s)' "$h_name" "$_hl_d" "${h_via:+ via $h_via}"
    fi
}

# label_dest DEST - DEST as the host is reached: through the gate, as its
# restricted user instead of the user of the hosts file
label_dest() {
    if [ -n "$1" ] && [ "${access:-root}" = gate ]; then
        printf '%s@%s' "${h_gate_user:-$(gate_user_default)}" "${1#*@}"
    else
        printf '%s' "$1"
    fi
}

# host_title - the host and the route in use, for titles: "NAME (ADDRESS
# via JUMP)" for a host of the hosts file, "ADDRESS via JUMP" otherwise
host_title() {
    if [ "$h_dest" != "$h_name" ]; then
        printf '%s (%s)' "$h_name" "$(route_text)"
    else
        route_text
    fi
}

# host_connect - h_opts and h_target for ssh. A host with several routes
# takes the first that answers: the one that worked last, then the others
# in the order of its line (--route picks one); within a run the choice
# is kept
host_connect() {
    if [ -z "$h_dest2" ]; then
        route_connect
        return
    fi

    _hc_mem="$stage/routes/$(printf '%s' "$h_name" | tr -c 'A-Za-z0-9._-' '_')"

    if [ -f "$_hc_mem" ]; then
        route_use "$(cut -f 2 "$_hc_mem")"
        route_connect
        return
    fi

    _hc_all=$(route_names)

    case "$route_mode" in
    auto)
        # The one that worked last first, when the host still has it
        _hc_last=$(route_last)
        _hc_first=""

        for _hc_r in $_hc_all; do

            if [ "$_hc_r" = "$_hc_last" ]; then
                _hc_first=$_hc_r
            fi
        done

        _hc_order=$_hc_first

        for _hc_r in $_hc_all; do

            if [ "$_hc_r" != "$_hc_first" ]; then
                _hc_order="$_hc_order${_hc_order:+ }$_hc_r"
            fi
        done
        ;;
    *)
        # Said and given up, not a fail: this runs in the job of a host
        case " $_hc_all " in
        *" $route_mode "*) _hc_order=$route_mode ;;
        *)
            echo "$h_name has no route $route_mode (its routes: $_hc_all)" >&2
            return 1
            ;;
        esac
        ;;
    esac

    for _hc_r in $_hc_order; do
        route_use "$_hc_r"

        # One route only (--route): nothing to choose, nothing to probe
        if [ "$_hc_order" = "$_hc_r" ]; then
            route_connect || return 1
            break
        fi

        _hc_err="$stage/route-$(printf '%s' "$h_name" | tr -c 'A-Za-z0-9._-' '_').err"

        if ! route_connect 2>"$_hc_err"; then
            # The forward to the jump host failed: its words
            _hc_why=$(tr -d '\r' <"$_hc_err" | grep -v '^ *$' | grep -v '^deploy.sh:' | tail -n 1)
            echo "route: $(route_text) does not answer (${_hc_why:-the tunnel could not be opened})"
        elif route_probe; then
            break
        else
            _hc_why=$(route_probe_why)

            # Through a jump host: ask it plainly whether it may and can
            # forward, the tunnel itself only says the connection was reset
            if [ -n "$h_via" ]; then
                _hc_why=$(tunnel_why || printf '%s' "$_hc_why")
            fi

            echo "route: $(route_text) does not answer ($_hc_why)"
            tunnel_report
        fi

        tunnel_close "$h_name"
        _hc_r=""
    done

    if [ -z "$_hc_r" ]; then
        return 1
    fi

    if [ "$_hc_r" != primary ]; then
        echo "route: the alternative, $(route_text)"
    fi

    mkdir -p "$stage/routes"
    printf '%s\t%s\n' "$h_name" "$_hc_r" >"$_hc_mem"
}

# route_connect - h_opts and h_target for the route in h_dest and h_via.
# With a jump host a local port forward (-L) is opened first and ssh goes
# through it. The host key is kept under the name when the address can
# vary (a jump host or two routes), so hosts with the same address behind
# different jump hosts do not clash in known_hosts
route_connect() {
    h_opts=$ssh_extra
    h_target=$h_dest
    h_probe=true

    # A host of another control center: ssh goes to that center, and what
    # is asked of the host follows "to NAME" (ssh puts the words together)
    if [ -n "$h_center" ]; then

        if ! center_of "$h_center"; then
            echo "$h_name: $(centers_file) has no center $h_center" >&2
            return 1
        fi

        h_opts="$ssh_extra $cn_opts"
        h_target="to ${h_name%@*}"
        h_probe=caps
        return 0
    fi

    # Through the gate: as the restricted user, with this control
    # center's key and no other; "caps" is what it answers a probe with
    if [ "$access" = gate ]; then
        h_target="${h_gate_user:-$(gate_user_default)}@${h_dest#*@}"
        h_opts="$h_opts -i $(gate_key) -o IdentitiesOnly=yes"
        h_probe=caps
    fi

    if [ -n "$h_port" ]; then
        h_opts="$h_opts -p $h_port"
    fi

    if [ -z "$h_via" ] && [ -n "$h_dest2" ]; then
        h_opts="$h_opts -o HostKeyAlias=$h_name"
    fi

    if [ -z "$h_via" ]; then
        return 0
    fi

    if ! tunnel_open; then
        return 1
    fi

    case "$h_dest" in
    *@*) h_target="${h_dest%@*}@127.0.0.1" ;;
    *) h_target=127.0.0.1 ;;
    esac

    h_opts="$ssh_extra -p $tunnel_port -o HostKeyAlias=$(host_key_alias)"

    # Through the gate also behind a jump host, which lets this control
    # center's key forward to the host and nothing else (gate_opens)
    if [ "$access" = gate ]; then
        h_target="${h_gate_user:-$(gate_user_default)}@127.0.0.1"
        h_opts="$h_opts -i $(gate_key) -o IdentitiesOnly=yes"
    fi
}

# gate_hop ADDRESS - a jump host as the gate reaches it: its restricted
# user and the name its host key is kept under (- for its address), when
# the address is one of a host of the hosts file; the usual restricted
# user and - when it is not (a router: --jump-setup makes that user there)
gate_hop() {
    hosts_own | awk -v a="$1" -v du="$(gate_user_default)" '
        function addr(s) {
            sub(/^.*@/, "", s)
            return s
        }
        {
            u = du
            alt = 0
            two = 0

            for (i = 3; i <= NF; i++) {
                if ($i ~ /^gate-user=/)
                    u = substr($i, 11)
                else if ($i ~ /^alt=/) {
                    if (addr(substr($i, 5)) == a)
                        alt = 1
                    two = 1
                } else if ($i ~ /^alt-via=/)
                    two = 1
            }

            if (addr($2) == a || alt) {
                print u, (two ? $1 : "-")
                found = 1
                exit
            }
        }
        END {
            if (!found)
                print du, "-"
        }'
}

# host_at ADDRESS - the name of the host of the hosts file that has this
# address (its own, or alt=); nothing when none has
host_at() {
    hosts_own | awk -v a="$1" '
        function addr(s) {
            sub(/^.*@/, "", s)
            return s
        }
        {
            hit = (addr($2) == a)

            for (i = 3; i <= NF; i++)
                if ($i ~ /^alt=/ && addr(substr($i, 5)) == a)
                    hit = 1

            if (hit) {
                print $1
                exit
            }
        }'
}

# jumps_outside - the jump hosts of the hosts file that are no hosts of
# it (routers), as via= and alt-via= name them, a line each
jumps_outside() {
    # shellcheck disable=SC2046
    _jo_r=$(routers_among $(hosts_own | awk '{ print $1 }') | tr '\n' ' ')
    hosts_own | awk -v routers=" $_jo_r" '
        function addr(s) {
            sub(/^.*@/, "", s)
            return s
        }
        {
            # A router has no gate that forwards: it counts as outside
            if (!index(routers, " " $1 " "))
                mine[addr($2)] = 1

            for (i = 3; i <= NF; i++) {
                if ($i ~ /^alt=/)
                    mine[addr(substr($i, 5))] = 1
                else if ($i ~ /^via=/)
                    hops[++n] = substr($i, 5)
                else if ($i ~ /^alt-via=/)
                    hops[++n] = substr($i, 9)
            }
        }
        END {
            for (j = 1; j <= n; j++) {
                c = split(hops[j], h, ",")

                for (k = 1; k <= c; k++) {
                    a = addr(h[k])
                    sub(/:[0-9]+$/, "", a)

                    if (!(a in mine) && !(a in seen)) {
                        seen[a] = 1
                        print h[k]
                    }
                }
            }
        }'
}

# jump_setup setup|remove [DEST...] - --jump-setup, --jump-remove: the
# user of the gate on jump hosts that are no hosts of the hosts file,
# with the keys a deploy with --gate lets in and what the hosts file has
# behind each (tools/jump-setup.sh, run there as the user via= names)
jump_setup() {
    _js_mode=$1
    shift

    if [ $# = 0 ]; then
        # shellcheck disable=SC2046
        set -- $(jumps_outside)
    fi

    [ $# -gt 0 ] || fail "no jump host in $(hosts_file) that is not a host of it (a jump host that is one gets this with its gate: a deploy with --gate)"
    _js_keys=$(gate_keys | awk -F '\t' '$3 != "" { printf "%s%s %s%s", (n++ ? ";" : ""), $3, $4, ($5 == "" || $5 == "-" ? "" : " " $5) }')
    [ -n "$_js_keys" ] || fail "no key of a control center here yet: $me --gate-keys shows and adds them ($me --gate-setup goes through it all)"

    case "$_js_keys" in
    *"'"*) fail "a quote in a key of the gate" ;;
    esac

    _js_bad=0
    _js_done=""

    for _js_dest in "$@"; do
        _js_addr=${_js_dest#*@}
        _js_port=""

        case "$_js_addr" in
        *:*)
            _js_port=${_js_addr##*:}
            _js_addr=${_js_addr%:*}
            ;;
        esac

        _js_target=$_js_addr

        case "$_js_dest" in
        *@*) _js_target="${_js_dest%@*}@$_js_addr" ;;
        esac

        # A host of the hosts file has its gate for this, not a user of
        # its own next to it; a router has no other than this one
        _js_host=$(host_at "$_js_addr")

        if [ -n "$_js_host" ] && ! host_is_router "$_js_host"; then
            echo "$_js_addr is $_js_host of the hosts file: a host forwards through its gate, set up by a deploy: $me --gate $_js_host" >&2
            _js_bad=$((_js_bad + 1))
            continue
        fi

        _js_open=$(gate_opens "$_js_addr")
        _js_env="JS_USER='$(gate_user_default)' JS_KEYS='$_js_keys' JS_OPEN='$_js_open'"
        echo "==> $_js_target"

        if [ "$_js_mode" = remove ]; then
            _js_env="JS_USER='$(gate_user_default)' JS_REMOVE=1"
        elif [ -z "$_js_open" ]; then
            echo "$_js_addr: no host of $(hosts_file) is behind it (via= or alt-via=): nothing to forward to" >&2
            _js_bad=$((_js_bad + 1))
            continue
        fi

        # Staged, in tests: where, and which ssh server to write for
        if [ -n "${DESTDIR:-}" ]; then
            _js_env="DESTDIR='$DESTDIR' JS_SERVER='${JS_SERVER:-}' JS_DROPBEAR='${JS_DROPBEAR:-}' $_js_env"
        fi

        # shellcheck disable=SC2086
        if $ssh_cmd $ssh_extra ${_js_port:+-p "$_js_port"} "$_js_target" "$_js_env sh -s" <"$top/tools/jump-setup.sh"; then
            _js_done="$_js_done $_js_addr"
        else
            _js_bad=$((_js_bad + 1))
        fi
    done

    if [ "$_js_mode" = setup ] && [ -n "$_js_done" ]; then
        echo
        echo "A control center that reaches its hosts through the gate goes through$_js_done as $(gate_user_default) now."
        echo "There, once, the host key of each: $me --host-key-scan ADDRESS, compare, then $me --host-key-trust ADDRESS SHA256:..."
        echo "After a host was put behind one of them, or a key of the gate changed: $me --jump-setup again."
    fi

    [ "$_js_bad" = 0 ]
}

# gate_opens ADDRESS... - what a jump host with these addresses has to
# forward to for the hosts of the hosts file: ADDRESS:PORT of every host
# (or next jump host) right behind it by via= or alt-via=, with commas
# between. Its gate lets the keys of the control centers forward there
# and nowhere else
gate_opens() {
    hosts_own | awk -v mine="$*" '
        function addr(s) {
            sub(/^.*@/, "", s)
            return s
        }
        # One route: its jump hosts, then where it ends
        function route(via, dest, port,   n, h, i, a, t) {
            n = split(via, h, ",")

            for (i = 1; i <= n; i++) {
                a = addr(h[i])
                sub(/:[0-9]+$/, "", a)

                if (!(a in me))
                    continue

                if (i < n) {
                    t = addr(h[i + 1])

                    if (t !~ /:[0-9]+$/)
                        t = t ":22"
                } else
                    t = dest ":" port

                if (!(t in seen)) {
                    seen[t] = 1
                    out = out (out == "" ? "" : ",") t
                }
            }
        }
        BEGIN {
            c = split(mine, m, " ")

            for (j = 1; j <= c; j++)
                me[m[j]] = 1
        }
        {
            port = 22
            via = ""
            alt = ""
            altvia = ""

            # Every other route: an alt= after one that has its address
            # starts the next
            g = 0
            galt[0] = ""
            gvia[0] = ""

            for (k = 3; k <= NF; k++) {
                if ($k ~ /^port=/)
                    port = substr($k, 6)
                else if ($k ~ /^via=/)
                    via = substr($k, 5)
                else if ($k ~ /^alt=/) {
                    if (galt[g] != "") {
                        g++
                        gvia[g] = ""
                    }
                    galt[g] = addr(substr($k, 5))
                } else if ($k ~ /^alt-via=/)
                    gvia[g] = substr($k, 9)
            }

            if (via != "")
                route(via, addr($2), port)

            for (x = 0; x <= g; x++)
                if (gvia[x] != "")
                    route(gvia[x], (galt[x] != "" ? galt[x] : addr($2)), port)
        }
        END { print out }'
}

# host_key_alias - the name the host key is kept under behind a jump host:
# the name in the hosts file, otherwise the address and the jump host
# ("10.99.0.1-via-192.168.132.253"), never the local end of the forward,
# whose port changes every time
host_key_alias() {
    if [ "$h_named" = 1 ]; then
        printf '%s' "$h_name"
    else
        printf '%s-via-%s' "${h_dest#*@}" "$(printf '%s' "${h_via#*@}" | tr ':,' '--')"
    fi
}

# tunnel_free_port - a port number to try for the local end
tunnel_free_port() {
    _tf_n=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
    printf '%s\n' $((20000 + ${_tf_n:-$$} % 40000))
}

# tunnel_hop_alias JUMP - the name a jump host's key is kept under when it
# is reached through a forward: its address as ssh keeps it for a direct
# connection ([ADDRESS]:PORT with a port of its own), so a key accepted
# once counts either way
tunnel_hop_alias() {
    _ta_h=${1#*@}

    case "$_ta_h" in
    *:*) printf '[%s]:%s' "${_ta_h%:*}" "${_ta_h##*:}" ;;
    *) printf '%s' "$_ta_h" ;;
    esac
}

# tunnel_open - the forward for h_name, reused while it is open; sets
# tunnel_port. With several jump hosts in h_via a chain of forwards: one
# through the first to the second's sshd, the next through that one, the
# last to the host. Every hop gets the same ssh options, so none of them
# asks anything in a parallel run
tunnel_open() {
    _to_id=$(printf '%s' "$h_name" | tr -c 'A-Za-z0-9._-' '_')
    _to_sock="$stage/tunnel-$_to_id"

    if [ -f "$_to_sock.port" ] &&
        $ssh_cmd -S "$_to_sock" -O check "${h_via##*,}" 2>/dev/null; then
        tunnel_port=$(cat "$_to_sock.port")
        return 0
    fi

    _to_rest=$h_via
    _to_n=0
    _to_lport=""

    while [ -n "$_to_rest" ]; do
        _to_jump=${_to_rest%%,*}
        _to_next=""

        case "$_to_rest" in
        *,*)
            _to_rest=${_to_rest#*,}
            _to_next=${_to_rest%%,*}
            ;;
        *) _to_rest="" ;;
        esac

        _to_n=$((_to_n + 1))
        _to_jhost=$_to_jump
        _to_jport=""

        case "$_to_jump" in
        *:*)
            _to_jport=${_to_jump##*:}
            _to_jhost=${_to_jump%:*}
            ;;
        esac

        # Where this hop forwards to: the next jump host's sshd, or the host
        if [ -n "$_to_next" ]; then
            _to_addr=${_to_next#*@}
            _to_aport=22
            _to_hsock="$_to_sock+$_to_n"

            case "$_to_addr" in
            *:*)
                _to_aport=${_to_addr##*:}
                _to_addr=${_to_addr%:*}
                ;;
            esac
        else
            _to_addr=${h_dest#*@}
            _to_aport=${h_port:-22}
            _to_hsock=$_to_sock
        fi

        # Through the gate: as the restricted user of the jump host and
        # under the name its key is kept by, when it is a host of the
        # hosts file
        _to_galias=-

        if [ "$access" = gate ]; then
            _to_hop=$(gate_hop "${_to_jhost#*@}")
            _to_galias=${_to_hop#* }

            _to_jhost="${_to_hop%% *}@${_to_jhost#*@}"
        fi

        # How this jump host is reached: directly, or through the forward
        # of the hop before
        if [ -z "$_to_lport" ]; then
            _to_target=$_to_jhost
            set -- ${_to_jport:+-p "$_to_jport"}

            if [ "$_to_galias" != - ]; then
                set -- "$@" -o "HostKeyAlias=$_to_galias"
            fi
        else
            _to_target=127.0.0.1

            case "$_to_jhost" in
            *@*) _to_target="${_to_jhost%@*}@127.0.0.1" ;;
            esac

            if [ "$_to_galias" = - ]; then
                _to_galias=$(tunnel_hop_alias "$_to_jump")
            fi

            set -- -p "$_to_lport" -o "HostKeyAlias=$_to_galias"
        fi

        if [ "$access" = gate ]; then
            set -- "$@" -i "$(gate_key)" -o IdentitiesOnly=yes
        fi

        _to_try=0
        _to_ok=0
        # Opening it may take this long at most: a jump host that takes the
        # connection and then says nothing (ConnectTimeout is for the
        # connection alone) is given up, the next route tried
        _to_lim=""

        if command -v timeout >/dev/null 2>&1; then
            _to_lim="timeout $((${h_wait:-5} + 15))"
        fi

        while [ "$_to_try" -lt 10 ]; do
            _to_try=$((_to_try + 1))
            tunnel_port=$(tunnel_free_port)

            # In the background once the forward listens; a busy port is
            # tried again with another one. Kept alive: a jump host that
            # goes away ends it within a minute
            # shellcheck disable=SC2086
            if $_to_lim $ssh_cmd -f -N -M -S "$_to_hsock" ${h_wait:+-o ConnectTimeout=$h_wait} -o ServerAliveInterval=15 -o ServerAliveCountMax=4 \
                $ssh_extra -o ExitOnForwardFailure=yes "$@" \
                -L "127.0.0.1:$tunnel_port:$_to_addr:$_to_aport" "$_to_target" 2>"$_to_sock.err"; then
                echo "$tunnel_port" >"$_to_hsock.port"
                printf '%s\t%s\n' "$_to_hsock" "$_to_target" >>"$stage/tunnels"
                _to_ok=1
                break
            fi

            if ! grep -qi 'address already in use\|cannot listen' "$_to_sock.err"; then
                break
            fi
        done

        if [ "$_to_ok" = 0 ]; then
            cat "$_to_sock.err" >&2
            echo "deploy.sh: cannot open the tunnel to $_to_addr via $_to_jump" >&2
            tunnel_close "$h_name"
            return 1
        fi

        # How the last jump host is reached, for tunnel_why
        if [ -z "$_to_next" ] || [ "$access" = gate ]; then
            printf '%s\n%s\n' "$_to_target" "$*" >"$_to_sock.last"
        fi

        _to_lport=$tunnel_port
    done

    tunnel_port=$_to_lport
}

# tunnel_why - why the (last) jump host of h_via does not forward to the
# host, in words with what to do; false when that is not what went wrong
tunnel_why() {
    _tw_name=${h_via##*,}
    _tw_jump=$_tw_name
    _tw_opts=""
    _tw_last="$stage/tunnel-$(printf '%s' "$h_name" | tr -c 'A-Za-z0-9._-' '_').last"

    case "$_tw_jump" in
    *:*)
        _tw_opts="-p ${_tw_jump##*:}"
        _tw_jump=${_tw_jump%:*}
        _tw_name=$_tw_jump
        ;;
    esac

    # Behind other jump hosts: through the forwards that lead to it
    case "$h_via" in
    *,*)
        if [ ! -f "$_tw_last" ]; then
            return 1
        fi

        _tw_jump=$(sed -n 1p "$_tw_last")
        _tw_opts=$(sed -n 2p "$_tw_last")
        ;;
    esac

    # Through the gate: as it was reached, with the key of the gate
    if [ "$access" = gate ] && [ -f "$_tw_last" ]; then
        _tw_jump=$(sed -n 1p "$_tw_last")
        _tw_opts=$(sed -n 2p "$_tw_last")
    fi

    _tw_t=""

    if command -v timeout >/dev/null 2>&1; then
        _tw_t="timeout 15"
    fi

    set -f
    # shellcheck disable=SC2086
    _tw_err=$($_tw_t $ssh_cmd -o BatchMode=yes -o ConnectTimeout=5 $_tw_opts \
        -W "${h_dest#*@}:${h_port:-22}" "$_tw_jump" </dev/null 2>&1 >/dev/null | tr -d '\r') || true
    set +f

    case "$access:$_tw_err" in
    gate:*"administratively prohibited"*)
        # What lets it through: the gate of a host, or the user that
        # --jump-setup makes on a router
        _tw_host=$(host_at "${_tw_name#*@}")

        if [ -n "$_tw_host" ]; then
            _tw_fix="autoupgrade-deploy --gate $_tw_host"
        else
            _tw_fix="autoupgrade-deploy --jump-setup ${_tw_name#*@}"
        fi

        printf '%s does not let this control center through to %s port %s. On the control center with root: %s (its hosts file has to have this host behind that jump host); the sshd there needs AllowTcpForwarding yes (or local)' \
            "${_tw_name#*@}" "${h_dest#*@}" "${h_port:-22}" "$_tw_fix"
        ;;
    *"administratively prohibited"*)
        printf '%s does not allow forwarding: AllowTcpForwarding yes (or local) in its /etc/ssh/sshd_config, Alpine has no there' "$_tw_name"
        ;;
    *"open failed"*)
        printf '%s cannot reach %s port %s: %s' "$_tw_name" "${h_dest#*@}" "${h_port:-22}" \
            "$(printf '%s\n' "$_tw_err" | grep 'open failed' | tail -n 1 | sed 's/.*open failed: //')"
        ;;
    *) return 1 ;;
    esac
}

# tunnel_report - what the forward of h_name said: a jump host that cannot
# reach the host, or does not allow forwarding, says so only there
tunnel_report() {
    _tr_err="$stage/tunnel-$(printf '%s' "$h_name" | tr -c 'A-Za-z0-9._-' '_').err"

    if [ -n "$h_via" ] && [ -s "$_tr_err" ]; then
        echo "tunnel via $h_via:" >&2
        sed 's/^/    /' "$_tr_err" >&2
    fi
}

# tunnel_close NAME - close the forward of one host: the last hop, then
# the ones before it
tunnel_close() {
    _tc_sock="$stage/tunnel-$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
    rm -f "$_tc_sock.last"

    if [ ! -f "$stage/tunnels" ]; then
        return 0
    fi

    awk -F '\t' -v s="$_tc_sock" '
        $1 == s || index($1, s "+") == 1 { l[++n] = $0 }
        END { for (i = n; i >= 1; i--) print l[i] }' "$stage/tunnels" |
        while IFS="$(printf '\t')" read -r _tc_s _tc_jump; do

            if [ -f "$_tc_s.port" ]; then
                $ssh_cmd -S "$_tc_s" -O exit "$_tc_jump" >/dev/null 2>&1 </dev/null || true
                rm -f "$_tc_s.port"
            fi
        done
}

# deploy_abort - Ctrl-C or a signal: the jobs of a parallel run end too
# (they ignore SIGINT, as every background job of a script does)
# shellcheck disable=SC2317,SC2329
deploy_abort() {
    center_do_stop 2>/dev/null || true

    if [ -s "$stage/pids" ]; then
        trap '' TERM
        kill -TERM 0 2>/dev/null
    fi

    exit 1
}

# deploy_cleanup - close the forwards still open, remove the staging area
# (run from the EXIT trap)
# shellcheck disable=SC2317,SC2329
deploy_cleanup() {
    _dc_status=$?

    if [ -f "$stage/tunnels" ]; then

        while IFS="$(printf '\t')" read -r _dc_sock _dc_jump; do

            if [ -f "$_dc_sock.port" ]; then
                $ssh_cmd -S "$_dc_sock" -O exit "$_dc_jump" >/dev/null 2>&1 || true
                rm -f "$_dc_sock.port"
            fi
        done <"$stage/tunnels"
    fi

    rm -rf "$stage"

    # What another control center did for this run failed: so did the run
    if [ "$_dc_status" = 0 ] && [ "${delegated_rc:-0}" != 0 ]; then
        exit "$delegated_rc"
    fi
}

# hosts_tags - the tags of the hosts file, a line each time a host has
# one: TAG and the host
hosts_tags() {
    hosts_lines | awk '
        {
            for (i = 3; i <= NF; i++)
                if ($i ~ /^tags=/) {
                    n = split(substr($i, 6), t, ",")

                    for (j = 1; j <= n; j++)
                        if (t[j] != "")
                            print t[j] "\t" $1
                }
        }'
}

# at_names WORD... - the words with each @NAME replaced by the hosts it
# stands for: those in the group NAME (as the overview has them, with what
# is under them), or else with the tag NAME. Each host once
at_names() {
    case " $* " in
    *" @"*) ;;
    *)
        printf '%s' "$*"
        return 0
        ;;
    esac

    _an_out=""

    for _an_w in "$@"; do

        case "$_an_w" in
        @*)
            # shellcheck disable=SC2046
            _an_in=$(hosts_tree $(all_targets) | awk -F '\t' -v k="group:${_an_w#@}" '
                $1 == "host" && index(" " $5 " ", " " k " ") { print $3 }')
            _an_tag=$(hosts_tags | awk -F '\t' -v t="${_an_w#@}" '$1 == t { print $2 }')

            if [ -n "$_an_in" ] && [ -n "$_an_tag" ]; then
                fail "$_an_w is a group and a tag in $(hosts_file): name one of them differently"
            fi

            if [ -z "$_an_in$_an_tag" ]; then
                _an_has=$(hosts_tags | cut -f 1 | sort -u | sed 's/^/@/' | tr '\n' ' ')
                fail "$_an_w: no host in a group or with a tag of that name in $(hosts_file)${_an_has:+ (tags: ${_an_has% })}"
            fi

            _an_w=$_an_in$_an_tag
            ;;
        esac

        for _an_h in $_an_w; do

            case " $_an_out " in
            *" $_an_h "*) ;;
            *) _an_out="$_an_out $_an_h" ;;
            esac
        done
    done

    printf '%s' "$_an_out"
}

# all_targets - the names of the hosts file; without one, every host of
# the deployment log whose last successful action was not an uninstall
all_targets() {
    if [ -f "$(hosts_file)" ]; then
        hosts_names
        return 0
    fi

    if [ -s "$(deploy_log_file)" ]; then
        awk -F '\t' '
            $4 == "ok" { gone[$2] = ($3 == "uninstall") }
            !($2 in seen) { seen[$2] = 1; name[++n] = $2 }
            END { for (i = 1; i <= n; i++) if (!gone[name[i]]) print name[i] }' "$(deploy_log_file)"
    fi
}

# Where every install and uninstall is noted: deployments.log in the state
# directory (git ignores hosts/ in a checkout), or DEPLOY_LOG. A staged
# test install (DESTDIR) is only noted when DEPLOY_LOG is set
deploy_log_file() {
    printf '%s' "${DEPLOY_LOG:-$state_dir/deployments.log}"
}

# deploy_log HOST ACTION RESULT DIR - one line per host and run: when
# (UTC), host, action, result, version, the kind of system (from DIR)
deploy_log() {
    if [ -n "${DESTDIR:-}" ] && [ -z "${DEPLOY_LOG:-}" ]; then
        return 0
    fi

    _dl_file=$(deploy_log_file)
    mkdir -p "$(dirname "$_dl_file")"
    _dl_kind=""

    if [ -s "$4/hostline" ]; then
        _dl_kind=$(host_describe "$(head -n 1 "$4/hostline")")
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(utc_now)" "$1" "$2" "$3" \
        "$version${gitrev:+ ($gitrev)}" "$_dl_kind" >>"$_dl_file"
}

# remote_own_zfs_script - own_zfs for a script that runs on a host (it
# needs $ROOT): the datasets a release upgrade there snapshots when none
# are named, one per line. As snapshot_own of src/lib/snapshot.sh
remote_own_zfs_script() {
    cat <<'SCRIPT'
own_zfs() (
    PATH="$PATH:/usr/sbin:/sbin"
    all=$(awk '
        BEGIN {
            n = split("/ /boot /etc /usr /opt /var /var/lib /var/lib/apt /var/lib/dpkg", want, " ")
        }

        { fs[$2] = ($3 == "zfs" && $1 ~ /^[A-Za-z0-9._:\/+-]+$/) ? $1 : "" }

        END {
            if (fs["/"] == "")
                exit

            for (i = 1; i <= n; i++)
                if (fs[want[i]] != "" && !seen[fs[want[i]]]++)
                    print fs[want[i]]
        }' "$ROOT/proc/mounts" 2>/dev/null)

    for ds in $all; do
        zfs list -H -o name "$ds" >/dev/null 2>&1 || exit 0
    done

    if [ -n "$all" ]; then
        printf '%s\n' "$all"
    fi
)
SCRIPT
}

# snapshot_setting KEY CONF - the host's value of KEY: what this deploy
# sets (--set, --config) first, then CONF, its autoupgrade.conf lines
snapshot_setting() {
    for _ss_f in "$stage/deploy/settings/$1" "$stage/deploy/autoupgrade.conf"; do

        if [ -f "$_ss_f" ] && grep -q "^$1=" "$_ss_f"; then
            sed -n "s/^$1=//p" "$_ss_f" | tail -n 1 | sed "s/^[\"']//; s/[\"'][ \t]*\$//"
            return 0
        fi
    done

    printf '%s\n' "$2" | sed -n "s/^$1=//p" | tail -n 1 | sed "s/^[\"']//; s/[\"'][ \t]*\$//"
}

# snapshot_ask NAME WHAT... - autoupgrade --snapshot WHAT... on the host
# NAME: its answer ("snapshot ...", "elsewhere DOMAIN DEVICE", or what
# went wrong) on stdout. Changes h_*: for a subshell
snapshot_ask() {
    _sa_host=$1
    shift

    case "$*" in
    *[!A-Za-z0-9._:/@+\ -]*)
        echo "'$*' has a character a dataset, device or guest name does not take"
        return 1
        ;;
    esac

    host_resolve "$_sa_host"
    _sa_err=$(mktemp "$stage/snap-err.XXXXXX")

    if ! host_connect >/dev/null 2>"$_sa_err"; then
        echo "$_sa_host not reached: $(ssh_why "$(tr -d '\r' <"$_sa_err" | grep -v '^$' | tail -n 1)")"
        tunnel_close "$_sa_host"
        return 1
    fi

    if [ "$access" = gate ]; then
        # The gate there runs autoupgrade --snapshot with these words, and
        # checks them itself
        # shellcheck disable=SC2086
        limited $ssh_cmd $h_opts "$h_target" "au --snapshot $*" </dev/null 2>&1 && _sa_rc=0 || _sa_rc=$?

        if [ "$_sa_rc" = 64 ]; then
            echo "the gate of $_sa_host takes no snapshot yet: a deploy to it brings that (0.9.28)"
        fi
    else
        # shellcheck disable=SC2016,SC2086
        limited $ssh_cmd $h_opts "$h_target" 'p="'"${DEPLOY_SNAPSHOT_CMD:-${DEPLOY_REMOTE_ROOT:-}/usr/local/sbin/autoupgrade --snapshot}"'"
            if [ "$(id -u)" = 0 ]; then $p '"$*"'; else sudo -n $p '"$*"'; fi' </dev/null 2>&1 && _sa_rc=0 || _sa_rc=$?
    fi

    tunnel_close "$_sa_host"

    if [ "$_sa_rc" = 255 ]; then
        echo "$_sa_host not reached"
    fi

    return "$_sa_rc"
}

# snapshot_elsewhere NAME SNAP - the snapshot of the host NAME on the host
# that holds its disks: SNAP (its snap= option, HOST:WHAT[,WHAT]), or else
# the host it is a guest of, and from a Xen dom0 on to the driver domain
# that serves a disk. Prints what was made ("NAME (on HOST)") and what
# went wrong; true when a snapshot was made and nothing failed. Run in a
# subshell: it connects to other hosts
snapshot_elsewhere() {
    _se_made=0
    _se_bad=0

    if [ -n "$2" ]; then
        _se_host=${2%%:*}
        # shellcheck disable=SC2046
        _se_out=$(snapshot_ask "$_se_host" $(printf '%s' "${2#*:}" | tr ',' ' ')) || _se_bad=1
    else
        _se_up=$(awk -F '\t' -v h="$1" '$1 == "host" && $3 == h { print $7 }' "$stage/snap.tree" 2>/dev/null)

        if [ -z "$_se_up" ] && [ -s "$stage/snap.asked" ]; then
            echo "$1 is not known as a guest of a host of the hosts file, also after asking $(sed 's/ /, /g' "$stage/snap.asked") again just now (is it called something else there? snap=NAME:GUEST on its line names the host and what it is called there, or snap=NAME:DATASET its disks)"
            return 1
        fi

        if [ -z "$_se_up" ]; then
            echo "$1 is not known as a guest of a host of the hosts file (--refresh asks them; or snap=NAME:DATASET on its line says where its disks are)"
            return 1
        fi

        _se_host=${_se_up%%:*}
        _se_out=$(snapshot_ask "$_se_host" "${_se_up#*:}") || _se_bad=1
    fi

    _se_tmp=$(mktemp "$stage/snap-out.XXXXXX")
    printf '%s\n' "$_se_out" >"$_se_tmp"

    while IFS= read -r _se_line; do

        case "$_se_line" in
        "snapshot "*)
            echo "${_se_line#snapshot } (on $_se_host)"
            _se_made=1
            ;;
        "skipped "*) echo "${_se_line#skipped } left out (SNAPSHOT_EXCLUDE on $_se_host)" ;;
        "passthrough "*) echo "${_se_line#passthrough } left out: a disk of its own on $_se_host, passed through whole (no snapshot of it there)" ;;
        "elsewhere "*)
            # A driver domain serves that disk: the host it is here
            _se_dom=${_se_line#elsewhere }
            _se_dev=${_se_dom#* }
            _se_dom=${_se_dom%% *}
            _se_dh=$(awk -F '\t' -v k="$_se_host:$_se_dom" '$1 == "host" && tolower($7) == tolower(k) { print $3; exit }' "$stage/snap.tree" 2>/dev/null)

            if [ -z "$_se_dh" ]; then
                echo "the disk $_se_dev is served by $_se_dom on $_se_host, which is no host of the hosts file: snap=NAME:DATASET on the line of $1 says where it is"
                _se_bad=1
            elif _se_o2=$(snapshot_ask "$_se_dh" "$_se_dev") && printf '%s\n' "$_se_o2" | grep -q '^snapshot \|^skipped \|^passthrough '; then
                printf '%s\n' "$_se_o2" | sed -n "s/^snapshot \(.*\)/\1 (on $_se_dh)/p; s/^skipped \(.*\)/\1 left out (SNAPSHOT_EXCLUDE on $_se_dh)/p; s/^passthrough \(.*\)/\1 left out: a disk of its own on $_se_dh, passed through whole (no snapshot of it there)/p"

                # Swap and the like are left out there: no snapshot, no failure
                if printf '%s\n' "$_se_o2" | grep -q '^snapshot '; then
                    _se_made=1
                fi
            else
                printf '%s\n' "$_se_o2" | grep -v '^$' || true
                _se_bad=1
            fi
            ;;
        "") ;;
        *) echo "$_se_line" ;;
        esac
    done <"$_se_tmp"

    rm -f "$_se_tmp"
    [ "$_se_made" = 1 ] && [ "$_se_bad" = 0 ]
}

# guests_unknown NAME... - of these hosts, the ones no host is known to
# hold: not a guest that a host of the hosts file reported (hosts_tree),
# and nothing on their line that says where they are (snap=, on=-)
guests_unknown() {
    # shellcheck disable=SC2046
    hosts_tree $(all_targets) >"$stage/gu.tree" 2>/dev/null || : >"$stage/gu.tree"
    hosts_lines >"$stage/gu.hosts"
    # A router is a box of its own: nobody is asked whose guest it is
    _gu_routers=$(routers_among "$@" | tr '\n' ' ')
    printf '%s\n' "$@" | awk -v routers=" $_gu_routers" '!index(routers, " " $1 " ")' >"$stage/gu.names"
    awk -v tf="$stage/gu.tree" -v hf="$stage/gu.hosts" '
        FILENAME == tf {
            split($0, f, "\t")

            if (f[1] == "host" && f[7] != "")
                held[f[3]] = 1

            next
        }

        FILENAME == hf {
            for (i = 3; i <= NF; i++)
                if ($i ~ /^snap=/ || $i == "on=-")
                    held[$1] = 1

            next
        }

        $1 != "" && !($1 in held) { print $1 }' "$stage/gu.tree" "$stage/gu.hosts" "$stage/gu.names"
}

# snapshot_unknown NAME... - of these hosts, the ones that want a
# snapshot before a release upgrade which nobody is known to take: no
# host is known to hold them (guests_unknown), they name no datasets of
# their own, and they said SNAPSHOT=release, were never asked, or get
# that setting with this deploy
snapshot_unknown() {
    _su_set=$(snapshot_setting SNAPSHOT "")

    # Datasets of its own with this deploy: the host takes it itself
    if [ -n "$(snapshot_setting SNAPSHOT_DATASETS "")" ]; then
        return 0
    fi
    : >"$stage/su.cache"

    if [ -f "$(status_file)" ]; then
        cp "$(status_file)" "$stage/su.cache"
    fi

    guests_unknown "$@" >"$stage/su.names"
    awk -v cf="$stage/su.cache" -v set="$_su_set" '
        # One value of an "#info" line
        function val(line, k,    t) {
            t = " " line " "

            if (match(t, " " k "=[^ ]*"))
                return substr(t, RSTART + length(k) + 2, RLENGTH - length(k) - 2)

            return ""
        }

        FILENAME == cf {
            split($0, f, "\t")
            seen[f[1]] = 1

            if (val(f[7], "snapown") + 0 > 0)
                own[f[1]] = 1
            else if (val(f[7], "snap") == "release")
                want[f[1]] = 1

            next
        }

        !($1 in own) && (set == "release" || !($1 in seen) || ($1 in want)) { print $1 }' "$stage/su.cache" "$stage/su.names"
}

# guests_holders ALL NAME... - the hosts of the hosts file here that can
# hold guests, as the cache has them: a Xen dom0, a Proxmox VE host and
# one that reported guests; with ALL 1 also one that was never asked.
# None of NAME, and none of another control center (that one looks after
# its own)
guests_holders() {
    _gh_all=$1
    shift
    printf '%s\n' "$@" >"$stage/gh.out"
    hosts_own >"$stage/gh.hosts"
    : >"$stage/gh.cache"

    if [ -f "$(status_file)" ]; then
        cp "$(status_file)" "$stage/gh.cache"
    fi

    awk -v of="$stage/gh.out" -v cf="$stage/gh.cache" -v all="$_gh_all" '
        # One value of an "#info" line
        function val(line, k,    t) {
            t = " " line " "

            if (match(t, " " k "=[^ ]*"))
                return substr(t, RSTART + length(k) + 2, RLENGTH - length(k) - 2)

            return ""
        }

        FILENAME == of {
            out[$1] = 1
            next
        }

        FILENAME == cf {
            split($0, f, "\t")
            seen[f[1]] = 1
            d = val(f[7], "domus")
            p = val(f[7], "pve")

            if (f[5] ~ /Xen dom0/ || (d != "" && d != "-") || (p != "" && p != "-"))
                can[f[1]] = 1

            next
        }

        $1 != "" && !($1 in out) && ((all == 1 && !($1 in seen)) || ($1 in can)) { print $1 }' "$stage/gh.out" "$stage/gh.cache" "$stage/gh.hosts"
}

# guests_ask ALL WHY NAME... - the hosts that can hold guests
# (guests_holders ALL, without NAME) are asked again and their answers
# kept in the cache, so a guest that was down, or not there yet, when its
# host last answered is known as its guest. WHY is said first.
# $stage/snap.asked: who was asked
guests_ask() {
    _ga_all=$1
    _ga_why=$2
    shift 2
    : >"$stage/snap.asked"

    # Nothing is kept without the cache
    if ! status_used; then
        return 0
    fi

    # shellcheck disable=SC2046
    set -- $(guests_holders "$_ga_all" "$@")

    if [ $# = 0 ]; then
        return 0
    fi

    echo "$_ga_why"
    printf '%s' "$*" >"$stage/snap.asked"
    _ga_limit=$job_limit
    _ga_extra=$ssh_extra
    _ga_progress=${DEPLOY_PROGRESS:-}

    # What a watcher is shown stays that of the deploy
    DEPLOY_PROGRESS=""
    rm -rf "$stage/refresh"
    refresh_run "$@"
    job_limit=$_ga_limit
    ssh_extra=$_ga_extra
    DEPLOY_PROGRESS=$_ga_progress
}

# snapshots_file - what this control center had snapshotted for hosts
# whose disks another host holds, a line each: when (seconds since 1970),
# the host, the host that holds the snapshot, the snapshot. Next to the
# status cache
snapshots_file() {
    printf '%s.snapshots' "$(status_file)"
}

# snapshots_note NAME MADE - the snapshots of MADE ("SNAPSHOT (on HOST)" a
# line, as snapshot_elsewhere prints them) noted for the host NAME; of
# each host the latest 30 lines stay
snapshots_note() {
    if ! status_used; then
        return 0
    fi

    _sn_f=$(snapshots_file)
    mkdir -p "$(dirname "$_sn_f")"
    printf '%s\n' "$2" | awk -v OFS='\t' -v now="$(date +%s)" -v h="$1" '
        / \(on [^ ]*\)$/ && !/ left out \(/ {
            on = $NF
            sub(/\)$/, "", on)
            sub(/ \(on [^ ]*\)$/, "")
            print now, h, on, $0
        }' >>"$_sn_f"
    awk -F '\t' '{ n[$2]++; l[NR] = $0; k[NR] = $2 } END { for (i = 1; i <= NR; i++) if (c[k[i]]++ >= n[k[i]] - 30) print l[i] }' "$_sn_f" >"$_sn_f.tmp.$$" &&
        mv "$_sn_f.tmp.$$" "$_sn_f"
}

# snapshot_before - before the release upgrade of the host in h_*: when
# its settings ask for a snapshot (SNAPSHOT=release) and it holds no
# datasets of its own, the snapshot is taken on the host that holds its
# disks, and a note on the host says so; the release upgrade there looks
# for it. Without a snapshot the host decides (SNAPSHOT_REQUIRED)
# shellcheck disable=SC2317,SC2329
snapshot_before() {
    _sb_word=""

    # Through the gate the host says its settings in its "#info" line
    # (snap= and snapown=), and its build has to know the word that tells
    # it of the snapshot
    if [ "$access" = gate ]; then

        if [ "${gate_snap:-0}" != 1 ]; then
            echo "snapshot: the signed build that is deployed from here is from before 0.9.28 and cannot tell the host of one; the host's SNAPSHOT settings decide"
            return 0
        fi

        # shellcheck disable=SC2086
        _sb_info=$(limited $ssh_cmd $h_opts "$h_target" info </dev/null 2>/dev/null | sed -n 's/^#info //p' | head -n 1)
        _sb_conf=$(printf '%s\n' "$_sb_info" | tr ' ' '\n' | awk -F = '
            $1 == "snap" { print "SNAPSHOT=" $2 }
            $1 == "snapown" { own = $2 + 0 }
            $1 == "snapauto" { auto = $2 + 0 }
            END { if (own > 0) print (auto ? "SNAPSHOT_FOUND" : "SNAPSHOT_DATASETS") "=own" }')

        if [ -z "$_sb_conf" ] && [ -z "$(snapshot_setting SNAPSHOT "")" ]; then
            echo "snapshot: $h_name has not said whether it wants one (an autoupgrade before 0.9.27 there); its SNAPSHOT settings decide"
            return 0
        fi
    else
        # shellcheck disable=SC2086
        _sb_conf=$(ssh_long "ROOT='${DEPLOY_REMOTE_ROOT:-}'
$(remote_own_zfs_script)
grep '^SNAPSHOT' \"\$ROOT/etc/autoupgrade/autoupgrade.conf\" 2>/dev/null
[ -z \"\$(own_zfs)\" ] || echo SNAPSHOT_FOUND=own" 2>/dev/null) || _sb_conf=""
    fi

    # / on its own ZFS: the host takes it itself, unless its line says who
    if [ -z "$h_snap" ] && printf '%s\n' "$_sb_conf" | grep -q '^SNAPSHOT_FOUND='; then
        return 0
    fi

    if [ "$(snapshot_setting SNAPSHOT "$_sb_conf")" != release ] || [ -n "$(snapshot_setting SNAPSHOT_DATASETS "$_sb_conf")" ]; then
        return 0
    fi

    echo "Snapshot before the release upgrade"

    if _sb_made=$(snapshot_elsewhere "$h_name" "$h_snap"); then
        printf '%s\n' "$_sb_made" | sed 's/^/  /'
        snapshots_note "$h_name" "$_sb_made"

        if [ "$access" = gate ]; then
            # Told with the install, as a word: SNAPSHOT+HOST of each, the
            # first eight
            _sb_word=$(printf '%s\n' "$_sb_made" | awk '
                / \(on [^ ]*\)$/ && !/ left out \(/ && n < 8 {
                    on = $NF
                    sub(/\)$/, "", on)
                    sub(/ \(on [^ ]*\)$/, "")
                    gsub(/ /, "_")
                    printf "%s%s+%s", (n++ ? "," : ""), $0, on
                }')

            case "$_sb_word" in
            '' | *[!A-Za-z0-9._:/@+,-]*)
                echo "  ${o_yellow}[warn]${o_off} could not tell $h_name that the snapshot was taken"
                _sb_word=""
                ;;
            esac
        else
            # shellcheck disable=SC2086
            printf '%s\n' "$_sb_made" | limited $ssh_cmd $h_opts "$h_target" \
                "$(remote_root_cmd "mkdir -p '${DEPLOY_REMOTE_ROOT:-}/run' && cat >'${DEPLOY_REMOTE_ROOT:-}/run/autoupgrade-snapshot-done'")" >/dev/null 2>&1 ||
                echo "  ${o_yellow}[warn]${o_off} could not tell $h_name that the snapshot was taken"
        fi
    else
        printf '%s\n' "$_sb_made" | grep -v '^$' | sed 's/^/  /' || true
        echo "  ${o_yellow}[warn]${o_off} no snapshot was taken: SNAPSHOT_REQUIRED on $h_name decides whether the release upgrade starts"
    fi

    echo
}

# xen_dom0_facts - for every host that a dom0 of the hosts file reported
# as its guest, as the cache has it: NAME, that dom0, the kernel
# compressions the dom0's loader unpacks itself and the hypervisor there
# (xload= and xhv= of the dom0's "#info" line), tab separated. A dom0 that
# did not say (not asked yet, an autoupgrade from before, no libxenguest)
# is left out, and its guests go on unpacking their kernels
xen_dom0_facts() {
    # shellcheck disable=SC2046
    hosts_tree $(all_targets) >"$stage/xd.tree"
    : >"$stage/xd.cache"

    if status_used && [ -f "$(status_file)" ]; then
        cp "$(status_file)" "$stage/xd.cache"
    fi

    awk -F '\t' -v OFS='\t' -v tf="$stage/xd.tree" '
        # One value of an "#info" line
        function val(line, k,    t) {
            t = " " line " "

            if (match(t, " " k "=[^ ]*"))
                return substr(t, RSTART + length(k) + 2, RLENGTH - length(k) - 2)

            return ""
        }

        FILENAME == tf {
            if ($1 == "host" && $7 != "")
                of[$4] = substr($7, 1, index($7, ":") - 1)

            next
        }

        { info[$1] = $7 }

        END {
            for (h in of) {
                l = val(info[of[h]], "xload")
                x = val(info[of[h]], "xhv")

                if (l !~ /^[a-z0-9,]+$/ || x !~ /^[A-Za-z0-9._-]+$/ || x == "-")
                    continue

                d = of[h]
                sub(/^.*@/, "", d)
                gsub(/[^A-Za-z0-9._-]/, "_", d)
                print h, d, l, x
            }
        }' "$stage/xd.tree" "$stage/xd.cache"
}

# host_busy_dir - where a deploy marks the hosts it is at (a file each,
# its pid in it), so that a backup of one waits until it is done
host_busy_dir() {
    printf '%s' "$state_dir/busy"
}

# host_busy NAME - a deploy (an upgrade, a run) is at the host now
# shellcheck disable=SC2317,SC2329
host_busy() {
    _hb_f="$(host_busy_dir)/$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
    _hb_pid=""

    if [ -f "$_hb_f" ]; then
        read -r _hb_pid <"$_hb_f" || true
    fi

    [ -n "$_hb_pid" ] && kill -0 "$_hb_pid" 2>/dev/null
}

# ssh_long COMMAND - run a command on h_name that may be long. The ssh
# server of a router (dropbear) takes 9000 bytes at most and ends the
# session on more: a longer one goes over stdin, and has none of its own.
# A request to a gate is short, and goes as it is
# shellcheck disable=SC2317,SC2329
ssh_long() {
    if [ "$access" = gate ] || [ "${#1}" -le 4000 ]; then
        # shellcheck disable=SC2086
        limited $ssh_cmd $h_opts "$h_target" "$1" </dev/null
        return $?
    fi

    # shellcheck disable=SC2016,SC2086
    printf '%s\n' "$1" | limited $ssh_cmd $h_opts "$h_target" 's=$(cat); exec sh -c "$s" </dev/null'
}

# router_sh MODE [NAME=VALUE...] - one step of tools/router.sh on h_name,
# with these in its environment
# shellcheck disable=SC2317,SC2329
router_sh() {
    _rs_env="RT_MODE='$1' ROOT='${DEPLOY_REMOTE_ROOT:-}'"
    shift

    for _rs_w in "$@"; do
        _rs_env="$_rs_env ${_rs_w%%=*}='${_rs_w#*=}'"
    done

    # The whole script first: a program it starts could read on from it
    # shellcheck disable=SC2086
    limited $ssh_cmd $h_opts "$h_target" "s=\$(cat); $_rs_env sh -c \"\$s\" </dev/null" <"$top/tools/router.sh"
}

# router_queue DIR "FIRST NOW SECONDS" - the place in the queue of the
# build server: it was FIRST, SECONDS ago, and is NOW. The time left is
# guessed from how fast it moved, once it has for a minute
# shellcheck disable=SC2317,SC2329
router_queue() {
    _rq=$(printf '%s\n' "$2" | awk '
        NF == 3 && !/[^0-9 ]/ {
            done = $1 - $2
            pc = ($1 > 0 ? int(done * 100 / $1) : 100)
            n = int(pc * 30 / 100)
            for (i = 0; i < 30; i++)
                bar = bar (i < n ? "#" : ".")
            if (done > 0 && $3 >= 60) {
                left = int($3 * $2 / done / 60) + 1
                eta = (left < 90 ? "about " left " min" : "about " int(left / 60 + 0.5) " h") " to its turn"
            }
            printf "%d|[%s] %d%%  %d before it%s|in the queue: %d before it%s\n", pc / 10, bar, pc, $2, (eta == "" ? "" : ", " eta), $2, (eta == "" ? "" : ", " eta)
        }')

    if [ -z "$_rq" ]; then
        return 0
    fi

    phase_set "$1" "${_rq##*|}"
    _rq_bar=${_rq#*|}
    _rq_bar=${_rq_bar%|*}

    if [ "$_rw_tty" = 1 ]; then
        board_text="  $_rq_bar
"
        board_show
    elif [ "${_rq%%|*}" -gt "$_rw_tenth" ]; then
        _rw_tenth=${_rq%%|*}
        echo "  $_rq_bar"
    fi
}

# router_facts DIR - how the router is, in DIR/before; what ssh said in
# DIR/err. A connection that is lost or too slow is tried three times: a
# small router is busy at times, and its ssh server slow then
# shellcheck disable=SC2317,SC2329
router_facts() {
    _rk_try=1

    while :; do

        if router_sh facts >"$1/before" 2>"$1/err" && [ -n "$(rt_get "$1/before" bootid)" ]; then
            return 0
        fi

        if [ "$_rk_try" = 3 ] || ! grep -qi 'timed out\|timeout\|closed by\|connection reset\|broken pipe' "$1/err"; then
            break
        fi

        _rk_try=$((_rk_try + 1))
        echo "no answer in time ($(tail -n 1 "$1/err")): try $_rk_try of 3"
        sleep "${RT_RETRY:-10}"
    done

    # Connected, and nothing after that: not the same as not reached
    _rk_err=$(tail -n 1 "$1/err")

    case "$_rk_err" in
    "Connection to "*" timed out") echo "$_rk_err: the port is open, but its ssh server did not answer in time. Is the router very busy, or the line to it bad?" >"$1/err" ;;
    esac

    return 1
}

# router_show DIR - what a step says (stdin), each line as it comes: a
# grep here would hold them back until it has 4096 bytes, and a build of
# minutes would look like a stop in the middle of a line. "#rt step" is
# what the router does now, "#rt queue" the place in the queue of the
# build server: a bar on a terminal, elsewhere a line every tenth of it
# shellcheck disable=SC2317,SC2329
router_show() {
    _rw_tty=0
    _rw_tenth=0
    board_n=0
    board_text=""

    # In a run with a line for each host (jobs_show) that line has it
    if [ -z "${jobs_show:-}" ] && { { [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; } || [ "${DEPLOY_BOARD:-}" = 1 ]; }; then
        _rw_tty=1
        : >"$stage/board.old"
        : >"$stage/board.done"
    fi

    while IFS= read -r _rw_line; do

        # The bar goes when anything but the queue is said
        case "$_rw_line" in
        "#rt queue "*) ;;
        *)
            if [ "$board_n" -gt 0 ]; then
                board_text=""
                board_show
            fi
            ;;
        esac

        case "$_rw_line" in
        "#rt queue "*) router_queue "$1" "${_rw_line#\#rt queue }" ;;
        "#rt step "*) phase_set "$1" "$(printf '%s' "${_rw_line#\#rt step }" | tr -c -d 'A-Za-z0-9 .,:()_-')" ;;
        "#rt "*) ;;

        # What ssh says of an old ssh server: the upgrade brings a new one
        "** WARNING: connection is not using a post-quantum "* | "** This session may be vulnerable to "* | "** The server may need to be upgraded. See https://openssh.com/pq.html"*) ;;
        *) printf '%s\n' "$_rw_line" ;;
        esac
    done
}

# rt_get FILE NAME - the first "#rt NAME" value of what a step said
# shellcheck disable=SC2317,SC2329
rt_get() {
    sed -n "s/^#rt $2 //p" "$1" 2>/dev/null | head -n 1
}

# router_images NAME - where the images a router was upgraded with are
# kept, next to its backups: the newest two, to go back to one by hand
# shellcheck disable=SC2317,SC2329
router_images() {
    printf '%s/images' "$(backup_host_dir "$1")"
}

# web_get URL FILE - a file from the web; false, and no FILE, without it
# shellcheck disable=SC2317,SC2329
web_get() {
    rm -f "$2"

    if command -v curl >/dev/null 2>&1; then
        curl -fsSL -m 600 -o "$2" "$1" 2>/dev/null || rm -f "$2"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 60 -O "$2" "$1" 2>/dev/null || rm -f "$2"
    fi

    [ -s "$2" ]
}

# router_old RELEASE - before 24.10: OpenWrt's build server has no tool
# there that asks it for an image, so it gets one of OpenWrt's own
# shellcheck disable=SC2317,SC2329
router_old() {
    [ "${1%%.*}" -lt 24 ]
}

# router_newest SERIES - the newest release of it that is known
# shellcheck disable=SC2317,SC2329
router_newest() {
    eol_table | awk -F '\t' -v s="$1" '$1 == "openwrt" && $2 == s && $7 ~ /^[0-9]+(\.[0-9]+)+$/ { print $7; exit }'
}

# router_profile FILE BOARD - what profiles.json, OpenWrt's list of the
# images of a target, has for that board: "image NAME SHA256" and a line
# "package NAME" for each one in it
# shellcheck disable=SC2317,SC2329
router_profile() {
    awk -v board="$2" '
        # list KEY TEXT - "package" lines for the strings of that list
        function list(key, t,    i, n, p, w) {
            i = index(t, "\"" key "\":[")
            if (i == 0)
                return
            t = substr(t, i + length(key) + 4)
            t = substr(t, 1, index(t, "]") - 1)
            n = split(t, p, ",")
            for (i = 1; i <= n; i++) {
                w = p[i]
                gsub(/[" ]/, "", w)
                if (w ~ /^[A-Za-z0-9._+-]+$/)
                    print "package " w
            }
        }
        function val(key, t) {
            if (!match(t, "\"" key "\":\"[^\"]*\""))
                return ""
            return substr(t, RSTART + length(key) + 4, RLENGTH - length(key) - 5)
        }
        { s = s $0 }
        END {
            gsub(/[ \t\r]+/, "", s)
            i = index(s, "\"" board "\":{")
            if (i == 0)
                exit
            p = substr(s, i)
            # Up to the names of the model, the last thing of a profile
            j = index(p, "\"titles\":")
            if (j > 0)
                p = substr(p, 1, j)
            im = substr(p, index(p, "\"images\":[") + 10)
            im = substr(im, 1, index(im, "]") - 1)
            n = split(im, one, "}")
            for (k = 1; k <= n; k++) {
                if (val("type", one[k]) != "sysupgrade")
                    continue
                name = val("name", one[k])
                sum = val("sha256", one[k])
                if (name !~ /^[A-Za-z0-9._+-]+$/ || sum !~ /^[a-f0-9]+$/)
                    continue
                if (best == "" || name ~ /squashfs/)
                    best = name " " sum
            }
            if (best == "")
                exit
            print "image " best
            list("device_packages", p)
            list("default_packages", s)
        }' "$1"
}

# router_official DIR SERIES HAVE - an image of OpenWrt's own for a router
# that is too old for the build server: found in the list of its target,
# fetched, compared with its checksum, put on the router and tried out
# there. What the router said is in DIR/prepare then, as after "prepare"
# shellcheck disable=SC2317,SC2329
router_official() {
    _rf_d="$1/official"
    _rf_to=$(router_newest "$2")
    _rf_target=$(rt_get "$1/before" target)
    _rf_board=$(rt_get "$1/before" board | tr ',' '_')
    mkdir -p "$_rf_d"

    if [ -z "$_rf_to" ]; then
        router_stop "$1" "the newest release of OpenWrt $2 is not known here (endoflife.date was not reached)"
        return 1
    fi

    if [ "$_rf_to" = "$3" ]; then
        echo "#rt result nothing" >"$1/prepare"
        return 0
    fi

    case "$_rf_target/$_rf_board" in
    *[!A-Za-z0-9_./+-]* | /* | */ | *..*)
        router_stop "$1" "the router did not say what model it is"
        return 1
        ;;
    esac

    echo "to OpenWrt $_rf_to, with an image of OpenWrt's own (there is none made to order before 24.10)"
    phase_set "$1" "fetching the image"
    _rf_url="${DEPLOY_OPENWRT_URL:-https://downloads.openwrt.org/releases}/$_rf_to/targets/$_rf_target"

    if ! web_get "$_rf_url/profiles.json" "$_rf_d/profiles.json"; then
        router_stop "$1" "not fetched: $_rf_url/profiles.json"
        return 1
    fi

    router_profile "$_rf_d/profiles.json" "$_rf_board" >"$_rf_d/profile"
    _rf_name=$(sed -n 's/^image \([^ ]*\) .*/\1/p' "$_rf_d/profile")
    _rf_sha=$(sed -n 's/^image [^ ]* //p' "$_rf_d/profile")

    if [ -z "$_rf_name" ]; then
        router_stop "$1" "OpenWrt $_rf_to has no image to upgrade this model with ($_rf_board): see its page on openwrt.org"
        return 1
    fi

    # Without these nobody would reach it again
    _rf_lacks=$(sed -n 's/^#rt needs //p' "$1/before" | while IFS= read -r _rf_p; do
        grep -qx "package $_rf_p" "$_rf_d/profile" || printf '%s ' "$_rf_p"
    done)

    if [ -n "$_rf_lacks" ]; then
        router_stop "$1" "the image of OpenWrt's own lacks what this router needs to be reached again: ${_rf_lacks% }. By hand, on site"
        return 1
    fi

    if ! web_get "$_rf_url/$_rf_name" "$_rf_d/image"; then
        router_stop "$1" "not fetched: $_rf_url/$_rf_name"
        return 1
    fi

    if [ "$(sha256sum "$_rf_d/image" | cut -d ' ' -f 1)" != "$_rf_sha" ]; then
        router_stop "$1" "the image is not what OpenWrt's list says (its checksum): $_rf_name"
        return 1
    fi

    echo "$_rf_name: fetched, its checksum is right"
    _rf_added=$(sed -n 's/^#rt added //p' "$1/before" | tr '\n' ' ')

    if [ -n "$_rf_added" ]; then
        echo "packages that were added to the router and are gone after this: ${_rf_added% }"
    fi

    router_sh clean >/dev/null 2>&1 || true
    # shellcheck disable=SC2086
    limited $ssh_cmd $h_opts "$h_target" "cat >'${DEPLOY_REMOTE_ROOT:-}/tmp/firmware.bin'" <"$_rf_d/image" 2>/dev/null || true
    rm -f "$_rf_d/image"
    router_sh official "RT_SHA=$_rf_sha" "RT_VERSION=$_rf_to" 2>&1 | tee "$1/prepare" | router_show "$1" || true
}

# router_next SERIES - the release series of OpenWrt after this one that
# is known, supported or not: settings are only taken from one series to
# the one after it. Nothing when it is the newest
# shellcheck disable=SC2317,SC2329
router_next() {
    eol_table | awk -F '\t' -v have="$1" "$awk_newer"'
        $1 == "openwrt" && $2 ~ /^[0-9]+\.[0-9]+$/ && newer($2, have) && (next_ == "" || newer(next_, $2)) { next_ = $2 }
        END { print next_ }'
}

# router_stop DIR WHY - the end for a router that is as it was: a warning
# in the lists, not a failure
# shellcheck disable=SC2317,SC2329
router_stop() {
    echo "==> $h_name: ${o_yellow}not upgraded${o_off}: $2"
    printf '%s: not upgraded, the router is as it was: %s\n' "$h_name" "$2" >>"$1/problem"
    phase_set "$1" "done, not upgraded"
}

# router_backup DIR - a backup of the router now, whatever its preset
# says; false, and why in _rb_why, when there is none
# shellcheck disable=SC2317,SC2329
router_backup() {
    _rb_why=""
    mkdir -p "$1/backup"

    if ! mkdir -p "$(backup_dir)" 2>/dev/null || ! chmod 700 "$(backup_dir)" 2>/dev/null; then
        _rb_why="cannot keep backups in $(backup_dir)"
        return 1
    fi

    # What a backup is told by its options is said here. The deploy that
    # has the host as busy is this one
    _rb_only=$backup_only
    _rb_vols=$backup_volumes
    backup_only=system
    backup_volumes=none
    backup_limit=${job_limit:-0}
    busy_own=1
    backup_dirs >/dev/null
    backup_host "$h_name" "$1/backup"
    busy_own=0
    backup_only=$_rb_only
    backup_volumes=$_rb_vols

    case "$(cat "$1/backup/phase" 2>/dev/null)" in
    done:*) return 0 ;;
    esac

    _rb_why=$(sed 's/^failed: //' "$1/backup/phase" 2>/dev/null)
    return 1
}

# router_wait DIR - after the image was handed over: ask the router every
# 15 s until it answers with another boot id (its answer in DIR/after);
# false when it does not within --reboot-wait minutes
# shellcheck disable=SC2031,SC2317,SC2329
router_wait() {
    _rw_was=$(rt_get "$1/before" bootid)
    _rw_t0=$(date +%s)
    _rw_keep=$ssh_extra
    _rw_limit=${job_limit:-0}
    ssh_extra=$ssh_batch
    # At most 40 s for one try
    job_limit=40
    _rw_ok=1

    while :; do
        sleep "${DEPLOY_WAIT_STEP:-15}"
        _rw_gone=$(($(date +%s) - _rw_t0))

        if [ "$_rw_gone" -ge "${DEPLOY_WAIT_LIMIT_SEC:-$((reboot_wait * 60))}" ]; then
            break
        fi

        phase_set "$1" "flashing and rebooting, gone for $(printf '%d:%02d' $((_rw_gone / 60)) $((_rw_gone % 60)))"
        # The old route and its forward died with the router
        tunnel_close "$h_name"
        rm -f "$stage/routes/$(printf '%s' "$h_name" | tr -c 'A-Za-z0-9._-' '_')"

        if ! host_connect >/dev/null 2>&1; then
            continue
        fi

        if router_sh facts >"$1/after.new" 2>/dev/null && [ -n "$(rt_get "$1/after.new" bootid)" ] &&
            [ "$(rt_get "$1/after.new" bootid)" != "$_rw_was" ]; then
            mv -f "$1/after.new" "$1/after"
            _rw_ok=0
            break
        fi
    done

    ssh_extra=$_rw_keep
    job_limit=$_rw_limit
    return "$_rw_ok"
}

# router_missing DIR - what was up before the upgrade and is not now: the
# network interfaces, and the WireGuard interfaces with a working peer
# shellcheck disable=SC2317,SC2329
router_missing() {
    awk '
        $1 != "#rt" { next }
        $2 == "up" { k = "interface " $3; on = 1 }
        $2 == "wg" { k = "WireGuard " $3 " (no peer has a handshake)"; on = ($4 + 0 > 0) }
        $2 != "up" && $2 != "wg" { next }
        FILENAME == ARGV[1] { if (on) now[k] = 1; next }
        on && !(k in now) { printf "%s%s", (n++ ? ", " : ""), k }' "$1/after" "$1/before"
}

# router_monitor DIR - --gate on a router: a user on it whose keys only
# look (tools/jump-setup.sh with JS_FILES), so that a control center
# without root has it in its overview and its live view, and take its
# backup, which root makes there (autoupgrade-router-backup). It says what it
# changed on the router. When the router is a jump host as well, its keys
# go on forwarding to what is behind it
# shellcheck disable=SC2317,SC2329
router_monitor() {
    _rm_dir=$1

    if [ "$access" = gate ]; then
        router_stop "$_rm_dir" "this takes root on the router"
        return 0
    fi

    phase_set "$_rm_dir" "setting up the look at it"
    _rm_keys=$(gate_keys | awk -F '\t' '$3 != "" { printf "%s%s %s%s", (n++ ? ";" : ""), $3, $4, ($5 == "" || $5 == "-" ? "" : " " $5) }')

    case "$_rm_keys" in
    '')
        router_stop "$_rm_dir" "no key of a control center here yet ($me --gate-keys shows and adds them)"
        return 0
        ;;
    *"'"*)
        router_stop "$_rm_dir" "a quote in a key of the gate"
        return 0
        ;;
    esac

    # shellcheck disable=SC2046
    _rm_open=$(gate_opens "${h_dest1#*@}" $(printf '%s' "$h_alts" | awk '{ sub(/^.*@/, "", $1); print $1 }'))
    _rm_env="JS_USER='${h_gate_user:-$(gate_user_default)}' JS_KEYS='$_rm_keys' JS_OPEN='$_rm_open'"

    if [ -n "${DESTDIR:-}" ]; then
        _rm_env="DESTDIR='$DESTDIR' JS_SERVER='${JS_SERVER:-}' JS_DROPBEAR='${JS_DROPBEAR:-}' $_rm_env"
    fi

    mkdir -p "$_rm_dir/look"
    cp "$top/extras/gate/autoupgrade-gate-router" "$_rm_dir/look/gate"
    cp "$top/extras/gate/autoupgrade-host-watch" "$_rm_dir/look/host-watch"
    cp "$top/extras/gate/autoupgrade-router-backup" "$_rm_dir/look/rpcd-backup"
    host_info_file >"$_rm_dir/look/host-info.sh"
    {
        echo '#!/bin/sh'
        echo '# backup.sh - what root makes of this router for a control center'
        echo '# (written by tools/deploy.sh; see there for what it prints)'
        remote_backup_script
    } >"$_rm_dir/look/backup.sh"
    cp "$top/tools/jump-setup.sh" "$_rm_dir/look/jump-setup.sh"

    # The key of its ssh server goes along, for the control center
    # shellcheck disable=SC2086
    if (cd "$_rm_dir/look" && tar -cf - gate host-watch host-info.sh backup.sh rpcd-backup jump-setup.sh) |
        limited $ssh_cmd $h_opts "$h_target" "set -e
umask 077
t=\$(mktemp -d)
trap 'rm -rf \"\$t\"' EXIT
tar -xf - -C \"\$t\"
$_rm_env JS_FILES=\"\$t\" sh \"\$t/jump-setup.sh\"
r='${DESTDIR:-}'
if [ -f \"\$r/etc/dropbear/dropbear_ed25519_host_key\" ]; then
    k=\$(dropbearkey -y -f \"\$r/etc/dropbear/dropbear_ed25519_host_key\" 2>/dev/null | awk '/^ssh-/ { print \$1 \":\" \$2; exit }')
elif [ -f \"\$r/etc/ssh/ssh_host_ed25519_key.pub\" ]; then
    k=\$(awk 'NR == 1 { print \$1 \":\" \$2 }' \"\$r/etc/ssh/ssh_host_ed25519_key.pub\")
fi
echo \"#hostkey \${k:--}\"" >"$_rm_dir/look.out" 2>&1; then
        grep -v '^#hostkey ' "$_rm_dir/look.out" || true
        _rm_hk=$(sed -n 's/^#hostkey //p' "$_rm_dir/look.out" | head -n 1)

        case "$_rm_hk" in
        ssh-*:*) activation_text "${h_name#*@}" "${h_dest1#*@}" "$h_port" "${h_gate_user:-$(gate_user_default)}" "$_rm_hk" >"$_rm_dir/activation" ;;
        *) echo "the ssh host key of the router was not read: on the control center, $me --host-key-scan ${h_dest1#*@}" ;;
        esac

        if grep -q '^jump: they can take its backup' "$_rm_dir/look.out"; then
            _rm_can="look at it and back it up"
        else
            _rm_can="look at it"
        fi

        echo "==> $h_name: ${o_green}done${o_off}, a control center can $_rm_can, and do nothing else"
        phase_set "$_rm_dir" "done, a control center can $_rm_can"

        if ssh_long "$(refresh_script)" >"$_rm_dir/reply" 2>/dev/null && grep -q '^#router ' "$_rm_dir/reply"; then
            status_of_reply "$_rm_dir/reply" >"$_rm_dir/status"
        fi
    else
        cat "$_rm_dir/look.out"
        router_stop "$_rm_dir" "the look at it was not set up: $(tail -n 1 "$_rm_dir/look.out")"
    fi
}

# router_watch DIR - --set WG_WATCH=yes|no (and WG_WATCH_...) on a router:
# the WireGuard watchdog there, by tools/router-watch.sh, which says what
# it changed on the router. The other settings are those of a program a
# router does not have. False when it did not work
# shellcheck disable=SC2317,SC2329
router_watch() {
    _rg_dir=$1
    _rg_env=""
    _rg_not=""

    for _rg_f in "$stage/raw/settings"/*; do
        [ -f "$_rg_f" ] || continue
        _rg_v=$(cat "$_rg_f")

        case "$_rg_v" in
        *[!A-Za-z0-9_.,\ -]*) _rg_v="?" ;;
        esac

        case "${_rg_f##*/}" in
        WG_WATCH) _rg_env="$_rg_env RW_WATCH='$_rg_v'" ;;
        WG_WATCH_INTERFACES) _rg_env="$_rg_env RW_INTERFACES='$_rg_v'" ;;
        WG_WATCH_STALE) _rg_env="$_rg_env RW_STALE='$_rg_v'" ;;
        WG_WATCH_ACTION) _rg_env="$_rg_env RW_ACTION='$_rg_v'" ;;
        *) _rg_not="$_rg_not ${_rg_f##*/}" ;;
        esac
    done

    if [ -n "$_rg_not" ]; then
        echo "==> $h_name: not for a router:$_rg_not"
    fi

    if [ -z "$_rg_env" ]; then
        return 0
    fi

    if [ "$access" = gate ]; then
        echo "==> $h_name: ${o_yellow}not changed${o_off}: the WireGuard watchdog of a router takes root on it: from a machine that has it, not through the gate"
        printf '%s: the WireGuard watchdog was not changed: that takes root on the router\n' "$h_name" >>"$_rg_dir/problem"
        phase_set "$_rg_dir" "done, not changed: it takes root on the router"
        return 1
    fi

    phase_set "$_rg_dir" "setting up the WireGuard watchdog"
    mkdir -p "$_rg_dir/watch"
    cp "$top/extras/wg-watch/wg-watch" "$top/tools/router-watch.sh" "$_rg_dir/watch/"

    # shellcheck disable=SC2086
    if (cd "$_rg_dir/watch" && tar -cf - wg-watch router-watch.sh) |
        limited $ssh_cmd $h_opts "$h_target" "set -e
t=\$(mktemp -d)
trap 'rm -rf \"\$t\"' EXIT
tar -xf - -C \"\$t\"
ROOT='${DEPLOY_REMOTE_ROOT:-}'$_rg_env sh \"\$t/router-watch.sh\" \"\$t/wg-watch\"" >"$_rg_dir/watch.out" 2>&1; then
        cat "$_rg_dir/watch.out"
    else
        cat "$_rg_dir/watch.out"
        _rg_why=$(tail -n 1 "$_rg_dir/watch.out" | sed 's/^router-watch: //')
        echo "==> $h_name: ${o_yellow}not changed${o_off}: ${_rg_why:-the router did not answer}"
        printf '%s: the WireGuard watchdog was not set up: %s\n' "$h_name" "${_rg_why:-the router did not answer}" >>"$_rg_dir/problem"
        phase_set "$_rg_dir" "done, the WireGuard watchdog was not set up"
        return 1
    fi

    if ssh_long "$(refresh_script)" >"$_rg_dir/reply" 2>/dev/null && grep -q '^#router ' "$_rg_dir/reply"; then
        status_of_reply "$_rg_dir/reply" >"$_rg_dir/status"
    fi

    if grep -q '^router: nothing of the WireGuard watchdog' "$_rg_dir/watch.out"; then
        echo "==> $h_name: ${o_green}done${o_off}, without the WireGuard watchdog"
        phase_set "$_rg_dir" "done, without the WireGuard watchdog"
    else
        echo "==> $h_name: ${o_green}done${o_off}, the WireGuard watchdog looks at its tunnels every minute"
        phase_set "$_rg_dir" "done, the WireGuard watchdog is on"
    fi
}

# router_deploy DIR - a router in a deploy or a run: nothing is installed
# on it but the WireGuard watchdog, when that is asked for. With --run its image is made and tried out, with
# reboot-if-needed it is flashed as well, with release-upgrade it is one
# of the next series. A backup comes first, always. The checks, the build
# and the flash are steps of tools/router.sh; what may not go wrong is
# looked at between them, and after it
# shellcheck disable=SC2317,SC2329
router_deploy() {
    _ro_dir=$1
    : >"$_ro_dir/router"
    echo 0 >"$_ro_dir/rc"

    if [ "$uninstall" = 1 ]; then
        echo "==> $h_name: an OpenWrt router, autoupgrade was never on it (--set WG_WATCH=no takes the WireGuard watchdog away)"
        phase_set "$_ro_dir" "done, a router: nothing to remove"
        return 0
    fi

    if [ -n "${gate_env:-}" ] && [ "$run_now" != 1 ]; then
        router_monitor "$_ro_dir"
        return 0
    fi

    if [ -d "$stage/raw/settings" ]; then

        if ! router_watch "$_ro_dir" || [ "$run_now" != 1 ]; then
            return 0
        fi
    fi

    if [ "$run_now" != 1 ]; then
        echo "==> $h_name: an OpenWrt router, nothing is installed on it (a run upgrades it: u tries the new image out, b flashes it)"
        phase_set "$_ro_dir" "done, a router: nothing to install"
        return 0
    fi

    if [ "$access" = gate ]; then
        router_stop "$_ro_dir" "flashing takes root on the router: from a machine that has it, not through the gate"
        return 0
    fi

    # One that did not come back: the others stay as they are
    if [ -f "$stage/router.lost" ]; then
        router_stop "$_ro_dir" "$(cat "$stage/router.lost") did not come back, so no other router is touched now"
        return 0
    fi

    phase_set "$_ro_dir" "asking the router"

    if ! router_facts "$_ro_dir"; then
        router_stop "$_ro_dir" "it did not say how it is: $(tail -n 1 "$_ro_dir/err" 2>/dev/null)"
        return 0
    fi

    _ro_have=$(rt_get "$_ro_dir/before" release)
    _ro_series=${_ro_have%.*}
    _ro_next=0
    _ro_key=b
    echo "$(rt_get "$_ro_dir/before" model), OpenWrt $_ro_have, kernel $(rt_get "$_ro_dir/before" kernel)"

    case "$_ro_have" in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *)
        router_stop "$_ro_dir" "OpenWrt $_ro_have is no release but a snapshot or an own build: upgraded by hand"
        return 0
        ;;
    esac

    case " $run_flags " in
    *" --release-upgrade "*)
        eol_fetch >/dev/null 2>&1 || true
        _ro_to=$(router_next "$_ro_series")

        if [ -n "$_ro_to" ]; then
            echo "to the next release series: $_ro_to"
            _ro_series=$_ro_to
            _ro_next=1
            _ro_key=B
        else
            echo "no newer release series than $_ro_series is known: upgraded within it"
        fi
        ;;
    esac

    case " $run_flags " in
    *" --dry-run "*)
        phase_set "$_ro_dir" "looking for what is newer"

        if router_old "$_ro_have"; then
            eol_fetch >/dev/null 2>&1 || true
            echo "the newest release of $_ro_series: $(router_newest "$_ro_series" | grep . || echo "not known")"
            phase_set "$_ro_dir" "done, looked only"
            return 0
        fi

        router_sh prepare RT_DRY=1 "RT_SERIES=$_ro_series" "RT_NEXT=$_ro_next" 2>&1 | tee "$_ro_dir/prepare" | router_show "$_ro_dir" || true
        phase_set "$_ro_dir" "done, looked only"
        return 0
        ;;
    esac

    # The backup, before anything is changed on the router
    phase_set "$_ro_dir" "backup"

    if ! router_backup "$_ro_dir"; then
        router_stop "$_ro_dir" "no upgrade without a backup: $_rb_why"
        return 0
    fi

    # The backup closed the way it came
    if ! host_connect; then
        router_stop "$_ro_dir" "not reached any more after the backup"
        return 0
    fi

    phase_set "$_ro_dir" "building and checking the image"

    # The queue of the build server can be long. tools/router.sh gives up
    # when nothing moves, this only ends a connection that hangs
    _ro_limit=$job_limit

    if [ "$job_limit" -gt 0 ] && [ "$job_limit" -lt 25200 ]; then
        job_limit=25200
    fi

    if router_old "$_ro_have"; then
        eol_fetch >/dev/null 2>&1 || true

        if ! router_official "$_ro_dir" "$_ro_series" "$_ro_have"; then
            job_limit=$_ro_limit
            return 0
        fi
    else
        router_sh prepare "RT_SERIES=$_ro_series" "RT_NEXT=$_ro_next" 2>&1 | tee "$_ro_dir/prepare" | router_show "$_ro_dir" || true
    fi

    job_limit=$_ro_limit

    case "$(rt_get "$_ro_dir/prepare" result)" in
    ready) ;;
    nothing)
        echo "==> $h_name: ${o_green}nothing newer${o_off}: OpenWrt $_ro_have with the newest packages of $_ro_series"
        phase_set "$_ro_dir" "done, nothing newer"
        return 0
        ;;
    refused\ *)
        router_stop "$_ro_dir" "$(rt_get "$_ro_dir/prepare" result | sed 's/^refused //')"
        return 0
        ;;
    *)
        router_stop "$_ro_dir" "the check of the image did not end (the connection, or a time limit)"
        return 0
        ;;
    esac

    # The image is kept here: what was flashed can be flashed again
    _ro_new=$(rt_get "$_ro_dir/prepare" version | tr -c -d 'A-Za-z0-9._~+-')
    _ro_sha=$(rt_get "$_ro_dir/prepare" sha | tr -c -d 'a-f0-9')
    _ro_img=$(router_images "$h_name")
    phase_set "$_ro_dir" "fetching the image"
    mkdir -p "$_ro_img" && chmod 700 "$_ro_img"

    if ! router_sh image >"$_ro_img/.incoming" 2>"$_ro_dir/err" || [ "$(sha256sum "$_ro_img/.incoming" | cut -d ' ' -f 1)" != "$_ro_sha" ]; then
        rm -f "$_ro_img/.incoming"
        router_sh clean >/dev/null 2>&1 || true
        router_stop "$_ro_dir" "the image could not be kept in $_ro_img (is there room?)"
        return 0
    fi

    _ro_file="openwrt-$_ro_new-$(date -u +%Y%m%d-%H%M%S).bin"
    mv -f "$_ro_img/.incoming" "$_ro_img/$_ro_file"
    # The newest two: names in the order of their time, not of a version
    find "$_ro_img" -type f -name 'openwrt-*.bin' | awk '{ t = $0; sub(/\.bin$/, "", t); print substr(t, length(t) - 14) "\t" $0 }' |
        sort -r | tail -n +3 | cut -f 2 | while IFS= read -r _ro_f; do
        rm -f "$_ro_f"
    done
    echo "the image is kept in $_ro_img/$_ro_file"

    case " $run_flags " in
    *" --reboot-if-needed "*) ;;
    *)
        router_sh clean >/dev/null 2>&1 || true
        echo "==> $h_name: ${o_green}ready${o_off}: the router takes the image of OpenWrt $_ro_new (it has $_ro_have). Nothing was flashed: $_ro_key does that"
        phase_set "$_ro_dir" "done, OpenWrt $_ro_new can be flashed ($_ro_key)"
        return 0
        ;;
    esac

    phase_set "$_ro_dir" "flashing"
    echo "flashing OpenWrt $_ro_new; the router reboots by itself and is gone for some minutes"
    router_sh flash "RT_SHA=$_ro_sha" >"$_ro_dir/flash" 2>&1 || true
    router_show "$_ro_dir" <"$_ro_dir/flash"

    case "$(rt_get "$_ro_dir/flash" result)" in
    refused\ *)
        router_stop "$_ro_dir" "$(rt_get "$_ro_dir/flash" result | sed 's/^refused //')"
        return 0
        ;;
    flashing) ;;
    *)
        router_stop "$_ro_dir" "the router was not told to flash: the connection ended before that"
        return 0
        ;;
    esac

    if ! router_wait "$_ro_dir"; then
        printf '%s\n' "$h_name" >"$stage/router.lost"
        echo "==> $h_name: ${o_red}not back after the flash${o_off}: its backup is in $(backup_host_dir "$h_name"), the image in $_ro_img" >&2
        printf '%s: not back after the flash: look at it on site. Its backup is in %s, the image in %s\n' \
            "$h_name" "$(backup_host_dir "$h_name")" "$_ro_img" >>"$_ro_dir/problem"
        phase_set "$_ro_dir" "done, not back after the flash"
        echo 1 >"$_ro_dir/rc"
        return 0
    fi

    _ro_now=$(rt_get "$_ro_dir/after" release)
    echo "$h_name is back, with OpenWrt $_ro_now"

    # Two slots for the system: a new one that does not start falls back
    # to the old one without a word
    if [ "$_ro_now" != "$_ro_new" ]; then
        printf '%s: the upgrade failed: it rebooted into OpenWrt %s again, not %s (a router with two slots goes back to the old one when the new one does not start)\n' \
            "$h_name" "$_ro_now" "$_ro_new" >>"$_ro_dir/problem"
        echo "==> $h_name: ${o_red}still OpenWrt $_ro_now${o_off} after the flash" >&2
        phase_set "$_ro_dir" "done, but still OpenWrt $_ro_now"
        echo 1 >"$_ro_dir/rc"
    else
        # What was up before has some minutes to come up again
        phase_set "$_ro_dir" "back, waiting for its network"
        _ro_t0=$(date +%s)

        while _ro_miss=$(router_missing "$_ro_dir") && [ -n "$_ro_miss" ] &&
            [ $(($(date +%s) - _ro_t0)) -lt "${DEPLOY_ROUTER_SETTLE:-180}" ]; do
            sleep "${DEPLOY_WAIT_STEP:-15}"

            if router_sh facts >"$_ro_dir/after.new" 2>/dev/null && [ -n "$(rt_get "$_ro_dir/after.new" bootid)" ]; then
                mv -f "$_ro_dir/after.new" "$_ro_dir/after"
            fi
        done

        if [ -n "$_ro_miss" ]; then
            printf '%s: upgraded to OpenWrt %s, but not up as before: %s\n' "$h_name" "$_ro_new" "$_ro_miss" >>"$_ro_dir/problem"
            echo "==> $h_name: ${o_yellow}upgraded to OpenWrt $_ro_new, not up as before: $_ro_miss${o_off}"
        else
            echo "==> $h_name: ${o_green}upgraded${o_off} from OpenWrt $_ro_have to $_ro_new, its network is up as before"
            _ro_more=$(router_next "${_ro_new%.*}")

            if [ -n "$_ro_more" ]; then
                echo "the next step is OpenWrt $_ro_more: look that all works as it should, wifi too, then B again"
            fi
        fi

        phase_set "$_ro_dir" "done, OpenWrt $_ro_have -> $_ro_new"
    fi

    # How it is now, for the overview
    if ssh_long "$(refresh_script)" >"$_ro_dir/reply" 2>/dev/null && grep -q '^#router ' "$_ro_dir/reply"; then
        status_of_reply "$_ro_dir/reply" >"$_ro_dir/status"
    fi
}

# deploy_host NAME DIR - deploy to one host (deploy_host_do), the host
# marked as busy meanwhile. Left out while its backup goes on: a deploy
# or an upgrade would change what is being copied
# shellcheck disable=SC2317,SC2329
deploy_host() {

    case "$(backup_queue_marks)" in
    *" $1=now "*)
        echo "==> $1: left out: its backup goes on; nothing is changed on it until that is done (the overview: v)"
        printf '%s: left out: its backup goes on (again when it is done)\n' "$1" >"$2/problem"
        echo 1 >"$2/rc"
        phase_set "$2" "left out (its backup goes on)"
        return 0
        ;;
    esac

    if pass_busy "$1"; then
        echo "==> $1: left out: another control center fetches its backup now; nothing is changed on it until that is done"
        printf '%s: left out: another control center fetches its backup now (again when it is done)\n' "$1" >"$2/problem"
        echo 1 >"$2/rc"
        phase_set "$2" "left out (its backup is fetched)"
        return 0
    fi

    mkdir -p "$(host_busy_dir)"
    _dhb_f="$(host_busy_dir)/$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
    # The job's own shell: what kill -0 asks
    sh -c 'echo "$PPID"' >"$_dhb_f"
    deploy_host_do "$@" || true
    rm -f "$_dhb_f"
}

# awk_live ARGS... - awk that takes each line as it comes. mawk, the awk of
# Debian and Ubuntu, waits for a full buffer unless told not to, and what a
# host says and the step it is at would show only when it is done
awk_live() {

    case "$(awk -W version 2>&1 </dev/null | sed -n 1p)" in
    mawk*) awk -W interactive "$@" ;;
    *) awk "$@" ;;
    esac
}

# deploy_host_do NAME DIR - deploy to one host: the output on stdout, what
# it does now in DIR/phase; DIR/rc, DIR/status and DIR/problem for the end
# shellcheck disable=SC2317,SC2329
deploy_host_do() {
    _dh_dir=$2
    host_resolve "$1"
    host=$h_name
    echo "==> $(host_label)"
    : >"$_dh_dir/hostline"
    rm -f "$_dh_dir/sched" "$_dh_dir/notify.rc"
    : >"$_dh_dir/checkline"
    echo 1 >"$_dh_dir/rc"
    phase_set "$_dh_dir" connecting

    if ! host_connect; then
        echo "==> $host: ${o_red}FAILED${o_off} (no tunnel)" >&2
        deploy_log "$host" "$action" FAILED "$_dh_dir"
        phase_set "$_dh_dir" "FAILED (no tunnel)"
        return 0
    fi

    # An OpenWrt router: another image instead of an install
    if host_is_router "$h_name"; then
        router_deploy "$_dh_dir"
        tunnel_close "$h_name"
        return 0
    fi

    _sb_word=""

    # A release upgrade: the snapshot a guest cannot take itself, first
    case " $run_flags " in
    *" --release-upgrade "*)
        if [ "$run_now" = 1 ] && [ "$uninstall" = 0 ]; then
            phase_set "$_dh_dir" "snapshot"
            snapshot_before
        fi
        ;;
    esac

    # Through the gate: the snapshots taken, told with the install
    _dh_snap_word=""

    if [ -n "${_sb_word:-}" ]; then
        _dh_snap_word=" snapshot=$_sb_word"
    fi

    _dh_start=$(date +%s)
    # --gate: the restricted user of this host
    _dh_gate_user=""

    if [ -n "${gate_env:-}" ]; then
        _dh_gate_user=" HD_GATE_USER='${h_gate_user:-$(gate_user_default)}'"

        # A jump host: what its gate forwards to for the hosts behind it
        # shellcheck disable=SC2046
        _dh_open=$(gate_opens "${h_dest1#*@}" $(printf '%s' "$h_alts" | awk '{ sub(/^.*@/, "", $1); print $1 }'))

        case "$_dh_open" in
        *[!A-Za-z0-9.:,_-]*) echo "$h_name: its gate forwards nowhere: an address behind it has a character no address has ($_dh_open)" >&2 ;;
        ?*) _dh_gate_user="$_dh_gate_user HD_GATE_OPEN='$_dh_open'" ;;
        esac
    fi

    # A guest of a Xen dom0: what that dom0 loads itself, as it said when
    # it was last asked; the guest keeps such kernels as packaged
    _dh_dom0=$(awk -F '\t' -v n="$h_name" '$1 == n { print $2 " " $3 " " $4; exit }' "$stage/xen.dom0" 2>/dev/null || true)
    _dh_dom0_word=""

    _dh_dom0_env=""

    if [ -n "$_dh_dom0" ]; then
        _dh_dom0_env=" HD_XEN_DOM0='$_dh_dom0'"

        if [ "${gate_dom0:-0}" = 1 ]; then
            _dh_dom0_word=" dom0=$(printf '%s' "$_dh_dom0" | tr ' ' ':')"
        fi
    fi

    # The output is shown as it comes, the "#host" and "#phase" lines kept
    # aside; the exit status of ssh is kept in a file, a pipe would lose it
    # The single quotes are the program of awk_live
    # shellcheck disable=SC2016
    {
        # shellcheck disable=SC2086
        if [ "$access" = gate ]; then
            # The signed build as it came, the settings as text, and
            # what to do in words: the host checks all three
            if (cd "$stage/gate" && tar -cf - build.tar build.tar.sig settings) |
                limited $ssh_cmd $h_opts "$h_target" "install $gate_words host=$(tag_safe "$(tag_host "$h_name")") fqdn=$(tag_safe "${h_name#*@}") address=$(tag_safe "${h_dest#*@}")$_dh_dom0_word$_dh_snap_word" 2>"$_dh_dir/gate.err"; then
                echo 0 >"$_dh_dir/ssh.rc"
            else
                echo "$?" >"$_dh_dir/ssh.rc"
                cat "$_dh_dir/gate.err"
            fi
        elif (cd "$stage" && tar -cf - dist etc tools deploy extras) |
            limited $ssh_cmd $h_opts "$h_target" "AU_TAG_HOST='$(tag_safe "$(tag_host "$h_name")")' AU_TAG_FQDN='$(tag_safe "${h_name#*@}")' AU_TAG_ADDRESS='$(tag_safe "${h_dest#*@}")'$_dh_gate_user$_dh_dom0_env
$remote_script"; then
            echo 0 >"$_dh_dir/ssh.rc"
        else
            echo "$?" >"$_dh_dir/ssh.rc"
        fi
    } | awk_live -v f="$_dh_dir/hostline" -v c="$_dh_dir/checkline" -v p="$_dh_dir/phase" -v rr="$_dh_dir/run.rc" \
        -v rb="$_dh_dir/run.rebooting" -v rd="$_dh_dir/run.delayed" -v bi="$_dh_dir/bootid" -v rl="$_dh_dir/run.log" -v hv="$_dh_dir/have" \
        -v xw="$_dh_dir/xennet.warn" -v sc="$_dh_dir/sched" -v inf="$_dh_dir/info" -v nr="$_dh_dir/notify.rc" \
        -v gt="$_dh_dir/gate" -v ir="$_dh_dir/isrouter" \
        -v g="$o_green" -v y="$o_yellow" -v r="$o_red" -v off="$o_off" \
        -v ver="$version" -v rev="$gitrev" '
        # A tag in its colour
        function tag(line, t, col) {
            match(line, "\\[" t "\\]")
            return substr(line, 1, RSTART - 1) col "[" t "]" off substr(line, RSTART + RLENGTH)
        }

        /^#host / { print > f; next }
        /^#router/ { print > ir; close(ir); next }
        /^#gate / { sub(/^#gate /, ""); print > gt; close(gt); next }
        /^#sched / { sub(/^#sched /, ""); print > sc; close(sc); next }
        /^#info / { sub(/^#info /, ""); gsub(/\t/, ""); print > inf; close(inf); next }
        /^#phase running autoupgrade/ { inrun = 1 }
        /^#phase / { sub(/^#phase /, ""); print > p; close(p); next }

        /^#bootid / { print $2 > bi; close(bi); next }

        # The Xen network helpers: their warnings count as problems
        /^Xen network$/ { xn = 1 }
        /^$/ || /^Checks after/ { xn = 0 }
        xn && /^  \[warn\]/ { print > xw }

        # The run reboots the host: the connection may end with it. Its log
        # tells where the post-boot report will be
        inrun && /^Result: REBOOTING/ {
            print 1 > rb
            close(rb)

            if (match($0, /Log: [^ ]+/)) {
                print substr($0, RSTART + 5, RLENGTH - 5) > rl
                close(rl)
            }
        }

        # A reboot that waits a while first: it can still be cancelled
        inrun && /To cancel the reboot: autoupgrade --cancel-reboot/ {
            print (match($0, /in [0-9]+ min/) ? substr($0, RSTART + 3, RLENGTH - 7) : "-") > rd
            close(rd)
        }

        /^#check / { sub(/^#check /, ""); print > c; next }
        /^#run-rc / { print $2 > rr; close(rr); next }
        /^#notify-rc / { print $2 > nr; close(nr); next }

        # The version on the host before this deploy: green the same as
        # this build, yellow another one, red none
        /^#installed / {
            build = ver (rev != "" ? " (" rev ")" : "")
            print ($2 == "-" ? "-" : $2 ($3 != "" ? " (" $3 ")" : "")) > hv
            close(hv)

            if ($2 == "-") {
                print "on the host: " r "not installed" off ", deploying " build
            } else {
                have = $2 ($3 != "" ? " (" $3 ")" : "")

                if (have == build)
                    print "on the host: " g have off ", the same as this build"
                else
                    print "on the host: " y have off ", deploying " build
            }

            fflush()
            next
        }

        off != "" && /^ *\[ok\]/ { $0 = tag($0, "ok", g) }
        off != "" && /^ *\[warn\]/ { $0 = tag($0, "warn", y) }
        off != "" && /^ *\[FAIL\]/ { $0 = tag($0, "FAIL", r) }

        off != "" && /^ *Result: / {
            col = g

            if ($0 ~ /, [1-9][0-9]* warning|Result: REBOOT/)
                col = y

            if ($0 ~ /ACTION NEEDED|Result: FAILED|Result: [1-9][0-9]* failure/)
                col = r

            match($0, /Result: .*/)
            $0 = substr($0, 1, RSTART - 1) col substr($0, RSTART) off
        }

        { print; fflush() }'

    # Hosts whose check found problems, for the summary at the end
    _dh_check=$(cat "$_dh_dir/checkline")

    case "$_dh_check" in
    "" | "0 failure(s), 0 warning(s)."*) ;;
    *". Log: "*)
        printf '%s: %s, log on the host: %s\n' "$host" "${_dh_check%%. Log:*}" "${_dh_check##*. Log: }" >"$_dh_dir/problem"
        ;;
    *) printf '%s: %s\n' "$host" "$_dh_check" >"$_dh_dir/problem" ;;
    esac

    if [ -s "$_dh_dir/xennet.warn" ]; then
        printf '%s: Xen network: %s warning(s)\n' "$host" "$(wc -l <"$_dh_dir/xennet.warn" | tr -d ' ')" >>"$_dh_dir/problem"
    fi

    # --test-notify that did not get through
    if [ -s "$_dh_dir/notify.rc" ] && [ "$(cat "$_dh_dir/notify.rc")" != 0 ]; then
        printf '%s: test notification failed (exit %s), autoupgrade --test-notify on the host shows why\n' \
            "$host" "$(cat "$_dh_dir/notify.rc")" >>"$_dh_dir/problem"
    fi

    # A router that was not known as one yet: nothing was put on it, and
    # what it answers to a refresh is kept, so the next time it is known
    if [ -s "$_dh_dir/isrouter" ]; then
        : >"$_dh_dir/router"
        echo 0 >"$_dh_dir/rc"
        ssh_long "$(refresh_script)" >"$_dh_dir/reply" 2>/dev/null || true

        if grep -q '^#router ' "$_dh_dir/reply"; then
            status_of_reply "$_dh_dir/reply" >"$_dh_dir/status"
        fi

        # A run waits for the next time: a router has its place at the end
        # of one. A deploy goes on: with --gate the look at it is set up
        if [ "$run_now" = 1 ]; then
            echo "==> $host: an OpenWrt router: nothing was installed on it. It is known as one from now on: run it again"
            phase_set "$_dh_dir" "done, a router: known as one now, run it again"
        else
            router_deploy "$_dh_dir"
        fi

        tunnel_close "$host"
        return 0
    fi

    _dh_rc=$(cat "$_dh_dir/ssh.rc")
    _dh_took=$(($(date +%s) - _dh_start))

    if [ "$_dh_rc" = 0 ]; then
        deploy_log "$host" "$action" ok "$_dh_dir"
        echo 0 >"$_dh_dir/rc"

        if [ -s "$_dh_dir/run.rc" ]; then
            # Installed, then the run: its outcome in words
            _dh_run=$(cat "$_dh_dir/run.rc")
            _dh_said=$(o_green="" o_yellow="" o_red="" o_off="" run_meaning "$_dh_run")
            echo "==> $host: ${o_green}done${o_off}, autoupgrade: $(run_meaning "$_dh_run")"
            phase_set "$_dh_dir" "done, autoupgrade: $_dh_said"

            case "$_dh_run" in
            0 | 10 | 20) ;;
            30) printf '%s: autoupgrade: %s\n' "$host" "$_dh_said" >>"$_dh_dir/problem" ;;
            *)
                printf '%s: autoupgrade: %s\n' "$host" "$_dh_said" >>"$_dh_dir/problem"
                echo 1 >"$_dh_dir/rc"
                ;;
            esac
        else
            echo "==> $host: ${o_green}done${o_off}"
            phase_set "$_dh_dir" "done"
        fi
    elif [ -s "$_dh_dir/run.rebooting" ]; then
        # Installed, and the run said REBOOTING before the connection went
        # (a Xen driver domain or the shutdown takes the network along)
        deploy_log "$host" "$action" ok "$_dh_dir"
        echo 0 >"$_dh_dir/rc"
        echo "==> $host: ${o_green}done${o_off}, autoupgrade: ${o_green}rebooting${o_off} (the connection ended with the shutdown)"
        phase_set "$_dh_dir" "done, autoupgrade: rebooting"
        _dh_rc=0
    elif [ "${job_limit:-0}" -gt 0 ] && [ "$_dh_took" -ge "$job_limit" ]; then
        echo "==> $host: ${o_red}FAILED${o_off}, timed out after ${job_limit}s" >&2
        deploy_log "$host" "$action" FAILED "$_dh_dir"
        phase_set "$_dh_dir" "timed out"
    else
        tunnel_report
        echo "==> $host: ${o_red}FAILED${o_off}" >&2
        deploy_log "$host" "$action" FAILED "$_dh_dir"
        phase_set "$_dh_dir" FAILED
    fi

    # "wait": the host reboots, its post-boot report is the end of it
    if [ "$_dh_rc" = 0 ] && [ -s "$_dh_dir/run.rebooting" ] && [ "$run_wait" = 1 ]; then
        run_wait_host "$_dh_dir"
    fi

    # A host that has the program now, in the status cache
    if [ "$_dh_rc" = 0 ]; then
        _dh_state=ok
        _dh_ver="$version${gitrev:+ ($gitrev)}"

        if [ "$uninstall" = 1 ]; then
            _dh_state=none
            _dh_ver=-
        fi

        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$host" "$(utc_now)" "$_dh_state" "$_dh_ver" \
            "$(host_describe "$(head -n 1 "$_dh_dir/hostline")")" "$(cat "$_dh_dir/sched" 2>/dev/null || echo -)" \
            "$(cat "$_dh_dir/info" 2>/dev/null || echo -)" >"$_dh_dir/status"
    fi

    # --gate: the text that adds this host on the control center
    if [ "$_dh_rc" = 0 ] && [ -s "$_dh_dir/gate" ]; then
        _dh_gate=$(cat "$_dh_dir/gate")
        _dh_hk=$(printf '%s\n' "$_dh_gate" | sed -n 's/.* hostkey=\([^ ]*\).*/\1/p')

        if [ -n "$_dh_hk" ] && [ "$_dh_hk" != - ]; then
            activation_text "${host#*@}" "${h_dest1#*@}" "$h_port" \
                "$(printf '%s\n' "$_dh_gate" | sed -n 's/^user=\([^ ]*\).*/\1/p')" "$_dh_hk" >"$_dh_dir/activation"
        fi
    fi

    tunnel_close "$host"
}

# Colours for the check results on a terminal: tags green, yellow and red,
# the result line in the colour of the outcome
o_green=""
o_yellow=""
o_red=""
o_off=""

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ] || [ "${DEPLOY_COLOR:-}" = always ]; then
    o_esc=$(printf '\033')
    o_green="${o_esc}[32m"
    o_yellow="${o_esc}[33m"
    o_red="${o_esc}[31m"
    o_off="${o_esc}[0m"
fi

# --list: the latest entry of every host in the log, the ones whose last
# successful action removed autoupgrade marked as such
deploy_list() {
    _ls_file=$(deploy_log_file)
    _ls_build="$(cat "$top/VERSION" 2>/dev/null)"
    # The revision as build.sh records it (no git: nogit)
    _ls_rev=$(top_rev)
    _ls_build="$_ls_build${_ls_rev:+ ($_ls_rev)}"

    hosts_names >"$stage/names"

    if [ ! -s "$_ls_file" ] && [ ! -s "$stage/names" ]; then
        echo "No deployments noted yet ($_ls_file)."
        return 0
    fi

    if [ ! -f "$_ls_file" ]; then
        : >"$stage/empty.log"
        _ls_file="$stage/empty.log"
    fi

    printf '%-24s %-20s %-18s %-7s %-18s %s\n' HOST "LAST RUN" ACTION RESULT VERSION SYSTEM

    # One line per host, the latest run, in the order they were last run;
    # hosts of the hosts file never deployed to at the end
    # The version: green this checkout's, yellow an older one, red removed
    # or not installed
    awk -F '\t' -v build="$_ls_build" -v g="$o_green" -v y="$o_yellow" -v r="$o_red" -v off="$o_off" \
        -v nf="$stage/names" '
        FILENAME == nf { if (!($1 in want)) { want[$1] = 1; names[++n] = $1 }; next }
        { last[$2] = $0; order[$2] = NR }
        END {
            for (h in last) {
                split(last[h], f, "\t")
                state = f[4]
                if (f[3] == "uninstall" && f[4] == "ok") state = "removed"
                col = (state == "removed" ? r : (f[5] == build ? g : y))
                printf "%09d\t%-24s %-20s %-18s %-7s %s%-18s%s %s\n", order[h], h, f[1], f[3], state, col, f[5], off, f[6]
            }
            for (i = 1; i <= n; i++)
                if (!(names[i] in last))
                    printf "%09d\t%-24s %-20s %-18s %-7s %s%-18s%s\n", 999999999, names[i], "-", "-", "-", r, "not installed", off
        }' "$stage/names" "$_ls_file" | sort -s -k1,1 | sed 's/^[0-9]*\t//'
    echo
    echo "Every run: $_ls_file"
}

# The status cache: the latest known state of every host, from --refresh
# and from each deploy. One line per host: name, time (UTC), state (ok,
# none, unreachable), version, system, schedule, the "#info" line.
# status.cache in the state directory, DEPLOY_STATUS
# moves it; a staged test install (DESTDIR) only uses it with DEPLOY_STATUS
status_file() {
    printf '%s' "${DEPLOY_STATUS:-$state_dir/status.cache}"
}

# status_used - true when the status cache is read and written
status_used() {
    [ -z "${DESTDIR:-}" ] || [ -n "${DEPLOY_STATUS:-}" ]
}

# top_rev - the revision builds here record: the git commit, or the one an
# installed copy was built from
top_rev() {
    if [ -f "$top/REVISION" ]; then
        cat "$top/REVISION"
    else
        git -C "$top" rev-parse --short HEAD 2>/dev/null || echo nogit
    fi
}

# awk: newer(A, B) - true when the version A ("0.9.26 (17ae2fc)") is
# above B, number by number. A host with a newer version than the build
# that is deployed from here is not one with an older version
awk_newer='
function newer(a, b,    x, y, i, n, m) {
    sub(/ .*/, "", a)
    sub(/ .*/, "", b)
    n = split(a, x, ".")
    m = split(b, y, ".")

    for (i = 1; i <= n || i <= m; i++) {
        if (x[i] + 0 > y[i] + 0)
            return 1

        if (x[i] + 0 < y[i] + 0)
            return 0
    }

    return 0
}'

# version_newer A B - the same for the shell
version_newer() {
    awk -v a="$1" -v b="$2" "$awk_newer"'BEGIN { exit !newer(a, b) }'
}

# checkout_build - the version that a deploy from here installs, as a
# build records it: this checkout's, or through the gate, where the
# signed build in use is what gets installed, that build's (worked out
# once in a run)
checkout_build() {
    if [ "$access" = gate ]; then
        if [ ! -f "$stage/build.ref" ]; then
            (
                build_current
                # shellcheck disable=SC2046
                set -- $(build_stamp "$signed_build")
                printf '%s (%s)' "$1" "$2"
            ) >"$stage/build.ref.new" 2>/dev/null || : >"$stage/build.ref.new"
            mv -f "$stage/build.ref.new" "$stage/build.ref"
        fi

        if [ -s "$stage/build.ref" ]; then
            cat "$stage/build.ref"
            return 0
        fi
    fi

    printf '%s (%s)' "$(cat "$top/VERSION" 2>/dev/null)" "$(top_rev)"
}

# utc_now - the time as the log and the cache keep it
utc_now() {
    date -u '+%Y-%m-%d %H:%M UTC'
}

# status_merge ROOT - the status lines of the jobs under ROOT into the
# cache. An unreachable host keeps the version, system, schedule and the
# host's times last seen. A host that stops its guests to reboot keeps the
# guests it had, and one that went down before it said how it is all of it
status_merge() {
    routes_merge

    if ! status_used; then
        return 0
    fi

    cat "$1"/*/status >"$stage/status.new" 2>/dev/null || true

    if [ ! -s "$stage/status.new" ]; then
        return 0
    fi

    _sm_file=$(status_file)
    mkdir -p "$(dirname "$_sm_file")"
    touch "$_sm_file"
    awk -F '\t' -v OFS='\t' -v old="$_sm_file" -v now="$(date +%s)" '
        # One value of an "#info" line
        function val(line, k,    t) {
            t = " " line " "
            if (match(t, " " k "=[^ ]*"))
                return substr(t, RSTART + length(k) + 2, RLENGTH - length(k) - 2)
            return ""
        }
        # The "#info" line with the value v for k
        function put(line, k, v,    t) {
            t = " " line " "
            if (!match(t, " " k "=[^ ]*"))
                return line " " k "=" v
            t = substr(t, 1, RSTART) k "=" v substr(t, RSTART + RLENGTH)
            return substr(t, 2, length(t) - 2)
        }
        # near(a, b) - the same boot: its time may be a second off when the
        # clock was set
        function near(a, b) {
            return a ~ /^[0-9]+$/ && b ~ /^[0-9]+$/ && a - b < 60 && b - a < 60
        }
        # stopping(line) - it runs, or it ended by rebooting the host less
        # than an hour ago: guests that are missing now were stopped for it
        function stopping(line,    r) {
            r = val(line, "run")
            return val(line, "running") == 1 || (r ~ /^[0-9]+:REBOOTING/ && now - r < 3600)
        }
        FILENAME == old {
            if (!($1 in row))
                name[++n] = $1
            row[$1] = $0
            next
        }
        {
            if ($3 == "unreachable" && ($1 in row)) {
                split(row[$1], o, "\t")
                $4 = o[4]
                $5 = o[5]
                $6 = o[6]
                $7 = o[7]
            } else if ($3 != "unreachable") {
                $8 = ""
                # A run that rebooted the host: the connection went before
                # it said how it is. What was known of it stays until it
                # answers again (its version is the new one)
                if (($1 in row) && $3 == "ok" && ($7 == "" || $7 == "-")) {
                    split(row[$1], o, "\t")
                    if (o[7] != "" && o[7] != "-") {
                        $7 = o[7]
                        if ($5 == "" || $5 == "-")
                            $5 = o[5]
                        if ($6 == "" || $6 == "-")
                            $6 = o[6]
                    }
                }
                # Asked while it stops its guests to reboot, still in the
                # same boot: they are its guests all the same, and what
                # they use there (domus= and deps=)
                if (($1 in row) && stopping($7)) {
                    split(row[$1], o, "\t")
                    was = val(o[7], "domus")
                    if (was != "" && was != "-" && near(val($7, "boot"), val(o[7], "boot"))) {
                        $7 = put($7, "domus", was)
                        was = val(o[7], "deps")
                        $7 = put($7, "deps", was == "" ? "-" : was)
                        was = val(o[7], "splan")
                        if (was != "")
                            $7 = put($7, "splan", was)
                        was = val(o[7], "offs")
                        if (was != "")
                            $7 = put($7, "offs", was)
                    }
                }
                # The size of the logs at an earlier answer goes along
                # (logkb0= and logat0=), to say how fast they grow: the
                # answer before this one, or the one that had with it
                # when that is less than half an hour old
                if (($1 in row) && val($7, "logkb") ~ /^[0-9]+$/) {
                    split(row[$1], o, "\t")
                    was = val(o[7], "logat")
                    if (was ~ /^[0-9]+$/ && val(o[7], "logkb") ~ /^[0-9]+$/ && (val($7, "logat") - was >= 1800 || val(o[7], "logat0") !~ /^[0-9]+$/))
                        $7 = $7 " logkb0=" val(o[7], "logkb") " logat0=" was
                    else if (val(o[7], "logat0") ~ /^[0-9]+$/)
                        $7 = $7 " logkb0=" val(o[7], "logkb0") " logat0=" val(o[7], "logat0")
                    # And a point a day of the last week (logh=AT:KIB,...):
                    # an hour of growing says little where logs are
                    # rotated, what they gain over a week has that in it
                    lh = val(o[7], "logh")
                    ln = split(lh, lp, ",")
                    last = (ln > 0) ? lp[ln] : ""
                    sub(/:.*/, "", last)
                    if (was ~ /^[0-9]+$/ && val(o[7], "logkb") ~ /^[0-9]+$/ && (ln == 0 || was - last >= 72000))
                        lh = lh (lh == "" ? "" : ",") was ":" val(o[7], "logkb")
                    ln = split(lh, lp, ",")
                    lh = ""
                    for (li = 1; li <= ln; li++) {
                        last = lp[li]
                        sub(/:.*/, "", last)
                        if (lp[li] ~ /^[0-9]+:[0-9]+$/ && val($7, "logat") - last <= 691200 && ln - li < 10)
                            lh = lh (lh == "" ? "" : ",") lp[li]
                    }
                    if (lh != "")
                        $7 = $7 " logh=" lh
                }
            }
            if (!($1 in row))
                name[++n] = $1
            row[$1] = $0
        }
        END { for (i = 1; i <= n; i++) print row[name[i]] }' "$_sm_file" "$stage/status.new" >"$_sm_file.tmp"
    mv "$_sm_file.tmp" "$_sm_file"
}

# status_table NAME... - for each host: name, time, state, version, system,
# where it is known from (cache, log, or "-" when it is not known), the
# schedule and the "#info" fields ("-" when not known)
status_table() {
    printf '%s\n' "$@" >"$stage/st.names"
    : >"$stage/st.cache"
    : >"$stage/st.log"

    if status_used && [ -f "$(status_file)" ]; then
        cp "$(status_file)" "$stage/st.cache"
    fi

    if [ -f "$(deploy_log_file)" ]; then
        cp "$(deploy_log_file)" "$stage/st.log"
    fi

    awk -F '\t' -v OFS='\t' -v nf="$stage/st.names" -v cf="$stage/st.cache" -v lf="$stage/st.log" '
        FILENAME == nf { name[++n] = $1; next }
        FILENAME == cf { c[$1] = $0; next }
        FILENAME == lf { if ($4 == "ok") l[$2] = $0; next }
        END {
            for (i = 1; i <= n; i++) {
                h = name[i]
                if (h in c) {
                    split(c[h], f, "\t")
                    print f[1], f[2], f[3], f[4], f[5], "cache", (f[6] == "" ? "-" : f[6]), (f[7] == "" ? "-" : f[7]), f[8]
                } else if (h in l) {
                    split(l[h], f, "\t")
                    print h, f[1], (f[3] == "uninstall" ? "none" : "ok"), f[5], f[6], "log", "-", "-", ""
                } else {
                    print h, "-", "unknown", "-", "-", "-", "-", "-", ""
                }
            }
        }' "$stage/st.names" "$stage/st.cache" "$stage/st.log"
}

# status_show NAME... - the overview: the version of each host in its
# colour (green this checkout's, yellow an older one, red not installed,
# unreachable or unknown) as last known, not asked now
status_show() {
    _ss_build=$(checkout_build)
    status_table "$@" >"$stage/ss.rows"
    hosts_tree "$@" >"$stage/ss.tree"

    # In the order of the tree, a host under its dom0 indented
    awk -F '\t' -v OFS='\t' -v rf="$stage/ss.rows" '
        FILENAME == rf { row[$1] = $0; next }
        {
            ind = ""
            for (i = 0; i < $2; i++)
                ind = ind "  "
            if ($1 == "group")
                print "#group", ind "[" $4 "]"
            else if ($1 == "guest")
                print "#guest", ind $4
            else if ($4 in row)
                print ind, row[$4]
        }' "$stage/ss.rows" "$stage/ss.tree" >"$stage/ss.lines"

    # The HOST column as wide as its longest name (at least 20)
    awk -F '\t' -v build="$_ss_build" -v g="$o_green" -v y="$o_yellow" -v r="$o_red" \
        -v off="$o_off" '
        FNR == NR {
            n = ($1 ~ /^#/ ? length($2) : length($1) + length($2))
            if (n > w)
                w = n
            next
        }
        FNR == 1 {
            if (w < 20)
                w = 20
            fmt = "%-" w "s"
            printf fmt " %-18s %-24s %-21s %s\n", "HOST", "VERSION", "DAILY RUN (HOST TIME)", "AS OF", "SYSTEM"
        }
        $1 == "#group" { print $2; next }
        $1 == "#guest" { printf fmt " %-18s %-24s %-21s %s\n", $2, "-", "-", "-", "guest, not in the hosts file"; next }
        {
            ind = $1
            $0 = substr($0, length(ind) + 2)
            ver = $4
            col = (ver == build ? g : y)
            sys = $5
            when = $2 ($6 == "log" ? " *" : "")
            if ($3 == "none") { ver = "not installed"; col = r }
            # OpenWrt has no version of autoupgrade to compare
            if ($3 == "router") col = g
            if ($3 == "unknown") { ver = "unknown"; col = r; sys = "" }
            if ($3 == "unreachable") {
                sys = "last seen: " ($4 == "-" || $4 == "" ? "never" : $4 (sys != "" && sys != "-" ? ", " sys : ""))
                ver = "unreachable"
                col = r
            }
            sched = $7
            scol = ""
            if ((sched == "none" || sched == "unknown") && $3 != "router")
                scol = y
            if ($3 == "none" || $3 == "unknown" || $3 == "router")
                sched = "-"
            printf fmt " %s%-18s%s %s%-24s%s %-21s %s\n", ind $1, col, ver, off, scol, sched, (scol != "" ? off : ""), when, sys
        }' "$stage/ss.lines" "$stage/ss.lines"
    echo
    echo "Cached state, not asked now ($(status_file)); * from the deployment log."
    echo "--refresh asks every host again (also for a schedule shown as -)."
}

# phase_set DIR TEXT - what the job in DIR is doing now
phase_set() {
    printf '%s\n' "$2" >"$1/phase.tmp"
    mv "$1/phase.tmp" "$1/phase"
}

# limited CMD... - CMD, ended after $job_limit seconds when that is set
# (parallel runs, where nothing can ask for a password)
limited() {
    if [ "${job_limit:-0}" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
        timeout "$job_limit" "$@"
    else
        "$@"
    fi
}

# stall_limited FILE... -- COMMAND... - COMMAND, given up (exit 124) only
# when the FILEs (what it writes, what it says of how far it is) have not
# grown for BACKUP_STALL seconds (deploy.conf, 900), or after a day: a
# large backup over a slow line takes as long as it takes, one that hangs
# does not
# shellcheck disable=SC2317,SC2329
stall_limited() {
    _sl_files=""

    while [ $# -gt 0 ] && [ "$1" != "--" ]; do
        _sl_files="$_sl_files
$1"
        shift
    done

    shift
    _sl_stall=$(conf_number BACKUP_STALL 900 60 86400)
    _sl_flag=$(mktemp "${TMPDIR:-/tmp}/autoupgrade-stall.XXXXXX")
    rm -f "$_sl_flag"
    "$@" &
    _sl_pid=$!

    # The watch, in a process of its own: this one waits for COMMAND (what
    # is waited for is gone at once, kill -0 then says so)
    (
        _sl_last=-1
        _sl_same=0
        _sl_all=0

        while kill -0 "$_sl_pid" 2>/dev/null; do
            sleep 5
            _sl_all=$((_sl_all + 5))
            _sl_b=0

            while IFS= read -r _sl_f; do

                if [ -n "$_sl_f" ] && [ -f "$_sl_f" ]; then
                    _sl_b=$((_sl_b + $(file_bytes "$_sl_f" || echo 0)))
                fi
            done <<EOF
$_sl_files
EOF

            if [ "$_sl_b" = "$_sl_last" ]; then
                _sl_same=$((_sl_same + 5))
            else
                _sl_same=0
                _sl_last=$_sl_b
            fi

            if [ "$_sl_same" -ge "$_sl_stall" ] || [ "$_sl_all" -ge 86400 ]; then
                : >"$_sl_flag"
                kill "$_sl_pid" 2>/dev/null || true
                break
            fi
        done
    ) &
    _sl_watch=$!
    wait "$_sl_pid" && _sl_rc=0 || _sl_rc=$?
    kill "$_sl_watch" 2>/dev/null || true
    wait "$_sl_watch" 2>/dev/null || true

    if [ -f "$_sl_flag" ]; then
        rm -f "$_sl_flag"
        return 124
    fi

    return "$_sl_rc"
}

# board_rows - how many status lines fit: the terminal less a few lines
# of what was said before (24 lines when nobody knows)
board_rows() {
    _br=$(stty size 2>/dev/null | cut -d ' ' -f 1)

    case "$_br" in
    "" | *[!0-9]*) _br=${LINES:-24} ;;
    esac

    case "$_br" in
    "" | *[!0-9]*) _br=24 ;;
    esac

    if [ "$_br" -gt 9 ]; then
        echo $((_br - 4))
    else
        echo 5
    fi
}

# board_show - the output of the jobs that ended ($stage/board.done) and
# the status lines of board_text in the place of the status lines on the
# terminal. Nothing is cleared first: a line that is the same is left as
# it is, one that changed is written over, so nothing flashes. Only when
# a job ended, and its output pushes the lines down, all are written
board_show() {
    printf '%s' "$board_text" >"$stage/board.new"
    [ -f "$stage/board.old" ] || : >"$stage/board.old"
    [ -f "$stage/board.done" ] || : >"$stage/board.done"
    awk -v up="$board_n" '
        FILENAME == ARGV[1] { old[++n] = $0; next }
        FILENAME == ARGV[2] { said[++d] = $0; next }
        { new[++m] = $0 }
        END {
            if (up > 0)
                printf "\033[%dA", up

            for (i = 1; i <= d; i++)
                printf "\r%s\033[K\n", said[i]

            for (i = 1; i <= m; i++) {
                if (d == 0 && i <= up && i <= n && new[i] == old[i])
                    printf "\033[1B"
                else
                    printf "\r%s\033[K\n", new[i]
            }

            # Fewer lines than before: what is left of them below
            if (d + m < up)
                printf "\033[J"
        }' "$stage/board.old" "$stage/board.done" "$stage/board.new"
    board_n=$(wc -l <"$stage/board.new" | tr -d ' ')
    mv -f "$stage/board.new" "$stage/board.old"
    : >"$stage/board.done"
}

# board_draw ROOT TOTAL - a line for each host still running or queued, in
# board_text (board_tty=1), no more of them than board_max, the rest as
# a number; without a terminal each change of what a host does is printed
# as a line of its own
board_draw() {
    board_text=""
    _bd_i=1
    _bd_c=0
    _bd_more=0
    _bd_now=$(date +%s)

    while [ "$_bd_i" -le "$2" ]; do
        _bd_d="$1/$_bd_i"
        _bd_i=$((_bd_i + 1))

        if [ -f "$_bd_d/shown" ]; then
            continue
        fi

        # No more lines than fit: a board taller than the terminal could
        # not be written over line by line
        if [ "$board_tty" = 1 ] && [ "$_bd_c" -ge $((${board_max:-20} - 1)) ]; then
            _bd_more=$((_bd_more + 1))
            continue
        fi

        _bd_p=$(cat "$_bd_d/phase" 2>/dev/null)

        if [ "$board_tty" = 1 ]; then
            _bd_c=$((_bd_c + 1))
            _bd_t=""

            if [ -f "$_bd_d/start" ]; then
                _bd_s=$((_bd_now - $(cat "$_bd_d/start")))
                _bd_t=$(printf '%d:%02d' $((_bd_s / 60)) $((_bd_s % 60)))
            fi

            # shellcheck disable=SC2059
            board_text="$board_text$(printf "  %-${jobs_w:-20}s %-22s %s" "$(cat "$_bd_d/name")" "$_bd_p" "$_bd_t")
"
        elif [ -n "$_bd_p" ] && [ "$_bd_p" != queued ] && [ "$_bd_p" != "$(cat "$_bd_d/shownphase" 2>/dev/null)" ]; then
            printf '  [%s] %s\n' "$(cat "$_bd_d/name")" "$_bd_p"
            printf '%s\n' "$_bd_p" >"$_bd_d/shownphase"
        fi
    done

    if [ "$_bd_more" -gt 0 ]; then
        board_text="$board_text  ... and $_bd_more more
"
    fi
}

# host_waves NAME... - the names in the order runs may go, a line per
# wave: a host only after every one of them under it (a dom0 after its
# guests, as the overview has them), the rest in the first wave
host_waves() {
    hosts_tree "$@" | awk -F '\t' '
        $1 == "host" {
            n++
            h[n] = $3
            np = split($5, p, " ")
            par[n] = ""
            for (i = np; i >= 1; i--)
                if (p[i] !~ /^(group|guest):/) {
                    par[n] = p[i]
                    break
                }
        }
        END {
            for (i = 1; i <= n; i++)
                w[h[i]] = 1
            # The tree lists a host before the ones under it: from the end,
            # a parent is at least one wave after each of its own
            for (i = n; i >= 1; i--)
                if (par[i] != "" && w[par[i]] < w[h[i]] + 1)
                    w[par[i]] = w[h[i]] + 1
            for (i = 1; i <= n; i++)
                if (w[h[i]] > max)
                    max = w[h[i]]
            for (k = 1; k <= max; k++) {
                line = ""
                for (i = 1; i <= n; i++)
                    if (w[h[i]] == k)
                        line = line (line == "" ? "" : " ") h[i]
                print line
            }
        }'
}

# router_waves NAME... - the waves of these hosts (on stdin) with the
# routers taken out and put last, each in a wave of its own: the network
# of the others goes through them, and one that does not come back stops
# the next. A router that others of the hosts file are reached through
# comes after those that are not
router_waves() {
    routers_among "$@" >"$stage/rw.routers"
    hosts_lines >"$stage/rw.lines" 2>/dev/null || : >"$stage/rw.lines"
    awk -v rf="$stage/rw.routers" -v lf="$stage/rw.lines" '
        function addr(s) {
            sub(/^.*@/, "", s)
            sub(/:[0-9]+$/, "", s)
            return s
        }
        FILENAME == rf { r[$1] = 1; order[++nr] = $1; next }
        FILENAME == lf {
            at[$1] = addr($2)
            for (i = 3; i <= NF; i++)
                if ($i ~ /^alt=/)
                    at[$1] = at[$1] " " addr(substr($i, 5))
                else if ($i ~ /^(alt-)?via=/) {
                    v = $i
                    sub(/^[^=]*=/, "", v)
                    c = split(v, hop, ",")
                    for (k = 1; k <= c; k++)
                        jump[addr(hop[k])] = 1
                }
            next
        }
        # jumps NAME - whether others are reached through it, by any of the
        # addresses it has
        function jumps(name,    a, m, j) {
            m = split(at[name], a, " ")
            for (j = 1; j <= m; j++)
                if (a[j] in jump)
                    return 1
            return 0
        }
        {
            line = ""
            for (i = 1; i <= NF; i++)
                if (!($i in r))
                    line = line (line == "" ? "" : " ") $i
            if (line != "")
                print line
        }
        END {
            for (pass = 0; pass < 2; pass++)
                for (i = 1; i <= nr; i++)
                    if (jumps(order[i]) == pass)
                        print order[i]
        }' "$stage/rw.routers" "$stage/rw.lines" -
}

# jobs_progress ROOT TOTAL DONE - for DEPLOY_PROGRESS: "DONE TOTAL PERCENT
# ETA RATE" (PERCENT of all of it, the hosts weighted by the bytes they
# plan to fetch; ETA in seconds or -; RATE the bytes a second of all that
# come now), then a line per host still at work.
# One that fetches a file: NAME, STEP, PERCENT of the file, SIZES, PERCENT
# of the host, BYTES a second, ETA of the file in seconds, N/M (the file
# among the parts the host takes)
jobs_progress() {
    _jp_now=$(date +%s)
    : >"$1/.hosts"
    : >"$1/.lines"
    _jp_i=1

    while [ -d "$1/$_jp_i" ]; do
        _jp_d=$1/$_jp_i
        _jp_i=$((_jp_i + 1))
        _jp_w=-

        if [ -s "$_jp_d/weight" ]; then
            read -r _jp_w <"$_jp_d/weight" || true
        fi

        if [ -f "$_jp_d/end" ]; then
            printf '%s\t100\t0\t-\t-\tend\n' "$_jp_w" >>"$1/.hosts"
            continue
        fi

        if [ ! -f "$_jp_d/start" ]; then
            printf '%s\t0\t0\t-\t-\twait\n' "$_jp_w" >>"$1/.hosts"
            continue
        fi

        # A job that says which file it fills: how far it is in percent
        # (of the bytes that are to come, or as the host says it on its
        # error output) and how fast
        _jp_f=""
        _jp_b=""
        _jp_t=""
        _jp_p=""
        _jp_u=""

        if [ -f "$_jp_d/watch" ]; then
            _jp_f=$(cat "$_jp_d/watch")

            if [ -f "$_jp_f" ]; then
                _jp_b=$(file_bytes "$_jp_f")
            fi

            if [ -s "$_jp_d/total" ]; then
                _jp_t=$(cat "$_jp_d/total")
            fi

            if [ -f "$_jp_d/pcent" ]; then
                _jp_p=$(tail -c 400 "$(cat "$_jp_d/pcent")" 2>/dev/null | tr '\r' '\n' | sed -n 's/.*Completed: *\([0-9]*\)[0-9.]*%.*/\1/p' | tail -n 1)
                # What partclone says the volume has in use, in bytes: what
                # it takes, in place of the guess of the plan
                _jp_u=$(head -c 4000 "$(cat "$_jp_d/pcent")" 2>/dev/null | tr '\r' '\n' | awk '
                    /Space in use:/ { for (i = 1; i < NF; i++) if ($i == "=") u = $(i + 1) }
                    /Block size:/ { b = $3 }
                    END { if (u > 0 && b > 0) printf "%.0f", u * b }')
            fi
        fi

        : >>"$_jp_d/plan"
        : >>"$_jp_d/parts"
        : >>"$_jp_d/rate"
        awk -F '\t' -v now="$_jp_now" -v b="$_jp_b" -v t="$_jp_t" -v pp="$_jp_p" -v u="$_jp_u" -v w="$_jp_f" -v hw="$_jp_w" \
            -v cur="$(cat "$_jp_d/cur" 2>/dev/null)" -v name="$(cat "$_jp_d/name")" -v phase="$(cat "$_jp_d/phase" 2>/dev/null)" \
            -v rf="$_jp_d/rate" -v hf="$1/.hosts" '
            function size(x) {
                if (x >= 1073741824)
                    return sprintf("%.2fG", x / 1073741824)
                if (x >= 1048576)
                    return sprintf("%.1fM", x / 1048576)
                if (x >= 1024)
                    return sprintf("%dK", x / 1024)
                return sprintf("%dB", x)
            }
            FILENAME == ARGV[1] { plan[++np] = $1; wt[$1] = $2; tot += $2; next }
            FILENAME == ARGV[2] { done[$1] = 1; next }
            FILENAME == ARGV[3] { split($0, q, " "); next }
            END {
                for (i = 1; i <= 8; i++)
                    if (q[i] == "-")
                        q[i] = ""
                p = pp
                if (p == "" && t > 0 && b != "") {
                    p = int(b * 100 / t)
                    if (p > 99)
                        p = 99
                }
                # Bytes and percent a second: what is shown follows the
                # newest more (once a second at most); the time left is by
                # the mean since the file started, as the speed comes and
                # goes. A new file (fewer bytes than before) starts both
                r = q[3]
                pr = q[4]
                t0 = q[1]
                b0 = q[2]
                p0 = q[5]
                ts = q[6]
                bs = q[7]
                ps = q[8]
                if (t0 == "" || (b != "" && b0 != "" && b + 0 < b0 + 0)) {
                    r = ""
                    pr = ""
                    t0 = now
                    b0 = b
                    p0 = p
                    ts = now
                    bs = b
                    ps = p
                } else if (now - t0 >= 1) {
                    dt = now - t0
                    if (b != "" && b0 != "") {
                        r1 = (b - b0) / dt
                        r = (r == "" ? r1 : 0.3 * r1 + 0.7 * r)
                    }
                    if (p != "" && p0 != "") {
                        p1 = (p - p0) / dt
                        pr = (pr == "" ? p1 : 0.3 * p1 + 0.7 * pr)
                    }
                    t0 = now
                    b0 = b
                    p0 = p
                }
                printf "%s %s %s %s %s %s %s %s\n", t0, (b0 == "" ? "-" : b0), (r == "" ? "-" : r), (pr == "" ? "-" : pr), (p0 == "" ? "-" : p0), \
                    (ts == "" ? "-" : ts), (bs == "" ? "-" : bs), (ps == "" ? "-" : ps) > rf
                # The means since the file started (3 s at least)
                rm = ""
                pm = ""
                if (ts != "" && now - ts >= 3) {
                    if (b != "" && bs != "")
                        rm = (b - bs) / (now - ts)
                    if (p != "" && ps != "")
                        pm = (p - ps) / (now - ts)
                }
                eta = ""
                if (t > 0 && b != "" && rm > 0)
                    eta = int((t - b) / rm)
                else if (p != "" && pm > 0)
                    eta = int((100 - p) / pm)
                if (eta != "" && eta < 0)
                    eta = 0
                # The host: the parts done and the one going on, weighted by
                # their bytes; the one going on by what it really has once
                # that is known (the size it comes to, what partclone has
                # in use), and what comes after it
                hp = 0
                file = ""
                ra = 0
                if (cur in wt) {
                    cs = (t > 0 ? t : (u > 0 ? u : wt[cur]))
                    tot += cs - wt[cur]
                    wt[cur] = cs
                }
                for (i = 1; i <= np; i++)
                    if (!(plan[i] in done) && plan[i] != cur)
                        ra += wt[plan[i]]
                if (tot > 0) {
                    d = 0
                    n = 0
                    for (i = 1; i <= np; i++) {
                        x = plan[i]
                        if (x in done) {
                            d += wt[x]
                            n++
                        } else if (x == cur && p != "")
                            d += wt[x] * p / 100
                    }
                    hp = d * 100 / tot
                    if (hp > 99)
                        hp = 99
                    file = (n < np ? n + 1 : np) "/" np
                }
                printf "%s\t%s\t%d\t%.0f\t%s\trun\t%d\n", (tot > 0 ? tot : hw), hp, (r == "" || r < 0 ? 0 : r), ra, (eta == "" ? "-" : eta), (rm == "" || rm < 0 ? 0 : rm) >> hf
                if (w == "") {
                    print name
                    exit
                }
                sz = (b == "" ? "" : (t > 0 ? size(b) " of " size(t) : size(b) " here"))
                printf "%s\t%s\t%s\t%s\t%d\t%s\t%s\t%s\n", name, phase, p, sz, hp, (r == "" ? "" : int(r)), eta, file
            }' "$_jp_d/plan" "$_jp_d/parts" "$_jp_d/rate" >>"$1/.lines"
    done

    : >>"$1/.rate"
    awk -F '\t' -v now="$_jp_now" -v done="$3" -v total="$2" -v rf="$1/.rate" '
        FILENAME == ARGV[1] {
            n++
            w[n] = $1
            f[n] = $2
            ra[n] = $4
            fe[n] = $5
            st[n] = $6
            R += $3
            RM += $7
            if ($1 != "-") {
                kw += $1
                k++
            }
            next
        }
        FILENAME == ARGV[2] { split($0, q, " "); next }
        END {
            # A host whose plan is not known yet weighs as the others do
            m = (k > 0 ? kw / k : 1)
            for (i = 1; i <= n; i++) {
                x = (w[i] == "-" ? m : w[i])
                W += x
                D += x * f[i] / 100
            }
            pc = (W > 0 ? D * 100 / W : 0)
            pr = q[3]
            if (q[1] == "" || q[1] == "-") {
                q[1] = now
                q[2] = pc
                pr = "-"
            } else if (now - q[1] >= 1) {
                p1 = (pc - q[2]) / (now - q[1])
                pr = (pr == "-" ? p1 : 0.2 * p1 + 0.8 * pr)
                q[1] = now
                q[2] = pc
            }
            printf "%s %s %s\n", q[1], q[2], pr > rf
            eta = (pr != "-" && pr > 0 ? int((100 - pc) / pr) : "-")
            # By bytes, when they come: the file each host is at as its own
            # time left says, what comes after it and the hosts not started
            # at the mean speed of the files going on
            left = 0
            fmax = 0
            known = 1
            for (i = 1; i <= n; i++) {
                if (st[i] == "wait")
                    left += (w[i] == "-" ? m : w[i])
                else if (st[i] == "run") {
                    left += ra[i] + 0
                    if (fe[i] == "-")
                        known = 0
                    else if (fe[i] + 0 > fmax)
                        fmax = fe[i] + 0
                }
            }
            if (RM > 0 && known)
                eta = int(fmax + left / RM)
            printf "%s %s %d %s %d\n", done, total, pc, eta, R
        }' "$1/.hosts" "$1/.rate"
    cat "$1/.lines"
}

# jobs_run ROOT FUNC NAME... - FUNC NAME DIR for every name, $jobs at a
# time, each in its own directory under ROOT. The output of a host is shown
# whole when it ends; meanwhile a status line per host says what it does
# jobs_width NAME... - jobs_w: the name column of the lines about these
# hosts, as wide as the longest name and at least 20
jobs_width() {
    jobs_w=20

    for _jw_name in "$@"; do

        if [ "${#_jw_name}" -gt "$jobs_w" ]; then
            jobs_w=${#_jw_name}
        fi
    done
}

# jobs_ended DIR RC - the job of DIR is over, whatever ended it
# shellcheck disable=SC2317,SC2329
jobs_ended() {
    if [ -d "$1" ] && [ ! -f "$1/end" ]; then

        if [ "$2" != 0 ]; then
            echo FAILED >"$1/phase"
        fi

        : >"$1/end"
    fi
}

jobs_run() {
    _jr_root=$1
    _jr_func=$2
    shift 2
    _jr_total=$#
    _jr_i=0
    jobs_width "$@"

    for _jr_name in "$@"; do
        _jr_i=$((_jr_i + 1))
        mkdir -p "$_jr_root/$_jr_i"
        printf '%s\n' "$_jr_name" >"$_jr_root/$_jr_i/name"
        echo queued >"$_jr_root/$_jr_i/phase"
    done

    _jr_next=1
    _jr_running=0
    _jr_done=0
    board_n=0
    board_tty=0
    : >"$stage/board.old"
    _jr_shown=""

    # DEPLOY_BOARD=1: drawn into a file too, for a terminal that shows it
    if { [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; } || [ "${DEPLOY_BOARD:-}" = 1 ]; then
        board_tty=1
    fi

    while :; do

        while [ "$_jr_running" -lt "$jobs" ] && [ "$_jr_next" -le "$_jr_total" ]; do
            _jr_d="$_jr_root/$_jr_next"
            date +%s >"$_jr_d/start"
            (
                # One that ends by itself (a line of the hosts file that is
                # wrong) has ended too: without the mark it is waited for
                # without end
                trap 'jobs_ended "$_jr_d" $?' EXIT
                "$_jr_func" "$(cat "$_jr_d/name")" "$_jr_d" >"$_jr_d/out" 2>&1 </dev/null
                : >"$_jr_d/end"
            ) &
            echo "$!" >>"$stage/pids"
            _jr_next=$((_jr_next + 1))
            _jr_running=$((_jr_running + 1))
        done

        _jr_i=1
        _jr_ended=""
        : >"$stage/board.done"

        # Hosts that ended, their output in full above the status lines:
        # gathered first, and put there with the lines in one go
        while [ "$_jr_i" -le "$_jr_total" ]; do
            _jr_d="$_jr_root/$_jr_i"
            _jr_i=$((_jr_i + 1))

            if [ -f "$_jr_d/end" ] && [ ! -f "$_jr_d/shown" ]; then
                _jr_ended=1
                "${jobs_show:-jobs_show_out}" "$_jr_d" >>"$stage/board.done"
                : >"$_jr_d/shown"
                _jr_running=$((_jr_running - 1))
                _jr_done=$((_jr_done + 1))
            fi
        done

        # Where it stands, for whoever watches (the overview)
        if [ -n "${DEPLOY_PROGRESS:-}" ] && jobs_progress "$_jr_root" "$_jr_total" "$_jr_done" >"$DEPLOY_PROGRESS.new" 2>/dev/null; then
            mv -f "$DEPLOY_PROGRESS.new" "$DEPLOY_PROGRESS" 2>/dev/null || true
        fi

        # And who is at work on what, for its list of the hosts of a run
        if [ -n "${DEPLOY_RESULTS:-}" ] && [ "${jobs_show:-}" = deploy_show ]; then
            jobs_live "$_jr_root" "$_jr_total"
        fi

        # Without a terminal: what the hosts that ended said, as it is
        if [ "$board_tty" != 1 ] && [ -n "$_jr_ended" ]; then
            cat "$stage/board.done"
        fi

        if [ "$_jr_done" -ge "$_jr_total" ]; then

            # The last of it, and the status lines off the terminal
            if [ "$board_tty" = 1 ]; then
                board_text=""
                board_show
            fi

            break
        fi

        if [ "$board_tty" = 1 ]; then
            board_max=$(board_rows)
        fi

        board_draw "$_jr_root" "$_jr_total"

        # Only what changed is written, in its place
        if [ "$board_tty" = 1 ] && { [ -n "$_jr_ended" ] || [ "$board_text" != "$_jr_shown" ]; }; then
            board_show
            _jr_shown=$board_text
        fi

        sleep 0.3 2>/dev/null || sleep 1
    done

    wait
}

# jobs_show_out DIR - a finished job: its whole output
# shellcheck disable=SC2317,SC2329
jobs_show_out() {
    cat "$1/out"
}

# phase_color PHASE - the colour for how a host ended
phase_color() {
    case "$1" in
    *"action needed"* | *"no post-boot report"*) printf '%s' "$o_yellow" ;;
    *"autoupgrade: failed"* | *"already running"* | *"not back"* | *"BOOT PROBLEM"* | *"BOOT FELL BACK"*) printf '%s' "$o_red" ;;
    done* | "up to date") printf '%s' "$o_green" ;;
    *) printf '%s' "$o_red" ;;
    esac
}

# deploy_problems OUT - the [FAIL] and [warn] items of a host's output with
# the lines that belong to them, and where the reports' logs are
# shellcheck disable=SC2317,SC2329
deploy_problems() {
    sed "s/$(printf '\033')\\[[0-9;]*m//g" "$1" | awk '
        /^ *\[(FAIL|warn)\]/ { print "    " substr($0, index($0, "[")); item = 1; next }
        item && /^           / { sub(/^ */, ""); print "           " $0; next }
        { item = 0 }
        /^ *Result: .*Log: / { sub(/.*Log: /, ""); print "    log on the host: " $0 }'
}

# deploy_show DIR - a finished deploy: one line, the problems found by the
# check or the run come after all hosts; the whole output when the deploy
# failed or -v was given
# shellcheck disable=SC2317,SC2329
deploy_show() {
    _ds_phase=$(cat "$1/phase")
    _ds_name=$(cat "$1/name")

    # A deploy that did not get through: a red line with the last thing
    # it said; everything it said comes after all hosts (-v: at once)
    case "$verbose $_ds_phase" in
    "1 "*)
        cat "$1/out"
        result_keep "$1" 0 "$_ds_phase" ""
        return 0
        ;;
    *" FAILED"* | *" timed out"*)
        _ds_why=$(sed "s/$(printf '\033')\\[[0-9;]*m//g" "$1/out" | tr -d '\r' | grep -v '^==> ' | sed '/^[[:space:]]*$/d' | tail -n 1 | sed 's/^deploy\.sh: //' | cut -c 1-200)
        # shellcheck disable=SC2059
        printf "  %-${jobs_w:-20}s %s%s%s%s\n" "$_ds_name" "$o_red" "$_ds_phase" "${_ds_why:+: $_ds_why}" "$o_off"
        printf '%s\n' "$1" >>"$stage/deploy.failed"
        result_keep "$1" 2 "$_ds_phase${_ds_why:+: $_ds_why}" "$1/out"
        return 0
        ;;
    esac

    # Not there for a router, on which no version is installed: a failing
    # cat would end the whole run here
    _ds_have=$(cat "$1/have" 2>/dev/null || true)
    _ds_build="$version${gitrev:+ ($gitrev)}"

    # Through the gate: the signed build in use is what was installed
    if [ "$access" = gate ]; then
        _ds_build=$(checkout_build)
    fi

    if [ -f "$1/router" ]; then
        _ds_what=""
    elif [ "$uninstall" = 1 ]; then
        _ds_what="removed"
    elif [ -z "$_ds_have" ] || [ "$_ds_have" = - ]; then
        _ds_what="installed"
    elif [ "$_ds_have" = "$_ds_build" ]; then
        _ds_what="reinstalled"
    else
        _ds_what="updated from $_ds_have"
    fi

    _ds_col=$(phase_color "$_ds_phase")
    _ds_check=$(cat "$1/checkline" 2>/dev/null || true)

    case "$_ds_check" in
    "") ;;
    "0 failure(s), 0 warning(s)."*) _ds_what="$_ds_what, check ok" ;;
    "0 failure(s)"*)
        _ds_what="$_ds_what, check: ${_ds_check%%. Log:*}"
        _ds_col=$o_yellow
        ;;
    "not checked"*)
        _ds_what="$_ds_what, $_ds_check"
        _ds_col=$o_yellow
        ;;
    *)
        _ds_what="$_ds_what, check: ${_ds_check%%. Log:*}"
        _ds_col=$o_red
        ;;
    esac

    # Problems besides the check's: red for failures, yellow for warnings
    if [ -s "$1/problem" ] && [ "$_ds_col" = "$(phase_color "$_ds_phase")" ]; then

        if grep -qE ': [1-9][0-9]* failure|failed|not back|BOOT (PROBLEM|FELL)' "$1/problem"; then
            _ds_col=$o_red
        else
            _ds_col=$o_yellow
        fi
    fi

    if [ -s "$1/xennet.warn" ]; then
        _ds_what="$_ds_what, Xen network: $(wc -l <"$1/xennet.warn" | tr -d ' ') warning(s)"
    fi

    if [ "$(cut -f 2 "$stage/routes/$(printf '%s' "$_ds_name" | tr -c 'A-Za-z0-9._-' '_')" 2>/dev/null)" = alt ]; then
        _ds_what="$_ds_what, alternative route"
    fi

    _ds_what=${_ds_what#, }
    # shellcheck disable=SC2059
    printf "  %-${jobs_w:-20}s %s%s%s%s\n" "$_ds_name" "$_ds_col" "$_ds_phase" "${_ds_what:+, $_ds_what}" "$o_off"

    # For the overview's list of how each host ended: fine (green there),
    # a warning, or a failure, as the line above has it, and for the last
    # two what was found
    if [ -n "${DEPLOY_RESULTS:-}" ]; then
        _ds_sev=0

        case "$_ds_check" in
        "" | "0 failure(s), 0 warning(s)."*) ;;
        "0 failure(s)"* | "not checked"*) _ds_sev=1 ;;
        *) _ds_sev=2 ;;
        esac

        if [ -s "$1/problem" ]; then
            if grep -qE ': [1-9][0-9]* failure|failed|not back|BOOT (PROBLEM|FELL)' "$1/problem"; then
                _ds_sev=2
            elif [ "$_ds_sev" = 0 ]; then
                _ds_sev=1
            fi
        fi

        if [ -s "$1/xennet.warn" ] && [ "$_ds_sev" = 0 ]; then
            _ds_sev=1
        fi

        : >"$stage/result.detail"

        if [ "$_ds_sev" != 0 ]; then
            {
                if [ -s "$1/problem" ]; then
                    cat "$1/problem"
                fi

                deploy_problems "$1/out"

                if [ -s "$1/xennet.warn" ]; then
                    sed 's/^/    /' "$1/xennet.warn"
                fi
            } >"$stage/result.detail"
        fi

        result_keep "$1" "$_ds_sev" "$_ds_phase${_ds_what:+, $_ds_what}" "$stage/result.detail"
    fi
}

# result_id DIR - in r_id what a host of a run is called in its results:
# the directory of its job with the one it is in ("wave-2-1"), so the
# hosts of two waves of one run do not share a number
result_id() {
    r_id=${1%/*}
    r_id=${r_id##*/}-${1##*/}
}

# jobs_live ROOT TOTAL - for the overview's list of a run that goes on
# (DEPLOY_RESULTS): the hosts of ROOT that have not ended, a line each in
# "live": the ID their result will have, the name, run or wait, the step
# it is at and the seconds it has been at work. Read without another
# program: this is done at every look at the jobs
jobs_live() {
    _jl_now=$(date +%s)
    _jl_i=1
    mkdir -p "$DEPLOY_RESULTS"
    : >"$DEPLOY_RESULTS/live.new"

    while [ "$_jl_i" -le "$2" ]; do
        _jl_d="$1/$_jl_i"
        _jl_i=$((_jl_i + 1))

        if [ -f "$_jl_d/end" ]; then
            continue
        fi

        _jl_n=""
        _jl_p=""
        _jl_s=""
        read -r _jl_n <"$_jl_d/name" || true
        result_id "$_jl_d"

        if [ -f "$_jl_d/start" ]; then
            read -r _jl_s <"$_jl_d/start" || true

            # What it says, as it comes, for who looks at this host
            if [ ! -L "$DEPLOY_RESULTS/$r_id.live" ]; then
                ln -s "$_jl_d/out" "$DEPLOY_RESULTS/$r_id.live" 2>/dev/null || true
            fi

            read -r _jl_p <"$_jl_d/phase" 2>/dev/null || true
            printf '%s\t%s\trun\t%s\t%s\n' "$r_id" "$_jl_n" "$_jl_p" "$((_jl_now - ${_jl_s:-$_jl_now}))" >>"$DEPLOY_RESULTS/live.new"
        else
            printf '%s\t%s\twait\t\t0\n' "$r_id" "$_jl_n" >>"$DEPLOY_RESULTS/live.new"
        fi
    done

    mv -f "$DEPLOY_RESULTS/live.new" "$DEPLOY_RESULTS/live" 2>/dev/null || true
}

# result_keep DIR SEVERITY LINE FILE - how a host of a run in the
# background ended, for the overview's list of them (DEPLOY_RESULTS, set
# by the overview): a line in "hosts" (its ID, name, 0 fine, 1 a warning,
# 2 failed, what happened), what there is to say about it in a file by
# its ID, and everything it said in ID.out
# shellcheck disable=SC2317,SC2329
result_keep() {
    if [ -z "${DEPLOY_RESULTS:-}" ]; then
        return 0
    fi

    mkdir -p "$DEPLOY_RESULTS"
    result_id "$1"
    _rk_n=$r_id
    printf '%s\t%s\t%s\t%s\n' "$_rk_n" "$(cat "$1/name")" "$2" "$3" >>"$DEPLOY_RESULTS/hosts"
    sed "s/$(printf '\033')\\[[0-9;]*m//g" "$1/out" 2>/dev/null | tr -d '\r' >"$DEPLOY_RESULTS/$_rk_n.out"
    rm -f "$DEPLOY_RESULTS/$_rk_n.live"

    if [ -n "$4" ] && [ -s "$4" ]; then
        sed "s/$(printf '\033')\\[[0-9;]*m//g" "$4" | tr -d '\r' >"$DEPLOY_RESULTS/$_rk_n"
    fi
}

# jobs_count ROOT - how the hosts ended, counted
jobs_count() {
    _jc_i=1
    : >"$stage/jobs-ends"

    while [ -d "$1/$_jc_i" ]; do

        case "$(cat "$1/$_jc_i/phase")" in
        done*) echo "done" ;;
        "timed out") echo "timed out" ;;
        *) echo failed ;;
        esac >>"$stage/jobs-ends"

        _jc_i=$((_jc_i + 1))
    done

    echo
    printf '%s host(s): %s\n' "$((_jc_i - 1))" "$(sort "$stage/jobs-ends" | uniq -c |
        awk -v g="$o_green" -v r="$o_red" -v off="$o_off" '{ n = $1; $1 = ""; sub(/^ /, ""); printf "%s%s%s %s%s", s, ($0 == "done" ? g : r), n, $0, off; s = ", " }')"
}

# jobs_summary ROOT - one line per host with how it ended, in its colour
jobs_summary() {
    _js_i=1
    echo
    echo "Summary:"

    while [ -d "$1/$_js_i" ]; do
        _js_p=$(cat "$1/$_js_i/phase")
        _js_c=$(phase_color "$_js_p")

        # shellcheck disable=SC2059
        printf "  %-${jobs_w:-20}s %s%s%s\n" "$(cat "$1/$_js_i/name")" "$_js_c" "$_js_p" "$o_off"
        _js_i=$((_js_i + 1))
    done
}

# ssh_why TEXT - the last thing ssh said, with what to do about it where
# that is known
ssh_why() {
    case "$1" in
    *"Host key verification failed"* | *"No ED25519 host key is known"* | *"host key for"*"is unknown"*)
        printf 'host key not known yet: accept it once in a shell to it (s in --center, or %s --configure %s)' "$me" "$h_name"
        ;;
    *"REMOTE HOST IDENTIFICATION HAS CHANGED"* | *"Host key for"*"has changed"*)
        printf 'its host key changed: if that is expected, ssh-keygen -R it, then accept the new one'
        ;;
    *"Permission denied"*)
        printf '%s: is your key in its authorized_keys (and the user right)?' "${1%.}"
        ;;
    *"Connection refused"*)
        printf '%s: is sshd running there, on that port?' "${1%.}"
        ;;
    *"timed out"* | *"No route to host"*)
        printf '%s: is it on, and is the address right?' "${1%.}"
        ;;
    *) printf '%s' "$1" ;;
    esac
}

# host_is_router NAME - an OpenWrt router, as it said when it was last
# asked (the status cache): nothing is installed on it, and an upgrade is
# another image (router_deploy)
host_is_router() {
    [ -n "$(routers_among "$1")" ]
}

# routers_among NAME... - the ones of these that are routers, a line each
routers_among() {
    if ! status_used || [ ! -f "$(status_file)" ]; then
        return 0
    fi

    awk -F '\t' -v names="$*" '
        BEGIN {
            n = split(names, name, " ")
            for (i = 1; i <= n; i++)
                want[name[i]] = 1
        }
        ($1 in want) && (" " $7 " ") ~ / os=openwrt / { print $1 }' "$(status_file)"
}

# status_of_reply FILE - the status cache line of h_name from what the
# refresh script answered (#installed, #host, #sched, #info lines)
status_of_reply() {
    _sr_inst=$(sed -n 's/^#installed //p' "$1" | head -n 1)
    _sr_kind=$(host_describe "$(sed -n '/^#host /p' "$1" | head -n 1)")
    _sr_sched=$(sed -n 's/^#sched //p' "$1" | head -n 1)
    _sr_info=$(sed -n 's/^#info //p' "$1" | head -n 1 | tr -d '\t')
    _sr_router=$(sed -n 's/^#router //p' "$1" | head -n 1 | tr -c -d 'A-Za-z0-9._~+-')

    # A router: its state is "router", its version that of OpenWrt
    if [ -n "$_sr_router" ]; then
        printf '%s\t%s\trouter\t%s\t%s\t%s\t%s\n' "$h_name" "$(utc_now)" "$_sr_router" "$_sr_kind" "${_sr_sched:--}" "${_sr_info:--}"
        return 0
    fi

    if [ "$_sr_inst" = - ]; then
        printf '%s\t%s\tnone\t-\t%s\t%s\t%s\n' "$h_name" "$(utc_now)" "$_sr_kind" "${_sr_sched:--}" "${_sr_info:--}"
        return 0
    fi

    _sr_rev=""

    case "$_sr_inst" in
    *" "*) _sr_rev=${_sr_inst#* } ;;
    esac

    printf '%s\t%s\tok\t%s\t%s\t%s\t%s\n' "$h_name" "$(utc_now)" "${_sr_inst%% *}${_sr_rev:+ ($_sr_rev)}" "$_sr_kind" "${_sr_sched:--}" "${_sr_info:--}"
}

# remote_router_info_script - shell code that comes first in what a refresh
# runs on a host: an OpenWrt router gives its answer here and ends. It has
# no autoupgrade: "#router RELEASE" stands for "#installed", and its
# "#info" line has the names of the others where they mean something, and
#   model board target   what it is
#   ovl                  percent used of its writable flash
#   wgr                  IF:WORKING/ALL,... its WireGuard interfaces and
#                        their peers with a handshake in the last five
#                        minutes (root only, else -); ":in" after it for
#                        a server, where only the others start a tunnel
# Also run without root, by the key that only looks (extras/gate/
# autoupgrade-gate-router)
remote_router_info_script() {
    cat <<'SCRIPT'
if [ "$(sed -n 's/^ID=//p' "$ROOT/etc/os-release" 2>/dev/null | tr -d "\"'")" = openwrt ]; then
    r_get() {
        sed -n "s/^$1=//p" "$ROOT/etc/openwrt_release" 2>/dev/null | head -n 1 | tr -d "\"'" | tr -c -d 'A-Za-z0-9._/~+-'
    }
    r_word() {
        head -n 1 "$1" 2>/dev/null | tr ' ' '_' | tr -c -d 'A-Za-z0-9._,()/+-'
    }
    r_rel=$(r_get DISTRIB_RELEASE)
    r_boot=$(awk '$1 == "btime" { print $2 }' "$ROOT/proc/stat" 2>/dev/null)
    r_ovl=$(df -Pk "$ROOT/overlay" 2>/dev/null | awk 'NR == 2 && $5 ~ /^[0-9]+%$/ { sub(/%/, "", $5); print $5 }')
    r_wg=""
    if command -v wg >/dev/null 2>&1; then
        # The settings say who starts a tunnel: a peer without an endpoint
        # there does it itself (wg also has the one it came from last). One
        # that is switched off, or has an empty one, starts nothing
        r_wg=$({ uci show network 2>/dev/null; echo; wg show all latest-handshakes 2>/dev/null; } | awk -v now="$(date +%s)" '
            /^network\.[^.=]+=wireguard_/ {
                split($0, r_p, "=")
                r_if = r_p[2]
                sub(/^wireguard_/, "", r_if)
                of[r_p[1]] = r_if
                conf[r_if]++
                next
            }
            /^network\.[^.=]+\.endpoint_host=.*[A-Za-z0-9]/ {
                r_k = $0
                sub(/\.endpoint_host=.*/, "", r_k)
                starts[r_k] = 1
                next
            }
            /^network\.[^.=]+\.disabled=[^0-9]*1/ {
                r_k = $0
                sub(/\.disabled=.*/, "", r_k)
                idle[r_k] = 1
                next
            }
            /^network\./ { next }
            NF >= 3 && $1 ~ /^[A-Za-z0-9_.-]+$/ {
                if (!($1 in all))
                    name[++n] = $1
                all[$1]++
                if (now - $NF <= 300)
                    ok[$1]++
            }
            END {
                for (r_k in of)
                    if ((r_k in starts) && !(r_k in idle))
                        out[of[r_k]] = 1
                for (i = 1; i <= n; i++)
                    printf "%s%s:%d/%d%s", (i > 1 ? "," : ""), name[i], ok[name[i]], all[name[i]], ((name[i] in conf) && !(name[i] in out) ? ":in" : "")
            }')
    fi
    # Its WireGuard watchdog, as in remote_info_script; what it knows is
    # in /var/run on a router
    r_wgw=""
    if [ -e "$ROOT/etc/autoupgrade/wg-watch" ]; then
        r_wgw=on
        for r_f in "$ROOT"/run/autoupgrade-wg-watch/*.state "$ROOT"/var/run/autoupgrade-wg-watch/*.state; do
            if [ -f "$r_f" ]; then
                r_n=${r_f##*/}
                r_n="$(awk -F = -v n="${r_n%.state}" '{ v[$1] = $2 } END { printf "%s:%s:%d:%d:%d:%d", n, (v["status"] == "" ? "ok" : v["status"]), v["count"], v["last"], v["since"], v["nokeep"] }' "$r_f" | tr -c 'A-Za-z0-9_.:-' '_')"
                # Both names can be the same directory
                case ",$r_wgw," in
                *",$r_n,"*) ;;
                *) r_wgw="$r_wgw,$r_n" ;;
                esac
            fi
        done
    fi
    r_gate=""
    if [ -x "$ROOT/etc/autoupgrade-jump/gate" ]; then
        r_gate=$(awk -F : '$6 == "/etc/autoupgrade-jump" { print $1; exit }' "$ROOT/etc/passwd" 2>/dev/null | tr -c -d 'a-z0-9_-')
    fi
    echo "#router ${r_rel:-?}"
    echo "#host os=openwrt mode= xen=none guest= name=OpenWrt ${r_rel:-?}"
    echo "#sched none"
    echo "#info next=- boot=${r_boot:--} run=- upg=- pkgs=- pending=0 rsched=0 rat=- running=0 kernel=$(uname -r 2>/dev/null) domus=- os=openwrt osver=${r_rel:--} pve=- deps=- waiting=- tz=$(date +%Z 2>/dev/null | tr -d ' ' | grep . || echo -) tzoff=$(date +%z 2>/dev/null | grep . || echo -) gate=${r_gate:--} gopen=- snap=- snapown=0 snaps=- wgw=${r_wgw:--} logkb=- logfree=- model=$(r_word "$ROOT/tmp/sysinfo/model") board=$(r_word "$ROOT/tmp/sysinfo/board_name") target=$(r_get DISTRIB_TARGET) rev=$(r_get DISTRIB_REVISION) ovl=${r_ovl:--} wgr=${r_wg:--} logat=$(date +%s)"
    exit 0
fi
SCRIPT
}

# host_info_file - tools/host-info.sh of a build: what a refresh asks, as a
# file the host keeps (the end of a deploy and the gate run it). ROOT and
# PROG come in its environment; INFO_INSTALLED=0 leaves "#installed" out
host_info_file() {
    cat <<'SCRIPT'
#!/bin/sh
# host-info.sh - what a refresh of tools/deploy.sh asks a host: the
# installed version, the kind of host, its schedule and the "#info" line.
# Made by tools/deploy.sh from the script it sends for a refresh.
ROOT=${ROOT:-}
PROG=${PROG:-$ROOT/usr/local/sbin/autoupgrade}

SCRIPT
    remote_router_info_script
    cat <<'SCRIPT'

if [ "${INFO_INSTALLED:-1}" = 1 ]; then

    if [ -f "$PROG" ]; then
        echo "#installed $(sed -n 's/^AU_VERSION="\(.*\)"$/\1/p' "$PROG" | head -n 1) $(sed -n 's/^AU_GITREV="\(.*\)"$/\1/p' "$PROG" | head -n 1)"
    else
        echo '#installed -'
    fi
fi

SCRIPT
    remote_host_script
    remote_sched_script
    remote_info_script
}

# refresh_script - what a refresh runs on a host: the installed program,
# the kind of host, its schedule, the #info line
refresh_script() {
    printf "PROG='%s'\nROOT='%s'\n" "${DESTDIR:-}/usr/local/sbin/autoupgrade" "${DEPLOY_REMOTE_ROOT:-}"
    remote_router_info_script
    cat <<'SCRIPT'
if [ -f "$PROG" ]; then
    echo "#installed $(sed -n 's/^AU_VERSION="\(.*\)"$/\1/p' "$PROG" | head -n 1) $(sed -n 's/^AU_GITREV="\(.*\)"$/\1/p' "$PROG" | head -n 1)"
else
    echo '#installed -'
fi
SCRIPT
    remote_host_script
    remote_sched_script
    remote_info_script
}

# refresh_host NAME DIR - ask one host which version it has
# shellcheck disable=SC2317,SC2329
refresh_host() {
    _rh_dir=$2
    host_resolve "$1"
    phase_set "$_rh_dir" connecting

    # shellcheck disable=SC2086
    _rh_ask=$(refresh_script)

    if [ "$access" = gate ]; then
        _rh_ask=info
    fi

    # What each route said is shown, and kept for the note of a host that
    # none of them reached
    _rh_up=0

    if host_connect >"$_rh_dir/routes" 2>"$_rh_dir/err"; then
        _rh_up=1
    fi

    cat "$_rh_dir/routes"

    if [ "$_rh_up" = 1 ] && ssh_long "$_rh_ask" \
        >"$_rh_dir/reply" 2>"$_rh_dir/err" && grep -q '^#installed \|^#router ' "$_rh_dir/reply"; then
        status_of_reply "$_rh_dir/reply" >"$_rh_dir/status"
        _rh_ver=$(cut -f 4 "$_rh_dir/status")

        if [ "$(cut -f 3 "$_rh_dir/status")" = router ]; then
            echo "==> $h_name: OpenWrt $_rh_ver"
        elif [ "$(cut -f 3 "$_rh_dir/status")" = none ]; then
            echo "==> $h_name: ${o_red}not installed${o_off}"
        elif [ "$_rh_ver" = "$(checkout_build)" ]; then
            echo "==> $h_name: ${o_green}$_rh_ver${o_off}"
        else
            echo "==> $h_name: ${o_yellow}$_rh_ver${o_off}"
        fi

        phase_set "$_rh_dir" "done"
    else
        tunnel_report 2>>"$_rh_dir/err"

        # Why, in ssh's words rather than ours
        _rh_why=$(tr -d '\r' <"$_rh_dir/err" 2>/dev/null | sed 's/^ *//' | grep -v '^$\|^deploy.sh:\|^tunnel via ' | tail -n 1)

        # A key not accepted yet: nobody can say yes in a parallel run
        _rh_why=$(ssh_why "$_rh_why")

        if [ -z "$_rh_why" ] && [ -n "$h_dest2" ]; then
            # Each route and why, as said above
            _rh_why=$(sed -n 's/^route: \(.*\) does not answer (\(.*\))$/\1: \2/p' "$_rh_dir/routes" | paste -s -d '|' - | sed 's/|/; /g')
            _rh_n=$(printf '%s' "$h_alts" | grep -c .)
            _rh_why="$([ "$_rh_n" -gt 1 ] && echo "none of the $((_rh_n + 1)) routes" || echo "neither route") answered${_rh_why:+: $_rh_why}"
        elif [ -z "$_rh_why" ] && [ "${job_limit:-0}" -gt 0 ]; then
            _rh_why="no answer within ${job_limit}s"
        fi
        printf '%s\t%s\tunreachable\t-\t-\t-\t-\t%s\n' "$h_name" "$(utc_now)" "$(printf '%s' "$_rh_why" | tr '\t' ' ')" >"$_rh_dir/status"
        echo "==> $h_name: ${o_red}unreachable${o_off}${_rh_why:+ ($_rh_why)}"
        phase_set "$_rh_dir" unreachable
    fi

    tunnel_close "$h_name"
}

# hosts_unknown_note NAME... - a name that is not in the hosts file is used
# as the ssh address as it is; say so, with the names in the file that
# differ in at most two letters (a typo: st001 for st101)
hosts_unknown_note() {
    for _hu_name in "$@"; do

        case "$_hu_name" in
        *@* | *[!A-Za-z0-9._-]*) continue ;;
        esac

        if hosts_lines | awk -v n="$_hu_name" '$1 == n { f = 1 } END { exit !f }'; then
            continue
        fi

        _hu_like=$(hosts_lines | awk -v n="$_hu_name" '
            # Edit distance of a and b
            function dist(a, b,    i, j, la, lb, d, c) {
                la = length(a)
                lb = length(b)

                for (i = 0; i <= la; i++)
                    d[i, 0] = i

                for (j = 0; j <= lb; j++)
                    d[0, j] = j

                for (i = 1; i <= la; i++)
                    for (j = 1; j <= lb; j++) {
                        c = (substr(a, i, 1) == substr(b, j, 1)) ? 0 : 1
                        d[i, j] = d[i - 1, j] + 1

                        if (d[i, j - 1] + 1 < d[i, j])
                            d[i, j] = d[i, j - 1] + 1

                        if (d[i - 1, j - 1] + c < d[i, j])
                            d[i, j] = d[i - 1, j - 1] + c
                    }

                return d[la, lb]
            }
            dist($1, n) <= 2 { printf "%s%s", (k++ ? ", " : ""), $1 }')

        echo "note: $_hu_name is not in $(hosts_file), used as the ssh address as it is${_hu_like:+ (in the file: $_hu_like)}" >&2
    done
}

# log_script - run on the host as "sh -s -- WHICH ROOT": "#log PATH" and
# the file, "#list DIR" and the newest run logs, or "#nolog WHY". The run
# logs are in /var/log/autoupgrade, or /run/autoupgrade/log where /var/log
# could not be written (PiKVM)
log_script() {
    cat <<'SCRIPT'
w=$1
d=$2/var/log/autoupgrade

if ! ls "$d"/*.log >/dev/null 2>&1 && ls "$2"/run/autoupgrade/log/*.log >/dev/null 2>&1; then
    d=$2/run/autoupgrade/log
fi

# The names start with the time, so the newest sort last
logs() {
    ls -1 "$d"/*.log 2>/dev/null | sort -r
}

case "$w" in
list)
    echo "#list $d"

    logs | head -n 20 | while IFS= read -r f; do
        printf '%s  %9s  %s\n' "$(date -r "$f" '+%Y-%m-%d %H:%M' 2>/dev/null)" "$(wc -c <"$f" | tr -d ' ')" "${f##*/}"
    done

    exit 0
    ;;
listing)
    # Every file of the directory as data, the newest first
    echo "#logs $d"

    for f in "$d"/*; do
        n=${f##*/}

        case "$n" in
        '' | .* | *[!A-Za-z0-9._-]*) continue ;;
        esac

        if [ -f "$f" ] && [ ! -L "$f" ]; then
            printf '%s %s\n' "$(stat -c '%Y %s' "$f" 2>/dev/null || echo '0 0')" "$n"
        fi
    done | sort -k 1,1nr -k 3,3r

    exit 0
    ;;
follow)
    # The newest log as it grows, until the run lets go of its lock (or
    # says it finished)
    f=$(logs | head -n 1)

    if [ -z "$f" ]; then
        echo "#nolog no run log in $d yet"
        exit 1
    fi

    echo "#log $f"
    tail -n +1 -f "$f" &
    t=$!
    trap 'kill $t 2>/dev/null' EXIT HUP INT TERM PIPE

    while sleep 1; do

        if grep -q 'run finished' "$f" 2>/dev/null; then
            break
        fi

        if [ -e "$2/run/autoupgrade.lock" ] && command -v flock >/dev/null 2>&1 &&
            flock -n "$2/run/autoupgrade.lock" true 2>/dev/null; then
            break
        fi
    done

    sleep 1
    kill $t 2>/dev/null
    wait $t 2>/dev/null
    echo "#end"
    exit 0
    ;;
"") f=$(logs | head -n 1) ;;
*[!0-9]*)
    case "$w" in
    /*) f=$2$w ;;
    *) f=$d/$w ;;
    esac
    ;;
*) f=$(logs | sed -n "${w}p") ;;
esac

if [ -z "$f" ]; then
    echo "#nolog no such run log in $d"
    exit 1
fi

if [ ! -f "$f" ]; then
    echo "#nolog $f: no such file"
    exit 1
fi

echo "#log $f"
cat "$f"
SCRIPT
}

# log_follow_show - --log=follow: the lines from the host as they come
# (read, as awk may wait for a whole block of input)
log_follow_show() {
    _lf_rc=0

    while IFS= read -r _lf_line; do

        case "$_lf_line" in
        "#log "*) echo "==> $h_name: ${_lf_line#\#log } (live, until the run ends; Ctrl-C stops)" ;;
        "#nolog "*)
            echo "==> $h_name: ${o_red}${_lf_line#\#nolog }${o_off}"
            _lf_rc=1
            ;;
        "#end") echo "==> $h_name: the run has ended" ;;
        *) printf '%s\n' "$_lf_line" ;;
        esac
    done

    return "$_lf_rc"
}

# log_show NAME... - --log: the chosen log of each host one after the other;
# one host through the pager when the output is a terminal
# shellcheck disable=SC2086
log_show() {
    _lsh_pager="cat"

    if [ $# = 1 ] && [ -t 1 ]; then
        _lsh_pager=${PAGER:-less}

        if ! command -v "${_lsh_pager%% *}" >/dev/null 2>&1; then
            _lsh_pager="cat"
        fi
    fi

    _lsh_rc=0
    _lsh_cmd="if [ \"\$(id -u)\" = 0 ]; then sh -s -- '$log_which' '${DEPLOY_REMOTE_ROOT:-}'; else sudo -n sh -s -- '$log_which' '${DEPLOY_REMOTE_ROOT:-}'; fi"

    for _lsh_name in "$@"; do
        host_resolve "$_lsh_name"

        # Live: the lines as they come, no pager
        if [ "$log_which" = follow ] && host_connect 2>"$stage/log.err"; then

            if log_script | $ssh_cmd $h_opts "$h_target" "$_lsh_cmd" 2>>"$stage/log.err" | log_follow_show; then
                :
            else
                _lsh_rc=1
            fi

            tunnel_close "$h_name"
            continue
        fi

        if host_connect 2>"$stage/log.err" &&
            log_script | $ssh_cmd $h_opts "$h_target" "$_lsh_cmd" >"$stage/log.out" 2>>"$stage/log.err"; then
            :
        fi

        _lsh_head=$(head -n 1 "$stage/log.out" 2>/dev/null)

        case "$_lsh_head" in
        "#log "*)
            {
                echo "==> $h_name: ${_lsh_head#\#log }"
                sed 1d "$stage/log.out"
            } | $_lsh_pager
            ;;
        "#list "*)
            echo "==> $h_name: run logs in ${_lsh_head#\#list }, newest first (--log=N or --log=NAME shows one)"
            sed 1d "$stage/log.out"
            ;;
        "#logs "*) cat "$stage/log.out" ;;
        "#nolog "*)
            echo "==> $h_name: ${o_red}${_lsh_head#\#nolog }${o_off}"
            _lsh_rc=1
            ;;
        *)
            tunnel_report 2>>"$stage/log.err"
            _lsh_why=$(tr -d '\r' <"$stage/log.err" 2>/dev/null | sed 's/^ *//' | grep -v '^$\|^deploy.sh:\|^tunnel via ' | tail -n 1)
            echo "==> $h_name: ${o_red}no log${o_off}${_lsh_why:+ ($_lsh_why)}"
            _lsh_rc=1
            ;;
        esac

        tunnel_close "$h_name"
    done

    return "$_lsh_rc"
}

# log_gate_list - the files of the host's log directory from its gate:
# "#logs DIR", then "EPOCH BYTES NAME" lines, the newest first, in
# $stage/log.out. False with the reason in $stage/log.err
# shellcheck disable=SC2086
log_gate_list() {
    limited $ssh_cmd $h_opts "$h_target" "log list" >"$stage/log.out" 2>>"$stage/log.err" </dev/null &&
        head -n 1 "$stage/log.out" | grep -q '^#logs '
}

# log_gate_why - why the gate gave no log, from what it said
log_gate_why() {
    if grep -q 'unknown request' "$stage/log.err" 2>/dev/null; then
        echo "its gate has no logs yet: a deploy brings them (0.9.125)"
        return 0
    fi

    tr -d '\r' <"$stage/log.err" 2>/dev/null | sed 's/^ *//; s/^gate: //' | grep -v '^$\|^deploy.sh:\|^tunnel via ' | tail -n 1
}

# log_show_gate NAME... - --log through the gate: the files of
# autoupgrade's log directory and nothing else of the host. "list" all of
# them with time and size, "listing" the same as data, a name that file,
# N or nothing the Nth newest or the newest run log
# shellcheck disable=SC2086
log_show_gate() {
    case "$log_which" in
    follow) fail "--log=follow is not possible through the gate yet (ACCESS=gate in $deploy_conf): the log is there once the run has ended" ;;
    */*) fail "--log through the gate takes a name of the host's log directory, no path (ACCESS=gate in $deploy_conf)" ;;
    esac

    _lg_pager="cat"

    if [ $# = 1 ] && [ -t 1 ]; then
        _lg_pager=${PAGER:-less}

        if ! command -v "${_lg_pager%% *}" >/dev/null 2>&1; then
            _lg_pager="cat"
        fi
    fi

    _lg_rc=0

    for _lg_name in "$@"; do
        host_resolve "$_lg_name"
        : >"$stage/log.err"
        _lg_file=""

        if ! host_connect 2>"$stage/log.err"; then
            tunnel_report 2>>"$stage/log.err"
            echo "==> $h_name: ${o_red}no log${o_off} ($(log_gate_why))"
            _lg_rc=1
            tunnel_close "$h_name"
            continue
        fi

        _lg_nth=1

        case "$log_which" in
        '' | *[!0-9]*) ;;
        *) _lg_nth=$log_which ;;
        esac

        case "$log_which" in
        list | listing)
            if ! log_gate_list; then
                echo "==> $h_name: ${o_red}no log${o_off} ($(log_gate_why))"
                _lg_rc=1
            elif [ "$log_which" = listing ]; then
                cat "$stage/log.out"
            else
                echo "==> $h_name: logs in $(sed -n '1s/^#logs //p' "$stage/log.out"), newest first (--log=N or --log=NAME shows one)"

                sed 1d "$stage/log.out" | while read -r _lg_at _lg_size _lg_n; do
                    printf '%s  %9s  %s\n' "$(date -d "@$_lg_at" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$_lg_at")" "$_lg_size" "$_lg_n"
                done
            fi

            tunnel_close "$h_name"
            continue
            ;;
        '' | *[!0-9]*) _lg_file=$log_which ;;
        esac

        # The newest run log, or the Nth: by their names, which start
        # with the time
        if [ -z "$_lg_file" ]; then

            if ! log_gate_list; then
                echo "==> $h_name: ${o_red}no log${o_off} ($(log_gate_why))"
                _lg_rc=1
                tunnel_close "$h_name"
                continue
            fi

            _lg_file=$(sed 1d "$stage/log.out" | awk '$3 ~ /^[0-9]+-[0-9]+-[0-9]+\.log$/ { print $3 }' | sort -r | sed -n "${_lg_nth}p")

            if [ -z "$_lg_file" ]; then
                echo "==> $h_name: ${o_red}no such run log in $(sed -n '1s/^#logs //p' "$stage/log.out")${o_off}"
                _lg_rc=1
                tunnel_close "$h_name"
                continue
            fi
        fi

        if limited $ssh_cmd $h_opts "$h_target" "log get $_lg_file" >"$stage/log.out" 2>>"$stage/log.err" </dev/null; then
            {
                echo "==> $h_name: $_lg_file"
                cat "$stage/log.out"
            } | $_lg_pager
        else
            echo "==> $h_name: ${o_red}no log${o_off} ($(log_gate_why))"
            _lg_rc=1
        fi

        tunnel_close "$h_name"
    done

    return "$_lg_rc"
}

# refresh_run NAME... - ask every host in parallel, then keep the answers
refresh_run() {
    job_limit=${job_timeout:-30}
    ssh_extra=$ssh_batch
    echo "Asking $# host(s), $jobs at a time (at most ${job_limit}s each) ..."
    jobs_run "$stage/refresh" refresh_host "$@"
    status_merge "$stage/refresh"
    echo
    job_limit=0
    ssh_extra=$ssh_interactive
}

# The run options offered after an install, with their texts
run_choices() {
    cat <<'CHOICES'
dry-run	Dry run: all checks, no changes
no-reboot	No reboot in this run
reboot-if-needed	Reboot if needed: maintenance now, also outside REBOOT_WINDOW
release-upgrade	Release upgrade: one step to the next release, then a run
no-notify	No notification for this run
verbose	Verbose output
wait	When it reboots: wait for the host, show the post-boot report
CHOICES
}

# run_flags LIST - autoupgrade's options for the words of --run (fails on
# an unknown one or on no-reboot with reboot-if-needed); "wait" is deploy's
run_flags() {
    _rf=""

    for _rf_w in $1; do

        if ! run_choices | cut -f 1 | grep -qx -- "$_rf_w"; then
            fail "--run: unknown option '$_rf_w' (dry-run, no-reboot, reboot-if-needed, release-upgrade, no-notify, verbose, wait)"
        fi

        if [ "$_rf_w" != wait ]; then
            _rf="$_rf --$_rf_w"
        fi
    done

    case "$_rf " in
    *"--no-reboot "*"--reboot-if-needed "* | *"--reboot-if-needed "*"--no-reboot "*)
        fail "--run: no-reboot and reboot-if-needed exclude each other"
        ;;
    esac

    printf '%s' "${_rf# }"
}

# run_meaning RC - what autoupgrade's exit status says, and its colour
run_meaning() {
    case "$1" in
    0) printf '%s%s%s' "$o_green" "ok, nothing to do" "$o_off" ;;
    10) printf '%s%s%s' "$o_green" "upgraded" "$o_off" ;;
    20) printf '%s%s%s' "$o_green" "reboot pending" "$o_off" ;;
    30) printf '%s%s%s' "$o_yellow" "action needed" "$o_off" ;;
    2) printf '%s%s%s' "$o_red" "already running" "$o_off" ;;
    *) printf '%s%s%s' "$o_red" "failed (exit $1)" "$o_off" ;;
    esac
}

# run_wait_host DIR - after a run that reboots h_name: ask every 15 s until
# the host answers with another boot id (a firmware that takes long is
# waited for, up to --reboot-wait minutes), then until its post-boot report
# is written; show it. Only key logins work here (BatchMode)
# run_wait_gate_reply OLD SINCE - from what the gate's "info" answers
# (stdin), the lines run_wait_host reads: "#bootid" (OLD until the host
# has booted after SINCE) and, once its post-boot check said so, "#report"
# with its result
run_wait_gate_reply() {
    awk -v old="$1" -v since="$2" '
        /^#info / {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^boot=/)
                    boot = substr($i, 6)
                if ($i ~ /^run=/)
                    run = substr($i, 5)
            }
        }
        END {
            back = (boot + 0 > since + 0)
            print "#bootid " (back ? boot : old)
            e = run
            sub(/:.*/, "", e)
            r = run
            sub(/^[^:]*:/, "", r)
            gsub(/_/, " ", r)
            if (back && e + 0 > since + 0 && r ~ /^BOOT /) {
                print "#report"
                print "Result: " r " - the report is in the log on the host"
            }
        }'
}

run_wait_host() {
    _rw_dir=$1
    _rw_old=$(cat "$_rw_dir/bootid" 2>/dev/null)
    _rw_log=$(cat "$_rw_dir/run.log" 2>/dev/null)

    # The path came from the host's output and goes into a command for it
    case "$_rw_log" in
    *[!A-Za-z0-9/._-]*) _rw_log="" ;;
    esac

    _rw_start=$(date +%s)
    _rw_back=""
    _rw_step=${DEPLOY_WAIT_STEP:-15}
    _rw_script="b=\$(cat '${DEPLOY_REMOTE_ROOT:-}/proc/sys/kernel/random/boot_id' 2>/dev/null)
echo \"#bootid \$b\"
for f in \$(ls '${_rw_log%/*}'/*.log 2>/dev/null | awk -v a='$_rw_log' '\$0 > a'); do
    if grep -q 'mode post-boot' \"\$f\" && grep -q '^Result: BOOT' \"\$f\"; then
        echo '#report'
        sed -n '/post-boot report on/,/^Result: /p' \"\$f\" | grep -v '^[0-9][0-9]*-[0-9][0-9]-[0-9][0-9] [0-9:]* '
    fi
done"

    echo "waiting for $host to reboot and come back (at most $reboot_wait min) ..."
    _rw_extra=$ssh_extra
    ssh_extra=$ssh_batch

    while :; do
        sleep "$_rw_step"
        _rw_took=$(($(date +%s) - _rw_start))

        if [ "$_rw_took" -ge "${DEPLOY_WAIT_LIMIT_SEC:-$((reboot_wait * 60))}" ]; then

            if [ -n "$_rw_back" ]; then
                echo "==> $host: ${o_yellow}back after $(printf '%dm%02ds' $((_rw_back / 60)) $((_rw_back % 60))), no post-boot report within $reboot_wait min${o_off} (autoupgrade --status on the host)"
                phase_set "$_rw_dir" "done, rebooted, no post-boot report"
            else
                echo "==> $host: ${o_red}not back after $reboot_wait min${o_off}" >&2
                phase_set "$_rw_dir" "done, not back after the reboot"
                printf '%s: not back %s min after the reboot\n' "$host" "$reboot_wait" >>"$_rw_dir/problem"
                echo 1 >"$_rw_dir/rc"
            fi

            break
        fi

        # How long it has been gone, counting up ("waiting 0:15" read as
        # a time of day to wait for)
        if [ -z "$_rw_back" ]; then
            phase_set "$_rw_dir" "rebooting, gone for $(printf '%d:%02d' $((_rw_took / 60)) $((_rw_took % 60)))"
        fi

        # The old route and its forward died with the host
        tunnel_close "$host"
        rm -f "$stage/routes/$(printf '%s' "$host" | tr -c 'A-Za-z0-9._-' '_')"

        if ! host_connect >/dev/null 2>&1; then
            continue
        fi

        # At most 40 s per try
        # shellcheck disable=SC2086
        if [ "$access" = gate ]; then
            # What "info" says: booted since the run, and its post-boot result
            # shellcheck disable=SC2086
            _rw_reply=$(
                job_limit=40
                limited $ssh_cmd $h_opts "$h_target" info </dev/null 2>/dev/null | run_wait_gate_reply "$_rw_old" "${_dh_start:-0}"
            )
        elif ! _rw_reply=$(
            job_limit=40
            limited $ssh_cmd $h_opts "$h_target" "$_rw_script" </dev/null 2>/dev/null
        ); then
            continue
        fi

        _rw_id=$(printf '%s\n' "$_rw_reply" | sed -n 's/^#bootid //p' | head -n 1)

        if [ -z "$_rw_id" ] || [ "$_rw_id" = "$_rw_old" ]; then
            # Still shutting down
            continue
        fi

        if [ -z "$_rw_back" ]; then
            _rw_back=$_rw_took
            echo "$host is back after $(printf '%dm%02ds' $((_rw_took / 60)) $((_rw_took % 60))), waiting for its post-boot report ..."
            phase_set "$_rw_dir" "back, waiting for the post-boot report"
        fi

        if printf '%s\n' "$_rw_reply" | grep -qx '#report'; then
            echo
            printf '%s\n' "$_rw_reply" | sed '1,/^#report$/d' | awk -v g="$o_green" -v y="$o_yellow" -v r="$o_red" -v off="$o_off" '
                off != "" && /^ *\[ok\]/ { sub(/\[ok\]/, g "[ok]" off) }
                off != "" && /^ *\[warn\]/ { sub(/\[warn\]/, y "[warn]" off) }
                off != "" && /^ *\[FAIL\]/ { sub(/\[FAIL\]/, r "[FAIL]" off) }
                { print }'
            _rw_res=$(printf '%s\n' "$_rw_reply" | sed -n 's/^Result: \(BOOT [A-Z ]*\) - .*/\1/p' | tail -n 1)

            case "$_rw_res" in
            "BOOT OK")
                echo "==> $host: ${o_green}rebooted, BOOT OK${o_off}"
                phase_set "$_rw_dir" "done, rebooted, BOOT OK"
                ;;
            *)
                echo "==> $host: ${o_red}rebooted, ${_rw_res:-no result}${o_off}" >&2
                phase_set "$_rw_dir" "done, rebooted, ${_rw_res:-no result}"
                printf '%s: after the reboot %s\n' "$host" "${_rw_res:-no result}" >>"$_rw_dir/problem"
                echo 1 >"$_rw_dir/rc"
                ;;
            esac

            break
        fi
    done

    ssh_extra=$_rw_extra
}

# run_choose HOST - on the full screen after the changes were confirmed:
# whether to run autoupgrade right after the install, and how. Up and down
# move, space toggles, Enter goes on, Esc installs without a run. The
# choices are single words, split on purpose
# shellcheck disable=SC2046,SC2086
run_choose() {
    # The item lines below take over the positional parameters
    _rc_host=$1
    _rc_on=""

    # Installing what the notifications need and the Xen helpers come
    # checked
    if [ "$install_deps" = 1 ]; then
        _rc_on="deps"
    fi

    if [ "$xen_net" = 1 ]; then
        _rc_on="$_rc_on xennet"
    fi

    # The test notification only when asked for (--test-notify)
    if [ "$test_notify" = 1 ]; then
        _rc_on="$_rc_on notify"
    fi

    if [ "$run_now" = 1 ]; then
        _rc_on="$_rc_on run $run_list"
    fi

    _rc_items="deps xennet notify run $(run_choices | cut -f 1 | tr '\n' ' ')"
    _rc_pos=1
    _rc_n=$(($(run_choices | wc -l) + 4))

    # The Xen network helpers only where Xen is (dom0 or guest): a host
    # that said it has none does not get the line
    if grep -q '^#host .* xen=none' "$stage/current" 2>/dev/null; then
        _rc_items="deps notify run $(run_choices | cut -f 1 | tr '\n' ' ')"
        _rc_n=$((_rc_n - 1))
        _rc_on=$(printf '%s\n' $_rc_on | grep -vx xennet | tr '\n' ' ')
    fi

    while :; do
        set --
        _rc_i=0

        for _rc_w in $_rc_items; do
            _rc_i=$((_rc_i + 1))
            _rc_text=$(run_choices | awk -F '\t' -v w="$_rc_w" '$1 == w { print $2 }')
            _rc_box="[ ]"

            case " $_rc_on " in
            *" $_rc_w "*) _rc_box="[x]" ;;
            esac

            case "$_rc_w" in
            deps) _rc_text="Install what the notifications need (curl, a DNS tool)" ;;
            xennet) _rc_text="Set up the Xen network helpers this host needs" ;;
            notify) _rc_text="Send a test notification (email, webhook) from the host" ;;
            run) _rc_text="Run autoupgrade now" ;;
            *) _rc_text="    $_rc_text" ;;
            esac

            if [ "$_rc_i" = "$_rc_pos" ]; then
                set -- "$@" "${S_BOLD}> $_rc_box $_rc_text$S_OFF"
            else
                set -- "$@" "  $_rc_box $_rc_text"
            fi
        done

        ui_term_raw
        ui_measure
        ui_box_draw "After installing on $_rc_host" "Space toggles, Enter goes on, Esc installs without a run" \
            "With the install on the host:" "" "$@"

        case "$(tui_key)" in
        up | k) _rc_pos=$((_rc_pos > 1 ? _rc_pos - 1 : _rc_n)) ;;
        down | j) _rc_pos=$((_rc_pos < _rc_n ? _rc_pos + 1 : 1)) ;;
        " " | x)
            _rc_w=$(printf '%s\n' $_rc_items | sed -n "${_rc_pos}p")

            case " $_rc_on " in
            *" $_rc_w "*)
                _rc_on=$(printf '%s\n' $_rc_on | grep -vx -- "$_rc_w" | tr '\n' ' ')

                # Without the run no option is left
                if [ "$_rc_w" = run ]; then
                    _rc_on=$(printf '%s\n' $_rc_on | grep -x -e deps -e xennet -e notify | tr '\n' ' ')
                fi
                ;;
            *)
                _rc_on="$_rc_on $_rc_w"

                case "$_rc_w" in
                no-reboot) _rc_on=$(printf '%s\n' $_rc_on | grep -vx reboot-if-needed | tr '\n' ' ') ;;
                reboot-if-needed) _rc_on=$(printf '%s\n' $_rc_on | grep -vx no-reboot | tr '\n' ' ') ;;
                esac

                # An option means a run
                case "$_rc_w $_rc_on " in
                deps* | xennet* | notify* | *" run "*) ;;
                *) _rc_on="run $_rc_on" ;;
                esac
                ;;
            esac
            ;;
        enter) break ;;
        esc | q | eof)
            _rc_on=$(printf '%s\n' $_rc_on | grep -x -e deps -e xennet -e notify | tr '\n' ' ')
            break
            ;;
        esac
    done

    case " $_rc_on " in
    *" deps "*) install_deps=1 ;;
    *) install_deps=0 ;;
    esac

    case " $_rc_on " in
    *" xennet "*) xen_net=1 ;;
    *) xen_net=0 ;;
    esac

    case " $_rc_on " in
    *" notify "*) test_notify=1 ;;
    *) test_notify=0 ;;
    esac

    case " $_rc_on " in
    *" run "*)
        run_now=1
        run_list=$(printf '%s\n' $_rc_on | grep -vx -e run -e deps -e xennet -e notify | tr '\n' ' ')
        ;;
    *)
        run_now=0
        run_list=""
        ;;
    esac
}

# center_open_file - the rows the overview had open, kept next to the cache
center_open_file() {
    printf '%s/center.open' "$(dirname "$(status_file)")"
}

# center_save - keep the open rows for the next time
center_save() {
    # The rows open while a tag is shown are not the ones of the overview
    if status_used && [ -z "${c_tag:-}" ]; then
        mkdir -p "$(dirname "$(center_open_file)")"
        # shellcheck disable=SC2086
        printf '%s\n' $c_open >"$(center_open_file)" 2>/dev/null || true
    fi
}

# eol_dir - where the release data of endoflife.date is kept
eol_dir() {
    printf '%s/eol' "$state_dir"
}

# eol_products - the systems the hosts run, by their names there
eol_products="alpine-linux debian ubuntu proxmox-ve openwrt"

# eol_fetch - the release data of the systems the hosts run (Alpine,
# Debian, Ubuntu, Proxmox VE, OpenWrt), from endoflife.date when older than a day;
# EOL_CHECK=no in deploy.conf leaves it. A failed fetch keeps the old data
eol_fetch() {
    if [ "$(deploy_conf_str EOL_CHECK)" = no ]; then
        return 0
    fi

    mkdir -p "$(eol_dir)" 2>/dev/null || return 0

    for _ef_p in $eol_products; do
        _ef_f=$(eol_dir)/$_ef_p.json

        if [ -s "$_ef_f" ] && [ $(($(date +%s) - $(date -r "$_ef_f" +%s 2>/dev/null || echo 0))) -lt 86400 ]; then
            continue
        fi

        _ef_url=${DEPLOY_EOL_URL:-https://endoflife.date/api/v1/products}/$_ef_p/

        if command -v curl >/dev/null 2>&1; then
            curl -fsSL -m 15 -o "$_ef_f.new" "$_ef_url" 2>/dev/null || rm -f "$_ef_f.new"
        elif command -v wget >/dev/null 2>&1; then
            wget -q -T 15 -O "$_ef_f.new" "$_ef_url" 2>/dev/null || rm -f "$_ef_f.new"
        fi

        if [ -s "$_ef_f.new" ] && grep -q '"releases"' "$_ef_f.new"; then
            mv -f "$_ef_f.new" "$_ef_f"
        else
            rm -f "$_ef_f.new"
        fi
    done
}

# eol_fetch_bg - eol_fetch in the background when a file of it is older
# than a day, one at a time (the web asks for the overview often); the
# next overview has what it got
eol_fetch_bg() {
    if [ "$(deploy_conf_str EOL_CHECK)" = no ]; then
        return 0
    fi

    _efb_old=0

    for _efb_p in $eol_products; do
        _efb_f=$(eol_dir)/$_efb_p.json

        if [ ! -s "$_efb_f" ] || [ $(($(date +%s) - $(date -r "$_efb_f" +%s 2>/dev/null || echo 0))) -ge 86400 ]; then
            _efb_old=1
        fi
    done

    if [ "$_efb_old" = 0 ]; then
        return 0
    fi

    mkdir -p "$(eol_dir)" 2>/dev/null || return 0
    _efb_l=$(eol_dir)/.fetching

    # One fetching already; a lock older than 5 minutes is of one that went
    if ! mkdir "$_efb_l" 2>/dev/null; then

        if [ -z "$(find "$_efb_l" -maxdepth 0 -mmin +5 2>/dev/null)" ]; then
            return 0
        fi

        rmdir "$_efb_l" 2>/dev/null || true
        mkdir "$_efb_l" 2>/dev/null || return 0
    fi

    (
        trap - EXIT HUP INT TERM
        eol_fetch
        rmdir "$_efb_l" 2>/dev/null || true
    ) >/dev/null 2>&1 </dev/null &
}

# eol_table - the releases known, a line each: product, release, the day
# its support ends (or -), 1 when it ended, its place (1 the newest), 1
# for a long term one, and the newest version of it (or -)
eol_table() {
    for _et_f in "$(eol_dir)"/*.json; do

        if [ -f "$_et_f" ]; then
            _et_p=${_et_f##*/}
            awk -v p="${_et_p%.json}" '
                { s = s " " $0 }
                END {
                    i = index(s, "\"releases\"")
                    if (i == 0)
                        exit
                    s = substr(s, i)
                    gsub(/[ \t\r]+/, " ", s)
                    gsub(/ *: */, ":", s)
                    gsub(/ *, */, ",", s)
                    gsub(/ *\{ */, "{", s)
                    gsub(/ *\} */, "}", s)
                    # The newest version of a release goes under a name of
                    # its own, so that "name" is only that of a release
                    gsub(/"latest":\{"name":/, "{\"newest\":", s)
                    n = split(s, part, /\{"name":/)
                    rank = 0
                    for (k = 2; k <= n; k++) {
                        if (!match(part[k], /^"[^"]*"/))
                            continue
                        name = substr(part[k], 2, RLENGTH - 2)
                        eol = "-"
                        if (match(part[k], /"eolFrom":"[0-9-]+"/))
                            eol = substr(part[k], RSTART + 11, RLENGTH - 12)
                        ended = (part[k] ~ /"isEol":true/ ? 1 : 0)
                        lts = (part[k] ~ /"isLts":true/ ? 1 : 0)
                        latest = "-"
                        if (match(part[k], /"newest":"[^"]*"/))
                            latest = substr(part[k], RSTART + 10, RLENGTH - 11)
                        printf "%s\t%s\t%s\t%s\t%d\t%d\t%s\n", p, name, eol, ended, ++rank, lts, latest
                    }
                }' "$_et_f"
        fi
    done
}

# center_load - the tree and what the cache knows, read again
center_load() {
    # shellcheck disable=SC2046
    set -- $(all_targets)
    c_count=$#
    hosts_tree "$@" >"$stage/c.tree"
    center_shown
    status_table "$@" >"$stage/c.rows"
    hosts_dups >"$stage/c.dups"
    hosts_twice | awk -F '\t' '{ print $1 "\t" $2 "\t#twice" }' >>"$stage/c.dups"
    center_backups >"$stage/c.backups"
    eol_table >"$stage/c.eol" 2>/dev/null || : >"$stage/c.eol"
    c_build=$(checkout_build)
    c_warn_days=$(backup_warn)
    c_near_min=$(run_near)
    c_dirty=1
    # A reboot that waits somewhere: the overview counts down to it
    c_rsched=0

    if grep -q ' rsched=1 ' "$stage/c.rows" 2>/dev/null; then
        c_rsched=1
    fi
}

# center_shown - the rows of the overview: the tree, or with a tag chosen
# (F) the hosts that have it, in their groups, all in one group of the tag's
# name. What goes down with a host and the like is read from the whole
# tree, c.tree
center_shown() {
    hosts_tags >"$stage/c.tags"

    # The last host with it lost it
    if [ -n "${c_tag:-}" ] && ! cut -f 1 "$stage/c.tags" | grep -qxF -- "$c_tag"; then
        center_tag ""
        c_msg="no host has that tag any more"
    fi

    if [ -z "${c_tag:-}" ]; then
        cp "$stage/c.tree" "$stage/c.shown"
        return 0
    fi

    awk -F '\t' -v OFS='\t' -v tag="$c_tag" -v tf="$stage/c.tags" '
        FILENAME == tf {
            if ($1 == tag)
                want[$2] = 1
            next
        }
        {
            row[++n] = $0
            kind[n] = $1
            key[n] = $3
            np = split($5, p, " ")
            last[n] = (np > 0 ? p[np] : "")

            if ($1 == "host" && ($3 in want)) {
                keep[$3] = 1
                hosts++

                # Its groups stay, a host above it only with the tag
                for (j = 1; j <= np; j++)
                    if (p[j] ~ /^group:/) {
                        keep[p[j]] = 1
                        inside[p[j]]++
                    }
            }
        }
        END {
            top = "group:@" tag
            print "group", 0, top, "@" tag, "", hosts + 0

            for (i = 1; i <= n; i++) {
                if (kind[i] == "guest" && (last[i] in keep) && last[i] !~ /^group:/)
                    keep[key[i]] = 1

                if (!(key[i] in keep))
                    continue

                split(row[i], f, "\t")
                np = split(f[5], p, " ")
                way[i] = top
                over[i] = top

                for (j = 1; j <= np; j++)
                    if (p[j] in keep) {
                        way[i] = way[i] " " p[j]
                        over[i] = p[j]
                    }

                under[over[i]]++
            }

            for (i = 1; i <= n; i++) {
                if (!(key[i] in keep))
                    continue

                split(row[i], f, "\t")
                print f[1], split(way[i], p, " "), f[3], f[4], way[i], (kind[i] == "group" ? inside[key[i]] : under[key[i]] + 0), f[7], f[8]
            }
        }' "$stage/c.tags" "$stage/c.tree" >"$stage/c.shown"
}

# center_tag TAG - show the hosts with it, every row open; empty: all of
# them, with the rows open that were. The marks go: one on a host that is
# not shown would be acted on unseen
center_tag() {
    if [ -n "${c_tag:-}" ]; then
        c_open=$c_open_all
    fi

    c_tag=$1
    c_marks=""
    c_pos=1
    c_dirty=1

    if [ -n "$c_tag" ]; then
        c_open_all=$c_open
        center_shown
        c_open=$(awk -F '\t' '$1 == "group" { printf "%s ", $3 }' "$stage/c.shown")
    fi
}

# center_tag_pick - F: which hosts to show, a menu of the tags
center_tag_pick() {
    if [ ! -s "$stage/c.tags" ]; then
        c_msg="F shows the hosts with a tag: none has one yet (tags=kvm,prod on its line, S for the hosts file)"
        return 0
    fi

    printf '%s\n' "Which hosts to show. Tags are tags= in $(hosts_file)" >"$stage/header"
    {
        printf 'tag:\tEvery host\tin its group\n'
        cut -f 1 "$stage/c.tags" | sort | uniq -c | awk '{ print "tag:" $2 "\t@" $2 "\t" $1 " host(s)" }'
    } >"$stage/items"
    mkdir -p "$stage/pos"
    tui=1
    menu_free=0
    answer=""
    choice=""
    ui_menu "Show"
    ui_invalidate
    : >"$stage/header"

    case "$choice" in
    tag:*)
        center_tag "${choice#tag:}"
        center_shown
        ;;
    esac
}

# center_every - every host, of those with the tag that is shown
center_every() {
    if [ -n "${c_tag:-}" ]; then
        center_under "group:@$c_tag"
    else
        all_targets
    fi
}

# center_backups - what is known of the hosts' backups, a line each: name,
# when last checked and last changed (seconds since the epoch), why the
# last try failed, how many are kept, the newest one's size and note
center_backups() {
    _cb_base=$(backup_dir)
    backup_dirs >"$stage/c.bdirs"
    : >"$stage/c.bstates"

    # The state and the runs of each host, without a program per host:
    # the overview reads this at every start and reload
    while IFS='	' read -r _cb_k _cb_d _cb_o; do
        _cb_hd=$_cb_base/$_cb_d

        # Kept as before 0.9.68 (.parts, under its key, NAME-ON): moved
        if [ ! -d "$_cb_hd/state" ]; then

            case "$_cb_k" in
            *[!A-Za-z0-9._@-]*) _cb_old=_ ;;
            *) _cb_old=$_cb_k ;;
            esac

            if [ -d "$_cb_hd/.parts" ] || backup_old "$_cb_base/$_cb_old" || { [ -n "$_cb_o" ] && backup_old "$_cb_base/$_cb_o"; }; then
                backup_migrate "$_cb_k" "$_cb_hd"
            fi
        fi

        if [ ! -f "$_cb_hd/state/state" ]; then
            continue
        fi

        _cb_n=0

        for _cb_r in "$_cb_hd"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]*; do

            if [ -f "$_cb_r/MANIFEST" ]; then
                _cb_n=$((_cb_n + 1))
            fi
        done

        printf '%s\t%s\t%s\n' "$_cb_k" "$_cb_n" "$_cb_hd/state/state" >>"$stage/c.bstates"
    done <"$stage/c.bdirs"

    # What other control centers fetched of each host (this one passed it
    # on): the last time one fetched its system and it went well
    : >"$stage/c.bfetched"

    if [ -d "$state_dir/fetched" ]; then

        for _cb_f in "$state_dir/fetched"/*; do

            if [ -f "$_cb_f" ]; then
                awk -F '\t' -v k="${_cb_f##*/}" '$3 == "settings" && $4 == 0 { t = $1; c = $2 } END { if (t != "") print k "\t" t "\t" c }' "$_cb_f" >>"$stage/c.bfetched"
            fi
        done
    fi

    # One awk for all of them
    awk -F '\t' '
        FILENAME == ff {
            ft[$1] = $2
            fc[$1] = $3
            next
        }
        {
            delete v
            while ((getline line < $3) > 0) {
                e = index(line, "=")
                if (e > 0)
                    v[substr(line, 1, e - 1)] = substr(line, e + 1)
            }
            close($3)
            # Kept elsewhere since: that one counts
            if (($1 in ft) && ft[$1] + 0 > v["checked"] + 0) {
                v["checked"] = ft[$1]
                v["error"] = ""
                v["note"] = "kept at " fc[$1]
            }
            delete ft[$1]
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $1, v["checked"], v["changed"], v["error"], $2, v["size"], v["note"], v["tried"]
        }
        END {
            for (k in ft)
                printf "%s\t%s\t\t\t0\t\t%s\n", k, ft[k], "kept at " fc[k]
        }' ff="$stage/c.bfetched" "$stage/c.bfetched" "$stage/c.bstates"
}

# center_view - the visible rows: key, kind, rows under it, the keys
# above it, a colour marker and the text in columns for the screen width
center_view() {
    _cv_w=$((TERM_COLS - 5))

    # GATE: where this machine uses the restricted way in, or has a key
    # for it, or a host has it
    _cv_gw=0

    if [ "$access" = gate ] || [ -f "$(gate_key)" ] || grep -q '[[:space:]]gate=[a-z_]' "$stage/c.rows" 2>/dev/null; then
        _cv_gw=5
    fi

    cat "$(gate_tests_file)" >"$stage/c.gates" 2>/dev/null || : >"$stage/c.gates"

    # SNAP: where a host has said whether a release upgrade takes a
    # snapshot first
    _cv_sw=0

    if grep -q '[[:space:]]snap=[a-z]' "$stage/c.rows" 2>/dev/null; then
        _cv_sw=5
    fi

    # The hosts whose line of the hosts file says where their disks are
    _cv_so=$(hosts_scan lines 2>/dev/null | awk '/ snap=/ { printf "%s ", $1 }' || true)

    # As wide as the longest name with its indent, if the screen has room
    _cv_nw=$(awk -F '\t' '{ l = $2 * 2 + length($4) + ($1 == "group" ? 9 : 7); if (l > m) m = l } END { print m + 0 }' "$stage/c.shown")
    # The check box of each row: a host marked [x]; a group, or a host with
    # others under it (a dom0), [x] when all of it is marked, [-] when some
    _cv_box=$(center_box_marks)

    if [ "$_cv_nw" -gt $((_cv_w - 85 - _cv_gw)) ]; then
        _cv_nw=$((_cv_w - 85 - _cv_gw))
    fi

    # The local time of day of a run: seconds east of UTC here
    _cv_off=$(date +%z | awk '{ s = (substr($0, 1, 1) == "-" ? -1 : 1); print s * (substr($0, 2, 2) * 3600 + substr($0, 4, 2) * 60) }')

    if [ "$_cv_nw" -lt 12 ]; then
        _cv_nw=12
    fi

    # A cell with a problem is red (needs you) or yellow (wants a look), and
    # so is the name; a host that is fine and a group of such are green, a
    # guest not in the hosts file stays plain. A closed row counts the
    # problems under it. The last field is the reasons in words, for the
    # line under the rows. RUN AT is the daily run in local time here; a
    # host whose run starts within RUN_NEAR_MIN of the one of the host it
    # is under (a guest and its dom0) is yellow there
    awk -F '\t' -v OFS='\t' -v rf="$stage/c.rows" -v df="$stage/c.dups" -v open=" $c_open " -v marks=" $c_marks " -v now="$(date +%s)" -v off="${_cv_off:-0}" \
        -v bf="$stage/c.backups" -v bwarn="${c_warn_days:-7}" -v near_min="${c_near_min:-30}" -v ef="$stage/c.eol" -v ci="$C_INFO" \
        -v today="$(date +%Y-%m-%d)" -v soon="$(date -d "@$(($(date +%s) + 90 * 86400))" +%Y-%m-%d 2>/dev/null || date +%Y-%m-%d)" \
        -v build="$c_build" -v nw="$_cv_nw" -v nb="$((_cv_w - _cv_nw - 74 - _cv_gw - _cv_sw))" -v gw="$_cv_gw" -v sw="$_cv_sw" -v so=" $_cv_so" -v lgw="$(conf_number LOG_GROWTH_WARN_MB 500 0 1000000)" -v gf="$stage/c.gates" -v cw="$C_WARN" -v cb="$C_BAD" -v cg="$C_GOOD" -v ce="$C_END" \
        -v hosts="$(hosts_file)" -v raw="${c_raw:-0}" -v bq="$(backup_queue_marks)" -v boxes="$_cv_box" -v rbt="$(awk -F '\t' '{ printf "%s=%s%s ", $1, $2, ($4 == "start" ? "s" : "") }' "$(rebooting_file)" 2>/dev/null || true)" '
        # rebooting NAME - when a host that reboots now was told to (the
        # hosts of rbt, NAME=TIME each), 0 for a host that does not
        function rebooting(name,    i, k, p, e) {
            if (!rb_read) {
                rb_read = 1
                k = split(rbt, p, " ")
                for (i = 1; i <= k; i++) {
                    e = index(p[i], "=")
                    rb_at[substr(p[i], 1, e - 1)] = substr(p[i], e + 1) + 0
                    # "s" after the time: a guest that was started
                    rb_new[substr(p[i], 1, e - 1)] = (p[i] ~ /s$/)
                }
            }
            return (name in rb_at ? rb_at[name] : 0)
        }
        # under_holder(path) - one of the hosts it is under in the tree is
        # a Xen dom0 or a Proxmox VE host
        function under_holder(path,    i, k, p, q) {
            k = split(path, p, " ")
            for (i = 1; i <= k; i++) {
                if (!(p[i] in row))
                    continue
                split(row[p[i]], q, "\t")
                if (q[5] ~ /Xen dom0/ || q[8] ~ /(^| )pve=[^- ]/)
                    return 1
            }
            return 0
        }
        # size_text KIB - "412 MB", "1.3 GB", "800 KB"
        function size_text(k) {
            if (k >= 1048576)
                return sprintf("%.1f GB", k / 1048576)
            if (k >= 1024)
                return sprintf("%d MB", k / 1024)
            return sprintf("%d KB", k)
        }
        function newer(a, b,    x, y, i, k, m) {
            sub(/ .*/, "", a)
            sub(/ .*/, "", b)
            k = split(a, x, ".")
            m = split(b, y, ".")
            for (i = 1; i <= k || i <= m; i++) {
                if (x[i] + 0 > y[i] + 0)
                    return 1
                if (x[i] + 0 < y[i] + 0)
                    return 0
            }
            return 0
        }
        function cell(s, n) {
            if (length(s) > n)
                s = substr(s, 1, n - 2) ".."
            return sprintf("%-" n "s", s)
        }
        function paint(s, sev) {
            return (sev == 2 ? cb s ce : (sev == 1 ? cw s ce : (sev == 3 ? ci s ce : (sev < 0 ? cg s ce : s))))
        }
        # osrel - the system of the host in hand (inf), short, and in
        # ossev how it stands: -1 the newest release, 3 supported, 1 its
        # support ends within 90 days, 2 it ended, 0 not known; oswhy says
        # it in words. No warning for the newest one, there is nothing to
        # go to. OpenWrt supports that until the next is out: the day of
        # it is only when that is planned
        function osrel(   o, v, prod, key, alt, k, d, e, lab) {
            o = inf["os"]
            v = inf["osver"]
            ossev = 0
            oswhy = ""
            if (inf["pve"] != "" && inf["pve"] != "-") {
                prod = "proxmox-ve"
                v = inf["pve"]
                lab = "pve " v
                key = v
                sub(/\.[0-9]+.*$/, "", key)
                alt = v
                sub(/\..*$/, "", alt)
            } else if (o == "alpine") {
                prod = "alpine-linux"
                lab = "alp " v
                key = v
                if (match(key, /^[0-9]+\.[0-9]+/))
                    key = substr(key, 1, RLENGTH)
            } else if (o == "debian" || o == "raspbian") {
                prod = "debian"
                lab = (o == "raspbian" ? "rpi " : "deb ") v
                key = v
                sub(/\..*$/, "", key)
            } else if (o == "ubuntu") {
                prod = "ubuntu"
                lab = "ubu " v
                key = v
                if (match(key, /^[0-9]+\.[0-9]+/))
                    key = substr(key, 1, RLENGTH)
            } else if (o == "openwrt") {
                # The release series here, the release is its version
                prod = "openwrt"
                key = v
                if (match(key, /^[0-9]+\.[0-9]+/))
                    key = substr(key, 1, RLENGTH)
                lab = "owrt " key
                orel = eollatest[prod, key]
            } else
                return (o == "" || o == "-" ? "-" : o)
            if (v == "" || v == "-")
                return (o == "" ? "-" : o)
            k = prod SUBSEP key
            if (!(k in eolday) && alt != "")
                k = prod SUBSEP alt
            if (!(k in eolday))
                return lab
            e = eolday[k]
            if (prod == "openwrt" && eolrank[k] == 1)
                ossev = -1
            else if (eolend[k] == 1 || (e != "-" && e <= today)) {
                ossev = 2
                oswhy = "OS release out of support" (e != "-" ? " since " e : "")
            } else if (e != "-" && e <= soon && eolrank[k] != 1) {
                ossev = 1
                oswhy = "OS release out of support on " e
            } else if (eolrank[k] == 1)
                ossev = -1
            else if (eollts[k] == 1 && (prod in newestlts) && k == prod SUBSEP newestlts[prod])
                # A long term release is current until the next one is out
                ossev = -1
            else if (eollts[k] == 1 && (prod in newestlts)) {
                ossev = 3
                oswhy = "a newer LTS release is out: " newestlts[prod]
            } else {
                ossev = 3
                d = newest[prod]
                oswhy = "a newer OS release is out: " d
            }
            return lab
        }
        function key4(v) {
            return (match(v, /^[0-9]+\.[0-9]+/) ? substr(v, 1, RLENGTH) : v)
        }
        # owrtnext SERIES - ", to X", the series of OpenWrt after that one
        function owrtnext(k,   x, y) {
            for (x in eolrank) {
                split(x, y, SUBSEP)
                if (y[1] == "openwrt" && (("openwrt" SUBSEP k) in eolrank) && eolrank[x] == eolrank["openwrt", k] - 1)
                    return ", to " y[2]
            }
            return ""
        }
        function age(t) {
            if (t !~ /^[0-9]+$/)
                return (t == "?" ? "?" : "-")
            t = now - t
            if (t < 0)
                t = 0
            if (t < 3600)
                return int(t / 60) "m"
            if (t < 172800)
                return int(t / 3600) "h"
            return int(t / 86400) "d"
        }
        # fit NOTES VISIBLE TEXT SEV - TEXT added to NOTES, cut to the room
        # left; nvis is then the visible length
        function fit(t, vis, s, sev,   sep, room) {
            sep = (vis == 0 ? "" : ", ")
            room = nb - vis - length(sep)
            if (room < 3 || vis < 0) {
                nvis = (vis < 0 ? vis : -1)
                return t
            }
            if (length(s) > room)
                s = substr(s, 1, room - 2) ".."
            nvis = vis + length(sep) + length(s)
            return t sep paint(s, sev)
        }
        # left_text SECONDS - "45s", "4m 20s" or "2h 05m"
        function left_text(t) {
            if (t < 60)
                return t "s"
            if (t < 3600)
                return int(t / 60) "m " sprintf("%02d", t % 60) "s"
            return int(t / 3600) "h " sprintf("%02d", int(t % 3600 / 60)) "m"
        }
        # hhmm TIME - the local time of day here
        function hhmm(t) {
            t = (t + off) % 86400
            if (t < 0)
                t += 86400
            return sprintf("%02d:%02d", int(t / 3600), int(t % 3600 / 60))
        }
        # note TEXT SEV - a reason of the host in hand
        function note(s, sev) {
            nl = nl (nl == "" ? "" : " || ") sev ":" s
            notes = fit(notes, nvis, s, sev)
            why = why (why == "" ? "" : ", ") s
            if (sev > worst)
                worst = sev
        }
        BEGIN {
            print "-", "head", 0, "", "", cell(" HOST", nw) " " cell("OS", 11) "  " cell("VERSION", 8) " " (gw ? cell("GATE", 4) " " : "") cell("NEXT", 7) " " \
                cell("RUN AT", 6) " " cell("LAST RUN", 15) " " cell("UP", 5) " " cell("PKGS", 5) " " cell("BACKUP", 6) (sw ? " " cell("SNAP", 4) : "") " NOTES", ""
        }
        FILENAME == rf { row[$1] = $0; next }
        FILENAME == df {
            if ($3 == "#twice")
                twice[$1] = $2
            else
                dup[$1] = $2
            next
        }
        FILENAME == bf { bk[$1] = $0; next }
        FILENAME == gf { gt[$1] = $3; next }
        FILENAME == ef {
            eolday[$1, $2] = $3
            eolend[$1, $2] = $4
            eolrank[$1, $2] = $5
            eollts[$1, $2] = $6
            eollatest[$1, $2] = $7
            if ($5 == 1)
                newest[$1] = $2
            # The newest long term release (Ubuntu): the first of the list
            if ($6 == 1 && !($1 in newestlts))
                newestlts[$1] = $2
            next
        }
        {
            n++
            kind[n] = $1
            key[n] = $3
            # A guest that is ignored, shown when H asked for them
            igd[n] = ($1 == "guest" && $7 == "ignored")
            sub_[n] = $6
            path[n] = $5
            ind = ""
            for (i = 0; i < $2; i++)
                ind = ind "  "
            sign = "  "
            if ($6 > 0)
                sign = (index(open, " " $3 " ") ? "- " : "+ ")
            # Its check box: [x], [-] some under it, [ ]; none for a guest
            # that is not in the hosts file
            bx = "    "
            if ((bi = index(boxes, " " $3 ":")) > 0) {
                bc = substr(boxes, bi + length($3) + 2, 1)
                bx = "[" (bc == "_" ? " " : bc) "] "
            }
            label[n] = bx ind sign ($1 == "group" ? "[" $4 "]" : ($1 == "host" && $8 != "" ? $8 : $4))
            sev[n] = 0
            depth[n] = $2
            disp[n] = ($1 == "host" && $8 != "" ? $8 : $4)
            if ($1 != "host")
                next

            split(row[$4], f, "\t")
            delete inf
            ni = split(f[8], kv, " ")
            for (i = 1; i <= ni; i++)
                if ((e = index(kv[i], "=")) > 0)
                    inf[substr(kv[i], 1, e - 1)] = substr(kv[i], e + 1)
            notes = ""
            nl = ""
            res = ""
            nvis = 0
            why = ""
            worst = 0
            rbat = rebooting($4)
            if ($4 in dup)
                note("same address as " dup[$4], 2)
            if ($4 in twice)
                note("on " twice[$4] " lines of the hosts file: on= another host on each, or names of their own", 2)
            orel = ""
            os = osrel()
            if (ossev == 2 || ossev == 1)
                note(oswhy, ossev)
            # A router has no daily run of autoupgrade to speak of
            isr = (inf["os"] == "openwrt")
            if (isr)
                f[7] = "-"
            # The version alone: every delivery has a version of its own,
            # the commit is in the details (i)
            ver = f[4]
            sub(/ *\(.*$/, "", ver)
            vsev = 0
            # Its host says that it does not run, and it has not answered
            # since
            offon = ""
            if ($9 != "") {
                offon = $9
                sub(/:.*/, "", offon)
                split(row[offon], q, "\t")
                if (f[3] != "unreachable" && f[2] > q[2])
                    offon = ""
            }
            if (offon != "" && !rbat) {
                note("not running on " offon " (W starts it)", 1)
                inf["boot"] = "-"
                ver = (f[4] == "-" || f[4] == "" ? "-" : ver)
            } else if (f[3] == "unreachable") {
                # One that reboots says so with the notes below instead
                if (!rbat)
                    note("unreachable" (f[9] ~ /^host key not known/ ? ": host key not known, s accepts it" : (f[9] != "" ? ": " f[9] : "")), 2)
                ver = (f[4] == "-" || f[4] == "" ? "-" : ver)
            } else if (f[3] == "router") {
                # OpenWrt: its release against the newest of its series,
                # and whether there is a newer series. One before 24.10 is
                # taken further one series at a time
                vsev = (orel == "" || orel == "-" ? 0 : -1)
                if (ver ~ /^[0-9]+\./ && ver + 0 < 24) {
                    note("too old: B takes it one series further" owrtnext(key4(ver)), 1)
                    vsev = 2
                } else if (orel != "" && orel != "-" && newer(orel, ver)) {
                    note("OpenWrt " orel " is out: b upgrades it", 1)
                    vsev = 1
                }
                if (ossev == 3)
                    note(oswhy, 0)
            } else if (f[3] == "none") {
                note("not installed", 2)
                ver = "-"
                vsev = 2
            } else if (f[3] == "unknown") {
                note("never asked", 1)
                ver = "?"
                vsev = 1
            } else if (newer(f[4], build)) {
                # Nothing to do on the host: the build here is the old one
                note("newer version than the one deployed from here", 0)
                vsev = 0
            } else if (f[4] != build) {
                note("older version", 1)
                vsev = 1
            } else
                vsev = -1

            # The md arrays and ZFS pools: what is broken, or a sign of it
            if (inf["disks"] ~ /^[12]:/) {
                dn = split(inf["disks"], dl, ",")
                for (di = 1; di <= dn; di++) {
                    dt = substr(dl[di], 3)
                    gsub(/~/, " ", dt)
                    gsub(/;/, ",", dt)
                    note(dt, substr(dl[di], 1, 1) + 0)
                }
            }

            # The next run: a cached time that has passed comes round again
            nx = inf["next"]
            sched = f[7]
            nsev = 0
            nxt = "-"
            runat[n] = (sched == "none" ? "none" : "-")
            daily[n] = (sched ~ /^daily/)
            if (nx ~ /^[0-9]+$/) {
                step = (sched ~ /^daily/ ? 86400 : (sched ~ /^(Sun|Mon|Tue|Wed|Thu|Fri|Sat) / ? 604800 : 0))
                while (step > 0 && nx <= now)
                    nx += step
                if (nx > now) {
                    left = nx - now
                    nxt = (left < 3600 ? int(left / 60) "m" : (left < 172800 ? int(left / 3600) "h" : int(left / 86400) "d"))
                    nxt = (sched ~ /~/ ? "~" : "") nxt
                    nxe[n] = nx
                    runat[n] = (sched ~ /~/ ? "~" : "") hhmm(nx)
                }
            } else if (sched == "none") {
                nxt = "none"
                if (f[3] == "ok") {
                    nsev = 1
                    note("no daily run", 1)
                }
            }

            run = "-"
            rsev = 0
            if (inf["run"] == "?")
                run = "?"
            else if (inf["run"] ~ /^[0-9]+:/) {
                e = index(inf["run"], ":")
                res = tolower(substr(inf["run"], e + 1))
                if (res == "reboot_pending")
                    res = "reboot due"
                else if (res == "rebooting")
                    res = (rbat ? "rebooting" : inf["rsched"] == 1 ? "reboot wait" : (inf["boot"] ~ /^[0-9]+$/ && inf["boot"] + 0 < substr(inf["run"], 1, e - 1) + 0 ? "not rebooted" : "rebooted"))
                else if (res == "action_needed")
                    res = "action"
                run = age(substr(inf["run"], 1, e - 1)) " " res
                if (res == "failed") {
                    rsev = 2
                    note("last run failed", 2)
                } else if (res == "action") {
                    rsev = 1
                    note("last run wants action", 1)
                }
            } else if (f[3] == "ok" && f[8] != "-")
                run = "never"

            # Told to reboot now from here: no countdown, it is asked
            # again until it is back
            if (rbat)
                note((rb_new[$4] ? "starting... " : "rebooting... ") left_text(now > rbat ? now - rbat : 0), 1)
            else {
                if (inf["running"] == 1)
                    note("running now", 0)
                # Guests that start with it and do not run
                off_n = split(inf["offs"], q, ",")
                off_l = ""
                for (i = 1; i <= off_n; i++)
                    if (q[i] ~ /^!/)
                        off_l = off_l (off_l == "" ? "" : ", ") substr(q[i], 2)
                if (off_l != "")
                    note("of the guests that start with it these do not run: " off_l, 1)
                if (inf["rsched"] == 1 && inf["rat"] ~ /^[0-9]+$/)
                    note(inf["rat"] + 0 > now ? "reboot in " left_text(inf["rat"] - now) : "reboot due, r asks again", 1)
                else if (inf["rsched"] == 1)
                    note("reboot scheduled", 1)
                else if (inf["pending"] == 1)
                    note("reboot pending", 1)
            }
            if (inf["waiting"] != "" && inf["waiting"] != "-")
                note(split(inf["waiting"], wg, ",") " guest(s) wait, W starts them", 1)
            # A router: a WireGuard interface on which nobody answers (not
            # a server: its clients come and go), and its flash (settings
            # that do not fit are lost)
            if (isr && inf["wgr"] != "" && inf["wgr"] != "-") {
                wn = split(inf["wgr"], wl, ",")
                for (wi = 1; wi <= wn; wi++) {
                    split(wl[wi], wp, ":")
                    if (wp[2] ~ /^0\/[1-9]/ && wp[3] != "in")
                        note(wp[1] ": no peer with a handshake", 1)
                }
            }
            if (isr && inf["ovl"] + 0 >= 90)
                note("its writable flash is " inf["ovl"] "% full", (inf["ovl"] + 0 >= 97 ? 2 : 1))
            # The logs. Logs are rotated: what they gain in an hour says
            # little, so how fast they grow is what they gained over the
            # last week (the oldest point of logh=, a week old). Said
            # when above lgw MB a day or when their file system would be
            # full within a week at that. The rate of now (two answers
            # half an hour apart) only counts when it fills the file
            # system within a day, before any rotation comes
            lgnow = 0
            if (inf["logkb"] ~ /^[0-9]+$/ && inf["logkb0"] ~ /^[0-9]+$/ && inf["logat"] - inf["logat0"] >= 1800) {
                lgd = (inf["logkb"] - inf["logkb0"]) / (inf["logat"] - inf["logat0"]) * 86400
                if (lgd > 0 && inf["logfree"] ~ /^[0-9]+$/ && inf["logfree"] / lgd < 1) {
                    lgnow = 1
                    note("logs fill their disk in less than a day as they grow now (+" size_text(lgd / 24) " an hour)", 2)
                }
            }
            if (!lgnow && inf["logkb"] ~ /^[0-9]+$/ && split(inf["logh"], lgh, ",") > 0) {
                split(lgh[1], lgp, ":")
                if (inf["logat"] - lgp[1] >= 561600) {
                    lgd = (inf["logkb"] - lgp[2]) / (inf["logat"] - lgp[1]) * 86400
                    if (lgd > 0 && inf["logfree"] ~ /^[0-9]+$/ && inf["logfree"] / lgd < 7)
                        note("logs fill their disk in " int(inf["logfree"] / lgd) " day(s) (+" size_text(lgd) " a day over the last week)", 2)
                    else if (lgw > 0 && lgd > lgw * 1024)
                        note("logs grow " size_text(lgd) " a day over the last week", 1)
                }
            }
            # The WireGuard watchdog: a tunnel it could not bring back,
            # one it is at, or how often it did in the last day
            if (inf["wgw"] != "" && inf["wgw"] != "-") {
                wn = split(inf["wgw"], wl, ",")
                for (wi = 2; wi <= wn; wi++) {
                    split(wl[wi], wp, ":")
                    if (wp[2] == "failed")
                        note(wp[1] ": no handshake for " left_text(now - wp[5]) ", the watchdog could not bring it back", 2)
                    else if (wp[2] == "stuck")
                        note(wp[1] ": no handshake, the watchdog is at it", 1)
                    else if (wp[2] == "partly")
                        note(wp[1] ": a peer without a handshake, the others work", 1)
                    else if (wp[3] + 0 > 0 && now - wp[4] < 86400)
                        note(wp[1] " brought back " wp[3] " time(s), last " left_text(now - wp[4]) " ago", 0)
                    # Its own rule: every tunnel has a keepalive
                    if (wp[6] + 0 > 0)
                        note(wp[1] ": " wp[6] " peer(s) without a keepalive, a stuck tunnel is only noticed when used", 1)
                }
            }
            # A snapshot before a release upgrade: on, off, or not said
            # (-). On is green when it is known who takes it: the host
            # itself (datasets of its own), the host it is a guest of, or
            # the one its line of the hosts file names (snap=). A guest
            # that is down when its host is asked is known by on=
            snp = "-"
            ssev = 0
            if (inf["snap"] == "release") {
                snp = "on"
                ssev = -1
                if (inf["snapown"] + 0 == 0 && $7 == "" && $9 == "" && !index(so, " " $4 " ") && !under_holder($5)) {
                    ssev = 1
                    note("snapshot is on, but no host is known that holds its disks: SNAPSHOT_DATASETS there, or snap= on its line", 1)
                }
            } else if (inf["snap"] == "no")
                snp = "off"
            if (f[8] == "-" && f[3] == "ok")
                note("r asks for the times", 0)

            # The backup kept here: since it was last checked against
            # the host; yellow when the last try failed or it got old
            bkp = "-"
            bsev = 0
            if ($4 in bk) {
                split(bk[$4], b, "\t")
                if (b[2] ~ /^[0-9]+$/) {
                    bkp = age(b[2])
                    if (bwarn > 0 && now - b[2] > bwarn * 86400) {
                        bsev = 1
                        note("backup " bkp " old, p fetches one", 1)
                    }
                }
                if (b[4] != "") {
                    bsev = 1
                    if (bkp == "-")
                        bkp = "failed"
                    # When: it stays until a backup went well, also after
                    # what stood in its way was put right
                    note("backup failed" (b[8] ~ /^[0-9]+$/ ? " " age(b[8]) " ago" : "") " (p tries again): " b[4], 1)
                }
            }

            # Its backup goes on now, or waits in the queue
            if (index(bq, " " $4 "=now ")) {
                bkp = "now"
                note("backup going on now (v shows it)", 0)
            } else if (index(bq, " " $4 "=queued ")) {
                bkp = "queued"
                note("backup waits in the queue", 0)
            }

            # The same as data (--export): what the cells are made of
            if (raw) {
                rune = ""
                rres = (run == "-" ? "" : run)
                if (inf["run"] ~ /^[0-9]+:/) {
                    rune = substr(inf["run"], 1, index(inf["run"], ":") - 1)
                    rres = res
                }
                bke = ""
                if (($4 in bk) && b[2] ~ /^[0-9]+$/)
                    bke = b[2]
                rawr[n] = f[3] OFS os OFS ossev + 0 OFS ver OFS vsev OFS (n in nxe ? nxe[n] : "") OFS nsev OFS sched OFS runat[n] OFS \
                    rune OFS rres OFS rsev OFS inf["boot"] OFS inf["pkgs"] OFS bke OFS (bkp == "-" ? "" : bkp) OFS bsev
                rawz[n] = f[8] OFS f[5] OFS f[4] OFS f[2] OFS $7
                nlist[n] = nl
            }

            sev[n] = worst
            reason[n] = why
            name[n] = $4
            vis[n] = nvis
            # The restricted way in: ok (its test worked), fail (it did
            # not), yes (there, not tried from here), no (not set up),
            # ? (the host has not said)
            gate = "?"
            gsev = 0
            if (inf["gate"] ~ /^[a-z_]/) {
                gate = ($4 in gt ? gt[$4] : "yes")
                gsev = (gate == "ok" ? -1 : (gate == "fail" ? 2 : 0))
            } else if (inf["gate"] == "-") {
                gate = "no"
                gsev = (isr ? 0 : 1)
            }
            gatez[n] = gate OFS gsev
            snapz[n] = snp OFS ssev
            offz[n] = offon
            pre[n] = paint(cell(os, 11), ossev) "  " paint(cell(ver, 8), vsev) " " (gw ? paint(cell(gate, 4), gsev) " " : "") paint(cell(nxt, 7), nsev)
            asev[n] = nsev
            post[n] = paint(cell(run, 15), rsev) " " cell(age(inf["boot"]), 5) " " cell(age(inf["pkgs"]), 5) " " paint(cell(bkp, 6), bsev) (sw ? " " paint(cell(snp, 4), ssev) : "") " " notes
            idx[$3] = n
        }
        END {
            # A run within near_min minutes of the one of the host above
            # (its dom0): the time of day for two daily runs
            for (i = 1; i <= n; i++) {
                if (kind[i] != "host" || nxe[i] == "")
                    continue
                np = split(path[i], p, " ")
                if (np == 0 || !(p[np] in idx) || nxe[idx[p[np]]] == "")
                    continue
                j = idx[p[np]]
                d = nxe[i] - nxe[j]
                if (daily[i] && daily[j]) {
                    d %= 86400
                    if (d < 0)
                        d += 86400
                    if (d > 43200)
                        d = 86400 - d
                } else if (d < 0)
                    d = -d
                if (d < near_min * 60) {
                    near[i] = name[j]
                    reason[i] = reason[i] (reason[i] == "" ? "" : ", ") "runs within " near_min " min of " name[j] " (" runat[j] ")"
                    nlist[i] = nlist[i] (nlist[i] == "" ? "" : " || ") "1:runs within " near_min " min of " name[j] " (" runat[j] ")"
                    if (sev[i] < 1)
                        sev[i] = 1
                }
            }

            if (raw) {
                print "fields", "key", "kind", "depth", "name", "path", "sub", "state", "os", "ossev", "ver", "vsev", "next", "nsev", \
                    "sched", "runat", "run_at", "run_res", "rsev", "boot", "pkgs", "bk_at", "bk_txt", "bsev", "sev", "notes", "info", \
                    "system", "version", "asof", "groups", "gate", "gsev", "off", "snap", "ssev"
                for (i = 1; i <= n; i++) {
                    if (kind[i] == "host")
                        print "row", key[i], kind[i], depth[i], disp[i], path[i], sub_[i], rawr[i], sev[i], nlist[i], rawz[i], gatez[i], offz[i], snapz[i]
                    else
                        print "row", key[i], kind[i], depth[i], disp[i], path[i], sub_[i], (igd[i] ? "ignored" : "")
                }
                exit
            }

            for (i = 1; i <= n; i++) {
                if (kind[i] != "host")
                    continue
                text[i] = pre[i] " " paint(cell(runat[i], 6), (i in near ? 1 : asev[i])) " " post[i]
                if (i in near) {
                    text[i] = fit(text[i], vis[i], "near " near[i] "\047s run", 1)
                    vis[i] = nvis
                }
            }

            # What a closed row hides: the problems under it, counted, and
            # which host has which
            for (i = 1; i <= n; i++) {
                if (sev[i] == 0)
                    continue
                np = split(path[i], p, " ")
                for (j = 1; j <= np; j++) {
                    if (sev[i] == 2)
                        bad[p[j]]++
                    else
                        warn[p[j]]++
                    lst[p[j]] = lst[p[j]] (lst[p[j]] == "" ? "" : "; ") name[i] ": " reason[i]
                }
            }

            for (i = 1; i <= n; i++) {
                np = split(path[i], p, " ")
                hide = 0
                for (j = 1; j <= np; j++)
                    if (index(open, " " p[j] " ") == 0)
                        hide = 1
                if (hide)
                    continue
                k = key[i]
                closed = (sub_[i] > 0 && index(open, " " k " ") == 0)
                hidden = (closed && (bad[k] + warn[k]) > 0)
                if (kind[i] == "group") {
                    s = (bad[k] > 0 ? 2 : (warn[k] > 0 ? 1 : -1))
                    t = ""
                    nvis = 0
                    if (hidden && bad[k] > 0)
                        t = fit(t, nvis, bad[k] " problem" (bad[k] == 1 ? "" : "s") " inside", 2)
                    if (hidden && warn[k] > 0)
                        t = fit(t, nvis, warn[k] " warning" (warn[k] == 1 ? "" : "s") " inside", 1)
                    print k, "group", sub_[i], path[i], "", paint(cell(label[i], nw), s) " " cell("", 11) "  " \
                        cell(sub_[i] " host" (sub_[i] == 1 ? "" : "s"), 13) " " cell("", 7) " " cell("", 6) " " cell("", 15) " " \
                        cell("", 5) " " cell("", 5) " " cell("", 6) " " t, (hidden ? lst[k] : "")
                } else if (kind[i] == "guest") {
                    t = fit("", 0, (igd[i] ? "ignored (I shows it again, H hides the ignored)" : "guest, not in the hosts file (a adds it, I ignores it)"), 0)
                    if (hidden && bad[k] > 0)
                        t = fit(t, nvis, bad[k] " problem" (bad[k] == 1 ? "" : "s") " inside", 2)
                    if (hidden && warn[k] > 0)
                        t = fit(t, nvis, warn[k] " warning" (warn[k] == 1 ? "" : "s") " inside", 1)
                    print k, "guest", sub_[i], path[i], (igd[i] ? "ignored" : ""), cell(label[i], nw) " " cell("", 11) "  " cell("-", 13) " " cell("", 7) " " \
                        cell("", 6) " " cell("", 15) " " cell("", 5) " " cell("", 5) " " cell("", 6) " " t, \
                        "a guest (Xen domain, Proxmox VM or container) that is not in " hosts (hidden ? "; " lst[k] : "")
                } else {
                    t = text[i]
                    r = reason[i]
                    s = sev[i]
                    if (hidden) {
                        nvis = vis[i]
                        if (bad[k] > 0)
                            t = fit(t, nvis, bad[k] " problem" (bad[k] == 1 ? "" : "s") " inside", 2)
                        if (warn[k] > 0)
                            t = fit(t, nvis, warn[k] " warning" (warn[k] == 1 ? "" : "s") " inside", 1)
                        r = (r == "" ? "" : r "; ") lst[k]
                        if (bad[k] > 0)
                            s = 2
                        else if (s == 0)
                            s = 1
                    }
                    print k, "host", sub_[i], path[i], "", paint(cell(label[i], nw), (s == 0 ? -1 : s)) " " t, r
                }
            }
        }' "$stage/c.rows" "$stage/c.dups" "$stage/c.backups" "$stage/c.eol" "$stage/c.gates" "$stage/c.shown" >"$stage/c.view"

    if [ "${c_raw:-0}" = 1 ]; then
        grep -v '^-' "$stage/c.view" || true
        return 0
    fi

    c_lines=$(($(wc -l <"$stage/c.view") - 1))

    # The rows as shell variables, read once per view: moving the cursor
    # then costs no file reads (CV_T_N the text, CV_1_N... the fields)
    eval "$(awk -F '\t' '
        # In quotes for the shell; put together piece by piece, as awks
        # differ in what a backslash in a replacement text means
        function q(s,   n, i, a, o) {
            n = split(s, a, "\047")
            o = (n > 0 ? a[1] : "")
            for (i = 2; i <= n; i++)
                o = o "\047\\\047\047" a[i]
            return "\047" o "\047"
        }
        {
            n = NR - 1
            print "CV_1_" n "=" q($1) " CV_2_" n "=" q($2) " CV_3_" n "=" q($3) " CV_4_" n "=" q($4) \
                " CV_T_" n "=" q($5 $6) " CV_7_" n "=" q($7)
        }' "$stage/c.view")"
    c_gen=$((c_gen + 1))
    c_dirty=0
    c_boxes=0
    c_width=$TERM_COLS
}

# center_box_marks - the check box of every row of the tree by the marks,
# as " KEY:x KEY:- KEY:_ ": a host marked x; a group, or a host with
# others under it (a dom0), x when all of it is marked, - when some
center_box_marks() {
    awk -F '\t' -v m=" $c_marks " '
        { k[NR] = $3; kind[NR] = $1; p[NR] = " " $5 " "; mk[NR] = ($1 == "host" && index(m, " " $3 " ")) }
        END {
            for (i = 1; i <= NR; i++) {
                if (kind[i] == "guest")
                    continue
                a = 0
                t = 0
                for (j = 1; j <= NR; j++)
                    if (kind[j] == "host" && (k[j] == k[i] || index(p[j], " " k[i] " "))) {
                        t++
                        a += mk[j]
                    }
                if (t > 0)
                    printf " %s:%s", k[i], (a == t ? "x" : (a > 0 ? "-" : "_"))
            }
            printf " "
        }' "$stage/c.shown"
}

# center_boxes - the marks changed and nothing else: the check boxes of
# the rows there are, put into their texts. The view is not made anew
# (that reads every host's state again, some thirty programs), and only
# the rows whose box changed are drawn anew
center_boxes() {
    _cbx=$(center_box_marks)
    _cbx_n=1

    _cbx_k=""
    _cbx_t=""

    while [ "$_cbx_n" -le "${c_lines:-0}" ]; do
        eval "_cbx_k=\${CV_1_$_cbx_n-}"
        eval "_cbx_t=\${CV_T_$_cbx_n-}"
        _cbx_n=$((_cbx_n + 1))

        case "$_cbx" in
        *" $_cbx_k:"*) ;;
        *) continue ;;
        esac

        _cbx_c=${_cbx#*" $_cbx_k:"}
        _cbx_c=${_cbx_c%"${_cbx_c#?}"}

        if [ "$_cbx_c" = _ ]; then
            _cbx_c=" "
        fi

        # What says how the row, or its first cell, is coloured comes
        # before its box
        _cbx_pre=""

        while :; do
            _cbx_1=${_cbx_t%"${_cbx_t#?}"}

            case "$_cbx_1" in
            '') break ;;
            "$M_WARN" | "$M_GOOD" | "$M_SKIP" | "$M_BAD" | "$C_WARN" | "$C_BAD" | "$C_GOOD" | "$C_INFO" | "$V_ON")
                _cbx_pre=$_cbx_pre$_cbx_1
                _cbx_t=${_cbx_t#?}
                ;;
            *) break ;;
            esac
        done

        case "$_cbx_t" in
        "[$_cbx_c] "*) ;;
        "["?"] "*)
            _cbx_t="${_cbx_pre}[$_cbx_c]${_cbx_t#???}"
            eval "CV_T_$((_cbx_n - 1))=\$_cbx_t"
            ;;
        *)
            # A row that is not as expected: the whole view then
            c_dirty=1
            ;;
        esac
    done

    c_boxes=0

    if [ "$c_dirty" = 1 ]; then
        center_view
    fi
}

# center_field N - field N of the selected row
center_field() {
    eval "printf '%s' \"\${CV_${1}_$c_pos-}\""
}

# center_row SLOT N highlight|"" - view row N (0 the header) on the screen
# row SLOT; drawn by ui_row_set once per view and look, then kept
center_row() {
    _rw_t=""
    _rw_was=""
    eval "_rw_t=\${CV_T_$2-}"
    eval "_rw_was=\${RC_T_${2}_${3:-n}-}"
    _rw_now="$TERM_COLS $_rw_t"

    # Made before from the same text for a screen as wide: as it was. Only
    # the rows that changed are made anew (a mark is one row and those
    # above it), each costs a few programs
    if [ "$_rw_was" = "$_rw_now" ]; then
        eval "SCR_N_$1=\$RC_R_${2}_${3:-n}"
    else
        ui_row_set "$1" "$_rw_t" "$3"
        eval "RC_R_${2}_${3:-n}=\$SCR_N_$1"
        eval "RC_T_${2}_${3:-n}=\$_rw_now"
    fi
}

# center_hosts - the hosts of the selected row: itself, or every host
# under it
center_hosts() {
    if [ -n "$(center_marked)" ]; then
        center_marked
        return 0
    fi

    _ch_key=$(center_field 1)

    case "$(center_field 2)" in
    host) printf '%s ' "$_ch_key" ;;
    group) center_under "$_ch_key" ;;
    esac
}

# center_under KEY - the hosts of the row KEY and every row under it
center_under() {
    awk -F '\t' -v k="$1" '
        $1 == "host" && ($3 == k || index(" " $5 " ", " " k " ")) { print $4 }' "$stage/c.shown" | tr '\n' ' '
}

# center_marked - the marked hosts in the order of the tree
center_marked() {
    awk -F '\t' -v m=" $c_marks " '$1 == "host" && index(m, " " $3 " ") { print $3 }' "$stage/c.shown" | tr '\n' ' '
}

# center_mark NAME... - mark them, or unmark them when all are marked
center_mark() {
    _cmk_all=1

    for _cmk_h in "$@"; do

        case " $c_marks " in
        *" $_cmk_h "*) ;;
        *) _cmk_all=0 ;;
        esac
    done

    for _cmk_h in "$@"; do
        _cmk_new=""

        for _cmk_w in $c_marks; do

            if [ "$_cmk_w" != "$_cmk_h" ]; then
                _cmk_new="$_cmk_new $_cmk_w"
            fi
        done

        c_marks=$_cmk_new

        if [ "$_cmk_all" = 0 ]; then
            c_marks="$c_marks $_cmk_h"
        fi
    done

    # Only the check boxes changed (center_boxes)
    c_boxes=1
}

# center_toggle open|close|flip - open or close the selected row
center_toggle() {
    _ct_key=$(center_field 1)

    if [ "$(center_field 3)" = 0 ]; then
        return 1
    fi

    _ct_is=0

    case " $c_open " in
    *" $_ct_key "*) _ct_is=1 ;;
    esac

    case "$1:$_ct_is" in
    open:1 | close:0) return 1 ;;
    open:0 | flip:0) c_open="$c_open $_ct_key" ;;
    *)
        # shellcheck disable=SC2086
        c_open=$(printf '%s\n' $c_open | grep -vxF -- "$_ct_key" | tr '\n' ' ')
        ;;
    esac

    c_dirty=1
    center_save
}

# center_parent - put the cursor on the row the selected one is under
center_parent() {
    _cp_key=$(center_field 4)
    _cp_key=${_cp_key##* }

    if [ -z "$_cp_key" ]; then
        return 1
    fi

    _cp_n=$(awk -F '\t' -v k="$_cp_key" 'NR > 1 && $1 == k { print NR - 1; exit }' "$stage/c.view")

    if [ -n "$_cp_n" ]; then
        c_pos=$_cp_n
    fi
}

# sec_text SECONDS - 3d 4h, 5h 12m, 7m
sec_text() {
    if [ "$1" -ge 86400 ]; then
        printf '%sd %sh' $(($1 / 86400)) $(($1 % 86400 / 3600))
    elif [ "$1" -ge 3600 ]; then
        printf '%sh %sm' $(($1 / 3600)) $(($1 % 3600 / 60))
    else
        printf '%sm' $(($1 / 60))
    fi
}

# center_info_v KEY - one value of the "#info" line in $_ci_info
center_info_v() {
    printf '%s\n' "$_ci_info" | tr ' ' '\n' | sed -n "s/^$1=//p"
}

# center_guest_line NAME - for a host that is a guest of another one, as
# that one reported it: where it runs, under which name when it is
# another one, and the driver domains its disks and its network come from
center_guest_line() {
    awk -F '\t' -v n="$1" -v tf="$stage/c.tree" '
        FILENAME == tf {
            if ($1 == "host" && $4 == n && $7 != "")
                mine = $7
            next
        }
        { info[$1] = $8 }
        END {
            if (mine == "")
                exit
            e = index(mine, ":")
            d = substr(mine, 1, e - 1)
            g = substr(mine, e + 1)
            out = d (tolower(g) == tolower(n) ? "" : " as " g)
            deps = ""
            if (match(" " info[d] " ", / deps=[^ ]*/))
                deps = substr(" " info[d] " ", RSTART + 6, RLENGTH - 6)
            nde = split(deps, de, ",")
            for (i = 1; i <= nde; i++) {
                e = index(de[i], ":")
                if (e == 0 || tolower(substr(de[i], 1, e - 1)) != tolower(g))
                    continue
                nu = split(substr(de[i], e + 1), u, "+")
                for (j = 1; j <= nu; j++)
                    if (u[j] ~ /^~/)
                        net = net (net == "" ? "" : ", ") substr(u[j], 2)
                    else
                        disks = disks (disks == "" ? "" : ", ") u[j]
            }
            if (disks != "")
                out = out "; disks from " disks
            if (net != "")
                out = out "; network through " net
            print out
        }' "$stage/c.tree" "$stage/c.rows"
}

# center_info - a box with all that is known of the selected row
center_info() {
    _ci_key=$(center_field 1)
    _ci_dim=""
    _ci_cancel=""

    if [ -n "$S_WARN" ]; then
        _ci_dim="${E}[2m"
    fi

    case "$(center_field 2)" in
    group)
        ui_modal "Group ${_ci_key#group:}" "$(center_hosts)"
        return 0
        ;;
    guest)
        _ci_g=${_ci_key#guest:}
        ui_modal "Guest ${_ci_g#*:}" "A guest running on ${_ci_g%%:*}, not in $(hosts_file)." \
            "a adds it there, as a host to deploy to."
        return 0
        ;;
    esac

    _ci_row=$(awk -F '\t' -v n="$_ci_key" '$1 == n' "$stage/c.rows")
    _ci_info=$(printf '%s\n' "$_ci_row" | cut -f 8)
    _ci_state=$(printf '%s\n' "$_ci_row" | cut -f 3)
    _ci_ver=$(printf '%s\n' "$_ci_row" | cut -f 4)
    _ci_sched=$(printf '%s\n' "$_ci_row" | cut -f 7)
    _ci_tz=$(center_info_v tz)
    _ci_tzoff=$(center_info_v tzoff)
    _ci_now=$(date +%s)
    host_resolve "$_ci_key"

    # The host
    set -- "${S_ID}${S_BOLD}Host$S_OFF" \
        "$(center_line Address "$(label_dest "$h_dest")${h_port:+ port $h_port}${h_via:+ via $h_via}$([ "$access" = gate ] && echo ", through the gate")")"

    if [ -n "$h_dest2" ]; then
        _ci_n=0

        while read -r _ci_a _ci_v _ci_w; do
            [ -n "$_ci_a" ] || continue
            _ci_n=$((_ci_n + 1))

            if [ "$_ci_v" = - ]; then
                _ci_v=""
            fi

            set -- "$@" "$(center_line "$([ "$_ci_n" = 1 ] && echo Also || echo "Then")" "$_ci_a${_ci_v:+ via $_ci_v}")"
        done <<ALTS
$h_alts
ALTS
    fi

    _ci_on=$(center_guest_line "$_ci_key")

    if [ -n "$_ci_on" ]; then
        set -- "$@" "$(center_line "Guest of" "$_ci_on")"
    fi

    case "$(center_info_v gate)" in
    '' | -) ;;
    *) set -- "$@" "$(center_line Gate "set up, user $(center_info_v gate)")" ;;
    esac

    _ci_os=$(center_os_line)
    _ci_xen=$(center_xen_line)
    _ci_wg=$(center_wg_line)
    _ci_logs=$(center_logs_line)
    set -- "$@" "$(center_line System "$(printf '%s\n' "$_ci_row" | cut -f 5)")" \
        ${_ci_os:+"$(center_line Release "$_ci_os")"} \
        "$(center_line Kernel "$(center_info_v kernel)")" \
        ${_ci_xen:+"$(center_line "Xen loader" "$_ci_xen")"} \
        ${_ci_wg:+"$(center_line "WG watchdog" "$_ci_wg")"} \
        ${_ci_logs:+"$(center_line Logs "$_ci_logs")"}


    # The md arrays and ZFS pools, one line each when something is wrong
    case "$(center_info_v disks)" in
    '' | -) ;;
    ok) set -- "$@" "$(center_line Arrays "${S_GOOD}ok$S_OFF  ${_ci_dim}the md arrays and ZFS pools of it$S_OFF")" ;;
    *)
        center_info_v disks | tr ',' '\n' | tr '~;' ' ,' >"$stage/c.disks"

        while IFS= read -r _ci_disk || [ -n "$_ci_disk" ]; do

            case "$_ci_disk" in
            2:*) set -- "$@" "$(center_line Arrays "$S_ERR${_ci_disk#2:}$S_OFF")" ;;
            1:*) set -- "$@" "$(center_line Arrays "$S_WARN${_ci_disk#1:}$S_OFF")" ;;
            esac
        done <"$stage/c.disks"
        ;;
    esac

    _ci_boot=$(center_info_v boot)

    case "$_ci_boot" in
    '' | *[!0-9]*) set -- "$@" "$(center_line Up "${_ci_dim}not known$S_OFF")" ;;
    *)
        _ci_bthere=$(ep_there "$_ci_boot")
        set -- "$@" "$(center_line Up "$(sec_text $((_ci_now - _ci_boot)))  ${_ci_dim}booted $(ep_date "$_ci_boot")${_ci_bthere:+ $(date +%Z) here, $_ci_bthere}$S_OFF")"
        ;;
    esac

    case "$_ci_state" in
    unreachable) set -- "$@" "$(center_line Reached "${S_ERR}no answer$S_OFF  ${_ci_dim}the rest is what it said before$S_OFF")" ;;
    none) set -- "$@" "$(center_line autoupgrade "${S_ERR}not installed$S_OFF  ${_ci_dim}d deploys it$S_OFF")" ;;
    esac

    # A router: what it is, and OpenWrt in the place of autoupgrade
    _ci_router=0

    if [ "$(center_info_v os)" = openwrt ]; then
        _ci_router=1
        _ci_new=$(awk -F '\t' -v k="$(printf '%s' "$_ci_ver" | cut -d . -f 1-2)" '$1 == "openwrt" && $2 == k { print $7 }' "$stage/c.eol")
        set -- "$@" "$(center_line Model "$(center_info_v model | tr '_' ' ')")" \
            "$(center_line Target "$(center_info_v target)  ${_ci_dim}$(center_info_v board)$S_OFF")"
        _ci_wgr=$(center_info_v wgr)

        case "$_ci_wgr" in
        '' | -) ;;
        *) set -- "$@" "$(center_line WireGuard "$(printf '%s' "$_ci_wgr" | sed 's/:in/ (a server)/g; s/:/ /g; s/,/, /g')  ${_ci_dim}peers with a handshake in the last 5 minutes$S_OFF")" ;;
        esac

        case "$(center_info_v ovl)" in
        '' | -) ;;
        *) set -- "$@" "$(center_line Flash "$(center_info_v ovl)% of the writable part used")" ;;
        esac

        set -- "$@" "" "${S_ID}${S_BOLD}OpenWrt$S_OFF"

        case "$_ci_new" in
        '' | -) set -- "$@" "$(center_line Version "$_ci_ver")" ;;
        *)
            if version_newer "$_ci_new" "$_ci_ver"; then
                set -- "$@" "$(center_line Version "$S_WARN$_ci_ver$S_OFF  $_ci_new is out  ${_ci_dim}u tries the image out, b flashes it$S_OFF")"
            else
                set -- "$@" "$(center_line Version "$S_GOOD$_ci_ver$S_OFF  ${_ci_dim}the newest of its series$S_OFF")"
            fi
            ;;
        esac

        _ci_ik=$(find "$(router_images "$_ci_key")" -type f -name 'openwrt-*.bin' 2>/dev/null | wc -l | tr -d ' ')

        if [ "$_ci_ik" -gt 0 ]; then
            set -- "$@" "$(center_line Images "$_ci_ik kept  ${_ci_dim}$(router_images "$_ci_key")$S_OFF")"
        fi
    else
        # autoupgrade on it
        set -- "$@" "" "${S_ID}${S_BOLD}autoupgrade$S_OFF"
    fi

    if [ "$_ci_router" = 1 ]; then
        _ci_sched=router
    elif [ "$_ci_ver" = "$c_build" ]; then
        set -- "$@" "$(center_line Version "$S_GOOD$_ci_ver$S_OFF  ${_ci_dim}the same as here$S_OFF")"
    elif [ "$_ci_state" = ok ] && version_newer "$_ci_ver" "$c_build"; then
        set -- "$@" "$(center_line Version "$_ci_ver  ${_ci_dim}newer than the one deployed from here: $c_build$S_OFF")"
    elif [ "$_ci_state" = ok ]; then
        set -- "$@" "$(center_line Version "$S_WARN$_ci_ver$S_OFF  ${_ci_dim}older, here: $c_build$S_OFF")"
    else
        set -- "$@" "$(center_line Version "$_ci_ver")"
    fi

    case "$_ci_sched" in
    router) ;;
    none) set -- "$@" "$(center_line "Daily run" "${S_WARN}none$S_OFF  ${_ci_dim}it upgrades only when told to$S_OFF")" ;;
    '' | -) set -- "$@" "$(center_line "Daily run" "${_ci_dim}not known$S_OFF")" ;;
    *) set -- "$@" "$(center_line "Daily run" "$_ci_sched$(sched_here "$_ci_sched")")" ;;
    esac

    _ci_next=$(center_info_v next)

    case "$_ci_next" in
    '' | *[!0-9]*) ;;
    *)
        # A cached time that has passed comes round again
        _ci_step=0

        case "$_ci_sched" in
        daily*) _ci_step=86400 ;;
        Sun\ * | Mon\ * | Tue\ * | Wed\ * | Thu\ * | Fri\ * | Sat\ *) _ci_step=604800 ;;
        esac

        while [ "$_ci_step" -gt 0 ] && [ "$_ci_next" -le "$_ci_now" ]; do
            _ci_next=$((_ci_next + _ci_step))
        done

        if [ "$_ci_next" -gt "$_ci_now" ]; then
            set -- "$@" "$(center_line "Next run" "$(ep_rel_host "$_ci_next")")"
        fi
        ;;
    esac

    _ci_run=$(center_info_v run)

    case "$_ci_router$_ci_run" in
    1*) ;;
    *:*)
        _ci_res=$(run_outcome "$_ci_run" "$(center_info_v boot)" "$(center_info_v rsched)")

        case "$_ci_res" in
        OK | REBOOTED*) _ci_res="$S_GOOD$_ci_res$S_OFF" ;;
        FAILED*) _ci_res="$S_ERR$_ci_res$S_OFF" ;;
        *) _ci_res="$S_WARN$_ci_res$S_OFF" ;;
        esac

        set -- "$@" "$(center_line "Last run" "$_ci_res  $(ep_rel_host "${_ci_run%%:*}")")"
        ;;
    '0?') set -- "$@" "$(center_line "Last run" "${_ci_dim}not readable without root or sudo$S_OFF")" ;;
    *) set -- "$@" "$(center_line "Last run" "${_ci_dim}none recorded yet$S_OFF")" ;;
    esac

    _ci_upg=$(center_info_v upg)

    case "$_ci_router$_ci_upg" in
    1*) ;;
    *:*) set -- "$@" "$(center_line Upgraded "${_ci_upg#*:} package(s)  $(ep_rel_host "${_ci_upg%%:*}")")" ;;
    *) set -- "$@" "$(center_line Upgraded "${_ci_dim}no upgrade recorded yet$S_OFF")" ;;
    esac

    _ci_pkgs=$(center_info_v pkgs)

    case "$_ci_pkgs" in
    '' | *[!0-9]*) ;;
    *) set -- "$@" "$(center_line Packages "changed $(ep_rel_host "$_ci_pkgs")  ${_ci_dim}by anyone$S_OFF")" ;;
    esac

    # Told to reboot now from here: that, not what it said before
    _ci_rb=""

    if awk -F '\t' -v n="$_ci_key" '$1 == n { found = 1 } END { exit !found }' "$(rebooting_file)" 2>/dev/null; then
        _ci_rb=rebooting
    fi

    case "$_ci_rb:$(center_info_v running):$(center_info_v rsched):$(center_info_v pending)" in
    rebooting:*) set -- "$@" "$(center_line Reboot "${S_WARN}rebooting now$S_OFF  ${_ci_dim}asked again every ${REBOOT_ASK:-10} s until it is back$S_OFF")" ;;
    :1:*) set -- "$@" "$(center_line Now "${S_WARN}autoupgrade is running$S_OFF")" ;;
    :*:1:*)
        _ci_rat=$(center_info_v rat)
        _ci_cancel=1

        case "$_ci_rat" in
        '' | *[!0-9]*) set -- "$@" "$(center_line Reboot "${S_WARN}scheduled$S_OFF  ${_ci_dim}C cancels it$S_OFF")" ;;
        *) set -- "$@" "$(center_line Reboot "${S_WARN}scheduled$S_OFF $(ep_rel_host "$_ci_rat")  ${_ci_dim}C cancels it$S_OFF")" ;;
        esac
        ;;
    :*:*:1) set -- "$@" "$(center_line Reboot "${S_WARN}pending$S_OFF  ${_ci_dim}O reboots now, b runs first$S_OFF")" ;;
    *) set -- "$@" "$(center_line Reboot "${S_GOOD}not needed$S_OFF")" ;;
    esac

    _ci_bk=$(awk -F '\t' -v n="$_ci_key" '$1 == n' "$stage/c.backups" 2>/dev/null)
    set -- "$@" "" "${S_ID}${S_BOLD}Backup$S_OFF"

    if [ -z "$_ci_bk" ]; then
        set -- "$@" "$(center_line Kept "${_ci_dim}none yet, p fetches one$S_OFF")"
    else
        _ci_bt=$(printf '%s\n' "$_ci_bk" | cut -f 3)
        _ci_bc=$(printf '%s\n' "$_ci_bk" | cut -f 2)
        _ci_be=$(printf '%s\n' "$_ci_bk" | cut -f 4)
        _ci_bn=$(printf '%s\n' "$_ci_bk" | cut -f 7)

        case "$_ci_bt" in
        '' | *[!0-9]*) set -- "$@" "$(center_line Kept "${_ci_dim}none yet, p fetches one$S_OFF")" ;;
        *)
            set -- "$@" "$(center_line Newest "$(ep_rel "$_ci_bt")  $(printf '%s\n' "$_ci_bk" | cut -f 6), $(printf '%s\n' "$_ci_bk" | cut -f 5) kept")"

            if [ "$_ci_bc" != "$_ci_bt" ]; then
                set -- "$@" "$(center_line Checked "$(ep_rel "$_ci_bc")  ${_ci_dim}the host had nothing new$S_OFF")"
            fi
            ;;
        esac

        if [ -n "$_ci_be" ]; then
            set -- "$@" "$(center_line "Last try" "${S_WARN}failed$S_OFF: $(ui_cut "$_ci_be" 70)")"
        fi

        if [ -n "$_ci_bn" ]; then
            set -- "$@" "$(center_line Note "$(ui_cut "$_ci_bn" 70)")"
        fi

        _ci_ms=$(backup_store "$_ci_key")
        _ci_hd=${_ci_ms%/state}
        _ci_ms=$_ci_ms/medium
        _ci_run=$(backup_runs "$_ci_hd" | head -n 1)
        set -- "$@" "$(center_line In "${_ci_dim}$_ci_hd, keeps $(host_keep "${_ci_ms%/medium}") run(s)$S_OFF")"

        # The newest run: each part, new or where its copy is from
        if [ -n "$_ci_run" ]; then
            set -- "$@" "$(center_line "Newest run" "$_ci_run/  ${_ci_dim}a whole backup$S_OFF")"
            awk -F '\t' '
                /^#/ || $1 == "PART" { next }
                {
                    from = ($3 != "-" && $2 != "new") ? ", of " substr($3, 1, 4) "-" substr($3, 5, 2) "-" substr($3, 7, 2) " " substr($3, 10, 2) ":" substr($3, 12, 2) : ""
                    print $1 "\t" $2 " " $4 from ($6 != "" ? "; " $6 : "")
                }' "$_ci_hd/$_ci_run/MANIFEST" >"$stage/c.parts"

            while IFS='	' read -r _ci_pl _ci_pv; do
                set -- "$@" "$(center_line "" "$(ui_cut "$_ci_pl  $_ci_pv" 76)")"
            done <"$stage/c.parts"
        fi

        if [ -n "$(backup_state "$_ci_ms" desc)" ]; then
            set -- "$@" "$(center_line "Boot medium" "${_ci_dim}$(ui_cut "$(backup_state "$_ci_ms" desc)" 70)$S_OFF")"
        fi

        _ci_mm=$(backup_state "$_ci_ms" miss)

        if [ -n "$_ci_mm" ]; then
            set -- "$@" "$(center_line "In no backup" "${S_WARN}$(ui_cut "$_ci_mm" 70)$S_OFF")"
        fi
    fi

    # Snapshots: whether a release upgrade takes one, the latest, the
    # way back
    center_snap_table | awk -F '\t' -v n="$_ci_key" '$1 == n { print $2 "\t" $3 }' >"$stage/c.snaps"

    if [ -s "$stage/c.snaps" ]; then
        set -- "$@" "" "${S_ID}${S_BOLD}Snapshots$S_OFF"

        # Split by hand: read drops a label that is empty
        while IFS= read -r _ci_st; do
            _ci_sl=${_ci_st%%"	"*}
            set -- "$@" "$(center_line "$_ci_sl" "${_ci_st#*"	"}")"
        done <"$stage/c.snaps"
    fi

    _ci_domus=$(center_info_v domus)

    if [ -n "$_ci_domus" ] && [ "$_ci_domus" != - ]; then
        set -- "$@" "" "${S_ID}${S_BOLD}Guests running$S_OFF" "   $(printf '%s' "$_ci_domus" | sed 's/,/, /g')"
    fi

    _ci_waiting=$(center_info_v waiting)

    if [ -n "$_ci_waiting" ] && [ "$_ci_waiting" != - ]; then
        set -- "$@" "" "${S_WARN}${S_BOLD}Guests waiting to be started$S_OFF  ${_ci_dim}W starts them$S_OFF" "   $(printf '%s' "$_ci_waiting" | sed 's/,/, /g')"
    fi

    set -- "$@" "" "${_ci_dim}As of $(printf '%s\n' "$_ci_row" | cut -f 2) ($(printf '%s\n' "$_ci_row" | cut -f 6)); r asks again$S_OFF"

    if [ -z "${_ci_cancel:-}" ]; then
        ui_modal "$_ci_key" "$@"
        return 0
    fi

    # A reboot that waits: C cancels it from here
    _ci_cancel=""
    ui_term_raw
    ui_measure
    ui_box_draw "$_ci_key" "C cancels the reboot, any other key goes back" "$@"

    case "$(tui_key)" in
    C | c) center_cancel "$_ci_key" ;;
    esac
}

# run_outcome RUN BOOT RSCHED - how the last run ended, for the details:
# RUN is its "#info" value (TIME:RESULT), BOOT when the host booted. A
# run that ended REBOOTING says whether the reboot came since: the host
# keeps that word, the boot time tells
run_outcome() {
    _ro_res=$(printf '%s' "${1#*:}" | tr '_' ' ')

    case "$_ro_res" in
    REBOOTING)
        _ro_t=${1%%:*}

        if [ "$3" = 1 ]; then
            _ro_res="REBOOT WAITS"
        else

            case "$2:$_ro_t" in
            *[!0-9:]* | :* | *:) _ro_res="REBOOTING, r asks whether it came" ;;
            *)
                if [ "$2" -ge "$_ro_t" ]; then
                    _ro_res="REBOOTED"
                else
                    _ro_res="NOT REBOOTED, booted before the run"
                fi
                ;;
            esac
        fi
        ;;
    REBOOT\ PENDING) _ro_res="REBOOT DUE" ;;
    esac

    printf '%s' "$_ro_res"
}

# center_os_line - for the details: the selected host's release and how
# its support stands, as endoflife.date has it
center_os_line() {
    _col_os=$(center_info_v os)
    _col_v=$(center_info_v osver)
    _col_pve=$(center_info_v pve)
    _col_p=""
    _col_k=""

    case "$_col_pve:$_col_os" in
    [0-9]*:*)
        _col_p=proxmox-ve
        _col_v=$_col_pve
        _col_k=$(printf '%s' "$_col_pve" | cut -d . -f 1-2)
        _col_k2=$(printf '%s' "$_col_pve" | cut -d . -f 1)
        _col_label="Proxmox VE $_col_pve"
        ;;
    *:alpine)
        _col_p=alpine-linux
        _col_k=$(printf '%s' "$_col_v" | cut -d . -f 1-2)
        _col_label="Alpine $_col_v"
        ;;
    *:debian | *:raspbian)
        _col_p=debian
        _col_k=${_col_v%%.*}
        _col_label="Debian $_col_v"
        ;;
    *:openwrt)
        _col_p=openwrt
        _col_k=$(printf '%s' "$_col_v" | cut -d . -f 1-2)
        _col_label="OpenWrt $_col_k"
        ;;
    *:ubuntu)
        _col_p=ubuntu
        _col_k=$(printf '%s' "$_col_v" | cut -d . -f 1-2)
        _col_label="Ubuntu $_col_v"
        ;;
    *) return 0 ;;
    esac

    if [ -z "$_col_v" ] || [ "$_col_v" = - ]; then
        return 0
    fi

    _col_row=$(awk -F '\t' -v p="$_col_p" -v k="$_col_k" -v k2="${_col_k2:-}" '
        $1 == p && $2 == k { print; f = 1; exit }
        $1 == p && $2 == k2 { alt = $0 }
        END { if (!f && alt != "") print alt }' "$stage/c.eol")
    _col_new=$(awk -F '\t' -v p="$_col_p" '$1 == p && $5 == 1 { print $2; exit }' "$stage/c.eol")

    if [ -z "$_col_row" ]; then
        printf '%s  %sno support data for it (endoflife.date, a day old at most)%s' "$_col_label" "$_ci_dim" "$S_OFF"
        return 0
    fi

    _col_eol=$(printf '%s' "$_col_row" | cut -f 3)
    _col_end=$(printf '%s' "$_col_row" | cut -f 4)
    _col_rank=$(printf '%s' "$_col_row" | cut -f 5)
    _col_lts=$(printf '%s' "$_col_row" | cut -f 6)
    _col_newlts=$(awk -F '\t' -v p="$_col_p" '$1 == p && $6 == 1 { print $2; exit }' "$stage/c.eol")
    _col_until=""
    _col_since=""

    if [ "$_col_eol" != - ]; then
        _col_until=" until $_col_eol"
        _col_since=" since $_col_eol"
    fi

    # Dates as YYYY-MM-DD compare as text
    if [ "$_col_end" != 1 ] && [ "$_col_eol" != - ] &&
        awk -v e="$_col_eol" -v t="$(date +%Y-%m-%d)" 'BEGIN { exit !(e <= t) }'; then
        _col_end=1
    fi

    # The newest OpenWrt is supported until the next one is out: its day
    # is when that is planned
    if [ "$_col_p" = openwrt ] && [ "$_col_rank" = 1 ]; then
        _col_end=0
        _col_until=" until the next one is out${_col_until:+ (planned$(printf '%s' "$_col_until" | sed 's/ until/ for/'))}"
    fi

    if [ "$_col_end" = 1 ]; then
        printf '%s  %sout of support%s%s; newest %s' "$_col_label" "$S_ERR" "$S_OFF" "$_col_since" "$_col_new"
    elif [ "$_col_rank" = 1 ]; then
        printf '%s  %sthe newest release%s%s' "$_col_label" "$S_GOOD" "$S_OFF" "${_col_until:+, supported$_col_until}"
    elif [ "$_col_lts" = 1 ] && [ "$(printf '%s' "$_col_row" | cut -f 2)" = "$_col_newlts" ]; then
        printf '%s  %sthe newest LTS release%s%s; newest %s' "$_col_label" "$S_GOOD" "$S_OFF" "${_col_until:+, supported$_col_until}" "$_col_new"
    elif [ "$_col_lts" = 1 ]; then
        printf '%s  %ssupported%s%s; newest LTS %s' "$_col_label" "$S_INFO" "$S_OFF" "$_col_until" "$_col_newlts"
    else
        printf '%s  %ssupported%s%s; newest %s' "$_col_label" "$S_INFO" "$S_OFF" "$_col_until" "$_col_new"
    fi
}

# center_snap_parts - what a snapshot before a release upgrade takes of
# each host of the overview, and what not, with the rule, a line each:
# HOST, KIND (in, out, not, bad, or unknown), text. From what the host
# itself said, or the one that holds its disks (splan= of its "#info"
# line), and the snap= of its line in the hosts file
center_snap_parts() {
    hosts_scan lines 2>/dev/null | awk '{ for (i = 3; i <= NF; i++) if ($i ~ /^snap=/) print $1 "\t" substr($i, 6) }' >"$stage/c.snapeq" || : >"$stage/c.snapeq"

    if [ ! -f "$stage/c.tree" ]; then
        : >"$stage/c.tree"
    fi

    awk -F '\t' -v OFS='\t' -v sf="$stage/c.snapeq" -v tf="$stage/c.tree" '
        # One value of an "#info" line
        function val(line, k,    t) {
            t = " " line " "

            if (match(t, " " k "=[^ ]*"))
                return substr(t, RSTART + length(k) + 2, RLENGTH - length(k) - 2)

            return ""
        }

        # A pattern as it is written in SNAPSHOT_EXCLUDE
        function written(p) {
            gsub(/@/, "*", p)
            gsub(/%/, "?", p)
            return p
        }

        # glob(name, pattern) - the pattern (with @ and %) fits the name
        function glob(name, p,    i, c, re) {
            re = "^"

            for (i = 1; i <= length(p); i++) {
                c = substr(p, i, 1)
                re = re (c == "@" ? ".*" : c == "%" ? "." : c ~ /[A-Za-z0-9_\/:-]/ ? c : "[" c "]")
            }

            return tolower(name) ~ (tolower(re) "$")
        }

        # The pattern of the host d that leaves the dataset ds out
        function excluded(d, ds,    e, f, i, m) {
            m = split(val(info[d], "splan"), e, ";")

            for (i = 1; i <= m; i++) {
                split(e[i], f, "|")

                if (f[1] == "." && f[2] == "=" && glob(ds, f[3]))
                    return f[3]
            }

            return ""
        }

        # say(h, who, d) - the entries of who in what the host d said
        function say(h, who, d,    e, f, i, m, k, on, any, dd, ds, p) {
            m = split(val(info[d], "splan"), e, ";")
            on = (h == d ? "" : " on " d)
            any = 0

            for (i = 1; i <= m; i++) {
                split(e[i], f, "|")
                k = f[2]

                if (tolower(f[1]) != tolower(who) || k == "=")
                    continue

                any = 1

                if (k == "+")
                    print h, "in", f[3] on
                else if (k == "-")
                    print h, "out", f[3] on " (SNAPSHOT_EXCLUDE there: " written(f[4]) ")"
                else if (k == "~")
                    print h, "out", f[3] on " (a disk of its own, passed through whole)"
                else if (k == "0")
                    print h, "bad", f[3] on " does not exist: the snapshot fails"
                else if (k == "!")
                    print h, "bad", f[3] on " is not on ZFS: the snapshot fails"
                else if (k == ".")
                    print h, "not", f[3] ", mounted on " f[4]
                else if (k == ">") {
                    # The driver domain that serves it, by the name it has
                    # in the hosts file, and its own rules
                    dd = at[tolower(d ":" f[4])]
                    ds = f[3]

                    if (dd == "")
                        print h, "bad", ds " is served by " f[4] ", which is not in the hosts file: snap= on the line of " h " says where it is"
                    else if (ds !~ /^\/+dev\/+zvol\//)
                        print h, "in", ds " on " dd ", if it is on ZFS there"
                    else {
                        gsub(/\/+/, "/", ds)
                        sub(/^\/dev\/zvol\//, "", ds)
                        sub(/-part[0-9]+$/, "", ds)
                        p = excluded(dd, ds)

                        if (p != "")
                            print h, "out", ds " on " dd " (SNAPSHOT_EXCLUDE there: " written(p) ")"
                        else
                            print h, "in", ds " on " dd
                    }
                }
            }

            return any
        }

        FILENAME == sf {
            eq[$1] = $2
            next
        }

        FILENAME == tf {
            if ($1 == "host" && $7 != "") {
                holder[$4] = $7
                at[tolower($7)] = $4
            }

            next
        }

        {
            name[++n] = $1
            info[$1] = $8
        }

        END {
            for (i = 1; i <= n; i++) {
                h = name[i]

                if (val(info[h], "snap") != "release")
                    continue

                # As the upgrade does it: datasets named in the settings of
                # the host, snap= on its line, those found, its holder
                own = val(info[h], "snapown") + 0

                if (h in eq && (own == 0 || val(info[h], "snapauto") == 1)) {
                    d = eq[h]
                    sub(/:.*/, "", d)
                    m = split(substr(eq[h], length(d) + 2), w, ",")

                    for (j = 1; j <= m; j++)
                        if (w[j] ~ /^\//) {
                            ds = w[j]
                            gsub(/\/+/, "/", ds)
                            p = ""

                            if (sub(/^\/dev\/zvol\//, "", ds))
                                p = excluded(d, ds)

                            print h, (p == "" ? "in" : "out"), ds " on " d (p == "" ? " (named by snap=)" : " (SNAPSHOT_EXCLUDE there: " written(p) ")")
                        } else if (w[j] ~ /\//)
                            print h, "in", w[j] " on " d " (named by snap=)"
                        else if (!say(h, w[j], d))
                            print h, "in", "the disks of " w[j] " on " d " (named by snap=)"
                } else if (own > 0) {
                    if (!say(h, ".", h))
                        print h, "unknown", "it says which with autoupgrade 0.9.173 or newer: deploy to it, then r"
                } else if (h in holder) {
                    d = holder[h]
                    sub(/:.*/, "", d)
                    g = substr(holder[h], length(d) + 2)
                    pve = val(info[d], "pve")

                    if (pve != "" && pve != "-")
                        print h, "in", "all its disks and its configuration, with qm or pct snapshot on " d
                    else if (!say(h, g, d))
                        print h, "unknown", (val(info[d], "splan") ~ /[|]/ ? "it did not run when " d " was last asked: r on " d " asks again" : d " says which with autoupgrade 0.9.173 or newer: deploy to it, then r")
                }
            }
        }' "$stage/c.snapeq" "$stage/c.tree" "$stage/c.rows"
}

# center_snap_table - what is known of the snapshots of every host of
# c.rows, a line each: host, label, text. Whether a release upgrade takes
# one (snap= and snapown= of its "#info" line), the latest ones this
# control center had taken for it on the host that holds its disks
# (snapshots_file; one that the holder no longer lists says so), how to go
# back to one, and the ones autoupgrade holds on the host itself (snaps=)
center_snap_table() {
    : >"$stage/c.snaplog"

    if status_used && [ -f "$(snapshots_file)" ]; then
        cp "$(snapshots_file)" "$stage/c.snaplog"
    fi

    center_snap_parts >"$stage/c.snapparts"
    awk -F '\t' -v OFS='\t' -v lf="$stage/c.snaplog" -v pf="$stage/c.snapparts" '
        # The lines of one kind of what a snapshot takes of h
        function parts(h, kind, label,    i, first) {
            first = 1

            for (i = 1; i <= np; i++)
                if (ph[i] == h && pk[i] == kind) {
                    print h, (first ? label : ""), pt[i]
                    first = 0
                }
        }

        # One value of an "#info" line
        function val(line, k,    t) {
            t = " " line " "

            if (match(t, " " k "=[^ ]*"))
                return substr(t, RSTART + length(k) + 2, RLENGTH - length(k) - 2)

            return ""
        }

        # The time in the name of a snapshot of autoupgrade (UTC)
        function stamp(name,    t) {
            if (!match(name, /autoupgrade[-_][0-9]+[-_][0-9]+/))
                return ""

            t = substr(name, RSTART + 12, RLENGTH - 12)
            return substr(t, 1, 4) "-" substr(t, 5, 2) "-" substr(t, 7, 2) " " substr(t, 10, 2) ":" substr(t, 12, 2) " UTC"
        }

        FILENAME == pf {
            ph[++np] = $1
            pk[np] = $2
            pt[np] = $3
            next
        }

        FILENAME == lf {
            if ($1 + 0 > last[$2] + 0)
                last[$2] = $1

            le[++n] = $1
            lh[n] = $2
            lo[n] = $3
            ls[n] = $4
            next
        }

        {
            name[++m] = $1
            info[$1] = $8
        }

        END {
            for (i = 1; i <= m; i++) {
                h = name[i]
                set = val(info[h], "snap")
                own = val(info[h], "snapown") + 0
                here = val(info[h], "snaps")

                if (set == "release")
                    print h, "Taken", "before a release upgrade, " (own > 0 ? "of its own datasets (" own ")" : "on the host that holds its disks")
                else if (set == "no")
                    print h, "Taken", "not before a release upgrade (SNAPSHOT=no in its settings)"

                parts(h, "bad", "Problem")
                parts(h, "in", "In it")
                parts(h, "unknown", "In it")
                parts(h, "out", "Left out")
                parts(h, "not", "Not in it")

                # The latest ones taken for it elsewhere, of one go
                back = ""
                shown = 0

                for (j = 1; (h in last) && j <= n; j++) {
                    if (lh[j] != h || le[j] + 300 < last[h])
                        continue

                    # Gone only by what the holder said after it was taken:
                    # an answer from before cannot know of it
                    gone = ""
                    hl = val(info[lo[j]], "snaps")
                    hat = val(info[lo[j]], "logat") + 0

                    if (ls[j] ~ /@/ && hl != "" && hl != "-" && hat >= le[j] + 0 && split(hl, tmp, ",") < 100 && index("," hl ",", "," ls[j] ",") == 0)
                        gone = " (no longer there)"

                    print h, (shown++ ? "" : "Latest"), stamp(ls[j]) "  " ls[j] " on " lo[j] gone

                    if (back == "" && gone == "" && ls[j] ~ /@/)
                        back = "on " lo[j] ", with " h " stopped: zfs rollback " ls[j]
                }

                # The ones autoupgrade holds on this host
                if (here != "" && here != "-") {
                    c = split(here, a, ",")
                    print h, "Held here", c (c >= 100 ? " or more" : "") " of autoupgrade, the newest of " stamp(a[c])

                    # Its own: the newest ones, taken together
                    for (j = 1; own > 0 && j <= c; j++)
                        if (stamp(a[j]) == stamp(a[c])) {
                            print h, (shown++ ? "" : "Latest"), stamp(a[j]) "  " a[j]

                            if (back == "")
                                back = "on " h ": zfs rollback " a[j]
                        }
                }

                if (back != "")
                    print h, "Roll back", back
            }
        }' "$stage/c.snapparts" "$stage/c.snaplog" "$stage/c.rows"
}

# center_logs_line - for the details: the size of the logs of the host
# and how fast they grow: over the last week where a week of answers is
# there (logh=, with log rotation in it), else as of now (logkb0=), of
# $_ci_info
center_logs_line() {
    printf '%s\n' "$_ci_info" | tr ' ' '\n' | awk -F = '
        # size_text KIB - "412 MB", "1.3 GB", "800 KB"
        function size_text(k) {
            if (k >= 1048576)
                return sprintf("%.1f GB", k / 1048576)

            if (k >= 1024)
                return sprintf("%d MB", k / 1024)

            return sprintf("%d KB", k)
        }

        { v[$1] = $2 }

        END {
            if (v["logkb"] !~ /^[0-9]+$/)
                exit

            out = size_text(v["logkb"])
            week = 0
            had = 0

            if (split(v["logh"], h, ",") > 0) {
                split(h[1], p, ":")
                had = v["logat"] - p[1]

                if (had >= 561600) {
                    week = 1
                    d = (v["logkb"] - p[2]) / had * 86400
                    out = out ", " (d < 0 ? "-" : "+") size_text(d < 0 ? -d : d) " a day over the last " int(had / 86400 + 0.5) " days (log rotation counted in)"

                    if (d > 0 && v["logfree"] ~ /^[0-9]+$/)
                        out = out ", their disk is full in " (v["logfree"] / d > 3650 ? "years" : int(v["logfree"] / d) " day(s)") " at that rate"
                }
            }

            if (!week && v["logkb0"] ~ /^[0-9]+$/ && v["logat"] - v["logat0"] >= 1800) {
                d = (v["logkb"] - v["logkb0"]) / (v["logat"] - v["logat0"]) * 3600
                out = out ", " (d < 0 ? "-" : "+") size_text(d < 0 ? -d : d) " an hour now; what they gain in a week, log rotation counted in, is known in " (7 - int(had / 86400)) " day(s)"
            } else if (!week)
                out = out ", how fast they grow is known after a second answer half an hour later"

            print out
        }'
}

# center_wg_line - for the details: the WireGuard watchdog of the host
# (wgw= of $_ci_info): on, and of every interface it has looked at how it
# is and how often the watchdog brought it back since the boot
center_wg_line() {
    _cw_v=$(center_info_v wgw)

    case "$_cw_v" in
    '' | -) return 0 ;;
    on)
        echo "on, no interface looked at yet"
        return 0
        ;;
    esac

    printf '%s\n' "$_cw_v" | tr ',' '\n' | awk -F : -v now="$(date +%s)" '
        # ago SECONDS - "40s", "12m", "3h 05m", "2d 4h"
        function ago(t) {
            if (t < 60)
                return t "s"

            if (t < 3600)
                return int(t / 60) "m"

            if (t < 86400)
                return int(t / 3600) "h " sprintf("%02d", int(t % 3600 / 60)) "m"

            return int(t / 86400) "d " int(t % 86400 / 3600) "h"
        }

        NR > 1 {
            how = "works"

            if ($2 == "failed")
                how = "no handshake for " ago(now - $5) ", could not be brought back"
            else if ($2 == "stuck")
                how = "no handshake, the watchdog is at it"
            else if ($2 == "partly")
                how = "a peer without a handshake, the others work"

            if ($3 + 0 > 0)
                how = how ", brought back " $3 " time(s) since the boot (last " ago(now - $4) " ago)"

            if ($6 + 0 > 0)
                how = how ", " $6 " peer(s) without a keepalive"

            printf "%s%s: %s", (n++ ? "; " : "on, "), $1, how
        }

        END { print "" }'
}

# center_xen_line - for the details of a Xen dom0: the guest kernel
# compressions its loader unpacks itself (xload= of $_ci_info); of a guest:
# what it was told about its dom0 at a deploy (xtold=), and whether the
# hypervisor it sees (xhv=) is still the one it was told for
center_xen_line() {
    _cx_load=$(center_info_v xload)
    _cx_told=$(center_info_v xtold)
    _cx_hv=$(center_info_v xhv)

    case "$_cx_load" in
    '' | -) ;;
    '?') echo "not known which guest kernels it unpacks itself (libxenguest not found); guests unpack theirs" ;;
    none) echo "unpacks no guest kernel itself; guests unpack theirs" ;;
    *) echo "unpacks $(printf '%s' "$_cx_load" | sed 's/,/, /g') guest kernels itself (Xen ${_cx_hv%-*}); guests keep those as packaged" ;;
    esac

    case "$_cx_told" in
    */*/*)
        _cx_name=${_cx_told%%/*}
        _cx_fmt=${_cx_told#*/}
        _cx_was=${_cx_fmt#*/}
        _cx_fmt=$(printf '%s' "${_cx_fmt%%/*}" | sed 's/,/, /g')

        if [ "$_cx_was" = "$_cx_hv" ]; then
            echo "of $_cx_name unpacks $_cx_fmt: such kernels stay as packaged here"
        else
            echo "of $_cx_name was Xen ${_cx_was%-*} when a deploy told, it is ${_cx_hv%-*} now: kernels are unpacked here until the next deploy"
        fi
        ;;
    esac
}

# center_line LABEL VALUE - a line of the details: the label in a column
center_line() {
    printf '   %-12s %s' "$1" "$2"
}

# ep_date EPOCH - the local date and time, short
ep_date() {
    date -d "@$1" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '@%s' "$1"
}

# ep_rel EPOCH - "3h 5m ago" or "in 5h 2m", then the date dimmed
# tz_min +HHMM - the offset in minutes (-0130 is -90); empty when it is no
# offset
tz_min() {
    case "$1" in
    [+-][0-9][0-9][0-9][0-9])
        # Hours and minutes without a leading 0, that would be octal
        _tm_h=${1#?}
        _tm_h=${_tm_h%??}
        _tm_h=${_tm_h#0}
        _tm_m=${1#???}
        _tm_m=${_tm_m#0}
        _tm=$((_tm_h * 60 + _tm_m))

        case "$1" in
        -*) _tm=$((-_tm)) ;;
        esac

        printf '%s' "$_tm"
        ;;
    esac
}

# ep_there EPOCH - "HH:MM ZONE there" (with the date when it is another
# one): EPOCH on the host of the details box, when its zone (_ci_tzoff,
# _ci_tz) is not the one here; nothing otherwise. Its offset of now is
# used for every time
ep_there() {
    _et_off=$(tz_min "${_ci_tzoff:-}")

    if [ -z "$_et_off" ] || [ "$_et_off" = "$(tz_min "$(date +%z)")" ]; then
        return 0
    fi

    _et_t=$(TZ=UTC0 date -d "@$(($1 + _et_off * 60))" '+%Y-%m-%d %H:%M' 2>/dev/null) || return 0

    if [ "${_et_t% *}" = "$(date -d "@$1" '+%Y-%m-%d' 2>/dev/null)" ]; then
        _et_t=${_et_t#* }
    fi

    printf '%s %s there' "$_et_t" "${_ci_tz:-}"
}

# sched_here SCHED - "  (HH:MM ZONE here)" for a schedule like "daily 03:15
# ICT ~30m" of the host of the details box, when its zone is not the one
# here; nothing otherwise
sched_here() {
    _sh_off=$(tz_min "${_ci_tzoff:-}")
    _sh_here=$(tz_min "$(date +%z)")
    _sh_hm=$(printf '%s\n' "$1" | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9][0-9]:[0-9][0-9]$/) { print $i; exit } }')

    if [ -z "$_sh_off" ] || [ "$_sh_off" = "$_sh_here" ] || [ -z "$_sh_hm" ]; then
        return 0
    fi

    printf '  %s(%s %s here)%s' "$_ci_dim" "$(printf '%s\n' "$_sh_hm" | awk -v d="$((_sh_here - _sh_off))" '{
        split($0, t, ":")
        m = ((t[1] * 60 + t[2] + d) % 1440 + 1440) % 1440
        printf "%02d:%02d", int(m / 60), m % 60
    }')" "$(date +%Z)" "$S_OFF"
}

# ep_rel_host EPOCH - ep_rel of a time on the host of the details box: in
# another zone the time there too
ep_rel_host() {
    _erh_there=$(ep_there "$1")
    ep_rel "$1" "${_erh_there:+ $(date +%Z) here, $_erh_there}"
}

# ep_rel EPOCH [MORE] - how long ago or until EPOCH, then the date and time
# here (dim), MORE after it
ep_rel() {
    _er_s=$(($(date +%s) - $1))

    if [ "$_er_s" -ge 0 ]; then
        printf '%s ago  %s%s%s%s' "$(sec_text "$_er_s")" "$_ci_dim" "$(ep_date "$1")" "${2:-}" "$S_OFF"
    else
        printf 'in %s  %s%s%s%s' "$(sec_text $((-_er_s)))" "$_ci_dim" "$(ep_date "$1")" "${2:-}" "$S_OFF"
    fi
}

# center_shell wait|nowait COMMAND... - run COMMAND on the plain terminal,
# then back to the overview (after Enter with wait)
center_shell() {
    _cs_wait=$1
    shift
    ui_term_restore
    printf '%s[2J%s[H' "$E" "$E" >&2
    # Ctrl-C ends the command, the overview stays: it is ignored here and
    # the command runs in a shell of its own where it is not. No trap
    # runs in this shell for it: after one, the read of some shells never
    # comes back (see open_tty)
    trap '' INT
    (
        trap - INT
        "$@" <&4
    ) || true
    trap 'center_int' INT

    if [ "$_cs_wait" = wait ] && [ -s "$stage/c.reboots" ] && center_reboot_ask; then
        printf '\nEnter goes back to the overview ' >&2
        read -r _cs_x <&4 || true
    elif [ "$_cs_wait" = wait ] && ! [ -s "$stage/c.reboots" ]; then
        printf '\nEnter goes back to the overview ' >&2
        read -r _cs_x <&4 || true
    fi

    ui_term_raw
    ui_invalidate
    center_load
}

# center_runs_dir - where the deploys and runs --center started keep
# their output, rc, pid and reboots, one set of files per run
center_runs_dir() {
    _crd=$state_dir/runs

    if [ ! -d "$_crd" ]; then
        mkdir -p "$_crd"
        chmod 700 "$_crd" 2>/dev/null || true
    fi

    printf '%s' "$_crd"
}

# center_run_alive ID - true while the run ID goes on
center_run_alive() {
    _cra_f=$state_dir/runs/$1

    if [ -f "$_cra_f.rc" ]; then
        return 1
    fi

    # Read without another program: this is asked at every key
    _cra_pid=""

    if [ -s "$_cra_f.pid" ]; then
        read -r _cra_pid <"$_cra_f.pid" || true
    fi

    if [ -z "$_cra_pid" ]; then
        # Just started, its pid not written yet
        [ -f "$_cra_f.log" ] && [ $(($(date +%s) - $(date -r "$_cra_f.log" +%s 2>/dev/null || echo 0))) -lt 10 ]
        return
    fi

    if kill -0 "$_cra_pid" 2>/dev/null; then
        return 0
    fi

    # Gone without its rc (killed): ended all the same
    echo "?" >"$_cra_f.rc"
    return 1
}

# center_runs_active - the runs that go on, oldest first
center_runs_active() {
    for _cra_l in "$state_dir/runs"/*.log; do

        if [ -f "$_cra_l" ]; then
            _cra_id=${_cra_l##*/}
            _cra_id=${_cra_id%.log}

            if center_run_alive "$_cra_id"; then
                printf '%s\n' "$_cra_id"
            fi
        fi
    done
}

# center_runs_count - how many runs go on, in c_running; no other program
# is started for it, as the overview asks at every key
center_runs_count() {
    c_running=0

    for _crc_l in "$state_dir/runs"/*.log; do

        if [ -f "$_crc_l" ]; then
            _crc_id=${_crc_l##*/}

            if center_run_alive "${_crc_id%.log}"; then
                c_running=$((c_running + 1))
            fi
        fi
    done
}

# center_runs_status - the runs going on but the backup of the queue (call
# center_bq_status first): c_rs_n how many, c_rs_id the newest, c_rs what
# the title says of them: what the run does, hosts done of all, the first
# host at work and its step. No other program: asked at every key
center_runs_status() {
    c_rs=""
    c_rs_n=0
    c_rs_id=""

    for _crs_l in "$state_dir/runs"/*.log; do

        if [ -f "$_crs_l" ]; then
            _crs_id=${_crs_l##*/}
            _crs_id=${_crs_id%.log}

            if [ "$_crs_id" != "${c_bq_run:-}" ] && center_run_alive "$_crs_id"; then
                c_rs_n=$((c_rs_n + 1))
                c_rs_id=$_crs_id
            fi
        fi
    done

    if [ "$c_rs_n" = 0 ]; then
        return 0
    fi

    if [ "$c_rs_n" -gt 1 ]; then
        c_rs="$c_rs_n runs going on (v)"
        return 0
    fi

    center_run_what "$c_rs_id"
    c_rs=$c_rw
    _crs_p=""
    _crs_h=""
    _crs_ph=""

    if [ -s "$state_dir/runs/$c_rs_id.progress" ]; then

        {
            read -r _crs_p || true
            IFS='	' read -r _crs_h _crs_ph _crs_l || true
        } <"$state_dir/runs/$c_rs_id.progress"
    fi

    # shellcheck disable=SC2086
    set -- $_crs_p

    if [ $# -ge 2 ]; then
        c_rs="$c_rs $1/$2"
    fi

    if [ -n "$_crs_h" ]; then
        c_rs="$c_rs, $_crs_h${_crs_ph:+ $_crs_ph}"
    fi

    c_rs="$c_rs (v)"
}

# center_run_what ID - c_rw: what the run ID does in a few words (its
# options, as given), without another program
center_run_what() {
    c_rw=""
    _crw_c=""

    if [ -s "$state_dir/runs/$1.cmd" ]; then
        read -r _crw_c <"$state_dir/runs/$1.cmd" || true
    fi

    set -f

    for _crw_w in $_crw_c; do

        case "$_crw_w" in
        --gate | --bg | --quiet | --batch) ;;
        --*) c_rw="$c_rw ${_crw_w#--}" ;;
        esac
    done

    set +f
    c_rw=${c_rw# }
    c_rw=${c_rw:-run}

    if [ "${#c_rw}" -gt 44 ]; then
        c_rw="$(printf '%.42s' "$c_rw").."
    fi
}

# center_run_stop ID - the run ID stopped: it and all it started (its own
# session); the backup of the queue as backup_queue_stop stops it
center_run_stop() {

    if [ "$1" = "$(backup_worker_run)" ]; then
        backup_queue_stop
        return 0
    fi

    _crt_pid=""
    read -r _crt_pid <"$state_dir/runs/$1.pid" 2>/dev/null || true

    if [ -n "$_crt_pid" ]; then
        kill -TERM "-$_crt_pid" 2>/dev/null || kill -TERM "$_crt_pid" 2>/dev/null || true
    fi

    echo stopped >"$state_dir/runs/$1.rc"
}

# center_run_pick - v with more than one run going on: which one, by its
# number; its ID printed, nothing on Esc
center_run_pick() {
    center_runs_active >"$stage/c.active"
    _crp_n=$(grep -c . "$stage/c.active" || true)

    if [ "$_crp_n" -le 1 ]; then
        cat "$stage/c.active"
        return 0
    fi

    set --
    _crp_i=0

    while IFS= read -r _crp_id && [ "$_crp_i" -lt 9 ]; do
        _crp_i=$((_crp_i + 1))
        center_run_what "$_crp_id"
        _crp_t=$(printf '%s' "$_crp_id" | cut -c 10-11):$(printf '%s' "$_crp_id" | cut -c 12-13)

        if [ "$_crp_id" = "$(backup_worker_run)" ]; then
            c_rw="backup (the queue)"
        fi

        set -- "$@" "$_crp_i  $c_rw (since $_crp_t)"
    done <"$stage/c.active"

    ui_box_draw "Runs going on" "1 to $_crp_i shows one, Esc goes back" "$@"

    while :; do
        _crp_k=$(tui_key)

        case "$_crp_k" in
        [1-9])
            if [ "$_crp_k" -le "$_crp_i" ]; then
                sed -n "${_crp_k}p" "$stage/c.active"
                break
            fi
            ;;
        esc | q | eof) break ;;
        esac
    done

    ui_invalidate
}

# center_bg COMMAND... - COMMAND (deploy.sh) as a run of its own that goes
# on when the view of it is left (Ctrl-C), the overview is quit or the
# terminal goes; then the view of it
center_bg() {
    bg_start "$@"
    center_view_run "$_cbg_id"
}

# bg_start COMMAND... - COMMAND started in the background as a run of the
# overview (its files in the runs directory); its ID in _cbg_id
bg_start() {
    _cbg_dir=$(center_runs_dir)
    _cbg_id=$(date +%Y%m%d-%H%M%S)-$$
    _cbg_f=$_cbg_dir/$_cbg_id
    printf '%s\n' "$*" | sed "s|^$top/tools/deploy.sh|$me|" >"$_cbg_f.cmd"
    : >"$_cbg_f.reboots"
    : >"$_cbg_f.log"
    _cbg_detach="nohup"

    # Its own session: no terminal for its signals or questions
    if command -v setsid >/dev/null 2>&1; then
        _cbg_detach=setsid
    fi

    # shellcheck disable=SC2016
    DEPLOY_BATCH=1 DEPLOY_BOARD=1 DEPLOY_COLOR=always DEPLOY_REBOOTS="$_cbg_f.reboots" DEPLOY_RESULTS="$_cbg_f.d" \
        DEPLOY_PROGRESS="$_cbg_f.progress" \
        $_cbg_detach sh -c 'echo "$$" >"$0.pid"; "$@"; echo "$?" >"$0.rc.new"; mv -f "$0.rc.new" "$0.rc"' \
        "$_cbg_f" "$@" >>"$_cbg_f.log" 2>&1 </dev/null &

    # The older ones go, but never one that goes on
    # shellcheck disable=SC2012
    ls -1t "$_cbg_dir"/*.log 2>/dev/null | tail -n +21 | while IFS= read -r _cbg_old; do
        _cbg_o=${_cbg_old%.log}

        if [ -f "$_cbg_o.rc" ]; then
            rm -f "$_cbg_o.log" "$_cbg_o.rc" "$_cbg_o.pid" "$_cbg_o.cmd" "$_cbg_o.reboots" "$_cbg_o.seen" "$_cbg_o.progress"
        fi
    done
}

# export_overview - --export: the overview as data, lines of fields with
# tabs between them, for the web control center. meta NAME VALUE, then
# fields with the names of what a row has, a row per group, host and
# guest in the order of the tree, and the lines of the hosts file
export_overview() {
    C_INFO=""
    C_WARN=""
    C_BAD=""
    C_GOOD=""
    C_END=""
    c_open=""
    c_marks=""
    c_raw=1
    TERM_COLS=200
    center_load
    # What the web control center does by itself (deploy.conf): asking all
    # hosts every so many minutes, and when a page opens on an older
    # answer; the steps of the live measurements and how many hosts at once
    printf 'meta\t%s\t%s\n' refresh_every "$(conf_number REFRESH_EVERY_MIN 60 0 10080)" \
        refresh_on_open "$(conf_number REFRESH_ON_OPEN_MIN 45 0 10080)" \
        watch_step "$(conf_number WATCH_STEP 2 1 60)" watch_step_rows "$(conf_number WATCH_STEP_ROWS 5 1 60)" \
        watch_max "$(conf_number WATCH_MAX 8 1 64)"
    printf 'meta\t%s\t%s\n' version "$c_build" program "$(cat "$top/VERSION" 2>/dev/null) ($(top_rev))" now "$(date +%s)" access "$access" gate_user "$(gate_user_default)" \
        hosts_file "$(hosts_file)" status_file "$(status_file)" rebooting_file "$(rebooting_file)" conf "$deploy_conf" runs_dir "$(center_runs_dir)" \
        ignored_file "$(ignored_file)" \
        backup_dir "$(backup_dir)" volume_days "$(backup_volume_days)" backup_keep "$(backup_keep)" \
        backup_auto_days "$(conf_number BACKUP_AUTO_DAYS 0 0 365)" backup_auto_hour "$(conf_number BACKUP_AUTO_HOUR 3 0 23)" \
        near_min "$c_near_min" count "$c_count" tzoff "$(date +%z)" machine "$(hostname 2>/dev/null || echo -)"
    center_view
    hosts_lines | awk '{ print "hostline\t" $0 }'
    # Where the backups of each host are kept, under BACKUP_DIR
    backup_dirs | sed 's/^/bkdir\t/'
    awk -F '\t' '{ print "rebooting\t" $1 "\t" $2 "\t" $4 }' "$(rebooting_file)" 2>/dev/null || true
    center_snap_table | sed 's/^/snapline\t/'
}

# center_view_run ID - the output of the run ID as it comes, from its
# start; Ctrl-C asks: back to the overview (the run goes on), abort it, or
# go on watching. A run that
# ends here offers to cancel the reboots it left, as center_shell does
center_view_run() {
    _cvr_f=$(center_runs_dir)/$1
    _cvr_k=""

    # A run that is over: how each host ended, to open one by one
    if ! center_run_alive "$1" && [ -s "$_cvr_f.d/hosts" ]; then
        : >"$_cvr_f.seen"
        center_results "$1"
        ui_invalidate
        center_load
        return 0
    fi

    # A run of several hosts that goes on: the list of them, which
    # follows it
    if [ -e "$_cvr_f.d/list" ]; then
        center_run_list "$1"
        return 0
    fi

    _cvr_from=+1

    # Ctrl-C asks: back to the overview (the run goes on), abort it, or
    # Esc goes on watching (from its last lines)
    while :; do
        ui_term_restore
        # No key is echoed into what it writes
        stty -echo <&4 2>/dev/null || true
        printf '%s[2J%s[H' "$E" "$E" >&2
        printf '%s%s%s\n\n' "${S_WARN:-}" "$(cat "$_cvr_f.cmd" 2>/dev/null)  (Ctrl-C: back to the overview, or abort it)" "${S_OFF:-}" >&2
        tail -n "$_cvr_from" -f "$_cvr_f.log" >&2 &
        _cvr_t=$!
        _cvr_stop=0
        # Ctrl-C ends the watching in a shell of its own and is ignored here
        # (no trap runs in this shell: see center_shell). A run that turns
        # out to be one of several hosts (it says so moments after its
        # start) is shown as the list of them
        trap '' INT
        (
            trap 'exit 3' INT

            while center_run_alive "$1"; do

                if [ -e "$_cvr_f.d/list" ]; then
                    exit 4
                fi

                sleep 0.3 2>/dev/null || sleep 1
            done
        ) || _cvr_stop=$?

        if [ "$_cvr_stop" = 4 ]; then
            kill "$_cvr_t" 2>/dev/null || true
            wait "$_cvr_t" 2>/dev/null || true
            trap 'center_int' INT
            center_run_list "$1"
            return 0
        fi

        if [ "$_cvr_stop" != 0 ]; then
            _cvr_stop=1
        fi

        # What it wrote last, before the view goes
        sleep 0.5 2>/dev/null || sleep 1
        kill "$_cvr_t" 2>/dev/null || true
        wait "$_cvr_t" 2>/dev/null || true
        trap 'center_int' INT

        if [ "$_cvr_stop" != 1 ] || ! center_run_alive "$1"; then
            break
        fi

        ui_term_raw
        ui_measure
        ui_bx_live=0
        scr_dirty=1
        center_run_what "$1"
        ui_box_draw "Run going on" "c or a; Esc goes on watching" "$c_rw" "" \
            "c  back to the overview, the run goes on in the background" \
            "   (the title says how far it is, v shows it again)" \
            "a  abort the run (asks once more)"
        _cvr_k=""

        while [ -z "$_cvr_k" ]; do

            case "$(tui_key)" in
            c | C | q | Q) _cvr_k=back ;;
            a | A)
                if ui_modal_confirm "Abort the run" "Are you sure you want to abort this run?" "  $c_rw" "" \
                    "A host it is at work on is cut off where it is: an upgrade" "or a release upgrade can be left half done there."; then
                    _cvr_k=abort
                else
                    _cvr_k=watch
                fi
                ;;
            esc | n | N) _cvr_k=watch ;;
            eof) _cvr_k=back ;;
            esac
        done

        if [ "$_cvr_k" != watch ]; then
            break
        fi

        _cvr_from=40
    done

    if [ "$_cvr_stop" = 1 ] && [ "${_cvr_k:-}" = abort ]; then
        center_run_stop "$1"
        c_msg="the run was aborted; v shows what it said"
    elif [ "$_cvr_stop" = 1 ] && center_run_alive "$1"; then
        c_msg="the run goes on in the background; the title says how far, v shows it again"
    else
        : >"$_cvr_f.seen"
        cp "$_cvr_f.reboots" "$stage/c.reboots" 2>/dev/null || : >"$stage/c.reboots"

        if ! [ -s "$stage/c.reboots" ] || center_reboot_ask; then
            if [ -s "$_cvr_f.d/hosts" ]; then
                printf '\nEnter shows the hosts one by one ' >&2
            else
                printf '\nEnter goes back to the overview ' >&2
            fi

            read -r _cvr_x <&4 || true
        fi

        : >"$stage/c.reboots"

        if [ -s "$_cvr_f.d/hosts" ]; then
            ui_term_raw
            center_results "$1"
        fi
    fi

    ui_term_raw
    ui_invalidate
    center_load
}

# center_results_rows DIR LIVE - the hosts of a run for its list, a line
# each: ID, name, 0 fine / 1 a warning / 2 failed / - not over, what
# there is to say, and end, run or wait. The ones that failed first, then
# those with warnings, then (LIVE 1, the run goes on) the ones at work
# with their step and how long they have been at it and the ones that
# wait, then the fine ones
center_results_rows() {
    : >>"$1/hosts"
    : >"$stage/cr.live"
    : >"$stage/cr.todo"

    if [ "$2" = 1 ]; then
        cat "$1/live" >"$stage/cr.live" 2>/dev/null || true
        cat "$1/todo" >"$stage/cr.todo" 2>/dev/null || true
    fi

    awk -F '\t' -v OFS='\t' -v hf="$1/hosts" -v lf="$stage/cr.live" '
        FILENAME == hf {
            over[$1] = 1
            print ($3 == 2 ? 0 : $3 == 1 ? 1 : 4), $2, $1, $2, $3, $4, "end"
            next
        }

        # A host that ended since "live" was written has its line already
        FILENAME == lf {
            if ($1 in over)
                next

            if ($3 == "run")
                print 2, sprintf("%06d", NR), $1, $2, "-", ($4 == "" || $4 == "queued" ? "at work" : $4) sprintf("  %d:%02d", $5 / 60, $5 % 60), "run"
            else
                print 3, sprintf("%06d", NR), $1, $2, "-", "waits", "wait"

            next
        }

        $1 != "" { print 3, sprintf("9%06d", NR), "todo-" $1, $1, "-", ($2 == "" ? "waits" : "waits for wave " $2), "wait" }
    ' "$1/hosts" "$stage/cr.live" "$stage/cr.todo" | sort -t '	' -k 1,1n -k 2,2 | cut -f 3-
}

# center_results ID - the hosts of a run, a line each (center_results_rows):
# a host with something to say opens to it (Right, Enter) and closes again
# (Left), * opens every one that has, l shows everything a host said, as
# it comes for one at work (center_results_host; Enter does that too).
# While the run goes on the list follows it, every second, o shows what
# the run writes as it comes and a aborts it (asked once more); cr_over
# is 1 when it returns because a run that went on is over, else 0 (the
# list was left)
center_results() {
    _cr_d=$(center_runs_dir)/$1.d
    _cr_at=1
    _cr_open=" "
    _cr_top=0
    _cr_msg=""
    _cr_id=""
    _cr_was=0
    cr_over=0
    ui_term_raw
    # Whatever was on the terminal before (a question about a reboot and
    # its answer) is no part of the list
    ui_invalidate

    while :; do
        _cr_live=0

        if center_run_alive "$1"; then
            _cr_live=1
            _cr_was=1
        elif [ "$_cr_was" = 1 ]; then
            cr_over=1
            return 0
        fi

        center_results_rows "$_cr_d" "$_cr_live" >"$stage/cr.hosts"
        _cr_n=$(wc -l <"$stage/cr.hosts" | tr -d ' ')
        _cr_w=$(awk -F '\t' '{ if (length($2) > m) m = length($2) } END { print m + 0 }' "$stage/cr.hosts")

        if [ "$_cr_live" = 1 ]; then
            _cr_sum=$(awk -F '\t' '{ c[$5 == "end" ? $3 : $5]++ } END {
                printf "%d host(s): %d at work, %d waiting, %d failed, %d with warnings, %d fine", NR, c["run"], c["wait"], c[2], c[1], c[0] }' "$stage/cr.hosts")
        else
            _cr_sum=$(awk -F '\t' '{ c[$3]++ } END { printf "%d host(s): %d failed, %d with warnings, %d fine", NR, c[2], c[1], c[0] }' "$stage/cr.hosts")
        fi

        # The cursor stays on its host when the lines change places
        if [ -n "$_cr_id" ]; then
            _cr_found=$(awk -F '\t' -v id="$_cr_id" '$1 == id { print NR; exit }' "$stage/cr.hosts")

            if [ -n "$_cr_found" ]; then
                _cr_at=$_cr_found
            fi
        fi

        if [ "$_cr_at" -gt "$_cr_n" ]; then
            _cr_at=$_cr_n
        fi

        if [ "$_cr_at" -lt 1 ]; then
            _cr_at=1
        fi

        ui_measure
        _cr_page=$((TERM_ROWS - 6))
        echo 1 >"$stage/cr.cur"

        # Every host, and under an open one what there is to say; where
        # the line of the cursor is
        awk -F '\t' -v open="$_cr_open" -v at="$_cr_at" -v dir="$_cr_d" -v w="$_cr_w" \
            -v mw="$M_WARN" -v mg="$M_GOOD" -v mb="$M_BAD" -v cur="$stage/cr.cur" '
            {
                f = dir "/" $1
                has = ($5 == "end" && (getline probe < f) > 0)
                close(f)
                op = (index(open, " " $1 " ") > 0)
                o++
                fmt = "%s%s%s %-" w "s  %s\n"
                printf fmt, ($5 != "end" ? "" : $3 == 2 ? mb : $3 == 1 ? mw : mg), (NR == at ? ">" : " "), (has ? (op ? "-" : "+") : " "), $2, $4

                if (NR == at)
                    print o >cur

                if (has && op) {
                    while ((getline line < f) > 0) {
                        o++
                        print "       " line
                    }

                    close(f)
                }
            }' "$stage/cr.hosts" >"$stage/cr.lines"
        _cr_line=$(cat "$stage/cr.cur")
        _cr_count=$(wc -l <"$stage/cr.lines" | tr -d ' ')

        if [ "$_cr_line" -le "$_cr_top" ]; then
            _cr_top=$((_cr_line - 1))
        elif [ "$_cr_line" -gt $((_cr_top + _cr_page)) ]; then
            _cr_top=$((_cr_line - _cr_page))
        fi

        ui_rows_reset
        ui_row_set 1 "$_cr_sum"
        _cr_slot=3

        while IFS= read -r _cr_l; do
            ui_row_set "$_cr_slot" "$_cr_l"
            _cr_slot=$((_cr_slot + 1))
        done <<EOF
$(sed -n "$((_cr_top + 1)),$((_cr_top + _cr_page - 2))p" "$stage/cr.lines")
EOF

        if [ -n "$_cr_msg" ]; then
            ui_row_set $((TERM_ROWS - 4)) "$_cr_msg"
        elif [ "$_cr_count" -gt $((_cr_page - 2)) ]; then
            ui_row_set $((TERM_ROWS - 4)) "lines $((_cr_top + 1))-$((_cr_top + _cr_page - 2)) of $_cr_count"
        fi

        _cr_msg=""
        _cr_id=$(sed -n "${_cr_at}p" "$stage/cr.hosts" | cut -f 1)
        _cr_kind=$(sed -n "${_cr_at}p" "$stage/cr.hosts" | cut -f 5)

        if [ "$_cr_live" = 1 ]; then
            ui_flush "Run going on: $(cut -c "1-$((TERM_COLS - 24))" "$(center_runs_dir)/$1.cmd" 2>/dev/null)" \
                "Enter open, l live output of the host, o of the whole run, a abort, Esc back (it goes on)"
            _cr_key=$(tui_wait=10 tui_key)
        else
            ui_flush "How it went: $(cut -c "1-$((TERM_COLS - 24))" "$(center_runs_dir)/$1.cmd" 2>/dev/null)" \
                "Up/Down move, Right/Enter open, Left close, * open all with something, c close all, l all it said, q back"
            _cr_key=$(tui_key)
        fi

        # Enter on a host at work: what it says, as it comes
        case "$_cr_kind $_cr_key" in
        "run right" | "run enter" | "run +" | "run  ") _cr_key=l ;;
        esac

        case "$_cr_key" in
        tick) ;;
        up | k)
            if [ "$_cr_at" -gt 1 ]; then
                _cr_at=$((_cr_at - 1))
                _cr_id=""
            fi
            ;;
        down | j)
            if [ "$_cr_at" -lt "$_cr_n" ]; then
                _cr_at=$((_cr_at + 1))
                _cr_id=""
            fi
            ;;
        home)
            _cr_at=1
            _cr_id=""
            ;;
        end)
            _cr_at=$_cr_n
            _cr_id=""
            ;;
        up10)
            _cr_at=$((_cr_at > 10 ? _cr_at - 10 : 1))
            _cr_id=""
            ;;
        down10)
            _cr_at=$((_cr_at + 10 < _cr_n ? _cr_at + 10 : _cr_n))
            _cr_id=""
            ;;
        pgup)
            _cr_at=$((_cr_at - _cr_page))
            _cr_id=""

            if [ "$_cr_at" -lt 1 ]; then
                _cr_at=1
            fi
            ;;
        pgdn)
            _cr_at=$((_cr_at + _cr_page))
            _cr_id=""

            if [ "$_cr_at" -gt "$_cr_n" ]; then
                _cr_at=$_cr_n
            fi
            ;;
        right | enter | + | ' ')
            case "$_cr_open" in
            *" $_cr_id "*)
                # Enter and Space close an open one again
                _cr_open=$(printf '%s' "$_cr_open" | sed "s/ $_cr_id / /")
                ;;
            *)
                if [ "$_cr_kind" = wait ]; then
                    _cr_msg="it waits for its turn"
                elif [ -s "$_cr_d/$_cr_id" ]; then
                    _cr_open="$_cr_open$_cr_id "
                else
                    _cr_msg="nothing more to say about this one; l shows all it said"
                fi
                ;;
            esac
            ;;
        left | -) _cr_open=$(printf '%s' "$_cr_open" | sed "s/ $_cr_id / /") ;;
        '*')
            _cr_open=" "

            while IFS='	' read -r _cr_i _cr_rest; do
                if [ -s "$_cr_d/$_cr_i" ]; then
                    _cr_open="$_cr_open$_cr_i "
                fi
            done <"$stage/cr.hosts"
            ;;
        c) _cr_open=" " ;;
        l)
            center_results_host "$1" "$(sed -n "${_cr_at}p" "$stage/cr.hosts" | cut -f 2)"

            # The cursor goes to the host that was looked at last
            _cr_id=$(awk -F '\t' -v n="$crh_name" '$2 == n { print $1; exit }' "$stage/cr.hosts")
            ;;
        o | O)
            if [ "$_cr_live" = 1 ]; then
                center_run_output "$1"
                ui_term_raw
                ui_invalidate
            else
                _cr_msg="the run is over: l shows all a host said"
            fi
            ;;
        a | A)
            if [ "$_cr_live" != 1 ]; then
                _cr_msg="the run is over"
            elif ui_modal_confirm "Abort the run" "Are you sure you want to abort this run?" "" \
                "A host it is at work on is cut off where it is: an upgrade" "or a release upgrade can be left half done there."; then
                center_run_stop "$1"
                c_msg="the run was aborted; v shows what it said"
                ui_invalidate
            else
                ui_invalidate
            fi
            ;;
        q | Q | esc | eof) return 0 ;;
        esac
    done
}

# center_results_host ID NAME - what the host NAME says in the run ID: all
# of it when it has ended, as it comes while it is at work (the end of it,
# every second, until one scrolls up; End follows again). Left and Right
# go to the host before and after it, in the order they had when this was
# opened. crh_name is the host shown last
center_results_host() {
    _ch_d=$(center_runs_dir)/$1.d
    crh_name=$2
    _ch_follow=1
    _ch_top=0
    _ch_was=""
    _ch_msg=""
    cut -f 2 "$stage/cr.hosts" >"$stage/ch.names"
    : >"$stage/ch.lines"
    ui_term_raw

    while :; do
        _ch_live=0

        if center_run_alive "$1"; then
            _ch_live=1
        fi

        center_results_rows "$_ch_d" "$_ch_live" >"$stage/cr.hosts"
        ui_measure
        _ch_page=$((TERM_ROWS - 7))
        _ch_all=$(wc -l <"$stage/ch.names" | tr -d ' ')
        _ch_at=$(awk -v n="$crh_name" '$0 == n { print NR; exit }' "$stage/ch.names")
        _ch_at=${_ch_at:-1}
        _ch_row=$(awk -F '\t' -v n="$crh_name" '$2 == n { print; exit }' "$stage/cr.hosts")
        _ch_id=$(printf '%s\n' "$_ch_row" | cut -f 1)
        _ch_sev=$(printf '%s\n' "$_ch_row" | cut -f 3)
        _ch_say=$(printf '%s\n' "$_ch_row" | cut -f 4)
        _ch_kind=$(printf '%s\n' "$_ch_row" | cut -f 5)
        _ch_file=""

        if [ -n "$_ch_id" ] && [ -f "$_ch_d/$_ch_id.out" ]; then
            _ch_file=$_ch_d/$_ch_id.out
        elif [ -n "$_ch_id" ] && [ -f "$_ch_d/$_ch_id.live" ]; then
            _ch_file=$_ch_d/$_ch_id.live
        fi

        # Its lines as they are shown, made again only when there is more
        # of it: without colours, of a line that was written over the last
        # of it, and a long one goes on in the next row
        _ch_is="$crh_name $_ch_file $TERM_COLS"

        if [ -n "$_ch_file" ]; then
            _ch_is="$_ch_is $(wc -c <"$_ch_file" 2>/dev/null | tr -d ' ')"
        fi

        if [ "$_ch_is" != "$_ch_was" ]; then
            _ch_was=$_ch_is
            : >"$stage/ch.text"

            if [ -n "$_ch_file" ]; then
                sed "s/$(printf '\033')\\[[0-9;?]*[A-Za-z]//g; s/$(printf '\r')*\$//; s/.*$(printf '\r')//" "$_ch_file" 2>/dev/null |
                    tr -d '\001-\010\013-\037' >"$stage/ch.text" || true
            fi

            awk -v w="$((TERM_COLS - 6))" -v mw="$M_WARN" -v mb="$M_BAD" '
                {
                    gsub(/\t/, "    ")
                    m = ($0 ~ /^ *\[FAIL\]/ ? mb : $0 ~ /^ *\[warn\]/ ? mw : "")

                    if (w < 20)
                        w = 20

                    do {
                        print m substr($0, 1, w)
                        $0 = substr($0, w + 1)
                    } while (length($0) > 0)
                }' "$stage/ch.text" >"$stage/ch.lines"
        fi

        _ch_n=$(wc -l <"$stage/ch.lines" | tr -d ' ')
        _ch_max=$((_ch_n - _ch_page))

        if [ "$_ch_max" -lt 0 ]; then
            _ch_max=0
        fi

        if [ "$_ch_follow" = 1 ] || [ "$_ch_top" -gt "$_ch_max" ]; then
            _ch_top=$_ch_max
        fi

        ui_rows_reset

        case "$_ch_kind$_ch_sev" in
        end2) _ch_col=$M_BAD ;;
        end1) _ch_col=$M_WARN ;;
        end*) _ch_col=$M_GOOD ;;
        *) _ch_col="" ;;
        esac

        ui_row_set 1 "$_ch_col$crh_name ($_ch_at of $_ch_all)  $_ch_say"
        _ch_slot=3

        if [ "$_ch_n" = 0 ]; then

            case "$_ch_kind" in
            wait) ui_row_set 3 "It waits for its turn. What it says comes here when it starts." ;;
            run) ui_row_set 3 "It has said nothing yet." ;;
            *) ui_row_set 3 "It said nothing." ;;
            esac
        else

            while IFS= read -r _ch_l; do
                ui_row_set "$_ch_slot" "$_ch_l"
                _ch_slot=$((_ch_slot + 1))
            done <<EOF
$(sed -n "$((_ch_top + 1)),$((_ch_top + _ch_page))p" "$stage/ch.lines")
EOF
        fi

        if [ -n "$_ch_msg" ]; then
            ui_row_set $((TERM_ROWS - 4)) "$_ch_msg"
        elif [ "$_ch_n" -gt "$_ch_page" ]; then
            _ch_l="lines $((_ch_top + 1))-$((_ch_top + _ch_page)) of $_ch_n"

            if [ "$_ch_kind" = run ] && [ "$_ch_follow" = 1 ]; then
                _ch_l="$_ch_l, following"
            elif [ "$_ch_kind" = run ]; then
                _ch_l="$_ch_l, stands still (End follows again)"
            fi

            ui_row_set $((TERM_ROWS - 4)) "$_ch_l"
        fi

        _ch_msg=""
        ui_flush "Output of $crh_name" "Left/Right other host, Up/Down PgUp/PgDn scroll, Home, End, c copy, Esc back to the list"

        if [ "$_ch_live" = 1 ]; then
            _ch_key=$(tui_wait=10 tui_key)
        else
            _ch_key=$(tui_key)
        fi

        _ch_go=0

        case "$_ch_key" in
        left | h | p) _ch_go=-1 ;;
        right | l | n) _ch_go=1 ;;
        up | k)
            _ch_follow=0
            _ch_top=$((_ch_top - 1))
            ;;
        down | j) _ch_top=$((_ch_top + 1)) ;;
        up10)
            _ch_follow=0
            _ch_top=$((_ch_top - 10))
            ;;
        down10) _ch_top=$((_ch_top + 10)) ;;
        pgup)
            _ch_follow=0
            _ch_top=$((_ch_top - _ch_page))
            ;;
        pgdn | ' ') _ch_top=$((_ch_top + _ch_page)) ;;
        home)
            _ch_follow=0
            _ch_top=0
            ;;
        end) _ch_follow=1 ;;
        c)
            if clip_copy "$stage/ch.text"; then
                _ch_msg="copied with $clip_how"
            else
                _ch_msg="nothing to copy with: install wl-clipboard (Wayland), xclip or xsel"
            fi
            ;;
        q | Q | esc | enter | eof) return 0 ;;
        esac

        if [ "$_ch_top" -lt 0 ]; then
            _ch_top=0
        fi

        # Down to the end follows again
        if [ "$_ch_top" -ge "$_ch_max" ]; then

            case "$_ch_key" in
            down | j | down10 | pgdn | ' ') _ch_follow=1 ;;
            esac
        fi

        # The one before the first is the last
        if [ "$_ch_go" != 0 ] && [ "$_ch_all" -gt 1 ]; then
            _ch_at=$(((_ch_at - 1 + _ch_go + _ch_all) % _ch_all + 1))
            crh_name=$(sed -n "${_ch_at}p" "$stage/ch.names")
            _ch_follow=1
            _ch_top=0
        fi
    done
}

# center_run_output ID - what the run ID writes, as it comes, from its
# start, until Ctrl-C or its end. No key is echoed into it: a line typed
# there would move the status lines it writes over
center_run_output() {
    _cro_f=$(center_runs_dir)/$1
    ui_term_restore
    stty -echo <&4 2>/dev/null || true
    printf '%s[2J%s[H' "$E" "$E" >&2
    printf '%s%s%s\n\n' "${S_WARN:-}" "$(cat "$_cro_f.cmd" 2>/dev/null)  (Ctrl-C: back to the list of its hosts)" "${S_OFF:-}" >&2
    tail -n +1 -f "$_cro_f.log" >&2 &
    _cro_t=$!
    # Ctrl-C ends the watching in a shell of its own and is ignored here
    # (no trap runs in this shell: see center_shell)
    trap '' INT
    (
        trap 'exit 3' INT

        while center_run_alive "$1"; do
            sleep 0.3 2>/dev/null || sleep 1
        done
    ) || true

    # What it wrote last, before the view goes
    sleep 0.5 2>/dev/null || sleep 1
    kill "$_cro_t" 2>/dev/null || true
    wait "$_cro_t" 2>/dev/null || true
    trap 'center_int' INT
}

# center_run_list ID - the list of the hosts of the run ID
# (center_results). When the run ends while it is shown: the reboots it
# left are asked about as after any run, then the list again, of a run
# that is over
center_run_list() {
    _crl_f=$(center_runs_dir)/$1

    while :; do
        center_results "$1"

        if [ "$cr_over" != 1 ]; then
            break
        fi

        : >"$_crl_f.seen"
        cp "$_crl_f.reboots" "$stage/c.reboots" 2>/dev/null || : >"$stage/c.reboots"

        if [ -s "$stage/c.reboots" ]; then
            ui_term_restore
            printf '%s[2J%s[H' "$E" "$E" >&2

            # What the hosts answered stays until it was read
            if center_reboot_ask; then
                printf '\nEnter shows the hosts one by one ' >&2
                read -r _crl_x <&4 || true
            fi
        fi

        : >"$stage/c.reboots"
    done

    if center_run_alive "$1"; then
        c_msg="the run goes on in the background; the title says how far, v shows it again"
    elif [ -f "$_crl_f.rc" ]; then
        : >"$_crl_f.seen"
    fi

    ui_term_raw
    ui_invalidate
    center_load
}

# center_runs_note - a run that ended unseen in the background: say so
# (and what reboot it left) once
center_runs_note() {
    for _crn_rc in "$state_dir/runs"/*.rc; do

        if ! [ -f "$_crn_rc" ]; then
            continue
        fi

        _crn_f=${_crn_rc%.rc}

        if [ -f "$_crn_f.seen" ]; then
            continue
        fi

        : >"$_crn_f.seen"
        _crn_r=$(awk '{ printf "%s%s", s, $1; s = " " }' "$_crn_f.reboots" 2>/dev/null)
        c_msg="a run ended (exit $(cat "$_crn_rc")): v shows it${_crn_r:+; a reboot waits on $_crn_r, C cancels it}"
        center_load
    done
}

# center_rebooting_tick - while hosts reboot that were told to from here:
# a check of them in the background every REBOOT_ASK seconds (10), the
# overview read again when one ended, and who is back said under the rows
center_rebooting_tick() {
    if [ -n "$c_rb_pid" ] && ! kill -0 "$c_rb_pid" 2>/dev/null; then
        wait "$c_rb_pid" 2>/dev/null || true
        c_rb_pid=""
        c_rb_last=$(date +%s)
        _crt_said=$(grep -v 'not back yet' "$stage/rb.said" 2>/dev/null | paste -s -d ';' - | sed 's/;/; /g')

        if [ -n "$_crt_said" ]; then
            c_msg=$_crt_said
        fi

        center_load
    fi

    if [ ! -s "$(rebooting_file)" ]; then
        if [ "$c_rebooting" = 1 ]; then
            c_rebooting=0
            center_load
        fi

        return 0
    fi

    if [ "$c_rebooting" = 0 ]; then
        c_rebooting=1
        c_rb_last=$(date +%s)
        center_load
    fi

    if [ -z "$c_rb_pid" ] && [ $(($(date +%s) - c_rb_last)) -ge "${REBOOT_ASK:-10}" ]; then
        DEPLOY_BATCH=1 "$top/tools/deploy.sh" --reboots-check >"$stage/rb.said" 2>/dev/null </dev/null &
        c_rb_pid=$!
    fi
}

# center_reboot_ask - the reboots a run left waiting (c.reboots: NAME
# EPOCH), counting down: y cancels them, r has them happen now; true when
# one of those was done (to see the answers), false when they wait on
center_reboot_ask() {
    stty -echo -icanon min 1 time 0 <&4 2>/dev/null
    printf '\n' >&2
    # shellcheck disable=SC2046
    set -- $(awk '{ print $1 }' "$stage/c.reboots")

    while :; do
        _cra_left=$(awk -v now="$(date +%s)" '
            {
                t = ($2 ~ /^[0-9]+$/ ? $2 - now : -1)
                s = ($2 !~ /^[0-9]+$/ ? "" : t <= 0 ? " now" : t < 60 ? " in " t "s" : sprintf(" in %dm %02ds", t / 60, t % 60))
                printf "%s%s%s", (NR > 1 ? ", " : ""), $1, s
            }' "$stage/c.reboots")

        # Written over itself every second: that takes one line. On a narrow
        # terminal in fewer words, and of too many hosts for it how many and
        # when the first one goes
        _cra_text="Reboot scheduled: $_cra_left. Cancel $([ $# = 1 ] && echo it || echo them) (y), reboot now (r) or wait? [y/r/N] "

        if [ "${#_cra_text}" -ge "${TERM_COLS:-80}" ] && [ $((${#_cra_left} + 40)) -ge "${TERM_COLS:-80}" ] && [ $# -gt 1 ]; then
            _cra_left=$(awk -v now="$(date +%s)" '
                $2 ~ /^[0-9]+$/ && (min == "" || $2 < min) { min = $2 }
                END {
                    t = min - now
                    printf "%d hosts%s", NR, (min == "" ? "" : t <= 0 ? ", the first now" : t < 60 ? ", the first in " t "s" : sprintf(", the first in %dm %02ds", t / 60, t % 60))
                }' "$stage/c.reboots")
        fi

        if [ "${#_cra_text}" -ge "${TERM_COLS:-80}" ]; then
            _cra_text="Reboot: $_cra_left. y cancels, r now, n waits: "
        fi

        printf '\r%s[K%s' "$E" "$_cra_text" >&2

        case "$(tui_wait=10 tui_key)" in
        tick) ;;
        y | Y)
            printf 'y\n' >&2
            stty "$ui_saved" <&4 2>/dev/null
            "$top/tools/deploy.sh" --cancel-reboot "$@" </dev/null || true
            return 0
            ;;
        r | R)
            printf 'r\n' >&2
            stty "$ui_saved" <&4 2>/dev/null
            "$top/tools/deploy.sh" --reboot-now "$@" </dev/null || true
            return 0
            ;;
        *)
            printf 'n\n' >&2
            stty "$ui_saved" <&4 2>/dev/null
            return 1
            ;;
        esac
    done
}

# center_ssh NAME - a shell on the host
# shellcheck disable=SC2317,SC2329
center_ssh() {
    if [ "$access" = gate ]; then
        echo "A shell is not possible through the gate: a control center with root on the hosts opens one."
        return 0
    fi

    host_resolve "$1"

    # shellcheck disable=SC2086
    if host_connect; then
        $ssh_cmd $h_opts -t "$h_target" || true
    fi

    tunnel_close "$1"
}

# center_notify NAME... - autoupgrade --test-notify on each host, nothing
# deployed; the answers in the pager
center_notify() {
    ui_box_draw "Test notification" "Please wait" "Sending a test notification from $# host(s) ..."
    : >"$stage/c.notify"

    for _cn_h in "$@"; do
        (
            # ssh may not ask for anything under the full screen
            # shellcheck disable=SC2030
            ssh_extra="$ssh_extra -o BatchMode=yes -o ConnectTimeout=15"
            host_resolve "$_cn_h"
            printf '==> %s\n' "$_cn_h"

            # shellcheck disable=SC2086,SC2016
            if host_connect; then

                if [ "$access" = gate ]; then
                    $ssh_cmd $h_opts "$h_target" "au --test-notify" </dev/null 2>"$stage/cn.err" && _cn_rc=0 || _cn_rc=$?
                else
                    $ssh_cmd $h_opts "$h_target" 'p='"${DEPLOY_REMOTE_ROOT:-}"'/usr/local/sbin/autoupgrade
                        if [ ! -x "$p" ]; then echo "autoupgrade is not installed"; exit 3; fi
                        if [ "$(id -u)" = 0 ]; then "$p" --test-notify; else sudo -n "$p" --test-notify; fi' </dev/null 2>"$stage/cn.err" && _cn_rc=0 || _cn_rc=$?
                fi

                if [ "$_cn_rc" = 0 ]; then
                    echo "--> sent"
                elif [ "$_cn_rc" = 255 ]; then
                    echo "--> not reached: $(ssh_why "$(tr -d '\r' <"$stage/cn.err" | grep -v '^$' | tail -n 1)")"
                else
                    cat "$stage/cn.err"
                    echo "--> FAILED (exit $_cn_rc)"
                fi
            else
                echo "--> not reached"
            fi

            tunnel_close "$_cn_h"
            echo
        ) >>"$stage/c.notify" 2>&1 </dev/null || true
    done

    ui_pager "Test notification" "$stage/c.notify"
}

# What a line of the hosts file takes after the name, for the dialogs
line_takes="After the name: [USER@]ADDRESS, then only port= wait= via= alt= alt-via= alt-wait= group= on= tags= snap= gate-user= with spaces between them."

# center_add_host NAME REST DOM0 - a line NAME REST (and on=DOM0, unless
# REST has one) at the end of the hosts file, when it can be read there;
# its name here goes to _ca_key. Else the file is as it was, the reason is
# in _ca_err and it returns 1
center_add_host() {
    _ca_err=""

    case "$1" in
    '')
        _ca_err="No name was typed."
        return 1
        ;;
    *[!A-Za-z0-9._-]*)
        _ca_err="A name takes letters, digits, . _ - only."
        return 1
        ;;
    esac

    case "$2" in
    '' | *[!\ ]*) ;;
    *) set -- "$1" "" "$3" ;;
    esac

    case "$2" in
    '')
        _ca_err="No address was typed."
        return 1
        ;;
    *"	"* | *"#"*)
        _ca_err="No tabs or # in the address, please."
        return 1
        ;;
    esac

    case " $2 " in
    *" on="*) ;;
    *) set -- "$1" "$2 on=$3" ;;
    esac

    _ca_file=$(hosts_file)
    mkdir -p "$(dirname "$_ca_file")"
    cp "$_ca_file" "$stage/hosts.before" 2>/dev/null || : >"$stage/hosts.before"

    if [ ! -f "$_ca_file" ]; then
        (umask 077 && : >"$_ca_file")
    fi

    # A last line without its newline would take the new one with it
    if [ -s "$_ca_file" ] && [ -n "$(tail -c 1 "$_ca_file")" ]; then
        echo >>"$_ca_file"
    fi

    hosts_scan keys >"$stage/ca.keys"
    printf '%s %s\n' "$1" "$2" >>"$_ca_file"

    # Its name here: the one typed, or NAME-DOM0 when the name is there
    # with on= another host already (see hosts_scan)
    _ca_key=$(hosts_scan keys | tail -n 1 | cut -f 2)

    if [ -n "$(hosts_twice | awk -F '\t' -v n="$_ca_key" '$1 == n')" ]; then
        cp "$stage/hosts.before" "$_ca_file"
        _ca_err="$1 is in the hosts file already. Take another name, or give each of the two lines an on= of its own (the host it runs on)."
        return 1
    fi

    # The line as host_resolve reads it, or the file as it was
    if ! _ca_err=$( (host_resolve "$_ca_key") 2>&1); then
        cp "$stage/hosts.before" "$_ca_file"
        _ca_err=${_ca_err:-The line cannot be read.}
        return 1
    fi
}

# center_add - the selected guest into the hosts file, at the address
# typed (root@NAME to start with) and on= its dom0, so it stays under it
# while it is not running. What is not taken is said in a dialog, from
# which it is corrected as it was typed
center_add() {
    _ca_row=$(center_field 1)
    _ca_row=${_ca_row#guest:}
    _ca_dom0=${_ca_row%%:*}
    _ca_guest=${_ca_row#*:}
    # The name here: GUEST-DOM0 to start with, which still finds the guest
    _ca_name="$_ca_guest-$_ca_dom0"
    _ca_rest="root@$_ca_guest"

    while :; do

        if ! ui_prompt "Name of $_ca_guest here (letters, digits, . _ -)" "$_ca_name"; then
            ui_term_raw
            ui_invalidate
            return 0
        fi

        _ca_name=$answer
        _ca_typed=$_ca_name
        _ca_hint=""

        # A name that cannot be one is said before the address is asked for
        case "$_ca_name" in
        '' | *[!A-Za-z0-9._-]*) ;;
        *)
            if ! ui_prompt "Address of $_ca_name ([USER@]ADDRESS, then port= via= and the like)" "$_ca_rest"; then
                ui_term_raw
                ui_invalidate
                return 0
            fi

            _ca_rest=$answer
            _ca_typed="$_ca_name $_ca_rest"
            _ca_hint=$line_takes
            ;;
        esac

        ui_term_raw
        ui_invalidate

        if center_add_host "$_ca_name" "$_ca_rest" "$_ca_dom0"; then
            break
        fi

        if ! ui_modal_fix "$_ca_guest was not added" "$_ca_err" "$_ca_typed" "$_ca_hint"; then
            c_msg="$_ca_guest was not added"
            return 0
        fi
    done

    # A host of that name there already is NAME-ITSHOST now, its state too
    hosts_rekey "$stage/ca.keys" >/dev/null 2>&1 || true
    hosts_tidy_file >/dev/null 2>&1 || true
    center_load

    if [ "$_ca_key" = "$_ca_name" ]; then
        c_msg="$_ca_name added to $_ca_file; d deploys to it"
    else
        c_msg="$_ca_name added to $_ca_file, $_ca_key on the command line; d deploys to it"
    fi
}

# host_rename OLD NEW - a host of the hosts file under another name: its
# line, the on= of the hosts under it, the caches, the deployment log and,
# where ssh keeps the host key under the name (unhashed), known_hosts.
# Says what it did on stdout; fails with the reason
host_rename() {
    _hn_file=$(hosts_file)

    case "$2" in
    '' | *[!A-Za-z0-9._-]*) fail "'$2' is not a valid name (letters, digits, . _ -)" ;;
    esac

    if [ "$1" = "$2" ]; then
        fail "$1 has that name already"
    fi

    _hn_line=$(hosts_line_of "$1")

    if [ -z "$_hn_line" ]; then
        fail "$1 is not in $_hn_file"
    fi

    hosts_scan keys >"$stage/hn.keys"
    backup_where >"$stage/hn.where"
    cp "$_hn_file" "$stage/hn.before"

    # The name at the start of its line
    awk -v l="$_hn_line" -v n="$2" '
        FNR == l && match($0, /^[ \t]*[^ \t#]+/) {
            lead = substr($0, 1, RLENGTH)
            name = lead
            sub(/^[ \t]*/, "", name)
            $0 = substr(lead, 1, length(lead) - length(name)) n substr($0, RLENGTH + 1)
        }
        { print }' "$stage/hn.before" >"$stage/hosts.renamed"
    cat "$stage/hosts.renamed" >"$_hn_file"

    # Its name here now: NEW, or NEW-ON when NEW is there with on= too
    _hn_new=$(hosts_scan keys | awk -F '\t' -v l="$_hn_line" '$1 == l { print $2 }')

    if [ -n "$(hosts_twice | awk -F '\t' -v n="$_hn_new" '$1 == n')" ] || [ "$_hn_new" = "$1" ]; then
        cat "$stage/hn.before" >"$_hn_file"
        fail "$2 is in $_hn_file already"
    fi

    # on=OLD anywhere; the rest of each line (comments, spacing) as it is
    awk -v o="$1" -v n="$_hn_new" '
        {
            line = $0
            while (match(line, "(^|[ \t])on=" o "([ \t#]|$)")) {
                pre = substr(line, 1, RSTART - 1)
                mid = substr(line, RSTART, RLENGTH)
                post = substr(line, RSTART + RLENGTH)
                sub("on=" o, "on=" n, mid)
                line = pre mid post
            }
            print line
        }' "$_hn_file" >"$stage/hosts.renamed"
    cat "$stage/hosts.renamed" >"$_hn_file"
    echo "hosts file: $1 is $_hn_new now"
    hosts_rekey "$stage/hn.keys"
    hosts_tidy_file >/dev/null 2>&1 || true
    backup_where_move "$stage/hn.where"
}

# backup_where - the line of each host in the hosts file and the directory
# of its backups, a tab between
# shellcheck disable=SC2317,SC2329
backup_where() {
    hosts_scan keys >"$stage/bw.keys"
    hosts_scan dirs | awk -F '\t' 'NR == FNR { l[NR] = $1; next } { print l[FNR] "\t" $2 }' "$stage/bw.keys" -
}

# backup_where_move BEFORE [key] - the backups of each host that are
# somewhere else now than in BEFORE (backup_where before the hosts file
# changed: a host renamed, or the host it is on; with "key" by the keys of
# backup_dirs) moved there, the outer ones first, when nothing is there
# yet. Says what it moved
# shellcheck disable=SC2317,SC2329
backup_where_move() {
    _bwm_base=$(backup_dir)

    if [ "${2:-}" = key ]; then
        backup_dirs | cut -f 1,2
    else
        backup_where
    fi | awk -F '\t' 'NR == FNR { o[$1] = $2; next } ($1 in o) && o[$1] != $2 { print gsub("/", "/", o[$1]) "\t" o[$1] "\t" $2 }' "$1" - |
        sort -n | cut -f 2,3 >"$stage/bw.moves"

    while IFS='	' read -r _bwm_o _bwm_n; do

        if [ -d "$_bwm_base/$_bwm_o" ] && [ ! -e "$_bwm_base/$_bwm_n" ]; then
            mkdir -p "$(dirname "$_bwm_base/$_bwm_n")"
            mv "$_bwm_base/$_bwm_o" "$_bwm_base/$_bwm_n"
            echo "backups: $_bwm_o is $_bwm_n now"
            rmdir "$(dirname "$_bwm_base/$_bwm_o")" "$(dirname "$(dirname "$_bwm_base/$_bwm_o")")" 2>/dev/null || true
        fi
    done <"$stage/bw.moves"
}

# host_state_move OLD NEW - what is kept of the host OLD (the caches, the
# deployment log, the rows open in the overview and its host key where ssh
# keeps it under the name) under NEW; its backups go by its line
# (backup_where_move). Says what it did
host_state_move() {
    # The caches and the log: the first field, the second in the log
    for _hn_f in "$(status_file)" "$(routes_file)" "$(deploy_log_file)"; do

        if [ ! -f "$_hn_f" ]; then
            continue
        fi

        _hn_col=1

        if [ "$_hn_f" = "$(deploy_log_file)" ]; then
            _hn_col=2
        fi

        awk -F '\t' -v OFS='\t' -v o="$1" -v n="$2" -v c="$_hn_col" '
            c == 1 && $1 == n { next }
            $c == o { $c = n }
            { print }' "$_hn_f" >"$stage/renamed" && cat "$stage/renamed" >"$_hn_f"
    done

    if [ -f "$(center_open_file)" ]; then
        awk -v o="$1" -v n="$2" '$0 == o { $0 = n } { print }' "$(center_open_file)" >"$stage/renamed" &&
            cat "$stage/renamed" >"$(center_open_file)"
    fi

    echo "status, routes and the deployment log of $1 follow to $2"

    # A host key kept under the name (HostKeyAlias): the same key under the
    # new name too. Hashed entries cannot be read; ssh asks once then
    _hn_kh=${HOME:-.}/.ssh/known_hosts

    if [ -f "$_hn_kh" ]; then
        awk -v o="$1" -v n="$2" '
            /^[|#@]/ || NF < 3 { next }
            {
                k = split($1, a, ",")
                for (i = 1; i <= k; i++)
                    if (a[i] == o) {
                        $1 = n
                        print
                        break
                    }
            }' "$_hn_kh" >"$stage/renamed.keys"

        if [ -s "$stage/renamed.keys" ]; then
            cat "$stage/renamed.keys" >>"$_hn_kh"
            echo "known_hosts: the host key of $1 also under $2"
        fi
    fi
}

# hosts_rekey BEFORE - after a change of the hosts file that left its lines
# where they were: each host whose name here changed with it (ha is
# ha-minibomb once a second ha is added) takes what is kept of it along.
# BEFORE is hosts_scan keys from before the change
hosts_rekey() {
    hosts_scan keys >"$stage/rekey.after"
    awk -F '\t' -v bf="$1" '
        FILENAME == bf { old[$1] = $2; next }
        ($1 in old) && old[$1] != $2 { print old[$1] "\t" $2 }' "$1" "$stage/rekey.after" >"$stage/rekey.moves"

    while IFS='	' read -r _hk_old _hk_new; do
        host_state_move "$_hk_old" "$_hk_new"
    done <"$stage/rekey.moves"
}

# hosts_line_of NAME - the line number of the host NAME (its name here)
hosts_line_of() {
    hosts_scan keys | awk -F '\t' -v n="$1" '$2 == n { print $1; exit }'
}

# center_rename - the selected host under a new name, typed
center_rename() {
    _cr_old=$(center_field 1)
    _cr_new=$_cr_old

    while :; do
        _cr_ok=0

        if ui_prompt "New name of $_cr_old (letters, digits, . _ -)" "$_cr_new"; then
            _cr_ok=1
        fi

        ui_term_raw
        ui_invalidate

        if [ "$_cr_ok" = 0 ] || [ -z "$answer" ] || [ "$answer" = "$_cr_old" ]; then
            return 0
        fi

        _cr_new=$answer

        if _cr_err=$( (host_rename "$_cr_old" "$_cr_new") 2>&1); then
            break
        fi

        if ! ui_modal_fix "$_cr_old was not renamed" "${_cr_err:-It did not work.}" "$_cr_new"; then
            c_msg="$_cr_old was not renamed"
            return 0
        fi
    done

    # Its name here: the new one, or NAME-ON (see hosts_scan)
    _cr_key=$(printf '%s\n' "$_cr_err" | sed -n 's/^hosts file: .* is \([^ ]*\) now$/\1/p' | head -n 1)
    _cr_new=${_cr_key:-$_cr_new}
    # shellcheck disable=SC2086
    c_open=$(printf '%s\n' $c_open | awk -v o="$_cr_old" -v n="$_cr_new" '$0 == o { $0 = n } { print }' | tr '\n' ' ')
    center_load
    c_msg="$_cr_old is $_cr_new now"
}

# center_follow NAME - the run log as it grows, on the plain terminal;
# then the host is asked again
center_follow() {
    center_shell wait "$top/tools/deploy.sh" --log=follow "$1"
    center_refresh "$1"
}

# center_running NAME - autoupgrade runs on it, as the cache last heard
center_running() {
    awk -F '\t' -v n="$1" '$1 == n && $8 ~ /(^| )running=1( |$)/ { f = 1 } END { exit !f }' "$stage/c.rows"
}

# center_log NAME - the host's latest run log in the pager; ssh may not
# ask for anything under the full screen
center_log() {
    ui_box_draw "Log" "Please wait" "Reading the latest run log of $1 ..."
    SSH="$ssh_cmd -o BatchMode=yes" "$top/tools/deploy.sh" --log "$1" >"$stage/c.log" 2>&1 </dev/null || true
    ui_pager "Log of $1" "$stage/c.log"
}

# center_progress PID TOTAL TITLE DONE - a box while the run PID goes on:
# how many of TOTAL hosts are DONE ("answered"), a bar, who it waits for
center_progress() {
    _cpg_shown=""
    _cpg_big=0

    while kill -0 "$1" 2>/dev/null; do
        _cpg_done=0
        _cpg_wait=""
        # The hosts that fetch something large, a bar each
        center_fetch_lines "$stage/c.progress"

        if [ -f "$stage/c.progress" ]; then
            _cpg_done=$(head -n 1 "$stage/c.progress" | cut -d ' ' -f 1)
            _cpg_wait=$(sed 1d "$stage/c.progress" | cut -f 1 | tr '\n' ' ')
        fi

        _cpg_bar=$(awk -v d="${_cpg_done:-0}" -v t="$2" 'BEGIN { n = int(d * 30 / (t > 0 ? t : 1)); s = ""; for (i = 0; i < 30; i++) s = s (i < n ? "#" : "."); print s }')
        _cpg_text="$_cpg_bar $_cpg_done/$2|${_cpg_wait:-starting}|$(cat "$stage/c.fetch")"

        if [ "$_cpg_text" != "$_cpg_shown" ]; then
            # Always as many lines of one width, the footer the same: the box
            # keeps its size and place, and only the lines that changed are
            # written again (ui_box_draw), nothing under it
            _cpg_pid=$1
            _cpg_n=$2
            _cpg_title=$3
            _cpg_word=$4
            set -- "$(printf '%-88s' "[$_cpg_bar] $_cpg_done of $_cpg_n $_cpg_word")" \
                "$(printf '%-88.88s' "Waiting for: ${_cpg_wait:-the first answers}")"

            # The lines of the large files once there are any, then always
            # room for all of them
            if [ -s "$stage/c.fetch" ]; then
                _cpg_big=1
            fi

            if [ "$_cpg_big" = 1 ]; then
                set -- "$@" ""
                _cpg_i=0

                while IFS= read -r _cpg_l && [ "$_cpg_i" -lt 8 ]; do
                    set -- "$@" "$(printf '%-88s' "$_cpg_l")"
                    _cpg_i=$((_cpg_i + 1))
                done <"$stage/c.fetch"

                while [ "$_cpg_i" -lt 8 ]; do
                    set -- "$@" "$(printf '%-88s' '')"
                    _cpg_i=$((_cpg_i + 1))
                done
            fi

            ui_box_draw "$_cpg_title $_cpg_n host(s)" "Please wait" "$@"
            set -- "$_cpg_pid" "$_cpg_n" "$_cpg_title" "$_cpg_word"
            _cpg_shown=$_cpg_text
        fi

        sleep 0.5 2>/dev/null || sleep 1
    done

    scr_dirty=1
    wait "$1" || true
}

# center_refresh NAME... - ask the hosts again, a box says so meanwhile
center_refresh() {
    rm -f "$stage/c.progress"
    DEPLOY_PROGRESS="$stage/c.progress" "$top/tools/deploy.sh" --refresh "$@" >"$stage/c.refresh" 2>&1 </dev/null &
    center_progress "$!" "$#" "Refresh: asking" answered
    center_load
}

# center_take_ask NAME... - what a backup takes of these hosts besides
# their settings: the boot medium and the LVM volumes on the boot device
# of the diskless ones, and the paths BACKUP_EXTRA names on any host, as
# the look just before found them. Every part
# has a tick (it is part of the backups of its host) and its days (how
# old its backup may get before it is taken again), both from the preset
# of the host, and the dialog says of each what this backup does with
# it: taken, or skipped because its backup is young enough. Ticks and
# days can be changed for this backup; with "Remember this" ticked they
# become the preset of the hosts. Sets c_take_opt (the option for
# deploy.sh; nothing when no host has such things); false when the
# backup is called off
center_take_ask() {
    c_take_opt=""
    c_take_keep=""
    : >"$stage/c.vsel"
    : >"$stage/c.vmiss"

    for _cva_h in "$@"; do
        _cva_s=$(backup_store "$_cva_h")
        # Its system: /etc and the package lists, or the apkovl; the size
        # of its last backup
        _cva_days=$(preset_days "$_cva_s" system)
        _cva_on=1

        if [ "$_cva_days" = never ]; then
            _cva_on=0
            _cva_days=0
        fi

        _cva_b=0

        for _cva_f in "${_cva_s%/state}"/latest/system.*; do

            if [ -f "$_cva_f" ]; then
                _cva_b=$(file_bytes "$_cva_f")
            fi
        done

        _cva_kind=$(backup_state "$_cva_s" kind)
        _cva_at=$(backup_state "$_cva_s" checked)
        # The runs of the host kept, on the row of its system
        printf '%s\t%s\tsystem\t%s\t%s\t%s\t%s\t\t%s\n' "$_cva_on" "$_cva_h" "${_cva_b:-0}" "${_cva_kind:-tar}" "${_cva_at:-0}" "$_cva_days" "$(host_keep "$_cva_s")" >>"$stage/c.vsel"

        if [ -f "$_cva_s/medium/look" ]; then
            _cva_days=$(preset_days "$_cva_s" medium)
            _cva_on=1

            if [ "$_cva_days" = never ]; then
                _cva_on=0
                _cva_days=0
            fi

            _cva_kb=$(sed -n 's/^kb=//p' "$_cva_s/medium/look" | tr -cd '0-9')
            _cva_at=$(backup_state "$_cva_s/medium" changed)
            printf '%s\t%s\tmedium\t%s\t%s\t%s\t%s\t\n' "$_cva_on" "$_cva_h" "$((${_cva_kb:-0} * 1024))" "tar" "${_cva_at:-0}" "$_cva_days" >>"$stage/c.vsel"
        fi

        if [ -f "$_cva_s/medium/look" ]; then
            _cva_m=$(sed -n 's/^miss=//p' "$_cva_s/medium/look")

            if [ -n "$_cva_m" ]; then
                printf '%s: %s\n' "$_cva_h" "$_cva_m" >>"$stage/c.vmiss"
            fi
        fi

        # The paths its BACKUP_EXTRA names; one that is not there is
        # shown with that
        if [ -f "$_cva_s/extra/list" ]; then

            while IFS='	' read -r _cva_p _cva_kb; do
                _cva_days=$(preset_days "$_cva_s" "$_cva_p")
                _cva_on=1
                _cva_no=""

                if [ "$_cva_kb" = - ]; then
                    _cva_no="not there on the host"
                    _cva_kb=0
                fi

                if [ "$_cva_days" = never ] || [ -n "$_cva_no" ]; then
                    _cva_on=0
                    _cva_days=0
                fi

                _cva_at=$(backup_state "$(extra_dir "$_cva_s" "$_cva_p")" checked)
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_cva_on" "$_cva_h" "$_cva_p" "$((_cva_kb * 1024))" "tar" "${_cva_at:-0}" "$_cva_days" "$_cva_no" >>"$stage/c.vsel"
            done <"$_cva_s/extra/list"
        fi

        # A path it names and does not take on its own (/ on a system in
        # memory, a path that is in the backup of /): shown with why
        if [ -f "$_cva_s/extra/skip" ]; then

            while IFS='	' read -r _cva_p _cva_no; do
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' 0 "$_cva_h" "$_cva_p" 0 "tar" 0 0 "$_cva_no" >>"$stage/c.vsel"
            done <"$_cva_s/extra/skip"
        fi

        [ -f "$_cva_s/volumes/list" ] || continue

        while IFS='	' read -r _cva_vol _cva_bytes _cva_fs _cva_how; do
            _cva_days=$(preset_days "$_cva_s" "$_cva_vol")
            _cva_on=1
            # A volume that cannot be taken is shown with the reason
            _cva_no=$(volume_cannot "$_cva_fs" "$_cva_how")

            if [ "$_cva_days" = never ] || [ -n "$_cva_no" ]; then
                _cva_on=0
                _cva_days=$(backup_volume_days)
            fi

            _cva_at=$(backup_state "$(volume_dir "$_cva_s" "$_cva_vol")" at)
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_cva_on" "$_cva_h" "$_cva_vol" "$_cva_bytes" "$_cva_fs" "${_cva_at:-0}" "$_cva_days" "$_cva_no" >>"$stage/c.vsel"
        done <"$_cva_s/volumes/list"
    done

    if [ ! -s "$stage/c.vsel" ]; then
        return 0
    fi

    _cva_n=$(grep -c . "$stage/c.vsel")
    _cva_pos=1

    # Back after a path was added: the ticks, days and runs kept as they
    # were, the cursor on the new path
    if [ -f "$stage/c.vsel.keep" ]; then
        awk -F '\t' -v OFS='\t' 'NR == FNR { k[$2 "\t" $3] = $0; next }
            ($2 "\t" $3) in k {
                split(k[$2 "\t" $3], o, "\t")
                $1 = o[1]
                $7 = o[7]
                if ($3 == "system")
                    $9 = o[9]
            }
            { print }' "$stage/c.vsel.keep" "$stage/c.vsel" >"$stage/c.vsel.new"
        mv -f "$stage/c.vsel.new" "$stage/c.vsel"
        rm -f "$stage/c.vsel.keep"
        _cva_pos=$(awk -F '\t' -v h="$c_take_relook" -v p="$c_take_path" '$2 == h && $3 == p { print NR; exit }' "$stage/c.vsel")
        _cva_pos=${_cva_pos:-1}
    fi
    _cva_rem=${c_take_rem:-0}
    c_take_rem=0

    while :; do
        ui_term_raw
        ui_measure
        # As many lines as fit, around the one the cursor is on
        _cva_rows=$((${_um_rows:-24} - 13))

        if [ "$_cva_rows" -lt 3 ]; then
            _cva_rows=3
        fi

        _cva_now=$(date +%s)
        awk -F '\t' -v pos="$_cva_pos" -v rows="$_cva_rows" -v now="$_cva_now" '
            # "3 days", "5 h", "12 min"
            function span(s) {
                if (s < 7200)
                    return int(s / 60) " min"

                if (s < 172800)
                    return int(s / 3600) " h"

                return int(s / 86400) " days"
            }
            { line[NR] = $0 }
            END {
                first = pos - int(rows / 2)

                if (first > NR - rows + 1)
                    first = NR - rows + 1

                if (first < 1)
                    first = 1

                for (i = first; i < first + rows && i <= NR; i++) {
                    split(line[i], f, "\t")
                    age = now - f[6]

                    if (f[3] == "system")
                        what = sprintf("%-26.26s %7.1fM %-6.6s", (f[5] == "apkovl" ? "system (the apkovl)" : "system (/etc, packages)"), f[4] / 1048576, f[5])
                    else if (f[3] == "medium")
                        what = sprintf("%-26.26s %7.1fM %-6.6s", "boot medium", f[4] / 1048576, f[5])
                    else if (substr(f[3], 1, 1) == "/")
                        what = sprintf("%-26.26s %7.1fM %-6.6s", f[3], f[4] / 1048576, f[5])
                    else
                        what = sprintf("%-26.26s %7.1fG %-6.6s", f[3], f[4] / 1073741824, f[5])

                    if (f[8] != "")
                        does = "cannot: " f[8]
                    else if (f[1] != 1)
                        does = "left out"
                    else if (f[6] == 0)
                        does = "TAKEN: no backup yet"
                    else if (age >= f[7] * 86400)
                        does = "TAKEN: backup " span(age) " old" (f[3] == "medium" || f[3] == "system" || substr(f[3], 1, 1) == "/" ? ", sent if changed" : "")
                    else
                        does = "skipped: backup " span(age) " old"

                    if (f[3] == "system")
                        does = does "; keeps " f[9] " run(s)"

                    printf "%s %s %-14.14s %s %4s  %s\n", (i == pos ? ">" : " "), (f[8] != "" ? " - " : f[1] == 1 ? "[x]" : "[ ]"), f[2], what, (f[8] != "" ? "" : f[7] " d"), does
                }
            }' "$stage/c.vsel" >"$stage/c.vlines"
        set -- "What is ticked is taken when its backup is older than its days (d: 0 at every backup): the system" \
            "of each host, the boot medium and volumes of diskless ones, the paths of BACKUP_EXTRA:" "" \
            "        HOST           PART                          SIZE HOW     DAYS  THIS BACKUP"

        while IFS= read -r _cva_l; do
            set -- "$@" "$(ui_cut "$_cva_l" 116)"
        done <"$stage/c.vlines"

        # What the hosts said is in no backup: the volume groups on other
        # disks, what no tool on the host can read
        # Whole, over as many lines as it takes
        sed 's/^/In no backup, /' "$stage/c.vmiss" | awk '{
            line = ""
            n = split($0, w, " ")

            for (i = 1; i <= n; i++) {
                if (line != "" && length(line) + 1 + length(w[i]) > 112) {
                    print line
                    line = "    " w[i]
                } else
                    line = (line == "" ? w[i] : line " " w[i])
            }

            print line
        }' >"$stage/c.vmiss.lines"

        while IFS= read -r _cva_l; do
            set -- "$@" "$(ui_cut "$_cva_l" 116)"
        done <"$stage/c.vmiss.lines"

        _cva_l="[ ]"

        if [ "$_cva_rem" = 1 ]; then
            _cva_l="[x]"
        fi

        if [ "$_cva_pos" -gt "$_cva_n" ]; then
            _cva_l="> $_cva_l"
        else
            _cva_l="  $_cva_l"
        fi

        set -- "$@" "" "$_cva_l Remember this: ticks and days become the preset of these hosts (P and --backup go by it)"
        ui_box_draw "Backup: what to take" "Space ticks, a all, n none, d days, K runs kept, e a path more, Enter starts, Esc calls it off" "$@"

        case "$(tui_key)" in
        up | k)
            if [ "$_cva_pos" -gt 1 ]; then
                _cva_pos=$((_cva_pos - 1))
            fi
            ;;
        down | j)
            if [ "$_cva_pos" -le "$_cva_n" ]; then
                _cva_pos=$((_cva_pos + 1))
            fi
            ;;
        up10) _cva_pos=$((_cva_pos > 10 ? _cva_pos - 10 : 1)) ;;
        down10) _cva_pos=$((_cva_pos + 10 <= _cva_n ? _cva_pos + 10 : _cva_n + 1)) ;;
        ' ' | x)
            if [ "$_cva_pos" -gt "$_cva_n" ]; then
                _cva_rem=$((1 - _cva_rem))
            else
                awk -F '\t' -v OFS='\t' -v pos="$_cva_pos" 'NR == pos && $8 == "" { $1 = 1 - $1 } { print }' "$stage/c.vsel" >"$stage/c.vsel.new"
                mv -f "$stage/c.vsel.new" "$stage/c.vsel"
            fi
            ;;
        a | A)
            awk -F '\t' -v OFS='\t' '{ if ($8 == "") $1 = 1; print }' "$stage/c.vsel" >"$stage/c.vsel.new"
            mv -f "$stage/c.vsel.new" "$stage/c.vsel"
            ;;
        n | N)
            awk -F '\t' -v OFS='\t' '{ $1 = 0; print }' "$stage/c.vsel" >"$stage/c.vsel.new"
            mv -f "$stage/c.vsel.new" "$stage/c.vsel"
            ;;
        r | R) _cva_rem=$((1 - _cva_rem)) ;;
        d | D)
            # The days of the part the cursor is on
            if [ "$_cva_pos" -le "$_cva_n" ] && [ -z "$(sed -n "${_cva_pos}p" "$stage/c.vsel" | cut -f 8)" ]; then
                _cva_item=$(sed -n "${_cva_pos}p" "$stage/c.vsel" | cut -f 2,3 | tr '\t' ' ')

                if ui_prompt "Days a backup of $_cva_item may get old before it is taken again (0: at every backup)" "$(sed -n "${_cva_pos}p" "$stage/c.vsel" | cut -f 7)"; then

                    case "$answer" in
                    '' | *[!0-9]* | ?????*) ;;
                    *)
                        awk -F '\t' -v OFS='\t' -v pos="$_cva_pos" -v d="$answer" 'NR == pos { $7 = d + 0; $1 = 1 } { print }' "$stage/c.vsel" >"$stage/c.vsel.new"
                        mv -f "$stage/c.vsel.new" "$stage/c.vsel"
                        ;;
                    esac
                fi

                scr_dirty=1
            fi
            ;;
        K)
            # How many runs of the host of the row are kept
            if [ "$_cva_pos" -le "$_cva_n" ]; then
                _cva_item=$(sed -n "${_cva_pos}p" "$stage/c.vsel" | cut -f 2)

                if ui_prompt "Runs (whole backups) of $_cva_item kept; the oldest go" "$(awk -F '\t' -v h="$_cva_item" '$2 == h && $3 == "system" { print $9 }' "$stage/c.vsel")"; then

                    case "$answer" in
                    '' | *[!0-9]* | 0 | ?????*) ;;
                    *)
                        awk -F '\t' -v OFS='\t' -v h="$_cva_item" -v k="$answer" '$2 == h && $3 == "system" { $9 = k + 0 } { print }' "$stage/c.vsel" >"$stage/c.vsel.new"
                        mv -f "$stage/c.vsel.new" "$stage/c.vsel"
                        ;;
                    esac
                fi

                scr_dirty=1
            fi
            ;;
        e | E)
            # A path more for BACKUP_EXTRA of the host of the row: then the
            # host is looked at again (return 2), the dialog kept
            if [ "$_cva_pos" -le "$_cva_n" ]; then
                _cva_item=$(sed -n "${_cva_pos}p" "$stage/c.vsel" | cut -f 2)

                if center_extra_add "$_cva_item"; then
                    cp "$stage/c.vsel" "$stage/c.vsel.keep"
                    c_take_rem=$_cva_rem
                    c_take_relook=$_cva_item
                    return 2
                fi

                scr_dirty=1
            fi
            ;;
        enter | y | Y) break ;;
        esc | q | eof) return 1 ;;
        esac
    done

    # The runs each host keeps, for this backup (and the preset)
    c_take_keep="--keep=$(awk -F '\t' '$3 == "system" { printf "%s%s:%s", s, $2, $9; s = "," }' "$stage/c.vsel")"

    # Remembered: the preset of every host that was shown
    if [ "$_cva_rem" = 1 ]; then

        cut -f 2 "$stage/c.vsel" | sort -u >"$stage/c.vhosts"

        while IFS= read -r _cva_h; do
            _cva_s=$(backup_store "$_cva_h")
            awk -F '\t' -v h="$_cva_h" '
                $2 == h && $8 == "" { print "days " $3 " " ($1 == 1 ? $7 : "never") }
                $2 == h && $3 == "system" { print "keep " $9 }' "$stage/c.vsel" >"$_cva_s/preset"
            chmod 600 "$_cva_s/preset"
        done <"$stage/c.vhosts"
    fi

    # What is ticked and old enough
    # The system is taken unless it is named as left out
    c_take_opt="--only=$(awk -F '\t' -v now="$_cva_now" '
        {
            due = $1 == 1 && ($6 == 0 || now - $6 >= $7 * 86400)

            if ($3 == "system") {
                if (!due) {
                    printf "%s%s:-system", s, $2
                    s = ","
                }
            } else if (due) {
                printf "%s%s:%s", s, $2, $3
                s = ","
            }
        }' "$stage/c.vsel")"
    return 0
}

# center_backup_pass TITLE OPTION NAME... - one run of --backup, a box
# says how far it is; its output is added to what the backup said so far
center_backup_pass() {
    _cbp_title=$1
    _cbp_opt=$2
    shift 2
    rm -f "$stage/c.progress"
    DEPLOY_PROGRESS="$stage/c.progress" "$top/tools/deploy.sh" --backup "$_cbp_opt" "$@" >"$stage/c.backup.pass" 2>&1 </dev/null &
    # The hosts, not the options among them
    center_progress "$!" "$(printf '%s\n' "$@" | grep -vc '^--')" "$_cbp_title" "done"
    cat "$stage/c.backup.pass" >>"$stage/c.backup"
}

# center_backup_where HOW NAME... - the hosts of other control centers
# among the names: where their backups are kept this time, asked for
# each center (HOW ask) or as a rule (HOW preset: P, every host). Those
# kept elsewhere are started there (a run here shows how it goes); the
# hosts whose backups are fetched here are left in c_bw_here
center_backup_where() {
    _cbw_how=$1
    shift
    c_bw_here=""
    _cbw_cs=""
    : >"$stage/c.bw"

    for _cbw_h in "$@"; do
        _cbw_c=$(host_center "$_cbw_h")

        if [ -z "$_cbw_c" ]; then
            c_bw_here="$c_bw_here $_cbw_h"
            continue
        fi

        printf '%s\t%s\n' "$_cbw_c" "$_cbw_h" >>"$stage/c.bw"

        case " $_cbw_cs " in
        *" $_cbw_c "*) ;;
        *) _cbw_cs="$_cbw_cs $_cbw_c" ;;
        esac
    done

    _cbw_said=""

    for _cbw_c in $_cbw_cs; do
        _cbw_names=$(awk -F '\t' -v c="$_cbw_c" '$1 == c { printf "%s ", $2 }' "$stage/c.bw")
        _cbw_n=$(printf '%s' "$_cbw_names" | wc -w | tr -d ' ')
        _cbw_usual=$(backup_place "${_cbw_names%% *}")
        # The places: here, its own center, the centers that take its backups
        _cbw_places="here $_cbw_c $(backup_takers "$_cbw_c" | tr '\n' ' ')"
        _cbw_place=$_cbw_usual

        if [ "$_cbw_how" = ask ]; then
            set --
            _cbw_i=0

            for _cbw_p in $_cbw_places; do
                _cbw_i=$((_cbw_i + 1))

                case "$_cbw_p" in
                here) _cbw_t="here: fetched through $_cbw_c, kept in $(backup_dir)" ;;
                "$_cbw_c") _cbw_t="at $_cbw_c, their own control center" ;;
                *) _cbw_t="at $_cbw_p, which takes the backups of $_cbw_c" ;;
                esac

                if [ "$_cbw_p" = "$_cbw_usual" ]; then
                    _cbw_t="$_cbw_t (as usual)"
                fi

                set -- "$@" "$_cbw_i  $_cbw_t"
            done

            ui_box_draw "Backup: where is it kept?" "1 to $_cbw_i, Enter as usual, Esc leaves them out" \
                "The backup of $_cbw_n host(s) of $_cbw_c:" "$(printf '%s' "$_cbw_names" | cut -c 1-60)" "" "$@" "" \
                "Kept elsewhere, that control center takes what is due" "by its presets, as a run of its own (v shows it here)."
            _cbw_place=""

            while :; do
                _cbw_k=$(tui_key)

                case "$_cbw_k" in
                [1-9])
                    if [ "$_cbw_k" -le "$_cbw_i" ]; then
                        # shellcheck disable=SC2086
                        _cbw_place=$(printf '%s\n' $_cbw_places | sed -n "${_cbw_k}p")
                        break
                    fi
                    ;;
                enter)
                    _cbw_place=$_cbw_usual
                    break
                    ;;
                esc | q | n | eof) break ;;
                esac
            done

            ui_invalidate
        fi

        case "$_cbw_place" in
        '') ;;
        here) c_bw_here="$c_bw_here $_cbw_names" ;;
        *)
            # shellcheck disable=SC2086
            bg_start "$top/tools/deploy.sh" --backup --at "$_cbw_place" $_cbw_names
            _cbw_said="$_cbw_said${_cbw_said:+; }$_cbw_n of $_cbw_c at $_cbw_place"
            ;;
        esac
    done

    if [ -n "$_cbw_said" ]; then
        c_msg="backup asked for: $_cbw_said (v shows it)"
    fi

    c_bw_here=$(printf '%s' "$c_bw_here" | tr -s ' ' | sed 's/^ //; s/ $//')
}

# center_backup HOW NAME... - fetch their backups. HOW ask: the hosts are
# asked what is on their boot devices, then it is asked what to take, and
# that is queued. HOW preset: no question, every host with its preset.
# The queue is taken in the background (center_backup_queue)
center_backup() {
    _cbk_how=$1
    shift
    : >"$stage/c.backup"
    # A host that waits in the queue already: what waits is updated with
    # this one, or the host is left out of it
    _cbk_marks=$(backup_queue_marks)
    _cbk_wait=""

    for _cbk_h in "$@"; do

        case "$_cbk_marks" in
        *" $_cbk_h=queued "*) _cbk_wait="$_cbk_wait $_cbk_h" ;;
        esac
    done

    if [ -n "$_cbk_wait" ] && ! ui_modal_confirm "Backup: queued already" "These wait in the queue for a backup already:" "$_cbk_wait" "" \
        "Update what waits for them with this backup (y), or leave" "them waiting as they are (n)?"; then

        for _cbk_h in "$@"; do
            shift

            case " $_cbk_wait " in
            *" $_cbk_h "*) ;;
            *) set -- "$@" "$_cbk_h" ;;
            esac
        done

        if [ $# = 0 ]; then
            c_msg="nothing changed: the queue of backups stays as it was"
            return 0
        fi
    fi

    # Hosts of other control centers: where their backups are kept
    if [ -n "$(centers_names)" ]; then
        center_backup_where "$([ "$_cbk_how" = preset ] && echo preset || echo ask)" "$@"
        # shellcheck disable=SC2086
        set -- $c_bw_here

        if [ $# = 0 ]; then
            return 0
        fi
    fi

    if [ "$_cbk_how" = preset ]; then
        center_backup_queue --preset "$@"
    else
        center_backup_pass "Backup: looking what is there on" --backup-look "$@"
        : >"$stage/c.backup"

        # Hosts on which partclone is missing, so their volumes cannot be
        # taken: with root it is offered to install it, and then looked
        # again
        _cbk_lack=""

        for _cbk_h in "$@"; do

            if grep -q '	!' "$(backup_store "$_cbk_h")/volumes/list" 2>/dev/null; then
                _cbk_lack="$_cbk_lack $_cbk_h"
            fi
        done

        if [ -n "$_cbk_lack" ] && [ "$access" = root ]; then
            # shellcheck disable=SC2086
            if ui_modal_confirm "Backup: partclone" "partclone is not on:$_cbk_lack" \
                "so the LVM volumes of the boot device cannot be taken." "" \
                "Install it now as root (apk add partclone, and sfdisk when it" \
                "is missing too)? On a diskless Alpine lbu commit follows, so it" \
                "is there after a reboot; that also saves the other changes that" \
                "are not committed yet."; then
                center_backup_pass "Backup: installing partclone on" --backup-tools $_cbk_lack

                if grep -q 'not installed\|not reached' "$stage/c.backup"; then
                    ui_pager "Backup: partclone" "$stage/c.backup"
                fi

                center_backup_pass "Backup: looking again at" --backup-look $_cbk_lack
                : >"$stage/c.backup"
            fi
        fi

        # A path added to BACKUP_EXTRA in the dialog: that host looked at
        # again, then the dialog as it was, with the path in it
        rm -f "$stage/c.vsel.keep"

        while :; do
            center_take_ask "$@" && _cbk_rc=0 || _cbk_rc=$?

            if [ "$_cbk_rc" != 2 ]; then
                break
            fi

            center_backup_pass "Backup: looking again at" --backup-look "$c_take_relook"
            : >"$stage/c.backup"
        done

        if [ "$_cbk_rc" != 0 ]; then
            rm -f "$stage/c.vsel.keep"
            c_msg="backup called off, nothing fetched"
            return 0
        fi

        center_backup_queue "${c_take_opt:---no-volumes}" ${c_take_keep:+"$c_take_keep"} "$@"
    fi
}

# center_bq_status - c_bq: the backup of the queue as the title says it
# (nothing when none goes on or waits), c_bq_alive 1 while its run goes
# on, c_bq_run that run, c_bq_wait how many hosts wait. Read without
# another program: it is asked at every key
center_bq_status() {
    c_bq=""
    c_bq_alive=0
    c_bq_run=""
    c_bq_wait=0
    _cq_d=$state_dir/backup-queue

    if [ -s "$_cq_d/worker/run" ]; then
        read -r c_bq_run <"$_cq_d/worker/run" || true
    fi

    if [ -n "$c_bq_run" ] && center_run_alive "$c_bq_run"; then
        c_bq_alive=1
    fi

    if [ -s "$_cq_d/queue" ]; then

        while IFS= read -r _cq_l; do
            c_bq_wait=$((c_bq_wait + 1))
        done <"$_cq_d/queue"
    fi

    _cq_now=""
    _cq_n=0

    if [ "$c_bq_alive" = 1 ] && [ -s "$_cq_d/running" ]; then

        while IFS='	' read -r _cq_h _cq_l; do
            _cq_n=$((_cq_n + 1))

            if [ -z "$_cq_now" ]; then
                _cq_now=$_cq_h
            fi
        done <"$_cq_d/running"
    fi

    if [ "$c_bq_alive" = 1 ]; then
        c_bq="backup ${_cq_now:-starting}"

        if [ "$_cq_n" -gt 1 ]; then
            c_bq="$c_bq +$((_cq_n - 1))"
        fi

        # How far: "DONE TOTAL PERCENT ETA RATE" as the run writes it
        _cq_p=""

        if [ -s "$state_dir/runs/$c_bq_run.progress" ]; then
            read -r _cq_p <"$state_dir/runs/$c_bq_run.progress" || true
        fi

        # shellcheck disable=SC2086
        set -- $_cq_p

        if [ $# -ge 2 ]; then
            c_bq="$c_bq $1/$2"
        fi

        if [ $# -ge 3 ]; then
            c_bq="$c_bq $3%"
        fi

        _cq_r=${5:-0}

        case "$_cq_r" in
        0 | *[!0-9]*) ;;
        *)
            if [ "$_cq_r" -ge 1048576 ]; then
                c_bq="$c_bq $((_cq_r / 1048576)).$((_cq_r % 1048576 * 10 / 1048576))MB/s"
            else
                c_bq="$c_bq $((_cq_r / 1024))KB/s"
            fi
            ;;
        esac

        if [ $# -ge 4 ] && [ "$4" -ge 0 ] 2>/dev/null; then

            if [ "$4" -ge 3600 ]; then
                c_bq="$c_bq ~$(($4 / 3600))h$(($4 % 3600 / 60))m left"
            elif [ "$4" -ge 60 ]; then
                c_bq="$c_bq ~$(($4 / 60))m$(($4 % 60))s left"
            else
                c_bq="$c_bq ~$4s left"
            fi
        fi

        if [ "$c_bq_wait" -gt 0 ]; then
            c_bq="$c_bq, $c_bq_wait queued"
        fi
    elif [ "$c_bq_wait" -gt 0 ]; then
        c_bq="$c_bq_wait backup(s) wait, not started (p on one starts them)"
    fi

    c_bq_sig="$c_bq_alive $c_bq_run $_cq_n $c_bq_wait"
}

# center_bq_resume - at the start of the overview: backups that wait in
# the queue with no run that takes them (stopped, or this machine was
# started again) are started, removed or left waiting, as asked
center_bq_resume() {
    backup_queue_lock
    backup_queue_recover
    backup_queue_unlock
    center_bq_status

    if [ "$c_bq_alive" = 1 ]; then
        c_msg="a backup goes on in the background; the title says how far, v shows it"
        return 0
    fi

    if [ "$c_bq_wait" = 0 ]; then
        return 0
    fi

    ui_box_draw "Backups waiting" "s start, r remove, Esc leave them waiting" \
        "$c_bq_wait host(s) wait in the queue for their backup, and" \
        "nothing takes it: it was stopped, or this machine started again" \
        "(a backup that was going on then is first in it again)." "" \
        "s  start them now, in the background" \
        "r  remove them from the queue" \
        "Esc  leave them waiting (p on a host starts the queue again)"

    while :; do

        case "$(tui_key)" in
        s | S)
            backup_queue_lock
            backup_queue_start
            backup_queue_unlock
            c_msg="the backups of the queue go on in the background; v shows them"
            break
            ;;
        r | R)
            if ui_modal_confirm "Remove the waiting backups" "Are you sure you want to remove the $c_bq_wait host(s)" \
                "that wait in the queue for their backup?"; then
                backup_queue_stop all
                c_msg="the queue of backups is empty"
                break
            fi

            ui_box_draw "Backups waiting" "s start, r remove, Esc leave them waiting" \
                "$c_bq_wait host(s) wait in the queue for their backup, and" \
                "nothing takes it: it was stopped, or this machine started again" \
                "(a backup that was going on then is first in it again)." "" \
                "s  start them now, in the background" \
                "r  remove them from the queue" \
                "Esc  leave them waiting (p on a host starts the queue again)"
            ;;
        esc | n | N | q | eof) break ;;
        esac
    done

    ui_invalidate
}

# center_quit_ask - q or Ctrl-C while a backup or a run goes on: quit and
# let them go on, abort them (what waits in the queue stays), or, while a
# backup goes on, abort and empty the queue too; abort asks once more.
# False when the overview stays
center_quit_ask() {
    center_bq_status
    center_runs_status

    if [ "$c_bq_alive" != 1 ] && [ "$c_rs_n" = 0 ]; then
        return 0
    fi

    _cqa_keys="c or a"
    _cqa_r=""

    if [ "$c_bq_alive" = 1 ]; then
        _cqa_keys="c, a or r"
        _cqa_r="r  abort it all and remove what waits in the queue"
    fi

    while :; do
        ui_box_draw "Quit" "$_cqa_keys; Esc stays" \
            ${c_rs:+"Going on: $c_rs"} ${c_bq:+"A backup goes on: $c_bq"} "" \
            "c  quit, it goes on in the background; the overview shows it" \
            "   again when it is started (the title, v)" \
            "a  abort it${c_bq:+; what waits in the queue stays for later}" \
            ${_cqa_r:+"$_cqa_r"}

        # Abort is asked once more: what is going on is cut off where it is
        case "$(tui_key)" in
        c | C | q | Q) return 0 ;;
        a | A)
            if center_abort_ask; then
                center_abort_all
                return 0
            fi
            ;;
        r | R)
            if [ -n "$_cqa_r" ] && ui_modal_confirm "Abort and empty the queue" "Are you sure you want to abort what goes on and remove" \
                "the $c_bq_wait host(s) that wait in the queue for their backup?" ${c_rs:+"  $c_rs"} "  $c_bq" "" \
                "What the backup fetched so far is thrown away, and nothing is" "left to be backed up until p queues it again."; then
                center_abort_all
                backup_queue_stop all
                return 0
            fi
            ;;
        esc | n | N | eof)
            ui_invalidate
            return 1
            ;;
        esac
    done
}

# center_abort_ask - "are you sure" before what goes on is aborted
center_abort_ask() {
    ui_modal_confirm "Abort" "Are you sure you want to abort what goes on?" \
        ${c_rs:+"  $c_rs"} ${c_bq:+"  backup: $c_bq"} "" \
        "A host it is at work on is cut off where it is: an upgrade" "or a release upgrade can be left half done there, a backup" \
        "loses what it fetched so far${c_bq:+ (what waits in the queue stays)}."
}

# center_abort_all - every run going on stopped, the backup of the queue
# too (what waits in it stays)
center_abort_all() {

    for _caa_id in $(center_runs_active); do
        center_run_stop "$_caa_id"
    done
}

# center_int - Ctrl-C in the overview: while a backup or a run goes on,
# asked as q asks (it goes on in the background, abort, abort and empty
# the queue, or stay); else the overview ends (a trap calls it)
# shellcheck disable=SC2317,SC2329
center_int() {
    center_bq_status
    center_runs_status

    if [ "$c_bq_alive" = 1 ] || [ "$c_rs_n" -gt 0 ]; then
        # What was going on when the key came is gone: the terminal and
        # the screen as they should be again
        ui_term_raw
        ui_measure
        ui_bx_live=0
        scr_dirty=1

        if ! center_quit_ask; then
            c_dirty=1
            ui_invalidate
            return 0
        fi
    fi

    exit 1
}

# center_theirs WHAT [NAME] - true, with a line saying so, when the host
# of the row (or NAME) is a host of another control center, where WHAT
# is done
center_theirs() {
    _cth_c=$(host_center "${2:-$(center_field 1)}")

    if [ -z "$_cth_c" ]; then
        return 1
    fi

    c_msg="$1 is done at its own control center: autoupgrade-deploy on $_cth_c"
    return 0
}

# center_backup_guard NAME... - before what reboots hosts or upgrades
# their release: when the backup of one goes on or waits, asked whether
# to go on all the same; false when not
center_backup_guard() {
    _cg_marks=$(backup_queue_marks)
    _cg_now=""
    _cg_wait=""

    for _cg_h in "$@"; do

        case "$_cg_marks" in
        *" $_cg_h=now "*) _cg_now="$_cg_now $_cg_h" ;;
        *" $_cg_h=queued "*) _cg_wait="$_cg_wait $_cg_h" ;;
        esac
    done

    if [ -z "$_cg_now$_cg_wait" ]; then
        return 0
    fi

    ui_modal_confirm "Backup" ${_cg_now:+"Their backup goes on now (they are left out until it is done):$_cg_now"} \
        ${_cg_wait:+"Their backup waits in the queue (it waits for this then):$_cg_wait"} "" \
        "A deploy, an upgrade or a reboot changes what a backup copies." "Go on with the others all the same?"
}

# center_fetch_lines PROGRESS - the hosts of a run that fetch something
# large (four at most), into $stage/c.fetch: a bar of the file, its
# percent, sizes, speed and time left; under it which file of how many
# and the host as a whole
center_fetch_lines() {
    : >"$stage/c.fetch"

    if [ -f "$1" ]; then
        sed 1d "$1" | awk -F '\t' '
            function rate(x) {
                if (x >= 1048576)
                    return sprintf("%.1fMB/s", x / 1048576)
                if (x >= 1024)
                    return sprintf("%dKB/s", x / 1024)
                return sprintf("%dB/s", x)
            }
            function left(x) {
                if (x == "")
                    return ""
                if (x < 60)
                    return "~" x "s"
                if (x < 3600)
                    return sprintf("~%dm%02ds", x / 60, x % 60)
                return sprintf("~%dh%02dm", x / 3600, (x % 3600) / 60)
            }
            NF >= 4 && n < 4 {
                n++
                bar = ""
                filled = ($3 == "" ? 0 : int($3 * 20 / 100))

                for (i = 0; i < 20; i++)
                    bar = bar (i < filled ? "#" : ".")

                step = $2
                sub(/^fetching /, "", step)
                printf "%-12.12s [%s] %4s  %-17.17s %9s %9s\n", $1, bar, ($3 == "" ? "" : $3 "%"), $4, ($6 == "" ? "" : rate($6)), left($7)
                if ($8 != "")
                    printf "%-12s file %s of the host (%d%% of it): %-.40s\n", "", $8, $5, step
            }' >"$stage/c.fetch"
    fi
}

# center_backup_watch ID - the backup of the queue that goes on as the run
# ID: how far it is, until it ends or Esc goes back (it goes on); l its
# output, a aborts it
center_backup_watch() {
    _cw_shown=""
    scr_dirty=1
    ui_bx_live=0

    while center_run_alive "$1"; do
        center_bq_status
        center_fetch_lines "$state_dir/runs/$1.progress"
        _cw_wait=$(sed 1d "$state_dir/runs/$1.progress" 2>/dev/null | cut -f 1 | tr '\n' ' ')
        _cw_text="$c_bq|$_cw_wait|$(cat "$stage/c.fetch")"

        if [ "$_cw_text" != "$_cw_shown" ]; then
            # Always as many lines of one width: the box keeps its size and
            # place, so that only the lines that changed are written again
            set -- "$1" "$(printf '%-88s' "$c_bq")" "$(printf '%-88s' "At work on: ${_cw_wait:-starting}")" ""
            _cw_n=0

            while IFS= read -r _cw_l && [ "$_cw_n" -lt 8 ]; do
                set -- "$@" "$(printf '%-88s' "$_cw_l")"
                _cw_n=$((_cw_n + 1))
            done <"$stage/c.fetch"

            while [ "$_cw_n" -lt 8 ]; do
                set -- "$@" "$(printf '%-88s' '')"
                _cw_n=$((_cw_n + 1))
            done

            _cw_id=$1
            shift

            ui_box_draw "Backup in the background" "Esc back to the overview (it goes on), l its output, a abort it" "$@"
            set -- "$_cw_id"
            _cw_shown=$_cw_text
        fi

        case "$(tui_wait=10 tui_key)" in
        esc | q | Q | eof | enter) break ;;
        l | L)
            center_view_run "$1"
            return 0
            ;;
        a | A)
            if ui_modal_confirm "Abort the backup" "Abort the backup going on? What waits in the queue stays" "for later (p on a host starts it again)."; then
                backup_queue_stop
                c_msg="the backup was aborted; what waits in the queue stays"
            fi

            _cw_shown=""
            scr_dirty=1
            break
            ;;
        esac
    done

    if ! center_run_alive "$1"; then
        c_msg="the backup of the queue is over; v shows what it said"
    fi

    ui_invalidate
    center_load
}

# center_extra_add NAME - the p dialog, e: a path more for BACKUP_EXTRA of
# the host (a tar of its own at each backup), set with a deploy as root
# (--set); the gate never changes it. c_take_path is the path; false
# when nothing was changed
center_extra_add() {
    c_take_path=""

    if [ "$access" != root ]; then
        ui_modal "Backup: a path more" "BACKUP_EXTRA of a host is only changed as root; the gate never" \
            "changes it. From a control center that reaches $1 as root: e in" "this dialog, or --set BACKUP_EXTRA=\"...\" $1."
        return 1
    fi

    _cea_s=$(backup_store "$1")
    _cea_now=$(cut -f 1 "$_cea_s/extra/list" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')

    if ! ui_prompt "Paths more for BACKUP_EXTRA of $1, separated by spaces, a tar each; / is the whole system without /proc, /tmp and such (now: ${_cea_now:-none known})" ""; then
        return 1
    fi

    # Each word a path: the new ones, those it has already, the bad ones
    _cea_add=""
    _cea_had=""
    _cea_bad=""
    set -f

    for _cea_p in $answer; do

        case "$_cea_p" in
        /) ;;
        */) _cea_p=${_cea_p%/} ;;
        esac

        case "$_cea_p" in
        /*[!A-Za-z0-9._@+/-]* | [!/]*) _cea_bad="$_cea_bad $_cea_p" ;;
        *)
            case " $_cea_add | $_cea_now " in
            *" $_cea_p "*"|"*) ;;
            *"|"*" $_cea_p "*) _cea_had="$_cea_had $_cea_p" ;;
            *) _cea_add="$_cea_add $_cea_p" ;;
            esac
            ;;
        esac
    done

    set +f
    _cea_add=${_cea_add# }

    if [ -n "$_cea_bad" ]; then
        ui_modal "Backup: paths more" "Nothing added: not a path:$_cea_bad" "A path starts with / and has letters, digits and . _ @ + - / only."
        return 1
    fi

    if [ -z "$_cea_add" ]; then

        if [ -n "$_cea_had" ]; then
            ui_modal "Backup: paths more" "In BACKUP_EXTRA of $1 already:$_cea_had"
        fi

        return 1
    fi

    _cea_new=${_cea_now:+$_cea_now }$_cea_add

    if ! ui_modal_confirm "Backup: paths more" "BACKUP_EXTRA of $1 becomes:" "  $_cea_new" \
        "(added: $_cea_add${_cea_had:+; there already:$_cea_had})" "" \
        "That is one deploy to $1 as root with --set BACKUP_EXTRA=\"...\"" "(the version of this machine with it), then $1 is looked at again."; then
        return 1
    fi

    ui_box_draw "Backup: a path more" "Please wait" "Deploying BACKUP_EXTRA to $1 ..."

    if ! DEPLOY_BATCH=1 "$top/tools/deploy.sh" --set "BACKUP_EXTRA=$_cea_new" "$1" >"$stage/c.extra" 2>&1 </dev/null; then
        ui_pager "Backup: a path more (not set)" "$stage/c.extra"
        return 1
    fi

    c_take_path=${_cea_add%% *}
}

# center_backup_queue OPTION... NAME... - the backup of the hosts into the
# queue; a run takes it in the background, the title of the overview says
# how far it is, v shows it
center_backup_queue() {
    _cbq_n=$(printf '%s\n' "$@" | grep -vc '^--')
    _cbq_now=$(backup_worker_run)

    if "$top/tools/deploy.sh" --backup --queue "$@" >"$stage/c.bq" 2>&1 </dev/null; then

        if [ -n "$_cbq_now" ]; then
            c_msg="backup of $_cbq_n host(s) queued, after the one going on; v shows how far that is"
        else
            c_msg="backup of $_cbq_n host(s) going on in the background; the title says how far, v shows it"
        fi
    else
        ui_pager "Backup" "$stage/c.bq"
    fi

    center_load
}

# center_backups_of NAME - its backups as a menu; Enter on one sends it
# back to the host, into a directory of its own there
center_backups_of() {
    backup_store "$1" >/dev/null
    _cbo_s=$(backup_host_dir "$1")

    if [ -z "$(backup_systems "$_cbo_s")" ]; then
        c_msg="no backup of $1 yet: p fetches one"
        return 0
    fi

    printf '%s\n' "Runs of $1, kept in $_cbo_s" "Enter sends the system of one back to $1, into a directory of its own there" >"$stage/header"
    : >"$stage/items"

    for _cbo_f in $(backup_systems "$_cbo_s"); do
        printf '%s\t%s\t%s  %s\n' "${_cbo_f%%/*}" "$(backup_when "$_cbo_f")" "$(backup_size "$_cbo_s/$_cbo_f")" "$_cbo_f" >>"$stage/items"
    done

    printf '%s\n' "-		" "q	Back	" >>"$stage/items"
    mkdir -p "$stage/pos"
    tui=1
    menu_free=0
    answer=""
    choice=""
    ui_menu "Backups"
    ui_invalidate
    : >"$stage/header"

    case "$choice" in
    q | b | '') return 0 ;;
    esac

    ui_clear
    ui_invalidate

    if ui_modal_confirm "Restore" "Send $choice back to $1?" "It is put in a directory of its own there (/var/tmp/autoupgrade-restore);" \
        "nothing on the host is replaced."; then
        center_shell wait "$top/tools/deploy.sh" "--restore=$choice" "$1"
    fi
}

# center_snap_plan NAME... - before a release upgrade of these hosts:
# whether a snapshot is taken first, a line each for the box that asks:
# green for yes, yellow for no or not known, with why. As the SNAP column
# has it: the setting the host said (snap= of its "#info" line) and who
# would take it (its own datasets, the host it is a guest of, snap= on
# its line). More than eight hosts: the ones without, and how many with
center_snap_plan() {
    _sp_so=" $(hosts_scan lines 2>/dev/null | awk '/ snap=/ { printf "%s ", $1 }' || true)"
    _sp_old=0

    # Through the gate the signed build has to know how to tell the host
    if [ "$access" = gate ] && version_newer 0.9.28 "$c_build"; then
        _sp_old=1
    fi

    center_snap_parts >"$stage/c.snapparts"
    awk -F '\t' -v l=" $* " -v so="$_sp_so" -v tf="$stage/c.tree" -v pf="$stage/c.snapparts" -v old="$_sp_old" \
        -v good="$S_GOOD" -v warn="$S_WARN" -v off="$S_OFF" '
        # One value of an "#info" line
        function val(line, k,    t) {
            t = " " line " "

            if (match(t, " " k "=[^ ]*"))
                return substr(t, RSTART + length(k) + 2, RLENGTH - length(k) - 2)

            return ""
        }

        FILENAME == tf {
            if ($1 == "host" && $7 != "")
                guest[$4] = 1

            next
        }

        FILENAME == pf {
            pn[$1, $2]++
            pt[$1, $2] = pt[$1, $2] "\n" $3
            next
        }

        # What is in it and what is not, under a yes: all of it for a few
        # hosts, else how much. What makes it fail always
        function more(h,    a, c, i, k, kk, t) {
            t = ""
            c = split("bad in out", kk, " ")

            for (k = 1; k <= c; k++) {
                if (!((h, kk[k]) in pn))
                    continue

                if (few || kk[k] == "bad") {
                    pc = split(substr(pt[h, kk[k]], 2), a, "\n")

                    for (i = 1; i <= pc; i++)
                        t = t "\n       " (kk[k] == "bad" ? warn "fails" off "  " : kk[k] == "out" ? "left out  " : "in it     ") a[i]
                } else
                    t = t (t == "" ? ", " : " and ") pn[h, kk[k]] (kk[k] == "in" ? " in it" : " left out")
            }

            return t
        }

        index(l, " " $1 " ") {
            few = (split(l, tmp, " ") <= 3)
            set = val($8, "snap")
            own = val($8, "snapown") + 0
            n++

            if (set == "release" && old)
                no[++m] = warn "no   " off $1 ": the signed build here is from before 0.9.28"
            else if (set == "release" && own > 0)
                yes[++y] = good "yes  " off $1 ", its own datasets" more($1)
            else if (set == "release" && (($1 in guest) || index(so, " " $1 " ")))
                yes[++y] = good "yes  " off $1 ", on the host that holds its disks" more($1)
            else if (set == "release")
                no[++m] = warn "?    " off $1 ": on, but no host is known that holds its disks: asked again first"
            else if (set == "no")
                no[++m] = warn "no   " off $1 ": it is off there (z turns it on)"
            else
                no[++m] = warn "?    " off $1 ": the host has not said (r asks)"
        }

        END {
            if (!n)
                exit

            print "Snapshot first:"

            for (i = 1; i <= m && i <= 8; i++)
                print "  " no[i]

            if (m > 8)
                print "  " warn "and " m - 8 " more without" off

            if (n <= 8)
                for (i = 1; i <= y; i++)
                    print "  " yes[i]
            else if (y)
                print "  " good "yes  " off y " of these hosts"
        }' "$stage/c.tree" "$stage/c.snapparts" "$stage/c.rows"
}

# center_marks_note - two lines for a question about hosts, when the
# marks decide which they are and the row of the cursor is a host that is
# not marked: who presses a key on a row means that row
center_marks_note() {
    if [ -z "$(center_marked)" ] || [ "$(center_field 2)" != host ]; then
        return 0
    fi

    _cmn_k=$(center_field 1)

    case " $c_marks " in
    *" $_cmn_k "*) return 0 ;;
    esac

    printf '%s\n' "${S_WARN}These are the marked hosts, not the row of the cursor ($_cmn_k).$S_OFF" \
        "For that row alone: Esc, c clears the marks, then the key again."
}

# center_act KEY - what the key does to center_hosts: r refresh, d deploy,
# u deploy and run, b the same with reboot-if-needed, t test notification
center_act() {
    # The hosts under the cursor or marked, or the ones a key chose
    # itself (D: every host with an older version)
    _ca_m1=""
    _ca_m2=""

    if [ -n "${c_act_hosts:-}" ]; then
        # shellcheck disable=SC2086
        set -- $c_act_hosts
    else
        # shellcheck disable=SC2046
        set -- $(center_hosts)
        _ca_m=$(center_marks_note 2>/dev/null) || _ca_m=""
        _ca_m1=$(printf '%s\n' "$_ca_m" | sed -n 1p)
        _ca_m2=$(printf '%s\n' "$_ca_m" | sed -n 2p)
    fi

    if [ $# = 0 ]; then
        c_msg="no host there: move to a host, or mark some with Space"
        return 0
    fi

    _ca_title=Deploy
    _ca_what="Deploy $(cat "$top/VERSION" 2>/dev/null) to"
    _ca_opt=""

    # What changes a host while a backup goes on or waits
    case "$c_act" in
    d | u | b | U | B)
        center_backup_guard "$@" || return 0
        ;;
    esac

    case "$c_act" in
    r)
        center_refresh "$@"
        return 0
        ;;
    p)
        center_backup ask "$@"
        return 0
        ;;
    t)
        if ui_modal_confirm "Test notification" "Send a test notification from $# host(s)?" "$*"; then
            center_notify "$@"
        fi

        return 0
        ;;
    u)
        _ca_title="Deploy and run"
        _ca_what="Deploy and run autoupgrade now on"
        _ca_opt=--run
        ;;
    b)
        _ca_title="Deploy, run, reboot"
        _ca_what="Deploy, run autoupgrade now and reboot when needed on"
        _ca_opt=--run=reboot-if-needed
        ;;
    U)
        _ca_title="Release upgrade"
        _ca_what="One release further (then a run; reboots as REBOOT says) on"
        _ca_opt=--run=release-upgrade
        ;;
    B)
        _ca_title="Release upgrade, reboot"
        _ca_what="One release further, then a run, rebooting when needed, on"
        _ca_opt=--run=release-upgrade,reboot-if-needed
        ;;
    esac


    # A host under another one in the same run goes first (deploy.sh does
    # it in waves), a dom0 only when its guests are done
    _ca_note=""

    case "$c_act" in
    U | B) _ca_note="A host with upgrades or a reboot pending refuses: u or b first." ;;
    esac

    # OpenWrt routers: what the key does with them, as it is not the same
    _ca_rnote=""
    _ca_rn=$(routers_among "$@" | tr '\n' ' ' | sed 's/ $//')

    if [ -n "$_ca_rn" ]; then

        case "$c_act" in
        d) _ca_rnote="Routers ($(ui_cut "$_ca_rn" 30)): nothing is installed on them (w: the WireGuard watchdog)." ;;
        u | U) _ca_rnote="Routers ($(ui_cut "$_ca_rn" 30)): backup, new image tried out, NOT flashed." ;;
        b | B) _ca_rnote="Routers ($(ui_cut "$_ca_rn" 30)): backup, new image, FLASHED: gone for minutes. Last, one by one." ;;
        esac
    fi

    _ca_hosts=$*
    center_preflight || return 0
    # shellcheck disable=SC2086
    set -- $_ca_hosts

    # The gate along with it, where this machine has root on the hosts:
    # ticked when one of these hosts does not have it yet and this
    # machine has what it takes, g changes it
    _ca_gate=""
    _ca_lack=""

    if [ "$access" = root ]; then
        _ca_gate=0
        _ca_lack=$(center_gate_lacking "$@" | sed 's/ $//')

        if [ -n "$_ca_lack" ] && (gate_setup_env) >/dev/null 2>&1; then
            _ca_gate=1
        fi
    fi

    # Only routers: a run leaves out the gate, a deploy sets up the user
    # that can look at them, when that is ticked
    _ca_only=0

    if [ -n "$_ca_rn" ] && [ "$(printf '%s\n' "$_ca_rn" | wc -w | tr -d ' ')" = $# ]; then
        _ca_only=1

        if [ "$c_act" != d ]; then
            _ca_gate=""
        fi

        # What is said of other hosts (pending upgrades, REBOOT) is
        # nothing to them
        _ca_note=""

        case "$c_act" in
        u) _ca_what="The newest release of its series tried out on" ;;
        b) _ca_what="The newest release of its series flashed on" ;;
        U) _ca_what="The next release series tried out on" ;;
        B) _ca_what="The next release series flashed on" ;;
        esac
    fi

    _ca_n=$#
    : >"$stage/c.plan"

    # A release upgrade: whether a snapshot is taken first, host by host.
    # A router has none, its backup is what there is
    case "$c_act" in
    U | B)
        # shellcheck disable=SC2046
        center_snap_plan $(printf '%s\n' "$@" | awk -v l=" $_ca_rn " '!index(l, " " $1 " ")') >"$stage/c.plan"
        ;;
    esac

    while :; do
        set -- "$_ca_what $_ca_n host(s)?" "$_ca_hosts" ${_ca_m1:+"$_ca_m1"} ${_ca_m2:+"$_ca_m2"} ${_ca_note:+"$_ca_note"} ${_ca_rnote:+"$_ca_rnote"} ${c_act_note:+"$c_act_note"} ${c_act_note2:+"$c_act_note2"}
        _ca_foot="y to confirm, n or Esc to cancel"

        if [ -s "$stage/c.plan" ]; then
            set -- "$@" ""

            while IFS= read -r _ca_l; do
                set -- "$@" "$_ca_l"
            done <"$stage/c.plan"
        fi

        if [ -n "$_ca_gate" ]; then
            _ca_box="[ ]"

            if [ "$_ca_gate" = 1 ]; then
                _ca_box="[x]"
            fi

            if [ -n "$_ca_lack" ]; then
                _ca_has="missing or to renew on: $(ui_cut "$_ca_lack" 30)"
            else
                _ca_has="there and as it should be on all of these"
            fi

            if [ "$_ca_only" = 1 ]; then
                _ca_has="on a router its keys look at it and take its backup"
            fi

            set -- "$@" "" "$_ca_box Set up the gate on the host: the restricted" \
                "    user and its keys, for a control center" "    ($_ca_has)"
            _ca_foot="y to confirm, g the gate on or off, n or Esc to cancel"
        fi

        ui_term_raw
        ui_measure
        ui_box_draw "$_ca_title" "$_ca_foot" "$@"

        case "$(tui_key)" in
        y | Y) break ;;
        n | N | q | esc | eof) return 0 ;;
        g | G | ' ')
            case "$_ca_gate" in
            0) _ca_gate=1 ;;
            1) _ca_gate=0 ;;
            esac
            ;;
        esac
    done

    # What this machine lacks for the gate is gone through first
    if [ "$_ca_gate" = 1 ]; then
        center_gate_ready || return 0
        _ca_opt="$_ca_opt --gate"
    fi

    : >"$stage/c.reboots"
    # shellcheck disable=SC2086
    center_bg "$top/tools/deploy.sh" $_ca_opt $_ca_hosts
}

# center_preflight - what would stop a deploy right at its start, said in
# a box with what to do, before it is started. A setting of this program
# found in the common settings is moved to deploy.conf on a yes. False
# when the deploy cannot start
center_preflight() {
    _cpf_ours=$(defaults_misplaced)

    if [ -n "$_cpf_ours" ]; then
        if ! ui_modal_confirm "Common settings" "${_cpf_ours}in" "  $(defaults_file)" \
            "is no setting of a host but of this program, and" \
            "every deploy stops at it. Its place is" "  $deploy_conf" "" "Move it there now?"; then
            c_msg="not started: ${_cpf_ours}is in the common settings (S opens them)"
            return 1
        fi

        c_msg=$(defaults_move_misplaced | tail -n 1)
    fi

    if ! _cpf_err=$( (defaults_check) 2>&1); then
        {
            printf '%s\n' "${S_WARN}A deploy would stop at once:$S_OFF"
            printf '%s\n' "$_cpf_err" | sed 's/^deploy.sh: //' | fold -s -w 58 | sed 's/ *$//'
            printf '%s\n' "" "S, Common settings, opens the file."
        } >"$stage/c.pftext"

        set --

        while IFS= read -r _cpf_l; do
            set -- "$@" "$_cpf_l"
        done <"$stage/c.pftext"

        ui_modal "Common settings" "$@"
        return 1
    fi

    return 0
}

# gate_keys - the keys a deploy with --gate lets in, a line each:
# own|file, the addresses (- for any), type, key, name. This machine's
# own (GATE_PUBKEY, or the .pub of GATE_KEY) first, then gate_clients
gate_keys() {
    _gk_own=$(deploy_conf_str GATE_PUBKEY)

    if [ -z "$_gk_own" ] && [ -f "$(gate_key).pub" ]; then
        _gk_own=$(head -n 1 "$(gate_key).pub")
    fi

    {
        if [ -n "$_gk_own" ]; then
            printf 'own %s %s\n' "$(deploy_conf_str GATE_FROM | grep . || echo -)" "$_gk_own"
        fi

        gate_clients_more | sed 's/^/file /'
    } | awk '
        $2 ~ /^(ssh|ecdsa|sk)-/ { $0 = $1 " - " substr($0, length($1) + 2) }
        NF >= 4 { print $1 "\t" $2 "\t" $3 "\t" $4 "\t" (NF > 4 ? $5 : "") }'
}

# gate_key_line_ok LINE - true when LINE is one public ssh key: its type,
# the key, perhaps a name of letters, digits and ._@:+-
gate_key_line_ok() {
    printf '%s\n' "$1" | awk '
        NR > 1 || NF < 2 || NF > 3 { bad = 1 }
        $1 !~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)$/ { bad = 1 }
        $2 !~ /^[A-Za-z0-9+\/]+=*$/ || length($2) < 60 { bad = 1 }
        NF == 3 && $3 !~ /^[A-Za-z0-9._@:+-]+$/ { bad = 1 }
        END { exit (bad || NR != 1) }'
}

# gate_keys_add LINE [NAME] - one more key in gate_clients (NAME when the
# key has none); says what was done
gate_keys_add() {
    _gka=$(printf '%s' "$1" | tr -s ' \t\r\n' ' ' | sed 's/^ //; s/ $//')

    # A key without a name gets one: NAME, or what is asked for
    case "$_gka" in
    *" "*" "*) ;;
    *)
        if [ -n "${2:-}" ]; then
            _gka="$_gka $2"
        fi
        ;;
    esac

    gate_key_line_ok "$_gka" || fail "not one public ssh key: its type, the key and perhaps a name (ssh-ed25519 AAAA... web@vm); a name has letters, digits and ._@:+- only"
    _gka_key=$(printf '%s\n' "$_gka" | awk '{ print $2 }')

    if gate_keys | awk -F '\t' -v k="$_gka_key" '$4 == k { f = 1 } END { exit !f }'; then
        fail "that key is among the keys of the gate already"
    fi

    _gka_file=$(gate_clients_file)
    mkdir -p "${_gka_file%/*}"

    if [ ! -f "$_gka_file" ]; then
        printf '%s\n' "# Keys a deploy with --gate lets in as the restricted user, next to this" \
            "# machine's own: a line each, a public key. Addresses before it let it in" \
            "# from those only" >"$_gka_file"
    fi

    printf '%s\n' "$_gka" >>"$_gka_file"
    chmod 644 "$_gka_file" 2>/dev/null || true
    echo "added to $_gka_file: $(printf '%s\n' "$_gka" | awk '{ print ($3 != "" ? $3 : $1) }')"
}

# gate_keys_remove NAME - the keys of that name (or that key) out of
# gate_clients; says what was done
gate_keys_remove() {
    _gkr_file=$(gate_clients_file)
    [ -f "$_gkr_file" ] || fail "no $_gkr_file: no key of the gate is kept there"
    awk -v n="$1" '
        /^[ \t]*(#|$)/ { print; next }
        {
            k = ($1 ~ /^(ssh|ecdsa|sk)-/) ? 2 : 3
            if ($k == n || $(k + 1) == n) { gone++; next }
            print
        }
        END { exit (gone == 0) }' "$_gkr_file" >"$stage/gate_clients.new" ||
        fail "no key named $1 in $_gkr_file (--gate-keys lists them; this machine's own is not kept there)"
    cat "$stage/gate_clients.new" >"$_gkr_file"
    echo "removed from $_gkr_file: $1"
}

# gate_keys_take KEY WHOSE - a control center's key among the keys of
# the gate (gate_clients), next to this machine's own, unless it is
# there already; says which
gate_keys_take() {
    _gkt_key=$(printf '%s\n' "$1" | awk '{ print $2 }')

    if gate_keys | awk -F '\t' -v k="$_gkt_key" '$4 == k { f = 1 } END { exit !f }'; then
        echo "$2: its key is among the keys of the gate already"
    elif _gkt_out=$( (gate_keys_add "$1") 2>&1); then
        echo "$2: its key is one of the keys of the gate now ($(gate_clients_file)); a deploy with the gate puts it on the hosts (S, Keys of the gate, in --center)"
    else
        echo "$2: its key was not taken: $(printf '%s\n' "$_gkt_out" | tail -n 1 | sed 's/^deploy.sh: //')"
    fi
}

# gate_keys_show - the keys of the gate, for a terminal
gate_keys_show() {
    _gks_user=$(gate_user_default)
    gate_keys >"$stage/gate.keys"

    if [ ! -s "$stage/gate.keys" ]; then
        echo "No key for the gate yet: $me --gate-setup makes this machine's, $me --gate-key-add adds another."
        return 0
    fi

    echo "A deploy with --gate lets these keys in as $_gks_user (each runs the gate only):"

    while IFS='	' read -r _gks_w _gks_from _gks_type _gks_key _gks_name; do
        _gks_whose="$(gate_clients_file)"

        if [ "$_gks_w" = own ]; then
            _gks_whose="this machine's own"
        fi

        printf '  %-28s %s %s...%s, %s\n' "${_gks_name:--}" "$_gks_type" "$(printf '%s' "$_gks_key" | cut -c 1-12)" \
            "$([ "$_gks_from" = - ] || printf ', from %s only' "$_gks_from")" "$_gks_whose"
    done <"$stage/gate.keys"
}

# gate_hosts_with - the hosts that have the gate as the status cache knows
# it (gate=USER in their info), a name a line
gate_hosts_with() {
    if [ -f "$(status_file)" ]; then
        awk -F '\t' '(" " $7 " ") ~ / gate=[a-z_][a-z0-9_-]* / { print $1 }' "$(status_file)"
    fi
}

# gate_test_host NAME DIR - the restricted way in to one host, tried: the
# key and the user half of the gate (caps), then the root half (info)
# shellcheck disable=SC2317,SC2329
gate_test_host() {
    _gt_dir=$2
    host_resolve "$1"
    phase_set "$_gt_dir" connecting
    _gt_as=$(label_dest "$h_dest")
    _gt_ok=0

    # shellcheck disable=SC2086
    if host_connect 2>"$_gt_dir/err" && limited $ssh_cmd $h_opts "$h_target" caps >"$_gt_dir/caps" 2>>"$_gt_dir/err" &&
        grep -q '^gate=1 ' "$_gt_dir/caps"; then
        _gt_ok=1
    fi

    if [ "$_gt_ok" = 0 ]; then
        tunnel_report 2>>"$_gt_dir/err"
        _gt_why=$(tr -d '\r' <"$_gt_dir/err" 2>/dev/null | sed 's/^ *//' | grep -v '^$\|^deploy.sh:\|^tunnel via ' | tail -n 1)

        case "$_gt_why" in
        *"autoupgrade-gate: Permission denied"* | *"autoupgrade-gate: not found"* | *"autoupgrade-gate: No such file"*)
            _gt_why="${_gt_why%.}: the key is let in, but ${_gt_as%@*} cannot start the gate there; a deploy of this version puts that right (d)"
            ;;
        *"Permission denied"*)
            _gt_why="${_gt_why%.}: the key $(gate_key) is not let in as ${_gt_as%@*} there: no gate on it yet (A, or the box of d), or the keys changed and were not deployed since"
            ;;
        '')
            _gt_why=$(head -n 1 "$_gt_dir/caps" 2>/dev/null)
            _gt_why=${_gt_why:-no answer}
            ;;
        *) _gt_why=$(ssh_why "$_gt_why") ;;
        esac

        echo "==> $h_name ($_gt_as): ${o_red}the gate does not answer${o_off} ($_gt_why)"
        phase_set "$_gt_dir" "no gate"
        gate_tested "$1" fail
        tunnel_close "$h_name"
        return 0
    fi

    # shellcheck disable=SC2086
    if limited $ssh_cmd $h_opts "$h_target" info >"$_gt_dir/reply" 2>"$_gt_dir/err" && grep -q '^#installed \|^#router ' "$_gt_dir/reply"; then
        echo "==> $h_name ($_gt_as): ${o_green}the gate works${o_off}: the key, the user half and the root half answer ($(head -n 1 "$_gt_dir/caps"))"
        phase_set "$_gt_dir" "done"
        gate_tested "$1" ok
    else
        _gt_why=$(cat "$_gt_dir/reply" "$_gt_dir/err" 2>/dev/null | tr -d '\r' | grep -v '^$' | tail -n 1)
        echo "==> $h_name ($_gt_as): ${o_red}the key and the user half answer, the root half does not${o_off} (${_gt_why:-no answer}; the doas or sudo rule of the gate there?)"
        phase_set "$_gt_dir" "no root half"
        gate_tested "$1" fail
    fi

    tunnel_close "$h_name"
}

# gate_tests_file - the results of the gate tests: a line each, the host,
# when, ok or fail; the last line of a host counts (the GATE column of
# the overview)
gate_tests_file() {
    printf '%s' "$state_dir/gate-tests"
}

# gate_tested NAME ok|fail - the result of a gate test kept
# shellcheck disable=SC2317,SC2329
gate_tested() {
    mkdir -p "$state_dir"
    printf '%s\t%s\t%s\n' "$1" "$(date +%s)" "$2" >>"$(gate_tests_file)"
}

# gate_test_run NAME... - the gate of every host tried, in parallel
gate_test_run() {
    [ -f "$(gate_key)" ] || fail "no key for the gate here ($(gate_key)): $me --gate-setup makes it"
    job_limit=${job_timeout:-30}
    ssh_extra=$ssh_batch
    echo "Trying the restricted way in to $# host(s) with $(gate_key), $jobs at a time ..."
    jobs_run "$stage/gatetest" gate_test_host "$@"
    echo

    # The last result of each host is enough
    if [ -f "$(gate_tests_file)" ]; then
        awk -F '\t' '{ last[$1] = $0 } END { for (h in last) print last[h] }' "$(gate_tests_file)" >"$stage/gate-tests.new" &&
            cat "$stage/gate-tests.new" >"$(gate_tests_file)"
    fi

    job_limit=0
    ssh_extra=$ssh_interactive
    _gtr_bad=$(grep -L '^done$' "$stage"/gatetest/*/phase 2>/dev/null | wc -l | tr -d ' ')

    if [ "$_gtr_bad" = 0 ]; then
        echo "The gate works on all $# host(s)."
        return 0
    fi

    echo "The gate does not work on $_gtr_bad of $# host(s), see above."
    return 1
}

# center_gate_test - T: the gate of the marked hosts (or the row's), tried
center_gate_test() {
    # shellcheck disable=SC2046
    set -- $(center_hosts)

    if [ $# = 0 ]; then
        c_msg="no host there: move to a host, or mark some with Space"
        return 0
    fi

    center_shell wait "$top/tools/deploy.sh" --gate-test "$@"
}

# center_gate_keys - the keys the gate lets in: added, removed, put on the
# hosts that have the gate
center_gate_keys() {
    _cgk_changed=0

    while :; do
        gate_keys >"$stage/gate.keys"
        printf '%s\n' "Keys a deploy with --gate lets in as $(gate_user_default); each runs the gate only" >"$stage/header"
        : >"$stage/items"
        _cgk_i=0

        while IFS='	' read -r _cgk_w _cgk_from _cgk_type _cgk_key _cgk_name; do
            _cgk_i=$((_cgk_i + 1))
            _cgk_whose="gate_clients"

            if [ "$_cgk_w" = own ]; then
                _cgk_whose="this machine's own"
            fi

            printf '@%s\t%s\t%s %s..., %s%s\n' "$_cgk_i" "${_cgk_name:--}" "$_cgk_type" "$(printf '%s' "$_cgk_key" | cut -c 1-12)" \
                "$_cgk_whose" "$([ "$_cgk_from" = - ] || printf ', from %s only' "$_cgk_from")" >>"$stage/items"
        done <"$stage/gate.keys"

        _cgk_with=$(gate_hosts_with | wc -l | tr -d ' ')
        printf '%s\n' "-		" "add	Add a key	paste a public key (the web UI's, say)" \
            "push	Put them on the hosts	$_cgk_with host(s) have the gate as the cache knows (R asks again)" \
            "-		" "q	Back	" >>"$stage/items"
        mkdir -p "$stage/pos"
        tui=1
        menu_free=0
        answer=""
        choice=""
        ui_menu "Keys of the gate"
        ui_invalidate
        : >"$stage/header"

        case "$choice" in
        @*)
            _cgk_l=$(sed -n "${choice#@}p" "$stage/gate.keys")
            _cgk_name=$(printf '%s\n' "$_cgk_l" | cut -f 5)

            if [ "$(printf '%s\n' "$_cgk_l" | cut -f 1)" = own ]; then
                ui_modal "This machine's key" "This machine's own key for the gate:" "  $(gate_key).pub" "" \
                    "It is let in as long as it is there (or GATE_PUBKEY" "in $deploy_conf names another one)."
            elif [ -z "$_cgk_name" ]; then
                ui_modal "A key without a name" "Remove it from $(gate_clients_file)" "with an editor (S, Program settings file is next to it)."
            elif ui_modal_confirm "Remove a key" "Remove $_cgk_name from the keys of the gate?" "" \
                "The hosts keep letting it in until a deploy with" "the gate is done again (Put them on the hosts)."; then
                c_msg=$(gate_keys_remove "$_cgk_name" 2>&1 | tail -n 1 | sed 's/^deploy.sh: //')
                _cgk_changed=1
            fi
            ;;
        add)
            ui_prompt "Public key (ssh-ed25519 AAAA... name)" "" || continue
            _cgk_new=$answer
            _cgk_nm=""

            case "$(printf '%s' "$_cgk_new" | awk '{ print NF }')" in
            2)
                ui_prompt "A name for it, shown in lists (web, say)" "web" || continue
                _cgk_nm=$answer
                ;;
            esac

            if _cgk_out=$( (gate_keys_add "$_cgk_new" "$_cgk_nm") 2>&1); then
                _cgk_changed=1
                c_msg=$_cgk_out
            else
                ui_modal "Not added" "$(printf '%s\n' "$_cgk_out" | tail -n 1 | sed 's/^deploy.sh: //' | cut -c 1-70)"
            fi
            ;;
        push)
            center_gate_push && _cgk_changed=0
            ;;
        *)
            # Changed and not put on the hosts yet: asked once
            if [ "$_cgk_changed" = 1 ] && [ -n "$(gate_hosts_with)" ] &&
                ui_modal_confirm "Keys of the gate" "The keys changed. Put them on the hosts with the gate now?"; then
                center_gate_push
            fi

            return 0
            ;;
        esac
    done
}

# center_gate_push - a deploy with --gate to the hosts that have the gate
# as the cache knows (g: also to those without it), so they let in the
# keys of now; true when it was started
center_gate_push() {
    _cgp_with=$(gate_hosts_with | tr '\n' ' ' | sed 's/ $//')
    _cgp_without=$(all_targets | grep -vxF -f "$(printf '%s\n' "$_cgp_with" | tr ' ' '\n' | grep . >"$stage/gate.with"; echo "$stage/gate.with")" | tr '\n' ' ' | sed 's/ $//')
    _cgp_also=0

    if [ -z "$_cgp_with" ] && [ -z "$_cgp_without" ]; then
        c_msg="no hosts"
        return 1
    fi

    while :; do
        set -- "Deploy and put the keys of the gate on these host(s):"

        if [ -n "$_cgp_with" ]; then
            set -- "$@" "  $(ui_cut "$_cgp_with" 58)"
        else
            set -- "$@" "  none has the gate as the cache knows (R asks again)"
        fi

        _cgp_foot="y to confirm, n or Esc to cancel"

        if [ -n "$_cgp_without" ]; then
            _cgp_box="[ ]"

            if [ "$_cgp_also" = 1 ]; then
                _cgp_box="[x]"
            fi

            set -- "$@" "" "$_cgp_box Also set the gate up on those without it:" "    $(ui_cut "$_cgp_without" 54)"
            _cgp_foot="y to confirm, g also those without it, n or Esc to cancel"
        fi

        set -- "$@" "" "It is a deploy of $(cat "$top/VERSION" 2>/dev/null) as root (without the check)."
        ui_term_raw
        ui_measure
        ui_box_draw "Keys of the gate" "$_cgp_foot" "$@"

        case "$(tui_key)" in
        y | Y) break ;;
        n | N | q | esc | eof) return 1 ;;
        g | G | ' ')
            if [ -n "$_cgp_without" ]; then
                _cgp_also=$((1 - _cgp_also))
            fi
            ;;
        esac
    done

    _cgp_to=$_cgp_with

    if [ "$_cgp_also" = 1 ]; then
        _cgp_to="$_cgp_with $_cgp_without"
    fi

    # shellcheck disable=SC2086
    set -- $_cgp_to

    if [ $# = 0 ]; then
        c_msg="no host chosen"
        return 1
    fi

    center_gate_ready || return 1
    center_preflight || return 1
    : >"$stage/c.reboots"
    center_bg "$top/tools/deploy.sh" --gate --no-check "$@"
    return 0
}

# center_access_toggle - the way to the hosts for this session: root or
# through the gate (deploy.conf stays as it is)
center_access_toggle() {
    if [ "$access" = gate ]; then
        _cat_to=root
    else
        _cat_to=gate
        [ -f "$(gate_key)" ] || {
            ui_modal "The gate" "No key for the gate here ($(gate_key))." "--gate-setup makes it (A goes through it)."
            return 0
        }
    fi

    if ui_modal_confirm "Reaching the hosts" "Reach the hosts $([ "$_cat_to" = gate ] && echo "through the gate, as $(gate_user_default) with $(gate_key)" || echo "as root, as the hosts file says") for the rest of this session?" "" \
        "What the gate cannot do yet (logs, backups, configure," "a shell) says so. ACCESS in deploy.conf stays $(deploy_conf_str ACCESS | grep . || echo root)."; then
        access=$_cat_to
        access_own=$_cat_to
        access_opt=$_cat_to
        DEPLOY_ACCESS=$_cat_to
        export DEPLOY_ACCESS
        c_msg="the hosts are reached $([ "$access" = gate ] && echo "through the gate" || echo "as root") now; r asks them that way"
    fi
}

# center_gate_lacking NAME... - those of the hosts that do not have the
# gate, as the cache has it; with spaces
center_gate_lacking() {
    gate_opens_all >"$stage/c.opens"

    for _cgl_h in "$@"; do

        # A router gets its restricted user only when that is asked for
        if host_is_router "$_cgl_h"; then
            continue
        fi

        # No gate there, or a jump host whose gate does not forward to
        # what the hosts file has behind it now
        if ! awk -F '\t' -v n="$_cgl_h" '
            FILENAME == ARGV[1] { want[$1] = $2; next }
            $1 == n && (" " $8 " ") ~ / gate=[a-z_][a-z0-9_-]* / {
                has = "-"
                c = split($8, w, " ")

                for (i = 1; i <= c; i++)
                    if (w[i] ~ /^gopen=/)
                        has = substr(w[i], 7)

                if ((n in want) ? has == want[n] : 1)
                    f = 1
            }
            END { exit !f }' "$stage/c.opens" "$stage/c.rows"; then
            printf '%s ' "$_cgl_h"
        fi
    done
}

# gate_opens_all - every jump host of the hosts file with what its gate
# has to forward to, as gate_opens says it: "NAME LIST", a tab between
gate_opens_all() {
    hosts_own | awk '
        function addr(s) {
            sub(/^.*@/, "", s)
            return s
        }
        # One route: each jump host of it and what that one forwards to
        function route(via, dest, port,   c, h, i, a, t) {
            c = split(via, h, ",")

            for (i = 1; i <= c; i++) {
                a = addr(h[i])
                sub(/:[0-9]+$/, "", a)

                if (i < c) {
                    t = addr(h[i + 1])

                    if (t !~ /:[0-9]+$/)
                        t = t ":22"
                } else
                    t = dest ":" port

                pair_at[++pairs] = a
                pair_to[pairs] = t
            }
        }
        {
            name[NR] = $1
            first[NR] = addr($2)
            second[NR] = ""
            port = 22
            via = ""
            alt = ""
            altvia = ""

            # Every other route: an alt= after one that has its address
            # starts the next
            g = 0
            galt[0] = ""
            gvia[0] = ""

            for (k = 3; k <= NF; k++) {
                if ($k ~ /^port=/)
                    port = substr($k, 6)
                else if ($k ~ /^via=/)
                    via = substr($k, 5)
                else if ($k ~ /^alt=/) {
                    if (galt[g] != "") {
                        g++
                        gvia[g] = ""
                    }
                    galt[g] = addr(substr($k, 5))
                } else if ($k ~ /^alt-via=/)
                    gvia[g] = substr($k, 9)
            }

            for (x = 0; x <= g; x++)
                if (galt[x] != "")
                    second[NR] = second[NR] " " galt[x] " "

            if (via != "")
                route(via, addr($2), port)

            for (x = 0; x <= g; x++)
                if (gvia[x] != "")
                    route(gvia[x], (galt[x] != "" ? galt[x] : addr($2)), port)
        }
        END {
            for (r = 1; r <= NR; r++) {
                out = ""
                split("", seen)

                for (p = 1; p <= pairs; p++) {
                    if (pair_at[p] != first[r] && index(second[r], " " pair_at[p] " ") == 0)
                        continue

                    if (!(pair_to[p] in seen)) {
                        seen[pair_to[p]] = 1
                        out = out (out == "" ? "" : ",") pair_to[p]
                    }
                }

                if (out != "")
                    print name[r] "\t" out
            }
        }'
}

# center_gate_ready - true when this machine has what a deploy with --gate
# needs; the keys that get in are in _cg_keys then. What it lacks is said,
# and on a yes gone through step by step on the plain terminal
# (--gate-setup), where keys are made when wanted
center_gate_ready() {
    _cg_ok=1
    _cg_keys=$( (gate_setup_env && printf '%s\n' "$gate_note") 2>&1) || _cg_ok=0

    if [ "$_cg_ok" = 1 ]; then
        return 0
    fi

    {
        printf '%s\n' "${S_WARN}Not possible yet:$S_OFF"
        printf '%s\n' "$_cg_keys" | sed 's/^deploy.sh: //' | fold -s -w 58 | sed 's/ *$//'

        if [ "$access" = root ]; then
            printf '%s\n' "" "Go through what is missing now, step by step on the" \
                "plain terminal? A key is made only when you say yes" \
                "there. (docs/gate.md, Setting it up, has it all.)"
        fi
    } >"$stage/c.gatetext"

    set --

    while IFS= read -r _cg_l; do
        set -- "$@" "$_cg_l"
    done <"$stage/c.gatetext"

    if [ "$access" != root ]; then
        ui_modal "The gate" "$@"
        return 1
    fi

    ui_modal_confirm "The gate" "$@" || return 1
    center_shell wait "$top/tools/deploy.sh" --gate-setup
    _cg_ok=1
    _cg_keys=$( (gate_setup_env && printf '%s\n' "$gate_note") 2>&1) || _cg_ok=0

    if [ "$_cg_ok" = 0 ]; then
        c_msg="the gate: $(printf '%s\n' "$_cg_keys" | tail -n 1 | sed 's/^deploy.sh: //; s/^--gate: //')"
        return 1
    fi

    return 0
}

# center_gate - A: a deploy that also sets up the gate (--gate) on the
# marked hosts, or the row's. The keys that get in are named first; what
# this machine lacks for it is gone through before (center_gate_ready)
center_gate() {
    # shellcheck disable=SC2046
    set -- $(center_hosts)

    if [ $# = 0 ]; then
        c_msg="no host there: move to a host, or mark some with Space"
        return 0
    fi

    _cg_hosts=$*
    _cg_n=$#

    for _cg_h in "$@"; do

        if center_theirs "the set-up of the gate (a first deploy as root)" "$_cg_h"; then
            return 0
        fi
    done

    center_gate_ready || return 0
    center_preflight || return 0

    {
        printf '%s\n' "Deploy $(cat "$top/VERSION" 2>/dev/null) and set up the gate on $_cg_n host(s)?"
        printf '%s\n' "$_cg_hosts" | fold -s -w 56 | sed 's/^/  /; s/ *$//'
        printf '%s\n' "" "It makes the restricted user, one doas or sudo rule," \
            "and installs the key builds must be signed with." \
            "These keys get in:"
        printf '%s\n' "$_cg_keys" | fold -s -w 56 | sed 's/^/  /; s/ *$//'
        printf '%s\n' "" "The run ends with a text per host for the control" \
            "center (--activate there); v shows the run again."
    } >"$stage/c.gatetext"

    set --

    while IFS= read -r _cg_l; do
        set -- "$@" "$_cg_l"
    done <"$stage/c.gatetext"

    if ui_modal_confirm "Deploy, set up the gate" "$@"; then
        : >"$stage/c.reboots"
        # shellcheck disable=SC2086
        center_bg "$top/tools/deploy.sh" --gate $_cg_hosts
    fi
}

# center_snapshot - z: the snapshot before a release upgrade (SNAPSHOT of
# the settings) on or off on the marked hosts, or the row's: off when all
# of them have it on, else on. A deploy that changes that one setting
center_snapshot() {
    # shellcheck disable=SC2046
    set -- $(center_hosts)

    if [ $# = 0 ]; then
        c_msg="no host there: move to a host, or mark some with Space"
        return 0
    fi

    _cz_hosts=$*
    _cz_n=$#
    _cz_on=$(awk -F '\t' -v l=" $_cz_hosts " 'index(l, " " $1 " ") && (" " $8 " ") ~ / snap=release / { c++ } END { print c + 0 }' "$stage/c.rows")
    center_preflight || return 0

    {
        if [ "$_cz_on" = "$_cz_n" ]; then
            _cz_to=no
            printf '%s\n' "Turn the snapshot before a release upgrade off on $_cz_n host(s)?"
        else
            _cz_to=release
            printf '%s\n' "Turn the snapshot before a release upgrade on on $_cz_n host(s)?"
        fi

        printf '%s\n' "$_cz_hosts" | fold -s -w 56 | sed 's/^/  /; s/ *$//'
        printf '%s\n' "" "A deploy that sets SNAPSHOT=$_cz_to in their settings."

        if [ "$_cz_to" = release ]; then
            printf '%s\n' "A guest is snapshotted on the host that holds its" \
                "disks, when U or B starts its release upgrade here." \
                "A host whose / is on ZFS takes it itself; other" \
                "datasets go into SNAPSHOT_DATASETS (e, Configure)." \
                "The SNAP column says on in green when it is known" \
                "who takes the snapshot."
        fi
    } >"$stage/c.snaptext"

    _cz_to=release

    if [ "$_cz_on" = "$_cz_n" ]; then
        _cz_to=no
    fi

    set --

    while IFS= read -r _cz_l; do
        set -- "$@" "$_cz_l"
    done <"$stage/c.snaptext"

    if ui_modal_confirm "Snapshot before a release upgrade" "$@"; then
        : >"$stage/c.reboots"
        # shellcheck disable=SC2086
        center_bg "$top/tools/deploy.sh" --set "SNAPSHOT=$_cz_to" $_cz_hosts
    fi
}

# center_wg_watch - w: the WireGuard watchdog (WG_WATCH of the settings)
# on or off on the marked hosts, or the row's: off when all of them have
# it, else on. A deploy that changes that one setting
center_wg_watch() {
    # shellcheck disable=SC2046
    set -- $(center_hosts)

    if [ $# = 0 ]; then
        c_msg="no host there: move to a host, or mark some with Space"
        return 0
    fi

    _cg_hosts=$*
    _cg_n=$#
    _cg_on=$(awk -F '\t' -v l=" $_cg_hosts " 'index(l, " " $1 " ") && (" " $8 " ") ~ / wgw=on/ { c++ } END { print c + 0 }' "$stage/c.rows")
    center_preflight || return 0
    _cg_to=yes
    _cg_ask="Install the WireGuard watchdog on $_cg_n host(s)?"

    if [ "$_cg_on" = "$_cg_n" ]; then
        _cg_to=no
        _cg_ask="Take the WireGuard watchdog away from $_cg_n host(s)?"
    fi

    {
        printf '%s\n' "$_cg_ask"
        printf '%s\n' "$_cg_hosts" | fold -s -w 56 | sed 's/^/  /; s/ *$//'
        printf '%s\n' "" "A deploy that sets WG_WATCH=$_cg_to in their settings."

        if [ "$_cg_to" = yes ]; then
            printf '%s\n' "It looks at the WireGuard tunnels every minute. One" \
                "that is stuck (no handshake while something is sent)" \
                "gets a new source port, then a restart; a quiet one" \
                "is left alone. e, Configure, has its settings" \
                "(WG_WATCH_...). The notes and i show what it did."
        fi

        # shellcheck disable=SC2086
        if [ "$_cg_to" = yes ] && [ -n "$(routers_among $_cg_hosts)" ]; then
            printf '%s\n' "" "On a router: two files and a line in its crontab," \
                "kept over an upgrade. The output lists them."
        fi
    } >"$stage/c.wgtext"

    set --

    while IFS= read -r _cg_l; do
        set -- "$@" "$_cg_l"
    done <"$stage/c.wgtext"

    if ui_modal_confirm "WireGuard watchdog" "$@"; then
        : >"$stage/c.reboots"
        # shellcheck disable=SC2086
        center_bg "$top/tools/deploy.sh" --set "WG_WATCH=$_cg_to" $_cg_hosts
    fi
}

# center_reboot_down NAME - what a reboot of NAME takes down, as the
# cache has it: "dom0<TAB>guests" for a host with guests of its own,
# "driver<TAB>guests<TAB>its dom0" for a Xen guest with other guests on
# its disks (and the ones on theirs), "plain" otherwise. A guest that is
# a host of the hosts file is named as that
center_reboot_down() {
    awk -F '\t' -v n="$1" -v tf="$stage/c.tree" '
        function shown(d, g) {
            return ((d ":" tolower(g)) in hostof ? hostof[d ":" tolower(g)] : g)
        }
        function field(text, key,    v) {
            if (!match(" " text " ", " " key "=[^ ]*"))
                return ""
            v = substr(" " text " ", RSTART + length(key) + 2, RLENGTH - length(key) - 2)
            return (v == "-" ? "" : v)
        }
        FILENAME == tf {
            if ($1 == "host" && $7 != "") {
                e = index($7, ":")
                hostof[substr($7, 1, e - 1) ":" tolower(substr($7, e + 1))] = $4
                if ($4 == n)
                    mine = $7
            }
            next
        }
        { info[$1] = $8 }
        END {
            out = ""
            if (mine != "") {
                e = index(mine, ":")
                d = substr(mine, 1, e - 1)
                me = tolower(substr(mine, e + 1))
                nde = split(field(info[d], "deps"), de, ",")
                for (i = 1; i <= nde; i++) {
                    e = index(de[i], ":")
                    g = substr(de[i], 1, e - 1)
                    gname[++ng] = g
                    nu = split(substr(de[i], e + 1), u, "+")
                    # Disks only: a vif is attached again by itself
                    for (j = 1; j <= nu; j++)
                        if (u[j] !~ /^~/)
                            on[tolower(g), tolower(u[j])] = 1
                }
                down[me] = 1
                do {
                    more = 0
                    for (i = 1; i <= ng; i++) {
                        g = tolower(gname[i])
                        if (g in down)
                            continue
                        for (x in down)
                            if ((g, x) in on) {
                                down[g] = 1
                                out = out (out == "" ? "" : " ") shown(d, gname[i])
                                more = 1
                                break
                            }
                    }
                } while (more)
                if (out != "") {
                    printf "driver\t%s\t%s\n", out, d
                    exit
                }
            }
            ngu = split(field(info[n], "domus"), gu, ",")
            for (i = 1; i <= ngu; i++)
                out = out (out == "" ? "" : " ") shown(n, gu[i])
            if (out != "")
                printf "dom0\t%s\n", out
            else
                print "plain"
        }' "$stage/c.tree" "$stage/c.rows"
}

# center_reboot NAME [force] - reboot it now, once what goes down with it
# was named and confirmed; the answers as a run of its own (v). force:
# what would stop the reboot on the host only warns
center_reboot() {
    center_backup_guard "$1" || return 0
    _crb_host=$1
    _crb_force=${2:-}
    _crb=$(center_reboot_down "$1")
    _crb_names=$(printf '%s\n' "$_crb" | cut -f 2 | fold -s -w 56 | sed 's/^/  /; s/ *$//')

    {
        printf '%s\n' "Reboot $1 now?" ""

        case "$_crb" in
        driver*)
            printf '%s\n' "${S_WARN}These guests are on its disks and go down with it:$S_OFF" \
                "$_crb_names" "" \
                "$(printf '%s\n' "$_crb" | cut -f 3) shuts them down first and starts them again" \
                "when $1 is back. What cannot start then (storage" \
                "that waits for a passphrase) waits: W starts it."
            ;;
        dom0*)
            printf '%s\n' "${S_WARN}Its guests go down with it:$S_OFF" \
                "$_crb_names" "" \
                "They are shut down first, and come back with it" \
                "when they start at its boot."
            ;;
        *)
            printf '%s\n' "Nothing else goes down with it, as far as the" \
                "overview knows (r asks again)."
            ;;
        esac

        printf '%s\n' "" "As after a run: REBOOT_DELAY_MIN first (C cancels it)," \
            "with guests to stop right when they are down."

        if [ -n "$_crb_force" ]; then
            printf '%s\n' "" "${S_WARN}Forced: what would stop this reboot only warns:$S_OFF" \
                "a boot target that failed its verification, a kernel" \
                "that did not come up before, changes that are not" \
                "saved (diskless), a pre-reboot hook that fails." \
                "The host may not come back by itself."
        fi
    } >"$stage/c.rbtext"

    set --

    while IFS= read -r _crb_l; do
        set -- "$@" "$_crb_l"
    done <"$stage/c.rbtext"

    if ui_modal_confirm "Reboot${_crb_force:+, forced}" "$@"; then
        : >"$stage/c.reboots"
        center_bg "$top/tools/deploy.sh" "--reboot${_crb_force:+=force}" "$_crb_host"
    fi
}

# center_waiting - the dom0s with guests that wait to be started, a line
# each: its name, then the guests
center_waiting() {
    awk -F '\t' '
        match(" " $8 " ", / waiting=[^ ]*/) {
            w = substr(" " $8 " ", RSTART + 9, RLENGTH - 9)
            gsub(/,/, ", ", w)
            if (w != "-" && w != "")
                printf "%s: %s\n", $1, w
        }' "$stage/c.rows"
}

# center_off NAME... - of these hosts, the guests that do not run, as their
# host says
center_off() {
    awk -F '\t' -v l=" $* " '$1 == "host" && $9 != "" && index(l, " " $4 " ") { printf "%s%s", s, $4; s = " " }' "$stage/c.tree"
}

# center_guest_start NAME... - start these guests on the hosts they are on
center_guest_start() {
    _cgs_all=$*
    set --

    for _cgs_h in $_cgs_all; do
        set -- "$@" "  $_cgs_h, on $(awk -F '\t' -v h="$_cgs_h" '$1 == "host" && $4 == h { sub(/:.*/, "", $9); print $9; exit }' "$stage/c.tree")"

        if [ $# = 12 ]; then
            set -- "$@" "  and more"
            break
        fi
    done

    if ui_modal_confirm "Start guest" "Start now?" "" "$@" "" "One that others of them use is started first."; then
        : >"$stage/c.reboots"
        # shellcheck disable=SC2086
        center_bg "$top/tools/deploy.sh" --guest-start $_cgs_all
    fi
}

# center_start_waiting - start the guests that wait, on every dom0 that
# has some; the answers as a run of its own (v)
center_start_waiting() {
    center_waiting >"$stage/c.waiting"

    if [ ! -s "$stage/c.waiting" ]; then
        c_msg="no guest waits to be started, as far as the overview knows (r asks a dom0 again)"
        return 0
    fi

    _csw_hosts=$(sed 's/: .*//' "$stage/c.waiting" | tr '\n' ' ')
    set --

    while IFS= read -r _csw_l; do
        set -- "$@" "$(ui_cut "$_csw_l" 60)"
    done <"$stage/c.waiting"

    if ui_modal_confirm "Start the waiting guests" "Start the guests that wait, a driver domain before" "the guests on its disks?" "" "$@"; then
        : >"$stage/c.reboots"
        # shellcheck disable=SC2086
        center_bg "$top/tools/deploy.sh" --start-waiting $_csw_hosts
    fi
}

# center_cancel NAME... - autoupgrade --cancel-reboot on them, the answers
# in the pager
center_cancel() {
    ui_box_draw "Cancel the reboot" "Please wait" "Cancelling the reboot on $# host(s) ..."
    "$top/tools/deploy.sh" --cancel-reboot "$@" >"$stage/c.cancel" 2>&1 </dev/null || true
    ui_pager "Cancel the reboot" "$stage/c.cancel"
    center_load
}

# center_copy NAME... - deploy to them with the settings (autoupgrade.conf
# and secrets) of a host chosen from the list
center_copy() {
    printf '%s\n' "The settings and secrets of the host chosen go to: $(ui_cut "$*" 50)" >"$stage/header"
    : >"$stage/items"

    for _cc_h in $(all_targets); do

        case " $* " in
        *" $_cc_h "*) continue ;;
        esac

        printf '@%s\t%s\t%s\n' "$_cc_h" "$_cc_h" \
            "$(awk -F '\t' -v n="$_cc_h" '$1 == n { print $5 }' "$stage/c.rows")" >>"$stage/items"
    done

    printf '%s\n' "-		" "q	Back	" >>"$stage/items"
    tui=1
    menu_free=0
    answer=""
    choice=""
    ui_menu "Copy settings from"
    ui_invalidate
    : >"$stage/header"

    case "$choice" in
    @*) ;;
    *) return 0 ;;
    esac

    _cc_from=${choice#@}

    if ui_modal_confirm "Copy settings" "Deploy to $# host(s) with the settings of $_cc_from?" "$*" \
        "Its whole autoupgrade.conf and secrets replace theirs; names in" \
        "them (MAIL_FROM and the like) are $_cc_from's, e to change them after."; then
        _cc_to=$*
        center_preflight || return 0
        # shellcheck disable=SC2086
        center_bg "$top/tools/deploy.sh" --config-from "$_cc_from" $_cc_to
    fi
}

# center_address_set LINE REST - line LINE of the hosts file with REST
# after its name; the name of the host here goes to _cad_key. What cannot
# be read is put back, the reason is in _cad_err and it returns 1
center_address_set() {
    _cad_err=""

    case "$2" in
    *"	"* | *"#"*)
        _cad_err="No tabs or # in the line, please."
        return 1
        ;;
    esac

    cp "$_cad_file" "$stage/hosts.before"
    hosts_scan keys >"$stage/cad.keys"
    awk -v l="$1" -v rest="$2" '
        FNR == l {
            name = $0
            sub(/^[ \t]*/, "", name)
            sub(/[ \t].*/, "", name)
            print name "  " rest
            next
        }
        { print }' "$stage/hosts.before" >"$stage/hosts.new"
    cat "$stage/hosts.new" >"$_cad_file"

    # Its name here may change with on= (see hosts_scan)
    _cad_key=$(hosts_scan keys | awk -F '\t' -v l="$1" '$1 == l { print $2 }')

    if ! _cad_err=$( (host_resolve "$_cad_key") 2>&1); then
        cat "$stage/hosts.before" >"$_cad_file"
        _cad_err=${_cad_err:-The line cannot be read.}
        return 1
    fi
}

# center_address NAME - the rest of its line in the hosts file (address
# and options), typed anew; one that host_resolve does not take is said in
# a dialog, from which it is corrected as it was typed
center_address() {
    if center_theirs "the address of a host" "$1"; then
        return 0
    fi

    _cad_file=$(hosts_file)
    _cad_line=$(hosts_line_of "$1")
    _cad_now=$(awk -v l="$_cad_line" 'FNR == l { sub(/#.*/, ""); sub(/^[ \t]*[^ \t]+[ \t]+/, ""); sub(/[ \t]+$/, ""); print }' "$_cad_file")
    _cad_rest=$_cad_now

    while :; do
        _cad_ok=0

        if ui_prompt "Address of $1 and its options ([USER@]ADDRESS port= via= alt= group= on= tags=)" "$_cad_rest"; then
            _cad_ok=1
        fi

        ui_term_raw
        ui_invalidate

        if [ "$_cad_ok" = 0 ] || [ -z "$answer" ] || [ "$answer" = "$_cad_now" ]; then
            return 0
        fi

        _cad_rest=$answer

        if center_address_set "$_cad_line" "$_cad_rest"; then
            break
        fi

        if ! ui_modal_fix "The address of $1 was not changed" "$_cad_err" "$_cad_rest" "$line_takes"; then
            c_msg="the address of $1 was not changed"
            return 0
        fi
    done

    hosts_rekey "$stage/cad.keys" >/dev/null 2>&1 || true
    hosts_tidy_file >/dev/null 2>&1 || true
    center_load
    c_msg="$_cad_key is at $_cad_rest now; d deploys there"
}

# center_goto NAME - the cursor on the row of NAME, when it is shown
center_goto() {
    _cg_n=$(awk -F '\t' -v k="$1" 'NR > 1 && $1 == k { print NR - 1; exit }' "$stage/c.view")

    if [ -z "$_cg_n" ]; then
        return 1
    fi

    c_pos=$_cg_n
}

# center_info_of NAME, center_rename_of NAME - for a host by name, which
# may be a marked one away from the cursor
center_info_of() {
    if center_goto "$1"; then
        center_info
    fi
}

center_rename_of() {
    if center_goto "$1"; then
        center_rename
    fi
}

# center_menu - the commands for the marked hosts or the row, to choose
center_menu() {
    # shellcheck disable=SC2046
    set -- $(center_hosts)

    if [ $# = 0 ]; then
        c_msg="no host there: move to a host, or mark some with Space"
        return 0
    fi

    printf 'For %s host(s): %s\n' "$#" "$(ui_cut "$*" 60)" >"$stage/header"
    : >"$stage/items"

    # One host whose reboot waits: cancelling it first
    if [ $# = 1 ] && _cmn_rat=$(center_reboot_at "$1"); then
        printf '%s\n' "cancel	Cancel the reboot	(C) $_cmn_rat" "-		" >>"$stage/items"
    fi

    # A dom0 with guests it could not start again
    if [ $# = 1 ] && center_waiting | grep -q "^$1: "; then
        printf '%s\n' "startw	Start the waiting guests	(W) $(center_waiting | sed -n "s/^$1: //p" | head -n 1)" "-		" >>"$stage/items"
    fi

    # Guests that do not run
    _cmn_off=$(center_off "$@")

    if [ -n "$_cmn_off" ]; then
        printf '%s\n' "startg	Start guest	(W) $(ui_cut "$_cmn_off" 50)" "-		" >>"$stage/items"
    fi

    # One host: what can be looked at and done there too
    if [ $# = 1 ]; then
        printf '%s\n' "info	Details	(i) times, reboot, guests" \
            "live	Live log	(f) the run log as it grows" \
            "log	Latest log	(l) in the pager" \
            "ssh	Shell	(s) ssh to it" \
            "bkl	Backups	kept here; one back to the host" \
            "-		" >>"$stage/items"
    fi

    printf '%s\n' "r	Refresh	(r) ask again" \
        "d	Deploy	(d) install $(cat "$top/VERSION" 2>/dev/null)" \
        "u	Deploy and run	(u) autoupgrade now" \
        "boot	Deploy, run, reboot	(b) when an upgrade needs it" \
        "rel	Release upgrade	(U) one release further, then a run" \
        "relb	Release upgrade, reboot	(B) the same, rebooting when needed" \
        "t	Test notification	(t) email, webhook" \
        "p	Backup	(p) fetch /etc or the apkovl, kept here" \
        "copy	Copy settings from	another host, then deploy" \
        "cancel	Cancel the reboot	(C) autoupgrade waits to do" \
        "snap	Snapshot on or off	(z) before a release upgrade" \
        "wgw	WireGuard watchdog on or off	(w) brings a stuck tunnel back" >>"$stage/items"

    # The first deploy of a host for a control center without root
    if [ "$access" = root ]; then
        printf '%s\n' "gate	Deploy, set up the gate	(A) the restricted way in, for a control center" >>"$stage/items"
    fi

    printf '%s\n' "gtest	Test the gate	(T) this machine's key, as $(gate_user_default), changes nothing" >>"$stage/items"

    if [ $# = 1 ]; then
        printf '%s\n' "-		" \
            "reboot	Reboot now	(O) names what goes down with it first" \
            "rebootf	Reboot now, forced	also when its checks say no" \
            "conf	Configure	(e) its settings" \
            "addr	Address	change it in the hosts file" \
            "ren	Rename	(n) here, not on the host" >>"$stage/items"
    fi

    printf '%s\n' "-		" "q	Back	" >>"$stage/items"
    mkdir -p "$stage/pos"
    tui=1
    menu_free=0
    answer=""
    choice=""
    ui_menu "Command"
    ui_invalidate
    : >"$stage/header"

    # The menu goes before a box comes up (q gives b: Back)
    case "$choice" in
    q | b | '') return 0 ;;
    esac

    ui_clear
    ui_invalidate

    case "$choice" in
    r | d | u | t | p)
        c_act=$choice
        center_act
        ;;
    boot)
        c_act=b
        center_act
        ;;
    rel)
        c_act=U
        center_act
        ;;
    relb)
        c_act=B
        center_act
        ;;
    info) center_info_of "$1" ;;
    live) center_follow "$1" ;;
    log) center_log "$1" ;;
    ssh) center_shell nowait center_ssh "$1" ;;
    bkl) center_backups_of "$1" ;;
    conf) center_shell wait "$top/tools/deploy.sh" --configure "$1" ;;
    ren) center_rename_of "$1" ;;
    addr) center_address "$1" ;;
    copy) center_copy "$@" ;;
    gate) center_gate ;;
    gtest) center_gate_test ;;
    cancel) center_cancel "$@" ;;
    snap) center_snapshot ;;
    wgw) center_wg_watch ;;
    reboot) center_reboot "$1" ;;
    rebootf) center_reboot "$1" force ;;
    startw) center_start_waiting ;;
    startg)
        # shellcheck disable=SC2086
        center_guest_start $_cmn_off
        ;;
    esac
}

# center_reboot_at NAME - "in 4m 20s" (or "waits") when a reboot waits on
# NAME as the cache has it; false when none does
center_reboot_at() {
    awk -F '\t' -v n="$1" -v now="$(date +%s)" '
        $1 == n && $8 ~ / rsched=1 / {
            r = $8
            if (match(r, / rat=[0-9]+ /)) {
                t = substr(r, RSTART + 5, RLENGTH - 6) - now
                if (t <= 0)
                    print "due now"
                else if (t < 60)
                    print "in " t "s"
                else
                    printf "in %dm %02ds\n", t / 60, t % 60
            } else
                print "waits"
            f = 1
        }
        END { exit !f }' "$stage/c.rows"
}

# deploy_conf_set KEY VALUE - KEY in deploy.conf: its line replaced, or
# added (an empty VALUE takes it out)
deploy_conf_set() {
    mkdir -p "$(dirname "$deploy_conf")"

    if [ ! -f "$deploy_conf" ]; then
        printf '# autoupgrade-deploy: defaults of -j (JOBS), --timeout (TIMEOUT)\n# and --reboot-wait (REBOOT_WAIT); the options still win\n' >"$deploy_conf"
    fi

    awk -v k="$1" -v v="$2" '
        $0 ~ "^[ \t]*" k "=" { if (v != "" && !done) print k "=" v; done = 1; next }
        { print }
        END { if (!done && v != "") print k "=" v }' "$deploy_conf" >"$stage/deploy.conf.new" &&
        cat "$stage/deploy.conf.new" >"$deploy_conf"
}

# center_edit FILE [TEMPLATE] - FILE in $VISUAL or $EDITOR (vi) on the
# plain terminal; a missing one starts from TEMPLATE
center_edit() {
    mkdir -p "$(dirname "$1")"

    if [ ! -f "$1" ]; then
        (umask 077 && printf '%s\n' "${2:-}" >"$1")
    fi

    # shellcheck disable=SC2086
    center_shell nowait ${VISUAL:-${EDITOR:-vi}} "$1"
}

# center_check_hosts - every line of the hosts file as host_resolve reads
# it; the first problem in $c_msg
center_check_hosts() {
    _cch_err=$( (
        hosts_own | while read -r _cch_n _cch_rest; do
            host_resolve "$_cch_n"
        done
    ) 2>&1 >/dev/null) || true

    if [ -n "$_cch_err" ]; then
        c_msg="hosts file: $(printf '%s\n' "$_cch_err" | head -n 1 | sed 's/^deploy.sh: //')"
    fi
}

# center_settings - the program's settings: hosts file, common settings,
# hosts at a time, time limits
center_settings() {
    while :; do
        printf '%s\n' "Settings of autoupgrade-deploy, kept in $(dirname "$deploy_conf")" >"$stage/header"
        printf '%s\n' "hosts	Hosts file	$(hosts_file)" \
            "tidy	Tidy the hosts file	columns, guests after their dom0" \
            "defaults	Common settings	$(defaults_file)" \
            "-		" \
            "jobs	Hosts at a time	$jobs (JOBS)" \
            "timeout	Time limit of a host	${job_timeout:-900 s deploy, 3600 s run, 30 s refresh} (TIMEOUT)" \
            "rwait	Wait after a reboot	$reboot_wait min (REBOOT_WAIT)" \
            "bdir	Backups are kept in	$(backup_dir) (BACKUP_DIR)" \
            "bkeep	Runs kept of a host	$(backup_keep) (BACKUP_KEEP; its preset may say)" \
            "bwarn	A backup is old after	$(backup_warn) days (BACKUP_WARN_DAYS, 0 never)" \
            "builds	Signed builds kept	$(conf_number BUILDS_KEEP 5 0 1000) (BUILDS_KEEP, 0 all)" \
            "near	A guest's run is near its dom0's	within $(run_near) min (RUN_NEAR_MIN, 0 never)" \
            "conf	Program settings file	$deploy_conf" \
            "-		" \
            "access	Hosts are reached	$([ "$access" = gate ] && echo "through the gate, this session" || echo "as root") (ACCESS: $(deploy_conf_str ACCESS | grep . || echo root))" \
            "gkeys	Keys of the gate	$(gate_keys | wc -l | tr -d ' ') key(s): add, remove, put on the hosts" \
            "-		" \
            "q	Back	" >"$stage/items"

        # The hosts file of each other control center, before how the
        # hosts are reached
        if [ -n "$(centers_names)" ]; then

            for _cs_c in $(centers_names); do
                printf 'chosts:%s\tHosts file of center %s\tedited here, checked and kept there\n' "$_cs_c" "$_cs_c"
            done >"$stage/items.centers"

            awk 'FNR == NR { c[++n] = $0; next } /^access\t/ { for (i = 1; i <= n; i++) print c[i] } { print }' \
                "$stage/items.centers" "$stage/items" >"$stage/items.new"
            mv -f "$stage/items.new" "$stage/items"
        fi

        mkdir -p "$stage/pos"
        tui=1
        menu_free=0
        answer=""
        choice=""
        ui_menu "Settings"
        ui_invalidate
        : >"$stage/header"

        case "$choice" in
        chosts:*)
            center_hosts_edit "${choice#chosts:}"
            return 0
            ;;
        hosts)
            center_edit "$(hosts_file)" "# NAME  [USER@]ADDRESS  [port=N] [via=...] [alt=...] [group=GROUP[/GROUP]] [on=NAME|-] [tags=TAG,TAG]"
            center_check_hosts
            c_dirty=1
            return 0
            ;;
        defaults)
            center_edit "$(defaults_file)" "# Settings of autoupgrade.conf for every host, e.g.
# MAIL_TO=\"ops@example.org\"
# MAIL_FROM=\"<host>@example.org\"
# SCHEDULE=\"03:15\"    (HH:MM or off, for a new install)"
            chmod 600 "$(defaults_file)" 2>/dev/null || true

            if ! _cs_err=$( (defaults_check) 2>&1); then
                c_msg=$(printf '%s\n' "$_cs_err" | tail -n 1 | sed 's/^deploy.sh: //')
            fi

            return 0
            ;;
        tidy)
            if _cs_err=$(hosts_tidy_file 2>&1); then
                c_msg=${_cs_err:-the hosts file is tidy already}
                center_load
            else
                c_msg=$_cs_err
            fi

            return 0
            ;;
        jobs | timeout | rwait)
            case "$choice" in
            jobs) set -- JOBS "Hosts at a time (1 asks for passwords and host keys)" "$jobs" ;;
            timeout) set -- TIMEOUT "Seconds a host may take (empty: by the command)" "$job_timeout" ;;
            rwait) set -- REBOOT_WAIT "Minutes to wait for a host after its reboot" "$reboot_wait" ;;
            esac

            _cs_ok=0

            if ui_prompt "$2" "$3"; then
                _cs_ok=1
            fi

            ui_term_raw
            ui_invalidate

            case "$_cs_ok:$1:$answer" in
            0:*) ;;
            1:TIMEOUT:)
                deploy_conf_set TIMEOUT ""
                job_timeout=""
                ;;
            1:*:'' | 1:*:*[!0-9]* | 1:*:0)
                c_msg="$1 takes a number above 0"
                return 0
                ;;
            1:JOBS:*)
                deploy_conf_set JOBS "$answer"
                jobs=$answer
                ;;
            1:TIMEOUT:*)
                deploy_conf_set TIMEOUT "$answer"
                job_timeout=$answer
                ;;
            1:REBOOT_WAIT:*)
                deploy_conf_set REBOOT_WAIT "$answer"
                reboot_wait=$answer
                ;;
            esac
            ;;
        bdir)
            _cs_ok=0

            if ui_prompt "Directory for the backups (empty: $data_dir/backups)" "$(deploy_conf_str BACKUP_DIR)"; then
                _cs_ok=1
            fi

            ui_term_raw
            ui_invalidate

            case "$_cs_ok:$answer" in
            0:*) ;;
            1:) deploy_conf_set BACKUP_DIR "" ;;
            1:/* | 1:\~/*) deploy_conf_set BACKUP_DIR "\"$answer\"" ;;
            *)
                c_msg="BACKUP_DIR takes an absolute path (or ~/...)"
                return 0
                ;;
            esac

            center_load
            ;;
        bkeep | bwarn | near | builds)
            case "$choice" in
            bkeep) set -- BACKUP_KEEP "Runs (whole backups) kept of each host whose preset does not say" "$(backup_keep)" 1 ;;
            builds) set -- BUILDS_KEEP "Signed builds kept, the oldest go when a new one comes (0: all)" "$(conf_number BUILDS_KEEP 5 0 1000)" 0 ;;
            bwarn) set -- BACKUP_WARN_DAYS "Days after which a backup shows as old (0: never)" "$(backup_warn)" 0 ;;
            near) set -- RUN_NEAR_MIN "Minutes within which a guest's run is near its dom0's (0: never)" "$(run_near)" 0 ;;
            esac

            _cs_ok=0

            if ui_prompt "$2" "$3"; then
                _cs_ok=1
            fi

            ui_term_raw
            ui_invalidate

            case "$_cs_ok:$answer" in
            0:*) ;;
            1: | 1:*[!0-9]*)
                c_msg="$1 takes a number"
                return 0
                ;;
            *)
                if [ "$answer" -lt "$4" ]; then
                    c_msg="$1 takes a number above 0"
                    return 0
                fi

                deploy_conf_set "$1" "$answer"
                center_load
                ;;
            esac
            ;;
        access) center_access_toggle ;;
        gkeys) center_gate_keys ;;
        conf) center_edit "$deploy_conf" "# autoupgrade-deploy: defaults of -j (JOBS), --timeout (TIMEOUT)
# and --reboot-wait (REBOOT_WAIT); the options still win
JOBS=$jobs
REBOOT_WAIT=$reboot_wait" ;;
        *) return 0 ;;
        esac
    done
}

# rebooting_file - the hosts that were told from here to reboot now and
# are not back yet, a line each: name, when (seconds since 1970) and the
# boot time the host had before ("-" not known). Next to the status cache
rebooting_file() {
    printf '%s.rebooting' "$(status_file)"
}

# rebooting_mark NAME [start] - NAME reboots now (or was started just now):
# noted, so the overview says so instead of counting down to a reboot, and
# asks until the host is back
rebooting_mark() {
    if ! status_used; then
        return 0
    fi

    _rm_f=$(rebooting_file)
    _rm_boot=$(awk -F '\t' -v n="$1" '
        $1 == n {
            if (match(" " $7 " ", / boot=[0-9]+ /))
                print substr(" " $7 " ", RSTART + 6, RLENGTH - 7)

            exit
        }' "$(status_file)" 2>/dev/null || true)
    mkdir -p "$(dirname "$_rm_f")"
    touch "$_rm_f"
    awk -F '\t' -v n="$1" '$1 != n' "$_rm_f" >"$_rm_f.tmp.$$"
    printf '%s\t%s\t%s%s\n' "$1" "$(date +%s)" "${_rm_boot:--}" "${2:+	$2}" >>"$_rm_f.tmp.$$"
    mv "$_rm_f.tmp.$$" "$_rm_f"
}

# rebooting_check - ask the hosts that reboot whether they are back. One
# that answers with another boot time is: its line of the status cache is
# the new one and it is no longer asked. One that is not back REBOOT_GIVE_UP
# seconds (900) after it was told is given up, with the state it has now.
# The others keep the line they had (no "unreachable" while they reboot).
# A line for each: NAME, then what was found
rebooting_check() {
    _rc_f=$(rebooting_file)

    if [ ! -s "$_rc_f" ]; then
        return 0
    fi

    # One check at a time; a lock left behind is taken after two minutes
    if ! mkdir "$_rc_f.lock" 2>/dev/null; then

        if [ -n "$(find "$_rc_f.lock" -prune -mmin +2 2>/dev/null)" ]; then
            rmdir "$_rc_f.lock" 2>/dev/null || true
        fi

        return 0
    fi

    cp "$_rc_f" "$stage/rb.marks"
    cp "$(status_file)" "$stage/rb.cache" 2>/dev/null || : >"$stage/rb.cache"
    # shellcheck disable=SC2046
    set -- $(awk -F '\t' '{ print $1 }' "$stage/rb.marks")

    # Asked into a copy: the cache keeps its lines until a host is back
    (
        DEPLOY_STATUS="$stage/rb.cache"
        refresh_run "$@"
    ) >/dev/null 2>&1 </dev/null || true

    awk -F '\t' -v OFS='\t' -v mf="$stage/rb.marks" -v now="$(date +%s)" -v max="${REBOOT_GIVE_UP:-900}" '
        FILENAME == mf {
            at[$1] = $2
            was[$1] = $3
            next
        }

        ($1 in at) {
            boot = ""

            if (match(" " $7 " ", / boot=[0-9]+ /))
                boot = substr(" " $7 " ", RSTART + 6, RLENGTH - 7)

            took = now - at[$1]

            if (($3 == "ok" || $3 == "router") && boot != "" && (was[$1] == "-" ? boot + 600 > at[$1] : boot != was[$1]))
                print "back", $1, took
            else if (took >= max)
                print "gone", $1, took
            else
                print "waits", $1, took
        }' "$stage/rb.marks" "$stage/rb.cache" >"$stage/rb.found"

    while IFS='	' read -r _rc_what _rc_name _rc_took; do

        case "$_rc_what" in
        back) printf '%s: back after %s\n' "$_rc_name" "$(took_text "$_rc_took")" ;;
        gone) printf '%s: not back after %s, no longer asked\n' "$_rc_name" "$(took_text "$_rc_took")" ;;
        *)
            printf '%s: rebooting, not back yet (%s)\n' "$_rc_name" "$(took_text "$_rc_took")"
            continue
            ;;
        esac

        # Its line as the host answered now, and the mark goes
        _rc_s=$(status_file)
        awk -F '\t' -v n="$_rc_name" -v cf="$stage/rb.cache" '
            FILENAME == cf {
                if ($1 == n)
                    new = $0

                next
            }

            $1 == n && new != "" {
                print new
                done = 1
                next
            }

            { print }

            END {
                if (!done && new != "")
                    print new
            }' "$stage/rb.cache" "$_rc_s" >"$_rc_s.tmp.$$"
        mv "$_rc_s.tmp.$$" "$_rc_s"
        awk -F '\t' -v n="$_rc_name" '$1 != n' "$_rc_f" >"$_rc_f.tmp.$$"
        mv "$_rc_f.tmp.$$" "$_rc_f"
    done <"$stage/rb.found"

    rmdir "$_rc_f.lock" 2>/dev/null || true
}

# took_text SECONDS - "40s", "2m 05s"
took_text() {
    if [ "$1" -lt 60 ]; then
        printf '%ss' "$1"
    else
        printf '%sm %02ds' $(($1 / 60)) $(($1 % 60))
    fi
}

# remote_au NAME ARGS - autoupgrade ARGS on the host over ssh (sudo -n
# when not root), nothing deployed; its answer (kept in $stage/ra.out),
# then "--> ..." with how it went. ssh does not ask for anything. Returns
# autoupgrade's exit code: 20 also when the connection went with a reboot
remote_au() {
    _ra_name=$1
    shift
    host_resolve "$_ra_name"
    printf '==> %s\n' "$_ra_name"
    : >"$stage/ra.out"
    rm -f "$stage/ra.rc"

    # shellcheck disable=SC2031
    _ra_extra=$ssh_extra
    # shellcheck disable=SC2031
    ssh_extra="$ssh_extra -o BatchMode=yes -o ConnectTimeout=15"

    # shellcheck disable=SC2016,SC2086
    if [ "$access" = gate ] && host_connect 2>"$stage/ra.err"; then
        {
            $ssh_cmd $h_opts "$h_target" "au $*" </dev/null 2>"$stage/ra.err" &&
                echo 0 >"$stage/ra.rc" || echo "$?" >"$stage/ra.rc"
        } | tee "$stage/ra.out"
        _ra_rc=$(cat "$stage/ra.rc" 2>/dev/null || echo 255)

        # What the gate refused, in its words
        if [ "$_ra_rc" = 64 ]; then
            cat "$stage/ra.err"
        fi
    elif [ "$access" != gate ] && host_connect 2>"$stage/ra.err"; then
        {
            $ssh_cmd $h_opts "$h_target" 'r='"'${DEPLOY_REMOTE_ROOT:-}'"'
                p=$r/usr/local/sbin/autoupgrade
                # A router: its own reboot (not one that is a test root)
                if grep -q "^ID=.*openwrt" "$r/etc/os-release" 2>/dev/null; then
                    case "'"$*"'" in
                    --reboot | --reboot=force)
                        echo "Result: REBOOTING - the router, by its own reboot"
                        [ -n "$r" ] || reboot
                        exit 20
                        ;;
                    esac
                    echo "a router has no autoupgrade: b upgrades it, O reboots it"
                    exit 3
                fi
                if [ ! -x "$p" ]; then echo "autoupgrade is not installed"; exit 3; fi
                if [ "$(id -u)" = 0 ]; then "$p" '"$*"'; else sudo -n "$p" '"$*"'; fi' </dev/null 2>"$stage/ra.err" &&
                echo 0 >"$stage/ra.rc" || echo "$?" >"$stage/ra.rc"
        } | tee "$stage/ra.out"
        _ra_rc=$(cat "$stage/ra.rc" 2>/dev/null || echo 255)
    else
        _ra_rc=255
    fi

    # A reboot (20): it comes, or it stays pending and the answer says why.
    # A host that shuts down what carried the connection ends it
    _ra_res=$(sed -n 's/^Result: \([A-Z][A-Z ]*[A-Z]\) - .*/\1/p' "$stage/ra.out" | tail -n 1)

    if [ "$_ra_rc" = 255 ] && [ "$_ra_res" = REBOOTING ]; then
        _ra_rc=20
    fi

    if [ "$_ra_rc" = 0 ]; then
        echo "--> done"
    elif [ "$_ra_rc" = 20 ] && [ "$_ra_res" = REBOOTING ]; then
        echo "--> rebooting"
    elif [ "$_ra_rc" = 20 ]; then
        echo "--> not rebooting: reboot pending"
    elif [ "$_ra_rc" = 255 ]; then
        echo "--> not reached: $(ssh_why "$(tr -d '\r' <"$stage/ra.err" | grep -v '^$' | tail -n 1)")"
    else
        cat "$stage/ra.err"
        echo "--> FAILED (exit $_ra_rc)"
    fi

    # A reboot that is on its way now, not after a delay: the overview
    # says so instead of counting down, and asks until the host is back
    case "$*:$_ra_rc:$_ra_res" in
    --reboot:20:REBOOTING | --reboot=force:20:REBOOTING)
        if ! grep -q 'To cancel the reboot: autoupgrade --cancel-reboot' "$stage/ra.out"; then
            rebooting_mark "$_ra_name"
        fi
        ;;
    --reboot-now:0:* | --reboot-now:255:*)
        if grep -q 'rebooting now instead of after the delay' "$stage/ra.out"; then
            rebooting_mark "$_ra_name"
        fi
        ;;
    esac

    tunnel_close "$_ra_name"
    ssh_extra=$_ra_extra
    return "$_ra_rc"
}

# config_fetch NAME - NAME's autoupgrade.conf and secrets into
# $stage/from/ (only for this run), for --config-from
config_fetch() {
    gate_only_root "--config-from"
    mkdir -p "$stage/from"
    chmod 700 "$stage/from"
    host_resolve "$1"
    host_connect || fail "--config-from: cannot reach $1"

    # shellcheck disable=SC2016,SC2086
    if ! $ssh_cmd $h_opts "$h_target" "d='${DEPLOY_REMOTE_ROOT:-}/etc/autoupgrade'"'
        if [ ! -f "$d/autoupgrade.conf" ]; then echo "no autoupgrade.conf there" >&2; exit 3; fi
        if [ "$(id -u)" = 0 ]; then s=""; else s="sudo -n"; fi
        $s tar -C "$d" -cf - autoupgrade.conf $( [ -f "$d/secrets" ] && echo secrets )' \
        </dev/null 2>"$stage/from.err" | tar -C "$stage/from" -xf - 2>>"$stage/from.err"; then
        tunnel_close "$1"
        fail "--config-from: no settings from $1: $(tail -n 1 "$stage/from.err")"
    fi

    tunnel_close "$1"

    if [ ! -f "$stage/from/autoupgrade.conf" ]; then
        fail "--config-from: no settings from $1: $(tail -n 1 "$stage/from.err")"
    fi
}

# backup_dir - where the backups fetched from the hosts are kept, a
# directory per host: DEPLOY_BACKUPS, BACKUP_DIR of deploy.conf, or the
# user's data directory
backup_dir() {
    _bd_dir=${DEPLOY_BACKUPS:-$(deploy_conf_str BACKUP_DIR)}

    case "$_bd_dir" in
    \~/*) _bd_dir=${HOME:-.}/${_bd_dir#\~/} ;;
    esac

    printf '%s' "${_bd_dir:-$data_dir/backups}"
}

# backup_keep - how many runs (whole backups) of a host are kept when its
# preset does not say (BACKUP_KEEP, 3)
# shellcheck disable=SC2317,SC2329
backup_keep() {
    conf_number BACKUP_KEEP 3 1 1000
}

# run_near - minutes within which a guest's daily run shows yellow next to
# its dom0's in the overview (RUN_NEAR_MIN, 30; 0 never)
run_near() {
    _rn_n=$(deploy_conf_get RUN_NEAR_MIN)
    printf '%s' "${_rn_n:-30}"
}

# access_mode - how this control center reaches the hosts: root (as root
# or a user with sudo, the way of a first deploy) or gate (as a restricted
# user that can only run the gate; ACCESS in deploy.conf)
access_mode() {
    case "${access_opt:=${DEPLOY_ACCESS:-}}" in
    gate | root)
        echo "$access_opt"
        return 0
        ;;
    '') ;;
    *) fail "--access takes root or gate" ;;
    esac

    case "$(deploy_conf_str ACCESS)" in
    gate) echo gate ;;
    '' | root) echo root ;;
    *) fail "ACCESS in $deploy_conf is root or gate" ;;
    esac
}

# gate_clients_file - more clients of the gate for --gate, a line each: a
# public key, with the addresses it may come from before it when it
# shall be let in from those only (GATE_CLIENTS)
gate_clients_file() {
    _gc=$(deploy_conf_str GATE_CLIENTS)
    printf '%s' "${_gc:-$conf_dir/gate_clients}"
}

# gate_clients_more - the lines of that file, without comments
gate_clients_more() {
    if [ -f "$(gate_clients_file)" ]; then
        sed 's/^[ \t]*//; s/[ \t]*$//; /^#/d; /^$/d' "$(gate_clients_file)" | tr -s ' \t' ' '
    fi
}

# conf_table - the settings of this program that --conf-set changes, and
# the web page with it: numbers within limits and choices among words,
# nothing that names a file, a key or a command. Tabs between: KEY,
# DEFAULT, MIN, MAX (or the words with | between, and -), GROUP, what it
# is (no field is empty: read takes two tabs as one). ACCESS, BACKUP_DIR and the GATE_ and SIGN_ settings are not
# here: they decide what this machine may reach and with which keys
conf_table() {
    cat <<'TABLE'
JOBS	8	1	64	Runs	Hosts worked on at a time
TIMEOUT	0	0	86400	Runs	Seconds a host may take before it is given up (0: 900 for a deploy, 3600 for a run, 30 for a refresh)
REBOOT_WAIT	30	1	1440	Runs	Minutes to wait for a host to come back after its reboot
REFRESH_EVERY_MIN	60	0	10080	Overview	Minutes after which the web page asks all hosts again by itself (0: never)
REFRESH_ON_OPEN_MIN	45	0	10080	Overview	Ask all hosts when the page is opened on answers older than this many minutes (0: never)
RUN_NEAR_MIN	30	0	1440	Overview	Minutes within which a guest's daily run counts as near its dom0's (0: never)
LOG_GROWTH_WARN_MB	500	0	1000000	Overview	Note logs that gained more MB a day over the last week (0: never)
EOL_CHECK	yes	yes|no	-	Overview	Look up when a release reaches its end of life
WATCH_STEP	2	1	60	Live	Seconds between two measurements of the host whose details are open
WATCH_STEP_ROWS	5	1	60	Live	Seconds between two measurements for the live view and the dashboard
WATCH_MAX	8	1	64	Live	Hosts measured at once for the rows of the live view
BACKUP_KEEP	3	1	1000	Backups and builds	Runs (whole backups) kept of each host whose preset does not say
BACKUP_VOLUME_DAYS	7	0	3650	Backups and builds	Days after which a backup that was not told which volumes takes a volume again (0: at every backup)
BACKUP_SNAPSHOT_MB	1024	16	1048576	Backups and builds	Room in MiB for the LVM snapshot a volume is read from
BACKUP_AUTO_DAYS	0	0	365	Backups and builds	The web takes a backup of every host by itself every so many days, what is due by the presets (0: never)
BACKUP_AUTO_HOUR	3	0	23	Backups and builds	The hour of the day, on the clock of the web's machine, at which it does that
BACKUP_WARN_DAYS	7	0	3650	Backups and builds	Days after which a backup shows as old (0: never)
BUILDS_KEEP	5	0	1000	Backups and builds	Signed builds kept; the oldest go when a new one comes (0: all)
TABLE
}

# conf_list - --conf-list: every setting of conf_table as it is now:
# "conf KEY VALUE DEFAULT MIN MAX GROUP TEXT set|default", then the ones
# that are only shown: "fixed KEY VALUE TEXT", and "file PATH"; tabs
# between
conf_list() {
    conf_table | while IFS='	' read -r _cl_k _cl_d _cl_min _cl_max _cl_g _cl_t; do
        _cl_v=$(deploy_conf_str "$_cl_k")
        _cl_set="set"

        if ! conf_value_ok "$_cl_v" "$_cl_min" "$_cl_max" || { [ "$_cl_k" = TIMEOUT ] && [ "$_cl_v" = 0 ]; }; then
            _cl_v=$_cl_d
            _cl_set=default
        fi

        printf 'conf\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_cl_k" "$_cl_v" "$_cl_d" "$_cl_min" "$_cl_max" "$_cl_g" "$_cl_t" "$_cl_set"
    done

    printf 'fixed\tACCESS\t%s\t%s\n' "$(access_mode)" "How this control center reaches the hosts"
    printf 'fixed\tBACKUP_DIR\t%s\t%s\n' "$(backup_dir)" "Where backups are kept"
    printf 'fixed\tGATE_USER\t%s\t%s\n' "$(gate_user_default)" "The restricted user on the hosts"
    printf 'file\t%s\n' "$deploy_conf"
}

# conf_value_ok VALUE MIN MAX - VALUE is a number from MIN to MAX, or,
# with words in MIN (yes|no), one of them
conf_value_ok() {
    case "$2" in
    *"|"*)
        case "|$2|" in
        *"|$1|"*) [ -n "$1" ] ;;
        *) return 1 ;;
        esac
        ;;
    *)
        case "$1" in
        '' | *[!0-9]*) return 1 ;;
        esac

        [ "${#1}" -le 9 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
        ;;
    esac
}

# conf_set KEY=VALUE... - --conf-set: each into deploy.conf when the key
# is one of conf_table and the value fits it; an empty value takes the
# line out (the default again). All of them or none
conf_set() {
    for _cs_pair in "$@"; do
        _cs_k=${_cs_pair%%=*}
        _cs_row=$(conf_table | awk -F '\t' -v k="$_cs_k" '$1 == k')
        [ -n "$_cs_row" ] || fail "--conf-set: $_cs_k is no setting that is changed this way (--conf-list has them)"
        _cs_v=${_cs_pair#*=}

        if [ -n "$_cs_v" ] && ! conf_value_ok "$_cs_v" "$(printf '%s' "$_cs_row" | cut -f 3)" "$(printf '%s' "$_cs_row" | cut -f 4)"; then
            _cs_min=$(printf '%s' "$_cs_row" | cut -f 3)

            case "$_cs_min" in
            *"|"*) fail "--conf-set: $_cs_k takes $(printf '%s' "$_cs_min" | sed 's/|/ or /g'), not '$_cs_v'" ;;
            *) fail "--conf-set: $_cs_k takes a number from $_cs_min to $(printf '%s' "$_cs_row" | cut -f 4), not '$_cs_v'" ;;
            esac
        fi
    done

    for _cs_pair in "$@"; do
        _cs_k=${_cs_pair%%=*}
        _cs_v=${_cs_pair#*=}
        _cs_d=$(conf_table | awk -F '\t' -v k="$_cs_k" '$1 == k { print $2 }')

        # No time limit of its own is no line
        if [ "$_cs_k" = TIMEOUT ] && [ "$_cs_v" = 0 ]; then
            _cs_v=""
        fi

        deploy_conf_set "$_cs_k" "$_cs_v"
        echo "$_cs_k is ${_cs_v:-$_cs_d (the default)} now"
    done
}

# conf_number KEY DEFAULT MIN MAX - a number of deploy.conf, the default
# for none and for one outside its range
conf_number() {
    _cn_v=$(deploy_conf_str "$1")

    case "$_cn_v" in
    '' | *[!0-9]*) _cn_v=$2 ;;
    esac

    if [ "$_cn_v" -lt "$3" ] || [ "$_cn_v" -gt "$4" ]; then
        _cn_v=$2
    fi

    printf '%s' "$_cn_v"
}

# gate_user_default - the restricted user of the hosts (GATE_USER)
gate_user_default() {
    _gu=$(deploy_conf_str GATE_USER)
    printf '%s' "${_gu:-autoupgrade}"
}

# gate_key - this control center's private key for the gate (GATE_KEY)
gate_key() {
    _gk=$(deploy_conf_str GATE_KEY)
    printf '%s' "${_gk:-$conf_dir/gate_key}"
}

# builds_dir - where signed builds are kept
builds_dir() {
    printf '%s' "$data_dir/builds"
}

# build_stage - the files of a build in $stage: the program, the examples,
# the scripts that run on the host, the helpers
build_stage() {
    mkdir -p "$stage/dist" "$stage/tools" "$stage/extras"
    cp "$top/dist/autoupgrade" "$stage/dist/"
    cp -R "$top/etc" "$stage/"
    cp "$top/tools/install.sh" "$top/tools/configure.sh" "$top/tools/check-report.sh" "$top/tools/xen-net-setup.sh" \
        "$top/tools/host-deploy.sh" "$top/tools/gate-install.sh" "$top/tools/gate-setup.sh" "$top/tools/wg-watch-setup.sh" "$stage/tools/"
    host_info_file >"$stage/tools/host-info.sh"

    # What a backup of a host is made with: the same scripts a control
    # center with root sends, as files the gate runs
    for _bs_part in settings medium volume extra; do
        {
            echo '#!/bin/sh'
            echo "# autoupgrade-host-backup-$_bs_part - what the gate's \"backup $_bs_part\" runs as root"
            echo '# (written by tools/deploy.sh into the build; see there for what it prints)'

            case "$_bs_part" in
            settings) remote_backup_script ;;
            medium) remote_medium_script ;;
            volume) remote_volume_script ;;
            extra) remote_extra_script ;;
            esac
        } >"$stage/tools/host-backup-$_bs_part.sh"
    done
    cp -R "$top/extras/xen-net" "$top/extras/gate" "$top/extras/wg-watch" "$stage/extras/"
}

# build_sign - the build of this checkout, signed, in the builds
# directory: NAME.tar and NAME.tar.sig, "current" names it. The archive
# has BUILD with its version and a stamp; the gate takes no older one
build_sign() {
    _bs_key=$(deploy_conf_str SIGN_KEY)

    if [ -z "$_bs_key" ]; then
        fail "SIGN_KEY is not set in $deploy_conf: the private ssh key builds are signed with ($me --gate-setup makes one when wanted)"
    fi

    if [ ! -f "$_bs_key" ]; then
        fail "SIGN_KEY: no file $_bs_key"
    fi

    command -v ssh-keygen >/dev/null 2>&1 || fail "ssh-keygen is needed to sign a build"

    if [ -f "$top/src/autoupgrade.sh" ]; then
        "$top/tools/build.sh" >/dev/null
    fi

    build_stage
    _bs_ver=$(sed -n 's/^AU_VERSION="\(.*\)"$/\1/p' "$stage/dist/autoupgrade" | head -n 1)
    _bs_rev=$(sed -n 's/^AU_GITREV="\(.*\)"$/\1/p' "$stage/dist/autoupgrade" | head -n 1)
    printf 'version=%s\nrev=%s\nstamp=%s\n' "$_bs_ver" "$_bs_rev" "$(date +%s)" >"$stage/BUILD"
    _bs_dir=$(builds_dir)
    _bs_name="autoupgrade-$_bs_ver-${_bs_rev:-nogit}.tar"
    mkdir -p "$_bs_dir"
    (cd "$stage" && tar -cf - BUILD dist etc tools extras) >"$_bs_dir/$_bs_name.new"

    if ! ssh-keygen -Y sign -f "$_bs_key" -n autoupgrade-build <"$_bs_dir/$_bs_name.new" >"$_bs_dir/$_bs_name.sig.new" 2>"$stage/sign.err"; then
        rm -f "$_bs_dir/$_bs_name.new" "$_bs_dir/$_bs_name.sig.new"
        fail "the build could not be signed: $(tail -n 1 "$stage/sign.err")"
    fi

    mv -f "$_bs_dir/$_bs_name.new" "$_bs_dir/$_bs_name"
    mv -f "$_bs_dir/$_bs_name.sig.new" "$_bs_dir/$_bs_name.sig"
    printf '%s\n' "$_bs_name" >"$_bs_dir/current"
    signed_build="$_bs_dir/$_bs_name"
    echo "signed $signed_build ($_bs_ver${_bs_rev:+, $_bs_rev})"
    builds_prune
}

# builds_prune - after a new build came: the builds beyond the newest
# BUILDS_KEEP (5; 0 keeps all) go, the oldest first, never the one that
# is deployed from here
builds_prune() {
    _bp_keep=$(conf_number BUILDS_KEEP 5 0 1000)

    if [ "$_bp_keep" = 0 ]; then
        return 0
    fi

    _bp_dir=$(builds_dir)
    _bp_gone=$(build_list | awk -F '\t' -v keep="$_bp_keep" 'NR > keep && $8 != "yes" { print $2 }')

    for _bp_name in $_bp_gone; do
        build_name_ok "$_bp_name" || continue
        rm -f "$_bp_dir/$_bp_name" "$_bp_dir/$_bp_name.sig" "$_bp_dir/${_bp_name%.tar}.aubuild"
    done

    if [ -n "$_bp_gone" ]; then
        echo "removed $(printf '%s\n' "$_bp_gone" | wc -l | tr -d ' ') older build(s), the newest $_bp_keep are kept (BUILDS_KEEP): $(printf '%s\n' "$_bp_gone" | tr '\n' ' ' | sed 's/ $//')"
    fi
}

# build_stamp TAR - what the BUILD in a build says: "VERSION REV STAMP"
build_stamp() {
    tar -xOf "$1" BUILD 2>/dev/null | awk -F = '
        $1 == "version" { v = $2 }
        $1 == "rev" { r = $2 }
        $1 == "stamp" { s = $2 }
        END { print (v == "" ? "-" : v), (r == "" ? "-" : r), (s ~ /^[0-9]+$/ ? s : 0) }'
}

# build_bundle - --bundle: the signed build and its signature as one
# text, in a file next to it and on the clipboard when there is one
build_bundle() {
    _bb_dir=${signed_build%/*}
    _bb_name=${signed_build##*/}
    _bb_out="$_bb_dir/${_bb_name%.tar}.aubuild"
    command -v base64 >/dev/null 2>&1 || fail "--bundle needs base64"
    (cd "$_bb_dir" && tar -cf - "$_bb_name" "$_bb_name.sig") | gzip -9 | base64 >"$stage/bundle.body"
    {
        printf '%s\n' "-----BEGIN AUTOUPGRADE BUILD-----"
        printf 'name=%s sum=%s\n' "$_bb_name" "$(tr -d ' \t\r\n' <"$stage/bundle.body" | cksum | cut -d ' ' -f 1)"
        cat "$stage/bundle.body"
        printf '%s\n' "-----END AUTOUPGRADE BUILD-----"
    } >"$_bb_out"
    _bb_clip=""

    # The clipboard of the desktop this runs in, when a tool for it is
    # there
    if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v wl-copy >/dev/null 2>&1; then
        _bb_clip="wl-copy"
    elif [ -n "${DISPLAY:-}" ] && command -v xclip >/dev/null 2>&1; then
        _bb_clip="xclip -selection clipboard"
    elif [ -n "${DISPLAY:-}" ] && command -v xsel >/dev/null 2>&1; then
        _bb_clip="xsel --clipboard --input"
    elif command -v pbcopy >/dev/null 2>&1; then
        _bb_clip="pbcopy"
    fi

    echo "the build as a text: $_bb_out ($(($(wc -c <"$_bb_out") / 1024)) KB)"

    # shellcheck disable=SC2086
    if [ -n "$_bb_clip" ] && $_bb_clip <"$_bb_out" 2>/dev/null; then
        echo "It is on the clipboard: paste it in Build on the web page of the control center."
    else
        echo "Choose that file in Build on the web page of the control center, or there: $me --build-take FILE"
    fi
}

# build_take FILE|- - --build-take: the build of a text that --bundle
# made into the builds directory here, as the one to deploy. Its
# signature is checked by each host it is deployed to; here the text has
# to be whole, a build and its signature and nothing else, and not older
# than the build that is here
build_take() {
    # The build itself: its .tar, with its signature next to it
    case "$1" in
    *.tar)
        build_name_ok "${1##*/}" || fail "--build-take: '${1##*/}' is no name of a build (autoupgrade-....tar)"

        if [ ! -f "$1" ] || [ ! -f "$1.sig" ]; then
            fail "--build-take: $1 and its signature $1.sig are both needed"
        fi

        mkdir -p "$stage/take"
        cp "$1" "$1.sig" "$stage/take/"
        build_take_in "${1##*/}"
        return 0
        ;;
    esac

    if [ "$1" = - ]; then
        cat >"$stage/take.in"
    else
        [ -f "$1" ] || fail "--build-take: no file $1"
        cat "$1" >"$stage/take.in"
    fi

    if ! tr -d '\r' <"$stage/take.in" | awk '
        /^-----BEGIN AUTOUPGRADE BUILD-----/ { on = 1; next }
        /^-----END AUTOUPGRADE BUILD-----/ { on = 0; whole = 1 }
        on { print }
        END { exit !whole }' >"$stage/take.text"; then
        fail "--build-take: no whole build there: it starts with -----BEGIN AUTOUPGRADE BUILD----- and ends with -----END AUTOUPGRADE BUILD----- ($me --bundle makes it)"
    fi

    _bt_name=$(sed -n '1s/^name=\([^ ]*\) sum=[0-9]*$/\1/p' "$stage/take.text")
    _bt_sum=$(sed -n '1s/^name=[^ ]* sum=\([0-9]*\)$/\1/p' "$stage/take.text")

    case "$_bt_name" in
    *[!A-Za-z0-9._-]*) _bt_name="" ;;
    esac

    case "$_bt_name" in
    autoupgrade-*.tar) ;;
    *) fail "--build-take: the first line of the build is damaged" ;;
    esac

    sed 1d "$stage/take.text" | tr -d ' \t\n' >"$stage/take.b64"

    if [ "$(cksum <"$stage/take.b64" | cut -d ' ' -f 1)" != "$_bt_sum" ]; then
        fail "--build-take: the build is damaged or cut off (its checksum differs): copy it whole, or take the file"
    fi

    command -v base64 >/dev/null 2>&1 || fail "--build-take needs base64"

    if ! base64 -d <"$stage/take.b64" 2>/dev/null | gzip -dc >"$stage/take.tar" 2>/dev/null; then
        fail "--build-take: the build cannot be unpacked"
    fi

    if [ "$(tar -tf "$stage/take.tar" 2>/dev/null | sort | paste -s -d ' ' -)" != "$_bt_name $_bt_name.sig" ]; then
        fail "--build-take: there is something else in it than a build and its signature"
    fi

    mkdir -p "$stage/take"
    (cd "$stage/take" && tar -xf "$stage/take.tar")
    build_take_in "$_bt_name"
}

# sign_pubkey - the public key builds are signed with: SIGN_PUBKEY, else
# the .pub next to SIGN_KEY; nothing when neither is there
sign_pubkey() {
    _sp_pub=$(deploy_conf_str SIGN_PUBKEY)
    _sp_key=$(deploy_conf_str SIGN_KEY)

    if [ -z "$_sp_pub" ] && [ -n "$_sp_key" ] && [ -f "$_sp_key.pub" ]; then
        _sp_pub=$(pubkey_of "$_sp_key")
    fi

    printf '%s\n' "$_sp_pub" | sed '/^$/d'
}

# build_verify FILE - the signature FILE.sig of the build FILE verifies
# against the key builds are signed with, as a host's gate checks it;
# else the reason on stdout and 1
build_verify() {
    _bv_pub=$(sign_pubkey)

    if [ -z "$_bv_pub" ]; then
        echo "neither SIGN_PUBKEY nor SIGN_KEY (with its .pub) is set in $deploy_conf: no signature can be checked here"
        return 1
    fi

    case "$_bv_pub" in
    *'
'* | *'"'*)
        echo "SIGN_PUBKEY is not one public key"
        return 1
        ;;
    esac

    if ! command -v ssh-keygen >/dev/null 2>&1; then
        echo "ssh-keygen is not here to check the signature (openssh-keygen)"
        return 1
    fi

    printf 'autoupgrade namespaces="autoupgrade-build" %s\n' "$_bv_pub" >"$stage/take.signers"

    if ! ssh-keygen -Y verify -f "$stage/take.signers" -I autoupgrade -n autoupgrade-build \
        -s "$1.sig" <"$1" >/dev/null 2>&1; then
        echo "its signature does not verify against the key builds are signed with (SIGN_PUBKEY or SIGN_KEY)"
        return 1
    fi

    return 0
}

# build_take_in NAME - the build NAME and its signature in $stage/take
# into the builds directory, as the one to deploy; its signature is
# checked first, before anything in it is read. Each host checks it again
build_take_in() {
    _bt_name=$1

    if ! _bt_why=$(build_verify "$stage/take/$_bt_name"); then
        fail "--build-take: $_bt_name is not taken: $_bt_why"
    fi

    # shellcheck disable=SC2046
    set -- $(build_stamp "$stage/take/$_bt_name")

    if [ "$3" = 0 ]; then
        fail "--build-take: $_bt_name is no build of autoupgrade"
    fi

    if (build_current) >/dev/null 2>&1; then
        build_current
        _bt_has=$(build_stamp "$signed_build")

        if [ "${_bt_has##* }" -gt "$3" ]; then
            fail "--build-take: the build here (${signed_build##*/}) was signed later than this one: hosts take no older build"
        fi
    fi

    _bt_dir=$(builds_dir)
    mkdir -p "$_bt_dir"
    mv -f "$stage/take/$_bt_name" "$stage/take/$_bt_name.sig" "$_bt_dir/"
    printf '%s\n' "$_bt_name" >"$_bt_dir/current"
    echo "took the build $_bt_name ($1${2:+, $2}): the one that is deployed from here now; each host checks its signature"
    builds_prune
}

# build_name_ok NAME - NAME is the file name of a build
build_name_ok() {
    case "$1" in
    *[!A-Za-z0-9._-]*) return 1 ;;
    autoupgrade-*.tar) return 0 ;;
    esac

    return 1
}

# build_list - --build-list: every build in the builds directory, the
# newest first: "build NAME VERSION REV STAMP BYTES SIGNED CURRENT", tabs
# between
build_list() {
    _bl_dir=$(builds_dir)
    _bl_cur=$(cat "$_bl_dir/current" 2>/dev/null || true)

    for _bl_f in "$_bl_dir"/autoupgrade-*.tar; do
        [ -f "$_bl_f" ] || continue
        # shellcheck disable=SC2046
        set -- $(build_stamp "$_bl_f")
        _bl_sig=no
        _bl_use=no

        if [ -f "$_bl_f.sig" ]; then
            _bl_sig=yes
        fi

        if [ "${_bl_f##*/}" = "$_bl_cur" ]; then
            _bl_use=yes
        fi

        printf 'build\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${_bl_f##*/}" "$1" "$2" "$3" "$(wc -c <"$_bl_f" | tr -d ' ')" "$_bl_sig" "$_bl_use"
    done | sort -t '	' -k 5,5nr
}

# build_use NAME - --build-use: NAME as the build that is deployed
build_use() {
    build_name_ok "$1" || fail "--build-use: '$1' is no name of a build (autoupgrade-....tar)"
    _bu_dir=$(builds_dir)

    if [ ! -f "$_bu_dir/$1" ] || [ ! -f "$_bu_dir/$1.sig" ]; then
        fail "--build-use: no build $1 with its signature in $_bu_dir"
    fi

    printf '%s\n' "$1" >"$_bu_dir/current"
    # shellcheck disable=SC2046
    set -- "$1" $(build_stamp "$_bu_dir/$1")
    echo "the build $1 ($2, $3) is the one that is deployed from here now (a host that has a build signed later takes no older one)"
}

# build_drop NAME - --build-drop: NAME out of the builds directory; when
# it was the one deployed, the newest that is left is
build_drop() {
    build_name_ok "$1" || fail "--build-drop: '$1' is no name of a build (autoupgrade-....tar)"
    _bd_dir=$(builds_dir)
    [ -f "$_bd_dir/$1" ] || fail "--build-drop: no build $1 in $_bd_dir"
    rm -f "$_bd_dir/$1" "$_bd_dir/$1.sig" "$_bd_dir/${1%.tar}.aubuild"

    if [ "$(cat "$_bd_dir/current" 2>/dev/null || true)" != "$1" ]; then
        echo "removed the build $1"
        return 0
    fi

    _bd_next=$(build_list | awk -F '\t' '$7 == "yes" { print $2; exit }')

    if [ -n "$_bd_next" ]; then
        printf '%s\n' "$_bd_next" >"$_bd_dir/current"
        echo "removed the build $1; $_bd_next is the one that is deployed from here now"
    else
        rm -f "$_bd_dir/current"
        echo "removed the build $1; no signed build is left here"
    fi
}

# build_current - the newest signed build here, in signed_build; fails
# when there is none
build_current() {
    _bc_dir=$(builds_dir)
    signed_build=""

    if [ -s "$_bc_dir/current" ]; then
        read -r _bc_name <"$_bc_dir/current" || true

        case "$_bc_name" in
        autoupgrade-*.tar)
            if [ -f "$_bc_dir/$_bc_name" ] && [ -f "$_bc_dir/$_bc_name.sig" ]; then
                signed_build="$_bc_dir/$_bc_name"
            fi
            ;;
        esac
    fi

    if [ -z "$signed_build" ]; then
        fail "no signed build in $_bc_dir: --publish from where builds are signed puts one there, or --bundle there and Build on the web page here"
    fi
}

# pubkey_of FILE-OR-TEXT - one public key line: of a private key's .pub
# file, of a .pub file, or the text itself
pubkey_of() {
    if [ -f "$1.pub" ]; then
        head -n 1 "$1.pub"
    elif [ -f "$1" ]; then
        head -n 1 "$1"
    else
        printf '%s\n' "$1"
    fi
}

# activation_text NAME ADDRESS PORT USER HOSTKEY - the line a control
# center takes with --activate: what it needs to reach a host that was
# set up with --gate. Its last word is a checksum of the rest
activation_text() {
    _at="au-host v=1 name=$1 addr=$2 port=${3:-22} user=$4 hostkey=$5"
    printf '%s sum=%s\n' "$_at" "$(printf '%s' "$_at" | cksum | cut -d ' ' -f 1)"
}

# host_key_name - the name ssh looks the key of the resolved host up by:
# its name when the address can vary (a jump host, two routes), else its
# address, with the port when it is not 22
host_key_name() {
    if [ -n "$h_via" ]; then
        host_key_alias
    elif [ -n "$h_dest2" ]; then
        printf '%s' "$h_name"
    elif [ -n "$h_port" ] && [ "$h_port" != 22 ]; then
        printf '[%s]:%s' "${h_dest#*@}" "$h_port"
    else
        printf '%s' "${h_dest#*@}"
    fi
}

# known_host_keys NAME - the host keys known_hosts here has for NAME, a line
# each: type, key. Hashed entries too, where ssh-keygen is there
known_host_keys() {
    _kk_file=${HOME:-.}/.ssh/known_hosts
    [ -f "$_kk_file" ] || return 0

    if command -v ssh-keygen >/dev/null 2>&1; then
        ssh-keygen -F "$1" -f "$_kk_file" 2>/dev/null | awk '!/^[#@]/ && NF >= 3 { print $2, $3 }'
    else
        awk -v n="$1" '
            /^[#@|]/ || NF < 3 { next }
            {
                k = split($1, a, ",")
                for (i = 1; i <= k; i++)
                    if (a[i] == n) {
                        print $2, $3
                        break
                    }
            }' "$_kk_file"
    fi | awk '!seen[$0]++'
}

# key_fingerprint KEY - SHA256:... of a key (its base64), as ssh-keygen -l
# shows it
key_fingerprint() {
    _kf_hex=$(printf '%s' "$1" | base64 -d 2>/dev/null | sha256sum | cut -d ' ' -f 1)
    _kf_oct=$(printf '%s' "$_kf_hex" | awk '{
        for (i = 1; i < length($0); i += 2)
            printf "\\%03o", (index("0123456789abcdef", substr($0, i, 1)) - 1) * 16 + index("0123456789abcdef", substr($0, i + 1, 1)) - 1
    }')
    # shellcheck disable=SC2059
    printf 'SHA256:%s' "$(printf "$_kf_oct" | base64 | tr -d '=\n')"
}

# host_key_look NAME - the keys the host shows now, and those known for it
# here: hk_as (the name they are kept under), hk_state (known, unknown or
# changed), $stage/hk.scan and $stage/hk.known (a line each: type, key)
host_key_look() {
    host_resolve "$1"
    command -v ssh-keyscan >/dev/null 2>&1 || fail "ssh-keyscan is needed here (openssh-client)"
    hk_as=$(host_key_name)
    : >"$stage/hk.scan"
    _hk_tried=""

    # Each route without a jump host, the usual one first (alt= is the
    # same host, so its key is the same)
    for _hk_route in $(route_names); do
        route_use "$_hk_route"

        if [ -z "$h_dest" ] || [ -n "$h_via" ] || [ -s "$stage/hk.scan" ]; then
            continue
        fi

        _hk_tried="$_hk_tried${_hk_tried:+, }${h_dest#*@}"
        ssh-keyscan -T 10 -p "${h_port:-22}" -t ed25519,ecdsa,rsa "${h_dest#*@}" 2>/dev/null |
            awk '!/^#/ && NF >= 3 { print $2, $3 }' | awk '!seen[$0]++' >"$stage/hk.scan"
        hk_dest=$h_dest
    done

    # Then each route behind a jump host, through its forward
    for _hk_route in $(route_names); do
        route_use "$_hk_route"

        if [ -z "$h_dest" ] || [ -z "$h_via" ] || [ -s "$stage/hk.scan" ]; then
            continue
        fi

        _hk_tried="$_hk_tried${_hk_tried:+, }${h_dest#*@} via ${h_via#*@}"

        if tunnel_open 2>/dev/null; then
            ssh-keyscan -T 10 -p "$tunnel_port" -t ed25519,ecdsa,rsa 127.0.0.1 2>/dev/null |
                awk '!/^#/ && NF >= 3 { print $2, $3 }' | awk '!seen[$0]++' >"$stage/hk.scan"
            hk_dest=$h_dest
        fi

        tunnel_close "$h_name"
    done

    route_use primary

    known_host_keys "$hk_as" >"$stage/hk.known"
    [ -s "$stage/hk.scan" ] || fail "$h_name ($_hk_tried port ${h_port:-22}) shows no host key: it does not answer, no sshd listens there, or its jump host does not let this through"
    h_dest=$hk_dest

    if [ ! -s "$stage/hk.known" ]; then
        hk_state=unknown
    elif grep -qxF -f "$stage/hk.known" "$stage/hk.scan"; then
        hk_state=known
    else
        hk_state=changed
    fi
}

# host_key_scan_show NAME - --host-key-scan: what host_key_look found, as
# lines of fields with tabs between: as, state, then key TYPE FINGERPRINT
# scanned|known
host_key_scan_show() {
    host_key_look "$1"
    printf 'as\t%s\nstate\t%s\naddress\t%s\nport\t%s\n' "$hk_as" "$hk_state" "${h_dest#*@}" "${h_port:-22}"

    for _hs_f in scan known; do

        while read -r _hs_type _hs_key; do
            printf 'key\t%s\t%s\t%s\n' "$_hs_type" "$(key_fingerprint "$_hs_key")" "$_hs_f"
        done <"$stage/hk.$_hs_f"
    done

    # The key to pass on to a control center: the one known here, else
    # the one the host shows; none when they differ
    case "$hk_state" in
    known) _hs_from=known ;;
    unknown) _hs_from=scan ;;
    *)
        echo
        echo "The host shows another key than the one known here: nothing to pass on before that is cleared up."
        return 0
        ;;
    esac

    _hs_pick=$(awk '$1 == "ssh-ed25519" { print; f = 1; exit } { l[NR] = $0 } END { if (!f && NR) print l[1] }' "$stage/hk.$_hs_from")
    _hs_text=$(key_text "$hk_as" "${_hs_pick%% *}" "${_hs_pick#* }")
    echo

    if [ "$hk_state" = known ]; then
        echo "To trust this key (${_hs_pick%% *} $(key_fingerprint "${_hs_pick#* }"), the one known here) on a control center, paste one of these there."
    else
        echo "This key (${_hs_pick%% *} $(key_fingerprint "${_hs_pick#* }")) is not known here either: compare it before you pass it on. Then paste one of these on the control center."
    fi

    echo "In its terminal:"
    echo "autoupgrade-deploy --activate '$_hs_text'"
    echo "On its web page, Host keys, Add hosts and keys by their texts:"
    echo "$_hs_text"
}

# key_text AS TYPE KEY - a host key alone as a text for --activate: the
# name ssh looks it up by, the key, a checksum
key_text() {
    _kt="au-key v=1 as=$1 hostkey=$2:$3"
    printf '%s sum=%s' "$_kt" "$(printf '%s' "$_kt" | cksum | cut -d ' ' -f 1)"
}

# key_take TEXT - the key of an au-key text into known_hosts under its
# name; never next to another key of that kind for the same name
key_take() {
    _ky_body=${1% sum=*}
    _ky_sum=${1##* sum=}

    if [ "$(printf '%s' "$_ky_body" | cksum | cut -d ' ' -f 1)" != "$_ky_sum" ]; then
        fail "--activate: the text of a host key is damaged (its checksum does not fit): copy it again"
    fi

    _ky_as=""
    _ky_key=""

    for _ky_w in $_ky_body; do
        case "$_ky_w" in
        as=*) _ky_as=${_ky_w#as=} ;;
        hostkey=*) _ky_key=${_ky_w#hostkey=} ;;
        esac
    done

    case "$_ky_as" in
    "" | *[!A-Za-z0-9._:\[\]-]*) fail "--activate: the text of a host key names no host" ;;
    esac

    case "${_ky_key%%:*}" in
    ssh-* | ecdsa-*) ;;
    *) fail "--activate: the text of a host key has no key" ;;
    esac

    case "${_ky_key#*:}" in
    "" | *[!A-Za-z0-9+/=]*) fail "--activate: the host key in the text is damaged" ;;
    esac

    _ky_kh=${HOME:-.}/.ssh/known_hosts
    _ky_fp=$(key_fingerprint "${_ky_key#*:}")

    if known_host_keys "$_ky_as" | grep -qxF "${_ky_key%%:*} ${_ky_key#*:}"; then
        echo "the key of $_ky_as (${_ky_key%%:*} $_ky_fp) is known here already"
        return 0
    fi

    if known_host_keys "$_ky_as" | grep -q "^${_ky_key%%:*} "; then
        fail "another ${_ky_key%%:*} key is known here for $_ky_as: not taken. When the change is expected: ssh-keygen -R '$_ky_as', then again"
    fi

    mkdir -p "${_ky_kh%/*}"
    chmod 700 "${_ky_kh%/*}" 2>/dev/null || true
    printf '%s %s %s\n' "$_ky_as" "${_ky_key%%:*}" "${_ky_key#*:}" >>"$_ky_kh"
    echo "the key of $_ky_as (${_ky_key%%:*} $_ky_fp) is trusted here now, kept in $_ky_kh"
}

# trust_host_key NAME FINGERPRINT - the key with that fingerprint, as the
# host shows it now, into known_hosts; not when a key is known for it
# already
trust_host_key() {
    case "$2" in
    SHA256:?*) ;;
    *) fail "--host-key-trust: the fingerprint is SHA256:... (--host-key-scan shows it)" ;;
    esac

    host_key_look "$1"

    case "$hk_state" in
    known)
        echo "$h_name: its key is known here already ($hk_as)"
        return 0
        ;;
    changed)
        fail "$h_name shows another key than the one known here for $hk_as: not taken. When that is expected (the host was installed anew), here as $(id -un): ssh-keygen -R '$hk_as', then compare and trust the new one"
        ;;
    esac

    _ht_line=""

    while read -r _ht_type _ht_key; do

        if [ "$(key_fingerprint "$_ht_key")" = "$2" ]; then
            _ht_line="$hk_as $_ht_type $_ht_key"
        fi
    done <"$stage/hk.scan"

    [ -n "$_ht_line" ] || fail "$h_name does not show a key with the fingerprint $2 (any more): look again"
    _ht_file=${HOME:-.}/.ssh/known_hosts
    mkdir -p "${_ht_file%/*}"
    chmod 700 "${_ht_file%/*}" 2>/dev/null || true
    printf '%s\n' "$_ht_line" >>"$_ht_file"
    echo "$h_name: its key $2 is trusted here now, kept under $hk_as in $_ht_file"
}

# host_keys_check NAME... - --host-key-check: every host looked at at
# once; per host a line "host NAME STATE AS WHY" (STATE known, unknown,
# changed or none, WHY what kept it from being looked at), then its keys
# as "key NAME TYPE FINGERPRINT scan|known"; tabs between the fields
host_keys_check() {
    _hc_i=0
    _hc_top=$stage

    for _hc_h in "$@"; do
        _hc_i=$((_hc_i + 1))
        mkdir -p "$_hc_top/hc.$_hc_i"
        host_key_check_one "$_hc_top/hc.$_hc_i" "$_hc_h" >"$_hc_top/hc.$_hc_i.out" &
    done

    wait
    _hc_n=1

    while [ "$_hc_n" -le "$_hc_i" ]; do
        cat "$_hc_top/hc.$_hc_n.out"
        _hc_n=$((_hc_n + 1))
    done
}

# host_key_check_one DIR NAME - the lines of host_keys_check for one
# host, with DIR as its stage (run in the background)
# shellcheck disable=SC2317,SC2329
host_key_check_one() {
    stage=$1

    # What the host shows; what stopped it is in why
    if ! (
        host_key_look "$2"
        printf 'host\t%s\t%s\t%s\t\n' "$h_name" "$hk_state" "$hk_as"
        host_keys_lines "$h_name"
    ) 2>"$stage/why"; then
        host_resolve "$2" 2>/dev/null || h_name=$2
        _ho_as=$(host_key_name 2>/dev/null)
        printf 'host\t%s\tnone\t%s\t%s\n' "$h_name" "$_ho_as" "$(sed 's/^[a-z.-]*: //' "$stage/why" | tail -n 1)"
        : >"$stage/hk.scan"
        known_host_keys "$_ho_as" >"$stage/hk.known" 2>/dev/null || true
        host_keys_lines "$h_name"
    fi
}

# host_keys_lines NAME - the keys in $stage/hk.scan and hk.known as
# lines "key NAME TYPE FINGERPRINT scan|known"
host_keys_lines() {
    for _hl_f in scan known; do

        while read -r _hl_type _hl_key; do
            printf 'key\t%s\t%s\t%s\t%s\n' "$1" "$_hl_type" "$(key_fingerprint "$_hl_key")" "$_hl_f"
        done <"$stage/hk.$_hl_f"
    done
}

# keys_refresh [ADDED] - after host keys were taken: the hosts the status
# cache has as not reached for want of a host key, and the hosts of the
# file ADDED (added just now), asked again in the background, a run of
# the overview, so that what it shows of them is not the old answer
# (DEPLOY_KEYS_REFRESH=no: not by itself)
keys_refresh() {
    status_used || return 0
    [ "${DEPLOY_KEYS_REFRESH:-yes}" != no ] || return 0
    _kr=$(
        {
            cat "${1:-/dev/null}" 2>/dev/null
            awk -F '\t' '$3 == "unreachable" && $8 ~ /host key/ { print $1 }' "$(status_file)" 2>/dev/null
        } | sort -u | grep -v '^$' | tr '\n' ' ' | sed 's/ $//'
    ) || true

    if [ -n "$_kr" ]; then
        # shellcheck disable=SC2086
        bg_start "$top/tools/deploy.sh" --refresh $_kr
        echo "asked again now, in the background (run $_cbg_id): $_kr"
    fi
}

# trust_host_keys - --host-key-trust -: pairs of a host and a fingerprint
# from standard input, a line each, every one taken as trust_host_key
# takes it; fails when one is not taken
trust_host_keys() {
    _th_bad=0

    while read -r _th_h _th_fp _; do
        [ -n "$_th_h" ] || continue
        (trust_host_key "$_th_h" "$_th_fp") 2>&1 || _th_bad=$((_th_bad + 1))
    done

    [ "$_th_bad" = 0 ]
}

# host_keys_export NAME... - --host-keys: a text for --activate per host,
# with the key known_hosts here has for it (ed25519 first); a comment
# line for a host without one
host_keys_export() {
    _hx_n=0

    for _hx_h in "$@"; do
        host_resolve "$_hx_h"
        _hx_as=$(host_key_name)
        _hx_key=$(known_host_keys "$_hx_as" | awk '$1 == "ssh-ed25519" { print; f = 1; exit } { l[NR] = $0 } END { if (!f && NR) print l[1] }')

        if [ -z "$_hx_key" ]; then
            echo "# $h_name: no host key for $_hx_as in known_hosts here"
            continue
        fi

        _hx_text="au-host v=1 name=$h_name addr=${h_dest#*@} port=${h_port:-22} user=${h_gate_user:-$(gate_user_default)} hostkey=${_hx_key%% *}:${_hx_key#* }"

        # Kept under the name where the address can vary
        case "$_hx_as" in
        "${h_dest#*@}" | "[${h_dest#*@}]:${h_port:-22}") ;;
        *) _hx_text="$_hx_text as=$_hx_as" ;;
        esac

        printf '%s sum=%s\n' "$_hx_text" "$(printf '%s' "$_hx_text" | cksum | cut -d ' ' -f 1)"
        _hx_n=$((_hx_n + 1))
    done

    # The jump hosts that are no hosts of the hosts file (routers): their
    # keys alone
    for _hx_j in $(jumps_outside); do
        _hx_as=${_hx_j#*@}

        case "$_hx_as" in
        *:*) _hx_as="[${_hx_as%:*}]:${_hx_as##*:}" ;;
        esac

        _hx_key=$(known_host_keys "$_hx_as" | awk '$1 == "ssh-ed25519" { print; f = 1; exit } { l[NR] = $0 } END { if (!f && NR) print l[1] }')

        if [ -z "$_hx_key" ]; then
            echo "# $_hx_as (a jump host): no host key for it in known_hosts here"
        else
            key_text "$_hx_as" "${_hx_key%% *}" "${_hx_key#* }"
            echo
        fi
    done

    echo "# $_hx_n of $# host(s); on the control center: $me --activate - (paste, then Ctrl-D), or Add hosts in the web page" >&2
}

# activate TEXT - add the host of an activation text to the hosts file,
# its ssh host key to known_hosts. A host that is in the hosts file
# already (a copy of the hosts file of where it was deployed from) keeps
# its line when the address is the same
activate() {
    _ac=$(printf '%s' "$1" | tr -s ' \t\r\n' ' ' | sed 's/^ //; s/ $//')

    case "$_ac" in
    "au-host v=1 "*" sum="*) ;;
    *) fail "--activate: not a text of --gate (it starts with au-host v=1)" ;;
    esac

    _ac_body=${_ac% sum=*}
    _ac_sum=${_ac##* sum=}

    if [ "$(printf '%s' "$_ac_body" | cksum | cut -d ' ' -f 1)" != "$_ac_sum" ]; then
        fail "--activate: the text is damaged (its checksum does not fit): copy it again"
    fi

    _ac_name=""
    _ac_addr=""
    _ac_port=22
    _ac_user=""
    _ac_hostkey=""
    _ac_as=""

    for _ac_w in $_ac_body; do

        case "$_ac_w" in
        name=*) _ac_name=${_ac_w#name=} ;;
        addr=*) _ac_addr=${_ac_w#addr=} ;;
        port=*) _ac_port=${_ac_w#port=} ;;
        user=*) _ac_user=${_ac_w#user=} ;;
        hostkey=*) _ac_hostkey=${_ac_w#hostkey=} ;;
        as=*) _ac_as=${_ac_w#as=} ;;
        esac
    done

    case "$_ac_name" in
    '' | *[!A-Za-z0-9._-]*) fail "--activate: no usable name in the text" ;;
    esac

    case "$_ac_addr" in
    '' | *[!A-Za-z0-9.:_-]*) fail "--activate: no usable address in the text" ;;
    esac

    case "$_ac_port" in
    '' | *[!0-9]*) fail "--activate: no usable port in the text" ;;
    esac

    case "$_ac_user" in
    '' | *[!a-z0-9_-]*) fail "--activate: no usable user in the text" ;;
    esac

    case "$_ac_as" in
    *[!A-Za-z0-9._:\[\]-]*) fail "--activate: no usable name for the host key in the text" ;;
    esac

    case "$_ac_hostkey" in
    ssh-*:* | ecdsa-*:*) ;;
    *) fail "--activate: no ssh host key in the text" ;;
    esac

    case "${_ac_hostkey#*:}" in
    *[!A-Za-z0-9+/=]*) fail "--activate: the ssh host key in the text is damaged" ;;
    esac

    _ac_file=$(hosts_file)
    mkdir -p "${_ac_file%/*}"

    _ac_known=0

    if [ -n "$(hosts_scan keys | awk -F '\t' -v n="$_ac_name" '$2 == n || $3 == n')" ]; then
        _ac_has=$( (host_resolve "$_ac_name" && printf '%s %s' "${h_dest#*@}" "${h_port:-22}") 2>/dev/null) || _ac_has=""

        if [ "$_ac_has" != "$_ac_addr $_ac_port" ]; then
            fail "$_ac_name is in $_ac_file already, with another address (${_ac_has:-none of its own}): --rename gives it another name there"
        fi

        _ac_known=1
    else
        _ac_line="$_ac_name $_ac_addr"

        if [ "$_ac_port" != 22 ]; then
            _ac_line="$_ac_line port=$_ac_port"
        fi

        if [ "$_ac_user" != "$(gate_user_default)" ]; then
            _ac_line="$_ac_line gate-user=$_ac_user"
        fi

        printf '%s\n' "$_ac_line" >>"$_ac_file"
        hosts_tidy_file >/dev/null 2>&1 || true
    fi

    # The host key, under the name ssh looks it up by with the line of
    # the host here (which may differ from the line where the text was
    # made), and under the name it was kept by there (as=) as well
    _ac_kh=${HOME:-.}/.ssh/known_hosts
    _ac_at=$( (host_resolve "$_ac_name" && host_key_name) 2>/dev/null) || _ac_at=""

    if [ -z "$_ac_at" ]; then
        _ac_at=$_ac_addr

        if [ "$_ac_port" != 22 ]; then
            _ac_at="[$_ac_addr]:$_ac_port"
        fi
    fi

    mkdir -p "${_ac_kh%/*}"
    chmod 700 "${_ac_kh%/*}" 2>/dev/null || true

    for _ac_n in "$_ac_at" ${_ac_as:+"$_ac_as"}; do
        _ac_entry="$_ac_n ${_ac_hostkey%%:*} ${_ac_hostkey#*:}"

        if ! grep -qxF "$_ac_entry" "$_ac_kh" 2>/dev/null; then
            printf '%s\n' "$_ac_entry" >>"$_ac_kh"
        fi
    done

    if [ "$_ac_known" = 1 ]; then
        echo "$_ac_name is in $_ac_file already: its line stays, its ssh host key is in $_ac_kh"
    else
        echo "$_ac_name ($_ac_addr, user $_ac_user) added to $_ac_file, its ssh host key to $_ac_kh"
        echo "$_ac_name" >>"$stage/activate.added"
    fi
}

# backup_warn - days after which a host's last backup shows yellow in the
# overview (BACKUP_WARN_DAYS, 7; 0 never)
backup_warn() {
    _bw_n=$(deploy_conf_get BACKUP_WARN_DAYS)
    printf '%s' "${_bw_n:-7}"
}

# backup_dirs - the key of each host of the hosts file, the directory of
# its backups under BACKUP_DIR (HOST/self, HOST/vm/NAME), and where 0.9.64
# kept a guest's (NAME-ON); kept in $stage while the hosts file is the
# same
# shellcheck disable=SC2317,SC2329
backup_dirs() {
    _bd_sum=$({ cat "$(hosts_file)"; centers_dirs; } 2>/dev/null | cksum)

    if [ "$(head -n 1 "$stage/backup.dirs" 2>/dev/null)" != "#$_bd_sum" ]; then
        # Jobs that run side by side each write their own, then put it in
        _bd_new=$(mktemp "$stage/backup.dirs.XXXXXX")
        { echo "#$_bd_sum"; hosts_scan dirs; centers_dirs; } >"$_bd_new" 2>/dev/null
        mv -f "$_bd_new" "$stage/backup.dirs"
    fi

    sed 1d "$stage/backup.dirs"
}

# backup_host_dir NAME - the directory of the host NAME in the tree of
# backups: its runs (STAMP/, each a whole backup), latest, and .parts.
# A name that is not a key of the hosts file is a host of its own
# shellcheck disable=SC2317,SC2329
backup_host_dir() {
    _bhd_d=$(backup_dirs | awk -F '\t' -v k="$1" '$1 == k { print $2; exit }')

    if [ -z "$_bhd_d" ]; then
        _bhd_d="$(printf '%s' "$1" | tr -c 'A-Za-z0-9._@-' '_')/self"
    fi

    printf '%s/%s' "$(backup_dir)" "$_bhd_d"
}

# backup_store NAME - state/ in the directory of the host NAME: what is
# known of its backups (the state of each part, its preset, what the last
# look found); a part fetched now waits there until its run is made. The
# backups themselves are only in the runs. Kept by 0.9.64 and before
# (NAME/, NAME-ON/) or in .parts (0.9.65 to 0.9.67): moved there once
# shellcheck disable=SC2317,SC2329
backup_store() {
    _bs_hd=$(backup_host_dir "$1")

    if [ ! -d "$_bs_hd/state" ]; then
        backup_migrate "$1" "$_bs_hd"
    fi

    printf '%s/state' "$_bs_hd"
}

# backup_old DIR - true when DIR holds backups as 0.9.64 and before kept
# them: its state, files and parts at the top, no runs
# shellcheck disable=SC2317,SC2329
backup_old() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ ! -d "$1/self" ] && [ ! -d "$1/.parts" ] && [ ! -d "$1/state" ] &&
        { [ -f "$1/state" ] || [ -d "$1/medium" ] || [ -d "$1/volumes" ] || [ -d "$1/extra" ]; }
}

# state_purge STATE - the copies that waited in STATE for their run go:
# they are in the run now
# shellcheck disable=SC2317,SC2329
state_purge() {
    rm -f "$1"/[0-9]*[0-9].*.gz "$1"/.incoming "$1"/.sums "$1"/.migrated
    rm -rf "$1"/medium/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9]* "$1"/medium/.incoming*
    rm -f "$1"/volumes/*/[0-9]*[0-9].*.gz "$1"/volumes/*/.incoming "$1"/extra/*/[0-9]*[0-9].*.gz "$1"/extra/*/.incoming
}

# backup_migrate NAME HOSTDIR - what is kept of NAME as before, into
# HOSTDIR/state: .parts of 0.9.65 to 0.9.67 (its copies are in the runs
# already), or the directory of 0.9.64 and before (under its key, NAME-ON
# for a guest), made runs: one for each of its newest system backups (as
# many as it keeps), with the newest copy of each other part taken before
# the next one
# shellcheck disable=SC2317,SC2329
backup_migrate() {
    if [ -d "$2/.parts" ] && [ ! -L "$2/.parts" ]; then
        mv "$2/.parts" "$2/state" && state_purge "$2/state"
        return 0
    fi

    _bmg_base=$(backup_dir)
    _bmg_k=$(printf '%s' "$1" | tr -c 'A-Za-z0-9._@-' '_')
    _bmg_o=$(backup_dirs | awk -F '\t' -v k="$1" '$1 == k { print $3; exit }')
    _bmg_from=""

    for _bmg_c in "$_bmg_k" $_bmg_o; do

        if backup_old "$_bmg_base/$_bmg_c"; then
            _bmg_from=$_bmg_base/$_bmg_c
            break
        fi
    done

    [ -n "$_bmg_from" ] || return 0

    # Into a place of its own first: the host may be its own parent
    # (NAME/ becomes NAME/self/state)
    _bmg_tmp="$_bmg_base/.moving.$$"
    mv "$_bmg_from" "$_bmg_tmp" 2>/dev/null || return 0
    mkdir -p "$2"
    _bmg_top=${2#"$_bmg_base"/}
    chmod 700 "$2" "$_bmg_base/${_bmg_top%%/*}" 2>/dev/null || true
    mv "$_bmg_tmp" "$2/state" || return 0
    chmod 700 "$2/state"

    # Its parts, all taken before
    {
        if [ -f "$2/state/state" ]; then
            printf 'system\tmigrated\t\n'
        fi

        if [ -f "$2/state/medium/state" ]; then
            printf 'medium\tmigrated\t\n'
        fi

        for _bmg_s in "$2/state/volumes"/*/state "$2/state/extra"/*/state; do

            if [ -f "$_bmg_s" ]; then
                _bmg_v=$(backup_state "${_bmg_s%/state}" vol)
                _bmg_p=$(backup_state "${_bmg_s%/state}" path)

                if [ -n "$_bmg_v" ]; then
                    printf 'volume:%s\tmigrated\t\n' "$_bmg_v"
                elif [ -n "$_bmg_p" ]; then
                    printf 'path:%s\tmigrated\t\n' "$_bmg_p"
                fi
            fi
        done
    } >"$2/state/.migrated"

    # A run for each system backup kept, with the copies of the other parts
    # taken before the next one (in the same backup then); none: one of
    # what there is
    _bmg_n=0
    _bmg_next=""

    for _bmg_f in $(backup_files "$2/state"); do
        _bmg_n=$((_bmg_n + 1))

        if [ "$_bmg_n" -gt "$(host_keep "$2/state")" ]; then
            break
        fi

        run_make "$1" "$2" "${_bmg_f%%.*}" "$2/state/.migrated" "$_bmg_next" >/dev/null
        _bmg_next=${_bmg_f%%.*}
    done

    if [ "$_bmg_n" = 0 ] && [ -n "$(find "$2/state" -type f -name '[0-9]*' 2>/dev/null | head -n 1)" ]; then
        run_make "$1" "$2" "$(date -u +%Y%m%d-%H%M%S)" "$2/state/.migrated" "" >/dev/null
    fi

    state_purge "$2/state"
}

# backup_runs HOSTDIR - the runs of a host, the newest first
# shellcheck disable=SC2317,SC2329
backup_runs() {
    for _br_d in "$1"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]*; do

        if [ -d "$_br_d" ] && [ -f "$_br_d/MANIFEST" ]; then
            printf '%s\n' "${_br_d##*/}"
        fi
    done | sort -r
}

# host_keep STORE - how many runs of a host are kept: --keep=HOST:N, its
# preset ("keep N"), else BACKUP_KEEP (3)
# shellcheck disable=SC2317,SC2329
host_keep() {
    _hk_n=""

    if [ -n "${backup_keep_for:-}" ] && [ -n "${h_name:-}" ]; then
        _hk_n=$(printf '%s\n' "$backup_keep_for" | tr ',' '\n' | awk -F : -v h="$h_name" '$1 == h { n = $2 } END { print n }')
    fi

    if [ -z "$_hk_n" ] && [ -f "$1/preset" ]; then
        _hk_n=$(awk '$1 == "keep" { n = $2 } END { print n }' "$1/preset")
    fi

    case "$_hk_n" in
    '' | *[!0-9]* | 0 | ?????*) backup_keep ;;
    *) printf '%s' "$_hk_n" ;;
    esac
}

# part_done DIR PART DONE [NOTE] - what this backup did with one part of
# the host (system, medium, volume:VG/LV, path:/PATH), for the MANIFEST of
# its run: new, unchanged, not due, left out, not taken, cannot, failed
# shellcheck disable=SC2317,SC2329
part_done() {
    printf '%s\t%s\t%s\n' "$2" "$3" "$(printf '%s' "${4:-}" | tr '\t\n' '  ')" >>"$1/parts"
}

# part_name STATE PART - the name of a part in a run, and the start of it
# for the parts whose name ends in what the copy is (system.tar.gz or
# system.apkovl.tar.gz, volumes/VG__LV.FS.ptcl.gz): NAME<TAB>START
# shellcheck disable=SC2317,SC2329
part_name() {
    case "$2" in
    system) printf '%s\t%s\n' system system. ;;
    medium) printf '%s\t%s\n' medium/ medium/ ;;
    volume:*)
        _pn_d=$(volume_dir "$1" "${2#volume:}")
        printf '%s\t%s\n' "volumes/${_pn_d##*/}" "volumes/${_pn_d##*/}."
        ;;
    path:*)
        _pn_d=$(extra_dir "$1" "${2#path:}")
        printf '%s\t%s\n' "extra/${_pn_d##*/}.tar.gz" "extra/${_pn_d##*/}.tar.gz"
        ;;
    esac
}

# part_new STATE PART BEFORE - the copy of a part fetched into STATE (the
# newest older than BEFORE, a stamp, when given) and its name in a run, a
# tab between; nothing when there is none
# shellcheck disable=SC2317,SC2329
part_new() {
    _pw_f=""

    case "$2" in
    system)
        _pw_f=$(backup_files "$1" | awk -v l="$3" 'l == "" || substr($0, 1, 15) < l { print; exit }')
        [ -z "$_pw_f" ] || printf '%s\t%s\n' "$1/$_pw_f" "system.${_pw_f#*.}"
        ;;
    medium)
        _pw_f=$(medium_dirs "$1/medium" | awk -v l="$3" 'l == "" || substr($0, 1, 15) < l { print; exit }')
        [ -z "$_pw_f" ] || printf '%s\t%s\n' "$1/medium/$_pw_f" "medium"
        ;;
    volume:*)
        _pw_d=$(volume_dir "$1" "${2#volume:}")
        _pw_f=$(backup_files "$_pw_d" | awk -v l="$3" 'l == "" || substr($0, 1, 15) < l { print; exit }')
        [ -z "$_pw_f" ] || printf '%s\t%s\n' "$_pw_d/$_pw_f" "volumes/${_pw_d##*/}.${_pw_f#*.}"
        ;;
    path:*)
        _pw_d=$(extra_dir "$1" "${2#path:}")
        _pw_f=$(backup_files "$_pw_d" | awk -v l="$3" 'l == "" || substr($0, 1, 15) < l { print; exit }')
        [ -z "$_pw_f" ] || printf '%s\t%s\n' "$_pw_d/$_pw_f" "extra/${_pw_d##*/}.tar.gz"
        ;;
    esac
}

# part_kept HOSTDIR RUN PART - the copy of a part in the run RUN, as its
# MANIFEST has it: NAME<TAB>TAKEN<TAB>SHA256; nothing when it has none
# shellcheck disable=SC2317,SC2329
part_kept() {
    [ -n "$2" ] && [ -f "$1/$2/MANIFEST" ] || return 0
    _pk_start=$(part_name "$1/state" "$3" | cut -f 2)
    awk -F '\t' -v s="$_pk_start" -v run="$1/$2" '
        /^#/ || $1 == "PART" || $3 == "-" { next }
        substr($1, 1, length(s)) == s {
            f = run "/" $1
            sub(/\/$/, "", f)
            if (system("test -e \"" f "\"") == 0) {
                print $1 "\t" $3 "\t" $5
                exit
            }
        }' "$1/$2/MANIFEST"
}

# part_in_latest HOSTDIR PART - true when the newest run of a host has a
# copy of the part (so that what it holds counts: unchanged)
# shellcheck disable=SC2317,SC2329
part_in_latest() {
    [ -n "$(part_kept "$1" "$(backup_runs "$1" | head -n 1)" "$2")" ]
}

# run_make NAME HOSTDIR STAMP PARTS BEFORE - the run STAMP of a host: for
# every part of PARTS (lines PART, DONE, NOTE), what was fetched now (new,
# or migrated: the newest older than BEFORE) moved in, the others hard
# linked from the newest run that has them, so that they take no room
# again; a MANIFEST of what was done with each and the run its copy is
# from, and SHA256SUMS. latest names it; the oldest runs beyond what the
# host keeps go, a copy with the last run that has it. Prints the name
# shellcheck disable=SC2317,SC2329
run_make() {
    _rm_hd=$2
    _rm_st=$_rm_hd/state
    _rm_run=$3
    _rm_n=1
    _rm_prev=$(backup_runs "$_rm_hd" | head -n 1)

    # A run of that name already (two in a second): the next free one
    while [ -e "$_rm_hd/$_rm_run" ]; do
        _rm_run="$3-$_rm_n"
        _rm_n=$((_rm_n + 1))
    done

    _rm_tmp="$_rm_hd/.making.$_rm_run"
    rm -rf "$_rm_tmp"
    mkdir -p "$_rm_tmp" && chmod 700 "$_rm_tmp"
    : >"$_rm_tmp/SHA256SUMS"
    {
        echo "# $1, run $_rm_run (UTC), from $(hostname 2>/dev/null || echo -) with autoupgrade $(cat "$top/VERSION" 2>/dev/null)"
        echo "# Each part as a whole: one not taken now is the very file of the run it was"
        echo "# taken in (a hard link, no room taken twice). DONE: new, unchanged (the host had"
        echo "# nothing new), not due (its days), left out, not taken (as asked), cannot,"
        echo "# failed (the copy before it is here), migrated. sha256sum -c SHA256SUMS checks them"
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' PART DONE TAKEN SIZE SHA256 NOTE
    } >"$_rm_tmp/MANIFEST"

    while IFS='	' read -r _rm_p _rm_done _rm_note; do
        [ -n "$_rm_p" ] || continue
        _rm_src=""
        _rm_name=$(part_name "$_rm_st" "$_rm_p" | cut -f 1)
        _rm_taken=-
        _rm_size=-
        _rm_sha=-

        case "$_rm_done" in
        new | migrated)
            _rm_src=$(part_new "$_rm_st" "$_rm_p" "$5" | cut -f 1)
            _rm_name=$(part_new "$_rm_st" "$_rm_p" "$5" | cut -f 2)
            _rm_taken=$(printf '%s' "${_rm_src##*/}" | cut -c 1-15)
            ;;
        *)
            _rm_k=$(part_kept "$_rm_hd" "$_rm_prev" "$_rm_p")

            if [ -n "$_rm_k" ]; then
                _rm_name=$(printf '%s' "$_rm_k" | cut -f 1)
                _rm_src="$_rm_hd/$_rm_prev/${_rm_name%/}"
                _rm_taken=$(printf '%s' "$_rm_k" | cut -f 2)
                _rm_sha=$(printf '%s' "$_rm_k" | cut -f 3)
            fi
            ;;
        esac

        _rm_name=${_rm_name%/}

        if [ -n "$_rm_src" ] && [ -d "$_rm_src" ]; then
            # A boot medium: every file of it, its own SHA256SUMS too
            (
                cd "$_rm_src" || exit 1
                find . -type d | while IFS= read -r _rm_x; do mkdir -p "$_rm_tmp/$_rm_name/$_rm_x"; done
                find . ! -type d | while IFS= read -r _rm_x; do ln "$_rm_x" "$_rm_tmp/$_rm_name/$_rm_x" 2>/dev/null || cp -p "$_rm_x" "$_rm_tmp/$_rm_name/$_rm_x"; done
            )
            chmod 700 "$_rm_tmp/$_rm_name"
            _rm_size=$(backup_size "$_rm_src/medium.tar")
            _rm_sha=-
            sed -n 's|^\([0-9a-f]*\)  \./|\1  '"$_rm_name"'/|p' "$_rm_src/SHA256SUMS" >>"$_rm_tmp/SHA256SUMS" 2>/dev/null || true
            _rm_name="$_rm_name/"
        elif [ -n "$_rm_src" ] && [ -f "$_rm_src" ]; then
            mkdir -p "$(dirname "$_rm_tmp/$_rm_name")"
            ln "$_rm_src" "$_rm_tmp/$_rm_name" 2>/dev/null || cp -p "$_rm_src" "$_rm_tmp/$_rm_name"
            _rm_size=$(backup_size "$_rm_src")

            case "$_rm_sha" in
            '' | -) _rm_sha=$(backup_sha "$_rm_src") ;;
            esac

            if [ -n "$_rm_sha" ] && [ "$_rm_sha" != - ]; then
                printf '%s  %s\n' "$_rm_sha" "$_rm_name" >>"$_rm_tmp/SHA256SUMS"
            fi
        else
            _rm_note="${_rm_note:+$_rm_note; }no copy"
        fi

        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$_rm_name" "$_rm_done" "$_rm_taken" "$_rm_size" "${_rm_sha:--}" "$_rm_note" >>"$_rm_tmp/MANIFEST"
    done <"$4"

    find "$_rm_tmp" -maxdepth 1 -type d -exec chmod 700 {} +
    chmod 600 "$_rm_tmp/MANIFEST" "$_rm_tmp/SHA256SUMS"
    mv "$_rm_tmp" "$_rm_hd/$_rm_run"
    rm -f "$_rm_hd/latest"
    ln -s "$(backup_runs "$_rm_hd" | head -n 1)" "$_rm_hd/latest" 2>/dev/null || true

    # The runs the host keeps; a copy that no run has any more is gone
    # with the last one that had it
    backup_runs "$_rm_hd" | tail -n +"$(($(host_keep "$_rm_st") + 1))" | while IFS= read -r _rm_old; do
        rm -rf "${_rm_hd:?}/$_rm_old"
    done

    printf '%s' "$_rm_run"
}

# backup_assemble NAME DIR STORE - after the backup of a host: a run of
# it when something new came (or it has none yet), else what this backup
# found is added to the MANIFEST of its newest run. What was fetched into
# state/ is in the run then, and goes from there
# shellcheck disable=SC2317,SC2329
backup_assemble() {
    _ba_hd=${3%/state}
    [ -s "$2/parts" ] || return 0
    _ba_latest=$(backup_runs "$_ba_hd" | head -n 1)

    if grep -q '	new	' "$2/parts" || { [ -z "$_ba_latest" ] && grep -q '^system	' "$2/parts"; }; then
        _ba_run=$(run_make "$1" "$_ba_hd" "${backup_run_stamp:-$(date -u +%Y%m%d-%H%M%S)}" "$2/parts" "")
        echo "==> $1: run $_ba_run, a whole backup ($(awk -F '\t' 'NR > 1 && $2 == "new" { n++ } END { print n + 0 }' "$_ba_hd/$_ba_run/MANIFEST") part(s) new, the others linked): ${_ba_hd#"$(backup_dir)"/}/$_ba_run"
    elif [ -n "$_ba_latest" ]; then
        {
            printf '# %s UTC: looked again, nothing new\n' "$(date -u '+%Y-%m-%d %H:%M')"
            awk -F '\t' '$2 == "failed" { print "#   " $1 " failed: " $3 }' "$2/parts"
        } >>"$_ba_hd/$_ba_latest/MANIFEST"
        echo "==> $1: nothing new, run $_ba_latest is still the newest"
    fi

    state_purge "$3"
    return 0
}

# backup_state DIR KEY - one value of what is known of a host's backups
# (DIR/state): sum, file, kind, size, checked and changed (seconds since
# the epoch), note, error
# shellcheck disable=SC2317,SC2329
backup_state() {
    if [ -f "$1/state" ]; then
        sed -n "s/^$2=//p" "$1/state" | head -n 1
    fi
}

# backup_state_set DIR KEY=VALUE... - these values, the others as they were
# shellcheck disable=SC2317,SC2329
backup_state_set() {
    _bs_f=$1/state
    shift

    {
        for _bs_kv in "$@"; do
            printf '%s' "$_bs_kv" | tr '\n\t' '  '
            echo
        done

        if [ -f "$_bs_f" ]; then
            cat "$_bs_f"
        fi
    } | awk -F = '!seen[$1]++' >"$_bs_f.new"
    mv -f "$_bs_f.new" "$_bs_f"
}

# backup_files DIR - the backups kept in DIR, the newest first
# shellcheck disable=SC2317,SC2329
backup_files() {
    for _bf_f in "$1"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].*; do

        if [ -f "$_bf_f" ]; then
            printf '%s\n' "${_bf_f##*/}"
        fi
    done | sort -r
}

# backup_when FILE - when a backup was fetched, from its name
# shellcheck disable=SC2317,SC2329
backup_when() {
    printf '%s' "$1" | sed 's/^\(....\)\(..\)\(..\)-\(..\)\(..\).*/\1-\2-\3 \4:\5 UTC/'
}

# file_bytes FILE - its size in bytes, without reading it (busybox wc -c
# reads the whole file, which is much for an image that is still coming)
file_bytes() {
    stat -c %s "$1" 2>/dev/null || wc -c <"$1"
}

# backup_size FILE - its size for a reader: 812K, 2.1M
# shellcheck disable=SC2317,SC2329
backup_size() {
    file_bytes "$1" | awk '{
        if ($1 >= 1073741824)
            printf "%.2fG", $1 / 1073741824
        else if ($1 >= 1048576)
            printf "%.1fM", $1 / 1048576
        else if ($1 >= 1024)
            printf "%dK", $1 / 1024
        else
            printf "%dB", $1
    }'
}

# backup_sha FILE - its sha256, nothing when no tool for it is here
# shellcheck disable=SC2317,SC2329
backup_sha() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum <"$1" | awk '{ print $1 }'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 <"$1" | awk '{ print $1 }'
    fi
}

# remote_ssh_code - shell code for the host, the start of the scripts that
# pack files there: what of root's .ssh does not go along. k_cut has it as
# patterns from the root on, k_left the names to tell. A control center
# that is root on the host (KEYS=1) gets all of it. Through the gate KEYS
# is not set, and only the lists go: who may log in, the known hosts and
# the settings of the client. A key of root opens other machines, and a
# web page's machine is to have none
# shellcheck disable=SC2317,SC2329
remote_ssh_code() {
    cat <<'SCRIPT'
k_cut=""
k_left=""
k_dir=root/.ssh
if [ -d "$ROOT/$k_dir" ] && [ ! -L "$ROOT/$k_dir" ]; then

    for k_p in "$ROOT/$k_dir"/* "$ROOT/$k_dir"/.[!.]* "$ROOT/$k_dir"/..?*; do
        k_f=${k_p##*/}
        k_ok=1

        if [ ! -e "$k_p" ] && [ ! -L "$k_p" ]; then
            continue
        fi

        if [ -S "$k_p" ] || [ -p "$k_p" ]; then
            # A connection that is kept open: nothing to back up
            k_ok=0
        elif [ "${KEYS:-0}" != 1 ]; then
            k_ok=0

            case "$k_f" in
            authorized_keys | authorized_keys2 | known_hosts | known_hosts2 | known_hosts.old | config)

                if [ -f "$k_p" ] && ! grep -q 'PRIVATE KEY' "$k_p" 2>/dev/null; then
                    k_ok=1
                fi
                ;;
            esac

            # The public half goes with its key and is not told
            case "$k_ok$k_f" in
            1* | *.pub) ;;
            *) k_left="$k_left $(printf '%s' "$k_f" | tr -c 'A-Za-z0-9._@+-' '?')" ;;
            esac
        fi

        if [ "$k_ok" = 0 ]; then
            # Any other sign in a name matches anything: more is left
            # out then, never less
            k_cut="$k_cut $k_dir/$(printf '%s' "$k_f" | tr -c 'A-Za-z0-9._@+-' '*')"
        fi
    done
fi
SCRIPT
}

# remote_backup_script - shell code for the host, run as root: what
# --backup fetches, as "#" lines (kind, name, sum, note, error) and, after
# "#data", the file itself; "#same" instead when its sum is $LAST, the
# one of the backup already here. $ROOT is a test root
# shellcheck disable=SC2317,SC2329
remote_backup_script() {
    remote_ssh_code
    cat <<'SCRIPT'
b_host=$(head -n 1 "$ROOT/etc/hostname" 2>/dev/null)
if [ -z "$b_host" ]; then
    b_host=$(hostname)
fi
b_paths=$(sed -n 's/^[ \t]*BACKUP_PATHS=//p' "$ROOT/etc/autoupgrade/autoupgrade.conf" 2>/dev/null |
    tail -n 1 | sed "s/^[\"']//; s/[\"'][ \t]*\$//")
b_sum() {
    sha256sum | awk '{ print $1 }'
}
b_diskless=0
# An OpenWrt router: one tar.gz with everything that is this router and no
# other. overlay/upper is all that was ever changed or installed on it
# (without an overlay the whole system but what is in memory), and
# tmp/autoupgrade-backup has: config.tar.gz, the settings as sysupgrade -r
# takes them back; the packages; the layout of the flash; and in flash/ the
# small partitions a factory writes once for each device (calibration of
# the radios, its addresses, the environment of the boot loader), which no
# image has. busybox there has no stat and no find -exec +
if [ "$(sed -n 's/^ID=//p' "$ROOT/etc/os-release" 2>/dev/null | tr -d "\"'")" = openwrt ]; then
    b_gen=tmp/autoupgrade-backup
    b_top=$ROOT/$b_gen
    rm -rf "$b_top"
    mkdir -p "$b_top/flash"
    chmod 700 "$b_top"
    b_note=""
    cp "$ROOT/etc/openwrt_release" "$b_top/release" 2>/dev/null
    { cat "$ROOT/tmp/sysinfo/model"; cat "$ROOT/tmp/sysinfo/board_name"; } >"$b_top/model" 2>/dev/null
    cp "$ROOT/etc/apk/world" "$b_top/packages.manual" 2>/dev/null

    if command -v apk >/dev/null 2>&1; then
        apk list --installed 2>/dev/null | sort >"$b_top/packages"
    elif command -v opkg >/dev/null 2>&1; then
        opkg list-installed 2>/dev/null | sort >"$b_top/packages"
    fi

    cat "$ROOT/proc/mtd" >"$b_top/flash.layout" 2>/dev/null
    cat "$ROOT/proc/partitions" >>"$b_top/flash.layout" 2>/dev/null

    # b_part NAME FILE BYTES - one small partition
    b_total=0
    b_part() {
        case "$1" in
        '' | rootfs* | firmware* | kernel* | ubi | ubi_* | fit | recovery | log) return 0 ;;
        esac

        case "$3" in
        '' | *[!0-9]* | 0) return 0 ;;
        esac

        # At most 4 MB each and 16 MB of all: they wait in memory
        if [ "$3" -gt 4194304 ] || [ $((b_total + $3)) -gt 16777216 ]; then
            return 0
        fi

        b_f=$b_top/flash/$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_').bin

        if cat "$2" >"$b_f" 2>/dev/null; then
            b_total=$((b_total + $3))
        else
            rm -f "$b_f"
            b_note="$b_note; $1 could not be read"
        fi
    }

    # The flash chip: "mtd0: 00100000 00020000 "bl2"", the size in hex
    while read -r b_dev b_hex b_x b_name; do

        case "$b_dev" in
        mtd[0-9]*:)
            b_dev=${b_dev%:}
            b_part "$(printf '%s' "$b_name" | tr -d '"')" "$ROOT/dev/${b_dev}ro" "$((0x$b_hex))"
            ;;
        esac
    done <"$b_top/flash.layout"

    # Volumes inside UBI, and partitions of an eMMC
    for b_d in "$ROOT"/sys/class/ubi/ubi*_*; do

        if [ -f "$b_d/name" ]; then
            b_part "$(cat "$b_d/name")" "$ROOT/dev/${b_d##*/}" "$(cat "$b_d/data_bytes" 2>/dev/null)"
        fi
    done

    for b_d in "$ROOT"/sys/class/block/mmcblk*p*; do

        if [ -f "$b_d/uevent" ]; then
            b_part "$(sed -n 's/^PARTNAME=//p' "$b_d/uevent")" "$ROOT/dev/${b_d##*/}" "$(($(cat "$b_d/size" 2>/dev/null || echo 0) * 512))"
        fi
    done

    if [ -d "$ROOT/overlay/upper" ]; then
        b_list="$b_gen overlay/upper"
    else
        b_list=$b_gen

        for b_d in "$ROOT"/*; do

            case "${b_d##*/}" in
            proc | sys | dev | tmp | run | var | rom | mnt | overlay | lost+found) ;;
            *) b_list="$b_list ${b_d##*/}" ;;
            esac
        done
    fi

    b_new=$(
        cd "$ROOT/" || exit 1
        # shellcheck disable=SC2086
        find $b_list -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r b_f; do
            sha256sum "$b_f" 2>/dev/null
        done | b_sum
    )

    # After the sum: an archive made now is never the same twice
    if ! sysupgrade -b "$b_top/config.tar.gz" >/dev/null 2>&1; then
        rm -rf "$b_top"
        echo "#error sysupgrade -b gave no copy of the settings (is /tmp full?)"
        exit 3
    fi

    echo "#router"
    echo "#kind tar"
    echo "#name tar.gz"
    echo "#sum $b_new"

    if [ -n "$b_note" ]; then
        echo "#note ${b_note#; }"
    fi

    if [ "$LAST" = skip ]; then
        echo "#skipped"
        b_rc=0
    elif [ "$b_new" = "$LAST" ]; then
        echo "#same"
        b_rc=0
    else
        echo "#data"
        # shellcheck disable=SC2086
        tar -C "$ROOT/" -czf - $b_list
        b_rc=$?
    fi

    rm -rf "$b_top"
    exit "$b_rc"
fi
if [ "$(sed -n 's/^ID=//p' "$ROOT/etc/os-release" 2>/dev/null | tr -d '"')" = alpine ] &&
    [ "$(awk '$2 == "/" { t = $3 } END { print t }' "$ROOT/proc/mounts" 2>/dev/null)" = tmpfs ]; then
    b_diskless=1
    echo "#diskless"
fi

# Diskless Alpine: the apkovl of the last lbu commit, as it is (what the
# host boots with), unless BACKUP_PATHS names something else
if [ "$b_diskless" = 1 ] && [ -z "$b_paths" ]; then
    b_media=$(sed -n 's/^[ \t]*LBU_MEDIA=//p' "$ROOT/etc/lbu/lbu.conf" 2>/dev/null | tail -n 1 | tr -d "\"'")
    b_dir=$(sed -n 's/^[ \t]*LBU_BACKUPDIR=//p' "$ROOT/etc/lbu/lbu.conf" 2>/dev/null | tail -n 1 | tr -d "\"'")

    if [ -n "$b_dir" ]; then
        b_dir=$ROOT$b_dir
    elif [ -n "$b_media" ]; then
        b_dir=$ROOT/media/$b_media
    else
        echo "#error LBU_MEDIA is not set in /etc/lbu/lbu.conf"
        exit 3
    fi

    b_find() {
        ls -t "$b_dir/$b_host".apkovl.tar.gz* 2>/dev/null | head -n 1
    }
    b_file=$(b_find)
    b_mounted=0

    # The media is often not mounted between two commits
    if [ -z "$b_file" ] && [ -z "$ROOT" ] && [ -n "$b_media" ] && ! grep -q " /media/$b_media " /proc/mounts &&
        mount -o ro "/media/$b_media" 2>/dev/null; then
        b_mounted=1
        b_file=$(b_find)
    fi

    if [ -z "$b_file" ]; then
        echo "#error no $b_host.apkovl.tar.gz in ${b_dir#"$ROOT"}: has lbu commit run?"
        b_rc=3
    else
        echo "#kind apkovl"
        echo "#name apkovl.tar.gz${b_file##*.apkovl.tar.gz}"
        b_new=$(b_sum <"$b_file")
        echo "#sum $b_new"

        if command -v lbu >/dev/null 2>&1; then
            b_n=$(lbu status 2>/dev/null | grep -c .)

            if [ "${b_n:-0}" -gt 0 ]; then
                echo "#note $b_n change(s) not committed, so not in it: lbu commit"
            fi
        fi

        if [ "$LAST" = skip ]; then
            echo "#skipped"
            b_rc=0
        elif [ "$b_new" = "$LAST" ]; then
            echo "#same"
            b_rc=0
        else
            echo "#data"
            cat "$b_file"
            b_rc=$?
        fi
    fi

    if [ "$b_mounted" = 1 ]; then
        umount "/media/$b_media" 2>/dev/null
    fi

    exit "$b_rc"
fi

# The others: the paths as a tar.gz, with the list of installed packages
b_list=""
b_miss=""
set -f

for b_p in ${b_paths:-/etc}; do
    b_r=${b_p#/}

    case "$b_r" in
    "" | .. | ../* | */../* | */..) b_miss="$b_miss $b_p" ;;
    *)
        if [ -e "$ROOT/$b_r" ] || [ -L "$ROOT/$b_r" ]; then
            b_list="$b_list ${b_r%/}"
        else
            b_miss="$b_miss $b_p"
        fi
        ;;
    esac
done

# Root's .ssh goes along with whatever is named, unless that holds it
b_ssh=0

if [ -d "$ROOT/root/.ssh" ]; then
    b_ssh=1

    for b_p in $b_list; do

        case "$b_p" in
        root | root/.ssh) b_ssh=0 ;;
        esac
    done
fi

if [ "$b_ssh" = 1 ]; then
    b_list="$b_list root/.ssh"
fi

# What is left out, for find and for tar: of root's .ssh (see k_cut), and
# files of Proxmox' cluster filesystem that are only its state (.version,
# .rrd)
b_prune="-path etc/pve/.*"
b_ex=""

if [ -d "$ROOT/etc/pve" ]; then
    b_ex="--exclude=etc/pve/.*"
fi

for b_p in $k_cut; do
    b_prune="$b_prune -o -path $b_p"
    b_ex="$b_ex --exclude=$b_p"
done

set +f

if [ -z "$b_list" ]; then
    echo "#error nothing to back up: not there:$b_miss"
    exit 3
fi

b_gen=run/autoupgrade-backup
rm -rf "$ROOT/$b_gen"
mkdir -p "$ROOT/$b_gen"
chmod 700 "$ROOT/$b_gen"

if [ -d "$ROOT/var/lib/dpkg" ] && command -v dpkg >/dev/null 2>&1; then
    dpkg --admindir="$ROOT/var/lib/dpkg" --get-selections >"$ROOT/$b_gen/packages" 2>/dev/null

    if [ -z "$ROOT" ] && command -v apt-mark >/dev/null 2>&1; then
        apt-mark showmanual >"$ROOT/$b_gen/packages.manual" 2>/dev/null
    fi
elif [ -d "$ROOT/lib/apk/db" ] && command -v apk >/dev/null 2>&1; then
    apk ${ROOT:+--root "$ROOT"} info -v 2>/dev/null | sort >"$ROOT/$b_gen/packages"
elif [ -d "$ROOT/var/lib/pacman" ] && command -v pacman >/dev/null 2>&1; then
    pacman ${ROOT:+-r "$ROOT/"} -Q >"$ROOT/$b_gen/packages" 2>/dev/null
    pacman ${ROOT:+-r "$ROOT/"} -Qqe >"$ROOT/$b_gen/packages.manual" 2>/dev/null
fi

# The keys that are not in it, to know them by: a new one is made after a
# restore, and the old one goes from the lists of the other hosts
if [ -n "$k_left" ]; then
    set -f

    for b_f in $k_left; do
        printf '%s %s\n' "$b_f" "$(ssh-keygen -lf "$ROOT/root/.ssh/$b_f" </dev/null 2>/dev/null)"
    done >"$ROOT/$b_gen/root-ssh.left-out"

    set +f
fi

for b_f in packages packages.manual root-ssh.left-out; do

    if [ -s "$ROOT/$b_gen/$b_f" ]; then
        b_list="$b_list $b_gen/$b_f"
    fi
done

# What it holds: every file's content, and owner, mode and link target of
# everything; times do not count
b_new=$(
    cd "$ROOT/" || exit 1
    set -f
    {
        find $b_list \( $b_prune \) -prune -o -type f -exec sha256sum {} +
        find $b_list \( $b_prune \) -prune -o -exec stat -c '%a %u %g %F %N' {} +
    } 2>/dev/null | LC_ALL=C sort | b_sum
)
echo "#kind tar"
echo "#name tar.gz"
echo "#sum $b_new"

if [ -n "$b_miss" ]; then
    echo "#note not there:$b_miss"
fi

if [ -n "$k_left" ]; then
    echo "#note of root's .ssh not in it, keys are not sent through the gate:$k_left"
fi

if [ "$LAST" = skip ]; then
    echo "#skipped"
    b_rc=0
elif [ "$b_new" = "$LAST" ]; then
    echo "#same"
    b_rc=0
else
    echo "#data"
    set -f
    tar -C "$ROOT/" $b_ex -czf - $b_list
    b_rc=$?
    set +f
fi

rm -rf "$ROOT/$b_gen"
exit "$b_rc"
SCRIPT
}

# remote_root_cmd SCRIPT - the command for a host that runs SCRIPT there
# as root (through sudo when we are not); its input and output go along
remote_root_cmd() {
    printf "B='%s'\n" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
    cat <<'SCRIPT'
if [ "$(id -u)" = 0 ]; then
    sh -c "$B"
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    sudo -n sh -c "$B"
else
    echo "#error it takes root there, or sudo without a password"
    exit 3
fi
SCRIPT
}

# backup_remote_cmd SUM - the command for the host: remote_backup_script
# as root, told the sum of the backup here
# shellcheck disable=SC2317,SC2329
backup_remote_cmd() {
    if [ "$access" = gate ]; then
        echo "backup settings ${1:--}"
        return 0
    fi

    remote_root_cmd "ROOT='${DEPLOY_REMOTE_ROOT:-}'
KEYS=1
LAST='$1'
$(remote_backup_script)"
}

# gate_backup_why FILE - when a host refused a backup through its gate
# because its build is older than backups through the gate: what to do
# shellcheck disable=SC2317,SC2329
gate_backup_why() {
    if [ "$access" = gate ] && grep -q 'gate: refused: unknown request\|serves no backups yet' "$1" 2>/dev/null; then
        echo "its gate serves no backups yet: deploy 0.9.50 or newer to it"
    elif [ "$access" = gate ] && grep -q 'gate: refused: a router is only looked at' "$1" 2>/dev/null; then
        echo "its gate only looks at it: renew it from the machine with root on it (autoupgrade-deploy --gate $h_name, 0.9.154 or newer)"
    elif [ "$access" = gate ] && grep -q 'gate: refused: this router serves no backup' "$1" 2>/dev/null; then
        echo "it has no rpcd (LuCI brings it), which a backup through the gate needs: install it and renew the gate (autoupgrade-deploy --gate $h_name), or back it up from the machine with root on it"
    fi
}

# backup_prune DIR - in .parts only the newest copy stays: the runs that
# have the older ones keep them (hard links)
# shellcheck disable=SC2317,SC2329
backup_prune() {
    backup_files "$1" | tail -n +2 | while IFS= read -r _bp_f; do
        rm -f "$1/$_bp_f"
    done
}

# remote_medium_script - shell code for a diskless Alpine host, run as
# root: its whole boot medium, what it takes to write a new stick that
# boots. "#" lines (kind, sum, desc, note, miss, error), then "#same" when
# its sum is $LASTM, or "#meta N", N bytes of a tar.gz with what is known
# of the device, and after "#data" the files of the medium as a tar. With
# LOOK=1 only the "#" lines ("#look" for a medium that changed, "#nothing"
# on a host that is not diskless): what is there, nothing fetched.
# $ROOT is a test root
# shellcheck disable=SC2317,SC2329
remote_medium_script() {
    cat <<'SCRIPT'
# A look at a host that is not diskless: nothing to say
if [ "$LOOK" = 1 ]; then
    if [ "$(sed -n 's/^ID=//p' "$ROOT/etc/os-release" 2>/dev/null | tr -d '"')" != alpine ] ||
        [ "$(awk '$2 == "/" { t = $3 } END { print t }' "$ROOT/proc/mounts" 2>/dev/null)" != tmpfs ]; then
        echo "#nothing"
        exit 0
    fi
fi
m_media=$(sed -n 's/^[ \t]*LBU_MEDIA=//p' "$ROOT/etc/lbu/lbu.conf" 2>/dev/null | tail -n 1 | tr -d "\"'")
if [ -z "$m_media" ]; then
    echo "#error LBU_MEDIA is not set in /etc/lbu/lbu.conf: which is the boot medium?"
    exit 3
fi
m_mnt=/media/$m_media
m_src() {
    awk -v m="$m_mnt" '$2 == m { d = $1; t = $3 } END { print d, t }' "$ROOT/proc/mounts" 2>/dev/null
}
m_mounted=0
set -- $(m_src)
if [ -z "${1:-}" ] && [ -z "$ROOT" ] && mount -o ro "$m_mnt" 2>/dev/null; then
    m_mounted=1
    set -- $(m_src)
fi
m_dev=${1:-}
m_fs=${2:-}
m_tmp=""
m_end() {
    if [ -n "$m_tmp" ]; then
        rm -rf "$m_tmp"
    fi

    if [ "$m_mounted" = 1 ]; then
        umount "$m_mnt" 2>/dev/null
    fi
}
trap m_end EXIT
case "$m_dev" in
/dev/*) ;;
*)
    echo "#error the boot medium $m_mnt is not mounted and does not mount"
    exit 3
    ;;
esac
m_part=${m_dev#/dev/}
m_sys=$ROOT/sys/class/block
m_disk=$m_part
m_num=""
if [ -e "$m_sys/$m_part/partition" ]; then
    m_num=$(cat "$m_sys/$m_part/partition")
    # The disk is the one whose directory has the partition in it
    for m_d in "$m_sys"/*; do

        if [ -e "$m_d/$m_part/partition" ]; then
            m_disk=${m_d##*/}
        fi
    done
fi
m_tmp=$(mktemp -d) || exit 3
mkdir -p "$m_tmp/meta"
m_meta=$m_tmp/meta
# m_blk DEV KEY - a value of what blkid says of a device
m_blk() {
    blkid "/dev/$1" 2>/dev/null | sed -n "s/.* $2=\"\\([^\"]*\\)\".*/\\1/p" | head -n 1
}
# m_gb SECTORS - "28.6G"
m_gb() {
    awk -v s="$1" 'BEGIN { printf "%.1fG", s * 512 / 1073741824 }'
}
# The partitions of the device: name, number, start and size in sectors,
# file system, UUID, label
m_first=0
: >"$m_meta/parts"
for m_p in "$m_sys/$m_disk"/*/partition; do
    [ -e "$m_p" ] || continue
    m_pd=${m_p%/partition}
    m_pn=${m_pd##*/}
    m_ps=$(cat "$m_pd/start" 2>/dev/null)
    m_pz=$(cat "$m_pd/size" 2>/dev/null)
    m_pt=$(m_blk "$m_pn" TYPE)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$m_pn" "$(cat "$m_p")" "${m_ps:-0}" "${m_pz:-0}" "${m_pt:--}" "$(m_blk "$m_pn" UUID)" "$(m_blk "$m_pn" LABEL)" >>"$m_meta/parts"

    if [ "${m_ps:-0}" -gt 0 ] && { [ "$m_first" = 0 ] || [ "$m_ps" -lt "$m_first" ]; }; then
        m_first=$m_ps
    fi
done
# The start of the device up to its first partition: the boot code and,
# of an MBR, the partition table (no more than 8 MiB)
m_head=$m_first
if [ "$m_head" -gt 16384 ]; then
    m_head=16384
fi
if [ "$m_head" -gt 0 ]; then
    dd if="$ROOT/dev/$m_disk" of="$m_meta/head.bin" bs=512 count="$m_head" 2>/dev/null ||
        echo "#note the start of /dev/$m_disk could not be read: no boot code in it"
fi
# The start of the boot partition: its boot sector (with FAT32 also the
# copy of it), as it was. A new file system gets its own, and syslinux
# writes its code into that: this one is kept to look at
if [ -n "$m_num" ]; then
    dd if="$ROOT/dev/$m_part" of="$m_meta/partboot.bin" bs=512 count=64 2>/dev/null
    [ -s "$m_meta/partboot.bin" ] || rm -f "$m_meta/partboot.bin"
fi
m_table=none
m_sfwhy="sfdisk is not on the host"
m_sfhow="apk add sfdisk"
if command -v sfdisk >/dev/null 2>&1; then
    m_sfwhy="sfdisk --dump /dev/$m_disk failed: $(sfdisk --dump "/dev/$m_disk" 2>&1 >/dev/null | grep -v '^$' | tail -n 1 | tr -d '\r')"
    m_sfhow="it ran as $(id -un 2>/dev/null) with PATH $PATH"
fi
if command -v sfdisk >/dev/null 2>&1 && sfdisk --dump "/dev/$m_disk" >"$m_meta/sfdisk.dump" 2>/dev/null && [ -s "$m_meta/sfdisk.dump" ]; then
    m_table=$(sed -n 's/^label: *//p' "$m_meta/sfdisk.dump" | head -n 1)
else
    rm -f "$m_meta/sfdisk.dump"

    if [ -n "$m_num" ]; then
        # "EFI PART" at the start of the second sector: a GPT
        if [ "$(dd if="$ROOT/dev/$m_disk" bs=1 skip=512 count=8 2>/dev/null | tr -cd 'A-Z ')" = "EFI PART" ]; then
            m_table=gpt
            echo "#note $m_sfwhy and the device has a GPT: its partition table is not saved in a form that can be written back ($m_sfhow)"
        else
            m_table=dos
            echo "#note $m_sfwhy: the partition table is saved with the first sectors only ($m_sfhow)"
        fi
    fi
fi
fdisk -l "/dev/$m_disk" >"$m_meta/fdisk.txt" 2>/dev/null
blkid >"$m_meta/blkid.txt" 2>/dev/null
cat "$ROOT/proc/mounts" >"$m_meta/mounts" 2>/dev/null
df -P >"$m_meta/df.txt" 2>/dev/null
if command -v lsblk >/dev/null 2>&1; then
    lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINT >"$m_meta/lsblk.txt" 2>/dev/null
fi
# FAT: 12, 16 or 32, from the boot sector of the partition
m_fat=""
if [ "$m_fs" = vfat ]; then
    if [ "$(dd if="$ROOT/dev/$m_part" bs=1 skip=82 count=5 2>/dev/null | tr -cd 'A-Z0-9')" = FAT32 ]; then
        m_fat=32
    else
        m_fat=$(dd if="$ROOT/dev/$m_part" bs=1 skip=54 count=5 2>/dev/null | tr -cd '0-9')
    fi
fi
# The boot loader that has to be installed again on a new file system:
# syslinux keeps where its ldlinux.sys lies in the boot sector
m_loader=files
m_ldir=""
m_ld=$(cd "$ROOT$m_mnt" 2>/dev/null && find . -maxdepth 3 -name ldlinux.sys 2>/dev/null | head -n 1)
if [ -n "$m_ld" ]; then
    m_ldir=${m_ld#./}
    m_ldir=${m_ldir%ldlinux.sys}
    m_ldir=${m_ldir%/}

    case "$m_fs" in
    vfat) m_loader=syslinux ;;
    *) m_loader=extlinux ;;
    esac
fi
# What is on the device besides the medium. The LVM volumes on it are
# taken one by one after this (partclone of a snapshot); what cannot be
# taken, and what is on other disks, is said as being in no backup
m_miss=""
m_pvparts=""
: >"$m_meta/volumes"
# m_tool FSTYPE - the partclone program for a file system that is here,
# "-" when the file system is none partclone reads, "!NAME" when its
# program is not installed
m_tool() {
    case "$1" in
    ext2 | ext3 | ext4) set -- partclone.extfs partclone.ext4 "partclone.$1" ;;
    vfat | fat | msdos) set -- partclone.fat partclone.vfat ;;
    xfs | btrfs | f2fs | ntfs | exfat) set -- "partclone.$1" ;;
    *)
        echo "-"
        return 0
        ;;
    esac

    for m_t in "$@"; do

        if command -v "$m_t" >/dev/null 2>&1; then
            echo "$m_t"
            return 0
        fi
    done

    echo "!$1"
}
SCRIPT
    pvpart_script
    cat <<'SCRIPT'
if command -v pvs >/dev/null 2>&1; then
    mkdir -p "$m_meta/lvm"
    pvs -o pv_name,pv_uuid,vg_name,pv_size 2>/dev/null >"$m_meta/lvm/pvs.txt"
    vgs 2>/dev/null >"$m_meta/lvm/vgs.txt"
    lvs -a -o lv_name,vg_name,lv_size,lv_attr,devices 2>/dev/null >"$m_meta/lvm/lvs.txt"
    vgcfgbackup -f "$m_meta/lvm/%s.vgcfg" >/dev/null 2>&1
    pvs --noheadings -o pv_name,vg_name 2>/dev/null >"$m_tmp/pvs"
    m_here=""
    m_else=""

    while read -r m_pv m_vg; do
        [ -n "$m_vg" ] || continue
        m_pvn=$(m_pvpart "$m_pv")

        if [ -n "$m_pvn" ]; then
            m_here="$m_here $m_vg"
            m_pvparts="$m_pvparts $m_pvn"
        else
            m_else="$m_else $m_vg($m_pv)"
        fi
    done <"$m_tmp/pvs"

    m_cannot=""

    for m_vg in $(printf '%s\n' $m_here | sort -u); do
        lvs --noheadings --separator '|' --units b --nosuffix -o lv_name,lv_size,lv_attr "$m_vg" 2>/dev/null >"$m_tmp/lvs"

        while IFS='|' read -r m_lv m_lz m_la; do
            m_lv=$(printf '%s' "$m_lv" | tr -d ' ')
            m_lz=$(printf '%s' "$m_lz" | tr -cd '0-9')

            # Not a snapshot, ours or anybody's
            case "$m_lv:$m_la" in
            '':* | *:s* | *:S* | autoupgrade-backup-*) continue ;;
            esac

            m_lt=$(m_blk "$m_vg/$m_lv" TYPE)
            m_how=$(m_tool "${m_lt:-none}")

            case "$m_lt:$m_how" in
            :*)
                m_how="-"
                m_cannot="$m_cannot, $m_vg/$m_lv (no file system known)"
                ;;
            swap:*) m_cannot="$m_cannot, $m_vg/$m_lv (swap)" ;;
            *:-) m_cannot="$m_cannot, $m_vg/$m_lv ($m_lt, which partclone does not read)" ;;
            *:!*) m_cannot="$m_cannot, $m_vg/$m_lv (${m_how#!} is not on the host: apk add partclone)" ;;
            esac

            printf '%s/%s\t%s\t%s\t%s\n' "$m_vg" "$m_lv" "${m_lz:-0}" "${m_lt:--}" "$m_how" >>"$m_meta/volumes"
        done <"$m_tmp/lvs"
    done

    if [ -n "$m_cannot" ]; then
        m_miss="the LVM volumes ${m_cannot#, }"
    fi

    m_else=$(printf '%s\n' $m_else | sort -u | grep -v '^$' | sed 's/(\(.*\))$/ on \1/' | paste -s -d ',' - | sed 's/,/, /g')

    if [ -n "$m_else" ]; then
        m_miss="${m_miss:+$m_miss; }the volume group(s) on other disks: $m_else"
    fi

    if [ ! -s "$m_tmp/pvs" ]; then
        rm -rf "$m_meta/lvm"
    fi
fi
if ! command -v pvs >/dev/null 2>&1 && ls "$m_sys" 2>/dev/null | grep -q '^dm-'; then
    m_miss="${m_miss:+$m_miss; }volumes of the device mapper, and no pvs on the host to tell which (apk add lvm2)"
fi
# The other partitions: one that holds the volumes above is taken care of
m_rest=""
for m_p in "$m_sys/$m_disk"/*/partition; do
    [ -e "$m_p" ] || continue
    m_pd=${m_p%/partition}
    m_pn=${m_pd##*/}

    case " $m_part$m_pvparts " in
    *" $m_pn "*) continue ;;
    esac

    m_pt=$(m_blk "$m_pn" TYPE)
    m_rest="$m_rest, $m_pn (${m_pt:-no file system known}, $(m_gb "$(cat "$m_pd/size" 2>/dev/null)"))"
done
if [ -n "$m_rest" ]; then
    m_miss="the other partitions of $m_disk: ${m_rest#, }${m_miss:+; $m_miss}"
fi
if command -v zpool >/dev/null 2>&1 && [ -n "$(zpool list -H -o name 2>/dev/null)" ]; then
    mkdir -p "$m_meta/zfs"
    zpool list -v >"$m_meta/zfs/zpool-list.txt" 2>/dev/null
    zpool status >"$m_meta/zfs/zpool-status.txt" 2>/dev/null
    zfs list -t filesystem,volume -o name,used,refer,mountpoint,encryption >"$m_meta/zfs/zfs-list.txt" 2>/dev/null
    m_miss="${m_miss:+$m_miss; }the ZFS pool(s) $(zpool list -H -o name,size 2>/dev/null | awk '{ printf "%s%s %s", s, $1, $2; s = ", " }')"
fi
{
    echo "host=$(head -n 1 "$ROOT/etc/hostname" 2>/dev/null)"
    echo "made=$(date -u '+%Y-%m-%d %H:%M UTC')"
    echo "mount=$m_mnt"
    echo "part=$m_part"
    echo "partnum=$m_num"
    echo "disk=$m_disk"
    echo "disksectors=$(cat "$m_sys/$m_disk/size" 2>/dev/null)"
    echo "table=$m_table"
    echo "headsectors=$m_head"
    echo "fstype=$m_fs"
    echo "fat=$m_fat"
    echo "uuid=$(m_blk "$m_part" UUID)"
    echo "label=$(m_blk "$m_part" LABEL)"
    echo "loader=$m_loader"
    echo "loaderdir=$m_ldir"
    echo "kb=$(df -Pk "$ROOT$m_mnt" 2>/dev/null | awk 'NR == 2 { print $3 }')"
} >"$m_meta/info"
# Only when changed: the names, sizes and times of its files, the
# partitions and the first sectors; not every byte of the stick
m_new=$(
    {
        cat "$m_meta/parts"
        cat "$m_meta/sfdisk.dump" "$m_meta/head.bin" 2>/dev/null
        cd "$ROOT$m_mnt" && find . -type f -exec stat -c '%n %s %Y' {} + 2>/dev/null | LC_ALL=C sort
    } | sha256sum | awk '{ print $1 }'
)
echo "#kind medium"
echo "#sum $m_new"
echo "#desc $m_part ($m_fs${m_fat:+, FAT$m_fat}) on $m_disk, $(grep -c . "$m_meta/parts") partition(s), boot loader: $m_loader"
if [ -n "$m_miss" ]; then
    echo "#miss $m_miss"
fi
sed 's/^/#vol /' "$m_meta/volumes"
echo "#size $(sed -n 's/^kb=//p' "$m_meta/info")"
if [ "$m_new" = "$LASTM" ]; then
    echo "#same"
    exit 0
fi
if [ "$LOOK" = 1 ]; then
    echo "#look"
    exit 0
fi
tar -C "$m_tmp" -czf "$m_tmp/meta.tar.gz" meta || exit 3
echo "#meta $(wc -c <"$m_tmp/meta.tar.gz" | tr -d ' ')"
cat "$m_tmp/meta.tar.gz"
echo
echo "#data"
tar -C "$ROOT$m_mnt" -cf - .
exit $?
SCRIPT
}

# medium_restore_script - restore-usb.sh, as it is put into every backup
# of a boot medium: it writes a new stick from the files next to it
# shellcheck disable=SC2317,SC2329
medium_restore_script() {
    cat <<'SCRIPT'
#!/bin/sh
# restore-usb.sh - write the boot medium of this backup onto a new stick
#
# Usage: restore-usb.sh [--force] [--yes] [--images DIR] DEVICE
#   DEVICE   the whole stick, as /dev/sdX: EVERYTHING on it is lost
#   --force  also a device that is not removable
#   --yes    do not ask before the stick is written (the volumes are
#            asked about all the same)
#   --images DIR
#            where the images of the LVM volumes are (../../volumes, as
#            the control center keeps them next to the medium)
#
# It writes the first sectors (boot code) and the partition table, makes
# the file system of the boot partition with its old UUID and label,
# unpacks the files and installs the boot loader again. Other partitions
# are made as they were, empty: README.txt says what was on them.
# When LVM volumes were on the device and their images are here, it then
# asks whether to make the volume groups again (pvcreate with the old
# UUID, vgcfgrestore) and write the images back with partclone.
# Needs root and, on this machine: tar, dd, and for the file system
# mkfs.fat (dosfstools) or mkfs.ext4; sfdisk when meta/sfdisk.dump is
# there; syslinux or extlinux when the medium boots with it.

set -eu

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
force=0
yes=0
dev=""
images=$here/../../volumes
prev=""

for arg in "$@"; do

    if [ "$prev" = --images ]; then
        images=$arg
        prev=""
        continue
    fi

    case "$arg" in
    --force) force=1 ;;
    --yes) yes=1 ;;
    --images) prev=--images ;;
    -h | --help)
        awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
        exit 0
        ;;
    -*)
        echo "restore-usb.sh: unknown option $arg" >&2
        exit 2
        ;;
    *) dev=$arg ;;
    esac
done

# stop TEXT - say why and end
stop() {
    echo "restore-usb.sh: $*" >&2
    exit 1
}

# info KEY - a value of meta/info
info() {
    sed -n "s/^$1=//p" "$here/meta/info" | head -n 1
}

# need TOOL WHY - end when it is not here
need() {
    command -v "$1" >/dev/null 2>&1 || stop "$1 is not here: $2"
}

[ -n "$dev" ] || stop "which device? Usage: restore-usb.sh [--force] [--yes] /dev/sdX"

if [ ! -f "$here/meta/info" ] || [ ! -f "$here/medium.tar" ]; then
    stop "meta/info and medium.tar belong next to this script"
fi

[ -b "$dev" ] || stop "$dev is no block device"
[ "$(id -u)" = 0 ] || stop "this takes root"

name=${dev##*/}

[ -e "/sys/block/$name" ] || stop "$dev is not a whole device (a partition?)"

if grep -q "^$dev" /proc/mounts; then
    stop "$dev is in use: $(grep "^$dev" /proc/mounts | awk '{ print $1 " on " $2 }' | paste -s -d ',' -)"
fi

if [ "$force" = 0 ] && [ "$(cat "/sys/block/$name/removable" 2>/dev/null)" != 1 ]; then
    stop "$dev is not a removable device: --force when it is the right one all the same"
fi

fstype=$(info fstype)
partnum=$(info partnum)
uuid=$(info uuid)
label=$(info label)
loader=$(info loader)
loaderdir=$(info loaderdir)
head=$(info headsectors)
need tar "it unpacks the files"
need dd "it writes the first sectors"

case "$fstype" in
vfat) need mkfs.fat "it makes the file system (package dosfstools)" ;;
ext2 | ext3 | ext4) need "mkfs.$fstype" "it makes the file system (package e2fsprogs)" ;;
*) stop "the boot partition had the file system '$fstype', which this script does not make: see README.txt" ;;
esac

if [ -f "$here/meta/sfdisk.dump" ]; then
    need sfdisk "it writes the partition table (package sfdisk or util-linux)"
elif [ "$(info table)" = gpt ]; then
    stop "the device had a GPT and no sfdisk dump was saved: make the partitions by hand, see README.txt"
fi

have=$(cat "/sys/block/$name/size")
kb=$(info kb)

if [ -n "$kb" ] && [ "$have" -lt $((kb * 2 + ${head:-0})) ]; then
    stop "$dev is smaller than the files of the medium ($((kb / 1024)) MiB)"
fi

echo "This writes the boot medium of $(info host) (saved $(info made)) to $dev:"
echo "  $(cat "/sys/block/$name/device/vendor" 2>/dev/null) $(cat "/sys/block/$name/device/model" 2>/dev/null), $((have / 2048)) MiB"
echo "  was: /dev/$(info disk), $(($(info disksectors) / 2048)) MiB, partition table: $(info table)"
echo "EVERYTHING on $dev is lost."

if [ "$yes" = 0 ]; then
    printf 'Type yes to go on: '
    read -r answer
    [ "$answer" = yes ] || stop "nothing written"
fi

echo "1. the first sectors and the partition table"

if [ -f "$here/meta/head.bin" ]; then
    dd if="$here/meta/head.bin" of="$dev" bs=512 conv=notrunc 2>/dev/null
fi

if [ -f "$here/meta/sfdisk.dump" ]; then
    # A stick of another size: the table ends where this one ends
    grep -v '^last-lba:' "$here/meta/sfdisk.dump" | sfdisk --force "$dev" >/dev/null ||
        stop "sfdisk could not write the partition table (is $dev smaller than the old stick? see README.txt)"
fi

sync
blockdev --rereadpt "$dev" 2>/dev/null || partprobe "$dev" 2>/dev/null || true
sleep 2

if [ -n "$partnum" ]; then

    case "$name" in
    *[0-9]) part="${dev}p$partnum" ;;
    *) part="$dev$partnum" ;;
    esac
else
    part=$dev
fi

[ -b "$part" ] || stop "$part did not appear after the partition table was written"

echo "2. the file system on $part ($fstype, UUID $uuid${label:+, label $label})"

case "$fstype" in
vfat)
    fat=$(info fat)
    # shellcheck disable=SC2046
    mkfs.fat ${fat:+-F "$fat"} ${uuid:+-i "$(printf '%s' "$uuid" | tr -d '-')"} ${label:+-n "$label"} "$part" >/dev/null
    ;;
*)
    "mkfs.$fstype" -q -F ${uuid:+-U "$uuid"} ${label:+-L "$label"} "$part"
    ;;
esac

echo "3. the files"
mnt=$(mktemp -d)
mount "$part" "$mnt"

if [ "$fstype" = vfat ]; then
    tar -xof "$here/medium.tar" -C "$mnt"
else
    tar -xpf "$here/medium.tar" -C "$mnt"
fi

if [ "$loader" = extlinux ]; then
    echo "4. the boot loader (extlinux)"

    if command -v extlinux >/dev/null 2>&1; then
        extlinux --install "$mnt/$loaderdir" >/dev/null
    else
        echo "   extlinux is not here: run 'extlinux --install MOUNT/$loaderdir' with $part mounted, or it does not boot"
    fi
fi

sync
umount "$mnt"
rmdir "$mnt"

if [ "$loader" = syslinux ]; then
    echo "4. the boot loader (syslinux)"

    if command -v syslinux >/dev/null 2>&1; then
        syslinux --install ${loaderdir:+-d "$loaderdir"} "$part"
    else
        echo "   syslinux is not here: run 'syslinux --install ${loaderdir:+-d $loaderdir }$part', or it does not boot from a BIOS"
    fi
fi

sync
echo "Done: $dev is the boot medium of $(info host)."

if [ "$(grep -c . "$here/meta/parts")" -gt 1 ]; then
    echo "Its other partitions are there again, empty; README.txt says what was on them:"
    awk -F '\t' -v p="$(info part)" '$1 != p { print "  " $1 ": " $5 " " $6 }' "$here/meta/parts"
fi

# The LVM volumes that were on the device
if [ ! -s "$here/meta/volumes" ] || [ ! -d "$here/meta/lvm" ]; then
    exit 0
fi

# image_of VG/LV - the newest image of a volume that is here
image_of() {
    find "$images/$(printf '%s' "$1" | sed 's|/|__|')" -name '*.ptcl.gz' 2>/dev/null | sort | tail -n 1
}

echo
echo "LVM volumes were on the old device:"

while IFS='	' read -r vol bytes fs how; do
    img=$(image_of "$vol")
    echo "  $vol ($fs, $((bytes / 1048576)) MiB): ${img:-no image in $images}"
done <"$here/meta/volumes"

for tool in pvcreate vgcfgrestore vgchange; do

    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "$tool is not here (package lvm2): the volumes are not put back. README.txt has the steps."
        exit 0
    fi
done

printf 'Make the volume groups again on %s and write the images back? Type yes: ' "$dev"
read -r answer

if [ "$answer" != yes ]; then
    echo "The volumes are left out."
    exit 0
fi

# Every physical volume that was on a partition of the old device, on the
# same partition of this one, with its old UUID
grep '^ */dev/' "$here/meta/lvm/pvs.txt" | while read -r pv pvuuid vg rest; do
    pnum=$(awk -F '\t' -v p="${pv#/dev/}" '$1 == p { print $2 }' "$here/meta/parts")

    if [ -z "$pnum" ] || [ -z "$rest" ] || [ ! -f "$here/meta/lvm/$vg.vgcfg" ]; then
        continue
    fi

    case "$name" in
    *[0-9]) newpv="${dev}p$pnum" ;;
    *) newpv="$dev$pnum" ;;
    esac

    if vgs "$vg" >/dev/null 2>&1; then
        echo "  a volume group $vg is on this machine already: not touched. Do this on a machine without one."
        continue
    fi

    echo "  $vg on $newpv"
    pvcreate -ff -y --uuid "$pvuuid" --restorefile "$here/meta/lvm/$vg.vgcfg" "$newpv" >/dev/null
    vgcfgrestore -f "$here/meta/lvm/$vg.vgcfg" "$vg" >/dev/null
    vgchange -ay "$vg" >/dev/null
done

while IFS='	' read -r vol bytes fs how; do
    img=$(image_of "$vol")

    if [ -z "$img" ]; then
        echo "  $vol: no image, the volume stays empty"
        continue
    fi

    if [ ! -e "/dev/$vol" ]; then
        echo "  $vol: /dev/$vol is not there, its image is not written"
        continue
    fi

    if command -v partclone.restore >/dev/null 2>&1; then
        echo "  $vol from ${img##*/}"
        gzip -dc "$img" | partclone.restore -s - -o "/dev/$vol" >/dev/null 2>&1 || echo "  $vol: partclone.restore failed"
    elif command -v "$how" >/dev/null 2>&1; then
        echo "  $vol from ${img##*/}"
        gzip -dc "$img" | "$how" -r -s - -o "/dev/$vol" >/dev/null 2>&1 || echo "  $vol: $how failed"
    else
        echo "  $vol: partclone is not here: gzip -dc $img | $how -r -s - -o /dev/$vol"
    fi
done <"$here/meta/volumes"

sync
echo "Done with the volumes."
SCRIPT
}

# medium_dirs DIR - the backups of a boot medium kept in DIR, the newest
# first
# shellcheck disable=SC2317,SC2329
medium_dirs() {
    for _md_d in "$1"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]; do

        if [ -f "$_md_d/medium.tar" ]; then
            printf '%s\n' "${_md_d##*/}"
        fi
    done | sort -r
}

# medium_readme DIR - README.txt of a backup of a boot medium: what is in
# it, what is not, and the steps of restore-usb.sh by hand
# shellcheck disable=SC2317,SC2329
medium_readme() {
    _mr_i=$1/meta/info
    # One value of meta/info
    _mr_v() {
        sed -n "s/^$1=//p" "$_mr_i" | head -n 1
    }
    _mr_part=$(_mr_v part)
    _mr_fs=$(_mr_v fstype)
    _mr_uuid=$(_mr_v uuid)
    _mr_label=$(_mr_v label)
    _mr_ldir=$(_mr_v loaderdir)
    cat <<README
The boot medium of $(_mr_v host), saved $(_mr_v made)
==========================================================

It was /dev/$_mr_part ($_mr_fs) on /dev/$(_mr_v disk), mounted at $(_mr_v mount).

In this directory
  medium.tar        every file of the boot medium: the apkovl (the settings
                    of the host), the kernels, modloop, the apk cache and
                    the boot loader files
  meta/info         what the script goes by
  meta/head.bin     the first $(_mr_v headsectors) sectors of the device: the boot code
                    before the first partition (and, of an MBR, the table)
  meta/partboot.bin the first 64 sectors of the boot partition as they
                    were: its boot sector. Not written back: a new file
                    system has its own, and step 5 puts the boot code in
  meta/sfdisk.dump  the partition table, when sfdisk was on the host
  meta/parts        the partitions: name, number, start, size (sectors),
                    file system, UUID, label
  meta/blkid.txt, fdisk.txt, lsblk.txt, mounts, df.txt
                    what the host said of its devices
  meta/lvm, meta/zfs
                    the layout of its volumes, when it has any
  restore-usb.sh    writes all of this onto a new stick
  SHA256SUMS        sha256sum -c SHA256SUMS checks the files

NOT in this backup
${2:-  Nothing else was on the device.}

A new stick, with the script
  sudo ./restore-usb.sh /dev/sdX
It refuses a device that is mounted or not removable (--force), asks
before it writes, and says what it could not do.

A new stick, by hand (as root; /dev/sdX is the stick, $(_mr_v partnum) the number of the
boot partition)
  1. dd if=meta/head.bin of=/dev/sdX bs=512 conv=notrunc
  2. grep -v '^last-lba:' meta/sfdisk.dump | sfdisk /dev/sdX
     (without meta/sfdisk.dump and with an MBR, step 1 wrote the table)
  3. $(case "$_mr_fs" in
    vfat) printf 'mkfs.fat%s%s%s /dev/sdX%s' "$([ -z "$(_mr_v fat)" ] || printf ' -F %s' "$(_mr_v fat)")" \
        "$([ -z "$_mr_uuid" ] || printf ' -i %s' "$(printf '%s' "$_mr_uuid" | tr -d '-')")" "$([ -z "$_mr_label" ] || printf ' -n %s' "$_mr_label")" "$(_mr_v partnum)" ;;
    *) printf 'mkfs.%s%s%s /dev/sdX%s' "$_mr_fs" "$([ -z "$_mr_uuid" ] || printf ' -U %s' "$_mr_uuid")" "$([ -z "$_mr_label" ] || printf ' -L %s' "$_mr_label")" "$(_mr_v partnum)" ;;
    esac)
     The UUID and the label have to be the old ones: the boot loader
     and the apkovl find the medium by them.
  4. mount /dev/sdX$(_mr_v partnum) /mnt && tar -xof medium.tar -C /mnt && umount /mnt
  5. $(case "$(_mr_v loader)" in
    syslinux) printf 'syslinux --install%s /dev/sdX%s' "$([ -z "$_mr_ldir" ] || printf ' -d %s' "$_mr_ldir")" "$(_mr_v partnum)" ;;
    extlinux) printf 'extlinux --install /mnt/%s (while it is mounted in step 4)' "$_mr_ldir" ;;
    *) printf 'no boot loader to install: it boots from the files (EFI)' ;;
    esac)

LVM volumes that were on the device
$(if [ -s "$1/meta/volumes" ]; then
        awk -F '\t' '{ printf "  %s  %s, %d MiB%s\n", $1, $3, $2 / 1048576, ($4 ~ /^partclone/ ? "" : "  (not taken: no file system partclone reads)") }' "$1/meta/volumes"
    else
        echo "  none"
    fi)
  Their images are not in this directory: the control center keeps them
  next to it, in ../../volumes/VG__LV/STAMP.FS.ptcl.gz (partclone, only
  the blocks in use, gzip), the newest of each. restore-usb.sh asks
  whether to put them back after the stick is written. By hand:
    pvcreate --uuid PV_UUID --restorefile meta/lvm/VG.vgcfg /dev/sdXN
        (PV_UUID and the partition: meta/lvm/pvs.txt)
    vgcfgrestore -f meta/lvm/VG.vgcfg VG && vgchange -ay VG
    gzip -dc ../../volumes/VG__LV/NEWEST.ptcl.gz | partclone.restore -s - -o /dev/VG/LV
README
}

# backup_write FILE NOTE [COMMAND...] - what comes on the input is written
# to FILE, through COMMAND when one is given (a packer). When that cannot
# be done (the disk here is full, say) NOTE.fail is there, and NOTE has
# what the writer said
# shellcheck disable=SC2317,SC2329
backup_write() {
    _bk_f=$1
    _bk_n=$2
    shift 2
    rm -f "$_bk_n" "$_bk_n.fail"

    if [ $# = 0 ]; then
        set -- cat
    fi

    { "$@" >"$_bk_f"; } 2>"$_bk_n" || : >"$_bk_n.fail"
}

# backup_write_why NOTE DIR - why what came could not be kept in DIR, after
# backup_write: what the writer said, and the room that is left there.
# Nothing when it was kept
# shellcheck disable=SC2317,SC2329
backup_write_why() {
    if [ ! -e "$1.fail" ]; then
        return 0
    fi

    _bkw=$(tr -d '\r' <"$1" 2>/dev/null | grep -v '^$' | tail -n 1 | sed 's/^[A-Za-z0-9._/-]*: //; s/^write error: //; s/^stdout: //')
    _bkw_free=$(df -Pk "$2" 2>/dev/null | awk 'NR == 2 { print int($4 / 1024) }')
    printf 'it could not be written here: %s (%s%s)' "${_bkw:-the writing failed}" "$2" "${_bkw_free:+, $_bkw_free MB free}"
}

# backup_medium NAME DIR STORE - fetch the boot medium of a diskless host
# into STORE/medium, a directory for each with restore-usb.sh in it; only
# when it changed. Says how it went, and sets _bm_why when it gave none
# shellcheck disable=SC2317,SC2329
backup_medium() {
    _bm_dir=$2
    _bm_store=$3/medium
    _bm_now=$(date +%s)
    _bm_why=""
    _bm_last=""
    mkdir -p "$_bm_store" && chmod 700 "$_bm_store"
    _bm_file=$(backup_state "$_bm_store" file)

    # The sum only counts while the newest run has a copy
    if [ -n "$_bm_file" ] && part_in_latest "${3%/state}" medium; then
        _bm_last=$(backup_state "$_bm_store" sum | tr -cd 'a-f0-9')
    fi

    rm -rf "$_bm_store/.incoming"
    mkdir -p "$_bm_store/.incoming"
    : >"$_bm_dir/mhead"
    rm -f "$_bm_dir/mkeep" "$_bm_dir/mkeep.fail"
    phase_set "$_bm_dir" "fetching the boot medium"
    echo "$_bm_store/.incoming/medium.tar" >"$_bm_dir/watch"
    echo medium >"$_bm_dir/cur"
    rm -f "$_bm_dir/rate"
    _bm_look=0

    # Left out, or only asked what is there: the host still says what is
    # on its boot device, and nothing of the medium comes
    if [ "$backup_look" = 1 ] || ! medium_wanted "$3"; then
        _bm_look=1
        phase_set "$_bm_dir" "looking at the boot device"
        rm -f "$_bm_dir/watch"
    fi

    rm -f "$_bm_dir/total" "$_bm_dir/pcent"
    if [ "$access" = gate ]; then
        _bm_cmd="backup medium ${_bm_last:--} $_bm_look"
    else
        _bm_cmd=$(remote_root_cmd "ROOT='${DEPLOY_REMOTE_ROOT:-}'
LASTM='$_bm_last'
LOOK='$_bm_look'
$(remote_medium_script)")
    fi
    # A whole stick over a slow line takes as long as it takes: given up
    # only when nothing comes for a while
    # shellcheck disable=SC2086
    {
        stall_limited "$_bm_store/.incoming/medium.tar" "$_bm_dir/mhead" -- $ssh_cmd $h_opts "$h_target" "$_bm_cmd" 2>"$_bm_dir/merr" && _bm_rc=0 || _bm_rc=$?
        echo "$_bm_rc" >"$_bm_dir/mrc"
    } | {
        while IFS= read -r _bm_line; do

            case "$_bm_line" in
            # Not head -c: busybox's reads on past what it prints, and the
            # tar after it would be gone
            "#meta "*) dd bs=1 count="$(printf '%s' "${_bm_line#\#meta }" | tr -cd '0-9')" 2>/dev/null >"$_bm_store/.incoming/meta.tar.gz" ;;
            "#data")
                backup_write "$_bm_store/.incoming/medium.tar" "$_bm_dir/mkeep"
                break
                ;;
            "#size "*)
                # How much is to come, for the bar
                echo "$(($(printf '%s' "${_bm_line#\#size }" | tr -cd '0-9') * 1024))" >"$_bm_dir/total"
                printf '%s\n' "$_bm_line" >>"$_bm_dir/mhead"
                ;;
            "#"*) printf '%s\n' "$_bm_line" >>"$_bm_dir/mhead" ;;
            esac
        done
    } || true
    _bm_rc=$(cat "$_bm_dir/mrc" 2>/dev/null || echo 255)
    # What the dialog of the control center shows of the medium, when the
    # host said what it has; what was known of a host that gave no answer
    # stays
    if grep -q '^#sum ' "$_bm_dir/mhead"; then
        {
            echo "desc=$(sed -n 's/^#desc //p' "$_bm_dir/mhead" | head -n 1)"
            echo "kb=$(sed -n 's/^#size //p' "$_bm_dir/mhead" | head -n 1 | tr -cd '0-9')"
            echo "miss=$(sed -n 's/^#miss //p' "$_bm_dir/mhead" | head -n 1)"
        } >"$_bm_store/look" 2>/dev/null
    fi
    _bm_sum=$(sed -n 's/^#sum //p' "$_bm_dir/mhead" | head -n 1 | tr -cd 'a-f0-9')
    _bm_desc=$(sed -n 's/^#desc //p' "$_bm_dir/mhead" | head -n 1)
    _bm_note=$(sed -n 's/^#note //p' "$_bm_dir/mhead" | paste -s -d ';' - | sed 's/;/; /g')
    _bm_miss=$(sed -n 's/^#miss //p' "$_bm_dir/mhead" | head -n 1)
    _bm_err=$(sed -n 's/^#error //p' "$_bm_dir/mhead" | head -n 1)

    _bm_kept=$(backup_write_why "$_bm_dir/mkeep" "$_bm_store")

    if [ -n "$_bm_err" ]; then
        _bm_why=$_bm_err
    elif [ -n "$_bm_kept" ]; then
        # Before the exit code: the host was only cut off by it
        _bm_why=$_bm_kept
    elif [ "$_bm_rc" = 124 ]; then
        _bm_why="nothing came for $(conf_number BACKUP_STALL 900 60 86400)s (BACKUP_STALL), given up"
    elif [ "$_bm_rc" != 0 ] && [ "$_bm_rc" != 1 ]; then
        _bm_why=$(gate_backup_why "$_bm_dir/merr")
        _bm_why=${_bm_why:-$(ssh_why "$(tr -d '\r' <"$_bm_dir/merr" 2>/dev/null | sed 's/^ *//' | grep -v '^$\|^deploy.sh:\|^tunnel via ' | tail -n 1)")}
        _bm_why=${_bm_why:-it ended with exit $_bm_rc}
    elif grep -qx '#nothing' "$_bm_dir/mhead"; then
        rm -f "$_bm_store/look"
    elif [ -z "$_bm_sum" ]; then
        _bm_why="no answer to make sense of"
    elif grep -qx '#look' "$_bm_dir/mhead"; then

        if [ "$backup_look" != 1 ]; then
            backup_state_set "$_bm_store" "note=$_bm_note" "miss=$_bm_miss"
            _bm_had=$(backup_state "$_bm_store" file)

            if [ -n "$_bm_had" ]; then
                echo "==> $h_name: boot medium ${o_yellow}left out${o_off}$([ -n "$backup_only" ] || printf ' (by the preset: %s)' "$(preset_days "$3" medium | sed 's/^[0-9]*$/every & day(s)/')"); it changed since its backup of $(backup_when "$_bm_had") ($_bm_desc)"
            else
                echo "==> $h_name: ${o_yellow}in no backup${o_off}: the boot medium is left out and was never taken ($_bm_desc)"
            fi

            if [ -n "$backup_only" ]; then
                part_done "$_bm_dir" medium "not taken" "it changed since"
            elif [ "$(preset_days "$3" medium)" = never ]; then
                part_done "$_bm_dir" medium "left out" "never, by the preset; it changed since"
            else
                part_done "$_bm_dir" medium "not due" "every $(preset_days "$3" medium) day(s); it changed since"
            fi
        fi
    elif grep -qx '#same' "$_bm_dir/mhead"; then
        backup_state_set "$_bm_store" "checked=$_bm_now" "note=$_bm_note" "miss=$_bm_miss" "error="
        echo "==> $h_name: boot medium ${o_green}unchanged${o_off} since $(backup_when "$(backup_state "$_bm_store" file)") ($_bm_desc)"
        part_done "$_bm_dir" medium unchanged "$_bm_desc"
    elif [ ! -s "$_bm_store/.incoming/medium.tar" ] || [ ! -s "$_bm_store/.incoming/meta.tar.gz" ]; then
        _bm_why="nothing came"
    elif ! gzip -t "$_bm_store/.incoming/meta.tar.gz" 2>/dev/null || ! tar -tf "$_bm_store/.incoming/medium.tar" >"$_bm_store/.incoming/files" 2>/dev/null; then
        _bm_why="what came is not whole (tar -t)"
    else
        _bm_stamp=${backup_run_stamp:-$(date -u +%Y%m%d-%H%M%S)}

        while [ -e "$_bm_store/$_bm_stamp" ]; do
            sleep 1
            _bm_stamp=$(date -u +%Y%m%d-%H%M%S)
        done

        _bm_new=$_bm_store/.incoming

        if (cd "$_bm_new" && tar -xzf meta.tar.gz && rm -f meta.tar.gz files) 2>"$_bm_dir/merr" && [ -f "$_bm_new/meta/info" ]; then
            medium_restore_script >"$_bm_new/restore-usb.sh"

            if [ -n "$_bm_miss" ]; then
                medium_readme "$_bm_new" "  $_bm_miss.
  Their layout is in meta/, their contents are in no backup." >"$_bm_new/README.txt"
            else
                medium_readme "$_bm_new" "" >"$_bm_new/README.txt"
            fi

            if command -v sha256sum >/dev/null 2>&1; then
                (cd "$_bm_new" && find . -type f | LC_ALL=C sort | while IFS= read -r _bm_f; do sha256sum "$_bm_f"; done) >"$_bm_store/.sums"
                mv -f "$_bm_store/.sums" "$_bm_new/SHA256SUMS"
            fi

            find "$_bm_new" -type d -exec chmod 700 {} +
            find "$_bm_new" -type f -exec chmod 600 {} +
            chmod 700 "$_bm_new/restore-usb.sh"
            mv "$_bm_new" "$_bm_store/$_bm_stamp"
            _bm_size=$(backup_size "$_bm_store/$_bm_stamp/medium.tar")

            if [ "$_bm_rc" = 1 ]; then
                _bm_note="${_bm_note:+$_bm_note; }tar: $(tail -n 1 "$_bm_dir/merr" 2>/dev/null)"
            fi

            backup_state_set "$_bm_store" "sum=$_bm_sum" "file=$_bm_stamp" "kind=medium" "size=$_bm_size" "desc=$_bm_desc" \
                "checked=$_bm_now" "changed=$_bm_now" "note=$_bm_note" "miss=$_bm_miss" "error="
            medium_dirs "$_bm_store" | tail -n +2 | while IFS= read -r _bm_old; do
                rm -rf "${_bm_store:?}/$_bm_old"
            done
            echo "==> $h_name: boot medium ${o_green}saved${o_off} ($_bm_size): $_bm_desc; restore-usb.sh in medium/ of the run writes a new stick from it"
            part_done "$_bm_dir" medium new "$_bm_desc"
        else
            _bm_why="what came cannot be unpacked here: $(tail -n 1 "$_bm_dir/merr" 2>/dev/null)"
        fi
    fi

    if [ -n "$_bm_note" ] && [ -z "$_bm_why" ]; then
        echo "==> $h_name: boot medium: $_bm_note"
    fi

    # What is in no backup is said every time
    if [ -n "$_bm_miss" ] && [ -z "$_bm_why" ]; then
        echo "==> $h_name: ${o_yellow}in no backup${o_off}: $_bm_miss (their layout is saved, their contents are not)"
    fi

    rm -rf "$_bm_store/.incoming"

    if [ -n "$_bm_why" ]; then
        backup_state_set "$_bm_store" "error=$_bm_why" "tried=$_bm_now" 2>/dev/null || true
        echo "==> $h_name: ${o_red}no backup of the boot medium${o_off}: $_bm_why"

        if [ "$backup_look" != 1 ]; then
            part_done "$_bm_dir" medium failed "$_bm_why"
        fi
    fi
}

# pvpart_script - shell code for a host: m_pvpart, shared by the scripts of
# the boot medium and of a volume. It needs m_sys (the block devices in
# /sys) and m_disk (the boot device)
# shellcheck disable=SC2317,SC2329
pvpart_script() {
    cat <<'SCRIPT'
# m_pvpart PV - the partition of the boot device (or the device itself)
# that holds the physical volume PV as pvs names it; nothing when it is
# on another disk. Another name of it (/dev/disk/by-id/..., a name from
# when the stick was another sdX, a device mapper alias) is found by its
# device number, one under the device mapper (crypt) by its slaves
m_pvpart() {
    m_x=${1#/dev/}

    if [ -e "$m_sys/$m_disk/$m_x/partition" ] || [ "$m_x" = "$m_disk" ]; then
        echo "$m_x"
        return 0
    fi

    m_dn=$(stat -L -c '%t %T' "$ROOT$1" 2>/dev/null) || return 0
    set -- $m_dn

    if [ $# != 2 ]; then
        return 0
    fi

    m_dn="$((0x$1)):$((0x$2))"

    for m_d in "$m_sys/$m_disk" "$m_sys/$m_disk"/*/; do
        m_d=${m_d%/}

        if [ "$(cat "$m_d/dev" 2>/dev/null)" = "$m_dn" ]; then
            echo "${m_d##*/}"
            return 0
        fi
    done

    for m_d in "$m_sys"/*/; do
        m_d=${m_d%/}
        [ "$(cat "$m_d/dev" 2>/dev/null)" = "$m_dn" ] || continue

        for m_s in "$m_d"/slaves/*; do
            m_s=${m_s##*/}

            if [ -e "$m_sys/$m_disk/$m_s/partition" ]; then
                echo "$m_s"
                return 0
            fi
        done
    done
}
SCRIPT
}

# remote_volume_script - shell code for a host, run as root: one LVM
# volume ($VOL, VG/LV) as partclone writes it, only the blocks in use,
# taken from a snapshot ($SNAP_MB) that is removed after; from the volume
# itself when there is no room for a snapshot. "#" lines (fs, tool, bytes,
# note, error), then "#data" and the image. $ROOT is a test root
# shellcheck disable=SC2317,SC2329
remote_volume_script() {
    cat <<'SCRIPT'
case "$VOL" in
*/*/* | /* | */ | *[!A-Za-z0-9._+/-]*)
    echo "#error '$VOL' is no volume: VG/LV"
    exit 3
    ;;
*/*) ;;
*)
    echo "#error '$VOL' is no volume: VG/LV"
    exit 3
    ;;
esac
v_vg=${VOL%%/*}
v_lv=${VOL#*/}
v_path=/dev/$v_vg/$v_lv
# Only a volume of the boot device: its volume group has a physical
# volume on the device the boot medium is on. Nothing else of the host is
# read this way, whoever asks
v_media=$(sed -n 's/^[ \t]*LBU_MEDIA=//p' "$ROOT/etc/lbu/lbu.conf" 2>/dev/null | tail -n 1 | tr -d "\"'")
v_bdev=$(awk -v m="/media/$v_media" '$2 == m { d = $1 } END { print d }' "$ROOT/proc/mounts" 2>/dev/null)
v_bdev=${v_bdev#/dev/}
v_disk=$v_bdev
if [ -n "$v_bdev" ] && [ -e "$ROOT/sys/class/block/$v_bdev/partition" ]; then

    for v_d in "$ROOT/sys/class/block"/*; do

        if [ -e "$v_d/$v_bdev/partition" ]; then
            v_disk=${v_d##*/}
        fi
    done
fi
v_on=0
m_sys=$ROOT/sys/class/block
m_disk=$v_disk
SCRIPT
    pvpart_script
    cat <<'SCRIPT'
# Whatever name pvs gives the physical volume: by its device number too
if [ -n "$v_disk" ]; then
    for v_pv in $(pvs --noheadings -o pv_name,vg_name 2>/dev/null | awk -v vg="$v_vg" '$2 == vg { print $1 }'); do

        if [ -n "$(m_pvpart "$v_pv")" ]; then
            v_on=1
        fi
    done
fi
if [ "$v_on" != 1 ]; then
    echo "#error $VOL is no volume of the boot device of this host"
    exit 3
fi
if [ ! -e "$ROOT$v_path" ]; then
    echo "#error $v_path is not there (is the volume group active?)"
    exit 3
fi
v_fs=$(blkid "$v_path" 2>/dev/null | sed -n 's/.* TYPE="\([^"]*\)".*/\1/p' | head -n 1)
case "$v_fs" in
ext2 | ext3 | ext4) set -- partclone.extfs partclone.ext4 "partclone.$v_fs" ;;
vfat | fat | msdos) set -- partclone.fat partclone.vfat ;;
xfs | btrfs | f2fs | ntfs | exfat) set -- "partclone.$v_fs" ;;
'')
    echo "#error $v_path has no file system that blkid knows"
    exit 3
    ;;
*)
    echo "#error $v_path has $v_fs, which partclone does not read"
    exit 3
    ;;
esac
v_bin=""
for v_t in "$@"; do

    if command -v "$v_t" >/dev/null 2>&1; then
        v_bin=$v_t
        break
    fi
done
if [ -z "$v_bin" ]; then
    echo "#error $1 is not on the host: apk add partclone"
    exit 3
fi
v_snap=autoupgrade-backup-$$
v_src=$v_path
v_made=0
v_log=$(mktemp) || exit 3
v_end() {
    if [ "$v_made" = 1 ]; then
        lvremove -fy "$v_vg/$v_snap" >/dev/null 2>&1
    fi

    rm -f "$v_log"
}
trap v_end EXIT
trap 'exit 130' INT TERM HUP PIPE
if lvcreate -s -L "${SNAP_MB}m" -n "$v_snap" "$v_path" >/dev/null 2>"$v_log"; then
    v_made=1
    v_src=/dev/$v_vg/$v_snap
else
    echo "#note no snapshot ($(tail -n 1 "$v_log" | sed 's/^ *//')): taken from the volume as it is"
fi
echo "#fs $v_fs"
echo "#tool $v_bin"
echo "#bytes $(blockdev --getsize64 "$v_path" 2>/dev/null)"
echo "#data"
LC_ALL=C "$v_bin" --clone --source "$v_src" --output -
exit $?
SCRIPT
}

# backup_volume_days - days after which a volume is taken again by a
# backup that was not told which volumes (BACKUP_VOLUME_DAYS, 7; 0: at
# every backup)
# shellcheck disable=SC2317,SC2329
backup_volume_days() {
    conf_number BACKUP_VOLUME_DAYS 7 0 3650
}

# volume_dir STORE VOL - where the images of a volume of a host are kept
# shellcheck disable=SC2317,SC2329
volume_dir() {
    printf '%s/volumes/%s' "$1" "$(printf '%s' "$2" | sed 's|/|__|' | tr -c 'A-Za-z0-9._+-' '_')"
}

# volume_cannot FSTYPE HOW - why a volume of the list cannot be taken,
# nothing when it can (HOW is the partclone program the host has)
volume_cannot() {
    case "$2" in
    partclone.*) ;;
    !*) echo "no partclone on the host (apk add partclone)" ;;
    *)
        case "$1" in
        swap) echo "swap" ;;
        - | '') echo "no file system that blkid knows" ;;
        *) echo "$1, which partclone does not read" ;;
        esac
        ;;
    esac
}

# preset_days STORE ITEM - after how many days a backup that was not told
# what to take takes ITEM again ("medium", a volume VG/LV or a path of
# BACKUP_EXTRA): a number, or "never". It is the line "days ITEM N" of the
# file STORE/preset, the preset of the host; without one 0 for the medium
# and a path (every backup looks whether it changed) and
# BACKUP_VOLUME_DAYS for a volume
# shellcheck disable=SC2317,SC2329
preset_days() {
    _pd_n=""

    if [ -f "$1/preset" ]; then
        _pd_n=$(awk -v item="$2" '$1 == "days" && $2 == item { n = $3 } END { print n }' "$1/preset")
    fi

    case "$_pd_n" in
    never) echo never ;;
    '' | *[!0-9]*)
        if [ "$2" = medium ] || [ "$2" = system ] || [ "${2#/}" != "$2" ]; then
            echo 0
        else
            backup_volume_days
        fi
        ;;
    *) echo "$_pd_n" ;;
    esac
}

# preset_due STORE ITEM AT - true when the preset has ITEM taken now: it
# was last taken at AT (empty: never), and its days are over
# shellcheck disable=SC2317,SC2329
preset_due() {
    _pu_days=$(preset_days "$1" "$2")

    if [ "$_pu_days" = never ]; then
        return 1
    fi

    [ -z "$3" ] || [ $(($(date +%s) - $3)) -ge $((_pu_days * 86400)) ]
}

# medium_wanted STORE - true when this backup takes the boot medium: with
# --only=LIST when it is named, otherwise when it is due by the preset
# shellcheck disable=SC2317,SC2329
medium_wanted() {
    if [ -n "$backup_only" ]; then

        case ",$backup_only," in
        *",medium,"* | *",$h_name:medium,"*) return 0 ;;
        esac

        return 1
    fi

    preset_due "$1" medium "$(backup_state "$1/medium" changed)"
}

# volume_wanted VOL AT STORE - true when this backup takes the volume,
# which was last taken at AT (empty: never). --only=LIST: the named ones
# (VG/LV or HOST:VG/LV). --volumes: all, --volumes=LIST: the named ones,
# --no-volumes: none. Otherwise (and with --preset) the ones due by the
# preset of the host
# shellcheck disable=SC2317,SC2329
volume_wanted() {
    if [ -n "$backup_only" ]; then

        case ",$backup_only," in
        *",$1,"* | *",$h_name:$1,"*) return 0 ;;
        esac

        return 1
    fi

    case "$backup_volumes" in
    none) return 1 ;;
    all) return 0 ;;
    auto | preset)
        preset_due "$3" "$1" "$2"
        return
        ;;
    esac

    case ",$backup_volumes," in
    *",$1,"* | *",$h_name:$1,"*) return 0 ;;
    esac

    return 1
}

# backup_volumes_of NAME DIR STORE - the LVM volumes on the boot device of
# a diskless host, as its answer about the medium lists them ("#vol"):
# the list is kept, and the ones this backup takes are fetched one by one.
# Sets _bv_why when one that was wanted gave no backup
# shellcheck disable=SC2317,SC2329
backup_volumes_of() {
    _bv_dir=$2
    _bv_store=$3
    _bv_why=""
    sed -n 's/^#vol //p' "$_bv_dir/mhead" >"$_bv_dir/vols"

    if [ ! -s "$_bv_dir/vols" ]; then
        rm -f "$_bv_store/volumes/list"
        return 0
    fi

    mkdir -p "$_bv_store/volumes" && chmod 700 "$_bv_store/volumes"
    cp "$_bv_dir/vols" "$_bv_store/volumes/list"

    while IFS='	' read -r _bv_vol _bv_bytes _bv_fs _bv_how <&7; do

        case "$_bv_how" in
        partclone.*) ;;
        *)
            part_done "$_bv_dir" "volume:$_bv_vol" cannot "$(volume_cannot "$_bv_fs" "$_bv_how")"
            continue
            ;;
        esac

        _bv_d=$(volume_dir "$_bv_store" "$_bv_vol")
        _bv_at=$(backup_state "$_bv_d" at)
        _bv_gb=$(awk -v b="$_bv_bytes" 'BEGIN { printf "%.1fG", b / 1073741824 }')

        if ! volume_wanted "$_bv_vol" "$_bv_at" "$_bv_store"; then

            _bv_days=$(preset_days "$_bv_store" "$_bv_vol")

            if [ "$_bv_days" = never ] && [ -z "$backup_only" ] && [ -z "$_bv_at" ]; then
                echo "==> $h_name: ${o_yellow}in no backup${o_off}: the volume $_bv_vol ($_bv_fs, $_bv_gb) is never taken by the preset of the host, and was never taken"
            elif [ "$_bv_days" = never ] && [ -z "$backup_only" ]; then
                echo "==> $h_name: volume $_bv_vol ($_bv_fs, $_bv_gb): never taken by the preset of the host; its backup is $(( ($(date +%s) - _bv_at) / 86400 )) day(s) old"
            elif [ -n "$_bv_at" ]; then
                echo "==> $h_name: volume $_bv_vol ($_bv_fs, $_bv_gb): not taken now, its backup is $(( ($(date +%s) - _bv_at) / 86400 )) day(s) old (every $_bv_days by the preset)"
            else
                echo "==> $h_name: ${o_yellow}in no backup${o_off}: the volume $_bv_vol ($_bv_fs, $_bv_gb) was never taken and is left out now"
            fi

            if [ -n "$backup_only" ] || [ "$backup_volumes" = none ]; then
                part_done "$_bv_dir" "volume:$_bv_vol" "not taken"
            elif [ "$_bv_days" = never ]; then
                part_done "$_bv_dir" "volume:$_bv_vol" "left out" "never, by the preset"
            else
                part_done "$_bv_dir" "volume:$_bv_vol" "not due" "every $_bv_days day(s)"
            fi

            continue
        fi

        backup_volume "$_bv_vol" "$_bv_fs" "$_bv_gb" "$_bv_d"
    done 7<"$_bv_dir/vols"
}

# backup_volume VOL FS SIZE DIR - fetch the image of one volume into DIR,
# compressed here; a backup of it that failed leaves the older ones
# shellcheck disable=SC2317,SC2329
backup_volume() {
    _bo_vol=$1
    _bo_d=$4
    _bo_now=$(date +%s)
    _bo_err=""
    mkdir -p "$_bo_d" && chmod 700 "$_bo_d"
    rm -f "$_bo_d/.incoming"
    : >"$_bv_dir/vhead"
    rm -f "$_bv_dir/vkeep" "$_bv_dir/vkeep.fail"
    phase_set "$_bv_dir" "fetching the volume $_bo_vol ($3)"
    echo "$_bo_d/.incoming" >"$_bv_dir/watch"
    echo "volume:$_bo_vol" >"$_bv_dir/cur"
    rm -f "$_bv_dir/total" "$_bv_dir/rate"
    echo "$_bv_dir/verr" >"$_bv_dir/pcent"
    if [ "$access" = gate ]; then
        _bo_cmd="backup volume $_bo_vol $(conf_number BACKUP_SNAPSHOT_MB 1024 16 1048576)"
    else
        _bo_cmd=$(remote_root_cmd "ROOT='${DEPLOY_REMOTE_ROOT:-}'
VOL='$_bo_vol'
SNAP_MB='$(conf_number BACKUP_SNAPSHOT_MB 1024 16 1048576)'
$(remote_volume_script)")
    fi
    _bo_zip=gzip

    if command -v pigz >/dev/null 2>&1; then
        _bo_zip=pigz
    fi

    # A volume is many gigabytes: given up only when nothing comes for a
    # while (neither data nor how far it is)
    # shellcheck disable=SC2086
    {
        # shellcheck disable=SC2094
        stall_limited "$_bo_d/.incoming" "$_bv_dir/verr" -- $ssh_cmd $h_opts "$h_target" "$_bo_cmd" 2>"$_bv_dir/verr" && _bo_rc=0 || _bo_rc=$?
        echo "$_bo_rc" >"$_bv_dir/vrc"
    } | {
        while IFS= read -r _bo_line; do

            case "$_bo_line" in
            "#data")
                backup_write "$_bo_d/.incoming" "$_bv_dir/vkeep" "$_bo_zip" -1
                break
                ;;
            "#"*) printf '%s\n' "$_bo_line" >>"$_bv_dir/vhead" ;;
            esac
        done
    } || true
    _bo_rc=$(cat "$_bv_dir/vrc" 2>/dev/null || echo 255)
    _bo_fs=$(sed -n 's/^#fs //p' "$_bv_dir/vhead" | head -n 1 | tr -cd 'a-z0-9')
    _bo_tool=$(sed -n 's/^#tool //p' "$_bv_dir/vhead" | head -n 1 | tr -cd 'a-z0-9.')
    _bo_note=$(sed -n 's/^#note //p' "$_bv_dir/vhead" | paste -s -d ';' - | sed 's/;/; /g')
    _bo_err=$(sed -n 's/^#error //p' "$_bv_dir/vhead" | head -n 1)

    _bo_kept=$(backup_write_why "$_bv_dir/vkeep" "$_bo_d")

    if [ -n "$_bo_err" ]; then
        :
    elif [ -n "$_bo_kept" ]; then
        _bo_err=$_bo_kept
    elif [ "$_bo_rc" = 124 ]; then
        _bo_err="nothing came for $(conf_number BACKUP_STALL 900 60 86400)s (BACKUP_STALL), given up"
    elif [ "$_bo_rc" != 0 ]; then
        _bo_err=$(gate_backup_why "$_bv_dir/verr")
        _bo_err=${_bo_err:-$(ssh_why "$(tr '\r' '\n' <"$_bv_dir/verr" 2>/dev/null | sed 's/^ *//' | grep -v '^$\|^deploy.sh:\|^tunnel via \|Completed:\|^Elapsed:' | tail -n 1)")}
        _bo_err=${_bo_err:-it ended with exit $_bo_rc}
    elif [ ! -s "$_bo_d/.incoming" ] || [ -z "$_bo_fs" ]; then
        _bo_err="nothing came"
    elif ! gzip -t "$_bo_d/.incoming" 2>/dev/null; then
        _bo_err="what came is not whole (gzip -t)"
    fi

    if [ -n "$_bo_err" ]; then
        rm -f "$_bo_d/.incoming"
        backup_state_set "$_bo_d" "error=$_bo_err" "tried=$_bo_now"
        echo "==> $h_name: ${o_red}no backup of the volume $_bo_vol${o_off}: $_bo_err"
        part_done "$_bv_dir" "volume:$_bo_vol" failed "$_bo_err"
        _bv_why="${_bv_why:+$_bv_why; }volume $_bo_vol: $_bo_err"
        return 0
    fi

    _bo_stamp=${backup_run_stamp:-$(date -u +%Y%m%d-%H%M%S)}

    while [ -n "$(find "$_bo_d" -name "$_bo_stamp.*" 2>/dev/null)" ]; do
        sleep 1
        _bo_stamp=$(date -u +%Y%m%d-%H%M%S)
    done

    _bo_file="$_bo_stamp.$_bo_fs.ptcl.gz"
    chmod 600 "$_bo_d/.incoming"
    mv -f "$_bo_d/.incoming" "$_bo_d/$_bo_file"
    _bo_size=$(backup_size "$_bo_d/$_bo_file")
    backup_state_set "$_bo_d" "vol=$_bo_vol" "file=$_bo_file" "at=$_bo_now" "size=$_bo_size" "fs=$_bo_fs" "tool=$_bo_tool" "of=$3" "note=$_bo_note" "error="
    backup_files "$_bo_d" | tail -n +2 | while IFS= read -r _bo_old; do
        rm -f "$_bo_d/$_bo_old"
    done
    echo "==> $h_name: volume $_bo_vol ${o_green}saved${o_off} ($_bo_size of $3, $_bo_fs, $_bo_tool)${_bo_note:+ ($_bo_note)}"
    part_done "$_bv_dir" "volume:$_bo_vol" new "$_bo_size of $3, $_bo_tool${_bo_note:+; $_bo_note}"
}

# remote_extra_script - shell code for the host, run as root: the paths
# BACKUP_EXTRA names in its autoupgrade.conf, each backed up on its own.
# Only a path that is named there is ever read, so the control center
# cannot widen it. $MODE look: "#extra PATH KB" for each (KB "-" when it
# is not there). $MODE take: the one $XPATH as a tar.gz after "#data",
# or "#same" when its sum is $LAST (the one of the backup there is); "#sum",
# "#size KB", "#error". $ROOT is a test root
# shellcheck disable=SC2317,SC2329
remote_extra_script() {
    remote_ssh_code
    cat <<'SCRIPT'
x_paths=$(sed -n 's/^[ \t]*BACKUP_EXTRA=//p' "$ROOT/etc/autoupgrade/autoupgrade.conf" 2>/dev/null |
    tail -n 1 | sed "s/^[\"']//; s/[\"'][ \t]*\$//")
# Not set at all: /usr/local, and that only when it is there
x_default=0
if ! grep -q '^[ \t]*BACKUP_EXTRA=' "$ROOT/etc/autoupgrade/autoupgrade.conf" 2>/dev/null; then
    x_paths=/usr/local
    x_default=1
fi
# x_rel PATH - x_r: the path from the root on (. for / itself), x_a: as
# it is named
x_rel() {
    case "$1" in
    *[!A-Za-z0-9._@+/-]* | */../* | */.. | /../* | /.. | */./* | */. | //*) return 1 ;;
    /)
        x_r=.
        x_a=/
        return 0
        ;;
    /?*)
        x_r=${1#/}
        x_r=${x_r%/}
        x_a=/$x_r
        return 0
        ;;
    esac

    return 1
}
# x_ram - true when the root of this system is in memory (a diskless
# Alpine): there is nothing of / to take, its boot medium is its backup
x_ram() {
    case "$(awk '$2 == "/" { t = $3 } END { print t }' "$ROOT/proc/mounts" 2>/dev/null)" in
    tmpfs | ramfs | rootfs) return 0 ;;
    esac

    return 1
}
# x_used - what the file system of / has in use, in KB. One line for it
# (-P): df breaks the line after a long name of a device, as a volume
# has (/dev/mapper/vg-lv), and the numbers are on the next one then
x_used() {
    df -kP "$ROOT/" 2>/dev/null | awk 'NR > 1 && NF >= 6 { u = $(NF - 3) } END { print u + 0 }'
}
# x_dev PATH - the file system PATH is on, as a number
x_dev() {
    stat -c '%d' "$1" 2>/dev/null
}
# What a backup of / leaves out though it is on its file system, because
# it is no state of the system: x_cut (directories; they are there
# themselves, empty) and x_swaps (swap files), from the root on. What is
# mounted below / (/proc, /sys, /dev, /run, other disks) is left out
# because only the file system of / is taken
x_cut="proc sys dev run tmp var/tmp var/cache/apk var/cache/apt/archives lost+found"
x_swaps=""

for x_s in $(awk '$2 == "file" { print $1 }' "$ROOT/proc/swaps" 2>/dev/null); do

    case "$x_s" in
    /*[!A-Za-z0-9._@+/-]*) ;;
    /?*) x_swaps="$x_swaps ${x_s#/}" ;;
    esac
done
x_nl='
'
# x_walk print|stat - everything of that backup: its names, a line each,
# or name, size, time, owner, mode and kind of each (of a directory left
# out without its time). A name with a line end in it is left out
x_walk() {
    x_how=$1
    set --

    for x_c in $x_cut; do
        set -- "$@" ${1:+-o} -path "./$x_c"
    done

    # Left out altogether: such names, and the swap files
    x_gone=""

    for x_c in $x_swaps $k_cut; do
        x_gone="$x_gone -o -path ./$x_c"
    done

    # shellcheck disable=SC2086
    if [ "$x_how" = print ]; then
        (cd "$ROOT/" && find . -xdev \( -name "*$x_nl*" $x_gone \) -prune -o \( "$@" \) -prune -print -o -print)
    else
        (cd "$ROOT/" && find . -xdev \( -name "*$x_nl*" $x_gone \) -prune -o \( "$@" \) -prune -exec stat -c '%n %a %u %g %F' {} + \
            -o -exec stat -c '%n %s %Y %a %u %g %F' {} +)
    fi
}
# x_others - the file systems mounted below / that a backup of / does not
# hold: disks and datasets, not what the kernel makes up
x_others() {
    awk '$2 != "/" && $2 ~ /^\// && ($1 ~ /^\/dev\// || $3 == "zfs" || $3 == "nfs" || $3 == "nfs4") &&
        $2 !~ /^\/(proc|sys|dev|run)(\/|$)/ { printf "%s ", $2 }' "$ROOT/proc/mounts" 2>/dev/null
}
set -f
# / is named: a path on its file system is in that backup already. On a
# system that runs in memory / is not taken; /usr/local is then, as when
# nothing is named (when it is there)
x_root=0

for x_p in $x_paths; do

    if [ "$x_p" = / ] && ! x_ram; then
        x_root=1
    elif [ "$x_p" = / ]; then

        case " $x_paths " in
        *" /usr/local "* | *" /usr/local/ "*) ;;
        *)
            if [ -e "$ROOT/usr/local" ]; then
                x_paths="$x_paths /usr/local"
            fi
            ;;
        esac
    fi
done

if [ "$MODE" = look ]; then
    for x_p in $x_paths; do

        if ! x_rel "$x_p"; then
            continue
        fi

        if [ "$x_a" = / ]; then

            if x_ram; then
                echo "#skip / the root of this system is in memory (diskless): its boot medium is its backup"
            else
                echo "#extra / $(x_used)"
            fi
        elif [ "$x_root" = 1 ] && [ -e "$ROOT/$x_r" ] && [ "$(x_dev "$ROOT/$x_r")" = "$(x_dev "$ROOT/")" ]; then
            echo "#skip $x_a it is in the backup of /"
        elif [ -e "$ROOT/$x_r" ]; then
            echo "#extra $x_a $(du -sk "$ROOT/$x_r" 2>/dev/null | awk '{ print $1 + 0 }')"
        elif [ "$x_default" = 0 ]; then
            echo "#extra $x_a -"
        fi
    done

    exit 0
fi

x_named=0

for x_p in $x_paths; do

    if x_rel "$x_p" && [ "$x_a" = "$XPATH" ]; then
        x_named=1
    fi
done

if [ "$x_named" != 1 ] || ! x_rel "$XPATH"; then
    echo "#error $XPATH is not named in BACKUP_EXTRA of this host"
    exit 3
fi

if [ ! -e "$ROOT/$x_r" ]; then
    echo "#error $XPATH is not there"
    exit 3
fi

if [ "$x_a" = / ]; then

    if x_ram; then
        echo "#error the root of this system is in memory (diskless): its boot medium is its backup"
        exit 3
    fi

    # What it holds: the name, size, time, owner, mode and kind of
    # everything (reading every file of a system for a sum takes too long)
    x_new=$(x_walk stat 2>/dev/null | LC_ALL=C sort | sha256sum | awk '{ print $1 }')
    echo "#sum $x_new"

    if [ "$x_new" = "$LAST" ]; then
        echo "#same"
        exit 0
    fi

    x_kb=$(x_used)
    echo "#size $x_kb"
    x_more=$(x_others)

    if [ -n "$x_more" ]; then
        echo "#others $x_more"
    fi

    # Capabilities and ACLs go along where this tar can (GNU tar)
    x_opts=""

    for x_o in --xattrs --acls; do

        if tar "$x_o" --no-recursion -cf /dev/null -C "$ROOT/" . 2>/dev/null; then
            x_opts="$x_opts $x_o"
        fi
    done

    # A tar that stays on one file system itself (GNU tar) walks it: a
    # file that goes while it reads is a note then, not the end. Another
    # one (busybox) is given the names
    if tar --one-file-system --no-recursion -cf /dev/null -C "$ROOT/" . 2>/dev/null; then

        for x_c in $x_cut; do
            x_opts="$x_opts --exclude=./$x_c/*"
        done

        for x_c in $x_swaps $k_cut; do
            x_opts="$x_opts --exclude=./$x_c"
        done

        echo "#data"
        # shellcheck disable=SC2086
        tar -C "$ROOT/" $x_opts --one-file-system -czf - . &
        x_pid=$!
    elif tar --no-recursion -cf /dev/null -C "$ROOT/" . 2>/dev/null; then
        echo "#data"
        # shellcheck disable=SC2086
        x_walk print | tar -C "$ROOT/" $x_opts --no-recursion -czf - -T - &
        x_pid=$!
    else
        echo "#error the tar of this host can neither stay on one file system nor take a list of names: / is not taken"
        exit 3
    fi
else
    # Keys of root that are not sent through the gate
    x_prune="-path ./none"
    x_opts=""

    for x_c in $k_cut; do

        # shellcheck disable=SC2254
        case "$x_r" in
        $x_c | $x_c/*)
            echo "#error $XPATH is a key of root's ssh: it is not sent through the gate, only to a control center that is root here"
            exit 3
            ;;
        esac

        x_prune="$x_prune -o -path $x_c"
        x_opts="$x_opts --exclude=$x_c"
    done

    # What it holds: every file's content, and owner, mode and link target of
    # everything; times do not count
    x_new=$(
        cd "$ROOT/" || exit 1
        {
            find "$x_r" \( $x_prune \) -prune -o -type f -exec sha256sum {} +
            find "$x_r" \( $x_prune \) -prune -o -exec stat -c '%a %u %g %F %N' {} +
        } 2>/dev/null | LC_ALL=C sort | sha256sum | awk '{ print $1 }'
    )
    echo "#sum $x_new"

    if [ "$x_new" = "$LAST" ]; then
        echo "#same"
        exit 0
    fi

    x_kb=$(du -sk "$ROOT/$x_r" 2>/dev/null | awk '{ print $1 + 0 }')
    echo "#size $x_kb"
    echo "#data"
    # shellcheck disable=SC2086
    tar -C "$ROOT/" $x_opts -czf - "$x_r" &
    x_pid=$!
fi

# How far it is, on the error output as partclone says it: what tar has
# read of the size du gave (the data comes compressed, its size says
# nothing of that)
(
    while [ -r "/proc/$x_pid/io" ]; do
        awk -v kb="${x_kb:-0}" '$1 == "rchar:" && kb > 0 { p = int($2 * 100 / (kb * 1024)); printf "Completed: %d%%\r", (p > 99 ? 99 : p) }' "/proc/$x_pid/io" >&2 2>/dev/null
        sleep 2
    done
) &
x_watch=$!
wait "$x_pid"
x_rc=$?
kill "$x_watch" 2>/dev/null
exit "$x_rc"
SCRIPT
}

# extra_dir STORE PATH - where the backups of PATH of a host are kept
extra_dir() {
    _ed_n=$(printf '%s' "$2" | sed 's|^/||; s|/|__|g' | tr -c 'A-Za-z0-9._+-' '_')
    # / itself: _root
    printf '%s/extra/%s' "$1" "${_ed_n:-_root}"
}

# extra_cmd WORDS... - the command for the host that runs
# remote_extra_script: "look", or "take PATH SUM" (SUM - for none)
# shellcheck disable=SC2317,SC2329
extra_cmd() {
    if [ "$access" = gate ]; then
        echo "backup extra $*"
        return 0
    fi

    remote_root_cmd "ROOT='${DEPLOY_REMOTE_ROOT:-}'
KEYS=1
MODE='$1'
XPATH='${2:-}'
LAST='$([ "${3:--}" = - ] || echo "$3")'
$(remote_extra_script)"
}

# extra_look NAME DIR STORE - the paths BACKUP_EXTRA names on a host, with
# their size, into STORE/extra/list ("PATH<TAB>KB", KB - when it is not
# there); none: no list. A host whose gate knows no such backup yet has
# none
# shellcheck disable=SC2317,SC2329
extra_look() {
    _el_dir=$2
    : >"$_el_dir/xlook"
    # shellcheck disable=SC2086
    limited $ssh_cmd $h_opts "$h_target" "$(extra_cmd look)" >"$_el_dir/xlook" 2>"$_el_dir/xerr" || true
    sed -n 's/^#extra \(\/[A-Za-z0-9._@+\/-]*\) \(-\|[0-9][0-9]*\)$/\1	\2/p' "$_el_dir/xlook" >"$_el_dir/xlist"
    # What it names and does not take, and why (a path that is in the
    # backup of /; / on a system that runs in memory)
    sed -n 's/^#skip \(\/[A-Za-z0-9._@+\/-]*\) \([A-Za-z0-9 ():,.\/-]*\)$/\1	\2/p' "$_el_dir/xlook" >"$_el_dir/xskip"

    if [ -s "$_el_dir/xlist" ]; then
        mkdir -p "$3/extra" && chmod 700 "$3/extra"
        cp "$_el_dir/xlist" "$3/extra/list"
    else
        rm -f "$3/extra/list"
    fi

    # For the dialog that asks what to take: it shows them with the reason
    if [ -s "$_el_dir/xskip" ]; then
        mkdir -p "$3/extra" && chmod 700 "$3/extra"
        cp "$_el_dir/xskip" "$3/extra/skip"
    else
        rm -f "$3/extra/skip"
    fi
}

# extra_wanted PATH AT STORE - true when this backup takes PATH, whose
# backup was last checked at AT (empty: never): with --only=LIST when it
# is named (PATH or HOST:PATH), otherwise when it is due by the preset of
# the host (by default at every backup, and sent only when it changed)
# shellcheck disable=SC2317,SC2329
extra_wanted() {
    if [ -n "$backup_only" ]; then

        case ",$backup_only," in
        *",$1,"* | *",$h_name:$1,"*) return 0 ;;
        esac

        return 1
    fi

    preset_due "$3" "$1" "$2"
}

# system_wanted AT STORE - true when this backup takes the system of the
# host (its settings: /etc and the package lists, or the apkovl), last
# checked at AT (empty: never): with --only=LIST unless it names
# HOST:-system (or -system), otherwise when its preset has it due (by
# default at every backup, and sent only when it changed)
# shellcheck disable=SC2317,SC2329
system_wanted() {
    if [ -n "$backup_only" ]; then

        case ",$backup_only," in
        *",-system,"* | *",$h_name:-system,"*) return 1 ;;
        esac

        return 0
    fi

    preset_due "$2" system "$1"
}

# backup_extras_of NAME DIR STORE - the paths of BACKUP_EXTRA of a host,
# looked at now, the ones this backup takes fetched one by one. Sets
# _bx_why when one that was wanted gave no backup
# shellcheck disable=SC2317,SC2329
backup_extras_of() {
    _bx_dir=$2
    _bx_store=$3
    _bx_why=""
    phase_set "$_bx_dir" "looking at the paths of BACKUP_EXTRA"
    extra_look "$1" "$_bx_dir" "$_bx_store"

    while IFS='	' read -r _bx_p _bx_kb; do
        echo "==> $h_name: $_bx_p: not taken on its own: $_bx_kb"
    done <"$_bx_dir/xskip"

    [ -f "$_bx_store/extra/list" ] || return 0

    while IFS='	' read -r _bx_p _bx_kb <&8; do
        _bx_d=$(extra_dir "$_bx_store" "$_bx_p")
        _bx_at=$(backup_state "$_bx_d" checked)

        if [ "$_bx_kb" = - ]; then
            echo "==> $h_name: ${o_red}no backup of $_bx_p${o_off}: BACKUP_EXTRA names it, and it is not there on the host"
            part_done "$_bx_dir" "path:$_bx_p" failed "not there on the host"
            _bx_why="${_bx_why:+$_bx_why; }$_bx_p: not there"
            continue
        fi

        if ! extra_wanted "$_bx_p" "$_bx_at" "$_bx_store"; then
            _bx_days=$(preset_days "$_bx_store" "$_bx_p")

            if [ -z "$_bx_at" ]; then
                echo "==> $h_name: ${o_yellow}in no backup${o_off}: $_bx_p was never taken and is left out now"
            elif [ "$_bx_days" = never ]; then
                echo "==> $h_name: $_bx_p: never taken by the preset of the host; its backup is $(( ($(date +%s) - _bx_at) / 86400 )) day(s) old"
            else
                echo "==> $h_name: $_bx_p: not taken now, its backup is $(( ($(date +%s) - _bx_at) / 86400 )) day(s) old (every $_bx_days by the preset)"
            fi

            if [ -n "$backup_only" ]; then
                part_done "$_bx_dir" "path:$_bx_p" "not taken"
            elif [ "$_bx_days" = never ]; then
                part_done "$_bx_dir" "path:$_bx_p" "left out" "never, by the preset"
            else
                part_done "$_bx_dir" "path:$_bx_p" "not due" "every $_bx_days day(s)"
            fi

            continue
        fi

        backup_extra "$_bx_p" "$_bx_kb" "$_bx_d" "$_bx_store"
    done 8<"$_bx_store/extra/list"
}

# backup_extra PATH KB DIR - fetch the tar.gz of one path into DIR; one
# that did not change since its last backup is not sent again, and a
# backup that failed leaves the older ones
# shellcheck disable=SC2317,SC2329
backup_extra() {
    _bx_p=$1
    _bx_d=$3
    _bx_now=$(date +%s)
    _bx_err=""
    _bx_last=""
    mkdir -p "$_bx_d" && chmod 700 "$_bx_d"
    rm -f "$_bx_d/.incoming"
    : >"$_bx_dir/xhead"
    rm -f "$_bx_dir/xkeep" "$_bx_dir/xkeep.fail"
    _bx_f=$(backup_state "$_bx_d" file)

    # The sum only counts while the newest run has a copy
    if [ -n "$_bx_f" ] && part_in_latest "${_bx_store%/state}" "path:$_bx_p"; then
        _bx_last=$(backup_state "$_bx_d" sum | tr -cd 'a-f0-9')
    fi

    phase_set "$_bx_dir" "fetching $_bx_p"
    echo "$_bx_d/.incoming" >"$_bx_dir/watch"
    echo "path:$_bx_p" >"$_bx_dir/cur"
    rm -f "$_bx_dir/total" "$_bx_dir/rate"
    # The host says how far it is on its error output
    echo "$_bx_dir/xerr" >"$_bx_dir/pcent"
    # Like a volume: a path can be large
    # shellcheck disable=SC2086
    {
        # shellcheck disable=SC2094
        stall_limited "$_bx_d/.incoming" "$_bx_dir/xerr" -- $ssh_cmd $h_opts "$h_target" "$(extra_cmd take "$_bx_p" "${_bx_last:--}")" 2>"$_bx_dir/xerr" && _bx_rc=0 || _bx_rc=$?
        echo "$_bx_rc" >"$_bx_dir/xrc"
    } | {
        while IFS= read -r _bx_line; do

            case "$_bx_line" in
            "#data")
                backup_write "$_bx_d/.incoming" "$_bx_dir/xkeep"
                break
                ;;
            "#"*) printf '%s\n' "$_bx_line" >>"$_bx_dir/xhead" ;;
            esac
        done
    } || true
    rm -f "$_bx_dir/watch" "$_bx_dir/pcent"
    # What it said, without how far it was
    tr '\r' '\n' <"$_bx_dir/xerr" 2>/dev/null | grep -v '^Completed: [0-9]*%$' >"$_bx_dir/xerr.new" || true
    mv -f "$_bx_dir/xerr.new" "$_bx_dir/xerr"
    _bx_rc=$(cat "$_bx_dir/xrc" 2>/dev/null || echo 255)
    _bx_sum=$(sed -n 's/^#sum //p' "$_bx_dir/xhead" | head -n 1 | tr -cd 'a-f0-9')
    _bx_err=$(sed -n 's/^#error //p' "$_bx_dir/xhead" | head -n 1)
    _bx_note=""

    _bx_kept=$(backup_write_why "$_bx_dir/xkeep" "$_bx_d")

    if [ -n "$_bx_err" ]; then
        :
    elif [ -n "$_bx_kept" ]; then
        _bx_err=$_bx_kept
    elif [ "$_bx_rc" = 124 ]; then
        _bx_err="nothing came for $(conf_number BACKUP_STALL 900 60 86400)s (BACKUP_STALL), given up"
    elif [ "$_bx_rc" != 0 ] && [ "$_bx_rc" != 1 ]; then
        _bx_err=$(gate_backup_why "$_bx_dir/xerr")
        _bx_err=${_bx_err:-$(ssh_why "$(tr -d '\r' <"$_bx_dir/xerr" 2>/dev/null | sed 's/^ *//' | grep -v '^$\|^deploy.sh:\|^tunnel via ' | tail -n 1)")}
        _bx_err=${_bx_err:-it ended with exit $_bx_rc}
    elif [ -z "$_bx_sum" ]; then
        _bx_err="no answer to make sense of"
    elif grep -qx '#same' "$_bx_dir/xhead"; then
        rm -f "$_bx_d/.incoming"
        backup_state_set "$_bx_d" "path=$_bx_p" "checked=$_bx_now" "error="
        echo "==> $h_name: $_bx_p ${o_green}unchanged${o_off} since $(backup_when "$_bx_f")"
        part_done "$_bx_dir" "path:$_bx_p" unchanged
        return 0
    elif [ ! -s "$_bx_d/.incoming" ]; then
        _bx_err="nothing came"
    elif ! gzip -t "$_bx_d/.incoming" 2>/dev/null; then
        _bx_err="what came is not whole (gzip -t)"
    fi

    if [ -n "$_bx_err" ]; then
        rm -f "$_bx_d/.incoming"
        backup_state_set "$_bx_d" "path=$_bx_p" "error=$_bx_err" "tried=$_bx_now"
        echo "==> $h_name: ${o_red}no backup of $_bx_p${o_off}: $_bx_err"
        part_done "$_bx_dir" "path:$_bx_p" failed "$_bx_err"
        _bx_why="${_bx_why:+$_bx_why; }$_bx_p: $_bx_err"
        return 0
    fi

    # tar ended with 1: it read a file that changed meanwhile
    if [ "$_bx_rc" = 1 ]; then
        _bx_note="tar: $(tr -d '\r' <"$_bx_dir/xerr" 2>/dev/null | grep -v '^$' | tail -n 1)"
    fi

    # / is its own file system only: the others mounted below it are named
    _bx_others=$(sed -n 's/^#others //p' "$_bx_dir/xhead" | head -n 1 | tr -cd 'A-Za-z0-9._@+/ -' | sed 's/ *$//')

    if [ -n "$_bx_others" ]; then
        _bx_note="${_bx_note:+$_bx_note; }not in it, file systems of their own: $_bx_others"
    fi

    _bx_stamp=${backup_run_stamp:-$(date -u +%Y%m%d-%H%M%S)}

    while [ -n "$(find "$_bx_d" -name "$_bx_stamp.*" 2>/dev/null)" ]; do
        sleep 1
        _bx_stamp=$(date -u +%Y%m%d-%H%M%S)
    done

    _bx_file="$_bx_stamp.tar.gz"
    chmod 600 "$_bx_d/.incoming"
    mv -f "$_bx_d/.incoming" "$_bx_d/$_bx_file"
    _bx_size=$(backup_size "$_bx_d/$_bx_file")
    backup_state_set "$_bx_d" "path=$_bx_p" "sum=$_bx_sum" "file=$_bx_file" "size=$_bx_size" "checked=$_bx_now" "changed=$_bx_now" "note=$_bx_note" "error="
    backup_files "$_bx_d" | tail -n +2 | while IFS= read -r _bx_old; do
        rm -f "$_bx_d/$_bx_old"
    done
    echo "==> $h_name: $_bx_p ${o_green}saved${o_off} ($_bx_size)${_bx_note:+ ($_bx_note)}"
    part_done "$_bx_dir" "path:$_bx_p" new "$_bx_note"
}

# remote_tools_script - shell code for a host, run as root: what backups
# of it need and it lacks, installed: partclone (the LVM volumes of a
# boot device) and sfdisk (the partition table of a boot medium). With
# $LBU 1 lbu commit after it on a diskless Alpine, so they are there
# after the next boot. "#had" when nothing was missing, else "#added
# WORDS", "#committed", "#note", "#error". $ROOT is a test root
# shellcheck disable=SC2317,SC2329
remote_tools_script() {
    cat <<'SCRIPT'
t_add=""
if ! command -v partclone.extfs >/dev/null 2>&1 && ! command -v partclone.ext4 >/dev/null 2>&1 && ! command -v partclone.fat >/dev/null 2>&1; then
    t_add=partclone
fi
if ! command -v sfdisk >/dev/null 2>&1; then
    t_add="$t_add sfdisk"
fi
t_add=${t_add# }
if [ -z "$t_add" ]; then
    echo "#had"
    exit 0
fi
if command -v apk >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    if ! t_out=$(apk add $t_add 2>&1); then
        echo "#error apk add $t_add: $(printf '%s\n' "$t_out" | grep -v '^ *$' | tail -n 1)"

        if printf '%s' "$t_out" | grep -q 'unable to select\|no such package'; then
            echo "#note partclone is in the community repository: is it in /etc/apk/repositories?"
        fi

        exit 3
    fi
    echo "#added $t_add"
    if [ "$LBU" = 1 ] && command -v lbu >/dev/null 2>&1 && [ "$(awk '$2 == "/" { t = $3 } END { print t }' "$ROOT/proc/mounts" 2>/dev/null)" = tmpfs ]; then

        if t_out=$(lbu commit 2>&1); then
            echo "#committed"
        else
            echo "#note lbu commit failed, so they are gone after the next boot: $(printf '%s\n' "$t_out" | tail -n 1)"
        fi
    fi
elif command -v apt-get >/dev/null 2>&1; then
    # Debian has sfdisk in fdisk
    t_deb=$(printf '%s' "$t_add" | sed 's/sfdisk/fdisk/')
    # shellcheck disable=SC2086
    if ! t_out=$(DEBIAN_FRONTEND=noninteractive apt-get install -y $t_deb 2>&1 </dev/null); then
        echo "#error apt-get install $t_deb: $(printf '%s\n' "$t_out" | grep -v '^ *$' | tail -n 1)"
        exit 3
    fi
    echo "#added $t_add"
else
    echo "#error neither apk nor apt-get on the host"
    exit 3
fi
exit 0
SCRIPT
}

# tools_host NAME DIR - what backups of a host need, installed as root; a
# job of jobs_run
# shellcheck disable=SC2317,SC2329
tools_host() {
    _th_dir=$2
    phase_set "$_th_dir" "connecting"

    if ! host_resolve "$1" || ! host_connect "$_th_dir/err" "$_th_dir"; then
        echo "==> $1: ${o_red}not reached${o_off}"
        phase_set "$_th_dir" "failed: not reached"
        tunnel_close
        return 0
    fi

    phase_set "$_th_dir" "installing what backups need"
    _th_cmd=$(remote_root_cmd "ROOT='${DEPLOY_REMOTE_ROOT:-}'
LBU='$lbu_commit'
$(remote_tools_script)")
    # shellcheck disable=SC2086
    limited $ssh_cmd $h_opts "$h_target" "$_th_cmd" >"$_th_dir/thead" 2>"$_th_dir/terr" && _th_rc=0 || _th_rc=$?
    tunnel_close
    _th_note=$(sed -n 's/^#note //p' "$_th_dir/thead" | head -n 1)
    _th_err=$(sed -n 's/^#error //p' "$_th_dir/thead" | head -n 1)

    if grep -qx '#had' "$_th_dir/thead"; then
        echo "==> $h_name: partclone and sfdisk are there"
    elif grep -q '^#added ' "$_th_dir/thead"; then
        echo "==> $h_name: ${o_green}installed${o_off} $(sed -n 's/^#added //p' "$_th_dir/thead" | head -n 1)$(grep -qx '#committed' "$_th_dir/thead" && printf ', lbu commit done')${_th_note:+; $_th_note}"
    else
        [ -n "$_th_err" ] || _th_err=$(ssh_why "$(tr -d '\r' <"$_th_dir/terr" 2>/dev/null | grep -v '^$' | tail -n 1)")
        echo "==> $h_name: ${o_red}not installed${o_off}: ${_th_err:-it ended with exit $_th_rc}${_th_note:+; $_th_note}"
        phase_set "$_th_dir" "failed: not installed"
        return 0
    fi

    phase_set "$_th_dir" "done: installed"
}

# look_host NAME DIR - what is on the boot device of a host, for the
# dialog that asks what to take: nothing is fetched; a job of jobs_run
# shellcheck disable=SC2317,SC2329
look_host() {
    _lh_dir=$2
    _lh_store=$(backup_store "$1")
    phase_set "$_lh_dir" "connecting"

    # A job says how it went by its phase and returns 0: one that ends
    # otherwise never gets its end mark, and the run waits for it
    if ! host_resolve "$1" || ! host_connect "$_lh_dir/err" "$_lh_dir"; then
        phase_set "$_lh_dir" "failed: not reached"
        tunnel_close
        return 0
    fi

    # A router has one part, everything
    if host_is_router "$h_name"; then
        phase_set "$_lh_dir" "done: looked"
        tunnel_close
        return 0
    fi

    if mkdir -p "$_lh_store" 2>/dev/null && chmod 700 "$_lh_store"; then
        backup_medium "$h_name" "$_lh_dir" "$_lh_store" >/dev/null
        sed -n 's/^#vol //p' "$_lh_dir/mhead" >"$_lh_dir/vols"

        # What was known of a host that gave no answer stays
        if [ -s "$_lh_dir/vols" ]; then
            mkdir -p "$_lh_store/volumes" && chmod 700 "$_lh_store/volumes"
            cp "$_lh_dir/vols" "$_lh_store/volumes/list"
        elif grep -q '^#sum \|^#nothing$' "$_lh_dir/mhead"; then
            rm -f "$_lh_store/volumes/list"
        fi
    fi

    # A host that is not diskless has nothing there
    rmdir "$_lh_store/medium" 2>/dev/null || true

    # The paths its BACKUP_EXTRA names
    if [ -d "$_lh_store" ]; then
        extra_look "$1" "$_lh_dir" "$_lh_store"
    fi

    phase_set "$_lh_dir" "done: looked"
    tunnel_close
}

# backup_host NAME DIR - fetch one host's backup into its directory, and
# of a diskless host its whole boot medium and the volumes on its boot
# device; a job of jobs_run
# shellcheck disable=SC2317,SC2329
backup_host() {
    _bh_dir=$2
    host_resolve "$1"
    # A deploy or an upgrade at the host: waited for (3 hours at most), the
    # backup would copy what it changes
    _bh_w=0

    while [ "${busy_own:-0}" != 1 ] && host_busy "$h_name" && [ "$_bh_w" -lt 10800 ]; do
        phase_set "$_bh_dir" "waiting: a deploy or upgrade of it goes on"
        sleep 10
        _bh_w=$((_bh_w + 10))
    done

    phase_set "$_bh_dir" connecting
    _bh_store=$(backup_store "$h_name")
    _bh_now=$(date +%s)
    _bh_why=""
    _bh_last=""

    if mkdir -p "$_bh_store" 2>"$_bh_dir/err" && chmod 700 "$_bh_store"; then
        _bh_file=$(backup_state "$_bh_store" file)

        # The sum only counts while the newest run has a copy
        if [ -n "$_bh_file" ] && part_in_latest "${_bh_store%/state}" system; then
            _bh_last=$(backup_state "$_bh_store" sum | tr -cd 'a-f0-9')
        fi
    else
        _bh_why="cannot keep it here: $(tail -n 1 "$_bh_dir/err")"
    fi

    rm -f "$_bh_store/.incoming" "$_bh_dir/head" "$_bh_dir/rc" "$_bh_dir/parts"
    : >"$_bh_dir/head"

    # shellcheck disable=SC2086
    # The system of the host: by its preset, or as the dialog said. One
    # that is not taken is still asked about (skip): the host says what it
    # is, and whether it is diskless
    _bh_skip=""

    if [ -z "$_bh_why" ] && ! system_wanted "$(backup_state "$_bh_store" checked)" "$_bh_store"; then
        _bh_skip=skip
    fi

    # What it is to fetch, for how far it is; the system as a file that
    # grows to about the size of the last copy
    if [ -z "$_bh_why" ] && [ "$backup_look" != 1 ]; then
        backup_plan "$_bh_dir" "$_bh_store" "$_bh_skip"

        if [ -z "$_bh_skip" ]; then
            echo system >"$_bh_dir/cur"
            rm -f "$_bh_dir/rate"
            awk -F '\t' '$1 == "system" { print $2 }' "$_bh_dir/plan" >"$_bh_dir/total"
            echo "$_bh_store/.incoming" >"$_bh_dir/watch"
        fi
    fi

    if [ -z "$_bh_why" ] && host_connect 2>"$_bh_dir/err"; then
        phase_set "$_bh_dir" fetching

        for _bh_try in 1 2; do
            _bh_cmd=$(backup_remote_cmd "${_bh_skip:-$_bh_last}")
            : >"$_bh_dir/head"
            rm -f "$_bh_dir/keep" "$_bh_dir/keep.fail"
            {
                ssh_long "$_bh_cmd" 2>"$_bh_dir/err" && _bh_rc=0 || _bh_rc=$?
                echo "$_bh_rc" >"$_bh_dir/rc"
            } | {
                while IFS= read -r _bh_line; do

                    case "$_bh_line" in
                    "#data")
                        backup_write "$_bh_store/.incoming" "$_bh_dir/keep"
                        break
                        ;;
                    "#"*) printf '%s\n' "$_bh_line" >>"$_bh_dir/head" ;;
                    esac
                done
            } || true

            # A gate older than 0.9.63 knows no skip: then it is taken
            if [ -n "$_bh_skip" ] && grep -q 'not a sum' "$_bh_dir/err" 2>/dev/null; then
                _bh_skip=""
                continue
            fi

            break
        done

        _bh_rc=$(cat "$_bh_dir/rc" 2>/dev/null || echo 255)
        _bh_kind=$(sed -n 's/^#kind //p' "$_bh_dir/head" | head -n 1)
        _bh_sum=$(sed -n 's/^#sum //p' "$_bh_dir/head" | head -n 1 | tr -cd 'a-f0-9')
        _bh_ext=$(sed -n 's/^#name //p' "$_bh_dir/head" | head -n 1 | tr -cd 'A-Za-z0-9._-')
        _bh_note=$(sed -n 's/^#note //p' "$_bh_dir/head" | paste -s -d ';' - | sed 's/;/; /g')
        _bh_err=$(sed -n 's/^#error //p' "$_bh_dir/head" | head -n 1)

        _bh_kept=$(backup_write_why "$_bh_dir/keep" "$_bh_store")

        if [ -n "$_bh_err" ]; then
            _bh_why=$_bh_err
        elif [ -n "$_bh_kept" ]; then
            _bh_why=$_bh_kept
        elif [ "$_bh_rc" = 124 ]; then
            _bh_why="no end within ${backup_limit}s"
        elif [ "$_bh_rc" != 0 ] && { [ "$_bh_kind" != tar ] || [ "$_bh_rc" != 1 ]; }; then
            _bh_why=$(gate_backup_why "$_bh_dir/err")
            _bh_why=${_bh_why:-$(ssh_why "$(tr -d '\r' <"$_bh_dir/err" 2>/dev/null | sed 's/^ *//' | grep -v '^$\|^deploy.sh:\|^tunnel via ' | tail -n 1)")}

            if [ "$_bh_rc" = 255 ]; then
                _bh_why="not reached${_bh_why:+: $_bh_why}"
            fi

            _bh_why=${_bh_why:-it ended with exit $_bh_rc}
        elif [ -z "$_bh_sum" ]; then
            _bh_why="no answer to make sense of"
        elif grep -qx '#skipped' "$_bh_dir/head"; then
            _bh_at=$(backup_state "$_bh_store" checked)

            if [ -z "$_bh_at" ]; then
                echo "==> $h_name: ${o_yellow}in no backup${o_off}: its system was never taken and is left out now"
                part_done "$_bh_dir" system "left out" "never taken"
            elif [ "$(preset_days "$_bh_store" system)" = never ] && [ -z "$backup_only" ]; then
                echo "==> $h_name: system: never taken by the preset of the host; its backup is $(( (_bh_now - _bh_at) / 86400 )) day(s) old"
                part_done "$_bh_dir" system "left out" "never, by the preset"
            elif [ -n "$backup_only" ]; then
                echo "==> $h_name: system: not taken now, its backup is $(( (_bh_now - _bh_at) / 86400 )) day(s) old"
                part_done "$_bh_dir" system "not taken"
            else
                echo "==> $h_name: system: not taken now, its backup is $(( (_bh_now - _bh_at) / 86400 )) day(s) old"
                part_done "$_bh_dir" system "not due" "every $(preset_days "$_bh_store" system) day(s)"
            fi

            phase_set "$_bh_dir" "done: system not taken"
        elif grep -qx '#same' "$_bh_dir/head"; then
            backup_state_set "$_bh_store" "checked=$_bh_now" "note=$_bh_note" "error="
            _bh_since=$(backup_state "$_bh_store" file)
            echo "==> $h_name: ${o_green}unchanged${o_off} since $(backup_when "$_bh_since")${_bh_note:+ ($_bh_note)}"
            part_done "$_bh_dir" system unchanged "$_bh_note"
            phase_set "$_bh_dir" "done: unchanged"
        elif [ ! -s "$_bh_store/.incoming" ]; then
            _bh_why="nothing came"
        elif [ "$_bh_kind" = tar ] && ! gzip -t "$_bh_store/.incoming" 2>/dev/null; then
            _bh_why="what came is not whole (gzip -t)"
        elif [ "$_bh_kind" = apkovl ] && [ -n "$(backup_sha "$_bh_store/.incoming")" ] &&
            [ "$(backup_sha "$_bh_store/.incoming")" != "$_bh_sum" ]; then
            _bh_why="what came is not what the host has (sha256)"
        else
            _bh_stamp=${backup_run_stamp:-$(date -u +%Y%m%d-%H%M%S)}

            # Two in one second: the later one gets the next
            while backup_files "$_bh_store" | grep -q "^$_bh_stamp\."; do
                sleep 1
                _bh_stamp=$(date -u +%Y%m%d-%H%M%S)
            done

            _bh_file="$_bh_stamp.${_bh_ext:-bin}"

            chmod 600 "$_bh_store/.incoming"
            mv -f "$_bh_store/.incoming" "$_bh_store/$_bh_file"
            _bh_size=$(backup_size "$_bh_store/$_bh_file")

            # tar ended with 1: it read a file that changed meanwhile
            if [ "$_bh_rc" = 1 ]; then
                _bh_note="${_bh_note:+$_bh_note; }tar: $(tail -n 1 "$_bh_dir/err" 2>/dev/null)"
            fi

            backup_state_set "$_bh_store" "sum=$_bh_sum" "file=$_bh_file" "kind=$_bh_kind" "size=$_bh_size" \
                "checked=$_bh_now" "changed=$_bh_now" "note=$_bh_note" "error="
            backup_prune "$_bh_store"
            echo "==> $h_name: system ${o_green}saved${o_off} ($_bh_size)${_bh_note:+ ($_bh_note)}"
            part_done "$_bh_dir" system new "$_bh_note"
            phase_set "$_bh_dir" "done: saved $_bh_size"
        fi
    elif [ -z "$_bh_why" ]; then
        tunnel_report 2>>"$_bh_dir/err"
        _bh_why=$(ssh_why "$(tr -d '\r' <"$_bh_dir/err" 2>/dev/null | sed 's/^ *//' | grep -v '^$\|^deploy.sh:\|^tunnel via ' | tail -n 1)")
        _bh_why="not reached${_bh_why:+: $_bh_why}"
    fi

    if [ -n "$_bh_why" ]; then
        rm -f "$_bh_store/.incoming"

        if [ -d "$_bh_store" ]; then
            backup_state_set "$_bh_store" "error=$_bh_why" "tried=$_bh_now" 2>/dev/null || true
        fi

        echo "==> $h_name: ${o_red}no backup${o_off}: $_bh_why"
        part_done "$_bh_dir" system failed "$_bh_why"
        phase_set "$_bh_dir" "failed: $_bh_why"
    fi

    rm -f "$_bh_dir/watch" "$_bh_dir/total" "$_bh_dir/cur"

    # A diskless host that answered: its whole boot medium too. Without it
    # the host has no backup that brings it back, so that counts as none
    if grep -qx '#diskless' "$_bh_dir/head" 2>/dev/null; then
        _bh_was=$(cat "$_bh_dir/phase" 2>/dev/null)
        backup_medium "$h_name" "$_bh_dir" "$_bh_store"

        if [ -n "$_bm_why" ]; then
            backup_state_set "$_bh_store" "error=boot medium: $_bm_why" "tried=$_bh_now" 2>/dev/null || true
            phase_set "$_bh_dir" "failed: boot medium: $_bm_why"
        else
            backup_volumes_of "$h_name" "$_bh_dir" "$_bh_store"
            rm -f "$_bh_dir/watch"

            if [ -n "$_bv_why" ]; then
                backup_state_set "$_bh_store" "error=$_bv_why" "tried=$_bh_now" 2>/dev/null || true
                phase_set "$_bh_dir" "failed: $_bv_why"
            else
                phase_set "$_bh_dir" "$_bh_was"
            fi
        fi
    fi

    # A host that answered: the paths its BACKUP_EXTRA names, each on its
    # own. One that was wanted and gave none counts as no backup
    if [ -s "$_bh_dir/head" ] && [ -d "$_bh_store" ] && ! grep -qx '#router' "$_bh_dir/head"; then
        _bh_was=$(cat "$_bh_dir/phase" 2>/dev/null)
        backup_extras_of "$h_name" "$_bh_dir" "$_bh_store"

        if [ -n "$_bx_why" ]; then
            backup_state_set "$_bh_store" "error=$_bx_why" "tried=$_bh_now" 2>/dev/null || true
            phase_set "$_bh_dir" "failed: $_bx_why"
        else
            phase_set "$_bh_dir" "$_bh_was"
        fi
    fi

    # The run: a whole backup of the host, the parts not taken now linked
    if [ "$backup_look" != 1 ] && [ -d "$_bh_store" ]; then
        backup_assemble "$h_name" "$_bh_dir" "$_bh_store"
    fi

    tunnel_close "$h_name"
}

# backup_queue_dir - where the backups that wait their turn are kept:
# queue (a line each: NAME, VOLUMES, ONLY 1 or 0, the --only items of
# the host, its --keep item), running (the lines of the backup going on)
# and worker/run (the run of the overview that takes them one by one)
backup_queue_dir() {
    _bqd=$state_dir/backup-queue

    if [ ! -d "$_bqd" ]; then
        mkdir -p "$_bqd"
        chmod 700 "$_bqd" 2>/dev/null || true
    fi

    printf '%s' "$_bqd"
}

# backup_queue_lock - the queue is changed by one at a time; a lock left
# by one that went is taken over after a while
backup_queue_lock() {
    _bql_d=$(backup_queue_dir)/.lock
    _bql_n=0

    while ! mkdir "$_bql_d" 2>/dev/null; do
        _bql_n=$((_bql_n + 1))

        if [ "$_bql_n" -gt 50 ]; then
            rmdir "$_bql_d" 2>/dev/null || true
            _bql_n=0
        fi

        sleep 0.1 2>/dev/null || sleep 1
    done
}

# backup_queue_unlock - the lock of backup_queue_lock given back
backup_queue_unlock() {
    rmdir "$(backup_queue_dir)/.lock" 2>/dev/null || true
}

# backup_worker_run - the run of the overview that takes the queue, while
# it goes on (else nothing)
backup_worker_run() {
    _bwr=""

    if [ -s "$state_dir/backup-queue/worker/run" ]; then
        read -r _bwr <"$state_dir/backup-queue/worker/run" || true
    fi

    if [ -n "$_bwr" ] && center_run_alive "$_bwr"; then
        printf '%s' "$_bwr"
    fi
}

# backup_queue_marks - " NAME=now NAME=queued ...": the hosts whose backup
# goes on and those that wait for theirs
backup_queue_marks() {
    _bqm_d=$state_dir/backup-queue
    _bqm_r=$_bqm_d/running

    # What ran when the worker went (killed) is not going on
    if [ -z "$(backup_worker_run)" ]; then
        _bqm_r=/dev/null
    fi

    printf ' '
    awk -F '\t' 'FILENAME == r { printf "%s=now ", $1; next } { printf "%s=queued ", $1 }' r="$_bqm_r" "$_bqm_r" "$_bqm_d/queue" 2>/dev/null || true
}

# backup_enqueue NAME... - --backup --queue: their backups wait for their
# turn, with the options given (--only, --keep, --volumes, --preset); a
# host that waits already waits with these instead. The run that takes
# them is started when none goes on; its ID is printed
backup_enqueue() {
    _bq_d=$(backup_queue_dir)
    _bq_only=0

    if [ -n "$backup_only" ]; then
        _bq_only=1
    fi

    printf '%s\n' "$@" >"$stage/bq.names"
    backup_queue_lock
    awk -F '\t' 'NR == FNR { n[$0] = 1; next } !($1 in n)' "$stage/bq.names" "$_bq_d/queue" >"$_bq_d/queue.new" 2>/dev/null || true

    for _bq_h in "$@"; do
        # The items of this host, its name in front of each
        _bq_items=""

        for _bq_i in $(printf '%s' "$backup_only" | tr ',' ' '); do

            case "$_bq_i" in
            -) ;;
            "$_bq_h":*) _bq_items="$_bq_items,$_bq_i" ;;
            *:*) ;;
            *) _bq_items="$_bq_items,$_bq_h:$_bq_i" ;;
            esac
        done

        _bq_keep=""

        for _bq_i in $(printf '%s' "$backup_keep_for" | tr ',' ' '); do

            case "$_bq_i" in
            "$_bq_h":*) _bq_keep=$_bq_i ;;
            esac
        done

        printf '%s\t%s\t%s\t%s\t%s\n' "$_bq_h" "$backup_volumes" "$_bq_only" "${_bq_items#,}" "$_bq_keep" >>"$_bq_d/queue.new"
    done

    mv -f "$_bq_d/queue.new" "$_bq_d/queue"
    chmod 600 "$_bq_d/queue" 2>/dev/null || true
    backup_queue_start
    backup_queue_unlock
    printf '%s\n' "$_bqs_run"
}

# backup_queue_recover - what was being backed up when its run went
# without being stopped (this machine stopped, say) waits in the queue
# again, first, unless the host was queued anew meanwhile; with the lock
# held
backup_queue_recover() {
    _bqr_d=$(backup_queue_dir)

    if [ -s "$_bqr_d/running" ] && [ -z "$(backup_worker_run)" ]; then
        : >>"$_bqr_d/queue"
        awk -F '\t' 'FILENAME == ARGV[1] { n[$1] = 1; q[++k] = $0; next }
            !($1 in n) { print }
            END { for (i = 1; i <= k; i++) print q[i] }' "$_bqr_d/queue" "$_bqr_d/running" >"$_bqr_d/queue.new"
        mv -f "$_bqr_d/queue.new" "$_bqr_d/queue"
        chmod 600 "$_bqr_d/queue" 2>/dev/null || true
        rm -f "$_bqr_d/running"
    fi
}

# backup_queue_start - the run that takes the queue started when none
# goes on, its ID in _bqs_run; called with the lock held, so that no
# second one is started
backup_queue_start() {
    _bqs_d=$(backup_queue_dir)
    backup_queue_recover
    _bqs_run=$(backup_worker_run)

    if [ -z "$_bqs_run" ]; then
        rm -rf "$_bqs_d/worker"
        mkdir "$_bqs_d/worker"
        bg_start "$top/tools/deploy.sh" --backup-queue-run
        _bqs_run=$_cbg_id
        printf '%s\n' "$_bqs_run" >"$_bqs_d/worker/run"
    fi
}

# backup_worker - --backup-queue-run: the backups of the queue, those
# with the same options in one --backup, until none waits. Only the run
# that backup_enqueue started does it
backup_worker() {
    _bw_d=$(backup_queue_dir)
    _bw_me=${DEPLOY_PROGRESS:-}
    _bw_me=${_bw_me##*/}
    _bw_me=${_bw_me%.progress}
    _bw_run=""
    read -r _bw_run <"$_bw_d/worker/run" 2>/dev/null || true

    # Started just now: its ID may not be written yet
    _bw_n=0

    while [ -z "$_bw_run" ] && [ "$_bw_n" -lt 20 ]; do
        sleep 0.1 2>/dev/null || sleep 1
        _bw_n=$((_bw_n + 1))
        read -r _bw_run <"$_bw_d/worker/run" 2>/dev/null || true
    done

    if [ -z "$_bw_me" ] || [ "$_bw_run" != "$_bw_me" ]; then
        echo "The queue of backups is taken by another run ($_bw_run)."
        return 0
    fi

    while :; do
        backup_queue_lock

        if ! [ -s "$_bw_d/queue" ]; then
            rm -f "$_bw_d/running"
            rm -rf "$_bw_d/worker"
            backup_queue_unlock
            break
        fi

        # The first one, and the others with the same options
        _bw_class=$(awk -F '\t' 'NR == 1 { print $2 "\t" $3 }' "$_bw_d/queue")
        awk -F '\t' -v c="$_bw_class" '($2 "\t" $3) == c' "$_bw_d/queue" >"$_bw_d/running"
        awk -F '\t' -v c="$_bw_class" '($2 "\t" $3) != c' "$_bw_d/queue" >"$_bw_d/queue.new"
        mv -f "$_bw_d/queue.new" "$_bw_d/queue"
        backup_queue_unlock

        set -- --backup

        case "${_bw_class%%	*}" in
        auto) ;;
        all) set -- "$@" --volumes ;;
        none) set -- "$@" --no-volumes ;;
        preset) set -- "$@" --preset ;;
        *) set -- "$@" "--volumes=${_bw_class%%	*}" ;;
        esac

        if [ "${_bw_class#*	}" = 1 ]; then
            set -- "$@" "--only=$(awk -F '\t' '$4 != "" { printf "%s%s", s, $4; s = "," }' "$_bw_d/running")"
        fi

        _bw_keep=$(awk -F '\t' '$5 != "" { printf "%s%s", s, $5; s = "," }' "$_bw_d/running")

        if [ -n "$_bw_keep" ]; then
            set -- "$@" "--keep=$_bw_keep"
        fi

        # shellcheck disable=SC2046
        set -- "$@" $(cut -f 1 "$_bw_d/running")
        printf '\n==> Backup from the queue: %s\n' "$*"
        _bw_n=0

        # The control center being upgraded just now: its new version
        while [ ! -x "$top/tools/deploy.sh" ] && [ "$_bw_n" -lt 120 ]; do
            sleep 1
            _bw_n=$((_bw_n + 1))
        done

        "$top/tools/deploy.sh" "$@" || true
        rm -f "$_bw_d/running"
    done
}

# backup_queue_stop [all] - the backup going on stopped (its run and all
# it started); with all the queue is emptied too, else what waits stays
# for later
backup_queue_stop() {
    _bs_d=$(backup_queue_dir)
    _bs_run=$(backup_worker_run)
    backup_queue_lock

    if [ -n "$_bs_run" ]; then
        _bs_pid=""
        read -r _bs_pid <"$state_dir/runs/$_bs_run.pid" 2>/dev/null || true

        # Its own session (setsid): all of it at once
        if [ -n "$_bs_pid" ]; then
            kill -TERM "-$_bs_pid" 2>/dev/null || kill -TERM "$_bs_pid" 2>/dev/null || true
        fi

        echo "stopped" >"$state_dir/runs/$_bs_run.rc"
    fi

    rm -rf "$_bs_d/worker"
    rm -f "$_bs_d/running"

    if [ "${1:-}" = all ]; then
        rm -f "$_bs_d/queue"
    fi

    backup_queue_unlock
}

# backup_plan DIR STORE SKIP - what the backup of the host is to fetch,
# as the store knows it from the last look: DIR/plan, PART and the bytes
# it is thought to have a line each (the size of its last copy, else
# what the look said), and DIR/weight, all of them; jobs_progress weighs
# with them. SKIP: the system is not taken
# shellcheck disable=SC2317,SC2329
backup_plan() {
    _bpl_hd=${2%/state}
    : >"$1/plan"

    if [ -z "$3" ]; then
        _bpl_b=1048576

        for _bpl_f in "$_bpl_hd/latest"/system.*; do

            if [ -f "$_bpl_f" ]; then
                _bpl_b=$(file_bytes "$_bpl_f")
            fi
        done

        printf 'system\t%s\n' "$_bpl_b" >>"$1/plan"
    fi

    # A diskless one: its boot medium, and the volumes of its boot device
    if [ -f "$2/medium/look" ] && medium_wanted "$2"; then
        _bpl_b=$(du -sk "$_bpl_hd/latest/medium" 2>/dev/null | cut -f 1)
        printf 'medium\t%s\n' "$((${_bpl_b:-262144} * 1024))" >>"$1/plan"
    fi

    if [ -f "$2/volumes/list" ]; then

        while IFS='	' read -r _bpl_v _bpl_b _bpl_fs _bpl_how; do

            case "$_bpl_how" in
            partclone.*) ;;
            *) continue ;;
            esac

            if volume_wanted "$_bpl_v" "$(backup_state "$(volume_dir "$2" "$_bpl_v")" at)" "$2"; then
                # Its last image, else a quarter of the volume
                _bpl_i=$((_bpl_b / 4))

                for _bpl_f in "$_bpl_hd/latest/volumes/${_bpl_v%%/*}__${_bpl_v#*/}".*; do

                    if [ -f "$_bpl_f" ]; then
                        _bpl_i=$(file_bytes "$_bpl_f")
                    fi
                done

                printf 'volume:%s\t%s\n' "$_bpl_v" "$_bpl_i" >>"$1/plan"
            fi
        done <"$2/volumes/list"
    fi

    if [ -f "$2/extra/list" ]; then

        while IFS='	' read -r _bpl_p _bpl_kb; do

            case "$_bpl_kb" in
            '' | *[!0-9]*) continue ;;
            esac

            if extra_wanted "$_bpl_p" "$(backup_state "$(extra_dir "$2" "$_bpl_p")" checked)" "$2"; then
                printf 'path:%s\t%s\n' "$_bpl_p" "$((_bpl_kb * 1024 + 1))" >>"$1/plan"
            fi
        done <"$2/extra/list"
    fi

    awk -F '\t' '{ t += $2 } END { print (t > 0 ? t : "-") }' "$1/plan" >"$1/weight"
}

# backup_run NAME... - --backup: the hosts in parallel, then how it went;
# false when a host gave none
backup_run() {
    backup_limit=${job_timeout:-600}
    job_limit=$backup_limit
    ssh_extra=$ssh_batch

    if ! mkdir -p "$(backup_dir)" 2>/dev/null || ! chmod 700 "$(backup_dir)"; then
        fail "cannot keep backups in $(backup_dir)"
    fi

    rm -rf "$stage/backup"

    if [ "$backup_tools" = 1 ]; then
        gate_only_root "--backup-tools"
        jobs_run "$stage/backup" tools_host "$@"
        jobs_count "$stage/backup"
        job_limit=0
        ssh_extra=$ssh_interactive

        if grep -q 'failed\|timed out' "$stage/jobs-ends"; then
            return 1
        fi

        return 0
    fi

    if [ "$backup_look" = 1 ]; then
        jobs_run "$stage/backup" look_host "$@" >/dev/null
        job_limit=0
        ssh_extra=$ssh_interactive
        return 0
    fi

    echo "Backup of $# host(s) into $(backup_dir), $jobs at a time ..."
    # One stamp for every part and every host of this run
    backup_run_stamp=$(date -u +%Y%m%d-%H%M%S)
    backup_dirs >/dev/null
    jobs_run "$stage/backup" backup_host "$@"
    jobs_count "$stage/backup"
    job_limit=0
    ssh_extra=$ssh_interactive
    ! grep -q 'failed\|timed out' "$stage/jobs-ends"
}

# backup_list_show NAME... - --backups: the runs kept of them (of every
# host with one, without names), the newest first with its number, and
# what each did with the parts of the host
backup_list_show() {
    if [ $# = 0 ]; then
        backup_dirs | cut -f 1 >"$stage/bl.keys"

        while IFS= read -r _bl_k; do
            # Kept as before 0.9.65: made runs first
            backup_store "$_bl_k" >/dev/null

            if [ -n "$(backup_runs "$(backup_host_dir "$_bl_k")")" ]; then
                set -- "$@" "$_bl_k"
            fi
        done <"$stage/bl.keys"
    fi

    if [ $# = 0 ]; then
        echo "No backups in $(backup_dir) yet: $me --backup fetches them."
        return 0
    fi

    for _bl_n in "$@"; do
        _bl_s=$(backup_store "$_bl_n")
        _bl_hd=${_bl_s%/state}
        _bl_i=0
        printf '%s  (in %s, %s run(s) kept)\n' "$_bl_n" "$_bl_hd" "$(host_keep "$_bl_s")"

        for _bl_r in $(backup_runs "$_bl_hd"); do
            _bl_i=$((_bl_i + 1))
            printf '  %3d  %s  %s\n' "$_bl_i" "$(backup_when "$_bl_r")" "$_bl_r/"
            # What it did with each part: new ones, and where the others are from
            awk -F '\t' '
                /^#/ || $1 == "PART" { next }
                {
                    from = ($3 != "-" && $2 != "new") ? " (of " substr($3, 1, 4) "-" substr($3, 5, 2) "-" substr($3, 7, 2) " " substr($3, 10, 2) ":" substr($3, 12, 2) ")" : ""
                    printf "         %-44s %-10s %7s%s%s\n", $1, $2, $4, from, ($6 != "" ? "  " $6 : "")
                }' "$_bl_hd/$_bl_r/MANIFEST"
        done

        if [ "$_bl_i" = 0 ]; then
            echo "       none kept"
        fi

        _bl_m=$(backup_state "$_bl_s/medium" miss)

        if [ -n "$_bl_m" ]; then
            echo "       in no backup: $_bl_m"
        fi

        _bl_e=$(backup_state "$_bl_s" error)

        if [ -n "$_bl_e" ]; then
            echo "       the last try failed: $_bl_e"
        fi
    done
}

# backup_systems HOSTDIR - the system backups in the runs of a host, the
# newest run first: RUN/FILE a line each
# shellcheck disable=SC2317,SC2329
backup_systems() {
    for _bsy_r in $(backup_runs "$1"); do

        for _bsy_f in "$1/$_bsy_r"/system.*; do

            if [ -f "$_bsy_f" ]; then
                printf '%s/%s\n' "$_bsy_r" "${_bsy_f##*/}"
            fi
        done
    done
}

# backup_pick NAME WHICH - the system backup WHICH of NAME (RUN/FILE in
# its directory): of the newest run (empty), of the Nth newest, or of the
# run by its name; fails when there is none
backup_pick() {
    _bp_hd=$(backup_host_dir "$1")
    backup_store "$1" >/dev/null

    case "$2" in
    "") _bp_f=$(backup_systems "$_bp_hd" | head -n 1) ;;
    *[!0-9]*) _bp_f=$(backup_systems "$_bp_hd" | awk -F / -v w="${2%/}" '$1 == w || $0 == w { print; exit }') ;;
    *) _bp_f=$(backup_systems "$_bp_hd" | awk -v n="$2" 'NR == n + 0') ;;
    esac

    if [ -z "$_bp_f" ]; then

        if [ -z "$(backup_systems "$_bp_hd")" ]; then
            fail "no backup of $1 in $_bp_hd: $me --backup $1 fetches one"
        fi

        fail "no backup '$2' of $1: $me --backups $1 lists them"
    fi

    printf '%s' "$_bp_f"
}

# remote_restore_script - shell code for the host, run as root: the backup
# on its input into a directory of its own, nothing else touched. $KIND
# is tar (unpacked) or apkovl (kept as the file $NAME), $STAMP names the
# directory, $ROOT is a test root
remote_restore_script() {
    cat <<'SCRIPT'
r_dir=""

for r_base in "$ROOT/var/tmp" "$ROOT/tmp"; do
    r_try=$r_base/autoupgrade-restore/$STAMP

    if mkdir -p "$r_try" 2>/dev/null && chmod 700 "$r_base/autoupgrade-restore" "$r_try" 2>/dev/null; then
        r_dir=$r_try
        break
    fi
done

if [ -z "$r_dir" ]; then
    echo "#error no directory for it in /var/tmp or /tmp"
    exit 3
fi

if [ "$KIND" = tar ]; then

    if ! tar -C "$r_dir" -xzf -; then
        echo "#error tar could not unpack it in ${r_dir#"$ROOT"}"
        exit 3
    fi
elif ! cat >"$r_dir/$NAME"; then
    echo "#error could not write ${r_dir#"$ROOT"}/$NAME"
    exit 3
fi

echo "#dir ${r_dir#"$ROOT"}"
SCRIPT
}

# backup_restore NAME WHICH - --restore: that backup back on the host, in
# a directory of its own; what to do with it there is said
backup_restore() {
    _br_file=$(backup_pick "$1" "$2")
    _br_store=$(backup_host_dir "$1")
    _br_kind=tar

    case "$_br_file" in
    *.apkovl.*) _br_kind=apkovl ;;
    esac

    host_resolve "$1"
    printf '==> %s: %s (run of %s, %s)\n' "$h_name" "$_br_file" "$(backup_when "$_br_file")" "$(backup_size "$_br_store/$_br_file")"

    if ! host_connect 2>"$stage/restore.err"; then
        tunnel_report 2>>"$stage/restore.err" || true
        tunnel_close "$h_name"
        fail "--restore: $1 not reached: $(ssh_why "$(tr -d '\r' <"$stage/restore.err" | grep -v '^$' | tail -n 1)")"
    fi

    _br_script="ROOT='${DEPLOY_REMOTE_ROOT:-}'
KIND='$_br_kind'
NAME='${_br_file#*/}'
STAMP='${_br_file%%/*}'
$(remote_restore_script)"
    _br_cmd=$(remote_root_cmd "$_br_script")

    # shellcheck disable=SC2086
    $ssh_cmd $h_opts "$h_target" "$_br_cmd" <"$_br_store/$_br_file" >"$stage/restore.out" 2>"$stage/restore.err" && _br_rc=0 || _br_rc=$?
    tunnel_close "$h_name"
    _br_dir=$(sed -n 's/^#dir //p' "$stage/restore.out" | head -n 1)
    _br_err=$(sed -n 's/^#error //p' "$stage/restore.out" | head -n 1)

    if [ "$_br_rc" != 0 ] || [ -z "$_br_dir" ]; then
        fail "--restore: ${_br_err:-$(ssh_why "$(tr -d '\r' <"$stage/restore.err" | grep -v '^$' | tail -n 1)")}"
    fi

    if [ "$_br_kind" = tar ]; then
        cat <<TEXT
--> unpacked on $h_name in $_br_dir, nothing else there was touched.
    Its paths are under it:  $_br_dir/etc is /etc as it was
    What differs from now:   diff -r $_br_dir/etc /etc
    One file back:           cp -a $_br_dir/etc/FILE /etc/FILE
    The packages it had:     $_br_dir/run/autoupgrade-backup/packages
    Done with it:            rm -rf $_br_dir
TEXT
    else
        cat <<TEXT
--> on $h_name as $_br_dir/${_br_file#*/}, nothing else there was touched.
    What it holds:           tar -tzf $_br_dir/${_br_file#*/}
    One file out of it:      tar -C / -xzf $_br_dir/${_br_file#*/} etc/FILE
    Boot with all of it:     copy it over the apkovl on the boot media
                             (lbu's LBU_MEDIA, mounted rw), then reboot
    Done with it:            rm -rf $_br_dir
TEXT
    fi
}

# center_main - --center: the hosts as a tree with what is known of them;
# rows open and close, actions work on a host or every host under a row
center_main() {
    open_tty

    if ! [ -t 4 ] || ! [ -t 2 ] || [ "${TERM:-dumb}" = dumb ]; then
        fail "--center needs a terminal"
    fi

    ui_marks
    ui_glyphs
    ui_styles
    ui_saved=$(stty -g <&4)
    ui_finished=0
    ui_drew=0
    scr_valid=0
    scr_dirty=0
    trap 'ui_finish; deploy_cleanup' EXIT
    trap 'exit 1' TERM HUP
    # Ctrl-C while a backup goes on asks as q does
    trap 'center_int' INT
    mkdir -p "$stage/pending"
    center_runs_dir >/dev/null
    # Until the overview is there: what it does
    printf '%s' "autoupgrade: reading the hosts, their status and backups ..." >&2
    center_load
    printf '\r%*s\r' 64 '' >&2

    # The rows open last time; the first time the groups
    if [ -f "$(center_open_file)" ]; then
        c_open=$(tr '\n' ' ' <"$(center_open_file)")
    else
        c_open=$(awk -F '\t' '$1 == "group" { printf "%s ", $3 }' "$stage/c.tree")
    fi

    if [ "$c_count" = 0 ]; then
        fail "no hosts in $(hosts_file) or $(deploy_log_file)"
    fi

    c_tag=""
    c_open_all=""
    c_pos=1
    c_top=1
    c_msg=""
    c_marks=""
    c_boxes=0
    c_act=""
    c_act_hosts=""
    c_act_note=""
    c_act_note2=""
    c_gen=0
    c_rebooting=0
    c_rb_pid=""
    c_rb_last=0
    eol_fetch >/dev/null 2>&1 </dev/null &
    _cm_eol=$!
    ui_term_raw
    # Backups that wait with nothing to take them: asked what to do
    ui_measure
    center_bq_resume

    while :; do
        # A run that ended in the background since: said under the rows
        center_runs_note
        # Hosts that reboot now: asked every 10 s until they are back
        center_rebooting_tick

        # The release data came: the OS column with its colours (only that
        # is read again)
        if [ -n "$_cm_eol" ] && ! kill -0 "$_cm_eol" 2>/dev/null; then
            _cm_eol=""
            eol_table >"$stage/c.eol" 2>/dev/null || : >"$stage/c.eol"
            c_dirty=1
        fi

        ui_measure

        if [ "$c_dirty" = 1 ] || [ "$c_width" != "$TERM_COLS" ]; then
            center_view
        elif [ "$c_boxes" = 1 ]; then
            center_boxes
        fi

        _cm_page=$((TERM_ROWS - 6))

        if [ "$c_pos" -gt "$c_lines" ]; then
            c_pos=$c_lines
        fi

        if [ "$c_pos" -lt 1 ]; then
            c_pos=1
        fi

        if [ "$c_pos" -lt "$c_top" ]; then
            c_top=$c_pos
        elif [ "$c_pos" -ge $((c_top + _cm_page)) ]; then
            c_top=$((c_pos - _cm_page + 1))
        fi

        ui_rows_reset
        center_row 1 0 ""
        _cm_slot=2
        _cm_n=$c_top

        # The rows on the screen, each drawn once per view and kept
        while [ "$_cm_slot" -le $((_cm_page + 1)) ] && [ "$_cm_n" -le "$c_lines" ]; do

            if [ "$_cm_n" = "$c_pos" ]; then
                center_row "$_cm_slot" "$_cm_n" highlight
            else
                center_row "$_cm_slot" "$_cm_n" ""
            fi

            _cm_slot=$((_cm_slot + 1))
            _cm_n=$((_cm_n + 1))
        done

        # Under the rows: why the selected row is coloured, else the legend
        eval "_cm_why=\${CV_7_$c_pos-} _cm_k=\${CV_1_$c_pos-}"
        _cm_k=${_cm_k#group:}
        _cm_k=${_cm_k##*:}

        if [ -n "$_cm_why" ]; then
            ui_row_set $((TERM_ROWS - 4)) "${c_msg:-$_cm_k: $_cm_why}"
        else
            ui_row_set $((TERM_ROWS - 4)) "${c_msg:-$c_count host(s); cached, r asks again. UP since boot, PKGS since they changed, BACKUP since the last one was checked}"
        fi

        c_msg=""
        # shellcheck disable=SC2086
        set -- $c_marks
        # Which way the hosts are reached, always in sight
        if [ "$access" = gate ]; then
            _cm_way="through the gate as $(gate_user_default)"
        else
            _cm_way="as root"
        fi

        # Read here, no program started: this is done at every key
        _cm_ver=""

        if [ -f "$top/VERSION" ]; then
            read -r _cm_ver <"$top/VERSION" || true
        fi

        _cm_title="autoupgrade $_cm_ver hosts, $_cm_way"

        if [ -n "$c_tag" ]; then
            _cm_title="$_cm_title, only @$c_tag (F shows all)"
        fi

        if [ $# -gt 0 ]; then
            _cm_title="$_cm_title, $# marked"
        fi

        center_runs_count
        _cm_runs=$c_running
        # The backup of the queue and the other runs: how far they are,
        # always in sight; when the hosts of the backup change, their
        # BACKUP column too
        center_bq_status
        center_runs_status

        if [ -n "$c_rs" ]; then
            _cm_title="$_cm_title; $c_rs"
        fi

        if [ -n "$c_bq" ]; then
            _cm_title="$_cm_title; $c_bq"
        fi

        if [ "$c_bq_sig" != "${_cm_bq_sig:-}" ]; then
            _cm_bq_sig=$c_bq_sig
            c_dirty=1
        fi

        ui_flush "$_cm_title" "Enter menu, Space mark, x commands, r refresh, d deploy, u/b run, U/B release, S settings, ? help"
        _cm_wait=""

        if [ "$_cm_runs" -gt 0 ] || [ "$c_rsched" = 1 ]; then
            _cm_wait=100
        fi

        # A host reboots: its seconds count, and it is seen soon when back
        if [ "$c_rebooting" = 1 ]; then
            _cm_wait=20
        fi

        if [ -n "$_cm_eol" ]; then
            _cm_wait=10
        fi

        # A backup or a run goes on: the title every 2 s
        if { [ "$c_bq_alive" = 1 ] || [ "$c_rs_n" -gt 0 ]; } && [ "${_cm_wait:-100}" -gt 20 ]; then
            _cm_wait=20
        fi

        _cm_key=$(tui_wait=$_cm_wait tui_key)

        case "$_cm_key" in
        up | k) c_pos=$((c_pos - 1)) ;;
        down | j) c_pos=$((c_pos + 1)) ;;
        up10) c_pos=$((c_pos - 10)) ;;
        down10) c_pos=$((c_pos + 10)) ;;
        pgup) c_pos=$((c_pos - _cm_page)) ;;
        pgdn) c_pos=$((c_pos + _cm_page)) ;;
        home | g) c_pos=1 ;;
        end | G) c_pos=$c_lines ;;
        right | +) center_toggle open || true ;;
        left | h | -) center_toggle close || center_parent || true ;;
        enter)
            # A host: its menu (Right and Left open and close a dom0);
            # a group opens or closes
            case "$(center_field 2)" in
            host) center_menu ;;
            *) center_toggle flip || center_info ;;
            esac
            ;;
        ' ')
            # A host, or all of a group
            # shellcheck disable=SC2046
            case "$(center_field 2)" in
            host) center_mark "$(center_field 1)" ;;
            group) center_mark $(center_under "$(center_field 1)") ;;
            esac

            c_pos=$((c_pos + 1))
            ;;
        m)
            # The row and everything under it: a dom0 with its guests
            # shellcheck disable=SC2046
            set -- $(center_under "$(center_field 1)")

            if [ $# -gt 0 ]; then
                center_mark "$@"
            fi
            ;;
        c)
            c_marks=""
            c_boxes=1
            ;;
        x) center_menu ;;
        F) center_tag_pick ;;
        S) center_settings ;;
        A) center_gate ;;
        T) center_gate_test ;;
        Y) center_shell wait "$top/tools/deploy.sh" --bundle ;;
        C)
            # shellcheck disable=SC2046
            set -- $(center_hosts)

            if [ $# -gt 0 ] && ui_modal_confirm "Cancel the reboot" "Cancel the reboot autoupgrade waits to do on $# host(s)?" "$*"; then
                center_cancel "$@"
            fi
            ;;
        i) center_info ;;
        O)
            if [ "$(center_field 2)" = host ]; then
                center_reboot "$(center_field 1)"
            else
                c_msg="O reboots the host of the row: move to one that is in $(hosts_file)"
            fi
            ;;
        W)
            # The row's host or the marked ones do not run: these, else the
            # guests that a dom0 could not start again
            # shellcheck disable=SC2046
            _cm_off=$(center_off $(center_hosts))

            if [ -n "$_cm_off" ]; then
                # shellcheck disable=SC2086
                center_guest_start $_cm_off
            else
                center_start_waiting
            fi
            ;;
        I)
            # A guest not in the hosts file: ignored, or shown again
            if [ "$(center_field 2)" = guest ]; then

                if [ "$(center_field 5)" = ignored ]; then
                    guest_ignore no "$(center_field 1)" >/dev/null
                    c_msg="${S_OK}$(center_field 1 | sed 's/^guest://'): shown again$S_OFF"
                else
                    guest_ignore yes "$(center_field 1)" >/dev/null
                    c_msg="$(center_field 1 | sed 's/^guest://'): ignored; H shows the ignored ones (I on it there takes it back)"
                fi

                center_load
            else
                c_msg="I ignores a guest (Xen, Proxmox) that is not in $(hosts_file), or shows it again"
            fi
            ;;
        H)
            tree_ignored=$((1 - tree_ignored))
            center_load

            if [ "$tree_ignored" = 1 ]; then
                c_msg="the ignored guests are shown, marked as such: I on one takes it back, H hides them"
            else
                c_msg="the ignored guests are hidden; H shows them"
            fi
            ;;
        z) center_snapshot ;;
        w) center_wg_watch ;;
        '*')
            c_open=$(awk -F '\t' '$6 > 0 { printf "%s ", $3 }' "$stage/c.shown")
            c_dirty=1
            center_save
            ;;
        r | d | u | b | t | p | U | B)
            c_act=$_cm_key
            center_act
            ;;
        R)
            # shellcheck disable=SC2046
            center_refresh $(center_every)
            ;;
        P)
            # shellcheck disable=SC2046
            center_backup preset $(center_every)
            ;;
        l)
            # Live while autoupgrade runs there
            if [ "$(center_field 2)" = host ] && center_running "$(center_field 1)"; then
                center_follow "$(center_field 1)"
            elif [ "$(center_field 2)" = host ]; then
                center_log "$(center_field 1)"
            fi
            ;;
        f)
            if [ "$(center_field 2)" = host ]; then
                center_follow "$(center_field 1)"
            fi
            ;;
        s)
            if [ "$(center_field 2)" = host ] && ! center_theirs "a shell on the host"; then
                center_shell nowait center_ssh "$(center_field 1)"
            fi
            ;;
        e)
            if [ "$(center_field 2)" = host ] && ! center_theirs "the configuration of a host"; then
                center_shell wait "$top/tools/deploy.sh" --configure "$(center_field 1)"
            fi
            ;;
        '?')
            ui_modal "Keys" "Up/Down, PgUp/PgDn, Home/End  move; Shift+Up/Down ten at once" \
                "Right or +, Left or -  open or close a row" \
                "Enter        on a group: open or close it" \
                "i            details: times, reboot, guests" \
                "*            open every row" \
                "Space        tick the host's box (on a group: all of it)" \
                "m            tick the row and all under it (a dom0 and its guests)" \
                "c            no host marked any more" \
                "F            show only the hosts with a tag (tags=kvm on" \
                "             their lines); R, D and P are then for them" \
                "x            a command for the marked hosts, as a menu" \
                "Enter        on a host: every command for it, as a menu" \
                "" \
                "These act on the marked hosts, or else on the host" \
                "of the row alone (a dom0 without its guests), on a" \
                "group row on all of the group:" \
                "r            ask again          R  every host" \
                "d            deploy             D  every older host" \
                "u            deploy and run autoupgrade now" \
                "b            the same, rebooting when needed" \
                "t            a test notification" \
                "v            the run going on (or the last): its hosts, a" \
                "             line each with the step they are at; Esc goes" \
                "             back, the run goes on" \
                "p            fetch a backup, asks what to take" \
                "P            from every host, the preset of each" \
                "C            cancel the reboot autoupgrade waits to do" \
                "O            reboot the row's host now; what goes down" \
                "             with it (a dom0's guests, the guests on a" \
                "             driver domain's disks) is named first" \
                "W            start the guests a dom0 could not start" \
                "             again after a driver domain's reboot" \
                "I            on a guest not in the hosts file: ignore it, so" \
                "             it is not shown any more; on an ignored one: show it" \
                "H            show the ignored guests too, or hide them again" \
                "z            the snapshot before a release upgrade on or" \
                "             off (the SNAP column; i says who takes it)" \
                "w            the WireGuard watchdog on or off: it brings" \
                "             a stuck tunnel back (notes and i show it)" \
                "U            release upgrade: one release further, then a run" \
                "B            the same, rebooting when needed" \
                "Y            sign this version and make it one text" \
                "             (file, clipboard) for Build on the web page" \
                "T            test the gate: this machine's key as the" \
                "             restricted user, then the gate's root half" \
                "A            deploy and set up the gate: the restricted" \
                "             way in for a control center without root;" \
                "             the question of d, u, b, U and B has it as" \
                "             a box to tick (g), ticked where it is missing" \
                "A run with a dom0 and its guests: the guests first," \
                "the dom0 only when they are done and back." \
                "" \
                "l log (live while it runs), f live log, s ssh," \
                "e configure, n rename (the host)," \
                "a add a guest (Xen, Proxmox) to the hosts file," \
                "S settings: hosts file, common settings, hosts at" \
                "a time, time limits; q quit" "" \
                "Groups: group=NAME in $(hosts_file), group=A/B for" \
                "the group B inside A; a host goes" \
                "under its dom0 by itself, or with on=NAME (on=- not)"
            ;;
        n)
            if [ "$(center_field 2)" = host ] && ! center_theirs "renaming a host"; then
                center_rename
            fi
            ;;
        a)
            if [ "$(center_field 2)" = guest ]; then
                center_add
            else
                c_msg="a adds a guest (Xen, Proxmox) that is not in $(hosts_file) yet"
            fi
            ;;
        D)
            # Every host with an older version, as --outdated takes them;
            # with a tag shown, of the hosts that have it
            _cm_all=" $(center_every | tr '\n' ' ') "
            # shellcheck disable=SC2046
            set -- $(awk -F '\t' -v b="$c_build" -v l="$_cm_all" "$awk_newer"'index(l, " " $1 " ") && $3 == "ok" && $4 != b && !newer($4, b) { print $1 }' "$stage/c.rows")

            if [ $# = 0 ]; then
                c_msg="Every host the cache knows has $c_build; R asks them again"
            else
                _cm_new=$(awk -F '\t' -v b="$c_build" -v l="$_cm_all" 'index(l, " " $1 " ") && $3 == "ok" && $4 == b { printf "%s%s", s, $1; s = " " }' "$stage/c.rows")
                _cm_off=$(awk -F '\t' -v l="$_cm_all" 'index(l, " " $1 " ") && $3 != "ok" { printf "%s%s", s, $1; s = " " }' "$stage/c.rows")

                # The same question as d asks, with the gate to tick
                c_act=d
                c_act_hosts=$*
                c_act_note=${_cm_new:+"Already there, left out: $_cm_new"}
                c_act_note2=${_cm_off:+"Not reached last time, left out: $_cm_off"}
                center_act
                c_act=""
                c_act_hosts=""
                c_act_note=""
                c_act_note2=""
            fi
            ;;
        v)
            # The run going on (which one, when there are more), else the
            # latest one
            _cm_v=$(center_run_pick)

            if [ -z "$_cm_v" ] && [ -n "$(center_runs_active)" ]; then
                continue
            fi

            if [ -z "$_cm_v" ]; then
                # shellcheck disable=SC2012
                _cm_v=$(ls -1t "$(center_runs_dir)"/*.log 2>/dev/null | head -n 1)
                _cm_v=${_cm_v##*/}
                _cm_v=${_cm_v%.log}
            fi

            if [ -n "$_cm_v" ] && [ "$_cm_v" = "$(backup_worker_run)" ]; then
                # The backup of the queue: how far it is
                center_backup_watch "$_cm_v"
            elif [ -n "$_cm_v" ]; then
                center_view_run "$_cm_v"
            else
                c_msg="no run started here yet"
            fi
            ;;
        tick)
            # The rows every 10 s while a backup goes on; the title at
            # every tick
            _cm_ticks=$((${_cm_ticks:-0} + 1))

            if { [ "$c_bq_alive" != 1 ] && [ "$c_rs_n" = 0 ]; } || [ $((_cm_ticks % 5)) = 0 ]; then
                c_dirty=1
            fi
            ;;
        eof) break ;;
        q | Q | esc)
            # A backup that goes on: quit, abort it, or empty the queue too
            if center_quit_ask; then
                break
            fi
            ;;
        esac
    done

    center_save
    center_runs_count
    _cm_runs=$c_running

    if [ "$_cm_runs" -gt 0 ]; then
        ui_finish
        printf '%s run(s) go on in the background; %s shows them again (v), the output is in %s\n' \
            "$_cm_runs" "$me" "$(center_runs_dir)" >&2
    fi
}

# exclude_hosts NAME... - the names without those of --exclude
exclude_hosts() {
    for _eh_x in $excludes; do

        case " $* " in
        *" $_eh_x "*) ;;
        *) echo "deploy.sh: --exclude: $_eh_x is not one of the hosts" >&2 ;;
        esac
    done

    for _eh_n in "$@"; do

        case " $excludes " in
        *" $_eh_n "*) ;;
        *) printf '%s\n' "$_eh_n" ;;
        esac
    done
}

# --bg ARGS...: this program with ARGS started in the background, as a
# run of the overview (v there shows it, --export lists it); prints its ID
if [ "${1:-}" = --bg ]; then
    shift
    [ $# -gt 0 ] || fail "--bg needs what to run in the background (--bg --run HOST)"

    # A backup waits for its turn in the queue, one run takes them all
    case " $* " in
    *" --backup "*) exec "$top/tools/deploy.sh" --queue "$@" ;;
    esac

    bg_start "$top/tools/deploy.sh" "$@"
    echo "$_cbg_id"
    exit 0
fi

argc=$#
center=0
export_mode=0
# --ignore / --unignore KEY: guests left out of the overview, or shown again
ignore_how=""
ignore_keys=""

while [ $# -gt 0 ]; do

    case "$1" in
    -v | --verbose) verbose=1 ;;
    --center) center=1 ;;
    --list)
        deploy_list
        exit 0
        ;;
    --no-schedule) install_args="$install_args $1" ;;
    --schedule-time)
        need_arg $# "$1"

        if ! _st=$(clock_time "$2"); then
            fail "--schedule-time needs HH:MM (00:00-23:59)"
        fi

        install_args="$install_args --schedule-time $_st"

        shift
        ;;
    --uninstall)
        install_args="$install_args $1"
        uninstall=1
        ;;
    --check) run_check=2 ;;
    --no-check) run_check=0 ;;
    --no-deps) install_deps=0 ;;
    --no-xen-net) xen_net=0 ;;
    --run) run_now=1 ;;
    --test-notify) test_notify=1 ;;
    --run=*)
        run_now=1
        run_list=$(printf '%s' "${1#--run=}" | tr ',' ' ')
        ;;
    --reboot-wait)
        need_arg $# "$1"

        case "$2" in
        '' | *[!0-9]* | 0) fail "$1 needs a number of minutes" ;;
        esac

        reboot_wait=$2
        shift
        ;;
    --no-lbu-commit) lbu_commit=0 ;;
    --configure) interactive=1 ;;
    --no-defaults) no_defaults=1 ;;
    --rename) rename=1 ;;
    --tidy-hosts) tidy_hosts=1 ;;
    --cancel-reboot) cancel_reboot=1 ;;
    --reboot-now) reboot_soon=1 ;;
    --reboots-check) reboots_check=1 ;;
    --watch) watch_host=1 ;;
    --wg-peers) wg_peers=1 ;;
    --queue) backup_queue=1 ;;
    --backup-queue-run) queue_run=1 ;;
    --backup-queue-stop) queue_stop=one ;;
    --backup-queue-stop=all) queue_stop=all ;;
    --gate) gate_setup=1 ;;
    --gate-setup) gate_guide=1 ;;
    --export) export_mode=1 ;;
    --ignore | --unignore)
        need_arg $# "$1"
        ignore_how=yes

        if [ "$1" = --unignore ]; then
            ignore_how=no
        fi

        ignore_keys="$ignore_keys $2"
        shift
        ;;
    --gate-test)
        gate_test=1
        access_opt=gate
        ;;
    --gate-keys) gate_keys_list=1 ;;
    --centers | --center-clients) centers_mode=${1#--} ;;
    --center-ask)
        [ $# -ge 3 ] || fail "--center-ask needs a center and what to ask it (hosts-get, hosts-put SUM, host-put NAME, conf-list, conf-set KEY=VALUE, activate, publish, backups NAME)"
        centers_mode="center-ask"
        centers_arg=$2
        shift 2
        centers_words=$*
        break
        ;;
    --center-publish)
        [ $# -ge 2 ] || fail "--center-publish needs a center of centers.conf, or all"
        centers_mode="center-publish"
        centers_arg=$2
        shift
        ;;
    --center-add | --center-remove | --center-client-add | --center-client-remove | --center-serve)
        [ $# -ge 2 ] || fail "$1 needs what it is about (see --help)"
        centers_mode=${1#--}
        centers_arg=$2
        shift
        ;;
    --gate-key-add)
        [ $# -ge 2 ] || fail "--gate-key-add needs a public key (ssh-ed25519 AAAA... name)"
        gate_key_add=$2
        shift
        ;;
    --gate-key-remove)
        [ $# -ge 2 ] || fail "--gate-key-remove needs the name of a key (--gate-keys lists them)"
        gate_key_remove=$2
        shift
        ;;
    --access)
        [ $# -ge 2 ] || fail "--access needs root or gate"
        access_opt=$2
        shift
        ;;
    --sign) sign_only=1 ;;
    --bundle)
        sign_only=1
        bundle=1
        ;;
    --build-take)
        [ $# -ge 2 ] || fail "--build-take needs the file of a build (--bundle writes it), or - for its text on standard input"
        build_from=$2
        shift
        ;;
    --build-show) build_show=1 ;;
    --build-list) build_show=2 ;;
    --build-use | --build-drop)
        [ $# -ge 2 ] || fail "$1 needs the name of a build (--build-list has them)"
        build_show=$1
        build_from_name=$2
        shift
        ;;
    --publish)
        [ $# -ge 2 ] || fail "--publish needs the control center ([user@]host or a directory)"
        publish_to=$2
        shift
        ;;
    --activate)
        [ $# -ge 2 ] || fail "--activate needs the text a deploy with --gate printed"
        activate_text=$2
        shift
        ;;
    --host-keys) host_keys_list=1 ;;
    --host-key-check) host_keys_check=1 ;;
    --jump-setup) jump_mode=setup ;;
    --hosts-get) hosts_mode="get" ;;
    --conf-list) conf_mode="list" ;;
    --conf-set)
        [ $# -ge 2 ] || fail "--conf-set needs KEY=VALUE"

        case "$2" in
        [A-Z]*=*) ;;
        *) fail "--conf-set needs KEY=VALUE, not '$2'" ;;
        esac

        case "$2" in
        *[!A-Za-z0-9_=]*) fail "--conf-set: '$2' has a character no setting here takes" ;;
        esac

        conf_mode="set"
        conf_sets="$conf_sets $2"
        shift
        ;;
    --hosts-put)
        [ $# -ge 2 ] || fail "--hosts-put needs the checksum --hosts-get gave (or - for any); the new hosts file comes on standard input"
        hosts_mode=put
        hosts_arg=$2
        shift
        ;;
    --host-put)
        [ $# -ge 2 ] || fail "--host-put needs the name of a host; its new line, without the name, comes on standard input"
        hosts_mode=line
        hosts_arg=$2
        shift
        ;;
    --jump-remove) jump_mode=remove ;;
    --host-key-scan)
        [ $# -ge 2 ] || fail "--host-key-scan needs the name of a host"
        host_key_scan=$2
        shift
        ;;
    --host-key-trust)
        [ $# -ge 2 ] || fail "--host-key-trust needs the name of a host and the fingerprint of its key (SHA256:...), or - for such pairs on standard input"
        host_key_trust=$2

        if [ "$2" != - ]; then
            [ $# -ge 3 ] || fail "--host-key-trust needs the name of a host and the fingerprint of its key (SHA256:...)"
            host_key_fp=$3
            shift
        fi

        shift
        ;;
    --reboot) reboot_now=1 ;;
    --reboot=force)
        reboot_now=1
        reboot_force=1
        ;;
    --start-waiting) start_waiting=1 ;;
    --guest-start) guest_start=1 ;;
    --backup) backup_mode=1 ;;
    --backup-due) backup_due=1 ;;
    --at)
        need_arg $# "$1"
        backup_at=$2
        shift
        ;;
    --at=*) backup_at=${1#--at=} ;;
    --volumes) backup_volumes=all ;;
    --preset) backup_volumes=preset ;;
    --backup-tools)
        backup_mode=1
        backup_tools=1
        ;;
    --backup-look)
        backup_mode=1
        backup_look=1
        ;;
    --only=*)
        backup_only=${1#--only=}

        case "$backup_only" in
        *[!A-Za-z0-9._+/:,@-]*) fail "--only= takes medium, VG/LV, a path of BACKUP_EXTRA, -system (the system left out), each also as HOST:..., separated by commas" ;;
        '') backup_only=- ;;
        esac
        ;;
    --keep=*)
        backup_keep_for=${1#--keep=}

        case "$backup_keep_for" in
        '' | *[!A-Za-z0-9._@:,-]*) fail "--keep= takes HOST:N, separated by commas: the runs kept of each" ;;
        esac
        ;;
    --no-volumes) backup_volumes=none ;;
    --volumes=*)
        backup_volumes=${1#--volumes=}

        case "$backup_volumes" in
        '' | *[!A-Za-z0-9._+/:,@-]*) fail "--volumes= takes VG/LV or HOST:VG/LV, separated by commas" ;;
        esac
        ;;
    --backups) backup_list=1 ;;
    --restore) restore=1 ;;
    --restore=*)
        restore=1
        restore_which=${1#--restore=}
        ;;
    -p | --port)
        need_arg $# "$1"
        port=$2
        shift
        ;;
    --via)
        need_arg $# "$1"
        via=$2
        shift
        ;;
    --all) all_hosts=1 ;;
    --route)
        need_arg $# "$1"
        route_mode=$2
        shift
        ;;
    --status) status_mode=1 ;;
    --log) log_mode=1 ;;
    --log=*)
        log_mode=1
        log_which=${1#--log=}

        # It goes into the command on the host
        case "$log_which" in
        *[!A-Za-z0-9._/-]*) fail "--log takes N, list, a log's name or a full path (letters, digits and . _ / -)" ;;
        esac
        ;;
    --refresh) refresh=1 ;;
    --outdated) outdated=1 ;;
    --exclude)
        need_arg $# "$1"
        excludes="$excludes $(printf '%s' "$2" | tr ',' ' ')"
        shift
        ;;
    -j | --jobs)
        need_arg $# "$1"

        case "$2" in
        '' | *[!0-9]* | 0) fail "$1 needs a number of hosts at a time (1 or more)" ;;
        esac

        jobs=$2
        shift
        ;;
    --timeout)
        need_arg $# "$1"

        case "$2" in
        '' | *[!0-9]* | 0) fail "$1 needs a number of seconds" ;;
        esac

        job_timeout=$2
        shift
        ;;
    --config-from)
        need_arg $# "$1"
        config_local=1
        config_from=$2
        configure=1
        shift
        ;;
    --config)
        need_arg $# "$1"
        config_local=1
        [ -f "$2" ] || fail "config file $2 not found"
        cp "$2" "$stage/deploy/autoupgrade.conf"
        configure=1
        shift
        ;;
    --secrets)
        need_arg $# "$1"
        config_local=1
        [ -f "$2" ] || fail "secrets file $2 not found"
        cp "$2" "$stage/deploy/secrets"
        configure=1
        shift
        ;;
    --set)
        need_arg $# "$1"
        stage_pair settings "$2"
        set_words="$set_words --set $2"
        shift
        ;;
    --secret)
        need_arg $# "$1"
        config_local=1
        stage_pair secret "$2"
        shift
        ;;
    --ask-secret)
        need_arg $# "$1"
        config_local=1
        ask_secret "$2"
        shift
        ;;
    -h | --help) usage 0 ;;
    -*) fail "unknown option $1 (see --help)" ;;
    *) hosts="$hosts $1" ;;
    esac

    shift
done

# @GROUP and @TAG: the hosts they stand for
# shellcheck disable=SC2086
hosts=$(at_names $hosts) || exit 1
# shellcheck disable=SC2086
excludes=$(at_names $excludes) || exit 1

case "$route_mode" in
auto | primary | alt | alt[1-9] | alt[1-9][0-9]) ;;
*) fail "--route takes auto, primary, alt, or alt2, alt3... for a further route of the host" ;;
esac

access=$(access_mode)
access_own=$access

# What --center starts reaches the hosts the same way
if [ -n "$access_opt" ]; then
    DEPLOY_ACCESS=$access_opt
    export DEPLOY_ACCESS
fi

# gate_only_root WHAT - WHAT needs a control center with root on the
# hosts: not through the gate, or not through it yet
gate_only_root() {
    if [ "$access" = gate ]; then
        fail "$1 is not possible through the gate (ACCESS=gate in $deploy_conf, or --access gate): a control center with root on the hosts does it"
    fi
}

# Other control centers: the ones this one reaches, the ones that may ask
# this one, and what the key of such a one runs here
case "$centers_mode" in
centers)
    centers_show
    exit 0
    ;;
center-add)
    center_add_line "$centers_arg"
    exit 0
    ;;
center-remove)
    center_remove "$centers_arg"
    exit 0
    ;;
center-clients)
    center_clients_show
    exit 0
    ;;
center-client-add)
    center_client_add "$centers_arg"
    exit 0
    ;;
center-client-remove)
    center_client_remove "$centers_arg"
    exit 0
    ;;
center-serve)
    center_serve "$centers_arg"
    # shellcheck disable=SC2317
    exit 0
    ;;
center-ask)
    case "$centers_words" in
    *[!A-Za-z0-9._:=,@/+\ -]*) fail "--center-ask: a character no request has" ;;
    esac

    # shellcheck disable=SC2086
    center_ask "$centers_arg" $centers_words && _ca_rc=0 || _ca_rc=$?
    exit "$_ca_rc"
    ;;
center-publish)
    center_publish "$centers_arg" && _ca_rc=0 || _ca_rc=1
    exit "$_ca_rc"
    ;;
esac

# --build-take, --build-show: the signed build of a control center
if [ -n "$build_from" ]; then
    build_take "$build_from"
    exit 0
fi

case "$build_show" in
2)
    build_list
    exit 0
    ;;
--build-use)
    build_use "$build_from_name"
    exit 0
    ;;
--build-drop)
    build_drop "$build_from_name"
    exit 0
    ;;
esac

if [ "$build_show" = 1 ]; then
    if (build_current) >/dev/null 2>&1; then
        build_current
        printf 'build\t%s\t%s\n' "${signed_build##*/}" "$(build_stamp "$signed_build" | tr ' ' '\t')"
    else
        printf 'build\t-\t-\t-\t0\n'
    fi

    exit 0
fi

# --sign, --publish DEST: the build of this checkout, signed
if [ "$sign_only" = 1 ] || [ -n "$publish_to" ]; then
    build_sign

    if [ "$bundle" = 1 ]; then
        build_bundle
    fi

    if [ -n "$publish_to" ]; then
        _pb_dir=${signed_build%/*}
        _pb_name=${signed_build##*/}

        if [ -d "$publish_to" ]; then
            cp "$signed_build" "$signed_build.sig" "$_pb_dir/current" "$publish_to/"
            echo "published to $publish_to"
        else
            # The public key builds are signed with, type and key only:
            # the control center checks the builds it is given against it
            _pb_sp=$(sign_pubkey | awk 'NR == 1 { print $1, $2 }')

            case "$_pb_sp" in
            *[!A-Za-z0-9+/=@.\ -]* | "" | *" ") _pb_sp="" ;;
            esac

            # The control center keeps it in its builds directory, takes the
            # signing key when it has none, and says which key and
            # addresses its hosts shall let in
            # shellcheck disable=SC2016,SC2086
            if ! (cd "$_pb_dir" && tar -cf - "$_pb_name" "$_pb_name.sig" current) |
                $ssh_cmd $ssh_extra "$publish_to" 'd=${XDG_DATA_HOME:-$HOME/.local/share}/autoupgrade/builds
                    c=${XDG_CONFIG_HOME:-$HOME/.config}/autoupgrade
                    s="'"$_pb_sp"'"
                    mkdir -p "$d" && tar -xf - -C "$d" || exit 1
                    echo "#published $d"
                    if [ -n "$s" ] && ! grep -Eq "^[[:space:]]*SIGN_(PUB)?KEY=" "$c/deploy.conf" 2>/dev/null; then
                        mkdir -p "$c" && printf "SIGN_PUBKEY=\"%s\"\n" "$s" >>"$c/deploy.conf" && echo "#signpub $c/deploy.conf"
                    fi
                    if [ -f "$c/gate_key.pub" ]; then echo "#pubkey $(head -n 1 "$c/gate_key.pub")"; fi' >"$stage/publish.out"; then
                fail "--publish: $publish_to did not take the build"
            fi

            echo "published to $publish_to: $(sed -n 's/^#published //p' "$stage/publish.out")"

            if grep -q '^#signpub ' "$stage/publish.out"; then
                echo "it checks the builds it is given against the signing key now: SIGN_PUBKEY set in $(sed -n 's/^#signpub //p' "$stage/publish.out")"
            fi

            _pb_key=$(sed -n 's/^#pubkey //p' "$stage/publish.out" | head -n 1)

            # Its key joins the keys of the gate, next to this machine's
            if [ -z "$_pb_key" ]; then
                echo "it has no key for the gate yet: ssh-keygen -t ed25519 -N '' -f ~/.config/autoupgrade/gate_key there makes it"
            else
                gate_keys_take "$_pb_key" "$publish_to"
            fi
        fi
    fi

    exit 0
fi

# --host-keys, --host-key-scan, --host-key-trust: the keys hosts are
# known by here
if [ "$host_keys_list" = 1 ]; then
    if [ -z "$hosts" ]; then
        hosts=$(all_targets | tr '\n' ' ')
    fi

    # shellcheck disable=SC2046,SC2086
    set -- $(exclude_hosts $hosts)
    [ $# -gt 0 ] || fail "no hosts in $(hosts_file)"
    host_keys_export "$@"
    exit 0
fi

# --conf-list, --conf-set: the settings of this program, for the web page
case "$conf_mode" in
list)
    conf_list
    exit 0
    ;;
set)
    # shellcheck disable=SC2086
    conf_set $conf_sets
    exit 0
    ;;
esac

# --hosts-get, --hosts-put, --host-put: the hosts file, for the web page
case "$hosts_mode" in
get)
    printf 'hosts\t%s\t%s\n' "$(hosts_sum)" "$(hosts_file)"

    if [ -f "$(hosts_file)" ]; then
        cat "$(hosts_file)"
    fi

    exit 0
    ;;
put)
    hosts_put "$hosts_arg"
    exit 0
    ;;
line)
    host_put "$hosts_arg"
    exit 0
    ;;
esac

if [ -n "$jump_mode" ]; then
    # shellcheck disable=SC2086
    jump_setup "$jump_mode" $hosts
    exit
fi

if [ "$host_keys_check" = 1 ]; then
    if [ -z "$hosts" ]; then
        hosts=$(all_targets | tr '\n' ' ')
    fi

    # shellcheck disable=SC2046,SC2086
    set -- $(exclude_hosts $hosts)
    [ $# -gt 0 ] || fail "no hosts in $(hosts_file)"
    host_keys_check "$@"
    exit 0
fi

if [ -n "$host_key_scan" ]; then
    host_key_scan_show "$host_key_scan"
    exit 0
fi

if [ "$host_key_trust" = - ]; then
    trust_host_keys && _tk_rc=0 || _tk_rc=$?
    keys_refresh
    exit "$_tk_rc"
fi

if [ -n "$host_key_trust" ]; then
    trust_host_key "$host_key_trust" "$host_key_fp"
    keys_refresh
    exit 0
fi

# --activate TEXT: a host that was set up with --gate, added here
if [ -n "$activate_text" ]; then
    if [ "$activate_text" = - ]; then
        activate_text=$(cat)
    fi

    # One text or several (the end of a deploy with --gate, pasted
    # whole): each starts with au-host (a host) or au-key (a host key
    # alone) and ends with its sum, what is around them is left out
    printf '%s\n' "$activate_text" | tr -s ' \t\r\n' ' ' |
        awk '{ gsub(/au-(host|key) v=1 /, "\n&"); print }' |
        sed -n 's/^\(au-[a-z]* v=1 .* sum=[0-9][0-9]*\).*/\1/p' >"$stage/activate.texts"
    _at_bad=0

    while IFS= read -r _at_l; do
        case "$_at_l" in
        "au-key "*) (key_take "$_at_l") || _at_bad=$((_at_bad + 1)) ;;
        *) (activate "$_at_l") || _at_bad=$((_at_bad + 1)) ;;
        esac
    done <"$stage/activate.texts"

    if [ ! -s "$stage/activate.texts" ]; then
        fail "--activate: no text of a host or of a host key there (they start with au-host v=1 or au-key v=1)"
    fi

    keys_refresh "$stage/activate.added"
    [ "$_at_bad" = 0 ] || exit 1
    exit 0
fi

# gate_setup_env - what a deploy with --gate needs to set the gate up:
# gate_env, for the host part, and gate_note, the keys that get in (a
# line each: whose, from where). What deploy.conf lacks for it is said
gate_env=""
gate_note=""

gate_setup_env() {
    gate_only_root "--gate"
    _gs_pub=$(deploy_conf_str GATE_PUBKEY)

    if [ -z "$_gs_pub" ] && [ -f "$(gate_key).pub" ]; then
        _gs_pub=$(head -n 1 "$(gate_key).pub")
    fi

    _gs_from=$(deploy_conf_str GATE_FROM)
    _gs_sk=$(deploy_conf_str SIGN_KEY)

    if [ -z "$(deploy_conf_str SIGN_PUBKEY)" ] && [ -n "$_gs_sk" ] && [ ! -f "$_gs_sk.pub" ]; then
        fail "--gate: SIGN_KEY names $_gs_sk, and no $_gs_sk.pub is there: its public half, which the hosts get ($me --gate-setup goes through it; ssh-keygen -y -f KEY >KEY.pub makes it of a key)"
    fi

    _gs_sign=$(sign_pubkey)

    _gs_more=$(gate_clients_more)

    [ -n "$_gs_pub$_gs_more" ] || fail "--gate: GATE_PUBKEY is not set in $deploy_conf: the public ssh key of the control center that shall reach the hosts (more of them: a line each in $(gate_clients_file)). $me --gate-setup goes through it and makes the keys that are wanted"

    [ -n "$_gs_sign" ] || fail "--gate: SIGN_KEY is not set in $deploy_conf: the ssh key builds are signed with (its .pub is given to the hosts). $me --gate-setup makes one when wanted"
    _gs_keys=$(
        {
            if [ -n "$_gs_pub" ]; then
                printf '%s %s\n' "${_gs_from:--}" "$_gs_pub"
            fi

            printf '%s\n' "$_gs_more"
        } | sed '/^$/d' | awk '
            # A line: the addresses (- or none: any), the type of the
            # key, the key
            $1 ~ /^(ssh|ecdsa|sk)-/ { $0 = "- " $0 }
            NF < 3 || /;/ || $1 ~ /[^A-Za-z0-9.:,*?\/-]/ || $2 !~ /^(ssh|ecdsa|sk)-/ ||
                $3 !~ /^[A-Za-z0-9+\/]+=*$/ || length($3) < 60 { bad = bad " " NR }
            !seen[$3]++ { out = out (out == "" ? "" : ";") $0 }
            END {
                if (bad != "") {
                    print "bad" bad
                    exit
                }

                print out
            }'
    )

    case "$_gs_keys" in
    bad*) fail "--gate: a client is 'KEYTYPE KEY [NAME]' (ssh-ed25519 AAAA... me@laptop), with the addresses it may come from before it when it shall be let in from those only; not so: client${_gs_keys#bad} of GATE_PUBKEY and then $(gate_clients_file)" ;;
    esac

    case "$_gs_keys$_gs_sign" in
    *"'"*) fail "--gate: a quote in a key, its addresses or the signing key" ;;
    esac

    gate_env=" HD_GATE=1 HD_GATE_KEYS='$_gs_keys' HD_GATE_SIGNER='$_gs_sign'"

    # A stand-in for doas or sudo, in tests
    if [ -n "${HD_GATE_HOW:-}" ]; then
        gate_env="$gate_env HD_GATE_HOW='$HD_GATE_HOW'"
    fi

    gate_note=$(printf '%s\n' "$_gs_keys" | tr ';' '\n' | awk '{ print (NF > 3 ? $4 : $2) ($1 == "-" ? "" : " from " $1 " only") }')
}

# cc_ask DEST - the control center DEST ([user@]host), asked over ssh for
# its key for the gate: in cc_key, empty when it has none. False when it
# is not reached
cc_ask() {
    cc_key=""

    # shellcheck disable=SC2016,SC2086
    if ! $ssh_cmd $ssh_extra "$1" 'c=${XDG_CONFIG_HOME:-$HOME/.config}/autoupgrade
        if [ -f "$c/gate_key.pub" ]; then echo "#pubkey $(head -n 1 "$c/gate_key.pub")"; fi' </dev/null >"$stage/cc.out"; then
        return 1
    fi

    cc_key=$(sed -n 's/^#pubkey //p' "$stage/cc.out" | head -n 1)
}

# cc_keygen DEST - a key for the gate made on the control center DEST,
# without a passphrase (it is used unattended there); its public half in
# cc_key
cc_keygen() {
    # shellcheck disable=SC2016,SC2086
    cc_key=$($ssh_cmd $ssh_extra "$1" 'c=${XDG_CONFIG_HOME:-$HOME/.config}/autoupgrade
        mkdir -p "$c" && chmod 700 "$c" &&
            ssh-keygen -q -t ed25519 -N "" -C "autoupgrade@$(hostname)" -f "$c/gate_key" >/dev/null &&
            head -n 1 "$c/gate_key.pub"' </dev/null) || cc_key=""
    [ -n "$cc_key" ]
}

# gate_setup_guide - --gate-setup: what this machine needs before a deploy
# with --gate, one step after the other on the terminal. What is there is
# shown, what is missing is asked for; a key is made only on a yes. True
# when everything is there at its end
gate_setup_guide() {
    gate_only_root "--gate-setup"
    command -v ssh-keygen >/dev/null 2>&1 ||
        fail "ssh-keygen is needed here (the package openssh-keygen on Alpine, openssh-client on Debian)"
    mkdir -p "$conf_dir"
    echo "The gate: what this machine needs before a deploy with --gate."
    echo "Its settings are kept in $deploy_conf"
    echo
    echo "1. The key builds are signed with (SIGN_KEY)"
    _gg_sign=$(deploy_conf_str SIGN_KEY)
    _gg_new=$conf_dir/sign_key

    if [ -n "$_gg_sign" ] && [ -f "$_gg_sign" ]; then
        echo "   there: $_gg_sign"
    elif [ -z "$_gg_sign" ] && [ -n "$(deploy_conf_str SIGN_PUBKEY)" ]; then
        echo "   its public half is set (SIGN_PUBKEY): builds are signed elsewhere"
    else
        if [ -n "$_gg_sign" ]; then
            echo "   SIGN_KEY names $_gg_sign, and no such file is there"
        else
            echo "   none yet. It stays on this machine: whoever has it can make a"
            echo "   build that the hosts install."
        fi

        if [ -f "$_gg_new" ]; then
            if yes_no "   $_gg_new is there. Use it?"; then
                deploy_conf_set SIGN_KEY "\"$_gg_new\""
                echo "   SIGN_KEY is set"
            fi
        elif yes_no "   Make one now, $_gg_new?"; then
            _gg_made=1

            if yes_no "   With a passphrase (asked at every --sign and --publish)?"; then
                ssh-keygen -q -t ed25519 -C "autoupgrade build signing" -f "$_gg_new" || _gg_made=0
            else
                ssh-keygen -q -t ed25519 -N '' -C "autoupgrade build signing" -f "$_gg_new" >/dev/null || _gg_made=0
            fi

            if [ "$_gg_made" = 1 ]; then
                deploy_conf_set SIGN_KEY "\"$_gg_new\""
                echo "   made, and SIGN_KEY is set"
            else
                echo "   ssh-keygen did not make it"
            fi
        fi
    fi

    echo
    echo "2. The control center that shall reach the hosts"
    _gg_pub=$(deploy_conf_str GATE_PUBKEY)
    _gg_from=$(deploy_conf_str GATE_FROM)

    if [ -n "$_gg_pub" ]; then
        echo "   its key: $(printf '%s\n' "$_gg_pub" | awk '{ print $1, substr($2, 1, 24) "...", $3 }')"
    else
        echo "   no key of one yet. It is another machine, reached over ssh, or"
        echo "   this one (to try it out)."
        printf '   The control center, [user@]host (empty: this machine): '
        read -r _gg_cc || _gg_cc=""

        if [ ! -t 0 ]; then
            echo
        fi

        case "$_gg_cc" in
        '')
            if [ -f "$(gate_key).pub" ]; then
                echo "   this machine's key is there: $(gate_key)"
            elif yes_no "   Make this machine's key for the gate, $(gate_key)?"; then
                if ssh-keygen -q -t ed25519 -N '' -C "autoupgrade@$(hostname)" -f "$(gate_key)" >/dev/null; then
                    echo "   made (GATE_PUBKEY stays unset: its public half is taken)"
                else
                    echo "   ssh-keygen did not make it"
                fi
            fi
            ;;
        -* | *[!A-Za-z0-9._@:-]*) echo "   '$_gg_cc' is no [user@]host" ;;
        *)
            if ! cc_ask "$_gg_cc"; then
                echo "   $_gg_cc is not reached over ssh"
            else
                if [ -z "$cc_key" ]; then
                    if yes_no "   $_gg_cc has no key for the gate yet. Make one there?"; then
                        cc_keygen "$_gg_cc" || echo "   ssh-keygen there did not make it"
                    fi
                fi

                if [ -n "$cc_key" ]; then
                    echo "   $(gate_keys_take "$cc_key" "$_gg_cc")"
                fi
            fi
            ;;
        esac
    fi

    # Which addresses a host lets it in from is the firewall's to say;
    # GATE_FROM, when set by hand, adds from= to its key on the hosts
    if [ -n "$_gg_from" ]; then
        echo "   the hosts let it in from $_gg_from only (GATE_FROM)"
    fi

    echo
    echo "3. More keys that get in (the file $(gate_clients_file), a line each: a public key)"
    echo "   $(gate_clients_more | grep -c . || true) there"
    echo

    if _gg_note=$( (gate_setup_env && printf '%s\n' "$gate_note") 2>&1); then
        echo "Ready. A deploy with --gate lets these keys in:"
        printf '%s\n' "$_gg_note" | sed 's/^/  /'
        echo
        echo "Next:"
        echo "  $me --publish [user@]CONTROLCENTER    the signed build, to the control center"
        echo "  $me --gate HOST...                    (A in --center) per host; ends with a text each"
        echo "  on the control center: ACCESS=gate in its deploy.conf, then"
        echo "  autoupgrade-deploy --activate -       and the texts pasted"
        return 0
    fi

    echo "Not ready yet: $(printf '%s\n' "$_gg_note" | tail -n 1 | sed 's/^deploy.sh: //; s/^--gate: //')"
    echo "$me --gate-setup again goes on from here."
    return 1
}

# --gate-setup: what is missing for --gate, asked for and made step by step
# --gate-keys, --gate-key-add, --gate-key-remove: the keys of the gate
if [ "$gate_keys_list" = 1 ] || [ -n "$gate_key_add" ] || [ -n "$gate_key_remove" ]; then
    if [ -n "$gate_key_add" ]; then
        gate_keys_add "$gate_key_add"
    fi

    if [ -n "$gate_key_remove" ]; then
        gate_keys_remove "$gate_key_remove"
    fi

    gate_keys_show

    # After a change: the hosts that let in the keys of before
    if [ -n "$gate_key_add$gate_key_remove" ]; then
        _gk_with=$(gate_hosts_with | tr '\n' ' ' | sed 's/ $//')
        echo

        if [ -n "$_gk_with" ]; then
            echo "The hosts let the keys of before in until a deploy with --gate. To those that have the gate:"
            echo "  $me --gate --no-check $_gk_with"
        else
            echo "A deploy with --gate puts them on a host (the box of d, A or Keys of the gate under S in --center)."
        fi
    fi

    exit 0
fi

if [ "$gate_guide" = 1 ]; then
    if gate_setup_guide; then
        exit 0
    fi

    exit 1
fi

if [ "$gate_setup" = 1 ]; then
    # On a terminal, what is missing can be gone through right away
    if [ "$access" = root ] && [ "${DEPLOY_BATCH:-}" != 1 ] && [ -t 0 ] && [ -t 1 ] && ! _gs_err=$( (gate_setup_env) 2>&1); then
        printf '%s\n' "$_gs_err" | sed 's/^deploy.sh: //'

        if yes_no "Go through what is missing now?"; then
            gate_setup_guide || exit 1
            echo
        fi
    fi

    gate_setup_env
fi

# --config-from NAME: its settings and secrets, as --config and --secrets
if [ -n "$config_from" ]; then

    if [ -f "$stage/deploy/autoupgrade.conf" ] || [ -f "$stage/deploy/secrets" ]; then
        fail "--config-from and --config or --secrets exclude each other"
    fi

    config_fetch "$config_from"
    cp "$stage/from/autoupgrade.conf" "$stage/deploy/autoupgrade.conf"

    if [ -f "$stage/from/secrets" ]; then
        cp "$stage/from/secrets" "$stage/deploy/secrets"
    fi

    echo "the settings of $config_from: autoupgrade.conf$([ -f "$stage/from/secrets" ] && echo " and secrets")"
fi

# --cancel-reboot NAME...: the reboot autoupgrade waits to do there,
# cancelled; nothing deployed
if [ "$cancel_reboot" = 1 ]; then
    [ -n "$hosts" ] || fail "--cancel-reboot needs the hosts by name"
    _cr_rc=0

    # shellcheck disable=SC2086
    for _cr_h in $hosts; do
        remote_au "$_cr_h" --cancel-reboot || _cr_rc=1
    done

    exit "$_cr_rc"
fi

# --watch NAME [STEP]: the measurements of one host, as they come
if [ "$watch_host" = 1 ]; then
    # shellcheck disable=SC2086
    set -- $hosts

    if [ $# = 0 ] || [ $# -gt 2 ]; then
        fail "--watch takes one host, and the seconds between two lines"
    fi

    _wh_step=${2:-$(conf_number WATCH_STEP 2 1 60)}

    case "$_wh_step" in
    '' | *[!0-9]* | 0 | ???*) fail "--watch: the seconds between two lines are a number from 1 to 60" ;;
    esac

    if [ "$_wh_step" -gt 60 ]; then
        fail "--watch: the seconds between two lines are a number from 1 to 60"
    fi

    host_resolve "$1"
    host_connect
    _wh_in=/dev/null

    if [ "$access" = gate ]; then
        _wh_cmd="watch $_wh_step"
    elif host_is_router "$h_name"; then
        # Nothing is installed on a router: the program goes along
        _wh_in="$top/extras/gate/autoupgrade-host-watch"
        _wh_cmd="s=\$(cat); ROOT='${DEPLOY_REMOTE_ROOT:-}' sh -c \"\$s\" host-watch $_wh_step </dev/null"
    else
        _wh_cmd="/usr/local/libexec/autoupgrade-host-watch $_wh_step"

        # A staged host (tests): its own root
        if [ -n "${DEPLOY_REMOTE_ROOT:-}" ]; then
            _wh_cmd="ROOT='$DEPLOY_REMOTE_ROOT' $DEPLOY_REMOTE_ROOT$_wh_cmd"
        fi
    fi

    # In the background, so that an end from outside (the web page stops
    # watching) ends the connection too
    # shellcheck disable=SC2086
    $ssh_cmd $h_opts "$h_target" "$_wh_cmd" <"$_wh_in" &
    _wh_pid=$!
    trap 'kill "$_wh_pid" 2>/dev/null; tunnel_close "$h_name"; exit 0' INT TERM HUP
    wait "$_wh_pid" && _wh_rc=0 || _wh_rc=$?
    trap - INT TERM HUP
    tunnel_close "$h_name"
    exit "$_wh_rc"
fi

# --wg-peers NAME: the WireGuard interfaces of one host and their peers,
# as its watchdog last saw them (the host reads a file without root)
if [ "$queue_run" = 1 ]; then
    backup_worker
    exit 0
fi

if [ -n "$queue_stop" ]; then
    backup_queue_stop "$queue_stop"
    exit 0
fi

if [ "$wg_peers" = 1 ]; then
    # shellcheck disable=SC2086
    set -- $hosts

    if [ $# != 1 ]; then
        fail "--wg-peers takes one host"
    fi

    host_resolve "$1"
    host_connect

    if [ "$access" = gate ]; then
        _wp_cmd=wg
    else
        _wp_bin="${DEPLOY_REMOTE_ROOT:-}/usr/local/libexec/autoupgrade-host-watch"
        # An older one would take "wg" for its step and not end
        _wp_cmd="if grep -q '= wg ]' '$_wp_bin' 2>/dev/null; then ROOT='${DEPLOY_REMOTE_ROOT:-}' '$_wp_bin' wg; else echo 'no peers to show before 0.9.57 on the host: a deploy brings it' >&2; exit 3; fi"
    fi

    job_limit=30
    # shellcheck disable=SC2086
    limited $ssh_cmd $h_opts "$h_target" "$_wp_cmd" </dev/null >"$stage/wg.out" 2>"$stage/wg.err" && _wp_rc=0 || _wp_rc=$?
    tunnel_close "$h_name"

    if [ "$_wp_rc" != 0 ]; then
        if grep -q 'gate: refused: unknown request' "$stage/wg.err"; then
            fail "the gate of $h_name shows no peers yet: deploy 0.9.57 or newer to it"
        fi

        _wp_why=$(tr -d '\r' <"$stage/wg.err" | grep -v '^$\|^tunnel via ' | tail -n 1)
        fail "--wg-peers: ${_wp_why:-$h_name ended with exit $_wp_rc}"
    fi

    cat "$stage/wg.out"
    exit 0
fi

# --reboots-check: are the hosts that were told to reboot now back
if [ "$reboots_check" = 1 ]; then
    rebooting_check
    exit 0
fi

# --reboot-now NAME...: the reboot autoupgrade waits to do there, now
if [ "$reboot_soon" = 1 ]; then
    [ -n "$hosts" ] || fail "--reboot-now needs the hosts by name"
    _rs_rc=0

    # shellcheck disable=SC2086
    for _rs_h in $hosts; do
        remote_au "$_rs_h" --reboot-now || _rs_rc=1
    done

    exit "$_rs_rc"
fi

# --reboot NAME...: a reboot now, one host after the other; the ones that
# wait their delay first are named as after a run (DEPLOY_REBOOTS)
if [ "$reboot_now" = 1 ]; then
    [ -n "$hosts" ] || fail "--reboot needs the hosts by name"
    _rn_rc=0
    _rn_not=""
    _rn_wait=""
    _rn_more=0
    : >"$stage/rn.list"

    # What goes down with each, as the cache has it
    # shellcheck disable=SC2046
    set -- $(all_targets)

    if [ $# -gt 0 ]; then
        hosts_tree "$@" >"$stage/c.tree"
        status_table "$@" >"$stage/c.rows"

        # shellcheck disable=SC2086
        for _rn_h in $hosts; do
            _rn_down=$(center_reboot_down "$_rn_h")

            case "$_rn_down" in
            driver*)
                _rn_more=1
                echo "$_rn_h: the guests on its disks go down with it: $(printf '%s\n' "$_rn_down" | cut -f 2) ($(printf '%s\n' "$_rn_down" | cut -f 3) stops them first and starts them again after)"
                ;;
            dom0*)
                _rn_more=1
                echo "$_rn_h: its guests go down with it: $(printf '%s\n' "$_rn_down" | cut -f 2)"
                ;;
            esac
        done
    fi

    _rn_mode="--reboot"

    # Forced: always asked about, with what it goes past
    if [ "$reboot_force" = 1 ]; then
        _rn_mode="--reboot=force"
        _rn_more=1
        echo "Forced: what would stop a reboot on the host only warns (a boot target that failed its verification, a kernel that did not come up before, changes that are not saved, a hook that fails). The host may not come back by itself."
    fi

    if [ "$_rn_more" = 1 ] && [ "${DEPLOY_BATCH:-}" != 1 ] && [ -t 0 ] && [ -t 1 ]; then
        printf 'Reboot %s now? [y/N] ' "$hosts"
        read -r _rn_answer || _rn_answer=""

        case "$_rn_answer" in
        y | Y) ;;
        *)
            echo "Nothing rebooted."
            exit 1
            ;;
        esac
    fi

    # shellcheck disable=SC2086
    for _rn_h in $hosts; do
        _rn_r=0
        remote_au "$_rn_h" "$_rn_mode" || _rn_r=$?

        if [ "$_rn_r" != 20 ] || ! grep -q '^Result: REBOOTING' "$stage/ra.out"; then
            _rn_rc=1
            _rn_not="$_rn_not $_rn_h"
            continue
        fi

        _rn_min=$(sed -n 's/.*To cancel the reboot: autoupgrade --cancel-reboot (it is in \([0-9][0-9]*\) min).*/\1/p' "$stage/ra.out" | tail -n 1)

        if [ -n "$_rn_min" ]; then
            printf '%s %s\n' "$_rn_h" $(($(date +%s) + _rn_min * 60)) >>"$stage/rn.list"
            _rn_wait="$_rn_wait $_rn_h"
        fi
    done

    if [ -n "$_rn_not" ]; then
        echo "Not rebooting:$_rn_not"

        if [ "$reboot_force" = 1 ]; then
            echo "(a forced reboot needs autoupgrade 0.9.127 on the host: a deploy brings it)"
        fi
    fi

    # The overview counts down to the ones that wait
    if [ -n "$_rn_wait" ]; then
        # shellcheck disable=SC2086
        refresh_run $_rn_wait >/dev/null 2>&1 || true

        if [ -n "${DEPLOY_REBOOTS:-}" ]; then
            cat "$stage/rn.list" >"$DEPLOY_REBOOTS"
        else
            echo "A reboot waits on:$_rn_wait ($me --cancel-reboot NAME cancels it)"
        fi
    fi

    exit "$_rn_rc"
fi

# --guest-start NAME...: guests that do not run, started by the host they are
# on, as the last answer of that host has it
if [ "$guest_start" = 1 ]; then
    [ -n "$hosts" ] || fail "--guest-start needs the guests by name"
    # shellcheck disable=SC2046
    hosts_tree $(all_targets) >"$stage/gs.tree"
    : >"$stage/gs.list"
    _gs_rc=0

    # shellcheck disable=SC2086
    for _gs_h in $hosts; do
        _gs_at=$(awk -F '\t' -v h="$_gs_h" '$1 == "host" && $3 == h { print ($9 != "" ? "off " $9 : $7 != "" ? "on " $7 : ""); exit }' "$stage/gs.tree")

        case "$_gs_h:$_gs_at" in
        *@*:*)
            echo "==> $_gs_h: ${o_red}FAILED${o_off}: a host of another control center: started there, or by its dom0"
            _gs_rc=1
            ;;
        *:"off "*)
            _gs_at=${_gs_at#off }
            printf '%s\t%s\t%s\n' "${_gs_at%%:*}" "${_gs_at#*:}" "$_gs_h" >>"$stage/gs.list"
            ;;
        *:"on "*) echo "==> $_gs_h: it runs on ${_gs_at#on } (as that host said last): nothing to start" ;;
        *)
            echo "==> $_gs_h: ${o_red}FAILED${o_off}: no host here says that it has it and that it does not run (--refresh asks them again; a configuration with its name has to be there)"
            _gs_rc=1
            ;;
        esac
    done

    _gs_on=$(cut -f 1 "$stage/gs.list" | sort -u | tr '\n' ' ')

    for _gs_d in $_gs_on; do
        # shellcheck disable=SC2046
        remote_au "$_gs_d" --guest-start $(awk -F '\t' -v d="$_gs_d" '$1 == d { print $2 }' "$stage/gs.list") || _gs_rc=1

        # What started is asked until it answers
        awk -F '\t' -v d="$_gs_d" '$1 == d { print $2 "\t" $3 }' "$stage/gs.list" >"$stage/gs.of"

        while IFS='	' read -r _gs_g _gs_h <&3; do

            if grep -q "^ *\[ok\] *$(printf '%s' "$_gs_g" | sed 's/\./\\./g') started" "$stage/ra.out"; then
                rebooting_mark "$_gs_h" start
            fi
        done 3<"$stage/gs.of"
    done

    if [ -n "$_gs_on" ]; then
        # shellcheck disable=SC2086
        refresh_run $_gs_on >/dev/null 2>&1 || true
    fi

    exit "$_gs_rc"
fi

# --start-waiting DOM0...: the guests it could not start again after a
# driver domain's reboot, started now
if [ "$start_waiting" = 1 ]; then
    [ -n "$hosts" ] || fail "--start-waiting needs the Xen dom0s by name"
    _sw_rc=0

    # shellcheck disable=SC2086
    for _sw_h in $hosts; do
        remote_au "$_sw_h" --xen-start-waiting || _sw_rc=1
    done

    # shellcheck disable=SC2086
    refresh_run $hosts >/dev/null 2>&1 || true
    exit "$_sw_rc"
fi

# --tidy-hosts: the hosts file in columns, guests after their dom0
if [ "$tidy_hosts" = 1 ]; then
    hosts_tidy_file
    exit $?
fi

# --rename OLD NEW: a host of the hosts file under another name
if [ "$rename" = 1 ]; then
    # shellcheck disable=SC2086
    set -- $hosts

    if [ $# -ne 2 ]; then
        fail "--rename takes the old and the new name"
    fi

    host_rename "$1" "$2"
    exit 0
fi

# --backups [NAME...]: the backups kept here
if [ "$backup_list" = 1 ]; then
    # shellcheck disable=SC2086
    backup_list_show $hosts
    exit 0
fi

# --restore[=WHICH] NAME: a backup back on its host, in a directory of
# its own
if [ "$restore" = 1 ]; then
    # shellcheck disable=SC2086
    set -- $hosts

    if [ $# -ne 1 ]; then
        fail "--restore takes one host"
    fi

    gate_only_root "--restore"
    backup_restore "$1" "$restore_which"
    exit 0
fi

# --center, or nothing at all on a terminal: the overview
if [ "$center" = 1 ] || { [ "$argc" = 0 ] && [ -t 0 ] && [ -t 2 ] && [ -z "${DEPLOY_PLAIN:-}" ]; }; then
    center_main
    exit 0
fi

if [ $((all_hosts + outdated)) -gt 1 ]; then
    fail "--all and --outdated cannot be combined"
fi

if [ $((all_hosts + outdated)) = 1 ] || [ "$status_mode" = 1 ] || [ "$refresh" = 1 ]; then

    if [ "$interactive" = 1 ]; then
        fail "--configure works on one host at a time"
    fi
fi

if [ $((all_hosts + outdated)) = 1 ] && [ -n "$hosts" ]; then
    fail "--all and --outdated cannot be combined with host names"
fi

# shellcheck disable=SC2086
hosts_unknown_note $hosts

# --log: the hosts named, one after the other
if [ "$log_mode" = 1 ]; then

    if [ -z "$hosts" ]; then
        fail "--log needs the hosts by name"
    fi

    # Through the gate: the files of autoupgrade's log directory only
    if [ "$access" = gate ]; then
        # shellcheck disable=SC2086
        log_show_gate $hosts
        exit $?
    fi

    # shellcheck disable=SC2086
    log_show $hosts
    exit $?
fi

# --export: the overview as data
if [ -n "$ignore_how" ]; then
    # shellcheck disable=SC2086
    guest_ignore "$ignore_how" $ignore_keys
    exit 0
fi

# The export has the ignored guests too, marked: the web page hides them
if [ "$export_mode" = 1 ]; then
    tree_ignored=1
    # The release data for the OS column, fetched in the background when
    # old (the web has no overview of its own that does it)
    eol_fetch_bg
    export_overview
    exit 0
fi

# --gate-test: the restricted way in to the hosts named, or all of them,
# tried; nothing changes
if [ "$gate_test" = 1 ]; then
    if [ -z "$hosts" ]; then
        hosts=$(all_targets | tr '\n' ' ')
    fi

    # shellcheck disable=SC2046,SC2086
    set -- $(exclude_hosts $hosts)
    [ $# -gt 0 ] || fail "no hosts in $(hosts_file)"

    if gate_test_run "$@"; then
        exit 0
    fi

    exit 1
fi

# --status and --refresh: the hosts named, or all of them
if [ "$outdated" = 0 ] && { [ "$status_mode" = 1 ] || [ "$refresh" = 1 ]; }; then

    # The other control centers say their hosts anew: all of them when
    # every host is asked, else those the hosts named are hosts of
    if [ "$refresh" = 1 ] && [ -z "$hosts" ]; then
        centers_fetch
    elif [ "$refresh" = 1 ]; then
        _rf_cs=""

        for _rf_h in $hosts; do
            _rf_c=$(host_center "$_rf_h")

            case " $_rf_cs " in
            *" $_rf_c "*) ;;
            *) _rf_cs="$_rf_cs $_rf_c" ;;
            esac
        done

        if [ -n "${_rf_cs# }" ]; then
            # shellcheck disable=SC2086
            centers_fetch $_rf_cs
        fi
    fi

    if [ -z "$hosts" ]; then
        hosts=$(all_targets | tr '\n' ' ')
    fi

    # shellcheck disable=SC2046,SC2086
    set -- $(exclude_hosts $hosts)

    if [ $# = 0 ]; then
        fail "no hosts in $(hosts_file) or $(deploy_log_file)"
    fi

    if [ "$refresh" = 1 ]; then
        refresh_run "$@"
    fi

    status_show "$@"
    exit 0
fi

if [ $((all_hosts + outdated)) = 1 ]; then
    # shellcheck disable=SC2046
    set -- $(exclude_hosts $(all_targets))

    if [ $# = 0 ]; then
        fail "no hosts in $(hosts_file) or $(deploy_log_file)"
    fi

    hosts="$*"
fi

# --outdated: the hosts with an older version, as last known (asked again
# first with --refresh)
if [ "$outdated" = 1 ]; then

    if [ "$refresh" = 1 ]; then
        refresh_run "$@"
    fi

    _od_build=$(checkout_build)
    status_table "$@" >"$stage/outdated"
    hosts=$(awk -F '\t' -v b="$_od_build" "$awk_newer"'$3 == "ok" && $4 != b && !newer($4, b) { print $1 }' "$stage/outdated" | tr '\n' ' ')
    _od_newer=$(awk -F '\t' -v b="$_od_build" "$awk_newer"'$3 == "ok" && newer($4, b) { printf "%s%s", s, $1; s = ", " }' "$stage/outdated")

    if [ -n "$_od_newer" ]; then
        printf 'Left out, they have a newer version than %s: %s\n' "$_od_build" "$_od_newer"
    fi
    _od_skip=$(awk -F '\t' '$3 != "ok" { printf "%s%s (%s)", s, $1, ($3 == "none" ? "not installed" : $3); s = ", " }' "$stage/outdated")

    if [ -n "$_od_skip" ]; then
        printf 'Left out: %s\n' "$_od_skip"
    fi

    if [ -z "$hosts" ]; then
        echo "Every host has $_od_build."
        exit 0
    fi

    printf 'Outdated: %s\n' "$hosts"
elif [ -n "$hosts" ] && [ -n "$excludes" ]; then
    # shellcheck disable=SC2086
    hosts=$(exclude_hosts $hosts | tr '\n' ' ')
fi

if [ -n "$backup_at" ] && [ "$backup_mode" != 1 ]; then
    fail "--at says where a backup is kept: it goes with --backup"
fi

# A deploy, an upgrade or a run of a host of another control center is
# done by that center: its build, its settings, its run. This one starts
# it there, shows it as it comes, and asks the hosts how they are after
if [ "$backup_mode" != 1 ] && [ -n "$hosts" ] && [ -n "$(centers_names)" ]; then
    _dl_own=""
    _dl_theirs=""
    _dl_centers=""

    for _dl_h in $hosts; do
        _dl_c=$(host_center "$_dl_h")

        if [ -z "$_dl_c" ]; then
            _dl_own="$_dl_own $_dl_h"
            continue
        fi

        _dl_theirs="$_dl_theirs $_dl_h"

        case " $_dl_centers " in
        *" $_dl_c "*) ;;
        *) _dl_centers="$_dl_centers $_dl_c" ;;
        esac
    done

    if [ -n "$_dl_theirs" ]; then

        # shellcheck disable=SC2086
        if [ "$uninstall" = 1 ]; then
            center_only_there "an uninstall" $_dl_theirs
        elif [ "$interactive" = 1 ] || [ "$config_local" = 1 ]; then
            center_only_there "the configuration of a host" $_dl_theirs
        elif [ "$gate_setup" = 1 ]; then
            center_only_there "the set-up of the gate (a first deploy as root)" $_dl_theirs
        fi

        case "$set_words" in
        *[!A-Za-z0-9._:=,@/+\ -]*) fail "a setting with such a value is set at the control center of the host, not from here: $set_words" ;;
        esac

        _dl_words=$set_words

        if [ "$run_now" = 1 ]; then
            _dl_words="$_dl_words --run${run_list:+=$(printf '%s' "$run_list" | tr ' ' ',')}"
        fi

        case "$run_check" in
        0) _dl_words="$_dl_words --no-check" ;;
        2) _dl_words="$_dl_words --check" ;;
        esac

        for _dl_c in $_dl_centers; do
            _dl_names=""

            for _dl_h in $_dl_theirs; do

                if [ "${_dl_h##*@}" = "$_dl_c" ]; then
                    _dl_names="$_dl_names ${_dl_h%@*}"
                fi
            done

            # shellcheck disable=SC2086
            center_do "$_dl_c" $_dl_words $_dl_names || delegated_rc=1
        done

        # How they are now, as each says it through its center
        # shellcheck disable=SC2086
        refresh_run $_dl_theirs >/dev/null 2>&1 || true
        hosts=${_dl_own# }

        if [ -z "$hosts" ]; then
            exit "$delegated_rc"
        fi
    fi
fi

# --backup-due: the backups by schedule, when it is their time (cron)
if [ "$backup_due" = 1 ]; then
    backup_due_run
    exit 0
fi

# --backup: the hosts named, or all of them; nothing deployed
if [ "$backup_mode" = 1 ]; then
    _bp_named=1

    if [ -z "$hosts" ]; then
        _bp_named=0
        # shellcheck disable=SC2046
        hosts=$(exclude_hosts $(all_targets) | tr '\n' ' ')
    fi

    case "$backup_at" in
    '' | here) ;;
    *)
        if ! centers_names | grep -qxF -- "$backup_at"; then
            fail "--at takes here or a control center of $(centers_file): $(centers_names | tr '\n' ' ')"
        fi
        ;;
    esac

    # Where each backup is kept: here, or at another control center, which
    # then takes it as a run of its own (its store, its presets). Without
    # names, only what is kept here is taken: the others take theirs
    if [ "$backup_look" != 1 ] && [ "$backup_tools" != 1 ] && [ -n "$(centers_names)" ]; then
        _bp_here=""
        _bp_left=0
        : >"$stage/bp.there"

        for _bp_h in $hosts; do
            _bp_p=${backup_at:-$(backup_place "$_bp_h")}

            if [ "$_bp_p" = here ]; then
                _bp_here="$_bp_here $_bp_h"
            elif [ "$_bp_named" = 0 ] && [ -z "$backup_at" ]; then
                _bp_left=$((_bp_left + 1))
            elif _bp_n=$(backup_there "$_bp_h" "$_bp_p"); then
                printf '%s\t%s\t%s\n' "$_bp_p" "$_bp_n" "$_bp_h" >>"$stage/bp.there"
            else
                fail "$_bp_h is a host of this control center: $_bp_p does not reach it, its backups are kept here"
            fi
        done

        if [ "$_bp_left" -gt 0 ]; then
            echo "$_bp_left host(s) of other control centers left out: their backups are kept there (named, they are taken where they are kept; with --at here, here)"
        fi

        if [ -s "$stage/bp.there" ]; then
            _bp_words="--backup"

            case "$backup_volumes" in
            all) _bp_words="$_bp_words --volumes" ;;
            preset) _bp_words="$_bp_words --preset" ;;
            none) _bp_words="$_bp_words --no-volumes" ;;
            esac

            _bp_more=0

            case "$backup_volumes" in
            auto | all | preset | none) ;;
            *) _bp_more=1 ;;
            esac

            if [ -n "$backup_only$backup_keep_for" ] || [ "$_bp_more" = 1 ]; then
                echo "what to take (--only, --keep, --volumes=) is said where a backup is kept: at another control center it takes what is due by its presets"
            fi

            # shellcheck disable=SC2013
            for _bp_p in $(cut -f 1 "$stage/bp.there" | sort -u); do

                if [ "$backup_queue" = 1 ]; then
                    # From the overview or the web: a run of its own here,
                    # which has the center take them and shows how it goes
                    # shellcheck disable=SC2046,SC2086
                    bg_start "$top/tools/deploy.sh" ${_bp_words#--backup} --backup --at "$_bp_p" $(awk -F '\t' -v p="$_bp_p" '$1 == p { print $3 }' "$stage/bp.there")
                    echo "$_cbg_id"
                else
                    # shellcheck disable=SC2046,SC2086
                    center_do "$_bp_p" $_bp_words $(awk -F '\t' -v p="$_bp_p" '$1 == p { print $2 }' "$stage/bp.there") || delegated_rc=1
                fi
            done
        fi

        hosts=${_bp_here# }

        if [ -z "$hosts" ]; then

            if [ ! -s "$stage/bp.there" ]; then
                echo "no host whose backups are kept here"
            fi

            exit "$delegated_rc"
        fi
    fi

    # shellcheck disable=SC2086
    set -- $hosts

    if [ $# = 0 ]; then
        fail "no hosts in $(hosts_file) or $(deploy_log_file)"
    fi

    # Queued (the overview, the web): the run that takes them, its ID
    if [ "$backup_queue" = 1 ] && [ "$backup_look" != 1 ] && [ "$backup_tools" != 1 ]; then
        backup_enqueue "$@"
        exit 0
    fi

    backup_run "$@" && _bk_rc=0 || _bk_rc=1
    exit "$_bk_rc"
fi

if [ -z "$hosts" ]; then
    usage 1
fi

if [ "$uninstall" = 1 ] && [ "$configure" = 1 ]; then
    fail "--uninstall cannot be combined with configuration options"
fi

if [ "$interactive" = 1 ]; then
    # shellcheck disable=SC2086
    set -- $hosts

    if [ $# -ne 1 ]; then
        fail "--configure works on one host at a time"
    fi

    gate_only_root "--configure"

    if [ -f "$top/src/autoupgrade.sh" ]; then
        "$top/tools/build.sh" >/dev/null
    fi

    interactive_configure "$1"
fi

if [ "$access" = gate ]; then
    # Through the gate: the signed build that was published here, as it
    # is. Nothing is built: a host takes only what was signed
    if [ "$uninstall" = 1 ]; then
        gate_only_root "--uninstall"
    fi

    if [ -f "$stage/deploy/autoupgrade.conf" ] || [ -f "$stage/deploy/secrets" ]; then
        gate_only_root "a whole configuration or secrets file (--config, --secrets, --config-from)"
    fi

    build_current
    mkdir -p "$stage/gate"
    cp "$signed_build" "$stage/gate/build.tar"
    cp "$signed_build.sig" "$stage/gate/build.tar.sig"
    (cd "$stage" && tar -xf "$stage/gate/build.tar" dist/autoupgrade) || fail "$signed_build is no build"
    echo "the signed build ${signed_build##*/}"
else
    # Build once for all hosts; an installed copy comes built
    if [ -f "$top/src/autoupgrade.sh" ]; then
        "$top/tools/build.sh"
    fi

    build_stage
fi

# The common settings go along for a host without a configuration yet (the
# full screen configure shows them as changes instead); the host fills in
# <host>, <fqdn>, <address> and <hostname>
defaults=0
sched_default=""

if [ "$interactive" = 0 ] && [ "$uninstall" = 0 ] && [ -n "$(defaults_list)" ]; then
    _dd_ours=$(defaults_misplaced)

    if [ -n "$_dd_ours" ] && [ "${DEPLOY_BATCH:-}" != 1 ] && [ -t 0 ] && [ -t 1 ]; then
        echo "$(defaults_file): ${_dd_ours}is no setting of a host but of this program."

        if yes_no "Move it to $deploy_conf now?"; then
            defaults_move_misplaced
        fi
    fi

    defaults_check
    mkdir -p "$stage/deploy/defaults"
    defaults_list >"$stage/defaults.list"

    while IFS='	' read -r _dd_k _dd_v; do

        if [ "$_dd_k" = SCHEDULE ]; then
            continue
        fi

        printf '%s="%s"\n' "$_dd_k" "$(printf '%s' "$_dd_v" | sed 's/[\\"$`]/\\&/g')" >"$stage/deploy/defaults/$_dd_k"
        mkdir -p "$stage/raw/defaults"
        printf '%s\n' "$_dd_v" >"$stage/raw/defaults/$_dd_k"
        defaults=1
    done <"$stage/defaults.list"

    # The daily run of a new install, unless the command line says
    case "$install_args:$(defaults_schedule)" in
    *schedule*:* | *:) ;;
    *:off) sched_default="--no-schedule" ;;
    *) sched_default="--schedule-time $(defaults_schedule)" ;;
    esac
fi

run_flags=""

if [ "$run_now" = 1 ] && [ "$uninstall" = 1 ]; then
    fail "--run cannot be combined with --uninstall"
fi

run_wait=0

if [ "$run_now" = 1 ]; then
    run_flags=$(run_flags "$run_list")

    case " $run_list " in
    *" wait "*) run_wait=1 ;;
    esac
fi

# What the dom0s said they load themselves, for the guests among the hosts
: >"$stage/xen.dom0"

if [ "$uninstall" = 0 ]; then
    xen_dom0_facts >"$stage/xen.dom0" 2>/dev/null || true
fi

# Through the gate: what to do in words, the settings as plain text; the
# host checks both and does the quoting itself
gate_words=""
gate_dom0=0
gate_snap=0

if [ "$access" = gate ]; then

    case "$install_args" in
    *--no-schedule*) gate_words="$gate_words sched=off" ;;
    *"--schedule-time "*) gate_words="$gate_words sched=$(printf '%s\n' "$install_args" | sed 's/.*--schedule-time \([0-9:]*\).*/\1/')" ;;
    *--schedule*) gate_words="$gate_words sched=on" ;;
    esac

    case "$sched_default" in
    --no-schedule) gate_words="$gate_words sched-default=off" ;;
    "--schedule-time "*) gate_words="$gate_words sched-default=${sched_default#--schedule-time }" ;;
    esac

    for _gw in "defaults:$defaults" "deps:$install_deps" "xennet:$xen_net" "lbu:$lbu_commit" "notify:$test_notify"; do

        if [ "${_gw#*:}" = 1 ]; then
            gate_words="$gate_words ${_gw%%:*}=1"
        fi
    done

    if [ "$run_check" != 0 ]; then
        gate_words="$gate_words check=$run_check"
    fi

    if [ "$run_now" = 1 ]; then
        _gw=$(printf '%s' "$run_flags" | sed 's/--//g; s/  */,/g')
        gate_words="$gate_words run=${_gw:-now}"
    fi

    gate_words=${gate_words# }
    : >"$stage/gate/settings"

    # A signed build from before 0.9.25 takes no dom0= word, one from
    # before 0.9.28 no snapshot= word
    tar -xOf "$stage/gate/build.tar" tools/gate-install.sh >"$stage/gate/words" 2>/dev/null || : >"$stage/gate/words"

    if grep -q 'dom0=\*' "$stage/gate/words"; then
        gate_dom0=1
    fi

    if grep -q 'snapshot=\*' "$stage/gate/words"; then
        gate_snap=1
    fi

    for _gw in settings:setting secret:secret defaults:default; do

        for _gw_f in "$stage/raw/${_gw%%:*}"/*; do

            if [ -f "$_gw_f" ]; then
                printf '%s %s %s\n' "${_gw#*:}" "${_gw_f##*/}" "$(cat "$_gw_f")" >>"$stage/gate/settings"
            fi
        done
    done
fi

# sq TEXT - TEXT in single quotes for the shell on the host
sq() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# host_deploy_env - what tools/host-deploy.sh is told in its environment,
# as NAME='value' words
host_deploy_env() {
    printf 'HD_UNINSTALL=%s HD_INSTALL_ARGS=%s HD_SCHED_DEFAULT=%s HD_CONFIGURE=%s HD_DEFAULTS=%s' \
        "$uninstall" "$(sq "$install_args")" "$(sq "$sched_default")" "$configure" "$defaults"
    printf ' HD_INSTALL_DEPS=%s HD_XEN_NET=%s HD_LBU_COMMIT=%s HD_RUN_CHECK=%s HD_TEST_NOTIFY=%s HD_RUN_NOW=%s HD_RUN_FLAGS=%s' \
        "$install_deps" "$xen_net" "$lbu_commit" "$run_check" "$test_notify" "$run_now" "$(sq "${run_flags:-}")"

    # A staged install and stand-ins for autoupgrade, in tests
    for _he_v in DESTDIR INIT AU_GATE_STAGED; do
        eval "_he_val=\${$_he_v:-}"

        if [ -n "$_he_val" ]; then
            printf ' %s=%s' "$_he_v" "$(sq "$_he_val")"
        fi
    done

    # --gate, per host: the restricted user
    if [ -n "${gate_env:-}" ]; then
        printf '%s' "$gate_env"
    fi

    for _he_v in REMOTE_ROOT:HD_ROOT DEPS_CMD:HD_DEPS_CMD ENTRY_CMD:HD_ENTRY_CMD CHECK_CMD:HD_CHECK_CMD NOTIFY_CMD:HD_NOTIFY_CMD RUN_CMD:HD_RUN_CMD; do
        eval "_he_val=\${DEPLOY_${_he_v%%:*}:-}"

        if [ -n "$_he_val" ]; then
            printf ' %s=%s' "${_he_v#*:}" "$(sq "$_he_val")"
        fi
    done
}

# Runs on the host: unpack stdin into a private temporary directory and
# hand over to tools/host-deploy.sh of the build (install, configure, lbu
# commit on diskless Alpine, check, a run; sudo when the user is not
# root), clean up
remote_script="set -e
umask 077
if grep -q '^ID=.*openwrt' '${DEPLOY_REMOTE_ROOT:-}/etc/os-release' 2>/dev/null; then
    echo '#router'
    exit 0
fi
tmp=\$(mktemp -d)
trap 'rm -rf \"\$tmp\"' EXIT
tar -xf - -C \"\$tmp\"
cd \"\$tmp\"
export AU_TAG_HOST AU_TAG_FQDN AU_TAG_ADDRESS HD_GATE_USER HD_GATE_OPEN HD_XEN_DOM0
$(host_deploy_env) sh tools/host-deploy.sh"

rc=0
check_problems=""

version=$(sed -n 's/^AU_VERSION="\(.*\)"$/\1/p' "$stage/dist/autoupgrade" | head -n 1)
gitrev=$(sed -n 's/^AU_GITREV="\(.*\)"$/\1/p' "$stage/dist/autoupgrade" | head -n 1)
action=install

if [ "$uninstall" = 1 ]; then
    action=uninstall
elif [ "$configure" = 1 ]; then
    action=install+configure
fi

# deploy_wave ROOT NAME... - deploy to the names, in parallel when there
# are several, each in its own directory under ROOT
deploy_wave() {
    _dw_root=$1
    shift

    # Side by side, also a wave of one host of a run that has a list of
    # its hosts (run_listed): only so it is in that list, at work and with
    # how it ended (a dom0 is often alone in the last wave)
    if { [ $# -gt 1 ] || [ "${run_listed:-0}" = 1 ]; } && [ "$jobs" -gt 1 ]; then
        # In parallel nothing can ask for a password or a host key
        job_limit=${job_timeout:-900}

        # A run can build a kernel set or upgrade a release
        if [ "$run_now" = 1 ] && [ -z "$job_timeout" ]; then
            job_limit=3600
        fi

        # shellcheck disable=SC2031
        _dw_extra=$ssh_extra
        ssh_extra=$ssh_batch
        echo "Deploying $version${gitrev:+ ($gitrev)} to $# hosts, $jobs at a time (at most ${job_limit}s each) ..."
        jobs_show=deploy_show
        jobs_run "$_dw_root" deploy_host "$@"
        jobs_show=""
        ssh_extra=$_dw_extra
    else
        _dj_i=0

        for _dj_name in "$@"; do
            _dj_i=$((_dj_i + 1))
            mkdir -p "$_dw_root/$_dj_i"
            printf '%s\n' "$_dj_name" >"$_dw_root/$_dj_i/name"
            deploy_host "$_dj_name" "$_dw_root/$_dj_i"
        done
    fi
}

# Two names with one address in the hosts file reach one machine: most
# likely a typo, so it is said before anything is done
if [ -f "$(hosts_file)" ]; then
    hosts_dups >"$stage/dups"

    # shellcheck disable=SC2086
    for _hd_h in $hosts; do
        awk -F '\t' -v n="$_hd_h" -v y="$o_yellow" -v off="$o_off" '$1 == n {
            print y "warning: " n " has the same address (" $3 ") as " $2 " in the hosts file: one machine" off
        }' "$stage/dups" >&2
    done
fi

# Every host gets a directory for what its deploy leaves behind
# shellcheck disable=SC2086
set -- $hosts
all_parallel=0

if [ $# -gt 1 ] && [ "$jobs" -gt 1 ]; then
    all_parallel=1
fi

# The hosts of this run that the cache does not know yet
new_hosts=""

if status_used; then
    touch "$stage/new.cache"

    if [ -f "$(status_file)" ]; then
        cp "$(status_file)" "$stage/new.cache"
    fi

    new_hosts=$(printf '%s\n' "$@" | awk -F '\t' -v cf="$stage/new.cache" 'FILENAME == cf { seen[$1] = 1; next } $1 != "" && !($1 in seen) { printf "%s ", $1 }' "$stage/new.cache" -)
fi

# For the snapshot before a release upgrade: which host a guest is on. A
# host that wants one and that no host is known to hold (it was down, or
# not there yet, when its host last answered): the hosts that can hold
# guests are asked again first
case " $run_flags " in
*" --release-upgrade "*)
    _su_who=$(snapshot_unknown "$@" | tr '\n' ' ')

    if [ -n "${_su_who% }" ]; then
        # shellcheck disable=SC2086
        guests_ask 1 "Not known as a guest of a host: ${_su_who% }. Asking the hosts that can hold guests again, for the snapshot:" $_su_who
    fi

    # shellcheck disable=SC2046
    hosts_tree $(all_targets) >"$stage/snap.tree" 2>/dev/null || : >"$stage/snap.tree"
    ;;
esac

# For the overview's list of the hosts of a run in the background
# (DEPLOY_RESULTS): "list" says there is one (several hosts, side by
# side), "todo" has the hosts that no wave has taken yet, each with the
# number of its wave once that is known
run_listed=0

if [ -n "${DEPLOY_RESULTS:-}" ] && [ $# -gt 1 ] && [ "$jobs" -gt 1 ]; then
    run_listed=1
    mkdir -p "$DEPLOY_RESULTS"
    printf '%s\n' "$@" >"$DEPLOY_RESULTS/todo"
    : >"$DEPLOY_RESULTS/list"
fi

# A run goes in waves: the hosts under another one (a dom0's guests) are
# done, and back when they reboot, before that one runs and may reboot
waves=1

if [ "$run_now" = 1 ] && [ $# -gt 1 ]; then
    host_waves "$@" | router_waves "$@" >"$stage/waves"
    cp "$stage/waves" "$stage/waves.todo"
    waves=$(grep -c . "$stage/waves")
fi

if [ "$waves" -gt 1 ]; then
    _dj_wave=0
    _dj_all=0
    _dj_wait=$run_wait

    while IFS= read -r _dj_line; do
        _dj_wave=$((_dj_wave + 1))
        run_wait=$_dj_wait

        # Back from a reboot before the next wave starts
        if [ "$_dj_wave" -lt "$waves" ]; then
            run_wait=1
        fi

        echo "Wave $_dj_wave of $waves: $_dj_line"

        # The hosts of the waves after this one still wait (from a copy
        # of the waves: the loop reads the file itself)
        if [ "$run_listed" = 1 ]; then
            awk -v w="$_dj_wave" 'NR > w { for (i = 1; i <= NF; i++) print $i "\t" NR }' "$stage/waves.todo" >"$DEPLOY_RESULTS/todo.new"
            mv -f "$DEPLOY_RESULTS/todo.new" "$DEPLOY_RESULTS/todo"
        fi

        # shellcheck disable=SC2086
        deploy_wave "$stage/wave-$_dj_wave" $_dj_line
        _dj_k=1

        while [ -d "$stage/wave-$_dj_wave/$_dj_k" ]; do
            _dj_all=$((_dj_all + 1))
            mkdir -p "$stage/deploy-jobs"
            mv "$stage/wave-$_dj_wave/$_dj_k" "$stage/deploy-jobs/$_dj_all"
            _dj_k=$((_dj_k + 1))
        done

        echo
    done <"$stage/waves"

    run_wait=$_dj_wait
else
    if [ "$run_listed" = 1 ]; then
        rm -f "$DEPLOY_RESULTS/todo"
    fi

    deploy_wave "$stage/deploy-jobs" "$@"
fi

# Nobody waits or is at work any more
if [ "$run_listed" = 1 ]; then
    rm -f "$DEPLOY_RESULTS/todo" "$DEPLOY_RESULTS/live"
fi

# With -v every output was shown: the summary sums up; otherwise each host
# had its line already
if [ "$all_parallel" = 1 ]; then

    if [ "$verbose" = 1 ]; then
        jobs_summary "$stage/deploy-jobs"
    else
        jobs_count "$stage/deploy-jobs"
    fi
fi

status_merge "$stage/deploy-jobs"

# A host that is new here, or that got the snapshot before a release
# upgrade turned on with this deploy (z), and that no host is known to
# hold: the hosts that can hold guests are asked again, so it stands
# under its host and it is known who takes its snapshot. The hosts of
# this run have just answered
if [ "$uninstall" != 1 ]; then
    _dj_who=""

    if [ -n "${new_hosts% }" ]; then
        # shellcheck disable=SC2086
        _dj_who=$(guests_unknown $new_hosts | tr '\n' ' ')
    fi

    if [ -z "${_dj_who% }" ] && [ "$(snapshot_setting SNAPSHOT "")" = release ]; then
        _dj_who=$(snapshot_unknown "$@" | tr '\n' ' ')
    fi

    if [ -n "${_dj_who% }" ]; then
        guests_ask 0 "Not known as a guest of a host: ${_dj_who% }. Asking the hosts that can hold guests again (they are only read, nothing is installed on them):" "$@"
    fi
fi

# --gate: the hosts that have the gate now, for the control center
if [ "$gate_setup" = 1 ] && cat "$stage"/deploy-jobs/*/activation >"$stage/activations" 2>/dev/null && [ -s "$stage/activations" ]; then
    echo
    echo "The gate is set up. On the control center, for each host:"
    echo "  autoupgrade-deploy --activate 'TEXT'"
    echo
    cat "$stage/activations"
fi

_dj_i=1

# Everything the hosts that did not get through said: they had a line
# each among the others, so it comes here, after all of them
if [ -s "$stage/deploy.failed" ]; then
    echo
    echo "What the hosts that did not get through said:"

    while IFS= read -r _dj_dir; do
        cat "$_dj_dir/out"
    done <"$stage/deploy.failed"
fi

# The items were only on the hosts' one-line view when the deploys ran in
# parallel without -v; otherwise their whole output was shown
problem_items=0

if [ "$all_parallel" = 1 ] && [ "$verbose" != 1 ]; then
    problem_items=1
fi

while [ -d "$stage/deploy-jobs/$_dj_i" ]; do
    _dj_dir="$stage/deploy-jobs/$_dj_i"
    _dj_i=$((_dj_i + 1))

    if [ "$(cat "$_dj_dir/rc" 2>/dev/null)" != 0 ]; then
        rc=1
    fi

    if [ ! -s "$_dj_dir/problem" ]; then
        continue
    fi

    if [ -z "$check_problems" ]; then
        check_problems=1
        echo
        echo "Check found problems on:"
    fi

    # Red for a host with failures, yellow for one with only warnings
    while IFS= read -r p_line; do

        case "$p_line" in
        *": 0 failure"*) printf '  %s%s%s\n' "$o_yellow" "$p_line" "$o_off" ;;
        *) printf '  %s%s%s\n' "$o_red" "$p_line" "$o_off" ;;
        esac
    done <"$_dj_dir/problem"

    # The items under their host; a log the line above names is not repeated
    if [ "$problem_items" = 1 ] && [ -f "$_dj_dir/out" ]; then
        deploy_problems "$_dj_dir/out" | while IFS= read -r p_line; do

            case "$p_line" in
            "    log on the host: "*)
                if grep -qF -- "${p_line#    log on the host: }" "$_dj_dir/problem"; then
                    continue
                fi
                ;;
            esac

            printf '%s\n' "$p_line"
        done
    fi
done

if [ -n "$check_problems" ]; then
    echo "A host's latest log: $me --log NAME (--log=list for the others)"
fi

# Reboots that wait a while: for --center (DEPLOY_REBOOTS names a file for
# them), or the offer to cancel them on a terminal
# DEPLOY_REBOOTS gets a line each: NAME, then when it reboots (seconds
# since the epoch) when the host said how long it waits
delayed=""
_dj_i=1
_dj_list="$stage/reboots.list"
: >"$_dj_list"

while [ -d "$stage/deploy-jobs/$_dj_i" ]; do
    _dj_f="$stage/deploy-jobs/$_dj_i/run.delayed"

    # A run that rebooted the host at once, and was not waited for
    if [ -s "$stage/deploy-jobs/$_dj_i/run.rebooting" ] && [ ! -s "$_dj_f" ] && [ "$run_wait" = 0 ]; then
        rebooting_mark "$(cat "$stage/deploy-jobs/$_dj_i/name")"
    fi

    if [ -s "$_dj_f" ]; then
        _dj_n=$(cat "$stage/deploy-jobs/$_dj_i/name")
        delayed="$delayed $_dj_n"
        _dj_min=$(cat "$_dj_f")
        _dj_at=""

        case "$_dj_min" in
        '' | *[!0-9]*) ;;
        *) _dj_at=$(($(date -r "$_dj_f" +%s 2>/dev/null || date +%s) + _dj_min * 60)) ;;
        esac

        printf '%s%s\n' "$_dj_n" "${_dj_at:+ $_dj_at}" >>"$_dj_list"
    fi

    _dj_i=$((_dj_i + 1))
done

delayed=${delayed# }

if [ -n "${DEPLOY_REBOOTS:-}" ]; then
    cat "$_dj_list" >"$DEPLOY_REBOOTS"
elif [ -n "$delayed" ] && [ -t 0 ] && [ -t 1 ]; then
    echo
    printf '%sA reboot waits on: %s%s\n' "$o_yellow" "$delayed" "$o_off"
    printf 'c cancels it, r reboots now, Enter keeps it: '
    _dj_answer=""
    read -r _dj_answer || true

    case "$_dj_answer" in
    c | C)
        # shellcheck disable=SC2086
        for _dj_h in $delayed; do
            remote_au "$_dj_h" --cancel-reboot || rc=1
        done
        ;;
    r | R)
        # shellcheck disable=SC2086
        for _dj_h in $delayed; do
            remote_au "$_dj_h" --reboot-now || rc=1
        done
        ;;
    esac
elif [ -n "$delayed" ]; then
    echo "A reboot waits on: $delayed ($me --cancel-reboot NAME cancels it)"
fi

exit "$rc"
