#!/usr/bin/env bash
# =============================================================================
# scripts/alert_manager.sh - Centralized alert management
#
# Channels : terminal, log file, email (mail/sendmail), webhook (curl, JSON)
# Severity : INFO, WARNING, CRITICAL
# Features : deduplication with cooldown, escalation detection, recovery
#            notifications, hourly notification cap (anti-flooding), graceful
#            handling of notification failures.
#
# Secrets (webhook URL / token) are never hard-coded. Resolution order:
#   1. environment: LSM_WEBHOOK_URL, LSM_WEBHOOK_TOKEN
#   2. SECRETS_FILE (KEY=VALUE, mode 600): WEBHOOK_URL, WEBHOOK_AUTH_TOKEN
#   3. WEBHOOK_URL in config.conf (discouraged)
#
# Standalone usage:
#   alert_manager.sh --test [INFO|WARNING|CRITICAL]   send a test alert
#   alert_manager.sh --status                         list active alerts
#   alert_manager.sh --reset [--yes]                  clear alert state
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_ALERT_MANAGER_SH:-}" ]] && return 0
_LSM_ALERT_MANAGER_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"

_ALERT_SECRETS_LOADED=0
WEBHOOK_AUTH_TOKEN="${WEBHOOK_AUTH_TOKEN:-}"
# shellcheck disable=SC2034 # used through a nameref by lsm_parse_kv_file
declare -gA LSM_SECRET_TYPES=([WEBHOOK_URL]=url_opt [WEBHOOK_AUTH_TOKEN]=token)

_alert_state_file() { printf '%s/alerts.state' "$STATE_DIR"; }
_alert_notify_file() { printf '%s/notifications.log' "$STATE_DIR"; }
_alert_log_file() { printf '%s/alerts.log' "$LOG_DIR"; }

# alert_sanitize_key TEXT - keys are restricted to a safe character set
alert_sanitize_key() {
    local k="$1"
    k="${k//[^A-Za-z0-9_.:\/-]/_}"
    printf '%s' "${k:0:200}"
}

_alert_severity_rank() {
    case "$1" in
        CRITICAL) printf '3' ;;
        WARNING) printf '2' ;;
        *) printf '1' ;;
    esac
}

# alert_state_get KEY - prints "severity first_ts last_notified_ts count" or nothing
alert_state_get() {
    local key="$1" file
    file="$(_alert_state_file)"
    [[ -f "$file" ]] || return 0
    awk -F'|' -v k="$key" '$1 == k { print $2, $3, $4, $5; exit }' "$file"
}

# alert_state_put KEY SEVERITY FIRST LAST COUNT  (SEVERITY "-" deletes KEY)
alert_state_put() {
    local key="$1" sev="$2" first="${3:-0}" last="${4:-0}" count="${5:-0}"
    local file tmp lock_fd
    file="$(_alert_state_file)"
    exec {lock_fd}>>"${file}.lock"
    flock -w 10 "$lock_fd" || {
        exec {lock_fd}>&-
        log_warning "Could not lock alert state; deduplication state not updated"
        return 0
    }
    tmp="$(mktemp "${file}.XXXXXX")"
    if [[ -f "$file" ]]; then
        awk -F'|' -v k="$key" '$1 != k' "$file" >"$tmp"
    fi
    if [[ "$sev" != "-" ]]; then
        printf '%s|%s|%s|%s|%s\n' "$key" "$sev" "$first" "$last" "$count" >>"$tmp"
    fi
    chmod 640 "$tmp"
    mv -f -- "$tmp" "$file"
    flock -u "$lock_fd"
    exec {lock_fd}>&-
}

# alert_rate_limited - true when the hourly notification cap has been reached
alert_rate_limited() {
    local file now count
    file="$(_alert_notify_file)"
    now="$(lsm_now_epoch)"
    [[ -f "$file" ]] || return 1
    count="$(awk -v t="$((now - 3600))" '$1 >= t { n++ } END { print n + 0 }' "$file")"
    ((count >= ALERT_MAX_NOTIFICATIONS_PER_HOUR))
}

