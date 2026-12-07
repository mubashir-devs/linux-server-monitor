#!/usr/bin/env bash
# =============================================================================
# scripts/service_monitor.sh - systemd service health monitoring
#
# * Services are read from SERVICES_CONFIG (see config/services.conf).
# * Detects inactive, failed, missing and transitional services and reports
#   every failed unit on the system.
# * Prints recovery recommendations for unhealthy services.
# * Automatic restart happens ONLY when ENABLE_AUTO_RECOVERY=true AND the
#   service is marked auto_restart=yes AND the per-service attempt budget
#   (AUTO_RECOVERY_MAX_ATTEMPTS per AUTO_RECOVERY_WINDOW) is not exhausted.
#   Restarts need root or a sudoers rule (sudo -n, never interactive).
#
# Usage: service_monitor.sh [--config FILE] [--verbose] [--quiet] [--no-color]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_SERVICE_MONITOR_SH:-}" ]] && return 0
_LSM_SERVICE_MONITOR_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/alert_manager.sh
source "${LSM_ROOT}/scripts/alert_manager.sh"

SVC_DATA_FILE=""
SVC_FAILED_UNITS_FILE=""
SVC_RECOMMEND_FILE=""

# services_systemd_available - true when systemd is PID 1 and systemctl exists
services_systemd_available() {
    lsm_have systemctl || return 1
    [[ -n "${LSM_FORCE_SYSTEMD:-}" || -d /run/systemd/system ]]
}

