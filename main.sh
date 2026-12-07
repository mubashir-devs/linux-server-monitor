#!/usr/bin/env bash
# =============================================================================
# main.sh - Linux Server Health Monitoring & Automated Administration System
#
# Command-line entry point. Run `./main.sh --help` for usage.
#
# Exit codes:
#   0  OK                 64  usage error (invalid arguments)
#   1  WARNING found      69  required dependency missing
#   2  CRITICAL found     70  internal error
#   3  UNKNOWN (a check   74  I/O error
#      could not run)     75  another instance holds the lock
#                         77  permission problem (e.g. running as root)
#                         78  invalid configuration
#                        130  interrupted (SIGINT)
# =============================================================================

set -Eeuo pipefail

LSM_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
export LSM_ROOT
# shellcheck source=lib/common.sh
source "${LSM_ROOT}/lib/common.sh"
# shellcheck source=scripts/report_generator.sh
source "${LSM_ROOT}/scripts/report_generator.sh"

usage() {
    cat <<EOF
${LSM_NAME} v${LSM_VERSION}

Usage: ${0##*/} [ACTIONS...] [OPTIONS...]

Monitoring actions (combine freely):
  -a, --all                Run every monitoring module (cpu, memory, disk,
                           network, process, services, logs)
      --cpu                CPU utilisation, load, top processes
      --memory             RAM and swap utilisation, top processes
      --disk               Filesystem capacity and inode usage
      --network            Interface state, throughput, errors
      --process            Process states, zombies, heavy processes
      --services           systemd services from services.conf
      --logs               Log analysis (journal or log files)
      --health             Aggregated health scoreboard and score
      --report             Generate TXT/HTML/CSV reports

Administration actions:
      --backup             Create a backup (full or incremental)
      --list-backups       List backup archives
      --verify-backup FILE Verify archive integrity (gzip, tar, SHA-256)
      --restore FILE       Restore an archive (requires --target DIR)
      --target DIR         Restore destination (empty staging directory)
      --overwrite          Allow restore into a non-empty directory
      --yes                Skip the interactive restore confirmation
      --cleanup            Rotate logs, apply log/report/backup retention
      --validate-config    Validate the configuration and exit
      --show-config        Print the effective configuration
      --check-deps         Report required and optional dependencies

Options:
  -c, --config FILE        Use an alternative configuration file
                           (default: config/config.conf)
  -f, --format LIST        Report formats, e.g. "html,csv" (default: REPORT_FORMATS)
  -w, --watch              Repeat the selected checks every MONITOR_INTERVAL seconds
  -v, --verbose            Debug output on the console
  -q, --quiet              Only errors on the console (for cron/systemd)
      --no-color           Disable coloured output
  -V, --version            Print version and exit
  -h, --help               Show this help and exit

Examples:
  ${0##*/} --all                       full interactive check
  ${0##*/} --cpu --memory --verbose    selected modules with debug output
  ${0##*/} --health                    one-screen health summary
  ${0##*/} --report --format html      HTML report only
  ${0##*/} --backup                    back up BACKUP_SOURCE_DIRS
  ${0##*/} --restore FILE --target /srv/restore
  ${0##*/} --all --quiet               scheduled run (exit code = worst status)

Exit codes: 0 OK, 1 WARNING, 2 CRITICAL, 3 UNKNOWN, 64 usage, 69 missing
dependency, 75 already running, 77 permission, 78 invalid configuration.
EOF
}

usage_error() {
    printf '%s: %s\n' "${0##*/}" "$1" >&2
    printf "Try '%s --help' for more information.\n" "${0##*/}" >&2
    exit "$EXIT_USAGE"
}

# need_arg OPTION VALUE - option arguments must be present and not an option
need_arg() {
    [[ -n "${2:-}" && "$2" != -* ]] || usage_error "option '$1' requires an argument"
}

# main_cleanup - log rotation and retention housekeeping
main_cleanup() {
    log_set_component cleanup
    local f count=0
    for f in "${LOG_DIR}/lsm.log" "${LOG_DIR}/errors.log" "${LOG_DIR}/alerts.log"; do
        log_rotate "$f" "$LOG_MAX_SIZE_KB" "$LOG_ROTATE_COUNT"
    done
    count="$(find "$LOG_DIR" -maxdepth 1 -type f \( -name 'lsm.log.*.gz' -o -name 'errors.log.*.gz' -o -name 'alerts.log.*.gz' \) \
        -mmin +$((LOG_RETENTION_DAYS * 1440)) -print -delete 2>/dev/null | wc -l)"
    ((count > 0)) && log_info "Log retention removed ${count} rotated log file(s)"
    report_apply_retention
    if lsm_acquire_lock backup; then
        backup_apply_retention
        lsm_release_lock backup
    else
        log_warning "Backup in progress; backup retention skipped this time"
    fi
    local hist
    for hist in "${STATE_DIR}"/history/*.csv; do
        [[ -f "$hist" ]] && lsm_trim_file "$hist" "$HISTORY_MAX_ENTRIES" 1
    done
    lsm_record_result maintenance cleanup "completed" OK "Log rotation and retention policies applied"
    lsm_print_header "Maintenance"
    lsm_kv "Logs" "rotated > ${LOG_MAX_SIZE_KB} KiB, kept ${LOG_RETENTION_DAYS} days"
    lsm_kv "Reports" "kept ${REPORT_RETENTION_DAYS} days"
    lsm_kv "Backups" "kept ${BACKUP_RETENTION_DAYS} days (whole chains)"
    log_success "Cleanup completed"
}

# run_checks MODULE... - run the selected monitoring modules with display
run_checks() {
    local m
    for m in "$@"; do
        case "$m" in
            cpu) lsm_run_module cpu cpu_check ;;
            memory) lsm_run_module memory memory_check ;;
            disk) lsm_run_module disk disk_check ;;
            network) lsm_run_module network network_check ;;
            process) lsm_run_module process process_check ;;
            services) lsm_run_module services services_check ;;
            logs) lsm_run_module logs logs_check ;;
        esac
    done
}

print_summary() {
    lsm_is_quiet && return 0
    local overall
    overall="$(lsm_worst_status)"
    printf '\n%s Overall: %s  (critical %s, warning %s, unknown %s)  log: %s\n' "$(lsm_badge "$overall")" "$overall" \
        "$(lsm_count_status CRITICAL)" "$(lsm_count_status WARNING)" "$(lsm_count_status UNKNOWN)" "${LSM_LOG_FILE:-console only}"
}

main() {
    local -a checks=()
    local config="" formats="" restore_file="" target="" verify_file=""
    local do_backup=false do_report=false do_health=false do_cleanup=false do_list=false
    local do_validate=false do_show=false do_deps=false do_watch=false overwrite=false yes=false
    local m

    (($# > 0)) || {
        usage
        exit "$EXIT_USAGE"
    }

    while (($# > 0)); do
        case "$1" in
            -a | --all) checks+=(cpu memory disk network process services logs) ;;
            --cpu | --memory | --disk | --network | --process | --services | --logs) checks+=("${1#--}") ;;
            --health) do_health=true ;;
            --report) do_report=true ;;
            --backup) do_backup=true ;;
            --list-backups) do_list=true ;;
            --verify-backup)
                need_arg "$1" "${2:-}"
                verify_file="$2"
                shift
                ;;
            --restore)
                need_arg "$1" "${2:-}"
                restore_file="$2"
                shift
                ;;
            --target)
                need_arg "$1" "${2:-}"
                target="$2"
                shift
                ;;
            --overwrite) overwrite=true ;;
            --yes) yes=true ;;
            --cleanup) do_cleanup=true ;;
            --validate-config) do_validate=true ;;
            --show-config) do_show=true ;;
            --check-deps) do_deps=true ;;
            -c | --config)
                need_arg "$1" "${2:-}"
                config="$2"
                shift
                ;;
            --config=*) config="${1#*=}" ;;
            -f | --format)
                need_arg "$1" "${2:-}"
                formats="$2"
                shift
                ;;
            -w | --watch) do_watch=true ;;
            -v | --verbose) LSM_CONSOLE_LEVEL=DEBUG ;;
            -q | --quiet) LSM_QUIET=1 LSM_CONSOLE_LEVEL=ERROR ;;
            --no-color) LSM_COLOR_OVERRIDE=never ;;
            -V | --version)
                printf '%s %s\n' "$LSM_SHORT_NAME" "$LSM_VERSION"
                exit 0
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            *) usage_error "unknown option '$1'" ;;
        esac
        shift
    done

    # Argument consistency checks.
    [[ -n "$target" && -z "$restore_file" ]] && usage_error "--target is only valid with --restore"
    [[ -n "$restore_file" && -z "$target" ]] && usage_error "--restore requires --target DIR"
    [[ "$overwrite" == true || "$yes" == true ]] && [[ -z "$restore_file" ]] && usage_error "--overwrite/--yes are only valid with --restore"
    [[ "$do_watch" == true && ${#checks[@]} -eq 0 && "$do_health" != true ]] && usage_error "--watch needs monitoring actions (e.g. --all)"
    [[ -n "$formats" && "$do_report" != true ]] && usage_error "--format is only valid with --report"
    if [[ ${#checks[@]} -eq 0 && "$do_health" != true && "$do_report" != true && "$do_backup" != true &&
        "$do_list" != true && -z "$verify_file" && -z "$restore_file" && "$do_cleanup" != true &&
        "$do_validate" != true && "$do_show" != true && "$do_deps" != true ]]; then
        usage_error "no action specified"
    fi

    # Dependency report needs no configuration.
    if [[ "$do_deps" == true ]]; then
        lsm_setup_colors "${LSM_COLOR_OVERRIDE:-auto}"
        printf 'Distribution: %s (%s family, %s)\n\n' "$(sysinfo_os)" "$(lsm_distro_family)" \
            "$(lsm_distro_supported && echo supported || echo 'not officially supported')"
        lsm_dependency_report && exit 0 || exit "$EXIT_DEPENDENCY"
    fi

    lsm_init "$config"
    log_set_component main
    log_debug "${LSM_SHORT_NAME} ${LSM_VERSION} started by $(id -un) (pid $$) with config ${LSM_CONFIG_FILE}"

    if [[ "$do_validate" == true ]]; then
        printf '%s Configuration is valid: %s\n' "$(lsm_badge OK)" "$LSM_CONFIG_FILE"
        exit 0
    fi
    if [[ "$do_show" == true ]]; then
        lsm_show_config
        exit 0
    fi

    # Remove duplicate module names while keeping order.
    local -a unique=()
    for m in "${checks[@]}"; do
        is_in_list "$m" "${unique[@]}" || unique+=("$m")
    done
    checks=("${unique[@]}")

    if ((${#checks[@]} > 0)) || [[ "$do_health" == true || "$do_report" == true || "$do_cleanup" == true ]]; then
        lsm_acquire_lock monitor ||
            lsm_die "$EXIT_LOCKED" "Another monitoring run is in progress (lock ${STATE_DIR}/locks/monitor.lock). Use LOCK_TIMEOUT to wait."
    fi

    if [[ "$do_watch" == true ]]; then
        log_info "Watch mode: interval ${MONITOR_INTERVAL}s (Ctrl+C to stop)"
        while true; do
            lsm_results_init
            run_checks "${checks[@]}"
            [[ "$do_health" == true ]] && {
                health_collect_all
                health_display
            }
            print_summary
            lsm_is_quiet || printf '%sNext run in %ss (Ctrl+C to stop)%s\n' "$C_DIM" "$MONITOR_INTERVAL" "$C_RESET"
            sleep "$MONITOR_INTERVAL"
        done
    fi

    run_checks "${checks[@]}"
    [[ "$do_backup" == true ]] && lsm_run_module backup backup_run
    [[ "$do_list" == true ]] && backup_print_list
    if [[ -n "$verify_file" ]]; then
        log_set_component backup
        backup_verify_cli "$verify_file" || true
    fi
    if [[ -n "$restore_file" ]]; then
        log_set_component backup
        lsm_acquire_lock backup || lsm_die "$EXIT_LOCKED" "A backup is running; retry the restore later"
        backup_restore "$restore_file" "$target" "$overwrite" "$yes" || exit "$EXIT_CRITICAL"
    fi
    if [[ "$do_health" == true ]]; then
        health_collect_all
        health_display
    fi
    [[ "$do_report" == true ]] && report_generate "$formats"
    [[ "$do_cleanup" == true ]] && main_cleanup

    if ((${#checks[@]} > 0)) && [[ "$do_health" != true ]]; then
        print_summary
    fi
    local overall
    overall="$(lsm_worst_status)"
    log_set_component main
    log_info "Run finished: overall ${overall} (critical $(lsm_count_status CRITICAL), warning $(lsm_count_status WARNING))"
    exit "$(lsm_status_exit_code "$overall")"
}

main "$@"
