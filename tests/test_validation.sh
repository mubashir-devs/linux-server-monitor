#!/usr/bin/env bash
# Tests: input validators, safe configuration parsing and validation.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

test_validators_accept_valid_values() {
    source "${PROJECT_ROOT}/lib/common.sh"
    assert_true is_percent 0 && assert_true is_percent 100 && assert_true is_posint 5 &&
        assert_true is_decimal 1.5 && assert_true is_bool true &&
        assert_true is_safe_path /var/log/x.log && assert_true is_service_name sshd.service &&
        assert_true is_service_name getty@tty1.service && assert_true is_email ops@example.com &&
        assert_true is_url "https://hooks.example.com/services/T0/B1?x=1&y=2" &&
        assert_true is_interface_name eth0 && assert_true validate_disk_overrides "/var=85:95 /=70:80"
}

# Single-quoted $(...) strings below are deliberate injection payloads.
# shellcheck disable=SC2016
test_validators_reject_invalid_values() {
    source "${PROJECT_ROOT}/lib/common.sh"
    assert_false is_percent 101 && assert_false is_percent -1 && assert_false is_percent abc &&
        assert_false is_posint 0 && assert_false is_decimal 1.2.3 && assert_false is_bool maybe &&
        assert_false is_safe_path '/tmp/$(id)' && assert_false is_safe_path '/tmp/a;rm' &&
        assert_false is_safe_path '/tmp/a b' && assert_false is_service_name 'ssh;reboot' &&
        assert_false is_email 'a@b' && assert_false is_url 'https://x.com/"quote' &&
        assert_false is_url 'https://x.com/a\b' && assert_false is_url 'ftp://x.com' &&
        assert_false is_contained_path 'a/../../etc' && assert_false validate_disk_overrides "/var=95:85" &&
        assert_false validate_disk_overrides "var=80:90"
}

test_normalize_bool() {
    source "${PROJECT_ROOT}/lib/common.sh"
    assert_eq "$(normalize_bool yes)" true && assert_eq "$(normalize_bool OFF)" false &&
        assert_false normalize_bool perhaps
}

test_default_config_is_valid() {
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_true lsm_load_config "${PROJECT_ROOT}/config/config.conf"
}

test_valid_test_config_loads_and_resolves_paths() {
    load_lsm "CPU_WARNING_THRESHOLD=70" || _fail "config did not load"
    assert_eq "$CPU_WARNING_THRESHOLD" 70 && assert_eq "$LOG_DIR" "${TEST_TMP}/logs"
}

test_invalid_threshold_rejected() {
    make_test_config "CPU_WARNING_THRESHOLD=150"
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_false lsm_load_config "$TEST_CONFIG"
}

test_warning_must_be_below_critical() {
    make_test_config $'DISK_WARNING_THRESHOLD=95\nDISK_CRITICAL_THRESHOLD=90'
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_false lsm_load_config "$TEST_CONFIG"
}

test_command_substitution_is_rejected_and_never_executed() {
    local marker="${TEST_TMP}/pwned"
    make_test_config "LOG_LEVEL=\"\$(touch ${marker})\""
    # shellcheck disable=SC2016 # literal backticks are the payload under test
    printf 'REPORT_FORMATS="`touch %s`"\n' "$marker" >>"$TEST_CONFIG"
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_false lsm_load_config "$TEST_CONFIG"
    assert_file_not_exists "$marker"
}

test_semicolon_and_pipe_rejected() {
    make_test_config 'BACKUP_SOURCE_DIRS="/etc; rm -rf /tmp/x"'
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_false lsm_load_config "$TEST_CONFIG"
}

test_unknown_key_is_ignored_with_warning() {
    make_test_config "SOME_UNKNOWN_SETTING=1"
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=WARNING
    local out
    out="$(lsm_load_config "$TEST_CONFIG" 2>&1)" || _fail "unknown key should not be fatal"
    assert_contains "$out" "unknown key SOME_UNKNOWN_SETTING ignored"
}

test_unbalanced_quotes_rejected() {
    make_test_config 'LOG_LEVEL="INFO'
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_false lsm_load_config "$TEST_CONFIG"
}

test_world_writable_config_refused() {
    make_test_config
    chmod 666 "$TEST_CONFIG"
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_false lsm_load_config "$TEST_CONFIG"
}

test_relative_or_root_backup_source_rejected() {
    make_test_config 'BACKUP_SOURCE_DIRS="etc /home"'
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_false lsm_load_config "$TEST_CONFIG" || return 1
    make_test_config 'BACKUP_SOURCE_DIRS="/"'
    assert_false lsm_load_config "$TEST_CONFIG"
}

test_email_alerts_require_recipient() {
    make_test_config 'ENABLE_EMAIL_ALERTS=true'
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_false lsm_load_config "$TEST_CONFIG"
}

test_webhook_requires_https() {
    make_test_config 'WEBHOOK_URL="http://example.com/hook"'
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_CONSOLE_LEVEL=NONE
    assert_false lsm_load_config "$TEST_CONFIG"
}

test_boolean_normalisation_in_config() {
    load_lsm "ENABLE_AUTO_RECOVERY=yes" || _fail "config did not load"
    assert_eq "$ENABLE_AUTO_RECOVERY" true
}

test_cli_invalid_config_exit_code() {
    make_test_config "MEMORY_CRITICAL_THRESHOLD=abc"
    assert_exit 78 "${PROJECT_ROOT}/main.sh" --config "$TEST_CONFIG" --cpu
}

test_cli_missing_config_exit_code() {
    assert_exit 78 "${PROJECT_ROOT}/main.sh" --config "${TEST_TMP}/does-not-exist.conf" --cpu
}

test_cli_validate_config_ok() {
    make_test_config
    assert_exit 0 "${PROJECT_ROOT}/main.sh" --config "$TEST_CONFIG" --validate-config
}

run_tests "test_validation"
