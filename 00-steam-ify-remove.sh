#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Uninstaller & Rescue Tool for Steam-ify
# Runs cleanly in ALL environments:
#   1) Live installed OS     : sudo bash 00-steam-ify-remove.sh
#   2) Live USB / Recovery   : sudo bash 00-steam-ify-remove.sh --root /mnt/sysimage
#                              (also auto-detects Live/Recovery media & scans mounts)
#   3) Inside a chroot       : bash 00-steam-ify-remove.sh
#
# Reverses everything installed by 02-steam-ify.sh across:
#   - Fedora (dnf / Bazzite COPR / SELinux) & openSUSE Tumbleweed/Slowroll (zypper)
#   - KDE Plasma (plasmalogin / sddm) & GNOME (gdm + AccountsService)
#   - Bazzite RPMs, ChimeraOS upstream git files, nested Wayland bypasses, Intel xe override
#
# Preserves Steam (~/.local/share/Steam), your games, saves, and desktop session.
# ==============================================================================

R=""
OFFLINE_ROOT=0
SYSTEMD_RUNNING=0
SELINUX_NEEDS_RELABEL=0

usage() {
  cat <<EOF
Usage: sudo bash $0 [--root /path/to/mounted/os]

Options:
  --root <path>   Target an offline mounted root filesystem (e.g. from a Live USB
                  or OS recovery shell, such as /mnt or /mnt/sysimage).
  -h, --help      Show this help message.

Tip (Fedora / openSUSE Btrfs from a Live USB):
  sudo mount -o subvol=root /dev/<root_part> /mnt
  sudo mount -o subvol=home /dev/<root_part> /mnt/home   # optional, for user shortcuts
  sudo bash $0 --root /mnt
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "ERROR: --root requires a mount path (e.g. --root /mnt/sysimage)." >&2
        exit 1
      fi
      R="${2%/}"
      [[ "$R" == "/" ]] && R=""
      shift 2
      ;;
    --root=*)
      R="${1#--root=}"
      R="${R%/}"
      [[ "$R" == "/" ]] && R=""
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0${R:+ --root $R}" >&2
  exit 1
fi

is_live_media() {
  [[ -d /run/initramfs/live ]] && return 0
  grep -qE '(^|[[:space:]])(rd\.live\.image|root=live:|live:)' /proc/cmdline 2>/dev/null && return 0
  [[ "${SUDO_USER:-}" == "liveuser" ]] && return 0
  return 1
}

