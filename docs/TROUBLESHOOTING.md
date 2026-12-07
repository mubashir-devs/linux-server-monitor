# Troubleshooting

Start with these three commands; they explain most problems:

```bash
./main.sh --check-deps          # missing commands + install command
./main.sh --validate-config     # configuration errors (all at once)
./main.sh --health --verbose    # debug output, including per-module failures
```

Logs: `LOG_DIR/lsm.log` (everything), `LOG_DIR/errors.log` (errors and the
stderr of failed external commands), `LOG_DIR/alerts.log` (alerts).
For scheduled runs: `journalctl -u 'linux-server-monitor*' -n 100`.

## Exit codes

| Code | Meaning | What to do |
|------|---------|------------|
| 1 / 2 | WARNING / CRITICAL findings | normal monitoring result - read the output or report |
| 3 | UNKNOWN - a check could not run | `--verbose`; see "module failed" below |
| 64 | invalid command line | `--help` |
| 69 | core dependency missing | run the printed install command |
| 74 | I/O problem (e.g. restore of a corrupt archive) | verify the archive, check disk space |
| 75 | another run holds the lock | wait, or set `LOCK_TIMEOUT` |
| 77 | permission problem | see "Refusing to run as root" / directory permissions |
| 78 | invalid configuration | fix the listed keys |
| 130 | interrupted (Ctrl+C) | - |

## Common problems

### `Refusing to run as root`
Least privilege is the default. Run as the service account
(`sudo -u lsmonitor lsm-monitor ...`) or, if you really need root (for
example a one-off full `/etc` backup from cron), set `ALLOW_ROOT=true`. Files
created by root in the data directories may afterwards be unwritable for the
service account; fix with
`sudo chown -R lsmonitor: /var/log/linux-server-monitor /var/lib/linux-server-monitor`.

### `Directory ... is not writable` / exit 77
The account running the command cannot write `LOG_DIR`, `STATE_DIR` or
`REPORT_DIR`. After a system install use the service account, or point the
paths in a personal config at writable locations.

### `Another monitoring run is in progress` (exit 75)
A run (often the timer) is active. Lock files live in `STATE_DIR/locks/`;
`monitor.lock.pid` shows the holder. Locks are kernel `flock`s: they are
released automatically when the process ends, so a stale lock file is harmless
and must not be deleted while a run is active.

### `Configuration validation failed` (exit 78)
All problems are listed. Typical causes: threshold outside 0-100, warning ≥
critical, unquoted list with special characters, `http://` webhook,
`ENABLE_EMAIL_ALERTS=true` without `ALERT_EMAIL_TO`, a world-writable config
file (`chmod 640 config/config.conf`).

### `Module X failed with exit code N` / component UNKNOWN
A command inside the module failed unexpectedly. Run the module directly with
debug output, e.g. `./scripts/disk_monitor.sh --verbose`; the log shows the
failing command, file and line (`Command failed (exit 1) in disk_collect() at
disk_monitor.sh:123: ...`).

### Log analysis sees only a few lines / "limited visibility"
The account cannot read the system journal. Add it to `systemd-journal`
(`sudo usermod -aG systemd-journal lsmonitor`; re-login or restart the timer).
In files mode, unreadable files are listed in the log.

### Services reported as "not installed"
Unit names differ between distributions (`ssh`/`sshd`, `cron`/`crond`,
`chrony`/`chronyd`). Use alternatives in `services.conf` (`ssh|sshd`) or remove
services that the host does not run.

### Backups end with WARNING "file(s) skipped"
The account could not read some files (e.g. `/etc/shadow`) or files changed
while being read. Use the systemd backup timer (it grants
`CAP_DAC_READ_SEARCH`) or exclude those paths. The skipped paths are in
`lsm.log`.

### `Only N MiB free at ... (BACKUP_MIN_FREE_MB=...)`
Free space or lower `BACKUP_RETENTION_DAYS` / `BACKUP_MIN_FREE_MB`, then
`./main.sh --cleanup`.

### Archive fails verification
`gzip integrity test failed` or `checksum mismatch` means the archive is
corrupt or was modified - do not restore it; use an older archive and check
the storage (`dmesg`, SMART). `./scripts/backup.sh --verify-all` checks all.

### Email alerts not delivered
1. `./scripts/alert_manager.sh --test CRITICAL`
2. `errors.log`: "neither 'mail' nor 'sendmail' is installed" → install
   `mailutils` (Debian/Ubuntu) or `s-nail` (RHEL family).
3. Test the MTA itself: `echo test | mail -s test you@example.com`; check
   `/var/log/mail.log` or `journalctl -u postfix`.
4. Notifications may be deduplicated (cooldown) or capped
   (`ALERT_MAX_NOTIFICATIONS_PER_HOUR`); `alert_manager.sh --status` shows the
   active state, `--reset --yes` clears it.

### Webhook alerts not delivered
`errors.log` contains curl's message (`HTTP 404`, timeout, TLS). Check that
`secrets.conf` is mode 600 and owned by the running account or root - an
insecure file is ignored with an explicit error.

### Timer does not run
```bash
systemctl list-timers 'linux-server-monitor*'
systemctl status linux-server-monitor.service
journalctl -u linux-server-monitor.service -n 50
```
Exit codes 1-3 are declared as success (`SuccessExitStatus`), so a WARNING does
not mark the unit failed. If paths were changed after installation, re-run the
installer to re-render the unit files.

### Auto-recovery does not restart a service
Check: `ENABLE_AUTO_RECOVERY=true`, `yes` in the third column of
`services.conf`, privileges (root or a sudoers rule; `NoNewPrivileges=yes` in
the timer unit blocks sudo), and the attempt budget
(`STATE_DIR/recovery.state`).

### Colours look broken
Use `--no-color`, `USE_COLOR=never` or `NO_COLOR=1`.

## Known limitations

* **Tested platform**: development and the automated test-suite ran on Ubuntu
  (Bash 5.3, GNU coreutils/tar, procps-ng, systemd). Debian, Rocky Linux and
  AlmaLinux are supported by design (package mapping, `/var/log/secure`,
  `crond`/`sshd` alternatives) but were not exercised on real hosts.
* Requires GNU userland (`tar --listed-incremental`, `df -B1`, `stat -c`,
  `sed -E`); BusyBox/Alpine and non-Linux systems are not supported.
* Containers without systemd: the services module reports UNKNOWN and log
  analysis falls back to files.
* Per-process CPU values for processes started during the sample window are
  not shown (they have no first sample).
* Incremental restore does not replay deletions (files deleted between
  backups reappear); this is intentional to avoid deleting files in the target.
* Inode checks are skipped for filesystems that do not report inodes (btrfs,
  vfat, some network filesystems).
* Email delivery relies on a locally configured MTA; SMTP authentication is
  out of scope by design (no stored passwords).
