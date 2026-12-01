#!/bin/bash
# ==============================================================================
# revert.sh - 100% full host and container revert based on setup.sh manifest
# ==============================================================================
set -euo pipefail

STATE_FILE="/var/lib/fedora-snap-box.state"
CONF_FILE="/etc/fedora-snap-box.conf"

# Baseline defaults (overridden by $STATE_FILE if present, and by CLI flags)
HAD_PODMAN_GROUP=0
HAD_USER_IN_PODMAN=0
HAD_PODMAN_SOCKET_ENABLED=0
HAD_PODMAN_SOCKET_ACTIVE=0
HAD_PODMAN_SOCKET_DROPIN=0
HAD_SNAPPY_SELINUX=0
HAD_VAR_LIB_SNAPD=0
HAD_ROOT_SOCKET_CONN=0
HAD_SHUTDOWN_UNIT=0
HAD_LIBPOD_CONMON_DROPIN=0
HAD_LIBPOD_DROPIN=0

CONTAINER_NAME="fedora-snap-box"
IMAGE_NAME="localhost/fedora-snap-box:45"
HOST_USER="${SUDO_USER:-$USER}"
KEEP_IMAGE=false
FORCE_PURGE_SNAPD=false

CLI_CONTAINER_NAME=""
CLI_IMAGE_NAME=""

usage() {
    cat << EOF
Usage: sudo $0 [OPTIONS]

Restores the host and removes the deployed container, snap mounts, SELinux policy,
Podman socket overrides, and general wrappers recorded during setup.
Requires root privileges.

Options:
  --keep-image                 Preserve built container image ($IMAGE_NAME)
  --purge-snapd                Force remove /var/lib/snapd even if it pre-existed
  -c, --container-name <NAME>  Override container name (default: $CONTAINER_NAME)
  -i, --image-name <NAME>      Override image name (default: $IMAGE_NAME)
  -h, --help                   Display this help message
EOF
    exit 0
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --keep-image)           KEEP_IMAGE=true; shift ;;
            --purge-snapd)          FORCE_PURGE_SNAPD=true; shift ;;
            -c|--container-name)    CLI_CONTAINER_NAME="$2"; shift 2 ;;
            -i|--image-name)        CLI_IMAGE_NAME="$2"; shift 2 ;;
            -h|--help)              usage ;;
            *) echo "Error: Unknown argument: $1" >&2; usage ;;
        esac
    done
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "Error: Run as root (e.g. sudo $0)." >&2
        exit 1
    fi
}

load_state() {
    if [ -f "$STATE_FILE" ]; then
        # shellcheck source=/dev/null
        source "$STATE_FILE"
    fi

    [ -n "$CLI_CONTAINER_NAME" ] && CONTAINER_NAME="$CLI_CONTAINER_NAME"
    [ -n "$CLI_IMAGE_NAME" ] && IMAGE_NAME="$CLI_IMAGE_NAME"

    if [ "$HOST_USER" = "root" ]; then
        HOST_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd || echo "root")
    fi
}

