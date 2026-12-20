#!/usr/bin/env bash
set -euo pipefail

MODE_ARG="${1:-}"
case "$MODE_ARG" in
  ""|--install|--repair) ;;
  -h|--help)
    echo "Usage: sudo bash $0 [--install|--repair]"
    exit 0
    ;;
  *)
    echo "Unknown argument: $MODE_ARG (use --install or --repair)" >&2
    exit 1
    ;;
esac

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0 ${MODE_ARG}" >&2
  exit 1
fi

TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  read -rp "Enter the target desktop username: " TARGET_USER
fi
if ! id "$TARGET_USER" >/dev/null 2>&1; then
  echo "User '$TARGET_USER' does not exist." >&2
  exit 1
fi

TARGET_UID="$(id -u "$TARGET_USER")"
USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
SESSION_OVERRIDE_DIR="${USER_HOME}/.config/gamescope-session-plus/sessions.d"
SESSION_OVERRIDE_FILE="${SESSION_OVERRIDE_DIR}/steam"

# Helper: Safe SELinux restorecon (no-op on AppArmor / non-SELinux systems)
safe_restorecon() {
  if command -v restorecon >/dev/null 2>&1 && { ! command -v selinuxenabled >/dev/null 2>&1 || selinuxenabled; }; then
    restorecon "$@" 2>/dev/null || true
  fi
}

# Helper: Timestamped Pre-Install / Pre-Repair Backup System (Optional, max 20)
# Saves original system/user configs, boot/GRUB entries, repos, package state,
# and any pre-existing /usr files before overwriting them into:
#   /var/backups/steam-ify/<YYYYMMDD-HHMMSS>/
# Automatically cleans empty/incomplete dirs and caps history at 20 slots.
BACKUP_BASE="/var/backups/steam-ify"
BACKUP_MAX_SLOTS=20
BACKUP_STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="${BACKUP_BASE}/${BACKUP_STAMP}"
BACKUP_ENABLED=""
BACKUP_INITIALIZED=0
BACKUP_SNAPSHOT_DONE=0
declare -A BACKED_UP_PATHS=()

list_backup_slots() {
  local base="$1"
  [[ -d "$base" ]] || return 0
  find "$base" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
    -regex '.*/[0-9]{8}-[0-9]{6}$' 2>/dev/null | sort
}

clean_empty_backups() {
  local base="$1"
  [[ -d "$base" ]] || return 0
  local d removed=0
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    [[ "$d" == "$BACKUP_DIR" ]] && continue
    if [[ ! -s "${d}/system-state.txt" ]] && [[ -z "$(ls -A "${d}/files" 2>/dev/null || true)" ]]; then
      rm -rf "$d"
      removed=$((removed + 1))
    fi
  done < <(list_backup_slots "$base")
  if (( removed > 0 )); then
    echo ">>> Cleared ${removed} empty/incomplete backup(s) from ${base}."
  fi
}

prune_backups_to_limit() {
  local base="$1"
  local keep="${2:-$BACKUP_MAX_SLOTS}"
  [[ -d "$base" ]] || return 0

  local -a slots=()
  mapfile -t slots < <(list_backup_slots "$base")
  local total="${#slots[@]}"
  if (( total <= keep )); then
    return 0
  fi

  local to_remove=$(( total - keep ))
  local i
  for (( i = 0; i < to_remove; i++ )); do
    rm -rf "${slots[$i]}"
  done
  echo ">>> Pruned ${to_remove} oldest backup(s) in ${base} (kept ${keep}/${BACKUP_MAX_SLOTS} slot(s))."
}

manage_backups_menu() {
  local base="$1"
  clean_empty_backups "$base"
  local -a slots=()
  mapfile -t slots < <(list_backup_slots "$base")
  local count="${#slots[@]}"
  if (( count == 0 )); then
    echo ">>> No backups currently stored in ${base}."
    return 0
  fi

  local size
  size="$(du -sh "$base" 2>/dev/null | awk '{print $1}' || echo '?')"
  echo ""
  echo ">>> Backups in ${base}: ${count}/${BACKUP_MAX_SLOTS} slot(s), total size: ${size}"
  echo "    Oldest: $(basename "${slots[0]}") | Newest: $(basename "${slots[$((count - 1))]}")"
  echo "  [1] Keep only the newest backup (clear $((count - 1)) older)"
  echo "  [2] Keep newest 5 backups"
  echo "  [3] Delete ALL backups in ${base}"
  echo "  [0] Cancel / keep all"
  read -rp "Choose [0-3] (default 0): " CLN_CHOICE
  case "${CLN_CHOICE:-0}" in
    1) prune_backups_to_limit "$base" 1 ;;
    2) prune_backups_to_limit "$base" 5 ;;
    3)
      prune_backups_to_limit "$base" 0
      echo ">>> Cleared all backups in ${base}."
      ;;
    *)
      echo ">>> Keeping existing backups."
      ;;
  esac
}

prompt_backup_choice() {
  [[ -z "$BACKUP_ENABLED" ]] || return 0

  clean_empty_backups "$BACKUP_BASE"
  prune_backups_to_limit "$BACKUP_BASE" "$BACKUP_MAX_SLOTS"

  while true; do
    local -a slots=()
    mapfile -t slots < <(list_backup_slots "$BACKUP_BASE")
    local count="${#slots[@]}"
    if (( count > 0 )); then
      local size
      size="$(du -sh "$BACKUP_BASE" 2>/dev/null | awk '{print $1}' || echo '?')"
      echo ""
      echo ">>> Pre-change Backup (${BACKUP_BASE}: ${count}/${BACKUP_MAX_SLOTS} slot(s), ${size})"
      echo "  [Y] Create a backup before making changes (default; max ${BACKUP_MAX_SLOTS} slots, auto-prunes oldest)"
      echo "  [N] Skip backup for this run"
      echo "  [C] Clear unnecessary / old backups"
      read -rp "Choice [Y/n/c] (default Y): " BK_ANS
      BK_ANS="${BK_ANS:-y}"
      case "${BK_ANS,,}" in
        y) BACKUP_ENABLED="1"; return 0 ;;
        n) BACKUP_ENABLED="0"; echo ">>> Skipping backup for this run."; return 0 ;;
        c) manage_backups_menu "$BACKUP_BASE" ;;
        *) echo "Please enter Y, N, or C." ;;
      esac
    else
      echo ""
      read -rp "Create a pre-change backup in ${BACKUP_BASE} (max ${BACKUP_MAX_SLOTS} slots)? [Y/n]: " BK_ANS
      BK_ANS="${BK_ANS:-y}"
      if [[ "${BK_ANS,,}" == "y" ]]; then
        BACKUP_ENABLED="1"
      else
        BACKUP_ENABLED="0"
        echo ">>> Skipping backup for this run."
      fi
      return 0
    fi
  done
}

init_backup_dir() {
  [[ "$BACKUP_ENABLED" == "1" ]] || return 0
  if [[ "$BACKUP_INITIALIZED" == "0" ]]; then
    mkdir -p "${BACKUP_DIR}/files"
    chmod 0700 "$BACKUP_BASE" "$BACKUP_DIR"
    chown root:root "$BACKUP_BASE" "$BACKUP_DIR"
    cat <<EOF > "${BACKUP_DIR}/manifest.txt"
# Steam-ify Backup Manifest
# Created: $(date -Is)
# Distro:  ${DISTRO_PRETTY} (${DISTRO} ${DISTRO_VER:-$FEDORA_VER})
# Kernel:  $(uname -r)
# User:    ${TARGET_USER} (UID ${TARGET_UID}, ${USER_HOME})
# DE / DM: ${DE_TYPE} / ${DM_NAME} (${DM_SERVICE})
#
# Original files are preserved under: ${BACKUP_DIR}/files/
# Restore a single file with: sudo cp -a "${BACKUP_DIR}/files/<path>" "<path>"
EOF
    chmod 0600 "${BACKUP_DIR}/manifest.txt"
    BACKUP_INITIALIZED=1
    echo ">>> Backup directory initialized: ${BACKUP_DIR}"
  fi
}

backup_path() {
  [[ "$BACKUP_ENABLED" == "1" ]] || return 0
  local p="$1"
  [[ -n "$p" ]] || return 0
  [[ -e "$p" || -L "$p" ]] || return 0
  [[ -z "${BACKED_UP_PATHS[$p]:-}" ]] || return 0

  init_backup_dir

  local rel="${p#/}"
  local dest="${BACKUP_DIR}/files/${rel}"
  if [[ -e "$dest" || -L "$dest" ]]; then
    BACKED_UP_PATHS["$p"]=1
    return 0
  fi

  mkdir -p "$(dirname "$dest")"
  cp -a "$p" "$dest" 2>/dev/null || cp -Rp "$p" "$dest"
  BACKED_UP_PATHS["$p"]=1
  echo "$p" >> "${BACKUP_DIR}/manifest.txt"
}

create_system_backup_snapshot() {
  [[ "$BACKUP_SNAPSHOT_DONE" == "0" ]] || return 0
  prompt_backup_choice
  if [[ "$BACKUP_ENABLED" != "1" ]]; then
    BACKUP_SNAPSHOT_DONE=1
    return 0
  fi
  init_backup_dir

  echo ">>> Backing up existing system & user configs to ${BACKUP_DIR}..."

  {
    echo "=== Timestamp ==="
    date -Is
    echo ""
    echo "=== Kernel & /proc/cmdline ==="
    uname -a
    cat /proc/cmdline 2>/dev/null || true
    echo ""
    echo "=== Display Manager Symlink ==="
    ls -l /etc/systemd/system/display-manager.service 2>/dev/null || true
    readlink -f /etc/systemd/system/display-manager.service 2>/dev/null || true
    echo ""
    echo "=== grub2-editenv list ==="
    grub2-editenv - list 2>/dev/null || true
    echo ""
    echo "=== grubby --info=ALL ==="
    grubby --info=ALL 2>/dev/null || true
    echo ""
    echo "=== AccountsService User (${TARGET_USER}) ==="
    cat "/var/lib/AccountsService/users/${TARGET_USER}" 2>/dev/null || true
  } > "${BACKUP_DIR}/system-state.txt"
  chmod 0600 "${BACKUP_DIR}/system-state.txt"

  rpm -qa --qf '%{NAME}\n' 2>/dev/null | sort > "${BACKUP_DIR}/packages-before.txt" || true
  if [[ "$DISTRO" == "fedora" ]]; then
    dnf repolist --all > "${BACKUP_DIR}/repos-before.txt" 2>/dev/null || true
  else
    zypper lr -d > "${BACKUP_DIR}/repos-before.txt" 2>/dev/null || true
  fi
  if command -v flatpak >/dev/null 2>&1; then
    {
      echo "# System flatpaks:"
      flatpak list --system --columns=application,origin 2>/dev/null || true
      echo "# User flatpaks (${TARGET_USER}):"
      sudo -u "$TARGET_USER" flatpak list --user --columns=application,origin 2>/dev/null || true
    } > "${BACKUP_DIR}/flatpaks-before.txt"
  fi
  chmod 0600 "${BACKUP_DIR}"/*.txt 2>/dev/null || true

  local repo_dir="/etc/zypp/repos.d"
  [[ "$DISTRO" == "fedora" ]] && repo_dir="/etc/yum.repos.d"

  local p
  for p in \
    /etc/gdm/custom.conf \
    "/var/lib/AccountsService/users/${TARGET_USER}" \
    /etc/plasmalogin.conf.d \
    /etc/sddm.conf \
    /etc/sddm.conf.d \
    /etc/default/grub \
    /etc/kernel/cmdline \
    /boot/grub2/grubenv \
    /boot/grub2/grub.cfg \
    /boot/loader/entries \
    "$repo_dir" \
    /etc/sudoers.d/steamos-session \
    /etc/steamos-boot-mode.conf \
    /etc/security/limits.d/99-steamos-gamescope.conf \
    /etc/tmpfiles.d/steamos-oneshot.conf \
    /etc/security/limits.d/99-steamos-gamescope.conf \
    /etc/systemd/system/steamos-gdm-reset.service \
    /etc/systemd/system/steamos-nvidia-steam-suspend.service \
    /etc/systemd/system/steamos-nvidia-steam-resume.service \
    /etc/systemd/user/gamescope-session-plus@.service.d \
    /etc/gamescope/scripts/50-nvidia-drm-fix.lua \
    /usr/local/libexec/steamos-nvidia-keepalive \
    /usr/local/libexec/steamos-nvidia-steam-sleep \
    /usr/local/libexec/steamos-session-helper \
    /usr/local/libexec/steamos-nested-gamescope \
    /usr/local/libexec/steamos-nested-kwin \
    /usr/local/bin/steamos-session-select \
    /usr/local/bin/steamos-update \
    /usr/local/bin/steamos-select-branch \
    /usr/bin/steamos-polkit-helpers/steamos-update \
    /usr/bin/steamos-polkit-helpers/steamos-select-branch \
    /usr/lib/os-branch-select \
    /usr/libexec/os-branch-select \
    /usr/share/wayland-sessions/gamescope-session-steam.desktop \
    /usr/share/wayland-sessions/gamescope-session.desktop \
    /usr/share/wayland-sessions/steamos-nested-gamescope.desktop \
    "${USER_HOME}/.config/gamescope-session-plus" \
    "${USER_HOME}/.config/environment.d/gamescope-session-plus.conf" \
    "${USER_HOME}/.config/autostart/clear-steamos-oneshot.desktop" \
    "${USER_HOME}/.local/share/applications/return-to-gaming-mode.desktop" \
    "${USER_HOME}/Desktop/return-to-gaming-mode.desktop" \
    "${USER_HOME}/.local/share/Steam/config/config.vdf" \
    "${USER_HOME}/.local/share/Steam/config/uioverrides/movies"; do
    backup_path "$p"
  done

  BACKUP_SNAPSHOT_DONE=1
  prune_backups_to_limit "$BACKUP_BASE" "$BACKUP_MAX_SLOTS"
  echo ">>> Pre-change backup complete (${#BACKED_UP_PATHS[@]} path(s) archived in ${BACKUP_DIR})."
}

# Helper: Detect Linux distribution (Fedora vs openSUSE Tumbleweed/Slowroll)
DISTRO="unknown"
DISTRO_ID=""
DISTRO_VER=""
DISTRO_PRETTY="Unknown Linux"
FEDORA_VER=""
VM_TYPE=""

is_wsl() {
  [[ -n "${WSL_DISTRO_NAME:-}" || -n "${WSL_INTEROP:-}" ]] && return 0
  [[ -e /proc/sys/fs/binfmt_misc/WSLInterop || -e /proc/sys/fs/binfmt_misc/WSLInterop-late ]] && return 0
  grep -qiE 'microsoft.*wsl|wsl2|microsoft-standard' /proc/version /proc/sys/kernel/osrelease 2>/dev/null && return 0
  [[ "$(systemd-detect-virt 2>/dev/null || true)" == "wsl" ]] && return 0
  return 1
}

check_virtualization() {
  if is_wsl; then
    echo "==============================================================================" >&2
    echo " ERROR: Windows Subsystem for Linux (WSL) detected — NOT supported!" >&2
    echo "------------------------------------------------------------------------------" >&2
    echo " WSL lacks a Linux display manager (plasmalogin/sddm/gdm) and hardware" >&2
    echo " DRM/KMS scanout required for SteamOS Gaming Mode (Gamescope)." >&2
    echo " Please run Steam-ify on bare-metal Linux or a KVM/QEMU VM with VFIO GPU" >&2
    echo " passthrough." >&2
    echo "==============================================================================" >&2
    exit 1
  fi

  VM_TYPE=""
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    VM_TYPE="$(systemd-detect-virt --vm 2>/dev/null || true)"
    [[ "$VM_TYPE" == "none" ]] && VM_TYPE=""
  fi
  if [[ -z "$VM_TYPE" ]] && grep -qiE 'kvm|qemu|vmware|virtualbox|bochs|xen|hyper-v|parallels' \
      /sys/class/dmi/id/product_name /sys/class/dmi/id/sys_vendor 2>/dev/null; then
    VM_TYPE="vm"
  fi

  [[ -n "$VM_TYPE" ]] || return 0

  local has_real_gpu=0 has_virt_gpu=0 dev cls ven
  for dev in /sys/bus/pci/devices/*; do
    [[ -r "$dev/class" && -r "$dev/vendor" ]] || continue
    cls="$(cat "$dev/class" 2>/dev/null || true)"
    [[ "$cls" == 0x03* ]] || continue
    ven="$(cat "$dev/vendor" 2>/dev/null || true)"
    case "${ven,,}" in
      0x1002|0x10de|0x8086) has_real_gpu=1 ;;
      *)                    has_virt_gpu=1 ;;
    esac
  done

  if [[ "$has_real_gpu" == "1" ]]; then
    echo "==============================================================================" >&2
    echo " NOTE: Virtual Machine (${VM_TYPE}) with PCIe GPU passthrough (VFIO) detected." >&2
    echo "------------------------------------------------------------------------------" >&2
    echo " VFIO GPU passthrough is supported similarly to bare metal." >&2
    if [[ "$has_virt_gpu" == "1" ]]; then
      echo " Tip: An extra virtual display adapter (e.g. virtio-gpu/qxl/bochs) is also" >&2
      echo " attached — remove/disable it in your VM config if Gamescope picks the wrong" >&2
      echo " output." >&2
    fi
    echo "==============================================================================" >&2
  else
    echo "==============================================================================" >&2
    echo " WARNING: Virtual Machine (${VM_TYPE}) with virtual GPU only detected!" >&2
    echo "------------------------------------------------------------------------------" >&2
    echo " Gamescope requires a real Vulkan 1.3+ GPU with DMA-BUF & atomic KMS" >&2
    echo " (bare metal or KVM/QEMU VFIO GPU passthrough). Virtual GPUs (virtio-gpu," >&2
    echo " qxl, vmwgfx, vboxvideo) usually black-screen or crash in Gaming Mode." >&2
    echo " Only useful for dry-testing scripts — do NOT enable autologin in Step 8." >&2
    echo "==============================================================================" >&2
    read -rp "Continue in virtual-GPU VM anyway? [y/N]: " CONT_VM
    if [[ "${CONT_VM,,}" != "y" ]]; then
      echo "Aborted."
      exit 1
    fi
  fi
}

detect_distro() {
  check_virtualization

  if [[ -r /etc/os-release ]]; then
    # shellcheck source=/dev/null
    . /etc/os-release
    DISTRO_ID="${ID:-}"
    DISTRO_VER="${VERSION_ID:-}"
    DISTRO_PRETTY="${PRETTY_NAME:-${NAME:-Linux}}"
    case "$DISTRO_ID" in
      fedora)
        DISTRO="fedora"
        FEDORA_VER="$(rpm -E %fedora 2>/dev/null || echo "${VERSION_ID:-}")"
        ;;
      opensuse-tumbleweed|opensuse-slowroll|opensuse-leap|opensuse*)
        DISTRO="opensuse"
        ;;
      *)
        if [[ "${ID_LIKE:-}" == *fedora* ]]; then
          DISTRO="fedora"
          FEDORA_VER="$(rpm -E %fedora 2>/dev/null || echo "${VERSION_ID:-}")"
        elif [[ "${ID_LIKE:-}" == *suse* ]]; then
          DISTRO="opensuse"
        fi
        ;;
    esac
  fi

  if [[ "$DISTRO" == "unknown" ]]; then
    echo "ERROR: Unsupported distribution (${DISTRO_PRETTY}). Supported: Fedora, openSUSE Tumbleweed/Slowroll." >&2
    exit 1
  fi

  # Block immutable Fedora Atomic / OSTree variants (Silverblue, Kinoite, etc.)
  if [[ "$DISTRO" == "fedora" ]] && {
       [[ -e /run/ostree-booted ]] ||
       [[ "${VARIANT_ID:-}" =~ ^(silverblue|kinoite|sericea|onyx|cosmic-atomic|iot|coreos)$ ]];
     }; then
    echo "==============================================================================" >&2
    echo " ERROR: Immutable Fedora Atomic / OSTree system detected (${DISTRO_PRETTY})!" >&2
    echo "------------------------------------------------------------------------------" >&2
    echo " This script targets mutable Fedora installations (using dnf and writable /usr)." >&2
    echo " On Fedora Atomic (Silverblue / Kinoite / etc.), /usr is read-only." >&2
    echo "" >&2
    echo " Recommended: Rebase to or install Bazzite (https://bazzite.gg) instead —" >&2
    echo " it is built on Fedora Atomic with full SteamOS Gaming Mode pre-integrated." >&2
    echo "==============================================================================" >&2
    exit 1
  fi

  # Block immutable openSUSE (Aeon / Kalpa / MicroOS) where /usr is read-only
  if [[ "$DISTRO" == "opensuse" && ! -w /usr ]]; then
    echo "==============================================================================" >&2
    echo " ERROR: Immutable openSUSE system detected (${DISTRO_PRETTY}, read-only /usr)!" >&2
    echo " This script targets mutable openSUSE Tumbleweed / Slowroll installations." >&2
    echo "==============================================================================" >&2
    exit 1
  fi

  # Guard minimum Fedora version (40+) and warn on EOL Fedora / openSUSE Leap
  if [[ "$DISTRO" == "fedora" && "$FEDORA_VER" =~ ^[0-9]+$ ]]; then
    if (( FEDORA_VER < 40 )); then
      echo "==============================================================================" >&2
      echo " ERROR: Fedora ${FEDORA_VER} is NOT supported (minimum supported: Fedora 40)!" >&2
      echo "------------------------------------------------------------------------------" >&2
      echo " Fedora releases older than 40 lack Plasma 6 Wayland, GNOME 46+, modern" >&2
      echo " Gamescope/explicit sync, and active RPM Fusion / Bazzite COPR repositories." >&2
      echo " Please upgrade to Fedora 40 or newer (recommended: Fedora 43+)." >&2
      echo "==============================================================================" >&2
      exit 1
    elif (( FEDORA_VER < 43 )); then
      echo "==============================================================================" >&2
      echo " WARNING: Fedora ${FEDORA_VER} is outdated / end-of-life (recommended: Fedora 43+)." >&2
      echo " RPM Fusion and Bazzite COPR updates may be unavailable or outdated." >&2
      echo "==============================================================================" >&2
      read -rp "Continue anyway? [y/N]: " CONT_OLD_DISTRO
      if [[ "${CONT_OLD_DISTRO,,}" != "y" ]]; then
        echo "Aborted. Please upgrade to a currently supported Fedora release first."
        exit 1
      fi
    fi

    # Warn on Fedora Beta / Prerelease / Rawhide
    if [[ -n "${RELEASE_TYPE:-}" && "${RELEASE_TYPE,,}" != "stable" ]] ||
       [[ "${DISTRO_PRETTY,,}" == *prerelease* || "${DISTRO_PRETTY,,}" == *beta* || "${DISTRO_PRETTY,,}" == *rawhide* ]]; then
      echo "==============================================================================" >&2
      echo " WARNING: Pre-release / Beta / Rawhide Fedora detected (${DISTRO_PRETTY})!" >&2
      echo "------------------------------------------------------------------------------" >&2
      echo " Third-party repos (RPM Fusion, Bazzite COPR) and GPU drivers (NVIDIA akmods," >&2
      echo " Mesa, gamescope) may lag behind or break on pre-release kernels/updates." >&2
      echo " If Bazzite COPR has no builds yet, this script will fall back to ChimeraOS." >&2
      echo "==============================================================================" >&2
      read -rp "Continue on pre-release Fedora anyway? [y/N]: " CONT_BETA_FEDORA
      if [[ "${CONT_BETA_FEDORA,,}" != "y" ]]; then
        echo "Aborted."
        exit 1
      fi
    fi
  elif [[ "$DISTRO" == "opensuse" && ( "$DISTRO_ID" == "opensuse-leap" || "$DISTRO_PRETTY" == *Leap* ) ]]; then
    local leap_major="${DISTRO_VER%%.*}"
    if [[ "$leap_major" =~ ^[0-9]+$ ]] && (( leap_major >= 16 )); then
      echo "==============================================================================" >&2
      echo " NOTE: ${DISTRO_PRETTY} detected — Partial / Best-Effort Support." >&2
      echo "------------------------------------------------------------------------------" >&2
      echo " Leap ${DISTRO_VER} has a modern Wayland/Plasma 6/GNOME base and official NVIDIA" >&2
      echo " repo support (01-nvidia-setup.sh), though its fixed-release Mesa/gamescope" >&2
      echo " stack trails Tumbleweed/Slowroll and may require OBS games:tools." >&2
      echo "==============================================================================" >&2
      read -rp "Continue on openSUSE Leap ${DISTRO_VER}? [Y/n]: " CONT_LEAP
      if [[ "${CONT_LEAP,,}" == "n" ]]; then
        echo "Aborted."
        exit 1
      fi
    else
      echo "==============================================================================" >&2
      echo " WARNING: ${DISTRO_PRETTY} detected — Partial / Best-Effort Support (Legacy Base)!" >&2
      echo "------------------------------------------------------------------------------" >&2
      echo " Leap 15.x ships an older kernel, Mesa, and XWayland stack (missing modern" >&2
      echo " explicit sync) and requires OBS games:tools for gamescope. Even with NVIDIA" >&2
      echo " drivers installed, SteamOS Gaming Mode may glitch or fail to start." >&2
      echo " Strongly recommended: openSUSE Tumbleweed, Slowroll, or Leap 16+." >&2
      echo "==============================================================================" >&2
      read -rp "Continue anyway at your own risk? [y/N]: " CONT_OLD_DISTRO
      if [[ "${CONT_OLD_DISTRO,,}" != "y" ]]; then
        echo "Aborted."
        exit 1
      fi
    fi
  fi
}

# ------------------------------------------------------------------------------
# Helper: Detect Display Manager (plasmalogin / sddm / gdm) and Desktop Session
# ------------------------------------------------------------------------------
DM_TYPE=""
DM_NAME=""
DM_SERVICE=""
DM_CONF_DIR=""
STALE_DM_CONF_DIR=""
DE_TYPE=""
DESKTOP_SESSION_FILE=""
DESKTOP_SESSION_NAME=""

detect_dm_and_de() {
  local dm_link=""
  if [[ -L /etc/systemd/system/display-manager.service ]]; then
    dm_link="$(readlink -f /etc/systemd/system/display-manager.service || true)"
  fi

  if [[ "$dm_link" == *plasmalogin.service ]] || rpm -q plasma-login-manager >/dev/null 2>&1; then
    DM_TYPE="plasmalogin"
    DM_NAME="Plasma Login Manager"
    DM_SERVICE="plasmalogin.service"
    DM_CONF_DIR="/etc/plasmalogin.conf.d"
    STALE_DM_CONF_DIR="/etc/sddm.conf.d"
    DE_TYPE="kde"
  elif [[ "$dm_link" == *sddm.service ]] || rpm -q sddm >/dev/null 2>&1; then
    DM_TYPE="sddm"
    DM_NAME="SDDM"
    DM_SERVICE="sddm.service"
    DM_CONF_DIR="/etc/sddm.conf.d"
    STALE_DM_CONF_DIR="/etc/plasmalogin.conf.d"
    DE_TYPE="kde"
  elif [[ "$dm_link" == *gdm.service ]] || rpm -q gdm >/dev/null 2>&1; then
    DM_TYPE="gdm"
    DM_NAME="GDM (GNOME)"
    DM_SERVICE="gdm.service"
    DM_CONF_DIR="/etc/gdm"
    STALE_DM_CONF_DIR=""
    DE_TYPE="gnome"
  else
    echo "ERROR: Could not detect a supported display manager (plasmalogin, sddm, or gdm)." >&2
    exit 1
  fi

  if [[ "$DE_TYPE" == "kde" ]]; then
    if [[ -f /usr/share/wayland-sessions/plasma.desktop ]]; then
      DESKTOP_SESSION_FILE="plasma.desktop"
    elif [[ -f /usr/share/wayland-sessions/plasma6.desktop ]]; then
      DESKTOP_SESSION_FILE="plasma6.desktop"
    elif [[ -f /usr/share/wayland-sessions/plasmawayland.desktop ]]; then
      DESKTOP_SESSION_FILE="plasmawayland.desktop"
    else
      DESKTOP_SESSION_FILE="plasma.desktop"
    fi
  else
    if [[ -f /usr/share/wayland-sessions/gnome.desktop ]]; then
      DESKTOP_SESSION_FILE="gnome.desktop"
    elif [[ -f /usr/share/wayland-sessions/gnome-wayland.desktop ]]; then
      DESKTOP_SESSION_FILE="gnome-wayland.desktop"
    else
      DESKTOP_SESSION_FILE="gnome.desktop"
    fi
  fi
  DESKTOP_SESSION_NAME="${DESKTOP_SESSION_FILE%.desktop}"
}

# Helper: Safely copy files from a git repo's usr/ tree into /usr/ without
# overwriting existing system directory permissions, ownership, or SELinux labels
DEPLOYED_PATHS=()
deploy_usr_tree() {
  local src_usr="$1"
  local item rel dest dir
  while IFS= read -r -d '' item; do
    rel="${item#"${src_usr}/"}"
    dest="/usr/${rel}"
    dir="$(dirname "$dest")"
    if [[ ! -d "$dir" ]]; then
      mkdir -p "$dir"
      DEPLOYED_PATHS+=("$dir")
    fi
    backup_path "$dest"
    rm -f "$dest"
    cp -P --no-preserve=ownership,context "$item" "$dest"
    DEPLOYED_PATHS+=("$dest")
  done < <(find "$src_usr" \( -type f -o -type l \) -print0)
}

deploy_chimeraos_session() {
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  git clone --depth 1 https://github.com/ChimeraOS/gamescope-session.git "$tmp_dir/gamescope-session"
  git clone --depth 1 https://github.com/ChimeraOS/gamescope-session-steam.git "$tmp_dir/gamescope-session-steam"

  deploy_usr_tree "$tmp_dir/gamescope-session/usr"
  deploy_usr_tree "$tmp_dir/gamescope-session-steam/usr"
  rm -rf "$tmp_dir"

  if [[ -L /usr/share/wayland-sessions/gamescope-session.desktop ]]; then
    backup_path /usr/share/wayland-sessions/gamescope-session.desktop
    rm -fv /usr/share/wayland-sessions/gamescope-session.desktop
  fi
}

# Helper: Detect GPU topology from sysfs (+ vulkaninfo when available)
INTEL_CARDS=()
AMD_CARDS=()
NVIDIA_CARDS=()

AMD_DGPU_CARD=""
AMD_DGPU_DEVID=""
AMD_DGPU_DRI_PRIME=""
AMD_DGPU_HAS_DISPLAY=0

NVIDIA_DGPU_CARD=""
NVIDIA_DGPU_DEVID=""
NVIDIA_DGPU_HAS_DISPLAY=0

INTEL_IGPU_CARD=""
INTEL_IGPU_DEVID=""
INTEL_DGPU_CARD=""
INTEL_DGPU_DEVID=""
INTEL_DGPU_DRI_PRIME=""
INTEL_DGPU_HAS_DISPLAY=0

INTEL_HAS_EDP=0
GPU_TOPOLOGY="unknown"

# Returns 0 if the given NVIDIA GPU PCI device ID (4-hex-digit string, e.g. '1bbb')
# is pre-Turing legacy hardware (Kepler / Maxwell / Pascal / Volta: PCI ID < 0x1e00).
# Turing (GTX 16xx / RTX 20xx) and newer GPUs all start at 0x1e00+.
nvidia_is_legacy_pre_turing() {
  local devid="${1#0x}"
  devid="${devid,,}"
  [[ "$devid" =~ ^[0-9a-f]{4}$ ]] || return 1
  (( 16#${devid} < 16#1e00 ))
}

# Returns 0 if the given Intel GPU (card, devid) is 12th Gen+ (Alder Lake /
# Raptor Lake / Meteor Lake / Lunar Lake / Arrow Lake) or discrete Intel Arc
# (Alchemist / Battlemage) — i.e., running 'xe' or supported by 'xe' while
# excluding 11th Gen Tiger Lake / Rocket Lake (9axx / 4cxx) & Atom (4exx / 45xx).
intel_is_gen12plus_or_xe() {
  local card="$1"
  local devid="${2,,}"
  local drv=""
  drv="$(basename "$(readlink -f "/sys/class/drm/${card}/device/driver" 2>/dev/null || true)" 2>/dev/null || true)"
  [[ "$drv" == "xe" ]] && return 0

  # Exclude 6th-11th Gen / legacy Atom device ID families even if present in xe aliases
  case "$devid" in
    19*|59*|3e*|9b*|8a*|9a*|4c*|4e*|45*) return 1 ;;
  esac

  if command -v modinfo >/dev/null 2>&1; then
    if modinfo -F alias xe 2>/dev/null | grep -qi "v00008086d0000${devid}"; then
      return 0
    fi
  fi
  return 1
}

card_has_connected_output() {
  local card="$1"
  local st
  for st in /sys/class/drm/"${card}"-*/status; do
    [[ -f "$st" ]] || continue
    if [[ "$(cat "$st" 2>/dev/null || true)" == "connected" ]]; then
      return 0
    fi
  done
  return 1
}

