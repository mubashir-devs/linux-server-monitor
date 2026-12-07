#!/usr/bin/env bash
# =============================================================================
# scripts/report_generator.sh - TXT / HTML / CSV health reports
#
# Collects every module (reusing results already gathered in the same run),
# then renders:
#   REPORT_DIR/report_<host>_<YYYYmmdd_HHMMSS>.txt   plain-text report
#   REPORT_DIR/report_<host>_<YYYYmmdd_HHMMSS>.html  self-contained HTML with
#                                                    colour-coded status
#   REPORT_DIR/report_<host>_<YYYYmmdd_HHMMSS>.csv   one row per check
# plus report_latest.<ext> symlinks, and applies REPORT_RETENTION_DAYS.
#
# All dynamic content is HTML-escaped; CSV fields are RFC 4180 quoted and
# protected against spreadsheet formula injection.
#
# Usage: report_generator.sh [--format txt,html,csv] [--config FILE] [--verbose] [--quiet]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_REPORT_GENERATOR_SH:-}" ]] && return 0
_LSM_REPORT_GENERATOR_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/health_check.sh
source "${LSM_ROOT}/scripts/health_check.sh"

REPORT_FILES=()

# report_results COMPONENT - result rows "check value status message"
report_results() {
    awk -F'\t' -v c="$1" '$2 == c { printf "%s\t%s\t%s\t%s\n", $3, $4, $5, $6 }' "$LSM_RESULTS_FILE"
}

report_detail_file() { printf '%s/%s.txt' "$LSM_DETAIL_DIR" "$1"; }

# --------------------------------------------------------------------------- TXT
report_render_txt() {
    local out="$1" component status line
    line="$(printf '%*s' 78 '' | tr ' ' '=')"
    {
        printf '%s\n  %s\n  Server Health Report\n%s\n\n' "$line" "$LSM_NAME" "$line"
        printf '  %-22s %s\n' "Hostname" "$(sysinfo_hostname)" "Operating system" "$(sysinfo_os)" \
            "Kernel" "$(sysinfo_kernel)" "Architecture" "$(sysinfo_arch)" "Uptime" "$(sysinfo_uptime)" \
            "CPU" "$(sysinfo_cpu_model) (${CPU_CORES:-$(sysinfo_cpu_cores)} logical CPUs)" \
            "Generated" "$(printf '%(%Y-%m-%d %H:%M:%S %Z)T' -1)" "Monitor version" "$LSM_VERSION"
        printf '\n  %-22s %s\n' "OVERALL HEALTH" "$(lsm_worst_status)"
        printf '  %-22s %s/100\n' "Health score" "$(health_score)"
        printf '  %-22s critical=%s warning=%s unknown=%s\n' "Findings" \
            "$(lsm_count_status CRITICAL)" "$(lsm_count_status WARNING)" "$(lsm_count_status UNKNOWN)"

        for component in "${HEALTH_COMPONENTS[@]}"; do
            status="$(lsm_worst_status "$component")"
            printf '\n%s\n  %s  [%s]\n%s\n' "$line" "${HEALTH_TITLES[$component]}" "$status" "$line"
            report_results "$component" | awk -F'\t' '{ printf "  %-9s %-28s %-22s %s\n", $3, substr($1, 1, 28), substr($2, 1, 22), $4 }'
            if [[ -f "$(report_detail_file "$component")" ]]; then
                printf '\n'
                sed 's/^/  /' "$(report_detail_file "$component")"
            fi
        done

        printf '\n%s\n  Recent alerts (WARNING and above)\n%s\n' "$line" "$line"
        local events
        events="$(alert_recent_events "$REPORT_RECENT_EVENTS" WARNING)"
        if [[ -n "$events" ]]; then
            printf '%s\n' "$events" | awk -F'|' '{ printf "  %-25s %-9s %-9s %s\n", $1, $2, $4, $5 }'
        else
            printf '  none\n'
        fi
        printf '\n-- end of report --\n'
    } >"$out"
}