cleanup_container_and_snapd() {
    echo "[*] Removing container '$CONTAINER_NAME'..."
    podman rm -f "$CONTAINER_NAME" 2>/dev/null || true

    echo "[*] Cleaning host systemd snap mount units..."
    systemctl stop 'var-lib-snapd-snap-*.mount' 'snap-*.mount' 2>/dev/null || true
    rm -f /etc/systemd/system/var-lib-snapd-snap-*.mount /etc/systemd/system/snap-*.mount
    rm -rf /etc/systemd/system/snapd.mounts.target.wants
    rm -f /etc/systemd/system/multi-user.target.wants/var-lib-snapd-snap-*.mount \
          /etc/systemd/system/multi-user.target.wants/snap-*.mount
    systemctl daemon-reload

    for dev in $(losetup -a 2>/dev/null | grep -iE "snap" | awk -F: '{print $1}'); do
        echo "    - Detaching loop device: $dev"
        losetup -d "$dev" 2>/dev/null || true
    done

    if [ -d /run/snapd ]; then
        echo "[*] Cleaning /run/snapd..."
        umount -l /run/snapd/ns 2>/dev/null || true
        rm -rf /run/snapd
    fi

    if [ -d /var/lib/snapd ]; then
        if [ "$HAD_VAR_LIB_SNAPD" -eq 0 ] || [ "$FORCE_PURGE_SNAPD" = "true" ]; then
            echo "[*] Unmounting and removing /var/lib/snapd..."
            umount -l /var/lib/snapd/snap/*/* 2>/dev/null || true
            umount -l /var/lib/snapd/* 2>/dev/null || true
            umount -l /var/lib/snapd 2>/dev/null || true
            rm -rf /var/lib/snapd
        else
            echo "[*] Preserving pre-existing /var/lib/snapd (use --purge-snapd to remove)."
            rm -f /var/lib/snapd/snap-container-shim.so
        fi
    fi
}

cleanup_wrappers_and_image() {
    echo "[*] Removing host wrappers & config..."
    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [ -f "$script_dir/scripts/scenarios/setup-ssh.sh" ]; then
        bash "$script_dir/scripts/scenarios/setup-ssh.sh" --revert >/dev/null 2>&1 || true
    fi
    rm -f /usr/local/bin/enter-container /usr/local/bin/host-env "$CONF_FILE"

    if [ "$KEEP_IMAGE" = "false" ]; then
        echo "[*] Removing image '$IMAGE_NAME'..."
        if podman image exists "$IMAGE_NAME" 2>/dev/null; then
            podman rmi -f "$IMAGE_NAME" 2>/dev/null || true
        fi
        podman image prune -f 2>/dev/null || true
    else
        echo "[*] Keeping container image '$IMAGE_NAME'."
    fi
}

cleanup_host_systemd_and_selinux() {
    if [ "$HAD_SNAPPY_SELINUX" -eq 0 ] && semodule -l 2>/dev/null | grep -q "^snappy"; then
        echo "[*] Removing 'snappy' SELinux module..."
        semodule -r snappy 2>/dev/null || true
    fi

    if [ "$HAD_LIBPOD_CONMON_DROPIN" -eq 0 ]; then
        rm -f /etc/systemd/system/libpod-conmon-.scope.d/10-stop-order.conf
        rmdir /etc/systemd/system/libpod-conmon-.scope.d 2>/dev/null || true
    fi
    if [ "$HAD_LIBPOD_DROPIN" -eq 0 ]; then
        rm -f /etc/systemd/system/libpod-.scope.d/10-stop-order.conf
        rmdir /etc/systemd/system/libpod-.scope.d 2>/dev/null || true
    fi
    if [ "$HAD_SHUTDOWN_UNIT" -eq 0 ] && [ -f /etc/systemd/system/fedora-snap-box-shutdown.service ]; then
        systemctl disable --now fedora-snap-box-shutdown.service 2>/dev/null || true
        rm -f /etc/systemd/system/fedora-snap-box-shutdown.service
    fi

    if [ "$HAD_PODMAN_SOCKET_DROPIN" -eq 0 ]; then
        rm -rf /etc/systemd/system/podman.socket.d
    fi
    if [ "$HAD_PODMAN_SOCKET_ENABLED" -eq 0 ]; then
        systemctl disable podman.socket 2>/dev/null || true
    fi
    if [ "$HAD_PODMAN_SOCKET_ACTIVE" -eq 0 ]; then
        systemctl stop podman.socket 2>/dev/null || true
        chmod 0700 /run/podman 2>/dev/null || true
    else
        chmod 0700 /run/podman 2>/dev/null || true
        systemctl restart podman.socket 2>/dev/null || true
    fi
    systemctl daemon-reload
    systemctl reset-failed 2>/dev/null || true
}

cleanup_host_user_access() {
    if [ "$HOST_USER" != "root" ] && id "$HOST_USER" >/dev/null 2>&1; then
        if [ "$HAD_ROOT_SOCKET_CONN" -eq 0 ]; then
            su - "$HOST_USER" -c 'podman system connection rm root-socket 2>/dev/null || true' 2>/dev/null || true
        fi
        if [ "$HAD_USER_IN_PODMAN" -eq 0 ] && id -nG "$HOST_USER" | grep -qw "podman"; then
            echo "[*] Removing '$HOST_USER' from 'podman' group..."
            gpasswd -d "$HOST_USER" podman 2>/dev/null || true
        fi
    fi

    if [ "$HAD_PODMAN_GROUP" -eq 0 ] && grep -q "^podman:" /etc/group; then
        local members
        members=$(awk -F: '$1=="podman" {print $4}' /etc/group)
        if [ -z "$members" ]; then
            groupdel podman 2>/dev/null || true
            echo "[*] Removed 'podman' group."
        fi
    fi
}

main() {
    parse_args "$@"
    require_root
    load_state

    echo "=========================================================="
    echo " Starting 100% Host & Container Revert"
    echo " Container Name : $CONTAINER_NAME"
    echo " Image Name     : $IMAGE_NAME"
    echo " Keep Image     : $KEEP_IMAGE"
    echo "=========================================================="

    cleanup_container_and_snapd
    cleanup_host_systemd_and_selinux
    cleanup_wrappers_and_image
    cleanup_host_user_access

    rm -f "$STATE_FILE"

    echo "=========================================================="
    echo " Revert Complete! Host systemd status:"
    systemctl --failed || true
    echo "=========================================================="
}

main "$@"
