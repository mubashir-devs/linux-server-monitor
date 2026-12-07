#!/usr/bin/env bash
# Tests: install.sh / uninstall.sh round trips. Only sandbox paths are used:
# user-mode installs go to a temporary prefix and system layouts are staged
# with --destdir, so no account, unit or crontab on the host is changed.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

skip_if_root() { ((EUID != 0)); }

user_install() {
    PREFIX_DIR="${TEST_TMP}/opt/lsm"
    HOME="${TEST_TMP}/home" "${PROJECT_ROOT}/install.sh" --prefix "$PREFIX_DIR" --scheduler none \
        --no-symlink --yes "$@" </dev/null >"${TEST_TMP}/install.out" 2>&1
}

test_user_install_layout_and_validation() {
    skip_if_root || return 0
    user_install || _fail "install failed: $(tail -n 5 "${TEST_TMP}/install.out")"
    assert_file_exists "${PREFIX_DIR}/main.sh"
    assert_file_exists "${PREFIX_DIR}/scripts/backup.sh"
    assert_file_exists "${PREFIX_DIR}/lib/common.sh"
    assert_file_exists "${PREFIX_DIR}/docs/USAGE.md"
    assert_file_exists "${PREFIX_DIR}/.lsm-install-manifest"
    assert_file_mode "${PREFIX_DIR}/config/config.conf" 640
    assert_file_mode "${PREFIX_DIR}/backups" 700
    assert_contains "$(cat "${PREFIX_DIR}/config/config.conf")" "LOG_DIR=\"${PREFIX_DIR}/logs\""
    assert_contains "$(cat "${TEST_TMP}/install.out")" "Configuration valid"
    assert_exit 0 "${PREFIX_DIR}/main.sh" --validate-config
}

test_installed_copy_runs_checks() {
    skip_if_root || return 0
    user_install || _fail "install failed"
    local rc=0
    "${PREFIX_DIR}/main.sh" --disk --quiet >/dev/null 2>&1 || rc=$?
    ((rc <= 3)) || _fail "installed main.sh exited ${rc}"
    assert_file_exists "${PREFIX_DIR}/logs/lsm.log"
}

test_reinstall_preserves_configuration() {
    skip_if_root || return 0
    user_install || _fail "install failed"
    sed -i 's/^CPU_WARNING_THRESHOLD=.*/CPU_WARNING_THRESHOLD=55/' "${PREFIX_DIR}/config/config.conf"
    user_install || _fail "re-install failed"
    assert_contains "$(cat "${PREFIX_DIR}/config/config.conf")" "CPU_WARNING_THRESHOLD=55"
    assert_file_exists "${PREFIX_DIR}/config/config.conf.new"
}

test_dry_run_changes_nothing() {
    skip_if_root || return 0
    user_install --dry-run || _fail "dry run failed"
    assert_file_not_exists "${PREFIX_DIR}/main.sh"
    assert_contains "$(cat "${TEST_TMP}/install.out")" "[dry-run]"
}

test_invalid_installer_arguments() {
    assert_exit 64 "${PROJECT_ROOT}/install.sh" --bogus
    assert_exit 64 "${PROJECT_ROOT}/install.sh" --scheduler weekly
    assert_exit 64 "${PROJECT_ROOT}/install.sh" --prefix / --yes
    assert_exit 64 "${PROJECT_ROOT}/install.sh" --prefix 'relative/path' --yes
}

test_uninstall_keeps_data_by_default() {
    skip_if_root || return 0
    user_install || _fail "install failed"
    "${PREFIX_DIR}/main.sh" --disk --quiet >/dev/null 2>&1 || true
    touch "${PREFIX_DIR}/backups/backup_h_full_20200101_000000.tar.gz"
    "${PREFIX_DIR}/uninstall.sh" --prefix "$PREFIX_DIR" --yes </dev/null >"${TEST_TMP}/uninstall.out" 2>&1 ||
        _fail "uninstall failed: $(tail -n 5 "${TEST_TMP}/uninstall.out")"
    assert_file_not_exists "${PREFIX_DIR}/main.sh"
    assert_file_not_exists "${PREFIX_DIR}/lib"
    assert_file_not_exists "${PREFIX_DIR}/.lsm-install-manifest"
    assert_file_exists "${PREFIX_DIR}/config/config.conf" "config kept without --purge"
    assert_file_exists "${PREFIX_DIR}/logs/lsm.log" "logs kept without --purge"
    assert_file_exists "${PREFIX_DIR}/backups/backup_h_full_20200101_000000.tar.gz"
}

