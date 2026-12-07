#!/usr/bin/env bash
# Tests: disk monitoring with mocked df output.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

# mock_df CAPACITY_FIXTURE [INODE_FIXTURE]
mock_df() {
    DF_CAP="${FIXTURES}/$1"
    DF_INO="${FIXTURES}/${2:-df_inodes.txt}"
    # shellcheck disable=SC2329 # mock that shadows the module function
    _disk_df() {
        case " $* " in
            *" -i "*) cat "$DF_INO" ;;
            *) cat "$DF_CAP" ;;
        esac
    }
}

test_normal_disk_usage_is_ok() {
    load_lsm && load_module disk_monitor
    mock_df df_normal.txt df_inodes.txt
    disk_collect && disk_evaluate
    assert_eq "$(result_status disk "usage:/")" OK
    assert_eq "$(result_status disk "inodes:/")" CRITICAL "fixture has 95% inodes on /"
}

test_virtual_filesystems_and_mounts_excluded() {
    load_lsm && load_module disk_monitor
    mock_df df_normal.txt
    disk_collect
    local data
    data="$(cut -f7 "$DISK_DATA_FILE")"
    assert_not_contains "$data" "/run" && assert_not_contains "$data" "/snap"
    assert_contains "$data" "/boot/efi"
}

test_mount_point_with_spaces_parsed() {
    load_lsm && load_module disk_monitor
    mock_df df_normal.txt
    disk_collect && disk_evaluate
    assert_eq "$(result_status disk "usage:/mnt/my data")" OK
}

test_inode_not_applicable_filesystem() {
    load_lsm && load_module disk_monitor
    mock_df df_normal.txt
    disk_collect && disk_evaluate
    assert_eq "$(result_status disk "inodes:/boot/efi")" "" "vfat has no inode result"
}

test_low_disk_space_is_critical() {
    load_lsm && load_module disk_monitor
    mock_df df_full.txt
    disk_collect && disk_evaluate
    assert_eq "$(result_status disk "usage:/")" CRITICAL
    assert_eq "$(result_status disk "usage:/var")" WARNING
    assert_contains "$(cat "${LOG_DIR}/alerts.log")" "Filesystem / ("
}

test_per_filesystem_threshold_override() {
    load_lsm 'DISK_THRESHOLD_OVERRIDES="/data=50:60 /var=90:95"' && load_module disk_monitor
    mock_df df_full.txt
    disk_collect && disk_evaluate
    assert_eq "$(result_status disk "usage:/data")" WARNING "55% with 50:60 override"
    assert_eq "$(result_status disk "usage:/var")" OK "84% with 90:95 override"
    assert_eq "$(result_status disk "usage:/")" CRITICAL "default thresholds still apply"
}

test_minimum_free_space_rule() {
    load_lsm "DISK_MIN_FREE_MB=20000" && load_module disk_monitor
    mock_df df_full.txt
    disk_collect && disk_evaluate
    assert_eq "$(result_status disk "usage:/var")" WARNING
    assert_eq "$(result_status disk "usage:/data")" OK "45 GB free is above 20000 MiB"
}

test_df_failure_reports_unknown() {
    load_lsm && load_module disk_monitor
    # shellcheck disable=SC2329 # mock
    _disk_df() { return 1; }
    disk_check 2>/dev/null
    assert_eq "$(result_status disk filesystems)" UNKNOWN
}

test_live_disk_check_on_host() {
    load_lsm && load_module disk_monitor
    disk_check
    [[ "$(result_status disk "usage:/")" =~ ^(OK|WARNING|CRITICAL)$ ]] || _fail "root filesystem not checked"
}

run_tests "test_disk"
