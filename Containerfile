# ==============================================================================
# Fedora 45 Snap Box Image - Stock snapd + LD_PRELOAD shim + host portal tools
# ==============================================================================
FROM registry.fedoraproject.org/fedora:45

ARG PREINSTALLED_PACKAGES="snapd openssh-clients sudo procps-ng which flatpak-xdg-utils wl-clipboard ncurses"

ENV SYSTEMD_IGNORE_CHROOT=1 \
    SNAPD_STANDBY_WAIT=999999h \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/snap/bin:/var/lib/snapd/snap/bin"

COPY shim/snap-container-shim.c /tmp/snap-container-shim.c

# Single DNF phase: install runtime packages + temporary compiler deps, compile
# snap-container-shim.so, strip temporary compiler deps, and set base symlinks.
RUN BUILD_DEPS="" && \
    for pkg in gcc glibc-devel; do \
        case " $PREINSTALLED_PACKAGES " in \
            *" $pkg "*) ;; \
            *) rpm -q "$pkg" >/dev/null 2>&1 || BUILD_DEPS="$BUILD_DEPS $pkg" ;; \
        esac; \
    done && \
    dnf install -y $PREINSTALLED_PACKAGES $BUILD_DEPS && \
    mkdir -p /usr/local/lib64 /var/lib/snapd && \
    gcc -shared -fPIC -O2 -Wall -Wextra -Werror \
        /tmp/snap-container-shim.c -o /usr/local/lib64/snap-container-shim.so -ldl && \
    install -m 0755 /usr/local/lib64/snap-container-shim.so /var/lib/snapd/snap-container-shim.so && \
    chmod 0755 /usr/local/lib64/snap-container-shim.so && \
    rm -f /tmp/snap-container-shim.c && \
    if [ -n "$BUILD_DEPS" ]; then dnf remove -y $BUILD_DEPS; fi && \
    dnf clean all && \
    ln -sf /var/lib/snapd/snap /snap && \
    rm -f /usr/bin/squashfuse && \
    if [ -x /usr/bin/flatpak-xdg-open ]; then \
        ln -sf /usr/bin/flatpak-xdg-open /usr/local/bin/xdg-open && \
        ln -sf /usr/bin/flatpak-xdg-open /usr/bin/xdg-open; \
    fi

# Preserve stock systemctl and wrap it with SYSTEMD_IGNORE_CHROOT=1
COPY scripts/container/systemctl-wrapper.sh /usr/local/sbin/systemctl-wrapper.sh
RUN cp -a /usr/bin/systemctl /usr/bin/systemctl.orig && \
    install -m 0755 /usr/local/sbin/systemctl-wrapper.sh /usr/bin/systemctl && \
    rm -f /usr/local/sbin/systemctl-wrapper.sh

# Static container configuration (/etc/environment, /etc/ld.so.preload,
# /etc/snap-container-env, /etc/profile.d/*, /etc/rpm/*, /etc/sudoers.d/*, SELinux)
COPY --chown=root:root files/container/ /
RUN chmod 0644 /etc/environment /etc/ld.so.preload /etc/snap-container-env \
               /etc/profile.d/snapd.sh /etc/profile.d/xdg-runtime-dir.sh \
               /etc/rpm/macros.snap-box \
               /etc/selinux/targeted/contexts/files/file_contexts.local && \
    chmod 0440 /etc/sudoers.d/99-wheel-nopasswd

# Container supervisor entrypoint and provisioning helpers
COPY scripts/container/setup-user.sh /usr/local/sbin/setup-user.sh
COPY scripts/container/container-init.sh /usr/local/bin/container-init
RUN chmod 0755 /usr/local/sbin/setup-user.sh /usr/local/bin/container-init

CMD ["/usr/local/bin/container-init"]
