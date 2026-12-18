# Supported Platforms & Hardware Requirements

[← Back to README](../README.md)

## Table of Contents

- [Supported platforms](#supported-platforms)
  - [Fedora](#fedora)
  - [openSUSE](#opensuse)
  - [Desktop environments](#desktop-environments)
  - [Virtual Machines & WSL](#important-virtual-machines--wsl)
- [Hardware Requirements](#hardware-requirements)
  - [Friendly reminder, bois...](#friendly-reminder-bois)

---

## Supported platforms

**First thing I want to make clear:** Feel free to use this on any supported `stable` version of supported distro below. By using this script, make sure you understand what are you doing with it, I will not responsible for any cases of system crashes, kernel panic,... due to misuses or risking on pre-release versions (as warned) - use at your own risk.

### Fedora
- **Minimum supported version:** **Fedora 40** (`<40` will automatically blocked by the scripts).
- Any **non-EOL versions** are fully supported (currently 43/44/45), any **Beta/Pre-release or EOL versions** are not intended for this script (although you can still try on Fedora 40/41/42 if you want, at your own risk).
- **Atomic (immutable)**: Strongly recommended using Bazzite instead since this script is meant for `dnf` only & not supported straight `rpm-ostree` deployment.

### openSUSE
- **Tumbleweed / Slowroll:** Fully supported.
- **Leap (LTS) — Partial / Best-Effort Support:** Steam-ify installation script includes Leap compatibility patches (including an OBS `games:tools` fallback for `gamescope`). As for now, **Leap 16+** is strongly preferred over **Leap 15.6** (whose older kernel, Mesa, and XWayland stack may still cause glitches in Gaming Mode) — use at your own risk.
- **Immutables (Aeon / Kalpa / MicroOS)** are NOT supported.

### Desktop environments
- **Short answer:** KDE Plasma 6.x & GNOME 46+ only, as mentioned above.
- **Long answer:** KDE Plasma (from 6.x & later) is the top-pick since it was SteamOS main DE & more friendly on deep customizing too. GNOME (from 46 & later) is also supported in both distros, Fedora with mainly Bazzite & openSUSE with ChimeraOS.

### [IMPORTANT] Virtual Machines & WSL
- **WSL / WSL2:** **NOT supported** (hard-blocked in scripts). WSL lacks a Linux display manager and hardware DRM/KMS scanout for Gamescope, and WSL2 uses the Windows host GPU driver rather than Linux kernel modules.
- **Standard VMs (virtual GPU — `virtio-gpu`, `qxl`, `vmwgfx`, `vboxvideo`):** **Not supported for Gaming Mode.** Gamescope requires a real Vulkan 1.3+ GPU with DMA-BUF and atomic KMS; virtual GPUs usually black-screen or crash-loop in standalone Gamescope (usable only for dry-testing scripts with autologin left off).
- **VMs with PCIe GPU Passthrough (KVM/QEMU + VFIO, Proxmox, etc.):** **Supported** like bare metal since the guest sees a physical AMD, NVIDIA, or Intel GPU. Remove/disable any extra virtual display adapter (`virtio-gpu`/`qxl`/`bochs`) if Gamescope binds to the wrong output.

## Hardware Requirements

To run Steam-ify reliably:
- **CPU / Architecture:** 64-bit processors (`amd64`). A legacy/ancient Intel CPU (4/5th Gen or below with `hasvk` iGPU or older) or AMD Pre-Ryzen/Athlon (with GCN3/4 iGPU or older) might be fine to run standalone (iGPU deactivated), but they are **severely NOT recommended** due to **unsupported drivers or outdated graphics libraries**, which may lead to extremely poor performance or serious problems.
- **GPU (Vulkan 1.3+ with DMA-BUF & atomic DRM/KMS):**
  + **AMD:** Radeon RX 400 (Polaris) / Vega / RDNA or newer (GCN5+ `amdgpu` w/ Mesa RADV Vulkan from 1.3+/1.4) — best out-of-the-box standalone Gamescope experience, including single-GPU and AMD Advantage dual-AMD laptops.
  + **NVIDIA:** GTX 900 (Maxwell) or newer with NVIDIA driver `555+` (`nvidia-drm.modeset=1 nvidia-drm.fbdev=1`; Pascal/Maxwell/Volta use legacy `580xx`). See [NVIDIA GPUs & Known Gamescope Overlay Issues](./NOTES.md#nvidia-gpus--known-gamescope-overlay-issues) before you install.
  + **Intel (Standalone Gamescope):** **12th Gen (Alder Lake / Xe-LP) or newer**, Core Ultra (Xe-LPG / Xe2), or discrete **Intel Arc (Alchemist / Battlemage)** — switching to the modern `xe` kernel driver is strongly recommended on Gen12 / Alchemist (default on Battlemage). **6th–11th Gen Intel `i915` iGPUs** are NOT recommended for standalone Gamescope (if paired with a dGPU, **disable internal Intel graphics in BIOS for best performance without Nested** only if you could so, or use Nested Wayland Full-dGPU Mode to stay in Hybrid mode).
- **Display & Firmware:** Real hardware GPU connected to a physical display (or KVM/VFIO PCIe GPU passthrough). Standard virtual-GPU VMs and WSL are not supported. UEFI Secure Boot is supported (MOK enrollment is handled automatically in NVIDIA driver setup script).

### Friendly reminder, bois...
Although NVIDIA is supported (as for gamescope), still I'm **highly NOT recommending** them for gamescope on Linux due to various of moderate to critical issues that you might ran into. Me myself spend at least 2-3 days trying to debug and fix it (with LLM supports) on my Dell Precision 7530 - the one build machine that I used to test this script on my own. I almost gave up until one of my friend encourage me to continue testing it with him, I do continue to.