_alert_note_notification() {
    local file now tmp
    file="$(_alert_notify_file)"
    now="$(lsm_now_epoch)"
    printf '%s\n' "$now" >>"$file"
    # Keep only the last hour of entries.
    tmp="$(mktemp "${file}.XXXXXX")"
    awk -v t="$((now - 3600))" '$1 >= t' "$file" >"$tmp" && mv -f -- "$tmp" "$file"
}

# alert_load_secrets - load webhook credentials from env or protected file
alert_load_secrets() {
    ((_ALERT_SECRETS_LOADED == 1)) && return 0
    _ALERT_SECRETS_LOADED=1
    if [[ -n "${SECRETS_FILE:-}" && -f "$SECRETS_FILE" ]]; then
        if lsm_check_file_security "$SECRETS_FILE" secret &&
            lsm_parse_kv_file "$SECRETS_FILE" LSM_SECRET_TYPES true; then
            log_debug "Loaded notification secrets from ${SECRETS_FILE}"
        else
            log_error "Ignoring insecure or invalid secrets file ${SECRETS_FILE}"
            WEBHOOK_AUTH_TOKEN=""
        fi
    fi
    [[ -n "${LSM_WEBHOOK_URL:-}" ]] && WEBHOOK_URL="$LSM_WEBHOOK_URL"
    [[ -n "${LSM_WEBHOOK_TOKEN:-}" ]] && WEBHOOK_AUTH_TOKEN="$LSM_WEBHOOK_TOKEN"
    return 0
}

# alert_send_email SEVERITY COMPONENT MESSAGE
alert_send_email() {
    local severity="$1" component="$2" message="$3"
    local host subject body rcpt
    local -a recipients
    host="$(sysinfo_hostname)"
    subject="${ALERT_EMAIL_SUBJECT_PREFIX} ${severity} ${host}: ${component}"
    read -r -a recipients <<<"$ALERT_EMAIL_TO"
    for rcpt in "${recipients[@]}"; do
        is_email "$rcpt" || {
            log_error "Invalid email recipient '${rcpt}'; email not sent"
            return 1
        }
    done
    printf -v body 'Host:      %s\nTime:      %s\nSeverity:  %s\nComponent: %s\n\n%s\n\n-- \n%s %s\n' \
        "$host" "$(lsm_now_iso)" "$severity" "$component" "$message" "$LSM_SHORT_NAME" "$LSM_VERSION"

    local -a timeout_cmd=()
    lsm_have timeout && timeout_cmd=(timeout 30)
    if lsm_have mail; then
        local -a from_opt=()
        [[ -n "$ALERT_EMAIL_FROM" ]] && from_opt=(-r "$ALERT_EMAIL_FROM")
        if printf '%s' "$body" | "${timeout_cmd[@]}" mail -s "$subject" "${from_opt[@]}" -- "${recipients[@]}" 2>>"${LOG_DIR}/errors.log"; then
            return 0
        fi
        log_error "Email notification via 'mail' failed (is a local MTA configured?)"
        return 1
    elif lsm_have sendmail; then
        local to_list="${recipients[*]}"
        if {
            printf 'To: %s\n' "${to_list// /, }"
            [[ -n "$ALERT_EMAIL_FROM" ]] && printf 'From: %s\n' "$ALERT_EMAIL_FROM"
            printf 'Subject: %s\n\n%s' "$subject" "$body"
        } | "${timeout_cmd[@]}" sendmail -t -i 2>>"${LOG_DIR}/errors.log"; then
            return 0
        fi
        log_error "Email notification via sendmail failed"
        return 1
    fi
    log_error "Email alerts are enabled but neither 'mail' nor 'sendmail' is installed. Install with: $(lsm_install_hint mail)"
    return 1
}

