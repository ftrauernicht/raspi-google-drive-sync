# Monitoring the Pi from another machine (optional)

The backup already watches itself: every failure in the README's table ends
in a mail or in silence towards healthchecks.io. What that cannot see is the
state of the machine *between* runs — a slowly filling pool, a power supply
that browns out under USB load, or an update mechanism that quietly stopped.

[`scripts/health-check.sh`](../scripts/health-check.sh) makes that visible to
any monitoring system that speaks the Nagios plugin format (Icinga, Nagios,
Naemon, Checkmk, Zabbix with a plugin wrapper, …). It is read-only: it never
repairs, restarts or writes anything.

## The checks

| Check | WARNING | CRITICAL |
|---|---|---|
| `storage` | pool or a member disk ≥ 85 % full | ≥ 95 % full, or not mounted |
| `sync` | last successful run ≥ 30 h ago | ≥ 54 h ago, or none found at all |
| `throttle` | under-voltage / capping / throttling **since boot** | the same **right now** |
| `temperature` | SoC ≥ 70 °C | ≥ 80 °C |
| `units` | — | any failed systemd unit |
| `updates` | a required reboot held back ≥ 48 h | unattended-upgrades not run in 48 h, or **an interrupted dpkg run** |

Every threshold is a variable at the top of the script and can be overridden
in `/etc/drive-backup/health.env`. The most likely ones to need changing:

| Variable | Default | When to change it |
|---|---|---|
| `SYNC_SUCCESS_MARKER` | `=== Sync run finished successfully ===` | you translated the log messages |
| `SYNC_LOG` | `$POOL/logs/drive-backup.log` | your log lives elsewhere |
| `POOL`, `MEMBER_DISKS` | `/mnt/backup`, `/mnt/disk1 /mnt/disk2` | different mount points |
| `COUNT_PENDING` | `1` | set `0` on slow hardware: see below |

### Why `sync` reads a number first, and a sentence only as a fallback

`drive-backup.sh` writes the epoch seconds of its last successful run to
`/etc/drive-backup/state/last-success`, and that is the first thing the
`sync` check reads. Everything below about the log file still applies, but
only as the fallback.

The number exists because the alternative is a translated sentence. On
2026-11-02 a device reported CRITICAL for four days — "last successful run
124 h ago" — while every nightly run had in fact finished in about three
hours. Its `drive-backup.sh` had been replaced with the upstream English
copy a few days earlier, the translated wording was still configured in
`SYNC_SUCCESS_MARKER`, and so the check kept finding the newest *German*
success line, which was the last one the old script had written. Nothing in
the output distinguished that from a backup that really had stopped on the
Wednesday.

Two things came out of it. The stamp, so that the monitor's primary source
cannot be changed by editing prose. And a distinct message for the case
where the marker appears nowhere at all although the log is still being
written: that is now **UNKNOWN** with the name of the setting to look at,
not a confident CRITICAL about a backup that may be running perfectly well.
A check that cannot tell the two apart should say so rather than pick the
frightening one.

A truncated or non-numeric stamp is refused rather than coerced, and the
check falls through to the log — a half-written file must not become a
confident report of a backup last seen in 1970.

### Why `sync` reads the log file, and one rotated generation of it

`scripts/01-setup-os-hardening.sh` reduces SD-card wear, and part of that is
`Storage=volatile` for systemd-journald: the journal lives in RAM and starts
empty after every boot. A check that asks `journalctl` for the last successful
run therefore reports "nothing in 14 days" after an unattended reboot — while
the backup itself is perfectly healthy.

Observed on a real device: the Pi rebooted at 13:00 for a kernel update, and
the check went CRITICAL although the sync had finished successfully at 06:32
the same morning.

`drive-backup.sh` writes its own log to `$POOL/logs/drive-backup.log`, on the
storage pool rather than the SD card, so that file survives reboots. The check
reads it first and falls back to the journal only if the log is missing or
holds no success line. The output names which source it used.

Two details that matter when reading that file: it also carries rclone's
progress output, which contains control characters, so `grep` needs `-a` or it
treats the whole file as binary and silently matches nothing. And the
timestamp is the first 19 characters of the line, in local time.

