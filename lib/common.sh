#!/usr/bin/env bash
# =============================================================================
# lib/common.sh - Shared core of Linux Server Health Monitoring
#
# Sourcing this file loads every library and provides:
#   * safe configuration loading (whitelisted KEY=VALUE parser, never sourced)
#   * mandatory, type-driven configuration validation
#   * the result model shared by all modules and the report generator
#   * terminal presentation helpers
#   * lock management (flock) and run initialisation (lsm_init)
# =============================================================================

[[ -n "${_LSM_COMMON_SH:-}" ]] && return 0
_LSM_COMMON_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi

# Public constants, used by the scripts that source this library.
# shellcheck disable=SC2034
readonly LSM_VERSION="1.0.0" \
    LSM_NAME="Linux Server Health Monitoring & Automated Administration System" \
    LSM_SHORT_NAME="linux-server-monitor"

# shellcheck source=lib/logger.sh
source "${LSM_ROOT}/lib/logger.sh"
# shellcheck source=lib/error_handler.sh
source "${LSM_ROOT}/lib/error_handler.sh"
# shellcheck source=lib/validation.sh
source "${LSM_ROOT}/lib/validation.sh"
# shellcheck source=lib/dependency_check.sh
source "${LSM_ROOT}/lib/dependency_check.sh"
# shellcheck source=lib/system_info.sh
source "${LSM_ROOT}/lib/system_info.sh"

LSM_QUIET="${LSM_QUIET:-0}"
LSM_CONFIG_FILE="${LSM_CONFIG_FILE:-}"
declare -gA LSM_LOCK_FDS=()

# -----------------------------------------------------------------------------
# Configuration schema: default values and validation types.
# Only keys listed here are accepted from configuration files.
# -----------------------------------------------------------------------------
declare -gA LSM_CONFIG_DEFAULTS=(
    # General / housekeeping
    [LOG_DIR]="./logs" [REPORT_DIR]="./reports" [STATE_DIR]="./data"
    [LOG_LEVEL]="INFO" [LOG_MAX_SIZE_KB]="1024" [LOG_ROTATE_COUNT]="5"
    [LOG_RETENTION_DAYS]="30" [REPORT_RETENTION_DAYS]="30" [BACKUP_RETENTION_DAYS]="7"
    [HISTORY_MAX_ENTRIES]="10000" [MONITOR_INTERVAL]="300" [LOCK_TIMEOUT]="0"
    [USE_COLOR]="auto" [TOP_PROCESS_COUNT]="5" [ALLOW_ROOT]="false"
    # CPU
    [CPU_WARNING_THRESHOLD]="80" [CPU_CRITICAL_THRESHOLD]="90" [CPU_SAMPLE_SECONDS]="2"
    [LOAD_WARNING_PER_CORE]="1.0" [LOAD_CRITICAL_PER_CORE]="2.0"
    [CPU_IOWAIT_WARNING_THRESHOLD]="20" [CPU_IOWAIT_CRITICAL_THRESHOLD]="40"
    # Memory
    [MEMORY_WARNING_THRESHOLD]="80" [MEMORY_CRITICAL_THRESHOLD]="90"
    [SWAP_WARNING_THRESHOLD]="50" [SWAP_CRITICAL_THRESHOLD]="80"
    # Disk
    [DISK_WARNING_THRESHOLD]="80" [DISK_CRITICAL_THRESHOLD]="90"
    [INODE_WARNING_THRESHOLD]="80" [INODE_CRITICAL_THRESHOLD]="90"
    [DISK_EXCLUDE_FSTYPES]="tmpfs devtmpfs squashfs overlay efivarfs proc sysfs cgroup cgroup2 devpts securityfs pstore bpf tracefs debugfs configfs fusectl mqueue hugetlbfs autofs ramfs nsfs binfmt_misc iso9660 fuse.gvfsd-fuse fuse.portal"
    [DISK_EXCLUDE_MOUNTS]="/snap /run /sys /proc /dev"
    [DISK_THRESHOLD_OVERRIDES]="" [DISK_MIN_FREE_MB]="0" [DISK_COMMAND_TIMEOUT]="30"
    # Network
    [NETWORK_SAMPLE_SECONDS]="1"
    [NETWORK_IGNORE_INTERFACES]="lo docker* veth* br-* virbr* vnet* tap* tun* cni* flannel* cali*"
    [NETWORK_REQUIRED_INTERFACES]=""
    [NETWORK_ERROR_WARNING_THRESHOLD]="1" [NETWORK_ERROR_CRITICAL_THRESHOLD]="5"
    # Processes
    [PROCESS_SAMPLE_SECONDS]="1" [PROCESS_CPU_THRESHOLD]="90" [PROCESS_MEMORY_THRESHOLD]="30"
    [ZOMBIE_WARNING_THRESHOLD]="5" [ZOMBIE_CRITICAL_THRESHOLD]="20"
    # Services
    [SERVICES_CONFIG]="./config/services.conf" [ENABLE_AUTO_RECOVERY]="false"
    [AUTO_RECOVERY_MAX_ATTEMPTS]="3" [AUTO_RECOVERY_WINDOW]="3600"
    # Log analysis
    [LOG_SOURCE]="auto" [LOG_ANALYSIS_HOURS]="24"
    [LOG_FILES]="/var/log/syslog /var/log/messages /var/log/auth.log /var/log/secure /var/log/kern.log"
    [LOG_MAX_LINES]="50000" [LOG_SAMPLE_COUNT]="5"
    [LOG_ERROR_WARNING_THRESHOLD]="100" [LOG_ERROR_CRITICAL_THRESHOLD]="500"
    [AUTH_FAILURE_WARNING_THRESHOLD]="10" [AUTH_FAILURE_CRITICAL_THRESHOLD]="50"
    # Backup
    [BACKUP_SOURCE_DIRS]="/etc /home" [BACKUP_DESTINATION]="./backups" [BACKUP_MODE]="full"
    [BACKUP_FULL_INTERVAL_DAYS]="7" [BACKUP_EXCLUDE_PATTERNS]="*.tmp *.swp */.cache/*"
    [BACKUP_COMPRESSION_LEVEL]="6" [BACKUP_MIN_FREE_MB]="1024" [BACKUP_MAX_AGE_HOURS]="26"
    [BACKUP_ONE_FILE_SYSTEM]="true"
    # Alerts
    [ENABLE_TERMINAL_ALERTS]="true" [ENABLE_LOG_ALERTS]="true"
    [ENABLE_EMAIL_ALERTS]="false" [ENABLE_WEBHOOK_ALERTS]="false"
    [ALERT_EMAIL_TO]="" [ALERT_EMAIL_FROM]="" [ALERT_EMAIL_SUBJECT_PREFIX]="[LSM]"
    [WEBHOOK_URL]="" [WEBHOOK_TIMEOUT]="10" [WEBHOOK_ALLOW_HTTP]="false"
    [SECRETS_FILE]="./config/secrets.conf"
    [ALERT_COOLDOWN_SECONDS]="3600" [ALERT_MAX_NOTIFICATIONS_PER_HOUR]="20"
    [ALERT_NOTIFY_MIN_SEVERITY]="WARNING" [ALERT_NOTIFY_RECOVERY]="true"
    # Reports
    [REPORT_FORMATS]="txt html csv" [REPORT_RECENT_EVENTS]="20"
)