# alert_build_payload SEVERITY COMPONENT MESSAGE - JSON body for webhooks
alert_build_payload() {
    local severity="$1" component="$2" message="$3" host ts
    host="$(sysinfo_hostname)"
    ts="$(lsm_now_iso)"
    printf '{"text":"%s","severity":"%s","host":"%s","component":"%s","message":"%s","timestamp":"%s","source":"%s"}\n' \
        "$(lsm_json_escape "[${severity}] ${host} ${component}: ${message}")" \
        "$(lsm_json_escape "$severity")" "$(lsm_json_escape "$host")" \
        "$(lsm_json_escape "$component")" "$(lsm_json_escape "$message")" \
        "$(lsm_json_escape "$ts")" "$LSM_SHORT_NAME"
}

# alert_send_webhook SEVERITY COMPONENT MESSAGE
alert_send_webhook() {
    local severity="$1" component="$2" message="$3" payload proto
    alert_load_secrets
    if [[ -z "${WEBHOOK_URL:-}" ]]; then
        log_error "Webhook alerts are enabled but no URL is set (LSM_WEBHOOK_URL or WEBHOOK_URL in ${SECRETS_FILE})"
        return 1
    fi
    if ! is_url "$WEBHOOK_URL"; then
        log_error "Webhook URL is invalid; notification not sent"
        return 1
    fi
    if [[ "$WEBHOOK_URL" != https://* && "$WEBHOOK_ALLOW_HTTP" != true ]]; then
        log_error "Webhook URL must use https:// (WEBHOOK_ALLOW_HTTP=false)"
        return 1
    fi
    if [[ -n "${WEBHOOK_AUTH_TOKEN:-}" ]] && ! is_token "$WEBHOOK_AUTH_TOKEN"; then
        log_error "Webhook auth token contains invalid characters; notification not sent"
        return 1
    fi
    lsm_have curl || {
        log_error "Webhook alerts need curl. Install with: $(lsm_install_hint curl)"
        return 1
    }
    proto="=https"
    [[ "$WEBHOOK_ALLOW_HTTP" == true ]] && proto="=http,https"

    lsm_mktemp payload .json
    alert_build_payload "$severity" "$component" "$message" >"$payload"

    # URL and token are passed on stdin (curl --config -) so they never appear
    # in the process list or shell history.
    if {
        printf 'url = "%s"\n' "$WEBHOOK_URL"
        printf 'header = "Content-Type: application/json"\n'
        [[ -n "${WEBHOOK_AUTH_TOKEN:-}" ]] && printf 'header = "Authorization: Bearer %s"\n' "$WEBHOOK_AUTH_TOKEN"
    } | curl --silent --show-error --fail --proto "$proto" --max-time "$WEBHOOK_TIMEOUT" \
        --retry 2 --retry-delay 2 --config - --data-binary "@${payload}" -o /dev/null 2>>"${LOG_DIR}/errors.log"; then
        return 0
    fi
    log_error "Webhook notification failed (see ${LOG_DIR}/errors.log); alert retained in alerts.log"
    return 1
}

# _alert_dispatch SEVERITY COMPONENT MESSAGE - log channel + external channels
_alert_dispatch() {
    local severity="$1" component="$2" message="$3" ts line
    ts="$(lsm_now_iso)"
    if [[ "$ENABLE_LOG_ALERTS" == true ]]; then
        printf -v line '%s|%s|%s|%s|%s' "$ts" "$severity" "$(sysinfo_hostname)" "$component" "${message//|//}"
        printf '%s\n' "$line" >>"$(_alert_log_file)" 2>/dev/null ||
            log_warning "Cannot write to $(_alert_log_file)"
    fi

    local min_rank
    min_rank="$(_alert_severity_rank "$ALERT_NOTIFY_MIN_SEVERITY")"
    (($(_alert_severity_rank "$severity") >= min_rank)) || return 0
    [[ "$ENABLE_EMAIL_ALERTS" == true || "$ENABLE_WEBHOOK_ALERTS" == true ]] || return 0

    if alert_rate_limited; then
        log_warning "Notification limit reached (${ALERT_MAX_NOTIFICATIONS_PER_HOUR}/hour); suppressing external notification: ${component}: ${message}"
        return 0
    fi
    _alert_note_notification
    if [[ "$ENABLE_EMAIL_ALERTS" == true ]]; then
        alert_send_email "$severity" "$component" "$message" || true
    fi
    if [[ "$ENABLE_WEBHOOK_ALERTS" == true ]]; then
        alert_send_webhook "$severity" "$component" "$message" || true
    fi
    return 0
}

# alert_raise SEVERITY COMPONENT KEY MESSAGE
alert_raise() {
    local severity="$1" component="$2" key message="$4"
    key="$(alert_sanitize_key "${component}:${3}")"
    is_severity "$severity" || {
        log_error "alert_raise: invalid severity '${severity}'"
        return 1
    }

    if [[ "$ENABLE_TERMINAL_ALERTS" == true ]] && ! lsm_is_quiet; then
        printf '%s>> ALERT %-8s%s %s: %s\n' "$(lsm_status_color "$severity")" "$severity" "$C_RESET" "$component" "$message" >&2
        # Already shown on the terminal: send the log copy to the file only.
        local LSM_CONSOLE_LEVEL=NONE
    fi
    case "$severity" in
        CRITICAL) log_error "ALERT ${component}: ${message}" ;;
        WARNING) log_warning "ALERT ${component}: ${message}" ;;
        *) log_info "ALERT ${component}: ${message}" ;;
    esac

    local now prev_sev prev_first prev_last prev_count notify=false
    now="$(lsm_now_epoch)"
    read -r prev_sev prev_first prev_last prev_count < <(alert_state_get "$key") || true
    if [[ -z "${prev_sev:-}" ]]; then
        notify=true
        prev_first="$now"
        prev_count=0
    elif [[ "$prev_sev" != "$severity" ]]; then
        notify=true # escalation or de-escalation
        log_info "Alert ${key} changed severity ${prev_sev} -> ${severity}"
    elif ((now - prev_last >= ALERT_COOLDOWN_SECONDS)); then
        notify=true # reminder after cooldown
    fi

    if [[ "$notify" == true ]]; then
        _alert_dispatch "$severity" "$component" "$message"
        alert_state_put "$key" "$severity" "$prev_first" "$now" "$((prev_count + 1))"
    else
        log_debug "Alert ${key} suppressed (duplicate within ${ALERT_COOLDOWN_SECONDS}s cooldown)"
        alert_state_put "$key" "$severity" "$prev_first" "$prev_last" "$((prev_count + 1))"
    fi
    return 0
}

