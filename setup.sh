#!/bin/bash
# ==============================================================================
# setup.sh - Reproducible, 100% revertable deployment of Fedora Snap Box
#            sharing host PID, cgroup, network, IPC, and XDG_RUNTIME_DIR
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_FILES_DIR="$SCRIPT_DIR/files/host"
STATE_FILE="/var/lib/fedora-snap-box.state"
CONF_FILE="/etc/fedora-snap-box.conf"

CONTAINER_NAME="fedora-snap-box"
IMAGE_NAME="localhost/fedora-snap-box:45"
TARGET_USER=""
TARGET_PASSWORD=""
PASSWORD_SPECIFIED=false
REBUILD_IMAGE=true
FRESH_SNAPD=false
INSTALL_HOST_WRAPPERS=true
START_ON_SETUP=false

# Pre-installed container RPM packages (passed to Containerfile at image build)
PREINSTALLED_PACKAGES=(
    snapd
    openssh-clients
    sudo
    procps-ng
    which
    flatpak-xdg-utils
    wl-clipboard
    ncurses
)

usage() {
    cat << EOF
Usage: sudo $0 [OPTIONS]

Options:
  -u, --user <USERNAME>        Container non-root username (default: calling host user)
  -p, --password <PASSWORD>    Password for container user (default: prompt or none)
  -c, --container-name <NAME>  Container name (default: fedora-snap-box)
  -i, --image-name <NAME>      Image name to build/use (default: localhost/fedora-snap-box:45)
  --no-rebuild                 Skip rebuilding image if it already exists
  --fresh-snapd                Clear existing host /var/lib/snapd before setup (if unmounted)
  --no-host-wrappers           Skip installing /usr/local/bin/{enter-container,host-env}
  --start                      Leave container running after setup (default: stopped, starts on demand)
  -h, --help                   Display this help message
EOF
    exit 0
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -u|--user)              TARGET_USER="$2"; shift 2 ;;
            -p|--password)          TARGET_PASSWORD="$2"; PASSWORD_SPECIFIED=true; shift 2 ;;
            -c|--container-name)    CONTAINER_NAME="$2"; shift 2 ;;
            -i|--image-name)        IMAGE_NAME="$2"; shift 2 ;;
            --no-rebuild)           REBUILD_IMAGE=false; shift ;;
            --fresh-snapd)          FRESH_SNAPD=true; shift ;;
            --no-host-wrappers)     INSTALL_HOST_WRAPPERS=false; shift ;;
            --start)                START_ON_SETUP=true; shift ;;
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

resolve_host_identity() {
    HOST_USER="${SUDO_USER:-$USER}"
    if [ "$HOST_USER" = "root" ]; then
        HOST_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd || echo "root")
    fi
    HOST_UID=$(id -u "$HOST_USER" 2>/dev/null || echo "1000")
    HOST_GID=$(id -g "$HOST_USER" 2>/dev/null || echo "1000")
}

prompt_target_user() {
    if [ -z "$TARGET_USER" ]; then
        if [ -t 0 ]; then
            read -r -p "Enter username for container user [default: $HOST_USER]: " input_user
            TARGET_USER="${input_user:-$HOST_USER}"
        else
            TARGET_USER="$HOST_USER"
        fi
    fi

    if [ "$PASSWORD_SPECIFIED" = "false" ] && [ -t 0 ]; then
        while true; do
            read -r -s -p "Enter password for '$TARGET_USER' (leave blank for none): " input_pwd
            echo ""
            if [ -z "$input_pwd" ]; then
                TARGET_PASSWORD=""
                break
            fi
            read -r -s -p "Confirm password for '$TARGET_USER': " confirm_pwd
            echo ""
            if [ "$input_pwd" = "$confirm_pwd" ]; then
                TARGET_PASSWORD="$input_pwd"
                break
            fi
            echo "Passwords do not match. Please try again." >&2
        done
    fi
}

