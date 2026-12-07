# Architecture

## Goals

1. **Modular** - one responsibility per file; every module runs on its own.
2. **Safe by default** - read-only monitoring, no code execution from
   configuration, least privilege, nothing destructive without confirmation.
3. **Robust** - one failing check never hides the others; interrupted runs
   leave no temporary files or stale locks.
4. **Testable** - all host inputs can be redirected or mocked.

## Layers

```
                 ┌──────────────────────────────────────────────┐
  CLI            │ main.sh  (args, validation, lock, dispatch)  │
                 └───────────────┬──────────────────────────────┘
                                 │ sources
                 ┌───────────────▼──────────────────────────────┐
  Aggregation    │ report_generator.sh ─► health_check.sh       │
                 └───────────────┬──────────────────────────────┘
                                 │ sources all modules
  Modules        cpu  memory  disk  network  process  services  logs  backup
                 └──────────────┬───────────────────────────────┘
                                │ alert_evaluate / lsm_record_result
  Alerting       alert_manager.sh (dedup, channels, state)
                                │
  Libraries      lib/common.sh ── logger · error_handler · validation ·
                                  dependency_check · system_info
```

Each file is guarded against double sourcing (`_LSM_*_SH` variables) and ends
with

```bash
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then lsm_module_main cpu cpu_check "$@"; fi
```

so sourcing it only defines functions, while executing it runs the module with
the shared option parser, initialisation and locking.

## Run lifecycle

1. **Parse arguments** (`main.sh`) - unknown options, missing arguments and
   inconsistent combinations exit with 64 before anything else happens.
2. **`lsm_init`** (`lib/common.sh`)
   * `umask 027`; ERR / INT / TERM / HUP / EXIT traps
   * core dependency check (exit 69)
   * configuration: defaults → parse file → validate (exit 78) → resolve paths
   * privilege check (exit 77 when root without `ALLOW_ROOT`)
   * data directories, log file (with size-based rotation), private run
     directory `$TMPDIR/lsm-run.XXXXXXXXXX` (mode 700)
3. **Lock** - `flock` on `STATE_DIR/locks/monitor.lock` (non-blocking or
   `LOCK_TIMEOUT`); backups and restores use `backup.lock`, so a long backup
   does not block monitoring.
4. **Modules** - each runs through `lsm_run_module`, i.e. in an isolated
   subshell with strict mode. A non-zero exit becomes an `UNKNOWN` result for
   that component; SIGINT inside a module aborts the whole run.
5. **Aggregation** - health/report reuse results already collected in the same
   execution (`LSM_MODULES_RUN`), so `--all --report` samples only once.
6. **Exit** - status derived from the worst recorded result; the EXIT trap
   releases locks and removes the run directory.

## Result model

All findings are appended to `LSM_RUN_DIR/results.tsv`:

```
timestamp <TAB> component <TAB> check <TAB> value <TAB> status <TAB> message
2026-12-07T10:00:02+0000  disk  usage:/var  84.2%  WARNING  Filesystem /var ... 84.2% used ...
```

Statuses: `OK`, `WARNING`, `CRITICAL`, `UNKNOWN` (check could not run) and
`INFO` (facts such as totals). Free-form tables (top processes, filesystem
table, log summary) go to `LSM_RUN_DIR/details/<component>.txt`.

Because both are files, isolated module subshells contribute results without
any serialisation, and every consumer - terminal summary, scoreboard, health
score, TXT/HTML/CSV reports, exit code - reads the same data.

`alert_evaluate component check value status message [key]` is the bridge:
it records the result and raises (WARNING/CRITICAL) or resolves (OK) the alert
with the same key.

## Alerting

State file `STATE_DIR/alerts.state` (`key|severity|first|last_notified|count`,
updated atomically under `flock`):

```
new key                      → notify
severity changed             → notify (escalation / de-escalation)
same severity, < cooldown    → suppress (count++)
same severity, ≥ cooldown    → notify (reminder)
status OK and key active     → remove key, log RESOLVED, notify recovery
```

