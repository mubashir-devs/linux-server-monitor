#!/usr/bin/env bash
# =============================================================================
# scripts/log_analyzer.sh - System log analysis
#
# Sources (LOG_SOURCE):
#   journal - systemd journal via journalctl (priority filters, time window)
#   files   - traditional files in LOG_FILES (/var/log/syslog, messages,
#             auth.log, secure, kern.log); last LOG_MAX_LINES lines each
#   auto    - journal when available, otherwise files
#
# Produces counts of errors, warnings, critical events and authentication
# failures, categorises notable events (OOM, kernel, disk I/O, service
# failures, network, hardware), lists the top error sources and writes a
# daily report to REPORT_DIR/logs/.
#
# Privacy: sample lines are passed through a redaction filter that removes
# passwords, tokens, API keys, bearer credentials, URL credentials and long
# hex/JWT secrets. Files that are not readable are skipped, never forced.
#
# Usage: log_analyzer.sh [--config FILE] [--verbose] [--quiet] [--no-color]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_LOG_ANALYZER_SH:-}" ]] && return 0
_LSM_LOG_ANALYZER_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/alert_manager.sh
source "${LSM_ROOT}/scripts/alert_manager.sh"

LOGS_ALL="" LOGS_ERR="" LOGS_WARN="" LOGS_CRIT="" LOGS_SUMMARY=""
LOGS_SOURCE_USED="" LOGS_VISIBILITY="full" LOGS_SCANNED=""

# Category name -> extended regular expression (matched case-insensitively).
declare -gA LOGS_PATTERNS=(
    [auth_failures]='authentication failure|failed password|invalid user|failed su |incorrect password attempt|auth could not identify|failed login|login incorrect|maximum authentication attempts exceeded'
    [oom]='out of memory|oom-kill|invoked oom-killer|oom_reaper'
    [kernel]='Kernel panic|general protection fault|kernel BUG at|BUG: (unable to handle|soft lockup|scheduling while|kernel NULL)|Oops: |segfault at |soft lockup - CPU|blocked for more than [0-9]+ seconds'
    [disk_io]='i/o error|ext4-fs error|xfs .*(error|corrupt)|buffer i/o error|blk_update_request|remounting filesystem read-only|medium error|critical medium error'
    [service_failures]='failed to start|entered failed state|failed with result|main process exited, code=(killed|dumped)'
    [network]='link is down|nic link is down|netdev watchdog|carrier lost|link becomes not ready'
    [hardware]='Machine check|mce: \[Hardware Error\]|Hardware Error|temperature above threshold|EDAC .*(CE|UE|error)'
)
# Categories matched case-sensitively (kernel messages have exact casing;
# avoids false positives such as libinput's "kernel bug: Touch jump").
LOGS_CASE_SENSITIVE=(kernel hardware)
# Category -> status when at least one event is found.
declare -gA LOGS_CATEGORY_STATUS=(
    [oom]=WARNING [kernel]=CRITICAL [disk_io]=CRITICAL [service_failures]=WARNING
    [network]=INFO [hardware]=CRITICAL
)
LOGS_CATEGORY_ORDER=(auth_failures oom kernel disk_io service_failures network hardware)
declare -gA LOGS_COUNTS=()

# logs_redact - remove secrets from log lines on stdin; truncate long lines
logs_redact() {
    sed -E \
        -e 's/((pass(word|wd|phrase)?|pwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|authorization|session[_-]?id|cookie)[[:space:]]*[=:][[:space:]]*)[^[:space:],;&"]+/\1[REDACTED]/Ig' \
        -e 's/(bearer|basic)[[:space:]]+[A-Za-z0-9._~+\/=-]{8,}/\1 [REDACTED]/Ig' \
        -e 's#(://[^/:@[:space:]]+:)[^@[:space:]]+@#\1[REDACTED]@#g' \
        -e 's/eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}/[REDACTED-JWT]/g' \
        -e 's/\b[A-Fa-f0-9]{32,}\b/[REDACTED-HEX]/g' |
        cut -c1-240
}

# _logs_grep_flags CATEGORY - grep flags (case-insensitive unless listed)
_logs_grep_flags() {
    if is_in_list "$1" "${LOGS_CASE_SENSITIVE[@]}"; then printf -- '-E'; else printf -- '-Ei'; fi
}