# alert_resolve COMPONENT KEY MESSAGE - clear an active alert (recovery)
alert_resolve() {
    local component="$1" key message="${3:-condition returned to normal}"
    key="$(alert_sanitize_key "${component}:${2}")"
    local prev_sev
    read -r prev_sev _ < <(alert_state_get "$key") || true
    [[ -n "${prev_sev:-}" ]] || return 0
    alert_state_put "$key" "-"
    log_info "RESOLVED ${component}: ${message} (was ${prev_sev})"
    if [[ "$ALERT_NOTIFY_RECOVERY" == true ]]; then
        _alert_dispatch INFO "$component" "RESOLVED (was ${prev_sev}): ${message}"
        # Recovery notices go to external channels even below the INFO floor.
        if [[ "$ALERT_NOTIFY_MIN_SEVERITY" != INFO ]] &&
            [[ "$ENABLE_EMAIL_ALERTS" == true || "$ENABLE_WEBHOOK_ALERTS" == true ]] &&
            ! alert_rate_limited; then
            _alert_note_notification
            [[ "$ENABLE_EMAIL_ALERTS" == true ]] && { alert_send_email INFO "$component" "RESOLVED: ${message}" || true; }
            [[ "$ENABLE_WEBHOOK_ALERTS" == true ]] && { alert_send_webhook INFO "$component" "RESOLVED: ${message}" || true; }
        fi
    fi
    return 0
}

# alert_evaluate COMPONENT CHECK VALUE STATUS MESSAGE [ALERT_KEY]
# Record a result and raise/resolve the matching alert.
alert_evaluate() {
    local component="$1" check="$2" value="$3" status="$4" message="$5" key="${6:-$2}"
    lsm_record_result "$component" "$check" "$value" "$status" "$message"
    case "$status" in
        WARNING | CRITICAL) alert_raise "$status" "$component" "$key" "$message" ;;
        OK) alert_resolve "$component" "$key" "$message" ;;
    esac
    return 0
}

