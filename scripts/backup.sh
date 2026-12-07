#!/usr/bin/env bash
# =============================================================================
# scripts/backup.sh - Automated backup, verification, retention and restore
#
# Archives : BACKUP_DESTINATION/backup_<host>_<full|incr>_<YYYYmmdd_HHMMSS>.tar.gz
#            + <archive>.sha256 checksum file (mode 600, directory mode 700)
# Modes    : full, or incremental (GNU tar --listed-incremental snapshots with
#            a new full backup every BACKUP_FULL_INTERVAL_DAYS)
# Safety   : sources are only read, never modified or deleted
#            archives are written to a hidden .partial file, verified, then
#            published with an atomic hard link: existing files are never
#            overwritten
#            retention deletes whole backup chains only (a full backup is
#            never removed while incrementals that depend on it are kept)
#            restore verifies checksums and member paths, refuses system
#            directories / non-empty targets, and needs explicit confirmation
#
# Usage:
#   backup.sh [--run]                          create a backup (default)
#   backup.sh --list                           list archives
#   backup.sh --verify FILE | --verify-all     integrity verification
#   backup.sh --restore FILE --target DIR [--overwrite] [--yes]
#   backup.sh --cleanup                        apply retention policy now
#   common: [--config FILE] [--verbose] [--quiet] [--no-color]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_BACKUP_SH:-}" ]] && return 0
_LSM_BACKUP_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/alert_manager.sh
source "${LSM_ROOT}/scripts/alert_manager.sh"

readonly BACKUP_NAME_RE='^backup_[A-Za-z0-9.-]+_(full|incr)_[0-9]{8}_[0-9]{6}(_[0-9]+)?\.tar\.gz$'
# Restore targets that are always refused (restore to a staging directory instead).
readonly BACKUP_FORBIDDEN_TARGETS=(/ /bin /boot /dev /etc /home /lib /lib32 /lib64 /opt /proc /root /run /sbin /srv /sys /tmp /usr /var)

BACKUP_VERIFY_MSG=""
# shellcheck disable=SC2034 # used through a nameref by lsm_parse_kv_file
declare -gA BACKUP_STATE_TYPES=(
    [BACKUP_LAST_EPOCH]=uint [BACKUP_LAST_STATUS]="enum:SUCCESS|WARNING|FAILED"
    [BACKUP_LAST_FILE]=path [BACKUP_LAST_TYPE]="enum:full|incr|-"
    [BACKUP_LAST_SIZE]=uint [BACKUP_LAST_SUCCESS_EPOCH]=uint [BACKUP_LAST_MESSAGE]=label
)

_backup_state_dir() { printf '%s/backup' "$STATE_DIR"; }
_backup_state_file() { printf '%s/backup/last.state' "$STATE_DIR"; }
_backup_history_file() { printf '%s/backup/history.csv' "$STATE_DIR"; }

_backup_host() {
    local h
    h="$(sysinfo_hostname)"
    h="${h%%.*}"
    h="${h//[^A-Za-z0-9-]/-}"
    printf '%s' "${h:-host}"
}

# backup_prepare_destination - create (mode 700) and check free space
backup_prepare_destination() {
    if ! mkdir -p -- "$BACKUP_DESTINATION" 2>/dev/null; then
        log_error "Cannot create backup destination ${BACKUP_DESTINATION}"
        return 1
    fi
    chmod 700 "$BACKUP_DESTINATION" 2>/dev/null || true
    mkdir -p -- "$(_backup_state_dir)"
    chmod 700 "$(_backup_state_dir)" 2>/dev/null || true
    if [[ ! -w "$BACKUP_DESTINATION" ]]; then
        log_error "Backup destination ${BACKUP_DESTINATION} is not writable by $(id -un)"
        return 1
    fi
    local free_mb
    free_mb="$(df -P -B1M -- "$BACKUP_DESTINATION" 2>/dev/null | awk 'NR == 2 { print $4 }')"
    if [[ "$free_mb" =~ ^[0-9]+$ ]] && ((free_mb < BACKUP_MIN_FREE_MB)); then
        log_error "Only ${free_mb} MiB free at ${BACKUP_DESTINATION} (BACKUP_MIN_FREE_MB=${BACKUP_MIN_FREE_MB})"
        return 1
    fi
    return 0
}

