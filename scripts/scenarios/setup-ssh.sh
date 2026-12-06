#!/bin/bash
# ==============================================================================
# setup-ssh.sh - Standalone, reversible loopback SSH setup for fedora-snap-box
#                Lets Flatpak IDEs (e.g. Zed Remote) and host tools connect
#                directly into the container environment on 127.0.0.1:2222.
#                Kept completely separate from the base container build/init.
# ==============================================================================
set -euo pipefail

CONF_FILE="/etc/fedora-snap-box.conf"

if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi

CONTAINER_NAME="${CONTAINER_NAME:-fedora-snap-box}"
SOCKET="unix:///run/podman/podman.sock"
SSH_PORT=2222
ACTION=""

usage() {
    cat << EOF
Usage: $(basename "$0") [--apply | --revert | --status | -h | --help] [--port <PORT>]

Standalone helper (not part of the base container image or init) that sets up
a loopback-only OpenSSH server inside '$CONTAINER_NAME' (default 127.0.0.1:$SSH_PORT)
plus host ~/.ssh key and config for IDEs like Flatpak Zed Remote.

Options:
  --apply                      Install/configure container sshd + host ~/.ssh (idempotent)
  --revert                     Stop container sshd and remove SSH config & keys
  --status                     Show container sshd and host SSH configuration status
  --port <PORT>                Loopback SSH port inside container (default: $SSH_PORT)
  -h, --help                   Display this help message

Zed Remote usage after --apply:
  1. Open Command Palette -> "projects: open remote" -> Connect New Server
  2. Enter: fedora-snap-box
  3. Open project under: /mnt/host/var/home/<user>/...
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)   usage ;;
        --apply)     ACTION="apply"; shift ;;
        --revert)    ACTION="revert"; shift ;;
        --status)    ACTION="status"; shift ;;
        --port)      SSH_PORT="${2:?--port requires a value}"; shift 2 ;;
        *) echo "Error: Unknown option: $1" >&2; exit 1 ;;
    esac
done

[ -n "$ACTION" ] || usage

if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || [ "$SSH_PORT" -lt 1024 ] || [ "$SSH_PORT" -gt 65535 ]; then
    echo "Error: Invalid port '$SSH_PORT' (must be 1024-65535)." >&2
    exit 1
fi

# Resolve non-root host user cleanly even when invoked under sudo/root
if [ "$(id -u)" -eq 0 ]; then
    HOST_USER="${HOST_USER:-${SUDO_USER:-}}"
    if [ -z "$HOST_USER" ] || [ "$HOST_USER" = "root" ]; then
        HOST_USER=$(awk -F: '$3 >= 1000 && $3 < 60000 {print $1; exit}' /etc/passwd 2>/dev/null || echo "anish")
    fi
else
    HOST_USER="$(id -un)"
fi
HOST_UID=$(id -u "$HOST_USER")
HOST_GID=$(id -g "$HOST_USER")
HOST_HOME=$(getent passwd "$HOST_USER" | cut -d: -f6)
CONTAINER_USER="${CONTAINER_USER:-${DEFAULT_USER:-$HOST_USER}}"

HOST_SSH_DIR="$HOST_HOME/.ssh"
HOST_KEY="$HOST_SSH_DIR/id_fedora_snap_box"
HOST_KNOWN_HOSTS="$HOST_SSH_DIR/known_hosts_fedora_snap_box"
HOST_SSH_CONFIG="$HOST_SSH_DIR/config"
MARKER_BEGIN="# >>> fedora-snap-box SSH >>>"
MARKER_END="# <<< fedora-snap-box SSH <<<"

pod_cmd() {
    if [ "$(id -u)" -eq 0 ]; then
        podman "$@"
    else
        podman --remote --url "$SOCKET" "$@"
    fi
}

