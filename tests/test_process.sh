#!/usr/bin/env bash
# Tests: process monitoring with a mocked ps snapshot. Processes are never
# signalled - the module is read-only, which is verified here too.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

use_fixture_snapshot() {
    # shellcheck disable=SC2329 # mock invoked by process_collect
    sysinfo_sample_processes() {
        cp "${FIXTURES}/ps_snapshot.txt" "$2"
        cp "${FIXTURES}/cpu_usage.txt" "$3"
    }
}

test_state_counts() {
    load_lsm && load_module process_monitor
    assert_eq "$(process_state_counts "${FIXTURES}/ps_snapshot.txt" | sort | tr '\n' ' ')" "D 1 R 1 S 3 Z 2 "
}

test_zombies_identified_with_parent() {
    load_lsm && load_module process_monitor
    local z
    z="$(process_zombies "${FIXTURES}/ps_snapshot.txt")"
    assert_contains "$z" $'201\t200\talice\tjava'
    assert_eq "$(printf '%s\n' "$z" | wc -l)" 2
}

test_high_resource_processes_flagged() {
    load_lsm && load_module process_monitor
    local h
    h="$(process_high_usage "${FIXTURES}/cpu_usage.txt" "${FIXTURES}/ps_snapshot.txt" 90 30)"
    assert_contains "$h" $'200\talice\t120.0\t40.0\tjava\tcpu+memory'
    assert_eq "$(printf '%s\n' "$h" | wc -l)" 1
}

test_command_names_with_spaces() {
    load_lsm && load_module process_monitor
    assert_contains "$(sysinfo_top_cpu_processes "${FIXTURES}/ps_snapshot.txt" "${FIXTURES}/cpu_usage.txt" 5)" "Web Content"
}

test_evaluation_with_fixture() {
    load_lsm $'ZOMBIE_WARNING_THRESHOLD=2\nZOMBIE_CRITICAL_THRESHOLD=10' && load_module process_monitor
    use_fixture_snapshot
    process_check
    assert_eq "$(result_status process zombies)" WARNING
    assert_eq "$(result_status process high_usage)" WARNING
    assert_eq "$(result_status process total)" INFO
}

test_few_zombies_are_informational() {
    load_lsm && load_module process_monitor
    use_fixture_snapshot
    process_check
    assert_eq "$(result_status process zombies)" INFO "2 zombies below the default warning threshold of 5"
}

test_module_never_kills_processes() {
    grep -Eq '(^|[^_[:alnum:]])(kill|pkill|killall)[[:space:]]' "${PROJECT_ROOT}/scripts/process_monitor.sh" &&
        _fail "process_monitor.sh must not send signals"
    return 0
}

test_live_process_check_on_host() {
    load_lsm && load_module process_monitor
    process_check
    local total
    total="$(awk -F'\t' '$2 == "process" && $3 == "total" { print $4 }' "$LSM_RESULTS_FILE")"
    ((total > 1)) || _fail "expected more than one process, got '${total}'"
}

run_tests "test_process"
