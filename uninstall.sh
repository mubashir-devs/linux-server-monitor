#!/usr/bin/env bash
# =============================================================================
# uninstall.sh - Remove Linux Server Health Monitoring
#
# * Removes exactly the files recorded by install.sh (never `rm -rf` on the
#   prefix), the command link and - after confirmation - scheduled jobs
#   (systemd timers, /etc/cron.d entry or the user crontab block).
# * Preserves configuration, logs, reports, state and backups by default.
#     --purge           also remove configuration, logs, reports and state
#     --purge-backups   also remove backup archives (separate, typed confirmation)
#     --remove-user     also delete the service account (system installs)
#
# Usage: uninstall.sh [--prefix DIR] [--purge] [--purge-backups] [--remove-user]
#                     [--destdir DIR] [--yes] [--dry-run] [--help]
# =============================================================================

set -Eeuo pipefail

SELF_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
LSM_ROOT="$SELF_DIR"
# shellcheck source=lib/common.sh
source "${SELF_DIR}/lib/common.sh"

PREFIX="" DESTDIR="" PURGE=false PURGE_BACKUPS=false REMOVE_USER=false ASSUME_YES=false DRY_RUN=false
readonly MANIFEST_NAME=".lsm-install-manifest"
readonly FILELIST_NAME=".lsm-install-files"
readonly MARKER_NAME=".lsm-installed"
readonly UNITS=(linux-server-monitor.service linux-server-monitor.timer
    linux-server-monitor-report.service linux-server-monitor-report.timer
    linux-server-monitor-backup.service linux-server-monitor-backup.timer)
# shellcheck disable=SC2034 # used through a nameref by lsm_parse_kv_file
declare -gA MANIFEST_TYPES=(
    [INSTALL_VERSION]=label [INSTALL_DATE]=label [INSTALL_MODE]="enum:system|user"
    [INSTALL_PREFIX]=path [INSTALL_USER]=label [INSTALL_LOG_DIR]=path [INSTALL_DATA_DIR]=path
    [INSTALL_REPORT_DIR]=path [INSTALL_BACKUP_DIR]=path [INSTALL_SCHEDULER]=label [INSTALL_SYMLINK]=path
)

usage() {
    sed -n '/^# Usage:/,/^# =====/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

info() { printf '%s==>%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok() { printf '%s ✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s !%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
fail() {
    printf '%s ✗ %s%s\n' "$C_RED" "$*" "$C_RESET" >&2
    exit "${2:-1}"
}
run() {
    if [[ "$DRY_RUN" == true ]]; then
        printf '   [dry-run] %s\n' "$*"
        return 0
    fi
    "$@"
}
confirm() {
    [[ "$ASSUME_YES" == true ]] && return 0
    [[ -t 0 ]] || {
        warn "No terminal for confirmation: '$1' -> no (use --yes)"
        return 1
    }
    local answer
    read -r -p "$1 [y/N] " answer
    [[ "${answer,,}" =~ ^(y|yes)$ ]]
}
D() { printf '%s%s' "$DESTDIR" "$1"; }

parse_args() {
    while (($# > 0)); do
        case "$1" in
            --prefix)
                PREFIX="${2:-}"
                shift 2 || fail "--prefix needs a directory" 64
                ;;
            --destdir)
                DESTDIR="${2:-}"
                shift 2 || fail "--destdir needs a directory" 64
                ;;
            --purge) PURGE=true && shift ;;
            --purge-backups) PURGE_BACKUPS=true && shift ;;
            --remove-user) REMOVE_USER=true && shift ;;
            --yes | -y) ASSUME_YES=true && shift ;;
            --dry-run) DRY_RUN=true && shift ;;
            -h | --help)
                usage
                exit 0
                ;;
            *) fail "Unknown option: $1 (see --help)" 64 ;;
        esac
    done
    [[ -z "$DESTDIR" ]] || is_absolute_path "$DESTDIR" || fail "--destdir must be an absolute path" 64
    DESTDIR="${DESTDIR%/}"
    if [[ -z "$PREFIX" ]]; then
        # Default: the installation this script belongs to, else standard locations.
        if [[ -f "${SELF_DIR}/${MANIFEST_NAME}" ]]; then
            PREFIX="${SELF_DIR#"$DESTDIR"}"
        elif ((EUID == 0)); then
            PREFIX=/opt/linux-server-monitor
        else
            PREFIX="${HOME}/.local/share/linux-server-monitor"
        fi
    fi
    PREFIX="${PREFIX%/}"
    is_absolute_path "$PREFIX" || fail "Invalid prefix: ${PREFIX}" 64
}

