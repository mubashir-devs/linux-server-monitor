#!/usr/bin/env bash
# =============================================================================
# tests/lib/test_framework.sh - Minimal, dependency-free Bash test framework
#
# * Every test file sources this framework and calls `run_tests`.
# * Each test_* function runs in its own subshell inside a fresh temporary
#   sandbox ($TEST_TMP) with an isolated configuration ($TEST_CONFIG), so
#   tests never touch the host's real logs, reports, state or backups.
# * Host data is only ever READ (e.g. /proc); mocks are provided by
#   redirecting LSM_PROC_* paths or by defining shell functions that shadow
#   commands (df, systemctl, ...).
# =============================================================================

set -uo pipefail

TESTS_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
PROJECT_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
# shellcheck disable=SC2034 # used by the test files
FIXTURES="${TESTS_DIR}/fixtures"
export LSM_ROOT="$PROJECT_ROOT"

_T_PASS=0
_T_FAIL=0
_T_FAILED_NAMES=()
_T_CURRENT=""

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    _T_GREEN=$'\e[32m' _T_RED=$'\e[31m' _T_DIM=$'\e[2m' _T_RESET=$'\e[0m'
else
    _T_GREEN="" _T_RED="" _T_DIM="" _T_RESET=""
fi

_fail() {
    printf '      %sassertion failed:%s %s\n' "$_T_RED" "$_T_RESET" "$*" >&2
    return 1
}

assert_eq() {
    [[ "$1" == "$2" ]] || _fail "${3:-values differ}: expected '$2', got '$1'"
}
assert_ne() {
    [[ "$1" != "$2" ]] || _fail "${3:-values equal}: did not expect '$2'"
}
assert_contains() {
    [[ "$1" == *"$2"* ]] || _fail "${3:-missing text}: '$2' not found in: ${1:0:400}"
}
assert_not_contains() {
    [[ "$1" != *"$2"* ]] || _fail "${3:-unexpected text}: '$2' found"
}
assert_true() {
    "$@" || _fail "command returned false: $*"
}
assert_false() {
    ! "$@" || _fail "command returned true: $*"
}
assert_file_exists() {
    [[ -e "$1" ]] || _fail "file does not exist: $1"
}
assert_file_not_exists() {
    [[ ! -e "$1" ]] || _fail "file should not exist: $1"
}
# assert_exit EXPECTED CMD... - run CMD and compare its exit status
assert_exit() {
    local expected="$1" rc=0
    shift
    "$@" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == "$expected" ]] || _fail "exit code of '$*': expected ${expected}, got ${rc}"
}
# assert_file_mode FILE MODE (octal, e.g. 600)
assert_file_mode() {
    local mode
    mode="$(stat -c %a -- "$1")"
    [[ "$mode" == "$2" ]] || _fail "mode of $1: expected $2, got ${mode}"
}

# make_test_config [EXTRA_LINES] - isolated configuration inside $TEST_TMP
make_test_config() {
    mkdir -p "${TEST_TMP}/logs" "${TEST_TMP}/reports" "${TEST_TMP}/state" "${TEST_TMP}/backups"
    {
        printf 'LOG_DIR="%s/logs"\n' "$TEST_TMP"
        printf 'REPORT_DIR="%s/reports"\n' "$TEST_TMP"
        printf 'STATE_DIR="%s/state"\n' "$TEST_TMP"
        printf 'BACKUP_DESTINATION="%s/backups"\n' "$TEST_TMP"
        printf 'SERVICES_CONFIG="%s/config/services.conf"\n' "$PROJECT_ROOT"
        printf 'SECRETS_FILE="%s/secrets.conf"\n' "$TEST_TMP"
        printf 'CPU_SAMPLE_SECONDS=1\nNETWORK_SAMPLE_SECONDS=1\nPROCESS_SAMPLE_SECONDS=1\n'
        printf 'BACKUP_MIN_FREE_MB=1\nUSE_COLOR=never\n'
        [[ -n "${1:-}" ]] && printf '%s\n' "$1"
    } >"${TEST_TMP}/test.conf"
    chmod 640 "${TEST_TMP}/test.conf"
    TEST_CONFIG="${TEST_TMP}/test.conf"
}

# load_lsm [EXTRA_CONFIG] - source the libraries with an isolated config
# (in the test subshell; traps are not installed so assertions keep running)
load_lsm() {
    make_test_config "${1:-}"
    # shellcheck source=lib/common.sh
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    lsm_load_config "$TEST_CONFIG" || return 1
    lsm_init_dirs
    LSM_RUN_DIR="${TEST_TMP}/run"
    mkdir -p "$LSM_RUN_DIR"
    lsm_results_init
    LSM_QUIET=1
    LSM_FILE_LEVEL=DEBUG
    log_init "$LOG_DIR"
}

# load_module NAME - source scripts/NAME.sh after load_lsm
load_module() {
    # shellcheck disable=SC1090
    source "${PROJECT_ROOT}/scripts/$1.sh"
    set +e +E
    trap - ERR
}

# result_status COMPONENT CHECK - status recorded for a check
result_status() {
    awk -F'\t' -v c="$1" -v k="$2" '$2 == c && $3 == k { s = $5 } END { print s }' "$LSM_RESULTS_FILE"
}

_run_one() {
    local name="$1"
    TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/lsm-test.XXXXXXXX")"
    export TEST_TMP
    local rc=0 out
    out="$(cd "$TEST_TMP" && "$name" 2>&1)" || rc=$?
    if ((rc == 0)); then
        _T_PASS=$((_T_PASS + 1))
        printf '  %sPASS%s %s\n' "$_T_GREEN" "$_T_RESET" "$name"
    else
        _T_FAIL=$((_T_FAIL + 1))
        _T_FAILED_NAMES+=("$name")
        printf '  %sFAIL%s %s\n' "$_T_RED" "$_T_RESET" "$name"
        [[ -n "$out" ]] && printf '%s\n' "$out" | sed 's/^/      /' | tail -n 25
    fi
    chmod -R u+rwX "$TEST_TMP" 2>/dev/null || true
    rm -rf -- "$TEST_TMP"
}

# run_tests - execute every test_* function defined in the calling file
run_tests() {
    local suite="${1:-$(basename "${BASH_SOURCE[1]}" .sh)}" fn
    printf '%s%s%s\n' "$_T_DIM" "$suite" "$_T_RESET"
    while read -r fn; do
        _run_one "$fn"
    done < <(declare -F | awk '{ print $3 }' | grep -E '^test_' | sort)
    printf '  %d passed, %d failed\n' "$_T_PASS" "$_T_FAIL"
    ((_T_FAIL == 0))
}
