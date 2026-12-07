#!/usr/bin/env bash
# =============================================================================
# scripts/disk_monitor.sh - Filesystem capacity and inode monitoring
#
# * Monitors every mounted filesystem except virtual/pseudo filesystems
#   (DISK_EXCLUDE_FSTYPES) and excluded mount trees (DISK_EXCLUDE_MOUNTS).
# * Utilisation = used / (used + available), matching df (reserved blocks
#   are not available to normal users).
# * Per-filesystem thresholds through DISK_THRESHOLD_OVERRIDES="/var=85:95".
# * df runs under `timeout` so a hung network filesystem cannot block a run.
#
# Usage: disk_monitor.sh [--config FILE] [--verbose] [--quiet] [--no-color]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_DISK_MONITOR_SH:-}" ]] && return 0
_LSM_DISK_MONITOR_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/alert_manager.sh
source "${LSM_ROOT}/scripts/alert_manager.sh"

DISK_DATA_FILE=""

# _disk_df ARGS... - df with timeout protection; tolerates partial failures
_disk_df() {
    local -a cmd=(df "$@")
    lsm_have timeout && cmd=(timeout "$DISK_COMMAND_TIMEOUT" df "$@")
    local out rc=0
    out="$("${cmd[@]}" 2>/dev/null)" || rc=$?
    if ((rc == 124)); then
        log_error "df timed out after ${DISK_COMMAND_TIMEOUT}s (hung network filesystem?)"
        return 1
    fi
    # df exits 1 when some filesystems are inaccessible but still prints the rest.
    [[ -n "$out" ]] || return 1
    printf '%s\n' "$out"
}

# disk_parse_df - normalise `df -P -T -B1` output on stdin into TSV:
#   device  fstype  total  used  avail  mount
disk_parse_df() {
    awk 'NR > 1 && NF >= 7 {
        mount = $0
        for (i = 1; i <= 6; i++) sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, "", mount)
        printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, $4, $5, mount }'
}

# disk_parse_inodes - normalise `df -P -i` output into TSV: mount  inode_pct  inodes_total
disk_parse_inodes() {
    awk 'NR > 1 && NF >= 6 {
        mount = $0
        for (i = 1; i <= 5; i++) sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, "", mount)
        pct = $5; sub(/%/, "", pct); if (pct == "-" || $2 == 0) pct = "n/a"
        printf "%s\t%s\t%s\n", mount, pct, $2 }'
}

# disk_is_excluded FSTYPE MOUNT
disk_is_excluded() {
    local fstype="$1" mount="$2" item
    local -a types mounts
    read -r -a types <<<"$DISK_EXCLUDE_FSTYPES"
    read -r -a mounts <<<"$DISK_EXCLUDE_MOUNTS"
    is_in_list "$fstype" "${types[@]}" && return 0
    for item in "${mounts[@]}"; do
        [[ "$mount" == "$item" || "$mount" == "${item%/}/"* ]] && return 0
    done
    return 1
}

# disk_thresholds MOUNT - prints "warn crit" honouring per-mount overrides
disk_thresholds() {
    local mount="$1" item
    local -a items
    read -r -a items <<<"$DISK_THRESHOLD_OVERRIDES"
    for item in "${items[@]}"; do
        if [[ "${item%=*}" == "$mount" ]]; then
            local t="${item##*=}"
            printf '%s %s\n' "${t%%:*}" "${t##*:}"
            return 0
        fi
    done
    printf '%s %s\n' "$DISK_WARNING_THRESHOLD" "$DISK_CRITICAL_THRESHOLD"
}

# disk_collect - writes DISK_DATA_FILE TSV:
#   device fstype total used avail pct mount inode_pct warn crit
disk_collect() {
    local raw inodes
    lsm_mktemp raw
    lsm_mktemp inodes
    lsm_mktemp DISK_DATA_FILE
    _disk_df -P -T -B1 | disk_parse_df >"$raw" || return 1
    _disk_df -P -i | disk_parse_inodes >"$inodes" || true

    local device fstype total used avail mount pct ipct warn crit
    while IFS=$'\t' read -r device fstype total used avail mount; do
        [[ "$total" =~ ^[0-9]+$ && "$used" =~ ^[0-9]+$ && "$avail" =~ ^[0-9]+$ ]] || continue
        ((total > 0)) || continue
        disk_is_excluded "$fstype" "$mount" && continue
        pct="$(lsm_pct "$used" "$((used + avail))")"
        ipct="$(awk -F'\t' -v m="$mount" '$1 == m { print $2; exit }' "$inodes")"
        read -r warn crit < <(disk_thresholds "$mount")
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$device" "$fstype" "$total" "$used" "$avail" \
            "$pct" "$mount" "${ipct:-n/a}" "$warn" "$crit" >>"$DISK_DATA_FILE"
    done <"$raw"
    [[ -s "$DISK_DATA_FILE" ]]
}

