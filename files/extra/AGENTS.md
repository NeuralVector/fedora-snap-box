# AGENTS.md — Container Runtime Environment Guide

You are operating inside **`fedora-snap-box`**, a privileged Fedora Podman container integrated tightly with an immutable **Fedora Atomic / OSTree** host. This is **not** an isolated container or VM: it shares the host's kernel, process tree, cgroups, network, IPC, and systemd PID 1 while keeping its own Fedora RPM userland and isolated container `$HOME`.

---

## 1. Container vs. Host Architecture

- **Userland:** Fedora container image (`/etc/os-release`) with `dnf`, standard Fedora CLI tooling, and stock `snapd` (`snap`).
- **Host OS:** Immutable Fedora Atomic / OSTree host (visible at `/mnt/host/etc/os-release`).
- **Shared namespaces:** The container runs with `--pid=host`, `--cgroupns=host`, `--net=host`, `--ipc=host`, and host local timezone:
  - **Processes & PID 1:** `ps` and `/proc` show **all host processes** alongside container processes. **PID 1 is the host's `systemd`**, not a container init. The container supervisor (`/usr/local/bin/container-init`) runs as a regular process managing `snapd`.
  - **Network & ports:** `localhost` and all network interfaces are shared directly with the host. Listening on a port inside the container exposes it directly on the host.
  - **Hardware & kernel:** `/dev`, `/run/udev`, and `/sys/fs/cgroup` are shared read-write; host kernel modules are bind-mounted read-only at `/lib/modules`.

To verify at any time whether a shell is inside the container vs. on the host: `/mnt/host` exists inside the container (`cat /etc/fedora-snap-box.conf` also shows `CONTAINER_NAME`, `HOST_USER`, `HOST_UID`, and `HOST_GID`).

---

## 2. Filesystem & `$HOME` Layout

Always pay close attention to whether a path lives in container overlay storage, persistent host storage, or a shared host directory:

| Path (from inside container) | Backing Location | Behavior & Persistence |
| :--- | :--- | :--- |
| `/`, `/usr`, `/etc`, `/opt`, `/tmp` | Container overlay | Container-only OS root (except specific shared mounts below). Persists across restarts, lost if the container is recreated. |
| `/home/$USER` (`$HOME`) | Container overlay | **Isolated from host `$HOME`.** Intended for container/environment-specific app state and tool data. Not visible at `/var/home/$USER` on the host. |
| `/mnt/host/...` | Host `/` (`rslave`) | Live view of the entire host filesystem (subject to host permissions and OSTree read-only `/usr`). |
| `/mnt/host/var/home/<user>` (or `/mnt/host/home/<user>`) | Host user `$HOME` | Persistent host user files, projects, and personal data. (On Fedora Atomic, `/mnt/host/home` symlinks to `var/home`.) |
| `/var/lib/snapd` (`/snap` -> `/var/lib/snapd/snap`) | Shared host directory (`rw,rshared`) | Installed Snaps and snapd state persist on the host across container rebuilds. |
| `/run/user/<uid>` | Host `$XDG_RUNTIME_DIR` (`rw,rslave`) | Host Wayland socket, session D-Bus (`bus`), PipeWire, and desktop portal sockets. |
| `/etc/systemd/system`, `/run/systemd`, `/run/dbus/system_bus_socket`, `/sys/fs/cgroup` | Shared host system paths (`rw`) | Direct bridge to host PID 1 `systemd` and system D-Bus. |
| `/lib/modules` | Host `/lib/modules` (`ro`) | Read-only host kernel modules for tools/snaps that inspect modules or call `modprobe`. |

---

## 3. Running Commands Across Host and Container

### Running Host Commands from Inside the Container
Because host binaries (such as `flatpak`, `rpm-ostree`, `swaymsg`, `podman`, or host Flatpak apps) live on the host OS rather than inside the container, run them on the host via:

```bash
flatpak-spawn --host <command> [args...]
```

- `/usr/local/bin/flatpak-spawn` automatically strips the `/mnt/host` prefix from `--directory` or translates your current working directory so the host command runs in the matching host directory (falling back to host home `/var/home/$HOST_USER` if CWD only exists inside container overlay).
- **Important:** Working-directory translation does **not** rewrite arbitrary path arguments passed to `<command>`. If passing a host path inside `/mnt/host/...` as an argument to a host command, strip `/mnt/host` first (e.g., pass `/var/home/<user>/file`, not `/mnt/host/var/home/<user>/file`).

