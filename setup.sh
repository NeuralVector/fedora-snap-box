#!/bin/bash
# ==============================================================================
# setup.sh - Reproducible, 100% revertable deployment of Fedora Snap Container
#            sharing host PID, Cgroup, Network, and Systemd namespaces
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: Run as root (e.g. sudo $0)." >&2
    exit 1
fi

HOST_USER="${SUDO_USER:-$USER}"
if [ "$HOST_USER" = "root" ]; then
    HOST_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd || echo "root")
fi
HOST_UID=$(id -u "$HOST_USER" 2>/dev/null || echo "1000")
HOST_GID=$(id -g "$HOST_USER" 2>/dev/null || echo "1000")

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

echo "=========================================================="
echo " Fedora Snap Container Deployment"
echo " Container Name : $CONTAINER_NAME"
echo " Image Name     : $IMAGE_NAME"
echo " Host User      : $HOST_USER (UID: $HOST_UID, GID: $HOST_GID)"
echo " Target User    : $TARGET_USER"
echo "=========================================================="

# ------------------------------------------------------------------------------
# 1. Record Pre-Setup Host State (only on first setup, never overwrite on re-run)
# ------------------------------------------------------------------------------
if [ ! -f "$STATE_FILE" ]; then
    HAD_PODMAN_GROUP=0
    grep -q "^podman:" /etc/group && HAD_PODMAN_GROUP=1 || true

    HAD_USER_IN_PODMAN=0
    id -nG "$HOST_USER" 2>/dev/null | grep -qw "podman" && HAD_USER_IN_PODMAN=1 || true

    HAD_PODMAN_SOCKET_ENABLED=0
    systemctl is-enabled podman.socket >/dev/null 2>&1 && HAD_PODMAN_SOCKET_ENABLED=1 || true

    HAD_PODMAN_SOCKET_ACTIVE=0
    systemctl is-active podman.socket >/dev/null 2>&1 && HAD_PODMAN_SOCKET_ACTIVE=1 || true

    HAD_PODMAN_SOCKET_DROPIN=0
    [ -d /etc/systemd/system/podman.socket.d ] && HAD_PODMAN_SOCKET_DROPIN=1 || true

    HAD_SNAPPY_SELINUX=0
    semodule -l 2>/dev/null | grep -q "^snappy" && HAD_SNAPPY_SELINUX=1 || true

    HAD_VAR_LIB_SNAPD=0
    [ -d /var/lib/snapd ] && HAD_VAR_LIB_SNAPD=1 || true

    HAD_ROOT_SOCKET_CONN=0
    if [ "$HOST_USER" != "root" ]; then
        su - "$HOST_USER" -c 'podman system connection list --format "{{.Name}}" 2>/dev/null' | grep -qx "root-socket" && HAD_ROOT_SOCKET_CONN=1 || true
    fi

    HAD_SHUTDOWN_UNIT=0
    [ -f /etc/systemd/system/fedora-snap-box-shutdown.service ] && HAD_SHUTDOWN_UNIT=1 || true

    HAD_LIBPOD_CONMON_DROPIN=0
    [ -f /etc/systemd/system/libpod-conmon-.scope.d/10-stop-order.conf ] && HAD_LIBPOD_CONMON_DROPIN=1 || true

    HAD_LIBPOD_DROPIN=0
    [ -f /etc/systemd/system/libpod-.scope.d/10-stop-order.conf ] && HAD_LIBPOD_DROPIN=1 || true

    if [ "$FRESH_SNAPD" = "true" ]; then
        HAD_VAR_LIB_SNAPD=0
    fi

    cat << EOF > "$STATE_FILE"
HAD_PODMAN_GROUP=$HAD_PODMAN_GROUP
HAD_USER_IN_PODMAN=$HAD_USER_IN_PODMAN
HAD_PODMAN_SOCKET_ENABLED=$HAD_PODMAN_SOCKET_ENABLED
HAD_PODMAN_SOCKET_ACTIVE=$HAD_PODMAN_SOCKET_ACTIVE
HAD_PODMAN_SOCKET_DROPIN=$HAD_PODMAN_SOCKET_DROPIN
HAD_SNAPPY_SELINUX=$HAD_SNAPPY_SELINUX
HAD_VAR_LIB_SNAPD=$HAD_VAR_LIB_SNAPD
HAD_ROOT_SOCKET_CONN=$HAD_ROOT_SOCKET_CONN
HAD_SHUTDOWN_UNIT=$HAD_SHUTDOWN_UNIT
HAD_LIBPOD_CONMON_DROPIN=$HAD_LIBPOD_CONMON_DROPIN
HAD_LIBPOD_DROPIN=$HAD_LIBPOD_DROPIN
CONTAINER_NAME="$CONTAINER_NAME"
IMAGE_NAME="$IMAGE_NAME"
HOST_USER="$HOST_USER"
TARGET_USER="$TARGET_USER"
EOF
    chmod 0600 "$STATE_FILE"
    echo "[*] Recorded initial host state manifest at $STATE_FILE"