record_host_state() {
    # Only record pre-setup baseline on first run so re-runs never lose original state
    [ -f "$STATE_FILE" ] && return 0

    local had_podman_group=0 had_user_in_podman=0
    local had_socket_enabled=0 had_socket_active=0 had_socket_dropin=0
    local had_snappy_selinux=0 had_var_lib_snapd=0 had_root_socket_conn=0
    local had_shutdown_unit=0 had_conmon_dropin=0 had_libpod_dropin=0

    grep -q "^podman:" /etc/group && had_podman_group=1 || true
    id -nG "$HOST_USER" 2>/dev/null | grep -qw "podman" && had_user_in_podman=1 || true
    systemctl is-enabled podman.socket >/dev/null 2>&1 && had_socket_enabled=1 || true
    systemctl is-active podman.socket >/dev/null 2>&1 && had_socket_active=1 || true
    [ -d /etc/systemd/system/podman.socket.d ] && had_socket_dropin=1 || true
    semodule -l 2>/dev/null | grep -q "^snappy" && had_snappy_selinux=1 || true
    [ -d /var/lib/snapd ] && [ "$FRESH_SNAPD" = "false" ] && had_var_lib_snapd=1 || true
    if [ "$HOST_USER" != "root" ]; then
        su - "$HOST_USER" -c 'podman system connection list --format "{{.Name}}" 2>/dev/null' \
            | grep -qx "root-socket" && had_root_socket_conn=1 || true
    fi
    [ -f /etc/systemd/system/fedora-snap-box-shutdown.service ] && had_shutdown_unit=1 || true
    [ -f /etc/systemd/system/libpod-conmon-.scope.d/10-stop-order.conf ] && had_conmon_dropin=1 || true
    [ -f /etc/systemd/system/libpod-.scope.d/10-stop-order.conf ] && had_libpod_dropin=1 || true

    cat << EOF > "$STATE_FILE"
HAD_PODMAN_GROUP=$had_podman_group
HAD_USER_IN_PODMAN=$had_user_in_podman
HAD_PODMAN_SOCKET_ENABLED=$had_socket_enabled
HAD_PODMAN_SOCKET_ACTIVE=$had_socket_active
HAD_PODMAN_SOCKET_DROPIN=$had_socket_dropin
HAD_SNAPPY_SELINUX=$had_snappy_selinux
HAD_VAR_LIB_SNAPD=$had_var_lib_snapd
HAD_ROOT_SOCKET_CONN=$had_root_socket_conn
HAD_SHUTDOWN_UNIT=$had_shutdown_unit
HAD_LIBPOD_CONMON_DROPIN=$had_conmon_dropin
HAD_LIBPOD_DROPIN=$had_libpod_dropin
CONTAINER_NAME="$CONTAINER_NAME"
IMAGE_NAME="$IMAGE_NAME"
HOST_USER="$HOST_USER"
TARGET_USER="$TARGET_USER"
EOF
    chmod 0600 "$STATE_FILE"
    echo "[*] Recorded initial host state manifest at $STATE_FILE"
}

build_image() {
    if [ "$REBUILD_IMAGE" = "true" ] || ! podman image exists "$IMAGE_NAME" 2>/dev/null; then
        echo "[*] Building container image '$IMAGE_NAME'..."
        podman build \
            --build-arg "PREINSTALLED_PACKAGES=${PREINSTALLED_PACKAGES[*]}" \
            -t "$IMAGE_NAME" -f "$SCRIPT_DIR/Containerfile" "$SCRIPT_DIR"
    else
        echo "[*] Using existing image '$IMAGE_NAME'."
    fi
}

write_host_config() {
    cat << EOF > "$CONF_FILE"
CONTAINER_NAME="$CONTAINER_NAME"
DEFAULT_USER="$TARGET_USER"
HOST_USER="$HOST_USER"
HOST_UID="$HOST_UID"
HOST_GID="$HOST_GID"
EOF
    chmod 0644 "$CONF_FILE"
}

install_host_unit() {
    local rel_path="$1"
    install -Dm 0644 "$HOST_FILES_DIR/$rel_path" "/$rel_path"
}

extract_from_image() {
    local image_path="$1"
    local host_dest="$2"
    podman run --rm --entrypoint cat "$IMAGE_NAME" "$image_path" > "$host_dest"
}

configure_host() {
    echo "[*] Configuring host Podman access, shutdown ordering, and SELinux snappy policy..."
    groupadd -f podman
    if id "$HOST_USER" >/dev/null 2>&1; then
        usermod -aG podman "$HOST_USER"
    fi

    write_host_config

    install_host_unit "etc/systemd/system/podman.socket.d/override.conf"
    install_host_unit "etc/systemd/system/fedora-snap-box-shutdown.service"
    install_host_unit "etc/systemd/system/libpod-conmon-.scope.d/10-stop-order.conf"
    install_host_unit "etc/systemd/system/libpod-.scope.d/10-stop-order.conf"

    systemctl daemon-reload
    systemctl enable podman.socket
    systemctl stop podman.socket 2>/dev/null || true
    chmod 0755 /run/podman 2>/dev/null || true
    systemctl start podman.socket
    systemctl enable --now fedora-snap-box-shutdown.service
    echo "    + Configured Podman socket and graceful shutdown ordering units."

    local tmp_dir
    tmp_dir="$(mktemp -d /tmp/snappy-selinux.XXXXXX)"
    # Expand literal path at trap definition so RETURN/EXIT never reads an out-of-scope local
    # shellcheck disable=SC2064
    trap "rm -rf '$tmp_dir'" RETURN EXIT
    extract_from_image "/usr/share/selinux/packages/snappy.pp.bz2" "$tmp_dir/snappy.pp.bz2"
    semodule -i "$tmp_dir/snappy.pp.bz2"
    rm -rf "$tmp_dir"
    trap - RETURN EXIT
    echo "    + Host SELinux 'snappy' module installed."
}

