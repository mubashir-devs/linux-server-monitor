#!/usr/bin/env bash
# =============================================================================
# scripts/memory_monitor.sh - RAM and swap monitoring
#
# Utilisation is based on MemAvailable (kernel's estimate of memory available
# for new workloads without swapping), i.e. used = MemTotal - MemAvailable.
# Page cache and reclaimable slab are therefore NOT counted as "used".
# Kernels without MemAvailable fall back to Free + Buffers + Cached + SReclaimable - Shmem.
#
# Usage: memory_monitor.sh [--config FILE] [--verbose] [--quiet] [--no-color]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_MEMORY_MONITOR_SH:-}" ]] && return 0
_LSM_MEMORY_MONITOR_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/alert_manager.sh
source "${LSM_ROOT}/scripts/alert_manager.sh"

# Values in KiB
MEM_TOTAL=0 MEM_FREE=0 MEM_AVAILABLE=0 MEM_BUFFERS=0 MEM_CACHED=0
MEM_USED=0 MEM_USAGE_PCT=0 SWAP_TOTAL=0 SWAP_FREE=0 SWAP_USED=0 SWAP_USAGE_PCT=0
MEM_AVAILABLE_ESTIMATED=false
MEM_TOP_FILE=""

# memory_parse_meminfo [FILE] - prints "total free available buffers cached sreclaimable shmem swaptotal swapfree"
memory_parse_meminfo() {
    awk '
        { gsub(":", "", $1); v[$1] = $2 }
        END {
            if (!("MemTotal" in v)) exit 1
            printf "%d %d %s %d %d %d %d %d %d\n", v["MemTotal"], v["MemFree"],
                (("MemAvailable" in v) ? v["MemAvailable"] : "-"), v["Buffers"], v["Cached"],
                v["SReclaimable"], v["Shmem"], v["SwapTotal"], v["SwapFree"]
        }' "${1:-$LSM_PROC_MEMINFO}"
}

memory_collect() {
    local sreclaim shmem avail_raw
    read -r MEM_TOTAL MEM_FREE avail_raw MEM_BUFFERS MEM_CACHED sreclaim shmem SWAP_TOTAL SWAP_FREE \
        < <(memory_parse_meminfo) || true
    if [[ ! "${MEM_TOTAL:-}" =~ ^[0-9]+$ ]] || ((MEM_TOTAL == 0)); then
        return 1
    fi
    if [[ "$avail_raw" == "-" ]]; then
        MEM_AVAILABLE=$((MEM_FREE + MEM_BUFFERS + MEM_CACHED + sreclaim - shmem))
        ((MEM_AVAILABLE < 0)) && MEM_AVAILABLE="$MEM_FREE"
        MEM_AVAILABLE_ESTIMATED=true
    else
        MEM_AVAILABLE="$avail_raw"
    fi
    MEM_USED=$((MEM_TOTAL - MEM_AVAILABLE))
    MEM_USAGE_PCT="$(lsm_pct "$MEM_USED" "$MEM_TOTAL")"
    SWAP_USED=$((SWAP_TOTAL - SWAP_FREE))
    SWAP_USAGE_PCT="$(lsm_pct "$SWAP_USED" "$SWAP_TOTAL")"

    local ps_file
    lsm_mktemp ps_file
    lsm_mktemp MEM_TOP_FILE
    sysinfo_ps_snapshot >"$ps_file" || true
    sysinfo_top_mem_processes "$ps_file" "$TOP_PROCESS_COUNT" >"$MEM_TOP_FILE"
}

memory_history_file() { printf '%s/history/memory.csv' "$STATE_DIR"; }

memory_history_append() {
    local file
    file="$(memory_history_file)"
    [[ -f "$file" ]] || printf 'epoch,timestamp,total_kb,used_kb,available_kb,usage_pct,swap_used_kb,swap_pct\n' >"$file"
    printf '%s,%s,%s,%s,%s,%s,%s,%s\n' "$(lsm_now_epoch)" "$(lsm_now_iso)" "$MEM_TOTAL" "$MEM_USED" \
        "$MEM_AVAILABLE" "$MEM_USAGE_PCT" "$SWAP_USED" "$SWAP_USAGE_PCT" >>"$file"
    lsm_trim_file "$file" "$HISTORY_MAX_ENTRIES" 1
}

memory_history_summary() {
    local hours="${1:-24}" file since
    file="$(memory_history_file)"
    [[ -f "$file" ]] || {
        printf '0 0 0 0\n'
        return 0
    }
    since=$(($(lsm_now_epoch) - hours * 3600))
    awk -F, -v s="$since" 'NR > 1 && $1 >= s { n++; t += $6; if (n == 1 || $6 < mn) mn = $6; if ($6 > mx) mx = $6 }
        END { if (n) printf "%d %.1f %.1f %.1f\n", n, t / n, mn, mx; else print "0 0 0 0" }' "$file"
}

_kib() { lsm_human_bytes "$(($1 * 1024))"; }