card_has_connected_edp() {
  local card="$1"
  local st
  for st in /sys/class/drm/"${card}"-eDP*/status; do
    [[ -f "$st" ]] || continue
    if [[ "$(cat "$st" 2>/dev/null || true)" == "connected" ]]; then
      return 0
    fi
  done
  return 1
}

detect_gpus() {
  INTEL_CARDS=()
  AMD_CARDS=()
  NVIDIA_CARDS=()
  AMD_DGPU_CARD=""
  AMD_DGPU_DEVID=""
  AMD_DGPU_DRI_PRIME=""
  AMD_DGPU_HAS_DISPLAY=0
  NVIDIA_DGPU_CARD=""
  NVIDIA_DGPU_DEVID=""
  NVIDIA_DGPU_HAS_DISPLAY=0
  INTEL_IGPU_CARD=""
  INTEL_IGPU_DEVID=""
  INTEL_DGPU_CARD=""
  INTEL_DGPU_DEVID=""
  INTEL_DGPU_DRI_PRIME=""
  INTEL_DGPU_HAS_DISPLAY=0
  INTEL_HAS_EDP=0
  GPU_TOPOLOGY="unknown"

  local card_path card vendor devid slot vram boot_vga
  for card_path in /sys/class/drm/card[0-9]*; do
    [[ -d "$card_path/device" ]] || continue
    card="$(basename "$card_path")"
    [[ "$card" =~ ^card[0-9]+$ ]] || continue

    vendor="$(tr '[:upper:]' '[:lower:]' < "$card_path/device/vendor" 2>/dev/null | sed 's/^0x//')"
    devid="$(tr '[:upper:]' '[:lower:]' < "$card_path/device/device" 2>/dev/null | sed 's/^0x//')"
    slot="$(grep -m1 '^PCI_SLOT_NAME=' "$card_path/device/uevent" 2>/dev/null | cut -d= -f2 || true)"
    vram="$(cat "$card_path/device/mem_info_vram_total" 2>/dev/null || echo 0)"
    boot_vga="$(cat "$card_path/device/boot_vga" 2>/dev/null || echo 0)"

    case "$vendor" in
      8086)
        INTEL_CARDS+=("${card}|${devid}|${slot}|${vram}|${boot_vga}")
        if card_has_connected_edp "$card"; then
          INTEL_HAS_EDP=1
        fi
        ;;
      1002)
        AMD_CARDS+=("${card}|${devid}|${slot}|${vram}|${boot_vga}")
        ;;
      10de)
        NVIDIA_CARDS+=("${card}|${devid}|${slot}|${vram}|${boot_vga}")
        NVIDIA_DGPU_CARD="$card"
        NVIDIA_DGPU_DEVID="$devid"
        if card_has_connected_output "$card"; then
          NVIDIA_DGPU_HAS_DISPLAY=1
        fi
        ;;
    esac
  done

  if [[ ${#AMD_CARDS[@]} -ge 2 ]]; then
    local vk_amd_dgpu=""
    if command -v vulkaninfo >/dev/null 2>&1; then
      vk_amd_dgpu="$(vulkaninfo --summary 2>/dev/null | awk '
        /vendorID/ { v=$NF }
        /deviceID/ { d=$NF }
        /deviceType/ {
          if (tolower(v) == "0x1002" && $NF == "PHYSICAL_DEVICE_TYPE_DISCRETE_GPU") {
            sub(/^0x/, "", d); print tolower(d); exit
          }
        }
      ' || true)"
    fi

    local best_vram=-1 entry c d s vr bv
    for entry in "${AMD_CARDS[@]}"; do
      IFS='|' read -r c d s vr bv <<< "$entry"
      if [[ -n "$vk_amd_dgpu" && "$d" == "$vk_amd_dgpu" ]]; then
        AMD_DGPU_CARD="$c"
        AMD_DGPU_DEVID="$d"
        AMD_DGPU_DRI_PRIME="pci-${s//[:.]/_}"
        break
      fi
      if (( vr > best_vram )) || { (( vr == best_vram )) && [[ "$bv" == "0" ]]; }; then
        best_vram="$vr"
        AMD_DGPU_CARD="$c"
        AMD_DGPU_DEVID="$d"
        AMD_DGPU_DRI_PRIME="pci-${s//[:.]/_}"
      fi
    done
    if [[ -n "$AMD_DGPU_CARD" ]] && card_has_connected_output "$AMD_DGPU_CARD"; then
      AMD_DGPU_HAS_DISPLAY=1
    fi
  elif [[ ${#AMD_CARDS[@]} -eq 1 ]]; then
    local c d s vr bv
    IFS='|' read -r c d s vr bv <<< "${AMD_CARDS[0]}"
    AMD_DGPU_CARD="$c"
    AMD_DGPU_DEVID="$d"
    AMD_DGPU_DRI_PRIME="pci-${s//[:.]/_}"
    if card_has_connected_output "$c"; then
      AMD_DGPU_HAS_DISPLAY=1
    fi
  fi

  if [[ ${#INTEL_CARDS[@]} -ge 2 ]]; then
    local vk_intel_dgpu=""
    if command -v vulkaninfo >/dev/null 2>&1; then
      vk_intel_dgpu="$(vulkaninfo --summary 2>/dev/null | awk '
        /vendorID/ { v=$NF }
        /deviceID/ { d=$NF }
        /deviceType/ {
          if (tolower(v) == "0x8086" && $NF == "PHYSICAL_DEVICE_TYPE_DISCRETE_GPU") {
            sub(/^0x/, "", d); print tolower(d); exit
          }
        }
      ' || true)"
    fi

    local entry c d s vr bv
    for entry in "${INTEL_CARDS[@]}"; do
      IFS='|' read -r c d s vr bv <<< "$entry"
      if [[ -n "$vk_intel_dgpu" && "$d" == "$vk_intel_dgpu" ]]; then
        INTEL_DGPU_CARD="$c"
        INTEL_DGPU_DEVID="$d"
        INTEL_DGPU_DRI_PRIME="pci-${s//[:.]/_}"
      elif [[ "$s" == 0000:00:02.* ]]; then
        INTEL_IGPU_CARD="$c"
        INTEL_IGPU_DEVID="$d"
      elif [[ -z "$INTEL_DGPU_CARD" ]]; then
        # Any non-00:02 Intel card on a PCIe bus is a discrete Intel Arc GPU
        INTEL_DGPU_CARD="$c"
        INTEL_DGPU_DEVID="$d"
        INTEL_DGPU_DRI_PRIME="pci-${s//[:.]/_}"
      fi
    done
    # Fallback if both cards had unusual PCI slots
    if [[ -z "$INTEL_IGPU_CARD" ]]; then
      for entry in "${INTEL_CARDS[@]}"; do
        IFS='|' read -r c d s vr bv <<< "$entry"
        if [[ "$c" != "$INTEL_DGPU_CARD" ]]; then
          INTEL_IGPU_CARD="$c"
          INTEL_IGPU_DEVID="$d"
          break
        fi
      done
    fi
    if [[ -n "$INTEL_DGPU_CARD" ]] && card_has_connected_output "$INTEL_DGPU_CARD"; then
      INTEL_DGPU_HAS_DISPLAY=1
    fi
  elif [[ ${#INTEL_CARDS[@]} -eq 1 ]]; then
    local c d s vr bv
    IFS='|' read -r c d s vr bv <<< "${INTEL_CARDS[0]}"
    INTEL_IGPU_CARD="$c"
    INTEL_IGPU_DEVID="$d"
  fi

  if [[ ${#AMD_CARDS[@]} -ge 2 && ${#NVIDIA_CARDS[@]} -eq 0 ]]; then
    GPU_TOPOLOGY="amd_amd_hybrid"
  elif [[ ${#INTEL_CARDS[@]} -ge 2 && ${#AMD_CARDS[@]} -eq 0 && ${#NVIDIA_CARDS[@]} -eq 0 && -n "$INTEL_DGPU_CARD" ]]; then
    GPU_TOPOLOGY="intel_intel_hybrid"
  elif [[ ${#INTEL_CARDS[@]} -ge 1 && ${#NVIDIA_CARDS[@]} -ge 1 ]]; then
    GPU_TOPOLOGY="intel_nvidia_hybrid"
  elif [[ ${#INTEL_CARDS[@]} -ge 1 && ${#AMD_CARDS[@]} -ge 1 ]]; then
    GPU_TOPOLOGY="intel_amd_hybrid"
  elif [[ ${#AMD_CARDS[@]} -ge 1 && ${#NVIDIA_CARDS[@]} -ge 1 ]]; then
    GPU_TOPOLOGY="amd_nvidia_hybrid"
  elif [[ ${#NVIDIA_CARDS[@]} -ge 1 && ${#INTEL_CARDS[@]} -eq 0 && ${#AMD_CARDS[@]} -eq 0 ]]; then
    GPU_TOPOLOGY="nvidia_only"
  elif [[ ${#AMD_CARDS[@]} -eq 1 && ${#INTEL_CARDS[@]} -eq 0 && ${#NVIDIA_CARDS[@]} -eq 0 ]]; then
    GPU_TOPOLOGY="amd_only"
  elif [[ ${#INTEL_CARDS[@]} -ge 1 && ${#AMD_CARDS[@]} -eq 0 && ${#NVIDIA_CARDS[@]} -eq 0 ]]; then
    GPU_TOPOLOGY="intel_only"
  else
    GPU_TOPOLOGY="unknown"
  fi
}

# Helper: Detect currently configured Gaming Mode session (for Repair mode)
GAMING_SESSION_FILE="gamescope-session-steam.desktop"
GAMING_SESSION_NAME="gamescope-session-steam"
USE_WAYLAND_BYPASS=0
SESSION_SOURCE="unknown"

detect_existing_gaming_session() {
  if [[ -f /usr/share/wayland-sessions/steamos-nested-gamescope.desktop ]]; then
    GAMING_SESSION_FILE="steamos-nested-gamescope.desktop"
    GAMING_SESSION_NAME="steamos-nested-gamescope"
    USE_WAYLAND_BYPASS=1
  else
    GAMING_SESSION_FILE="gamescope-session-steam.desktop"
    GAMING_SESSION_NAME="gamescope-session-steam"
    USE_WAYLAND_BYPASS=0
  fi

  if rpm -q gamescope-session-steam >/dev/null 2>&1; then
    SESSION_SOURCE="bazzite-rpm"
  elif [[ -f /usr/share/wayland-sessions/gamescope-session-steam.desktop ]]; then
    SESSION_SOURCE="chimeraos-or-local"
  else
    SESSION_SOURCE="missing"
  fi
}

# Helper: RPM-safe minimal Wayland bypass for Intel i915 DRM bugs.
# Uses kwin_wayland on KDE, or cage (single-app Wayland kiosk) on GNOME.
install_wayland_gamescope_bypass() {
  local client_env="$1"
  local prefer_vk_device="${2:-}"
  local bypass_exec=""
  local env_vars="${client_env#env }"
  [[ "$env_vars" == "env" ]] && env_vars=""

  if [[ "$DE_TYPE" == "kde" ]]; then
    # Dedicated KWin wrapper with an isolated XDG_CONFIG_HOME (~/.config/steamos-nested-kwin)
    # that enables KWin's built-in HideCursor effect (2s idle) without touching Desktop
    # Mode's ~/.config/kwinrc. HideOnTyping=false ensures keyboard play (WASD/arrows) in
    # games never fights cursor visibility; cursor still hides after 2s of mouse inactivity.
    cat <<'EOF' > /usr/local/libexec/steamos-nested-kwin
#!/usr/bin/env bash
set -euo pipefail

ORIG_CFG="${XDG_CONFIG_HOME:-$HOME/.config}"
KWIN_CFG_DIR="${ORIG_CFG}/steamos-nested-kwin"
mkdir -p "$KWIN_CFG_DIR"

# Inherit Plasma display layout/scaling if present
if [[ -f "${ORIG_CFG}/kwinoutputconfig.json" && ! -f "${KWIN_CFG_DIR}/kwinoutputconfig.json" ]]; then
  cp -f "${ORIG_CFG}/kwinoutputconfig.json" "${KWIN_CFG_DIR}/kwinoutputconfig.json" 2>/dev/null || true
fi

cat <<'KWINRC' > "${KWIN_CFG_DIR}/kwinrc"
[Compositing]
LatencyPolicy=Low
AllowTearing=false

[Plugins]
hidecursorEnabled=true

[Effect-hidecursor]
InactivityDuration=2
HideOnTyping=false
KWINRC

# Prefer white SteamOS-style cursor inside nested KWin (leaves Desktop Mode untouched)
CURSOR_THEME="Breeze_Light"
if [[ -d /usr/share/icons/steam || -d "${HOME}/.local/share/icons/steam" ]]; then
  CURSOR_THEME="steam"
elif [[ -d /usr/share/icons/Breeze_Light ]]; then
  CURSOR_THEME="Breeze_Light"
elif [[ -d /usr/share/icons/Adwaita ]]; then
  CURSOR_THEME="Adwaita"
fi

cat <<KCMRC > "${KWIN_CFG_DIR}/kcminputrc"
[Mouse]
cursorTheme=${CURSOR_THEME}
cursorSize=24
KCMRC

export XCURSOR_THEME="$CURSOR_THEME"
export XCURSOR_SIZE=24
export XDG_SESSION_TYPE=wayland
# Prevent KWin Direct Scanout from bypassing the compositor on fullscreen
# Gamescope and handing raw buffers straight back to Intel i915 KMS planes,
# and disable Intel Gen9/9.5 CCS compression (ValveSoftware/gamescope#356).
export KWIN_DRM_NO_DIRECT_SCANOUT=1
if lsmod | grep -q '^i915'; then
  export INTEL_DEBUG=noccs,norbc
fi
export STEAMOS_ORIG_XDG_CONFIG_HOME="$ORIG_CFG"
export XDG_CONFIG_HOME="$KWIN_CFG_DIR"
exec /usr/bin/kwin_wayland --drm --no-lockscreen --exit-with-session /usr/local/libexec/steamos-nested-gamescope
EOF
    chmod 0755 /usr/local/libexec/steamos-nested-kwin
    chown root:root /usr/local/libexec/steamos-nested-kwin
    bypass_exec="/usr/local/libexec/steamos-nested-kwin"
  else
    rm -f /usr/local/libexec/steamos-nested-kwin
    if ! command -v cage >/dev/null 2>&1; then
      if [[ "$DISTRO" == "fedora" ]]; then
        dnf install -y cage || true
      else
        zypper --non-interactive install --auto-agree-with-licenses cage || true
      fi
    fi
    if ! command -v cage >/dev/null 2>&1; then
      echo "WARNING: 'cage' could not be installed; falling back to standalone gamescope-session-steam." >&2
      return 1
    fi
    bypass_exec="/usr/bin/env WLR_DRM_NO_MODIFIERS=1 INTEL_DEBUG=noccs,norbc /usr/bin/cage -s -- /usr/local/libexec/steamos-nested-gamescope"
  fi

  cat <<EOF > /usr/local/libexec/steamos-nested-gamescope
#!/usr/bin/env bash
set -euo pipefail

# Minimal nested Wayland wrapper for Gamescope (--backend sdl over Wayland, with
# automatic fallback to --backend wayland). Lets KWin/Cage handle Intel i915 KMS +
# dGPU PRIME cleanly while SDL2 provides full mouse/keyboard/pointer-lock/focus
# handling in Steam GamepadUI and games (avoiding CWaylandBackend input bugs).

# Restore user's real XDG_CONFIG_HOME if launched via steamos-nested-kwin
if [[ -n "\${STEAMOS_ORIG_XDG_CONFIG_HOME:-}" ]]; then
  export XDG_CONFIG_HOME="\$STEAMOS_ORIG_XDG_CONFIG_HOME"
  unset STEAMOS_ORIG_XDG_CONFIG_HOME
fi

SCREEN_WIDTH="\${SCREEN_WIDTH:-}"
SCREEN_HEIGHT="\${SCREEN_HEIGHT:-}"
REFRESH_RATE="\${REFRESH_RATE:-}"

# Detect active resolution & refresh rate from kscreen-doctor (KDE) if available,
# then fall back to sysfs DRM modes so 60/120/144/165Hz panels match accurately.
if [[ -z "\$SCREEN_WIDTH" || -z "\$SCREEN_HEIGHT" || -z "\$REFRESH_RATE" ]]; then
  if command -v kscreen-doctor >/dev/null 2>&1; then
    ks_mode="\$(kscreen-doctor -o 2>/dev/null | grep -oE '[0-9]+x[0-9]+@[0-9]+(\.[0-9]+)?\*' | head -n1 || true)"
    if [[ "\$ks_mode" =~ ^([0-9]+)x([0-9]+)@([0-9]+) ]]; then
      : "\${SCREEN_WIDTH:=\${BASH_REMATCH[1]}}"
      : "\${SCREEN_HEIGHT:=\${BASH_REMATCH[2]}}"
      : "\${REFRESH_RATE:=\${BASH_REMATCH[3]}}"
    fi
  fi
fi

if [[ -z "\$SCREEN_WIDTH" || -z "\$SCREEN_HEIGHT" ]]; then
  for mfile in /sys/class/drm/card*-eDP*/modes /sys/class/drm/card*-*/modes; do
    if [[ -f "\$mfile" ]]; then
      mode="\$(head -n1 "\$mfile" 2>/dev/null || true)"
      if [[ "\$mode" =~ ^([0-9]+)x([0-9]+) ]]; then
        SCREEN_WIDTH="\${BASH_REMATCH[1]}"
        SCREEN_HEIGHT="\${BASH_REMATCH[2]}"
        break
      fi
    fi
  done
fi
: "\${SCREEN_WIDTH:=1920}"
: "\${SCREEN_HEIGHT:=1080}"
: "\${REFRESH_RATE:=60}"

ulimit -n 524288 2>/dev/null || true
# Suppress harmless gamescope-sdl NVIDIA teardown coredumps on exit so Desktop
# Mode never shows stale crash-reporter popups when switching back.
ulimit -c 0 2>/dev/null || true

export STEAMOS_STEAM_REBOOT_SENTINEL="/tmp/steamos-reboot-sentinel"
export STEAMOS_STEAM_SHUTDOWN_SENTINEL="/tmp/steamos-shutdown-sentinel"
export VKD3D_SWAPCHAIN_LATENCY_FRAMES=3
export GAMESCOPE_NV12_COLORSPACE=k_EStreamColorspace_BT601
export STEAM_MULTIPLE_XWAYLANDS=1
export STEAM_ALLOW_DRIVE_UNMOUNT=1
export STEAM_ENABLE_VOLUME_HANDLER=1
export STEAM_DISABLE_AUDIO_DEVICE_SWITCHING=1
export SRT_URLOPEN_PREFER_STEAM=1
export QT_IM_MODULE=steam
export GTK_IM_MODULE=Steam
export SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS=0

# Do NOT export ENABLE_GAMESCOPE_WSI=1 before launching gamescope itself, or
# VK_LAYER_FROG_gamescope_wsi will hook gamescope's own outer nested swapchain
# (especially with --prefer-vk-device on NVIDIA). It is exported below for Steam
# and games only, AFTER gamescope completes its ready-socket handshake.
export GAMESCOPE_ZENITY_DISABLE=1
if lsmod | grep -q '^i915'; then
  # Disable Intel Gen9/9.5 CCS/RBC color compression (ValveSoftware/gamescope#356)
  # and enforce strict GLX/XWayland buffer sync so steamwebhelper does not hand
  # half-drawn or out-of-order frames to Gamescope.
  export INTEL_DEBUG=noccs,norbc
  export mesa_glthread=false
  export vk_xwayland_wait_ready=true
fi
if lsmod | grep -q '^nvidia'; then
  # NVIDIA Gamescope WSI workaround (ValveSoftware/gamescope#1671) + disable
  # conflicting VK_LAYER_NV_optimus while keeping VK_LAYER_FROG_gamescope_wsi active.
  export GAMESCOPE_WSI_HIDE_PRESENT_WAIT_EXT=1
  export VK_LOADER_LAYERS_DISABLE="VK_LAYER_NV_optimus"
fi

PREFER_VK_ARGS=()
if [[ -n "${prefer_vk_device}" ]]; then
  PREFER_VK_ARGS=(--prefer-vk-device "${prefer_vk_device}")
fi

# Enable Steam Quick Access Menu Performance Overlay (Levels 1-4) via gamescope --mangoapp
# (gamescope spawns gamescopereaper --respawn -- mangoapp itself; do NOT spawn a 2nd loop)
MANGO_ARGS=()
MANGOHUD_CFG_TMP=""
if command -v mangoapp >/dev/null 2>&1; then
  MANGOHUD_CFG_TMP="\$(mktemp /tmp/mangohud.XXXXXXXX)"
  echo "no_display" > "\$MANGOHUD_CFG_TMP"
  export MANGOHUD_CONFIGFILE="\$MANGOHUD_CFG_TMP"
  export STEAM_USE_MANGOAPP=1
  export STEAM_MANGOAPP_PRESETS_SUPPORTED=1
  export STEAM_DISABLE_MANGOAPP_ATOM_WORKAROUND=1
  export STEAM_MANGOAPP_HORIZONTAL_SUPPORTED=1
  MANGO_ARGS=(--mangoapp)
fi

CURSOR_ARGS=()
CURSOR_FILE="\${HOME}/.local/share/Steam/tenfoot/resource/images/cursors/arrow.png"
if [[ -f "\$CURSOR_FILE" ]]; then
  CURSOR_ARGS=(--cursor "\$CURSOR_FILE")
fi

# Ready-socket handshake (matches gamescope-session-plus) so Steam & games get exact
# XWayland #0/#1 displays + GAMESCOPE_WAYLAND_DISPLAY for true SteamOS Gaming Mode.
tmpdir="\$(mktemp -p "\${XDG_RUNTIME_DIR:-/tmp}" -d -t steamos-nested-gs.XXXXXX)"
socket="\${tmpdir}/startup.socket"
gs_sdl_log="\${XDG_RUNTIME_DIR:-/tmp}/steamos-nested-gamescope-sdl.log"
gs_wl_log="\${XDG_RUNTIME_DIR:-/tmp}/steamos-nested-gamescope-wayland.log"
mkfifo -- "\$socket"
gamescope_pid=""

# Wait briefly for host Wayland socket (kwin_wayland / cage) to finish initializing
if [[ -n "\${WAYLAND_DISPLAY:-}" && -n "\${XDG_RUNTIME_DIR:-}" ]]; then
  for _ in \$(seq 1 20); do
    [[ -S "\${XDG_RUNTIME_DIR}/\${WAYLAND_DISPLAY}" ]] && break
    sleep 0.1
  done
fi

cleanup() {
  # Steam has already exited cleanly before cleanup runs. Terminate gamescope
  # directly with SIGKILL so it never hits gamescope-sdl's NVIDIA teardown
  # SIGSEGV or a Wayland-disconnect SIGABRT (which trigger DrKonqi crash popups).
  if [[ -n "\$gamescope_pid" ]] && kill -0 "\$gamescope_pid" 2>/dev/null; then
    kill -9 "\$gamescope_pid" 2>/dev/null || true
    wait "\$gamescope_pid" 2>/dev/null || true
  fi
  [[ -n "\$MANGOHUD_CFG_TMP" ]] && rm -f "\$MANGOHUD_CFG_TMP"
  rm -rf "\$tmpdir"
}
trap cleanup EXIT

start_gamescope() {
  local backend="\$1"
  local logfile="\$2"
  # Keep default ordered presentation (avoid mailbox dropping/reordering frames
  # under heavy iGPU load) and ensure Gamescope WSI does not hook gamescope itself.
  local extra_env=(ENABLE_GAMESCOPE_WSI=0)
  if [[ "\$backend" == "sdl" ]]; then
    extra_env+=(SDL_VIDEODRIVER=wayland)
  fi
  env "\${extra_env[@]}" gamescope \\
    --backend "\$backend" \\
    "\${PREFER_VK_ARGS[@]}" \\
    --rt \\
    -f \\
    -g \\
    --force-grab-cursor \\
    -W "\$SCREEN_WIDTH" -H "\$SCREEN_HEIGHT" \\
    -w "\$SCREEN_WIDTH" -h "\$SCREEN_HEIGHT" \\
    -r "\$REFRESH_RATE" \\
    "\${CURSOR_ARGS[@]}" \\
    "\${MANGO_ARGS[@]}" \\
    --xwayland-count 2 \\
    --hide-cursor-delay 2000 \\
    --fade-out-duration 200 \\
    --steam \\
    -R "\$socket" >"\$logfile" 2>&1 &
  gamescope_pid="\$!"
}

# Prefer --backend sdl (proper mouse clicks & keyboard focus in nested KWin/Cage),
# falling back to --backend wayland if SDL init fails (keeping separate logs).
response_x_display=""
response_wl_display=""
start_gamescope sdl "\$gs_sdl_log"
if ! read -r -t 6 response_x_display response_wl_display <> "\$socket" || [[ -z "\$response_x_display" ]]; then
  kill -9 "\$gamescope_pid" 2>/dev/null || true
  wait "\$gamescope_pid" 2>/dev/null || true
  gamescope_pid=""
  start_gamescope wayland "\$gs_wl_log"
  read -r -t 15 response_x_display response_wl_display <> "\$socket"
fi

# Keep GAMESCOPE_WAYLAND_DISPLAY + ENABLE_GAMESCOPE_WSI=1 set for Steam & games
# so Steam runs in true SteamOS Gaming Mode (not Desktop Big Picture Mode),
# while unsetting KWin's outer WAYLAND_DISPLAY.
export DISPLAY="\$response_x_display"
export GAMESCOPE_WAYLAND_DISPLAY="\$response_wl_display"
export ENABLE_GAMESCOPE_WSI=1
unset WAYLAND_DISPLAY SDL_VIDEODRIVER

if command -v /usr/bin/ibus-daemon >/dev/null 2>&1; then
  /usr/bin/ibus-daemon -d -r --panel=disable --emoji-extension=disable || true
fi

${env_vars:+env ${env_vars} }steam -gamepadui -steamos3 -steampal -steamdeck || true

cleanup
trap - EXIT

if [[ -e "\$STEAMOS_STEAM_REBOOT_SENTINEL" ]]; then
  rm -f "\$STEAMOS_STEAM_REBOOT_SENTINEL"
  systemctl reboot
fi
if [[ -e "\$STEAMOS_STEAM_SHUTDOWN_SENTINEL" ]]; then
  rm -f "\$STEAMOS_STEAM_SHUTDOWN_SENTINEL"
  systemctl poweroff
fi
EOF
  chmod 0755 /usr/local/libexec/steamos-nested-gamescope
  chown root:root /usr/local/libexec/steamos-nested-gamescope

  GAMING_SESSION_FILE="steamos-nested-gamescope.desktop"
  GAMING_SESSION_NAME="steamos-nested-gamescope"

  cat <<EOF > "/usr/share/wayland-sessions/${GAMING_SESSION_FILE}"
[Desktop Entry]
Encoding=UTF-8
Name=Steam Big Picture (Nested Wayland)
Comment=Steam Big Picture via minimal Wayland host (Intel i915 DRM bypass)
Exec=${bypass_exec}
Type=Application
DesktopNames=gamescope
EOF
  chmod 0644 "/usr/share/wayland-sessions/${GAMING_SESSION_FILE}"
  chown root:root "/usr/share/wayland-sessions/${GAMING_SESSION_FILE}"
  USE_WAYLAND_BYPASS=1
  return 0
}

# Helper: Configure GDM autologin in /etc/gdm/custom.conf cleanly
enable_gdm_autologin() {
  local conf="/etc/gdm/custom.conf"
  backup_path "$conf"
  mkdir -p /etc/gdm
  if [[ ! -f "$conf" ]]; then
    cat <<EOF > "$conf"
[daemon]
AutomaticLoginEnable=True
AutomaticLogin=${TARGET_USER}
EOF
  else
    awk -v user="$TARGET_USER" '
      BEGIN { in_daemon=0; saw_daemon=0; set_en=0; set_u=0 }
      /^\[daemon\]/ {
        print; in_daemon=1; saw_daemon=1; next
      }
      /^\[/ {
        if (in_daemon) {
          if (!set_en) { print "AutomaticLoginEnable=True"; set_en=1 }
          if (!set_u)  { print "AutomaticLogin=" user; set_u=1 }
        }
        in_daemon=0; print; next
      }
      in_daemon && /^[#[:space:]]*AutomaticLoginEnable[[:space:]]*=/ {
        print "AutomaticLoginEnable=True"; set_en=1; next
      }
      in_daemon && /^[#[:space:]]*AutomaticLogin[[:space:]]*=/ {
        print "AutomaticLogin=" user; set_u=1; next
      }
      { print }
      END {
        if (!saw_daemon) {
          print ""
          print "[daemon]"
          print "AutomaticLoginEnable=True"
          print "AutomaticLogin=" user
        } else if (in_daemon) {
          if (!set_en) print "AutomaticLoginEnable=True"
          if (!set_u)  print "AutomaticLogin=" user
        }
      }
    ' "$conf" > "${conf}.tmp"
    mv "${conf}.tmp" "$conf"
  fi
  chmod 0644 "$conf"
  chown root:root "$conf"
  safe_restorecon -Fv "$conf"
}

# Helper: Detect native RPM Steam vs Flatpak Steam (system & user scopes)
INSTALL_RPM_STEAM=0

check_steam_installation() {
  INSTALL_RPM_STEAM=0
  local has_rpm=0 has_fp_sys=0 has_fp_user=0

  if rpm -q steam >/dev/null 2>&1; then
    has_rpm=1
  fi

  if command -v flatpak >/dev/null 2>&1; then
    if flatpak list --system --app --columns=application 2>/dev/null | grep -qx 'com.valvesoftware.Steam'; then
      has_fp_sys=1
    fi
    if sudo -u "$TARGET_USER" flatpak list --user --app --columns=application 2>/dev/null | grep -qx 'com.valvesoftware.Steam'; then
      has_fp_user=1
    fi
  fi

  if [[ "$has_fp_sys" == "1" || "$has_fp_user" == "1" ]]; then
    echo "=============================================================================="
    echo " WARNING: Flatpak Steam (com.valvesoftware.Steam) detected!"
    echo "------------------------------------------------------------------------------"
    echo " SteamOS Gaming Mode (gamescope-session-plus) launches native RPM Steam"
    echo " (/usr/bin/steam). Keeping Flatpak Steam causes two separate Steam logins and"
    echo " libraries (~/.var/app/com.valvesoftware.Steam vs ~/.local/share/Steam)."
    echo "=============================================================================="

    if [[ "$has_rpm" == "0" ]]; then
      read -rp "Install native RPM Steam for Gaming Mode? [Y/n]: " DO_INSTALL_RPM
      DO_INSTALL_RPM="${DO_INSTALL_RPM:-y}"
      if [[ "${DO_INSTALL_RPM,,}" != "y" ]]; then
        echo "ERROR: Native RPM Steam is required for Gaming Mode. Aborting." >&2
        return 1
      fi
      INSTALL_RPM_STEAM=1
    else
      echo ">>> Native RPM Steam is also installed."
    fi

    read -rp "Uninstall Flatpak Steam so Desktop & Gaming Mode share one Steam app? (keeps game data) [Y/n]: " DO_RM_FP
    DO_RM_FP="${DO_RM_FP:-y}"
    if [[ "${DO_RM_FP,,}" == "y" ]]; then
      [[ "$has_fp_sys" == "1" ]] && flatpak uninstall -y --system com.valvesoftware.Steam || true
      [[ "$has_fp_user" == "1" ]] && sudo -u "$TARGET_USER" flatpak uninstall -y --user com.valvesoftware.Steam || true
      echo ">>> Removed Flatpak Steam app (user data in ~/.var/app/com.valvesoftware.Steam was NOT deleted)."
    fi

    if [[ -d "${USER_HOME}/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps" ]]; then
      echo ">>> Tip: Existing Flatpak Steam library found at:"
      echo "    ${USER_HOME}/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps"
      echo "    You can move it to ${USER_HOME}/.local/share/Steam/steamapps (or add it in Steam -> Storage)"
      echo "    so you don't have to re-download your games."
    fi
  elif [[ "$has_rpm" == "0" ]]; then
    echo ">>> Steam is not installed yet."
    read -rp "Install native RPM Steam now? [Y/n]: " DO_INSTALL_RPM
    DO_INSTALL_RPM="${DO_INSTALL_RPM:-y}"
    if [[ "${DO_INSTALL_RPM,,}" != "y" ]]; then
      echo "ERROR: Native RPM Steam is required for Gaming Mode. Aborting." >&2
      return 1
    fi
    INSTALL_RPM_STEAM=1
  else
    echo ">>> Native RPM Steam is already installed ($(rpm -q steam))."
  fi
}

# Helper: Offer optional switch from i915 -> xe kernel driver ONLY for
# supported Intel GPUs (12th Gen / Xe-LP / Xe-LPG / Alchemist) verified against
# the running kernel's `modinfo -F alias xe` PCI ID list.
# Never prompts on unsupported Gen9/9.5/Gen11 (e.g. UHD 630) or GPUs already on xe.
offer_intel_xe_switch() {
  [[ ${#INTEL_CARDS[@]} -gt 0 ]] || return 0
  command -v modinfo >/dev/null 2>&1 || return 0

  local xe_aliases
  xe_aliases="$(modinfo -F alias xe 2>/dev/null || true)"
  [[ -n "$xe_aliases" ]] || return 0

  local entry card devid slot vram boot_vga drv
  for entry in "${INTEL_CARDS[@]}"; do
    IFS='|' read -r card devid slot vram boot_vga <<< "$entry"
    drv="$(basename "$(readlink -f "/sys/class/drm/${card}/device/driver" 2>/dev/null || true)" 2>/dev/null || true)"

    if [[ "$drv" == "xe" ]]; then
      echo ">>> Intel GPU 8086:${devid} (${card}) is already using the 'xe' kernel driver."
      continue
    fi
    [[ "$drv" == "i915" ]] || continue

    if ! grep -qi "v00008086d0000${devid}" <<< "$xe_aliases"; then
      continue
    fi

    if grep -qi "xe.force_probe=${devid}" /proc/cmdline; then
      echo ">>> Kernel args already include xe.force_probe=${devid} (reboot to activate)."
      continue
    fi

    echo ""
    echo "=============================================================================="
    echo " OPTIONAL: Supported Intel Xe-LP / Xe-LPG / Alchemist GPU Detected (8086:${devid})"
    echo "------------------------------------------------------------------------------"
    echo " Currently using the legacy 'i915' kernel driver. Your kernel's 'xe' module"
    echo " supports 8086:${devid} via opt-in force_probe (modern VM_BIND / DRM driver,"
    echo " often smoother for Vulkan/ANV & Gamescope)."
    echo " Note: Opt-in/experimental on Gen12 — verify sleep/resume after rebooting."
    echo "=============================================================================="
    read -rp "Switch Intel GPU 8086:${devid} from i915 to the 'xe' kernel driver? [y/N]: " SWITCH_XE
    if [[ "${SWITCH_XE,,}" == "y" ]]; then
      local args="i915.force_probe=!${devid} xe.force_probe=${devid}"
      backup_path /etc/default/grub
      backup_path /etc/kernel/cmdline
      backup_path /boot/grub2/grub.cfg
      backup_path /boot/loader/entries
      if [[ "$DISTRO" == "fedora" ]] && command -v grubby >/dev/null 2>&1; then
        grubby --update-kernel=ALL --args="$args"
        echo ">>> Enabled 'xe' driver via grubby (${args}). Reboot required to take effect."
        echo "    Revert anytime: sudo grubby --update-kernel=ALL --remove-args=\"${args}\""
      elif [[ -f /etc/default/grub ]]; then
        if ! grep -q "xe.force_probe=${devid}" /etc/default/grub; then
          sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=\"\(.*\)\"|GRUB_CMDLINE_LINUX_DEFAULT=\"\1 ${args}\"|" /etc/default/grub
        fi
        if command -v grub2-mkconfig >/dev/null 2>&1 && [[ -d /boot/grub2 ]]; then
          grub2-mkconfig -o /boot/grub2/grub.cfg
        elif command -v sdbootutil >/dev/null 2>&1; then
          sdbootutil update-all-entries || true
        fi
        echo ">>> Enabled 'xe' driver in /etc/default/grub (${args}). Reboot required to take effect."
      else
        echo "WARNING: Could not auto-update bootloader. Manually add kernel args: ${args}" >&2
      fi
    fi
  done
}

# ==============================================================================
# Step Functions [1/8] .. [8/8]
# ==============================================================================

step_1_packages() {
  echo -e "\n[1/8] Checking Steam installation & installing Gamescope + Vulkan/Audio stack..."
  check_steam_installation

  local steam_pkg=()
  if [[ "$INSTALL_RPM_STEAM" == "1" ]]; then
    steam_pkg=(steam)
  fi

  if [[ "$DISTRO" == "fedora" ]]; then
    dnf install -y \
      "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${FEDORA_VER}.noarch.rpm" \
      "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${FEDORA_VER}.noarch.rpm" || true

    dnf install -y \
      "${steam_pkg[@]}" gamescope mangohud steam-devices bluez \
      pipewire wireplumber git mesa-vulkan-drivers vulkan-tools pciutils
  else
    if ! zypper --non-interactive refresh; then
      echo "WARNING: One or more zypper repositories failed to refresh (e.g. a flaky/duplicate mirror); continuing with healthy repositories..." >&2
    fi
    if [[ "$DISTRO_ID" == "opensuse-leap" || "$DISTRO_PRETTY" == *Leap* ]]; then
      # On openSUSE Leap, gamescope/mangohud often live in the OBS games:tools repo
      if ! zypper --non-interactive se -x gamescope >/dev/null 2>&1 && [[ -n "$DISTRO_VER" ]]; then
        echo ">>> 'gamescope' not found in default openSUSE Leap ${DISTRO_VER} repos."
        read -rp "Add official OBS games:tools repo for Leap ${DISTRO_VER} (needed for gamescope/mangohud)? [Y/n]: " ADD_GAMES_TOOLS
        ADD_GAMES_TOOLS="${ADD_GAMES_TOOLS:-y}"
        if [[ "${ADD_GAMES_TOOLS,,}" == "y" ]]; then
          zypper --non-interactive ar -cfp 95 "https://download.opensuse.org/repositories/games:/tools/${DISTRO_VER}/" games-tools || true
          zypper --non-interactive --gpg-auto-import-keys refresh games-tools || zypper --non-interactive --gpg-auto-import-keys refresh || true
        fi
      fi
      # Install core packages first, then optional/32-bit extras gracefully if available on Leap
      zypper --non-interactive install --auto-agree-with-licenses \
        "${steam_pkg[@]}" gamescope bluez pipewire wireplumber git vulkan-tools pciutils
      local opt_pkg avail_opt=()
      for opt_pkg in mangohud mangohud-32bit steam-devices Mesa-vulkan-device-select Mesa-vulkan-device-select-32bit; do
        if zypper --non-interactive se -x "$opt_pkg" >/dev/null 2>&1; then
          avail_opt+=("$opt_pkg")
        fi
      done
      if [[ ${#avail_opt[@]} -gt 0 ]]; then
        zypper --non-interactive install --auto-agree-with-licenses "${avail_opt[@]}" || true
      fi
    else
      zypper --non-interactive install --auto-agree-with-licenses \
        "${steam_pkg[@]}" gamescope mangohud mangohud-32bit steam-devices bluez \
        pipewire wireplumber git Mesa-vulkan-device-select Mesa-vulkan-device-select-32bit \
        vulkan-tools pciutils
    fi
    if getent group games >/dev/null 2>&1; then
      usermod -aG games "$TARGET_USER" || true
    fi
  fi

  systemctl enable --now bluetooth.service || true

  # Recommend & optionally install ProtonPlus (Flatpak) for custom Proton builds (GE-Proton, etc.)
  if command -v flatpak >/dev/null 2>&1; then
    if flatpak list --system --app --columns=application 2>/dev/null | grep -qx 'com.vysp3r.ProtonPlus' \
       || sudo -u "$TARGET_USER" flatpak list --user --app --columns=application 2>/dev/null | grep -qx 'com.vysp3r.ProtonPlus'; then
      echo ">>> ProtonPlus (com.vysp3r.ProtonPlus) is already installed."
    else
      echo ""
      echo ">>> Recommendation: ProtonPlus (Flatpak) lets you easily install custom Proton"
      echo "    builds (GE-Proton, Proton-EM, etc.) for games that need extra compatibility."
      read -rp "Install ProtonPlus (com.vysp3r.ProtonPlus) from Flathub now? [Y/n]: " INSTALL_PROTONPLUS
      INSTALL_PROTONPLUS="${INSTALL_PROTONPLUS:-y}"
      if [[ "${INSTALL_PROTONPLUS,,}" == "y" ]]; then
        flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true
        flatpak install -y flathub com.vysp3r.ProtonPlus || echo "WARNING: Could not install ProtonPlus; you can install it later via Discover/GNOME Software."
      fi
    fi

    # Recommend & optionally install a MangoHud GUI customizer (GOverlay or MangoJuice)
    local has_mh_gui=0
    if command -v goverlay >/dev/null 2>&1 \
       || flatpak list --system --app --columns=application 2>/dev/null | grep -qxE 'io\.github\.benjamimgois\.goverlay|io\.github\.radiolamp\.mangojuice' \
       || sudo -u "$TARGET_USER" flatpak list --user --app --columns=application 2>/dev/null | grep -qxE 'io\.github\.benjamimgois\.goverlay|io\.github\.radiolamp\.mangojuice'; then
      has_mh_gui=1
      echo ">>> MangoHud GUI customizer (GOverlay/MangoJuice) is already installed."
    fi

    if [[ "$has_mh_gui" == "0" ]]; then
      echo ""
      echo ">>> Optional utility: Install a GUI to customize MangoHud (Desktop Mode & 'mangohud %command%'):"
      if [[ "$DE_TYPE" == "gnome" ]]; then
        echo "  [1] GOverlay   (Flatpak — Qt, feature-rich; also manages vkBasalt & OptiScaler)"
        echo "  [2] MangoJuice (Flatpak — GTK4/Libadwaita, lightweight; great fit for GNOME)"
      else
        echo "  [1] GOverlay   (Flatpak — Qt, feature-rich; great fit for KDE, also manages vkBasalt/OptiScaler)"
        echo "  [2] MangoJuice (Flatpak — GTK4/Libadwaita, lightweight & clean)"
      fi
      echo "  [N] Skip"
      read -rp "Install a MangoHud GUI customizer from Flathub? [1/2/N] (default N): " MH_GUI_CHOICE
      case "${MH_GUI_CHOICE,,}" in
        1)
          flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true
          flatpak install -y flathub io.github.benjamimgois.goverlay || echo "WARNING: Could not install GOverlay; you can install it later via Discover/GNOME Software."
          ;;
        2)
          flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true
          flatpak install -y flathub io.github.radiolamp.mangojuice || echo "WARNING: Could not install MangoJuice; you can install it later via Discover/GNOME Software."
          ;;
        *)
          echo ">>> Skipping MangoHud GUI customizer."
          ;;
      esac
    fi
  else
    echo ">>> Tip: Install Flatpak + ProtonPlus (com.vysp3r.ProtonPlus) and GOverlay/MangoJuice from Flathub for custom Proton builds & MangoHud layouts."
  fi
}

step_2_session() {
  echo -e "\n[2/8] Selecting & deploying Gaming Mode session (Bazzite vs ChimeraOS)..."
  SESSION_SOURCE="chimeraos"

  if [[ "$DISTRO" == "fedora" ]]; then
    local default_deploy="1"
    if [[ "$FEDORA_VER" =~ ^[0-9]+$ ]] && (( FEDORA_VER == 40 )); then
      default_deploy="2"
      echo "Fedora 40 detected (minimum supported): ChimeraOS upstream git is recommended as the safer default (fc40 COPR builds may be archived/stale)."
      echo "  [1] Bazzite COPR RPMs (auto-falls back to ChimeraOS if fc${FEDORA_VER} build unavailable)"
      echo "  [2] ChimeraOS upstream git (Recommended on Fedora 40 — safe file-only deployment)"
    elif [[ "$DE_TYPE" == "gnome" ]]; then
      echo "GNOME detected on Fedora: Bazzite COPR RPMs are prioritized (cleaner GNOME/GDM & SELinux integration)."
      echo "  [1] Bazzite COPR RPMs (Recommended for GNOME; auto-falls back to ChimeraOS if fc${FEDORA_VER} build unavailable)"
      echo "  [2] ChimeraOS upstream git (safe file-only deployment)"
    else
      echo "Choose Gaming Mode session deployment for Fedora ${FEDORA_VER}:"
      echo "  [1] Bazzite COPR RPMs (clean DNF updates & SELinux tracking; auto-falls back to ChimeraOS if fc${FEDORA_VER} build unavailable)"
      echo "  [2] ChimeraOS upstream git (safe file-only deployment; works on bleeding-edge Fedora / Rawhide)"
    fi
    read -rp "Choose session deployment [1/2] (default ${default_deploy}): " DEPLOY_CHOICE
    DEPLOY_CHOICE="${DEPLOY_CHOICE:-$default_deploy}"

    if [[ "$DEPLOY_CHOICE" == "1" ]]; then
      echo ">>> Enabling bazzite-org/bazzite COPR and installing gamescope-session packages..."
      if dnf copr enable -y bazzite-org/bazzite && dnf install -y gamescope-session-plus gamescope-session-steam; then
        SESSION_SOURCE="bazzite"
        echo ">>> Successfully installed Bazzite RPMs (gamescope-session-plus + gamescope-session-steam)."
        if [[ -L /usr/share/wayland-sessions/gamescope-session.desktop && -f /usr/share/wayland-sessions/gamescope-session-steam.desktop ]]; then
          rm -fv /usr/share/wayland-sessions/gamescope-session.desktop
        fi
      else
        echo ">>> WARNING: Bazzite COPR does not have installable builds for Fedora ${FEDORA_VER} right now."
        echo ">>> Disabling bazzite-org/bazzite COPR and falling back cleanly to ChimeraOS upstream git..."
        dnf copr disable -y bazzite-org/bazzite 2>/dev/null || true
        SESSION_SOURCE="chimeraos"
        deploy_chimeraos_session
      fi
    else
      SESSION_SOURCE="chimeraos"
      deploy_chimeraos_session
    fi
  else
    echo "${DISTRO_PRETTY} detected (Bazzite COPR RPMs are Fedora-only)."
    if [[ -f /usr/share/wayland-sessions/gamescope-session-steam.desktop ]]; then
      echo "  [1] Deploy/update ChimeraOS gamescope-session upstream git (Recommended on openSUSE)"
      echo "  [2] Keep existing gamescope-session-steam.desktop (e.g. already installed from OBS)"
      read -rp "Choose session deployment [1/2] (default 1): " SUSE_CHOICE
      SUSE_CHOICE="${SUSE_CHOICE:-1}"
      if [[ "$SUSE_CHOICE" == "1" ]]; then
        SESSION_SOURCE="chimeraos"
        deploy_chimeraos_session
      else
        SESSION_SOURCE="existing"
      fi
    else
      echo ">>> Deploying ChimeraOS gamescope-session + gamescope-session-steam safely..."
      SESSION_SOURCE="chimeraos"
      deploy_chimeraos_session
    fi
  fi

  # Ensure gamescope-session-plus:
  # 1. Includes /usr/sbin and /sbin in PATH so Steam's Shut Down / Restart sentinels
  #    can invoke 'poweroff' and 'reboot' on openSUSE (where they live in /usr/sbin).
  # 2. Always tears down graphical-session.target on exit — otherwise D-Bus-activated
  #    portals (xdg-desktop-portal.service has Requisite=graphical-session.target) keep
  #    graphical-session.target active, causing GNOME 49+/51+ gnome-session-init-worker
  #    to abort with "A graphical session is already running!" (GDM login loop).
  mkdir -p /etc/systemd/user/gamescope-session-plus@.service.d
  cat <<'EOF' > /etc/systemd/user/gamescope-session-plus@.service.d/10-stop-graphical-session.conf
[Service]
Environment="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStopPost=-/usr/bin/systemctl --user stop --no-block graphical-session.target graphical-session-pre.target
EOF
  chmod 0644 /etc/systemd/user/gamescope-session-plus@.service.d/10-stop-graphical-session.conf
  if [[ -S "/run/user/${TARGET_UID}/bus" ]]; then
    if [[ -x /usr/sbin/runuser ]]; then
      /usr/sbin/runuser -u "$TARGET_USER" -- env "XDG_RUNTIME_DIR=/run/user/${TARGET_UID}" "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${TARGET_UID}/bus" \
        systemctl --user daemon-reload 2>/dev/null || true
    else
      systemctl --user --machine="${TARGET_USER}@.host" daemon-reload 2>/dev/null || true
    fi
  fi

  local env_dir="${USER_HOME}/.config/environment.d"
  mkdir -p "$env_dir"
  if [[ ! -f "${env_dir}/gamescope-session-plus.conf" ]]; then
    cat <<'EOF' > "${env_dir}/gamescope-session-plus.conf"
# Optional global display overrides for gamescope-session-plus (do NOT put dGPU PRIME
# offload variables here — put GPU offload overrides in ~/.config/gamescope-session-plus/sessions.d/steam
# so your desktop session stays power-efficient on battery):
# OUTPUT_CONNECTOR=eDP-1
# CUSTOM_REFRESH_RATES=60
# ENABLE_GAMESCOPE_HDR=0
EOF
    chown -R "${TARGET_USER}:${TARGET_USER}" "$env_dir"
  fi
}

install_nvidia_drm_gamescope_lua() {
  mkdir -p /etc/gamescope/scripts /usr/local/libexec
  cat <<'EOF' > /etc/gamescope/scripts/50-nvidia-drm-fix.lua
if os.getenv("GAMESCOPE_NVIDIA_DRM_FIX") == "1" then
    if gamescope.convars.drm_single_plane_optimizations ~= nil then
        info("NVIDIA DRM fix: drm_single_plane_optimizations -> false")
        gamescope.convars.drm_single_plane_optimizations.value = false
    end
    if gamescope.convars.drm_cursor_plane ~= nil then
        info("NVIDIA DRM fix: drm_cursor_plane -> false")
        gamescope.convars.drm_cursor_plane.value = false
    end
    if gamescope.convars.cursor_composite ~= nil then
        info("NVIDIA DRM fix: cursor_composite -> 2")
        gamescope.convars.cursor_composite.value = 2
    end
    if gamescope.convars.drm_debug_disable_explicit_sync ~= nil then
        info("NVIDIA DRM fix: drm_debug_disable_explicit_sync -> true")
        gamescope.convars.drm_debug_disable_explicit_sync.value = true
    end
end
EOF
  chmod 0644 /etc/gamescope/scripts/50-nvidia-drm-fix.lua
  chown root:root /etc/gamescope/scripts/50-nvidia-drm-fix.lua

  # Keep an invisible 2x2 click-through GAMESCOPE_EXTERNAL_OVERLAY window active on DISPLAY
  # and wake the mouse cursor immediately before Steam's startup movie plays.
  # Works around ValveSoftware/gamescope#1252 (NVIDIA Pascal DRM black screen whenever
  # Gamescope drops to a single composited layer, e.g. before first mouse move, on
  # keyboard/controller cursor-hide, or in-game cursor-hide).
  cat <<'EOF' > /usr/local/libexec/steamos-nvidia-keepalive
#!/usr/bin/env python3
import ctypes
import ctypes.util
import os
import signal
import sys
import time

libx11_path = ctypes.util.find_library("X11") or "libX11.so.6"
libxext_path = ctypes.util.find_library("Xext") or "libXext.so.6"
libxtst_path = ctypes.util.find_library("Xtst") or "libXtst.so.6"

X11 = ctypes.CDLL(libx11_path)
try:
    Xext = ctypes.CDLL(libxext_path)
except OSError:
    Xext = None
try:
    Xtst = ctypes.CDLL(libxtst_path)
except OSError:
    Xtst = None

Display_p = ctypes.c_void_p
Window = ctypes.c_ulong
Drawable = ctypes.c_ulong
Colormap = ctypes.c_ulong
Atom = ctypes.c_ulong
Visual_p = ctypes.c_void_p
GC = ctypes.c_void_p


class XVisualInfo(ctypes.Structure):
    _fields_ = [
        ("visual", Visual_p),
        ("visualid", ctypes.c_ulong),
        ("screen", ctypes.c_int),
        ("depth", ctypes.c_int),
        ("c_class", ctypes.c_int),
        ("red_mask", ctypes.c_ulong),
        ("green_mask", ctypes.c_ulong),
        ("blue_mask", ctypes.c_ulong),
        ("colormap_size", ctypes.c_int),
        ("bits_per_rgb", ctypes.c_int),
    ]


class XSetWindowAttributes(ctypes.Structure):
    _fields_ = [
        ("background_pixmap", ctypes.c_ulong),
        ("background_pixel", ctypes.c_ulong),
        ("border_pixmap", ctypes.c_ulong),
        ("border_pixel", ctypes.c_ulong),
        ("bit_gravity", ctypes.c_int),
        ("win_gravity", ctypes.c_int),
        ("backing_store", ctypes.c_int),
        ("backing_planes", ctypes.c_ulong),
        ("backing_pixel", ctypes.c_ulong),
        ("save_under", ctypes.c_int),
        ("event_mask", ctypes.c_long),
        ("do_not_propagate_mask", ctypes.c_long),
        ("override_redirect", ctypes.c_int),
        ("colormap", Colormap),
        ("cursor", ctypes.c_ulong),
    ]


class XWMHints(ctypes.Structure):
    _fields_ = [
        ("flags", ctypes.c_long),
        ("input", ctypes.c_int),
        ("initial_state", ctypes.c_int),
        ("icon_pixmap", ctypes.c_ulong),
        ("icon_window", Window),
        ("icon_x", ctypes.c_int),
        ("icon_y", ctypes.c_int),
        ("icon_mask", ctypes.c_ulong),
        ("window_group", ctypes.c_ulong),
    ]


class XRectangle(ctypes.Structure):
    _fields_ = [
        ("x", ctypes.c_short),
        ("y", ctypes.c_short),
        ("width", ctypes.c_ushort),
        ("height", ctypes.c_ushort),
    ]


IOErrorHandler = ctypes.CFUNCTYPE(ctypes.c_int, Display_p)

X11.XOpenDisplay.argtypes = [ctypes.c_char_p]
X11.XOpenDisplay.restype = Display_p
X11.XSetIOErrorHandler.argtypes = [IOErrorHandler]
X11.XSetIOErrorHandler.restype = ctypes.c_void_p
X11.XDefaultScreen.argtypes = [Display_p]
X11.XDefaultScreen.restype = ctypes.c_int
X11.XRootWindow.argtypes = [Display_p, ctypes.c_int]
X11.XRootWindow.restype = Window
X11.XMatchVisualInfo.argtypes = [Display_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.POINTER(XVisualInfo)]
X11.XMatchVisualInfo.restype = ctypes.c_int
X11.XCreateColormap.argtypes = [Display_p, Window, Visual_p, ctypes.c_int]
X11.XCreateColormap.restype = Colormap
X11.XCreateWindow.argtypes = [
    Display_p, Window, ctypes.c_int, ctypes.c_int, ctypes.c_uint, ctypes.c_uint,
    ctypes.c_uint, ctypes.c_int, ctypes.c_uint, Visual_p, ctypes.c_ulong,
    ctypes.POINTER(XSetWindowAttributes),
]
X11.XCreateWindow.restype = Window
X11.XSetWMHints.argtypes = [Display_p, Window, ctypes.POINTER(XWMHints)]
X11.XSetWMHints.restype = ctypes.c_int
X11.XInternAtom.argtypes = [Display_p, ctypes.c_char_p, ctypes.c_int]
X11.XInternAtom.restype = Atom
X11.XChangeProperty.argtypes = [
    Display_p, Window, Atom, Atom, ctypes.c_int, ctypes.c_int,
    ctypes.c_void_p, ctypes.c_int,
]
X11.XChangeProperty.restype = ctypes.c_int
X11.XMapWindow.argtypes = [Display_p, Window]
X11.XMapWindow.restype = ctypes.c_int
X11.XCreateGC.argtypes = [Display_p, Drawable, ctypes.c_ulong, ctypes.c_void_p]
X11.XCreateGC.restype = GC
X11.XSetForeground.argtypes = [Display_p, GC, ctypes.c_ulong]
X11.XSetForeground.restype = ctypes.c_int
X11.XFillRectangle.argtypes = [Display_p, Drawable, GC, ctypes.c_int, ctypes.c_int, ctypes.c_uint, ctypes.c_uint]
X11.XFillRectangle.restype = ctypes.c_int
X11.XWarpPointer.argtypes = [
    Display_p, Window, Window, ctypes.c_int, ctypes.c_int,
    ctypes.c_uint, ctypes.c_uint, ctypes.c_int, ctypes.c_int,
]
X11.XWarpPointer.restype = ctypes.c_int
X11.XFlush.argtypes = [Display_p]
X11.XFlush.restype = ctypes.c_int
X11.XSync.argtypes = [Display_p, ctypes.c_int]
X11.XSync.restype = ctypes.c_int
X11.XNextEvent.argtypes = [Display_p, ctypes.c_void_p]
X11.XNextEvent.restype = ctypes.c_int

if Xext is not None:
    Xext.XShapeCombineRectangles.argtypes = [
        Display_p, Window, ctypes.c_int, ctypes.c_int, ctypes.c_int,
        ctypes.POINTER(XRectangle), ctypes.c_int, ctypes.c_int, ctypes.c_int,
    ]
    Xext.XShapeCombineRectangles.restype = None

if Xtst is not None:
    Xtst.XTestFakeRelativeMotionEvent.argtypes = [Display_p, ctypes.c_int, ctypes.c_int, ctypes.c_ulong]
    Xtst.XTestFakeRelativeMotionEvent.restype = ctypes.c_int


def _on_io_error(_dpy):
    os._exit(0)


def wake_pointer(dpy, root):
    X11.XWarpPointer(dpy, 0, root, 0, 0, 0, 0, 16, 16)
    X11.XWarpPointer(dpy, 0, root, 0, 0, 0, 0, 17, 16)
    if Xtst is not None:
        Xtst.XTestFakeRelativeMotionEvent(dpy, 1, 0, 0)
        Xtst.XTestFakeRelativeMotionEvent(dpy, -1, 0, 0)
    X11.XFlush(dpy)


def main():
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    signal.signal(signal.SIGINT, lambda *_: os._exit(0))

    handler = IOErrorHandler(_on_io_error)
    X11.XSetIOErrorHandler(handler)

    dpy = None
    for _ in range(50):
        dpy = X11.XOpenDisplay(None)
        if dpy:
            break
        time.sleep(0.1)
    if not dpy:
        return 1

    scr = X11.XDefaultScreen(dpy)
    root = X11.XRootWindow(dpy, scr)

    TrueColor = 4
    InputOutput = 1
    AllocNone = 0
    CWBackPixel = 1 << 1
    CWBorderPixel = 1 << 3
    CWOverrideRedirect = 1 << 9
    CWEventMask = 1 << 11
    CWColormap = 1 << 13
    ExposureMask = 1 << 15
    StructureNotifyMask = 1 << 17
    PropModeReplace = 0
    XA_CARDINAL = 6

    vinfo = XVisualInfo()
    has_argb = bool(X11.XMatchVisualInfo(dpy, scr, 32, TrueColor, ctypes.byref(vinfo)))

    attrs = XSetWindowAttributes()
    # Normal managed window (override_redirect=0) tagged with GAMESCOPE_EXTERNAL_OVERLAY=1
    # so Gamescope composites it on paint_external_overlay_plane across both Steam UI (:0)
    # and games (:1). WM_HINTS input=False + empty ShapeInput keep it 100% click-through.
    attrs.override_redirect = 0
    attrs.event_mask = ExposureMask | StructureNotifyMask
    mask = CWOverrideRedirect | CWEventMask | CWBackPixel | CWBorderPixel

    if has_argb:
        cmap = X11.XCreateColormap(dpy, root, vinfo.visual, AllocNone)
        attrs.colormap = cmap
        # 1/255 alpha pixel: invisible to the eye, non-zero so compositor keeps the layer active
        pixel = 0x01000000
        attrs.background_pixel = pixel
        attrs.border_pixel = 0
        mask |= CWColormap
        win = X11.XCreateWindow(
            dpy, root, 0, 0, 2, 2, 0, vinfo.depth, InputOutput,
            vinfo.visual, mask, ctypes.byref(attrs),
        )
    else:
        pixel = 0
        attrs.background_pixel = 0
        attrs.border_pixel = 0
        win = X11.XCreateWindow(
            dpy, root, 0, 0, 2, 2, 0, 0, InputOutput,
            None, mask, ctypes.byref(attrs),
        )

    wm_hints = XWMHints()
    wm_hints.flags = 1  # InputHint
    wm_hints.input = 0  # Never take keyboard focus
    X11.XSetWMHints(dpy, win, ctypes.byref(wm_hints))

    if Xext is not None:
        Xext.XShapeCombineRectangles(dpy, win, 2, 0, 0, None, 0, 0, 0)  # ShapeInput, ShapeSet

    # Set GAMESCOPE_EXTERNAL_OVERLAY=1 and full window opacity BEFORE XMapWindow
    atom_ext = X11.XInternAtom(dpy, b"GAMESCOPE_EXTERNAL_OVERLAY", 0)
    atom_opa = X11.XInternAtom(dpy, b"_NET_WM_WINDOW_OPACITY", 0)
    val_one = ctypes.c_ulong(1)
    val_opa = ctypes.c_ulong(0xFFFFFFFF)
    X11.XChangeProperty(dpy, win, atom_ext, XA_CARDINAL, 32, PropModeReplace, ctypes.byref(val_one), 1)
    X11.XChangeProperty(dpy, win, atom_opa, XA_CARDINAL, 32, PropModeReplace, ctypes.byref(val_opa), 1)

    X11.XMapWindow(dpy, win)
    gc = X11.XCreateGC(dpy, win, 0, None)
    X11.XSetForeground(dpy, gc, pixel)
    X11.XFillRectangle(dpy, win, gc, 0, 0, 2, 2)
    X11.XSync(dpy, 0)

    # Wake cursor immediately before Steam's startup movie begins
    wake_pointer(dpy, root)
    time.sleep(0.15)
    X11.XFillRectangle(dpy, win, gc, 0, 0, 2, 2)
    wake_pointer(dpy, root)

    ready_file = os.environ.get("STEAMOS_KEEPALIVE_READY_FILE")
    if ready_file:
        try:
            with open(ready_file, "w") as f:
                f.write("1\n")
        except OSError:
            pass

    ev = (ctypes.c_byte * 192)()
    while True:
        X11.XNextEvent(dpy, ev)
        ev_type = ctypes.c_int.from_buffer(ev).value
        if ev_type in (12, 19, 22):  # Expose, MapNotify, ConfigureNotify
            X11.XFillRectangle(dpy, win, gc, 0, 0, 2, 2)
            X11.XFlush(dpy)


if __name__ == "__main__":
    sys.exit(main())
EOF
  chmod 0755 /usr/local/libexec/steamos-nvidia-keepalive
  chown root:root /usr/local/libexec/steamos-nvidia-keepalive
}

install_nvidia_steam_sleep_hook() {
  # Fix NVIDIA + Gamescope suspend/resume Xwayland buffer race ("Error getting buffer"):
  # When resuming from sleep, steamwebhelper (CEF) attempts to draw frames to Xwayland
  # BEFORE nvidia-resume.service & libseat finish re-enabling DRM, causing Xwayland to
  # log "Error getting buffer" and permanently freeze the last pre-sleep frame on screen.
  # Pausing steamwebhelper (SIGSTOP) before nvidia-suspend and ONLY unpausing it
  # (SIGCONT, never SIGTERM/SIGKILL) ~2s after nvidia-resume eliminates the buffer race
  # without restarting Steam or Gamescope.
  mkdir -p /usr/local/libexec /etc/systemd/system
  cat <<'EOF' > /usr/local/libexec/steamos-nvidia-steam-sleep
#!/usr/bin/env bash
# Auto-installed by 02-steam-ify.sh for NVIDIA GPUs.
# Pauses steamwebhelper (SIGSTOP) before NVIDIA suspend and resumes it (SIGCONT)
# after NVIDIA DRM/libseat resume settles, preventing Xwayland "Error getting buffer".
set -euo pipefail

ACTION="${1:-}"

gamescope_active() {
  pgrep -x gamescope-wl >/dev/null 2>&1 || pgrep -x gamescope >/dev/null 2>&1
}

case "$ACTION" in
  pre)
    if ! gamescope_active; then
      exit 0
    fi
    if pkill -STOP -x steamwebhelper 2>/dev/null; then
      logger -t steamos-nvidia-sleep "Paused steamwebhelper (SIGSTOP) prior to NVIDIA suspend" 2>/dev/null || true
    fi
    ;;
  post)
    if gamescope_active; then
      # Wait for nvidia-resume.service + libseat Session resumed + DRM modeset to settle
      sleep 2
    fi
    # Always send SIGCONT (never SIGTERM/SIGKILL) so steamwebhelper resumes cleanly
    # without restarting Steam/Gamescope and is never left paused.
    if pkill -CONT -x steamwebhelper 2>/dev/null; then
      logger -t steamos-nvidia-sleep "Resumed steamwebhelper (SIGCONT) after NVIDIA resume" 2>/dev/null || true
    fi
    ;;
  *)
    exit 0
    ;;
esac
EOF
  chmod 0755 /usr/local/libexec/steamos-nvidia-steam-sleep
  chown root:root /usr/local/libexec/steamos-nvidia-steam-sleep

  cat <<'EOF' > /etc/systemd/system/steamos-nvidia-steam-suspend.service
[Unit]
Description=Pause Steam UI (steamwebhelper) in Gamescope before NVIDIA suspend
Before=nvidia-suspend.service nvidia-hibernate.service systemd-suspend.service systemd-hibernate.service systemd-suspend-then-hibernate.service

[Service]
Type=oneshot
ExecStart=/usr/local/libexec/steamos-nvidia-steam-sleep pre

[Install]
WantedBy=systemd-suspend.service systemd-hibernate.service systemd-suspend-then-hibernate.service
EOF
  chmod 0644 /etc/systemd/system/steamos-nvidia-steam-suspend.service
  chown root:root /etc/systemd/system/steamos-nvidia-steam-suspend.service

  cat <<'EOF' > /etc/systemd/system/steamos-nvidia-steam-resume.service
[Unit]
Description=Resume Steam UI (steamwebhelper) in Gamescope after NVIDIA resume
After=nvidia-resume.service systemd-suspend.service systemd-hibernate.service systemd-suspend-then-hibernate.service

[Service]
Type=simple
ExecStart=/usr/local/libexec/steamos-nvidia-steam-sleep post

[Install]
WantedBy=systemd-suspend.service systemd-hibernate.service systemd-suspend-then-hibernate.service
EOF
  chmod 0644 /etc/systemd/system/steamos-nvidia-steam-resume.service
  chown root:root /etc/systemd/system/steamos-nvidia-steam-resume.service

  systemctl daemon-reload
  systemctl enable steamos-nvidia-steam-suspend.service steamos-nvidia-steam-resume.service >/dev/null 2>&1 || true

  local nv_unit
  for nv_unit in nvidia-suspend.service nvidia-resume.service nvidia-hibernate.service; do
    if [[ -f "/usr/lib/systemd/system/${nv_unit}" || -f "/etc/systemd/system/${nv_unit}" ]]; then
      systemctl enable "$nv_unit" >/dev/null 2>&1 || true
    fi
  done
  echo ">>> Installed & enabled NVIDIA Gamescope sleep/resume pause hooks (SIGSTOP/SIGCONT)."
}

remove_nvidia_steam_sleep_hook() {
  if [[ -f /etc/systemd/system/steamos-nvidia-steam-suspend.service || -f /etc/systemd/system/steamos-nvidia-steam-resume.service ]]; then
    systemctl disable steamos-nvidia-steam-suspend.service steamos-nvidia-steam-resume.service >/dev/null 2>&1 || true
    rm -f \
      /etc/systemd/system/steamos-nvidia-steam-suspend.service \
      /etc/systemd/system/steamos-nvidia-steam-resume.service
    systemctl daemon-reload
  fi
  rm -f /usr/local/libexec/steamos-nvidia-steam-sleep
}

step_3_gpu() {
  echo -e "\n[3/8] Detecting GPU topology & configuring Gaming Mode GPU routing..."
  detect_gpus
  echo "Detected GPU topology: ${GPU_TOPOLOGY} (session source: ${SESSION_SOURCE})"
  lspci -nn | grep -iE 'vga|3d|display' | sed 's/^/  /' || true

  # Offer optional i915 -> xe kernel driver switch ONLY for kernel-supported
  # Gen12 (Xe-LP) / Meteor Lake (Xe-LPG) / Arc Alchemist GPUs.
  offer_intel_xe_switch

  mkdir -p "$SESSION_OVERRIDE_DIR"

  # Grant real-time CPU scheduling limits via PAM limits.d (instead of setcap
  # on /usr/bin/gamescope, which triggers AT_SECURE=1 and makes Mesa/Vulkan
  # Loader ignore INTEL_DEBUG, MESA_VK_WSI_PRESENT_MODE, and VK_LOADER_*!).
  mkdir -p /etc/security/limits.d
  cat <<EOF > /etc/security/limits.d/99-steamos-gamescope.conf
# Allow Gamescope (--rt) and nested KWin to use real-time CPU scheduling
# without setcap AT_SECURE stripping Mesa/Vulkan environment variables.
${TARGET_USER} - rtprio 98
${TARGET_USER} - nice -20
EOF
  chmod 0644 /etc/security/limits.d/99-steamos-gamescope.conf
  chown root:root /etc/security/limits.d/99-steamos-gamescope.conf

  # Reset bypass state before re-applying user choice
  GAMING_SESSION_FILE="gamescope-session-steam.desktop"
  GAMING_SESSION_NAME="gamescope-session-steam"
  USE_WAYLAND_BYPASS=0

  # Keep Steam/steamwebhelper on the host GPU (avoids cross-GPU libnvidia-glcore
  # ANGLE crashes & session restarts) and disable conflicting VK_LAYER_NV_optimus
  # so Gamescope WSI hooks cleanly. Do NOT set DXVK_FILTER_DEVICE_NAME=NVIDIA because
  # Quadro/workstation GPUs report e.g. "Quadro P3200" without "NVIDIA" in deviceName;
  # DXVK & VKD3D-Proton natively prioritize DISCRETE_GPU over INTEGRATED_GPU.
  local nvidia_prime_env="env VK_LOADER_LAYERS_DISABLE=VK_LAYER_NV_optimus"

  case "$GPU_TOPOLOGY" in
    amd_amd_hybrid)
      echo ""
      echo ">>> AMD Advantage / Dual-AMD Hybrid detected (AMD iGPU + AMD dGPU 1002:${AMD_DGPU_DEVID}, ${AMD_DGPU_DRI_PRIME})."
      echo ">>> Routing Steam & all OpenGL/Vulkan/Proton games in Gaming Mode to the AMD dGPU"
      echo ">>> while keeping Desktop Mode power-efficient (dGPU sleeps in D3cold)."
      rm -f /usr/share/wayland-sessions/steamos-nested-gamescope.desktop /usr/local/libexec/steamos-nested-gamescope /usr/local/libexec/steamos-nested-kwin
      cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated for AMD Advantage / Dual-AMD Hybrid (AMD iGPU + AMD dGPU 1002:${AMD_DGPU_DEVID}).
# Scoped strictly to the Gamescope Steam session (does NOT affect Desktop Mode battery life).
#
# - In Hybrid mode (eDP-1 on AMD iGPU), gamescope compositing runs smoothly on the AMD iGPU via
#   amdgpu/RADV while Steam + all OpenGL (DRI_PRIME) and Vulkan/DXVK/VKD3D/Proton games
#   (MESA_VK_DEVICE_SELECT with '!') render on the discrete AMD GPU.
# - If your BIOS MUX is set to Discrete-only (or an external display is connected directly to the dGPU),
#   gamescope automatically scans out on the dGPU as well.
#
# Tip: To let the AMD dGPU stay asleep in D3cold in the Steam menu on battery and ONLY wake up
# for games, remove the env prefix below and add this to each game's Steam Launch Options:
#   DRI_PRIME=${AMD_DGPU_DRI_PRIME} MESA_VK_DEVICE_SELECT=1002:${AMD_DGPU_DEVID}! %command%
export CLIENTCMD="env DRI_PRIME=${AMD_DGPU_DRI_PRIME} MESA_VK_DEVICE_SELECT=1002:${AMD_DGPU_DEVID}! steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
      if [[ "$AMD_DGPU_HAS_DISPLAY" == "1" ]]; then
        echo ">>> Connected display detected directly on AMD dGPU (${AMD_DGPU_CARD}); setting VULKAN_ADAPTER."
        echo "export VULKAN_ADAPTER=1002:${AMD_DGPU_DEVID}" >> "$SESSION_OVERRIDE_FILE"
      fi
      ;;

    intel_nvidia_hybrid)
      local nv_default="2"
      if [[ "$NVIDIA_DGPU_HAS_DISPLAY" == "1" ]] || intel_is_gen12plus_or_xe "$INTEL_IGPU_CARD" "$INTEL_IGPU_DEVID"; then
        nv_default="1"
      fi
      echo ""
      echo "=============================================================================="
      echo " Intel iGPU (8086:${INTEL_IGPU_DEVID}) + NVIDIA dGPU (10de:${NVIDIA_DGPU_DEVID}) Hybrid System Detected!"
      echo "------------------------------------------------------------------------------"
      echo " RECOMMENDED FOR BEST PERFORMANCE (True Standalone Gamescope, no Nested):"
      echo "   Disable internal Intel graphics / 'Switchable Graphics' (Discrete-only MUX)"
      echo "   in BIOS — or connect an external monitor directly to an NVIDIA-wired port —"
      echo "   then run Step 3 for native Standalone Gamescope on your NVIDIA dGPU."
      echo ""
      if [[ "$NVIDIA_DGPU_HAS_DISPLAY" == "1" ]]; then
        echo " >>> Connected display detected directly on NVIDIA (${NVIDIA_DGPU_CARD})!"
        echo "     Option [1] Standalone will bind natively to NVIDIA (VULKAN_ADAPTER=10de:${NVIDIA_DGPU_DEVID})."
      else
        echo " STAYING IN HYBRID MODE (to keep Desktop Mode battery life on iGPU):"
        echo "   Option [2] uses Nested Wayland in Full NVIDIA dGPU Mode (avoids 6th-11th Gen"
        echo "   Intel i915 DRM glitches; note upstream NVIDIA overlay bug gamescope#2171)."
      fi
      echo "=============================================================================="
      if ! grep -q 'nvidia-drm.modeset=1' /proc/cmdline; then
        echo "WARNING: 'nvidia-drm.modeset=1' is NOT in /proc/cmdline! Add it to your kernel boot args."
      fi
      echo ""
      echo "Choose Gaming Mode GPU strategy:"
      echo "  [1] Standalone Gamescope (native DRM/KMS — best performance with BIOS MUX,"
      echo "      external NVIDIA display, or 12th Gen+ Intel Xe; 6th-11th Gen i915 on"
      echo "      built-in eDP-1 may show visual glitches/tearing)"
      echo "  [2] Nested Wayland — Full NVIDIA dGPU Mode (keeps Hybrid mode for Desktop"
      echo "      battery life; Gamescope, Steam UI & all games run on NVIDIA 10de:${NVIDIA_DGPU_DEVID})"
      read -rp "Select [1/2] (default ${nv_default}): " INTEL_NV_CHOICE
      INTEL_NV_CHOICE="${INTEL_NV_CHOICE:-$nv_default}"

      local nvidia_full_dgpu_env="env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia VK_LOADER_DRIVERS_SELECT='*nvidia*' VK_LOADER_LAYERS_DISABLE=VK_LAYER_NV_optimus"
      if [[ "$INTEL_NV_CHOICE" == "2" ]] && install_wayland_gamescope_bypass "$nvidia_full_dgpu_env" "10de:${NVIDIA_DGPU_DEVID}"; then
        rm -f "$SESSION_OVERRIDE_FILE"
        echo ">>> Installed Nested Wayland — Full NVIDIA dGPU Mode (${GAMING_SESSION_FILE}, 10de:${NVIDIA_DGPU_DEVID})."
      else
        rm -f /usr/share/wayland-sessions/steamos-nested-gamescope.desktop /usr/local/libexec/steamos-nested-gamescope /usr/local/libexec/steamos-nested-kwin
        if [[ "$NVIDIA_DGPU_HAS_DISPLAY" == "1" ]]; then
          if nvidia_is_legacy_pre_turing "$NVIDIA_DGPU_DEVID"; then
            install_nvidia_drm_gamescope_lua
            cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated for Intel + Legacy NVIDIA Hybrid (10de:${NVIDIA_DGPU_DEVID}, pre-Turing) with display directly on NVIDIA.
# Mitigates upstream legacy NVIDIA embedded-DRM cursor-hide black screen (ValveSoftware/gamescope#1252):
# disables single-plane DRM optimizations & DRM explicit sync via /etc/gamescope/scripts/50-nvidia-drm-fix.lua,
# forces Vulkan composition, sets --hide-cursor-delay to 24h (86400000 ms), and keeps a 2x2 click-through
# GAMESCOPE_EXTERNAL_OVERLAY active via /usr/local/libexec/steamos-nvidia-keepalive.
export VULKAN_ADAPTER=10de:${NVIDIA_DGPU_DEVID}
export GAMESCOPE_ZENITY_DISABLE=1
export GAMESCOPE_DISABLE_EXPLICIT_SYNC=1
export GAMESCOPE_NVIDIA_DRM_FIX=1
export HIDE_CURSOR_DELAY_MS=86400000
export VK_LOADER_LAYERS_DISABLE=VK_LAYER_NV_optimus
export STEAM_GAMESCOPE_HAS_TEARING_SUPPORT=0
export STEAM_GAMESCOPE_TEARING_SUPPORTED=0

if [[ -f "\${CURSOR_FILE:-}" ]]; then
  export GAMESCOPECMD="/usr/bin/gamescope --prefer-vk-device 10de:${NVIDIA_DGPU_DEVID} --cursor \${CURSOR_FILE} --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 86400000 --fade-out-duration 200 --steam"
else
  export GAMESCOPECMD="/usr/bin/gamescope --prefer-vk-device 10de:${NVIDIA_DGPU_DEVID} --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 86400000 --fade-out-duration 200 --steam"
fi

post_gamescope_start() {
  if command -v steam-tweaks >/dev/null 2>&1; then
    steam-tweaks
  fi
  if [[ -x /usr/local/libexec/steamos-nvidia-keepalive ]]; then
    local ready_file="/tmp/steamos-nvidia-keepalive-\$\$.ready"
    rm -f "\$ready_file"
    STEAMOS_KEEPALIVE_READY_FILE="\$ready_file" /usr/local/libexec/steamos-nvidia-keepalive &
    STEAMOS_NVIDIA_KEEPALIVE_PID="\$!"
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      [[ -f "\$ready_file" ]] && break
      sleep 0.1
    done
    rm -f "\$ready_file"
  fi
}

post_client_shutdown() {
  if [[ -n "\${STEAMOS_NVIDIA_KEEPALIVE_PID:-}" ]]; then
    kill "\$STEAMOS_NVIDIA_KEEPALIVE_PID" 2>/dev/null || true
  fi
}

export CLIENTCMD="${nvidia_full_dgpu_env} steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
            echo ">>> Configured Standalone Gamescope natively on Legacy NVIDIA dGPU (${NVIDIA_DGPU_CARD}, 10de:${NVIDIA_DGPU_DEVID})."
            echo ">>> Note (Legacy NVIDIA - Pascal): Installed external-overlay keepalive & pinned cursor (--hide-cursor-delay 86400000);"
            echo "    also keep MangoHud / Steam Performance Overlay (Level 1+) enabled if a game triggers black overlays."
          else
            rm -f /etc/gamescope/scripts/50-nvidia-drm-fix.lua /usr/local/libexec/steamos-nvidia-keepalive
            cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated for Intel + Turing+ NVIDIA Hybrid (10de:${NVIDIA_DGPU_DEVID}) with display directly on NVIDIA.
# Keeps stock explicit sync and clean standalone Gamescope defaults for Turing+ GPUs.
export VULKAN_ADAPTER=10de:${NVIDIA_DGPU_DEVID}
export GAMESCOPE_ZENITY_DISABLE=1
export VK_LOADER_LAYERS_DISABLE=VK_LAYER_NV_optimus
export STEAM_GAMESCOPE_HAS_TEARING_SUPPORT=0
export STEAM_GAMESCOPE_TEARING_SUPPORTED=0
export CLIENTCMD="${nvidia_full_dgpu_env} steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
            echo ">>> Configured Standalone Gamescope natively on Turing+ NVIDIA dGPU (${NVIDIA_DGPU_CARD}, 10de:${NVIDIA_DGPU_DEVID})."
          fi
        else
          cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated Standalone Gamescope config for Intel + NVIDIA Hybrid (10de:${NVIDIA_DGPU_DEVID}).
# Recommended for best performance: Disable internal Intel graphics (Discrete-only MUX)
# in BIOS, or plug an external display into an NVIDIA-wired port and re-run Step 3.
export INTEL_DEBUG=noccs,norbc
export mesa_glthread=false
export vk_xwayland_wait_ready=true
export GAMESCOPE_ZENITY_DISABLE=1
export VK_LOADER_LAYERS_DISABLE=VK_LAYER_NV_optimus
export STEAM_GAMESCOPE_HAS_TEARING_SUPPORT=0
export STEAM_GAMESCOPE_TEARING_SUPPORTED=0

if [[ -f "\${CURSOR_FILE:-}" ]]; then
  export GAMESCOPECMD="/usr/bin/gamescope --cursor \${CURSOR_FILE} --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 2000 --fade-out-duration 200 --steam"
else
  export GAMESCOPECMD="/usr/bin/gamescope --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 2000 --fade-out-duration 200 --steam"
fi

export CLIENTCMD="${nvidia_prime_env} steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
          echo ">>> Configured Standalone Gamescope (${GAMING_SESSION_FILE}) for Intel + NVIDIA Hybrid."
        fi
      fi
      ;;

    intel_amd_hybrid)
      local amd_default="2"
      if [[ "$AMD_DGPU_HAS_DISPLAY" == "1" ]] || intel_is_gen12plus_or_xe "$INTEL_IGPU_CARD" "$INTEL_IGPU_DEVID"; then
        amd_default="1"
      fi
      echo ""
      echo "=============================================================================="
      echo " Intel iGPU (8086:${INTEL_IGPU_DEVID}) + AMD dGPU (1002:${AMD_DGPU_DEVID}) Hybrid System Detected!"
      echo "------------------------------------------------------------------------------"
      echo " RECOMMENDED FOR BEST PERFORMANCE (True Standalone Gamescope, no Nested):"
      echo "   Disable internal Intel graphics / 'Switchable Graphics' (Discrete-only MUX)"
      echo "   in BIOS — or connect an external monitor directly to an AMD-wired port —"
      echo "   then run Step 3 for native Standalone Gamescope on your AMD dGPU."
      echo ""
      if [[ "$AMD_DGPU_HAS_DISPLAY" == "1" ]]; then
        echo " >>> Connected display detected directly on AMD dGPU (${AMD_DGPU_CARD})!"
        echo "     Option [1] Standalone will bind natively to AMD (VULKAN_ADAPTER=1002:${AMD_DGPU_DEVID})."
      else
        echo " STAYING IN HYBRID MODE (to keep Desktop Mode battery life on iGPU):"
        echo "   Option [2] uses Nested Wayland in Full AMD dGPU Mode (avoids 6th-11th Gen"
        echo "   Intel i915 DRM glitches while keeping Desktop Mode power-efficient)."
      fi
      echo "=============================================================================="
      echo ""
      echo "Choose Gaming Mode GPU strategy:"
      echo "  [1] Standalone Gamescope (native DRM/KMS — best performance with BIOS MUX,"
      echo "      external AMD display, or 12th Gen+ Intel Xe; 6th-11th Gen i915 on"
      echo "      built-in eDP-1 may show visual glitches/tearing)"
      echo "  [2] Nested Wayland — Full AMD dGPU Mode (keeps Hybrid mode for Desktop"
      echo "      battery life; Gamescope, Steam UI & all games run on AMD 1002:${AMD_DGPU_DEVID})"
      read -rp "Select [1/2] (default ${amd_default}): " INTEL_AMD_CHOICE
      INTEL_AMD_CHOICE="${INTEL_AMD_CHOICE:-$amd_default}"

      local amd_prime_env="env DRI_PRIME=${AMD_DGPU_DRI_PRIME} MESA_VK_DEVICE_SELECT=1002:${AMD_DGPU_DEVID}!"
      local amd_full_dgpu_env="env DRI_PRIME=${AMD_DGPU_DRI_PRIME} MESA_VK_DEVICE_SELECT=1002:${AMD_DGPU_DEVID}! VK_LOADER_DRIVERS_SELECT='*radeon*,*amd*'"
      if [[ "$INTEL_AMD_CHOICE" == "2" ]] && install_wayland_gamescope_bypass "$amd_full_dgpu_env" "1002:${AMD_DGPU_DEVID}"; then
        rm -f "$SESSION_OVERRIDE_FILE"
        echo ">>> Installed Nested Wayland — Full AMD dGPU Mode (${GAMING_SESSION_FILE}, 1002:${AMD_DGPU_DEVID})."
      else
        rm -f /usr/share/wayland-sessions/steamos-nested-gamescope.desktop /usr/local/libexec/steamos-nested-gamescope /usr/local/libexec/steamos-nested-kwin
        if [[ "$AMD_DGPU_HAS_DISPLAY" == "1" ]]; then
          cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated for Intel + AMD Hybrid with display directly on AMD dGPU (1002:${AMD_DGPU_DEVID}).
export VULKAN_ADAPTER=1002:${AMD_DGPU_DEVID}
export CLIENTCMD="${amd_full_dgpu_env} steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
          echo ">>> Configured Standalone Gamescope natively on AMD dGPU (${AMD_DGPU_CARD})."
        else
          cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated Standalone Gamescope config for Intel + AMD Hybrid (1002:${AMD_DGPU_DEVID}).
# Recommended for best performance: Disable internal Intel graphics (Discrete-only MUX)
# in BIOS, or plug an external display into an AMD-wired port and re-run Step 3.
export INTEL_DEBUG=noccs,norbc
export mesa_glthread=false
export vk_xwayland_wait_ready=true
export STEAM_GAMESCOPE_HAS_TEARING_SUPPORT=0
export STEAM_GAMESCOPE_TEARING_SUPPORTED=0

if [[ -f "\${CURSOR_FILE:-}" ]]; then
  export GAMESCOPECMD="/usr/bin/gamescope --cursor \${CURSOR_FILE} --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 2000 --fade-out-duration 200 --steam"
else
  export GAMESCOPECMD="/usr/bin/gamescope --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 2000 --fade-out-duration 200 --steam"
fi

export CLIENTCMD="${amd_prime_env} steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
          echo ">>> Configured Standalone Gamescope (${GAMING_SESSION_FILE}) for Intel + AMD Hybrid."
        fi
      fi
      ;;

    amd_nvidia_hybrid)
      echo ""
      echo ">>> AMD iGPU + NVIDIA dGPU (10de:${NVIDIA_DGPU_DEVID}) Hybrid detected."
      echo ">>> Gamescope composites smoothly on AMD iGPU while Steam & games offload to NVIDIA."
      if ! grep -q 'nvidia-drm.modeset=1' /proc/cmdline; then
        echo "WARNING: 'nvidia-drm.modeset=1' is NOT in /proc/cmdline! Add it to your kernel boot args."
      fi
      rm -f /usr/share/wayland-sessions/steamos-nested-gamescope.desktop /usr/local/libexec/steamos-nested-gamescope /usr/local/libexec/steamos-nested-kwin
      cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated for AMD iGPU + NVIDIA dGPU Hybrid (does NOT affect Desktop Mode battery life).
export vk_xwayland_wait_ready=true
export GAMESCOPE_ZENITY_DISABLE=1
export VK_LOADER_LAYERS_DISABLE=VK_LAYER_NV_optimus
export CLIENTCMD="${nvidia_prime_env} steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
      ;;

    nvidia_only)
      echo ""
      echo ">>> Single NVIDIA GPU (10de:${NVIDIA_DGPU_DEVID}) detected (Discrete-only MUX or Desktop)."
      if ! grep -q 'nvidia-drm.modeset=1' /proc/cmdline; then
        echo "WARNING: 'nvidia-drm.modeset=1' is NOT in /proc/cmdline! Add it to your kernel boot args."
      fi
      rm -f /usr/share/wayland-sessions/steamos-nested-gamescope.desktop /usr/local/libexec/steamos-nested-gamescope /usr/local/libexec/steamos-nested-kwin
      if nvidia_is_legacy_pre_turing "$NVIDIA_DGPU_DEVID"; then
        install_nvidia_drm_gamescope_lua
        cat <<'EOF' > "$SESSION_OVERRIDE_FILE"
# Auto-generated for Legacy Single NVIDIA GPU (pre-Turing: Maxwell/Pascal/Volta).
# Mitigates upstream legacy NVIDIA embedded-DRM cursor-hide black screen (ValveSoftware/gamescope#1252):
# disables single-plane DRM optimizations & DRM explicit sync via /etc/gamescope/scripts/50-nvidia-drm-fix.lua,
# forces Vulkan composition, sets --hide-cursor-delay to 24h (86400000 ms), and keeps a 2x2 click-through
# GAMESCOPE_EXTERNAL_OVERLAY active via /usr/local/libexec/steamos-nvidia-keepalive.
export GAMESCOPE_DISABLE_EXPLICIT_SYNC=1
export GAMESCOPE_NVIDIA_DRM_FIX=1
export HIDE_CURSOR_DELAY_MS=86400000
export STEAM_GAMESCOPE_HAS_TEARING_SUPPORT=0
export STEAM_GAMESCOPE_TEARING_SUPPORTED=0

if [[ -f "${CURSOR_FILE:-}" ]]; then
  export GAMESCOPECMD="/usr/bin/gamescope --cursor ${CURSOR_FILE} --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 86400000 --fade-out-duration 200 --steam"
else
  export GAMESCOPECMD="/usr/bin/gamescope --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 86400000 --fade-out-duration 200 --steam"
fi

post_gamescope_start() {
  if command -v steam-tweaks >/dev/null 2>&1; then
    steam-tweaks
  fi
  if [[ -x /usr/local/libexec/steamos-nvidia-keepalive ]]; then
    local ready_file="/tmp/steamos-nvidia-keepalive-$$.ready"
    rm -f "$ready_file"
    STEAMOS_KEEPALIVE_READY_FILE="$ready_file" /usr/local/libexec/steamos-nvidia-keepalive &
    STEAMOS_NVIDIA_KEEPALIVE_PID="$!"
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      [[ -f "$ready_file" ]] && break
      sleep 0.1
    done
    rm -f "$ready_file"
  fi
}

post_client_shutdown() {
  if [[ -n "${STEAMOS_NVIDIA_KEEPALIVE_PID:-}" ]]; then
    kill "$STEAMOS_NVIDIA_KEEPALIVE_PID" 2>/dev/null || true
  fi
}
EOF
        echo ">>> Legacy pre-Turing NVIDIA GPU (10de:${NVIDIA_DGPU_DEVID}) detected — applied gamescope#1252 keepalive & DRM fix."
        echo ">>> Note (Legacy NVIDIA - Pascal): Installed external-overlay keepalive & pinned cursor (--hide-cursor-delay 86400000);"
        echo "    also keep MangoHud / Steam Performance Overlay (Level 1+) enabled if a game triggers black overlays."
      else
        rm -f /etc/gamescope/scripts/50-nvidia-drm-fix.lua /usr/local/libexec/steamos-nvidia-keepalive
        cat <<'EOF' > "$SESSION_OVERRIDE_FILE"
# Auto-generated for Single Turing+ NVIDIA GPU (Discrete-only MUX or Desktop).
# Keeps stock explicit sync and clean standalone Gamescope defaults for Turing+ GPUs.
export STEAM_GAMESCOPE_HAS_TEARING_SUPPORT=0
export STEAM_GAMESCOPE_TEARING_SUPPORTED=0
EOF
        echo ">>> Turing+ NVIDIA GPU (10de:${NVIDIA_DGPU_DEVID}) detected — using clean stock explicit sync (no legacy DRM workaround needed)."
      fi
      ;;

    amd_only)
      echo ""
      echo ">>> Single AMD GPU detected (e.g. Framework 13 AMD / Desktop Radeon). Stock defaults are optimal."
      rm -f "$SESSION_OVERRIDE_FILE" /usr/share/wayland-sessions/steamos-nested-gamescope.desktop /usr/local/libexec/steamos-nested-gamescope /usr/local/libexec/steamos-nested-kwin
      ;;

    intel_intel_hybrid)
      echo ""
      echo ">>> Dual-Intel Hybrid detected (Intel iGPU 8086:${INTEL_IGPU_DEVID} + Intel Arc dGPU 8086:${INTEL_DGPU_DEVID}, ${INTEL_DGPU_DRI_PRIME})."
      local intel_arc_env="env DRI_PRIME=${INTEL_DGPU_DRI_PRIME} MESA_VK_DEVICE_SELECT=8086:${INTEL_DGPU_DEVID}!"
      if [[ "$INTEL_DGPU_HAS_DISPLAY" == "1" ]]; then
        echo ">>> Connected display detected directly on Intel Arc dGPU (${INTEL_DGPU_CARD})."
        echo ">>> Using Standalone Gamescope natively on Intel Arc dGPU (tip: you can also disable the iGPU in BIOS)."
        rm -f /usr/share/wayland-sessions/steamos-nested-gamescope.desktop /usr/local/libexec/steamos-nested-gamescope /usr/local/libexec/steamos-nested-kwin
        cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated for Dual-Intel (Intel iGPU + Intel Arc dGPU 8086:${INTEL_DGPU_DEVID} with display connected).
export VULKAN_ADAPTER=8086:${INTEL_DGPU_DEVID}
export CLIENTCMD="${intel_arc_env} steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
      else
        local di_default="2"
        if intel_is_gen12plus_or_xe "$INTEL_IGPU_CARD" "$INTEL_IGPU_DEVID"; then
          di_default="1"
        fi
        echo "=============================================================================="
        echo " RECOMMENDED FOR BEST PERFORMANCE (True Standalone Gamescope, no Nested):"
        echo "   Plug your monitor directly into the Intel Arc card — or disable internal"
        echo "   Intel graphics in BIOS — and re-run Step 3 for native Standalone Gamescope."
        echo "=============================================================================="
        echo "Choose Gaming Mode GPU strategy:"
        echo "  [1] Standalone Gamescope (iGPU compositing + Intel Arc dGPU offload — best on 12th Gen+/xe)"
        echo "  [2] Nested Wayland — Full Intel Arc dGPU Mode (keeps Hybrid mode; Gamescope,"
        echo "      Steam UI & all games run on Arc 8086:${INTEL_DGPU_DEVID})"
        read -rp "Select [1/2] (default ${di_default}): " DUAL_INTEL_CHOICE
        DUAL_INTEL_CHOICE="${DUAL_INTEL_CHOICE:-$di_default}"
        if [[ "$DUAL_INTEL_CHOICE" == "2" ]] && install_wayland_gamescope_bypass "$intel_arc_env" "8086:${INTEL_DGPU_DEVID}"; then
          rm -f "$SESSION_OVERRIDE_FILE"
          echo ">>> Installed Nested Wayland — Full Intel Arc dGPU Mode (${GAMING_SESSION_FILE})."
        else
          rm -f /usr/share/wayland-sessions/steamos-nested-gamescope.desktop /usr/local/libexec/steamos-nested-gamescope /usr/local/libexec/steamos-nested-kwin
          if intel_is_gen12plus_or_xe "$INTEL_IGPU_CARD" "$INTEL_IGPU_DEVID"; then
            cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated Standalone Gamescope config for Dual-Intel Hybrid (12th Gen+ iGPU + Intel Arc 8086:${INTEL_DGPU_DEVID}).
export CLIENTCMD="${intel_arc_env} steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
          else
            cat <<EOF > "$SESSION_OVERRIDE_FILE"
# Auto-generated Standalone Gamescope config for Dual-Intel Hybrid (6th-11th Gen i915 + Intel Arc 8086:${INTEL_DGPU_DEVID}).
export INTEL_DEBUG=noccs,norbc
export mesa_glthread=false
export vk_xwayland_wait_ready=true
export STEAM_GAMESCOPE_HAS_TEARING_SUPPORT=0
export STEAM_GAMESCOPE_TEARING_SUPPORTED=0

if [[ -f "\${CURSOR_FILE:-}" ]]; then
  export GAMESCOPECMD="/usr/bin/gamescope --cursor \${CURSOR_FILE} --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 2000 --fade-out-duration 200 --steam"
else
  export GAMESCOPECMD="/usr/bin/gamescope --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 2000 --fade-out-duration 200 --steam"
fi

export CLIENTCMD="${intel_arc_env} steam -gamepadui -steamos3 -steampal -steamdeck"
EOF
          fi
          echo ">>> Configured Standalone Gamescope (${GAMING_SESSION_FILE}) for Dual-Intel Hybrid."
        fi
      fi
      ;;

    intel_only)
      rm -f /usr/share/wayland-sessions/steamos-nested-gamescope.desktop /usr/local/libexec/steamos-nested-gamescope /usr/local/libexec/steamos-nested-kwin
      if intel_is_gen12plus_or_xe "$INTEL_IGPU_CARD" "$INTEL_IGPU_DEVID"; then
        echo ""
        echo ">>> Modern Intel 12th Gen+ / Xe / Arc GPU detected (8086:${INTEL_IGPU_DEVID})."
        echo ">>> Using Standalone Gamescope natively (switching to the 'xe' kernel driver above is recommended)."
        rm -f "$SESSION_OVERRIDE_FILE"
      else
        echo ""
        echo "=============================================================================="
        echo " WARNING: Older 6th-11th Gen Intel i915 iGPU detected (8086:${INTEL_IGPU_DEVID})."
        echo "------------------------------------------------------------------------------"
        echo " 6th-11th Gen Intel i915 GPUs without a discrete GPU are NOT recommended for"
        echo " standalone Gamescope DRM due to upstream modifier/artifact bugs"
        echo " (drmModeAddFB2WithModifiers). Proceeding with Standalone Gamescope + Intel"
        echo " ANV/i915 mitigations — visual artifacts or tearing may still occur."
        echo "=============================================================================="
        cat <<'EOF' > "$SESSION_OVERRIDE_FILE"
# Auto-generated Standalone Gamescope config for 6th-11th Gen Intel i915 iGPU.
export INTEL_DEBUG=noccs,norbc
export mesa_glthread=false
export vk_xwayland_wait_ready=true
export STEAM_GAMESCOPE_HAS_TEARING_SUPPORT=0
export STEAM_GAMESCOPE_TEARING_SUPPORTED=0

if [[ -f "${CURSOR_FILE:-}" ]]; then
  export GAMESCOPECMD="/usr/bin/gamescope --cursor ${CURSOR_FILE} --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 2000 --fade-out-duration 200 --steam"
else
  export GAMESCOPECMD="/usr/bin/gamescope --force-composition --disable-layers --prefer-output *,eDP-1 --xwayland-count 2 --default-touch-mode 4 --hide-cursor-delay 2000 --fade-out-duration 200 --steam"
fi
EOF
      fi
      ;;

    *)
      echo ">>> Unknown GPU layout; using stock gamescope-session defaults."
      ;;
  esac

  if [[ ${#NVIDIA_CARDS[@]} -gt 0 ]]; then
    install_nvidia_steam_sleep_hook
  else
    remove_nvidia_steam_sleep_hook
  fi

  chown -R "${TARGET_USER}:${TARGET_USER}" "${USER_HOME}/.config/gamescope-session-plus"
}

step_4_switcher_helper() {
  echo -e "\n[4/8] Installing privileged zero-crash session switcher (${DM_NAME})..."
  mkdir -p /usr/local/libexec "$DM_CONF_DIR"

  if [[ "$DM_TYPE" == "gdm" ]]; then
    cat <<EOF > /usr/local/libexec/steamos-session-helper
#!/usr/bin/env bash
set -euo pipefail

ACTION="\${1:-}"
TARGET_USER="${TARGET_USER}"
TARGET_UID="${TARGET_UID}"
DESKTOP_SESSION="${DESKTOP_SESSION_NAME}"
GAMING_SESSION="${GAMING_SESSION_NAME}"

BOOT_MODE="gaming"
if [[ -f /etc/steamos-boot-mode.conf ]]; then
  _bm="\$(grep -m1 '^BOOT_MODE=' /etc/steamos-boot-mode.conf 2>/dev/null | cut -d= -f2 | tr -d '[:space:]' || true)"
  case "\$_bm" in
    gaming|desktop|last) BOOT_MODE="\$_bm" ;;
  esac
fi

set_gdm_session() {
  local sess="\$1"
  if busctl call org.freedesktop.Accounts "/org/freedesktop/Accounts/User\${TARGET_UID}" org.freedesktop.Accounts.User SetSession s "\$sess" >/dev/null 2>&1; then
    return 0
  fi
  local acct="/var/lib/AccountsService/users/\${TARGET_USER}"
  mkdir -p /var/lib/AccountsService/users
  if [[ -f "\$acct" ]] && grep -q '^Session=' "\$acct"; then
    sed -i "s/^Session=.*/Session=\${sess}/" "\$acct"
  else
    printf '[User]\nSession=%s\nSystemAccount=false\n' "\$sess" > "\$acct"
  fi
  chmod 0644 "\$acct"
  restorecon "\$acct" 2>/dev/null || true
}

case "\$ACTION" in
  plasma|gnome|desktop)
    set_gdm_session "\$DESKTOP_SESSION"
    ;;
  gamescope)
    set_gdm_session "\$GAMING_SESSION"
    ;;
  clear-oneshot)
    case "\$BOOT_MODE" in
      gaming)  set_gdm_session "\$GAMING_SESSION" ;;
      desktop) set_gdm_session "\$DESKTOP_SESSION" ;;
      last)    : ;; # Preserve whichever session was last entered
    esac
    exit 0
    ;;
  set-boot-mode)
    NEW_MODE="\${2:-}"
    case "\$NEW_MODE" in
      gaming|desktop|last) ;;
      *)
        echo "Usage: \$0 set-boot-mode {gaming|desktop|last}" >&2
        exit 1
        ;;
    esac
    cat <<CONF > /etc/steamos-boot-mode.conf
# Steam-ify next-reboot session policy (managed by 02-steam-ify.sh)
# Allowed values: gaming | desktop | last
BOOT_MODE=\${NEW_MODE}
CONF
    chmod 0644 /etc/steamos-boot-mode.conf
    chown root:root /etc/steamos-boot-mode.conf
    restorecon /etc/steamos-boot-mode.conf 2>/dev/null || true
    case "\$NEW_MODE" in
      gaming)  set_gdm_session "\$GAMING_SESSION" ;;
      desktop) set_gdm_session "\$DESKTOP_SESSION" ;;
      last)
        if pgrep -x gamescope-wl >/dev/null 2>&1 || pgrep -x gamescope >/dev/null 2>&1; then
          set_gdm_session "\$GAMING_SESSION"
        else
          set_gdm_session "\$DESKTOP_SESSION"
        fi
        ;;
    esac
    exit 0
    ;;
  *)
    echo "Usage: \$0 {plasma|gnome|desktop|gamescope|clear-oneshot|set-boot-mode <gaming|desktop|last>}" >&2
    exit 1
    ;;
esac

systemd-run --quiet --no-block --collect /usr/bin/bash -c '
  run_user_ctl() {
    if [[ -S /run/user/${TARGET_UID}/bus && -x /usr/sbin/runuser ]]; then
      /usr/sbin/runuser -u ${TARGET_USER} -- env XDG_RUNTIME_DIR=/run/user/${TARGET_UID} DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${TARGET_UID}/bus systemctl --user "\$@" 2>/dev/null
    else
      systemctl --user --machine=${TARGET_USER}@.host "\$@" 2>/dev/null
    fi
  }

  pkill -KILL -u ${TARGET_USER} -x gamescope-wl 2>/dev/null || true
  pkill -KILL -u ${TARGET_USER} -x gamescope 2>/dev/null || true
  sleep 0.2
  systemctl stop gdm.service

  # Tear down graphical-session.target cleanly before restarting GDM.
  # Never pass gnome-session.target to "systemctl stop" — it sets RefuseManualStop=yes,
  # which aborts the batch stop and leaves graphical-session.target active, causing
  # gnome-session-init-worker to crash with "A graphical session is already running!".
  run_user_ctl stop gamescope-session-plus@steam.service || true
  run_user_ctl start gnome-session-shutdown.target || true
  for unit in xdg-desktop-autostart.target xdg-desktop-portal.service xdg-desktop-portal-gnome.service xdg-desktop-portal-gtk.service graphical-session.target graphical-session-pre.target; do
    run_user_ctl stop "\$unit" || true
  done
  run_user_ctl reset-failed || true

  st=""
  for _ in \$(seq 1 30); do
    st="\$(run_user_ctl is-active graphical-session.target || true)"
    [[ -z "\$st" || "\$st" == "inactive" || "\$st" == "failed" ]] && break
    sleep 0.1
  done
  if [[ "\$st" == "active" || "\$st" == "deactivating" ]]; then
    systemctl stop "user@${TARGET_UID}.service" 2>/dev/null || true
    sleep 0.3
  fi

  run_user_ctl unset-environment DISPLAY WAYLAND_DISPLAY XAUTHORITY XDG_SESSION_TYPE XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP XDG_DESKTOP_PORTAL_DIR QT_QPA_PLATFORM GAMESCOPE_WAYLAND_DISPLAY || true
  systemctl start gdm.service
'
EOF
  else
    cat <<EOF > /usr/local/libexec/steamos-session-helper
#!/usr/bin/env bash
set -euo pipefail

ONESHOT="${DM_CONF_DIR}/zzz-oneshot-session.conf"
AUTOLOGIN_CONF="${DM_CONF_DIR}/zz-steamos-autologin.conf"
DESKTOP_SESSION_FILE="${DESKTOP_SESSION_FILE}"
GAMING_SESSION_FILE="${GAMING_SESSION_FILE}"
ACTION="\${1:-}"

BOOT_MODE="gaming"
if [[ -f /etc/steamos-boot-mode.conf ]]; then
  _bm="\$(grep -m1 '^BOOT_MODE=' /etc/steamos-boot-mode.conf 2>/dev/null | cut -d= -f2 | tr -d '[:space:]' || true)"
  case "\$_bm" in
    gaming|desktop|last) BOOT_MODE="\$_bm" ;;
  esac
fi

write_oneshot() {
  local sess="\$1"
  cat <<CONF > "\$ONESHOT"
[Autologin]
User=${TARGET_USER}
Session=\${sess}
Relogin=false
CONF
  chmod 0644 "\$ONESHOT"
  restorecon "\$ONESHOT" 2>/dev/null || true
}

update_autologin_session() {
  local sess="\$1"
  if [[ -f "\$AUTOLOGIN_CONF" ]]; then
    if grep -q '^Session=' "\$AUTOLOGIN_CONF"; then
      sed -i "s|^Session=.*|Session=\${sess}|" "\$AUTOLOGIN_CONF"
    else
      printf 'Session=%s\n' "\$sess" >> "\$AUTOLOGIN_CONF"
    fi
    chmod 0644 "\$AUTOLOGIN_CONF"
    restorecon "\$AUTOLOGIN_CONF" 2>/dev/null || true
  fi
}

case "\$ACTION" in
  plasma|desktop)
    if [[ "\$BOOT_MODE" == "last" && -f "\$AUTOLOGIN_CONF" ]]; then
      update_autologin_session "\$DESKTOP_SESSION_FILE"
      rm -f "\$ONESHOT"
    else
      write_oneshot "\$DESKTOP_SESSION_FILE"
    fi
    ;;
  gamescope)
    if [[ "\$BOOT_MODE" == "last" && -f "\$AUTOLOGIN_CONF" ]]; then
      update_autologin_session "\$GAMING_SESSION_FILE"
      rm -f "\$ONESHOT"
    elif [[ "\$BOOT_MODE" == "gaming" && -f "\$AUTOLOGIN_CONF" ]]; then
      rm -f "\$ONESHOT"
    else
      write_oneshot "\$GAMING_SESSION_FILE"
    fi
    ;;
  clear-oneshot)
    rm -f "\$ONESHOT"
    if [[ "\$BOOT_MODE" == "last" && -f "\$AUTOLOGIN_CONF" ]]; then
      update_autologin_session "\$DESKTOP_SESSION_FILE"
    fi
    exit 0
    ;;
  set-boot-mode)
    NEW_MODE="\${2:-}"
    case "\$NEW_MODE" in
      gaming|desktop|last) ;;
      *)
        echo "Usage: \$0 set-boot-mode {gaming|desktop|last}" >&2
        exit 1
        ;;
    esac
    cat <<CONF > /etc/steamos-boot-mode.conf
# Steam-ify next-reboot session policy (managed by 02-steam-ify.sh)
# Allowed values: gaming | desktop | last
BOOT_MODE=\${NEW_MODE}
CONF
    chmod 0644 /etc/steamos-boot-mode.conf
    chown root:root /etc/steamos-boot-mode.conf
    restorecon /etc/steamos-boot-mode.conf 2>/dev/null || true
    case "\$NEW_MODE" in
      gaming)  update_autologin_session "\$GAMING_SESSION_FILE" ;;
      desktop) update_autologin_session "\$DESKTOP_SESSION_FILE" ;;
      last)
        if pgrep -x gamescope-wl >/dev/null 2>&1 || pgrep -x gamescope >/dev/null 2>&1; then
          update_autologin_session "\$GAMING_SESSION_FILE"
        else
          update_autologin_session "\$DESKTOP_SESSION_FILE"
        fi
        ;;
    esac
    exit 0
    ;;
  *)
    echo "Usage: \$0 {plasma|desktop|gamescope|clear-oneshot|set-boot-mode <gaming|desktop|last>}" >&2
    exit 1
    ;;
esac

# Cleanly stop the display manager and user graphical targets before restarting so
# desktop autostart apps never race ahead of the compositor (prevents DrKonqi crash storm).
systemd-run --quiet --no-block --collect /usr/bin/bash -c '
  run_user_ctl() {
    if [[ -S /run/user/${TARGET_UID}/bus && -x /usr/sbin/runuser ]]; then
      /usr/sbin/runuser -u ${TARGET_USER} -- env XDG_RUNTIME_DIR=/run/user/${TARGET_UID} DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${TARGET_UID}/bus systemctl --user "\$@" 2>/dev/null
    else
      systemctl --user --machine=${TARGET_USER}@.host "\$@" 2>/dev/null
    fi
  }

  pkill -KILL -u ${TARGET_USER} -x gamescope-wl 2>/dev/null || true
  pkill -KILL -u ${TARGET_USER} -x gamescope 2>/dev/null || true
  sleep 0.2
  systemctl stop ${DM_SERVICE}
  for unit in gamescope-session-plus@steam.service plasma-workspace-wayland.target plasma-workspace.target xdg-desktop-autostart.target xdg-desktop-portal.service graphical-session.target graphical-session-pre.target; do
    run_user_ctl stop "\$unit" || true
  done
  run_user_ctl reset-failed || true
  for _ in \$(seq 1 30); do
    st="\$(run_user_ctl is-active graphical-session.target || true)"
    [[ -z "\$st" || "\$st" == "inactive" || "\$st" == "failed" ]] && break
    sleep 0.1
  done
  run_user_ctl unset-environment DISPLAY WAYLAND_DISPLAY XAUTHORITY XDG_SESSION_TYPE XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP XDG_DESKTOP_PORTAL_DIR QT_QPA_PLATFORM GAMESCOPE_WAYLAND_DISPLAY || true
  systemctl start ${DM_SERVICE}
'
EOF
  fi

  chown root:root /usr/local/libexec/steamos-session-helper
  chmod 0755 /usr/local/libexec/steamos-session-helper

  local sudoers_tmp
  sudoers_tmp="$(mktemp)"
  cat <<EOF > "$sudoers_tmp"
${TARGET_USER} ALL=(root) NOPASSWD: /usr/local/libexec/steamos-session-helper plasma, /usr/local/libexec/steamos-session-helper desktop, /usr/local/libexec/steamos-session-helper gamescope, /usr/local/libexec/steamos-session-helper clear-oneshot, /usr/local/libexec/steamos-session-helper set-boot-mode gaming, /usr/local/libexec/steamos-session-helper set-boot-mode desktop, /usr/local/libexec/steamos-session-helper set-boot-mode last
EOF
  visudo -cf "$sudoers_tmp"
  install -m 0440 -o root -g root "$sudoers_tmp" /etc/sudoers.d/steamos-session
  rm -f "$sudoers_tmp"
}

step_5_hooks() {
  echo -e "\n[5/8] Installing steamos-session-select, steamos-update, and os-branch-select hooks..."
  cat <<'EOF' > /usr/local/bin/steamos-session-select
#!/usr/bin/env bash
set -euo pipefail

TARGET="${1:-desktop}"

graceful_steam_shutdown() {
  if pgrep -x steam >/dev/null 2>&1; then
    steam -shutdown || true
    for _ in $(seq 1 30); do
      pgrep -x steam >/dev/null 2>&1 || break
      sleep 0.5
    done
  fi
  # Stop gamescope (process comm is 'gamescope-wl') via SIGKILL BEFORE the display
  # manager tears down kwin_wayland, preventing Wayland-disconnect SIGABRT / DrKonqi
  # crash reports in Desktop Mode.
  if pgrep -u "$USER" -x gamescope-wl >/dev/null 2>&1 || pgrep -u "$USER" -x gamescope >/dev/null 2>&1; then
    pkill -KILL -u "$USER" -x gamescope-wl 2>/dev/null || true
    pkill -KILL -u "$USER" -x gamescope 2>/dev/null || true
    sleep 0.2
  fi
}

case "$TARGET" in
  plasma*|gnome*|desktop)
    trap '' HUP TERM
    graceful_steam_shutdown
    exec sudo -n /usr/local/libexec/steamos-session-helper desktop
    ;;
  gamescope*)
    trap '' HUP TERM
    graceful_steam_shutdown
    exec sudo -n /usr/local/libexec/steamos-session-helper gamescope
    ;;
  *)
    echo "Unknown session target: $TARGET" >&2
    exit 1
    ;;
esac
EOF
  chown root:root /usr/local/bin/steamos-session-select
  chmod 0755 /usr/local/bin/steamos-session-select

  # steamos-update stub (exit 7 = "no OS update available") so GamepadUI's
  # Settings -> System -> "Check for Updates" completes cleanly and checks/applies
  # Steam Client updates for your chosen Steam channel (Stable / Beta / Preview).
  cat <<'EOF' > /usr/local/bin/steamos-update
#!/usr/bin/env bash
# Exit code 7 tells Steam GamepadUI the OS is up to date so it proceeds cleanly
# with Steam Client channel updates (OS updates remain managed by dnf/zypper).
exit 7
EOF
  chown root:root /usr/local/bin/steamos-update
  chmod 0755 /usr/local/bin/steamos-update

  if ! rpm -qf /usr/bin/steamos-polkit-helpers/steamos-update >/dev/null 2>&1; then
    mkdir -p /usr/bin/steamos-polkit-helpers
    cat <<'EOF' > /usr/bin/steamos-polkit-helpers/steamos-update
#!/usr/bin/env bash
exit 7
EOF
    chown root:root /usr/bin/steamos-polkit-helpers/steamos-update
    chmod 0755 /usr/bin/steamos-polkit-helpers/steamos-update
  fi

  # os-branch-select hook so GamepadUI's OS Update Channel shows "Stable" (rel)
  # cleanly instead of ChimeraOS's "No branch script was found..." fallback message.
  # ChimeraOS /usr/bin/steamos-select-branch invokes /usr/lib/os-branch-select while
  # Bazzite uses /usr/libexec/os-branch-select — install both (when not RPM-owned).
  local branch_hook
  for branch_hook in /usr/lib/os-branch-select /usr/libexec/os-branch-select; do
    if ! rpm -qf "$branch_hook" >/dev/null 2>&1; then
      mkdir -p "$(dirname "$branch_hook")"
      cat <<'EOF' > "$branch_hook"
#!/usr/bin/env bash
case "${1:-}" in
  -c|--current|-l|--list) echo "rel" ;;
  *) exit 0 ;;
esac
EOF
      chown root:root "$branch_hook"
      chmod 0755 "$branch_hook"
    fi
  done

  # Replace ChimeraOS's pkexec polkit-helper wrapper (when not RPM-owned) so Steam
  # queries the read-only OS branch cleanly without failing polkit auth.
  if ! rpm -qf /usr/bin/steamos-polkit-helpers/steamos-select-branch >/dev/null 2>&1; then
    mkdir -p /usr/bin/steamos-polkit-helpers
    cat <<'EOF' > /usr/bin/steamos-polkit-helpers/steamos-select-branch
#!/usr/bin/env bash
exec /usr/lib/os-branch-select "$@"
EOF
    chown root:root /usr/bin/steamos-polkit-helpers/steamos-select-branch
    chmod 0755 /usr/bin/steamos-polkit-helpers/steamos-select-branch
  fi

  if [[ ! -x /usr/bin/steamos-select-branch ]]; then
    cat <<'EOF' > /usr/local/bin/steamos-select-branch
#!/usr/bin/env bash
exec /usr/lib/os-branch-select "$@"
EOF
    chown root:root /usr/local/bin/steamos-select-branch
    chmod 0755 /usr/local/bin/steamos-select-branch
  fi
}

