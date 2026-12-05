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

# 1b. enter-container host UID/GID matching & missing-user creation prompt
if [ "$(id -u)" -eq 0 ]; then
    root_entry=$(enter-container bash -c 'printf "%s:%s:%s\n" "$(id -u)" "$(id -g)" "$HOME"' 2>/dev/null || true)
    assert_eq "$root_entry" "0:0:/root" "enter-container executed as host root enters container as UID 0 GID 0"

    override_user_uid=$(CONTAINER_USER="$HOST_USER" enter-container id -u 2>/dev/null || true)
    assert_eq "$override_user_uid" "$HOST_UID" "CONTAINER_USER=$HOST_USER overrides root caller UID"
fi

host_entry=$(as_host_user 'enter-container bash -c "printf \"%s:%s\n\" \"\$(id -u)\" \"\$(id -g)\""' 2>/dev/null || true)
assert_eq "$host_entry" "$HOST_UID:$HOST_GID" "enter-container executed as $HOST_USER enters container with matching $HOST_UID:$HOST_GID"

override_root_uid=$(as_host_user 'CONTAINER_USER=root enter-container id -u' 2>/dev/null || true)
assert_eq "$override_root_uid" "0" "CONTAINER_USER=root overrides non-root caller UID"

piped_echo=$(as_host_user 'printf "piped-ok\n" | enter-container cat' 2>/dev/null || true)
assert_eq "$piped_echo" "piped-ok" "enter-container preserves stdin pipe for existing container users"

# 1c. enter-container translates host-only executable paths to /mnt/host/...
host_cmd_file="/home/$HOST_USER/.fsb_host_cmd_test_$$.sh"
cleanup_host_cmd_test() { rm -f "$host_cmd_file"; }
trap cleanup_host_cmd_test EXIT
cat << 'EHOSTCMD' > "$host_cmd_file"
#!/bin/bash
printf "HOST_CMD_OK|%s|%s\n" "$0" "$(pwd)"
EHOSTCMD
chmod 0755 "$host_cmd_file"
[ "$(id -u)" -eq 0 ] && chown "$HOST_UID:$HOST_GID" "$host_cmd_file"

abs_host_out=$(as_host_user "enter-container '$host_cmd_file'" 2>/dev/null || true)
assert_contains "$abs_host_out" "HOST_CMD_OK|/mnt/host$host_cmd_file|" "enter-container translates host absolute executable path to /mnt/host"

rel_host_out=$(as_host_user "cd '/home/$HOST_USER' && enter-container './$(basename "$host_cmd_file")'" 2>/dev/null || true)
assert_contains "$rel_host_out" "|/mnt/host/var/home/$HOST_USER" "enter-container translates relative ./executable to /mnt/host workdir"
assert_contains "$rel_host_out" "$(basename "$host_cmd_file")" "enter-container executes relative ./executable from host workdir"

ctr_bin_check=$(as_host_user "enter-container /usr/bin/bash -c 'test -f /etc/snap-container-env && echo CTR_OK'" 2>/dev/null || true)
assert_eq "$ctr_bin_check" "CTR_OK" "enter-container leaves container-native absolute binaries untouched"

cleanup_host_cmd_test
trap - EXIT

decline_rc=0
decline_out=$(printf 'n\n' | CONTAINER_USER=62998:62998 enter-container id 2>&1) || decline_rc=$?
assert_contains "$decline_out" "does not exist in container" "enter-container prompts when container UID/GID is missing"
if [ "$decline_rc" -ne 0 ] && ! in_container_root "getent passwd 62998 >/dev/null 2>&1"; then
    pass_test "enter-container aborts without creating declined user 62998"
else
    fail_test "enter-container aborts without creating declined user 62998 (rc=$decline_rc)"
fi

eof_rc=0
CONTAINER_USER=62998:62998 enter-container id </dev/null >/dev/null 2>&1 || eof_rc=$?
if [ "$eof_rc" -ne 0 ] && ! in_container_root "getent passwd 62998 >/dev/null 2>&1"; then
    pass_test "enter-container aborts cleanly on EOF without creating user 62998"
else
    fail_test "enter-container aborts cleanly on EOF without creating user 62998 (rc=$eof_rc)"
fi