load_manifest() {
    local manifest
    manifest="$(D "${PREFIX}/${MANIFEST_NAME}")"
    [[ -f "$manifest" && -f "$(D "${PREFIX}/${MARKER_NAME}")" ]] ||
        fail "No installation found at $(D "$PREFIX") (missing ${MANIFEST_NAME}); use --prefix" 66
    INSTALL_MODE="" INSTALL_PREFIX="" INSTALL_USER="" INSTALL_LOG_DIR="" INSTALL_DATA_DIR=""
    INSTALL_REPORT_DIR="" INSTALL_BACKUP_DIR="" INSTALL_SCHEDULER="" INSTALL_SYMLINK="" INSTALL_VERSION="" INSTALL_DATE=""
    lsm_parse_kv_file "$manifest" MANIFEST_TYPES true || fail "Install manifest is corrupt: ${manifest}" 78
    [[ "$INSTALL_PREFIX" == "$PREFIX" ]] || fail "Manifest prefix (${INSTALL_PREFIX}) does not match ${PREFIX}" 78
    if [[ "$INSTALL_MODE" == system && -z "$DESTDIR" ]] && ((EUID != 0)); then
        fail "This is a system installation; run uninstall.sh as root" 77
    fi
}

# safe_dir PATH - refuse to touch system directories
safe_dir() {
    local p="$1" forbidden
    is_absolute_path "$p" || return 1
    for forbidden in / /bin /boot /dev /etc /home /lib /lib64 /opt /proc /root /run /sbin /srv /sys /tmp /usr /usr/local /var /var/log /var/lib /var/backups "$HOME"; do
        [[ "$p" == "$forbidden" ]] && return 1
    done
    return 0
}