# backup_sources - existing source directories, relative to / (one per line)
backup_sources() {
    local dir
    local -a dirs
    read -r -a dirs <<<"$BACKUP_SOURCE_DIRS"
    for dir in "${dirs[@]}"; do
        dir="${dir%/}"
        if [[ ! -d "$dir" ]]; then
            log_warning "Backup source ${dir} does not exist; skipped"
            continue
        fi
        [[ -r "$dir" ]] || log_warning "Backup source ${dir} is not fully readable by $(id -un); unreadable files will be skipped"
        printf '%s\n' "${dir#/}"
    done
}

# _backup_sources_signature - detects source list changes (forces a full)
_backup_sources_signature() { printf '%s' "$BACKUP_SOURCE_DIRS" | sha256sum | cut -c1-16; }

# backup_determine_type - prints full or incr
backup_determine_type() {
    [[ "$BACKUP_MODE" == incremental ]] || {
        printf 'full'
        return 0
    }
    local dir snar meta sig full_epoch now
    dir="$(_backup_state_dir)"
    snar="${dir}/snapshot.snar"
    meta="${dir}/snapshot.meta"
    [[ -s "$snar" && -f "$meta" ]] || {
        printf 'full'
        return 0
    }
    read -r sig full_epoch <"$meta" || true
    now="$(lsm_now_epoch)"
    if [[ "$sig" != "$(_backup_sources_signature)" ]] || [[ ! "${full_epoch:-}" =~ ^[0-9]+$ ]] ||
        ((now - full_epoch >= BACKUP_FULL_INTERVAL_DAYS * 86400)); then
        printf 'full'
        return 0
    fi
    # The chain's full archive must still exist.
    if ! compgen -G "${BACKUP_DESTINATION}/backup_*_full_*.tar.gz" >/dev/null; then
        printf 'full'
        return 0
    fi
    printf 'incr'
}

# backup_verify FILE - gzip, tar and checksum verification; message in BACKUP_VERIFY_MSG
backup_verify() {
    local file="$1" expected actual
    BACKUP_VERIFY_MSG=""
    if [[ ! -f "$file" || ! -r "$file" ]]; then
        BACKUP_VERIFY_MSG="archive not found or unreadable: ${file}"
        return 1
    fi
    if ! gzip -t -- "$file" 2>/dev/null; then
        BACKUP_VERIFY_MSG="gzip integrity test failed (corrupted or truncated archive)"
        return 1
    fi
    if ! tar -tzf "$file" >/dev/null 2>&1; then
        BACKUP_VERIFY_MSG="tar listing failed (corrupted archive structure)"
        return 1
    fi
    if [[ -f "${file}.sha256" ]]; then
        expected="$(awk 'NR == 1 { print $1 }' "${file}.sha256")"
        actual="$(sha256sum -- "$file" | awk '{ print $1 }')"
        if [[ "$expected" != "$actual" ]]; then
            BACKUP_VERIFY_MSG="SHA-256 checksum mismatch (archive modified or corrupted)"
            return 1
        fi
        BACKUP_VERIFY_MSG="OK (gzip, tar structure and SHA-256 verified)"
    else
        BACKUP_VERIFY_MSG="OK (gzip and tar structure verified; no checksum file)"
    fi
    return 0
}

