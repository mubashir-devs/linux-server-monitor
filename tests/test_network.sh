#!/usr/bin/env bash
# Tests: network monitoring with mocked /proc/net/dev and /sys/class/net.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

# mock_counters - first read returns net_dev_1, later reads net_dev_2
mock_counters() {
    LSM_SYS_CLASS_NET="${FIXTURES}/sys_class_net"
    COUNTER_STATE="${TEST_TMP}/counter_reads"
    : >"$COUNTER_STATE"
    # shellcheck disable=SC2329 # mock invoked by network_collect
    network_read_counters() {
        local n
        n="$(wc -l <"$COUNTER_STATE")"
        printf 'x\n' >>"$COUNTER_STATE"
        if ((n == 0)); then LSM_PROC_NET_DEV="${FIXTURES}/net_dev_1"; else LSM_PROC_NET_DEV="${FIXTURES}/net_dev_2"; fi
        awk 'NR > 2 { line = $0; sub(/^[[:space:]]+/, "", line); p = index(line, ":"); name = substr(line, 1, p - 1)
             split(substr(line, p + 1), f, " "); print name, f[1], f[2], f[3], f[4], f[9], f[10], f[11], f[12] }' "$LSM_PROC_NET_DEV"
    }
    # shellcheck disable=SC2329
    sleep() { :; }
    # shellcheck disable=SC2329
    network_iface_addresses() { printf '192.0.2.10/24'; }
}

test_counters_parsed() {
    load_lsm && load_module network_monitor
    LSM_PROC_NET_DEV="${FIXTURES}/net_dev_1"
    assert_contains "$(network_read_counters)" "eth0 1000000 10000 0 0 500000 5000 0 0"
}

test_throughput_calculated() {
    load_lsm && load_module network_monitor
    mock_counters
    network_collect
    # eth0 received 2,000,000 bytes and sent 1,000,000 bytes in 1 second
    assert_eq "$(awk -F'\t' '$1 == "eth0" { print $3, $4 }' "$NET_DATA_FILE")" "2000000 1000000"
}

test_ignored_interfaces_skipped() {
    load_lsm && load_module network_monitor
    mock_counters
    network_collect
    assert_not_contains "$(cut -f1 "$NET_DATA_FILE")" "docker0"
    assert_not_contains "$(cut -f1 "$NET_DATA_FILE")" "lo"
    assert_eq "$NET_IGNORED_COUNT" 2
}

test_inactive_interface_detected() {
    load_lsm && load_module network_monitor
    mock_counters
    network_collect && network_evaluate
    assert_eq "$(result_status network "state:eth0")" OK
    assert_eq "$(result_status network "state:eth1")" INFO "non-required interface down is informational"
}

test_required_interface_down_is_critical() {
    load_lsm 'NETWORK_REQUIRED_INTERFACES="eth1 bond0"' && load_module network_monitor
    mock_counters
    network_collect && network_evaluate
    assert_eq "$(result_status network "state:eth1")" CRITICAL
    assert_eq "$(result_status network "state:bond0")" CRITICAL "missing required interface"
}

test_packet_errors_and_drops_evaluated() {
    load_lsm && load_module network_monitor
    mock_counters
    network_collect && network_evaluate
    # eth1: 150 errors / 2000 packets = 7.5% ; 10 drops = 0.5%
    assert_eq "$(result_status network "errors:eth1")" CRITICAL
    assert_eq "$(result_status network "drops:eth1")" OK
    assert_eq "$(result_status network "errors:eth0")" OK
}

test_operstate_unknown_uses_carrier() {
    load_lsm && load_module network_monitor
    LSM_SYS_CLASS_NET="${FIXTURES}/sys_class_net"
    assert_eq "$(network_iface_state lo)" up
    assert_eq "$(network_iface_state eth1)" down
    assert_eq "$(network_iface_state nosuch)" unknown
}

test_live_network_check_on_host() {
    load_lsm && load_module network_monitor
    network_check
    [[ -n "$(awk -F'\t' '$2 == "network"' "$LSM_RESULTS_FILE")" ]] || _fail "no network results"
}

run_tests "test_network"
