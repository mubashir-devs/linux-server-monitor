#!/usr/bin/env bash
# =============================================================================
# scripts/cpu_monitor.sh - CPU utilisation, load and top-consumer monitoring
#
# Utilisation is computed from two /proc/stat samples CPU_SAMPLE_SECONDS apart
# (a delta, never a single snapshot). Per-process CPU usage is sampled over
# the same window from /proc/PID/stat, so "top processes" reflects current
# usage instead of the lifetime average that ps reports.
#
# Usage: cpu_monitor.sh [--config FILE] [--verbose] [--quiet] [--no-color]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_CPU_MONITOR_SH:-}" ]] && return 0
_LSM_CPU_MONITOR_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/alert_manager.sh
source "${LSM_ROOT}/scripts/alert_manager.sh"

CPU_USAGE="" CPU_IDLE="" CPU_IOWAIT="" CPU_STEAL=""
CPU_LOAD1="" CPU_LOAD5="" CPU_LOAD15="" CPU_CORES="" CPU_LOAD_PER_CORE=""
CPU_TOP_FILE=""

# cpu_read_stat - aggregate counters: "total idle iowait steal"
cpu_read_stat() {
    awk '$1 == "cpu" {
        total = 0
        for (i = 2; i <= 9 && i <= NF; i++) total += $i   # user..steal (guest is inside user)
        print total, $5 + $6, $6, (NF >= 9 ? $9 : 0); exit }' "$LSM_PROC_STAT"
}

# cpu_calc_usage "SAMPLE1" "SAMPLE2" - prints "usage idle iowait steal" (percent)
cpu_calc_usage() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        n1 = split(a, x, " "); n2 = split(b, y, " ")
        if (n1 < 4 || n2 < 4) exit 1
        dt = y[1] - x[1]; di = y[2] - x[2]; dw = y[3] - x[3]; ds = y[4] - x[4]
        if (dt <= 0) exit 2
        printf "%.1f %.1f %.1f %.1f\n", (dt - di) * 100 / dt, di * 100 / dt, dw * 100 / dt, ds * 100 / dt }'
}

# cpu_sample - measure CPU and per-process usage over CPU_SAMPLE_SECONDS
cpu_sample() {
    local s1 s2 p1 p2 t1 t2 elapsed ps_file usage_file
    lsm_mktemp p1
    lsm_mktemp p2
    lsm_mktemp ps_file
    lsm_mktemp usage_file
    lsm_mktemp CPU_TOP_FILE

    s1="$(cpu_read_stat)"
    t1="$EPOCHREALTIME"
    sysinfo_proc_cpu_snapshot >"$p1"
    sleep "$CPU_SAMPLE_SECONDS"
    s2="$(cpu_read_stat)"
    sysinfo_proc_cpu_snapshot >"$p2"
    t2="$EPOCHREALTIME"

    read -r CPU_USAGE CPU_IDLE CPU_IOWAIT CPU_STEAL < <(cpu_calc_usage "$s1" "$s2") || true
    if [[ -z "${CPU_USAGE:-}" ]]; then
        return 1
    fi
    elapsed="$(awk -v a="$t1" -v b="$t2" 'BEGIN { gsub(",", ".", a); gsub(",", ".", b); printf "%.3f", b - a }')"
    sysinfo_proc_cpu_usage "$p1" "$p2" "$elapsed" >"$usage_file"
    sysinfo_ps_snapshot >"$ps_file" || true
    sysinfo_top_cpu_processes "$ps_file" "$usage_file" "$TOP_PROCESS_COUNT" >"$CPU_TOP_FILE"
}

# cpu_collect_load - load averages and per-core load
cpu_collect_load() {
    read -r CPU_LOAD1 CPU_LOAD5 CPU_LOAD15 _ <"$LSM_PROC_LOADAVG"
    CPU_CORES="$(sysinfo_cpu_cores)"
    CPU_LOAD_PER_CORE="$(awk -v l="$CPU_LOAD5" -v c="$CPU_CORES" 'BEGIN { printf "%.2f", l / c }')"
}

# cpu_history_file - CSV history location
cpu_history_file() { printf '%s/history/cpu.csv' "$STATE_DIR"; }

cpu_history_append() {
    local file
    file="$(cpu_history_file)"
    [[ -f "$file" ]] || printf 'epoch,timestamp,usage_pct,iowait_pct,steal_pct,load1,load5,load15\n' >"$file"
    printf '%s,%s,%s,%s,%s,%s,%s,%s\n' "$(lsm_now_epoch)" "$(lsm_now_iso)" "$CPU_USAGE" "$CPU_IOWAIT" \
        "$CPU_STEAL" "$CPU_LOAD1" "$CPU_LOAD5" "$CPU_LOAD15" >>"$file"
    lsm_trim_file "$file" "$HISTORY_MAX_ENTRIES" 1
}

# cpu_history_summary [HOURS] - "samples avg min max" over the window
cpu_history_summary() {
    local hours="${1:-24}" file since
    file="$(cpu_history_file)"
    [[ -f "$file" ]] || {
        printf '0 0 0 0\n'
        return 0
    }
    since=$(($(lsm_now_epoch) - hours * 3600))
    awk -F, -v s="$since" 'NR > 1 && $1 >= s { n++; t += $3; if (n == 1 || $3 < mn) mn = $3; if ($3 > mx) mx = $3 }
        END { if (n) printf "%d %.1f %.1f %.1f\n", n, t / n, mn, mx; else print "0 0 0 0" }' "$file"
}

