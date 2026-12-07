#!/usr/bin/env bash
# =============================================================================
# scripts/health_check.sh - Aggregated server health assessment
#
# Runs every monitoring module (each isolated, so one failure cannot stop the
# others), then prints a scoreboard with the worst status per component, the
# issues found and an overall health score:
#
#   score = 100 - 15 x CRITICAL - 5 x WARNING - 2 x UNKNOWN   (minimum 0)
#
# Exit code follows the worst status: 0 OK, 1 WARNING, 2 CRITICAL, 3 UNKNOWN.
#
# Usage: health_check.sh [--config FILE] [--verbose] [--quiet] [--no-color]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_HEALTH_CHECK_SH:-}" ]] && return 0
_LSM_HEALTH_CHECK_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/alert_manager.sh
source "${LSM_ROOT}/scripts/alert_manager.sh"
# shellcheck source=scripts/cpu_monitor.sh
source "${LSM_ROOT}/scripts/cpu_monitor.sh"
# shellcheck source=scripts/memory_monitor.sh
source "${LSM_ROOT}/scripts/memory_monitor.sh"
# shellcheck source=scripts/disk_monitor.sh
source "${LSM_ROOT}/scripts/disk_monitor.sh"
# shellcheck source=scripts/network_monitor.sh
source "${LSM_ROOT}/scripts/network_monitor.sh"
# shellcheck source=scripts/process_monitor.sh
source "${LSM_ROOT}/scripts/process_monitor.sh"
# shellcheck source=scripts/service_monitor.sh
source "${LSM_ROOT}/scripts/service_monitor.sh"
# shellcheck source=scripts/log_analyzer.sh
source "${LSM_ROOT}/scripts/log_analyzer.sh"
# shellcheck source=scripts/backup.sh
source "${LSM_ROOT}/scripts/backup.sh"

# Component id -> display title (order matters for presentation).
HEALTH_COMPONENTS=(cpu memory disk network process services logs backup)
declare -gA HEALTH_TITLES=(
    [cpu]="CPU" [memory]="Memory" [disk]="Disk" [network]="Network" [process]="Processes"
    [services]="Services" [logs]="Logs" [backup]="Backup"
)
# Component id -> check function.
declare -gA HEALTH_CHECKS=(
    [cpu]=cpu_check [memory]=memory_check [disk]=disk_check [network]=network_check
    [process]=process_check [services]=services_check [logs]=logs_check [backup]=backup_status_check
)

# health_collect_all - run every module not yet run in this execution (quietly)
health_collect_all() {
    local saved_quiet="$LSM_QUIET" component
    LSM_QUIET=1
    # Findings are presented by the scoreboard/report; keep the console clean
    # unless --verbose was requested.
    if [[ "$LSM_CONSOLE_LEVEL" != DEBUG ]]; then
        local LSM_CONSOLE_LEVEL=ERROR
    fi
    for component in "${HEALTH_COMPONENTS[@]}"; do
        # backup_status is tracked separately from an explicit --backup run.
        local run_name="$component"
        [[ "$component" == backup ]] && run_name="backup_status"
        lsm_run_module "$run_name" "${HEALTH_CHECKS[$component]}"
    done
    LSM_QUIET="$saved_quiet"
}

# health_score - numeric 0..100 score from recorded results
health_score() {
    local crit warn unk score
    crit="$(lsm_count_status CRITICAL)"
    warn="$(lsm_count_status WARNING)"
    unk="$(lsm_count_status UNKNOWN)"
    score=$((100 - 15 * crit - 5 * warn - 2 * unk))
    ((score < 0)) && score=0
    printf '%s' "$score"
}

# health_component_issues COMPONENT - WARNING/CRITICAL/UNKNOWN messages
health_component_issues() {
    awk -F'\t' -v c="$1" '$2 == c && ($5 == "WARNING" || $5 == "CRITICAL" || $5 == "UNKNOWN") { print $5 "\t" $6 }' "$LSM_RESULTS_FILE"
}

