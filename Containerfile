# ==============================================================================
# Stage 1: Build the hardened LD_PRELOAD shim for snap-confine
# ==============================================================================
FROM registry.fedoraproject.org/fedora:45 AS shim-builder

RUN dnf install -y gcc glibc-devel && \
    dnf clean all

COPY shim/snap-container-shim.c /src/snap-container-shim.c
RUN mkdir -p /out && \
    gcc -shared -fPIC -O2 -Wall -Wextra -Werror \
        /src/snap-container-shim.c -o /out/snap-container-shim.so -ldl && \
    chmod 0755 /out/snap-container-shim.so

# ==============================================================================
# Stage 2: Runtime Fedora 45 container with stock snapd + base fixes
# ==============================================================================
FROM registry.fedoraproject.org/fedora:45

# Core runtime packages (snapd + ssh-keygen for device auth + sudo/ps/which)
RUN dnf install -y snapd openssh-clients sudo procps-ng which && \
    dnf clean all

# 1. Standard /snap symlink expected by classic and strict snaps
RUN ln -s /var/lib/snapd/snap /snap

# 2. Prevent RPM SELinux scriptlet failures inside container overlayfs
RUN mkdir -p /etc/rpm && \
    echo "%__transaction_selinux %{nil}" >> /etc/rpm/macros

# 3. Remove squashfuse so snapd emits native kernel squashfs mount units
#    (Fedora Atomic host /sbin is immutable; host kernel mounts squashfs directly)
RUN rm -f /usr/bin/squashfuse

# 4. Wrap systemctl with SYSTEMD_IGNORE_CHROOT=1 for host systemd communication
COPY scripts/container/systemctl-wrapper.sh /usr/local/sbin/systemctl-wrapper.sh
RUN cp -a /usr/bin/systemctl /usr/bin/systemctl.orig && \
    install -m 0755 /usr/local/sbin/systemctl-wrapper.sh /usr/bin/systemctl && \
    rm -f /usr/local/sbin/systemctl-wrapper.sh

# 5. Install snap-confine preload shim and register in /etc/ld.so.preload
#    Stored at /usr/local/lib64 (immutable fallback) and /var/lib/snapd (visible
#    inside strict snap sandboxes after pivot_root).
#    Also provide /etc/snap-container-env so snap-confine detects container
#    mode without writing /run/systemd/container onto the host's /run/systemd.
COPY --from=shim-builder /out/snap-container-shim.so /usr/local/lib64/snap-container-shim.so
COPY --from=shim-builder /out/snap-container-shim.so /var/lib/snapd/snap-container-shim.so
RUN chmod 0755 /usr/local/lib64/snap-container-shim.so /var/lib/snapd/snap-container-shim.so && \
    echo "/var/lib/snapd/snap-container-shim.so" > /etc/ld.so.preload && \
    chmod 0644 /etc/ld.so.preload && \
    printf "podman\n" > /etc/snap-container-env && \
    chmod 0644 /etc/snap-container-env

# 6. Environment & shell profile defaults
ENV SYSTEMD_IGNORE_CHROOT=1 \
    SNAPD_STANDBY_WAIT=999999h \
    TERMINFO_DIRS="/etc/terminfo:/lib/terminfo:/usr/share/terminfo:/var/lib/snapd/hostfs/usr/share/terminfo:/var/lib/snapd/hostfs/mnt/host/usr/share/terminfo" \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/snap/bin:/var/lib/snapd/snap/bin"

RUN echo 'export PATH="$PATH:/snap/bin:/var/lib/snapd/snap/bin"' > /etc/profile.d/snapd.sh && \
    echo 'export TERMINFO_DIRS="${TERMINFO_DIRS:-/etc/terminfo:/lib/terminfo:/usr/share/terminfo:/var/lib/snapd/hostfs/usr/share/terminfo:/var/lib/snapd/hostfs/mnt/host/usr/share/terminfo}"' >> /etc/profile.d/snapd.sh && \
    echo '[ -z "$XDG_RUNTIME_DIR" ] && export XDG_RUNTIME_DIR="/run/user/$(id -u)"' > /etc/profile.d/xdg-runtime-dir.sh && \
    echo 'PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/snap/bin:/var/lib/snapd/snap/bin"' >> /etc/environment && \
    echo 'TERMINFO_DIRS="/etc/terminfo:/lib/terminfo:/usr/share/terminfo:/var/lib/snapd/hostfs/usr/share/terminfo:/var/lib/snapd/hostfs/mnt/host/usr/share/terminfo"' >> /etc/environment

# 7. Container supervisor entrypoint
COPY scripts/container/container-init.sh /usr/local/bin/container-init
RUN chmod 0755 /usr/local/bin/container-init

CMD ["/usr/local/bin/container-init"]
