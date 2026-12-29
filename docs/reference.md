# Reference

## Command line

```
autoupgrade                         upgrade run
autoupgrade --dry-run               all checks, no changes
autoupgrade --check                 report, no changes, no notification
autoupgrade --status                read-only summary, no lock
autoupgrade --post-boot             report on the boot after an autoupgrade reboot
autoupgrade --release-upgrade       one release step, then a run (by hand only)
autoupgrade --test-notify           send a test email/webhook, show each step
autoupgrade --event TEXT            tell TEXT through the channels of the reports (the WireGuard watchdog does)
autoupgrade --reboot                reboot now, the way a run does it
autoupgrade --reboot=force          the same, past what would stop it (see how-it-works.md, "A forced reboot")
autoupgrade --cancel-reboot         stop a reboot that waits for its delay
autoupgrade --reboot-now            that reboot now instead of after the delay
autoupgrade --snapshot [WHAT]...    a ZFS snapshot now (SNAPSHOT)
autoupgrade --snapshot-plan         what such a snapshot takes and leaves out, by which rule; changes nothing
autoupgrade --guest-start NAME...   start guests of this host that do not run (Xen, Proxmox VE), what another uses first
autoupgrade --xen-start-waiting     Xen dom0: start the guests left down after
                                    a driver domain's reboot

  --no-reboot      never reboot in this run
  --reboot-if-needed
                   maintenance now: reboot if one is needed, regardless of
                   REBOOT and REBOOT_WINDOW; held packages and containers
                   are upgraded now too. Nothing pending, no reboot.
                   --force-reboot is the old name and still works
  --no-notify      do not send this run's notification
  --config FILE    use another configuration file
  --verbose        log lines on the terminal
  --version, --help
```

## Exit codes

| Code | Meaning |
|---|---|
| 0 | OK, nothing to upgrade (or `--check` without failures) |
| 10 | upgraded, no reboot needed |
| 20 | reboot pending or scheduled |
| 30 | action needed (also `--check` with failures, BOOT FELL BACK, BOOT PROBLEM) |
| 1 | failure |
| 2 | another run holds the lock |

## Files

| Path | Content |
|---|---|
| `/etc/autoupgrade/autoupgrade.conf` | configuration |
| `/etc/autoupgrade/secrets` | passwords, tokens (mode 600) |
| `/etc/autoupgrade/hooks/<name>.d/` | hooks |
| `/var/lib/autoupgrade/state/` | state between runs (below) |
| `/var/lib/autoupgrade/spool/` | undelivered notifications |
| `/var/lib/autoupgrade/backup/` | package sources saved by `--release-upgrade` |
| `/var/log/autoupgrade/<run id>.log` | one log per run, `LOG_KEEP` kept |
| `/run/autoupgrade.lock` | run lock |
| `/boot/autoupgrade-lkg.info` | fallback kernel: release, date, checksums |
| `/boot/*-<flavor>-lkg` | Alpine fallback kernel files |
| `<media>/boot/backup/`, `<media>/boot/autoupgrade-set.info` | diskless kernel sets |

When `/var/lib` is read-only (PiKVM) state and logs go to `/run/autoupgrade`
for `--check`; `--status` finds them there.

### State keys

| Key | Meaning |
|---|---|
| `pending_reboot`, `pending_reboot_boot_id` | a reboot is needed; cleared when the boot id changes |
| `reboot_expected` | kernel the reboot should bring up; read by `--post-boot` |
| `reboot_tried` | loop guard: kernel already tried; remove the file to allow a retry |
| `reboot_tried_boot_id`, `reboot_due` | the boot in which it was tried and when the reboot is due: a run in that same boot finds the reboot waiting, not a boot that failed |
| `reboot_trial` | a trial boot was armed |
| `reboot_zpools` | ZFS pools imported before the reboot |
| `boot_blocked` | the boot target failed verification |
| `smtp_route_<domain>` | discovered submission server |
| `last_run` | when the last run ended (seconds since 1970) and its status; shown by `deploy.sh --center` |
| `disks_told` | signs of a failing disk that a mail went out for |
| `last_upgrade` | when the last upgrade succeeded and how many packages it changed |

## Hooks

