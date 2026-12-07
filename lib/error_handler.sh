#!/usr/bin/env bash
# =============================================================================
# lib/error_handler.sh - Centralized error, signal and cleanup handling
#
# * ERR trap reports the failing command, its exit status, file and line.
# * INT/TERM/HUP traps abort cleanly with conventional exit codes.
# * EXIT trap runs registered cleanup hooks and removes the per-run temporary
#   directory, so no temporary files are ever left behind.
# * lsm_die prints a meaningful message and exits with a specific code.
# =============================================================================

# Exit-code constants and state flags are consumed by the scripts that source this file.
# shellcheck disable=SC2034

[[ -n "${_LSM_ERROR_HANDLER_SH:-}" ]] && return 0
_LSM_ERROR_HANDLER_SH=1

# Exit codes (Nagios-compatible 0-3, sysexits.h-style for operational errors).
readonly EXIT_OK=0
readonly EXIT_WARNING=1
readonly EXIT_CRITICAL=2
readonly EXIT_UNKNOWN=3
readonly EXIT_USAGE=64
readonly EXIT_DEPENDENCY=69
readonly EXIT_INTERNAL=70
readonly EXIT_IO=74
readonly EXIT_LOCKED=75
readonly EXIT_PERMISSION=77
readonly EXIT_CONFIG=78
readonly EXIT_INTERRUPTED=130

LSM_CLEANUP_HOOKS=()
LSM_RUN_DIR="${LSM_RUN_DIR:-}"
LSM_INTERRUPTED=0
_LSM_MAIN_PID="${BASHPID:-$$}"

# lsm_err_trap EXIT_STATUS LINE COMMAND
lsm_err_trap() {
    local rc="$1" line="$2" cmd="$3"
    local src="${BASH_SOURCE[1]:-unknown}"
    local fn="${FUNCNAME[1]:-main}"
    log_error "Command failed (exit ${rc}) in ${fn}() at ${src##*/}:${line}: ${cmd}"
    if [[ "${LSM_CONSOLE_LEVEL:-}" == "DEBUG" ]]; then
        local i
        for ((i = 1; i < ${#FUNCNAME[@]}; i++)); do
            log_debug "  at ${FUNCNAME[$i]}() ${BASH_SOURCE[$i]##*/}:${BASH_LINENO[$((i - 1))]}"
        done
    fi
}

# lsm_signal_trap SIGNAL
lsm_signal_trap() {
    local sig="$1"
    LSM_INTERRUPTED=1
    trap - ERR
    log_warning "Received SIG${sig}; aborting and cleaning up"
    case "$sig" in
        INT) exit "$EXIT_INTERRUPTED" ;;
        TERM) exit 143 ;;
        HUP) exit 129 ;;
        *) exit "$EXIT_INTERNAL" ;;
    esac
}

# lsm_register_cleanup FUNCTION - run FUNCTION when the program exits
lsm_register_cleanup() { LSM_CLEANUP_HOOKS+=("$1"); }

lsm_exit_trap() {
    local rc=$?
    trap - ERR
    # Subshells inherit nothing here, but guard anyway: only the main process
    # may remove the shared run directory.
    if [[ "${BASHPID:-$$}" != "$_LSM_MAIN_PID" ]]; then
        return "$rc"
    fi
    local hook
    for hook in "${LSM_CLEANUP_HOOKS[@]}"; do
        "$hook" || true
    done
    if [[ -n "$LSM_RUN_DIR" && -d "$LSM_RUN_DIR" && "$LSM_RUN_DIR" == */lsm-run.* ]]; then
        rm -rf -- "$LSM_RUN_DIR"
    fi
    return "$rc"
}

# lsm_install_traps - enable strict-mode error, signal and exit handling
lsm_install_traps() {
    _LSM_MAIN_PID="${BASHPID:-$$}"
    trap 'lsm_err_trap "$?" "$LINENO" "$BASH_COMMAND"' ERR
    trap 'lsm_signal_trap INT' INT
    trap 'lsm_signal_trap TERM' TERM
    trap 'lsm_signal_trap HUP' HUP
    trap 'lsm_exit_trap' EXIT
}

# lsm_die EXIT_CODE MESSAGE...
lsm_die() {
    local code="$1"
    shift
    trap - ERR
    log_error "$*"
    exit "$code"
}

# lsm_create_run_dir - private per-run directory for temporary files
lsm_create_run_dir() {
    if [[ -n "$LSM_RUN_DIR" && -d "$LSM_RUN_DIR" ]]; then
        return 0
    fi
    LSM_RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lsm-run.XXXXXXXXXX")" ||
        lsm_die "$EXIT_IO" "Unable to create a temporary directory in ${TMPDIR:-/tmp}"
    chmod 700 "$LSM_RUN_DIR"
}

# lsm_mktemp VARNAME [SUFFIX] - create a private temp file, store path in VARNAME
lsm_mktemp() {
    local -n __lsm_tmp_ref="$1"
    lsm_create_run_dir
    __lsm_tmp_ref="$(mktemp "${LSM_RUN_DIR}/tmp.XXXXXXXXXX${2:-}")"
    chmod 600 "$__lsm_tmp_ref"
}

# lsm_mktemp_dir VARNAME - create a private temp directory
lsm_mktemp_dir() {
    local -n __lsm_tmpd_ref="$1"
    lsm_create_run_dir
    __lsm_tmpd_ref="$(mktemp -d "${LSM_RUN_DIR}/dir.XXXXXXXXXX")"
    chmod 700 "$__lsm_tmpd_ref"
}

# lsm_run_isolated FUNCTION [ARGS...]
# Run FUNCTION in a subshell with strict mode active, so a failure inside one
# monitoring module can never abort the others.
#
# Always returns 0; the subshell's exit status is stored in LSM_ISOLATED_RC.
# (Returning it directly would tempt callers into `f || rc=$?`, and bash
# silently disables errexit inside any function called from an || list.)
LSM_ISOLATED_RC=0
lsm_run_isolated() {
    set +e
    trap - ERR
    (
        trap 'lsm_err_trap "$?" "$LINENO" "$BASH_COMMAND"' ERR
        set -Eeuo pipefail
        "$@"
    )
    LSM_ISOLATED_RC=$?
    trap 'lsm_err_trap "$?" "$LINENO" "$BASH_COMMAND"' ERR
    set -e
    return 0
}
