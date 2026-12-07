# Linux Server Health Monitoring & Automated Administration System

![Bash](https://img.shields.io/badge/bash-5.x-4EAA25?logo=gnubash&logoColor=white)
![ShellCheck](https://img.shields.io/badge/ShellCheck-clean-brightgreen)
![Tests](https://img.shields.io/badge/tests-157%20passing-brightgreen)
![License](https://img.shields.io/badge/license-MIT-blue)

A modular, production-oriented server monitoring and administration toolkit
written in Bash. It watches CPU, memory, disks, network, processes, systemd
services and system logs, raises deduplicated alerts (terminal, log, email,
webhook), produces TXT/HTML/CSV health reports and runs verified, rotated
backups with a safe restore procedure. It runs unattended from systemd timers
or cron under an unprivileged account.

```text
# example output
$ ./main.sh --health
==============================================================================
  Server Health Summary - web01
==============================================================================
  Operating system             Ubuntu 24.04.1 LTS
  Kernel                       6.8.0-45-generic
  Uptime                       5 days, 07:52

-- Components
  COMPONENT    STATUS        CHECKS  ISSUES
  CPU          [OK      ]       6  -
  Memory       [OK      ]       6  -
  Disk         [WARNING ]       3  1 issue(s)
  Network      [OK      ]       4  -
  Processes    [OK      ]       5  -
  Services     [OK      ]       6  -
  Logs         [OK      ]      11  -
  Backup       [OK      ]       3  -

-- Issues
  [WARNING ] disk      Filesystem /var (/dev/sda3, ext4) 84.2% used, 15.8 GiB free of 100.0 GiB

-- Overall
  Overall status               WARNING                            [WARNING ]
  Health score                 95/100
```

---

## Table of contents

- [Features](#features)
- [Architecture](#architecture)
- [Supported distributions](#supported-distributions)
- [Dependencies](#dependencies)
- [Installation](#installation)
- [Configuration](#configuration)
- [Usage examples](#usage-examples)
- [Command-line reference](#command-line-reference)
- [Monitoring thresholds](#monitoring-thresholds)
- [Alert configuration](#alert-configuration)
- [Backup and restoration](#backup-and-restoration)
- [Scheduling: systemd and cron](#scheduling-systemd-and-cron)
- [Security considerations](#security-considerations)
- [Testing](#testing)
- [Troubleshooting](#troubleshooting)
- [Screenshots](#screenshots)
- [Future enhancements](#future-enhancements)
- [License](#license)

---

## Features

| Area | What it does |
|------|--------------|
| **CPU** | Utilisation from two `/proc/stat` samples (never a single snapshot), idle / iowait / steal, load average per core, CPU model and topology, **live** top consumers (sampled from `/proc/PID/stat`, not ps lifetime averages), 24 h history |
| **Memory** | Total / used / available / free / cache, utilisation based on `MemAvailable` (with a fallback for old kernels), swap usage, top consumers by RSS, history |
| **Disk** | All real filesystems (virtual ones excluded), type, size / used / available, capacity and inode utilisation, **per-filesystem thresholds**, optional minimum-free-space rule, `timeout` protection against hung NFS mounts, mount points with spaces |
| **Network** | Interfaces from `/proc/net/dev`, state from `/sys/class/net`, RX/TX throughput, totals, addresses, link speed, error and drop ratios, required-interface checks, default gateway and resolvers. **No scanning, no outbound probes** |
| **Processes** | State breakdown, live top CPU / memory consumers, zombie detection with parent identification, per-process CPU / memory limits. **Never kills anything** |
| **Services** | systemd units from `services.conf` with critical/optional levels and distro alternatives (`ssh\|sshd`), host-wide failed units, recovery recommendations, *opt-in* rate-limited auto-restart |
| **Logs** | journald (priority-aware) or classic files, error / warning / critical counts, authentication failures, categorised events (OOM, kernel, disk I/O, service failures, network, hardware), top error sources, **secret redaction**, daily log report |
| **Backup** | tar + gzip, full or incremental (GNU tar snapshots), timestamped names, SHA-256 checksums, integrity verification, chain-aware retention, atomic no-clobber publication, safe restore with confirmation |
| **Alerts** | INFO / WARNING / CRITICAL; terminal, log file, email, webhook; deduplication with cooldown, escalation and recovery notices, hourly cap against flooding, failures never break a run |
| **Reports** | TXT, self-contained colour-coded HTML and CSV with system information, every check, details, recent alerts, backup status and an overall health score; retention |
| **Operations** | Single CLI, Nagios-compatible exit codes, flock-based concurrency control, log rotation, systemd timers (hardened) or cron, installer / uninstaller |

## Architecture

```
linux-server-monitor/
├── main.sh                  CLI entry point (argument validation, locking, dispatch)
├── install.sh / uninstall.sh
├── Makefile                 make help | test | lint | check | install ...
├── config/
│   ├── config.conf          central configuration (parsed, never executed)
│   ├── services.conf        monitored systemd services
│   └── secrets.conf.example webhook URL / token template (mode 600)
├── lib/                     shared libraries
│   ├── common.sh            config loader + validation, result model, UI, locks, init
│   ├── logger.sh            levelled logging, rotation, error counters
│   ├── error_handler.sh     ERR/INT/TERM/EXIT traps, temp files, module isolation
│   ├── validation.sh        whitelisting validators
│   ├── dependency_check.sh  dependency + distribution detection, install hints
│   └── system_info.sh       host facts, /proc sampling helpers
├── scripts/                 modules - each one is independently executable
│   ├── cpu_monitor.sh  memory_monitor.sh  disk_monitor.sh  network_monitor.sh
│   ├── process_monitor.sh  service_monitor.sh  log_analyzer.sh
│   ├── backup.sh  alert_manager.sh  report_generator.sh  health_check.sh
├── systemd/                 hardened service + timer units (monitor, report, backup)
├── cron/monitoring.cron     /etc/cron.d alternative
├── tests/                   14 suites, fixtures and mocks, run_tests.sh
├── docs/                    INSTALLATION, CONFIGURATION, USAGE, ARCHITECTURE, TROUBLESHOOTING
└── logs/ reports/ backups/ data/   runtime data (git-ignored)
```

Every module records its findings through one **result model**
(`component, check, value, status, message`). The terminal output, the health
score, the three report formats and the exit code are all derived from the
same records. Modules run in isolated subshells, so one failing check is
reported as `UNKNOWN` instead of aborting the whole run. See
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the data flow, design
decisions and extension guide.

## Supported distributions

| Distribution | Versions | Family |
|--------------|----------|--------|
| Ubuntu | 22.04, 24.04 (and newer) | debian |
| Debian | 12+ | debian |
| Rocky Linux | 9+ | rhel |
| AlmaLinux | 9+ | rhel |

Other systemd-based distributions generally work; the installer warns but does
not refuse. Development and testing were done on Ubuntu (see
[Known limitations](docs/TROUBLESHOOTING.md#known-limitations)).

## Dependencies

| Group | Commands | Missing means |
|-------|----------|---------------|
| core | `awk sed grep find df ps tar gzip flock mktemp stat sort` | program exits with code 69 and an install command |
| feature | `systemctl journalctl curl crontab ip sha256sum timeout` | only the affected module reports `UNKNOWN` / degrades |
| optional | `jq mail (mailutils / s-nail) bc free top sendmail` | email channel / extras unavailable |

`./main.sh --check-deps` prints the status of every command and a
ready-to-run `apt-get` / `dnf` command for whatever is missing.

```bash
# Debian / Ubuntu
sudo apt-get install -y gawk procps util-linux iproute2 curl cron tar gzip
sudo apt-get install -y jq mailutils bc            # optional
# Rocky / AlmaLinux
sudo dnf install -y gawk procps-ng util-linux iproute curl cronie tar gzip
sudo dnf install -y jq s-nail bc                   # optional
```

## Installation

**Try it in place** (no installation, data stays in the repository):

```bash
git clone https://github.com/<your-account>/linux-server-monitor.git
cd linux-server-monitor
./main.sh --check-deps
./main.sh --health
```

**System installation** (recommended for servers):

```bash
sudo ./install.sh                          # interactive
sudo ./install.sh --scheduler systemd --yes  # unattended, with timers
```

This creates the unprivileged `lsmonitor` account (no login shell, member of
`systemd-journal`/`adm` for read-only log access), installs the code into
`/opt/linux-server-monitor` (root-owned, read-only for the service), data into
`/var/log`, `/var/lib` and `/var/backups` (`linux-server-monitor`), a
`lsm-monitor` command, and - **only after confirmation** - systemd timers or a
cron file. Existing configuration is never overwritten.

**User installation** (no root): `./install.sh` installs into
`~/.local/share/linux-server-monitor` and can add a user crontab entry.

Full details, options and verification steps: [docs/INSTALLATION.md](docs/INSTALLATION.md).
Uninstall with `sudo /opt/linux-server-monitor/uninstall.sh` (data and backups
are kept unless `--purge` / `--purge-backups` are given).

## Configuration

All settings live in [`config/config.conf`](config/config.conf) as
`KEY=VALUE` lines. The file is **parsed, not sourced**: only known keys are
accepted, every value is type-checked, and anything resembling command
substitution (`$(`, `` ` ``, `${`, `;`, `|`) is rejected. Invalid configuration
stops the program with exit code 78 and a list of every problem:

```
$ ./main.sh --config bad.conf --cpu
[ERROR  ] Invalid value for CPU_WARNING_THRESHOLD: '150' (expected percent)
[ERROR  ] DISK_WARNING_THRESHOLD (95) must be lower than DISK_CRITICAL_THRESHOLD (90)
[ERROR  ] Configuration validation failed for /root/bad.conf
```

Key settings:

```ini
CPU_WARNING_THRESHOLD=80        CPU_CRITICAL_THRESHOLD=90
MEMORY_WARNING_THRESHOLD=80     MEMORY_CRITICAL_THRESHOLD=90
DISK_WARNING_THRESHOLD=80       DISK_CRITICAL_THRESHOLD=90
DISK_THRESHOLD_OVERRIDES="/var=85:95 /boot=70:85"
MONITOR_INTERVAL=300
LOG_RETENTION_DAYS=30           REPORT_RETENTION_DAYS=30     BACKUP_RETENTION_DAYS=7
ENABLE_EMAIL_ALERTS=false       ENABLE_WEBHOOK_ALERTS=false
ENABLE_AUTO_RECOVERY=false
BACKUP_SOURCE_DIRS="/etc /home" BACKUP_DESTINATION="./backups"
```

`./main.sh --validate-config` checks a file; `./main.sh --show-config` prints
the effective values (secrets masked). Every key is documented in
[docs/CONFIGURATION.md](docs/CONFIGURATION.md).

## Usage examples

```bash
./main.sh --all                         # every monitoring module, full detail
./main.sh --cpu --memory --verbose      # selected modules, debug output
./main.sh --disk --network
./main.sh --health                      # one-screen scoreboard + score
./main.sh --report                      # TXT + HTML + CSV into REPORT_DIR
./main.sh --report --format html
./main.sh --all --watch                 # repeat every MONITOR_INTERVAL seconds
./main.sh --all --quiet; echo $?        # for scripts: exit code = worst status

./main.sh --backup                      # full or incremental backup
./main.sh --list-backups
./main.sh --verify-backup backups/backup_web01_full_20261207_023000.tar.gz
./main.sh --restore backups/backup_web01_full_20261207_023000.tar.gz --target /srv/restore

./main.sh --cleanup                     # rotation + retention
./main.sh --config /etc/lsm/prod.conf --health

./scripts/disk_monitor.sh               # any module also runs on its own
./scripts/alert_manager.sh --test CRITICAL
```

More scenarios, including integration with Nagios/Icinga and reading
reports: [docs/USAGE.md](docs/USAGE.md).

## Command-line reference

| Option | Description |
|--------|-------------|
| `-a, --all` | cpu, memory, disk, network, process, services, logs |
| `--cpu` `--memory` `--disk` `--network` `--process` `--services` `--logs` | individual modules (combinable) |
| `--health` | aggregated scoreboard and health score |
| `--report` | generate reports (`-f, --format txt,html,csv`) |
| `--backup` | create a backup |
| `--list-backups` / `--verify-backup FILE` | inspect archives |
| `--restore FILE --target DIR [--overwrite] [--yes]` | safe restore |
| `--cleanup` | log rotation, log/report/backup retention, history trimming |
| `--validate-config` / `--show-config` / `--check-deps` | diagnostics |
| `-c, --config FILE` | alternative configuration |
| `-w, --watch` | repeat selected checks every `MONITOR_INTERVAL` |
| `-v, --verbose` / `-q, --quiet` / `--no-color` | output control |
| `-V, --version` / `-h, --help` | information |

**Exit codes**

| Code | Meaning | Code | Meaning |
|------|---------|------|---------|
| 0 | all checks OK | 64 | invalid arguments |
| 1 | at least one WARNING | 69 | required dependency missing |
| 2 | at least one CRITICAL | 70 | internal error |
| 3 | a check could not run (UNKNOWN) | 74 | I/O error (e.g. corrupt archive on restore) |
| | | 75 | another instance holds the lock |
| | | 77 | permission problem (e.g. running as root) |
| | | 78 | invalid configuration |
| | | 130 | interrupted |

Codes 0-3 follow the Nagios plugin convention, so `main.sh --health --quiet`
can be used directly as a check command.

## Monitoring thresholds

| Metric | Warning | Critical | Setting |
|--------|---------|----------|---------|
| CPU utilisation | 80 % | 90 % | `CPU_*_THRESHOLD` |
| Load average (5 min) per core | 1.0 | 2.0 | `LOAD_*_PER_CORE` |
| I/O wait | 20 % | 40 % | `CPU_IOWAIT_*_THRESHOLD` |
| Memory utilisation | 80 % | 90 % | `MEMORY_*_THRESHOLD` |
| Swap utilisation | 50 % | 80 % | `SWAP_*_THRESHOLD` |
| Filesystem capacity | 80 % | 90 % | `DISK_*_THRESHOLD`, `DISK_THRESHOLD_OVERRIDES` |
| Inode utilisation | 80 % | 90 % | `INODE_*_THRESHOLD` |
| Interface errors / drops | 1 % | 5 % | `NETWORK_ERROR_*_THRESHOLD` |
| Zombie processes | 5 | 20 | `ZOMBIE_*_THRESHOLD` |
| Single process | ≥ 90 % CPU or ≥ 30 % RAM => WARNING | | `PROCESS_*_THRESHOLD` |
| Error log messages / window | 100 | 500 | `LOG_ERROR_*_THRESHOLD` |
| Authentication failures / window | 10 | 50 | `AUTH_FAILURE_*_THRESHOLD` |
| Last successful backup | older than 26 h => WARNING | failed => CRITICAL | `BACKUP_MAX_AGE_HOURS` |

A value **equal to** a threshold triggers it. Warning must be lower than
critical; the validator enforces this.

## Alert configuration

```ini
ENABLE_TERMINAL_ALERTS=true          # coloured ">> ALERT" lines (interactive runs)
ENABLE_LOG_ALERTS=true               # LOG_DIR/alerts.log
ENABLE_EMAIL_ALERTS=true
ALERT_EMAIL_TO="ops@example.com oncall@example.com"
ENABLE_WEBHOOK_ALERTS=true
ALERT_COOLDOWN_SECONDS=3600          # repeat an unchanged alert at most hourly
ALERT_MAX_NOTIFICATIONS_PER_HOUR=20  # flood protection for email/webhook
ALERT_NOTIFY_MIN_SEVERITY=WARNING
ALERT_NOTIFY_RECOVERY=true           # send "RESOLVED" when a condition clears
```

* **Deduplication** - each condition has a key (e.g. `disk:usage:/var`). The
  first occurrence is notified; repeats are suppressed until the cooldown
  passes, the severity changes (escalation / de-escalation) or the condition
  recovers.
* **Email** uses the local MTA via `mail` (mailutils / s-nail) or `sendmail`.
  No SMTP passwords are stored by this project.
* **Webhooks** post JSON with a `text` field (Slack/Mattermost compatible) plus
  `severity`, `host`, `component`, `message`, `timestamp`. The URL and the
  optional bearer token come from `LSM_WEBHOOK_URL` / `LSM_WEBHOOK_TOKEN` or a
  mode-600 `config/secrets.conf`; they are handed to curl on stdin and never
  appear in the process list.
* **Failures** (MTA down, webhook timeout) are logged to `errors.log`; the
  alert is still recorded in `alerts.log` and the run continues.

Test the channels with `./scripts/alert_manager.sh --test WARNING`; list
active alerts with `--status`.

## Backup and restoration

* Archives: `backup_<host>_<full|incr>_<YYYYmmdd_HHMMSS>.tar.gz` plus a
  `.sha256` file, mode 600, in a mode-700 directory.
* `BACKUP_MODE=incremental` uses GNU tar snapshots and starts a new full
  backup every `BACKUP_FULL_INTERVAL_DAYS` or whenever the source list changes.
* Each archive is written to a hidden `.partial` file, verified (gzip, tar
  structure) and then published with an atomic hard link, so **an existing
  archive can never be overwritten** and a crash never leaves a half-written
  archive under a valid name.
* Retention removes **whole chains** (a full backup plus its incrementals)
  older than `BACKUP_RETENTION_DAYS`; the newest chain is always kept, and
  files that do not match the naming scheme are never touched.
* Sources are only read. Unreadable files are skipped and reported (the run
  ends as WARNING) instead of aborting.

**Restore procedure**

```bash
./main.sh --list-backups
./main.sh --verify-backup /var/backups/linux-server-monitor/backup_web01_full_20261207_023000.tar.gz
./main.sh --restore /var/backups/linux-server-monitor/backup_web01_full_20261207_023000.tar.gz \
          --target /srv/restore
# RESTORE SUMMARY ... Type RESTORE to proceed: RESTORE
diff -r /srv/restore/etc/nginx /etc/nginx    # inspect, then copy what you need
```

Before extracting, the restore verifies the checksum and archive structure and
rejects archives containing absolute or `..` paths. It also refuses system
directories (`/`, `/etc`, `/usr`, ...) as targets, refuses non-empty targets
unless `--overwrite` is given, and requires the administrator to type
`RESTORE`. `--yes` exists for automation and must be passed explicitly. For
incremental chains, restore the full archive first, then each incremental in
order with `--overwrite`.

## Scheduling: systemd and cron

The installer can set up either (never both, never without confirmation).

**systemd timers** (recommended):

| Unit | Schedule | Runs |
|------|----------|------|
| `linux-server-monitor.timer` | every `MONITOR_INTERVAL` (default 5 min) | `main.sh --all --quiet` |
| `linux-server-monitor-report.timer` | daily 06:00 | `main.sh --report --cleanup --quiet` |
| `linux-server-monitor-backup.timer` | daily 02:30 | `main.sh --backup --quiet` |

The services run as `lsmonitor` with `ProtectSystem=strict`,
`NoNewPrivileges`, an empty capability set and write access only to the data
directories. The backup service receives exactly one capability,
`CAP_DAC_READ_SEARCH`, so it can read `/etc/shadow` & co. without being root.

```bash
systemctl list-timers 'linux-server-monitor*'
journalctl -u linux-server-monitor.service -n 50
sudo systemctl start linux-server-monitor-report.service   # run now
```

**cron**: [`cron/monitoring.cron`](cron/monitoring.cron) is installed as
`/etc/cron.d/linux-server-monitor` (or as a marked block in a user crontab).
Overlaps are impossible either way: every run takes an `flock` lock and a run
that finds it held exits with code 75.

## Security considerations

* **Least privilege** - refuses to run as root unless `ALLOW_ROOT=true`; the
  installer creates a dedicated no-login account; systemd units are hardened.
* **No code execution from configuration** - whitelisted `KEY=VALUE` parser,
  type validation, rejection of substitution syntax; no `eval` anywhere.
* **Config file checks** - world-writable files or files owned by other users
  are refused; `secrets.conf` must be mode 600/400.
* **Secrets** - never hard-coded, never logged, masked in `--show-config`,
  passed to curl via stdin; log samples in reports are redacted (passwords,
  tokens, API keys, bearer/basic credentials, URL credentials, JWTs, long hex
  keys).
* **Safe files** - `umask 027`, private per-run temp directory (`mktemp`,
  mode 700) removed by an EXIT trap even on Ctrl+C; atomic writes via temp +
  `mv`; backups mode 600.
* **Safe deletion** - retention only deletes files matching strict name
  patterns inside the configured directories; uninstall removes only files it
  recorded at install time.
* **Input validation** - CLI paths, service names, interface names, URLs and
  e-mail addresses are validated with whitelists; HTML output is escaped; CSV
  cells are protected against formula injection.
* **Read-only monitoring** - no process is ever killed; services are restarted
  only when auto-recovery is explicitly enabled per service, within a budget.
* **Signals and locks** - INT/TERM/HUP handled, locks released, exit codes
  meaningful.

## Testing

```bash
make test          # 14 suites, 157 tests (≈2-3 minutes)
make lint          # ShellCheck every script
make syntax        # bash -n every script
make check         # all of the above
tests/run_tests.sh backup cpu   # selected suites
```

The suites cover normal and high CPU / memory, low disk space and inode
exhaustion, per-filesystem thresholds, network errors and down interfaces,
zombies, inactive / failed / missing services and auto-recovery budgets, log
categorisation and secret redaction, backup creation, corruption / truncation
/ checksum tampering, no-overwrite, chain-aware retention and every restore
safeguard, alert deduplication / escalation / rate limiting / channel
failures, invalid configuration and command injection attempts, invalid CLI
arguments, concurrent execution, lock timeouts, SIGINT cleanup, missing
dependencies, report escaping, and install/uninstall round trips.

Tests run in private temporary directories with their own configuration;
`/proc`, `df`, `systemctl`, `mail` and `curl` are mocked where needed. Nothing
on the host is modified, signalled or contacted.

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `Refusing to run as root` | run as the service user (`sudo -u lsmonitor lsm-monitor --health`) or set `ALLOW_ROOT=true` |
| exit 75 / `Another monitoring run is in progress` | a run is active; set `LOCK_TIMEOUT=60` to wait instead |
| Logs: `only that user's journal is visible` | `sudo usermod -aG systemd-journal <user>` |
| Backup: `file(s) skipped` | the account cannot read some files; use the systemd backup unit (CAP_DAC_READ_SEARCH) |
| Email not delivered | `./scripts/alert_manager.sh --test CRITICAL`, then check `logs/errors.log` and the MTA |
| Service listed as not installed | edit `config/services.conf` (alternatives like `ssh\|sshd` are supported) |

More in [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

## Screenshots

> Add your own captures to `docs/images/` and link them here.

| View | Command |
|------|---------|
| Health scoreboard | `./main.sh --health` |
| Full module output | `./main.sh --all` |
| HTML report (colour-coded cards and tables) | `./main.sh --report --format html`, open `reports/report_latest.html` |
| Backup and restore | `./main.sh --backup`, `./main.sh --restore ... --target /srv/restore` |

## Future enhancements

* Prometheus textfile-collector / OpenMetrics export of the result model
* SMART disk health and RAID (mdadm) status modules
* TLS certificate expiry and listening-port inventory checks (local only)
* Remote backup targets (rsync/SSH, S3-compatible) and GPG encryption
* Per-check alert routing (different recipients per component)
* Trend-based alerts (e.g. disk full ETA from history)
* Packaging as `.deb` / `.rpm` (the installer's `--destdir` mode is ready for it)

## License

[MIT](LICENSE)