Executables in `/etc/autoupgrade/hooks/<name>.d/`, run in name order. They
must be owned by root and not group/world writable, else they are not run
and the step fails. Output (first 20 lines) goes into the report.

| Hook | When | Non-zero exit |
|---|---|---|
| `pre-upgrade` | before the upgrade | stops the run (ACTION NEEDED) |
| `post-upgrade` | after the upgrade and restarts | warning |
| `pre-reboot` | before an automatic reboot | cancels the reboot (ACTION NEEDED) |
| `post-boot` | in `--post-boot` | BOOT PROBLEM |

Environment: `AU_HOOK`, `AU_RUN_ID`, `AU_BACKEND` (alpine-sys,
alpine-diskless, debian, proxmox, pikvm), `AU_KERNEL_TARGET`.

Example, shut down Xen guests before a reboot:

```sh
#!/bin/sh
# /etc/autoupgrade/hooks/pre-reboot.d/10-xen-guests
xl list | awk 'NR > 2 { print $1 }' | while read -r dom; do
    xl shutdown -w "$dom" || exit 1
done
```

## Troubleshooting

| Situation | What to do |
|---|---|
| ACTION NEEDED "new kernel failed boot verification" | read the Boot target section of the report; fix the initramfs config or `CRITICAL_MODULES`, then run again |
| "grub starts ... next, Linux without Xen" on a dom0 | put the line it names (`GRUB_DEFAULT='TITLE'`) into `/etc/default/grub` in place of the number, run `update-grub`, then `autoupgrade --check` |
| BOOT FELL BACK | the old kernel runs; the report of the failed boot is in the console; after fixing, remove `state/reboot_tried` |
| REBOOT PENDING every day | `REBOOT=notify`, or the run is scheduled outside `REBOOT_WINDOW` |
| "another autoupgrade run holds the lock" | a run is in progress; `--status` shows it |
| notifications not arriving | `autoupgrade --test-notify`; `--check` shows spooled ones |
| diskless: "lbu had uncommitted changes" | changes of your own were there before the upgrade, so autoupgrade committed nothing, the upgrade included, and does not reboot; review them (`lbu diff`) and run `lbu commit` yourself, then reboot (`b`) |
| diskless: "lbu has changes that are not saved" | changes that were there before the run began (the line names them). Before a release upgrade or a new kernel set (`LBU_COMMIT=auto`): nothing was upgraded; at the reboot: the host was not rebooted. Review them (`lbu diff`), `lbu commit`, run again |
| diskless: "services of a runlevel without their script in /etc/init.d" / "services the next boot will not have" | lbu saves only symbolic links of `/etc/init.d`; a script put there by hand is gone after a reboot unless it is named: `lbu include /etc/init.d/NAME`, then `lbu commit`. A deploy names autoupgrade's own (`autoupgrade-postboot`, `autoupgrade-xen`, `xen-vif-reattach`, `xen-pci-wait`); up to 0.9.118 it did not, and they were lost at the first reboot: deploy again |
| diskless: "update-kernel ran out of room" | the staging place was too small for the build, the boot media is unchanged; set `DISKLESS_STAGING` to a directory on a disk (an LV with a `noauto` line in fstab does) and run again: the run builds the set that is still pending |

Every run writes its full log to `/var/log/autoupgrade/`; `--status` shows
the latest one.

### A shell works, a deploy does not

`s` gives a shell at once, but `d` ends after a minute with "Timeout,
server ... not responding": packets of some sizes are lost on the way, and
the command of a deploy happens to be one of them. It can come and go with
the version, as the length of that command changes. Seen with a VM on a
bridge whose MTU was changed, but not that of the physical interface in it.

Which lengths are lost (some fail, shorter and longer ones work):

```sh
for n in 10 400 500 550 600 700 1000 3000; do
    x=$(printf "%${n}s" "" | tr ' ' x)
    printf '%s: ' "$n"
    ssh -n -o ServerAliveInterval=2 -o ServerAliveCountMax=3 root@ADDRESS "echo ok; : $x" || echo failed
done
```

Then compare the MTU of every interface on the way (`ip link`): the
physical interface, the bridge, the port of the VM on it, the VM itself.
They must be the same, and be set in the network configuration, not only
with `ip link set`.