fi

# ------------------------------------------------------------------------------
# 2. Build Container Image (includes shim compilation + stock snapd)
# ------------------------------------------------------------------------------
if [ "$REBUILD_IMAGE" = "true" ] || ! podman image exists "$IMAGE_NAME" 2>/dev/null; then
    echo "[*] Building container image '$IMAGE_NAME'..."
    podman build \
        --build-arg "PREINSTALLED_PACKAGES=${PREINSTALLED_PACKAGES[*]}" \
        -t "$IMAGE_NAME" -f "$SCRIPT_DIR/Containerfile" "$SCRIPT_DIR"
else
    echo "[*] Using existing image '$IMAGE_NAME'."
fi

# ------------------------------------------------------------------------------
# 3. Host Configuration (Podman Socket, Group, SELinux Module)
# ------------------------------------------------------------------------------
echo "[*] Configuring host Podman access and SELinux snappy policy..."
groupadd -f podman
if id "$HOST_USER" >/dev/null 2>&1; then
    usermod -aG podman "$HOST_USER"
fi

mkdir -p /etc/systemd/system/podman.socket.d
cat << 'EOF' > /etc/systemd/system/podman.socket.d/override.conf
[Socket]
SocketMode=0660
SocketGroup=podman
DirectoryMode=0755
EOF

systemctl daemon-reload
systemctl enable podman.socket
systemctl stop podman.socket 2>/dev/null || true
chmod 0755 /run/podman 2>/dev/null || true
systemctl start podman.socket

# Install shutdown-ordering unit so systemd stops the container cleanly BEFORE
# sending SIGTERM to libpod-conmon-*.scope on host reboot/shutdown (avoids 45s wait)
cat << EOF > /etc/systemd/system/fedora-snap-box-shutdown.service
[Unit]
Description=Stop $CONTAINER_NAME cleanly before libpod-conmon scope shutdown
DefaultDependencies=yes
After=local-fs.target systemd-journald.service dbus.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecStop=-/usr/bin/podman stop --ignore -t 5 "$CONTAINER_NAME"

[Install]
WantedBy=multi-user.target
EOF

mkdir -p /etc/systemd/system/libpod-conmon-.scope.d /etc/systemd/system/libpod-.scope.d
cat << 'EOF' > /etc/systemd/system/libpod-conmon-.scope.d/10-stop-order.conf
[Unit]
After=fedora-snap-box-shutdown.service
EOF
cat << 'EOF' > /etc/systemd/system/libpod-.scope.d/10-stop-order.conf
[Unit]
After=fedora-snap-box-shutdown.service
EOF

systemctl daemon-reload
systemctl enable --now fedora-snap-box-shutdown.service
echo "    + Installed graceful shutdown ordering unit (fedora-snap-box-shutdown.service)."

# Extract snappy SELinux policy module directly from the built Fedora snapd-selinux RPM
tmp_dir="$(mktemp -d /tmp/snappy-selinux.XXXXXX)"
trap 'rm -rf "$tmp_dir"' EXIT
podman run --rm --entrypoint cat "$IMAGE_NAME" /usr/share/selinux/packages/snappy.pp.bz2 > "$tmp_dir/snappy.pp.bz2"
semodule -i "$tmp_dir/snappy.pp.bz2"
rm -rf "$tmp_dir"
trap - EXIT
echo "    + Host SELinux 'snappy' module installed."

# ------------------------------------------------------------------------------
# 4. Prepare /var/lib/snapd & Deploy Container
# ------------------------------------------------------------------------------
if [ "$FRESH_SNAPD" = "true" ] && [ -d /var/lib/snapd ]; then
    if mount | grep -q "/var/lib/snapd"; then
        echo "Error: Active snap mounts exist under /var/lib/snapd; run revert.sh first." >&2
        exit 1
    fi
    echo "[*] Clearing stale /var/lib/snapd for a clean start..."
    rm -rf /var/lib/snapd
fi

mkdir -p /var/lib/snapd
# Pre-populate host /var/lib/snapd/snap-container-shim.so so /etc/ld.so.preload
# finds it from process #1 inside the container
podman run --rm --entrypoint cat "$IMAGE_NAME" /usr/local/lib64/snap-container-shim.so > /var/lib/snapd/.snap-container-shim.so.tmp
chmod 0755 /var/lib/snapd/.snap-container-shim.so.tmp
mv -f /var/lib/snapd/.snap-container-shim.so.tmp /var/lib/snapd/snap-container-shim.so