### GUI Apps, Clipboard, Portals, and Host Env
- `XDG_RUNTIME_DIR`, `DBUS_SESSION_BUS_ADDRESS`, and `WAYLAND_DISPLAY` are forwarded to the container session. Wayland GUI apps and `wl-copy` / `wl-paste` render/connect directly to the host compositor using the container's environment and `$HOME`.
- `/usr/local/bin/xdg-open` escapes `/snap.*` cgroup slices before calling `flatpak-xdg-open`, allowing URL/file opening via the host's `xdg-desktop-portal` even from confined or classic snaps.
- `/usr/local/bin/host-env` lets you launch a container command with host session environment variables (`host-env <cmd>`), or temporarily point `HOME` to host home (`host-env --home <cmd>`).

### Host -> Container Entry (`enter-container`)
- On the host, processes enter this container via `enter-container` (rootlessly over `/run/podman/podman.sock`).
- Note that background desktop tools on the host (for example bar widgets or launchers calling `enter-container <cmd>`) may rely on this container staying running during an active user session.

---

## 4. `systemd` / `systemctl` Warning

**`/usr/bin/systemctl` is wrapped (`/usr/local/bin/systemctl-wrapper.sh`) with `SYSTEMD_IGNORE_CHROOT=1` and talks directly to HOST PID 1 `systemd`.**

- `systemctl` and `systemctl --user` inspect and control **host** units (including host-mounted Snap `.mount` and `.scope` units), **not** an isolated container systemd instance.
- Inside this container, daemons like `snapd` are supervised by `/usr/local/bin/container-init`, not systemd units.
- **Do not** stop/disable host units, run `systemctl daemon-reexec`, or execute `systemctl reboot` / `systemctl poweroff` from inside the container unless explicitly requested by the user to act on the host OS.

---

## 5. Package Management, `sudo`, and System Safeguards

### Installing Software
- **Fedora packages (CLI tools, compilers, libraries):** Use `sudo dnf install <pkg>` inside the container. RPMs install cleanly into the container overlay.
- **Snap packages:** Use `snap install <pkg>` (requires `snapd` running; snap binaries live under `/snap/bin` and `/var/lib/snapd/snap/bin`). Snaps mount via native host **kernel `squashfs`** mounts rather than `squashfuse`.
- **Host GUI apps / Flatpaks:** Do not try to modify host `/usr` (`/mnt/host/usr` is immutable OSTree); use `flatpak-spawn --host flatpak ...` for host Flatpaks.

### `sudo` Behavior
- Interactive container users belong to `wheel` and **require a password for `sudo`** (`sudo -n` fails by default unless a specific host-configured exception exists in `/etc/sudoers.d/`). `/etc/sudoers.d/99-snap-box-sudo` preserves `SYSTEMD_IGNORE_CHROOT`.

### Intentional Protections — Do Not Alter or Bypass
- **SELinux preload shim (`/etc/ld.so.preload` -> `/var/lib/snapd/snap-container-shim.so`):** Redirects `snap-confine` / `snap-update-ns` / `snap-discard-ns` `/proc/1/*` lookups to the container mount namespace and blocks writes to host SELinux policy/enforce files. **Do not** remove `/etc/ld.so.preload` or replace the shim.
- **SELinux & RPM stubs (`/etc/rpm/macros.snap-box` and `/usr/local/bin/{load_policy,fixfiles,semodule}`):** Neutralize RPM SELinux scriptlets and relabeling tools so `dnf install`/`upgrade` inside the container never alters host SELinux policy, crawls `/mnt/host`, overwrites `/usr/bin/xdg-open`, or restores `squashfuse`. **Do not** delete these stubs or macros, and **do not** install `squashfuse` (it would break Snap mounting against immutable host `/sbin`).
- **Local Snap SELinux file contexts (`/etc/selinux/targeted/contexts/files/file_contexts.local`):** Automatically synced at container startup by `container-init` to match the container's active SELinux MCS categories for `/root/snap` and `/home/<user>/snap`.
