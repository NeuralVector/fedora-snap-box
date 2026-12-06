#!/bin/bash
# ==============================================================================
# tests/06-systemd-and-revert.sh - systemctl wrapper resilience across systemd
#                                  upgrades, argv[0] preservation & opt-in revert
# ==============================================================================
set -euo pipefail

# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/assert.sh"

WITH_REVERT="${WITH_REVERT:-false}"
for arg in "$@"; do
    case "$arg" in
        --with-revert) WITH_REVERT=true ;;
    esac
done

suite_header "06: Systemctl Wrapper Integrity, Upgrade Resilience & Host Revertability"
ensure_container_running

# 1. systemctl wrapper structure in live container
sys_struct=$(in_container_root '
    [ -x /usr/local/bin/systemctl-wrapper.sh ] || exit 1
    [ -L /usr/bin/systemctl ] && [ -L /usr/local/bin/systemctl ] || exit 2
    [ -x /usr/bin/systemctl.orig ] && head -c 4 /usr/bin/systemctl.orig | grep -qa "ELF" || exit 3
    grep -q "SYSTEMD_IGNORE_CHROOT" /etc/sudoers.d/99-snap-box-sudo || exit 4
    echo "SYS_STRUCT_OK"
' 2>&1 || true)
assert_contains "$sys_struct" "SYS_STRUCT_OK" "systemctl wrapper symlinks, .orig binary, and sudoers env_keep are intact"

# 2. sudo preserves SYSTEMD_IGNORE_CHROOT via env_keep while talking to host PID 1
sys_state=$(in_container_root "env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin SYSTEMD_IGNORE_CHROOT=1 sudo /usr/bin/systemctl.orig is-system-running 2>&1" || true)
if [ "$sys_state" = "running" ] || [ "$sys_state" = "degraded" ]; then
    pass_test "sudo preserves SYSTEMD_IGNORE_CHROOT to reach host PID 1 ($sys_state)"
else
    fail_test "sudo failed to preserve SYSTEMD_IGNORE_CHROOT for host systemd (got '$sys_state')"
fi

# 3. argv[0] forwarding check (symlink /usr/bin/reboot -> ../bin/systemctl preserves argv[0])
argv_out=$(in_container_root "/usr/bin/reboot --help 2>&1" || true)
assert_contains "$argv_out" "Reboot the system." "systemctl wrapper preserves argv[0] (exec -a) for /usr/bin/reboot symlink"

# 4. Ephemeral simulation of systemd RPM upgrade replacing /usr/bin/systemctl + container-init self-heal
heal_out=$(pod_cmd run --rm --privileged --pid=host \
    -v /run/systemd:/run/systemd:rw \
    -v /run/dbus/system_bus_socket:/run/dbus/system_bus_socket:rw \
    "$IMAGE_NAME" bash -c '
    set -euo pipefail
    # Simulate dnf upgrade systemd unlinking /usr/bin/systemctl symlink and installing ELF binary
    rm -f /usr/bin/systemctl
    cp -af /usr/bin/systemctl.orig /usr/bin/systemctl
    # PATH wrapper (/usr/local/bin/systemctl) must still run updated ELF binary with SYSTEMD_IGNORE_CHROOT=1
    st1=$(env -u SYSTEMD_IGNORE_CHROOT systemctl is-system-running 2>&1 || true)
    # Startup check (matching container-init step 4) must re-wrap /usr/bin/systemctl
    if [ -f /usr/bin/systemctl ] && [ ! -L /usr/bin/systemctl ] && ! head -c 2 /usr/bin/systemctl | grep -q "^#!"; then
        mv -f /usr/bin/systemctl /usr/bin/systemctl.orig
        ln -sf /usr/local/bin/systemctl-wrapper.sh /usr/bin/systemctl
    fi
    st2=$(env -u SYSTEMD_IGNORE_CHROOT /usr/bin/systemctl is-system-running 2>&1 || true)
    [ -L /usr/bin/systemctl ]
    echo "ST1=$st1 ST2=$st2 HEAL_OK"
' 2>&1 || true)
assert_contains "$heal_out" "HEAL_OK" "systemctl wrapper handles systemd RPM overwrite and container-init re-wrap cleanly"
assert_not_contains "$heal_out" "offline" "Simulated upgraded systemctl still connects to host PID 1 systemd"

assert_cmd "RPM macros exclude /usr/bin/squashfuse across dnf upgrades" \
    in_container_root "grep -q '/usr/bin/squashfuse' /etc/rpm/macros.snap-box && grep -q '/usr/bin/squashfuse_ll' /etc/rpm/macros.snap-box"

# 5. Optional full destructive revert & re-deploy verification (--with-revert)
if [ "$WITH_REVERT" = "true" ]; then
    if [ "$(id -u)" -ne 0 ]; then
        fail_test "--with-revert requires root privileges"
    else
        echo "  [INFO] Running full revert.sh --keep-image -> setup.sh --no-rebuild --start..."
        if bash "$REPO_DIR/revert.sh" --keep-image >/tmp/fsb-revert.log 2>&1; then
            pass_test "revert.sh --keep-image completed cleanly"
        else
            fail_test "revert.sh --keep-image failed (see /tmp/fsb-revert.log)"
        fi

        if pod_cmd container exists "$CONTAINER_NAME" 2>/dev/null; then
            fail_test "revert.sh failed to remove container '$CONTAINER_NAME'"
        else
            pass_test "revert.sh removed container '$CONTAINER_NAME'"
        fi

        for f in /usr/local/bin/enter-container /usr/local/bin/host-env "$CONF_FILE" "$STATE_FILE"; do
            if [ -e "$f" ]; then
                fail_test "revert.sh left behind artifact: $f"
            else
                pass_test "revert.sh removed artifact: $f"
            fi
        done

        echo "  [INFO] Re-deploying via setup.sh --no-rebuild --start..."
        if bash "$REPO_DIR/setup.sh" --no-rebuild --user "$HOST_USER" -p "" --start >/tmp/fsb-redeploy.log 2>&1; then
            pass_test "setup.sh --no-rebuild --start re-deployed cleanly after revert"
        else
            fail_test "setup.sh re-deployment failed (see /tmp/fsb-redeploy.log)"
        fi
        rm -f /tmp/fsb-revert.log /tmp/fsb-redeploy.log
    fi
else
    skip_test "Full destructive revert.sh -> setup.sh roundtrip skipped (pass --with-revert when ready to recreate container)"
fi

suite_summary
