#!/usr/bin/env bash
# =============================================================================
# tests/run_tests.sh - Test runner for Linux Server Health Monitoring
#
# Usage: tests/run_tests.sh [--syntax] [--lint] [--unit] [--all] [PATTERN...]
#   --syntax   bash -n on every script
#   --lint     ShellCheck on every script (requires shellcheck)
#   --unit     run the test suites (default when no mode is given)
#   --all      syntax + lint + unit
#   PATTERN    only run suites whose name contains PATTERN (e.g. backup cpu)
#
# Tests never modify the host: each test runs inside a private temporary
# directory with its own configuration; host data is only read.
# Exit status: 0 when everything passed, 1 otherwise.
# =============================================================================

set -uo pipefail

TESTS_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
SHELLCHECK="${SHELLCHECK:-shellcheck}"

do_syntax=false do_lint=false do_unit=false
patterns=()
while (($# > 0)); do
    case "$1" in
        --syntax) do_syntax=true ;;
        --lint) do_lint=true ;;
        --unit) do_unit=true ;;
        --all) do_syntax=true do_lint=true do_unit=true ;;
        -h | --help)
            sed -n '/^# Usage:/,/^# Exit/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        -*)
            printf 'Unknown option: %s\n' "$1" >&2
            exit 64
            ;;
        *) patterns+=("$1") ;;
    esac
    shift
done
[[ "$do_syntax" == false && "$do_lint" == false && "$do_unit" == false ]] && do_unit=true

mapfile -t SCRIPTS < <(cd "$ROOT" && ls main.sh install.sh uninstall.sh lib/*.sh scripts/*.sh tests/*.sh tests/lib/*.sh)
failures=0

if [[ "$do_syntax" == true ]]; then
    printf '== Bash syntax check (%d files)\n' "${#SCRIPTS[@]}"
    bad=0
    for f in "${SCRIPTS[@]}"; do
        if ! bash -n "${ROOT}/${f}"; then
            printf '  FAIL %s\n' "$f"
            bad=$((bad + 1))
        fi
    done
    ((bad == 0)) && printf '  all files passed bash -n\n' || failures=$((failures + bad))
fi

if [[ "$do_lint" == true ]]; then
    printf '== ShellCheck (%d files)\n' "${#SCRIPTS[@]}"
    if ! command -v "$SHELLCHECK" >/dev/null 2>&1; then
        printf '  shellcheck not found (install: apt-get install shellcheck / dnf install ShellCheck,\n'
        printf '  or set SHELLCHECK=/path/to/shellcheck)\n'
        failures=$((failures + 1))
    else
        "$SHELLCHECK" --version | sed -n 's/^version: /  shellcheck /p'
        # Files are checked one at a time: following every `source` makes a
        # single invocation for all files slow and memory hungry.
        lint_bad=0
        for f in "${SCRIPTS[@]}"; do
            if ! (cd "$ROOT" && "$SHELLCHECK" -x "$f"); then
                lint_bad=$((lint_bad + 1))
            fi
        done
        ((lint_bad == 0)) && printf '  no ShellCheck findings\n' || failures=$((failures + lint_bad))
    fi
fi

if [[ "$do_unit" == true ]]; then
    printf '== Test suites\n'
    total_suites=0 failed_suites=()
    start=$SECONDS
    for suite in "${TESTS_DIR}"/test_*.sh; do
        name="$(basename "$suite" .sh)"
        if ((${#patterns[@]} > 0)); then
            match=false
            for p in "${patterns[@]}"; do [[ "$name" == *"$p"* ]] && match=true; done
            [[ "$match" == true ]] || continue
        fi
        total_suites=$((total_suites + 1))
        if ! bash "$suite"; then
            failed_suites+=("$name")
        fi
    done
    printf '\n== %d suite(s) in %ds: ' "$total_suites" "$((SECONDS - start))"
    if ((${#failed_suites[@]} == 0)); then
        printf 'all passed\n'
    else
        printf '%d failed: %s\n' "${#failed_suites[@]}" "${failed_suites[*]}"
        failures=$((failures + ${#failed_suites[@]}))
    fi
fi

exit $((failures > 0))