# _backup_write_state STATUS FILE TYPE SIZE MESSAGE
_backup_write_state() {
    local status="$1" file="$2" type="$3" size="$4" msg="$5" state tmp now last_success=0
    state="$(_backup_state_file)"
    now="$(lsm_now_epoch)"
    if [[ -f "$state" ]]; then
        last_success="$(awk -F= '$1 == "BACKUP_LAST_SUCCESS_EPOCH" { gsub(/"/, "", $2); print $2 }' "$state")"
        [[ "$last_success" =~ ^[0-9]+$ ]] || last_success=0
    fi
    [[ "$status" != FAILED ]] && last_success="$now"
    msg="${msg//[^A-Za-z0-9 ._:-]/ }"
    tmp="$(mktemp "${state}.XXXXXX")"
    {
        printf 'BACKUP_LAST_EPOCH=%s\n' "$now"
        printf 'BACKUP_LAST_STATUS=%s\n' "$status"
        printf 'BACKUP_LAST_FILE="%s"\n' "${file:--}"
        printf 'BACKUP_LAST_TYPE=%s\n' "${type:--}"
        printf 'BACKUP_LAST_SIZE=%s\n' "${size:-0}"
        printf 'BACKUP_LAST_SUCCESS_EPOCH=%s\n' "$last_success"
        printf 'BACKUP_LAST_MESSAGE="%s"\n' "${msg:0:64}"
    } >"$tmp"
    chmod 600 "$tmp"
    mv -f -- "$tmp" "$state"

    local hist
    hist="$(_backup_history_file)"
    [[ -f "$hist" ]] || printf 'epoch,timestamp,status,type,file,size_bytes,message\n' >"$hist"
    printf '%s,%s,%s,%s,%s,%s,"%s"\n' "$now" "$(lsm_now_iso)" "$status" "${type:--}" "${file##*/}" "${size:-0}" "$msg" >>"$hist"
    lsm_trim_file "$hist" "$HISTORY_MAX_ENTRIES" 1
}

# _backup_fail MESSAGE [PARTIAL_FILE]
_backup_fail() {
    local msg="$1" partial="${2:-}"
    [[ -n "$partial" && -f "$partial" ]] && rm -f -- "$partial"
    log_error "Backup failed: ${msg}"
    _backup_write_state FAILED "" "" 0 "$msg"
    alert_evaluate backup last_run "FAILED" CRITICAL "Backup failed: ${msg}" backup_run
    return 1
}

