#!/usr/bin/env bash
# Tests: dependency detection, distribution detection and install hints.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

# restricted_path CMD... - a PATH containing only the listed commands
restricted_path() {
    local dir="${TEST_TMP}/restricted-bin" cmd
    mkdir -p "$dir"
    for cmd in "$@"; do
        ln -sf "$(command -v "$cmd")" "${dir}/${cmd}"
    done
    printf '%s' "$dir"
}

test_missing_commands_detected() {
    source "${PROJECT_ROOT}/lib/common.sh"
    assert_eq "$(lsm_missing_from bash definitely-not-a-command-xyz)" "definitely-not-a-command-xyz"
}

test_debian_install_hint() {
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_OS_RELEASE="${FIXTURES}/os-release-ubuntu"
    assert_eq "$(lsm_distro_family)" debian
    assert_eq "$(lsm_install_hint flock crontab mail ps free)" "sudo apt-get install -y util-linux cron mailutils procps"
}

test_rhel_install_hint() {
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_OS_RELEASE="${FIXTURES}/os-release-rocky"
    assert_eq "$(lsm_distro_family)" rhel
    assert_eq "$(lsm_install_hint crontab mail ip)" "sudo dnf install -y cronie s-nail iproute"
}

test_supported_distributions() {
    source "${PROJECT_ROOT}/lib/common.sh"
    LSM_OS_RELEASE="${FIXTURES}/os-release-rocky"
    assert_true lsm_distro_supported
    LSM_OS_RELEASE="${FIXTURES}/os-release-ubuntu"
    assert_true lsm_distro_supported
    LSM_OS_RELEASE="${FIXTURES}/os-release-old-debian"
    assert_false lsm_distro_supported
}

test_main_exits_69_when_core_dependency_missing() {
    local path out rc=0
    # Everything main.sh needs except flock.
    path="$(restricted_path bash env dirname readlink awk sed grep find df ps tar gzip mktemp stat sort cat id tr)"
    out="$(PATH="$path" bash "${PROJECT_ROOT}/main.sh" --cpu 2>&1)" || rc=$?
    assert_eq "$rc" 69
    assert_contains "$out" "Missing required commands: flock"
    assert_contains "$out" "util-linux"
}

test_module_reports_unknown_when_feature_missing() {
    load_lsm && load_module service_monitor
    # Simulate a host without systemctl.
    # shellcheck disable=SC2329 # mock that shadows a command/function
    lsm_have() { [[ "$1" != systemctl ]] && command -v "$1" >/dev/null 2>&1; }
    services_check >/dev/null 2>&1
    assert_eq "$(result_status services systemd)" UNKNOWN
}

test_check_deps_cli() {
    local out rc=0
    out="$("${PROJECT_ROOT}/main.sh" --check-deps --no-color 2>&1)" || rc=$?
    assert_contains "$out" "core       awk"
    assert_contains "$out" "optional   jq"
    ((rc == 0 || rc == 69)) || _fail "unexpected exit ${rc}"
}

run_tests "test_dependencies"
