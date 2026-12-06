#!/bin/bash
# ==============================================================================
# tests/02-container-env.sh - Shared host namespaces, mounts, non-mounted $HOME,
#                             UID/GID matching, sudo, and TUI terminfo
# ==============================================================================
set -euo pipefail

# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/assert.sh"

suite_header "02: Container Namespaces, Mounts, User Identity & Interactive Env"
ensure_container_running

# 1. Shared PID namespace (--pid=host)
pid1_comm=$(in_container_root "cat /proc/1/comm" 2>/dev/null || echo "")
assert_eq "$pid1_comm" "systemd" "Container PID 1 sees host systemd (--pid=host)"

host_pid1_cmd=$(tr '\0' ' ' < /proc/1/cmdline 2>/dev/null || echo "")
cont_pid1_cmd=$(in_container_root "tr '\0' ' ' < /proc/1/cmdline" 2>/dev/null || echo "")
assert_eq "$cont_pid1_cmd" "$host_pid1_cmd" "Container /proc/1/cmdline matches host PID 1"

# 2. Shared cgroup namespace (--cgroupns=host)
cont_cg=$(in_container_root "cat /proc/self/cgroup" 2>/dev/null || echo "")
assert_contains "$cont_cg" "libpod-" "Container cgroup shows host hierarchy instead of virtualized 0::/"

# 3. Shared timezone (--tz=local)
host_tz=$(date +%z)
cont_tz=$(in_container_user "date +%z" 2>/dev/null || echo "")
assert_eq "$cont_tz" "$host_tz" "Container timezone matches host ($host_tz)"

# 4. /mnt/host:rslave is readable & writable without mounting host $HOME over /home/$TARGET_USER
assert_cmd "/mnt/host/etc/os-release is readable inside container" \
    in_container_user "test -r /mnt/host/etc/os-release"

host_home_id=$(stat -c '%d:%i' "/var/home/$HOST_USER" 2>/dev/null || stat -c '%d:%i' "/home/$HOST_USER")
cont_home_id=$(in_container_user "stat -c '%d:%i' \"\$HOME\"" 2>/dev/null || echo "err")
if [ "$cont_home_id" != "err" ] && [ "$cont_home_id" != "$host_home_id" ]; then
    pass_test "Container \$HOME is isolated from host \$HOME (host=$host_home_id, container=$cont_home_id)"
else
    fail_test "Container \$HOME unexpectedly matches or failed stat against host \$HOME"
fi

rw_probe="/mnt/host/var/home/$HOST_USER/.fsb_rw_probe_$$"
trap "rm -f '/var/home/$HOST_USER/.fsb_rw_probe_$$'" EXIT
if in_container_user "touch '$rw_probe' && rm -f '$rw_probe'"; then
    pass_test "Container user can read and write host files under /mnt/host"
else
    fail_test "Container user failed RW write test under /mnt/host"
fi

# 5. Bind-mounted XDG_RUNTIME_DIR matching host UID
host_rt_id=$(stat -c '%d:%i' "/run/user/$HOST_UID")
cont_rt_id=$(in_container_user "stat -c '%d:%i' \"/run/user/$HOST_UID\"" 2>/dev/null || echo "err")
assert_eq "$cont_rt_id" "$host_rt_id" "Container /run/user/$HOST_UID shares exact host mount ($host_rt_id)"

# 6. UID/GID parity & sudo password requirement
cont_uid=$(in_container_user "id -u")
cont_gid=$(in_container_user "id -g")
assert_eq "$cont_uid" "$HOST_UID" "Container UID matches host UID ($HOST_UID)"
assert_eq "$cont_gid" "$HOST_GID" "Container GID matches host GID ($HOST_GID)"
assert_cmd "Container user is in wheel group" in_container_user "id -nG | grep -qw wheel"
assert_fail "Container sudo requires password (sudo -n fails)" in_container_user "sudo -n true"

# 7. Preinstalled ncurses / terminfo support (prevents TUI snap setupterm crash)
colors=$(in_container_user "TERM=xterm-256color tput colors" 2>/dev/null || echo "0")
if [ "${colors:-0}" -ge 256 ] 2>/dev/null; then
    pass_test "Container terminfo supports xterm-256color ($colors colors)"
else
    fail_test "Container terminfo failed for xterm-256color (got '$colors')"
fi

# 8. Host /lib/modules mounted read-only (for snaps/tools running modprobe)
if [ -d "/lib/modules/$(uname -r)" ]; then
    assert_cmd "Container sees host /lib/modules/$(uname -r)/modules.dep.bin read-only" \
        in_container_root "test -r '/lib/modules/$(uname -r)/modules.dep.bin' && ! touch '/lib/modules/.fsb_ro_test' 2>/dev/null"
fi

suite_summary