if podman container exists "$CONTAINER_NAME" 2>/dev/null; then
    echo "[*] Replacing existing container '$CONTAINER_NAME'..."
    podman rm -f "$CONTAINER_NAME" >/dev/null
fi

HOST_RUNTIME_DIR="/run/user/$HOST_UID"
if [ ! -d "$HOST_RUNTIME_DIR" ]; then
    install -d -m 0700 -o "$HOST_UID" -g "$HOST_GID" "$HOST_RUNTIME_DIR"
fi

echo "[*] Starting container '$CONTAINER_NAME' (--pid=host --cgroupns=host)..."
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
    -v "$HOST_RUNTIME_DIR:$HOST_RUNTIME_DIR:rw,rslave" \
    -v /dev:/dev:rw \
    -v /:/mnt/host:rslave \
    "$IMAGE_NAME"

sleep 2

# ------------------------------------------------------------------------------
# 5. Container User, Sudoers & SELinux Contexts
# ------------------------------------------------------------------------------
echo "[*] Configuring user '$TARGET_USER' inside container..."
podman exec "$CONTAINER_NAME" bash -c "
    if ! id '$TARGET_USER' >/dev/null 2>&1; then
        if ! getent group '$HOST_GID' >/dev/null 2>&1; then
            grp_name='$TARGET_USER'
            getent group \"\$grp_name\" >/dev/null 2>&1 && grp_name=\"host-$HOST_GID\"
            groupadd -g '$HOST_GID' \"\$grp_name\"
        fi
        useradd -m -u '$HOST_UID' -g '$HOST_GID' -G wheel -s /bin/bash '$TARGET_USER'
    fi
"

if [ -n "$TARGET_PASSWORD" ]; then
    echo "$TARGET_USER:$TARGET_PASSWORD" | podman exec -i "$CONTAINER_NAME" chpasswd
fi

podman exec "$CONTAINER_NAME" bash -c "
mkdir -p /etc/sudoers.d
echo '%wheel ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/99-wheel-nopasswd
chmod 0440 /etc/sudoers.d/99-wheel-nopasswd

ctx=\$(ls -Zd /root 2>/dev/null | awk '{print \$1}')
[ -z \"\$ctx\" ] && ctx='system_u:object_r:container_file_t:s0'
mkdir -p /etc/selinux/targeted/contexts/files/
cat << EOF > /etc/selinux/targeted/contexts/files/file_contexts.local
/root/snap(/.*)?       \$ctx
/home/[^/]+/snap(/.*)? \$ctx
EOF

if [ ! -d '/run/user/$HOST_UID' ]; then
    mkdir -p '/run/user/$HOST_UID'
    chown '$HOST_UID:$HOST_GID' '/run/user/$HOST_UID'
    chmod 0700 '/run/user/$HOST_UID'
fi
"

# ------------------------------------------------------------------------------
# 6. Install General Host Entry & Session Wrappers
# ------------------------------------------------------------------------------
cat << EOF > "$CONF_FILE"
CONTAINER_NAME="$CONTAINER_NAME"
DEFAULT_USER="$TARGET_USER"
HOST_USER="$HOST_USER"
HOST_UID="$HOST_UID"
HOST_GID="$HOST_GID"
EOF
chmod 0644 "$CONF_FILE"

if [ "$INSTALL_HOST_WRAPPERS" = "true" ]; then
    install -m 0755 "$SCRIPT_DIR/scripts/general/enter-container.sh" /usr/local/bin/enter-container
    install -m 0755 "$SCRIPT_DIR/scripts/general/host-env.sh" /usr/local/bin/host-env
    podman exec "$CONTAINER_NAME" bash -c "
        install -d /etc
        cp /mnt/host$CONF_FILE $CONF_FILE 2>/dev/null || true
    " || true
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

if [ "$START_ON_SETUP" = "false" ]; then
    echo "[*] Stopping '$CONTAINER_NAME' so it runs strictly on demand..."
    podman stop "$CONTAINER_NAME" >/dev/null
    CONTAINER_MODE="on-demand (stopped until enter-container is invoked)"
else
    CONTAINER_MODE="running (--start specified; --restart=no on reboot)"
fi

echo "=========================================================="
echo " Setup Complete!"
echo " Container mode  : $CONTAINER_MODE"
echo " Enter / start   : enter-container"
echo " Stop container  : enter-container --stop"
echo " Full revert     : sudo $SCRIPT_DIR/revert.sh"
echo "=========================================================="
