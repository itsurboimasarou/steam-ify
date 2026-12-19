# Hardware & Desktop Notes

[← Back to README](../README.md)

## Table of Contents

- [NVIDIA GPUs & Known Gamescope Overlay Issues](#nvidia-gpus--known-gamescope-overlay-issues)
- [Intel GPUs (iGPU-Only, Hybrid & Dual-Intel Arc)](#intel-gpus-igpu-only-hybrid--dual-intel-arc)
- [AMD Advantage / Dual-AMD Hybrid Systems](#amd-advantage--dual-amd-hybrid-systems-eg-rog-zephyrus-g14-2022-framework-16)
- [GNOME / GDM Notes](#gnome--gdm-notes)
- [KDE Plasma Notes](#kde-plasma-notes)
- [Custom Startup Movie](#custom-startup-movie)

---

## NVIDIA GPUs & Known Gamescope Overlay Issues
- **Cursor-hide black screen mitigation ([ValveSoftware/gamescope#1252](https://github.com/ValveSoftware/gamescope/issues/1252)):** Applied **automatically for legacy pre-Turing NVIDIA GPUs only** (Maxwell / Pascal / Volta on `580xx`, PCI ID `< 0x1e00`, across both KDE Plasma and GNOME; **Turing+ / GTX 16xx / RTX 20xx+ keeps clean stock explicit sync**). On standalone legacy NVIDIA DRM, Steam-ify sets `GAMESCOPE_DISABLE_EXPLICIT_SYNC=1`, installs `/etc/gamescope/scripts/50-nvidia-drm-fix.lua` and the `/usr/local/libexec/steamos-nvidia-keepalive` invisible `GAMESCOPE_EXTERNAL_OVERLAY` + cursor-wake helper, and sets `--hide-cursor-delay 86400000`. *(On **legacy NVIDIA - Pascal**, also keep MangoHud / Steam Performance Overlay Level 1+ enabled if any game still triggers a black overlay when hiding the cursor.)*
- **Known upstream bug — black backing behind Steam menus & toast notifications ([ValveSoftware/gamescope#2171](https://github.com/ValveSoftware/gamescope/issues/2171)):**
  - When `steamwebhelper` renders on NVIDIA GLX (`libGLX_nvidia`) inside Gamescope's internal `Xwayland`, NVIDIA omits `GLX_EXT_texture_from_pixmap` from `glXQueryExtensionsString()`. As a result, Steam falls back to opaque 24-bit popup windows, showing a **solid black rectangle underneath transparent Steam menus and notifications**.
  - This seems like a general problem happen on **all** NVIDIA GPUs (including legacy Pascal GTX 10-series, RTX 20+ a.k.a Turing+ even on the latest drivers). Currently I can't do anything about this until Valve (might) potetially fix it on their own, or NVIDIA (but probably not their legacy GPUs)
  - **For best performance on hybrid laptops:** Disable internal Intel graphics (*Switchable Graphics* Off or BIOS Discrete-only MUX) or connect an external display directly to an NVIDIA-wired port to run native **Standalone Gamescope** (default) on NVIDIA with zero nested overhead. If you want to keep Hybrid mode for Desktop Mode battery life, choose **Nested Wayland — Full NVIDIA dGPU Mode** (`[2]`) in Step 3.

## Intel GPUs (iGPU-Only, Hybrid & Dual-Intel Arc)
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

## AMD Advantage / Dual-AMD Hybrid Systems (e.g., ROG Zephyrus G14 2022, Framework 16)
- Steam-ify distinguishes the AMD iGPU and AMD dGPU via `vulkaninfo` + `sysfs` (`mem_info_vram_total` / `boot_vga`).
- In Hybrid mode, Gamescope composites smoothly on the AMD iGPU while `CLIENTCMD` routes Steam and all OpenGL (`DRI_PRIME=pci-...`) and Vulkan/DXVK/VKD3D/Proton games (`MESA_VK_DEVICE_SELECT=1002:<dgpu_id>!`) to the discrete AMD GPU—keeping the dGPU asleep in `D3cold` while in Desktop Mode.
- If a display is wired directly to the AMD dGPU (MUX or external monitor), `VULKAN_ADAPTER` is configured automatically.

## GNOME / GDM Notes
- **Bazzite COPR** is prioritized by default on Fedora GNOME for smoother integration.
- **Slower Gamescope transition than KDE:** Loading or switching into Steam Gaming Mode (Gamescope) on GNOME/GDM may take noticeably longer than on KDE Plasma (GDM needs extra time to tear down GNOME session targets and hand off the display). Wait for at least 30 seconds to 1+ minute(s) on a blank screen at first load before assuming it froze.
- **Return to Gaming Mode** is added as an app entry in the GNOME App Grid (`~/.local/share/applications/`, where you can pin it to your Dash), plus an **optional** **Gaming Mode** control directly in the **GNOME Quick Settings control menu** (top-right panel, prompted in Step 6 via the *custom-built extension* in script — click the button to launch Gamescope immediately, or expand its submenu arrow to choose the next-reboot session: **Gaming Mode**, **Desktop Mode**, or **Last Entered Session**).
- Under passwordless autologin, GNOME Keyring stays locked until unlocked manually in Desktop Mode (Steam is unaffected because it stores its own session token in `~/.local/share/Steam/local.vdf`).

## KDE Plasma Notes
- **Return to Gaming Mode** is added to both the Desktop (`~/Desktop/return-to-gaming-mode.desktop`) and Application Menu, plus an **optional** **Gaming Mode** taskbar indicator applet (`me.steamify.gamingmode`, prompted in Step 6) that lives in the KDE Plasma 6 System Tray — left-click the gamepad icon to switch to Gaming Mode immediately or pick the next-reboot session (**Gaming Mode**, **Desktop Mode**, or **Last Entered Session**), or middle-click to jump straight into Gaming Mode.

## Custom Startup Movie
- Step 6 of Steam-ify installation (also re-runnable anytime via Repair Mode `[6]`) lets you keep **Steam's default startup movie** or install and apply a **custom `.webm` startup movie** via `~/.local/share/Steam/config/uioverrides/movies/` + Steam's `config.vdf`.
- Download any VP8/VP9 `.webm` boot video matching your monitor's resolution/aspect ratio (e.g., 16:9 1080p/1440p Steam Machine boot videos from [Steam Deck Repo](https://steamdeckrepo.com/)) and pass its path to Step 6 — the script copies it into `uioverrides/movies/` and applies it in `config.vdf` automatically (you can also switch or shuffle movies anytime under **Settings → Customization → Startup Movie** in Gaming Mode).
