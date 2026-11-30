#!/bin/bash
# ==============================================================================
# tests/run-tests.sh - Master test runner for fedora-snap-box
#
# Usage:
#   ./tests/run-tests.sh [OPTIONS]
#
# Options:
#   --fast                       Run all non-destructive integration & challenge tests (default)
#   --with-dnf                   Include heavy ephemeral DNF upgrade/install transaction tests
#   --with-revert                Include destructive revert.sh --keep-image -> setup.sh roundtrip
#                                (WARNING: destroys & recreates container state / container-only RPMs)
#   --test-ondemand              Include enter-container --stop / auto-start lifecycle test
#   --all                        Enable --with-dnf and --test-ondemand (does not auto-run --with-revert)
#   --suite <N|pattern>          Run only matching test suite(s) (e.g. --suite 03)
#   -h, --help                   Display this help message
# ==============================================================================
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

WITH_EPHEMERAL_DNF=false
WITH_REVERT=false
TEST_ON_DEMAND=false
SUITE_FILTER=""

usage() {
    grep -E "^# (Usage:|  )" "$0" | sed 's/^# //'
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --fast)           shift ;;
        --with-dnf)       WITH_EPHEMERAL_DNF=true; shift ;;
        --with-revert)    WITH_REVERT=true; shift ;;
        --test-ondemand)  TEST_ON_DEMAND=true; shift ;;
        --all)            WITH_EPHEMERAL_DNF=true; TEST_ON_DEMAND=true; shift ;;
        --suite)          SUITE_FILTER="$2"; shift 2 ;;
        -h|--help)        usage ;;
        *) echo "Error: Unknown option: $1" >&2; exit 1 ;;
    esac
done

export WITH_EPHEMERAL_DNF WITH_REVERT TEST_ON_DEMAND

TEST_RESULTS_FILE="$(mktemp /tmp/fedora-snap-box-tests.XXXXXX)"
export TEST_RESULTS_FILE
trap 'rm -f "$TEST_RESULTS_FILE"' EXIT

suite_failed=0
ran_any=0

for suite in "$TESTS_DIR"/[0-9][0-9]-*.sh; do
    [ -f "$suite" ] || continue
    base=$(basename "$suite")
    if [ -n "$SUITE_FILTER" ] && [[ "$base" != *"$SUITE_FILTER"* ]]; then
        continue
    fi
    ran_any=1
    if ! bash "$suite"; then
        suite_failed=1
    fi
done

if [ "$ran_any" -eq 0 ]; then
    echo "Error: No test suites matched filter '$SUITE_FILTER'." >&2
    exit 1
fi

total_pass=$(awk -F'\t' '$1=="PASS"{c++} END{print c+0}' "$TEST_RESULTS_FILE")
total_fail=$(awk -F'\t' '$1=="FAIL"{c++} END{print c+0}' "$TEST_RESULTS_FILE")
total_skip=$(awk -F'\t' '$1=="SKIP"{c++} END{print c+0}' "$TEST_RESULTS_FILE")

echo ""
echo "=========================================================="
printf " TOTAL RESULTS: %d passed, %d failed, %d skipped\n" "$total_pass" "$total_fail" "$total_skip"
echo "=========================================================="

if [ "$total_fail" -gt 0 ] || [ "$suite_failed" -ne 0 ]; then
    exit 1
fi
exit 0
