#!/bin/bash
# ==============================================================================
# host-env.sh - General helper to run container commands with host session env
#               or toggle 100% revertable host desktop/systemd mount overlays
#
# Usage:
#   # 1. Ephemeral execution (environment variables only, zero mounts):
#   host-env.sh                        # Interactive shell with host session env
#   host-env.sh <command...>           # Run command with host D-Bus / Wayland / XDG
#   host-env.sh --home <command...>    # Also point $HOME to /mnt/host/home/$HOST_USER
#
#   # 2. Transparent mount overlay (100% revertable):
#   host-env.sh --mount                # Bind-mount host desktop/systemd paths
#   host-env.sh --revert               # Unmount overlays and remove socket links
#   host-env.sh --status               # Check current overlay status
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

# Resolve non-root user & UID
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

MOUNTS=(
    "/mnt/host/etc/xdg/autostart:/etc/xdg/autostart"
    "/mnt/host/usr/share/applications:/usr/share/applications"
    "/mnt/host/usr/lib/systemd/user:/usr/lib/systemd/user"
    "/mnt/host/home/$HOST_USER/.config/autostart:/home/$CONTAINER_USER/.config/autostart"
    "/mnt/host/home/$HOST_USER/.local/share/applications:/home/$CONTAINER_USER/.local/share/applications"
    "/mnt/host/home/$HOST_USER/.config/systemd/user:/home/$CONTAINER_USER/.config/systemd/user"
)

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
        if [ "$(id -u)" -ne 0 ]; then
            pod_cmd="podman --remote --url unix:///run/podman/podman.sock"
        fi
        local status
        status=$($pod_cmd inspect "$CONTAINER_NAME" --format '{{.State.Status}}' 2>/dev/null || true)
        if [ "$status" != "running" ]; then
            $pod_cmd start "$CONTAINER_NAME" >/dev/null 2>&1 || true
        fi
        $pod_cmd exec "$CONTAINER_NAME" bash -c "$cmd"
    fi
}

mount_host_paths() {
    echo "[*] Overlaying host desktop & user-systemd paths into '$CONTAINER_NAME'..."
    for pair in "${MOUNTS[@]}"; do
        local src="${pair%%:*}"
        local dst="${pair##*:}"
        run_in_container_root "
            if [ -d '$src' ]; then
                if [[ '$dst' == '/home/$CONTAINER_USER/'* ]]; then
                    c_uid=\$(id -u '$CONTAINER_USER')
                    c_gid=\$(id -g '$CONTAINER_USER')
                    cur='/home/$CONTAINER_USER'
                    rel='${dst#/home/$CONTAINER_USER/}'
                    IFS='/' read -ra parts <<< \"\$rel\"
                    for part in \"\${parts[@]}\"; do
                        cur=\"\$cur/\$part\"
                        [ -d \"\$cur\" ] || install -d -m 0755 -o \"\$c_uid\" -g \"\$c_gid\" \"\$cur\"
                    done
                else
                    mkdir -p '$dst'
                fi
                if ! mountpoint -q '$dst'; then
                    mount --bind '$src' '$dst'
                    echo '    + Mounted $src -> $dst'
                fi
            fi
        "
    done

    run_in_container_root "
        mkdir -p '/run/user/$HOST_UID'
        chown '$HOST_UID:$HOST_UID' '/run/user/$HOST_UID'
        chmod 0700 '/run/user/$HOST_UID'
        if [ -e '/mnt/host/run/user/$HOST_UID/bus' ] && [ ! -e '/run/user/$HOST_UID/bus' ]; then
            ln -sf '/mnt/host/run/user/$HOST_UID/bus' '/run/user/$HOST_UID/bus'
            echo '    + Linked /run/user/$HOST_UID/bus'
        fi
        if [ -d '/mnt/host/run/user/$HOST_UID/systemd' ] && [ ! -d '/run/user/$HOST_UID/systemd' ]; then
            ln -sf '/mnt/host/run/user/$HOST_UID/systemd' '/run/user/$HOST_UID/systemd'
            echo '    + Linked /run/user/$HOST_UID/systemd'
        fi
    "
    run_in_container_root "touch /run/.host-env-mounted"
    echo "[+] Host environment mount overlay active."
}

revert_host_paths() {
    echo "[*] Reverting host mount overlays in '$CONTAINER_NAME'..."
    for pair in "${MOUNTS[@]}"; do
        local dst="${pair##*:}"
        run_in_container_root "
            if mountpoint -q '$dst' 2>/dev/null; then
                umount '$dst'
                echo '    - Unmounted $dst'
            fi
        "
    done

    run_in_container_root "
        if [ -L '/run/user/$HOST_UID/bus' ]; then
            rm -f '/run/user/$HOST_UID/bus'
            echo '    - Removed /run/user/$HOST_UID/bus link'
        fi
        if [ -L '/run/user/$HOST_UID/systemd' ]; then
            rm -f '/run/user/$HOST_UID/systemd'
            echo '    - Removed /run/user/$HOST_UID/systemd link'
        fi
        rm -f /run/.host-env-mounted
    "
    echo "[+] Host mount overlays reverted cleanly."
}

check_status() {
    echo "=== Host Environment Mount Status ($CONTAINER_NAME) ==="
    local count=0
    for pair in "${MOUNTS[@]}"; do
        local dst="${pair##*:}"
        local is_mounted=0
        if [ "$IS_INSIDE_CONTAINER" -eq 1 ]; then
            mountpoint -q "$dst" 2>/dev/null && is_mounted=1 || true
        else
            run_in_container_root "mountpoint -q '$dst' 2>/dev/null" && is_mounted=1 || true
        fi
        if [ "$is_mounted" -eq 1 ]; then
            echo "  [MOUNTED]   $dst"
            count=$((count + 1))
        else
            echo "  [UNMOUNTED] $dst"
        fi
    done
    echo "Total active overlays: $count / ${#MOUNTS[@]}"
}

ACTION=""
USE_HOST_HOME=0

while [ $# -gt 0 ]; do
    case "$1" in
        --home)
            USE_HOST_HOME=1
            shift
            ;;
        --mount|--apply)
            ACTION="mount"
            shift
            ;;
        --revert|--undo|--unmount)
            ACTION="revert"
            shift
            ;;
        --status)
            ACTION="status"
            shift
            ;;
        -h|--help)
            grep -E "^# (Usage:|  )" "$0" | sed 's/^# //'
            exit 0
            ;;
        --)
            shift
            break
            ;;
        *)
            break
            ;;
    esac
