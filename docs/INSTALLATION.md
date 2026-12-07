# Installation

This guide covers running from a checkout, system and user installations,
scheduling, verification, upgrades and removal.

## 1. Prerequisites

* Bash 4.4+ (Bash 5.x recommended)
* A supported distribution: Ubuntu 22.04/24.04+, Debian 12+, Rocky Linux 9+,
  AlmaLinux 9+ (other systemd distributions usually work)
* Core commands: `awk sed grep find df ps tar gzip flock mktemp stat sort`

Check everything at once:

```bash
./main.sh --check-deps
```

Missing packages are reported with a ready-to-run install command:

```bash
# Debian / Ubuntu
sudo apt-get install -y gawk procps util-linux iproute2 curl cron
sudo apt-get install -y jq mailutils bc        # optional: email alerts etc.

# Rocky Linux / AlmaLinux
sudo dnf install -y gawk procps-ng util-linux iproute curl cronie
sudo dnf install -y jq s-nail bc               # optional
```

## 2. Run from the checkout (evaluation)

No installation is required. Logs, reports, state and backups are written
inside the repository (`logs/`, `reports/`, `data/`, `backups/`).

```bash
git clone https://github.com/<your-account>/linux-server-monitor.git
cd linux-server-monitor
./main.sh --validate-config
./main.sh --health
```

Before trying `--backup` from a checkout, point `BACKUP_SOURCE_DIRS` at
directories you can read (the default `/etc /home` contains files only root can
read; those are skipped with a warning).

## 3. System installation (servers)

```bash
sudo ./install.sh
```

The installer:

1. checks the Bash version, the distribution and dependencies (core commands
   missing => abort, unless `--force`);
2. shows the plan and asks for confirmation;
3. creates the system account `lsmonitor` (no login shell, no home directory
   contents) and adds it to `systemd-journal` and `adm` when those groups exist
   (read-only access to logs);
4. installs the code into `/opt/linux-server-monitor`, owned by root and not
   writable by the service account;
5. installs `config/config.conf` and `config/services.conf` (mode 640,
   group `lsmonitor`) with the data paths below - **existing configuration is
   never overwritten**, new defaults are written next to it as `*.new`;
6. creates the data directories:

   | Path | Mode | Purpose |
   |------|------|---------|
   | `/var/log/linux-server-monitor` | 750 | `lsm.log`, `errors.log`, `alerts.log` |
   | `/var/lib/linux-server-monitor` | 750 | history, alert state, locks |
   | `/var/lib/linux-server-monitor/reports` | 750 | reports, daily log reports |
   | `/var/backups/linux-server-monitor` | 700 | backup archives |

7. links `/usr/local/bin/lsm-monitor` to `main.sh` (skip with `--no-symlink`);
8. offers to configure **systemd timers** or **cron** (see below);
9. records the installed files in `.lsm-install-manifest` / `.lsm-install-files`;
10. validates: every file present, `bash -n` on all scripts, and
    `main.sh --validate-config` executed **as the service account**.

### Installer options

| Option | Default | Description |
|--------|---------|-------------|
| `--prefix DIR` | `/opt/linux-server-monitor` (root), `~/.local/share/linux-server-monitor` (user) | installation directory |
| `--user NAME` | `lsmonitor` | service account (system install) |
| `--scheduler TYPE` | `ask` | `systemd`, `cron`, `none` or `ask` |
| `--destdir DIR` | - | stage the install below DIR (packaging/testing; no accounts, no service activation) |
| `--no-symlink` | - | do not create `lsm-monitor` |
| `--yes` | - | non-interactive confirmation |
| `--dry-run` | - | print the actions without executing them |
| `--force` | - | continue when core dependencies are missing |

Unattended example:

```bash
sudo ./install.sh --scheduler systemd --yes
```

With `--yes` and `--scheduler ask` no scheduler is configured: scheduling must
always be requested explicitly.

## 4. User installation (no root)

