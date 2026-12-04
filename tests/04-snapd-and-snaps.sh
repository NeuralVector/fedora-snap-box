#!/bin/bash
# ==============================================================================
# tests/04-snapd-and-snaps.sh - Snapd daemon health, zero SELinux context
#                               warnings, strict snaps (btop) & classic snaps
# ==============================================================================
set -euo pipefail

# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/assert.sh"

suite_header "04: Snapd Daemon, SELinux Context Quietness, Strict & Classic Snaps"
ensure_container_running

# 1. Snapd socket & environment supervision
assert_cmd "/run/snapd.socket exists inside container" \
    in_container_root "test -S /run/snapd.socket"

snapd_env=$(in_container_root '
    pid=$(pgrep -x snapd | head -n 1 || true)
    [ -n "$pid" ] && tr "\0" "\n" < "/proc/$pid/environ" || echo ""
')
assert_contains "$snapd_env" "SNAPD_STANDBY_WAIT=999999h" "snapd runs with SNAPD_STANDBY_WAIT=999999h (no idle socket shutdown)"

snap_ver=$(in_container_user "snap version" 2>&1 || true)
assert_contains "$snap_ver" "snapd" "snap version responds from container snapd daemon"
assert_cmd "snap list succeeds cleanly" in_container_user "snap list >/dev/null"

# 2. Verify native kernel squashfs mounts (no fuse / squashfuse)
squash_mounts=$(in_container_root "mount | grep '/var/lib/snapd/snap/' || true")
if [ -n "$squash_mounts" ]; then
    assert_contains "$squash_mounts" "type squashfs" "Snaps use native kernel squashfs mounts"
    assert_not_contains "$squash_mounts" "fuse" "No squashfuse FUSE mounts used"
else
    skip_test "No snaps mounted yet to verify squashfs mount type"
fi

assert_cmd "Container keeps /usr/bin/squashfuse and squashfuse_ll removed" \
    in_container_root "! test -e /usr/bin/squashfuse && ! test -e /usr/bin/squashfuse_ll"

fuse_units=$(grep -l '^Type=fuse\.squashfuse$' /etc/systemd/system/var-lib-snapd-snap-*.mount 2>/dev/null || true)
assert_eq "$fuse_units" "" "All host systemd snap .mount units use kernel squashfs (no Type=fuse.squashfuse)"

# 3. Strict snap verification (btop)
if in_container_root "snap list btop >/dev/null 2>&1"; then
    btop_conns=$(in_container_user "snap connections btop" 2>/dev/null || true)
    for iface in system-observe mount-observe hardware-observe network-observe process-control; do
        if echo "$btop_conns" | grep -qE "^${iface}[[:space:]]+btop:${iface}[[:space:]]+:${iface}[[:space:]]"; then
            pass_test "Strict btop plug connected: $iface"
        else
            fail_test "Strict btop telemetry plug NOT connected: $iface"
        fi
    done

    # Check stderr for cmd_run.go SELinux context restoration spam and verify strict confinement works
    btop_shell_out=$(in_container_user 'snap run --shell btop -c "head -n 1 /proc/1/comm && test -d /mnt/host && test -x /snap/btop/current/bin/btop-session && echo BTOP_SHELL_OK" 2>&1' || true)
    assert_not_contains "$btop_shell_out" "restoring default SELinux context" "Strict snap emits zero cmd_run.go SELinux restoration warnings"
    assert_not_contains "$btop_shell_out" "snap-seccomp" "Strict snap encounters zero snap-seccomp errors"
    assert_contains "$btop_shell_out" "systemd" "Strict btop snap sees host PID 1 systemd (--pid=host)"
    assert_contains "$btop_shell_out" "BTOP_SHELL_OK" "Strict btop snap launcher and /mnt/host accessible inside sandbox"
    btop_direct=$(in_container_user 'btop --version 2>&1' || true)
    assert_contains "$btop_direct" "btop version:" "Direct /snap/bin/btop --version runs cleanly"
else
    skip_test "btop snap not installed; skipping strict snap runtime checks"
fi

# 4. Classic snap verification (gh, cmake, or rustup)
classic_snap=""
for candidate in gh cmake rustup; do
    if in_container_root "snap list $candidate >/dev/null 2>&1"; then
        classic_snap="$candidate"
        break
    fi
done

if [ -n "$classic_snap" ]; then
    classic_out=$(in_container_user "snap run --shell '$classic_snap' -c '
        echo \"CG=\$(cat /proc/self/cgroup)\"
        echo \"P1=\$(cat /proc/1/comm)\"
        test -r /mnt/host/etc/os-release && echo \"HOSTFS_OK\"
        $classic_snap --version | head -n 1
    ' 2>&1" || true)
    assert_not_contains "$classic_out" "restoring default SELinux context" "Classic snap '$classic_snap' emits zero cmd_run.go SELinux restoration warnings"
    assert_contains "$classic_out" "/snap.$classic_snap." "Classic snap '$classic_snap' runs inside its systemd snap scope"
    assert_contains "$classic_out" "P1=systemd" "Classic snap '$classic_snap' sees host PID 1 systemd"
    assert_contains "$classic_out" "HOSTFS_OK" "Classic snap '$classic_snap' can read /mnt/host"
else
    skip_test "No classic snap (gh/cmake/rustup) installed; skipping classic snap runtime checks"
fi

# 4b. Legacy core (glibc 2.23) snap compatibility check if installed
if in_container_root "snap list anta-i7z >/dev/null 2>&1"; then
    core_snap_out=$(in_container_user "anta-i7z.run --help 2>&1" || true)
    assert_not_contains "$core_snap_out" "GLIBC_" "Legacy 'core' snap 'anta-i7z' loads preload shim without GLIBC version mismatch"
    assert_contains "$core_snap_out" "i7z" "Legacy 'core' snap 'anta-i7z.run --help' runs cleanly"
    assert_cmd "Legacy 'core' snap 'anta-i7z' sees host kernel modules for modprobe msr" \
        in_container_root "snap run --shell anta-i7z.run -c 'modprobe msr'"
fi

# 5. App helper scripts (--help & --status)
for app_script in \
    "$REPO_DIR/scripts/apps/setup-btop-snap.sh" \
    "$REPO_DIR/scripts/apps/patch-ruby-snap.sh"; do
    assert_cmd "$(basename "$app_script") --help works" as_host_user "bash '$app_script' --help >/dev/null"
    assert_cmd "$(basename "$app_script") --status works" as_host_user "bash '$app_script' --status >/dev/null"
done

suite_summary
