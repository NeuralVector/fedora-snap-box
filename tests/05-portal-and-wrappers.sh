#!/bin/bash
# ==============================================================================
# tests/05-portal-and-wrappers.sh - enter-container, host-env, snap-host-bridge,
#                                   wl-clipboard, and xdg-open cgroup escape
# ==============================================================================
set -euo pipefail

# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/assert.sh"

TEST_ON_DEMAND="${TEST_ON_DEMAND:-false}"
for arg in "$@"; do
    case "$arg" in
        --test-ondemand) TEST_ON_DEMAND=true ;;
    esac
done

suite_header "05: Host Wrappers, Portal/Browser xdg-open Escape & Session Integration"
ensure_container_running

# 1. enter-container CLI (--help, -h, --status, non-root execution & env forwarding)
help_out=$(as_host_user "enter-container --help" 2>&1 || true)
assert_contains "$help_out" "Usage: enter-container" "enter-container --help outputs usage cleanly"
help_short=$(as_host_user "enter-container -h" 2>&1 || true)
assert_contains "$help_short" "Usage: enter-container" "enter-container -h outputs usage cleanly"

status_out=$(as_host_user "enter-container --status" 2>&1 || true)
assert_contains "$status_out" "running" "enter-container --status reports running without sudo"

env_out=$(as_host_user "WAYLAND_DISPLAY=wayland-1 TERM=xterm-256color enter-container env" 2>/dev/null || true)
assert_contains "$env_out" "XDG_RUNTIME_DIR=/run/user/$HOST_UID" "enter-container sets matching XDG_RUNTIME_DIR"
assert_contains "$env_out" "DBUS_SESSION_BUS_ADDRESS=" "enter-container forwards/sets DBUS_SESSION_BUS_ADDRESS"
assert_contains "$env_out" "WAYLAND_DISPLAY=wayland-1" "enter-container forwards WAYLAND_DISPLAY"
assert_contains "$env_out" "/snap/bin" "enter-container sets /snap/bin in PATH"

# Optional non-disruptive on-demand stop/auto-start lifecycle test (skip by default if interactive sessions active)
if [ "$TEST_ON_DEMAND" = "true" ]; then
    assert_cmd "enter-container --stop stops container" as_host_user "enter-container --stop >/dev/null"
    stopped_st=$(as_host_user "enter-container --status" 2>&1 || true)
    assert_contains "$stopped_st" "exited" "enter-container --status reports exited after --stop"
    assert_cmd "enter-container auto-starts container on demand and waits for snapd" \
        as_host_user "enter-container test -S /run/snapd.socket"
else
    skip_test "enter-container --stop / auto-start test skipped to avoid closing live shells (pass --test-ondemand)"
fi

# 2. Clipboard utilities (wl-clipboard)
assert_cmd "wl-copy and wl-paste installed inside container" \
    in_container_user "command -v wl-copy >/dev/null && command -v wl-paste >/dev/null"