# -------------------------------------------------------------------------- HTML
_html_badge() {
    local s="$1"
    printf '<span class="badge %s">%s</span>' "${s,,}" "$(lsm_html_escape "$s")"
}

report_render_html() {
    local out="$1" component status overall score host
    overall="$(lsm_worst_status)"
    score="$(health_score)"
    host="$(lsm_html_escape "$(sysinfo_hostname)")"
    {
        cat <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
HTML
        printf '<title>Server Health Report - %s</title>\n' "$host"
        cat <<'HTML'
<style>
  :root { --ok:#1e8e3e; --warning:#b06000; --critical:#c5221f; --unknown:#5f6368; --info:#1a73e8;
          --bg:#f6f7f9; --card:#fff; --text:#202124; --muted:#5f6368; --border:#e0e3e7; }
  * { box-sizing: border-box; }
  body { margin:0; font:14px/1.5 -apple-system, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; background:var(--bg); color:var(--text); }
  header { background:#1f2933; color:#fff; padding:24px 32px; }
  header h1 { margin:0 0 4px; font-size:22px; font-weight:600; }
  header p { margin:0; color:#cbd2d9; }
  main { max-width:1200px; margin:0 auto; padding:24px 32px 48px; }
  .grid { display:grid; grid-template-columns:repeat(auto-fit, minmax(180px, 1fr)); gap:12px; margin-bottom:20px; }
  .card { background:var(--card); border:1px solid var(--border); border-radius:8px; padding:14px 16px; }
  .card .label { color:var(--muted); font-size:12px; text-transform:uppercase; letter-spacing:.04em; }
  .card .value { font-size:20px; font-weight:600; margin-top:4px; }
  .card.ok { border-top:4px solid var(--ok); } .card.warning { border-top:4px solid var(--warning); }
  .card.critical { border-top:4px solid var(--critical); } .card.unknown { border-top:4px solid var(--unknown); }
  section { background:var(--card); border:1px solid var(--border); border-radius:8px; margin:16px 0; overflow:hidden; }
  section h2 { margin:0; padding:12px 16px; font-size:16px; border-bottom:1px solid var(--border); display:flex; justify-content:space-between; align-items:center; }
  table { width:100%; border-collapse:collapse; }
  th, td { text-align:left; padding:8px 16px; border-bottom:1px solid var(--border); vertical-align:top; }
  th { background:#fafbfc; color:var(--muted); font-weight:600; font-size:12px; text-transform:uppercase; }
  tr:last-child td { border-bottom:none; }
  td.check { font-family:ui-monospace, SFMono-Regular, Menlo, monospace; font-size:12px; white-space:nowrap; }
  .badge { display:inline-block; min-width:76px; text-align:center; padding:2px 8px; border-radius:12px; font-size:12px; font-weight:600; color:#fff; }
  .badge.ok { background:var(--ok); } .badge.warning { background:var(--warning); } .badge.critical { background:var(--critical); }
  .badge.unknown { background:var(--unknown); } .badge.info { background:var(--info); }
  tr.critical td { background:#fce8e6; } tr.warning td { background:#fef7e0; }
  details { padding:8px 16px 12px; } summary { cursor:pointer; color:var(--info); }
  pre { background:#f1f3f4; padding:12px; border-radius:6px; overflow-x:auto; font-size:12px; line-height:1.4; }
  dl.sys { display:grid; grid-template-columns:max-content 1fr; gap:6px 18px; padding:12px 16px; margin:0; }
  dl.sys dt { color:var(--muted); } dl.sys dd { margin:0; }
  footer { color:var(--muted); font-size:12px; text-align:center; margin-top:24px; }
</style>
</head>
<body>
HTML
        printf '<header><h1>Server Health Report &mdash; %s</h1><p>Generated %s by %s v%s</p></header>\n<main>\n' \
            "$host" "$(lsm_html_escape "$(printf '%(%Y-%m-%d %H:%M:%S %Z)T' -1)")" "$(lsm_html_escape "$LSM_SHORT_NAME")" "$LSM_VERSION"

        # Summary cards
        printf '<div class="grid">\n'
        printf '<div class="card %s"><div class="label">Overall health</div><div class="value">%s</div></div>\n' "${overall,,}" "$(_html_badge "$overall")"
        printf '<div class="card %s"><div class="label">Health score</div><div class="value">%s/100</div></div>\n' "${overall,,}" "$score"
        for component in "${HEALTH_COMPONENTS[@]}"; do
            status="$(lsm_worst_status "$component")"
            printf '<div class="card %s"><div class="label">%s</div><div class="value">%s</div></div>\n' \
                "${status,,}" "$(lsm_html_escape "${HEALTH_TITLES[$component]}")" "$(_html_badge "$status")"
        done
        printf '</div>\n'

        # System information
        printf '<section><h2>System information</h2><dl class="sys">\n'
        local k v
        while IFS=$'\t' read -r k v; do
            printf '<dt>%s</dt><dd>%s</dd>\n' "$(lsm_html_escape "$k")" "$(lsm_html_escape "$v")"
        done < <(printf '%s\t%s\n' "Hostname" "$(sysinfo_hostname)" "Operating system" "$(sysinfo_os)" \
            "Kernel" "$(sysinfo_kernel)" "Architecture" "$(sysinfo_arch)" "Uptime" "$(sysinfo_uptime)" \
            "CPU" "$(sysinfo_cpu_model) ($(sysinfo_cpu_cores) logical CPUs)" \
            "Findings" "critical $(lsm_count_status CRITICAL), warning $(lsm_count_status WARNING), unknown $(lsm_count_status UNKNOWN)")
        printf '</dl></section>\n'

        # Component sections
        local check value st msg
        for component in "${HEALTH_COMPONENTS[@]}"; do
            status="$(lsm_worst_status "$component")"
            printf '<section id="%s"><h2>%s %s</h2>\n' "$component" "$(lsm_html_escape "${HEALTH_TITLES[$component]}")" "$(_html_badge "$status")"
            printf '<table><thead><tr><th>Status</th><th>Check</th><th>Value</th><th>Details</th></tr></thead><tbody>\n'
            while IFS=$'\t' read -r check value st msg; do
                printf '<tr class="%s"><td>%s</td><td class="check">%s</td><td>%s</td><td>%s</td></tr>\n' "${st,,}" \
                    "$(_html_badge "$st")" "$(lsm_html_escape "$check")" "$(lsm_html_escape "$value")" "$(lsm_html_escape "$msg")"
            done < <(report_results "$component")
            printf '</tbody></table>\n'
            if [[ -f "$(report_detail_file "$component")" ]]; then
                printf '<details><summary>Details</summary><pre>'
                lsm_html_escape "$(cat "$(report_detail_file "$component")")"
                printf '</pre></details>\n'
            fi
            printf '</section>\n'
        done

        # Recent events
        printf '<section><h2>Recent alerts (WARNING and above)</h2>\n'
        printf '<table><thead><tr><th>Time</th><th>Severity</th><th>Component</th><th>Message</th></tr></thead><tbody>\n'
        local ts sev _host comp m found=false
        while IFS='|' read -r ts sev _host comp m; do
            found=true
            printf '<tr class="%s"><td>%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n' "${sev,,}" "$(lsm_html_escape "$ts")" \
                "$(_html_badge "$sev")" "$(lsm_html_escape "$comp")" "$(lsm_html_escape "$m")"
        done < <(alert_recent_events "$REPORT_RECENT_EVENTS" WARNING)
        [[ "$found" == true ]] || printf '<tr><td colspan="4">No recent alerts.</td></tr>\n'
        printf '</tbody></table></section>\n'

        printf '<footer>%s &middot; v%s &middot; thresholds and settings: %s</footer>\n</main>\n</body>\n</html>\n' \
            "$(lsm_html_escape "$LSM_NAME")" "$LSM_VERSION" "$(lsm_html_escape "${LSM_CONFIG_FILE:-defaults}")"
    } >"$out"
}

# --------------------------------------------------------------------------- CSV
report_render_csv() {
    local out="$1" host ts component check value status message
    host="$(sysinfo_hostname)"
    {
        printf 'timestamp,hostname,component,check,value,status,message\n'
        while IFS=$'\t' read -r ts component check value status message; do
            printf '%s,%s,%s,%s,%s,%s,%s\n' "$(lsm_csv_field "$ts")" "$(lsm_csv_field "$host")" \
                "$(lsm_csv_field "$component")" "$(lsm_csv_field "$check")" "$(lsm_csv_field "$value")" \
                "$(lsm_csv_field "$status")" "$(lsm_csv_field "$message")"
        done <"$LSM_RESULTS_FILE"
        printf '%s,%s,%s,%s,%s,%s,%s\n' "$(lsm_csv_field "$(lsm_now_iso)")" "$(lsm_csv_field "$host")" \
            '"overall"' '"health_score"' "\"$(health_score)\"" "$(lsm_csv_field "$(lsm_worst_status)")" '"Overall server health"'
    } >"$out"
}

# report_apply_retention - remove reports older than REPORT_RETENTION_DAYS
report_apply_retention() {
    local count
    count="$(find "$REPORT_DIR" -maxdepth 2 -type f \( -name 'report_*.txt' -o -name 'report_*.html' -o -name 'report_*.csv' -o -name 'log_report_*.txt' \) \
        -mmin +$((REPORT_RETENTION_DAYS * 1440)) -print -delete 2>/dev/null | wc -l)"
    ((count > 0)) && log_info "Report retention removed ${count} file(s) older than ${REPORT_RETENTION_DAYS} days"
    return 0
}

# report_generate "FORMATS" - collect and render; paths stored in REPORT_FILES
report_generate() {
    local formats="${1:-$REPORT_FORMATS}" fmt base tmp final
    log_set_component report
    formats="${formats//,/ }"
    validate_value "enumlist:txt|html|csv" "$formats" || lsm_die "$EXIT_USAGE" "Invalid report format list: ${formats} (allowed: txt html csv)"
    health_collect_all
    log_set_component report

    mkdir -p -- "$REPORT_DIR"
    base="${REPORT_DIR}/report_$(_backup_host)_$(printf '%(%Y%m%d_%H%M%S)T' -1)"
    REPORT_FILES=()
    local -a fmts
    read -r -a fmts <<<"$formats"
    for fmt in "${fmts[@]}"; do
        final="${base}.${fmt}"
        tmp="$(mktemp "${final}.XXXXXX")"
        "report_render_${fmt}" "$tmp"
        chmod 640 "$tmp"
        mv -f -- "$tmp" "$final"
        ln -sfn -- "${final##*/}" "${REPORT_DIR}/report_latest.${fmt}"
        REPORT_FILES+=("$final")
        log_info "Report written: ${final}"
    done
    report_apply_retention

    lsm_print_header "Reports generated"
    local f
    for f in "${REPORT_FILES[@]}"; do
        lsm_kv "${f##*.}" "$f"
    done
    lsm_kv "Overall health" "$(lsm_worst_status) (score $(health_score)/100)" "$(lsm_worst_status)"
    return 0
}

report_main() {
    local config="" formats=""
    while (($# > 0)); do
        case "$1" in
            -f | --format)
                formats="${2:-}"
                [[ -n "$formats" ]] || {
                    printf 'Error: --format needs a list\n' >&2
                    exit "$EXIT_USAGE"
                }
                shift 2
                ;;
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
                printf 'Usage: %s [--format txt,html,csv] [--config FILE] [--verbose] [--quiet]\n' "${0##*/}"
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
    report_generate "$formats"
    exit "$(lsm_status_exit_code "$(lsm_worst_status)")"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    report_main "$@"
fi