deploy_container() {
    if [ "$FRESH_SNAPD" = "true" ] && [ -d /var/lib/snapd ]; then
        if mount | grep -q "/var/lib/snapd"; then
            echo "Error: Active snap mounts exist under /var/lib/snapd; run revert.sh first." >&2
            exit 1
        fi
        echo "[*] Clearing stale /var/lib/snapd for a clean start..."
        rm -rf /var/lib/snapd
    fi

    mkdir -p /var/lib/snapd
    extract_from_image "/usr/local/lib64/snap-container-shim.so" "/var/lib/snapd/.snap-container-shim.so.tmp"
    chmod 0755 /var/lib/snapd/.snap-container-shim.so.tmp
    mv -f /var/lib/snapd/.snap-container-shim.so.tmp /var/lib/snapd/snap-container-shim.so

    if podman container exists "$CONTAINER_NAME" 2>/dev/null; then
        echo "[*] Replacing existing container '$CONTAINER_NAME'..."
        podman rm -f "$CONTAINER_NAME" >/dev/null
    fi

    local host_runtime_dir="/run/user/$HOST_UID"
    if [ ! -d "$host_runtime_dir" ]; then
        install -d -m 0700 -o "$HOST_UID" -g "$HOST_GID" "$host_runtime_dir"
    fi

    echo "[*] Starting container '$CONTAINER_NAME' (--pid=host --cgroupns=host)..."
    local extra_mounts=()
    [ -d /lib/modules ] && extra_mounts+=(-v /lib/modules:/lib/modules:ro)

    podman run -d --name "$CONTAINER_NAME" \
        --privileged \
        --pid=host \
        --cgroupns=host \
        --net=host \
        --ipc=host \
        --tz=local \
        --restart=no \
        --security-opt unmask=all \
        -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
        -v /run/udev:/run/udev:rw \
        -v /run/systemd:/run/systemd:rw \
        -v /run/dbus/system_bus_socket:/run/dbus/system_bus_socket:rw \
        -v /etc/systemd/system:/etc/systemd/system:rw \
        -v /var/lib/snapd:/var/lib/snapd:rw,rshared \
        -v "$host_runtime_dir:$host_runtime_dir:rw,rslave" \
        -v /dev:/dev:rw \
        -v /:/mnt/host:rslave \
        "${extra_mounts[@]}" \
        "$IMAGE_NAME"

    sleep 2
}

configure_container_user() {
    echo "[*] Configuring user '$TARGET_USER' (UID: $HOST_UID, GID: $HOST_GID) inside container..."
    podman cp "$SCRIPT_DIR/scripts/container/setup-user.sh" "$CONTAINER_NAME:/usr/local/bin/setup-user.sh"
    podman exec "$CONTAINER_NAME" chmod 0755 /usr/local/bin/setup-user.sh
    printf '%s\n' "$TARGET_PASSWORD" | \
        podman exec -i "$CONTAINER_NAME" /usr/local/bin/setup-user.sh "$TARGET_USER" "$HOST_UID" "$HOST_GID"
}

install_wrappers() {
    if [ "$INSTALL_HOST_WRAPPERS" = "true" ]; then
        install -m 0755 "$SCRIPT_DIR/scripts/general/enter-container.sh" /usr/local/bin/enter-container
        install -m 0755 "$SCRIPT_DIR/scripts/general/host-env.sh" /usr/local/bin/host-env
        podman cp "$CONF_FILE" "$CONTAINER_NAME:$CONF_FILE"
        podman cp "$SCRIPT_DIR/scripts/general/host-env.sh" "$CONTAINER_NAME:/usr/local/bin/host-env"
        podman exec "$CONTAINER_NAME" chmod 0755 /usr/local/bin/host-env
        echo "    + Installed general wrappers: /usr/local/bin/enter-container, /usr/local/bin/host-env"
    fi

    if [ "$HOST_USER" != "root" ] && id "$HOST_USER" >/dev/null 2>&1; then
        su - "$HOST_USER" -c '
            mkdir -p ~/.config/containers
            podman system connection add root-socket unix:///run/podman/podman.sock --default 2>/dev/null || true
        ' 2>/dev/null || true
    fi
}

main() {
    parse_args "$@"
    require_root
    resolve_host_identity
    prompt_target_user

    echo "=========================================================="
    echo " Fedora Snap Container Deployment"
    echo " Container Name : $CONTAINER_NAME"
    echo " Image Name     : $IMAGE_NAME"
    echo " Host User      : $HOST_USER (UID: $HOST_UID, GID: $HOST_GID)"
    echo " Target User    : $TARGET_USER"
    echo "=========================================================="

    record_host_state
    build_image
    configure_host
    deploy_container
    configure_container_user
    install_wrappers

    local container_mode
    if [ "$START_ON_SETUP" = "false" ]; then
        echo "[*] Stopping '$CONTAINER_NAME' so it runs strictly on demand..."
        podman stop "$CONTAINER_NAME" >/dev/null
        container_mode="on-demand (stopped until enter-container is invoked)"
    else
        container_mode="running (--start specified; --restart=no on reboot)"
    fi

    echo "=========================================================="
    echo " Setup Complete!"
    echo " Container mode  : $container_mode"
    echo " Enter / start   : enter-container"
    echo " Stop container  : enter-container --stop"
    echo " Full revert     : sudo $SCRIPT_DIR/revert.sh"
    echo "=========================================================="
}

main "$@"
