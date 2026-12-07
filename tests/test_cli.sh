#!/usr/bin/env bash
# Tests: main.sh command-line interface, exit codes and concurrency control.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

MAIN="${PROJECT_ROOT}/main.sh"

test_help_and_version() {
    assert_exit 0 "$MAIN" --help
    assert_contains "$("$MAIN" --help)" "--restore FILE"
    assert_eq "$("$MAIN" --version)" "linux-server-monitor 1.0.0"
}

test_invalid_arguments_exit_64() {
    assert_exit 64 "$MAIN"
    assert_exit 64 "$MAIN" --bogus
    assert_exit 64 "$MAIN" --cpu extra-positional
    assert_exit 64 "$MAIN" --config
    assert_exit 64 "$MAIN" --config --cpu
    assert_exit 64 "$MAIN" --restore /tmp/x.tar.gz
    assert_exit 64 "$MAIN" --target /tmp/x
    assert_exit 64 "$MAIN" --format html --cpu
    assert_exit 64 "$MAIN" --watch
}

test_error_message_for_unknown_option() {
    local out
    out="$("$MAIN" --nope 2>&1)" || true
    assert_contains "$out" "unknown option '--nope'"
    assert_contains "$out" "--help"
}

test_single_module_run() {
    make_test_config
    local out rc=0
    out="$("$MAIN" --config "$TEST_CONFIG" --memory --no-color 2>&1)" || rc=$?
    ((rc <= 3)) || _fail "unexpected exit ${rc}"
    assert_contains "$out" "Memory Monitor"
    assert_contains "$out" "Overall:"
    assert_file_exists "${TEST_TMP}/logs/lsm.log"
}

test_quiet_all_run_has_no_stdout() {
    make_test_config
    local out rc=0
    out="$("$MAIN" --config "$TEST_CONFIG" --all --quiet 2>/dev/null)" || rc=$?
    ((rc <= 3)) || _fail "unexpected exit ${rc}"
    assert_eq "$out" "" "quiet mode must not print to stdout"
    assert_contains "$(cat "${TEST_TMP}/logs/lsm.log")" "Run finished"
}

test_exit_code_reflects_worst_status() {
    make_test_config $'MEMORY_WARNING_THRESHOLD=0\nMEMORY_CRITICAL_THRESHOLD=1'
    assert_exit 2 "$MAIN" --config "$TEST_CONFIG" --memory --quiet
}

test_concurrent_execution_prevented() {
    make_test_config
    mkdir -p "${TEST_TMP}/state/locks"
    local lock="${TEST_TMP}/state/locks/monitor.lock"
    # Hold the lock from another process, exactly as a running instance would.
    flock "$lock" sleep 5 &
    local holder=$!
    sleep 0.5
    local out rc=0
    out="$("$MAIN" --config "$TEST_CONFIG" --cpu 2>&1)" || rc=$?
    kill "$holder" 2>/dev/null
    wait "$holder" 2>/dev/null
    assert_eq "$rc" 75 "second instance must exit with EX_TEMPFAIL"
    assert_contains "$out" "Another monitoring run is in progress"
}

test_lock_released_after_run() {
    make_test_config
    "$MAIN" --config "$TEST_CONFIG" --disk --quiet >/dev/null 2>&1
    flock -n "${TEST_TMP}/state/locks/monitor.lock" true || _fail "lock still held after exit"
}

test_lock_timeout_waits_for_running_instance() {
    make_test_config "LOCK_TIMEOUT=10"
    mkdir -p "${TEST_TMP}/state/locks"
    flock "${TEST_TMP}/state/locks/monitor.lock" sleep 2 &
    sleep 0.3
    local rc=0
    "$MAIN" --config "$TEST_CONFIG" --disk --quiet >/dev/null 2>&1 || rc=$?
    wait
    ((rc <= 3)) || _fail "expected the run to wait for the lock, got exit ${rc}"
}

test_interrupt_cleans_up_temporary_files() {
    make_test_config "CPU_SAMPLE_SECONDS=5"
    mkdir -p "${TEST_TMP}/tmp"
    TMPDIR="${TEST_TMP}/tmp" "$MAIN" --config "$TEST_CONFIG" --cpu --quiet >/dev/null 2>&1 &
    local pid=$!
    sleep 1.5
    kill -INT "$pid"
    local rc=0
    wait "$pid" || rc=$?
    assert_eq "$rc" 130
    assert_eq "$(find "${TEST_TMP}/tmp" -mindepth 1 | wc -l)" 0 "temporary files left behind"
}

test_health_quiet_summary_line() {
    make_test_config
    local out
    out="$("$MAIN" --config "$TEST_CONFIG" --health --quiet 2>/dev/null)" || true
    [[ "$out" =~ ^HEALTH\ (OK|WARNING|CRITICAL|UNKNOWN)\ score=[0-9]+ ]] || _fail "unexpected: $out"
}

test_show_config_masks_webhook() {
    make_test_config 'WEBHOOK_URL="https://hooks.example.com/secret-path"'
    local out
    out="$("$MAIN" --config "$TEST_CONFIG" --show-config)"
    assert_contains "$out" 'WEBHOOK_URL="***configured***"'
    assert_not_contains "$out" "secret-path"
}

test_cleanup_action() {
    make_test_config "REPORT_RETENTION_DAYS=1"
    mkdir -p "${TEST_TMP}/reports"
    touch -d '5 days ago' "${TEST_TMP}/reports/report_old_20200101_000000.html"
    touch "${TEST_TMP}/reports/report_new_20991231_000000.html" "${TEST_TMP}/reports/notes.txt"
    touch -d '5 days ago' "${TEST_TMP}/reports/notes.txt"
    assert_exit 0 "$MAIN" --config "$TEST_CONFIG" --cleanup --quiet
    assert_file_not_exists "${TEST_TMP}/reports/report_old_20200101_000000.html"
    assert_file_exists "${TEST_TMP}/reports/report_new_20991231_000000.html"
    assert_file_exists "${TEST_TMP}/reports/notes.txt" "unrelated files are never deleted"
}

test_refuses_root_without_allow_root() {
    ((EUID == 0)) || return 0
    make_test_config
    assert_exit 77 "$MAIN" --config "$TEST_CONFIG" --cpu
}

run_tests "test_cli"
