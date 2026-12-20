<div align="center">

# Steam-ify

**Turn your Fedora or openSUSE desktop into a SteamOS-like Gaming Mode experience**

Compatible with **KDE Plasma 6** & **GNOME 46+** with automated NVIDIA driver setup and multi-SSD auto-mounting included.

<p>
  <a href="docs/requirements.md#fedora"><img src="https://img.shields.io/badge/Fedora-40%2B-51A2DA?style=for-the-badge&logo=fedora&logoColor=white" alt="Fedora 40+" /></a>
  <a href="docs/requirements.md#opensuse"><img src="https://img.shields.io/badge/openSUSE-Tumbleweed%20%7C%20Slowroll-73BA25?style=for-the-badge&logo=opensuse&logoColor=white" alt="openSUSE Tumbleweed / Slowroll" /></a>
  <a href="docs/requirements.md#desktop-environments"><img src="https://img.shields.io/badge/KDE%20Plasma-6.x-1D99F3?style=for-the-badge&logo=kdeplasma&logoColor=white" alt="KDE Plasma 6.x" /></a>
  <a href="docs/requirements.md#desktop-environments"><img src="https://img.shields.io/badge/GNOME-46%2B-4A86CF?style=for-the-badge&logo=gnome&logoColor=white" alt="GNOME 46+" /></a>
</p>

<p>
  <img src="https://img.shields.io/badge/Shell-Bash-4EAA25?style=for-the-badge&logo=gnubash&logoColor=white" alt="Bash" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MITNC--1.0-red?style=for-the-badge" alt="License: MITNC-1.0" /></a>
</p>

[How to Install](#how-to-install) • [Recovery](#emergency-recovery--troubleshooting-tty) • [Testing Matrix](#testing-matrix) • [FAQ](#faq) • [License](#license)

</div>

---

> [!IMPORTANT]
> **Before installing**, please check:
> - **[Supported Platforms & Hardware Requirements](docs/requirements.md)** — supported Fedora/openSUSE versions, KDE/GNOME requirements, VM/WSL limitations, and GPU requirements.
> - **[Hardware & Desktop Notes](docs/notes.md)** — NVIDIA overlay/mitigation notes, Intel hybrid/Arc/i915 guidance, AMD Advantage routing, GNOME Quick Settings notes, and custom startup movies.

## How to install
**For Intel (w. or w/o dGPU) users, read [Intel GPUs Notes](docs/notes.md#intel-gpus-igpu-only-hybrid--dual-intel-arc) before install.**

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

**Post-install notice**
First boot would absolutely took a very long time to load, especially with NVIDIA. Be patience & wait about 2-5 mins (depend on system) for the compositor to done initializing for the first time load. If it doesn't boot for over 5 minutes, try uninstall & reinstall again before reporting an issue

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

### Logs reporting
Type this command
```
journalctl -b -1 --no-pager > ~/steam-ify-log.txt
```
(Change `-b -1` to `-b 0` if the issue happened on the current boot without rebooting.)

Make sure to report to issue with a proper log attached, applied with the form in Issues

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

## License

This project is licensed under the **[MIT + NO CLAUDE License (MITNC-1.0)](LICENSE)** (`LicenseRef-MITNC-1.0`) — permissive MIT-style terms for everyone except Anthropic, PBC and its affiliates/crawlers. See [`LICENSE`](LICENSE) for full terms and [`robots.txt`](robots.txt) for crawler opt-out rules.