cleanup_test_user_62997() {
    in_container_root 'userdel -r host-62997 >/dev/null 2>&1 || true; groupdel host-62997 >/dev/null 2>&1 || true; rm -rf /home/host-62997 /run/user/62997' >/dev/null 2>&1 || true
}
trap cleanup_test_user_62997 EXIT
accept_out=$(printf 'y\n' | CONTAINER_USER=62997:62997 enter-container bash -c 'printf "%s:%s:%s\n" "$(id -u)" "$(id -g)" "$HOME"' 2>/dev/null || true)
assert_eq "$accept_out" "62997:62997:/home/host-62997" "enter-container creates missing UID:GID user on prompt confirmation and enters as it"
cleanup_test_user_62997
trap - EXIT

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
    share_owner=$(in_container_root "stat -c '%u' '/home/$TARGET_USER/.local/share' 2>/dev/null || echo '$HOST_UID'")
    assert_eq "$share_owner" "$HOST_UID" "host-env leaves ~/.local/share owned by container user (not root)"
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

# 6. setup-ssh scenario script test (standalone loopback OpenSSH helper on port 2222)
ssh_script="$REPO_DIR/scripts/scenarios/setup-ssh.sh"
assert_cmd "setup-ssh.sh --help exits 0" as_host_user "bash '$ssh_script' --help >/dev/null"
assert_cmd "setup-ssh.sh --status exits 0" as_host_user "bash '$ssh_script' --status >/dev/null"

has_openssh_srv=$(in_container_root "rpm -q openssh-server >/dev/null 2>&1 && echo 1 || echo 0")
if [ "$has_openssh_srv" -eq 1 ] || [ "${WITH_EPHEMERAL_DNF:-false}" = "true" ]; then
    ssh_was_enabled=$(in_container_root "[ -f /etc/ssh/sshd_config.snap-box ] && echo 1 || echo 0")
    restore_ssh_state() {
        if [ "$ssh_was_enabled" -eq 1 ]; then
            as_host_user "bash '$ssh_script' --apply >/dev/null 2>&1 || true"
        else
            as_host_user "bash '$ssh_script' --revert >/dev/null 2>&1 || true"
        fi
    }
    trap restore_ssh_state EXIT

    assert_cmd "setup-ssh.sh --apply configures standalone container sshd and host ~/.ssh" \
        as_host_user "bash '$ssh_script' --apply >/dev/null"
    ssh_st=$(as_host_user "bash '$ssh_script' --status" 2>&1 || true)
    assert_contains "$ssh_st" "sshd running   : yes" "setup-ssh --status reports running container sshd"
    assert_contains "$ssh_st" "configured" "setup-ssh --status reports host SSH config"
    assert_cmd "setup-ssh listens on loopback port 2222 by default" \
        in_container_root "grep -q '^Port 2222$' /etc/ssh/sshd_config.snap-box"

    ssh_probe=$(as_host_user "ssh -o ConnectTimeout=5 '$CONTAINER_NAME' 'printf \"%s|%s|%s|%s\n\" \"\$(id -u)\" \"\$(id -g)\" \"\$XDG_RUNTIME_DIR\" \"\$PATH\"'" 2>/dev/null || true)
    assert_contains "$ssh_probe" "$HOST_UID|$HOST_GID|/run/user/$HOST_UID|" "ssh '$CONTAINER_NAME' logs in as matching UID:GID with XDG_RUNTIME_DIR"
    assert_contains "$ssh_probe" "/snap/bin" "ssh '$CONTAINER_NAME' includes /snap/bin in PATH"

    sftp_out=$(as_host_user "echo 'pwd' | sftp -b - '$CONTAINER_NAME' 2>&1" || true)
    assert_contains "$sftp_out" "Remote working directory:" "sftp '$CONTAINER_NAME' subsystem works cleanly"

    assert_cmd "setup-ssh.sh --revert cleanly removes SSH config and stops sshd" \
        as_host_user "bash '$ssh_script' --revert >/dev/null"
    ssh_reverted_st=$(as_host_user "bash '$ssh_script' --status" 2>&1 || true)
    assert_contains "$ssh_reverted_st" "sshd running   : no" "setup-ssh --revert stops container sshd"
    assert_contains "$ssh_reverted_st" "not configured" "setup-ssh --revert cleans host SSH config"

    restore_ssh_state
    trap - EXIT
else
    skip_test "setup-ssh live apply/connect test skipped (openssh-server not preinstalled; pass --with-dnf)"
fi

suite_summary