install_gnome_quick_settings_extension() {
  local ext_uuid="return-to-gaming-mode@steam-ify"
  local ext_dir="/usr/share/gnome-shell/extensions/${ext_uuid}"
  local versions='"45", "46", "47", "48", "49", "50", "51", "52"'
  local gs_major=""
  if command -v gnome-shell >/dev/null 2>&1; then
    gs_major="$(gnome-shell --version 2>/dev/null | awk '{print $3}' | cut -d. -f1 || true)"
    if [[ "$gs_major" =~ ^[0-9]+$ ]] && [[ "$versions" != *"\"${gs_major}\""* ]]; then
      versions="${versions}, \"${gs_major}\""
    fi
  fi

  mkdir -p "$ext_dir"
  cat <<EOF > "${ext_dir}/metadata.json"
{
  "uuid": "${ext_uuid}",
  "name": "Return to Gaming Mode",
  "description": "Adds a Gaming Mode button and next-reboot session selector (Gaming Mode, Desktop Mode, or Last Entered Session) to the GNOME Quick Settings control menu.",
  "shell-version": [${versions}],
  "version": 2
}
EOF

  cat <<'EOF' > "${ext_dir}/extension.js"
import Atk from 'gi://Atk';
import Gio from 'gi://Gio';
import GObject from 'gi://GObject';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import * as QuickSettings from 'resource:///org/gnome/shell/ui/quickSettings.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const BOOT_MODE_FILE = '/etc/steamos-boot-mode.conf';
const BOOT_MODES = [
    {id: 'gaming',  label: 'Gaming Mode',          subtitle: 'Boot: Gaming Mode',  icon: 'input-gaming-symbolic'},
    {id: 'desktop', label: 'Desktop Mode',         subtitle: 'Boot: Desktop Mode', icon: 'computer-symbolic'},
    {id: 'last',    label: 'Last Entered Session', subtitle: 'Boot: Last Session', icon: 'view-refresh-symbolic'},
];

const GamingModeToggle = GObject.registerClass(
class GamingModeToggle extends QuickSettings.QuickMenuToggle {
    _init() {
        super._init({
            title: 'Gaming Mode',
            subtitle: 'Boot: Gaming Mode',
            iconName: 'input-gaming-symbolic',
            toggleMode: false,
            accessible_role: Atk.Role.PUSH_BUTTON,
            menuButtonAccessibleName: 'Choose next reboot session',
        });

        this._destroyed = false;
        this._modeItems = new Map();
        this._decoder = new TextDecoder('utf-8');

        this.connect('destroy', () => {
            this._destroyed = true;
        });

        this.connect('clicked', () => this._launchGamingMode());

        this.menu.setHeader(
            'input-gaming-symbolic',
            'Next Reboot Session',
            'Choose which session loads after reboot'
        );

        const modeSection = new PopupMenu.PopupMenuSection();
        for (const mode of BOOT_MODES) {
            const item = new PopupMenu.PopupImageMenuItem(mode.label, mode.icon);
            item.connect('activate', () => this._setBootMode(mode.id));
            this._modeItems.set(mode.id, item);
            modeSection.addMenuItem(item);
        }
        this.menu.addMenuItem(modeSection);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        const launchItem = new PopupMenu.PopupImageMenuItem('Switch to Gaming Mode Now', 'input-gaming-symbolic');
        launchItem.connect('activate', () => this._launchGamingMode());
        this.menu.addMenuItem(launchItem);

        this.menuEnabled = true;

        this.menu.connect('open-state-changed', (_menu, isOpen) => {
            if (isOpen)
                this._sync();
        });

        this._sync();
    }

    _readBootMode() {
        try {
            const file = Gio.File.new_for_path(BOOT_MODE_FILE);
            if (!file.query_exists(null))
                return 'gaming';
            const [ok, contents] = file.load_contents(null);
            if (ok) {
                const text = this._decoder.decode(contents);
                const match = text.match(/^\s*BOOT_MODE\s*=\s*(gaming|desktop|last)\s*$/m);
                if (match)
                    return match[1];
            }
        } catch (e) {
            console.error(`Return to Gaming Mode: failed to read ${BOOT_MODE_FILE}: ${e}`);
        }
        return 'gaming';
    }

    _sync(overrideMode = null) {
        if (this._destroyed)
            return;
        const active = overrideMode ?? this._readBootMode();
        for (const [id, item] of this._modeItems) {
            item.setOrnament(id === active
                ? PopupMenu.Ornament.CHECK
                : PopupMenu.Ornament.NONE);
        }
        const entry = BOOT_MODES.find(m => m.id === active) ?? BOOT_MODES[0];
        this.subtitle = entry.subtitle;
    }

    _setBootMode(mode) {
        try {
            const proc = Gio.Subprocess.new(
                ['/usr/bin/sudo', '-n', '/usr/local/libexec/steamos-session-helper', 'set-boot-mode', mode],
                Gio.SubprocessFlags.NONE
            );
            proc.wait_check_async(null, (p, res) => {
                if (this._destroyed)
                    return;
                try {
                    p.wait_check_finish(res);
                    this._sync(mode);
                } catch (e) {
                    console.error(`Return to Gaming Mode: failed to set boot mode '${mode}': ${e}`);
                    this._sync();
                }
            });
        } catch (e) {
            console.error(`Return to Gaming Mode: failed to spawn helper for '${mode}': ${e}`);
            this._sync();
        }
    }

    _launchGamingMode() {
        Main.panel.closeQuickSettings?.();
        try {
            const proc = Gio.Subprocess.new(
                ['/usr/local/bin/steamos-session-select', 'gamescope'],
                Gio.SubprocessFlags.NONE
            );
            proc.wait_async(null, null);
        } catch (e) {
            console.error(`Return to Gaming Mode failed: ${e}`);
        }
    }
});

const GamingModeIndicator = GObject.registerClass(
class GamingModeIndicator extends QuickSettings.SystemIndicator {
    _init() {
        super._init();
        this.quickSettingsItems.push(new GamingModeToggle());
    }
});

export default class ReturnToGamingModeExtension extends Extension {
    enable() {
        this._indicator = new GamingModeIndicator();
        Main.panel.statusArea.quickSettings.addExternalIndicator(this._indicator);
    }

    disable() {
        this._indicator?.quickSettingsItems.forEach(item => item.destroy());
        this._indicator?.destroy();
        this._indicator = null;
    }
}
EOF

  chown -R root:root "$ext_dir"
  chmod 0755 "$ext_dir"
  chmod 0644 "${ext_dir}/metadata.json" "${ext_dir}/extension.js"

  # Enable the extension for TARGET_USER via gsettings & gnome-extensions when a user bus is available
  local bus="/run/user/${TARGET_UID}/bus"
  if [[ -S "$bus" ]] && command -v gsettings >/dev/null 2>&1; then
    local run_as_user=()
    if [[ -x /usr/sbin/runuser ]]; then
      run_as_user=(/usr/sbin/runuser -u "$TARGET_USER" -- env "XDG_RUNTIME_DIR=/run/user/${TARGET_UID}" "DBUS_SESSION_BUS_ADDRESS=unix:path=${bus}")
    else
      run_as_user=(sudo -u "$TARGET_USER" env "XDG_RUNTIME_DIR=/run/user/${TARGET_UID}" "DBUS_SESSION_BUS_ADDRESS=unix:path=${bus}")
    fi

    local cur="" new_val=""
    cur="$("${run_as_user[@]}" gsettings get org.gnome.shell enabled-extensions 2>/dev/null || true)"
    if [[ -n "$cur" && "$cur" != *"'${ext_uuid}'"* ]]; then
      if [[ "$cur" == "@as []" || "$cur" == "[]" ]]; then
        new_val="['${ext_uuid}']"
      else
        new_val="${cur%]}, '${ext_uuid}']"
      fi
      "${run_as_user[@]}" gsettings set org.gnome.shell enabled-extensions "$new_val" 2>/dev/null || true
    fi
    if command -v gnome-extensions >/dev/null 2>&1; then
      "${run_as_user[@]}" gnome-extensions enable "$ext_uuid" 2>/dev/null || true
    fi
    local ext_disabled=""
    ext_disabled="$("${run_as_user[@]}" gsettings get org.gnome.shell disable-user-extensions 2>/dev/null || true)"
    if [[ "$ext_disabled" == "true" ]]; then
      echo ">>> Note: GNOME extensions are currently disabled for ${TARGET_USER}; enable extensions in GNOME Extensions app to see 'Gaming Mode' in Quick Settings."
    fi
  else
    echo ">>> Note: No active user D-Bus session found; after logging into GNOME, enable the Quick Settings button with:"
    echo "    gnome-extensions enable ${ext_uuid}"
  fi

  echo ">>> Installed GNOME Quick Settings 'Gaming Mode' button (${ext_dir})."
  echo "    (If GNOME is already running, log out/in or reboot once for GNOME Shell to load the new extension.)"
}