memory_evaluate() {
    local status
    status="$(lsm_threshold_status "$MEM_USAGE_PCT" "$MEMORY_WARNING_THRESHOLD" "$MEMORY_CRITICAL_THRESHOLD")"
    alert_evaluate memory usage "${MEM_USAGE_PCT}%" "$status" \
        "Memory usage ${MEM_USAGE_PCT}% ($(_kib "$MEM_USED") of $(_kib "$MEM_TOTAL"), $(_kib "$MEM_AVAILABLE") available; warning ${MEMORY_WARNING_THRESHOLD}%, critical ${MEMORY_CRITICAL_THRESHOLD}%)"

    if ((SWAP_TOTAL > 0)); then
        status="$(lsm_threshold_status "$SWAP_USAGE_PCT" "$SWAP_WARNING_THRESHOLD" "$SWAP_CRITICAL_THRESHOLD")"
        alert_evaluate memory swap_usage "${SWAP_USAGE_PCT}%" "$status" \
            "Swap usage ${SWAP_USAGE_PCT}% ($(_kib "$SWAP_USED") of $(_kib "$SWAP_TOTAL"); warning ${SWAP_WARNING_THRESHOLD}%, critical ${SWAP_CRITICAL_THRESHOLD}%)"
    else
        lsm_record_result memory swap_usage "n/a" INFO "No swap space configured"
    fi
    lsm_record_result memory total "$(_kib "$MEM_TOTAL")" INFO "Total RAM"
    lsm_record_result memory available "$(_kib "$MEM_AVAILABLE")" INFO "Available RAM"
    lsm_record_result memory free "$(_kib "$MEM_FREE")" INFO "Free (unused) RAM"
    lsm_record_result memory buffers_cache "$(_kib "$((MEM_BUFFERS + MEM_CACHED))")" INFO "Buffers + page cache"
}

memory_display() {
    local samples avg mn mx
    read -r samples avg mn mx < <(memory_history_summary 24)
    lsm_print_header "Memory Monitor"
    lsm_print_section "Physical memory"
    lsm_kv "Total" "$(_kib "$MEM_TOTAL")"
    lsm_kv "Used" "$(_kib "$MEM_USED")"
    lsm_kv "Available" "$(_kib "$MEM_AVAILABLE")$([[ "$MEM_AVAILABLE_ESTIMATED" == true ]] && printf ' (estimated)')"
    lsm_kv "Free" "$(_kib "$MEM_FREE")"
    lsm_kv "Buffers / cache" "$(_kib "$MEM_BUFFERS") / $(_kib "$MEM_CACHED")"
    lsm_kv "Utilisation" "${MEM_USAGE_PCT}%" "$(lsm_threshold_status "$MEM_USAGE_PCT" "$MEMORY_WARNING_THRESHOLD" "$MEMORY_CRITICAL_THRESHOLD")"
    lsm_kv "Thresholds" "warning ${MEMORY_WARNING_THRESHOLD}% / critical ${MEMORY_CRITICAL_THRESHOLD}%"
    lsm_print_section "Swap"
    if ((SWAP_TOTAL > 0)); then
        lsm_kv "Total / used" "$(_kib "$SWAP_TOTAL") / $(_kib "$SWAP_USED")"
        lsm_kv "Utilisation" "${SWAP_USAGE_PCT}%" "$(lsm_threshold_status "$SWAP_USAGE_PCT" "$SWAP_WARNING_THRESHOLD" "$SWAP_CRITICAL_THRESHOLD")"
    else
        lsm_kv "Swap" "not configured"
    fi
    lsm_print_section "History (last 24h)"
    if ((samples > 0)); then
        lsm_kv "Samples" "$samples"
        lsm_kv "Average / min / max" "${avg}% / ${mn}% / ${mx}%"
    else
        lsm_kv "Samples" "none recorded yet"
    fi
    lsm_print_section "Top ${TOP_PROCESS_COUNT} memory-consuming processes"
    lsm_is_quiet || _memory_top_table <"$MEM_TOP_FILE"
}

# Convert RSS KiB column to human-readable before rendering.
_memory_top_table() {
    local pid user pmem rss cmd
    while IFS=$'\t' read -r pid user pmem rss cmd; do
        printf '%s\t%s\t%s\t%s\t%s\n' "$pid" "$user" "$pmem" "$(_kib "$rss")" "$cmd"
    done | sysinfo_format_process_table "MEM%" "RSS"
}

memory_check() {
    log_set_component memory
    if ! memory_collect; then
        lsm_record_result memory usage "n/a" UNKNOWN "Unable to parse ${LSM_PROC_MEMINFO}"
        log_error "Unable to read memory statistics from ${LSM_PROC_MEMINFO}"
        return 0
    fi
    memory_evaluate
    memory_history_append
    _memory_top_table <"$MEM_TOP_FILE" | lsm_record_detail memory "Top memory-consuming processes"
    memory_display
    log_info "Memory usage ${MEM_USAGE_PCT}%, swap ${SWAP_USAGE_PCT}%"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    lsm_module_main memory memory_check "$@"
fi