done

case "$ACTION" in
    mount)  mount_host_paths; exit 0 ;;
    revert) revert_host_paths; exit 0 ;;
    status) check_status; exit 0 ;;
esac

HOST_RUN="/mnt/host/run/user/$HOST_UID"
ENV_VARS=(
    "XDG_RUNTIME_DIR=$HOST_RUN"
    "DBUS_SESSION_BUS_ADDRESS=unix:path=$HOST_RUN/bus"
    "XDG_DATA_DIRS=/mnt/host/usr/share:/mnt/host/var/lib/flatpak/exports/share:/usr/local/share:/usr/share"
    "XDG_CONFIG_DIRS=/mnt/host/etc/xdg:/etc/xdg"
)

[ -n "${WAYLAND_DISPLAY:-}" ] && ENV_VARS+=("WAYLAND_DISPLAY=$WAYLAND_DISPLAY")
[ -n "${DISPLAY:-}" ] && ENV_VARS+=("DISPLAY=$DISPLAY")
[ -n "${SWAYSOCK:-}" ] && ENV_VARS+=("SWAYSOCK=$SWAYSOCK")
[ -n "${TERM:-}" ] && ENV_VARS+=("TERM=$TERM")
[ -n "${COLORTERM:-}" ] && ENV_VARS+=("COLORTERM=$COLORTERM")
[ "$USE_HOST_HOME" -eq 1 ] && ENV_VARS+=("HOME=/mnt/host/home/$HOST_USER")

if [ "$IS_INSIDE_CONTAINER" -eq 1 ]; then
    for var in "${ENV_VARS[@]}"; do
        export "$var"
    done
    if [ $# -eq 0 ]; then
        exec bash -l
    else
        exec "$@"
    fi
else
    DISPATCH_ARGS=()
    [ "$USE_HOST_HOME" -eq 1 ] && DISPATCH_ARGS+=("--home")
    if [ $# -eq 0 ]; then
        exec enter-container env "${ENV_VARS[@]}" host-env "${DISPATCH_ARGS[@]}" bash -l
    else
        exec enter-container env "${ENV_VARS[@]}" host-env "${DISPATCH_ARGS[@]}" "$@"
    fi
fi
