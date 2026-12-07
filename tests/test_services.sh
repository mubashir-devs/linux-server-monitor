#!/usr/bin/env bash
# Tests: service monitoring with a mocked systemctl (no real units touched).
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

# mock_systemd "unit=active/sub ..." - systemctl/sudo replacements
mock_systemd() {
    export LSM_FORCE_SYSTEMD=1
    declare -gA MOCK_UNITS=()
    local spec
    for spec in "$@"; do
        MOCK_UNITS[${spec%%=*}]="${spec#*=}"
    done
    RESTART_LOG="${TEST_TMP}/restarts.log"
    # shellcheck disable=SC2329 # mock that shadows a command/function
    systemctl() {
        case "$1" in
            show)
                local unit="$2" state
                state="${MOCK_UNITS[$unit]:-}"
                if [[ -z "$state" ]]; then
                    printf 'LoadState=not-found\nActiveState=inactive\nSubState=dead\n'
                else
                    printf 'LoadState=loaded\nActiveState=%s\nSubState=%s\nUnitFileState=enabled\nNRestarts=0\n' "${state%%/*}" "${state#*/}"
                fi
                ;;
            list-units)
                local u
                for u in "${!MOCK_UNITS[@]}"; do
                    [[ "${MOCK_UNITS[$u]}" == failed/* ]] && printf '%s loaded failed failed Mock\n' "$u"
                done
                ;;
            restart)
                printf '%s\n' "${*: -1}" >>"$RESTART_LOG"
                MOCK_UNITS[${*: -1}]="active/running"
                ;;
        esac
        return 0
    }
    # shellcheck disable=SC2329 # mock that shadows a command/function
    sudo() {
        [[ "$1" == -n ]] && shift
        "$@"
    }
    # shellcheck disable=SC2329 # mock that shadows a command/function
    sleep() { :; }
}

services_file() {
    printf '%s\n' "$@" >"${TEST_TMP}/services.conf"
    SERVICES_CONFIG="${TEST_TMP}/services.conf"
}

test_active_service_ok() {
    load_lsm && load_module service_monitor
    mock_systemd "nginx.service=active/running"
    services_file "nginx critical no"
    services_check
    assert_eq "$(result_status services nginx.service)" OK
    assert_eq "$(result_status services failed_units)" OK
}

test_inactive_critical_service_is_critical() {
    load_lsm && load_module service_monitor
    mock_systemd "nginx.service=inactive/dead"
    services_file "nginx critical no"
    services_check
    assert_eq "$(result_status services nginx.service)" CRITICAL
    assert_contains "$(cat "${LSM_DETAIL_DIR}/services.txt")" "systemctl restart nginx.service"
}

test_failed_optional_service_is_warning() {
    load_lsm && load_module service_monitor
    mock_systemd "rsyslog.service=failed/failed"
    services_file "rsyslog optional no"
    services_check
    assert_eq "$(result_status services rsyslog.service)" WARNING
    assert_eq "$(result_status services failed_units)" WARNING "failed units are reported host-wide"
}

test_missing_service_reported() {
    load_lsm && load_module service_monitor
    mock_systemd
    services_file "doesnotexist critical no"
    services_check
    assert_eq "$(result_status services doesnotexist.service)" WARNING
}

test_distribution_alternatives_resolved() {
    load_lsm && load_module service_monitor
    mock_systemd "sshd.service=active/running"
    services_file "ssh|sshd critical no"
    services_check
    assert_eq "$(result_status services sshd.service)" OK
}

test_invalid_service_lines_ignored() {
    load_lsm && load_module service_monitor
    services_file 'bad;name critical no' 'good critical maybe' 'cron critical no'
    assert_eq "$(services_parse_config "$SERVICES_CONFIG" 2>/dev/null)" "cron critical no"
}

test_no_restart_when_auto_recovery_disabled() {
    load_lsm "ENABLE_AUTO_RECOVERY=false" && load_module service_monitor
    mock_systemd "nginx.service=failed/failed"
    services_file "nginx critical yes"
    services_check
    assert_file_not_exists "$RESTART_LOG"
    assert_eq "$(result_status services nginx.service)" CRITICAL
}

test_no_restart_without_per_service_opt_in() {
    load_lsm "ENABLE_AUTO_RECOVERY=true" && load_module service_monitor
    mock_systemd "nginx.service=failed/failed"
    services_file "nginx critical no"
    services_check
    assert_file_not_exists "$RESTART_LOG"
}

test_auto_recovery_restarts_and_respects_budget() {
    load_lsm $'ENABLE_AUTO_RECOVERY=true\nAUTO_RECOVERY_MAX_ATTEMPTS=1' && load_module service_monitor
    mock_systemd "nginx.service=failed/failed"
    services_file "nginx critical yes"
    services_check
    assert_eq "$(cat "$RESTART_LOG")" "nginx.service"
    assert_eq "$(result_status services nginx.service)" WARNING "restarted service reported as WARNING"
    MOCK_UNITS[nginx.service]="failed/failed"
    lsm_results_init
    services_check
    assert_eq "$(wc -l <"$RESTART_LOG")" 1 "budget of 1 attempt per window exhausted"
    assert_eq "$(result_status services nginx.service)" CRITICAL
}

test_without_systemd_reports_unknown() {
    load_lsm && load_module service_monitor
    unset LSM_FORCE_SYSTEMD
    # shellcheck disable=SC2329 # mock that shadows a command/function
    services_systemd_available() { return 1; }
    services_check >/dev/null
    assert_eq "$(result_status services systemd)" UNKNOWN
}

run_tests "test_services"
