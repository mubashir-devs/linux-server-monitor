# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [1.0.0] - 2026-12-07

### Added
- `main.sh` command-line interface with module selection, `--health`,
  `--report`, `--backup`, `--restore`, `--cleanup`, `--watch`,
  `--validate-config`, `--show-config`, `--check-deps` and Nagios-compatible
  exit codes.
- Monitoring modules: CPU (delta sampling, load per core, iowait, live top
  processes, history), memory (MemAvailable based, swap, history), disk
  (capacity, inodes, per-filesystem thresholds, NFS-safe `df`), network
  (throughput, state, errors/drops, required interfaces), processes (zombies,
  per-process limits), systemd services (alternatives, failed units, opt-in
  auto-recovery with budget) and log analysis (journal/files, categories,
  authentication failures, secret redaction, daily report).
- Backup system: full and incremental tar.gz archives, SHA-256 checksums,
  verification, atomic no-clobber publication, chain-aware retention and a
  guarded restore procedure.
- Alert manager: terminal, log, email and webhook channels with
  deduplication, escalation, recovery notices and hourly rate limiting.
- Report generator: TXT, self-contained HTML and CSV reports with health
  score and retention.
- Shared libraries: safe configuration parser and validator, logger with
  rotation, centralized error/signal handling, dependency detection with
  per-distribution install hints.
- Hardened systemd service/timer units (monitor, report, backup with
  `CAP_DAC_READ_SEARCH` only) and a cron alternative.
- `install.sh` (system, user and staged installs) and `uninstall.sh`
  (manifest-based removal, data preserved by default).
- Test-suite with 14 suites (157 tests), fixtures and mocks; test runner with syntax and
  ShellCheck modes; Makefile.
- Documentation: README and guides for installation, configuration, usage,
  architecture and troubleshooting.