remove_gnome_quick_settings_extension() {
  local ext_uuid="return-to-gaming-mode@steam-ify"
  local ext_dir="/usr/share/gnome-shell/extensions/${ext_uuid}"
  local bus="/run/user/${TARGET_UID}/bus"
  if [[ -S "$bus" ]]; then
    local run_as_user=()
    if [[ -x /usr/sbin/runuser ]]; then
      run_as_user=(/usr/sbin/runuser -u "$TARGET_USER" -- env "XDG_RUNTIME_DIR=/run/user/${TARGET_UID}" "DBUS_SESSION_BUS_ADDRESS=unix:path=${bus}")
    else
      run_as_user=(sudo -u "$TARGET_USER" env "XDG_RUNTIME_DIR=/run/user/${TARGET_UID}" "DBUS_SESSION_BUS_ADDRESS=unix:path=${bus}")
    fi
    if command -v gnome-extensions >/dev/null 2>&1; then
      "${run_as_user[@]}" gnome-extensions disable "$ext_uuid" 2>/dev/null || true
    fi
  fi
  rm -rf "$ext_dir"
  echo ">>> Removed GNOME Quick Settings extension (${ext_dir})."
}

install_kde_plasma_tray_extension() {
  local applet_id="me.steamify.gamingmode"
  local applet_dir="/usr/share/plasma/plasmoids/${applet_id}"

  mkdir -p "${applet_dir}/contents/ui"

  cat <<'EOF' > "${applet_dir}/metadata.json"
{
  "KPackageStructure": "Plasma/Applet",
  "KPlugin": {
    "Authors": [
      {
        "Name": "Steam-ify"
      }
    ],
    "Category": "System Information",
    "Description": "Taskbar indicator icon to switch to Steam Gaming Mode and choose the next-reboot session (Gaming Mode, Desktop Mode, or Last Entered Session).",
    "EnabledByDefault": true,
    "Icon": "input-gaming",
    "Id": "me.steamify.gamingmode",
    "License": "MITNC-1.0",
    "Name": "Gaming Mode",
    "Version": "1.1"
  },
  "X-Plasma-API-Minimum-Version": "6.0",
  "X-Plasma-NotificationArea": "true",
  "X-Plasma-NotificationAreaCategory": "SystemServices"
}
EOF

  cat <<'EOF' > "${applet_dir}/contents/ui/main.qml"
import QtQuick
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.components as PlasmaComponents3
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.extras as PlasmaExtras
import org.kde.plasma.plasma5support as Plasma5Support
import org.kde.plasma.plasmoid

PlasmoidItem {
    id: root

    property string bootMode: "gaming"
    readonly property string readBootModeCmd: "cat /etc/steamos-boot-mode.conf 2>/dev/null || echo BOOT_MODE=gaming"
    readonly property string helperPrefix: "/usr/bin/sudo -n /usr/local/libexec/steamos-session-helper set-boot-mode "

    Plasmoid.icon: "input-gaming-symbolic"
    Plasmoid.status: PlasmaCore.Types.ActiveStatus

    toolTipMainText: "Gaming Mode"
    toolTipSubText: "Next reboot: " + bootModeLabel(bootMode)

    function bootModeLabel(mode) {
        if (mode === "desktop") return "Desktop Mode";
        if (mode === "last") return "Last Entered Session";
        return "Gaming Mode";
    }

    function refreshBootMode() {
        executable.exec(readBootModeCmd);
    }

    function setBootMode(mode) {
        executable.exec(helperPrefix + mode);
    }

    function launchGamingMode() {
        root.expanded = false;
        executable.exec("nohup /usr/local/bin/steamos-session-select gamescope >/dev/null 2>&1 &");
    }

    Plasma5Support.DataSource {
        id: executable
        engine: "executable"
        connectedSources: []

        onNewData: function(source, data) {
            var stdout = data["stdout"] || "";
            var exitCode = data["exit code"];
            disconnectSource(source);

            if (source === root.readBootModeCmd) {
                var match = stdout.match(/^\s*BOOT_MODE\s*=\s*(gaming|desktop|last)\s*$/m);
                root.bootMode = match ? match[1] : "gaming";
            } else if (source.indexOf(root.helperPrefix) === 0) {
                if (exitCode === 0) {
                    var applied = source.substring(root.helperPrefix.length).trim();
                    if (applied === "gaming" || applied === "desktop" || applied === "last") {
                        root.bootMode = applied;
                    }
                } else {
                    root.refreshBootMode();
                }
            }
        }

        function exec(cmd) {
            disconnectSource(cmd);
            connectSource(cmd);
        }
    }

    Component.onCompleted: refreshBootMode()
    onExpandedChanged: {
        if (expanded) {
            refreshBootMode();
        }
    }

    compactRepresentation: MouseArea {
        id: compactRoot
        hoverEnabled: true
        acceptedButtons: Qt.LeftButton | Qt.MiddleButton

        onClicked: function(mouse) {
            if (mouse.button === Qt.MiddleButton) {
                root.launchGamingMode();
            } else {
                root.expanded = !root.expanded;
            }
        }

        Kirigami.Icon {
            anchors.fill: parent
            source: "input-gaming-symbolic"
            fallback: "input-gaming"
            active: compactRoot.containsMouse || root.expanded
        }
    }

    fullRepresentation: PlasmaExtras.Representation {
        id: fullRep
        readonly property bool inSystemTray: Boolean(Plasmoid.containmentDisplayHints & PlasmaCore.Types.ContainmentDrawsPlasmoidHeading)

        Layout.minimumWidth: Kirigami.Units.gridUnit * 16
        Layout.preferredWidth: Kirigami.Units.gridUnit * 18
        Layout.minimumHeight: contentColumn.implicitHeight
            + (header && header.visible ? header.implicitHeight : 0)
            + (footer && footer.visible ? footer.implicitHeight : 0)
            + Kirigami.Units.largeSpacing * 2
        Layout.preferredHeight: Layout.minimumHeight

        collapseMarginsHint: true

        header: PlasmaExtras.PlasmoidHeading {
            visible: !fullRep.inSystemTray

            contentItem: RowLayout {
                spacing: Kirigami.Units.smallSpacing

                Kirigami.Icon {
                    source: "input-gaming-symbolic"
                    fallback: "input-gaming"
                    Layout.preferredWidth: Kirigami.Units.iconSizes.smallMedium
                    Layout.preferredHeight: Kirigami.Units.iconSizes.smallMedium
                }

                Kirigami.Heading {
                    level: 4
                    text: "Gaming Mode"
                    Layout.fillWidth: true
                }
            }
        }

        footer: PlasmaExtras.PlasmoidHeading {
            position: PlasmaExtras.PlasmoidHeading.Footer

            contentItem: RowLayout {
                spacing: Kirigami.Units.smallSpacing

                Kirigami.Icon {
                    source: "help-about-symbolic"
                    fallback: "help-about"
                    opacity: 0.65
                    Layout.preferredWidth: Kirigami.Units.iconSizes.small
                    Layout.preferredHeight: Kirigami.Units.iconSizes.small
                }

                PlasmaComponents3.Label {
                    text: "Middle-click tray icon to switch immediately"
                    font: Kirigami.Theme.smallFont
                    opacity: 0.65
                    elide: Text.ElideRight
                    Layout.fillWidth: true
                }
            }
        }

        contentItem: Item {
            ColumnLayout {
                id: contentColumn
                anchors {
                    fill: parent
                    margins: Kirigami.Units.largeSpacing
                }
                spacing: Kirigami.Units.largeSpacing

                PlasmaComponents3.ItemDelegate {
                    id: launchButton
                    Layout.fillWidth: true
                    topInset: 0
                    bottomInset: 0
                    leftInset: 0
                    rightInset: 0
                    topPadding: Kirigami.Units.largeSpacing
                    bottomPadding: Kirigami.Units.largeSpacing
                    leftPadding: Kirigami.Units.largeSpacing
                    rightPadding: Kirigami.Units.largeSpacing
                    hoverEnabled: true
                    onClicked: root.launchGamingMode()

                    background: Rectangle {
                        radius: Kirigami.Units.smallSpacing
                        color: launchButton.down
                            ? Qt.alpha(Kirigami.Theme.highlightColor, 0.38)
                            : (launchButton.hovered || launchButton.activeFocus
                                ? Qt.alpha(Kirigami.Theme.highlightColor, 0.28)
                                : Qt.alpha(Kirigami.Theme.highlightColor, 0.16))
                        border.width: 1
                        border.color: launchButton.hovered || launchButton.activeFocus
                            ? Kirigami.Theme.highlightColor
                            : Qt.alpha(Kirigami.Theme.highlightColor, 0.55)

                        Behavior on color {
                            ColorAnimation { duration: Kirigami.Units.shortDuration }
                        }
                        Behavior on border.color {
                            ColorAnimation { duration: Kirigami.Units.shortDuration }
                        }
                    }

                    contentItem: RowLayout {
                        spacing: Kirigami.Units.largeSpacing

                        Kirigami.Icon {
                            source: "input-gaming-symbolic"
                            fallback: "input-gaming"
                            Layout.preferredWidth: Kirigami.Units.iconSizes.medium
                            Layout.preferredHeight: Kirigami.Units.iconSizes.medium
                            Layout.alignment: Qt.AlignVCenter
                        }

                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 2

                            PlasmaComponents3.Label {
                                text: "Switch to Gaming Mode Now"
                                font.bold: true
                                elide: Text.ElideRight
                                Layout.fillWidth: true
                            }

                            PlasmaComponents3.Label {
                                text: "Launch Steam Gamescope immediately"
                                font: Kirigami.Theme.smallFont
                                opacity: 0.75
                                elide: Text.ElideRight
                                Layout.fillWidth: true
                            }
                        }

                        Kirigami.Icon {
                            source: "go-next-symbolic"
                            fallback: "go-next"
                            opacity: launchButton.hovered ? 1.0 : 0.7
                            Layout.preferredWidth: Kirigami.Units.iconSizes.small
                            Layout.preferredHeight: Kirigami.Units.iconSizes.small
                            Layout.alignment: Qt.AlignVCenter
                        }
                    }
                }

                Kirigami.Separator {
                    Layout.fillWidth: true
                }

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing

                    ColumnLayout {
                        Layout.fillWidth: true
                        Layout.leftMargin: Kirigami.Units.smallSpacing
                        Layout.rightMargin: Kirigami.Units.smallSpacing
                        spacing: 2

                        Kirigami.Heading {
                            level: 5
                            text: "Next Reboot Session"
                            Layout.fillWidth: true
                        }

                        PlasmaComponents3.Label {
                            text: "Session loaded automatically on next boot"
                            font: Kirigami.Theme.smallFont
                            opacity: 0.65
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                        }
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: Kirigami.Units.smallSpacing

                        Repeater {
                            model: [
                                {
                                    id: "gaming",
                                    label: "Gaming Mode",
                                    description: "Boot directly into Steam Gamescope",
                                    icon: "input-gaming-symbolic",
                                    fallback: "input-gaming"
                                },
                                {
                                    id: "desktop",
                                    label: "Desktop Mode",
                                    description: "Boot directly into KDE Plasma desktop",
                                    icon: "computer-symbolic",
                                    fallback: "computer"
                                },
                                {
                                    id: "last",
                                    label: "Last Entered Session",
                                    description: "Remember whichever session you used last",
                                    icon: "view-refresh-symbolic",
                                    fallback: "view-refresh"
                                }
                            ]

                            delegate: PlasmaComponents3.ItemDelegate {
                                id: modeItem
                                required property var modelData
                                readonly property bool isSelected: root.bootMode === modelData.id

                                Layout.fillWidth: true
                                topInset: 0
                                bottomInset: 0
                                leftInset: 0
                                rightInset: 0
                                topPadding: Kirigami.Units.smallSpacing * 1.5
                                bottomPadding: Kirigami.Units.smallSpacing * 1.5
                                leftPadding: Kirigami.Units.largeSpacing
                                rightPadding: Kirigami.Units.largeSpacing
                                hoverEnabled: true
                                onClicked: root.setBootMode(modelData.id)

                                background: Rectangle {
                                    radius: Kirigami.Units.smallSpacing
                                    color: modeItem.isSelected
                                        ? Qt.alpha(Kirigami.Theme.highlightColor, modeItem.hovered ? 0.28 : 0.20)
                                        : (modeItem.down
                                            ? Qt.alpha(Kirigami.Theme.highlightColor, 0.22)
                                            : (modeItem.hovered
                                                ? Qt.alpha(Kirigami.Theme.textColor, 0.08)
                                                : "transparent"))
                                    border.width: 1
                                    border.color: modeItem.isSelected
                                        ? Kirigami.Theme.highlightColor
                                        : (modeItem.hovered
                                            ? Qt.alpha(Kirigami.Theme.textColor, 0.14)
                                            : "transparent")

                                    Behavior on color {
                                        ColorAnimation { duration: Kirigami.Units.shortDuration }
                                    }
                                    Behavior on border.color {
                                        ColorAnimation { duration: Kirigami.Units.shortDuration }
                                    }
                                }

                                contentItem: RowLayout {
                                    spacing: Kirigami.Units.largeSpacing

                                    Kirigami.Icon {
                                        source: modeItem.modelData.icon
                                        fallback: modeItem.modelData.fallback
                                        Layout.preferredWidth: Kirigami.Units.iconSizes.smallMedium
                                        Layout.preferredHeight: Kirigami.Units.iconSizes.smallMedium
                                        Layout.alignment: Qt.AlignVCenter
                                    }

                                    ColumnLayout {
                                        Layout.fillWidth: true
                                        spacing: 1

                                        PlasmaComponents3.Label {
                                            text: modeItem.modelData.label
                                            font.bold: modeItem.isSelected
                                            elide: Text.ElideRight
                                            Layout.fillWidth: true
                                        }

                                        PlasmaComponents3.Label {
                                            text: modeItem.modelData.description
                                            font: Kirigami.Theme.smallFont
                                            opacity: 0.70
                                            elide: Text.ElideRight
                                            Layout.fillWidth: true
                                        }
                                    }

                                    Kirigami.Icon {
                                        source: "checkmark"
                                        opacity: modeItem.isSelected ? 1.0 : 0.0
                                        Layout.preferredWidth: Kirigami.Units.iconSizes.small
                                        Layout.preferredHeight: Kirigami.Units.iconSizes.small
                                        Layout.alignment: Qt.AlignVCenter

                                        Behavior on opacity {
                                            NumberAnimation { duration: Kirigami.Units.shortDuration }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                Item {
                    Layout.fillHeight: true
                }
            }
        }
    }
}
EOF

  chown -R root:root "$applet_dir"
  chmod 0755 "$applet_dir" "${applet_dir}/contents" "${applet_dir}/contents/ui"
  chmod 0644 "${applet_dir}/metadata.json" "${applet_dir}/contents/ui/main.qml"
  safe_restorecon -RFv "$applet_dir"

  echo ">>> Installed KDE Plasma 6 taskbar indicator applet (${applet_dir})."
  echo "    (Left-click opens Switch to Gaming Mode + Next Reboot Session selector; middle-click switches immediately.)"
  echo "    (If KDE Plasma is already running, log out/in or reboot once for the System Tray indicator icon to appear.)"
}

remove_kde_plasma_tray_extension() {
  local applet_id="me.steamify.gamingmode"
  local applet_dir="/usr/share/plasma/plasmoids/${applet_id}"
  rm -rf "$applet_dir"
  local appletsrc="${USER_HOME}/.config/plasma-org.kde.plasma.desktop-appletsrc"
  if [[ -f "$appletsrc" ]] && grep -q "$applet_id" "$appletsrc" 2>/dev/null; then
    sed -i -E "s/,?${applet_id}//g; s/=,+/=/g" "$appletsrc"
    chown "${TARGET_USER}:${TARGET_USER}" "$appletsrc" 2>/dev/null || true
  fi
  echo ">>> Removed KDE Plasma taskbar indicator applet (${applet_dir})."
}

read_boot_mode() {
  local bm="gaming"
  if [[ -f /etc/steamos-boot-mode.conf ]]; then
    local val
    val="$(grep -m1 '^BOOT_MODE=' /etc/steamos-boot-mode.conf 2>/dev/null | cut -d= -f2 | tr -d '[:space:]' || true)"
    case "$val" in
      gaming|desktop|last) bm="$val" ;;
    esac
  fi
  printf '%s\n' "$bm"
}

boot_mode_label() {
  case "$1" in
    gaming)  echo "Gaming Mode (Steam Gamescope)" ;;
    desktop) echo "Desktop Mode (${DE_TYPE^^})" ;;
    last)    echo "Return to last entered session" ;;
    *)       echo "Gaming Mode (Steam Gamescope)" ;;
  esac
}

