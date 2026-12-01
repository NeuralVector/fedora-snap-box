# Fedora Snap Box (`fedora-snap-box`)

Reproducible, 100% revertable Podman container setup for running stock Fedora `snapd` and both strict and classic Snap packages on **Fedora Sway Atomic** (or Silverblue / Kinoite) with native host process (`--pid=host`), cgroup (`--cgroupns=host`), network (`--net=host`), IPC (`--ipc=host`), and filesystem (`/mnt/host:rslave`) sharing.

---

## Architecture Overview

Running stock `snap-confine` inside a `--pid=host` container on an Atomic/OSTree host normally fails for two reasons:
1. **`snap-confine` PID 1 assumptions:** It probes `/proc/1/root/usr/libexec/snapd/snap-confine`, `/proc/1/root/snap`, and calls `setns("/proc/1/ns/mnt")`, pulling the process out of the container onto the host ostree root where `snapd` is not installed.
2. **Podman cgroup namespace mismatch:** Podman's default `--cgroupns=private` virtualizes `/proc/self/cgroup` to `0::/`, causing `snap-update-ns` to freeze its own process when walking `/sys/fs/cgroup`.

### Core Base Solutions
| Component | Problem Solved | Implementation |
| :--- | :--- | :--- |
| **`snap-confine` Preload Shim** | Allows unmodified Fedora RPM `snapd` + `snap-confine` under `--pid=host` | [`shim/snap-container-shim.c`](shim/snap-container-shim.c) built in [`Containerfile`](Containerfile), synced into `/var/lib/snapd/snap-container-shim.so`, scoped strictly to `snap-confine`/`snap-update-ns`/`snap-discard-ns` via `/etc/ld.so.preload`. |
| **Aligned Namespaces** | Host process visibility + prevents `snap-update-ns` self-freeze | `--pid=host` + `--cgroupns=host` + `--net=host` + `--ipc=host` + `-v /:/mnt/host:rslave`. |
| **Kernel SquashFS Mounts** | Fedora Atomic `/sbin` is read-only for `fuse.squashfuse` helpers | Removes `/usr/bin/squashfuse` inside container so `snapd` creates native kernel `squashfs` loop mounts; extracts `snappy.pp.bz2` directly from `snapd-selinux` onto the host. |
| **Host Systemd Bridge** | Lets container `snapd` & `systemctl` talk to host PID 1 systemd | Wraps `/usr/bin/systemctl` with `SYSTEMD_IGNORE_CHROOT=1` and supervises `snapd` with `SNAPD_STANDBY_WAIT=999999h`. |
| **Desktop Portal & Browser Integration** | Allows Snap applications (strict/classic), CLI tools (`gh`, etc.), and `flatpak-spawn --host` to integrate seamlessly with the host | Custom [`files/container/usr/local/bin/xdg-open`](files/container/usr/local/bin/xdg-open) escapes snap scopes before delegating to `flatpak-xdg-open`; [`files/container/usr/local/bin/flatpak-spawn`](files/container/usr/local/bin/flatpak-spawn) translates `/mnt/host` working directories for `--host` commands. |
| **RPM OverlayFS & Policy Protection** | Prevents RPM SELinux scriptlets from overwriting host kernel policy or freezing on relabels | `%__transaction_selinux %{nil}` + `%selinux_* %{nil}` in `/etc/rpm/macros.snap-box`; neutralized `/usr/local/bin/{load_policy,fixfiles,semodule}` no-op wrappers preventing container packages from replacing host SELinux policy or crawling shared host mounts. |
| **Clean Reboot Shutdown** | Prevents 45s `libpod-conmon-*.scope` hang when rebooting while container is running (Podman `#19815`) | `fedora-snap-box-shutdown.service` + `libpod-conmon-.scope.d` `After=` drop-in stops the container before `conmon` scope teardown. |
| **100% Host Revertability** | Clean teardown restoring pre-setup host state | [`setup.sh`](setup.sh) records pre-existing host state in `/var/lib/fedora-snap-box.state`; [`revert.sh`](revert.sh) restores exact baseline. |

---

## Project Structure (General vs Scenario/App Separation)