declare -gA LSM_CONFIG_TYPES=(
    [LOG_DIR]=path [REPORT_DIR]=path [STATE_DIR]=path
    [LOG_LEVEL]=loglevel [LOG_MAX_SIZE_KB]=posint [LOG_ROTATE_COUNT]=posint
    [LOG_RETENTION_DAYS]=posint [REPORT_RETENTION_DAYS]=posint [BACKUP_RETENTION_DAYS]=posint
    [HISTORY_MAX_ENTRIES]=posint [MONITOR_INTERVAL]=posint [LOCK_TIMEOUT]=uint
    [USE_COLOR]="enum:auto|always|never" [TOP_PROCESS_COUNT]=posint [ALLOW_ROOT]=bool
    [CPU_WARNING_THRESHOLD]=percent [CPU_CRITICAL_THRESHOLD]=percent [CPU_SAMPLE_SECONDS]=posint
    [LOAD_WARNING_PER_CORE]=decimal [LOAD_CRITICAL_PER_CORE]=decimal
    [CPU_IOWAIT_WARNING_THRESHOLD]=percent [CPU_IOWAIT_CRITICAL_THRESHOLD]=percent
    [MEMORY_WARNING_THRESHOLD]=percent [MEMORY_CRITICAL_THRESHOLD]=percent
    [SWAP_WARNING_THRESHOLD]=percent [SWAP_CRITICAL_THRESHOLD]=percent
    [DISK_WARNING_THRESHOLD]=percent [DISK_CRITICAL_THRESHOLD]=percent
    [INODE_WARNING_THRESHOLD]=percent [INODE_CRITICAL_THRESHOLD]=percent
    [DISK_EXCLUDE_FSTYPES]=fslist [DISK_EXCLUDE_MOUNTS]=pathlist
    [DISK_THRESHOLD_OVERRIDES]=diskoverrides [DISK_MIN_FREE_MB]=uint [DISK_COMMAND_TIMEOUT]=posint
    [NETWORK_SAMPLE_SECONDS]=posint [NETWORK_IGNORE_INTERFACES]=globlist
    [NETWORK_REQUIRED_INTERFACES]=iflist
    [NETWORK_ERROR_WARNING_THRESHOLD]=decimal [NETWORK_ERROR_CRITICAL_THRESHOLD]=decimal
    [PROCESS_SAMPLE_SECONDS]=posint [PROCESS_CPU_THRESHOLD]=posint [PROCESS_MEMORY_THRESHOLD]=percent
    [ZOMBIE_WARNING_THRESHOLD]=posint [ZOMBIE_CRITICAL_THRESHOLD]=posint
    [SERVICES_CONFIG]=path [ENABLE_AUTO_RECOVERY]=bool
    [AUTO_RECOVERY_MAX_ATTEMPTS]=posint [AUTO_RECOVERY_WINDOW]=posint
    [LOG_SOURCE]="enum:auto|journal|files" [LOG_ANALYSIS_HOURS]=posint [LOG_FILES]=pathlist
    [LOG_MAX_LINES]=posint [LOG_SAMPLE_COUNT]=uint
    [LOG_ERROR_WARNING_THRESHOLD]=posint [LOG_ERROR_CRITICAL_THRESHOLD]=posint
    [AUTH_FAILURE_WARNING_THRESHOLD]=posint [AUTH_FAILURE_CRITICAL_THRESHOLD]=posint
    [BACKUP_SOURCE_DIRS]=abspathlist [BACKUP_DESTINATION]=path [BACKUP_MODE]="enum:full|incremental"
    [BACKUP_FULL_INTERVAL_DAYS]=posint [BACKUP_EXCLUDE_PATTERNS]=patternlist
    [BACKUP_COMPRESSION_LEVEL]="enum:1|2|3|4|5|6|7|8|9" [BACKUP_MIN_FREE_MB]=uint
    [BACKUP_MAX_AGE_HOURS]=posint [BACKUP_ONE_FILE_SYSTEM]=bool
    [ENABLE_TERMINAL_ALERTS]=bool [ENABLE_LOG_ALERTS]=bool
    [ENABLE_EMAIL_ALERTS]=bool [ENABLE_WEBHOOK_ALERTS]=bool
    [ALERT_EMAIL_TO]=emaillist [ALERT_EMAIL_FROM]=email_opt [ALERT_EMAIL_SUBJECT_PREFIX]=label
    [WEBHOOK_URL]=url_opt [WEBHOOK_TIMEOUT]=posint [WEBHOOK_ALLOW_HTTP]=bool
    [SECRETS_FILE]=path
    [ALERT_COOLDOWN_SECONDS]=uint [ALERT_MAX_NOTIFICATIONS_PER_HOUR]=posint
    [ALERT_NOTIFY_MIN_SEVERITY]=severity [ALERT_NOTIFY_RECOVERY]=bool
    [REPORT_FORMATS]="enumlist:txt|html|csv" [REPORT_RECENT_EVENTS]=posint
)