# logs_count CATEGORY FILE - matching line count for a category
logs_count() {
    local n
    n="$(grep "$(_logs_grep_flags "$1")" -c -- "${LOGS_PATTERNS[$1]}" "$2" 2>/dev/null || true)"
    printf '%s' "${n:-0}"
}

# logs_journal_visibility - full when root or in a journal-reading group
logs_journal_visibility() {
    ((EUID == 0)) && {
        printf 'full'
        return 0
    }
    local g
    for g in $(id -nG 2>/dev/null); do
        case "$g" in systemd-journal | adm | wheel) {
            printf 'full'
            return 0
        } ;;
        esac
    done
    printf 'limited'
}

logs_select_source() {
    local want="$LOG_SOURCE"
    if [[ "$want" == auto ]]; then
        if lsm_have journalctl && [[ -d /run/systemd/system || -n "${LSM_FORCE_SYSTEMD:-}" ]]; then
            want=journal
        else
            want=files
        fi
    fi
    if [[ "$want" == journal ]] && ! lsm_have journalctl; then
        log_warning "journalctl not found; falling back to log files"
        want=files
    fi
    printf '%s' "$want"
}

logs_collect_journal() {
    local since="${LOG_ANALYSIS_HOURS} hours ago"
    local -a base=(journalctl --no-pager --quiet --output=short-iso --since "$since")
    LOGS_VISIBILITY="$(logs_journal_visibility)"
    if [[ "$LOGS_VISIBILITY" == limited ]]; then
        log_warning "User $(id -un) is not in systemd-journal/adm: only that user's journal is visible. Add it with: sudo usermod -aG systemd-journal $(id -un)"
    fi
    "${base[@]}" >"$LOGS_ALL" 2>/dev/null || true
    "${base[@]}" --priority=0..3 >"$LOGS_ERR" 2>/dev/null || true
    "${base[@]}" --priority=4..4 >"$LOGS_WARN" 2>/dev/null || true
    "${base[@]}" --priority=0..2 >"$LOGS_CRIT" 2>/dev/null || true
    # "-- No entries --" style markers are not log lines.
    sed -i '/^-- /d' "$LOGS_ALL" "$LOGS_ERR" "$LOGS_WARN" "$LOGS_CRIT"
    LOGS_SCANNED="systemd journal (last ${LOG_ANALYSIS_HOURS}h, ${LOGS_VISIBILITY} visibility)"
}

