#!/bin/bash
# ==============================================================================
# snap-host-bridge.sh - Scenario-dedicated helper to bridge host D-Bus,
#                       systemd --user sockets, and desktop configs into a
#                       specific strict snap sandbox
#
# Usage:
#   # 1. Ephemeral execution (auto-cleans on exit via trap):
#   snap-host-bridge.sh <snap-name> <command...>
#
#   # 2. Explicit persistent toggle (100% revertable):
#   snap-host-bridge.sh --apply <snap-name>
#   snap-host-bridge.sh --revert [snap-name]
#   snap-host-bridge.sh --status
# ==============================================================================
set -euo pipefail

CONF_FILE="/etc/fedora-snap-box.conf"
if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi

CONTAINER_NAME="${CONTAINER_NAME:-fedora-snap-box}"

if [ -d "/mnt/host" ]; then
    IS_INSIDE_CONTAINER=1
else
    IS_INSIDE_CONTAINER=0
fi

if [ "$IS_INSIDE_CONTAINER" -eq 1 ]; then
    HOST_USER="${HOST_USER:-$(id -un)}"
    HOST_UID="${HOST_UID:-$(id -u)}"
    if [ "$HOST_UID" -eq 0 ]; then
        if [ -n "${SUDO_USER:-}" ]; then
            HOST_USER="$SUDO_USER"
            HOST_UID=$(id -u "$HOST_USER")
        else
            HOST_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd 2>/dev/null || echo anish)
            HOST_UID=$(id -u "$HOST_USER" 2>/dev/null || echo 1000)
        fi
    fi
else
    if [ -z "${HOST_UID:-}" ] || [ "${HOST_UID:-0}" -eq 0 ]; then
        HOST_USER="${SUDO_USER:-$(logname 2>/dev/null || id -un 1000 2>/dev/null || echo anish)}"
        HOST_UID=$(id -u "$HOST_USER" 2>/dev/null || echo 1000)
    else
        HOST_USER="${HOST_USER:-$(id -un "$HOST_UID" 2>/dev/null || echo anish)}"
    fi
fi

CONTAINER_USER="${CONTAINER_USER:-${DEFAULT_USER:-$HOST_USER}}"

run_in_container_root() {
    local cmd="$1"
    if [ "$IS_INSIDE_CONTAINER" -eq 1 ]; then
        if [ "$(id -u)" -eq 0 ]; then
            bash -c "$cmd"
        else
            sudo bash -c "$cmd"
        fi
    else
        local pod_cmd="podman"
        [ "$(id -u)" -ne 0 ] && pod_cmd="podman --remote --url unix:///run/podman/podman.sock"
        local status
        status=$($pod_cmd inspect "$CONTAINER_NAME" --format '{{.State.Status}}' 2>/dev/null || true)
        if [ "$status" != "running" ]; then
            $pod_cmd start "$CONTAINER_NAME" >/dev/null 2>&1 || true
        fi
        $pod_cmd exec "$CONTAINER_NAME" bash -c "$cmd"
    fi
}