A third one that only appears once the log is being rotated: `logrotate`
truncates the live file in place (`copytruncate`, because rclone holds it
open for the whole run), so immediately after a rotation the last success
line exists only in `drive-backup.log.1`. The check therefore reads that
generation as well, oldest first so the newest match still wins. Otherwise
the very false alarm described above comes back by a different route — an
empty live log plus a journal wiped by the last reboot, on a device that is
perfectly fine.

### Why `updates` stopped paying 26 seconds for a number nobody acts on

Counting pending updates means asking the apt resolver to simulate a full
`dist-upgrade`. On a desktop that is about a second. On a single-core ARMv6
Pi it was measured at **26 s**, against well under one second for every
other check here. Three rounds on an idle board:

```text
updates=28047ms  storage=429ms  sync=147ms  throttle=113ms  temperature=113ms  units=355ms
```

And that number decides nothing. Look at the table at the top of this page:
`updates` warns on a reboot held back and goes critical on a stopped
automation or an interrupted dpkg run. Pending updates on their own are
normal — the count is context for a human, and no threshold compares
against it.

While the board is idle that is merely wasteful. During a nightly sync it
is harmful: the simulation then competes for the only core with rclone, runs
long enough to exceed `check_by_ssh`'s timeout, and the monitor reports
**UNKNOWN for a device that is working perfectly**. On one real installation
that came to **44 UNKNOWNs and 65 notifications in 28 days** — the largest
single source of alert noise there, from the cheapest possible cause.

So the count now has a deadline, and missing it is not a failure:

| Variable | Default | Effect |
|---|---|---|
| `PENDING_TIMEOUT` | `20` | seconds the apt simulation may take |
| `COUNT_PENDING` | `1` | `0` skips it entirely |
| `APT_SIM_CMD` | `apt-get -s -o Debug::NoLocking=1 dist-upgrade` | the command itself; also what makes this testable |

If the count arrives, nothing changes. If it does not, the check still
answers every question it actually alarms on and says so plainly:

```text
OK - pending count unavailable: apt did not answer within 20s - a busy board, not a fault, unattended-upgrades ran 3 h ago | pending=U
```

`U` is the Nagios placeholder for a value that could not be measured, which
is the honest answer. **On hardware where the simulation is never going to
be cheap, switch it off** rather than letting it time out every run:

```bash
echo 'COUNT_PENDING=0' >> /etc/drive-backup/health.env
```

The check then finishes in milliseconds and still catches everything it is
there for. That is the whole point of the split: what the check *decides*
is read from files and costs nothing, and only the decoration was expensive.

This also closed a quieter bug. The old one-liner piped a failed `apt-get`
straight into `grep -c` and printed **`0 pending`** — "nothing to do", when
the truth was "could not tell". A failed simulation now reports no number
at all.

### Why `updates` looks at dpkg first

If a `dpkg` run is ever interrupted — power loss, out of memory, a reboot in
the middle of an upgrade — `apt-get check` fails from then on. The script
behind the apt timers, `/usr/lib/apt/apt.systemd.daily`, reacts to exactly
that by **exiting with status 0 without doing anything**. The timers keep
firing, systemd records every run as successful, and the device stops
receiving security updates without a single error anywhere.

This was found on a real device of this project after 39 days, and again
eight days after that repair. The check reads `/var/lib/dpkg/status`
directly, because `apt-get check` and `dpkg --audit` only see the problem
when run as root. The fix is one command as root: `dpkg --configure -a`.

Since then the device repairs this itself — `scripts/dpkg-repair.sh` runs
before every update attempt and mails what it did
([`architecture.md`](architecture.md) has the root cause, which turned out
to be the update window overlapping the backup window until the hardware
watchdog reset the board mid-`dpkg`). This check stays, for two reasons.
It is the outside view: if the self-repair itself stops working, or the
device cannot send mail at all, the monitor is what still says so. And it
covers the second half of the same question — not just "is dpkg healthy"
but "did `unattended-upgrades` actually run in the last 48 hours", which a
repair script cannot answer about itself.

## Setup: a forced-command SSH user

The monitoring machine connects over SSH as a dedicated user that can do
nothing except run this script. Replace the placeholders.

On the Pi, as root:

