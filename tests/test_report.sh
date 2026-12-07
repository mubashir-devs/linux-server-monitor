#!/usr/bin/env bash
# Tests: TXT / HTML / CSV report generation and output escaping.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

# Reports are rendered from injected results so the test is fast and exact.
prepare_results() {
    load_lsm && load_module report_generator
    local c
    for c in cpu memory disk network process services logs backup_status; do LSM_MODULES_RUN[$c]=1; done
    lsm_record_result cpu usage "12.5%" OK "CPU usage 12.5%"
    lsm_record_result memory usage "91.0%" CRITICAL "Memory usage 91.0%"
    lsm_record_result disk "usage:/" "85%" WARNING "Filesystem / 85%"
    lsm_record_result logs errors 3 OK "<script>alert('x')</script> & more"
    lsm_record_result services "=cmd|' /C calc'!A0" "x" UNKNOWN "formula injection attempt"
    printf 'PID USER\n1 root <b>\n' | lsm_record_detail process "Top processes"
}

test_all_formats_generated() {
    prepare_results
    report_generate "txt html csv" >/dev/null
    local f
    for f in txt html csv; do
        assert_file_exists "${REPORT_DIR}/report_latest.${f}"
        assert_file_mode "$(readlink -f "${REPORT_DIR}/report_latest.${f}")" 640
    done
}

test_txt_report_contents() {
    prepare_results
    report_generate txt >/dev/null
    local t
    t="$(cat "${REPORT_DIR}/report_latest.txt")"
    assert_contains "$t" "Hostname" && assert_contains "$t" "Kernel" && assert_contains "$t" "Operating system"
    assert_contains "$t" "OVERALL HEALTH         CRITICAL"
    assert_contains "$t" "Memory  [CRITICAL]"
    assert_contains "$t" "Recent alerts"
}

test_html_report_is_escaped_and_colour_coded() {
    prepare_results
    report_generate html >/dev/null
    local h
    h="$(cat "${REPORT_DIR}/report_latest.html")"
    assert_contains "$h" "<!DOCTYPE html>"
    assert_contains "$h" 'class="badge critical"'
    assert_contains "$h" 'class="badge warning"'
    assert_contains "$h" 'class="badge ok"'
    assert_not_contains "$h" "<script>alert"
    assert_contains "$h" "&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt; &amp; more"
    assert_contains "$h" "1 root &lt;b&gt;"
    assert_contains "$h" "</html>"
}

test_csv_report_quoting_and_formula_protection() {
    prepare_results
    report_generate csv >/dev/null
    local c
    c="$(cat "${REPORT_DIR}/report_latest.csv")"
    assert_eq "$(head -n 1 <<<"$c")" "timestamp,hostname,component,check,value,status,message"
    assert_contains "$c" '"memory","usage","91.0%","CRITICAL"'
    assert_contains "$c" "\"'=cmd|' /C calc'!A0\""
    assert_contains "$c" '"overall","health_score"'
    # every data line has exactly 7 quoted fields
    awk -F'","' 'NR > 1 && NF != 7 { bad = 1 } END { exit bad }' <<<"$c" || _fail "malformed CSV row"
}

test_health_score() {
    prepare_results
    # 1 critical, 1 warning, 1 unknown => 100 - 15 - 5 - 2
    assert_eq "$(health_score)" 78
}

test_report_retention() {
    load_lsm "REPORT_RETENTION_DAYS=2" && load_module report_generator
    touch -d '10 days ago' "${REPORT_DIR}/report_h_20200101_000000.csv"
    mkdir -p "${REPORT_DIR}/logs" && touch -d '10 days ago' "${REPORT_DIR}/logs/log_report_2020-01-01.txt"
    touch "${REPORT_DIR}/report_h_20991231_000000.csv"
    report_apply_retention
    assert_file_not_exists "${REPORT_DIR}/report_h_20200101_000000.csv"
    assert_file_not_exists "${REPORT_DIR}/logs/log_report_2020-01-01.txt"
    assert_file_exists "${REPORT_DIR}/report_h_20991231_000000.csv"
}

test_invalid_format_rejected() {
    make_test_config
    assert_exit 64 "${PROJECT_ROOT}/main.sh" --config "$TEST_CONFIG" --report --format pdf
}

test_end_to_end_report_via_cli() {
    make_test_config
    local rc=0
    "${PROJECT_ROOT}/main.sh" --config "$TEST_CONFIG" --report --quiet >/dev/null 2>&1 || rc=$?
    ((rc <= 3)) || _fail "report run exited ${rc}"
    assert_eq "$(find "${TEST_TMP}/reports" -maxdepth 1 -name 'report_*_*.*' -type f | wc -l)" 3
    assert_contains "$(cat "${TEST_TMP}/reports/report_latest.html")" 'id="services"'
}

run_tests "test_report"
