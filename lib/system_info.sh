#!/usr/bin/env bash
# =============================================================================
# lib/system_info.sh - Host information and /proc sampling helpers
#
# All /proc and /sys locations can be redirected through LSM_PROC_* variables
# so the test-suite can feed mocked data without touching the host.
# =============================================================================

[[ -n "${_LSM_SYSTEM_INFO_SH:-}" ]] && return 0
_LSM_SYSTEM_INFO_SH=1

: "${LSM_PROC_STAT:=/proc/stat}"
: "${LSM_PROC_LOADAVG:=/proc/loadavg}"
: "${LSM_PROC_MEMINFO:=/proc/meminfo}"
: "${LSM_PROC_CPUINFO:=/proc/cpuinfo}"
: "${LSM_PROC_NET_DEV:=/proc/net/dev}"
: "${LSM_PROC_UPTIME:=/proc/uptime}"
: "${LSM_SYS_CLASS_NET:=/sys/class/net}"
: "${LSM_PROC_DIR:=/proc}"

sysinfo_hostname() {
    local h="${HOSTNAME:-}"
    [[ -n "$h" ]] || h="$(cat /proc/sys/kernel/hostname 2>/dev/null || uname -n)"
    printf '%s' "$h"
}

sysinfo_os() {
    local name
    name="$(lsm_os_release_value PRETTY_NAME)"
    printf '%s' "${name:-$(uname -s)}"
}

sysinfo_kernel() { uname -r; }
sysinfo_arch() { uname -m; }

# sysinfo_uptime - "3 days, 4:05" style uptime
sysinfo_uptime() {
    awk '{ s = int($1); d = int(s / 86400); h = int((s % 86400) / 3600); m = int((s % 3600) / 60)
           if (d > 0) printf "%d day%s, %02d:%02d\n", d, (d == 1 ? "" : "s"), h, m
           else printf "%02d:%02d\n", h, m }' "$LSM_PROC_UPTIME" 2>/dev/null || printf 'unknown\n'
}

# sysinfo_cpu_cores - number of online logical CPUs
sysinfo_cpu_cores() {
    local n=""
    if command -v nproc >/dev/null 2>&1; then
        n="$(nproc 2>/dev/null || true)"
    fi
    if [[ ! "$n" =~ ^[0-9]+$ ]] || ((n < 1)); then
        n="$(grep -c '^processor' "$LSM_PROC_CPUINFO" 2>/dev/null || true)"
    fi
    [[ "$n" =~ ^[0-9]+$ ]] && ((n > 0)) || n=1
    printf '%s' "$n"
}

# sysinfo_cpu_model - CPU model name (architecture-independent fallbacks)
sysinfo_cpu_model() {
    local model
    model="$(awk -F': *' '/^(model name|Hardware|Processor|cpu model)[[:space:]]*:/ { print $2; exit }' \
        "$LSM_PROC_CPUINFO" 2>/dev/null || true)"
    printf '%s' "${model:-unknown}"
}

# sysinfo_cpu_sockets - number of physical CPU packages
sysinfo_cpu_sockets() {
    local n
    n="$(awk -F': *' '/^physical id/ { s[$2] = 1 } END { c = 0; for (k in s) c++; print (c ? c : 1) }' \
        "$LSM_PROC_CPUINFO" 2>/dev/null || true)"
    printf '%s' "${n:-1}"
}

# sysinfo_proc_cpu_snapshot - "pid ticks" for every process (utime + stime).
# The command name may contain spaces or ')' so fields are counted from the
# last ')' in /proc/PID/stat.
sysinfo_proc_cpu_snapshot() {
    # Processes may exit between glob expansion and read: ignore those errors.
    { cat -- "$LSM_PROC_DIR"/[0-9]*/stat 2>/dev/null || true; } | awk '{
        line = $0; p = 0
        for (i = length(line); i > 0; i--) if (substr(line, i, 1) == ")") { p = i; break }
        if (p == 0) next
        split(substr(line, p + 2), f, " ")
        print $1, f[12] + f[13]
    }'
}