select_offline_root_if_live() {
  [[ -n "$R" ]] && return 0
  is_live_media || return 0

  echo "=============================================================================="
  echo " Live / Recovery Media Detected!"
  echo "------------------------------------------------------------------------------"
  echo " Scanning common mount points for an installed Fedora / openSUSE root..."
  echo "=============================================================================="

  local -a found_roots=()
  local cand
  for cand in /mnt/sysimage /mnt/root /mnt /target /run/media/*/*; do
    [[ -d "$cand" ]] || continue
    if [[ -f "${cand}/etc/os-release" && -f "${cand}/etc/passwd" && -d "${cand}/usr" ]]; then
      found_roots+=("${cand%/}")
    fi
  done

  if [[ ${#found_roots[@]} -gt 0 ]]; then
    echo "Found candidate installed root filesystem(s):"
    local i pretty
    for i in "${!found_roots[@]}"; do
      pretty="$(grep -m1 '^PRETTY_NAME=' "${found_roots[$i]}/etc/os-release" 2>/dev/null | cut -d= -f2- | tr -d '"' || echo 'Linux')"
      printf "  [%d] %s  (%s)\n" "$((i + 1))" "${found_roots[$i]}" "$pretty"
    done
    echo "  [M] Enter a custom mount path"
    echo "  [L] Run against this live environment itself (/)"
    read -rp "Select target root [1]: " ROOT_CHOICE
    ROOT_CHOICE="${ROOT_CHOICE:-1}"

    if [[ "${ROOT_CHOICE^^}" == "L" ]]; then
      R=""
    elif [[ "${ROOT_CHOICE^^}" == "M" ]]; then
      read -rp "Enter mounted root path (e.g. /mnt/sysimage): " R
      R="${R%/}"
    elif [[ "$ROOT_CHOICE" =~ ^[0-9]+$ ]] && (( ROOT_CHOICE >= 1 && ROOT_CHOICE <= ${#found_roots[@]} )); then
      R="${found_roots[$((ROOT_CHOICE - 1))]}"
    else
      echo "Invalid selection." >&2
      exit 1
    fi
  else
    echo ""
    echo "No mounted OS root found under /mnt, /mnt/sysimage, /mnt/root, or /run/media."
    echo "Mount your installed root partition first in another terminal, for example:"
    echo "  # Standard ext4 / xfs:"
    echo "  sudo mount /dev/nvme0n1p3 /mnt"
    echo "  # Fedora / openSUSE Btrfs:"
    echo "  sudo mount -o subvol=root /dev/nvme0n1p3 /mnt"
    echo "  sudo mount -o subvol=home /dev/nvme0n1p3 /mnt/home   # optional, for user files"
    echo ""
    read -rp "Enter mounted root path now (or press Enter to abort): " R
    R="${R%/}"
    if [[ -z "$R" ]]; then
      echo "Aborted. Re-run with: sudo bash $0 --root /mnt"
      exit 1
    fi
  fi
}

select_offline_root_if_live

if [[ -n "$R" ]]; then
  if [[ ! -d "$R" || ! -f "${R}/etc/passwd" || ! -d "${R}/etc" ]]; then
    echo "ERROR: '${R}' does not look like a mounted Linux root filesystem (missing /etc/passwd)." >&2
    exit 1
  fi
  OFFLINE_ROOT=1
  SYSTEMD_RUNNING=0
elif [[ -d /run/systemd/system ]]; then
  OFFLINE_ROOT=0
  SYSTEMD_RUNNING=1
else
  # Inside a chroot (R="" but systemd is not PID 1)
  OFFLINE_ROOT=0
  SYSTEMD_RUNNING=0
fi

# ------------------------------------------------------------------------------
# Helper: Resolve target user from target root's /etc/passwd
# ------------------------------------------------------------------------------
TARGET_USER=""
TARGET_UID=""
RAW_USER_HOME=""
USER_HOME=""

resolve_target_user() {
  if [[ "$OFFLINE_ROOT" == "0" ]]; then
    TARGET_USER="${SUDO_USER:-}"
    if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
      read -rp "Enter the target desktop username: " TARGET_USER
    fi
    if ! id "$TARGET_USER" >/dev/null 2>&1; then
      echo "User '$TARGET_USER' does not exist." >&2
      exit 1
    fi
    TARGET_UID="$(id -u "$TARGET_USER")"
    RAW_USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
    USER_HOME="$RAW_USER_HOME"
    return 0
  fi

  # Offline root: inspect ${R}/etc/passwd for human users (UID 1000..65533)
  local -a users=()
  local u
  while IFS= read -r u; do
    [[ -n "$u" ]] && users+=("$u")
  done < <(awk -F: '$3 >= 1000 && $3 < 65534 && $1 != "nobody" && $7 !~ /(nologin|false)$/ { print $1 }' "${R}/etc/passwd")

  if [[ ${#users[@]} -eq 1 ]]; then
    read -rp "Target username in ${R} [${users[0]}]: " TARGET_USER
    TARGET_USER="${TARGET_USER:-${users[0]}}"
  elif [[ ${#users[@]} -gt 1 ]]; then
    echo "Users found in ${R}/etc/passwd: ${users[*]}"
    read -rp "Enter target desktop username [${users[0]}]: " TARGET_USER
    TARGET_USER="${TARGET_USER:-${users[0]}}"
  else
    read -rp "Enter target desktop username in ${R}: " TARGET_USER
  fi

  local pw_line
  pw_line="$(awk -F: -v u="$TARGET_USER" '$1 == u { print $3 ":" $6; exit }' "${R}/etc/passwd")"
  if [[ -z "$pw_line" ]]; then
    echo "ERROR: User '${TARGET_USER}' not found in ${R}/etc/passwd." >&2
    exit 1
  fi
  TARGET_UID="${pw_line%%:*}"
  RAW_USER_HOME="${pw_line#*:}"
  USER_HOME="${R}${RAW_USER_HOME}"
}

resolve_target_user

# ------------------------------------------------------------------------------
# Helpers: Root-aware RPM, SELinux, and unowned file removal
# ------------------------------------------------------------------------------
rpm_target() {
  command -v rpm >/dev/null 2>&1 || return 1
  if [[ "$OFFLINE_ROOT" == "1" ]]; then
    rpm --root "$R" "$@"
  else
    rpm "$@"
  fi
}

safe_restorecon() {
  if [[ "$OFFLINE_ROOT" == "1" || "$SYSTEMD_RUNNING" == "0" ]]; then
    return 0
  fi
  if command -v restorecon >/dev/null 2>&1 && { ! command -v selinuxenabled >/dev/null 2>&1 || selinuxenabled; }; then
    restorecon "$@" 2>/dev/null || true
  fi
}

# Only remove a /usr path if it is NOT owned by any installed RPM package
safe_rm_unowned() {
  local rel_path="$1"
  local full_path="${R}${rel_path}"
  [[ -e "$full_path" || -L "$full_path" ]] || return 0
  if command -v rpm >/dev/null 2>&1; then
    if rpm_target -qf "$rel_path" >/dev/null 2>&1; then
      echo "  [skip] RPM-owned path left intact: ${full_path}"
      return 0
    fi
  else
    echo "  [skip] 'rpm' not available on this recovery media; leaving ${full_path} untouched to avoid breaking distro packages."
    return 0
  fi
  rm -rfv "$full_path"
}

DISTRO="unknown"
DISTRO_PRETTY="Unknown Linux"
detect_distro() {
  if [[ -r "${R}/etc/os-release" ]]; then
    # shellcheck source=/dev/null
    . "${R}/etc/os-release"
    DISTRO_PRETTY="${PRETTY_NAME:-${NAME:-Linux}}"
    case "${ID:-}" in
      fedora) DISTRO="fedora" ;;
      opensuse-tumbleweed|opensuse-slowroll|opensuse*) DISTRO="opensuse" ;;
      *)
        if [[ "${ID_LIKE:-}" == *fedora* ]]; then
          DISTRO="fedora"
        elif [[ "${ID_LIKE:-}" == *suse* ]]; then
          DISTRO="opensuse"
        fi
        ;;
    esac
  fi
}

DM_TYPE="unknown"
DM_NAME="Unknown"
DE_TYPE="unknown"
DESKTOP_SESSION_NAME="plasma"
detect_dm_and_de() {
  local dm_link=""
  if [[ -L "${R}/etc/systemd/system/display-manager.service" ]]; then
    # Use plain readlink (no -f) so absolute symlinks work cleanly on offline mounted roots!
    dm_link="$(readlink "${R}/etc/systemd/system/display-manager.service" || true)"
  fi

  if [[ "$dm_link" == *plasmalogin.service ]] || rpm_target -q plasma-login-manager >/dev/null 2>&1; then
    DM_TYPE="plasmalogin"
    DM_NAME="Plasma Login Manager"
    DE_TYPE="kde"
  elif [[ "$dm_link" == *sddm.service ]] || rpm_target -q sddm >/dev/null 2>&1; then
    DM_TYPE="sddm"
    DM_NAME="SDDM"
    DE_TYPE="kde"
  elif [[ "$dm_link" == *gdm.service ]] || rpm_target -q gdm >/dev/null 2>&1; then
    DM_TYPE="gdm"
    DM_NAME="GDM (GNOME)"
    DE_TYPE="gnome"
  fi

  if [[ "$DE_TYPE" == "gnome" ]]; then
    if [[ -f "${R}/usr/share/wayland-sessions/gnome.desktop" ]]; then
      DESKTOP_SESSION_NAME="gnome"
    elif [[ -f "${R}/usr/share/wayland-sessions/gnome-wayland.desktop" ]]; then
      DESKTOP_SESSION_NAME="gnome-wayland"
    else
      DESKTOP_SESSION_NAME="gnome"
    fi
  else
    if [[ -f "${R}/usr/share/wayland-sessions/plasma.desktop" ]]; then
      DESKTOP_SESSION_NAME="plasma"
    elif [[ -f "${R}/usr/share/wayland-sessions/plasma6.desktop" ]]; then
      DESKTOP_SESSION_NAME="plasma6"
    elif [[ -f "${R}/usr/share/wayland-sessions/plasmawayland.desktop" ]]; then
      DESKTOP_SESSION_NAME="plasmawayland"
    else
      DESKTOP_SESSION_NAME="plasma"
    fi
  fi
}

# ==============================================================================
# Main Execution
# ==============================================================================
detect_distro
detect_dm_and_de

EXEC_MODE="Live OS (/)"
if [[ "$OFFLINE_ROOT" == "1" ]]; then
  EXEC_MODE="Offline Recovery Root (${R})"
elif [[ "$SYSTEMD_RUNNING" == "0" ]]; then
  EXEC_MODE="Chroot Recovery (/)"
fi

echo "=============================================================================="
echo " Steam-ify Uninstaller & Rescue Tool"
echo "   Mode:            ${EXEC_MODE}"
echo "   Distro:          ${DISTRO_PRETTY} (${DISTRO})"
echo "   User:            ${TARGET_USER} (UID ${TARGET_UID}, ${USER_HOME})"
echo "   Display Manager: ${DM_NAME}"
echo "=============================================================================="
echo "This will remove Gaming Mode autologin, session switcher hooks, sudoers rule,"
echo "Gamescope session files (Bazzite RPMs and/or ChimeraOS files), and user GPU"
echo "overrides. Your Steam install, login, and games (~/.local/share/Steam) stay intact."
echo ""
read -rp "Proceed with uninstall? [y/N]: " CONFIRM
if [[ "${CONFIRM,,}" != "y" ]]; then
  echo "Aborted."
  exit 0
fi

echo -e "\n[1/6] Removing display manager autologin & reboot reset hooks..."
rm -fv \
  "${R}/etc/plasmalogin.conf.d/zz-steamos-autologin.conf" \
  "${R}/etc/plasmalogin.conf.d/zzz-oneshot-session.conf" \
  "${R}/etc/sddm.conf.d/zz-steamos-autologin.conf" \
  "${R}/etc/sddm.conf.d/zzz-oneshot-session.conf" \
  "${R}/etc/tmpfiles.d/steamos-oneshot.conf"

if [[ -d "${R}/etc/sddm.conf.d" ]] && ! rpm_target -q sddm >/dev/null 2>&1; then
  rmdir "${R}/etc/sddm.conf.d" 2>/dev/null || true
fi

# NVIDIA Gamescope sleep/resume UI recovery cleanup (works both live and offline/chroot!)
if [[ -f "${R}/etc/systemd/system/steamos-nvidia-steam-suspend.service" || -f "${R}/etc/systemd/system/steamos-nvidia-steam-resume.service" ]]; then
  if [[ "$SYSTEMD_RUNNING" == "1" ]]; then
    systemctl disable steamos-nvidia-steam-suspend.service steamos-nvidia-steam-resume.service 2>/dev/null || true
  fi
  rm -fv \
    "${R}/etc/systemd/system/systemd-suspend.service.wants/steamos-nvidia-steam-suspend.service" \
    "${R}/etc/systemd/system/systemd-hibernate.service.wants/steamos-nvidia-steam-suspend.service" \
    "${R}/etc/systemd/system/systemd-suspend-then-hibernate.service.wants/steamos-nvidia-steam-suspend.service" \
    "${R}/etc/systemd/system/systemd-suspend.service.wants/steamos-nvidia-steam-resume.service" \
    "${R}/etc/systemd/system/systemd-hibernate.service.wants/steamos-nvidia-steam-resume.service" \
    "${R}/etc/systemd/system/systemd-suspend-then-hibernate.service.wants/steamos-nvidia-steam-resume.service" \
    "${R}/etc/systemd/system/steamos-nvidia-steam-suspend.service" \
    "${R}/etc/systemd/system/steamos-nvidia-steam-resume.service"
  rmdir \
    "${R}/etc/systemd/system/systemd-suspend.service.wants" \
    "${R}/etc/systemd/system/systemd-hibernate.service.wants" \
    "${R}/etc/systemd/system/systemd-suspend-then-hibernate.service.wants" 2>/dev/null || true
  if [[ "$SYSTEMD_RUNNING" == "1" ]]; then
    systemctl daemon-reload
  fi
fi

# GDM (GNOME) cleanup (works both live and offline/chroot!)
if [[ -f "${R}/etc/systemd/system/steamos-gdm-reset.service" || -L "${R}/etc/systemd/system/graphical.target.wants/steamos-gdm-reset.service" ]]; then
  if [[ "$SYSTEMD_RUNNING" == "1" ]]; then
    systemctl disable steamos-gdm-reset.service 2>/dev/null || true
  fi
  rm -fv \
    "${R}/etc/systemd/system/graphical.target.wants/steamos-gdm-reset.service" \
    "${R}/etc/systemd/system/steamos-gdm-reset.service"
  if [[ "$SYSTEMD_RUNNING" == "1" ]]; then
    systemctl daemon-reload
  fi
fi

if [[ "$DM_TYPE" == "gdm" ]]; then
  # Reset AccountsService session back to normal GNOME desktop
  ACCT_UPDATED=0
  if [[ "$SYSTEMD_RUNNING" == "1" ]]; then
    if busctl call org.freedesktop.Accounts "/org/freedesktop/Accounts/User${TARGET_UID}" org.freedesktop.Accounts.User SetSession s "$DESKTOP_SESSION_NAME" >/dev/null 2>&1; then
      ACCT_UPDATED=1
    fi
  fi
  if [[ "$ACCT_UPDATED" == "0" ]]; then
    ACCT_FILE="${R}/var/lib/AccountsService/users/${TARGET_USER}"
    if [[ -f "$ACCT_FILE" ]] && grep -q '^Session=' "$ACCT_FILE"; then
      sed -i "s/^Session=.*/Session=${DESKTOP_SESSION_NAME}/" "$ACCT_FILE"
      SELINUX_NEEDS_RELABEL=1
      safe_restorecon -Fv "$ACCT_FILE"
      echo ">>> Reset AccountsService session in ${ACCT_FILE} -> ${DESKTOP_SESSION_NAME}"
    fi
  fi

  GDM_CONF="${R}/etc/gdm/custom.conf"
  if [[ -f "$GDM_CONF" ]] && grep -q '^AutomaticLoginEnable=True' "$GDM_CONF"; then
    read -rp "Disable GDM AutomaticLogin in ${GDM_CONF}? [Y/n]: " DISABLE_GDM_AUTO
    DISABLE_GDM_AUTO="${DISABLE_GDM_AUTO:-y}"
    if [[ "${DISABLE_GDM_AUTO,,}" == "y" ]]; then
      sed -i 's/^AutomaticLoginEnable=True/AutomaticLoginEnable=False/' "$GDM_CONF"
      SELINUX_NEEDS_RELABEL=1
      safe_restorecon -Fv "$GDM_CONF"
      echo ">>> Disabled GDM automatic login."
    fi
  fi
fi

echo -e "\n[2/6] Removing custom session switcher, sudoers rule, and nested Wayland bypass..."
rm -fv \
  "${R}/usr/local/libexec/steamos-session-helper" \
  "${R}/usr/local/libexec/steamos-nvidia-keepalive" \
  "${R}/usr/local/libexec/steamos-nvidia-steam-sleep" \
  "${R}/usr/local/libexec/steamos-nested-gamescope" \
  "${R}/usr/local/libexec/steamos-nested-kwin" \
  "${R}/usr/local/libexec/steamos-kwin-gamescope" \
  "${R}/usr/local/bin/steamos-session-select" \
  "${R}/usr/local/bin/steamos-update" \
  "${R}/usr/local/bin/steamos-select-branch" \
  "${R}/etc/sudoers.d/steamos-session" \
  "${R}/etc/steamos-boot-mode.conf" \
  "${R}/etc/security/limits.d/99-steamos-gamescope.conf" \
  "${R}/etc/systemd/user/gamescope-session-plus@.service.d/10-stop-graphical-session.conf" \
  "${R}/etc/gamescope/scripts/50-nvidia-drm-fix.lua" \
  "${R}/usr/share/wayland-sessions/steamos-nested-gamescope.desktop"
rmdir "${R}/etc/systemd/user/gamescope-session-plus@.service.d" 2>/dev/null || true
rmdir "${R}/etc/gamescope/scripts" 2>/dev/null || true
rmdir "${R}/etc/gamescope" 2>/dev/null || true

if [[ -d "${R}/usr/share/gnome-shell/extensions/return-to-gaming-mode@steam-ify" ]]; then
  if [[ "$OFFLINE_ROOT" == "0" && -n "${TARGET_USER:-}" ]]; then
    TARGET_UID_RM="$(id -u "$TARGET_USER" 2>/dev/null || true)"
    if [[ -n "$TARGET_UID_RM" && -S "/run/user/${TARGET_UID_RM}/bus" ]]; then
      if command -v gnome-extensions >/dev/null 2>&1; then
        sudo -u "$TARGET_USER" env "XDG_RUNTIME_DIR=/run/user/${TARGET_UID_RM}" "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${TARGET_UID_RM}/bus" \
          gnome-extensions disable return-to-gaming-mode@steam-ify 2>/dev/null || true
      fi
    fi
  fi
  rm -rfv "${R}/usr/share/gnome-shell/extensions/return-to-gaming-mode@steam-ify"
fi

if [[ -d "${R}/usr/share/plasma/plasmoids/me.steamify.gamingmode" ]]; then
  rm -rfv "${R}/usr/share/plasma/plasmoids/me.steamify.gamingmode"
  APPLETSRC="${USER_HOME}/.config/plasma-org.kde.plasma.desktop-appletsrc"
  if [[ -f "$APPLETSRC" ]] && grep -q 'me.steamify.gamingmode' "$APPLETSRC" 2>/dev/null; then
    sed -i -E 's/,?me\.steamify\.gamingmode//g; s/=,+/=/g' "$APPLETSRC"
    [[ "$OFFLINE_ROOT" == "0" && -n "${TARGET_USER:-}" ]] && chown "${TARGET_USER}:${TARGET_USER}" "$APPLETSRC" 2>/dev/null || true
  fi
fi

echo -e "\n[3/6] Removing Gamescope session packages / ChimeraOS files..."
BAZZITE_PKGS=()
for pkg in gamescope-session-steam gamescope-session-plus; do
  if rpm_target -q "$pkg" >/dev/null 2>&1; then
    BAZZITE_PKGS+=("$pkg")
  fi
done

if [[ ${#BAZZITE_PKGS[@]} -gt 0 ]]; then
  echo ">>> Found RPM packages: ${BAZZITE_PKGS[*]}"
  if [[ "$DISTRO" == "fedora" ]] && command -v dnf >/dev/null 2>&1; then
    if [[ "$OFFLINE_ROOT" == "1" ]]; then
      dnf --installroot="$R" remove -y "${BAZZITE_PKGS[@]}" || echo "WARNING: Offline dnf remove failed; you can remove them after booting with: sudo dnf remove ${BAZZITE_PKGS[*]}"
    else
      dnf remove -y "${BAZZITE_PKGS[@]}"
    fi
  elif [[ "$DISTRO" == "opensuse" ]] && command -v zypper >/dev/null 2>&1; then
    if [[ "$OFFLINE_ROOT" == "1" ]]; then
      zypper --root "$R" --non-interactive remove "${BAZZITE_PKGS[@]}" || echo "WARNING: Offline zypper remove failed; remove after booting."
    else
      zypper --non-interactive remove "${BAZZITE_PKGS[@]}"
    fi
  else
    echo ">>> Note: Package manager not available on recovery media; autologin/switcher are already removed."
    echo "    After booting normally, remove these RPMs if desired: ${BAZZITE_PKGS[*]}"
  fi
fi

if [[ "$DISTRO" == "fedora" ]] && ls "${R}"/etc/yum.repos.d/*bazzite* >/dev/null 2>&1; then
  read -rp "Disable the bazzite-org/bazzite COPR repository? [Y/n]: " DISABLE_COPR
  DISABLE_COPR="${DISABLE_COPR:-y}"
  if [[ "${DISABLE_COPR,,}" == "y" ]]; then
    if [[ "$OFFLINE_ROOT" == "0" ]] && command -v dnf >/dev/null 2>&1; then
      dnf copr disable -y bazzite-org/bazzite 2>/dev/null || true
    else
      for repo in "${R}"/etc/yum.repos.d/*bazzite*.repo; do
        [[ -f "$repo" ]] && sed -i 's/^enabled=1/enabled=0/' "$repo"
      done
    fi
  fi
fi

CHIMERA_PATHS=(
  /usr/share/wayland-sessions/gamescope-session-steam.desktop
  /usr/share/wayland-sessions/gamescope-session.desktop
  /usr/bin/gamescope-session-plus
  /usr/bin/steamos-session-select
  /usr/bin/steamos-update
  /usr/bin/steamos-select-branch
  /usr/bin/steamos-polkit-helpers/steamos-update
  /usr/bin/steamos-polkit-helpers/steamos-select-branch
  /usr/lib/os-branch-select
  /usr/libexec/os-branch-select
  /usr/lib/systemd/user/gamescope-session-plus@.service
  /usr/share/applications/gamescope-mimeapps.list
  /usr/share/gamescope-session-plus
  /usr/share/polkit-1/actions/org.chimeraos.update.policy
  /usr/share/gamescope/scripts/50-custom/50-disable-explicit-sync.lua
)
for p in "${CHIMERA_PATHS[@]}"; do
  safe_rm_unowned "$p"
done
rmdir "${R}/usr/bin/steamos-polkit-helpers" 2>/dev/null || true
rmdir "${R}/usr/share/gamescope/scripts/50-custom" 2>/dev/null || true

echo -e "\n[4/6] Removing user shortcuts, autostart cleanup, and Gamescope session overrides..."
if [[ ! -d "${USER_HOME}/.config" ]]; then
  echo ">>> Note: ${USER_HOME}/.config not found."
  if [[ "$OFFLINE_ROOT" == "1" ]]; then
    echo "    (On Fedora/openSUSE Btrfs, /home is often a separate subvolume; mount it at"
    echo "     ${R}/home if you also want to remove user shortcuts/overrides — system"
    echo "     autologin & display manager rescue already succeeded!)"
  fi
else
  rm -fv \
    "${USER_HOME}/.config/autostart/clear-steamos-oneshot.desktop" \
    "${USER_HOME}/.local/share/applications/return-to-gaming-mode.desktop" \
    "${USER_HOME}/Desktop/return-to-gaming-mode.desktop" \
    "${USER_HOME}/.config/gamescope-session-plus/sessions.d/steam" \
    "${USER_HOME}/.config/environment.d/gamescope-session-plus.conf"

  rmdir "${USER_HOME}/.config/gamescope-session-plus/sessions.d" 2>/dev/null || true
  rmdir "${USER_HOME}/.config/gamescope-session-plus" 2>/dev/null || true
  rm -rfv "${USER_HOME}/.config/steamos-nested-kwin"

  if [[ -d "${USER_HOME}/.config/gamescope" ]]; then
    read -rp "Also remove generated Gamescope state (${USER_HOME}/.config/gamescope)? [Y/n]: " RM_GS_CFG
    RM_GS_CFG="${RM_GS_CFG:-y}"
    if [[ "${RM_GS_CFG,,}" == "y" ]]; then
      rm -rfv "${USER_HOME}/.config/gamescope"
    fi
  fi

  MOVIES_DIR="${USER_HOME}/.local/share/Steam/config/uioverrides/movies"
  STEAM_CFG="${USER_HOME}/.local/share/Steam/config/config.vdf"
  if [[ -d "$MOVIES_DIR" ]] && compgen -G "${MOVIES_DIR}/*.webm" >/dev/null 2>&1; then
    read -rp "Also reset custom Steam startup movie and delete ${MOVIES_DIR}/*.webm? [y/N]: " RM_MOVIE
    if [[ "${RM_MOVIE,,}" == "y" ]]; then
      rm -fv "${MOVIES_DIR}"/*.webm "${MOVIES_DIR}"/*.jpg 2>/dev/null || true
      if [[ -f "$STEAM_CFG" ]] && command -v python3 >/dev/null 2>&1; then
        python3 - "$STEAM_CFG" <<'PYEOF' 2>/dev/null || true
import re, sys
p = sys.argv[1]
t = open(p, encoding="utf-8", errors="replace").read()
if t.count("{") == t.count("}"):
    m = re.search(r'("StartupMovie"\s*\{)([^}]*)(\})', t, re.DOTALL)
    if m:
        b = re.sub(r'("LocalPath"\s*)"[^"]*"', r'\g<1>""', m.group(2), count=1)
        b = re.sub(r'("MovieID"\s*)"[^"]*"', r'\g<1>"0"', b, count=1)
        nt = t[:m.start()] + m.group(1) + b + m.group(3) + t[m.end():]
        if nt.count("{") == nt.count("}"):
            open(p + ".tmp", "w", encoding="utf-8").write(nt)
PYEOF
        if [[ -f "${STEAM_CFG}.tmp" ]]; then
          mv -f "${STEAM_CFG}.tmp" "$STEAM_CFG"
          chown "${TARGET_UID}:${TARGET_GID:-$TARGET_UID}" "$STEAM_CFG" 2>/dev/null || true
        fi
      fi
    fi
  fi
fi

rm -fv \
  "${R}/tmp/chimeraos-short-session-tracker" \
  "${R}/tmp/steamos-reboot-sentinel" \
  "${R}/tmp/steamos-shutdown-sentinel"

if [[ "$SYSTEMD_RUNNING" == "1" ]]; then
  systemctl --user --machine="${TARGET_USER}@.host" daemon-reload 2>/dev/null || true
  systemctl --user --machine="${TARGET_USER}@.host" unset-environment XDG_DESKTOP_PORTAL_DIR GAMESCOPE_WAYLAND_DISPLAY 2>/dev/null || true
fi

echo -e "\n[5/6] Optional cleanup (packages, GRUB menu visibility, Intel xe override)..."
if [[ "$OFFLINE_ROOT" == "0" ]]; then
  read -rp "Also uninstall gamescope & mangohud packages (keeps Steam & games)? [y/N]: " RM_PKGS
  if [[ "${RM_PKGS,,}" == "y" ]]; then
    if [[ "$DISTRO" == "fedora" ]] && command -v dnf >/dev/null 2>&1; then
      dnf remove -y gamescope mangohud 2>/dev/null || true
    elif [[ "$DISTRO" == "opensuse" ]] && command -v zypper >/dev/null 2>&1; then
      zypper --non-interactive remove gamescope mangohud mangohud-32bit 2>/dev/null || true
    fi
  fi
fi

BOOTLOADER_RM="unknown"
if [[ -f "${R}/etc/sysconfig/bootloader" ]]; then
  _lt="$(grep -m1 '^LOADER_TYPE=' "${R}/etc/sysconfig/bootloader" 2>/dev/null | cut -d= -f2 | tr -d '"'\''[:space:]' || true)"
  case "$_lt" in
    systemd-boot) BOOTLOADER_RM="systemd-boot" ;;
    grub2-bls)    BOOTLOADER_RM="grub2-bls" ;;
    grub|grub2|grub2-efi) BOOTLOADER_RM="grub2" ;;
  esac
fi
if [[ "$BOOTLOADER_RM" == "unknown" ]]; then
  if [[ "$OFFLINE_ROOT" == "0" ]] && command -v bootctl >/dev/null 2>&1 && bootctl is-installed >/dev/null 2>&1; then
    BOOTLOADER_RM="systemd-boot"
  elif [[ ! -d "${R}/boot/grub2" ]] && [[ -f "${R}/boot/efi/loader/loader.conf" || -f "${R}/efi/loader/loader.conf" || -f "${R}/boot/loader/loader.conf" ]]; then
    BOOTLOADER_RM="systemd-boot"
  elif command -v grub2-editenv >/dev/null 2>&1 && [[ -d "${R}/boot/grub2" || -f "${R}/boot/grub2/grubenv" ]]; then
    BOOTLOADER_RM="grub2"
  fi
fi

if [[ "$BOOTLOADER_RM" == "systemd-boot" || "$BOOTLOADER_RM" == "grub2-bls" ]]; then
  read -rp "Restore ${BOOTLOADER_RM} boot menu visibility (set timeout to 5s)? [y/N]: " UNHIDE_SDBOOT
  if [[ "${UNHIDE_SDBOOT,,}" == "y" ]]; then
    SDBOOT_RESTORED=0
    if [[ "$OFFLINE_ROOT" == "0" ]]; then
      if command -v sdbootutil >/dev/null 2>&1 && sdbootutil set-timeout 5 >/dev/null 2>&1; then
        SDBOOT_RESTORED=1
        echo ">>> Restored ${BOOTLOADER_RM} menu timeout to 5s via sdbootutil."
      elif [[ "$BOOTLOADER_RM" == "systemd-boot" ]] && command -v bootctl >/dev/null 2>&1 && bootctl set-timeout 5 >/dev/null 2>&1; then
        SDBOOT_RESTORED=1
        echo ">>> Restored systemd-boot menu timeout to 5s via bootctl."
      fi
    fi
    if [[ "$SDBOOT_RESTORED" == "0" ]]; then
      _esp=""
      [[ "$OFFLINE_ROOT" == "0" ]] && command -v bootctl >/dev/null 2>&1 && _esp="$(bootctl --print-esp-path 2>/dev/null || true)"
      for _lc in "${_esp:+${_esp}/loader/loader.conf}" "${R}/boot/efi/loader/loader.conf" "${R}/efi/loader/loader.conf" "${R}/boot/loader/loader.conf"; do
        if [[ -n "$_lc" && -f "$_lc" ]]; then
          if grep -qE '^[[:space:]]*timeout[[:space:]]+' "$_lc"; then
            sed -i -E 's|^[[:space:]]*timeout[[:space:]]+.*|timeout 5|' "$_lc"
          else
            printf '\ntimeout 5\n' >> "$_lc"
          fi
          SDBOOT_RESTORED=1
          echo ">>> Restored ${BOOTLOADER_RM} menu timeout to 5s in ${_lc}."
          break
        fi
      done
    fi
    if [[ "$SDBOOT_RESTORED" == "0" && "$OFFLINE_ROOT" == "1" ]]; then
      echo ">>> Note: ESP loader.conf not mounted; restore after reboot with: sudo sdbootutil set-timeout 5 (or sudo bootctl set-timeout 5)."
    fi
  fi
elif command -v grub2-editenv >/dev/null 2>&1; then
  GRUBENV="${R}/boot/grub2/grubenv"
  if [[ -f "$GRUBENV" ]]; then
    read -rp "Restore GRUB boot menu visibility (unset menu_auto_hide)? [y/N]: " UNSET_GRUB
    if [[ "${UNSET_GRUB,,}" == "y" ]]; then
      grub2-editenv "$GRUBENV" unset menu_auto_hide 2>/dev/null || true
    fi
  elif [[ "$OFFLINE_ROOT" == "1" ]]; then
    echo ">>> Note: ${GRUBENV} not mounted (separate /boot partition); skipping GRUB menu_auto_hide."
  fi
fi

# Revert Intel xe.force_probe if present (works live, chroot, or offline with /boot mounted!)
XE_SOURCES=()
[[ "$OFFLINE_ROOT" == "0" && -r /proc/cmdline ]] && XE_SOURCES+=(/proc/cmdline)
[[ -f "${R}/etc/default/grub" ]] && XE_SOURCES+=("${R}/etc/default/grub")
for bls in "${R}"/boot/loader/entries/*.conf; do
  [[ -f "$bls" ]] && XE_SOURCES+=("$bls")
done

if [[ ${#XE_SOURCES[@]} -gt 0 ]]; then
  XE_DEVID="$(grep -hoE 'xe\.force_probe=[0-9a-fA-F]+' "${XE_SOURCES[@]}" 2>/dev/null | head -n1 | cut -d= -f2 || true)"
  if [[ -n "$XE_DEVID" ]]; then
    read -rp "Revert Intel 'xe' kernel driver override back to 'i915' (8086:${XE_DEVID})? [y/N]: " REVERT_XE
    if [[ "${REVERT_XE,,}" == "y" ]]; then
      if [[ "$OFFLINE_ROOT" == "0" && "$DISTRO" == "fedora" ]] && command -v grubby >/dev/null 2>&1; then
        grubby --update-kernel=ALL --remove-args="i915.force_probe=!${XE_DEVID} xe.force_probe=${XE_DEVID}"
        echo ">>> Reverted Intel xe force_probe via grubby (takes effect after reboot)."
      else
        if [[ -f "${R}/etc/default/grub" ]]; then
          cp -a "${R}/etc/default/grub" "${R}/etc/default/grub.bak.$(date +%Y%m%d-%H%M%S)"
          sed -i -E "s/[[:space:]]*i915\.force_probe=!${XE_DEVID}//g; s/[[:space:]]*xe\.force_probe=${XE_DEVID}//g" "${R}/etc/default/grub"
        fi
        # Clean Fedora BLS boot entries directly if /boot is mounted offline
        for bls in "${R}"/boot/loader/entries/*.conf; do
          [[ -f "$bls" ]] || continue
          sed -i -E "s/[[:space:]]*i915\.force_probe=!${XE_DEVID}//g; s/[[:space:]]*xe\.force_probe=${XE_DEVID}//g" "$bls"
        done
        if [[ "$OFFLINE_ROOT" == "0" ]]; then
          if command -v grub2-mkconfig >/dev/null 2>&1 && [[ -d /boot/grub2 ]]; then
            grub2-mkconfig -o /boot/grub2/grub.cfg
          elif command -v sdbootutil >/dev/null 2>&1; then
            sdbootutil update-all-entries || true
          fi
        fi
        echo ">>> Reverted Intel xe force_probe entries (takes effect on next boot)."
      fi
    fi
  fi
fi

echo -e "\n[6/6] Restoring SELinux contexts & verifying cleanup..."
if [[ "$OFFLINE_ROOT" == "1" || "$SYSTEMD_RUNNING" == "0" ]]; then
  if [[ "$SELINUX_NEEDS_RELABEL" == "1" && -f "${R}/etc/selinux/config" ]] && grep -qE '^SELINUX=(enforcing|permissive)' "${R}/etc/selinux/config"; then
    read -rp "Schedule SELinux relabel on next boot (${R}/.autorelabel)? [Y/n]: " DO_RELABEL
    DO_RELABEL="${DO_RELABEL:-y}"
    if [[ "${DO_RELABEL,,}" == "y" ]]; then
      touch "${R}/.autorelabel"
      echo ">>> Created ${R}/.autorelabel (next boot will relabel modified SELinux files)."
    fi
  fi
else
  safe_restorecon -RFv \
    /etc/plasmalogin.conf.d \
    /etc/sddm.conf.d \
    /etc/gdm \
    /etc/sudoers.d \
    /etc/tmpfiles.d \
    /usr/share/wayland-sessions \
    /usr/share/polkit-1 \
    /usr/local/bin \
    /usr/local/libexec
fi

echo ""
echo "Remaining Wayland sessions in ${R}/usr/share/wayland-sessions:"
ls -la "${R}/usr/share/wayland-sessions" 2>/dev/null || true
if [[ -d "${R}/var/backups/steam-ify" ]]; then
  echo ""
  echo "Pre-install backups were preserved at: ${R}/var/backups/steam-ify"
fi
echo ""
if [[ "$OFFLINE_ROOT" == "1" ]]; then
  echo "Offline rescue complete! Unmount ${R} cleanly (e.g. 'sudo umount -R ${R}') and reboot."
elif [[ "$SYSTEMD_RUNNING" == "0" ]]; then
  echo "Chroot cleanup complete! Exit chroot, unmount cleanly, and reboot."
else
  echo "Uninstall complete! Your display manager was NOT restarted so your current desktop stays open."
  echo "Reboot (or log out) to return to your normal ${DM_NAME} login screen."
fi
