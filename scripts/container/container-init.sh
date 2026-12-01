#!/bin/bash
set -u

# 1. Sync preload shim into /var/lib/snapd (host-mounted, visible inside snap sandboxes)
if [ -f /usr/local/lib64/snap-container-shim.so ]; then
    mkdir -p /var/lib/snapd
    if [ ! -f /var/lib/snapd/snap-container-shim.so ] || \
       ! cmp -s /usr/local/lib64/snap-container-shim.so /var/lib/snapd/snap-container-shim.so; then
        cp /usr/local/lib64/snap-container-shim.so /var/lib/snapd/.snap-container-shim.so.tmp
        chmod 0755 /var/lib/snapd/.snap-container-shim.so.tmp
        mv -f /var/lib/snapd/.snap-container-shim.so.tmp /var/lib/snapd/snap-container-shim.so
    fi
fi

# 2. Ensure snap-confine private tmp directory exists
install -d -m 0700 /tmp/snap-private-tmp 2>/dev/null || true

# 3. Align snap file contexts with active container SELinux MCS categories
ctx=$(ls -Zd /root 2>/dev/null | awk '{print $1}')
if [ -n "$ctx" ]; then
    mkdir -p /etc/selinux/targeted/contexts/files
    cat << EOF > /etc/selinux/targeted/contexts/files/file_contexts.local
/root/snap(/.*)?       $ctx
/home/[^/]+/snap(/.*)? $ctx
EOF
fi

# 4. Neutralize SELinux policy reload/relabel tools and keep systemctl wrapped
# Prevents package scriptlets (e.g. pcp-selinux-import) from overwriting host
# kernel SELinux policy, triggering catastrophic unlabeled_t process transitions,
# and keeps systemctl wrapped after systemd RPM upgrades.
if [ -x /usr/local/bin/systemctl-wrapper.sh ]; then
    ln -sf /usr/local/bin/systemctl-wrapper.sh /usr/local/bin/systemctl 2>/dev/null || true
    if [ -f /usr/bin/systemctl ] && [ ! -L /usr/bin/systemctl ] && \
       ! head -c 2 /usr/bin/systemctl 2>/dev/null | grep -q '^#!'; then
        mv -f /usr/bin/systemctl /usr/bin/systemctl.orig 2>/dev/null || true
        ln -sf /usr/local/bin/systemctl-wrapper.sh /usr/bin/systemctl 2>/dev/null || true
    fi
fi
for cmd in load_policy fixfiles semodule; do
    if [ -x "/usr/local/bin/$cmd" ]; then
        if [ -f "/usr/bin/$cmd" ] && [ ! -L "/usr/bin/$cmd" ]; then
            mv -f "/usr/bin/$cmd" "/usr/bin/$cmd.orig" 2>/dev/null || true
            ln -sf "/usr/local/bin/$cmd" "/usr/bin/$cmd" 2>/dev/null || true
        elif [ ! -e "/usr/bin/$cmd" ]; then
            ln -sf "/usr/local/bin/$cmd" "/usr/bin/$cmd" 2>/dev/null || true
        fi
    fi
done

# 5. Ensure /run/user/<uid> directories exist with 0700 permissions (skip if host-mounted)
for u in /home/*; do
    if [ -d "$u" ]; then
        uid=$(stat -c '%u' "$u" 2>/dev/null || true)
        gid=$(stat -c '%g' "$u" 2>/dev/null || true)
        if [ -n "$uid" ] && [ "$uid" -ge 1000 ] && [ ! -d "/run/user/$uid" ]; then
            mkdir -p "/run/user/$uid"
            chown "$uid:$gid" "/run/user/$uid"
            chmod 0700 "/run/user/$uid"
        fi
    fi
done

# 6. Supervise snapd (and optional dedicated sshd) without socket activation idle exit
STOP_REQUESTED=0
SNAPD_SUPERVISOR_PID=""
SSHD_SUPERVISOR_PID=""

cleanup() {
    STOP_REQUESTED=1
    [ -n "$SSHD_SUPERVISOR_PID" ] && pkill -TERM -P "$SSHD_SUPERVISOR_PID" 2>/dev/null || true
    [ -n "$SSHD_SUPERVISOR_PID" ] && kill "$SSHD_SUPERVISOR_PID" 2>/dev/null || true
    [ -n "$SNAPD_SUPERVISOR_PID" ] && pkill -TERM -P "$SNAPD_SUPERVISOR_PID" 2>/dev/null || true
    [ -n "$SNAPD_SUPERVISOR_PID" ] && kill "$SNAPD_SUPERVISOR_PID" 2>/dev/null || true
    if [ -f /run/snap-box-sshd.pid ]; then
        kill "$(cat /run/snap-box-sshd.pid 2>/dev/null || true)" 2>/dev/null || true
    fi
    pkill -TERM -P $$ 2>/dev/null || true
    wait 2>/dev/null || true
    exit 0
}
trap cleanup TERM INT

if [ -f /etc/ssh/snap-box-sshd.enabled ] && [ -x /usr/sbin/sshd ] && [ -f /etc/ssh/sshd_config.snap-box ]; then
    (
        if [ ! -f /etc/ssh/snap_box_host_ed25519_key ]; then
            ssh-keygen -t ed25519 -N "" -f /etc/ssh/snap_box_host_ed25519_key >/dev/null 2>&1 || true
        fi
        while [ "$STOP_REQUESTED" -eq 0 ]; do
            [ -f /etc/ssh/snap-box-sshd.enabled ] || break
            /usr/sbin/sshd -D -e -f /etc/ssh/sshd_config.snap-box >/dev/null 2>&1 &
            ssh_child=$!
            wait "$ssh_child" || true
            [ "$STOP_REQUESTED" -eq 1 ] && break
            sleep 1
        done
    ) &
    SSHD_SUPERVISOR_PID=$!
fi

(
    while [ "$STOP_REQUESTED" -eq 0 ]; do
        if [ -x /snap/snapd/current/usr/libexec/snapd/snapd ]; then
            SNAPD_BIN="/snap/snapd/current/usr/libexec/snapd/snapd"
        elif [ -x /usr/libexec/snapd/snapd ]; then
            SNAPD_BIN="/usr/libexec/snapd/snapd"
        else
            sleep 1
            continue
        fi
        SYSTEMD_IGNORE_CHROOT=1 SNAPD_STANDBY_WAIT=999999h "$SNAPD_BIN" &
        child=$!
        wait "$child" || true
        [ "$STOP_REQUESTED" -eq 1 ] && break
        sleep 1
    done
) &
SNAPD_SUPERVISOR_PID=$!

# Keep container alive cleanly while allowing fast signal handling
while true; do
    sleep 3600 &
    wait $! || true
done
