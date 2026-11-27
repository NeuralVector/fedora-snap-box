#!/bin/bash
# ==============================================================================
# patch-ruby-snap.sh - Application-dedicated Fedora 45 compatibility suite for
#                      the Ubuntu-built classic ruby / gem snap (100% revertable)
#
# Usage:
#   ./patch-ruby-snap.sh [--apply]   # Apply OpenSSL 3, CA cert, gem PATH & build deps
#   ./patch-ruby-snap.sh --status    # Check patch status
#   ./patch-ruby-snap.sh --undo      # Revert symlinks, ldconfig, and profile script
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

revert_patches() {
    echo "[*] Reverting Ruby Snap Fedora compatibility patches..."
    run_in_container_root '
        rm -f /usr/local/lib64/libssl.so.3 /usr/local/lib64/libcrypto.so.3
        rm -f /etc/ld.so.conf.d/local-core22-ssl.conf
        ldconfig

        [ -L /usr/lib/ssl/certs ] && rm -f /usr/lib/ssl/certs
        [ -L /usr/lib/ssl/cert.pem ] && rm -f /usr/lib/ssl/cert.pem
        rmdir /usr/lib/ssl 2>/dev/null || true

        rm -f /etc/profile.d/ruby-snap-gems.sh
    '
    echo "[+] Ruby Snap patches reverted cleanly."
}

check_status() {
    echo "=== Ruby Snap Compatibility Status ($CONTAINER_NAME) ==="
    run_in_container_root '
        if ldconfig -p 2>/dev/null | grep -q "libssl\.so\.3"; then
            echo "  [APPLIED]     OpenSSL 3 shim (/usr/local/lib64/libssl.so.3)"
        else
            echo "  [NOT APPLIED] OpenSSL 3 shim"
        fi
        if [ -L /usr/lib/ssl/cert.pem ] && [ -L /usr/lib/ssl/certs ]; then
            echo "  [APPLIED]     SSL CA cert links (/usr/lib/ssl)"
        else
            echo "  [NOT APPLIED] SSL CA cert links (/usr/lib/ssl)"
        fi
        if [ -f /etc/profile.d/ruby-snap-gems.sh ]; then
            echo "  [APPLIED]     Gem PATH profile (/etc/profile.d/ruby-snap-gems.sh)"
        else
            echo "  [NOT APPLIED] Gem PATH profile"
        fi
    '
}

apply_patches() {
    echo "[*] Applying Ruby Snap Fedora compatibility patches..."
    run_in_container_root '
        missing_pkgs=()
        for pkg in libxcrypt-compat gcc make; do
            rpm -q "$pkg" >/dev/null 2>&1 || missing_pkgs+=("$pkg")
        done
        if [ ${#missing_pkgs[@]} -gt 0 ]; then
            dnf install -y "${missing_pkgs[@]}" >/dev/null
        fi

        base_dir="/var/lib/snapd/snap/core22/current"
        if [ -d "$base_dir" ]; then
            mkdir -p /usr/local/lib64
            for arch_dir in "$base_dir"/usr/lib/*-linux-gnu; do
                if [ -f "$arch_dir/libssl.so.3" ] && [ -f "$arch_dir/libcrypto.so.3" ]; then
                    ln -sf "$arch_dir/libssl.so.3" /usr/local/lib64/libssl.so.3
                    ln -sf "$arch_dir/libcrypto.so.3" /usr/local/lib64/libcrypto.so.3
                    break
                fi
            done
            echo "/usr/local/lib64" > /etc/ld.so.conf.d/local-core22-ssl.conf
            ldconfig
        else
            echo "    ! Warning: core22 snap not present yet; install ruby snap first for OpenSSL 3 links."
        fi

        mkdir -p /usr/lib/ssl
        ln -sf /etc/ssl/certs /usr/lib/ssl/certs
        ln -sf /etc/ssl/cert.pem /usr/lib/ssl/cert.pem

        mkdir -p /etc/profile.d
        cat << "EOF" > /etc/profile.d/ruby-snap-gems.sh
if [ -n "$HOME" ] && [ -d "$HOME/.gem/bin" ]; then
    case ":$PATH:" in
        *":$HOME/.gem/bin:"*) ;;
        *) export PATH="$HOME/.gem/bin:$PATH" ;;
    esac
fi
EOF
        chmod 0644 /etc/profile.d/ruby-snap-gems.sh
    '
    echo "[+] Ruby Snap compatibility patches applied."
}

case "$ACTION" in
    --apply|apply)              apply_patches ;;
    --undo|--revert|undo|revert) revert_patches ;;
    --status|status)            check_status ;;
    -h|--help)                  grep -E "^# (Usage:|  )" "$0" | sed 's/^# //' ;;
    *) echo "Usage: $0 [--apply | --status | --undo]" >&2; exit 1 ;;
esac