# Warning/critical pairs that must satisfy WARNING < CRITICAL.
LSM_THRESHOLD_PAIRS=(
    CPU MEMORY SWAP DISK INODE CPU_IOWAIT NETWORK_ERROR ZOMBIE LOG_ERROR AUTH_FAILURE
)
# Path keys resolved relative to LSM_ROOT when not absolute.
LSM_PATH_KEYS=(LOG_DIR REPORT_DIR STATE_DIR BACKUP_DESTINATION SERVICES_CONFIG SECRETS_FILE)

# lsm_config_defaults - assign every default value
lsm_config_defaults() {
    local key
    for key in "${!LSM_CONFIG_DEFAULTS[@]}"; do
        printf -v "$key" '%s' "${LSM_CONFIG_DEFAULTS[$key]}"
    done
}

# _lsm_unquote VARNAME - strip quotes / inline comments from a raw value
_lsm_unquote() {
    local -n __v="$1"
    local raw="$__v"
    local re_dq='^"([^"]*)"[[:space:]]*(#.*)?$'
    local re_sq="^'([^']*)'[[:space:]]*(#.*)?\$"
    if [[ "$raw" == \"* ]]; then
        [[ "$raw" =~ $re_dq ]] || return 1
        __v="${BASH_REMATCH[1]}"
    elif [[ "$raw" == \'* ]]; then
        [[ "$raw" =~ $re_sq ]] || return 1
        __v="${BASH_REMATCH[1]}"
    else
        raw="${raw%%[[:space:]]#*}"
        [[ "$raw" == \#* ]] && raw=""
        raw="${raw%"${raw##*[![:space:]]}"}"
        __v="$raw"
    fi
    return 0
}

# lsm_parse_kv_file FILE ALLOWED_ASSOC_NAME [STRICT_UNKNOWN]
# Parse a KEY=VALUE file and assign only whitelisted keys as global variables.
# Values are treated as plain data: command/variable substitution is rejected.
lsm_parse_kv_file() {
    local file="$1" strict="${3:-false}"
    local -n __allowed="$2"
    local line key value lineno=0 errors=0

    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ ! "$line" =~ ^[[:space:]]*([A-Z][A-Z0-9_]*)[[:space:]]*=(.*)$ ]]; then
            log_error "${file}:${lineno}: invalid syntax (expected KEY=VALUE)"
            errors=$((errors + 1))
            continue
        fi
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        value="${value#"${value%%[![:space:]]*}"}"
        if ! _lsm_unquote value; then
            log_error "${file}:${lineno}: unbalanced quotes in value of ${key}"
            errors=$((errors + 1))
            continue
        fi
        # shellcheck disable=SC2016 # literal patterns, deliberately not expanded
        if [[ "$value" == *'`'* || "$value" == *'$('* || "$value" == *'${'* || "$value" == *';'* || "$value" == *'|'* ]]; then
            log_error "${file}:${lineno}: ${key} contains shell metacharacters; command substitution is never allowed"
            errors=$((errors + 1))
            continue
        fi
        if [[ -z "${__allowed[$key]+set}" ]]; then
            if [[ "$strict" == true ]]; then
                log_error "${file}:${lineno}: unknown key ${key}"
                errors=$((errors + 1))
            else
                log_warning "${file}:${lineno}: unknown key ${key} ignored"
            fi
            continue
        fi
        printf -v "$key" '%s' "$value"
    done <"$file"

    ((errors == 0))
}

# lsm_check_file_security FILE [secret]
# Configuration must not be world-writable and must be owned by root or the
# current user. Secret files must additionally be inaccessible to others.
lsm_check_file_security() {
    local file="$1" kind="${2:-config}" mode owner_uid
    read -r mode owner_uid < <(stat -L -c '%a %u' -- "$file")
    if ((8#$mode & 8#002)); then
        log_error "Refusing to use world-writable ${kind} file ${file} (mode ${mode}); run: chmod o-w '${file}'"
        return 1
    fi
    if [[ "$owner_uid" != 0 && "$owner_uid" != "$EUID" ]]; then
        log_error "Refusing to use ${kind} file ${file}: owned by uid ${owner_uid}, expected root or uid ${EUID}"
        return 1
    fi
    if [[ "$kind" == secret ]] && ((8#$mode & 8#077)); then
        log_error "Secrets file ${file} must not be accessible by group/others (mode ${mode}); run: chmod 600 '${file}'"
        return 1
    fi
    return 0
}

# lsm_resolve_path PATH - absolute paths unchanged; relative => under LSM_ROOT
lsm_resolve_path() {
    local p="$1"
    if [[ "$p" == /* ]]; then
        printf '%s' "$p"
    else
        p="${p#./}"
        printf '%s/%s' "$LSM_ROOT" "$p"
    fi
}

# lsm_validate_config - validate every key; reports all problems at once
lsm_validate_config() {
    local key errors=0 norm pair w c
    local re_label='^[][A-Za-z0-9 ._:-]{0,64}$'
    for key in "${!LSM_CONFIG_TYPES[@]}"; do
        # Accept yes/no/on/off/1/0 for booleans and normalise them.
        if [[ "${LSM_CONFIG_TYPES[$key]}" == bool ]] && norm="$(normalize_bool "${!key}")"; then
            printf -v "$key" '%s' "$norm"
        fi
        if [[ "${LSM_CONFIG_TYPES[$key]}" == label ]]; then
            [[ "${!key}" =~ $re_label ]] && continue
            log_error "Invalid value for ${key}: '${!key}' (letters, digits, spaces and []._:- only)"
            errors=$((errors + 1))
            continue
        fi
        if ! validate_value "${LSM_CONFIG_TYPES[$key]}" "${!key}"; then
            log_error "Invalid value for ${key}: '${!key}' (expected ${LSM_CONFIG_TYPES[$key]})"
            errors=$((errors + 1))
        fi
    done
    ((errors == 0)) || return 1

    for pair in "${LSM_THRESHOLD_PAIRS[@]}"; do
        w="${pair}_WARNING_THRESHOLD"
        c="${pair}_CRITICAL_THRESHOLD"
        if ! float_lt "${!w}" "${!c}"; then
            log_error "${w} (${!w}) must be lower than ${c} (${!c})"
            errors=$((errors + 1))
        fi
    done
    if ! float_lt "$LOAD_WARNING_PER_CORE" "$LOAD_CRITICAL_PER_CORE"; then
        log_error "LOAD_WARNING_PER_CORE must be lower than LOAD_CRITICAL_PER_CORE"
        errors=$((errors + 1))
    fi
    if ((CPU_SAMPLE_SECONDS > 60 || NETWORK_SAMPLE_SECONDS > 60 || PROCESS_SAMPLE_SECONDS > 60)); then
        log_error "Sampling intervals (CPU/NETWORK/PROCESS_SAMPLE_SECONDS) must be 60 seconds or less"
        errors=$((errors + 1))
    fi
    if ((MONITOR_INTERVAL < 30)); then
        log_error "MONITOR_INTERVAL must be at least 30 seconds"
        errors=$((errors + 1))
    fi
    if [[ "$ENABLE_EMAIL_ALERTS" == true && -z "$ALERT_EMAIL_TO" ]]; then
        log_error "ENABLE_EMAIL_ALERTS=true requires ALERT_EMAIL_TO"
        errors=$((errors + 1))
    fi
    if [[ -n "$WEBHOOK_URL" && "$WEBHOOK_ALLOW_HTTP" != true ]] && ! is_https_url "$WEBHOOK_URL"; then
        log_error "WEBHOOK_URL must use https:// (set WEBHOOK_ALLOW_HTTP=true to override)"
        errors=$((errors + 1))
    fi
    local dir
    local -a dirs
    read -r -a dirs <<<"$BACKUP_SOURCE_DIRS"
    for dir in "${dirs[@]}"; do
        if [[ "$dir" == "/" ]]; then
            log_error "BACKUP_SOURCE_DIRS must not contain '/'; list the directories to protect explicitly"
            errors=$((errors + 1))
        fi
        if [[ "${dir}/" =~ /\.\.?/ || "$dir" == *//* ]]; then
            log_error "BACKUP_SOURCE_DIRS entry '${dir}' must be a normalised absolute path"
            errors=$((errors + 1))
        fi
    done
    ((errors == 0))
}

# lsm_load_config [FILE] - defaults, then FILE, then validation (mandatory)
lsm_load_config() {
    local file="${1:-${LSM_CONFIG_FILE:-${LSM_ROOT}/config/config.conf}}"
    lsm_config_defaults

    if [[ ! -e "$file" ]]; then
        log_error "Configuration file not found: ${file}"
        return 1
    fi
    if [[ ! -f "$file" || ! -r "$file" ]]; then
        log_error "Configuration file is not a readable regular file: ${file}"
        return 1
    fi
    lsm_check_file_security "$file" config || return 1
    if ! lsm_parse_kv_file "$file" LSM_CONFIG_TYPES false; then
        log_error "Configuration file ${file} contains errors"
        return 1
    fi
    LSM_CONFIG_FILE="$(readlink -f -- "$file")"
    lsm_validate_config || {
        log_error "Configuration validation failed for ${LSM_CONFIG_FILE}"
        return 1
    }

    local key
    for key in "${LSM_PATH_KEYS[@]}"; do
        printf -v "$key" '%s' "$(lsm_resolve_path "${!key}")"
    done
    log_debug "Configuration loaded from ${LSM_CONFIG_FILE}"
    return 0
}

# lsm_show_config - print the effective configuration (secrets masked)
lsm_show_config() {
    local key value
    printf '# Effective configuration (%s)\n' "${LSM_CONFIG_FILE:-defaults}"
    while IFS= read -r key; do
        value="${!key}"
        [[ "$key" == WEBHOOK_URL && -n "$value" ]] && value="***configured***"
        printf '%s="%s"\n' "$key" "$value"
    done < <(printf '%s\n' "${!LSM_CONFIG_TYPES[@]}" | sort)
}

# -----------------------------------------------------------------------------
# Terminal presentation
# -----------------------------------------------------------------------------
lsm_setup_colors() {
    local mode="${1:-${USE_COLOR:-auto}}"
    local enable=false
    case "$mode" in
        always) enable=true ;;
        never) enable=false ;;
        *) [[ -t 1 && "${TERM:-dumb}" != dumb && -z "${NO_COLOR:-}" ]] && enable=true ;;
    esac
    if [[ "$enable" == true ]]; then
        C_RESET=$'\e[0m' C_BOLD=$'\e[1m' C_DIM=$'\e[2m' C_RED=$'\e[31m'
        C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m' C_BLUE=$'\e[34m' C_CYAN=$'\e[36m'
    else
        C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN=""
    fi
}

lsm_is_quiet() { [[ "${LSM_QUIET}" == 1 ]]; }

lsm_status_color() {
    case "$1" in
        OK) printf '%s' "$C_GREEN" ;;
        WARNING) printf '%s' "$C_YELLOW" ;;
        CRITICAL) printf '%s' "$C_RED" ;;
        UNKNOWN) printf '%s' "$C_CYAN" ;;
        *) printf '%s' "$C_BLUE" ;;
    esac
}

# lsm_badge STATUS - fixed-width coloured status label
lsm_badge() {
    printf '%s[%-8s]%s' "$(lsm_status_color "$1")" "$1" "$C_RESET"
}

lsm_print_header() {
    lsm_is_quiet && return 0
    local title="$1" line
    printf -v line '%*s' 78 ''
    line="${line// /=}"
    printf '\n%s%s%s\n%s  %s%s\n%s%s%s\n' "$C_BOLD" "$line" "$C_RESET" "$C_BOLD" "$title" "$C_RESET" "$C_BOLD" "$line" "$C_RESET"
}

lsm_print_section() {
    lsm_is_quiet && return 0
    printf '\n%s-- %s %s\n' "$C_CYAN" "$1" "$C_RESET"
}

# lsm_kv LABEL VALUE [STATUS]
lsm_kv() {
    lsm_is_quiet && return 0
    if [[ -n "${3:-}" ]]; then
        printf '  %-28s %-34s %s\n' "$1" "$2" "$(lsm_badge "$3")"
    else
        printf '  %-28s %s\n' "$1" "$2"
    fi
}

lsm_print() {
    lsm_is_quiet && return 0
    printf '%s\n' "$@"
}

# -----------------------------------------------------------------------------
# Numeric helpers (awk keeps us independent from bc)
# -----------------------------------------------------------------------------

# lsm_pct PART TOTAL - percentage with one decimal; 0.0 when TOTAL is 0
lsm_pct() {
    awk -v p="$1" -v t="$2" 'BEGIN { if (t + 0 <= 0) { print "0.0"; exit } printf "%.1f\n", (p * 100) / t }'
}

# lsm_threshold_status VALUE WARN CRIT - prints OK, WARNING or CRITICAL
lsm_threshold_status() {
    awk -v v="$1" -v w="$2" -v c="$3" 'BEGIN {
        if (v + 0 >= c + 0) print "CRITICAL"; else if (v + 0 >= w + 0) print "WARNING"; else print "OK" }'
}

# lsm_human_bytes BYTES - 1.5G style output
lsm_human_bytes() {
    awk -v b="$1" 'BEGIN {
        split("B KiB MiB GiB TiB PiB", u, " "); i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        if (i == 1) printf "%d %s\n", b, u[i]; else printf "%.1f %s\n", b, u[i] }'
}

# lsm_html_escape TEXT
lsm_html_escape() {
    local s="$1"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    s="${s//\"/&quot;}"
    s="${s//\'/&#39;}"
    printf '%s' "$s"
}

# lsm_json_escape TEXT
lsm_json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    # Strip any remaining control characters.
    s="$(printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037')"
    printf '%s' "$s"
}

# lsm_csv_field TEXT - RFC 4180 quoting; neutralises spreadsheet formulas
lsm_csv_field() {
    local s="$1"
    [[ "$s" =~ ^[=+@-] && ! "$s" =~ ^-?[0-9.]+%?$ ]] && s="'${s}"
    s="${s//\"/\"\"}"
    printf '"%s"' "$s"
}

# lsm_trim_file FILE MAX_LINES [HEADER_LINES] - keep only the newest lines
lsm_trim_file() {
    local file="$1" max="$2" header="${3:-0}" lines tmp
    [[ -f "$file" ]] || return 0
    lines=$(wc -l <"$file")
    ((lines > max + header)) || return 0
    tmp="$(mktemp "${file}.XXXXXX")"
    {
        ((header > 0)) && awk -v h="$header" 'NR <= h' "$file"
        tail -n "$max" -- "$file"
    } >"$tmp"
    chmod --reference="$file" "$tmp" 2>/dev/null || true
    mv -f -- "$tmp" "$file"
}

# lsm_now_epoch - seconds since the epoch, without forking
lsm_now_epoch() { printf '%(%s)T' -1; }
lsm_now_iso() { printf '%(%Y-%m-%dT%H:%M:%S%z)T' -1; }

# -----------------------------------------------------------------------------
# Result model
# Each check appends one TSV line:
#   timestamp  component  check  value  status  message
# Details (tables, samples) are stored per component as plain text.
# Using files lets isolated module subshells contribute results safely.
# -----------------------------------------------------------------------------
LSM_RESULTS_FILE=""
LSM_DETAIL_DIR=""
declare -gA LSM_MODULES_RUN=()

lsm_results_init() {
    lsm_create_run_dir
    LSM_RESULTS_FILE="${LSM_RUN_DIR}/results.tsv"
    LSM_DETAIL_DIR="${LSM_RUN_DIR}/details"
    : >"$LSM_RESULTS_FILE"
    mkdir -p -- "$LSM_DETAIL_DIR"
    LSM_MODULES_RUN=()
}

_lsm_clean_field() {
    local s="$1"
    s="${s//$'\t'/ }"
    s="${s//$'\n'/ }"
    s="${s//$'\r'/ }"
    printf '%s' "$s"
}

# lsm_record_result COMPONENT CHECK VALUE STATUS MESSAGE
lsm_record_result() {
    [[ -n "$LSM_RESULTS_FILE" ]] || lsm_results_init
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(lsm_now_iso)" \
        "$(_lsm_clean_field "$1")" "$(_lsm_clean_field "$2")" "$(_lsm_clean_field "$3")" \
        "$(_lsm_clean_field "$4")" "$(_lsm_clean_field "$5")" >>"$LSM_RESULTS_FILE"
}

# lsm_record_detail COMPONENT TITLE  (detail text read from stdin)
lsm_record_detail() {
    [[ -n "$LSM_DETAIL_DIR" ]] || lsm_results_init
    local component="$1" title="$2"
    {
        printf '### %s\n' "$title"
        cat
        printf '\n'
    } >>"${LSM_DETAIL_DIR}/${component}.txt"
}

# lsm_status_rank STATUS - numeric severity used for aggregation
lsm_status_rank() {
    case "$1" in
        CRITICAL) printf '3' ;;
        WARNING) printf '2' ;;
        UNKNOWN) printf '1' ;;
        *) printf '0' ;;
    esac
}

# lsm_worst_status [COMPONENT] - worst status recorded (overall or per component)
lsm_worst_status() {
    local component="${1:-}"
    [[ -s "${LSM_RESULTS_FILE:-}" ]] || {
        printf 'OK'
        return 0
    }
    awk -F'\t' -v c="$component" '
        BEGIN { r["OK"]=0; r["INFO"]=0; r["UNKNOWN"]=1; r["WARNING"]=2; r["CRITICAL"]=3; best=0; name="OK" }
        c == "" || $2 == c { if (($5 in r) && r[$5] > best) { best = r[$5]; name = $5 } }
        END { print name }' "$LSM_RESULTS_FILE"
}

# lsm_status_exit_code STATUS - Nagios-style exit code
lsm_status_exit_code() {
    case "$1" in
        CRITICAL) printf '%s' "$EXIT_CRITICAL" ;;
        WARNING) printf '%s' "$EXIT_WARNING" ;;
        UNKNOWN) printf '%s' "$EXIT_UNKNOWN" ;;
        *) printf '%s' "$EXIT_OK" ;;
    esac
}

# lsm_count_status STATUS - number of results with STATUS
lsm_count_status() {
    [[ -s "${LSM_RESULTS_FILE:-}" ]] || {
        printf '0'
        return 0
    }
    awk -F'\t' -v s="$1" '$5 == s { n++ } END { print n + 0 }' "$LSM_RESULTS_FILE"
}

# lsm_run_module NAME FUNCTION - run a module isolated; failures => UNKNOWN
lsm_run_module() {
    local name="$1" fn="$2"
    if [[ -n "${LSM_MODULES_RUN[$name]:-}" ]]; then
        log_debug "Module ${name} already ran in this execution; reusing its results"
        return 0
    fi
    LSM_MODULES_RUN[$name]=1
    log_debug "Running module ${name}"
    lsm_run_isolated "$fn"
    if ((LSM_ISOLATED_RC != 0)); then
        if ((LSM_ISOLATED_RC == EXIT_INTERRUPTED || LSM_ISOLATED_RC == 143)); then
            lsm_die "$EXIT_INTERRUPTED" "Interrupted while running module ${name}"
        fi
        log_error "Module ${name} failed with exit code ${LSM_ISOLATED_RC}"
        lsm_record_result "$name" "module_execution" "exit ${LSM_ISOLATED_RC}" "UNKNOWN" \
            "Module ${name} did not complete; see ${LSM_LOG_FILE:-the log} for details"
    fi
    return 0
}

# -----------------------------------------------------------------------------
# Locking (flock) - prevents overlapping executions
# -----------------------------------------------------------------------------

# lsm_acquire_lock NAME [TIMEOUT_SECONDS]
lsm_acquire_lock() {
    local name="$1" timeout="${2:-${LOCK_TIMEOUT:-0}}"
    local dir="${STATE_DIR}/locks" file fd
    mkdir -p -- "$dir"
    file="${dir}/${name}.lock"
    exec {fd}>>"$file" || {
        log_error "Cannot open lock file ${file}"
        return 1
    }
    if ((timeout > 0)); then
        flock -w "$timeout" "$fd" || {
            exec {fd}>&-
            return 1
        }
    else
        flock -n "$fd" || {
            exec {fd}>&-
            return 1
        }
    fi
    printf '%s\n' "${BASHPID:-$$}" >"${file}.pid" 2>/dev/null || true
    LSM_LOCK_FDS[$name]="$fd"
    log_debug "Acquired lock ${name} (${file})"
    return 0
}

lsm_release_lock() {
    local name="$1" fd="${LSM_LOCK_FDS[$1]:-}"
    [[ -n "$fd" ]] || return 0
    rm -f -- "${STATE_DIR}/locks/${name}.lock.pid"
    flock -u "$fd" 2>/dev/null || true
    exec {fd}>&-
    unset 'LSM_LOCK_FDS[$name]'
}

lsm_release_all_locks() {
    local name
    for name in "${!LSM_LOCK_FDS[@]}"; do
        lsm_release_lock "$name"
    done
}

# -----------------------------------------------------------------------------
# Initialisation
# -----------------------------------------------------------------------------

# lsm_check_privileges - least privilege: refuse root unless ALLOW_ROOT=true
lsm_check_privileges() {
    if ((EUID == 0)) && [[ "${ALLOW_ROOT}" != true ]]; then
        log_error "Refusing to run as root. Run as an unprivileged user (e.g. 'sudo -u lsmonitor ...')"
        log_error "or set ALLOW_ROOT=true in the configuration if root access is genuinely required."
        return 1
    fi
    return 0
}

# lsm_init_dirs - create runtime directories with restrictive permissions
lsm_init_dirs() {
    local dir
    for dir in "$LOG_DIR" "$REPORT_DIR" "$STATE_DIR" "${STATE_DIR}/history" "${STATE_DIR}/locks"; do
        if ! mkdir -p -- "$dir" 2>/dev/null; then
            log_error "Cannot create directory ${dir} (permission denied?)"
            return 1
        fi
        if [[ ! -w "$dir" ]]; then
            log_error "Directory ${dir} is not writable by $(id -un)"
            return 1
        fi
    done
    return 0
}

# lsm_init [CONFIG_FILE] - full initialisation for an entry point
lsm_init() {
    umask 027
    lsm_install_traps
    lsm_setup_colors "${LSM_COLOR_OVERRIDE:-auto}"
    lsm_check_core_deps || exit "$EXIT_DEPENDENCY"
    lsm_load_config "${1:-}" || exit "$EXIT_CONFIG"
    lsm_setup_colors "${LSM_COLOR_OVERRIDE:-$USE_COLOR}"
    LSM_FILE_LEVEL="$LOG_LEVEL"
    lsm_check_privileges || exit "$EXIT_PERMISSION"
    lsm_init_dirs || exit "$EXIT_PERMISSION"
    log_init "$LOG_DIR" "$LOG_MAX_SIZE_KB" "$LOG_ROTATE_COUNT"
    lsm_create_run_dir
    lsm_results_init
    lsm_register_cleanup lsm_release_all_locks
}

# lsm_module_main COMPONENT RUN_FUNCTION ARGS...
# Shared entry point that makes every module independently executable.
lsm_module_main() {
    local component="$1" fn="$2"
    shift 2
    local config=""
    while (($# > 0)); do
        case "$1" in
            -c | --config)
                [[ -n "${2:-}" ]] || {
                    printf 'Error: %s requires a file argument\n' "$1" >&2
                    exit "$EXIT_USAGE"
                }
                config="$2"
                shift 2
                ;;
            -v | --verbose) LSM_CONSOLE_LEVEL=DEBUG && shift ;;
            -q | --quiet) LSM_QUIET=1 LSM_CONSOLE_LEVEL=ERROR && shift ;;
            --no-color) LSM_COLOR_OVERRIDE=never && shift ;;
            -h | --help)
                printf 'Usage: %s [--config FILE] [--verbose] [--quiet] [--no-color]\n' "${0##*/}"
                printf 'Runs the %s check of %s.\n' "$component" "$LSM_NAME"
                exit 0
                ;;
            *)
                printf 'Error: unknown option: %s (see --help)\n' "$1" >&2
                exit "$EXIT_USAGE"
                ;;
        esac
    done
    lsm_init "$config"
    log_set_component "$component"
    lsm_acquire_lock monitor || lsm_die "$EXIT_LOCKED" "Another monitoring run is in progress (lock: ${STATE_DIR}/locks/monitor.lock)"
    lsm_run_module "$component" "$fn"
    exit "$(lsm_status_exit_code "$(lsm_worst_status)")"
}