disk_evaluate() {
    local device fstype total used avail pct mount ipct warn crit status msg
    while IFS=$'\t' read -r device fstype total used avail pct mount ipct warn crit; do
        status="$(lsm_threshold_status "$pct" "$warn" "$crit")"
        msg="Filesystem ${mount} (${device}, ${fstype}) ${pct}% used, $(lsm_human_bytes "$avail") free of $(lsm_human_bytes "$total") (warning ${warn}%, critical ${crit}%)"
        if [[ "$status" == OK ]] && ((DISK_MIN_FREE_MB > 0 && avail < DISK_MIN_FREE_MB * 1024 * 1024)); then
            status=WARNING
            msg="Low disk space on ${mount}: only $(lsm_human_bytes "$avail") free (minimum ${DISK_MIN_FREE_MB} MiB)"
        fi
        alert_evaluate disk "usage:${mount}" "${pct}%" "$status" "$msg"

        if [[ "$ipct" != "n/a" ]]; then
            status="$(lsm_threshold_status "$ipct" "$INODE_WARNING_THRESHOLD" "$INODE_CRITICAL_THRESHOLD")"
            alert_evaluate disk "inodes:${mount}" "${ipct}%" "$status" \
                "Inode usage on ${mount} ${ipct}% (warning ${INODE_WARNING_THRESHOLD}%, critical ${INODE_CRITICAL_THRESHOLD}%)"
        fi
    done <"$DISK_DATA_FILE"
}

# disk_table - formatted table of DISK_DATA_FILE (used for terminal and report)
disk_table() {
    local device fstype total used avail pct mount ipct warn crit status
    printf '  %-22s %-8s %10s %10s %10s %7s %7s  %s\n' "MOUNT" "TYPE" "SIZE" "USED" "AVAIL" "USE%" "INODE%" "STATUS"
    while IFS=$'\t' read -r device fstype total used avail pct mount ipct warn crit; do
        status="$(lsm_threshold_status "$pct" "$warn" "$crit")"
        if [[ "$ipct" != "n/a" ]]; then
            local istatus
            istatus="$(lsm_threshold_status "$ipct" "$INODE_WARNING_THRESHOLD" "$INODE_CRITICAL_THRESHOLD")"
            (($(lsm_status_rank "$istatus") > $(lsm_status_rank "$status"))) && status="$istatus"
        fi
        local label="$status" ilabel="n/a"
        [[ "${1:-}" == color ]] && label="$(lsm_badge "$status")"
        [[ "$ipct" != "n/a" ]] && ilabel="${ipct}%"
        printf '  %-22s %-8s %10s %10s %10s %6s%% %7s  %s\n' "${mount:0:22}" "${fstype:0:8}" \
            "$(lsm_human_bytes "$total")" "$(lsm_human_bytes "$used")" "$(lsm_human_bytes "$avail")" \
            "$pct" "$ilabel" "$label"
    done <"$DISK_DATA_FILE"
}

disk_display() {
    lsm_print_header "Disk Monitor"
    lsm_print_section "Mounted filesystems (virtual filesystems excluded)"
    lsm_is_quiet || disk_table color
    lsm_print_section "Thresholds"
    lsm_kv "Default capacity" "warning ${DISK_WARNING_THRESHOLD}% / critical ${DISK_CRITICAL_THRESHOLD}%"
    lsm_kv "Inodes" "warning ${INODE_WARNING_THRESHOLD}% / critical ${INODE_CRITICAL_THRESHOLD}%"
    [[ -n "$DISK_THRESHOLD_OVERRIDES" ]] && lsm_kv "Per-filesystem overrides" "$DISK_THRESHOLD_OVERRIDES"
    return 0
}

disk_check() {
    log_set_component disk
    if ! disk_collect; then
        lsm_record_result disk filesystems "n/a" UNKNOWN "Unable to obtain filesystem usage from df"
        log_error "Unable to obtain filesystem usage from df"
        return 0
    fi
    disk_evaluate
    disk_table | lsm_record_detail disk "Filesystem usage"
    disk_display
    log_info "Checked $(wc -l <"$DISK_DATA_FILE") filesystems"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    lsm_module_main disk disk_check "$@"
fi