health_component_check_count() {
    awk -F'\t' -v c="$1" '$2 == c { n++ } END { print n + 0 }' "$LSM_RESULTS_FILE"
}

health_display() {
    local component status issues count overall score
    overall="$(lsm_worst_status)"
    score="$(health_score)"
    lsm_print_header "Server Health Summary - $(sysinfo_hostname)"
    lsm_kv "Operating system" "$(sysinfo_os)"
    lsm_kv "Kernel" "$(sysinfo_kernel)"
    lsm_kv "Uptime" "$(sysinfo_uptime)"
    lsm_kv "Checked at" "$(printf '%(%Y-%m-%d %H:%M:%S %Z)T' -1)"
    lsm_print_section "Components"
    lsm_is_quiet || printf '  %-12s %-12s %7s  %s\n' "COMPONENT" "STATUS" "CHECKS" "ISSUES"
    for component in "${HEALTH_COMPONENTS[@]}"; do
        status="$(lsm_worst_status "$component")"
        count="$(health_component_check_count "$component")"
        ((count == 0)) && status="UNKNOWN"
        issues="$(health_component_issues "$component" | wc -l)"
        lsm_is_quiet || printf '  %-12s %s %7s  %s\n' "${HEALTH_TITLES[$component]}" "$(lsm_badge "$status")" "$count" \
            "$([[ "$issues" -gt 0 ]] && printf '%s issue(s)' "$issues" || printf -- '-')"
    done
    if ! lsm_is_quiet && [[ -n "$(awk -F'\t' '$5 == "WARNING" || $5 == "CRITICAL" || $5 == "UNKNOWN"' "$LSM_RESULTS_FILE")" ]]; then
        lsm_print_section "Issues"
        awk -F'\t' '$5 == "CRITICAL"' "$LSM_RESULTS_FILE" | while IFS=$'\t' read -r _ c _ _ s m; do
            printf '  %s %-9s %s\n' "$(lsm_badge "$s")" "$c" "$m"
        done
        awk -F'\t' '$5 == "WARNING" || $5 == "UNKNOWN"' "$LSM_RESULTS_FILE" | while IFS=$'\t' read -r _ c _ _ s m; do
            printf '  %s %-9s %s\n' "$(lsm_badge "$s")" "$c" "$m"
        done
    fi
    lsm_print_section "Overall"
    lsm_kv "Overall status" "$overall" "$overall"
    lsm_kv "Health score" "${score}/100"
    if lsm_is_quiet; then
        printf 'HEALTH %s score=%s critical=%s warning=%s unknown=%s\n' "$overall" "$score" \
            "$(lsm_count_status CRITICAL)" "$(lsm_count_status WARNING)" "$(lsm_count_status UNKNOWN)"
    fi
    return 0
}

health_run() {
    log_set_component health
    health_collect_all
    health_display
    log_info "Health check: $(lsm_worst_status), score $(health_score)/100"
}

health_main() {
    local config=""
    while (($# > 0)); do
        case "$1" in
            -c | --config)
                config="${2:-}"
                [[ -n "$config" ]] || {
                    printf 'Error: --config needs a FILE\n' >&2
                    exit "$EXIT_USAGE"
                }
                shift 2
                ;;
            -v | --verbose) LSM_CONSOLE_LEVEL=DEBUG && shift ;;
            -q | --quiet) LSM_QUIET=1 LSM_CONSOLE_LEVEL=ERROR && shift ;;
            --no-color) LSM_COLOR_OVERRIDE=never && shift ;;
            -h | --help)
                printf 'Usage: %s [--config FILE] [--verbose] [--quiet] [--no-color]\n' "${0##*/}"
                exit 0
                ;;
            *)
                printf 'Error: unknown option %s\n' "$1" >&2
                exit "$EXIT_USAGE"
                ;;
        esac
    done
    lsm_init "$config"
    lsm_acquire_lock monitor || lsm_die "$EXIT_LOCKED" "Another monitoring run is in progress"
    health_run
    exit "$(lsm_status_exit_code "$(lsm_worst_status)")"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    health_main "$@"
fi