logs_collect_files() {
    local file read_any=false
    local -a files scanned=() skipped=()
    read -r -a files <<<"$LOG_FILES"
    for file in "${files[@]}"; do
        [[ -e "$file" ]] || continue
        if [[ ! -r "$file" || ! -f "$file" ]]; then
            skipped+=("$file")
            continue
        fi
        tail -n "$LOG_MAX_LINES" -- "$file" >>"$LOGS_ALL" 2>/dev/null || true
        scanned+=("$file")
        read_any=true
    done
    ((${#skipped[@]} > 0)) && log_warning "Skipped unreadable log files (permission denied): ${skipped[*]}"
    if [[ "$read_any" != true ]]; then
        LOGS_SCANNED="none readable"
        return 1
    fi
    grep -Ei '\b(emerg|alert|crit(ical)?|err(or)?|fail(ed|ure)?|fatal)\b' "$LOGS_ALL" >"$LOGS_ERR" || true
    grep -Ei '\bwarn(ing)?\b' "$LOGS_ALL" >"$LOGS_WARN" || true
    grep -Ei '\b(emerg|alert|crit(ical)?|panic|fatal)\b' "$LOGS_ALL" >"$LOGS_CRIT" || true
    LOGS_SCANNED="files: ${scanned[*]} (last ${LOG_MAX_LINES} lines each)"
    LOGS_VISIBILITY="$([[ ${#skipped[@]} -gt 0 ]] && echo limited || echo full)"
}

# logs_top_sources FILE COUNT - most frequent syslog identifiers
logs_top_sources() {
    awk '{ for (i = 2; i <= 6 && i <= NF; i++) if ($i ~ /:$/) { id = $i; sub(/\[[0-9]+\]:$/, "", id); sub(/:$/, "", id); c[id]++; break } }
         END { for (k in c) printf "%d\t%s\n", c[k], k }' "$1" | sort -t $'\t' -k1,1nr | awk -v n="$2" 'NR <= n'
}

logs_collect() {
    lsm_mktemp LOGS_ALL
    lsm_mktemp LOGS_ERR
    lsm_mktemp LOGS_WARN
    lsm_mktemp LOGS_CRIT
    lsm_mktemp LOGS_SUMMARY
    LOGS_SOURCE_USED="$(logs_select_source)"
    if [[ "$LOGS_SOURCE_USED" == journal ]]; then
        logs_collect_journal
    else
        logs_collect_files || return 1
    fi
    local cat
    for cat in "${LOGS_CATEGORY_ORDER[@]}"; do
        LOGS_COUNTS[$cat]="$(logs_count "$cat" "$LOGS_ALL")"
    done
    LOGS_COUNTS[errors]="$(wc -l <"$LOGS_ERR")"
    LOGS_COUNTS[warnings]="$(wc -l <"$LOGS_WARN")"
    LOGS_COUNTS[critical]="$(wc -l <"$LOGS_CRIT")"
    LOGS_COUNTS[total]="$(wc -l <"$LOGS_ALL")"
}

logs_evaluate() {
    local status
    lsm_record_result logs source "$LOGS_SOURCE_USED" INFO "Analysed ${LOGS_SCANNED}; ${LOGS_COUNTS[total]} lines"
    status="$(lsm_threshold_status "${LOGS_COUNTS[errors]}" "$LOG_ERROR_WARNING_THRESHOLD" "$LOG_ERROR_CRITICAL_THRESHOLD")"
    alert_evaluate logs errors "${LOGS_COUNTS[errors]}" "$status" \
        "${LOGS_COUNTS[errors]} error-level log messages in the analysis window (warning ${LOG_ERROR_WARNING_THRESHOLD}, critical ${LOG_ERROR_CRITICAL_THRESHOLD})"
    lsm_record_result logs warnings "${LOGS_COUNTS[warnings]}" INFO "Warning-level log messages"
    if ((LOGS_COUNTS[critical] > 0)); then
        alert_evaluate logs critical_events "${LOGS_COUNTS[critical]}" WARNING \
            "${LOGS_COUNTS[critical]} critical/alert/emergency log messages"
    else
        alert_evaluate logs critical_events 0 OK "No critical/alert/emergency log messages"
    fi
    status="$(lsm_threshold_status "${LOGS_COUNTS[auth_failures]}" "$AUTH_FAILURE_WARNING_THRESHOLD" "$AUTH_FAILURE_CRITICAL_THRESHOLD")"
    alert_evaluate logs auth_failures "${LOGS_COUNTS[auth_failures]}" "$status" \
        "${LOGS_COUNTS[auth_failures]} authentication failures (warning ${AUTH_FAILURE_WARNING_THRESHOLD}, critical ${AUTH_FAILURE_CRITICAL_THRESHOLD})"

    local cat count
    for cat in "${LOGS_CATEGORY_ORDER[@]}"; do
        [[ "$cat" == auth_failures ]] && continue
        count="${LOGS_COUNTS[$cat]}"
        if ((count > 0)); then
            status="${LOGS_CATEGORY_STATUS[$cat]}"
            if [[ "$status" == INFO ]]; then
                lsm_record_result logs "category:${cat}" "$count" INFO "${count} ${cat//_/ } events"
            else
                alert_evaluate logs "category:${cat}" "$count" "$status" "${count} ${cat//_/ } events detected in system logs"
            fi
        else
            alert_evaluate logs "category:${cat}" 0 OK "No ${cat//_/ } events"
        fi
    done
}

# logs_samples CATEGORY - redacted example lines for a category
logs_samples() {
    local cat="$1"
    ((LOG_SAMPLE_COUNT > 0)) || return 0
    { grep "$(_logs_grep_flags "$cat")" -- "${LOGS_PATTERNS[$cat]}" "$LOGS_ALL" 2>/dev/null || true; } | tail -n "$LOG_SAMPLE_COUNT" | logs_redact
}

logs_summary_text() {
    local cat
    printf 'Source        : %s\n' "$LOGS_SCANNED"
    printf 'Lines analysed: %s\n' "${LOGS_COUNTS[total]}"
    printf 'Errors        : %s\n' "${LOGS_COUNTS[errors]}"
    printf 'Warnings      : %s\n' "${LOGS_COUNTS[warnings]}"
    printf 'Critical      : %s\n' "${LOGS_COUNTS[critical]}"
    printf '\nEvents by category:\n'
    for cat in "${LOGS_CATEGORY_ORDER[@]}"; do
        printf '  %-18s %6s\n' "${cat//_/ }" "${LOGS_COUNTS[$cat]}"
    done
    printf '\nTop error sources:\n'
    if [[ -s "$LOGS_ERR" ]]; then
        logs_top_sources "$LOGS_ERR" 10 | awk -F'\t' '{ printf "  %6d  %s\n", $1, $2 }'
    else
        printf '  none\n'
    fi
    for cat in "${LOGS_CATEGORY_ORDER[@]}"; do
        ((LOGS_COUNTS[$cat] > 0)) || continue
        printf '\nRecent %s (redacted):\n' "${cat//_/ }"
        logs_samples "$cat" | sed 's/^/  /'
    done
    if ((LOGS_COUNTS[critical] > 0 && LOG_SAMPLE_COUNT > 0)); then
        printf '\nRecent critical messages (redacted):\n'
        tail -n "$LOG_SAMPLE_COUNT" "$LOGS_CRIT" | logs_redact | sed 's/^/  /'
    fi
}

# logs_write_daily_report - REPORT_DIR/logs/log_report_YYYY-MM-DD.txt
logs_write_daily_report() {
    local dir="${REPORT_DIR}/logs" file tmp
    mkdir -p -- "$dir"
    file="${dir}/log_report_$(printf '%(%Y-%m-%d)T' -1).txt"
    tmp="$(mktemp "${file}.XXXXXX")"
    {
        printf 'Log Analysis Report - %s\n' "$(sysinfo_hostname)"
        printf 'Generated: %s\n' "$(lsm_now_iso)"
        printf 'Window   : last %s hours\n' "$LOG_ANALYSIS_HOURS"
        printf '%s\n\n' "------------------------------------------------------------"
        cat "$LOGS_SUMMARY"
    } >"$tmp"
    chmod 640 "$tmp"
    mv -f -- "$tmp" "$file"
    LOGS_DAILY_REPORT="$file"
}

logs_display() {
    lsm_print_header "Log Analyzer"
    lsm_print_section "Summary (last ${LOG_ANALYSIS_HOURS}h)"
    lsm_kv "Source" "$LOGS_SOURCE_USED ($LOGS_VISIBILITY visibility)"
    lsm_kv "Errors" "${LOGS_COUNTS[errors]}" "$(lsm_threshold_status "${LOGS_COUNTS[errors]}" "$LOG_ERROR_WARNING_THRESHOLD" "$LOG_ERROR_CRITICAL_THRESHOLD")"
    lsm_kv "Warnings" "${LOGS_COUNTS[warnings]}"
    lsm_kv "Critical events" "${LOGS_COUNTS[critical]}" "$([[ ${LOGS_COUNTS[critical]} -gt 0 ]] && echo WARNING || echo OK)"
    lsm_kv "Authentication failures" "${LOGS_COUNTS[auth_failures]}" "$(lsm_threshold_status "${LOGS_COUNTS[auth_failures]}" "$AUTH_FAILURE_WARNING_THRESHOLD" "$AUTH_FAILURE_CRITICAL_THRESHOLD")"
    lsm_is_quiet && return 0
    lsm_print_section "Details"
    tail -n +7 "$LOGS_SUMMARY" | sed 's/^/  /'
    lsm_print_section "Daily report"
    lsm_kv "Written to" "${LOGS_DAILY_REPORT:-n/a}"
}

logs_check() {
    log_set_component logs
    if ! logs_collect; then
        lsm_record_result logs source "none" UNKNOWN "No readable log source (journal unavailable, files unreadable)"
        log_error "No readable log source found"
        return 0
    fi
    logs_summary_text >"$LOGS_SUMMARY"
    logs_evaluate
    lsm_record_detail logs "Log analysis summary" <"$LOGS_SUMMARY"
    logs_write_daily_report
    logs_display
    log_info "Analysed ${LOGS_COUNTS[total]} log lines: ${LOGS_COUNTS[errors]} errors, ${LOGS_COUNTS[auth_failures]} auth failures"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    lsm_module_main logs logs_check "$@"
fi
