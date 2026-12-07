#!/usr/bin/env bash
# =============================================================================
# scripts/network_monitor.sh - Network interface health monitoring
#
# * Interfaces and counters from /proc/net/dev; state from /sys/class/net.
# * Throughput = counter delta over NETWORK_SAMPLE_SECONDS.
# * Error / drop ratios are evaluated against thresholds.
# * Addresses, default route and resolvers come from local configuration only.
#   This module never sends traffic to other hosts and performs no scanning.
#
# Usage: network_monitor.sh [--config FILE] [--verbose] [--quiet] [--no-color]
# =============================================================================

set -Eeuo pipefail

[[ -n "${_LSM_NETWORK_MONITOR_SH:-}" ]] && return 0
_LSM_NETWORK_MONITOR_SH=1

if [[ -z "${LSM_ROOT:-}" ]]; then
    LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
fi
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/alert_manager.sh
source "${LSM_ROOT}/scripts/alert_manager.sh"

NET_DATA_FILE=""
NET_IGNORED_COUNT=0

# network_read_counters - "iface rx_bytes rx_packets rx_errs rx_drop tx_bytes tx_packets tx_errs tx_drop"
network_read_counters() {
    awk 'NR > 2 {
        line = $0; sub(/^[[:space:]]+/, "", line)
        p = index(line, ":"); if (p == 0) next
        name = substr(line, 1, p - 1); rest = substr(line, p + 1)
        n = split(rest, f, " "); if (n < 16) next
        print name, f[1], f[2], f[3], f[4], f[9], f[10], f[11], f[12] }' "$LSM_PROC_NET_DEV"
}

# network_is_ignored IFACE - matches NETWORK_IGNORE_INTERFACES glob patterns
network_is_ignored() {
    local iface="$1" pattern
    local -a patterns
    read -r -a patterns <<<"$NETWORK_IGNORE_INTERFACES"
    for pattern in "${patterns[@]}"; do
        # shellcheck disable=SC2053 # intentional glob match
        [[ "$iface" == $pattern ]] && return 0
    done
    return 1
}

# network_iface_state IFACE - up, down or unknown
network_iface_state() {
    local iface="$1" dir="${LSM_SYS_CLASS_NET}/$1" state carrier
    state="$(cat "${dir}/operstate" 2>/dev/null || printf 'unknown')"
    if [[ "$state" == unknown ]]; then
        # Virtual interfaces often report "unknown"; fall back to carrier.
        carrier="$(cat "${dir}/carrier" 2>/dev/null || printf '0')"
        [[ "$carrier" == 1 ]] && state=up
    fi
    case "$state" in
        up) printf 'up' ;;
        down | lowerlayerdown | notpresent | dormant) printf 'down' ;;
        *) printf 'unknown' ;;
    esac
}

network_iface_addresses() {
    local iface="$1"
    lsm_have ip || {
        printf 'n/a'
        return 0
    }
    ip -o addr show dev "$iface" 2>/dev/null | awk '{ printf "%s%s", (n++ ? ", " : ""), $4 } END { if (!n) printf "-" }'
}

network_iface_speed() {
    local speed
    speed="$(cat "${LSM_SYS_CLASS_NET}/$1/speed" 2>/dev/null || true)"
    if [[ "$speed" =~ ^[0-9]+$ ]] && ((speed > 0)); then
        printf '%s Mb/s' "$speed"
    else
        printf '-'
    fi
}

# _net_rate BYTES_PER_SECOND - human readable throughput
_net_rate() { printf '%s/s' "$(lsm_human_bytes "$1")"; }

# network_collect - NET_DATA_FILE TSV:
#   iface state rx_bps tx_bps rx_bytes tx_bytes rx_pkts tx_pkts errs drops err_pct drop_pct addrs speed
network_collect() {
    local s1 s2
    lsm_mktemp s1
    lsm_mktemp s2
    lsm_mktemp NET_DATA_FILE
    network_read_counters >"$s1"
    [[ -s "$s1" ]] || return 1
    sleep "$NETWORK_SAMPLE_SECONDS"
    network_read_counters >"$s2"

    local iface rxb rxp rxe rxd txb txp txe txd
    local -A first=()
    while read -r iface rxb rxp rxe rxd txb txp txe txd; do
        first[$iface]="$rxb $txb"
    done <"$s1"

    NET_IGNORED_COUNT=0
    while read -r iface rxb rxp rxe rxd txb txp txe txd; do
        is_interface_name "$iface" || continue
        if network_is_ignored "$iface"; then
            NET_IGNORED_COUNT=$((NET_IGNORED_COUNT + 1))
            continue
        fi
        local rx0 tx0 rx_bps tx_bps state pkts err_pct drop_pct
        read -r rx0 tx0 <<<"${first[$iface]:-$rxb $txb}"
        rx_bps=$(((rxb - rx0) / NETWORK_SAMPLE_SECONDS))
        tx_bps=$(((txb - tx0) / NETWORK_SAMPLE_SECONDS))
        ((rx_bps < 0)) && rx_bps=0 # counter reset/wrap
        ((tx_bps < 0)) && tx_bps=0
        state="$(network_iface_state "$iface")"
        pkts=$((rxp + txp))
        err_pct="$(lsm_pct "$((rxe + txe))" "$pkts")"
        drop_pct="$(lsm_pct "$((rxd + txd))" "$pkts")"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$iface" "$state" "$rx_bps" "$tx_bps" \
            "$rxb" "$txb" "$rxp" "$txp" "$((rxe + txe))" "$((rxd + txd))" "$err_pct" "$drop_pct" \
            "$(network_iface_addresses "$iface")" "$(network_iface_speed "$iface")" >>"$NET_DATA_FILE"
    done <"$s2"
    return 0
}