# backup_create - perform one backup run
backup_create() {
    local -a sources
    mapfile -t sources < <(backup_sources)
    ((${#sources[@]} > 0)) || {
        _backup_fail "none of BACKUP_SOURCE_DIRS (${BACKUP_SOURCE_DIRS}) exists"
        return 1
    }
    backup_prepare_destination || {
        _backup_fail "backup destination unavailable or out of space"
        return 1
    }

    local type host ts name final partial n=1
    type="$(backup_determine_type)"
    host="$(_backup_host)"
    ts="$(printf '%(%Y%m%d_%H%M%S)T' -1)"
    name="backup_${host}_${type}_${ts}.tar.gz"
    while [[ -e "${BACKUP_DESTINATION}/${name}" ]]; do
        name="backup_${host}_${type}_${ts}_${n}.tar.gz"
        n=$((n + 1))
    done
    final="${BACKUP_DESTINATION}/${name}"
    partial="${BACKUP_DESTINATION}/.${name}.partial"

    local -a tar_args=(--create --file=- --directory=/ --ignore-failed-read
        --warning=no-file-changed --warning=no-file-removed --warning=no-file-shrank)
    [[ "$BACKUP_ONE_FILE_SYSTEM" == true ]] && tar_args+=(--one-file-system)
    local pattern
    local -a patterns
    read -r -a patterns <<<"$BACKUP_EXCLUDE_PATTERNS"
    for pattern in "${patterns[@]}"; do
        tar_args+=("--exclude=${pattern}")
    done
    # Never archive the backup destination or our own state into itself.
    local dest_abs state_abs
    dest_abs="$(readlink -f -- "$BACKUP_DESTINATION")"
    state_abs="$(readlink -f -- "$STATE_DIR")"
    tar_args+=("--exclude=${dest_abs#/}" "--exclude=${state_abs#/}")

    local snar_tmp="" snar
    snar="$(_backup_state_dir)/snapshot.snar"
    if [[ "$BACKUP_MODE" == incremental ]]; then
        lsm_mktemp snar_tmp .snar
        if [[ "$type" == incr ]]; then
            cp -- "$snar" "$snar_tmp"
        else
            rm -f -- "$snar_tmp" # no snapshot file => level-0 (full) dump
        fi
        tar_args+=("--listed-incremental=${snar_tmp}")
    fi

    local tar_err start rc_tar rc_gzip
    lsm_mktemp tar_err
    start="$(lsm_now_epoch)"
    log_info "Starting ${type} backup of $(printf '/%s ' "${sources[@]}")to ${final}"
    (
        umask 077
        trap - ERR
        set +e
        tar "${tar_args[@]}" -- "${sources[@]}" 2>"$tar_err" | gzip "-${BACKUP_COMPRESSION_LEVEL}" >"$partial"
        printf '%s %s\n' "${PIPESTATUS[0]}" "${PIPESTATUS[1]}" >"${tar_err}.rc"
    )
    read -r rc_tar rc_gzip <"${tar_err}.rc"
    rm -f -- "${tar_err}.rc"

    local warnings
    warnings="$(grep -c . "$tar_err" || true)"
    if ((warnings > 0)); then
        log_warning "tar reported ${warnings} warning(s) (e.g. unreadable files):"
        head -n 5 "$tar_err" | while IFS= read -r line; do log_warning "  ${line}"; done
    fi
    if ((rc_tar > 1)); then
        _backup_fail "tar exited with status ${rc_tar}: $(head -n 1 "$tar_err")" "$partial"
        return 1
    fi
    if ((rc_gzip != 0)); then
        _backup_fail "gzip exited with status ${rc_gzip}" "$partial"
        return 1
    fi
    if ! backup_verify "$partial"; then
        _backup_fail "verification of new archive failed: ${BACKUP_VERIFY_MSG}" "$partial"
        return 1
    fi

    # Atomic, no-clobber publication: ln fails if the target already exists.
    if ! ln -- "$partial" "$final" 2>/dev/null; then
        _backup_fail "refusing to overwrite existing archive ${final}" "$partial"
        return 1
    fi
    rm -f -- "$partial"
    chmod 600 "$final"
    (cd -- "$BACKUP_DESTINATION" && sha256sum -- "$name" >"${name}.sha256" && chmod 600 "${name}.sha256")

    if [[ "$BACKUP_MODE" == incremental ]]; then
        mv -f -- "$snar_tmp" "$snar"
        chmod 600 "$snar"
        if [[ "$type" == full ]]; then
            printf '%s %s\n' "$(_backup_sources_signature)" "$(lsm_now_epoch)" >"$(_backup_state_dir)/snapshot.meta"
        fi
    fi

    local size entries duration status=SUCCESS result_status=OK msg
    size="$(stat -c %s -- "$final")"
    entries="$(tar -tzf "$final" | wc -l)"
    duration=$(($(lsm_now_epoch) - start))
    msg="${type} backup ${name}: ${entries} entries, $(lsm_human_bytes "$size") in ${duration}s"
    if ((warnings > 0 || rc_tar == 1)); then
        status=WARNING
        result_status=WARNING
        msg="${msg}; ${warnings} file(s) skipped or changed during backup"
    fi
    _backup_write_state "$status" "$final" "$type" "$size" "$msg"
    alert_evaluate backup last_run "$status" "$result_status" "$msg" backup_run
    lsm_record_result backup archive "${name}" INFO "SHA-256 written to ${name}.sha256"
    log_success "Backup completed: ${msg}"

    lsm_print_header "Backup"
    lsm_kv "Archive" "$final"
    lsm_kv "Type" "$type"
    lsm_kv "Entries / size" "${entries} / $(lsm_human_bytes "$size")"
    lsm_kv "Duration" "${duration}s"
    lsm_kv "Integrity" "verified (gzip + tar + SHA-256)" "$result_status"
    ((warnings > 0)) && lsm_kv "Skipped files" "${warnings} (see ${LOG_DIR}/lsm.log)"

    backup_apply_retention
    return 0
}

# backup_list_archives - archive names sorted oldest -> newest (timestamp order)
backup_list_archives() {
    [[ -d "$BACKUP_DESTINATION" ]] || return 0
    local f name
    for f in "$BACKUP_DESTINATION"/backup_*.tar.gz; do
        [[ -f "$f" ]] || continue
        name="${f##*/}"
        [[ "$name" =~ $BACKUP_NAME_RE ]] || continue
        # sort key: timestamp portion
        printf '%s\t%s\n' "$(sed -E 's/^backup_[A-Za-z0-9.-]+_(full|incr)_([0-9]{8}_[0-9]{6})(_[0-9]+)?\.tar\.gz$/\2\3/' <<<"$name")" "$name"
    done | sort -t $'\t' -k1,1 | cut -f2
}

# backup_apply_retention - delete expired chains (full + its incrementals)
backup_apply_retention() {
    local -a archives chain=()
    mapfile -t archives < <(backup_list_archives)
    ((${#archives[@]} > 0)) || return 0
    local cutoff name mtime chain_expired=true deleted=0
    cutoff=$(($(lsm_now_epoch) - BACKUP_RETENTION_DAYS * 86400))

    # Build chains: each full archive starts a new chain.
    local -a chains=()
    local current=""
    for name in "${archives[@]}"; do
        if [[ "$name" == *_full_* && -n "$current" ]]; then
            chains+=("$current")
            current=""
        fi
        current="${current:+$current }$name"
    done
    [[ -n "$current" ]] && chains+=("$current")

    local i
    # The newest chain is always kept, whatever its age.
    for ((i = 0; i < ${#chains[@]} - 1; i++)); do
        read -r -a chain <<<"${chains[$i]}"
        chain_expired=true
        for name in "${chain[@]}"; do
            mtime="$(stat -c %Y -- "${BACKUP_DESTINATION}/${name}")"
            ((mtime < cutoff)) || chain_expired=false
        done
        [[ "$chain_expired" == true ]] || continue
        for name in "${chain[@]}"; do
            [[ "$name" =~ $BACKUP_NAME_RE ]] || continue
            rm -f -- "${BACKUP_DESTINATION:?}/${name}" "${BACKUP_DESTINATION:?}/${name}.sha256"
            log_info "Retention: removed ${name} (older than ${BACKUP_RETENTION_DAYS} days)"
            deleted=$((deleted + 1))
        done
    done
    # Stale partial files from interrupted runs (older than one day).
    find "$BACKUP_DESTINATION" -maxdepth 1 -type f -name '.backup_*.tar.gz.partial' -mmin +1440 -delete 2>/dev/null || true
    ((deleted > 0)) && log_info "Retention removed ${deleted} archive(s)"
    return 0
}

backup_print_list() {
    local -a archives
    mapfile -t archives < <(backup_list_archives)
    lsm_print_header "Backups in ${BACKUP_DESTINATION}"
    if ((${#archives[@]} == 0)); then
        printf '  No backups found.\n'
        return 0
    fi
    local name f type
    printf '  %-58s %-5s %10s  %-19s %s\n' "ARCHIVE" "TYPE" "SIZE" "CREATED" "CHECKSUM"
    for name in "${archives[@]}"; do
        f="${BACKUP_DESTINATION}/${name}"
        type="full"
        [[ "$name" == *_incr_* ]] && type="incr"
        printf '  %-58s %-5s %10s  %-19s %s\n' "$name" "$type" "$(lsm_human_bytes "$(stat -c %s -- "$f")")" \
            "$(date -d "@$(stat -c %Y -- "$f")" '+%Y-%m-%d %H:%M:%S')" "$([[ -f "${f}.sha256" ]] && echo sha256 || echo none)"
    done
}

backup_verify_cli() {
    local file="$1" rc=0
    if backup_verify "$file"; then
        lsm_record_result backup "verify:${file##*/}" OK OK "$BACKUP_VERIFY_MSG"
        printf '%s  %s: %s\n' "$(lsm_badge OK)" "${file##*/}" "$BACKUP_VERIFY_MSG"
    else
        alert_evaluate backup "verify:${file##*/}" CORRUPT CRITICAL "Backup ${file##*/} failed verification: ${BACKUP_VERIFY_MSG}"
        printf '%s  %s: %s\n' "$(lsm_badge CRITICAL)" "${file##*/}" "$BACKUP_VERIFY_MSG"
        rc=1
    fi
    return "$rc"
}

backup_verify_all() {
    local -a archives
    local name failures=0
    mapfile -t archives < <(backup_list_archives)
    ((${#archives[@]} > 0)) || {
        printf 'No backups found in %s\n' "$BACKUP_DESTINATION"
        return 0
    }
    for name in "${archives[@]}"; do
        backup_verify_cli "${BACKUP_DESTINATION}/${name}" || failures=$((failures + 1))
    done
    printf '\n%d archive(s) checked, %d failed\n' "${#archives[@]}" "$failures"
    return 0
}

# backup_check_members FILE - refuse absolute paths and parent traversal
backup_check_members() {
    local file="$1" bad
    bad="$(tar -tzf "$file" 2>/dev/null | grep -E '^/|(^|/)\.\.(/|$)' | head -n 3 || true)"
    if [[ -n "$bad" ]]; then
        log_error "Archive contains unsafe member paths (absolute or '..'): ${bad//$'\n'/, }"
        return 1
    fi
    return 0
}

# backup_restore ARCHIVE TARGET OVERWRITE(true|false) ASSUME_YES(true|false)
backup_restore() {
    local archive="$1" target="$2" overwrite="${3:-false}" assume_yes="${4:-false}"
    is_safe_path "$archive" || lsm_die "$EXIT_USAGE" "Invalid archive path: ${archive}"
    is_safe_path "$target" || lsm_die "$EXIT_USAGE" "Invalid target path (letters, digits and ._/@+~:,=- only): ${target}"
    [[ -f "$archive" ]] || lsm_die "$EXIT_USAGE" "Archive not found: ${archive}"

    local target_abs forbidden
    target_abs="$(readlink -m -- "$target")"
    for forbidden in "${BACKUP_FORBIDDEN_TARGETS[@]}"; do
        if [[ "$target_abs" == "$forbidden" ]]; then
            lsm_die "$EXIT_USAGE" "Refusing to restore directly into ${target_abs}. Restore into a staging directory (e.g. /srv/restore) and copy files deliberately."
        fi
    done

    log_info "Verifying ${archive} before restore"
    backup_verify "$archive" || lsm_die "$EXIT_IO" "Archive failed verification, restore aborted: ${BACKUP_VERIFY_MSG}"
    backup_check_members "$archive" || lsm_die "$EXIT_IO" "Restore aborted: unsafe archive"

    if [[ -e "$target_abs" && ! -d "$target_abs" ]]; then
        lsm_die "$EXIT_USAGE" "Target exists and is not a directory: ${target_abs}"
    fi
    if [[ -d "$target_abs" ]] && [[ -n "$(find "$target_abs" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]] &&
        [[ "$overwrite" != true ]]; then
        lsm_die "$EXIT_USAGE" "Target ${target_abs} is not empty. Use an empty directory, or pass --overwrite to replace existing files."
    fi

    local entries
    entries="$(tar -tzf "$archive" | wc -l)"
    printf '\n%sRESTORE SUMMARY%s\n' "$C_BOLD" "$C_RESET"
    printf '  Archive   : %s\n  Integrity : %s\n  Entries   : %s\n  Target    : %s\n  Overwrite : %s\n\n' \
        "$archive" "$BACKUP_VERIFY_MSG" "$entries" "$target_abs" "$overwrite"

    if [[ "$assume_yes" != true ]]; then
        if [[ ! -t 0 ]]; then
            lsm_die "$EXIT_USAGE" "Restore requires interactive confirmation (or --yes for automation)."
        fi
        local answer
        read -r -p "Type RESTORE to proceed: " answer
        [[ "$answer" == RESTORE ]] || lsm_die "$EXIT_USAGE" "Restore cancelled by administrator."
    fi

    mkdir -p -- "$target_abs"
    local -a xargs_=(--extract --gzip --file="$archive" --directory="$target_abs")
    if [[ "$overwrite" == true ]]; then
        xargs_+=(--overwrite)
    else
        xargs_+=(--keep-old-files)
    fi
    ((EUID == 0)) || xargs_+=(--no-same-owner)
    local err
    lsm_mktemp err
    if tar "${xargs_[@]}" 2>"$err"; then
        log_success "Restored ${archive##*/} (${entries} entries) into ${target_abs}"
        lsm_record_result backup restore "${archive##*/}" OK "Restored into ${target_abs}"
        printf '%s  Restore completed into %s\n' "$(lsm_badge OK)" "$target_abs"
        [[ "$archive" == *_incr_* ]] && printf '  Note: this is an incremental archive. Restore the full backup first, then each incremental in order.\n'
        return 0
    fi
    log_error "Restore failed: $(head -n 3 "$err" | tr '\n' ' ')"
    lsm_record_result backup restore "${archive##*/}" CRITICAL "Restore failed"
    return 1
}

# backup_status_check - evaluate the last backup for health checks/reports
backup_status_check() {
    log_set_component backup
    local state now age_h
    state="$(_backup_state_file)"
    if [[ ! -f "$state" ]]; then
        alert_evaluate backup last_success "never" WARNING "No backup has been recorded yet (run: main.sh --backup)" backup_age
        return 0
    fi
    # shellcheck disable=SC2034 # all keys are reset before parsing the state file
    BACKUP_LAST_EPOCH=0 BACKUP_LAST_STATUS=FAILED BACKUP_LAST_FILE="-" BACKUP_LAST_TYPE="-"
    BACKUP_LAST_SIZE=0 BACKUP_LAST_SUCCESS_EPOCH=0 BACKUP_LAST_MESSAGE=""
    if ! lsm_parse_kv_file "$state" BACKUP_STATE_TYPES true; then
        lsm_record_result backup last_run "unreadable" UNKNOWN "Backup state file ${state} is invalid"
        return 0
    fi
    now="$(lsm_now_epoch)"
    if ((BACKUP_LAST_SUCCESS_EPOCH == 0)); then
        alert_evaluate backup last_success "never" CRITICAL "No successful backup recorded; last attempt failed: ${BACKUP_LAST_MESSAGE}" backup_age
    else
        age_h=$(((now - BACKUP_LAST_SUCCESS_EPOCH) / 3600))
        if ((age_h >= BACKUP_MAX_AGE_HOURS)); then
            alert_evaluate backup last_success "${age_h}h ago" WARNING \
                "Last successful backup is ${age_h} hours old (maximum ${BACKUP_MAX_AGE_HOURS}h)" backup_age
        else
            alert_evaluate backup last_success "${age_h}h ago" OK \
                "Last successful backup $(date -d "@${BACKUP_LAST_SUCCESS_EPOCH}" '+%Y-%m-%d %H:%M') (${age_h}h ago)" backup_age
        fi
    fi
    if [[ "$BACKUP_LAST_STATUS" == FAILED ]]; then
        lsm_record_result backup last_run FAILED CRITICAL "Most recent backup attempt failed: ${BACKUP_LAST_MESSAGE}"
    else
        lsm_record_result backup last_run "$BACKUP_LAST_STATUS" INFO \
            "Most recent backup: ${BACKUP_LAST_FILE##*/} ($(lsm_human_bytes "$BACKUP_LAST_SIZE"))"
    fi
    local count
    count="$(backup_list_archives | wc -l)"
    lsm_record_result backup archives "$count" INFO "Archives stored in ${BACKUP_DESTINATION}"
    {
        printf 'Destination : %s\n' "$BACKUP_DESTINATION"
        printf 'Mode        : %s (retention %s days)\n' "$BACKUP_MODE" "$BACKUP_RETENTION_DAYS"
        printf 'Last run    : %s %s\n' "$(date -d "@${BACKUP_LAST_EPOCH}" '+%Y-%m-%d %H:%M:%S')" "$BACKUP_LAST_STATUS"
        printf 'Last archive: %s\n' "$BACKUP_LAST_FILE"
        printf 'Archives    : %s\n' "$count"
    } | lsm_record_detail backup "Backup status"
}

# backup_run - module entry for main.sh --backup
backup_run() {
    log_set_component backup
    if ! lsm_acquire_lock backup; then
        lsm_record_result backup last_run "skipped" WARNING "Another backup is already running; this run was skipped"
        log_warning "Another backup is already running; skipped"
        return 0
    fi
    backup_create || return 0
}

backup_usage() {
    sed -n '2,/^# =====/p' "${BASH_SOURCE[0]}" | sed -n '/^# Usage:/,/^# =====/p' | sed 's/^# \{0,1\}//' | sed '$d'
}

backup_main() {
    local action=run file="" target="" overwrite=false yes=false config=""
    while (($# > 0)); do
        case "$1" in
            --run) action=run && shift ;;
            --list) action=list && shift ;;
            --verify)
                action=verify
                file="${2:-}"
                [[ -n "$file" ]] || {
                    printf 'Error: --verify needs a FILE\n' >&2
                    exit "$EXIT_USAGE"
                }
                shift 2
                ;;
            --verify-all) action=verify_all && shift ;;
            --restore)
                action=restore
                file="${2:-}"
                [[ -n "$file" ]] || {
                    printf 'Error: --restore needs a FILE\n' >&2
                    exit "$EXIT_USAGE"
                }
                shift 2
                ;;
            --target)
                target="${2:-}"
                [[ -n "$target" ]] || {
                    printf 'Error: --target needs a DIR\n' >&2
                    exit "$EXIT_USAGE"
                }
                shift 2
                ;;
            --overwrite) overwrite=true && shift ;;
            --yes) yes=true && shift ;;
            --cleanup) action=cleanup && shift ;;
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
                backup_usage
                exit 0
                ;;
            *)
                printf 'Error: unknown option %s (see --help)\n' "$1" >&2
                exit "$EXIT_USAGE"
                ;;
        esac
    done
    if [[ "$action" == restore && -z "$target" ]]; then
        printf 'Error: --restore requires --target DIR\n' >&2
        exit "$EXIT_USAGE"
    fi
    lsm_init "$config"
    log_set_component backup
    case "$action" in
        run) lsm_run_module backup backup_run ;;
        list) backup_print_list ;;
        verify) backup_verify_cli "$file" || exit "$EXIT_CRITICAL" ;;
        verify_all) backup_verify_all ;;
        cleanup)
            lsm_acquire_lock backup || lsm_die "$EXIT_LOCKED" "Another backup is running"
            backup_apply_retention
            ;;
        restore)
            lsm_acquire_lock backup || lsm_die "$EXIT_LOCKED" "A backup is running; retry later"
            backup_restore "$file" "$target" "$overwrite" "$yes" || exit "$EXIT_CRITICAL"
            ;;
    esac
    exit "$(lsm_status_exit_code "$(lsm_worst_status)")"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    backup_main "$@"
fi