configure_boot_mode() {
  local current_bm default_choice="1"
  current_bm="$(read_boot_mode)"
  case "$current_bm" in
    gaming)  default_choice="1" ;;
    desktop) default_choice="2" ;;
    last)    default_choice="3" ;;
  esac

  echo ""
  echo ">>> Choose which session to boot into on next reboot:"
  if [[ -f /etc/steamos-boot-mode.conf ]]; then
    echo "    (Currently configured: $(boot_mode_label "$current_bm"))"
  fi
  echo "  [1] Gaming Mode (default — always boot into Steam Gamescope)"
  echo "  [2] Desktop Mode (always boot into ${DE_TYPE^^} desktop; Gaming Mode is oneshot)"
  echo "  [3] Return to last entered session (remember Desktop or Gaming Mode across reboots)"
  echo "      Note: On a 1st-time install, the first reboot boots into Gamescope first;"
  echo "      session remembrance takes effect after that first reboot."
  read -rp "Choose [1-3] (default ${default_choice}): " BOOT_MODE_CHOICE
  BOOT_MODE_CHOICE="${BOOT_MODE_CHOICE:-$default_choice}"

  local chosen_bm="gaming"
  case "$BOOT_MODE_CHOICE" in
    2) chosen_bm="desktop" ;;
    3) chosen_bm="last" ;;
    *) chosen_bm="gaming" ;;
  esac

  cat <<EOF > /etc/steamos-boot-mode.conf