ensure_running() {
    local st
    st=$(pod_cmd inspect "$CONTAINER_NAME" --format '{{.State.Status}}' 2>/dev/null || true)
    if [ -z "$st" ]; then
        echo "Error: Container '$CONTAINER_NAME' does not exist." >&2
        exit 1
    fi
    if [ "$st" != "running" ]; then
        pod_cmd start "$CONTAINER_NAME" >/dev/null
        sleep 1
    fi
}

as_host_owner() {
    if [ "$(id -u)" -eq 0 ] && [ "$HOST_USER" != "root" ]; then
        su - "$HOST_USER" -c "$1"
    else
        bash -c "$1"
    fi
}

do_status() {
    local st
    st=$(pod_cmd inspect "$CONTAINER_NAME" --format '{{.State.Status}}' 2>/dev/null || echo "missing")
    echo "Container '$CONTAINER_NAME': $st"
    if [ "$st" = "running" ]; then
        pod_cmd exec "$CONTAINER_NAME" bash -c '
            echo "  openssh-server : $(rpm -q openssh-server 2>/dev/null || echo missing)"
            echo "  sshd config    : $([ -f /etc/ssh/sshd_config.snap-box ] && echo present || echo absent)"
            pid=$(cat /run/snap-box-sshd.pid 2>/dev/null || true)
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                echo "  sshd running   : yes (PID $pid)"
            else
                echo "  sshd running   : no"
            fi
        '
    fi
    echo "Host key ($HOST_KEY): $([ -f "$HOST_KEY" ] && echo present || echo absent)"
    if [ -f "$HOST_SSH_CONFIG" ] && grep -qF "$MARKER_BEGIN" "$HOST_SSH_CONFIG"; then
        echo "Host SSH config ($HOST_SSH_CONFIG): configured"
    else
        echo "Host SSH config ($HOST_SSH_CONFIG): not configured"
    fi
}

strip_managed_block() {
    local file="$1"
    [ -f "$file" ] || return 0
    local tmp
    tmp=$(mktemp)
    awk -v b="$MARKER_BEGIN" -v e="$MARKER_END" '
        $0 == b { skip=1; next }
        $0 == e { skip=0; next }
        !skip { print }
    ' "$file" > "$tmp"
    if ! grep -q '[^[:space:]]' "$tmp" 2>/dev/null; then
        rm -f "$file" "$tmp"
    else
        cat "$tmp" > "$file"
        rm -f "$tmp"
        chmod 0600 "$file"
        [ "$(id -u)" -eq 0 ] && chown "$HOST_UID:$HOST_GID" "$file"
    fi
}

