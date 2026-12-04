#!/bin/bash
# ==============================================================================
# tests/03-shim-and-selinux.sh - LD_PRELOAD shim scoping, dynamic MCS labels,
#                                host SELinux write protection, and RPM challenge
# ==============================================================================
set -euo pipefail

# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/assert.sh"

WITH_EPHEMERAL_DNF="${WITH_EPHEMERAL_DNF:-false}"
for arg in "$@"; do
    case "$arg" in
        --with-dnf) WITH_EPHEMERAL_DNF=true ;;
    esac
done

suite_header "03: Preload Shim, Dynamic SELinux Contexts & Host Policy Protection"
ensure_container_running

# 1. Preload shim presence and sync
if in_container_root "cmp -s /usr/local/lib64/snap-container-shim.so /var/lib/snapd/snap-container-shim.so"; then
    pass_test "Host-shared /var/lib/snapd/snap-container-shim.so matches image shim"
else
    fail_test "Preload shim in /var/lib/snapd differs from image /usr/local/lib64"
fi

preload_cfg=$(in_container_root "cat /etc/ld.so.preload" 2>/dev/null || echo "")
assert_contains "$preload_cfg" "/var/lib/snapd/snap-container-shim.so" "/etc/ld.so.preload configures shim"

shim_high_glibc=$(grep -aoE 'GLIBC_2\.(2[0-9]|3[0-9]|4[0-9])' /var/lib/snapd/snap-container-shim.so 2>/dev/null || true)
assert_eq "$shim_high_glibc" "" "Preload shim avoids >= GLIBC_2.20 symbols (compatible with legacy core/core18/core20 snaps)"

