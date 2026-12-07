#!/usr/bin/env bash
# Tests: backup creation, integrity verification, retention and safe restore.
# All sources, archives and restore targets live inside the test sandbox.
# shellcheck source=tests/lib/test_framework.sh
source "$(dirname "$(readlink -f "$0")")/lib/test_framework.sh"

# make_source - small source tree inside the sandbox
make_source() {
    SRC="${TEST_TMP}/src"
    mkdir -p "${SRC}/etc/app" "${SRC}/data/sub"
    printf 'key=value\n' >"${SRC}/etc/app/app.conf"
    printf 'hello\n' >"${SRC}/data/sub/file.txt"
    printf 'scratch\n' >"${SRC}/data/sub/ignore.tmp"
}

backup_config() {
    make_source
    load_lsm "$(printf 'BACKUP_SOURCE_DIRS="%s"\n%s' "$SRC" "${1:-}")" && load_module backup
}

tree_checksum() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }

archives() { find "$BACKUP_DESTINATION" -maxdepth 1 -name 'backup_*.tar.gz' | sort; }

test_backup_creation_and_permissions() {
    backup_config
    backup_create >/dev/null
    local a
    a="$(archives)"
    [[ -n "$a" ]] || _fail "no archive created"
    [[ "${a##*/}" =~ ^backup_[A-Za-z0-9.-]+_full_[0-9]{8}_[0-9]{6}\.tar\.gz$ ]] || _fail "bad name ${a##*/}"
    assert_file_exists "${a}.sha256"
    assert_file_mode "$a" 600
    assert_file_mode "$BACKUP_DESTINATION" 700
    assert_contains "$(tar -tzf "$a")" "data/sub/file.txt"
    assert_eq "$(result_status backup last_run)" OK
}

test_exclude_patterns_applied() {
    backup_config
    backup_create >/dev/null
    assert_not_contains "$(tar -tzf "$(archives)")" "ignore.tmp"
}

test_sources_are_never_modified() {
    backup_config
    local before after
    before="$(tree_checksum "$SRC")"
    backup_create >/dev/null
    after="$(tree_checksum "$SRC")"
    assert_eq "$after" "$before" "source tree changed during backup"
}

test_destination_inside_source_is_excluded() {
    make_source
    load_lsm "$(printf 'BACKUP_SOURCE_DIRS="%s"\nBACKUP_DESTINATION="%s/backups-in-src"' "$SRC" "$SRC")" && load_module backup
    backup_create >/dev/null
    backup_create >/dev/null
    local newest
    newest="$(archives | tail -n 1)"
    assert_not_contains "$(tar -tzf "$newest")" "backups-in-src/backup_"
}

test_integrity_verification_passes() {
    backup_config
    backup_create >/dev/null
    assert_true backup_verify "$(archives)"
    assert_contains "$BACKUP_VERIFY_MSG" "SHA-256 verified"
}

test_corrupted_archive_detected() {
    backup_config
    backup_create >/dev/null
    local a
    a="$(archives)"
    printf 'CORRUPTION' | dd of="$a" bs=1 seek=30 conv=notrunc 2>/dev/null
    assert_false backup_verify "$a"
}

test_truncated_archive_detected() {
    backup_config
    backup_create >/dev/null
    local a
    a="$(archives)"
    truncate -s 40 "$a"
    assert_false backup_verify "$a"
}

test_checksum_mismatch_detected() {
    backup_config
    backup_create >/dev/null
    local a
    a="$(archives)"
    printf '%064d  %s\n' 0 "${a##*/}" >"${a}.sha256"
    assert_false backup_verify "$a"
    assert_contains "$BACKUP_VERIFY_MSG" "checksum mismatch"
}

test_existing_archives_never_overwritten() {
    backup_config
    backup_create >/dev/null
    local first sum
    first="$(archives)"
    sum="$(sha256sum <"$first")"
    backup_create >/dev/null
    assert_eq "$(archives | wc -l)" 2 "second run must create a new file"
    assert_eq "$(sha256sum <"$first")" "$sum" "first archive changed"
}

test_missing_sources_fail_and_alert() {
    load_lsm "BACKUP_SOURCE_DIRS=\"${TEST_TMP}/nope\"" && load_module backup
    assert_false backup_create
    assert_eq "$(result_status backup last_run)" CRITICAL
    assert_contains "$(cat "${STATE_DIR}/backup/last.state")" "BACKUP_LAST_STATUS=FAILED"
    assert_eq "$(archives | wc -l)" 0
}

test_insufficient_space_fails() {
    backup_config "BACKUP_MIN_FREE_MB=999999999"
    assert_false backup_create
    assert_eq "$(result_status backup last_run)" CRITICAL
}

test_incremental_backup_chain() {
    backup_config "BACKUP_MODE=incremental"
    backup_create >/dev/null
    printf 'new\n' >"${SRC}/data/new-file.txt"
    sleep 1
    backup_create >/dev/null
    local incr
    incr="$(archives | grep _incr_ || true)"
    [[ -n "$incr" ]] || _fail "no incremental archive"
    assert_contains "$(tar -tzf "$incr")" "new-file.txt"
    assert_not_contains "$(tar -tzf "$incr")" "app.conf" "unchanged file in incremental"
}

