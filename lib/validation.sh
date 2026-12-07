#!/usr/bin/env bash
# =============================================================================
# lib/validation.sh - Strict input validation helpers
#
# Every value that comes from a configuration file or the command line passes
# through one of these whitelisting validators before it is used. Nothing is
# ever evaluated as shell code.
# =============================================================================

[[ -n "${_LSM_VALIDATION_SH:-}" ]] && return 0
_LSM_VALIDATION_SH=1

is_uint() { [[ "${1:-}" =~ ^[0-9]{1,9}$ ]]; }
is_posint() { is_uint "${1:-}" && ((10#$1 > 0)); }
is_percent() { is_uint "${1:-}" && ((10#$1 <= 100)); }
is_decimal() { [[ "${1:-}" =~ ^[0-9]{1,6}(\.[0-9]{1,4})?$ ]]; }
is_bool() { [[ "${1:-}" =~ ^(true|false)$ ]]; }
is_log_level() { [[ "${1:-}" =~ ^(DEBUG|INFO|WARNING|ERROR)$ ]]; }
is_severity() { [[ "${1:-}" =~ ^(INFO|WARNING|CRITICAL)$ ]]; }

# Normalise yes/no/1/0/on/off to true/false; prints result, fails if invalid.
normalize_bool() {
    case "${1,,}" in
        true | yes | on | 1) printf 'true' ;;
        false | no | off | 0) printf 'false' ;;
        *) return 1 ;;
    esac
}

# Paths: printable, no shell metacharacters, no control characters.
is_safe_path() {
    local p="${1:-}"
    [[ -n "$p" && ${#p} -le 4096 && "$p" =~ ^[A-Za-z0-9._/@+~:,=-]+$ ]]
}
is_absolute_path() { is_safe_path "${1:-}" && [[ "$1" == /* ]]; }
# Path that contains no parent-directory traversal component.
is_contained_path() { is_safe_path "${1:-}" && [[ ! "/$1/" =~ /\.\./ ]]; }

is_service_name() { [[ "${1:-}" =~ ^[A-Za-z0-9@._:-]{1,128}$ ]]; }
is_interface_name() { [[ "${1:-}" =~ ^[A-Za-z0-9._@:-]{1,15}$ ]]; }
is_glob_word() { [[ "${1:-}" =~ ^[A-Za-z0-9._*?@:+-]{1,64}$ ]]; }
is_fstype() { [[ "${1:-}" =~ ^[A-Za-z0-9._-]{1,32}$ ]]; }
is_exclude_pattern() { [[ "${1:-}" =~ ^[A-Za-z0-9._*?/@+~,=-]{1,256}$ ]]; }
is_email() { [[ "${1:-}" =~ ^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,24}$ ]]; }
is_url() {
    local u="${1:-}"
    local re='^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/?&=%:+,@!-]*)?$'
    [[ ${#u} -le 2048 && "$u" =~ $re ]]
}
is_https_url() { is_url "${1:-}" && [[ "$1" == https://* ]]; }
# Bearer-style tokens: base64/url-safe characters only.
is_token() { [[ "${1:-}" =~ ^[A-Za-z0-9._~+/=-]{8,512}$ ]]; }

# is_in_list VALUE ITEM... - exact membership test
is_in_list() {
    local needle="$1" item
    shift
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

# validate_each VALIDATOR "space separated list" - all words must pass
validate_each() {
    local validator="$1" list="${2:-}" word
    local -a words
    read -r -a words <<<"$list"
    for word in "${words[@]}"; do
        "$validator" "$word" || return 1
    done
    return 0
}

# float_lt A B - true when A < B (decimals allowed)
float_lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !((a + 0) < (b + 0)) }'; }
float_ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !((a + 0) >= (b + 0)) }'; }

# validate_disk_overrides "MOUNT=WARN:CRIT ..." - per-filesystem thresholds
validate_disk_overrides() {
    local list="${1:-}" item mount warn crit
    local -a items
    read -r -a items <<<"$list"
    for item in "${items[@]}"; do
        [[ "$item" =~ ^(/[^=]*)=([0-9]{1,3}):([0-9]{1,3})$ ]] || return 1
        mount="${BASH_REMATCH[1]}"
        warn="${BASH_REMATCH[2]}"
        crit="${BASH_REMATCH[3]}"
        is_safe_path "$mount" || return 1
        is_percent "$warn" && is_percent "$crit" || return 1
        ((10#$warn < 10#$crit)) || return 1
    done
    return 0
}

# validate_value TYPE VALUE - dispatch on the configuration type table
validate_value() {
    local type="$1" value="${2:-}"
    case "$type" in
        percent) is_percent "$value" ;;
        uint) is_uint "$value" ;;
        posint) is_posint "$value" ;;
        decimal) is_decimal "$value" ;;
        bool) is_bool "$value" ;;
        loglevel) is_log_level "$value" ;;
        severity) is_severity "$value" ;;
        path) is_safe_path "$value" ;;
        abspathlist) [[ -n "$value" ]] && validate_each is_absolute_path "$value" ;;
        pathlist) validate_each is_safe_path "$value" ;;
        fslist) validate_each is_fstype "$value" ;;
        globlist) validate_each is_glob_word "$value" ;;
        iflist) validate_each is_interface_name "$value" ;;
        patternlist) validate_each is_exclude_pattern "$value" ;;
        emaillist) validate_each is_email "$value" ;;
        email_opt) [[ -z "$value" ]] || is_email "$value" ;;
        url_opt) [[ -z "$value" ]] || is_url "$value" ;;
        diskoverrides) validate_disk_overrides "$value" ;;
        enum:*)
            local -a allowed
            IFS='|' read -r -a allowed <<<"${type#enum:}"
            is_in_list "$value" "${allowed[@]}"
            ;;
        enumlist:*)
            local -a allowed words
            local w
            IFS='|' read -r -a allowed <<<"${type#enumlist:}"
            read -r -a words <<<"$value"
            ((${#words[@]} > 0)) || return 1
            for w in "${words[@]}"; do
                is_in_list "$w" "${allowed[@]}" || return 1
            done
            ;;
        *) return 1 ;;
    esac
}
