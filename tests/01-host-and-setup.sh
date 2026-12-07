#!/bin/bash
# ==============================================================================
# tests/01-host-and-setup.sh - Host environment, systemd units, on-demand
#                              configuration, built image cleanliness & manifest audit
# ==============================================================================
set -euo pipefail

# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/assert.sh"

suite_header "01: Host Environment, Systemd Ordering, Image & Manifest Audit"

# 1. Host OSTree should remain locked (no transient ostree admin unlock needed)
if mount | grep -qE 'overlay on /usr\b'; then
    fail_test "Host /usr is unlocked via overlay (unexpected ostree admin unlock)"
else
    pass_test "Host OSTree /usr remains locked and immutable"
fi

# 2. Podman group & socket permissions
if grep -q "^podman:" /etc/group; then
    pass_test "Host 'podman' group exists"
else
    fail_test "Host 'podman' group is missing"
fi

if id -nG "$HOST_USER" 2>/dev/null | grep -qw "podman"; then
    pass_test "Host user '$HOST_USER' is a member of 'podman' group"
else
    fail_test "Host user '$HOST_USER' is NOT in 'podman' group"
fi

assert_cmd "Host podman.socket is enabled" systemctl is-enabled --quiet podman.socket
assert_cmd "Host podman.socket is active" systemctl is-active --quiet podman.socket

run_dir_mode=$(stat -c '%a' /run/podman 2>/dev/null || echo "missing")
assert_eq "$run_dir_mode" "755" "/run/podman directory mode is 755 (accessible by podman group)"

sock_info=$(stat -c '%a:%G' /run/podman/podman.sock 2>/dev/null || echo "missing")
assert_eq "$sock_info" "660:podman" "/run/podman/podman.sock permissions are 660:podman"

assert_cmd "Rootless podman --remote inspect works as '$HOST_USER'" \
    as_host_user "podman --remote --url $SOCKET inspect $CONTAINER_NAME --format '{{.Name}}' >/dev/null"

# 3. Graceful shutdown & ordering drop-ins (Podman #19815)
assert_cmd "fedora-snap-box-shutdown.service is enabled" \
    systemctl is-enabled --quiet fedora-snap-box-shutdown.service
assert_cmd "fedora-snap-box-shutdown.service is active" \
    systemctl is-active --quiet fedora-snap-box-shutdown.service

for dropin in \
    /etc/systemd/system/libpod-conmon-.scope.d/10-stop-order.conf \
    /etc/systemd/system/libpod-.scope.d/10-stop-order.conf; do
    if [ -f "$dropin" ] && grep -q "Before=fedora-snap-box-shutdown.service" "$dropin"; then
        pass_test "Systemd drop-in present: $dropin"
    else
        fail_test "Missing or incomplete systemd drop-in: $dropin"
    fi
done

# 4. On-demand container restart policy (--restart=no)
restart_policy=$(pod_cmd inspect "$CONTAINER_NAME" --format '{{.HostConfig.RestartPolicy.Name}}' 2>/dev/null || echo "missing")
if [ "$restart_policy" = "no" ] || [ -z "$restart_policy" ]; then
    pass_test "Container configured for on-demand startup (RestartPolicy='${restart_policy:-no}')"
else
    fail_test "Container should not auto-start on boot (RestartPolicy='$restart_policy')"
fi

# 5. Host SELinux snappy policy & host failed systemd units
if [ "$(id -u)" -eq 0 ]; then
    if semodule -l 2>/dev/null | grep -q "^snappy"; then
        pass_test "Host SELinux 'snappy' module is installed"
    else
        fail_test "Host SELinux 'snappy' module missing"
    fi

    state_mode=$(stat -c '%a' "$STATE_FILE" 2>/dev/null || echo "missing")
    assert_eq "$state_mode" "600" "Host revert state manifest $STATE_FILE exists with mode 600"
else
    skip_test "Host semodule and root-only state manifest checks skipped (not root)"
fi

failed_units=$(systemctl --failed --no-legend 2>/dev/null || true)
assert_eq "$failed_units" "" "Host has zero failed systemd units"

# 6. setup.sh / revert.sh CLI guards & manifest symmetry
assert_cmd "setup.sh --help exits 0 for unprivileged user" \
    as_host_user "bash '$REPO_DIR/setup.sh' --help >/dev/null"
assert_cmd "revert.sh --help exits 0 for unprivileged user" \
    as_host_user "bash '$REPO_DIR/revert.sh' --help >/dev/null"
assert_fail "revert.sh rejects non-root execution cleanly" \
    as_host_user "bash '$REPO_DIR/revert.sh'"
assert_fail "setup.sh rejects non-root execution cleanly" \
    as_host_user "bash '$REPO_DIR/setup.sh' --no-rebuild"

# Verify every HAD_* manifest key recorded by setup.sh is handled in revert.sh
missing_revert_keys=""
while IFS= read -r key; do
    if ! grep -q "$key" "$REPO_DIR/revert.sh"; then
        missing_revert_keys="$missing_revert_keys $key"
    fi
done < <(grep -oE 'HAD_[A-Z0-9_]+=' "$REPO_DIR/setup.sh" | tr -d '=' | sort -u)
assert_eq "$missing_revert_keys" "" "All setup.sh state manifest keys are handled in revert.sh"

# Verify installed wrappers on host
for bin in /usr/local/bin/enter-container /usr/local/bin/host-env /etc/fedora-snap-box.conf; do
    if [ -e "$bin" ]; then
        pass_test "Host artifact present: $bin"
    else
        fail_test "Missing host artifact: $bin"
    fi
done

# 7. Base image cleanliness checks (single DNF phase stripped compilers & squashfuse)
img_check=$(pod_cmd run --rm "$IMAGE_NAME" bash -c '
    err=0
    if rpm -q gcc >/dev/null 2>&1; then echo "gcc_installed"; err=1; fi
    if rpm -q glibc-devel >/dev/null 2>&1; then echo "glibc_devel_installed"; err=1; fi
    if rpm -q openssh-server >/dev/null 2>&1; then echo "openssh_server_preinstalled"; err=1; fi
    if [ -e /usr/bin/squashfuse ]; then echo "squashfuse_present"; err=1; fi
    if [ ! -L /snap ]; then echo "snap_symlink_missing"; err=1; fi
    for pkg in snapd flatpak-xdg-utils wl-clipboard ncurses; do
        rpm -q "$pkg" >/dev/null 2>&1 || { echo "missing_$pkg"; err=1; }
    done
    [ "$err" -eq 0 ] && echo "IMAGE_OK"
' 2>&1 || true)
assert_contains "$img_check" "IMAGE_OK" "Base image '$IMAGE_NAME' strips gcc/glibc-devel/squashfuse and keeps runtime tools"

suite_summary