The terminal channel always shows the current run's alerts; the log, email and
webhook channels are deduplicated. External notifications are capped per hour
(`STATE_DIR/notifications.log`). Channel failures are logged and never
propagate.

## Measurement design decisions

| Topic | Decision | Reason |
|-------|----------|--------|
| CPU utilisation | delta of `/proc/stat` over `CPU_SAMPLE_SECONDS` | a single snapshot only gives averages since boot |
| Per-process CPU | delta of `utime+stime` from `/proc/PID/stat` over the same window | `ps %cpu` is a lifetime average and hides current spikes |
| Memory "used" | `MemTotal − MemAvailable` | page cache is reclaimable; `MemFree` alone overstates pressure |
| Disk % | `used ÷ (used + avail)` | matches `df`, accounts for reserved blocks |
| Load | 5-minute load ÷ logical CPUs | comparable across machine sizes |
| Network | delta of `/proc/net/dev`; ratios of errors/drops to packets | rates matter more than absolute counters |
| `df` | wrapped in `timeout` | a dead NFS server must not hang the monitor |
| Log categories | kernel/hardware patterns are case-sensitive | avoids false positives such as libinput's "kernel bug: Touch jump" |

## Backup design

```
sources ──tar (GNU, --listed-incremental)──gzip──► .backup_X.tar.gz.partial
                                                     │ gzip -t, tar -t
                                                     ▼
                         ln partial final  (atomic, fails if final exists)
                                                     │
                                     sha256sum ► final.sha256, chmod 600
                                                     │
                         snapshot.snar committed only after success
                                                     │
                                 retention by whole chains
```

The snapshot file is copied to a temporary file before each incremental run
and only replaces the real one after success, so a failed run never corrupts
the chain. A change of `BACKUP_SOURCE_DIRS` (detected through a signature)
forces a new full backup.

## Security model

* **Trust boundaries** - configuration, services list, secrets file, install
  manifest and backup state are all parsed by `lsm_parse_kv_file` (whitelisted
  keys, no evaluation); CLI paths and names pass whitelisting validators.
* **Privileges** - the monitor needs no privileges except reading logs
  (group membership) and, for complete backups, `CAP_DAC_READ_SEARCH`.
* **Secrets** - only in environment or a mode-600 file; passed to curl on
  stdin; redaction filter for log samples.
* **Deletion** - only names matching strict regexes inside configured
  directories; uninstall works from a recorded file list.

## Extending: adding a module

1. Create `scripts/foo_monitor.sh` following an existing module:
   source `lib/common.sh` and `scripts/alert_manager.sh`, implement
   `foo_check` that collects data, calls `alert_evaluate`/`lsm_record_result`,
   writes details with `lsm_record_detail`, and displays unless quiet.
2. Add the executable guard calling `lsm_module_main foo foo_check "$@"`.
3. Register it in `scripts/health_check.sh` (`HEALTH_COMPONENTS`,
   `HEALTH_TITLES`, `HEALTH_CHECKS`) - reports pick it up automatically.
4. Add a CLI flag in `main.sh` (`run_checks`) and configuration keys in
   `LSM_CONFIG_DEFAULTS`/`LSM_CONFIG_TYPES` (`lib/common.sh`).
5. Write `tests/test_foo.sh` using the framework and fixtures.

## Files written at runtime

| Path | Content |
|------|---------|
| `LOG_DIR/lsm.log` | all log lines (`LOG_LEVEL` and above), rotated |
| `LOG_DIR/errors.log` | ERROR lines and stderr of failed external commands |
| `LOG_DIR/alerts.log` | notified alerts and resolutions |
| `STATE_DIR/history/{cpu,memory}.csv` | time series |
| `STATE_DIR/alerts.state`, `notifications.log` | deduplication and rate limiting |
| `STATE_DIR/recovery.state` | auto-restart attempts |
| `STATE_DIR/backup/{last.state,history.csv,snapshot.snar,snapshot.meta}` | backup state |
| `STATE_DIR/locks/*.lock` | flock files |
| `REPORT_DIR/report_*`, `REPORT_DIR/logs/log_report_*.txt` | reports |
