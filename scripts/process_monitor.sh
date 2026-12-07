#!/usr/bin/env bash
# =============================================================================
# scripts/process_monitor.sh - Process monitoring and anomaly detection
#
# * Process counts by state, top CPU (live sample) and memory consumers.
# * Zombie detection with parent process identification.
# * Flags individual processes above PROCESS_CPU_THRESHOLD (% of one core) or
#   PROCESS_MEMORY_THRESHOLD (% of RAM).
# * Read-only: this module NEVER signals or terminates processes.
#
# Usage: process_monitor.sh [--config FILE] [--verbose] [--quiet] [--no-color]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_PROCESS_MONITOR_SH:-}" ]] && return 0
_LSM_PROCESS_MONITOR_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/alert_manager.sh
source "${LSM_ROOT}/scripts/alert_manager.sh"

PROC_PS_FILE="" PROC_USAGE_FILE="" PROC_TOP_CPU_FILE="" PROC_TOP_MEM_FILE=""
PROC_ZOMBIE_FILE="" PROC_HIGH_FILE="" PROC_RUNNING_FILE=""
PROC_TOTAL=0 PROC_ZOMBIES=0
declare -gA PROC_STATES=()

# process_state_counts PS_FILE - "R 3\nS 250..." first letter of STAT
process_state_counts() {
    awk '{ s = substr($4, 1, 1); c[s]++ } END { for (k in c) print k, c[k] }' "$1"
}

# process_zombies PS_FILE - "pid ppid user parent_command"
process_zombies() {
    local ps_file="$1"
    awk 'NR == FNR { cmd = $0; for (i = 1; i <= 8; i++) sub(/^[[:space:]]*[^[:space:]]+/, "", cmd)
                     sub(/^[[:space:]]+/, "", cmd); name[$1] = cmd; next }
         substr($4, 1, 1) == "Z" { printf "%s\t%s\t%s\t%s\n", $1, $2, $3, (($2 in name) ? name[$2] : "?") }' \
        "$ps_file" "$ps_file"
}

# process_high_usage USAGE_FILE PS_FILE CPU_LIMIT MEM_LIMIT
#   "pid user cpu% mem% command reason"
process_high_usage() {
    awk -v cl="$3" -v ml="$4" '
        NR == FNR { u[$1] = $2; next }
        { cmd = $0; for (i = 1; i <= 8; i++) sub(/^[[:space:]]*[^[:space:]]+/, "", cmd); sub(/^[[:space:]]+/, "", cmd)
          cpu = ($1 in u) ? u[$1] : 0; reason = ""
          if (cpu + 0 >= cl + 0) reason = "cpu"
          if ($6 + 0 >= ml + 0) reason = reason (reason ? "+" : "") "memory"
          if (reason != "") printf "%s\t%s\t%.1f\t%s\t%s\t%s\n", $1, $3, cpu, $6, cmd, reason }' "$1" "$2"
}

process_collect() {
    lsm_mktemp PROC_PS_FILE
    lsm_mktemp PROC_USAGE_FILE
    lsm_mktemp PROC_TOP_CPU_FILE
    lsm_mktemp PROC_TOP_MEM_FILE
    lsm_mktemp PROC_ZOMBIE_FILE
    lsm_mktemp PROC_HIGH_FILE
    lsm_mktemp PROC_RUNNING_FILE

    sysinfo_sample_processes "$PROCESS_SAMPLE_SECONDS" "$PROC_PS_FILE" "$PROC_USAGE_FILE"
    [[ -s "$PROC_PS_FILE" ]] || return 1

    PROC_TOTAL="$(wc -l <"$PROC_PS_FILE")"
    local state count
    PROC_STATES=()
    while read -r state count; do
        PROC_STATES[$state]="$count"
    done < <(process_state_counts "$PROC_PS_FILE")
    PROC_ZOMBIES="${PROC_STATES[Z]:-0}"

    sysinfo_top_cpu_processes "$PROC_PS_FILE" "$PROC_USAGE_FILE" "$TOP_PROCESS_COUNT" >"$PROC_TOP_CPU_FILE"
    sysinfo_top_mem_processes "$PROC_PS_FILE" "$TOP_PROCESS_COUNT" |
        awk -F'\t' '{ printf "%s\t%s\t%s\t%.0f MiB\t%s\n", $1, $2, $3, $4 / 1024, $5 }' >"$PROC_TOP_MEM_FILE"
    process_zombies "$PROC_PS_FILE" >"$PROC_ZOMBIE_FILE"
    process_high_usage "$PROC_USAGE_FILE" "$PROC_PS_FILE" "$PROCESS_CPU_THRESHOLD" "$PROCESS_MEMORY_THRESHOLD" >"$PROC_HIGH_FILE"
    # Processes currently running (state R), excluding our own sampling tools.
    awk -v self="$$" 'substr($4, 1, 1) == "R" && $1 != self {
        cmd = $0; for (i = 1; i <= 8; i++) sub(/^[[:space:]]*[^[:space:]]+/, "", cmd); sub(/^[[:space:]]+/, "", cmd)
        if (cmd != "ps") printf "%s\t%s\t%s\t%s\t%s\n", $1, $3, $5, $6, cmd }' "$PROC_PS_FILE" >"$PROC_RUNNING_FILE"
}

