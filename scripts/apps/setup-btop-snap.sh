#!/bin/bash
# ==============================================================================
# setup-btop-snap.sh - Application-dedicated setup & revert script for btop snap
#
# Installs the strict btop snap and connects the four host telemetry plugs
# required for full host process, memory, mount, and hardware visibility.
#
# Usage:
#   ./setup-btop-snap.sh [--apply]   # Install btop snap & connect plugs
#   ./setup-btop-snap.sh --status    # Show btop snap & interface connections
#   ./setup-btop-snap.sh --undo      # Disconnect interfaces & remove btop snap
# ==============================================================================
set -euo pipefail

CONF_FILE="/etc/fedora-snap-box.conf"
if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi

CONTAINER_NAME="${CONTAINER_NAME:-fedora-snap-box}"
ACTION="${1:-apply}"

if [ -d "/mnt/host" ]; then
    IS_INSIDE_CONTAINER=1
else
    IS_INSIDE_CONTAINER=0
fi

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
            $pod_cmd start "$CONTAINER_NAME" >/dev/null
        fi
        $pod_cmd exec "$CONTAINER_NAME" bash -c "$cmd"
    fi
}

PLUGS=(
    "btop:system-observe"
    "btop:mount-observe"
    "btop:hardware-observe"
    "btop:network-observe"
    "btop:process-control"
)

apply_btop() {
    echo "[*] Installing btop snap and connecting telemetry interfaces..."
    run_in_container_root "
        set -euo pipefail
        if ! snap list btop >/dev/null 2>&1; then
            snap install btop
        else
            echo '    * btop snap already installed.'
        fi
        for plug in ${PLUGS[*]}; do
            snap connect \"\$plug\"
            echo \"    + Connected \$plug\"
        done
    "
    echo "[+] btop snap setup complete."
}

undo_btop() {
    echo "[*] Removing btop snap and disconnecting interfaces..."
    run_in_container_root "
        if snap list btop >/dev/null 2>&1; then
            for plug in ${PLUGS[*]}; do
                snap disconnect \"\$plug\" 2>/dev/null || true
            done
            snap remove --purge btop
            echo '    - Purged btop snap.'
        else
            echo '    * btop snap is not installed.'
        fi
    "
    echo "[+] btop snap reverted cleanly."
}

status_btop() {
    echo "=== btop Snap Status ($CONTAINER_NAME) ==="
    run_in_container_root "
        if snap list btop 2>/dev/null; then
            echo ''
            snap connections btop
        else
            echo '  btop snap is not installed.'
        fi
    "
}

case "$ACTION" in
    --apply|apply)      apply_btop ;;
    --undo|--revert|undo|revert) undo_btop ;;
    --status|status)    status_btop ;;
    -h|--help)          grep -E "^# (Usage:|  )" "$0" | sed 's/^# //' ;;
    *) echo "Usage: $0 [--apply | --status | --undo]" >&2; exit 1 ;;
esac
