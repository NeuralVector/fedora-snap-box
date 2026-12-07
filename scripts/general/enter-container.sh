#!/bin/bash
# ==============================================================================
# enter-container.sh - Enter or execute commands inside the Fedora snap container
#                      without sudo via the Podman system socket
# ==============================================================================
set -euo pipefail

CONF_FILE="/etc/fedora-snap-box.conf"
DEFAULT_CONTAINER="fedora-snap-box"

if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi

CONTAINER="${CONTAINER_NAME:-$DEFAULT_CONTAINER}"
SOCKET="unix:///run/podman/podman.sock"

usage() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS] [COMMAND [ARGS...]]

Enter or execute commands inside the Fedora snap container as a user matching
your host UID and GID via the Podman system socket. Prompts to create the
user inside the container if it does not exist yet, and automatically starts
the container on demand.

Options:
  --status                     Show container running/stopped status
  --stop                       Stop the container cleanly
  -h, --help                   Display this help message

Usage modes:
  $(basename "$0")                     Open an interactive login shell inside the container
  $(basename "$0") COMMAND [ARGS...]   Execute a command inside the container

Environment variables:
  CONTAINER_USER               Override target user, UID, or UID:GID (default: host UID:GID)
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

resolve_requested_identity() {
    local spec="${CONTAINER_USER:-}"
    if [ -z "$spec" ]; then
        REQ_UID=$(id -u)
        REQ_GID=$(id -g)
        REQ_NAME=$(id -un 2>/dev/null || printf 'host-%s' "$REQ_UID")
        return 0
    fi

    local entry=""
    if [[ "$spec" =~ ^([0-9]+):([0-9]+)$ ]]; then
        REQ_UID="${BASH_REMATCH[1]}"
        REQ_GID="${BASH_REMATCH[2]}"
        entry=$(podman --remote --url "$SOCKET" exec "$CONTAINER" getent passwd "$REQ_UID" 2>/dev/null || getent passwd "$REQ_UID" 2>/dev/null || true)
        REQ_NAME="${entry%%:*}"
        REQ_NAME="${REQ_NAME:-host-$REQ_UID}"
        return 0
    fi

    if [[ "$spec" =~ ^[0-9]+$ ]]; then
        REQ_UID="$spec"
        entry=$(podman --remote --url "$SOCKET" exec "$CONTAINER" getent passwd "$REQ_UID" 2>/dev/null || getent passwd "$REQ_UID" 2>/dev/null || true)
        if [ -z "$entry" ]; then
            echo "Error: UID '$REQ_UID' does not exist in container '$CONTAINER' or on the host (use UID:GID to create)." >&2
            exit 1
        fi
        IFS=: read -r REQ_NAME _ _ REQ_GID _ _ _ <<< "$entry"
        return 0
    fi

    entry=$(podman --remote --url "$SOCKET" exec "$CONTAINER" getent passwd "$spec" 2>/dev/null || getent passwd "$spec" 2>/dev/null || true)
    if [ -z "$entry" ]; then
        echo "Error: User '$spec' does not exist in container '$CONTAINER' or on the host." >&2
        exit 1
    fi
    IFS=: read -r REQ_NAME _ REQ_UID REQ_GID _ _ _ <<< "$entry"
}

probe_user_in_container() {
    local req_uid="$1"
    local req_gid="$2"
    podman --remote --url "$SOCKET" exec "$CONTAINER" bash -c '
        if [ "$1" -ge 1000 ] && mountpoint -q "/mnt/host/run/user/$1" 2>/dev/null; then
            c_dev=$(stat -c "%d" "/run/user/$1" 2>/dev/null || true)
            h_dev=$(stat -c "%d" "/mnt/host/run/user/$1" 2>/dev/null || true)
            if [ "$c_dev" != "$h_dev" ]; then
                mountpoint -q "/run/user/$1" 2>/dev/null && umount -l "/run/user/$1" 2>/dev/null || true
                mkdir -p "/run/user/$1"
                mount --rbind "/mnt/host/run/user/$1" "/run/user/$1" 2>/dev/null && \
                    mount --make-rslave "/run/user/$1" 2>/dev/null || true
            fi
        fi
        pw=$(getent passwd "$1" 2>/dev/null || true)
        gr=$(getent group "$2" 2>/dev/null || true)
        if [ -n "$pw" ]; then
            IFS=: read -r u _ uid gid _ home _ <<< "$pw"
            printf "FOUND|%s|%s|%s|%s|%s\n" "$u" "$uid" "$gid" "$home" "${gr:+1}"
        else
            printf "MISSING|||||%s\n" "${gr:+1}"
        fi
    ' _ "$req_uid" "$req_gid"
}

