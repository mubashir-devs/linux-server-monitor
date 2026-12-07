#!/usr/bin/env bash
# Tests: CPU monitoring (calculation, thresholds, history, live run).
# CPU_* globals set here are read by the sourced module under test.
# shellcheck disable=SC2034

# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

# set_cpu USAGE IOWAIT LOAD_PER_CORE - fake a measured sample
set_cpu() {
    CPU_USAGE="$1" CPU_IDLE="$(awk -v u="$1" 'BEGIN { printf "%.1f", 100 - u }')" CPU_IOWAIT="${2:-0.0}" CPU_STEAL=0.0
    CPU_LOAD1=0.5 CPU_LOAD5=0.5 CPU_LOAD15=0.5 CPU_CORES=4 CPU_LOAD_PER_CORE="${3:-0.12}"
}

test_calc_usage_normal_utilisation() {
    load_lsm && load_module cpu_monitor
    # 1000 ticks elapsed, 800 idle => 20% busy
    assert_eq "$(cpu_calc_usage "1000 800 0 0" "2000 1600 0 0")" "20.0 80.0 0.0 0.0"
}

test_calc_usage_high_utilisation() {
    load_lsm && load_module cpu_monitor
    # 1000 ticks elapsed, 50 idle (30 of which iowait) => 95% busy
    assert_eq "$(cpu_calc_usage "1000 100 10 0" "2000 150 40 0")" "95.0 5.0 3.0 0.0"
}

test_calc_usage_rejects_zero_interval() {
    load_lsm && load_module cpu_monitor
    assert_false cpu_calc_usage "1000 100 0 0" "1000 100 0 0"
}

test_read_stat_parses_aggregate_line() {
    load_lsm && load_module cpu_monitor
    LSM_PROC_STAT="${FIXTURES}/proc_stat"
    # total = 4705+356+584+3699176+23060+0+277+0, idle = 3699176+23060
    assert_eq "$(cpu_read_stat)" "3728158 3722236 23060 0"
}

test_normal_cpu_is_ok() {
    load_lsm && load_module cpu_monitor
    set_cpu 35.0
    cpu_evaluate
    assert_eq "$(result_status cpu usage)" OK
    assert_eq "$(result_status cpu load_per_core)" OK
}

test_cpu_warning_threshold() {
    load_lsm && load_module cpu_monitor
    set_cpu 85.0
    cpu_evaluate
    assert_eq "$(result_status cpu usage)" WARNING
}

test_high_cpu_is_critical_and_alerts() {
    load_lsm && load_module cpu_monitor
    set_cpu 97.5 45.0 2.5
    cpu_evaluate
    assert_eq "$(result_status cpu usage)" CRITICAL
    assert_eq "$(result_status cpu iowait)" CRITICAL
    assert_eq "$(result_status cpu load_per_core)" CRITICAL
    assert_contains "$(cat "${LOG_DIR}/alerts.log")" "|CRITICAL|"
    assert_eq "$(lsm_worst_status)" CRITICAL
}

test_custom_thresholds_are_respected() {
    load_lsm $'CPU_WARNING_THRESHOLD=30\nCPU_CRITICAL_THRESHOLD=40' && load_module cpu_monitor
    set_cpu 35.0
    cpu_evaluate
    assert_eq "$(result_status cpu usage)" WARNING
}

test_history_is_recorded_and_summarised() {
    load_lsm && load_module cpu_monitor
    set_cpu 10.0 && cpu_history_append
    set_cpu 30.0 && cpu_history_append
    assert_eq "$(wc -l <"${STATE_DIR}/history/cpu.csv")" 3
    assert_eq "$(cpu_history_summary 24)" "2 20.0 10.0 30.0"
}

test_history_is_trimmed() {
    load_lsm "HISTORY_MAX_ENTRIES=3" && load_module cpu_monitor
    local i
    for i in 1 2 3 4 5; do
        set_cpu "$i.0" && cpu_history_append
    done
    assert_eq "$(wc -l <"${STATE_DIR}/history/cpu.csv")" 4 "header + 3 rows"
    assert_contains "$(tail -n 1 "${STATE_DIR}/history/cpu.csv")" ",5.0,"
}

test_live_cpu_check_on_host() {
    load_lsm && load_module cpu_monitor
    cpu_check
    local s
    s="$(result_status cpu usage)"
    [[ "$s" =~ ^(OK|WARNING|CRITICAL)$ ]] || _fail "unexpected status '$s'"
    assert_file_exists "${STATE_DIR}/history/cpu.csv"
}

test_standalone_module_execution() {
    make_test_config
    local rc=0
    "${PROJECT_ROOT}/scripts/cpu_monitor.sh" --config "$TEST_CONFIG" --quiet >/dev/null 2>&1 || rc=$?
    ((rc <= 2)) || _fail "cpu_monitor.sh exited with ${rc}"
}

run_tests "test_cpu"
