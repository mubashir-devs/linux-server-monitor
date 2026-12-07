#!/usr/bin/env bash
# =============================================================================
# lib/logger.sh - Centralized logging library
#
# Provides timestamped, levelled logging to the console and to persistent log
# files, size-based log rotation and error/warning counters.
#
# Levels (ascending): DEBUG < INFO < SUCCESS < WARNING < ERROR
#
#   LSM_CONSOLE_LEVEL  minimum level written to the console (stderr)
#   LSM_FILE_LEVEL     minimum level written to the log file
#   LSM_LOG_COMPONENT  component tag included in every line (e.g. "cpu")
#
# Log line format (identical in every module):
#   2026-12-07 20:31:05 [WARNING] [disk] /var usage 85% exceeds warning (80%)
# =============================================================================

[[ -n "${_LSM_LOGGER_SH:-}" ]] && return 0
_LSM_LOGGER_SH=1

declare -gA _LSM_LEVEL_NUM=([DEBUG]=10 [INFO]=20 [SUCCESS]=25 [WARNING]=30 [ERROR]=40 [NONE]=99)

LSM_CONSOLE_LEVEL="${LSM_CONSOLE_LEVEL:-WARNING}"
LSM_FILE_LEVEL="${LSM_FILE_LEVEL:-INFO}"
LSM_LOG_COMPONENT="${LSM_LOG_COMPONENT:-main}"
LSM_LOG_FILE=""
LSM_ERROR_LOG_FILE=""
LSM_ERROR_COUNT=0
LSM_WARNING_COUNT=0

# Colour codes are (re)initialised by lsm_setup_colors in common.sh.
: "${C_RESET:=}" "${C_RED:=}" "${C_GREEN:=}" "${C_YELLOW:=}" "${C_BLUE:=}" "${C_DIM:=}" "${C_BOLD:=}" "${C_CYAN:=}"

# _lsm_log LEVEL MESSAGE...
_lsm_log() {
    local level="$1"
    shift
    local msg="$*"
    local num="${_LSM_LEVEL_NUM[$level]:-20}"
    local console_min="${_LSM_LEVEL_NUM[${LSM_CONSOLE_LEVEL}]:-30}"
    local file_min="${_LSM_LEVEL_NUM[${LSM_FILE_LEVEL}]:-20}"
    local ts

    # Neutralise log injection: a message can never span several lines.
    msg="${msg//$'\n'/ }"
    msg="${msg//$'\r'/ }"
    printf -v ts '%(%Y-%m-%d %H:%M:%S)T' -1

    case "$level" in
        ERROR) LSM_ERROR_COUNT=$((LSM_ERROR_COUNT + 1)) ;;
        WARNING) LSM_WARNING_COUNT=$((LSM_WARNING_COUNT + 1)) ;;
    esac

    local line
    printf -v line '%s [%-7s] [%s] %s' "$ts" "$level" "$LSM_LOG_COMPONENT" "$msg"

    if ((num >= console_min)); then
        local color=""
        case "$level" in
            DEBUG) color="$C_DIM" ;;
            INFO) color="$C_BLUE" ;;
            SUCCESS) color="$C_GREEN" ;;
            WARNING) color="$C_YELLOW" ;;
            ERROR) color="$C_RED" ;;
        esac
        printf '%s%s%s\n' "$color" "$line" "$C_RESET" >&2
    fi

    if [[ -n "$LSM_LOG_FILE" ]] && ((num >= file_min)); then
        if ! printf '%s\n' "$line" >>"$LSM_LOG_FILE" 2>/dev/null; then
            printf '%s[WARNING] cannot write to log file %s; file logging disabled%s\n' \
                "$C_YELLOW" "$LSM_LOG_FILE" "$C_RESET" >&2
            LSM_LOG_FILE=""
        fi
    fi

    if [[ "$level" == "ERROR" && -n "$LSM_ERROR_LOG_FILE" ]]; then
        printf '%s\n' "$line" >>"$LSM_ERROR_LOG_FILE" 2>/dev/null || true
    fi
    return 0
}

log_debug() { _lsm_log DEBUG "$@"; }
log_info() { _lsm_log INFO "$@"; }
log_success() { _lsm_log SUCCESS "$@"; }
log_warning() { _lsm_log WARNING "$@"; }
log_error() { _lsm_log ERROR "$@"; }

# log_set_component NAME - tag subsequent log lines with NAME
log_set_component() { LSM_LOG_COMPONENT="${1:-main}"; }

# log_rotate FILE MAX_KB KEEP
# Rotate FILE to FILE.1.gz ... FILE.KEEP.gz when it is larger than MAX_KB.
# Rotation is serialised with flock so concurrent runs cannot clobber files.
log_rotate() {
    local file="$1" max_kb="${2:-1024}" keep="${3:-5}"
    [[ -f "$file" ]] || return 0

    local size_kb
    size_kb=$(($(stat -c %s -- "$file" 2>/dev/null || echo 0) / 1024))
    ((size_kb >= max_kb)) || return 0

    local lock_fd
    exec {lock_fd}>>"${file}.rotate.lock" || return 0
    if ! flock -n "$lock_fd"; then
        exec {lock_fd}>&-
        return 0
    fi

    local i
    rm -f -- "${file}.${keep}.gz"
    for ((i = keep - 1; i >= 1; i--)); do
        [[ -f "${file}.${i}.gz" ]] && mv -f -- "${file}.${i}.gz" "${file}.$((i + 1)).gz"
    done
    if gzip -c -- "$file" >"${file}.1.gz.tmp" 2>/dev/null; then
        mv -f -- "${file}.1.gz.tmp" "${file}.1.gz"
        chmod 640 "${file}.1.gz" 2>/dev/null || true
        : >"$file"
    else
        rm -f -- "${file}.1.gz.tmp"
    fi

    flock -u "$lock_fd"
    exec {lock_fd}>&-
    return 0
}

# log_init LOG_DIR [MAX_KB] [KEEP]
# Enable persistent logging into LOG_DIR/lsm.log and LOG_DIR/errors.log.
log_init() {
    local dir="$1" max_kb="${2:-1024}" keep="${3:-5}"

    if ! mkdir -p -- "$dir" 2>/dev/null || [[ ! -w "$dir" ]]; then
        printf '%s[WARNING] log directory %s is not writable; logging to console only%s\n' \
            "$C_YELLOW" "$dir" "$C_RESET" >&2
        LSM_LOG_FILE=""
        LSM_ERROR_LOG_FILE=""
        return 0
    fi

    LSM_LOG_FILE="${dir}/lsm.log"
    LSM_ERROR_LOG_FILE="${dir}/errors.log"
    local f
    for f in "$LSM_LOG_FILE" "$LSM_ERROR_LOG_FILE"; do
        if [[ ! -e "$f" ]]; then
            : >"$f" 2>/dev/null || true
            chmod 640 "$f" 2>/dev/null || true
        fi
        log_rotate "$f" "$max_kb" "$keep"
    done
    return 0
}