# 2. Strict binary scoping: non-snap binaries see real /proc/1/ns/mnt; snap-confine sees self
scope_out=$(in_container_root '
    real_p1=$(readlink /proc/1/ns/mnt)
    real_self=$(readlink /proc/self/ns/mnt)
    shim_p1=$(bash -c '\''exec -a snap-confine readlink /proc/1/ns/mnt'\'')
    shim_ctr=$(bash -c '\''exec -a snap-confine cat /run/systemd/container'\'')
    echo "normal_diff=$([ "$real_p1" != "$real_self" ] && echo yes || echo no)"
    echo "shim_match=$([ "$shim_p1" = "$real_self" ] && echo yes || echo no)"
    echo "shim_ctr=$shim_ctr"
')
assert_contains "$scope_out" "normal_diff=yes" "Normal processes see host /proc/1/ns/mnt unredirected"
assert_contains "$scope_out" "shim_match=yes" "snap-confine redirects /proc/1/ns/mnt to container mount namespace"
assert_contains "$scope_out" "shim_ctr=podman" "snap-confine sees /run/systemd/container as 'podman'"

# 3. Dynamic SELinux MCS file_contexts.local
mcs_out=$(in_container_root '
    root_ctx=$(ls -Zd /root | awk "{print \$1}")
    fc_line=$(awk '\''$1 == "/home/[^/]+/snap(/.*)?" {print $2}'\'' /etc/selinux/targeted/contexts/files/file_contexts.local || true)
    echo "root=$root_ctx"
    echo "fc=$fc_line"
    [ -n "$root_ctx" ] && [ "$root_ctx" = "$fc_line" ] && echo "MCS_MATCH" || echo "MCS_MISMATCH"
')
assert_contains "$mcs_out" "MCS_MATCH" "file_contexts.local matches live container root SELinux MCS categories"

# 4. Syscall SELinux kernel write guard in live container
guard_out=$(in_container_root 'python3 - << "PY"
import os, errno

# Blocked write targets (both direct, /mnt/host, duplicate slashes, and relative openat)
targets = [
    "/mnt/host/sys/fs/selinux/load",
    "/mnt/host/sys/fs/selinux/enforce",
    "/mnt/host/sys/fs/selinux/disable",
    "/mnt/host/sys/fs/selinux/commit_pending_bools",
    "//mnt/host/sys/fs//selinux/load",
    "/sys/fs/selinux/load",
    "/sys/fs/selinux/enforce",
]
for p in targets:
    for flags in (os.O_WRONLY, os.O_RDWR):
        try:
            fd = os.open(p, flags)
            os.close(fd)
            raise SystemExit(f"FAIL: open({p}, {flags}) succeeded")
        except OSError as e:
            assert e.errno == errno.EROFS, f"Unexpected errno {e.errno} on {p}"

# Relative openat(dirfd, "load", O_RDWR) must also be caught
dfd = os.open("/mnt/host/sys/fs/selinux", os.O_RDONLY | os.O_DIRECTORY)
try:
    try:
        fd = os.open("load", os.O_RDWR, dir_fd=dfd)
        os.close(fd)
        raise SystemExit("FAIL: relative openat(dirfd, load) succeeded")
    except OSError as e:
        assert e.errno == errno.EROFS, f"Unexpected errno {e.errno} on relative openat"
finally:
    os.close(dfd)

# fopen("w") guard
try:
    with open("/mnt/host/sys/fs/selinux/enforce", "w") as f:
        f.write("0")
    raise SystemExit("FAIL: fopen w succeeded")
except OSError as e:
    assert e.errno == errno.EROFS

# Read-only access & non-control path /tmp/load must work normally
with open("/mnt/host/sys/fs/selinux/enforce", "r") as f:
    val = f.read().strip()
assert val in ("0", "1"), f"Unexpected enforce value: {val!r}"

with open("/tmp/.fsb_selinux_guard_ok_load", "w") as f:
    f.write("ok")
os.remove("/tmp/.fsb_selinux_guard_ok_load")
print("GUARD_ALL_OK")
PY
')
assert_contains "$guard_out" "GUARD_ALL_OK" "Preload shim blocks SELinux policy/enforce writes (incl. openat & dup slashes) while allowing reads & normal files"

# 5. Neutralized SELinux tools & RPM macros
tools_out=$(in_container_root '
    for cmd in load_policy fixfiles semodule; do
        [ -L "/usr/bin/$cmd" ] || { echo "not_symlink:$cmd"; exit 1; }
        target=$(readlink "/usr/bin/$cmd")
        [ "$target" = "/usr/local/bin/$cmd" ] || { echo "bad_target:$cmd:$target"; exit 1; }
        "/usr/sbin/$cmd" -h >/dev/null 2>&1 || true
    done
    grep -q "%__transaction_selinux %{nil}" /etc/rpm/macros.snap-box
    grep -q "%selinux_modules_install" /etc/rpm/macros.snap-box
    grep -q "%_netsharedpath.*/usr/bin/load_policy" /etc/rpm/macros.snap-box
    echo "TOOLS_OK"
')
assert_contains "$tools_out" "TOOLS_OK" "SELinux CLI stubs and /etc/rpm/macros.snap-box are cleanly configured"

# 6. Challenge test in ephemeral container with /mnt/host:rslave (tests original binary EROFS fallback + scriptlets)
before_enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null || echo "unknown")
ephemeral_out=$(pod_cmd run --rm --privileged --pid=host --cgroupns=host --net=host \
    -v /:/mnt/host:rslave "$IMAGE_NAME" bash -c '
    set -e
    # Test invoking the preserved real load_policy binary directly — shim MUST stop it cleanly with EROFS
    if [ -x /usr/bin/load_policy.orig ]; then
        if /usr/bin/load_policy.orig 2>/tmp/lp.err; then
            echo "ORIG_LP_UNBLOCKED"
            exit 1
        fi
        cat /tmp/lp.err
    fi
    # Simulate exact pcp-selinux-import %post scriptlet body (semodule -> selinuxenabled && load_policy -> fixfiles)
    selinuxenabled && semodule -n -s targeted -X 200 -i /nonexistent.pp.bz2 || :
    selinuxenabled && load_policy || :
    selinuxenabled && fixfiles -C /etc/selinux/targeted/contexts/files/file_contexts restore || :
    echo "SCRIPTLET_SAFE"
' 2>&1 || true)
after_enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null || echo "unknown")

assert_contains "$ephemeral_out" "SCRIPTLET_SAFE" "Ephemeral container survives SELinux %post scriptlet challenge"
assert_not_contains "$ephemeral_out" "ORIG_LP_UNBLOCKED" "Even load_policy.orig is blocked from loading container policy into host kernel"
assert_eq "$after_enforce" "$before_enforce" "Host SELinux enforce mode unchanged after challenge"

if ausearch -m avc -ts recent 2>/dev/null | grep -q "unlabeled_t"; then
    fail_test "Recent host audit logs show unlabeled_t denials (policy disruption)"
else
    pass_test "Zero recent host audit unlabeled_t denials"
fi

# 7. Optional full RPM transaction challenge (policycoreutils upgrade + mpstat / pcp-selinux-import)
if [ "$WITH_EPHEMERAL_DNF" = "true" ]; then
    dnf_cid=$(pod_cmd create --privileged --pid=host --cgroupns=host --net=host \
        -v /:/mnt/host:rslave "$IMAGE_NAME" bash -c '
        set -euo pipefail
        dnf download -y --setopt=zchunk=False policycoreutils --destdir=/tmp/rpms >/dev/null
        rpm -Uvh --force /tmp/rpms/*.rpm >/dev/null
        test -L /usr/bin/load_policy && test -L /usr/bin/fixfiles && test -L /usr/bin/semodule
        dnf install -y --setopt=zchunk=False mpstat >/dev/null
        mpstat | head -n 4
        echo "DNF_CHALLENGE_OK"
    ')
    trap "pod_cmd rm -f '$dnf_cid' >/dev/null 2>&1 || true" EXIT
    if in_container_root "[ -d /var/cache/libdnf5 ]"; then
        pod_cmd exec "$CONTAINER_NAME" tar -C /var/cache -cf - libdnf5 | pod_cmd cp - "$dnf_cid:/var/cache/"
    fi
    dnf_res=$(pod_cmd start -a "$dnf_cid" 2>&1 || true)
    pod_cmd rm -f "$dnf_cid" >/dev/null 2>&1 || true
    trap - EXIT
    assert_contains "$dnf_res" "DNF_CHALLENGE_OK" "Full ephemeral DNF challenge (policycoreutils upgrade + mpstat/pcp-selinux-import) passed"
else
    skip_test "Full ephemeral network DNF challenge skipped (pass --with-dnf to include)"
fi

suite_summary
