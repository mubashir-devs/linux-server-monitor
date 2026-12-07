#!/usr/bin/env bash
# =============================================================================
# install.sh - Installer for Linux Server Health Monitoring
#
# System install (as root, default prefix /opt/linux-server-monitor):
#   * dedicated unprivileged service account (default: lsmonitor), added to
#     the systemd-journal / adm groups for log analysis
#   * data in /var/log, /var/lib and /var/backups (linux-server-monitor)
#   * optional systemd timers or /etc/cron.d entry - only after confirmation
# User install (without root, default prefix ~/.local/share/linux-server-monitor):
#   * everything below the prefix; optional user crontab entry
# Staging (--destdir DIR): install into DIR for packaging/testing; no users,
#   no scheduler activation, no changes outside DIR.
#
# Existing configuration is never overwritten (new defaults go to *.new).
# Every installed file is recorded so uninstall.sh removes exactly those.
#
# Usage: install.sh [--prefix DIR] [--user NAME] [--scheduler systemd|cron|none|ask]
#                   [--destdir DIR] [--no-symlink] [--yes] [--dry-run] [--force] [--help]
# =============================================================================

set -Eeuo pipefail

SRC_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
LSM_ROOT="$SRC_DIR"
# shellcheck source=lib/common.sh
source "${SRC_DIR}/lib/common.sh"

MODE="" PREFIX="" SVC_USER="lsmonitor" SCHEDULER="ask" DESTDIR="" SYMLINK=true
ASSUME_YES=false DRY_RUN=false FORCE=false
LOG_DIR_I="" DATA_DIR_I="" REPORT_DIR_I="" BACKUP_DIR_I="" BIN_LINK=""
INSTALLED_FILES=()

readonly MANIFEST_NAME=".lsm-install-manifest"
readonly FILELIST_NAME=".lsm-install-files"
readonly MARKER_NAME=".lsm-installed"
readonly TIMER_UNITS=(linux-server-monitor.timer linux-server-monitor-report.timer linux-server-monitor-backup.timer)

usage() {
    sed -n '/^# Usage:/,/^# =====/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
    cat <<'EOF'

Options:
  --prefix DIR       Installation directory
  --user NAME        Service account for a system install (default: lsmonitor)
  --scheduler TYPE   systemd | cron | none | ask (default: ask)
  --destdir DIR      Stage the installation below DIR (packaging / testing)
  --no-symlink       Do not create the lsm-monitor command link
  --yes              Answer yes to confirmations (non-interactive installs)
  --dry-run          Show what would be done without changing anything
  --force            Continue although required dependencies are missing
  -h, --help         Show this help
EOF
}

# account_name - account that runs the monitor for this installation
account_name() {
    if [[ "$MODE" == system ]]; then printf '%s' "$SVC_USER"; else id -un; fi
}