network_evaluate() {
    local -a required
    read -r -a required <<<"$NETWORK_REQUIRED_INTERFACES"
    local iface state rx_bps tx_bps rxb txb rxp txp errs drops err_pct drop_pct addrs speed status
    while IFS=$'\t' read -r iface state rx_bps tx_bps rxb txb rxp txp errs drops err_pct drop_pct addrs speed; do
        if [[ "$state" == up ]]; then
            alert_evaluate network "state:${iface}" up OK "Interface ${iface} is up"
        elif is_in_list "$iface" "${required[@]}"; then
            alert_evaluate network "state:${iface}" "$state" CRITICAL "Required interface ${iface} is ${state}"
        else
            lsm_record_result network "state:${iface}" "$state" INFO "Interface ${iface} is ${state} (inactive)"
        fi
        status="$(lsm_threshold_status "$err_pct" "$NETWORK_ERROR_WARNING_THRESHOLD" "$NETWORK_ERROR_CRITICAL_THRESHOLD")"
        alert_evaluate network "errors:${iface}" "${err_pct}%" "$status" \
            "Interface ${iface}: ${errs} packet errors (${err_pct}% of ${rxp}+${txp} packets)"
        status="$(lsm_threshold_status "$drop_pct" "$NETWORK_ERROR_WARNING_THRESHOLD" "$NETWORK_ERROR_CRITICAL_THRESHOLD")"
        alert_evaluate network "drops:${iface}" "${drop_pct}%" "$status" \
            "Interface ${iface}: ${drops} dropped packets (${drop_pct}%)"
        lsm_record_result network "throughput:${iface}" "rx $(_net_rate "$rx_bps") tx $(_net_rate "$tx_bps")" INFO \
            "Throughput ${iface}: received $(_net_rate "$rx_bps"), transmitted $(_net_rate "$tx_bps")"
    done <"$NET_DATA_FILE"

    # Required interfaces that do not exist at all.
    local req
    for req in "${required[@]}"; do
        if ! awk -F'\t' -v i="$req" '$1 == i { f = 1 } END { exit !f }' "$NET_DATA_FILE"; then
            alert_evaluate network "state:${req}" missing CRITICAL "Required interface ${req} does not exist"
        fi
    done
}

network_table() {
    local iface state rx_bps tx_bps rxb txb rxp txp errs drops err_pct drop_pct addrs speed label
    printf '  %-12s %-8s %-11s %12s %12s %10s %10s %8s %8s\n' "INTERFACE" "STATE" "SPEED" "RX RATE" "TX RATE" "RX TOTAL" "TX TOTAL" "ERRORS" "DROPS"
    while IFS=$'\t' read -r iface state rx_bps tx_bps rxb txb rxp txp errs drops err_pct drop_pct addrs speed; do
        label="$state"
        if [[ "${1:-}" == color ]]; then
            case "$state" in
                up) label="${C_GREEN}${state}${C_RESET}" ;;
                *) label="${C_YELLOW}${state}${C_RESET}" ;;
            esac
            label="${label}$(printf '%*s' $((8 - ${#state})) '')"
        else
            label="$(printf '%-8s' "$state")"
        fi
        printf '  %-12s %s %-11s %12s %12s %10s %10s %8s %8s\n' "$iface" "$label" "$speed" \
            "$(_net_rate "$rx_bps")" "$(_net_rate "$tx_bps")" "$(lsm_human_bytes "$rxb")" "$(lsm_human_bytes "$txb")" \
            "$errs" "$drops"
        printf '  %-12s addresses: %s\n' "" "$addrs"
    done <"$NET_DATA_FILE"
}

network_routes() {
    if lsm_have ip; then
        local gw
        gw="$(ip route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "via") { printf "%s%s (%s)", (n++ ? ", " : ""), $(i + 1), $5 } } END { if (!n) printf "none" }')"
        printf '  Default gateway: %s\n' "$gw"
    fi
    if [[ -r /etc/resolv.conf ]]; then
        printf '  DNS resolvers:   %s\n' "$(awk '$1 == "nameserver" { printf "%s%s", (n++ ? ", " : ""), $2 } END { if (!n) printf "none" }' /etc/resolv.conf)"
    fi
}

network_display() {
    lsm_print_header "Network Monitor"
    lsm_print_section "Interfaces (sampled over ${NETWORK_SAMPLE_SECONDS}s; ${NET_IGNORED_COUNT} ignored by pattern)"
    lsm_is_quiet && return 0
    network_table color
    lsm_print_section "Routing"
    network_routes
}

network_check() {
    log_set_component network
    lsm_have ip || log_warning "'ip' command not found; addresses unavailable. Install with: $(lsm_install_hint ip)"
    if ! network_collect; then
        lsm_record_result network interfaces "n/a" UNKNOWN "Unable to read ${LSM_PROC_NET_DEV}"
        log_error "Unable to read network counters from ${LSM_PROC_NET_DEV}"
        return 0
    fi
    if [[ ! -s "$NET_DATA_FILE" ]]; then
        lsm_record_result network interfaces "0" INFO "No monitored interfaces (all ignored by NETWORK_IGNORE_INTERFACES)"
    fi
    network_evaluate
    {
        network_table
        network_routes
    } | lsm_record_detail network "Network interfaces"
    network_display
    log_info "Checked $(wc -l <"$NET_DATA_FILE") network interfaces"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    lsm_module_main network network_check "$@"
fi