# Steam-ify next-reboot session policy (managed by 02-steam-ify.sh)
# Allowed values: gaming | desktop | last
BOOT_MODE=${chosen_bm}
EOF
  chmod 0644 /etc/steamos-boot-mode.conf
  chown root:root /etc/steamos-boot-mode.conf
  safe_restorecon -Fv /etc/steamos-boot-mode.conf

  # Immediately sync existing DM session target so changes via --repair take effect
  if [[ "$DM_TYPE" == "gdm" ]]; then
    local target_gdm_sess=""
    case "$chosen_bm" in
      gaming)  target_gdm_sess="$GAMING_SESSION_NAME" ;;
      desktop) target_gdm_sess="$DESKTOP_SESSION_NAME" ;;
      last)    target_gdm_sess="" ;;
    esac
    if [[ -n "$target_gdm_sess" ]]; then
      if ! busctl call org.freedesktop.Accounts "/org/freedesktop/Accounts/User${TARGET_UID}" org.freedesktop.Accounts.User SetSession s "$target_gdm_sess" >/dev/null 2>&1; then
        local acct="/var/lib/AccountsService/users/${TARGET_USER}"
        mkdir -p /var/lib/AccountsService/users
        if [[ -f "$acct" ]] && grep -q '^Session=' "$acct"; then
          sed -i "s/^Session=.*/Session=${target_gdm_sess}/" "$acct"
        else
          printf '[User]\nSession=%s\nSystemAccount=false\n' "$target_gdm_sess" > "$acct"
        fi
        chmod 0644 "$acct"
        safe_restorecon -Fv "$acct"
      fi
    fi
  else
    local autologin_conf="${DM_CONF_DIR}/zz-steamos-autologin.conf"
    if [[ -f "$autologin_conf" ]]; then
      case "$chosen_bm" in
        gaming)
          sed -i "s|^Session=.*|Session=${GAMING_SESSION_FILE}|" "$autologin_conf"
          safe_restorecon -Fv "$autologin_conf"
          ;;
        desktop)
          sed -i "s|^Session=.*|Session=${DESKTOP_SESSION_FILE}|" "$autologin_conf"
          safe_restorecon -Fv "$autologin_conf"
          ;;
        last)
          : # Keep whichever session is already recorded in zz-steamos-autologin.conf
          ;;
      esac
    fi
  fi

  echo ">>> Next-reboot session policy set to: $(boot_mode_label "$chosen_bm") (/etc/steamos-boot-mode.conf)"
}