```bash
install -m 755 scripts/health-check.sh /usr/local/bin/health-check.sh

# A user without a password, allowed to read the journal (sync check) and
# to query the firmware (throttle check). Nothing else.
useradd --system --create-home --shell /bin/bash monitor
usermod -a -G systemd-journal,video monitor
passwd -l monitor

install -d -m 700 -o monitor -g monitor /home/monitor/.ssh
# One line: the forced command ignores whatever the client asks to run and
# hands it to the script as $SSH_ORIGINAL_COMMAND, which is matched against
# a fixed list of check names.
echo 'restrict,command="/usr/local/bin/health-check.sh" ssh-ed25519 AAAA...your-monitoring-key... monitor@your-monitoring-host' \
  > /home/monitor/.ssh/authorized_keys
chown monitor:monitor /home/monitor/.ssh/authorized_keys
chmod 600 /home/monitor/.ssh/authorized_keys
```

If you translated the log messages of `drive-backup.sh`, tell the sync check
what a successful run looks like. Since the stamp described above exists this
is no longer load-bearing — but it keeps the fallback honest, and it is what
older installations rely on:

```bash
install -d /etc/drive-backup
echo 'SYNC_SUCCESS_MARKER="=== your translated success line ==="' > /etc/drive-backup/health.env
```

If you ever replace a translated `drive-backup.sh` with the upstream one, or
the other way round, change this line in the same breath. The stamp means
you will no longer get four days of CRITICAL out of forgetting — but the
fallback will be quietly wrong until you do.

From the monitoring machine:

```bash
ssh -i ~/.ssh/pi-monitor monitor@your-pi sync
# OK - last successful run 14 h ago (2026-01-01 06:52) | age=14h;30;54;0
```

## Icinga 2 example

The ITL already ships `by_ssh`:

```text
object Service "backup-sync" {
  host_name = "drive-backup-pi"
  check_command = "by_ssh"
  vars.by_ssh_logname = "monitor"
  vars.by_ssh_identity = "/var/lib/nagios/.ssh/pi-monitor"
  vars.by_ssh_command = "sync"
  check_interval = 30m
  retry_interval = 5m
  max_check_attempts = 3
  vars.by_ssh_timeout = 60
}
```

Use one service per check name. Keep the intervals modest — this is a
single-core ARMv6 board, and `updates` runs an `apt-get` simulation.

### Give the SSH check room, because the board has none

The last three lines of that example are not boilerplate. `check_by_ssh`
defaults to a 10 second timeout, and that is less than this board needs
while it is busy: measured on a Pi 1 during a sync transferring a
multi-gigabyte file, one check over SSH took **8 to 29 seconds**, against
one to two on an idle board. Every check would have gone UNKNOWN while
nothing at all was wrong.

Nicing the sync does not rescue this, and it was the first thing tried —
the numbers are in [`architecture.md`](architecture.md). The cost is not
CPU scheduling, so a generous timeout plus retries is not a workaround for
a missing device-side fix; for this symptom it is the fix.
`systemd/drive-backup.service` still runs the sync at `Nice=5`, for the
different and better reason given there.

### Pick `SYNC_WARN_HOURS` from your own run durations

The `sync` check measures the age of the last *completed* run, because
that is the only point at which success is known. So the age between two
healthy runs is not 24 hours, it is 24 hours plus however much longer one
run took than the one before it. A day with almost nothing to fetch
followed by a day with a multi-gigabyte file is the worst case, and it is
a perfectly healthy pair of runs.

On the device this was built for, runs vary between 35 minutes and about 9
hours, so the honest floor for the warning threshold is roughly
`24 h + (longest run − shortest run)` ≈ 32 h — and the default of 30 h is
therefore too tight *for that device*. Look at your own
`=== Sync run finished successfully ===` lines before trusting the default,
and raise it in `/etc/drive-backup/health.env`:

```bash
echo 'SYNC_WARN_HOURS=36' >> /etc/drive-backup/health.env
```

Leave the critical threshold where it is. The warning is the one that has
to tolerate a long night; "it has not finished for two days" is a real
fault either way, and the dead-man switch catches "it never started at
all" long before either of them.

The same list of durations sets a second threshold, and it is easy to tune
only one of them: the healthchecks.io grace time has to cover an *entire
run*, not the gap between two, because the `/start` signal makes it count
from the beginning of the run. A device fed a large bulk import every few
weeks needs a generous number there permanently -
[`architecture.md`](architecture.md) has that side of it.
