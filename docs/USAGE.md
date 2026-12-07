# Usage guide

`main.sh` is the single entry point (installed as `lsm-monitor`). Every module
in `scripts/` can also be executed directly with `--config`, `--verbose`,
`--quiet` and `--no-color`.

## Interactive checks

```bash
./main.sh --all                   # every monitoring module with full detail
./main.sh --cpu                   # CPU only
./main.sh --memory --disk         # combine modules (each runs once)
./main.sh --services --verbose    # debug lines on the console
./main.sh --health                # compact scoreboard and health score
```

Each run ends with a one-line summary and exits with the worst status:

```
[WARNING ] Overall: WARNING  (critical 0, warning 1, unknown 0)  log: /var/log/linux-server-monitor/lsm.log
```

Alerts raised during an interactive run are printed as they happen:

```
>> ALERT CRITICAL disk: Filesystem / (/dev/sda2, ext4) 95.0% used, 4.7 GiB free of 93.1 GiB (warning 80%, critical 90%)
```

### What each module shows

| Module | Output |
|--------|--------|
| `--cpu` | model, logical CPUs/sockets, usage, idle, iowait, steal, load averages and per-core load, 24 h history (samples, avg/min/max), live top CPU processes |
| `--memory` | total/used/available/free, buffers/cache, utilisation, swap, 24 h history, top processes by RSS |
| `--disk` | table of filesystems: type, size, used, available, use %, inode %, status |
| `--network` | per interface: state, speed, RX/TX rate and totals, errors, drops, addresses; default gateway, DNS resolvers |
| `--process` | totals by state, zombies, running processes, top CPU (live) and memory, processes above limits |
| `--services` | table of configured units (state, sub-state, enabled, restarts), failed units on the host, recovery commands |
| `--logs` | counts (errors, warnings, critical, auth failures), events by category, top error sources, redacted samples; writes the daily log report |

## Watch mode

```bash
./main.sh --all --watch           # repeat every MONITOR_INTERVAL seconds
./main.sh --health --watch
```

Stop with Ctrl+C (exit code 130; temporary files are removed).

## Reports

```bash
./main.sh --report                      # formats from REPORT_FORMATS
./main.sh --report --format html,csv
./main.sh --all --report                # interactive output + reports, one collection
```

Files: `REPORT_DIR/report_<host>_<YYYYmmdd_HHMMSS>.{txt,html,csv}` plus
`report_latest.<ext>` symlinks. The HTML report is self-contained (inline
CSS, no external resources) and can be mailed or published as is:

* summary cards with the overall status, health score and each component
* system information (host, OS, kernel, architecture, uptime, CPU)
* one colour-coded table per component (OK green, WARNING amber, CRITICAL red,
  UNKNOWN grey, INFO blue) with collapsible details
* recent WARNING/CRITICAL alerts

CSV columns: `timestamp,hostname,component,check,value,status,message` - one
row per check plus an `overall,health_score` row, ready for spreadsheets or a
SIEM import.

Health score: `100 − 15×CRITICAL − 5×WARNING − 2×UNKNOWN` (minimum 0).

## Backups

```bash
./main.sh --backup                              # create
./main.sh --list-backups                        # list with type, size, date, checksum
./main.sh --verify-backup FILE                  # gzip + tar + SHA-256
./scripts/backup.sh --verify-all                # every archive
./scripts/backup.sh --cleanup                   # apply retention now
```

### Restore

```bash
./main.sh --restore /var/backups/linux-server-monitor/backup_web01_full_20261207_023000.tar.gz \
          --target /srv/restore
```

```
RESTORE SUMMARY
  Archive   : /var/backups/linux-server-monitor/backup_web01_full_20261207_023000.tar.gz
  Integrity : OK (gzip, tar structure and SHA-256 verified)
  Entries   : 1834
  Target    : /srv/restore
  Overwrite : false

Type RESTORE to proceed: RESTORE
[OK      ]  Restore completed into /srv/restore
```

Files are restored with their original relative paths
(`/srv/restore/etc/nginx/nginx.conf`). Compare and copy what you need:

```bash
diff -ru /srv/restore/etc/nginx /etc/nginx
sudo cp -a /srv/restore/etc/nginx/nginx.conf /etc/nginx/nginx.conf
```

Incremental chain: restore the `full` archive into an empty directory, then
each `incr` archive of that chain in chronological order with `--overwrite`.

Restore safeguards: checksum/structure verification, rejection of absolute
and `..` member paths, refusal of system directories and non-empty targets,
typed confirmation (or explicit `--yes` for automation), `--keep-old-files`
unless `--overwrite`, ownership kept only when running as root.

## Alerts

```bash
./scripts/alert_manager.sh --test WARNING     # exercise every enabled channel
./scripts/alert_manager.sh --status           # active (unresolved) alerts
./scripts/alert_manager.sh --reset --yes      # clear deduplication state
tail -f /var/log/linux-server-monitor/alerts.log
```

## Maintenance

```bash
./main.sh --cleanup        # rotate logs, delete old rotated logs, reports, backup chains; trim history
./main.sh --show-config    # effective configuration
./main.sh --check-deps     # dependency report with install command
```

## Running as the service account

After a system installation the data directories belong to `lsmonitor`, and
the program refuses to run as root by default. Run manual checks as that
account:

```bash
sudo -u lsmonitor lsm-monitor --health
```

## Scripting and integration

Exit codes 0/1/2/3 follow the Nagios plugin convention:

```bash
lsm-monitor --health --quiet
# HEALTH WARNING score=95 critical=0 warning=1 unknown=0
echo $?   # 1
```

* Nagios/Icinga: use `lsm-monitor --health --quiet` (or a single module such
  as `--disk --quiet`) as the check command.
* Shell scripts: `if ! lsm-monitor --disk --quiet; then ...; fi`.
* Data pipelines: read `report_latest.csv` or the history CSVs in
  `STATE_DIR/history/` (`cpu.csv`, `memory.csv`).

## Standalone modules

```bash
./scripts/cpu_monitor.sh --config config/config.conf
./scripts/disk_monitor.sh --quiet; echo $?
./scripts/health_check.sh
./scripts/report_generator.sh --format html
./scripts/backup.sh --restore FILE --target DIR
```