cpu_evaluate() {
    local status
    status="$(lsm_threshold_status "$CPU_USAGE" "$CPU_WARNING_THRESHOLD" "$CPU_CRITICAL_THRESHOLD")"
    alert_evaluate cpu usage "${CPU_USAGE}%" "$status" \
        "CPU usage ${CPU_USAGE}% (warning ${CPU_WARNING_THRESHOLD}%, critical ${CPU_CRITICAL_THRESHOLD}%)"

    status="$(lsm_threshold_status "$CPU_LOAD_PER_CORE" "$LOAD_WARNING_PER_CORE" "$LOAD_CRITICAL_PER_CORE")"
    alert_evaluate cpu load_per_core "$CPU_LOAD_PER_CORE" "$status" \
        "5-min load ${CPU_LOAD5} on ${CPU_CORES} cores = ${CPU_LOAD_PER_CORE}/core (warning ${LOAD_WARNING_PER_CORE}, critical ${LOAD_CRITICAL_PER_CORE})"

    status="$(lsm_threshold_status "$CPU_IOWAIT" "$CPU_IOWAIT_WARNING_THRESHOLD" "$CPU_IOWAIT_CRITICAL_THRESHOLD")"
    alert_evaluate cpu iowait "${CPU_IOWAIT}%" "$status" \
        "I/O wait ${CPU_IOWAIT}% (warning ${CPU_IOWAIT_WARNING_THRESHOLD}%, critical ${CPU_IOWAIT_CRITICAL_THRESHOLD}%)"

    lsm_record_result cpu idle "${CPU_IDLE}%" INFO "CPU idle ${CPU_IDLE}%"
    lsm_record_result cpu steal "${CPU_STEAL}%" INFO "Hypervisor steal time ${CPU_STEAL}%"
    lsm_record_result cpu load_average "${CPU_LOAD1} ${CPU_LOAD5} ${CPU_LOAD15}" INFO "Load average (1/5/15 min)"
}

cpu_display() {
    local samples avg mn mx
    read -r samples avg mn mx < <(cpu_history_summary 24)
    lsm_print_header "CPU Monitor"
    lsm_print_section "CPU information"
    lsm_kv "Model" "$(sysinfo_cpu_model)"
    lsm_kv "Architecture" "$(sysinfo_arch)"
    lsm_kv "Logical CPUs / sockets" "${CPU_CORES} / $(sysinfo_cpu_sockets)"
    lsm_print_section "Utilisation (sampled over ${CPU_SAMPLE_SECONDS}s)"
    lsm_kv "CPU usage" "${CPU_USAGE}%" "$(lsm_threshold_status "$CPU_USAGE" "$CPU_WARNING_THRESHOLD" "$CPU_CRITICAL_THRESHOLD")"
    lsm_kv "CPU idle" "${CPU_IDLE}%"
    lsm_kv "I/O wait" "${CPU_IOWAIT}%" "$(lsm_threshold_status "$CPU_IOWAIT" "$CPU_IOWAIT_WARNING_THRESHOLD" "$CPU_IOWAIT_CRITICAL_THRESHOLD")"
    lsm_kv "Steal" "${CPU_STEAL}%"
    lsm_kv "Load average (1/5/15)" "${CPU_LOAD1} / ${CPU_LOAD5} / ${CPU_LOAD15}"
    lsm_kv "Load per core (5 min)" "$CPU_LOAD_PER_CORE" "$(lsm_threshold_status "$CPU_LOAD_PER_CORE" "$LOAD_WARNING_PER_CORE" "$LOAD_CRITICAL_PER_CORE")"
    lsm_kv "Thresholds" "warning ${CPU_WARNING_THRESHOLD}% / critical ${CPU_CRITICAL_THRESHOLD}%"
    lsm_print_section "History (last 24h)"
    if ((samples > 0)); then
        lsm_kv "Samples" "$samples"
        lsm_kv "Average / min / max" "${avg}% / ${mn}% / ${mx}%"
    else
        lsm_kv "Samples" "none recorded yet"
    fi
    lsm_print_section "Top ${TOP_PROCESS_COUNT} CPU-consuming processes"
    lsm_is_quiet || sysinfo_format_process_table "CPU%" "MEM%" <"$CPU_TOP_FILE"
}

# cpu_check - module entry used by main.sh, health checks and reports
cpu_check() {
    log_set_component cpu
    if ! cpu_sample; then
        lsm_record_result cpu usage "n/a" UNKNOWN "Unable to read CPU counters from ${LSM_PROC_STAT}"
        log_error "Unable to calculate CPU usage from ${LSM_PROC_STAT}"
        return 0
    fi
    cpu_collect_load
    cpu_evaluate
    cpu_history_append
    sysinfo_format_process_table "CPU%" "MEM%" <"$CPU_TOP_FILE" | lsm_record_detail cpu "Top CPU-consuming processes"
    cpu_display
    log_info "CPU usage ${CPU_USAGE}%, load ${CPU_LOAD1}/${CPU_LOAD5}/${CPU_LOAD15}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    lsm_module_main cpu cpu_check "$@"
fi
