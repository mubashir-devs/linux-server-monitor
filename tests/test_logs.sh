#!/usr/bin/env bash
# Tests: log analysis on a fixture syslog file, including secret redaction.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

load_logs() {
    load_lsm "$(printf 'LOG_SOURCE=files\nLOG_FILES="%s/syslog_sample.log %s/missing.log"\n%s' "$FIXTURES" "$TEST_TMP" "${1:-}")" &&
        load_module log_analyzer
}

test_counts_and_categories() {
    load_logs
    logs_collect
    assert_eq "${LOGS_COUNTS[auth_failures]}" 4
    assert_eq "${LOGS_COUNTS[oom]}" 2
    assert_eq "${LOGS_COUNTS[disk_io]}" 2
    assert_eq "${LOGS_COUNTS[service_failures]}" 2
    assert_eq "${LOGS_COUNTS[network]}" 1
    assert_eq "${LOGS_COUNTS[kernel]}" 0 "libinput 'kernel bug' is not a kernel event"
    assert_eq "${LOGS_COUNTS[warnings]}" 1
}

test_severity_evaluation() {
    load_logs $'AUTH_FAILURE_WARNING_THRESHOLD=3\nAUTH_FAILURE_CRITICAL_THRESHOLD=10'
    logs_collect && logs_evaluate
    assert_eq "$(result_status logs auth_failures)" WARNING
    assert_eq "$(result_status logs category:disk_io)" CRITICAL
    assert_eq "$(result_status logs category:oom)" WARNING
    assert_eq "$(result_status logs category:kernel)" OK
}

test_secrets_are_redacted() {
    load_logs
    local out
    out="$(logs_redact <"${FIXTURES}/syslog_sample.log")"
    assert_not_contains "$out" "SuperSecret123"
    assert_not_contains "$out" "abcd1234efgh5678"
    assert_not_contains "$out" "eyJhbGciOiJIUzI1NiJ9"
    assert_not_contains "$out" "hunter2pass"
    assert_not_contains "$out" "0123456789abcdef0123456789abcdef"
    assert_contains "$out" "password=[REDACTED]"
    assert_contains "$out" "203.0.113.5" "source IPs of auth failures stay visible"
}

test_daily_report_contains_no_secrets() {
    load_logs
    logs_check
    local report
    report="$(cat "${REPORT_DIR}/logs/log_report_"*.txt)"
    assert_contains "$report" "auth failures"
    assert_contains "$report" "Top error sources"
    assert_not_contains "$report" "SuperSecret123"
    assert_not_contains "$report" "hunter2pass"
}

test_unreadable_files_skipped_not_forced() {
    load_lsm "$(printf 'LOG_SOURCE=files\nLOG_FILES="%s/secret.log %s/syslog_sample.log"' "$TEST_TMP" "$FIXTURES")" && load_module log_analyzer
    printf 'top secret\n' >"${TEST_TMP}/secret.log"
    chmod 000 "${TEST_TMP}/secret.log"
    if [[ -r "${TEST_TMP}/secret.log" ]]; then return 0; fi # running as root
    logs_collect
    assert_eq "$LOGS_VISIBILITY" limited
    assert_not_contains "$(cat "$LOGS_ALL")" "top secret"
}

test_no_readable_source_reports_unknown() {
    load_lsm "$(printf 'LOG_SOURCE=files\nLOG_FILES="%s/none.log"' "$TEST_TMP")" && load_module log_analyzer
    logs_check 2>/dev/null
    assert_eq "$(result_status logs source)" UNKNOWN
}

test_top_error_sources() {
    load_logs
    logs_collect
    assert_contains "$(logs_top_sources "$LOGS_ERR" 3)" "kernel"
}

test_live_journal_analysis() {
    command -v journalctl >/dev/null && [[ -d /run/systemd/system ]] || return 0
    load_lsm "LOG_ANALYSIS_HOURS=1" && load_module log_analyzer
    logs_check
    assert_eq "$(awk -F'\t' '$2 == "logs" && $3 == "source" { print $4 }' "$LSM_RESULTS_FILE")" journal
}

run_tests "test_logs"