info() { printf '%s==>%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok() { printf '%s ✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s !%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
fail() {
    printf '%s ✗ %s%s\n' "$C_RED" "$*" "$C_RESET" >&2
    exit "${2:-1}"
}

# run CMD... - execute, or print in dry-run mode
run() {
    if [[ "$DRY_RUN" == true ]]; then
        printf '   [dry-run] %s\n' "$*"
        return 0
    fi
    "$@"
}

# confirm QUESTION - true on yes; --yes answers automatically
confirm() {
    [[ "$ASSUME_YES" == true ]] && return 0
    if [[ ! -t 0 ]]; then
        warn "No terminal for confirmation: '$1' -> no (use --yes)"
        return 1
    fi
    local answer
    read -r -p "$1 [y/N] " answer
    [[ "${answer,,}" =~ ^(y|yes)$ ]]
}

parse_args() {
    while (($# > 0)); do
        case "$1" in
            --prefix)
                PREFIX="${2:-}"
                shift 2 || fail "--prefix needs a directory" 64
                ;;
            --user)
                SVC_USER="${2:-}"
                shift 2 || fail "--user needs a name" 64
                ;;
            --scheduler)
                SCHEDULER="${2:-}"
                shift 2 || fail "--scheduler needs a value" 64
                ;;
            --destdir)
                DESTDIR="${2:-}"
                shift 2 || fail "--destdir needs a directory" 64
                ;;
            --no-symlink) SYMLINK=false && shift ;;
            --yes | -y) ASSUME_YES=true && shift ;;
            --dry-run) DRY_RUN=true && shift ;;
            --force) FORCE=true && shift ;;
            -h | --help)
                usage
                exit 0
                ;;
            *) fail "Unknown option: $1 (see --help)" 64 ;;
        esac
    done

    [[ "$SCHEDULER" =~ ^(systemd|cron|none|ask)$ ]] || fail "--scheduler must be systemd, cron, none or ask" 64
    [[ "$SVC_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fail "Invalid user name: ${SVC_USER}" 64
    if [[ -n "$DESTDIR" ]]; then
        is_absolute_path "$DESTDIR" || fail "--destdir must be an absolute path without special characters" 64
        DESTDIR="${DESTDIR%/}"
    fi

    if ((EUID == 0)) || [[ -n "$DESTDIR" ]]; then
        MODE=system
        PREFIX="${PREFIX:-/opt/linux-server-monitor}"
        LOG_DIR_I="/var/log/linux-server-monitor"
        DATA_DIR_I="/var/lib/linux-server-monitor"
        REPORT_DIR_I="/var/lib/linux-server-monitor/reports"
        BACKUP_DIR_I="/var/backups/linux-server-monitor"
        BIN_LINK="/usr/local/bin/lsm-monitor"
    else
        MODE=user
        PREFIX="${PREFIX:-${HOME}/.local/share/linux-server-monitor}"
        LOG_DIR_I="${PREFIX}/logs"
        DATA_DIR_I="${PREFIX}/data"
        REPORT_DIR_I="${PREFIX}/reports"
        BACKUP_DIR_I="${PREFIX}/backups"
        BIN_LINK="${HOME}/.local/bin/lsm-monitor"
        [[ "$SCHEDULER" == systemd ]] && fail "systemd timers need a system install (run as root); use --scheduler cron" 64
    fi
    PREFIX="${PREFIX%/}"
    is_absolute_path "$PREFIX" || fail "--prefix must be an absolute path without special characters" 64
    local forbidden
    for forbidden in / /bin /boot /dev /etc /home /lib /lib64 /opt /proc /root /run /sbin /srv /sys /tmp /usr /usr/local /var; do
        [[ "$PREFIX" == "$forbidden" ]] && fail "Refusing to install directly into ${PREFIX}; use a dedicated directory" 64
    done
    [[ "$PREFIX" == "$SRC_DIR" ]] && fail "--prefix must differ from the source directory" 64
    return 0
}

# D PATH - path inside the (optional) staging root
D() { printf '%s%s' "$DESTDIR" "$1"; }

preflight() {
    info "Pre-flight checks"
    ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4))) ||
        fail "Bash 4.4 or newer is required (found ${BASH_VERSION})" 69
    local os family
    os="$(sysinfo_os)"
    family="$(lsm_distro_family)"
    if lsm_distro_supported; then
        ok "Distribution: ${os} (supported)"
    else
        warn "Distribution ${os} is not officially supported (Ubuntu 22.04+, Debian 12+, Rocky/Alma 9+); continuing"
    fi
    local -a missing optional
    mapfile -t missing < <(lsm_missing_from "${LSM_CORE_DEPS[@]}" "${LSM_FEATURE_DEPS[@]}")
    mapfile -t optional < <(lsm_missing_from "${LSM_OPTIONAL_DEPS[@]}")
    if ((${#missing[@]} > 0)); then
        warn "Missing required/feature commands: ${missing[*]}"
        warn "Install with: $(lsm_install_hint "${missing[@]}")"
        local core
        mapfile -t core < <(lsm_missing_from "${LSM_CORE_DEPS[@]}")
        if ((${#core[@]} > 0)) && [[ "$FORCE" != true ]]; then
            fail "Core dependencies missing (${core[*]}); install them or re-run with --force" 69
        fi
    else
        ok "All required commands found (${family} family)"
    fi
    ((${#optional[@]} > 0)) && info "Optional commands not installed: ${optional[*]} ($(lsm_install_hint "${optional[@]}"))"
    if [[ "$MODE" == system && -z "$DESTDIR" ]] && ! lsm_have useradd; then
        fail "useradd not found; cannot create the service account" 69
    fi
    return 0
}

show_plan() {
    printf '\n%sInstallation plan%s\n' "$C_BOLD" "$C_RESET"
    printf '  Mode          : %s%s\n' "$MODE" "${DESTDIR:+ (staged in $DESTDIR)}"
    printf '  Prefix        : %s\n' "$PREFIX"
    [[ "$MODE" == system ]] && printf '  Service user  : %s\n' "$SVC_USER"
    printf '  Logs          : %s\n  State         : %s\n  Reports       : %s\n  Backups       : %s\n' \
        "$LOG_DIR_I" "$DATA_DIR_I" "$REPORT_DIR_I" "$BACKUP_DIR_I"
    printf '  Command link  : %s\n' "$([[ "$SYMLINK" == true ]] && printf '%s' "$BIN_LINK" || printf 'none')"
    printf '  Scheduler     : %s\n\n' "$SCHEDULER"
}

create_service_user() {
    [[ "$MODE" == system && -z "$DESTDIR" ]] || return 0
    if id "$SVC_USER" >/dev/null 2>&1; then
        ok "Service account ${SVC_USER} already exists"
    else
        local nologin=/usr/sbin/nologin
        [[ -x "$nologin" ]] || nologin=/sbin/nologin
        run useradd --system --home-dir "$DATA_DIR_I" --no-create-home --shell "$nologin" \
            --comment "Linux Server Health Monitoring" "$SVC_USER"
        ok "Created system account ${SVC_USER} (no login shell)"
    fi
    local group
    for group in systemd-journal adm; do
        if getent group "$group" >/dev/null; then
            run usermod -aG "$group" "$SVC_USER"
            ok "Added ${SVC_USER} to group ${group} (read-only log access)"
        fi
    done
}

# install_file SRC DEST MODE - copy one file and record it
install_file() {
    local src="$1" dest="$2" mode="$3"
    run install -D -m "$mode" -- "$src" "$(D "$dest")"
    INSTALLED_FILES+=("${dest#"$PREFIX"/}")
}

# set_config_key FILE KEY VALUE - rewrite a KEY= line in an installed config
set_config_key() {
    local file="$1" key="$2" value="$3"
    is_safe_path "$value" || fail "Unsafe value for ${key}: ${value}"
    run sed -i -E "s#^${key}=.*#${key}=\"${value}\"#" "$file"
}

install_files() {
    info "Installing application files into $(D "$PREFIX")"
    run install -d -m 755 -- "$(D "$PREFIX")"
    local f
    install_file "${SRC_DIR}/main.sh" "${PREFIX}/main.sh" 755
    install_file "${SRC_DIR}/uninstall.sh" "${PREFIX}/uninstall.sh" 755
    for f in "${SRC_DIR}"/lib/*.sh; do install_file "$f" "${PREFIX}/lib/${f##*/}" 644; done
    for f in "${SRC_DIR}"/scripts/*.sh; do install_file "$f" "${PREFIX}/scripts/${f##*/}" 755; done
    for f in "${SRC_DIR}"/systemd/*; do install_file "$f" "${PREFIX}/systemd/${f##*/}" 644; done
    install_file "${SRC_DIR}/cron/monitoring.cron" "${PREFIX}/cron/monitoring.cron" 644
    for f in "${SRC_DIR}"/docs/*.md; do install_file "$f" "${PREFIX}/docs/${f##*/}" 644; done
    for f in README.md LICENSE CHANGELOG.md; do
        [[ -f "${SRC_DIR}/${f}" ]] && install_file "${SRC_DIR}/${f}" "${PREFIX}/${f}" 644
    done

    # Configuration: never overwrite an existing (possibly customised) file.
    run install -d -m 750 -- "$(D "${PREFIX}/config")"
    local conf
    for conf in config.conf services.conf; do
        local dest
        dest="$(D "${PREFIX}/config/${conf}")"
        if [[ -e "$dest" ]]; then
            run install -m 640 -- "${SRC_DIR}/config/${conf}" "${dest}.new"
            warn "Kept existing ${PREFIX}/config/${conf}; new defaults saved as ${conf}.new"
        else
            run install -m 640 -- "${SRC_DIR}/config/${conf}" "$dest"
            if [[ "$conf" == config.conf ]]; then
                set_config_key "$dest" LOG_DIR "$LOG_DIR_I"
                set_config_key "$dest" STATE_DIR "$DATA_DIR_I"
                set_config_key "$dest" REPORT_DIR "$REPORT_DIR_I"
                set_config_key "$dest" BACKUP_DESTINATION "$BACKUP_DIR_I"
                set_config_key "$dest" SERVICES_CONFIG "${PREFIX}/config/services.conf"
                set_config_key "$dest" SECRETS_FILE "${PREFIX}/config/secrets.conf"
            fi
            ok "Installed config/${conf}"
        fi
    done

    install_file "${SRC_DIR}/config/secrets.conf.example" "${PREFIX}/config/secrets.conf.example" 640

    if [[ "$MODE" == system && -z "$DESTDIR" ]]; then
        # Code is root-owned and read-only for the service account;
        # configuration is readable (not writable) by the service account.
        run chown -R root:root -- "$PREFIX"
        run chown root:"$SVC_USER" -- "${PREFIX}/config" "${PREFIX}/config/config.conf" "${PREFIX}/config/services.conf"
    fi
    ok "Installed ${#INSTALLED_FILES[@]} application files"
}

create_data_dirs() {
    info "Creating data directories"
    local dir mode
    for dir in "$LOG_DIR_I" "$DATA_DIR_I" "$REPORT_DIR_I" "$BACKUP_DIR_I"; do
        mode=750
        [[ "$dir" == "$BACKUP_DIR_I" ]] && mode=700
        if [[ "$MODE" == system && -z "$DESTDIR" ]]; then
            run install -d -m "$mode" -o "$SVC_USER" -g "$SVC_USER" -- "$dir"
        else
            run install -d -m "$mode" -- "$(D "$dir")"
        fi
        ok "${dir} (mode ${mode})"
    done
}

create_symlink() {
    [[ "$SYMLINK" == true ]] || return 0
    run install -d -m 755 -- "$(D "${BIN_LINK%/*}")"
    if [[ -e "$(D "$BIN_LINK")" && ! -L "$(D "$BIN_LINK")" ]]; then
        warn "${BIN_LINK} exists and is not a symlink; not replaced"
        return 0
    fi
    run ln -sfn -- "${PREFIX}/main.sh" "$(D "$BIN_LINK")"
    ok "Command link: ${BIN_LINK} -> ${PREFIX}/main.sh"
}

# render TEMPLATE - substitute paths, user and interval into unit/cron text
render() {
    local interval="$1" template="$2"
    sed -e "s#/opt/linux-server-monitor#${PREFIX}#g" \
        -e "s#/var/log/linux-server-monitor#${LOG_DIR_I}#g" \
        -e "s#/var/lib/linux-server-monitor#${DATA_DIR_I}#g" \
        -e "s#/var/backups/linux-server-monitor#${BACKUP_DIR_I}#g" \
        -e "s#^User=lsmonitor#User=${SVC_USER}#; s#^Group=lsmonitor#Group=${SVC_USER}#" \
        -e "s#^OnUnitActiveSec=300s#OnUnitActiveSec=${interval}s#" "$template"
}

# configured_interval - MONITOR_INTERVAL from the installed configuration
configured_interval() {
    local conf
    conf="$(D "${PREFIX}/config/config.conf")"
    [[ -f "$conf" ]] || conf="${SRC_DIR}/config/config.conf"
    lsm_config_defaults
    lsm_parse_kv_file "$conf" LSM_CONFIG_TYPES false >/dev/null 2>&1 || true
    is_posint "$MONITOR_INTERVAL" || MONITOR_INTERVAL=300
    printf '%s' "$MONITOR_INTERVAL"
}

# cron_schedule SECONDS - minute field for the monitoring cron entry
cron_schedule() {
    local minutes=$(($1 / 60))
    ((minutes < 1)) && minutes=1
    if ((minutes >= 60)); then
        printf '0 */%s * * *' "$((minutes / 60 > 23 ? 23 : minutes / 60))"
    else
        printf '*/%s * * * *' "$minutes"
    fi
}

install_systemd() {
    local interval unit_dir tmp unit
    interval="$(configured_interval)"
    unit_dir="$(D /etc/systemd/system)"
    if [[ -z "$DESTDIR" ]] && [[ ! -d /run/systemd/system ]]; then
        warn "systemd is not running on this host; timers not installed"
        return 0
    fi
    confirm "Install and enable systemd timers (monitoring every ${interval}s, report 06:00, backup 02:30)?" || {
        info "systemd timers not installed (re-run install.sh --scheduler systemd later)"
        SCHEDULER=none
        return 0
    }
    run install -d -m 755 -- "$unit_dir"
    for unit in "${SRC_DIR}"/systemd/*.service "${SRC_DIR}"/systemd/*.timer; do
        tmp="$(mktemp)"
        render "$interval" "$unit" >"$tmp"
        run install -m 644 -- "$tmp" "${unit_dir}/${unit##*/}"
        rm -f -- "$tmp"
    done
    ok "Unit files installed into ${unit_dir}"
    if [[ -z "$DESTDIR" ]]; then
        run systemctl daemon-reload
        run systemctl enable --now "${TIMER_UNITS[@]}"
        ok "Timers enabled: ${TIMER_UNITS[*]}"
    fi
}

install_cron() {
    local interval schedule tmp
    interval="$(configured_interval)"
    schedule="$(cron_schedule "$interval")"
    if [[ "$MODE" == system ]]; then
        confirm "Install /etc/cron.d/linux-server-monitor (monitoring '${schedule}', report 06:00, backup 02:30)?" || {
            info "Cron jobs not installed"
            SCHEDULER=none
            return 0
        }
        tmp="$(mktemp)"
        render "$interval" "${SRC_DIR}/cron/monitoring.cron" |
            sed -E "s#^\*/5 +\* +\* +\* +\* +lsmonitor #${schedule}  ${SVC_USER} #; s#^([0-9]+ +[0-9]+ +\* +\* +\*) +lsmonitor #\1  ${SVC_USER} #" >"$tmp"
        run install -D -m 644 -- "$tmp" "$(D /etc/cron.d/linux-server-monitor)"
        rm -f -- "$tmp"
        ok "Installed /etc/cron.d/linux-server-monitor"
    else
        lsm_have crontab || fail "crontab not found; install $(lsm_package_for crontab) or use --scheduler none" 69
        confirm "Add monitoring jobs to the crontab of $(id -un) ('${schedule}', report 06:00, backup 02:30)?" || {
            info "Cron jobs not installed"
            SCHEDULER=none
            return 0
        }
        local current block
        current="$(crontab -l 2>/dev/null | sed '/^# BEGIN linux-server-monitor$/,/^# END linux-server-monitor$/d' || true)"
        block="$(printf '%s\n' "# BEGIN linux-server-monitor" \
            "${schedule} ${PREFIX}/main.sh --all --quiet >/dev/null 2>&1" \
            "0 6 * * * ${PREFIX}/main.sh --report --cleanup --quiet >/dev/null 2>&1" \
            "30 2 * * * ${PREFIX}/main.sh --backup --quiet >/dev/null 2>&1" \
            "# END linux-server-monitor")"
        if [[ "$DRY_RUN" == true ]]; then
            printf '   [dry-run] crontab would contain:\n%s\n' "$block"
        else
            printf '%s\n%s\n' "$current" "$block" | sed '/./,$!d' | crontab -
        fi
        ok "User crontab updated"
    fi
}

configure_scheduler() {
    if [[ "$SCHEDULER" == ask ]]; then
        if [[ "$ASSUME_YES" == true || ! -t 0 ]]; then
            info "Scheduler not configured (non-interactive; pass --scheduler systemd|cron explicitly)"
            SCHEDULER=none
        else
            local choice
            printf 'Schedule automatic monitoring?\n'
            [[ "$MODE" == system ]] && printf '  1) systemd timers (recommended)\n' || printf '  1) (systemd timers need a system install)\n'
            printf '  2) cron\n  3) none - I will schedule it myself\n'
            read -r -p "Choice [3]: " choice
            case "$choice" in
                1) [[ "$MODE" == system ]] && SCHEDULER=systemd || SCHEDULER=none ;;
                2) SCHEDULER=cron ;;
                *) SCHEDULER=none ;;
            esac
        fi
    fi
    case "$SCHEDULER" in
        systemd) install_systemd ;;
        cron) install_cron ;;
        none) info "No scheduler configured. See docs/USAGE.md to schedule later." ;;
    esac
}