test_retention_removes_only_expired_chains() {
    backup_config "BACKUP_RETENTION_DAYS=7"
    mkdir -p "$BACKUP_DESTINATION"
    local d="$BACKUP_DESTINATION" n
    # Old chain (expired), middle chain with a recent incremental (kept), newest chain (kept).
    for n in backup_h_full_20200101_000000 backup_h_incr_20200102_000000 \
        backup_h_full_20200201_000000 backup_h_incr_20200202_000000 backup_h_full_20200301_000000; do
        printf 'x' >"${d}/${n}.tar.gz"
        touch -d '30 days ago' "${d}/${n}.tar.gz"
    done
    touch "${d}/backup_h_incr_20200202_000000.tar.gz" # recent => keeps its whole chain
    printf 'keep' >"${d}/unrelated.tar.gz"
    touch -d '30 days ago' "${d}/unrelated.tar.gz"
    backup_apply_retention
    assert_file_not_exists "${d}/backup_h_full_20200101_000000.tar.gz"
    assert_file_not_exists "${d}/backup_h_incr_20200102_000000.tar.gz"
    assert_file_exists "${d}/backup_h_full_20200201_000000.tar.gz"
    assert_file_exists "${d}/backup_h_incr_20200202_000000.tar.gz"
    assert_file_exists "${d}/backup_h_full_20200301_000000.tar.gz" "newest chain always kept"
    assert_file_exists "${d}/unrelated.tar.gz" "files not created by us are never deleted"
}

test_restore_into_empty_directory() {
    backup_config
    backup_create >/dev/null
    local target="${TEST_TMP}/restore"
    (backup_restore "$(archives)" "$target" false true) >/dev/null 2>&1 || _fail "restore failed"
    local restored="${target}${SRC}"
    assert_eq "$(tree_checksum "$restored" | grep -v ignore.tmp)" "$(tree_checksum "$SRC" | grep -v ignore.tmp)"
}

test_restore_requires_confirmation() {
    backup_config
    backup_create >/dev/null
    local rc=0
    (backup_restore "$(archives)" "${TEST_TMP}/restore" false false) </dev/null >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" 64 "non-interactive restore without --yes must be refused"
    assert_file_not_exists "${TEST_TMP}/restore"
}

test_restore_refuses_system_and_nonempty_targets() {
    backup_config
    backup_create >/dev/null
    local rc=0
    (backup_restore "$(archives)" / false true) >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" 64 "restore to / must be refused"
    rc=0
    (backup_restore "$(archives)" /etc false true) >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" 64 "restore to /etc must be refused"
    mkdir -p "${TEST_TMP}/busy" && touch "${TEST_TMP}/busy/existing"
    rc=0
    (backup_restore "$(archives)" "${TEST_TMP}/busy" false true) >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" 64 "non-empty target without --overwrite must be refused"
}

test_restore_rejects_path_traversal_archive() {
    backup_config
    command -v python3 >/dev/null || return 0
    local evil="${TEST_TMP}/evil.tar.gz"
    python3 - "$evil" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as t:
    data = b"owned\n"
    info = tarfile.TarInfo("../../escape.txt"); info.size = len(data)
    t.addfile(info, io.BytesIO(data))
PY
    local rc=0
    (backup_restore "$evil" "${TEST_TMP}/restore" false true) >/dev/null 2>&1 || rc=$?
    assert_ne "$rc" 0 "archive with ../ members must be refused"
    assert_file_not_exists "${TEST_TMP}/escape.txt"
}

test_restore_refuses_corrupted_archive() {
    backup_config
    backup_create >/dev/null
    local a rc=0
    a="$(archives)"
    truncate -s 50 "$a"
    (backup_restore "$a" "${TEST_TMP}/restore" false true) >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" 74
}

test_backup_status_check() {
    backup_config "BACKUP_MAX_AGE_HOURS=1"
    backup_status_check
    assert_eq "$(result_status backup last_success)" WARNING "no backup yet"
    lsm_results_init
    backup_create >/dev/null
    lsm_results_init
    backup_status_check
    assert_eq "$(result_status backup last_success)" OK
}

test_cli_list_and_verify() {
    make_source
    make_test_config "BACKUP_SOURCE_DIRS=\"${SRC}\""
    "${PROJECT_ROOT}/main.sh" --config "$TEST_CONFIG" --backup --quiet >/dev/null 2>&1
    local a out
    a="$(find "${TEST_TMP}/backups" -name 'backup_*.tar.gz')"
    out="$("${PROJECT_ROOT}/main.sh" --config "$TEST_CONFIG" --list-backups --no-color 2>&1)"
    assert_contains "$out" "${a##*/}"
    assert_exit 0 "${PROJECT_ROOT}/main.sh" --config "$TEST_CONFIG" --verify-backup "$a"
}

run_tests "test_backup"