apply_snap_bridge() {
    local snap_name="${1:-}"
    if [ -z "$snap_name" ]; then
        echo "Error: Snap name required (e.g. $0 --apply uvenv_dev)" >&2
        exit 1
    fi

    echo "[*] Bridging host user session & desktop configs for snap '$snap_name'..."
    run_in_container_root "
        mkdir -p '/run/user/$HOST_UID/snap.$snap_name'
        chown -R '$HOST_UID:$HOST_UID' '/run/user/$HOST_UID/snap.$snap_name'

        if [ -e '/mnt/host/run/user/$HOST_UID/bus' ]; then
            ln -sf '/mnt/host/run/user/$HOST_UID/bus' '/run/user/$HOST_UID/snap.$snap_name/bus'
            echo '    + Linked bus socket'
        fi
        if [ -d '/mnt/host/run/user/$HOST_UID/systemd' ]; then
            ln -sf '/mnt/host/run/user/$HOST_UID/systemd' '/run/user/$HOST_UID/snap.$snap_name/systemd'
            echo '    + Linked systemd user sockets'
        fi

        snap_home='/home/$CONTAINER_USER/snap/$snap_name/current'
        if [ -e \"\$snap_home\" ]; then
            mkdir -p \"\$snap_home/.config/systemd\" \"\$snap_home/.local/share\"
            if [ -d '/mnt/host/home/$HOST_USER/.config/autostart' ]; then
                ln -sf '/mnt/host/home/$HOST_USER/.config/autostart' \"\$snap_home/.config/autostart\"
            fi
            if [ -d '/mnt/host/home/$HOST_USER/.local/share/applications' ]; then
                ln -sf '/mnt/host/home/$HOST_USER/.local/share/applications' \"\$snap_home/.local/share/applications\"
            fi
            if [ -d '/mnt/host/home/$HOST_USER/.config/systemd/user' ]; then
                ln -sf '/mnt/host/home/$HOST_USER/.config/systemd/user' \"\$snap_home/.config/systemd/user\"
            fi
            chown -R '$HOST_UID:$HOST_UID' \"\$snap_home/.config\" \"\$snap_home/.local\" 2>/dev/null || true
        fi
    "
    echo "[+] Host bridge active for snap '$snap_name'."
}

revert_snap_bridge() {
    local snap_name="${1:-}"
    if [ -n "$snap_name" ]; then
        echo "[*] Reverting host bridge for snap '$snap_name'..."
        run_in_container_root "
            rm -f '/run/user/$HOST_UID/snap.$snap_name/bus' '/run/user/$HOST_UID/snap.$snap_name/systemd' 2>/dev/null || true
            rmdir '/run/user/$HOST_UID/snap.$snap_name' 2>/dev/null || true
            snap_home='/home/$CONTAINER_USER/snap/$snap_name/current'
            if [ -e \"\$snap_home\" ]; then
                [ -L \"\$snap_home/.config/autostart\" ] && rm -f \"\$snap_home/.config/autostart\" || true
                [ -L \"\$snap_home/.local/share/applications\" ] && rm -f \"\$snap_home/.local/share/applications\" || true
                [ -L \"\$snap_home/.config/systemd/user\" ] && rm -f \"\$snap_home/.config/systemd/user\" || true
                rmdir \"\$snap_home/.local/share\" \"\$snap_home/.local\" \"\$snap_home/.config/systemd\" 2>/dev/null || true
            fi
        "
        echo "[+] Reverted bridge for '$snap_name'."
    else
        echo "[*] Reverting all snap host bridges..."
        run_in_container_root "
            for d in /run/user/$HOST_UID/snap.*; do
                [ -d \"\$d\" ] || continue
                rm -f \"\$d/bus\" \"\$d/systemd\" 2>/dev/null || true
                rmdir \"\$d\" 2>/dev/null || true
            done
            for d in /home/$CONTAINER_USER/snap/*; do
                [ -d \"\$d\" ] || continue
                for rev in \"\$d\"/*; do
                    [ -d \"\$rev\" ] || continue
                    [ -L \"\$rev/.config/autostart\" ] && rm -f \"\$rev/.config/autostart\" || true
                    [ -L \"\$rev/.local/share/applications\" ] && rm -f \"\$rev/.local/share/applications\" || true
                    [ -L \"\$rev/.config/systemd/user\" ] && rm -f \"\$rev/.config/systemd/user\" || true
                    rmdir \"\$rev/.local/share\" \"\$rev/.local\" \"\$rev/.config/systemd\" 2>/dev/null || true
                done
            done
        "
        echo "[+] All snap host bridges reverted."
    fi
}

check_status() {
    echo "=== Snap Host Bridge Status ($CONTAINER_NAME) ==="
    run_in_container_root "
        found=0
        for d in /run/user/$HOST_UID/snap.*; do
            if [ -e \"\$d/bus\" ] || [ -e \"\$d/systemd\" ]; then
                echo '  [ACTIVE SOCKETS] '\"\$d\"
                found=1
            fi
        done
        for d in /home/$CONTAINER_USER/snap/*; do
            [ -d \"\$d\" ] || continue
            for rev in \"\$d\"/*; do
                if [ -L \"\$rev/.config/autostart\" ] || [ -L \"\$rev/.local/share/applications\" ]; then
                    echo '  [ACTIVE CONFIGS] '\"\$rev\"
                    found=1
                fi
            done
        done
        [ \$found -eq 0 ] && echo '  No active snap bridges (isolation intact).'
    "
}

case "${1:-}" in
    --apply|--bridge)       apply_snap_bridge "${2:-}"; exit 0 ;;
    --revert|--undo)        revert_snap_bridge "${2:-}"; exit 0 ;;
    --status)               check_status; exit 0 ;;
    -h|--help)              grep -E "^# (Usage:|  )" "$0" | sed 's/^# //'; exit 0 ;;
esac

if [ $# -lt 2 ]; then
    echo "Usage: $0 <snap-name> <command...> | --apply <snap> | --revert [snap] | --status" >&2
    exit 1
fi

SNAP_NAME="$1"
shift

if [ "$IS_INSIDE_CONTAINER" -eq 1 ]; then
    apply_snap_bridge "$SNAP_NAME" >/dev/null
    trap 'revert_snap_bridge "$SNAP_NAME" >/dev/null' EXIT INT TERM
    "$@"
    ret=$?
    revert_snap_bridge "$SNAP_NAME" >/dev/null
    trap - EXIT INT TERM
    exit $ret
else
    exec podman --remote --url unix:///run/podman/podman.sock exec -it \
        --user "$CONTAINER_USER" "$CONTAINER_NAME" \
        bash -c '
            exec "/mnt/host'"$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"'" "$@"
        ' _ "$SNAP_NAME" "$@"
fi
