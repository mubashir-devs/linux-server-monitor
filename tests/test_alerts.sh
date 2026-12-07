#!/usr/bin/env bash
# Tests: alert deduplication, escalation, recovery, rate limiting and
# notification channels. `mail` and `curl` are replaced by fake executables
# in the sandbox PATH, so nothing is ever sent over the network.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

# fake_bin NAME EXIT_CODE - executable that records argv and stdin
fake_bin() {
    mkdir -p "${TEST_TMP}/bin"
    cat >"${TEST_TMP}/bin/$1" <<EOF
#!/usr/bin/env bash
printf 'ARGS:%s\n' "\$*" >>"${TEST_TMP}/$1.calls"
for a in "\$@"; do case "\$a" in @*) cat "\${a#@}" >>"${TEST_TMP}/$1.payload" ;; esac; done
cat >>"${TEST_TMP}/$1.stdin"
exit ${2:-0}
EOF
    chmod +x "${TEST_TMP}/bin/$1"
    PATH="${TEST_TMP}/bin:${PATH}"
}

alert_lines() { grep -c "|$1|" "${LOG_DIR}/alerts.log" 2>/dev/null || true; }

test_duplicate_alerts_are_suppressed() {
    load_lsm && load_module alert_manager
    alert_raise WARNING disk usage:/ "disk 85%"
    alert_raise WARNING disk usage:/ "disk 86%"
    alert_raise WARNING disk usage:/ "disk 87%"
    assert_eq "$(alert_lines WARNING)" 1 "only the first occurrence is notified"
    assert_contains "$(cat "${STATE_DIR}/alerts.state")" "disk:usage:/|WARNING|"
    assert_contains "$(cat "${STATE_DIR}/alerts.state")" "|3"
}

test_cooldown_allows_reminders() {
    load_lsm "ALERT_COOLDOWN_SECONDS=0" && load_module alert_manager
    alert_raise WARNING disk usage:/ "disk 85%"
    alert_raise WARNING disk usage:/ "disk 85%"
    assert_eq "$(alert_lines WARNING)" 2
}

test_escalation_is_notified_again() {
    load_lsm && load_module alert_manager
    alert_raise WARNING memory usage "memory 85%"
    alert_raise CRITICAL memory usage "memory 95%"
    assert_eq "$(alert_lines WARNING)" 1 && assert_eq "$(alert_lines CRITICAL)" 1
}

test_recovery_clears_state_and_logs_resolution() {
    load_lsm && load_module alert_manager
    alert_evaluate cpu usage 95% CRITICAL "CPU 95%"
    alert_evaluate cpu usage 10% OK "CPU 10%"
    assert_contains "$(cat "${LOG_DIR}/alerts.log")" "RESOLVED (was CRITICAL)"
    assert_not_contains "$(cat "${STATE_DIR}/alerts.state" 2>/dev/null)" "cpu:usage"
    alert_evaluate cpu usage 95% CRITICAL "CPU 95% again"
    assert_eq "$(alert_lines CRITICAL)" 2 "a new incident after recovery is notified"
}

test_invalid_severity_rejected() {
    load_lsm && load_module alert_manager
    assert_false alert_raise PANIC cpu x "bad"
}

test_alert_keys_are_sanitised() {
    load_lsm && load_module alert_manager
    # shellcheck disable=SC2016 # literal payload
    assert_eq "$(alert_sanitize_key 'disk:usage:/mnt/my data|x;$(id)')" 'disk:usage:/mnt/my_data_x___id_'
}

test_email_channel_delivers() {
    load_lsm $'ENABLE_EMAIL_ALERTS=true\nALERT_EMAIL_TO="ops@example.com"' && load_module alert_manager
    fake_bin mail 0
    alert_raise CRITICAL disk usage:/ "disk 97%"
    assert_contains "$(cat "${TEST_TMP}/mail.calls")" "CRITICAL"
    assert_contains "$(cat "${TEST_TMP}/mail.calls")" "ops@example.com"
    assert_contains "$(cat "${TEST_TMP}/mail.stdin")" "disk 97%"
}

test_email_below_min_severity_not_sent() {
    load_lsm $'ENABLE_EMAIL_ALERTS=true\nALERT_EMAIL_TO="ops@example.com"\nALERT_NOTIFY_MIN_SEVERITY=CRITICAL' && load_module alert_manager
    fake_bin mail 0
    alert_raise WARNING disk usage:/ "disk 85%"
    assert_file_not_exists "${TEST_TMP}/mail.calls"
}