step_6_boot_and_shortcuts() {
  echo -e "\n[6/8] Setting up reboot policy, autostart cleanup & Return to Gaming Mode launcher..."
  configure_boot_mode

  if [[ "$DM_TYPE" == "gdm" ]]; then
    rm -f /etc/tmpfiles.d/steamos-oneshot.conf
    cat <<'EOF' > /etc/systemd/system/steamos-gdm-reset.service
[Unit]
Description=Apply Steam-ify boot session policy (gaming/desktop/last) before GDM
After=accounts-daemon.service
Before=gdm.service

[Service]
Type=oneshot
ExecStart=/usr/local/libexec/steamos-session-helper clear-oneshot

[Install]
WantedBy=graphical.target
EOF
    chmod 0644 /etc/systemd/system/steamos-gdm-reset.service
    systemctl daemon-reload
    systemctl enable steamos-gdm-reset.service
  else
    cat <<EOF > /etc/tmpfiles.d/steamos-oneshot.conf
r ${DM_CONF_DIR}/zzz-oneshot-session.conf
EOF
    chmod 0644 /etc/tmpfiles.d/steamos-oneshot.conf
    chown root:root /etc/tmpfiles.d/steamos-oneshot.conf

    if [[ -n "$STALE_DM_CONF_DIR" && -d "$STALE_DM_CONF_DIR" ]]; then
      rm -f "${STALE_DM_CONF_DIR}/zz-steamos-autologin.conf" "${STALE_DM_CONF_DIR}/zzz-oneshot-session.conf"
      rmdir "$STALE_DM_CONF_DIR" 2>/dev/null || true
    fi
  fi

  local autostart_dir="${USER_HOME}/.config/autostart"
  local apps_dir="${USER_HOME}/.local/share/applications"
  mkdir -p "$autostart_dir" "$apps_dir"

  cat <<'EOF' > "${autostart_dir}/clear-steamos-oneshot.desktop"
[Desktop Entry]
Name=Clear SteamOS Oneshot Session
Exec=sudo -n /usr/local/libexec/steamos-session-helper clear-oneshot
Type=Application
X-GNOME-Autostart-enabled=true
EOF
  chmod 0644 "${autostart_dir}/clear-steamos-oneshot.desktop"

  cat <<'EOF' > "${apps_dir}/return-to-gaming-mode.desktop"
[Desktop Entry]
Name=Return to Gaming Mode
Comment=Switch back to Steam Gamescope session
Exec=/usr/local/bin/steamos-session-select gamescope
Icon=steam
Terminal=false
Type=Application
Categories=Game;System;
EOF
  chmod 0644 "${apps_dir}/return-to-gaming-mode.desktop"

  if [[ "$DE_TYPE" == "kde" ]]; then
    local desktop_dir="${USER_HOME}/Desktop"
    mkdir -p "$desktop_dir"
    cp "${apps_dir}/return-to-gaming-mode.desktop" "${desktop_dir}/return-to-gaming-mode.desktop"
    chmod 0755 "${desktop_dir}/return-to-gaming-mode.desktop"
    chown "${TARGET_USER}:${TARGET_USER}" "${desktop_dir}/return-to-gaming-mode.desktop"

    echo ""
    echo ">>> Optional: KDE Plasma 6 Taskbar Indicator Applet (me.steamify.gamingmode)"
    echo "    Adds a Gaming Mode indicator icon to the KDE taskbar System Tray with a popup to"
    echo "    switch to Gaming Mode now or choose the Next Reboot Session (Gaming / Desktop / Last)."
    echo "    (If skipped, you can still use the 'Return to Gaming Mode' desktop/menu shortcut.)"
    read -rp "Install the custom KDE Plasma taskbar indicator applet? [Y/n]: " INSTALL_KDE_EXT
    INSTALL_KDE_EXT="${INSTALL_KDE_EXT:-y}"
    if [[ "${INSTALL_KDE_EXT,,}" == "y" ]]; then
      install_kde_plasma_tray_extension
    else
      if [[ -d /usr/share/plasma/plasmoids/me.steamify.gamingmode ]]; then
        read -rp "Remove the previously installed KDE Plasma taskbar indicator applet? [y/N]: " REMOVE_KDE_EXT
        if [[ "${REMOVE_KDE_EXT,,}" == "y" ]]; then
          remove_kde_plasma_tray_extension
        else
          echo ">>> Keeping existing KDE Plasma taskbar indicator applet as-is."
        fi
      else
        echo ">>> Skipping KDE Plasma taskbar indicator applet (use the 'Return to Gaming Mode' shortcut)."
      fi
    fi
  elif [[ "$DE_TYPE" == "gnome" ]]; then
    echo ""
    echo ">>> Optional: GNOME Quick Settings 'Gaming Mode' extension (return-to-gaming-mode@steam-ify)"
    echo "    Adds a Gaming Mode button + Next Reboot Session submenu (Gaming / Desktop / Last)"
    echo "    to the top-right GNOME Quick Settings control menu."
    echo "    (If skipped, you can still use the 'Return to Gaming Mode' app icon in the GNOME App Grid.)"
    read -rp "Install the custom GNOME Quick Settings extension? [Y/n]: " INSTALL_GNOME_EXT
    INSTALL_GNOME_EXT="${INSTALL_GNOME_EXT:-y}"
    if [[ "${INSTALL_GNOME_EXT,,}" == "y" ]]; then
      install_gnome_quick_settings_extension
    else
      if [[ -d /usr/share/gnome-shell/extensions/return-to-gaming-mode@steam-ify ]]; then
        read -rp "Remove the previously installed GNOME Quick Settings extension? [y/N]: " REMOVE_GNOME_EXT
        if [[ "${REMOVE_GNOME_EXT,,}" == "y" ]]; then
          remove_gnome_quick_settings_extension
        else
          echo ">>> Keeping existing GNOME Quick Settings extension as-is."
        fi
      else
        echo ">>> Skipping GNOME Quick Settings extension (use the 'Return to Gaming Mode' app icon in App Grid)."
      fi
    fi
  fi

  chown -R "${TARGET_USER}:${TARGET_USER}" "$autostart_dir" "$apps_dir"
  configure_startup_movie
}

set_steam_startup_movie_vdf() {
  local config_vdf="$1"
  local local_path="$2"

  if [[ ! -f "$config_vdf" ]]; then
    return 2
  fi

  if pgrep -x steam >/dev/null 2>&1; then
    echo ">>> Steam is currently running (it would overwrite config.vdf on exit)."
    read -rp "Close Steam cleanly now so the startup movie setting is saved? [Y/n]: " CLOSE_STEAM
    CLOSE_STEAM="${CLOSE_STEAM:-y}"
    if [[ "${CLOSE_STEAM,,}" == "y" ]]; then
      sudo -u "$TARGET_USER" steam -shutdown >/dev/null 2>&1 || true
      for _ in $(seq 1 20); do
        pgrep -x steam >/dev/null 2>&1 || break
        sleep 0.5
      done
    else
      echo ">>> Skipping config.vdf edit while Steam is running."
      echo "    Select your movie manually in Gaming Mode: Settings -> Customization -> Startup Movie."
      return 3
    fi
  fi

  backup_path "$config_vdf"

  if command -v python3 >/dev/null 2>&1; then
    if python3 - "$config_vdf" "$local_path" <<'PYEOF'
import re, sys

cfg_path, local_path = sys.argv[1], sys.argv[2]
with open(cfg_path, "r", encoding="utf-8", errors="replace") as f:
    text = f.read()

orig_balance = text.count("{") - text.count("}")

sm_pat = re.compile(r'("StartupMovie"\s*\{)([^}]*)(\})', re.DOTALL)
m = sm_pat.search(text)
if m:
    body = m.group(2)
    if re.search(r'"MovieID"\s*"[^"]*"', body):
        body = re.sub(r'("MovieID"\s*)"[^"]*"', r'\g<1>"0"', body, count=1)
    else:
        body = f'\n\t\t\t"MovieID"\t\t"0"{body}'
    if re.search(r'"LocalPath"\s*"[^"]*"', body):
        body = re.sub(r'("LocalPath"\s*)"[^"]*"', lambda x: x.group(1) + f'"{local_path}"', body, count=1)
    else:
        body = f'{body.rstrip()}\n\t\t\t"LocalPath"\t\t"{local_path}"\n\t\t'
    new_text = text[:m.start()] + m.group(1) + body + m.group(3) + text[m.end():]
else:
    cust_pat = re.compile(r'("Customization"\s*\{)', re.DOTALL)
    cm = cust_pat.search(text)
    block = f'\n\t\t"StartupMovie"\n\t\t{{\n\t\t\t"MovieID"\t\t"0"\n\t\t\t"LocalPath"\t\t"{local_path}"\n\t\t}}'
    if cm:
        new_text = text[:cm.end()] + block + text[cm.end():]
    else:
        idx = text.rfind("}")
        if idx == -1:
            sys.exit(3)
        full_block = f'\t"Customization"\n\t{{{block}\n\t}}\n'
        new_text = text[:idx] + full_block + text[idx:]

if (new_text.count("{") - new_text.count("}")) != orig_balance:
    sys.exit(4)

with open(cfg_path + ".tmp", "w", encoding="utf-8") as f:
    f.write(new_text)
PYEOF
    then
      mv -f "${config_vdf}.tmp" "$config_vdf"
      chown "${TARGET_USER}:${TARGET_USER}" "$config_vdf"
      chmod 0644 "$config_vdf"
      return 0
    else
      rm -f "${config_vdf}.tmp"
      return 1
    fi
  fi
  return 1
}

configure_startup_movie() {
  local steam_dir="${USER_HOME}/.local/share/Steam"
  local config_vdf="${steam_dir}/config/config.vdf"
  local movies_dir="${steam_dir}/config/uioverrides/movies"

  echo ""
  echo ">>> Optional: Customize Steam Gaming Mode Startup Movie"
  echo "    (Uses ${movies_dir} + Steam config.vdf — survives Steam updates)"
  echo "  [1] Keep current / Steam default startup movie (Skip)"
  echo "  [2] Install & apply a custom .webm movie (match your monitor aspect ratio, e.g. 16:9 1080p)"
  echo "  [3] Restore Steam default startup movie (clear custom override)"
  read -rp "Choose [1-3] (default 1): " MOVIE_CHOICE
  MOVIE_CHOICE="${MOVIE_CHOICE:-1}"

  case "$MOVIE_CHOICE" in
    1)
      echo ">>> Keeping current Steam startup movie."
      ;;
    2)
      echo "Tip: Grab 16:9 / monitor-matched .webm boot videos from https://steamdeckrepo.com/"
      read -rp "Enter path to your .webm file (e.g. ~/Downloads/steam_machine.webm): " CUSTOM_MOVIE
      # Strip surrounding quotes (e.g. from terminal drag-and-drop) & expand leading ~/
      CUSTOM_MOVIE="${CUSTOM_MOVIE#\"}"
      CUSTOM_MOVIE="${CUSTOM_MOVIE%\"}"
      CUSTOM_MOVIE="${CUSTOM_MOVIE#\'}"
      CUSTOM_MOVIE="${CUSTOM_MOVIE%\'}"
      if [[ "$CUSTOM_MOVIE" == "~/"* ]]; then
        CUSTOM_MOVIE="${USER_HOME}/${CUSTOM_MOVIE#~/}"
      fi

      if [[ -z "$CUSTOM_MOVIE" || ! -f "$CUSTOM_MOVIE" ]]; then
        echo "WARNING: File not found ('${CUSTOM_MOVIE}'); skipping startup movie setup." >&2
        return 0
      fi

      if [[ "${CUSTOM_MOVIE,,}" != *.webm ]]; then
        echo "WARNING: '${CUSTOM_MOVIE}' does not end in .webm (Steam requires VP8/VP9 .webm format)." >&2
        read -rp "Install anyway? [y/N]: " FORCE_MOVIE
        [[ "${FORCE_MOVIE,,}" == "y" ]] || return 0
      fi

      local base_name
      base_name="$(basename "$CUSTOM_MOVIE")"
      backup_path "$movies_dir"
      mkdir -p "$movies_dir"
      cp -f "$CUSTOM_MOVIE" "${movies_dir}/${base_name}"
      chmod 0644 "${movies_dir}/${base_name}"
      chown -R "${TARGET_USER}:${TARGET_USER}" "${steam_dir}/config/uioverrides"

      local vdf_path="/uioverrides/movies/${base_name}"
      if set_steam_startup_movie_vdf "$config_vdf" "$vdf_path"; then
        echo ">>> Installed and applied '${base_name}' (${vdf_path}) in Steam config.vdf!"
      else
        echo ">>> Copied '${base_name}' to ${movies_dir}."
        echo "    Log into Steam and select it under: Settings -> Customization -> Startup Movie."
      fi
      ;;
    3)
      backup_path "$movies_dir"
      if set_steam_startup_movie_vdf "$config_vdf" ""; then
        echo ">>> Reset StartupMovie in Steam config.vdf back to Steam default."
      fi
      if [[ -d "$movies_dir" ]] && compgen -G "${movies_dir}/*" >/dev/null 2>&1; then
        read -rp "Also delete custom movie files inside ${movies_dir}? [y/N]: " DEL_MOVIES
        if [[ "${DEL_MOVIES,,}" == "y" ]]; then
          rm -fv "${movies_dir}"/*.webm "${movies_dir}"/*.jpg 2>/dev/null || true
        fi
      fi
      echo ">>> Restored Steam default startup movie."
      ;;
    *)
      echo ">>> Skipping startup movie setup."
      ;;
  esac
}

detect_bootloader() {
  local loader_type=""
  if [[ -f /etc/sysconfig/bootloader ]]; then
    loader_type="$(grep -m1 '^LOADER_TYPE=' /etc/sysconfig/bootloader 2>/dev/null | cut -d= -f2 | tr -d '"'\''[:space:]' || true)"
    case "$loader_type" in
      systemd-boot) echo "systemd-boot"; return 0 ;;
      grub2-bls)    echo "grub2-bls"; return 0 ;;
      grub|grub2|grub2-efi) echo "grub2"; return 0 ;;
    esac
  fi
  if command -v bootctl >/dev/null 2>&1 && bootctl is-installed >/dev/null 2>&1; then
    echo "systemd-boot"
    return 0
  fi
  if [[ ! -d /boot/grub2 ]] && [[ -f /boot/efi/loader/loader.conf || -f /efi/loader/loader.conf || -f /boot/loader/loader.conf ]]; then
    echo "systemd-boot"
    return 0
  fi
  if command -v grub2-editenv >/dev/null 2>&1 && [[ -d /boot/grub2 || -f /boot/grub2/grubenv ]]; then
    echo "grub2"
    return 0
  fi
  echo "unknown"
}

hide_bootloader_menu() {
  local bl esp_path loader_conf
  bl="$(detect_bootloader)"
  case "$bl" in
    systemd-boot)
      if command -v sdbootutil >/dev/null 2>&1 && sdbootutil set-timeout menu-hidden >/dev/null 2>&1; then
        echo ">>> Hidden systemd-boot menu on startup via sdbootutil (timeout=menu-hidden; hold Space at boot to show)."
        return 0
      fi
      if command -v bootctl >/dev/null 2>&1 && bootctl set-timeout menu-hidden >/dev/null 2>&1; then
        echo ">>> Hidden systemd-boot menu on startup via bootctl (timeout=menu-hidden; hold Space at boot to show)."
        return 0
      fi
      # Fallback when EFI variables are read-only or unavailable: edit loader.conf directly
      esp_path=""
      if command -v bootctl >/dev/null 2>&1; then
        esp_path="$(bootctl --print-esp-path 2>/dev/null || true)"
      fi
      loader_conf=""
      for cand in "${esp_path:+${esp_path}/loader/loader.conf}" /boot/efi/loader/loader.conf /efi/loader/loader.conf /boot/loader/loader.conf; do
        if [[ -n "$cand" && -f "$cand" ]]; then
          loader_conf="$cand"
          break
        fi
      done
      if [[ -n "$loader_conf" ]]; then
        backup_path "$loader_conf"
        if grep -qE '^[[:space:]]*timeout[[:space:]]+' "$loader_conf"; then
          sed -i -E 's|^[[:space:]]*timeout[[:space:]]+.*|timeout menu-hidden|' "$loader_conf"
        else
          printf '\ntimeout menu-hidden\n' >> "$loader_conf"
        fi
        echo ">>> Hidden systemd-boot menu in ${loader_conf} (timeout=menu-hidden; hold Space at boot to show)."
      else
        echo "WARNING: Detected systemd-boot, but could not set timeout (neither sdbootutil/bootctl nor loader.conf succeeded)." >&2
      fi
      ;;
    grub2-bls)
      if command -v sdbootutil >/dev/null 2>&1 && sdbootutil set-timeout menu-hidden >/dev/null 2>&1; then
        echo ">>> Hidden GRUB2-BLS boot menu on startup via sdbootutil (timeout=menu-hidden)."
      elif command -v grub2-editenv >/dev/null 2>&1; then
        grub2-editenv - set menu_auto_hide=1 2>/dev/null || true
        echo ">>> Hidden GRUB2-BLS boot menu via grub2-editenv (menu_auto_hide=1)."
      fi
      ;;
    grub2)
      if command -v grub2-editenv >/dev/null 2>&1; then
        grub2-editenv - set menu_auto_hide=1 2>/dev/null || true
        echo ">>> Hidden GRUB2 boot menu on startup (menu_auto_hide=1; hold Shift or tap Esc/F8 at boot to show)."
      fi
      ;;
    *)
      echo ">>> Bootloader not recognized (neither GRUB2 nor systemd-boot); skipping boot menu auto-hide."
      ;;
  esac
}

step_7_selinux_and_validate() {
  echo -e "\n[7/8] Applying boot polish, restoring SELinux contexts & validating scripts..."
  hide_bootloader_menu

  safe_restorecon -RFv \
    "$DM_CONF_DIR" \
    /etc/steamos-boot-mode.conf \
    /etc/tmpfiles.d/steamos-oneshot.conf \
    /etc/security/limits.d/99-steamos-gamescope.conf \
    /etc/systemd/system/steamos-gdm-reset.service \
    /etc/systemd/system/steamos-nvidia-steam-suspend.service \
    /etc/systemd/system/steamos-nvidia-steam-resume.service \
    /etc/systemd/user/gamescope-session-plus@.service.d \
    /etc/gamescope/scripts/50-nvidia-drm-fix.lua \
    /usr/local/libexec/steamos-nvidia-keepalive \
    /usr/local/libexec/steamos-nvidia-steam-sleep \
    /usr/local/bin/steamos-session-select \
    /usr/local/bin/steamos-update \
    /usr/local/bin/steamos-select-branch \
    /usr/bin/steamos-polkit-helpers/steamos-update \
    /usr/bin/steamos-polkit-helpers/steamos-select-branch \
    /usr/lib/os-branch-select \
    /usr/libexec/os-branch-select \
    /usr/local/libexec/steamos-session-helper \
    /usr/share/wayland-sessions \
    /usr/share/gamescope-session-plus \
    /usr/share/gnome-shell/extensions/return-to-gaming-mode@steam-ify \
    /usr/share/plasma/plasmoids/me.steamify.gamingmode \
    /usr/lib/systemd/user/gamescope-session-plus@.service

  if [[ "$USE_WAYLAND_BYPASS" == "1" && -f /usr/local/libexec/steamos-nested-gamescope ]]; then
    safe_restorecon -Fv /usr/local/libexec/steamos-nested-gamescope
    bash -n /usr/local/libexec/steamos-nested-gamescope
  fi
  if [[ "$USE_WAYLAND_BYPASS" == "1" && -f /usr/local/libexec/steamos-nested-kwin ]]; then
    safe_restorecon -Fv /usr/local/libexec/steamos-nested-kwin
    bash -n /usr/local/libexec/steamos-nested-kwin
  fi

  if [[ ${#DEPLOYED_PATHS[@]} -gt 0 ]]; then
    safe_restorecon -Fv "${DEPLOYED_PATHS[@]}"
  fi

  local script
  for script in \
    /usr/local/libexec/steamos-session-helper \
    /usr/local/libexec/steamos-nvidia-steam-sleep \
    /usr/local/bin/steamos-session-select \
    /usr/local/bin/steamos-update \
    /usr/lib/os-branch-select \
    /usr/libexec/os-branch-select \
    /usr/bin/steamos-polkit-helpers/steamos-select-branch \
    "$SESSION_OVERRIDE_FILE"; do
    if [[ -f "$script" ]]; then
      bash -n "$script"
    fi
  done

  if [[ -f /etc/sudoers.d/steamos-session ]]; then
    visudo -cf /etc/sudoers.d/steamos-session
  fi
  echo ">>> Validation & SELinux context check complete."
}

step_8_autologin() {
  local boot_mode boot_desc target_session_file target_session_name
  boot_mode="$(read_boot_mode)"
  boot_desc="$(boot_mode_label "$boot_mode")"

  case "$boot_mode" in
    desktop)
      target_session_file="$DESKTOP_SESSION_FILE"
      target_session_name="$DESKTOP_SESSION_NAME"
      ;;
    last)
      # On a 1st-time install, boot into Gamescope on the first reboot;
      # session remembrance takes effect after that first reboot.
      target_session_file="$GAMING_SESSION_FILE"
      target_session_name="$GAMING_SESSION_NAME"
      if [[ "$DM_TYPE" != "gdm" && -f "${DM_CONF_DIR}/zz-steamos-autologin.conf" ]]; then
        local existing_sess
        existing_sess="$(grep -m1 '^Session=' "${DM_CONF_DIR}/zz-steamos-autologin.conf" | cut -d= -f2 || true)"
        if [[ -n "$existing_sess" && -f "/usr/share/wayland-sessions/${existing_sess}" ]]; then
          target_session_file="$existing_sess"
          target_session_name="${existing_sess%.desktop}"
        fi
      fi
      ;;
    *)
      target_session_file="$GAMING_SESSION_FILE"
      target_session_name="$GAMING_SESSION_NAME"
      ;;
  esac

  echo -e "\n[8/8] Default ${DM_NAME} Session & Autologin (Next reboot: ${boot_desc})"
  echo "Tip: Log into Steam once in Desktop Mode first so the Steam client finishes bootstrapping."
  read -rp "Enable ${DM_NAME} autologin (${boot_desc}) now? [y/N]: " ENABLE_AUTOLOGIN

  if [[ "$DM_TYPE" == "gdm" ]]; then
    if [[ "${ENABLE_AUTOLOGIN,,}" == "y" ]]; then
      local was_gdm_autologin=0
      if [[ -f /etc/gdm/custom.conf ]] && grep -q '^AutomaticLoginEnable=True' /etc/gdm/custom.conf; then
        was_gdm_autologin=1
      fi
      enable_gdm_autologin
      if [[ "$boot_mode" == "last" && "$was_gdm_autologin" == "0" ]]; then
        # 1st-time install: boot into Gamescope on the first reboot; session
        # remembrance takes effect after that first reboot.
        if ! busctl call org.freedesktop.Accounts "/org/freedesktop/Accounts/User${TARGET_UID}" org.freedesktop.Accounts.User SetSession s "$GAMING_SESSION_NAME" >/dev/null 2>&1; then
          local acct="/var/lib/AccountsService/users/${TARGET_USER}"
          mkdir -p /var/lib/AccountsService/users
          if [[ -f "$acct" ]] && grep -q '^Session=' "$acct"; then
            sed -i "s/^Session=.*/Session=${GAMING_SESSION_NAME}/" "$acct"
          else
            printf '[User]\nSession=%s\nSystemAccount=false\n' "$GAMING_SESSION_NAME" > "$acct"
          fi
          chmod 0644 "$acct"
          safe_restorecon -Fv "$acct"
        fi
      elif [[ -x /usr/local/libexec/steamos-session-helper ]]; then
        /usr/local/libexec/steamos-session-helper clear-oneshot
      fi
      case "$boot_mode" in
        gaming)  echo "Enabled! GDM will boot straight into Steam Gaming Mode (${GAMING_SESSION_NAME})." ;;
        desktop) echo "Enabled! GDM will boot straight into Desktop Mode (${DESKTOP_SESSION_NAME})." ;;
        last)    echo "Enabled! On a 1st-time install, the first reboot boots into Gamescope first; after that, GDM will automatically return to your last entered session." ;;
      esac
    else
      echo "Skipped GDM autologin. You can select Steam Big Picture or Desktop from the GDM gear icon,"
      echo "or enable autologin later in /etc/gdm/custom.conf."
    fi
    echo ""
    echo "Note (GNOME / GDM): Loading or switching into Gamescope may take longer than on KDE Plasma — allow a few extra seconds before assuming it froze."
    echo "Emergency recovery (TTY): Ctrl+Alt+F3 -> sudo sed -i 's/AutomaticLoginEnable=True/AutomaticLoginEnable=False/' /etc/gdm/custom.conf && sudo systemctl restart gdm.service"
  else
    local autologin_conf="${DM_CONF_DIR}/zz-steamos-autologin.conf"
    if [[ "${ENABLE_AUTOLOGIN,,}" == "y" ]]; then
      mkdir -p "$DM_CONF_DIR"
      cat <<EOF > "$autologin_conf"
