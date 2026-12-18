# Steam-ify

Transform your boring Fedora / openSUSE single desktop environment into SteamOS-like behaviour, compatible with KDE Plasma or GNOME. It also included an NVIDIA driver setup for ease to go, without having time wasted.

## Table of Contents

- [Supported platforms](#supported-platforms)
  - [Fedora](#fedora)
  - [openSUSE](#opensuse)
  - [Desktop environments](#desktop-environments)
  - [Virtual Machines & WSL](#important-virtual-machines--wsl)
- [Hardware Requirements](#hardware-requirements)
- [How to install](#how-to-install)
  - [Main](#main)
  - [NVIDIA driver setup & installation](#for-nvidia-users-only-nvidia-driver-setup--installation)
  - [Auto-mount multiple SSDs](#auto-mount-multiple-ssds)
- [Hardware & Desktop Notes](#hardware--desktop-notes)
  - [NVIDIA GPUs & Known Gamescope Overlay Behavior](#nvidia-gpus--known-gamescope-overlay-behavior)
  - [Intel GPUs (iGPU-Only, Hybrid & Dual-Intel Arc)](#intel-gpus-igpu-only-hybrid--dual-intel-arc)
  - [AMD Advantage / Dual-AMD Hybrid Systems](#amd-advantage--dual-amd-hybrid-systems-eg-rog-zephyrus-g14-2022-framework-16)
  - [GNOME / GDM Notes](#gnome--gdm-notes)
  - [Custom Startup Movie](#custom-startup-movie)
- [Emergency Recovery & troubleshooting (TTY)](#emergency-recovery--troubleshooting-tty)
- [Testing Matrix](#testing-matrix)
- [FAQ](#faq)
- [Credits](#credits)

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
  + **NVIDIA:** GTX 900 (Maxwell) or newer with NVIDIA driver `555+` (`nvidia-drm.modeset=1 nvidia-drm.fbdev=1`; Pascal/Maxwell/Volta use legacy `580xx`). See [NVIDIA GPUs & Known Gamescope Overlay Behavior](#nvidia-gpus--known-gamescope-overlay-behavior) before you install.
  + **Intel (Standalone Gamescope):** **12th Gen (Alder Lake / Xe-LP) or newer**, Core Ultra (Xe-LPG / Xe2), or discrete **Intel Arc (Alchemist / Battlemage)** — switching to the modern `xe` kernel driver is strongly recommended on Gen12 / Alchemist (default on Battlemage). **6th–11th Gen Intel `i915` iGPUs** are NOT recommended for standalone Gamescope (if paired with a dGPU, **disable internal Intel graphics in BIOS for best performance without Nested** only if you could so, or use Nested Wayland Full-dGPU Mode to stay in Hybrid mode).
- **Display & Firmware:** Real hardware GPU connected to a physical display (or KVM/VFIO PCIe GPU passthrough). Standard virtual-GPU VMs and WSL are not supported. UEFI Secure Boot is supported (MOK enrollment is handled automatically in NVIDIA driver setup script).

### Friendly reminder, bois...
Although NVIDIA is supported (as for gamescope), still I'm **highly NOT recommending** them for gamescope on Linux due to various of moderate to critical issues that you might ran into. Me myself spend at least 2-3 days trying to debug and fix it (with LLM supports) on my Dell Precision 7530 - the one build machine that I used to test this script on my own. I almost gave up until one of my friend encourage me to continue testing it with him, I do continue to.

## How to install
**For Intel (w. or w/o dGPU) users, read [this](#intel-gpus-igpu-only-hybrid--dual-intel-arc) before install.**

### Main
Just download this repo straight at GitHub here or clone this repo by
```
git clone https://github.com/itsurboimasarou/steam-ify -b firefly
```

Then, extract the archive (if download straight from GitHub), get into the extracted/cloned folder, run the script in your terminal with
```
sudo bash 02-steam-ify.sh
``` 
and type `1` to start the installation. Follow through the guidance steps in the script to install everything and that's it!

**Recommedations (for session deployment):**
- **Fedora:** Pick Bazzite COPR if you using GNOME (as prioritized), you could also pick that on KDE Plasma but ChimeraOS one seems better for safe-fallback.
- **openSUSE:** Since Bazzite COPR is made only for Fedora, the script will automatically use ChimeraOS deployment instead.

**Next-reboot session policy (Step 6):**
- Choose between **Gaming Mode** (default), **Desktop Mode**, or **Return to last entered session** (`/etc/steamos-boot-mode.conf`, changeable anytime via `--repair` Step 6).
- *Note:* On a 1st-time install with **Return to last entered session** (and autologin enabled), the first reboot will boot into Gamescope first — session remembrance takes effect after that first reboot.

To uninstall, run the uninstaller script with
```
sudo bash 00-steam-ify-remove.sh
```
and follow guidance steps to remove & restore everything back to normal, you're done! (Note that this uninstaller script can also run on your OS recovery/installation media in case of troubleshooting)

### [For NVIDIA users only] NVIDIA driver setup & installation
Run this command
```
sudo bash 01-nvidia-setup.sh
```
> **Note on Driver Signing (MOK) — UEFI + Secure Boot only:**
> - **UEFI with Secure Boot enabled:** On **Fedora** (and **openSUSE proprietary G06 KMP** if no root password set before), you will be asked to create a one-time MOK password, just type anything you want (e.g., `fedora`) & memorize it. On the next reboot, choose **Enroll MOK → Continue → Yes** on the blue MOK Manager screen and enter that password so the NVIDIA kernel module is allowed to load. *(On openSUSE, the **Open signed KMP** packages are pre-signed by openSUSE and normally do not require manual MOK enrollment. For **proprietary G06 KMP** a.k.a legacy driver, it would automatically setup MOK enrollment with your root password if you have one.)*
> - **Secure Boot disabled (or Legacy BIOS):** MOK signing is not required and is skipped automatically — just reboot once the script completes.

### Auto-mount multiple SSDs
Run this command
```
sudo bash 03-ssd-mounter.sh
```
Pick the right drive from the list that you want it to get auto-mount on Steam Gaming Mode. Note that **it is strongly recommended to have a clean-formatted drive first before run this script**, you might not wanted to get your data messed up in your will-mount drive during the process.

## Hardware & Desktop Notes

### NVIDIA GPUs & Known Gamescope Overlay Issues
- **Cursor-hide black screen mitigation ([ValveSoftware/gamescope#1252](https://github.com/ValveSoftware/gamescope/issues/1252)):** Applied **automatically for legacy pre-Turing NVIDIA GPUs only** (Maxwell / Pascal / Volta on `580xx`, PCI ID `< 0x1e00`, across both KDE Plasma and GNOME; **Turing+ / GTX 16xx / RTX 20xx+ keeps clean stock explicit sync**). On standalone legacy NVIDIA DRM, Steam-ify sets `GAMESCOPE_DISABLE_EXPLICIT_SYNC=1`, installs `/etc/gamescope/scripts/50-nvidia-drm-fix.lua` and the `/usr/local/libexec/steamos-nvidia-keepalive` invisible `GAMESCOPE_EXTERNAL_OVERLAY` + cursor-wake helper, and sets `--hide-cursor-delay 86400000`. *(On **legacy NVIDIA - Pascal**, also keep MangoHud / Steam Performance Overlay Level 1+ enabled if any game still triggers a black overlay when hiding the cursor.)*
- **Known upstream bug — black backing behind Steam menus & toast notifications ([ValveSoftware/gamescope#2171](https://github.com/ValveSoftware/gamescope/issues/2171)):**
  - When `steamwebhelper` renders on NVIDIA GLX (`libGLX_nvidia`) inside Gamescope's internal `Xwayland`, NVIDIA omits `GLX_EXT_texture_from_pixmap` from `glXQueryExtensionsString()`. As a result, Steam falls back to opaque 24-bit popup windows, showing a **solid black rectangle underneath transparent Steam menus and notifications**.
  - This seems like a general problem happen on **all** NVIDIA GPUs (including legacy Pascal GTX 10-series, RTX 20+ a.k.a Turing+ even on the latest drivers). Currently I can't do anything about this until Valve (might) potetially fix it on their own, or NVIDIA (but probably not their legacy GPUs)
  - **For best performance on hybrid laptops:** Disable internal Intel graphics (*Switchable Graphics* Off or BIOS Discrete-only MUX) or connect an external display directly to an NVIDIA-wired port to run native **Standalone Gamescope** (default) on NVIDIA with zero nested overhead. If you want to keep Hybrid mode for Desktop Mode battery life, choose **Nested Wayland — Full NVIDIA dGPU Mode** (`[2]`) in Step 3.

### Intel GPUs (iGPU-Only, Hybrid & Dual-Intel Arc)
> **Note:** Older **6th–11th Gen Intel UHD / Iris Xe** GPUs on the legacy `i915` kernel driver are **not recommended/intended** for standalone Gamescope DRM due to upstream modifier/artifact bugs (`drmModeAddFB2WithModifiers failed: Invalid argument`).

Steam-ify handles Intel systems cleanly:
1. **Intel + NVIDIA or AMD dGPU Hybrid:**
   - **Recommended for Best Performance (Disable Internal Graphics / BIOS MUX — no Nested overhead):** On desktops or workstations (like Dell Precision 7000 series) / modern systems with *Switchable Graphics* or a MUX switch, **disable internal Intel graphics in BIOS** (or plug an external monitor directly into a dGPU-wired port) and run Step 3 — Steam-ify runs **Standalone Gamescope** natively on your dGPU (`nvidia_only` / `amd_only`, or via `VULKAN_ADAPTER` on an external dGPU display) with zero Intel `i915` in the display path and zero nested overhead.
   - **Standalone Gamescope (`[1]` in Step 3):** Runs bare-metal `gamescope-session-steam.desktop` directly on DRM/KMS (automatically binds natively to the dGPU via `VULKAN_ADAPTER` if a monitor is plugged into the dGPU; otherwise runs with `i915` mitigations on built-in `eDP-1` while offloading games to your dGPU — note that 6th–11th Gen `i915` on `eDP-1` may still show visual glitches/tearing).
   - **Nested Wayland — Full dGPU Mode (`[2]` in Step 3, for keeping Hybrid mode):** Keeps Hybrid mode for Desktop Mode battery life while running Gamescope (`--prefer-vk-device <dgpu>`), Steam UI, and all games 100% on your discrete NVIDIA or AMD GPU inside an isolated `kwin_wayland` (`KWIN_DRM_NO_DIRECT_SCANOUT=1` + `INTEL_DEBUG=noccs,norbc`) or `cage` host (`gamescope --backend sdl --force-grab-cursor`). Eliminates `i915` DRM glitches without changing BIOS settings. *(On NVIDIA GPUs, see the [gamescope#2171](https://github.com/ValveSoftware/gamescope/issues/2171) overlay note above.)*
2. **Dual-Intel Hybrid (Intel iGPU + Discrete Intel Arc GPU, e.g., UHD 770 + Arc A750/A770/B580 or Arc mobile):**
   - Steam-ify distinguishes the iGPU (`0000:00:02.0`) from the discrete Intel Arc GPU via `vulkaninfo` + PCI slot and routes OpenGL (`DRI_PRIME=pci-...`) and Vulkan/DXVK/VKD3D games (`MESA_VK_DEVICE_SELECT=8086:<arc_id>!`) to the Arc dGPU.
   - If your display is plugged directly into the Arc card (recommended on desktops, or disable iGPU in BIOS for best performance), Step 3 runs **Standalone Gamescope** natively on Arc (`VULKAN_ADAPTER=8086:<arc_id>`).
   - If your display is on the iGPU, Step 3 lets you pick **`[1]` Standalone Gamescope** (recommended on 12th Gen+ / `xe` iGPUs) or **`[2]` Nested Wayland — Full Intel Arc dGPU Mode** (keeps Hybrid mode without `i915` glitches on 6th–11th Gen iGPUs).
3. **Intel-Only (No dGPU):**
   - **12th Gen Alder Lake+ / Core Ultra / Single Intel Arc:** Runs **Standalone Gamescope** natively — opting into the **`xe` kernel driver** when prompted in Step 3 is recommended on Gen12 / Alchemist (Battlemage uses `xe` natively).
   - **6th–11th Gen `i915` (iGPU-only):** Uses **Standalone Gamescope** with Intel `ANV`/`i915` mitigations, with a warning that visual artifacts/tearing may still occur on older `i915` hardware without a dGPU.
4. **Optional `xe` Kernel Driver Switch (12th Gen+ / Xe-LP / Xe-LPG / Arc Alchemist):** Whenever an Intel GPU is on `i915` and its exact PCI device ID is supported by your running kernel's `xe` module (`modinfo -F alias xe`), Step 3 offers to opt into `xe` (`i915.force_probe=!<id> xe.force_probe=<id>`). Unsupported older GPUs (6th–10th Gen such as UHD 620/630) are never prompted, and Steam-ify Remover can revert back to `i915` anytime. *(Note: `xe` is opt-in/experimental on Gen12; test sleep/resume after rebooting.)*

### AMD Advantage / Dual-AMD Hybrid Systems (e.g., ROG Zephyrus G14 2022, Framework 16)
- Steam-ify distinguishes the AMD iGPU and AMD dGPU via `vulkaninfo` + `sysfs` (`mem_info_vram_total` / `boot_vga`).
- In Hybrid mode, Gamescope composites smoothly on the AMD iGPU while `CLIENTCMD` routes Steam and all OpenGL (`DRI_PRIME=pci-...`) and Vulkan/DXVK/VKD3D/Proton games (`MESA_VK_DEVICE_SELECT=1002:<dgpu_id>!`) to the discrete AMD GPU—keeping the dGPU asleep in `D3cold` while in Desktop Mode.
- If a display is wired directly to the AMD dGPU (MUX or external monitor), `VULKAN_ADAPTER` is configured automatically.

### GNOME / GDM Notes
- **Bazzite COPR** is prioritized by default on Fedora GNOME for smoother integration.
- **Slower Gamescope transition than KDE:** Loading or switching into Steam Gaming Mode (Gamescope) on GNOME/GDM may take noticeably longer than on KDE Plasma (GDM needs extra time to tear down GNOME session targets and hand off the display). Wait for at least 30 seconds to 1+ minute(s) on a blank screen at first load before assuming it froze.
- **Return to Gaming Mode** is added both as a **Gaming Mode** control directly in the **GNOME Quick Settings control menu** (top-right panel, via the *custom-built extension* in script — click the button to launch Gamescope immediately, or expand its submenu arrow to choose the next-reboot session: **Gaming Mode**, **Desktop Mode**, or **Last Entered Session**) and as an app entry in the GNOME App Grid (`~/.local/share/applications/`), where you can also pin it to your Dash.
- Under passwordless autologin, GNOME Keyring stays locked until unlocked manually in Desktop Mode (Steam is unaffected because it stores its own session token in `~/.local/share/Steam/local.vdf`).

### Custom Startup Movie
- Step 6 of Steam-ify installation (also re-runnable anytime via Repair Mode `[6]`) lets you keep **Steam's default startup movie** or install and apply a **custom `.webm` startup movie** via `~/.local/share/Steam/config/uioverrides/movies/` + Steam's `config.vdf`.
- Download any VP8/VP9 `.webm` boot video matching your monitor's resolution/aspect ratio (e.g., 16:9 1080p/1440p Steam Machine boot videos from [Steam Deck Repo](https://steamdeckrepo.com/)) and pass its path to Step 6 — the script copies it into `uioverrides/movies/` and applies it in `config.vdf` automatically (you can also switch or shuffle movies anytime under **Settings → Customization → Startup Movie** in Gaming Mode).

## Emergency recovery & troubleshooting (TTY)

It is **highly recommended** to have yourself an OS recovery/installation media in case of troubleshooting, this would make the process much easier to resolve.

If autologin or Gaming Mode ever fails to start, press **`Ctrl + Alt + F3`**, log in, and disable autologin:

- **Plasma Login Manager (Fedora 44/45+ KDE):**
  ```bash
  sudo rm -f /etc/plasmalogin.conf.d/zz-steamos-autologin.conf && sudo systemctl restart plasmalogin.service
  ```
- **SDDM (Fedora ≤43 KDE / openSUSE KDE):**
  ```bash
  sudo rm -f /etc/sddm.conf.d/zz-steamos-autologin.conf && sudo systemctl restart sddm.service
  ```
- **GDM (GNOME):**
  ```bash
  sudo sed -i 's/^AutomaticLoginEnable=True/AutomaticLoginEnable=False/' /etc/gdm/custom.conf && sudo systemctl restart gdm.service
  ```

Alternatively, you could run the Steam-ify remover script `00-steam-ify-remove.sh` to completely remove Steam-ify & restore your last backed-up state, or run the installer script again to redo the step.

## Testing Matrix

**Testing Device:** Dell Precision 7530

**Specs:**
- **Model:** Dell Precision 7530
- **CPU:** Intel Core i9-8950HK
- **RAM:** 32GB DDR4 2666MHz
- **GPU:** NVIDIA Quadro P3200 (Mobile) 6GB
- **Display:** IPS LCD 1920×1080 60Hz

| Distro | DE / DM | Hybrid (classic) | dGPU only | Gaming Mode | Switch to Desktop | Autologin | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Fedora 45 | KDE Plasma (Plasma Login) | ℹ️ | ✅ | ✅ | ✅ | ✅ | |
| Fedora 45 | GNOME (GDM) | ℹ️ | ✅ | ✅ | ✅ | ✅ |  |
| openSUSE Tumbleweed | KDE Plasma (SDDM) | ℹ️ | ✅ | ✅ | ✅ | ✅ | |
| openSUSE Tumbleweed | GNOME (GDM) | ℹ️ | ✅ | ✅ | ✅ | ✅ | |

## FAQ
### 1 - Are you using AI to create these?
Partially, it was my idea to create these scripts from the first place and I have some prototypes running on my own Fedora installation, but eventually I just ended up with black screen for most of the time. Gemma 4 is the truly savior of helping me fixed the issue and improve the codebase of the scripts and I just simply happy with it's solution & integration. I do whatever I could and just LLM improving it. And me, myself, reviewing, testing & approving the codebase, clearly, no more. If you are an anti-AI extremist, get out from this repo, this is kindly not for you - you have been warned.

### 2 - Why is this only support Fedora & openSUSE (and just KDE Plasma or GNOME)?
I was first planned to support Ubuntu/Debian, but eventually these distros came with too much disadvantages: newer version might be a late-comer in support, Vulkan & Wayland driver might get mismatched (for some point) or apt/ppa packages missing,... I mean I could get these working on my own (with newer Ubuntu version, not LTS) but it was a pain in the a**, I wasted too much time for the Intel/NVIDIA shenanigans & getting tired with it. By the way, this script is open-source so I think you might still be able to upgrade it on your own.

Other lightweight DE like XFCE, Cinnamon,... with LightDM are simply not the ideal & also not so friendly with Wayland or modern stuffs. They were meant to give lower-end system a simple life so just let them be as they were, I won't focus on those.

**To anybody asking Arch:** it is basically the SteamOS origin itself so why not just get straight into it? (I mean you could just install SteamOS straight on-the-way right?)

### 3 - What about COSMIC?
It is more likely in a near future, can't tell more about this right now.

### 4 - Will you support arm64?
Not for now, arm64 is more difficult & I just don't have a proper device for testing that. Apparently, some projects like [Armada](https://github.com/armada-os/armada) (Fedora `bootc` - immutable) or [Zaviya](https://github.com/hashtagbasit/Zaviya) (a straightly SteamOS port) are supporting it better, you might want to check out those instead.

## Credits

- **[Valve / Gamescope](https://github.com/ValveSoftware/gamescope)** — The Wayland micro-compositor powering SteamOS Gaming Mode.
- **[ChimeraOS (`gamescope-session` & `gamescope-session-steam`)](https://github.com/ChimeraOS/gamescope-session)** — Upstream standalone Gamescope session framework and Steam GamepadUI integration.
- **[Bazzite (`bazzite-org/bazzite`)](https://github.com/ublue-os/bazzite)** — Fedora COPR packaging of `gamescope-session-plus` and `gamescope-session-steam`.
- **[ProtonPlus](https://github.com/Vysp3r/ProtonPlus)** — Flatpak compatibility tool manager (`com.vysp3r.ProtonPlus`) for GE-Proton and custom Proton builds.
- **[MangoHud](https://github.com/flightlessmango/MangoHud)** — Performance overlay (`mangoapp`) integrated into Gamescope's quick-access controls.
- **[GOverlay](https://github.com/benjamimgois/goverlay)** & **[MangoJuice](https://github.com/radiolamp/mangojuice)** — Optional Flatpak GUI utilities for customizing MangoHud (`io.github.benjamimgois.goverlay` / `io.github.radiolamp.mangojuice`).
- **[RPM Fusion](https://rpmfusion.org/)** — Native Steam and NVIDIA `akmods` packages for Fedora.
- **[KDE Plasma](https://kde.org/)**, **[GNOME](https://www.gnome.org/)**, **[Cage](https://github.com/cage-kiosk/cage)**, **[Fedora](https://fedoraproject.org/)**, and **[openSUSE Tumbleweed](https://get.opensuse.org/tumbleweed/)** — The desktop, compositor, and distro ecosystems this project builds on.
- **Gemma 4 (LLM)** — Script rebasement & fix-ups