prompt_create_user() {
    local kind="$1"
    local req_name="$2"
    local req_uid="$3"
    local req_gid="$4"
    local reply=""

    if [ "$kind" = "user" ]; then
        printf "User '%s' (UID: %s, GID: %s) does not exist in container '%s'.\n" \
            "$req_name" "$req_uid" "$req_gid" "$CONTAINER" >&2
    else
        printf "Group (GID: %s) for user '%s' (UID: %s) does not exist in container '%s'.\n" \
            "$req_gid" "$req_name" "$req_uid" "$CONTAINER" >&2
    fi

    if [ -t 0 ]; then
        read -r -p "Create it in container '$CONTAINER'? [Y/n]: " reply || return 1
        reply="${reply:-y}"
    else
        printf "Create it in container '%s'? [y/N]: " "$CONTAINER" >&2
        if ! read -r reply; then
            printf "\n" >&2
            return 1
        fi
        printf "\n" >&2
    fi

    case "$reply" in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

resolve_requested_identity

IFS='|' read -r ctr_state ctr_user _ ctr_gid ctr_home ctr_has_grp <<< "$(probe_user_in_container "$REQ_UID" "$REQ_GID")"
if [ "$ctr_state" != "FOUND" ] || [ -z "$ctr_has_grp" ]; then
    prompt_kind="user"
    [ "$ctr_state" = "FOUND" ] && prompt_kind="group"
    if ! prompt_create_user "$prompt_kind" "$REQ_NAME" "$REQ_UID" "$REQ_GID"; then
        echo "Aborted: matching container user/group was not created." >&2
        exit 1
    fi
    printf '\n' | podman --remote --url "$SOCKET" exec -i "$CONTAINER" \
        /usr/local/bin/setup-user.sh "$REQ_NAME" "$REQ_UID" "$REQ_GID"
    IFS='|' read -r ctr_state ctr_user _ ctr_gid ctr_home ctr_has_grp <<< "$(probe_user_in_container "$REQ_UID" "$REQ_GID")"
fi

EXEC_USER="$REQ_UID:$REQ_GID"
if [ -n "${ctr_user:-}" ] && [ "${ctr_gid:-}" = "$REQ_GID" ]; then
    # Passing container username preserves /etc/group supplementary memberships (e.g. wheel).
    EXEC_USER="$ctr_user"
fi

TTY_FLAG=""
[ -t 0 ] && [ -t 1 ] && TTY_FLAG="-t"

WORKDIR="${ctr_home:-}"
if [ -z "$WORKDIR" ]; then
    [ "$REQ_UID" -eq 0 ] && WORKDIR="/root" || WORKDIR="/home/$REQ_NAME"
fi

resolve_host_cmd_path() {
    local orig="$1"
    [[ "$orig" == */* ]] || return 0
    [[ "$orig" == /mnt/host/* ]] && return 0
    [ -e "$orig" ] || return 0

    local host_abs host_pwd
    host_abs=$(readlink -f -- "$orig" 2>/dev/null || printf '%s' "$orig")
    host_pwd=$(pwd -P 2>/dev/null || printf '%s' "$PWD")

    if [[ "$orig" == /* ]]; then
        local resolved
        resolved=$(podman --remote --url "$SOCKET" exec "$CONTAINER" bash -c '
            orig="$1"
            habs="$2"
            if [ -e "$orig" ]; then
                printf "%s\n" "$orig"
            elif [ -e "/mnt/host$orig" ]; then
                printf "/mnt/host%s\n" "$orig"
            elif [ -e "/mnt/host$habs" ]; then
                printf "/mnt/host%s\n" "$habs"
            else
                printf "%s\n" "$orig"
            fi
        ' _ "$orig" "$host_abs" 2>/dev/null || printf '%s' "$orig")
        CMD_ARG0="$resolved"
    else
        local check_res
        check_res=$(podman --remote --url "$SOCKET" exec --workdir "$WORKDIR" "$CONTAINER" bash -c '
            orig="$1"
            hpwd="$2"
            habs="$3"
            if [ -e "$orig" ]; then
                printf "KEEP|\n"
            elif [ -d "/mnt/host$hpwd" ] && [ -e "/mnt/host$hpwd/$orig" ]; then
                printf "CWD|/mnt/host%s\n" "$hpwd"
            elif [ -e "/mnt/host$habs" ]; then
                printf "ABS|/mnt/host%s\n" "$habs"
            else
                printf "KEEP|\n"
            fi
        ' _ "$orig" "$host_pwd" "$host_abs" 2>/dev/null || printf 'KEEP|')
        local mode="${check_res%%|*}"
        local val="${check_res#*|}"
        case "$mode" in
            CWD) WORKDIR="$val" ;;
            ABS) CMD_ARG0="$val" ;;
        esac
    fi
}

if [ $# -gt 0 ]; then
    CMD_ARG0="$1"
    resolve_host_cmd_path "$1"
    set -- "$CMD_ARG0" "${@:2}"
fi

ENV_ARGS=(
    -e "LANG=C.UTF-8"
    -e "LC_ALL=C.UTF-8"
)
if [ "$REQ_UID" -ne 0 ] || [ -d "/run/user/$REQ_UID" ]; then
    ENV_ARGS+=(-e "XDG_RUNTIME_DIR=/run/user/$REQ_UID")
fi
[ -n "${TERM:-}" ] && ENV_ARGS+=(-e "TERM=$TERM")
[ -n "${COLORTERM:-}" ] && ENV_ARGS+=(-e "COLORTERM=$COLORTERM")
[ -n "${WAYLAND_DISPLAY:-}" ] && ENV_ARGS+=(-e "WAYLAND_DISPLAY=$WAYLAND_DISPLAY")
if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
    ENV_ARGS+=(-e "DBUS_SESSION_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS")
elif [ -S "/run/user/$REQ_UID/bus" ]; then
    ENV_ARGS+=(-e "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$REQ_UID/bus")
fi

if [ $# -eq 0 ]; then
    exec podman --remote --url "$SOCKET" exec -i $TTY_FLAG \
        --user "$EXEC_USER" \
        --workdir "$WORKDIR" \
        "${ENV_ARGS[@]}" \
        "$CONTAINER" bash -l
else
    exec podman --remote --url "$SOCKET" exec -i $TTY_FLAG \
        --user "$EXEC_USER" \
        --workdir "$WORKDIR" \
        "${ENV_ARGS[@]}" \
        -e "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/snap/bin:/var/lib/snapd/snap/bin" \
        "$CONTAINER" "$@"
fi
