# Notifications

Every run, `--post-boot` and `--release-upgrade` ends with a status. It is
written to the run log and syslog (`autoupgrade` tag) and, optionally, sent
by email and to a webhook.

| Status | Level | When |
|---|---|---|
| OK | info | packages upgraded, nothing else needed |
| REBOOTING | notice | a reboot follows in `REBOOT_DELAY_MIN` minutes |
| REBOOT PENDING | notice | a reboot is needed and not done (`REBOOT=notify`, outside the window) |
| ACTION NEEDED | warning | a check stopped the run: pre-flight, guards, disk space, boot verification, a hook, the loop guard; or a disk of an md array or a ZFS pool is broken ([disks](how-it-works.md#disks)), whatever the run did |
| FAILED | critical | the upgrade command itself failed |
| BOOT OK | info | after the reboot, all fine |
| BOOT FELL BACK | warning | after the reboot, another kernel runs |
| BOOT PROBLEM | critical | after the reboot, failed services, missing pools, hook failures |

Each channel sends what reaches its minimum level (`MAIL_LEVEL`, default
info: everything; `WEBHOOK_LEVEL`, default warning). Runs with nothing to
upgrade are only sent with `NOTIFY_NOOP=yes`, or when an array or a pool
is broken. `--check` and `--dry-run` never
send, `--no-notify` suppresses a run's notification.

## Email

```
Subject: [autoupgrade] minibomb (10.0.1.5) REBOOT PENDING: 4 pkgs, kernel change
```

The address after the name tells hosts of the same name apart (guests on
several dom0s, several sites), in the subject and at the top of the report.
`REPORT_ADDRESS` decides it: `auto` (default) takes the source address of
the default route (IPv4, else IPv6), else the first address that is not
loopback or link-local; `no` leaves it out; anything else is shown as it is
(`REPORT_ADDRESS="st101"` for a guest whose dom0 says more than its address).

The body is the run report: platform, packages old -> new, disk space, boot
verification, fallback, restarts, reboot decision, log path.

Only `MAIL_TO` is required. Mail is sent with curl, no MTA needed:

| `MAIL_TRANSPORT` | How |
|---|---|
| `auto` | `submission` when `SMTP_PASSWORD` is in the secrets file, else `mx` |
| `mx` | for each recipient domain the MX records are looked up (dig, drill, host, busybox/bind nslookup, or DNS over HTTPS with `DOH_URL`) and the servers tried in preference order on port 25, STARTTLS when offered (`MAIL_MX_TLS`) |
| `submission` | login at the provider of the `MAIL_FROM` domain. The server is `SMTP_URL` (default `smtps://smtp.gmail.com:465`), or when it is empty found through DNS SRV (`_submissions._tcp`, port 465; `_submission._tcp`, port 587) or Mozilla autoconfig (the domain's own, then the Thunderbird database). TLS is required, the password is passed in a temporary netrc file. |
| `sendmail` | handed to the local MTA |

`IP_VERSION` (auto, 4, 6) forces curl to IPv4 or IPv6 for mail, the
webhook, DNS over HTTPS and autoconfig. Use `4` when the host has an IPv6
address but no working IPv6 route: delivery then times out on every MX
host while `telnet <mx> 25` (which falls back to IPv4) works.

Direct `mx` delivery needs outbound port 25 and a receiving server that
accepts mail from your IP address (your own server, or one whose SPF covers
it). Large providers often reject mail from home connections; use
submission there.

### Testing

```sh
autoupgrade --test-notify
```

```
Email to ops@example.org, transport mx
  example.org: mail servers: mx1.example.org mx2.example.org
  example.org: mx1.example.org failed: curl: (7) Failed to connect ...
  example.org: delivered via mx2.example.org
  result: delivered
Webhook to https://hook.example/api/webhook/...
  result: delivered
```

A 5xx reply from the server is permanent and shown with the server's text.

## Webhook

A JSON POST to `WEBHOOK_URL`, extra headers from `WEBHOOK_HEADERS`:

```json
{
  "host": "minibomb",
  "address": "10.0.1.5",
  "status": "REBOOT PENDING",
  "level": "notice",
  "summary": "4 pkgs, kernel change",
  "run_id": "20261120-031502-4711",
  "platform": "alpine-diskless",
  "kernel_running": "6.18.63-0-lts",
  "version": "0.3.0",
  "timestamp": "2026-11-20T03:16:40Z",
  "body": "full report text"
}
```

Home Assistant automation with a webhook trigger:

```yaml
alias: autoupgrade notification
triggers:
  - trigger: webhook
    webhook_id: autoupgrade-CHANGE-ME
    allowed_methods: [POST]
    local_only: true
actions:
  - action: notify.mobile_app_phone
    data:
      title: "{{ trigger.json.host }}: {{ trigger.json.status }}"
      message: "{{ trigger.json.summary }}"
```

with `WEBHOOK_URL="http://homeassistant.lan:8123/api/webhook/autoupgrade-CHANGE-ME"`.

## Spool

A notification that cannot be delivered is kept in
`/var/lib/autoupgrade/spool/` (per channel, with the recipients still
missing) and resent at the start of every run and by `--post-boot`. Entries
older than `SPOOL_MAX_DAYS` are dropped. `--check` warns while the spool is
not empty.