process_evaluate() {
    local status
    lsm_record_result process total "$PROC_TOTAL" INFO "Total processes"
    lsm_record_result process running "${PROC_STATES[R]:-0}" INFO "Processes in running state"
    lsm_record_result process uninterruptible "${PROC_STATES[D]:-0}" INFO "Processes in uninterruptible sleep (D)"

    if ((PROC_ZOMBIES == 0)); then
        alert_evaluate process zombies 0 OK "No zombie processes"
    else
        status="$(lsm_threshold_status "$PROC_ZOMBIES" "$ZOMBIE_WARNING_THRESHOLD" "$ZOMBIE_CRITICAL_THRESHOLD")"
        [[ "$status" == OK ]] && status=INFO
        local parents
        parents="$(awk -F'\t' '{ printf "%s%s(%s)", (n++ ? ", " : ""), $4, $2 }' "$PROC_ZOMBIE_FILE")"
        alert_evaluate process zombies "$PROC_ZOMBIES" "$status" \
            "${PROC_ZOMBIES} zombie process(es); parent(s): ${parents} (warning ${ZOMBIE_WARNING_THRESHOLD}, critical ${ZOMBIE_CRITICAL_THRESHOLD})"
    fi

    local count
    count="$(wc -l <"$PROC_HIGH_FILE")"
    if ((count == 0)); then
        alert_evaluate process high_usage 0 OK "No process exceeds ${PROCESS_CPU_THRESHOLD}% CPU or ${PROCESS_MEMORY_THRESHOLD}% memory"
    else
        local pid user cpu mem cmd reason
        while IFS=$'\t' read -r pid user cpu mem cmd reason; do
            alert_evaluate process "high_usage:${cmd}" "cpu ${cpu}% mem ${mem}%" WARNING \
                "Process ${cmd} (PID ${pid}, user ${user}) high ${reason} usage: CPU ${cpu}%, memory ${mem}%" \
                "high_usage:${cmd}"
        done <"$PROC_HIGH_FILE"
        lsm_record_result process high_usage "$count" WARNING "${count} process(es) above per-process limits (not terminated automatically)"
    fi
}

_process_tables() {
    printf 'Top %s by CPU (live):\n' "$TOP_PROCESS_COUNT"
    sysinfo_format_process_table "CPU%" "MEM%" <"$PROC_TOP_CPU_FILE"
    printf '\nTop %s by memory:\n' "$TOP_PROCESS_COUNT"
    sysinfo_format_process_table "MEM%" "RSS" <"$PROC_TOP_MEM_FILE"
    printf '\nZombie processes:\n'
    if [[ -s "$PROC_ZOMBIE_FILE" ]]; then
        awk -F'\t' 'BEGIN { printf "  %-8s %-8s %-14s %s\n", "PID", "PPID", "USER", "PARENT COMMAND" }
                    { printf "  %-8s %-8s %-14s %s\n", $1, $2, $3, $4 }' "$PROC_ZOMBIE_FILE"
    else
        printf '  none\n'
    fi
    printf '\nProcesses above limits (CPU >= %s%% or MEM >= %s%%):\n' "$PROCESS_CPU_THRESHOLD" "$PROCESS_MEMORY_THRESHOLD"
    if [[ -s "$PROC_HIGH_FILE" ]]; then
        awk -F'\t' '{ printf "%s\t%s\t%s\t%s\t%s [%s]\n", $1, $2, $3, $4, $5, $6 }' "$PROC_HIGH_FILE" |
            sysinfo_format_process_table "CPU%" "MEM%"
    else
        printf '  none\n'
    fi
}

process_display() {
    lsm_print_header "Process Monitor"
    lsm_print_section "Summary"
    lsm_kv "Total processes" "$PROC_TOTAL"
    lsm_kv "Running / sleeping" "${PROC_STATES[R]:-0} / $((${PROC_STATES[S]:-0} + ${PROC_STATES[I]:-0}))"
    lsm_kv "Uninterruptible (D)" "${PROC_STATES[D]:-0}"
    lsm_kv "Stopped / traced" "$((${PROC_STATES[T]:-0} + ${PROC_STATES[t]:-0}))"
    local zstatus=OK
    ((PROC_ZOMBIES > 0)) && zstatus="$(lsm_threshold_status "$PROC_ZOMBIES" "$ZOMBIE_WARNING_THRESHOLD" "$ZOMBIE_CRITICAL_THRESHOLD")"
    lsm_kv "Zombies" "$PROC_ZOMBIES" "$zstatus"
    lsm_is_quiet && return 0
    lsm_print_section "Running processes"
    if [[ -s "$PROC_RUNNING_FILE" ]]; then
        sysinfo_format_process_table "CPU%*" "MEM%" <"$PROC_RUNNING_FILE"
        printf '  %s* lifetime average CPU reported by ps%s\n' "$C_DIM" "$C_RESET"
    else
        printf '  none besides the monitor itself\n'
    fi
    lsm_print_section "Details"
    _process_tables
}

process_check() {
    log_set_component process
    if ! process_collect; then
        lsm_record_result process total "n/a" UNKNOWN "Unable to list processes with ps"
        log_error "Unable to list processes"
        return 0
    fi
    process_evaluate
    _process_tables | lsm_record_detail process "Process overview"
    process_display
    log_info "Processes: ${PROC_TOTAL} total, ${PROC_ZOMBIES} zombie"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    lsm_module_main process process_check "$@"
fi