write_manifest() {
    local manifest filelist
    manifest="$(D "${PREFIX}/${MANIFEST_NAME}")"
    filelist="$(D "${PREFIX}/${FILELIST_NAME}")"
    [[ "$DRY_RUN" == true ]] && return 0
    {
        printf '# Written by install.sh - used by uninstall.sh. Do not edit.\n'
        printf 'INSTALL_VERSION="%s"\n' "$LSM_VERSION"
        printf 'INSTALL_DATE="%s"\n' "$(printf '%(%Y-%m-%dT%H:%M:%S)T' -1)"
        printf 'INSTALL_MODE="%s"\n' "$MODE"
        printf 'INSTALL_PREFIX="%s"\n' "$PREFIX"
        printf 'INSTALL_USER="%s"\n' "$(account_name)"
        printf 'INSTALL_LOG_DIR="%s"\n' "$LOG_DIR_I"
        printf 'INSTALL_DATA_DIR="%s"\n' "$DATA_DIR_I"
        printf 'INSTALL_REPORT_DIR="%s"\n' "$REPORT_DIR_I"
        printf 'INSTALL_BACKUP_DIR="%s"\n' "$BACKUP_DIR_I"
        printf 'INSTALL_SCHEDULER="%s"\n' "$SCHEDULER"
        printf 'INSTALL_SYMLINK="%s"\n' "$([[ "$SYMLINK" == true ]] && printf '%s' "$BIN_LINK" || printf 'none')"
    } >"$manifest"
    printf '%s\n' "${INSTALLED_FILES[@]}" >"$filelist"
    : >"$(D "${PREFIX}/${MARKER_NAME}")"
    chmod 644 "$manifest" "$filelist" "$(D "${PREFIX}/${MARKER_NAME}")"
}

