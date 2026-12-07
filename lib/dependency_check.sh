#!/usr/bin/env bash
# =============================================================================
# lib/dependency_check.sh - Dependency detection with install guidance
#
# Commands are grouped as:
#   core      - needed by every run; missing => exit 69 (EX_UNAVAILABLE)
#   feature   - needed by one module; that module reports UNKNOWN when missing
#   optional  - enhance functionality (jq, mail, bc)
#
# Installation hints are tailored to the detected distribution family.
# =============================================================================

[[ -n "${_LSM_DEPENDENCY_CHECK_SH:-}" ]] && return 0
_LSM_DEPENDENCY_CHECK_SH=1

LSM_CORE_DEPS=(awk sed grep find df ps tar gzip flock mktemp stat sort)
LSM_FEATURE_DEPS=(systemctl journalctl curl crontab ip sha256sum timeout)
LSM_OPTIONAL_DEPS=(jq mail bc free top sendmail)

# Command -> package name (Debian/Ubuntu family, RHEL/Rocky/Alma family).
declare -gA LSM_PKG_DEBIAN=(
    [awk]=gawk [sed]=sed [grep]=grep [find]=findutils [df]=coreutils
    [ps]=procps [free]=procps [top]=procps [tar]=tar [gzip]=gzip
    [flock]=util-linux [mktemp]=coreutils [stat]=coreutils [sort]=coreutils
    [systemctl]=systemd [journalctl]=systemd [curl]=curl [crontab]=cron
    [ip]=iproute2 [sha256sum]=coreutils [timeout]=coreutils
    [jq]=jq [mail]=mailutils [bc]=bc [sendmail]=postfix
)
declare -gA LSM_PKG_RHEL=(
    [awk]=gawk [sed]=sed [grep]=grep [find]=findutils [df]=coreutils
    [ps]=procps-ng [free]=procps-ng [top]=procps-ng [tar]=tar [gzip]=gzip
    [flock]=util-linux [mktemp]=coreutils [stat]=coreutils [sort]=coreutils
    [systemctl]=systemd [journalctl]=systemd [curl]=curl [crontab]=cronie
    [ip]=iproute [sha256sum]=coreutils [timeout]=coreutils
    [jq]=jq [mail]=s-nail [bc]=bc [sendmail]=postfix
)

# lsm_os_release_value KEY - read a key from /etc/os-release without sourcing it
lsm_os_release_value() {
    local key="$1" file="${LSM_OS_RELEASE:-/etc/os-release}"
    [[ -r "$file" ]] || return 0
    awk -F= -v k="$key" '$1 == k { v = substr($0, length(k) + 2); gsub(/^"|"$/, "", v); print v; exit }' "$file"
}

# lsm_distro_family - prints debian, rhel or unknown
lsm_distro_family() {
    local id like
    id="$(lsm_os_release_value ID)"
    like="$(lsm_os_release_value ID_LIKE)"
    case " ${id} ${like} " in
        *" debian "* | *" ubuntu "*) printf 'debian' ;;
        *" rhel "* | *" fedora "* | *" centos "* | *" rocky "* | *" almalinux "*) printf 'rhel' ;;
        *) printf 'unknown' ;;
    esac
}

# lsm_distro_supported - true for the officially supported distributions
lsm_distro_supported() {
    local id version major
    id="$(lsm_os_release_value ID)"
    version="$(lsm_os_release_value VERSION_ID)"
    major="${version%%.*}"
    [[ "$major" =~ ^[0-9]+$ ]] || return 1
    case "$id" in
        ubuntu) ((major >= 22)) ;;
        debian) ((major >= 12)) ;;
        rocky | almalinux | rhel) ((major >= 9)) ;;
        *) return 1 ;;
    esac
}

# lsm_package_for CMD - package providing CMD on this distribution
lsm_package_for() {
    local cmd="$1"
    case "$(lsm_distro_family)" in
        rhel) printf '%s' "${LSM_PKG_RHEL[$cmd]:-$cmd}" ;;
        *) printf '%s' "${LSM_PKG_DEBIAN[$cmd]:-$cmd}" ;;
    esac
}

# lsm_install_hint CMD... - a ready-to-run install command for missing CMDs
lsm_install_hint() {
    local -a pkgs=()
    local cmd pkg
    for cmd in "$@"; do
        pkg="$(lsm_package_for "$cmd")"
        is_in_list "$pkg" "${pkgs[@]}" || pkgs+=("$pkg")
    done
    case "$(lsm_distro_family)" in
        rhel) printf 'sudo dnf install -y %s' "${pkgs[*]}" ;;
        debian) printf 'sudo apt-get install -y %s' "${pkgs[*]}" ;;
        *) printf 'install the packages providing: %s' "${pkgs[*]}" ;;
    esac
}

lsm_have() { command -v "$1" >/dev/null 2>&1; }

# lsm_missing_from CMD... - prints the commands that are not available
lsm_missing_from() {
    local cmd
    for cmd in "$@"; do
        lsm_have "$cmd" || printf '%s\n' "$cmd"
    done
}

# lsm_check_core_deps - log and fail when any core dependency is missing
lsm_check_core_deps() {
    local -a missing
    mapfile -t missing < <(lsm_missing_from "${LSM_CORE_DEPS[@]}")
    if ((${#missing[@]} > 0)); then
        log_error "Missing required commands: ${missing[*]}"
        log_error "Install them with: $(lsm_install_hint "${missing[@]}")"
        return 1
    fi
    return 0
}

# lsm_require_cmds CMD... - module-level check; logs a hint, returns 1 if missing
lsm_require_cmds() {
    local -a missing
    mapfile -t missing < <(lsm_missing_from "$@")
    if ((${#missing[@]} > 0)); then
        log_warning "Missing commands: ${missing[*]} - install with: $(lsm_install_hint "${missing[@]}")"
        return 1
    fi
    return 0
}

# lsm_dependency_report - human-readable report; returns 1 if core deps missing
lsm_dependency_report() {
    local cmd group status color rc=0 path
    local -a groups=(core feature optional) deps
    printf '%-10s %-12s %-10s %s\n' "GROUP" "COMMAND" "STATUS" "DETAIL"
    for group in "${groups[@]}"; do
        case "$group" in
            core) deps=("${LSM_CORE_DEPS[@]}") ;;
            feature) deps=("${LSM_FEATURE_DEPS[@]}") ;;
            optional) deps=("${LSM_OPTIONAL_DEPS[@]}") ;;
        esac
        for cmd in "${deps[@]}"; do
            if path="$(command -v "$cmd" 2>/dev/null)"; then
                status="found"
                color="$C_GREEN"
            else
                path="package: $(lsm_package_for "$cmd")"
                case "$group" in
                    core) status="MISSING" color="$C_RED" rc=1 ;;
                    feature) status="missing" color="$C_YELLOW" ;;
                    *) status="absent" color="$C_DIM" ;;
                esac
            fi
            printf '%-10s %-12s %s%-10s%s %s\n' "$group" "$cmd" "$color" "$status" "$C_RESET" "$path"
        done
    done
    local -a all_missing
    mapfile -t all_missing < <(lsm_missing_from "${LSM_CORE_DEPS[@]}" "${LSM_FEATURE_DEPS[@]}")
    if ((${#all_missing[@]} > 0)); then
        printf '\nTo install missing required/feature commands:\n  %s\n' "$(lsm_install_hint "${all_missing[@]}")"
    fi
    return "$rc"
}