test_missing_mail_command_handled_gracefully() {
    load_lsm $'ENABLE_EMAIL_ALERTS=true\nALERT_EMAIL_TO="ops@example.com"' && load_module alert_manager
    # shellcheck disable=SC2329 # mock that shadows a command/function
    lsm_have() { [[ "$1" != mail && "$1" != sendmail ]] && command -v "$1" >/dev/null 2>&1; }
    assert_true alert_raise CRITICAL disk usage:/ "disk 97%"
    assert_contains "$(cat "${LOG_DIR}/errors.log")" "neither 'mail' nor 'sendmail' is installed"
    assert_eq "$(alert_lines CRITICAL)" 1 "the log channel still records the alert"
}

test_notification_rate_limit() {
    load_lsm $'ENABLE_EMAIL_ALERTS=true\nALERT_EMAIL_TO="ops@example.com"\nALERT_MAX_NOTIFICATIONS_PER_HOUR=2' && load_module alert_manager
    fake_bin mail 0
    alert_raise WARNING a k1 "one"
    alert_raise WARNING a k2 "two"
    alert_raise WARNING a k3 "three"
    assert_eq "$(grep -c ARGS "${TEST_TMP}/mail.calls")" 2 "third notification suppressed"
    assert_eq "$(alert_lines WARNING)" 3 "log channel is not rate limited"
}

test_webhook_secret_not_in_process_arguments() {
    load_lsm "ENABLE_WEBHOOK_ALERTS=true" && load_module alert_manager
    fake_bin curl 0
    LSM_WEBHOOK_URL="https://hooks.example.com/services/SECRET-TOKEN-123"
    alert_raise CRITICAL cpu usage 'CPU "quoted" 99%'
    assert_not_contains "$(cat "${TEST_TMP}/curl.calls")" "SECRET-TOKEN-123" "URL leaked into argv"
    assert_contains "$(cat "${TEST_TMP}/curl.stdin")" 'url = "https://hooks.example.com/services/SECRET-TOKEN-123"'
    if command -v jq >/dev/null; then
        assert_eq "$(jq -r .severity "${TEST_TMP}/curl.payload")" CRITICAL
        assert_eq "$(jq -r .message "${TEST_TMP}/curl.payload")" 'CPU "quoted" 99%'
    fi
}

test_webhook_failure_is_handled_gracefully() {
    load_lsm "ENABLE_WEBHOOK_ALERTS=true" && load_module alert_manager
    fake_bin curl 22
    # shellcheck disable=SC2034 # read by the sourced alert manager
    LSM_WEBHOOK_URL="https://hooks.example.com/x"
    assert_true alert_raise CRITICAL cpu usage "CPU 99%"
    assert_contains "$(cat "${LOG_DIR}/lsm.log")" "Webhook notification failed"
}

test_insecure_secrets_file_refused() {
    load_lsm "ENABLE_WEBHOOK_ALERTS=true" && load_module alert_manager
    fake_bin curl 0
    printf 'WEBHOOK_URL="https://hooks.example.com/from-file"\n' >"$SECRETS_FILE"
    chmod 644 "$SECRETS_FILE"
    alert_raise CRITICAL cpu usage "CPU 99%"
    assert_file_not_exists "${TEST_TMP}/curl.calls"
    assert_contains "$(cat "${LOG_DIR}/errors.log")" "must not be accessible by group/others"
}

test_secure_secrets_file_used() {
    load_lsm "ENABLE_WEBHOOK_ALERTS=true" && load_module alert_manager
    fake_bin curl 0
    printf 'WEBHOOK_URL="https://hooks.example.com/from-file"\nWEBHOOK_AUTH_TOKEN="tok_abcdefgh12345"\n' >"$SECRETS_FILE"
    chmod 600 "$SECRETS_FILE"
    alert_raise CRITICAL cpu usage "CPU 99%"
    assert_contains "$(cat "${TEST_TMP}/curl.stdin")" "from-file"
    assert_contains "$(cat "${TEST_TMP}/curl.stdin")" "Authorization: Bearer tok_abcdefgh12345"
    assert_not_contains "$(cat "${TEST_TMP}/curl.calls")" "tok_abcdefgh12345"
}

test_json_escaping() {
    load_lsm && load_module alert_manager
    assert_eq "$(lsm_json_escape $'a"b\\c\nd\te')" 'a\"b\\c\nd\te'
}

test_alert_manager_cli_test_and_status() {
    make_test_config
    local out
    out="$("${PROJECT_ROOT}/scripts/alert_manager.sh" --config "$TEST_CONFIG" --test WARNING 2>&1)" || _fail "--test failed"
    assert_contains "$out" "Test alert dispatched"
    assert_contains "$(cat "${TEST_TMP}/logs/alerts.log")" "|WARNING|"
    out="$("${PROJECT_ROOT}/scripts/alert_manager.sh" --config "$TEST_CONFIG" --status 2>&1)"
    assert_contains "$out" "alerts:test_"
}

run_tests "test_alerts"