```bash
./install.sh                       # into ~/.local/share/linux-server-monitor
./install.sh --scheduler cron --yes
```

All data stays below the prefix. The optional scheduler is a block in the
user's crontab delimited by `# BEGIN linux-server-monitor` /
`# END linux-server-monitor`. systemd timers require a system install.

## 5. Scheduling

### systemd (recommended)

Installed units (`/etc/systemd/system`):

| Timer | Schedule | Service command |
|-------|----------|-----------------|
| `linux-server-monitor.timer` | `OnBootSec=2min`, then every `MONITOR_INTERVAL` | `main.sh --all --quiet` |
| `linux-server-monitor-report.timer` | daily 06:00 (`Persistent=true`) | `main.sh --report --cleanup --quiet` |
| `linux-server-monitor-backup.timer` | daily 02:30 (`Persistent=true`) | `main.sh --backup --quiet` |

All services run as the service account with a hardened sandbox
(`ProtectSystem=strict`, `ProtectHome=read-only`, `NoNewPrivileges=yes`,
`PrivateTmp=yes`, empty capability set, writable data directories only). The
backup service gets only `CAP_DAC_READ_SEARCH` so it can read every file
without being root.

To enable timers manually (e.g. after `--scheduler none`):

```bash
sudo cp /opt/linux-server-monitor/systemd/*.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now linux-server-monitor.timer \
     linux-server-monitor-report.timer linux-server-monitor-backup.timer
systemctl list-timers 'linux-server-monitor*'
```

(When copying manually, adjust paths/user if you did not use the defaults; the
installer does this automatically.)

### cron

`cron/monitoring.cron` is rendered to `/etc/cron.d/linux-server-monitor`:

```
*/5 * * * *  lsmonitor  /opt/linux-server-monitor/main.sh --all --quiet
0   6 * * *  lsmonitor  /opt/linux-server-monitor/main.sh --report --cleanup --quiet
30  2 * * *  lsmonitor  /opt/linux-server-monitor/main.sh --backup --quiet
```

The monitoring interval is derived from `MONITOR_INTERVAL`. Cron cannot grant
capabilities, so backups run unprivileged and skip unreadable files (reported
as WARNING). Use the systemd backup timer for complete `/etc` backups.

Use **either** systemd **or** cron. Overlapping runs are harmless anyway: each
run takes an `flock` lock and a second instance exits with code 75.

## 6. Verify the installation

```bash
sudo -u lsmonitor lsm-monitor --validate-config
sudo -u lsmonitor lsm-monitor --health
sudo -u lsmonitor lsm-monitor --report
sudo systemctl start linux-server-monitor.service && journalctl -u linux-server-monitor.service -n 20
ls -l /var/lib/linux-server-monitor/reports/
```

## 7. Upgrade

Run the new version's installer with the same options. Code files are
replaced; `config.conf`/`services.conf` are kept and new defaults are written
as `config.conf.new` / `services.conf.new` for review (`diff` them).

## 8. Uninstall

```bash
sudo /opt/linux-server-monitor/uninstall.sh              # keep config, data, backups
sudo /opt/linux-server-monitor/uninstall.sh --purge      # also config, logs, reports, state
sudo /opt/linux-server-monitor/uninstall.sh --purge --purge-backups --remove-user
```

* Scheduled jobs (timers, `/etc/cron.d` file, user crontab block) are detected
  and removed after confirmation.
* Only files recorded at installation time are deleted - never an `rm -rf`
  of the prefix.
* Backups require `--purge-backups` **and** typing `DELETE BACKUPS`.
* `--dry-run` shows what would happen.

## 9. Packaging

`--destdir` stages a system layout without touching the host:

```bash
./install.sh --destdir "$PWD/pkgroot" --scheduler systemd --yes --no-symlink
find pkgroot -type f | head
```

The result (`pkgroot/opt/...`, `pkgroot/etc/systemd/system/...`) can be wrapped
into a `.deb`/`.rpm`; create the account in the package's post-install script.