validate_installation() {
    info "Validating installation"
    local -a missing=()
    local rel
    for rel in "${INSTALLED_FILES[@]}"; do
        [[ -f "$(D "${PREFIX}/${rel}")" ]] || missing+=("$rel")
    done
    [[ "$DRY_RUN" == true ]] && return 0
    ((${#missing[@]} == 0)) || fail "Installation incomplete; missing: ${missing[*]}" 74
    ok "All ${#INSTALLED_FILES[@]} files present"
    local f
    for f in "$(D "${PREFIX}/main.sh")" "$(D "${PREFIX}")"/scripts/*.sh; do
        bash -n "$f" || fail "Syntax check failed: ${f}" 70
    done
    ok "Syntax check passed"
    if [[ -n "$DESTDIR" ]]; then
        info "Staged install: runtime validation skipped (paths point outside ${DESTDIR})"
        return 0
    fi
    local -a as_user=()
    if [[ "$MODE" == system ]]; then
        if lsm_have runuser; then as_user=(runuser -u "$SVC_USER" --); else as_user=(sudo -u "$SVC_USER" --); fi
    fi
    if "${as_user[@]}" "${PREFIX}/main.sh" --validate-config --no-color >/dev/null; then
        ok "Configuration valid when run as $(account_name)"
    else
        fail "Configuration validation failed; run: ${PREFIX}/main.sh --validate-config" 78
    fi
    "${as_user[@]}" "${PREFIX}/main.sh" --version >/dev/null && ok "main.sh --version works"
}

next_steps() {
    local cmd="${PREFIX}/main.sh"
    [[ "$SYMLINK" == true ]] && cmd="lsm-monitor"
    local prefix_cmd=""
    [[ "$MODE" == system ]] && prefix_cmd="sudo -u ${SVC_USER} "
    printf '\n%sInstallation complete.%s\n\n' "$C_GREEN$C_BOLD" "$C_RESET"
    printf 'Next steps:\n'
    printf '  1. Review the configuration:  %s/config/config.conf\n' "$PREFIX"
    printf '  2. Review monitored services:  %s/config/services.conf\n' "$PREFIX"
    printf '  3. Run a first health check:  %s%s --health\n' "$prefix_cmd" "$cmd"
    printf '  4. Generate a report:         %s%s --report\n' "$prefix_cmd" "$cmd"
    [[ "$SCHEDULER" == none ]] && printf '  5. Schedule runs later:        install.sh --scheduler systemd|cron\n'
    printf '\nUninstall with: %s/uninstall.sh\n' "$PREFIX"
}

main() {
    lsm_setup_colors auto
    parse_args "$@"
    printf '%s%s installer v%s%s\n\n' "$C_BOLD" "$LSM_NAME" "$LSM_VERSION" "$C_RESET"
    preflight
    show_plan
    confirm "Proceed with installation?" || fail "Installation cancelled" 1
    create_service_user
    install_files
    create_data_dirs
    create_symlink
    configure_scheduler
    write_manifest
    validate_installation
    next_steps
}

main "$@"