[Autologin]
User=${TARGET_USER}
Session=${target_session_file}
Relogin=true
EOF
      chmod 0644 "$autologin_conf"
      chown root:root "$autologin_conf"
      safe_restorecon -Fv "$autologin_conf"
      case "$boot_mode" in
        gaming)  echo "Enabled! ${DM_NAME} will boot straight into Steam Gaming Mode (${target_session_file})." ;;
        desktop) echo "Enabled! ${DM_NAME} will boot straight into Desktop Mode (${target_session_file})." ;;
        last)    echo "Enabled! On a 1st-time install, the first reboot boots into Gamescope first; after that, ${DM_NAME} will automatically return to your last entered session (currently ${target_session_file})." ;;
      esac
    else
      echo "Skipped autologin for now. You can test Steam Big Picture from ${DM_NAME},"
      echo "and enable autologin later by creating ${autologin_conf}:"
      cat <<EOF
[Autologin]
User=${TARGET_USER}
Session=${target_session_file}
Relogin=true
EOF
    fi
    echo ""
    echo "Emergency recovery (TTY): Ctrl+Alt+F3 -> sudo rm -f ${autologin_conf} && sudo systemctl restart ${DM_SERVICE}"
  fi
  if [[ ${#NVIDIA_CARDS[@]} -gt 0 ]] && [[ -n "${NVIDIA_DGPU_DEVID:-}" ]] && nvidia_is_legacy_pre_turing "$NVIDIA_DGPU_DEVID"; then
    echo "Note (Legacy NVIDIA - Pascal): External-overlay keepalive & pinned cursor are active; also keep MangoHud / Steam Performance Overlay (Level 1+) enabled if a game triggers a black overlay when cursors hide."
  fi
}

# ==============================================================================
# Repair Mode: Live Health Check + Interactive Step Selector
# ==============================================================================
status_ok()      { printf "  [  OK   ] %s\n" "$1"; }
status_warn()    { printf "  [ WARN  ] %s\n" "$1"; }
status_missing() { printf "  [MISSING] %s\n" "$1"; }

run_health_check() {
  detect_gpus
  detect_existing_gaming_session

  echo ""
  echo "=============================================================================="
  echo " Health Check (Distro: ${DISTRO} | DM: ${DM_NAME} | GPU: ${GPU_TOPOLOGY})"
  echo "=============================================================================="

  # Step 1: Packages & Steam
  echo "[Step 1] Steam, Gamescope stack & ProtonPlus"
  if rpm -q steam >/dev/null 2>&1; then
    status_ok "Native RPM Steam installed ($(rpm -q steam))"
  else
    status_missing "Native RPM Steam not installed -> redo Step 1"
  fi
  if command -v flatpak >/dev/null 2>&1 && {
       flatpak list --system --app --columns=application 2>/dev/null | grep -qx 'com.valvesoftware.Steam' ||
       sudo -u "$TARGET_USER" flatpak list --user --app --columns=application 2>/dev/null | grep -qx 'com.valvesoftware.Steam'
     }; then
    status_warn "Flatpak Steam (com.valvesoftware.Steam) is installed -> may split logins/libraries (redo Step 1)"
  fi
  if command -v gamescope >/dev/null 2>&1 && command -v mangohud >/dev/null 2>&1; then
    status_ok "gamescope + mangohud installed"
  else
    status_missing "gamescope or mangohud missing -> redo Step 1"
  fi
  if command -v flatpak >/dev/null 2>&1 && {
       flatpak list --system --app --columns=application 2>/dev/null | grep -qx 'com.vysp3r.ProtonPlus' ||
       sudo -u "$TARGET_USER" flatpak list --user --app --columns=application 2>/dev/null | grep -qx 'com.vysp3r.ProtonPlus'
     }; then
    status_ok "ProtonPlus (com.vysp3r.ProtonPlus) installed"
  else
    status_warn "ProtonPlus (optional) not installed -> Step 1 can install it"
  fi
  if command -v goverlay >/dev/null 2>&1 || {
       command -v flatpak >/dev/null 2>&1 && {
         flatpak list --system --app --columns=application 2>/dev/null | grep -qxE 'io\.github\.benjamimgois\.goverlay|io\.github\.radiolamp\.mangojuice' ||
         sudo -u "$TARGET_USER" flatpak list --user --app --columns=application 2>/dev/null | grep -qxE 'io\.github\.benjamimgois\.goverlay|io\.github\.radiolamp\.mangojuice'
       }
     }; then
    status_ok "MangoHud GUI customizer (GOverlay/MangoJuice) installed"
  else
    status_warn "MangoHud GUI (optional: GOverlay/MangoJuice) not installed -> Step 1 can install it"
  fi

  # Step 2: Session files
  echo "[Step 2] Gaming Mode Session Files (${SESSION_SOURCE})"
  if [[ -f /usr/share/wayland-sessions/gamescope-session-steam.desktop ]]; then
    status_ok "/usr/share/wayland-sessions/gamescope-session-steam.desktop present"
  else
    status_missing "/usr/share/wayland-sessions/gamescope-session-steam.desktop missing -> redo Step 2"
  fi
  if [[ -L /usr/share/wayland-sessions/gamescope-session.desktop ]]; then
    status_warn "Duplicate symlink /usr/share/wayland-sessions/gamescope-session.desktop exists -> redo Step 2"
  fi
  if [[ -x /usr/bin/gamescope-session-plus ]]; then
    status_ok "/usr/bin/gamescope-session-plus present"
  else
    status_missing "/usr/bin/gamescope-session-plus missing -> redo Step 2"
  fi

  # Step 3: GPU routing
  echo "[Step 3] GPU Routing (${GPU_TOPOLOGY} | Active session: ${GAMING_SESSION_FILE})"
  if [[ ${#INTEL_CARDS[@]} -gt 0 ]]; then
    local ic icard idevid islot ivram ibv idrv
    for ic in "${INTEL_CARDS[@]}"; do
      IFS='|' read -r icard idevid islot ivram ibv <<< "$ic"
      idrv="$(basename "$(readlink -f "/sys/class/drm/${icard}/device/driver" 2>/dev/null || true)" 2>/dev/null || true)"
      if [[ "$idrv" == "xe" ]]; then
        status_ok "Intel GPU 8086:${idevid} (${icard}) using 'xe' kernel driver"
      elif [[ "$idrv" == "i915" ]] && command -v modinfo >/dev/null 2>&1 && modinfo -F alias xe 2>/dev/null | grep -qi "v00008086d0000${idevid}"; then
        status_ok "Intel GPU 8086:${idevid} (${icard}) using 'i915' (optional 'xe' switch available in Step 3)"
      elif [[ -n "$idrv" ]]; then
        status_ok "Intel GPU 8086:${idevid} (${icard}) using '${idrv}' kernel driver"
      fi
    done
  fi
  if [[ "$USE_WAYLAND_BYPASS" == "1" ]]; then
    status_ok "Nested Wayland Full-dGPU mode active (/usr/share/wayland-sessions/${GAMING_SESSION_FILE})"
  elif [[ -f "$SESSION_OVERRIDE_FILE" ]]; then
    if bash -n "$SESSION_OVERRIDE_FILE" 2>/dev/null; then
      status_ok "User GPU override valid (${SESSION_OVERRIDE_FILE})"
    else
      status_warn "Syntax error in ${SESSION_OVERRIDE_FILE} -> redo Step 3"
    fi
  elif [[ "$GPU_TOPOLOGY" == "amd_only" ]]; then
    status_ok "Single AMD GPU (no custom override needed)"
  else
    status_warn "No GPU override found at ${SESSION_OVERRIDE_FILE} -> redo Step 3 if hybrid GPU"
  fi

  if [[ ${#NVIDIA_CARDS[@]} -gt 0 ]]; then
    if [[ -x /usr/local/libexec/steamos-nvidia-steam-sleep ]] && systemctl is-enabled steamos-nvidia-steam-resume.service >/dev/null 2>&1; then
      status_ok "NVIDIA Gamescope sleep/resume pause hooks enabled (SIGSTOP/SIGCONT)"
    else
      status_warn "NVIDIA Gamescope sleep/resume pause hooks not installed -> redo Step 3"
    fi
  fi

  # Step 4: Switcher helper & sudoers
  echo "[Step 4] Privileged Session Switcher & Sudoers"
  if [[ -x /usr/local/libexec/steamos-session-helper ]] && bash -n /usr/local/libexec/steamos-session-helper 2>/dev/null; then
    if grep -q "$DM_SERVICE" /usr/local/libexec/steamos-session-helper; then
      status_ok "/usr/local/libexec/steamos-session-helper targets ${DM_SERVICE}"
      if ! grep -q "steamos-boot-mode.conf" /usr/local/libexec/steamos-session-helper; then
        status_warn "/usr/local/libexec/steamos-session-helper predates boot-mode policy -> redo Step 4"
      fi
    else
      status_warn "/usr/local/libexec/steamos-session-helper does NOT target ${DM_SERVICE} -> redo Step 4"
    fi
  else
    status_missing "/usr/local/libexec/steamos-session-helper missing or invalid -> redo Step 4"
  fi
  if [[ -f /etc/sudoers.d/steamos-session ]] && visudo -cf /etc/sudoers.d/steamos-session >/dev/null 2>&1; then
    status_ok "/etc/sudoers.d/steamos-session valid"
  else
    status_missing "/etc/sudoers.d/steamos-session missing or invalid -> redo Step 4"
  fi

  # Step 5: Hooks (session-select, update, branch)
  echo "[Step 5] SteamOS Hooks (session-select, steamos-update, os-branch-select)"
  if [[ -x /usr/local/bin/steamos-session-select ]] && bash -n /usr/local/bin/steamos-session-select 2>/dev/null; then
    status_ok "/usr/local/bin/steamos-session-select valid"
  else
    status_missing "/usr/local/bin/steamos-session-select missing or invalid -> redo Step 5"
  fi
  if [[ -x /usr/local/bin/steamos-update ]]; then
    status_ok "/usr/local/bin/steamos-update present"
  else
    status_missing "/usr/local/bin/steamos-update missing -> redo Step 5"
  fi
  if [[ -x /usr/lib/os-branch-select && -x /usr/libexec/os-branch-select ]]; then
    local br_out=""
    if [[ -x /usr/bin/steamos-select-branch ]]; then
      br_out="$(/usr/bin/steamos-select-branch -c 2>/dev/null || echo '?')"
    else
      br_out="$(/usr/lib/os-branch-select -c 2>/dev/null || echo '?')"
    fi
    status_ok "os-branch-select hooks present (/usr/lib & /usr/libexec; OS branch: ${br_out})"
  else
    status_missing "os-branch-select hook missing (/usr/lib or /usr/libexec) -> redo Step 5"
  fi

  # Step 6: Boot policy, reset & shortcuts
  echo "[Step 6] Reboot Policy, Autostart Cleanup & Launcher"
  local active_bm
  active_bm="$(read_boot_mode)"
  if [[ -f /etc/steamos-boot-mode.conf ]]; then
    status_ok "Next-reboot policy: $(boot_mode_label "$active_bm") (/etc/steamos-boot-mode.conf)"
  else
    status_ok "Next-reboot policy: $(boot_mode_label "$active_bm") (default; redo Step 6 to customize)"
  fi
  if [[ "$DM_TYPE" == "gdm" ]]; then
    if systemctl is-enabled steamos-gdm-reset.service >/dev/null 2>&1; then
      status_ok "steamos-gdm-reset.service enabled"
    else
      status_missing "steamos-gdm-reset.service not enabled -> redo Step 6"
    fi
  else
    if [[ -f /etc/tmpfiles.d/steamos-oneshot.conf ]] && grep -q "${DM_CONF_DIR}/zzz-oneshot-session.conf" /etc/tmpfiles.d/steamos-oneshot.conf; then
      status_ok "/etc/tmpfiles.d/steamos-oneshot.conf targets ${DM_CONF_DIR}"
    else
      status_missing "/etc/tmpfiles.d/steamos-oneshot.conf missing or targets wrong DM -> redo Step 6"
    fi
  fi
  if [[ -f "${USER_HOME}/.config/autostart/clear-steamos-oneshot.desktop" ]]; then
    status_ok "clear-steamos-oneshot.desktop autostart present"
  else
    status_missing "clear-steamos-oneshot.desktop missing -> redo Step 6"
  fi
  if [[ -f "${USER_HOME}/.local/share/applications/return-to-gaming-mode.desktop" || -f "${USER_HOME}/Desktop/return-to-gaming-mode.desktop" ]]; then
    status_ok "Return to Gaming Mode launcher present"
  else
    status_missing "Return to Gaming Mode launcher missing -> redo Step 6"
  fi
  if [[ "$DE_TYPE" == "gnome" ]]; then
    if [[ -f /usr/share/gnome-shell/extensions/return-to-gaming-mode@steam-ify/extension.js ]]; then
      status_ok "GNOME Quick Settings 'Gaming Mode' extension installed (optional)"
    else
      status_ok "GNOME Quick Settings 'Gaming Mode' extension not installed (optional; redo Step 6 to add)"
    fi
  elif [[ "$DE_TYPE" == "kde" ]]; then
    if [[ -f /usr/share/plasma/plasmoids/me.steamify.gamingmode/contents/ui/main.qml ]]; then
      status_ok "KDE Plasma taskbar indicator applet installed (optional)"
    else
      status_ok "KDE Plasma taskbar indicator applet not installed (optional; redo Step 6 to add)"
    fi
  fi
  local movies_dir="${USER_HOME}/.local/share/Steam/config/uioverrides/movies"
  local steam_cfg="${USER_HOME}/.local/share/Steam/config/config.vdf"
  local active_movie=""
  if [[ -f "$steam_cfg" ]]; then
    active_movie="$(awk '/"StartupMovie"/{f=1} f && /"LocalPath"/{gsub(/"/,"",$2); print $2; exit} f && /\}/{f=0}' "$steam_cfg" 2>/dev/null || true)"
  fi
  if [[ -n "$active_movie" ]]; then
    status_ok "Active custom Steam startup movie: ${active_movie}"
  elif [[ -d "$movies_dir" ]] && compgen -G "${movies_dir}/*.webm" >/dev/null 2>&1; then
    status_ok "Custom Steam startup movie(s) available in ${movies_dir} (select via Step 6 or Steam Settings)"
  fi

  # Step 7: Bootloader polish
  local detected_bl
  detected_bl="$(detect_bootloader)"
  echo "[Step 7] Bootloader (${detected_bl}) & SELinux"
  if [[ "$detected_bl" == "systemd-boot" || "$detected_bl" == "grub2-bls" ]]; then
    local bl_timeout=""
    if command -v sdbootutil >/dev/null 2>&1; then
      bl_timeout="$(sdbootutil get-timeout 2>/dev/null || true)"
    fi
    if [[ "$bl_timeout" == "0" || "$bl_timeout" == "menu-hidden" || "$bl_timeout" == "menu-disabled" ]]; then
      status_ok "${detected_bl} menu hidden on startup (hold Space at boot to show)"
    elif [[ -n "$bl_timeout" ]]; then
      status_ok "${detected_bl} detected (timeout: ${bl_timeout}s -> run Step 7 to hide menu)"
    else
      status_ok "${detected_bl} detected"
    fi
  elif [[ "$detected_bl" == "grub2" ]]; then
    if command -v grub2-editenv >/dev/null 2>&1 && grub2-editenv - list 2>/dev/null | grep -q '^menu_auto_hide=1$'; then
      status_ok "GRUB2 menu_auto_hide=1 active"
    else
      status_ok "GRUB2 detected (run Step 7 to hide boot menu)"
    fi
  fi

  # Step 8: Autologin
  echo "[Step 8] Display Manager Autologin (${DM_NAME})"
  if [[ "$DM_TYPE" == "gdm" ]]; then
    if [[ -f /etc/gdm/custom.conf ]] && grep -q '^AutomaticLoginEnable=True' /etc/gdm/custom.conf; then
      status_ok "GDM AutomaticLoginEnable=True configured"
    else
      status_warn "GDM autologin not enabled -> run Step 8 to enable"
    fi
  else
    if [[ -f "${DM_CONF_DIR}/zz-steamos-autologin.conf" ]]; then
      local configured_sess
      configured_sess="$(grep -m1 '^Session=' "${DM_CONF_DIR}/zz-steamos-autologin.conf" | cut -d= -f2 || true)"
      if [[ -f "/usr/share/wayland-sessions/${configured_sess}" ]]; then
        status_ok "${DM_CONF_DIR}/zz-steamos-autologin.conf -> Session=${configured_sess}"
      else
        status_warn "${DM_CONF_DIR}/zz-steamos-autologin.conf points to missing session '${configured_sess}' -> redo Step 8"
      fi
    else
      status_warn "${DM_CONF_DIR}/zz-steamos-autologin.conf not present -> run Step 8 to enable"
    fi
    if [[ -f "${DM_CONF_DIR}/zzz-oneshot-session.conf" ]]; then
      status_warn "Lingering oneshot file ${DM_CONF_DIR}/zzz-oneshot-session.conf exists (will clear on reboot/clear-oneshot)"
    fi
  fi
  echo "=============================================================================="
}

step_preview_label() {
  case "$1" in
    1) echo "[1/8] Steam (RPM vs Flatpak), Gamescope stack & optional Flatpak tools" ;;
    2) echo "[2/8] Gaming Mode session deployment (Bazzite COPR / ChimeraOS)" ;;
    3) echo "[3/8] Multi-GPU detection & Gamescope GPU routing" ;;
    4) echo "[4/8] Privileged zero-crash session switcher (${DM_NAME}) & sudoers" ;;
    5) echo "[5/8] Session-select, steamos-update & os-branch-select hooks" ;;
    6) echo "[6/8] Next-reboot session policy, autostart cleanup, launchers & optional Startup Movie" ;;
    7) echo "[7/8] Bootloader menu hide (GRUB/systemd-boot), SELinux contexts & validation" ;;
    8) echo "[8/8] Display Manager autologin setup (${DM_NAME})" ;;
    *) echo "Step $1" ;;
  esac
}

step_countdown() {
  local label="$1"
  local secs="${2:-3}"
  echo ""
  echo "------------------------------------------------------------------------------"
  echo " Next up: ${label}"
  if [[ -t 1 ]]; then
    local i
    for (( i = secs; i >= 1; i-- )); do
      printf "\r Starting in %d... " "$i"
      sleep 1
    done
    printf "\r Starting now...  \n"
  else
    echo " Starting in ${secs}s..."
    sleep "$secs"
  fi
  echo "------------------------------------------------------------------------------"
}

run_full_install() {
  create_system_backup_snapshot
  step_countdown "$(step_preview_label 1)"; step_1_packages
  step_countdown "$(step_preview_label 2)"; step_2_session
  step_countdown "$(step_preview_label 3)"; step_3_gpu
  step_countdown "$(step_preview_label 4)"; step_4_switcher_helper
  step_countdown "$(step_preview_label 5)"; step_5_hooks
  step_countdown "$(step_preview_label 6)"; step_6_boot_and_shortcuts
  step_countdown "$(step_preview_label 7)"; step_7_selinux_and_validate
  step_countdown "$(step_preview_label 8)"; step_8_autologin
  echo -e "\nFull installation complete!"
  if [[ "$BACKUP_INITIALIZED" == "1" ]]; then
    echo "Pre-install backup saved at: ${BACKUP_DIR}"
  fi
}

run_repair_menu() {
  run_health_check

  while true; do
    echo ""
    echo "=== Repair Mode: Choose step(s) to re-run ==="
    echo "  [0] Re-run Health Check"
    echo "  [1] Step 1: Steam (RPM vs Flatpak), Gamescope stack & ProtonPlus"
    echo "  [2] Step 2: Gaming Mode session (Bazzite COPR / ChimeraOS)"
    echo "  [3] Step 3: Multi-GPU detection & Gamescope GPU routing / Wayland bypass"
    echo "  [4] Step 4: Privileged zero-crash session switcher & sudoers"
    echo "  [5] Step 5: Session-select, steamos-update (exit 7) & os-branch-select hooks"
    echo "  [6] Step 6: Reboot reset, autostart cleanup, launcher & optional Startup Movie"
    echo "  [7] Step 7: SELinux contexts (restorecon), GRUB polish & script validation"
    echo "  [8] Step 8: Display Manager autologin setup"
    echo "  [A] Run ALL steps (1-8)"
    echo "  [B] Manage / clear old backups (max ${BACKUP_MAX_SLOTS} slots)"
    echo "  [Q] Quit"
    echo "  (Tip: enter multiple steps separated by spaces or commas, e.g. '3 4 7')"
    read -rp "Selection: " REPAIR_INPUT

    # Normalize commas to spaces
    REPAIR_INPUT="${REPAIR_INPUT//,/ }"
    local token
    for token in $REPAIR_INPUT; do
      case "${token^^}" in
        0) run_health_check ;;
        1) create_system_backup_snapshot; step_countdown "$(step_preview_label 1)"; step_1_packages ;;
        2) create_system_backup_snapshot; step_countdown "$(step_preview_label 2)"; step_2_session ;;
        3) create_system_backup_snapshot; step_countdown "$(step_preview_label 3)"; step_3_gpu ;;
        4) create_system_backup_snapshot; step_countdown "$(step_preview_label 4)"; step_4_switcher_helper ;;
        5) create_system_backup_snapshot; step_countdown "$(step_preview_label 5)"; step_5_hooks ;;
        6) create_system_backup_snapshot; step_countdown "$(step_preview_label 6)"; step_6_boot_and_shortcuts ;;
        7) create_system_backup_snapshot; step_countdown "$(step_preview_label 7)"; step_7_selinux_and_validate ;;
        8) create_system_backup_snapshot; step_countdown "$(step_preview_label 8)"; step_8_autologin ;;
        A) run_full_install ;;
        B)
          manage_backups_menu "$BACKUP_BASE"
          if [[ -d /var/backups/steam-ify-nvidia ]]; then
            manage_backups_menu "/var/backups/steam-ify-nvidia"
          fi
          ;;
        Q)
          if [[ "$BACKUP_INITIALIZED" == "1" ]]; then
            echo "Pre-change backup saved at: ${BACKUP_DIR}"
          fi
          echo "Exiting Repair Mode."
          return 0
          ;;
        *)
          echo "Invalid selection: '$token'" >&2
          ;;
      esac
    done
  done
}

# ==============================================================================
# Main Entry Point
# ==============================================================================
detect_distro
detect_dm_and_de
detect_existing_gaming_session

echo "=============================================================================="
echo " Steam-ify, Transform your Fedora / openSUSE -> SteamOS-like"
echo "   Distro:          ${DISTRO_PRETTY} (${DISTRO})"
echo "   User:            ${TARGET_USER} (UID ${TARGET_UID}, ${USER_HOME})"
echo "   Desktop / DM:    ${DE_TYPE^^} / ${DM_NAME} (${DM_SERVICE})"
echo "   Desktop Session: ${DESKTOP_SESSION_FILE}"
echo "=============================================================================="

if [[ "$MODE_ARG" == "--install" ]]; then
  run_full_install
elif [[ "$MODE_ARG" == "--repair" ]]; then
  run_repair_menu
else
  echo ""
  echo "Select mode:"
  echo "  [1] Install — Go through all steps [1/8] to [8/8] and install Steam Gaming Mode"
  echo "  [2] Repair  — Run health check & jump to/redo any specific step(s)"
  read -rp "Choose mode [1/2] (default 1): " MODE_CHOICE
  MODE_CHOICE="${MODE_CHOICE:-1}"
  case "$MODE_CHOICE" in
    1) run_full_install ;;
    2) run_repair_menu ;;
    *)
      echo "Invalid mode: '$MODE_CHOICE'" >&2
      exit 1
      ;;
  esac
fi
