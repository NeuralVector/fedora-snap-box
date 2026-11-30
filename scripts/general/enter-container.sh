#!/bin/bash
# ==============================================================================
# enter-container.sh - Enter or execute commands inside the Fedora snap container
#                      without sudo via the Podman system socket
# ==============================================================================
set -euo pipefail

CONF_FILE="/etc/fedora-snap-box.conf"
DEFAULT_CONTAINER="fedora-snap-box"
DEFAULT_USER="${USER:-anish}"

if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi

CONTAINER="${CONTAINER_NAME:-$DEFAULT_CONTAINER}"
SOCKET="unix:///run/podman/podman.sock"
TARGET_USER="${CONTAINER_USER:-$DEFAULT_USER}"

usage() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS] [COMMAND [ARGS...]]

Enter or execute commands inside the Fedora snap container without sudo
via the Podman system socket. Automatically starts the container on demand.

Options:
  --status                     Show container running/stopped status
  --stop                       Stop the container cleanly
  -h, --help                   Display this help message

Usage modes:
  $(basename "$0")                     Open an interactive login shell inside the container
  $(basename "$0") COMMAND [ARGS...]   Execute a command inside the container

Environment variables:
  CONTAINER_USER               Target container user (default: ${DEFAULT_USER})
  CONTAINER_NAME               Target container name (default: ${CONTAINER})

Examples:
  $(basename "$0")
  $(basename "$0") snap list
  $(basename "$0") gh auth login
  $(basename "$0") --status
  $(basename "$0") --stop
EOF
    exit 0
}

case "${1:-}" in
    -h|--help)
        usage
        ;;
    --status)
        status=$(podman --remote --url "$SOCKET" inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null || echo "missing")
        echo "Container '$CONTAINER': $status"
        exit 0
        ;;
    --stop)
        status=$(podman --remote --url "$SOCKET" inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null || true)
        if [ "$status" = "running" ]; then
            podman --remote --url "$SOCKET" stop "$CONTAINER" >/dev/null
            echo "Stopped '$CONTAINER'."
        else
            echo "Container '$CONTAINER' is not running (${status:-missing})."
        fi
        exit 0
        ;;
esac

# Auto-start container on demand if stopped
status=$(podman --remote --url "$SOCKET" inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null || true)
if [ -z "$status" ]; then
    echo "Error: Container '$CONTAINER' does not exist or socket '$SOCKET' is inaccessible." >&2
    exit 1
fi
if [ "$status" != "running" ]; then
    podman --remote --url "$SOCKET" start "$CONTAINER" >/dev/null
    # Wait briefly for container-init to bring up snapd socket on cold start
    podman --remote --url "$SOCKET" exec "$CONTAINER" bash -c '
        for _ in $(seq 1 30); do
            [ -S /run/snapd.socket ] && break
            sleep 0.1
        done
    ' 2>/dev/null || true
fi

TTY_FLAG=""
[ -t 0 ] && [ -t 1 ] && TTY_FLAG="-t"

WORKDIR="/home/$TARGET_USER"
[ "$TARGET_USER" = "root" ] && WORKDIR="/root"

TARGET_UID=$(podman --remote --url "$SOCKET" exec "$CONTAINER" id -u "$TARGET_USER" 2>/dev/null || echo 1000)

ENV_ARGS=(
    -e "LANG=C.UTF-8"
    -e "LC_ALL=C.UTF-8"
    -e "XDG_RUNTIME_DIR=/run/user/$TARGET_UID"
)
[ -n "${TERM:-}" ] && ENV_ARGS+=(-e "TERM=$TERM")
[ -n "${COLORTERM:-}" ] && ENV_ARGS+=(-e "COLORTERM=$COLORTERM")
[ -n "${WAYLAND_DISPLAY:-}" ] && ENV_ARGS+=(-e "WAYLAND_DISPLAY=$WAYLAND_DISPLAY")
if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
    ENV_ARGS+=(-e "DBUS_SESSION_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS")
elif [ -S "/run/user/$TARGET_UID/bus" ]; then
    ENV_ARGS+=(-e "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$TARGET_UID/bus")
fi

if [ $# -eq 0 ]; then
    exec podman --remote --url "$SOCKET" exec -i $TTY_FLAG \
        --user "$TARGET_USER" \
        --workdir "$WORKDIR" \
        "${ENV_ARGS[@]}" \
        "$CONTAINER" bash -l
else
    exec podman --remote --url "$SOCKET" exec -i $TTY_FLAG \
        --user "$TARGET_USER" \
        --workdir "$WORKDIR" \
        "${ENV_ARGS[@]}" \
        -e "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/snap/bin:/var/lib/snapd/snap/bin" \
        "$CONTAINER" "$@"
fi
