#!/bin/bash
# ==============================================================================
# tests/lib/assert.sh - Shared test harness helpers for fedora-snap-box
# ==============================================================================

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CONF_FILE="/etc/fedora-snap-box.conf"
STATE_FILE="/var/lib/fedora-snap-box.state"
SOCKET="unix:///run/podman/podman.sock"

CONTAINER_NAME="${CONTAINER_NAME:-fedora-snap-box}"
IMAGE_NAME="${IMAGE_NAME:-localhost/fedora-snap-box:45}"

if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi

HOST_USER="${HOST_USER:-${SUDO_USER:-}}"
if [ -z "$HOST_USER" ] || [ "$HOST_USER" = "root" ]; then
    HOST_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd || echo "anish")
fi
HOST_UID="${HOST_UID:-$(id -u "$HOST_USER" 2>/dev/null || echo 1000)}"
HOST_GID="${HOST_GID:-$(id -g "$HOST_USER" 2>/dev/null || echo 1000)}"
TARGET_USER="${DEFAULT_USER:-$HOST_USER}"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
TEST_RESULTS_FILE="${TEST_RESULTS_FILE:-}"

record_result() {
    local kind="$1"
    local msg="$2"
    case "$kind" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)); printf '  [PASS] %s\n' "$msg" ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)); printf '  [FAIL] %s\n' "$msg" >&2 ;;
        SKIP) SKIP_COUNT=$((SKIP_COUNT + 1)); printf '  [SKIP] %s\n' "$msg" ;;
    esac
    if [ -n "$TEST_RESULTS_FILE" ]; then
        printf '%s\t%s\n' "$kind" "$msg" >> "$TEST_RESULTS_FILE"
    fi
}

pass_test() { record_result "PASS" "$1"; }
fail_test() { record_result "FAIL" "$1"; }
skip_test() { record_result "SKIP" "$1"; }

pod_cmd() {
    if [ "$(id -u)" -eq 0 ]; then
        podman "$@"
    else
        podman --remote --url "$SOCKET" "$@"
    fi
}

ensure_container_running() {
    local status
    status=$(pod_cmd inspect "$CONTAINER_NAME" --format '{{.State.Status}}' 2>/dev/null || true)
    if [ "$status" != "running" ]; then
        pod_cmd start "$CONTAINER_NAME" >/dev/null
        pod_cmd exec "$CONTAINER_NAME" bash -c '
            for _ in $(seq 1 40); do
                [ -S /run/snapd.socket ] && break
                sleep 0.1
            done
        ' 2>/dev/null || true
    fi
}

in_container_root() {
    pod_cmd exec "$CONTAINER_NAME" bash -c "$1"
}

as_host_user() {
    local cmd="$1"
    if [ "$(id -u)" -eq 0 ] && [ "$HOST_USER" != "root" ]; then
        su - "$HOST_USER" -c "$cmd"
    else
        bash -c "$cmd"
    fi
}

in_container_user() {
    local cmd="$1"
    # Escape single quotes for su/bash forwarding cleanly via printf %q
    local qcmd
    printf -v qcmd '%q' "$cmd"
    as_host_user "enter-container bash -lc $qcmd"
}

assert_eq() {
    local actual="$1"
    local expected="$2"
    local msg="$3"
    if [ "$actual" = "$expected" ]; then
        pass_test "$msg"
    else
        fail_test "$msg (expected='$expected', actual='$actual')"
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        pass_test "$msg"
    else
        fail_test "$msg (missing '$needle' in output)"
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        pass_test "$msg"
    else
        fail_test "$msg (unexpectedly found '$needle' in output)"
    fi
}

assert_cmd() {
    local msg="$1"
    shift
    local out
    if out=$("$@" 2>&1); then
        pass_test "$msg"
    else
        fail_test "$msg (exit=$?, out=${out//$'\n'/ | })"
    fi
}

assert_fail() {
    local msg="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        fail_test "$msg (unexpectedly succeeded)"
    else
        pass_test "$msg"
    fi
}

suite_header() {
    printf '\n=== %s ===\n' "$1"
}

suite_summary() {
    printf -- '--- Suite result: %d passed, %d failed, %d skipped ---\n' \
        "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"
    [ "$FAIL_COUNT" -eq 0 ]
}