do_apply() {
    ensure_running

    echo "[*] Setting up standalone openssh-server inside '$CONTAINER_NAME' (127.0.0.1:$SSH_PORT)..."
    pod_cmd exec -i "$CONTAINER_NAME" bash -s "$SSH_PORT" << 'EOF'
set -euo pipefail
ssh_port="$1"

if ! rpm -q openssh-server >/dev/null 2>&1; then
    dnf install -y --setopt=zchunk=False openssh-server
fi

cat << ECFG > /etc/ssh/sshd_config.snap-box
# Dedicated loopback-only OpenSSH configuration (managed by setup-ssh.sh)
Port $ssh_port
ListenAddress 127.0.0.1
HostKey /etc/ssh/snap_box_host_ed25519_key
PidFile /run/snap-box-sshd.pid

AuthorizedKeysFile .ssh/authorized_keys
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password

UsePAM no
StrictModes yes
PermitUserEnvironment PATH,XDG_RUNTIME_DIR,DBUS_SESSION_BUS_ADDRESS,WAYLAND_DISPLAY,SYSTEMD_IGNORE_CHROOT
SetEnv PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/snap/bin:/var/lib/snapd/snap/bin SYSTEMD_IGNORE_CHROOT=1 SNAPD_STANDBY_WAIT=999999h

AllowTcpForwarding yes
AllowAgentForwarding yes
ClientAliveInterval 60
ClientAliveCountMax 3
Subsystem sftp internal-sftp
ECFG
chmod 0644 /etc/ssh/sshd_config.snap-box

if [ ! -f /etc/ssh/snap_box_host_ed25519_key ]; then
    ssh-keygen -t ed25519 -N '' -f /etc/ssh/snap_box_host_ed25519_key >/dev/null
fi

cat << 'ESTART' > /usr/local/bin/snap-box-sshd-ensure
#!/bin/bash
set -euo pipefail
pid=$(cat /run/snap-box-sshd.pid 2>/dev/null || true)
if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    exit 0
fi
[ -f /etc/ssh/sshd_config.snap-box ] || exit 1
/usr/sbin/sshd -f /etc/ssh/sshd_config.snap-box </dev/null >/dev/null 2>&1
ESTART
chmod 0755 /usr/local/bin/snap-box-sshd-ensure
EOF

    # Provision host SSH directory and keypair
    install -d -m 0700 -o "$HOST_UID" -g "$HOST_GID" "$HOST_SSH_DIR"
    if [ ! -f "$HOST_KEY" ]; then
        as_host_owner "ssh-keygen -t ed25519 -N '' -C '$HOST_USER@fedora-snap-box' -f '$HOST_KEY' >/dev/null"
    fi
    chmod 0600 "$HOST_KEY"
    [ "$(id -u)" -eq 0 ] && chown "$HOST_UID:$HOST_GID" "$HOST_KEY" "$HOST_KEY.pub"

    local pubkey
    pubkey=$(cat "$HOST_KEY.pub")

    # Configure container user, shadow unlock for key auth, authorized_keys, and SSH env
    pod_cmd exec -i "$CONTAINER_NAME" bash -s "$CONTAINER_USER" "$HOST_UID" "$HOST_GID" "$pubkey" << 'EOF'
set -euo pipefail
cuser="$1"
cuid="$2"
cgid="$3"
pubkey="$4"

if ! getent passwd "$cuid" >/dev/null 2>&1; then
    printf '\n' | /usr/local/bin/setup-user.sh "$cuser" "$cuid" "$cgid"
fi
cuser=$(getent passwd "$cuid" | cut -d: -f1)
chome=$(getent passwd "$cuid" | cut -d: -f6)

# Replace '!' lock with '*' so OpenSSH UsePAM=no permits pubkey login (passwords remain disabled)
shadow_pw=$(awk -F: -v u="$cuser" '$1 == u {print $2}' /etc/shadow 2>/dev/null || true)
if [ "$shadow_pw" = "!" ] || [ "$shadow_pw" = "!!" ]; then
    usermod -p '*' "$cuser"
fi

chmod go-w "$chome" 2>/dev/null || true
install -d -m 0700 -o "$cuid" -g "$cgid" "$chome/.ssh"

auth_file="$chome/.ssh/authorized_keys"
touch "$auth_file"
if ! grep -qF "$pubkey" "$auth_file" 2>/dev/null; then
    printf '%s\n' "$pubkey" >> "$auth_file"
fi
chmod 0600 "$auth_file"
chown "$cuid:$cgid" "$auth_file"

cat << EENV > "$chome/.ssh/environment"
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/snap/bin:/var/lib/snapd/snap/bin
XDG_RUNTIME_DIR=/run/user/$cuid
DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$cuid/bus
SYSTEMD_IGNORE_CHROOT=1
EENV
chmod 0600 "$chome/.ssh/environment"
chown "$cuid:$cgid" "$chome/.ssh/environment"

if [ -f /run/snap-box-sshd.pid ]; then
    old_pid=$(cat /run/snap-box-sshd.pid 2>/dev/null || true)
    if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
        kill "$old_pid" 2>/dev/null || true
        sleep 0.2
    fi
fi
/usr/sbin/sshd -t -f /etc/ssh/sshd_config.snap-box
/usr/local/bin/snap-box-sshd-ensure
EOF

    strip_managed_block "$HOST_SSH_CONFIG"
    [ -f "$HOST_SSH_CONFIG" ] && [ -s "$HOST_SSH_CONFIG" ] && printf '\n' >> "$HOST_SSH_CONFIG"
    cat << EOF >> "$HOST_SSH_CONFIG"
$MARKER_BEGIN
Host $CONTAINER_NAME
    User $CONTAINER_USER
    IdentityFile $HOST_KEY
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
    UserKnownHostsFile $HOST_KNOWN_HOSTS

Match originalhost $CONTAINER_NAME exec "bash -c '(echo >/dev/tcp/127.0.0.1/$SSH_PORT) >/dev/null 2>&1 || { [ -e /.flatpak-info ] && /app/bin/host-spawn env CONTAINER_USER=root enter-container /usr/local/bin/snap-box-sshd-ensure </dev/null >/dev/null 2>&1 || CONTAINER_USER=root enter-container /usr/local/bin/snap-box-sshd-ensure </dev/null >/dev/null 2>&1; }'"
    HostName 127.0.0.1
    Port $SSH_PORT
$MARKER_END
EOF
    chmod 0600 "$HOST_SSH_CONFIG"
    [ "$(id -u)" -eq 0 ] && chown "$HOST_UID:$HOST_GID" "$HOST_SSH_CONFIG"
    rm -f "$HOST_KNOWN_HOSTS"

    echo "[+] SSH ready: ssh $CONTAINER_NAME (127.0.0.1:$SSH_PORT)"
    echo "    Zed Remote: projects: open remote -> $CONTAINER_NAME -> /mnt/host$HOST_HOME/..."
}