test_uninstall_purge_keeps_backups_unless_requested() {
    skip_if_root || return 0
    user_install || _fail "install failed"
    touch "${PREFIX_DIR}/backups/backup_h_full_20200101_000000.tar.gz"
    "${PREFIX_DIR}/uninstall.sh" --prefix "$PREFIX_DIR" --purge --yes </dev/null >/dev/null 2>&1 || _fail "purge failed"
    assert_file_not_exists "${PREFIX_DIR}/config/config.conf"
    assert_file_not_exists "${PREFIX_DIR}/logs"
    assert_file_exists "${PREFIX_DIR}/backups/backup_h_full_20200101_000000.tar.gz" "backups need --purge-backups"
}

test_uninstall_refuses_unknown_prefix() {
    mkdir -p "${TEST_TMP}/not-installed"
    touch "${TEST_TMP}/not-installed/keep.txt"
    local rc=0
    "${PROJECT_ROOT}/uninstall.sh" --prefix "${TEST_TMP}/not-installed" --yes </dev/null >/dev/null 2>&1 || rc=$?
    assert_ne "$rc" 0
    assert_file_exists "${TEST_TMP}/not-installed/keep.txt"
}

test_staged_system_install_renders_systemd_units() {
    local dest="${TEST_TMP}/stage"
    "${PROJECT_ROOT}/install.sh" --destdir "$dest" --prefix /opt/lsm-test --user svcmon \
        --scheduler systemd --yes --no-symlink </dev/null >"${TEST_TMP}/install.out" 2>&1 ||
        _fail "staged install failed: $(tail -n 5 "${TEST_TMP}/install.out")"
    local unit="${dest}/etc/systemd/system/linux-server-monitor.service"
    assert_file_exists "$unit"
    assert_contains "$(cat "$unit")" "ExecStart=/opt/lsm-test/main.sh --all --quiet"
    assert_contains "$(cat "$unit")" "User=svcmon"
    assert_contains "$(cat "${dest}/etc/systemd/system/linux-server-monitor.timer")" "OnUnitActiveSec=300s"
    assert_contains "$(cat "${dest}/etc/systemd/system/linux-server-monitor-backup.service")" "AmbientCapabilities=CAP_DAC_READ_SEARCH"
    assert_contains "$(cat "${dest}/opt/lsm-test/config/config.conf")" 'LOG_DIR="/var/log/linux-server-monitor"'
    if command -v systemd-analyze >/dev/null; then
        local out
        out="$(systemd-analyze verify --man=no "$unit" 2>&1 | grep -v -e 'not executable' -e 'No such file' -e 'Command /opt' || true)"
        assert_eq "$out" "" "systemd-analyze reported problems"
    fi
}

test_staged_system_install_renders_cron() {
    local dest="${TEST_TMP}/stage"
    "${PROJECT_ROOT}/install.sh" --destdir "$dest" --prefix /opt/lsm-test --user svcmon \
        --scheduler cron --yes --no-symlink </dev/null >/dev/null 2>&1 || _fail "staged install failed"
    local cron="${dest}/etc/cron.d/linux-server-monitor"
    assert_file_mode "$cron" 644
    assert_contains "$(cat "$cron")" "*/5 * * * *  svcmon /opt/lsm-test/main.sh --all --quiet"
    assert_contains "$(cat "$cron")" "svcmon /opt/lsm-test/main.sh --backup --quiet"
    assert_not_contains "$(cat "$cron")" "lsmonitor  /"
}

test_staged_uninstall_removes_units() {
    local dest="${TEST_TMP}/stage"
    "${PROJECT_ROOT}/install.sh" --destdir "$dest" --prefix /opt/lsm-test --scheduler systemd --yes --no-symlink \
        </dev/null >/dev/null 2>&1 || _fail "staged install failed"
    "${PROJECT_ROOT}/uninstall.sh" --destdir "$dest" --prefix /opt/lsm-test --yes </dev/null >"${TEST_TMP}/u.out" 2>&1 ||
        _fail "staged uninstall failed: $(tail -n 5 "${TEST_TMP}/u.out")"
    assert_file_not_exists "${dest}/etc/systemd/system/linux-server-monitor.timer"
    assert_file_not_exists "${dest}/opt/lsm-test/main.sh"
}

run_tests "test_install"