# sysinfo_proc_cpu_usage SNAP1 SNAP2 ELAPSED_SECONDS - "pid cpu%" per process
sysinfo_proc_cpu_usage() {
    local hz
    hz="$(getconf CLK_TCK 2>/dev/null || echo 100)"
    awk -v hz="$hz" -v el="$3" '
        NR == FNR { a[$1] = $2; next }
        ($1 in a) { d = $2 - a[$1]; if (d < 0) d = 0; if (el <= 0) el = 1
                    printf "%s %.1f\n", $1, (d * 100) / (hz * el) }' "$1" "$2"
}

# sysinfo_ps_snapshot - "pid ppid user stat pcpu pmem rss etimes comm" (comm may contain spaces)
sysinfo_ps_snapshot() {
    ps -eo pid=,ppid=,user:32=,stat=,pcpu=,pmem=,rss=,etimes=,comm= 2>/dev/null
}

# sysinfo_top_cpu_processes PS_SNAPSHOT CPU_USAGE_FILE COUNT
# Joins live CPU usage with ps metadata: "pid user cpu% mem% command"
sysinfo_top_cpu_processes() {
    local ps_file="$1" usage_file="$2" count="$3"
    awk 'NR == FNR { u[$1] = $2; next }
         { cmd = $0; for (i = 1; i <= 8; i++) sub(/^[[:space:]]*[^[:space:]]+/, "", cmd); sub(/^[[:space:]]+/, "", cmd)
           cpu = ($1 in u) ? u[$1] : 0.0
           printf "%s\t%s\t%s\t%.1f\t%s\t%s\n", cpu, $1, $3, $6, $7, cmd }' "$usage_file" "$ps_file" |
        sort -t $'\t' -k1,1gr | awk -F'\t' -v n="$count" 'NR <= n { printf "%s\t%s\t%s\t%s\t%s\n", $2, $3, $1, $4, $6 }'
}

# sysinfo_top_mem_processes PS_SNAPSHOT COUNT - "pid user mem% rss_kb command"
sysinfo_top_mem_processes() {
    local ps_file="$1" count="$2"
    awk '{ cmd = $0; for (i = 1; i <= 8; i++) sub(/^[[:space:]]*[^[:space:]]+/, "", cmd); sub(/^[[:space:]]+/, "", cmd)
           printf "%s\t%s\t%s\t%s\t%s\n", $7, $1, $3, $6, cmd }' "$ps_file" |
        sort -t $'\t' -k1,1nr | awk -F'\t' -v n="$count" 'NR <= n { printf "%s\t%s\t%s\t%s\t%s\n", $2, $3, $4, $1, $5 }'
}

# sysinfo_sample_processes SECONDS PS_OUT USAGE_OUT
# Two /proc snapshots SECONDS apart give current (not lifetime) CPU usage.
sysinfo_sample_processes() {
    local seconds="$1" ps_out="$2" usage_out="$3" s1 s2 t1 t2 elapsed
    lsm_mktemp s1
    lsm_mktemp s2
    t1="${EPOCHREALTIME}"
    sysinfo_proc_cpu_snapshot >"$s1"
    sleep "$seconds"
    sysinfo_proc_cpu_snapshot >"$s2"
    t2="${EPOCHREALTIME}"
    sysinfo_ps_snapshot >"$ps_out" || true
    elapsed="$(awk -v a="$t1" -v b="$t2" 'BEGIN { gsub(",", ".", a); gsub(",", ".", b); printf "%.3f", b - a }')"
    sysinfo_proc_cpu_usage "$s1" "$s2" "$elapsed" >"$usage_out"
}

# sysinfo_format_process_table - render "pid user a b command" TSV as a table
# Arguments: header for columns 3 and 4.
sysinfo_format_process_table() {
    local h3="$1" h4="$2"
    awk -F'\t' -v h3="$h3" -v h4="$h4" '
        BEGIN { printf "  %-8s %-14s %8s %10s  %s\n", "PID", "USER", h3, h4, "COMMAND" }
        { cmd = $5; if (length(cmd) > 40) cmd = substr(cmd, 1, 37) "..."
          printf "  %-8s %-14s %8s %10s  %s\n", $1, substr($2, 1, 14), $3, $4, cmd }'
}