# services_parse_config FILE - validated "names criticality auto_restart" lines
services_parse_config() {
    local file="$1" line names crit auto extra lineno=0 name
    local -a alts
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line%%#*}"
        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        read -r names crit auto extra <<<"$line"
        crit="${crit:-critical}"
        auto="${auto:-no}"
        if [[ -n "${extra:-}" ]]; then
            log_warning "${file}:${lineno}: too many fields; line ignored"
            continue
        fi
        if [[ ! "$crit" =~ ^(critical|optional)$ || ! "$auto" =~ ^(yes|no)$ ]]; then
            log_warning "${file}:${lineno}: expected 'critical|optional' and 'yes|no'; line ignored"
            continue
        fi
        IFS='|' read -r -a alts <<<"$names"
        local ok=true
        for name in "${alts[@]}"; do
            is_service_name "$name" || ok=false
        done
        if [[ "$ok" != true || ${#alts[@]} -eq 0 ]]; then
            log_warning "${file}:${lineno}: invalid service name '${names}'; line ignored"
            continue
        fi
        printf '%s %s %s\n' "$names" "$crit" "$auto"
    done <"$file"
}

_svc_unit() { [[ "$1" == *.* ]] && printf '%s' "$1" || printf '%s.service' "$1"; }

# service_properties UNIT - "load active sub enabled restarts since" (tab separated)
service_properties() {
    local unit="$1"
    systemctl show "$unit" --no-pager \
        -p LoadState -p ActiveState -p SubState -p UnitFileState -p NRestarts -p ActiveEnterTimestamp 2>/dev/null |
        awk -F= '{ k = $1; v = substr($0, length(k) + 2); p[k] = v }
             END { printf "%s\t%s\t%s\t%s\t%s\t%s\n",
                   (p["LoadState"] ? p["LoadState"] : "not-found"), (p["ActiveState"] ? p["ActiveState"] : "unknown"),
                   (p["SubState"] ? p["SubState"] : "-"), (p["UnitFileState"] ? p["UnitFileState"] : "-"),
                   (p["NRestarts"] != "" ? p["NRestarts"] : "-"), (p["ActiveEnterTimestamp"] ? p["ActiveEnterTimestamp"] : "-") }'
}

# service_resolve "a|b" - first alternative whose unit is loaded; else first name
service_resolve() {
    local -a alts
    local name unit load
    IFS='|' read -r -a alts <<<"$1"
    for name in "${alts[@]}"; do
        unit="$(_svc_unit "$name")"
        load="$(service_properties "$unit" | cut -f1)"
        if [[ "$load" != not-found ]]; then
            printf '%s' "$unit"
            return 0
        fi
    done
    _svc_unit "${alts[0]}"
}

_recovery_state_file() { printf '%s/recovery.state' "$STATE_DIR"; }

# service_recovery_allowed UNIT - attempt budget check
service_recovery_allowed() {
    local unit="$1" file now count
    file="$(_recovery_state_file)"
    now="$(lsm_now_epoch)"
    [[ -f "$file" ]] || return 0
    count="$(awk -F'|' -v u="$unit" -v t="$((now - AUTO_RECOVERY_WINDOW))" '$1 == u && $2 >= t { n++ } END { print n + 0 }' "$file")"
    ((count < AUTO_RECOVERY_MAX_ATTEMPTS))
}

# service_try_restart UNIT - returns 0 when the unit is active afterwards
service_try_restart() {
    local unit="$1" file
    file="$(_recovery_state_file)"
    printf '%s|%s\n' "$unit" "$(lsm_now_epoch)" >>"$file"
    lsm_trim_file "$file" 1000 0

    local -a cmd
    if ((EUID == 0)); then
        cmd=(systemctl restart -- "$unit")
    elif lsm_have sudo; then
        cmd=(sudo -n systemctl restart -- "$unit")
    else
        log_error "Auto-recovery for ${unit} needs root or sudo; skipped"
        return 1
    fi
    log_warning "Auto-recovery: restarting ${unit}"
    if ! "${cmd[@]}" >/dev/null 2>>"${LOG_DIR}/errors.log"; then
        log_error "Auto-recovery: restart of ${unit} failed (insufficient privileges or unit error)"
        return 1
    fi
    sleep 2
    [[ "$(service_properties "$unit" | cut -f2)" == active ]]
}

_svc_recommend() {
    local unit="$1" state="$2"
    {
        printf '%s (%s):\n' "$unit" "$state"
        printf '    systemctl status %s --no-pager\n' "$unit"
        printf '    journalctl -u %s -n 50 --no-pager\n' "$unit"
        if [[ "$state" == not-found ]]; then
            printf '    -> unit is not installed; install it or remove it from %s\n' "${SERVICES_CONFIG##*/}"
        else
            printf '    sudo systemctl restart %s\n' "$unit"
            [[ "$state" == inactive ]] && printf '    sudo systemctl enable --now %s   # if it should start at boot\n' "$unit"
        fi
    } >>"$SVC_RECOMMEND_FILE"
}

services_collect_and_evaluate() {
    lsm_mktemp SVC_DATA_FILE
    lsm_mktemp SVC_FAILED_UNITS_FILE
    lsm_mktemp SVC_RECOMMEND_FILE

    if [[ ! -r "$SERVICES_CONFIG" ]]; then
        lsm_record_result services config "missing" UNKNOWN "Services list ${SERVICES_CONFIG} not readable"
        log_error "Services configuration ${SERVICES_CONFIG} is missing or unreadable"
        return 0
    fi

    local names crit auto unit load active sub enabled restarts status msg
    while read -r names crit auto; do
        unit="$(service_resolve "$names")"
        IFS=$'\t' read -r load active sub enabled restarts _ < <(service_properties "$unit")
        if [[ "$load" == not-found ]]; then
            status=WARNING
            msg="Service ${unit} is not installed (listed as ${crit})"
            _svc_recommend "$unit" not-found
            active="not-found"
        else
            case "$active" in
                active) status=OK msg="Service ${unit} is active (${sub})" ;;
                activating | reloading | deactivating)
                    status=WARNING msg="Service ${unit} is ${active} (${sub})"
                    ;;
                failed)
                    status=$([[ "$crit" == critical ]] && echo CRITICAL || echo WARNING)
                    msg="Service ${unit} has FAILED (${sub})"
                    ;;
                *)
                    status=$([[ "$crit" == critical ]] && echo CRITICAL || echo WARNING)
                    msg="Service ${unit} is ${active} (${sub})"
                    ;;
            esac
            if [[ "$status" != OK ]]; then
                _svc_recommend "$unit" "$active"
                if [[ "$ENABLE_AUTO_RECOVERY" == true && "$auto" == yes && "$active" =~ ^(inactive|failed)$ ]]; then
                    if ! service_recovery_allowed "$unit"; then
                        log_warning "Auto-recovery budget exhausted for ${unit} (${AUTO_RECOVERY_MAX_ATTEMPTS} per ${AUTO_RECOVERY_WINDOW}s)"
                        msg="${msg}; auto-recovery budget exhausted"
                    elif service_try_restart "$unit"; then
                        local previous="$active"
                        IFS=$'\t' read -r load active sub enabled restarts _ < <(service_properties "$unit")
                        status=WARNING
                        msg="Service ${unit} was ${previous} and has been restarted automatically (now ${active})"
                        log_success "Auto-recovery: ${unit} is active again"
                    else
                        msg="${msg}; automatic restart failed"
                    fi
                fi
            fi
        fi
        alert_evaluate services "$unit" "$active" "$status" "$msg"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$unit" "$crit" "$active" "$sub" "$enabled" "$restarts" "$status" >>"$SVC_DATA_FILE"
    done < <(services_parse_config "$SERVICES_CONFIG")

    # Every failed unit on the host, not only the configured ones.
    systemctl list-units --state=failed --no-legend --plain --no-pager 2>/dev/null |
        awk 'NF { print $1 }' >"$SVC_FAILED_UNITS_FILE" || true
    local failed_count
    failed_count="$(wc -l <"$SVC_FAILED_UNITS_FILE")"
    if ((failed_count > 0)); then
        alert_evaluate services failed_units "$failed_count" WARNING \
            "${failed_count} failed systemd unit(s): $(paste -sd ' ' "$SVC_FAILED_UNITS_FILE")"
    else
        alert_evaluate services failed_units 0 OK "No failed systemd units"
    fi
}

