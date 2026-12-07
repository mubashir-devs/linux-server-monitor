# Configuration reference

Configuration file: `config/config.conf` (or `--config FILE`).

## How the file is read

* Format: `KEY=VALUE`, one per line; `#` starts a comment; values may be
  wrapped in `"double"` or `'single'` quotes (needed for lists with spaces).
* The file is **parsed, never sourced or evaluated**. Only the keys listed
  below are accepted; unknown keys produce a warning and are ignored.
* Values containing `$(`, `` ` ``, `${`, `;` or `|` are rejected.
* Every value is type-checked and threshold pairs must satisfy
  `WARNING < CRITICAL`. Any error stops the program with exit code **78**, and
  all problems are listed at once.
* The file must not be world-writable and must be owned by root or the user
  running the monitor.
* Relative paths are resolved against the installation directory.
* `yes/no/on/off/1/0` are accepted for booleans and normalised to `true/false`.

```bash
./main.sh --validate-config                 # check
./main.sh --show-config                     # effective values (secrets masked)
./main.sh --config /path/other.conf --health
```

## General

| Key | Default | Type | Description |
|-----|---------|------|-------------|
| `LOG_DIR` | `./logs` | path | `lsm.log`, `errors.log`, `alerts.log` |
| `REPORT_DIR` | `./reports` | path | reports and `logs/log_report_*.txt` |
| `STATE_DIR` | `./data` | path | history CSVs, alert state, locks, backup state |
| `LOG_LEVEL` | `INFO` | DEBUG/INFO/WARNING/ERROR | minimum level written to `lsm.log` |
| `LOG_MAX_SIZE_KB` | `1024` | int > 0 | rotate a log file above this size |
| `LOG_ROTATE_COUNT` | `5` | int > 0 | gzip generations kept |
| `LOG_RETENTION_DAYS` | `30` | int > 0 | rotated logs older than this are deleted by `--cleanup` |
| `REPORT_RETENTION_DAYS` | `30` | int > 0 | report retention |
| `BACKUP_RETENTION_DAYS` | `7` | int > 0 | backup chain retention |
| `HISTORY_MAX_ENTRIES` | `10000` | int > 0 | rows kept per history CSV |
| `MONITOR_INTERVAL` | `300` | int ≥ 30 | seconds between scheduled / `--watch` runs |
| `LOCK_TIMEOUT` | `0` | int ≥ 0 | wait this long for a running instance (0 = exit 75 immediately) |
| `USE_COLOR` | `auto` | auto/always/never | terminal colours (`NO_COLOR` is honoured) |
| `TOP_PROCESS_COUNT` | `5` | int > 0 | rows in top-process tables |
| `ALLOW_ROOT` | `false` | bool | allow running as root (discouraged) |

## CPU

| Key | Default | Description |
|-----|---------|-------------|
| `CPU_WARNING_THRESHOLD` / `CPU_CRITICAL_THRESHOLD` | 80 / 90 | utilisation % |
| `CPU_SAMPLE_SECONDS` | 2 | measurement window (1-60 s) |
| `LOAD_WARNING_PER_CORE` / `LOAD_CRITICAL_PER_CORE` | 1.0 / 2.0 | 5-minute load average ÷ logical CPUs |
| `CPU_IOWAIT_WARNING_THRESHOLD` / `CPU_IOWAIT_CRITICAL_THRESHOLD` | 20 / 40 | I/O wait % |

## Memory

| Key | Default | Description |
|-----|---------|-------------|
| `MEMORY_WARNING_THRESHOLD` / `MEMORY_CRITICAL_THRESHOLD` | 80 / 90 | (MemTotal − MemAvailable) ÷ MemTotal |
| `SWAP_WARNING_THRESHOLD` / `SWAP_CRITICAL_THRESHOLD` | 50 / 80 | swap usage %; hosts without swap report INFO |

## Disk

| Key | Default | Description |
|-----|---------|-------------|
| `DISK_WARNING_THRESHOLD` / `DISK_CRITICAL_THRESHOLD` | 80 / 90 | capacity %, used ÷ (used + available) like `df` |
| `INODE_WARNING_THRESHOLD` / `INODE_CRITICAL_THRESHOLD` | 80 / 90 | inode % (filesystems without inodes, e.g. vfat/btrfs, are skipped) |
| `DISK_EXCLUDE_FSTYPES` | tmpfs devtmpfs squashfs overlay … | filesystem types never checked |
| `DISK_EXCLUDE_MOUNTS` | `/snap /run /sys /proc /dev` | mount points and everything below them |
| `DISK_THRESHOLD_OVERRIDES` | empty | per-filesystem `MOUNT=WARN:CRIT`, e.g. `"/var=85:95 /boot=70:85"` |
| `DISK_MIN_FREE_MB` | 0 | additionally warn when free space < N MiB (0 = off) |
| `DISK_COMMAND_TIMEOUT` | 30 | `df` timeout (protects against hung NFS) |

## Network

| Key | Default | Description |
|-----|---------|-------------|
| `NETWORK_SAMPLE_SECONDS` | 1 | throughput measurement window |
| `NETWORK_IGNORE_INTERFACES` | `lo docker* veth* br-* virbr* vnet* tap* tun* cni* flannel* cali*` | glob patterns ignored entirely |
| `NETWORK_REQUIRED_INTERFACES` | empty | interfaces that must exist and be up (CRITICAL otherwise); others going down are INFO |
| `NETWORK_ERROR_WARNING_THRESHOLD` / `..._CRITICAL_...` | 1 / 5 | % of packets with errors, and separately % dropped |

## Processes

| Key | Default | Description |
|-----|---------|-------------|
| `PROCESS_SAMPLE_SECONDS` | 1 | live CPU sampling window |
| `PROCESS_CPU_THRESHOLD` | 90 | flag a process above this % of one core |
| `PROCESS_MEMORY_THRESHOLD` | 30 | flag a process above this % of RAM |
| `ZOMBIE_WARNING_THRESHOLD` / `ZOMBIE_CRITICAL_THRESHOLD` | 5 / 20 | zombie count (fewer zombies are INFO) |

Processes are never signalled or terminated.

## Services

| Key | Default | Description |
|-----|---------|-------------|
| `SERVICES_CONFIG` | `./config/services.conf` | list of monitored units |
| `ENABLE_AUTO_RECOVERY` | false | master switch for automatic restarts |
| `AUTO_RECOVERY_MAX_ATTEMPTS` | 3 | restarts per service within the window |
| `AUTO_RECOVERY_WINDOW` | 3600 | seconds |

### services.conf

```
# NAME[|ALT...]          CRITICALITY   AUTO_RESTART
ssh|sshd                 critical      no
cron|crond               critical      no
nginx                    critical      yes
rsyslog                  optional      no
```

* `critical`: inactive/failed => CRITICAL; `optional` => WARNING.
* A unit that is not installed => WARNING (fix the list).
* `.service` is appended when the name has no suffix (`docker.socket` works).
* Invalid lines are reported and ignored.

### Auto-recovery

A restart happens only when **all** of these are true: `ENABLE_AUTO_RECOVERY=true`,
the service line says `yes`, the unit is `inactive` or `failed`, and the
attempt budget is not exhausted. Restarts need privileges: root, or a narrow
sudoers rule for the monitoring account, for example
`/etc/sudoers.d/lsmonitor`:

```
lsmonitor ALL=(root) NOPASSWD: /usr/bin/systemctl restart nginx.service
```

`sudo -n` is used, so a missing rule fails immediately instead of prompting.
The shipped monitoring unit sets `NoNewPrivileges=yes`, which blocks sudo; to
use auto-recovery from the timer, create an override
(`systemctl edit linux-server-monitor.service`) with `NoNewPrivileges=no`, or
run that service as root with `ALLOW_ROOT=true` - both widen privileges, so
decide deliberately.

## Log analysis

| Key | Default | Description |
|-----|---------|-------------|
| `LOG_SOURCE` | auto | `journal`, `files` or `auto` (journal when systemd runs) |
| `LOG_ANALYSIS_HOURS` | 24 | journal time window |
| `LOG_FILES` | `/var/log/syslog /var/log/messages /var/log/auth.log /var/log/secure /var/log/kern.log` | files mode; missing files are ignored, unreadable ones skipped and reported |
| `LOG_MAX_LINES` | 50000 | lines read from the end of each file |
| `LOG_SAMPLE_COUNT` | 5 | redacted example lines per category (0 = none) |
| `LOG_ERROR_WARNING_THRESHOLD` / `..._CRITICAL_...` | 100 / 500 | error-level messages in the window |
| `AUTH_FAILURE_WARNING_THRESHOLD` / `..._CRITICAL_...` | 10 / 50 | authentication failures |

Event categories and their status when found: disk I/O, kernel (panic, oops,
segfault, soft lockup, hung task) and hardware => CRITICAL; OOM and service
failures => WARNING; network link events => INFO.

Full journal visibility needs root or membership in `systemd-journal`/`adm`
(the installer adds the service account). Otherwise only the user's own
journal is visible and a warning explains how to fix it.

## Backup

| Key | Default | Description |
|-----|---------|-------------|
| `BACKUP_SOURCE_DIRS` | `/etc /home` | absolute, normalised paths; `/` is not allowed |
| `BACKUP_DESTINATION` | `./backups` | created with mode 700; automatically excluded from the archive |
| `BACKUP_MODE` | full | `full` or `incremental` |
| `BACKUP_FULL_INTERVAL_DAYS` | 7 | incremental mode: start a new chain every N days |
| `BACKUP_EXCLUDE_PATTERNS` | `*.tmp *.swp */.cache/*` | GNU tar `--exclude` patterns |
| `BACKUP_COMPRESSION_LEVEL` | 6 | gzip 1-9 |
| `BACKUP_MIN_FREE_MB` | 1024 | refuse to start with less free space at the destination |
| `BACKUP_MAX_AGE_HOURS` | 26 | health check warns when the last success is older |
| `BACKUP_ONE_FILE_SYSTEM` | true | do not cross mount points inside sources |

## Alerts

| Key | Default | Description |
|-----|---------|-------------|
| `ENABLE_TERMINAL_ALERTS` | true | `>> ALERT` lines on stderr (not in `--quiet`) |
| `ENABLE_LOG_ALERTS` | true | `LOG_DIR/alerts.log` (`time|severity|host|component|message`) |
| `ENABLE_EMAIL_ALERTS` | false | needs `ALERT_EMAIL_TO` and `mail` or `sendmail` |
| `ALERT_EMAIL_TO` | empty | space-separated recipients |
| `ALERT_EMAIL_FROM` | empty | optional sender (`mail -r`) |
| `ALERT_EMAIL_SUBJECT_PREFIX` | `[LSM]` | subject prefix |
| `ENABLE_WEBHOOK_ALERTS` | false | JSON POST via curl |
| `WEBHOOK_URL` | empty | prefer `LSM_WEBHOOK_URL` or `secrets.conf` |
| `WEBHOOK_TIMEOUT` | 10 | seconds (2 retries) |
| `WEBHOOK_ALLOW_HTTP` | false | allow plain `http://` |
| `SECRETS_FILE` | `./config/secrets.conf` | protected secrets file |
| `ALERT_COOLDOWN_SECONDS` | 3600 | re-notify an unchanged condition after this |
| `ALERT_MAX_NOTIFICATIONS_PER_HOUR` | 20 | cap for email/webhook (log channel is never capped) |
| `ALERT_NOTIFY_MIN_SEVERITY` | WARNING | lowest severity sent by email/webhook |
| `ALERT_NOTIFY_RECOVERY` | true | send RESOLVED notices |

### Secrets

```bash
cp config/secrets.conf.example config/secrets.conf
chmod 600 config/secrets.conf          # refused otherwise
$EDITOR config/secrets.conf            # WEBHOOK_URL=..., WEBHOOK_AUTH_TOKEN=...
```

or, for a systemd service, an override with
`Environment=LSM_WEBHOOK_URL=...` placed in a root-only drop-in. Secrets are
never logged and are handed to curl through stdin.

Webhook payload:

```json
{"text":"[CRITICAL] web01 disk: Filesystem / 95% used ...","severity":"CRITICAL",
 "host":"web01","component":"disk","message":"Filesystem / 95% used ...",
 "timestamp":"2026-12-07T10:00:00+0000","source":"linux-server-monitor"}
```

## Reports

| Key | Default | Description |
|-----|---------|-------------|
| `REPORT_FORMATS` | `txt html csv` | default formats for `--report` |
| `REPORT_RECENT_EVENTS` | 20 | alerts listed in the "recent events" section |

## Environment variables

| Variable | Purpose |
|----------|---------|
| `LSM_WEBHOOK_URL`, `LSM_WEBHOOK_TOKEN` | webhook credentials (override secrets file) |
| `NO_COLOR` | disable colours |
| `TMPDIR` | location of the private per-run temporary directory |
