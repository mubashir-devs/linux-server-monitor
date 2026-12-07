#!/usr/bin/env bash
# Tests: memory and swap monitoring with mocked /proc/meminfo.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

test_normal_memory_is_ok() {
    load_lsm && load_module memory_monitor
    LSM_PROC_MEMINFO="${FIXTURES}/meminfo_normal"
    memory_collect && memory_evaluate
    assert_eq "$MEM_USAGE_PCT" "25.0" "used = total - available"
    assert_eq "$(result_status memory usage)" OK
    assert_eq "$(result_status memory swap_usage)" OK
}

test_high_memory_is_critical() {
    load_lsm && load_module memory_monitor
    LSM_PROC_MEMINFO="${FIXTURES}/meminfo_high"
    memory_collect && memory_evaluate
    assert_eq "$MEM_USAGE_PCT" "93.8"
    assert_eq "$(result_status memory usage)" CRITICAL
    assert_eq "$(result_status memory swap_usage)" CRITICAL "swap 90% used"
    assert_contains "$(cat "${LOG_DIR}/alerts.log")" "Memory usage 93.8%"
}

test_memory_warning_and_no_swap() {
    load_lsm && load_module memory_monitor
    LSM_PROC_MEMINFO="${FIXTURES}/meminfo_warning"
    memory_collect && memory_evaluate
    assert_eq "$MEM_USAGE_PCT" "85.0"
    assert_eq "$(result_status memory usage)" WARNING
    assert_eq "$(result_status memory swap_usage)" INFO "no swap configured"
}

test_fallback_without_memavailable() {
    load_lsm && load_module memory_monitor
    LSM_PROC_MEMINFO="${FIXTURES}/meminfo_no_available"
    memory_collect
    # available = free + buffers + cached + sreclaimable - shmem = 1000000+500000+2000000+1000000-500000
    assert_eq "$MEM_AVAILABLE" 4000000
    assert_eq "$MEM_AVAILABLE_ESTIMATED" true
    assert_eq "$MEM_USAGE_PCT" "50.0"
}

test_unreadable_meminfo_reports_unknown() {
    load_lsm && load_module memory_monitor
    LSM_PROC_MEMINFO="${TEST_TMP}/missing"
    memory_check 2>/dev/null
    assert_eq "$(result_status memory usage)" UNKNOWN
}

test_memory_history_recorded() {
    load_lsm && load_module memory_monitor
    LSM_PROC_MEMINFO="${FIXTURES}/meminfo_normal"
    memory_check
    assert_contains "$(tail -n 1 "${STATE_DIR}/history/memory.csv")" ",25.0,"
}

test_live_memory_check_on_host() {
    load_lsm && load_module memory_monitor
    memory_check
    [[ "$(result_status memory usage)" =~ ^(OK|WARNING|CRITICAL)$ ]] || _fail "no memory result"
    assert_contains "$(cat "${LSM_DETAIL_DIR}/memory.txt")" "Top memory-consuming processes"
}

run_tests "test_memory"