# 3. Portal xdg-open wrapper structure & non-destructive cgroup escape inside genuine snap scope
xdg_check=$(in_container_root '
    [ -L /usr/bin/xdg-open ] && [ "$(readlink /usr/bin/xdg-open)" = "/usr/local/bin/xdg-open" ] || exit 1
    [ -x /usr/local/bin/xdg-open ] && head -n 1 /usr/local/bin/xdg-open | grep -q "^#!" || exit 2
    [ -x /usr/bin/flatpak-xdg-open ] && ! head -c 2 /usr/bin/flatpak-xdg-open | grep -q "^#!" || exit 3
    echo "XDG_FILES_OK"
' 2>&1 || true)
assert_contains "$xdg_check" "XDG_FILES_OK" "/usr/local/bin/xdg-open wrapper and ELF /usr/bin/flatpak-xdg-open are intact"

portal_snap=""
for s in gh btop cmake rustup; do
    if in_container_root "snap list $s >/dev/null 2>&1"; then
        portal_snap="$s"
        break
    fi
done

if [ -n "$portal_snap" ]; then
    # Verify cgroup escape inside genuine snap scope without launching a browser window:
    # 1) Calling wrapper with --help must succeed cleanly without touching portal
    xdg_help=$(in_container_user "snap run --shell '$portal_snap' -c '/usr/local/bin/xdg-open --help'" 2>&1 || true)
    assert_contains "$xdg_help" "flatpak-xdg-open" "/usr/local/bin/xdg-open --help works inside snap scope '$portal_snap'"

    # 2) Execute the wrapper's exact cgroup-migration script in a subshell inside the snap scope and check resulting cgroup
    escape_cg=$(in_container_user "snap run --shell '$portal_snap' -c '
        sed \"s|exec /usr/bin/flatpak-xdg-open.*|cat /proc/self/cgroup; exit 0|\" /usr/local/bin/xdg-open > /tmp/.test-xdg-escape.sh
        trap \"rm -f /tmp/.test-xdg-escape.sh\" EXIT
        chmod +x /tmp/.test-xdg-escape.sh
        echo \"BEFORE=\$(cat /proc/self/cgroup)\"
        echo \"AFTER=\$(/tmp/.test-xdg-escape.sh https://example.com)\"
    '" 2>&1 || true)
    assert_contains "$escape_cg" "BEFORE=0::/" "Snap scope cgroup captured before escape"
    assert_contains "$escape_cg" "/snap.$portal_snap." "Process starts inside /snap.$portal_snap. cgroup"
    assert_contains "$escape_cg" "portal-client" "xdg-open wrapper escapes snap cgroup into portal-client before calling portal"
else
    skip_test "No snaps installed to test real snap cgroup escape for xdg-open"
fi

# 3b. flatpak-spawn --host wrapper (/mnt/host CWD & --directory translation)
assert_cmd "flatpak-spawn wrapper installed at /usr/local/bin/flatpak-spawn" \
    in_container_root "test -x /usr/local/bin/flatpak-spawn && test -x /usr/bin/flatpak-spawn"
assert_cmd "flatpak-spawn --help passes through cleanly" \
    in_container_user "flatpak-spawn --help >/dev/null"

fspawn_host_home=$(in_container_user "cd '/mnt/host/home/$HOST_USER' && flatpak-spawn --host pwd" 2>&1 || true)
assert_eq "$fspawn_host_home" "/var/home/$HOST_USER" "flatpak-spawn --host in /mnt/host/home/$HOST_USER translates CWD to host home"

fspawn_root=$(in_container_user "cd /mnt/host && flatpak-spawn --host pwd" 2>&1 || true)
assert_eq "$fspawn_root" "/" "flatpak-spawn --host in /mnt/host translates CWD to host /"

fspawn_sym=$(in_container_user "
    lnk=\"/tmp/.fsb_fspawn_lnk_\$\$\"
    ln -s \"/mnt/host/var/home/$HOST_USER\" \"\$lnk\"
    out=\$(cd \"\$lnk\" && flatpak-spawn --host pwd 2>&1) || true
    rm -f \"\$lnk\"
    printf '%s\n' \"\$out\"
" 2>&1 || true)
assert_eq "$fspawn_sym" "/var/home/$HOST_USER" "flatpak-spawn --host resolves symlinks into /mnt/host cleanly"

fspawn_ctronly=$(in_container_user "
    d=\"/tmp/.fsb_fspawn_only_\$\$\"
    mkdir -p \"\$d\"
    out=\$(cd \"\$d\" && flatpak-spawn --host pwd 2>&1) || true
    rmdir \"\$d\"
    printf '%s\n' \"\$out\"
" 2>&1 || true)
assert_eq "$fspawn_ctronly" "/var/home/$HOST_USER" "flatpak-spawn --host falls back cleanly from container-only CWD"

fspawn_eq=$(in_container_user "flatpak-spawn --host --directory=/mnt/host/home/$HOST_USER pwd" 2>&1 || true)
assert_eq "$fspawn_eq" "/var/home/$HOST_USER" "flatpak-spawn translates explicit --directory=/mnt/host/..."

fspawn_sp=$(in_container_user "flatpak-spawn --host --directory /mnt/host/home/$HOST_USER pwd" 2>&1 || true)
assert_eq "$fspawn_sp" "/var/home/$HOST_USER" "flatpak-spawn translates space-separated --directory /mnt/host/..."

fspawn_arg=$(in_container_user "cd '/mnt/host/home/$HOST_USER' && flatpak-spawn --host printf '%s\n' --directory=/mnt/host/literal" 2>&1 || true)
assert_eq "$fspawn_arg" "--directory=/mnt/host/literal" "flatpak-spawn stops option rewriting after COMMAND boundary"

# 4. host-env wrapper & reversible mount overlay test
assert_cmd "host-env --help exits 0" as_host_user "host-env --help >/dev/null"
assert_cmd "host-env --status exits 0" as_host_user "host-env --status >/dev/null"

henv_out=$(as_host_user "host-env --home env" 2>/dev/null || true)
assert_contains "$henv_out" "HOME=/mnt/host/home/$HOST_USER" "host-env --home redirects HOME to /mnt/host/home/$HOST_USER"
assert_contains "$henv_out" "XDG_DATA_DIRS=/mnt/host/usr/share" "host-env exports host XDG_DATA_DIRS"

was_mounted=$(in_container_root "[ -f /run/.host-env-mounted ] && echo 1 || echo 0")
if [ "$was_mounted" -eq 0 ]; then
    trap 'as_host_user "host-env --revert >/dev/null 2>&1 || true"' EXIT
    assert_cmd "host-env --mount applies overlays" as_host_user "host-env --mount >/dev/null"
    mounted_st=$(as_host_user "host-env --status" 2>&1 || true)
    assert_contains "$mounted_st" "[MOUNTED]" "host-env --status shows active mount overlays"
    assert_cmd "host-env --revert cleanly unmounts overlays" as_host_user "host-env --revert >/dev/null"
    reverted_st=$(as_host_user "host-env --status" 2>&1 || true)
    assert_contains "$reverted_st" "Total active overlays: 0 /" "host-env --revert restores 0 active overlays"
    trap - EXIT
else
    skip_test "host-env --mount/--revert cycle skipped (overlays already active prior to test)"
fi

# 5. snap-host-bridge scenario script test (reversible dummy snap socket bridge)
bridge_script="$REPO_DIR/scripts/scenarios/snap-host-bridge.sh"
assert_cmd "snap-host-bridge.sh --help exits 0" as_host_user "bash '$bridge_script' --help >/dev/null"
assert_cmd "snap-host-bridge.sh --status exits 0" as_host_user "bash '$bridge_script' --status >/dev/null"

trap 'as_host_user "bash '\''$bridge_script'\'' --revert _fsb_test_snap >/dev/null 2>&1 || true"' EXIT
assert_cmd "snap-host-bridge.sh --apply creates reversible bridge" \
    as_host_user "bash '$bridge_script' --apply _fsb_test_snap >/dev/null"
bridge_st=$(as_host_user "bash '$bridge_script' --status" 2>&1 || true)
assert_contains "$bridge_st" "snap._fsb_test_snap" "snap-host-bridge --status reports test bridge"
assert_cmd "snap-host-bridge.sh --revert removes test bridge cleanly" \
    as_host_user "bash '$bridge_script' --revert _fsb_test_snap >/dev/null"
trap - EXIT

if in_container_root "test -d '/run/user/$HOST_UID/snap._fsb_test_snap'"; then
    fail_test "snap-host-bridge --revert left /run/user/$HOST_UID/snap._fsb_test_snap behind"
else
    pass_test "snap-host-bridge --revert left zero residual bridge directories"
fi

suite_summary