remove_scheduler() {
    local -a present=()
    local unit
    for unit in "${UNITS[@]}"; do
        [[ -f "$(D "/etc/systemd/system/${unit}")" ]] && present+=("$unit")
    done
    local cron_file
    cron_file="$(D /etc/cron.d/linux-server-monitor)"
    local user_cron=false
    if [[ "$INSTALL_MODE" == user ]] && lsm_have crontab && crontab -l 2>/dev/null | grep -q '^# BEGIN linux-server-monitor$'; then
        user_cron=true
    fi
    if ((${#present[@]} == 0)) && [[ ! -f "$cron_file" && "$user_cron" != true ]]; then
        info "No scheduled jobs found"
        return 0
    fi
    if ! confirm "Remove scheduled jobs (systemd timers / cron entries)?"; then
        warn "Scheduled jobs kept; they will fail because the application files are removed"
        return 0
    fi
    if ((${#present[@]} > 0)); then
        if [[ -z "$DESTDIR" ]]; then
            run systemctl disable --now linux-server-monitor.timer linux-server-monitor-report.timer linux-server-monitor-backup.timer 2>/dev/null || true
        fi
        for unit in "${present[@]}"; do
            run rm -f -- "$(D "/etc/systemd/system/${unit}")"
        done
        [[ -z "$DESTDIR" ]] && run systemctl daemon-reload
        ok "Removed systemd units: ${present[*]}"
    fi
    if [[ -f "$cron_file" ]]; then
        run rm -f -- "$cron_file"
        ok "Removed /etc/cron.d/linux-server-monitor"
    fi
    if [[ "$user_cron" == true ]]; then
        if [[ "$DRY_RUN" != true ]]; then
            crontab -l 2>/dev/null | sed '/^# BEGIN linux-server-monitor$/,/^# END linux-server-monitor$/d' | crontab -
        fi
        ok "Removed monitoring block from the user crontab"
    fi
}

remove_files() {
    local filelist rel path count=0
    filelist="$(D "${PREFIX}/${FILELIST_NAME}")"
    [[ -f "$filelist" ]] || fail "File list ${filelist} missing; refusing to guess what to delete" 66
    while IFS= read -r rel; do
        [[ -n "$rel" ]] || continue
        # Entries must be relative paths inside the prefix.
        is_contained_path "$rel" && [[ "$rel" != /* ]] || {
            warn "Skipping suspicious entry in file list: ${rel}"
            continue
        }
        path="$(D "${PREFIX}/${rel}")"
        if [[ -f "$path" || -L "$path" ]]; then
            run rm -f -- "$path"
            count=$((count + 1))
        fi
    done <"$filelist"
    ok "Removed ${count} application files"

    if [[ -n "$INSTALL_SYMLINK" && "$INSTALL_SYMLINK" != none ]]; then
        local link
        link="$(D "$INSTALL_SYMLINK")"
        if [[ -L "$link" && "$(readlink -- "$link")" == "${PREFIX}/main.sh" ]]; then
            run rm -f -- "$link"
            ok "Removed command link ${INSTALL_SYMLINK}"
        fi
    fi

    if [[ "$PURGE" == true ]]; then
        run rm -f -- "$(D "${PREFIX}/config/config.conf")" "$(D "${PREFIX}/config/services.conf")" \
            "$(D "${PREFIX}/config/config.conf.new")" "$(D "${PREFIX}/config/services.conf.new")" \
            "$(D "${PREFIX}/config/secrets.conf")"
        ok "Removed configuration"
    else
        info "Configuration preserved in ${PREFIX}/config (use --purge to remove)"
    fi
    run rm -f -- "$(D "${PREFIX}/${MANIFEST_NAME}")" "$(D "${PREFIX}/${FILELIST_NAME}")" "$(D "${PREFIX}/${MARKER_NAME}")"
}

purge_data() {
    local dir
    if [[ "$PURGE" == true ]]; then
        for dir in "$INSTALL_LOG_DIR" "$INSTALL_REPORT_DIR" "$INSTALL_DATA_DIR"; do
            [[ -d "$(D "$dir")" ]] || continue
            safe_dir "$dir" || {
                warn "Refusing to delete protected directory ${dir}"
                continue
            }
            # Backups living inside the data directory are protected separately.
            if [[ "$INSTALL_BACKUP_DIR" == "$dir"/* && "$PURGE_BACKUPS" != true ]]; then
                warn "${dir} contains the backup directory; removing everything except backups"
                run find "$(D "$dir")" -mindepth 1 -maxdepth 1 ! -path "$(D "$INSTALL_BACKUP_DIR")" -exec rm -rf -- {} + || true
                continue
            fi
            run rm -rf -- "$(D "$dir")"
            ok "Removed ${dir}"
        done
    else
        info "Logs, reports and state preserved (use --purge to remove):"
        printf '     %s\n     %s\n     %s\n' "$INSTALL_LOG_DIR" "$INSTALL_REPORT_DIR" "$INSTALL_DATA_DIR"
    fi

    if [[ "$PURGE_BACKUPS" == true && -d "$(D "$INSTALL_BACKUP_DIR")" ]]; then
        safe_dir "$INSTALL_BACKUP_DIR" || fail "Refusing to delete protected directory ${INSTALL_BACKUP_DIR}" 77
        local count
        count="$(find "$(D "$INSTALL_BACKUP_DIR")" -maxdepth 1 -name 'backup_*.tar.gz' | wc -l)"
        printf '%s%s backup archive(s) in %s will be PERMANENTLY deleted.%s\n' "$C_RED" "$count" "$INSTALL_BACKUP_DIR" "$C_RESET"
        local answer=""
        if [[ "$ASSUME_YES" == true ]]; then
            answer="DELETE BACKUPS"
        elif [[ -t 0 ]]; then
            read -r -p "Type DELETE BACKUPS to confirm: " answer
        fi
        if [[ "$answer" == "DELETE BACKUPS" ]]; then
            run rm -rf -- "$(D "$INSTALL_BACKUP_DIR")"
            ok "Removed backups"
        else
            info "Backups preserved"
        fi
    else
        info "Backups preserved in ${INSTALL_BACKUP_DIR}"
    fi
}

remove_empty_dirs() {
    local dir
    for dir in lib scripts systemd cron docs config ""; do
        [[ -d "$(D "${PREFIX}/${dir}")" ]] || continue
        run rmdir -- "$(D "${PREFIX}/${dir}")" 2>/dev/null || true
    done
    if [[ -d "$(D "$PREFIX")" ]]; then
        info "${PREFIX} kept (contains preserved files)"
    else
        ok "Removed ${PREFIX}"
    fi
}

remove_user() {
    [[ "$REMOVE_USER" == true && "$INSTALL_MODE" == system && -z "$DESTDIR" ]] || return 0
    id "$INSTALL_USER" >/dev/null 2>&1 || return 0
    if confirm "Delete service account ${INSTALL_USER}?"; then
        run userdel "$INSTALL_USER"
        ok "Removed account ${INSTALL_USER}"
    fi
}

main() {
    lsm_setup_colors auto
    parse_args "$@"
    load_manifest
    printf '%sUninstalling %s%s\n' "$C_BOLD" "$LSM_SHORT_NAME" "$C_RESET"
    printf '  Installation : %s (%s mode, version %s, installed %s)\n' "$PREFIX" "$INSTALL_MODE" "$INSTALL_VERSION" "$INSTALL_DATE"
    printf '  Scheduler    : %s\n' "$INSTALL_SCHEDULER"
    printf '  Purge data   : %s\n  Purge backups: %s\n\n' "$PURGE" "$PURGE_BACKUPS"
    confirm "Remove the application from ${PREFIX}?" || fail "Uninstall cancelled" 1
    remove_scheduler
    remove_files
    purge_data
    remove_user
    remove_empty_dirs
    printf '\n%sUninstall complete.%s\n' "$C_GREEN" "$C_RESET"
}

main "$@"