services_table() {
    local unit crit active sub enabled restarts status label
    printf '  %-32s %-9s %-11s %-10s %-10s %8s  %s\n' "SERVICE" "CRITICAL" "STATE" "SUB" "ENABLED" "RESTARTS" "STATUS"
    while IFS=$'\t' read -r unit crit active sub enabled restarts status; do
        label="$status"
        [[ "${1:-}" == color ]] && label="$(lsm_badge "$status")"
        printf '  %-32s %-9s %-11s %-10s %-10s %8s  %s\n' "${unit:0:32}" "$crit" "$active" "${sub:0:10}" \
            "${enabled:0:10}" "$restarts" "$label"
    done <"$SVC_DATA_FILE"
    if [[ -s "$SVC_FAILED_UNITS_FILE" ]]; then
        printf '\n  Failed units on this host: %s\n' "$(paste -sd ' ' "$SVC_FAILED_UNITS_FILE")"
    fi
    if [[ -s "$SVC_RECOMMEND_FILE" ]]; then
        printf '\n  Recovery recommendations:\n'
        sed 's/^/    /' "$SVC_RECOMMEND_FILE"
    fi
}

services_display() {
    lsm_print_header "Service Monitor"
    lsm_print_section "Monitored services (${SERVICES_CONFIG##*/})"
    lsm_is_quiet || services_table color
    lsm_kv "Auto-recovery" "$ENABLE_AUTO_RECOVERY"
}

services_check() {
    log_set_component services
    if ! services_systemd_available; then
        lsm_record_result services systemd "unavailable" UNKNOWN "systemd is not running on this host (container or non-systemd init)"
        log_warning "systemd not available; service checks skipped"
        lsm_print_header "Service Monitor"
        lsm_print "  systemd is not available on this host; service checks skipped."
        return 0
    fi
    services_collect_and_evaluate
    [[ -n "$SVC_DATA_FILE" && -f "$SVC_DATA_FILE" ]] || return 0
    services_table | lsm_record_detail services "Service status"
    services_display
    log_info "Checked $(wc -l <"$SVC_DATA_FILE") services"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    lsm_module_main services services_check "$@"
fi
