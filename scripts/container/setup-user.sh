#!/bin/bash
# ==============================================================================
# setup-user.sh - Provision container non-root user matching host UID/GID
#                 Reads optional password on stdin to avoid argv exposure.
# ==============================================================================
set -euo pipefail

target_user="$1"
target_uid="$2"
target_gid="$3"
IFS= read -r target_password || true

if ! id "$target_user" >/dev/null 2>&1; then
    if ! getent group "$target_gid" >/dev/null 2>&1; then
        grp_name="$target_user"
        getent group "$grp_name" >/dev/null 2>&1 && grp_name="host-$target_gid"
        groupadd -g "$target_gid" "$grp_name"
    fi
    useradd -m -u "$target_uid" -g "$target_gid" -G wheel -s /bin/bash "$target_user"
fi

if [ -n "$target_password" ]; then
    printf '%s:%s\n' "$target_user" "$target_password" | chpasswd
fi

if [ ! -d "/run/user/$target_uid" ]; then
    install -d -m 0700 -o "$target_uid" -g "$target_gid" "/run/user/$target_uid"
fi