do_revert() {
    local pubkey=""
    [ -f "$HOST_KEY.pub" ] && pubkey=$(cat "$HOST_KEY.pub" 2>/dev/null || true)

    local st
    st=$(pod_cmd inspect "$CONTAINER_NAME" --format '{{.State.Status}}' 2>/dev/null || true)
    if [ "$st" = "running" ]; then
        pod_cmd exec -i "$CONTAINER_NAME" bash -s "$HOST_UID" "$pubkey" << 'EOF'
set -euo pipefail
cuid="$1"
pubkey="$2"

if [ -f /run/snap-box-sshd.pid ]; then
    pid=$(cat /run/snap-box-sshd.pid 2>/dev/null || true)
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
fi
rm -f /etc/ssh/sshd_config.snap-box /usr/local/bin/snap-box-sshd-ensure \
      /run/snap-box-sshd.pid \
      /etc/ssh/snap_box_host_ed25519_key /etc/ssh/snap_box_host_ed25519_key.pub

chome=$(getent passwd "$cuid" 2>/dev/null | cut -d: -f6 || true)
if [ -n "$chome" ] && [ -d "$chome/.ssh" ]; then
    if [ -n "$pubkey" ] && [ -f "$chome/.ssh/authorized_keys" ]; then
        grep -vF "$pubkey" "$chome/.ssh/authorized_keys" > "$chome/.ssh/authorized_keys.tmp" || true
        mv -f "$chome/.ssh/authorized_keys.tmp" "$chome/.ssh/authorized_keys"
        if [ ! -s "$chome/.ssh/authorized_keys" ]; then
            rm -f "$chome/.ssh/authorized_keys"
        else
            chmod 0600 "$chome/.ssh/authorized_keys"
        fi
    fi
    rm -f "$chome/.ssh/environment"
fi
EOF
    fi

    strip_managed_block "$HOST_SSH_CONFIG"
    rm -f "$HOST_KEY" "$HOST_KEY.pub" "$HOST_KNOWN_HOSTS"
    echo "[+] Reverted SSH setup for '$CONTAINER_NAME'."
}

case "$ACTION" in
    apply)  do_apply ;;
    revert) do_revert ;;
    status) do_status ;;
esac