# alert_recent_events COUNT [MIN_SEVERITY] - newest alert log lines
alert_recent_events() {
    local count="$1" min="${2:-WARNING}" file
    file="$(_alert_log_file)"
    [[ -f "$file" ]] || return 0
    awk -F'|' -v m="$min" 'BEGIN { r["INFO"]=1; r["WARNING"]=2; r["CRITICAL"]=3 } r[$2] >= r[m]' "$file" |
        tail -n "$count"
}

alert_print_status() {
    local file
    file="$(_alert_state_file)"
    lsm_print_header "Active alerts"
    if [[ ! -s "$file" ]]; then
        printf '  No active alerts.\n'
        return 0
    fi
    printf '  %-10s %-45s %-20s %s\n' "SEVERITY" "KEY" "FIRST SEEN" "OCCURRENCES"
    local key sev first last count
    while IFS='|' read -r key sev first last count; do
        printf '  %s%-10s%s %-45s %-20s %s\n' "$(lsm_status_color "$sev")" "$sev" "$C_RESET" "$key" \
            "$(printf '%(%Y-%m-%d %H:%M)T' "$first")" "$count"
    done <"$file"
}

alert_main() {
    local action="" severity="WARNING" config="" yes=false
    while (($# > 0)); do
        case "$1" in
            --test)
                action="test"
                if [[ -n "${2:-}" && "$2" != -* ]]; then
                    severity="$2"
                    shift
                fi
                shift
                ;;
            --status) action=status && shift ;;
            --reset) action=reset && shift ;;
            --yes) yes=true && shift ;;
            -c | --config)
                config="${2:-}"
                shift 2 || true
                ;;
            -v | --verbose) LSM_CONSOLE_LEVEL=DEBUG && shift ;;
            --no-color) LSM_COLOR_OVERRIDE=never && shift ;;
            -h | --help)
                printf 'Usage: %s --test [INFO|WARNING|CRITICAL] | --status | --reset [--yes] [--config FILE] [--verbose] [--no-color]\n' "${0##*/}"
                exit 0
                ;;
            *)
                printf 'Error: unknown option %s\n' "$1" >&2
                exit "$EXIT_USAGE"
                ;;
        esac
    done
    [[ -n "$action" ]] || {
        printf 'Error: no action given (see --help)\n' >&2
        exit "$EXIT_USAGE"
    }
    lsm_init "$config"
    log_set_component alerts
    case "$action" in
        test)
            is_severity "$severity" || lsm_die "$EXIT_USAGE" "Invalid severity: ${severity}"
            [[ "$ENABLE_TERMINAL_ALERTS" == true ]] || log_warning "Terminal alerts are disabled"
            # A unique key per test bypasses deduplication.
            alert_raise "$severity" alerts "test_$(lsm_now_epoch)" "Test alert from ${LSM_SHORT_NAME} on $(sysinfo_hostname)"
            local k
            for k in EMAIL WEBHOOK; do
                local var="ENABLE_${k}_ALERTS"
                printf '  %-8s channel: %s\n' "${k,,}" "${!var}"
            done
            printf 'Test alert dispatched. Check %s and %s for delivery errors.\n' "$(_alert_log_file)" "${LOG_DIR}/errors.log"
            ;;
        status) alert_print_status ;;
        reset)
            if [[ "$yes" != true ]]; then
                [[ -t 0 ]] || lsm_die "$EXIT_USAGE" "--reset needs confirmation; re-run with --yes"
                local answer
                read -r -p "Clear all active alert state? [y/N] " answer
                [[ "${answer,,}" == y || "${answer,,}" == yes ]] || lsm_die 0 "Aborted"
            fi
            rm -f -- "$(_alert_state_file)" "$(_alert_notify_file)"
            log_success "Alert state cleared"
            printf 'Alert state cleared.\n'
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    alert_main "$@"
fi