```text
fedora-snap-box/
├── Containerfile                       # Single-phase Fedora 45 + shim + stock snapd build
├── setup.sh                            # Modular host + container deployment (records manifest)
├── revert.sh                           # Full 100% host & container revert (requires root)
├── shim/
│   └── snap-container-shim.c           # LD_PRELOAD shim for snap-confine & SELinux write guard
├── files/
│   ├── container/                      # Static config/wrappers for container (/etc, /usr/local/bin)
│   └── host/                           # Static systemd drop-ins & shutdown unit for host
└── scripts/
    ├── container/                      # Container-internal runtime & setup scripts
    │   ├── container-init.sh           # Shim sync, /run/user prep, snapd supervisor loop
    │   ├── setup-user.sh               # Container user/group provisioning helper
    │   └── systemctl-wrapper.sh        # SYSTEMD_IGNORE_CHROOT=1 systemctl wrapper
    ├── general/                        # General host/container wrappers
    │   ├── enter-container.sh          # Rootless entry via /run/podman/podman.sock
    │   └── host-env.sh                 # General host session/desktop env bridge
    ├── scenarios/                      # Scenario-specific opt-in bridges
    │   ├── setup-ssh.sh                # Loopback OpenSSH bridge for Zed Remote / host SSH
    │   └── snap-host-bridge.sh         # Bridge host D-Bus/systemd-user into a strict snap
    └── apps/                           # Application-dedicated setup/compat scripts
        ├── setup-btop-snap.sh          # Install btop snap + telemetry plugs (--undo/--status)
        └── patch-ruby-snap.sh          # Fedora 45 OpenSSL 3 / CA cert compat for ruby snap
└── tests/
    ├── run-tests.sh                    # Master test runner (--fast, --all, --with-dnf, --with-revert)
    ├── lib/assert.sh                   # Shared test assertions and container/host helpers
    ├── 01-host-and-setup.sh            # Host state, systemd ordering, built image & manifest checks
    ├── 02-container-env.sh             # Namespaces (--pid/cgroup/tz), /mnt/host rw, UID/GID & terminfo
    ├── 03-shim-and-selinux.sh          # Preload shim scoping, MCS labels & SELinux kernel write guard
    ├── 04-snapd-and-snaps.sh           # Snapd health, kernel squashfs, strict (btop) & classic snaps
    ├── 05-portal-and-wrappers.sh       # enter-container, host-env, snap-host-bridge & xdg-open escape
    └── 06-systemd-and-revert.sh        # systemctl wrapper, upgrade resilience & revert roundtrip
```

---

## Quickstart

### 1. Deploy Base Container (On-Demand Mode)
```bash
sudo ./setup.sh -u "$USER"
```
By default, [`setup.sh`](setup.sh) provisions the container with `--restart=no` and stops it afterward so it never runs on boot or idles unnecessarily. Pass `--start` if you want it left running immediately after setup.
*(If your shell hasn't reloaded the `podman` group yet, open a new terminal or run `newgrp podman`.)*

### 2. Start & Enter On Demand
```bash
enter-container            # Auto-starts container if stopped, waits for snapd, opens shell
enter-container --status   # Check running/stopped status without sudo
enter-container --stop     # Stop container cleanly when finished (no sudo)
```

### 3. Optional Application / Scenario Scripts
* **Install & configure `btop` snap:**
  ```bash
  ./scripts/apps/setup-btop-snap.sh --apply
  enter-container btop
  ```
* **Patch classic `ruby` snap on Fedora 45:**
  ```bash
  enter-container sudo snap install --classic ruby
  ./scripts/apps/patch-ruby-snap.sh --apply
  ```
* **Connect Flatpak Zed (or host SSH) directly into the container environment:**
  ```bash
  ./scripts/scenarios/setup-ssh.sh --apply
  # Then in Zed: Command Palette -> "projects: open remote" -> fedora-snap-box
  # Open project under /mnt/host/var/home/<user>/...
  ```
* **Bridge host session sockets to a specific strict snap (`uvenv_dev`, etc.):**
  ```bash
  ./scripts/scenarios/snap-host-bridge.sh --apply <snap-name>
  ```

### 4. Verification Test Suite
Run automated end-to-end tests covering host isolation, shim scoping, SELinux scriptlet safety, snaps, portal wrappers, and `systemctl` resilience:
```bash
sudo ./tests/run-tests.sh                # Safe non-destructive integration suite
sudo ./tests/run-tests.sh --all          # Include ephemeral DNF policycoreutils/pcp-selinux & on-demand stop tests
sudo ./tests/run-tests.sh --with-revert  # Opt-in destructive revert.sh -> setup.sh roundtrip
```

### 5. Full Host Revert (100% Reversible)
```bash
sudo ./revert.sh
```
Use `--keep-image` to preserve the built Podman image for fast redeployment.
