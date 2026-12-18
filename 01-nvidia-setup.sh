#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Run as root: sudo bash $0" >&2
  exit 1
fi

# Distribution check
DISTRO="unknown"
DISTRO_ID=""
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
    echo " WSL2 uses your Windows host NVIDIA driver via /usr/lib/wsl/lib." >&2
    echo " Do NOT install Linux NVIDIA kernel drivers (akmods/KMP) inside WSL2." >&2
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

  local has_nvidia_pci=0 dev cls ven
  for dev in /sys/bus/pci/devices/*; do
    [[ -r "$dev/class" && -r "$dev/vendor" ]] || continue
    cls="$(cat "$dev/class" 2>/dev/null || true)"
    [[ "$cls" == 0x03* ]] || continue
    ven="$(cat "$dev/vendor" 2>/dev/null || true)"
    if [[ "${ven,,}" == "0x10de" ]]; then
      has_nvidia_pci=1
      break
    fi
  done

  if [[ "$has_nvidia_pci" == "1" ]]; then
    echo ">>> Virtual Machine (${VM_TYPE}) with NVIDIA PCIe GPU passthrough (VFIO) detected."
  else
    echo "==============================================================================" >&2
    echo " WARNING: Virtual Machine (${VM_TYPE}) detected with NO NVIDIA PCIe GPU!" >&2
    echo "------------------------------------------------------------------------------" >&2
    echo " Standard virtual GPUs (virtio-gpu, qxl, vmwgfx, vboxvideo) cannot use" >&2
    echo " Linux NVIDIA drivers. Only VMs with VFIO PCIe GPU passthrough are supported." >&2
    echo "==============================================================================" >&2
    read -rp "Continue anyway? [y/N]: " CONT_VM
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
    echo "ERROR: Unsupported distribution (${DISTRO_PRETTY}). Supported: Fedora, openSUSE Tumbleweed/Slowroll & Leap." >&2
    exit 1
  fi

  if [[ "$DISTRO" == "fedora" && -e /run/ostree-booted ]]; then
    echo "ERROR: Immutable Fedora Atomic detected (${DISTRO_PRETTY}). Use Bazzite (https://bazzite.gg) or rpm-ostree instead." >&2
    exit 1
  fi

  if [[ "$DISTRO" == "fedora" && "$FEDORA_VER" =~ ^[0-9]+$ ]] && (( FEDORA_VER < 40 )); then
    echo "ERROR: Fedora ${FEDORA_VER} is NOT supported (minimum supported: Fedora 40). Please upgrade to Fedora 40 or newer." >&2
    exit 1
  fi

  if [[ "$DISTRO" == "opensuse" && ! -w /usr ]]; then
    echo "ERROR: Read-only /usr detected (${DISTRO_PRETTY}, e.g. Aeon/Kalpa/MicroOS). Use transactional-update instead." >&2
    exit 1
  fi

  if [[ "$DISTRO" == "opensuse" && ( "$DISTRO_ID" == "opensuse-leap" || "$DISTRO_PRETTY" == *Leap* ) ]]; then
    echo ">>> ${DISTRO_PRETTY} detected — using official openSUSE Leap NVIDIA repository."
  fi
}

# Pre-install backup helper (/var/backups/steam-ify-nvidia/<timestamp>/, optional, max 20 slots)
BACKUP_BASE="/var/backups/steam-ify-nvidia"
BACKUP_MAX_SLOTS=20
BACKUP_DIR="${BACKUP_BASE}/$(date +%Y%m%d-%H%M%S)"
BACKUP_CREATED=0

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
    if [[ ! -s "${d}/system-state.txt" ]] && [[ -z "$(ls -A "${d}/files" 2>/dev/null || true)" ]]; then
      rm -rf "$d"
      removed=$((removed + 1))
    fi
  done < <(list_backup_slots "$base")
  (( removed > 0 )) && echo ">>> Cleared ${removed} empty/incomplete backup(s) from ${base}."
}

prune_backups_to_limit() {
  local base="$1"
  local keep="${2:-$BACKUP_MAX_SLOTS}"
  [[ -d "$base" ]] || return 0
  local -a slots=()
  mapfile -t slots < <(list_backup_slots "$base")
  local total="${#slots[@]}"
  (( total <= keep )) && return 0
  local to_remove=$(( total - keep )) i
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
  echo "  [1] Keep only the newest backup (clear $((count - 1)) older)"
  echo "  [2] Keep newest 5 backups"
  echo "  [3] Delete ALL backups in ${base}"
  echo "  [0] Cancel / keep all"
  read -rp "Choose [0-3] (default 0): " CLN_CHOICE
  case "${CLN_CHOICE:-0}" in
    1) prune_backups_to_limit "$base" 1 ;;
    2) prune_backups_to_limit "$base" 5 ;;
    3) prune_backups_to_limit "$base" 0; echo ">>> Cleared all backups in ${base}." ;;
    *) echo ">>> Keeping existing backups." ;;
  esac
}

create_nvidia_backup_snapshot() {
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
      echo ">>> Pre-install Backup (${BACKUP_BASE}: ${count}/${BACKUP_MAX_SLOTS} slot(s), ${size})"
      echo "  [Y] Create a backup before installing NVIDIA drivers (default; max ${BACKUP_MAX_SLOTS} slots)"
      echo "  [N] Skip backup for this run"
      echo "  [C] Clear unnecessary / old backups first"
      read -rp "Choice [Y/n/c] (default Y): " BK_ANS
      BK_ANS="${BK_ANS:-y}"
      case "${BK_ANS,,}" in
        y) break ;;
        n) echo ">>> Skipping backup for this run."; return 0 ;;
        c) manage_backups_menu "$BACKUP_BASE" ;;
        *) echo "Please enter Y, N, or C." ;;
      esac
    else
      echo ""
      read -rp "Create a pre-install backup in ${BACKUP_BASE} (max ${BACKUP_MAX_SLOTS} slots)? [Y/n]: " BK_ANS
      BK_ANS="${BK_ANS:-y}"
      if [[ "${BK_ANS,,}" != "y" ]]; then
        echo ">>> Skipping backup for this run."
        return 0
      fi
      break
    fi
  done

  mkdir -p "${BACKUP_DIR}/files"
  chmod 0700 "$BACKUP_BASE" "$BACKUP_DIR"
  chown root:root "$BACKUP_BASE" "$BACKUP_DIR"

  echo ">>> Backing up bootloader, repo & driver configs to ${BACKUP_DIR}..."

  {
    echo "=== Timestamp ==="
    date -Is
    echo ""
    echo "=== Distro & Kernel ==="
    echo "${DISTRO_PRETTY} (${DISTRO})"
    uname -a
    cat /proc/cmdline 2>/dev/null || true
    echo ""
    echo "=== GPUs ==="
    lspci -nn | grep -iE 'vga|3d|display' || true
    echo ""
    echo "=== Existing NVIDIA Packages ==="
    rpm -qa '*nvidia*' 2>/dev/null | sort || true
    echo ""
    echo "=== grubby --info=ALL ==="
    grubby --info=ALL 2>/dev/null || true
  } > "${BACKUP_DIR}/system-state.txt"
  chmod 0600 "${BACKUP_DIR}/system-state.txt"

  local repo_dir="/etc/zypp/repos.d"
  [[ "$DISTRO" == "fedora" ]] && repo_dir="/etc/yum.repos.d"

  local p rel dest count=0
  for p in \
    /etc/default/grub \
    /etc/kernel/cmdline \
    /boot/grub2/grub.cfg \
    /boot/grub2/grubenv \
    /boot/loader/entries \
    /etc/modprobe.d \
    /etc/dracut.conf \
    /etc/dracut.conf.d \
    /etc/X11/xorg.conf \
    /etc/X11/xorg.conf.d \
    "$repo_dir"; do
    [[ -e "$p" || -L "$p" ]] || continue
    rel="${p#/}"
    dest="${BACKUP_DIR}/files/${rel}"
    mkdir -p "$(dirname "$dest")"
    cp -a "$p" "$dest" 2>/dev/null || cp -Rp "$p" "$dest"
    echo "$p" >> "${BACKUP_DIR}/manifest.txt"
    count=$((count + 1))
  done
  chmod 0600 "${BACKUP_DIR}/manifest.txt" 2>/dev/null || true
  BACKUP_CREATED=1
  prune_backups_to_limit "$BACKUP_BASE" "$BACKUP_MAX_SLOTS"
  echo ">>> Backup complete (${count} path(s) archived in ${BACKUP_DIR})."
}

# UEFI & Secure Boot detection (MOK signing is ONLY needed for UEFI + Secure Boot)
BOOT_MODE="bios"
SECURE_BOOT=0
MOK_ENROLL_PENDING=0
MOK_CUSTOM_PW_USED=0

check_uefi_secure_boot() {
  BOOT_MODE="bios"
  SECURE_BOOT=0

  if [[ ! -d /sys/firmware/efi ]]; then
    echo ">>> Boot mode: Legacy BIOS — Secure Boot MOK signing is not required (skipping)."
    return 0
  fi

  BOOT_MODE="uefi"
  if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"; then
    SECURE_BOOT=1
    echo ">>> Boot mode: UEFI with Secure Boot ENABLED."
  else
    echo ">>> Boot mode: UEFI with Secure Boot disabled — MOK signing is not required (skipping)."
  fi
}

# Fedora
install_nvidia_fedora() {
  echo "=== Fedora ${FEDORA_VER} NVIDIA Driver Installer ==="

  echo -e "\n[1/6] Detected GPUs:"
  lspci -nn | grep -iE 'vga|3d|display' || true

  echo -e "\n[2/6] Enabling RPM Fusion (Free + Nonfree)..."
  dnf install -y \
    "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${FEDORA_VER}.noarch.rpm" \
    "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${FEDORA_VER}.noarch.rpm" || true

  echo -e "\n[3/6] Installing kernel headers & akmods tooling..."
  dnf install -y kernel-devel kernel-headers akmods kmodtool mokutil openssl vulkan-loader

  check_uefi_secure_boot
  if [[ "$SECURE_BOOT" == "1" ]]; then
    local key_path="/etc/pki/akmods/certs/public_key.der"
    if [[ ! -f "$key_path" ]]; then
      echo ">>> Generating local akmods MOK signing key..."
      kmodgenca -a
    fi
    if ! mokutil --test-key "$key_path" 2>/dev/null | grep -qi "already enrolled"; then
      echo ">>> Enrolling akmods MOK key for UEFI Secure Boot..."
      echo "    You will be asked to create a one-time MOK password (e.g. 'fedora')."
      echo "    On the next reboot, choose: Enroll MOK -> Continue -> Yes -> enter that password."
      mokutil --import "$key_path"
      MOK_ENROLL_PENDING=1
    else
      echo ">>> akmods MOK key is already enrolled."
    fi
  fi

  echo -e "\n[4/6] Select NVIDIA driver branch:"
  echo "  1) Mainline proprietary (akmod-nvidia)        - Turing / RTX 20xx+ (or older Fedora)"
  echo "  2) Open kernel modules  (akmod-nvidia-open)   - Turing / RTX 20xx+ (GSP GPUs only)"
  echo "  3) Legacy 580xx         (akmod-nvidia-580xx)  - Pascal / Maxwell (e.g. Precision 7530 Quadro P1000/P2000/P3200)"
  read -rp "Choose [1-3]: " CHOICE

  local pkgs=()
  case "$CHOICE" in
    1)
      pkgs=(akmod-nvidia xorg-x11-drv-nvidia-cuda libva-nvidia-driver)
      ;;
    2)
      pkgs=(akmod-nvidia-open xorg-x11-drv-nvidia-cuda libva-nvidia-driver)
      ;;
    3)
      if dnf list --available akmod-nvidia-580xx >/dev/null 2>&1; then
        pkgs=(akmod-nvidia-580xx xorg-x11-drv-nvidia-580xx-cuda libva-nvidia-driver)
      else
        echo "[!] akmod-nvidia-580xx not found in repos for Fedora ${FEDORA_VER}; falling back to akmod-nvidia."
        pkgs=(akmod-nvidia xorg-x11-drv-nvidia-cuda libva-nvidia-driver)
      fi
      ;;
    *)
      echo "Invalid choice." >&2
      exit 1
      ;;
  esac

  echo -e "\n[5/6] Installing: ${pkgs[*]}..."
  dnf install -y "${pkgs[@]}"

  echo -e "\n[6/6] Building kernel modules & configuring Wayland/Gamescope KMS..."
  akmods --force
  grubby --update-kernel=ALL --args="nvidia-drm.modeset=1 nvidia-drm.fbdev=1"
  dracut --force
}

# openSUSE Tumbleweed / Slowroll
opensuse_add_kernel_arg() {
  local arg="$1"
  local grub_file="/etc/default/grub"
  [[ -f "$grub_file" ]] || return 1
  if grep -qE "^GRUB_CMDLINE_LINUX_DEFAULT=.*\b${arg}\b" "$grub_file"; then
    return 0
  fi
  if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$grub_file"; then
    sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=\"\(.*\)\"|GRUB_CMDLINE_LINUX_DEFAULT=\"\1 ${arg}\"|" "$grub_file"
  else
    echo "GRUB_CMDLINE_LINUX_DEFAULT=\"${arg}\"" >> "$grub_file"
  fi
}

opensuse_find_nvidia_repo() {
  local repo
  repo="$(LC_ALL=C zypper lr -u 2>/dev/null | awk -F'|' '
    $1 ~ /^[ \t]*[0-9]+[ \t]*$/ && tolower($0) ~ /download\.nvidia\.com/ {
      gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit
    }' || true)"
  if [[ -z "$repo" ]]; then
    repo="$(LC_ALL=C zypper lr -u 2>/dev/null | awk -F'|' '
      $1 ~ /^[ \t]*[0-9]+[ \t]*$/ && tolower($0) ~ /repo-non-free/ {
        gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit
      }' || true)"
  fi
  printf '%s' "$repo"
}

opensuse_trust_nvidia_repo_key() {
  zypper --non-interactive refresh-services >/dev/null 2>&1 || true

  local nv_repo
  nv_repo="$(opensuse_find_nvidia_repo)"

  if [[ -z "$nv_repo" ]]; then
    echo ">>> Refreshing repositories (type 'a' if prompted to always trust the NVIDIA repo key)..."
    if [[ -t 0 ]]; then
      zypper refresh
    else
      zypper --non-interactive --gpg-auto-import-keys refresh
    fi
    return $?
  fi

  zypper --non-interactive modifyrepo -e "$nv_repo" >/dev/null 2>&1 || true

  echo ">>> Importing & trusting NVIDIA repository GPG key (${nv_repo})..."
  if [[ ! -t 0 ]]; then
    zypper --non-interactive --gpg-auto-import-keys refresh -f "$nv_repo"
    return $?
  fi

  echo "    When prompted by zypper for the NVIDIA signing key, type 'a' (trust always) and press Enter."
  while true; do
    if zypper refresh -f "$nv_repo"; then
      echo ">>> NVIDIA repository (${nv_repo}) refreshed and GPG key trusted."
      return 0
    fi
    echo ""
    echo "[!] Failed to refresh NVIDIA repository '${nv_repo}'."
    echo "    (Note: pressing Enter without typing 'a' defaults to 'r' = reject in zypper.)"
    while true; do
      echo "  [1] Retry interactive refresh (type 'a' to always trust the NVIDIA repo key)"
      echo "  [2] Auto-import NVIDIA GPG key (--gpg-auto-import-keys) & refresh"
      echo "  [3] Abort"
      read -rp "Choose [1-3] (default 1): " KEY_CHOICE
      case "${KEY_CHOICE:-1}" in
        1)
          zypper clean -m "$nv_repo" >/dev/null 2>&1 || true
          echo ">>> Retrying — type 'a' (trust always) and press Enter when prompted..."
          break
          ;;
        2)
          zypper clean -m "$nv_repo" >/dev/null 2>&1 || true
          if zypper --non-interactive --gpg-auto-import-keys refresh -f "$nv_repo"; then
            echo ">>> NVIDIA repository (${nv_repo}) refreshed and GPG key imported."
            return 0
          fi
          echo "[!] Auto-import refresh failed for '${nv_repo}'."
          ;;
        3)
          echo "Aborted." >&2
          return 1
          ;;
        *)
          echo "Please enter 1, 2, or 3."
          ;;
      esac
    done
  done
}

opensuse_make_auto_license_zypper_conf() {
  local tmp_cfg
  tmp_cfg="$(mktemp /tmp/steam-ify-zypper-XXXXXX.conf)"
  chmod 0600 "$tmp_cfg"
  if [[ -r /etc/zypp/zypper.conf ]]; then
    awk '
      BEGIN { in_commit = 0; seen_commit = 0; written = 0 }
      /^[ \t]*\[.*\][ \t]*$/ {
        if (in_commit && !written) {
          print "autoAgreeWithLicenses = yes"
          written = 1
        }
        in_commit = ($0 ~ /^[ \t]*\[commit\][ \t]*$/)
        if (in_commit) seen_commit = 1
        print
        next
      }
      in_commit && $0 ~ /^[ \t]*#?[ \t]*autoAgreeWithLicenses[ \t]*=/ {
        if (!written) {
          print "autoAgreeWithLicenses = yes"
          written = 1
        }
        next
      }
      { print }
      END {
        if (in_commit && !written) {
          print "autoAgreeWithLicenses = yes"
        } else if (!seen_commit) {
          print ""
          print "[commit]"
          print "autoAgreeWithLicenses = yes"
        }
      }
    ' /etc/zypp/zypper.conf > "$tmp_cfg"
  else
    printf '[commit]\nautoAgreeWithLicenses = yes\n' > "$tmp_cfg"
  fi
  printf '%s' "$tmp_cfg"
}

opensuse_zypper_inr_auto_license() {
  # Note: zypper's install-new-recommends does not accept --auto-agree-with-licenses
  # on the command line, so pass a temporary config with [commit] autoAgreeWithLicenses = yes.
  (
    local tmp_cfg
    tmp_cfg="$(opensuse_make_auto_license_zypper_conf)"
    trap 'rm -f "${tmp_cfg:-}"' EXIT
    zypper --config "$tmp_cfg" --non-interactive install-new-recommends "$@"
  )
}

opensuse_ensure_mok_enrolled() {
  [[ "$SECURE_BOOT" == "1" ]] || return 0
  command -v mokutil >/dev/null 2>&1 || return 0

  local -a certs=()
  local c
  for c in /usr/share/nvidia-pubkeys/*.der /var/lib/nvidia-pubkeys/*.der; do
    [[ -f "$c" ]] && certs+=("$c")
  done

  local list_new=""
  list_new="$(mokutil --list-new 2>/dev/null || true)"
  if printf '%s\n' "$list_new" | grep -qiE 'nvidia|Issuer:|Subject:'; then
    MOK_ENROLL_PENDING=1
  fi

  # Verify every installed NVIDIA MOK cert is either already enrolled or queued in MokNew.
  # If openSUSE's KMP scriptlet failed to auto-import via --root-pw (e.g. root has no
  # password / is locked, or uses an unsupported shadow hash), fall back to an interactive
  # one-time MOK password via `mokutil --import` without modifying the root account.
  local -a missing_certs=()
  for c in "${certs[@]}"; do
    if mokutil --test-key "$c" 2>/dev/null | grep -qi "already enrolled"; then
      continue
    fi
    local fp=""
    if command -v openssl >/dev/null 2>&1; then
      fp="$(openssl x509 -inform DER -in "$c" -noout -fingerprint -sha1 2>/dev/null | sed 's/^[^=]*=//' | tr '[:upper:]' '[:lower:]' || true)"
    fi
    if [[ -n "$fp" ]] && printf '%s\n' "$list_new" | tr '[:upper:]' '[:lower:]' | grep -qF "$fp"; then
      MOK_ENROLL_PENDING=1
      continue
    fi
    if [[ -z "$fp" ]] && printf '%s\n' "$list_new" | grep -qi "nvidia"; then
      MOK_ENROLL_PENDING=1
      continue
    fi
    missing_certs+=("$c")
  done

  if (( ${#missing_certs[@]} == 0 )); then
    if [[ "$MOK_ENROLL_PENDING" == "1" ]]; then
      echo ">>> NVIDIA MOK key is queued for UEFI Secure Boot enrollment on next reboot (via root password)."
    elif (( ${#certs[@]} > 0 )); then
      echo ">>> NVIDIA MOK key is already enrolled for UEFI Secure Boot."
    fi
    return 0
  fi

  echo ""
  echo "=============================================================================="
  echo " [!] NVIDIA MOK key was NOT auto-queued by openSUSE KMP!"
  echo "------------------------------------------------------------------------------"
  echo " This commonly happens when the 'root' account has no password / is locked"
  echo " (so openSUSE's automatic 'mokutil --import --root-pw' could not run)."
  echo " You do NOT need to set a system root password — create a simple one-time"
  echo " MOK enrollment password below (use plain US-keyboard letters/numbers, e.g."
  echo " 'opensuse'). You will enter this same password once on the blue MOK Manager"
  echo " screen on the next reboot."
  echo "=============================================================================="
  if mokutil --import "${missing_certs[@]}"; then
    MOK_ENROLL_PENDING=1
    MOK_CUSTOM_PW_USED=1
    echo ">>> NVIDIA MOK key queued with your one-time MOK password."
  else
    echo "[!] WARNING: Failed to queue NVIDIA MOK key(s): ${missing_certs[*]}" >&2
    echo "    Run manually before rebooting: sudo mokutil --import ${missing_certs[*]}" >&2
  fi
}

install_nvidia_opensuse() {
  echo "=== ${DISTRO_PRETTY} NVIDIA Driver Installer ==="

  local kflavor="default"
  if [[ "$(uname -r)" == *-longterm* ]]; then
    kflavor="longterm"
  fi

  echo -e "\n[1/6] Detected GPUs (kernel flavor: ${kflavor}):"
  lspci -nn | grep -iE 'vga|3d|display' || true

  echo -e "\n[2/6] Enabling official openSUSE NVIDIA repository..."
  local repo_pkg="openSUSE-repos-Tumbleweed-NVIDIA"
  local repo_url="https://download.nvidia.com/opensuse/tumbleweed"
  if [[ "$DISTRO_ID" == "opensuse-slowroll" ]]; then
    repo_pkg="openSUSE-repos-Slowroll-NVIDIA"
  elif [[ "$DISTRO_ID" == "opensuse-leap" || "$DISTRO_PRETTY" == *Leap* ]]; then
    repo_pkg="openSUSE-repos-Leap-NVIDIA"
    repo_url='https://download.nvidia.com/opensuse/leap/$releasever'
  fi

  local existing_nv_repo
  existing_nv_repo="$(opensuse_find_nvidia_repo)"
  if [[ -n "$existing_nv_repo" ]]; then
    echo ">>> NVIDIA repository already configured (${existing_nv_repo})."
  else
    zypper --non-interactive refresh || true
    if zypper --non-interactive install "$repo_pkg"; then
      echo ">>> Installed ${repo_pkg}."
    else
      echo ">>> ${repo_pkg} unavailable; adding official NVIDIA repo directly (${repo_url})..."
      zypper --non-interactive ar -cfp 90 "$repo_url" NVIDIA || true
    fi
  fi

  opensuse_trust_nvidia_repo_key
  if ! zypper --non-interactive --gpg-auto-import-keys refresh; then
    echo "WARNING: One or more zypper repositories failed to refresh; continuing with healthy repositories..." >&2
  fi

  echo -e "\n[3/6] Installing Vulkan loader & Secure Boot tooling..."
  zypper --non-interactive install libvulkan1 libvulkan1-32bit mokutil || true

  check_uefi_secure_boot
  if [[ "$SECURE_BOOT" == "1" ]]; then
    echo "    - Open kernel modules (signed G07/G06 KMP) are pre-signed by openSUSE (no manual MOK enrollment needed)."
    echo "    - Proprietary G06 KMP queues a MOK key during install; enroll it on the blue MOK Manager screen on next reboot."
  fi

  echo -e "\n[4/6] Select NVIDIA driver branch for openSUSE (${kflavor} kernel):"
  echo "  1) Auto-detect via openSUSE modalias (Recommended — picks exact G07/G06 driver for your GPU)"
  echo "  2) Open kernel modules (G07 / G06 signed KMP) - Turing / GTX 16xx / RTX 20xx+ (GSP GPUs)"
  echo "  3) Proprietary G06 / 580xx (nvidia-driver-G06) - Pascal / Maxwell / Volta (e.g. GTX 9xx/10xx, Quadro P-series)"
  read -rp "Choose [1-3] (default 1): " CHOICE
  CHOICE="${CHOICE:-1}"

  echo -e "\n[5/6] Installing NVIDIA driver & 32-bit Steam/Vulkan libraries..."
  case "$CHOICE" in
    1)
      local nv_repo
      nv_repo="$(opensuse_find_nvidia_repo)"
      if [[ -n "$nv_repo" ]]; then
        opensuse_zypper_inr_auto_license --repo "$nv_repo"
      else
        opensuse_zypper_inr_auto_license
      fi
      # Ensure 32-bit GL/compute libraries are present for 32-bit Steam/Proton games
      if rpm -q nvidia-gl-G07 >/dev/null 2>&1 || rpm -q nvidia-userspace-meta-G07 >/dev/null 2>&1; then
        zypper --non-interactive install --auto-agree-with-licenses nvidia-gl-G07-32bit nvidia-compute-G07-32bit || true
      elif rpm -q nvidia-gl-G06 >/dev/null 2>&1 || rpm -q nvidia-userspace-meta-G06 >/dev/null 2>&1; then
        zypper --non-interactive install --auto-agree-with-licenses nvidia-gl-G06-32bit nvidia-compute-G06-32bit || true
      fi
      ;;
    2)
      if zypper --non-interactive se -x "nvidia-open-driver-G07-signed-kmp-${kflavor}" >/dev/null 2>&1; then
        echo ">>> Selecting G07 open signed kernel module + G07 userspace..."
        zypper --non-interactive install --auto-agree-with-licenses \
          "nvidia-open-driver-G07-signed-kmp-${kflavor}" \
          nvidia-userspace-meta-G07 nvidia-gl-G07-32bit nvidia-compute-G07-32bit
      else
        echo ">>> Selecting G06 open signed kernel module + G06 userspace..."
        if zypper --non-interactive se -x nvidia-userspace-meta-G06 >/dev/null 2>&1; then
          zypper --non-interactive install --auto-agree-with-licenses \
            "nvidia-open-driver-G06-signed-kmp-${kflavor}" \
            nvidia-userspace-meta-G06 nvidia-gl-G06-32bit nvidia-compute-G06-32bit
        else
          zypper --non-interactive install --auto-agree-with-licenses \
            "nvidia-open-driver-G06-signed-kmp-${kflavor}" \
            nvidia-gl-G06 nvidia-gl-G06-32bit nvidia-compute-G06 nvidia-compute-G06-32bit \
            nvidia-video-G06 nvidia-video-G06-32bit
        fi
      fi
      ;;
    3)
      echo ">>> Selecting G06 (580xx) proprietary kernel module + G06 userspace (Pascal/Maxwell/Volta)..."
      if zypper --non-interactive se -x nvidia-userspace-meta-G06 >/dev/null 2>&1; then
        zypper --non-interactive install --auto-agree-with-licenses \
          "nvidia-driver-G06-kmp-${kflavor}" \
          nvidia-userspace-meta-G06 nvidia-gl-G06-32bit nvidia-compute-G06-32bit
      else
        zypper --non-interactive install --auto-agree-with-licenses \
          "nvidia-driver-G06-kmp-${kflavor}" \
          nvidia-gl-G06 nvidia-gl-G06-32bit nvidia-compute-G06 nvidia-compute-G06-32bit \
          nvidia-video-G06 nvidia-video-G06-32bit
      fi
      ;;
    *)
      echo "Invalid choice." >&2
      exit 1
      ;;
  esac

  # Verify openSUSE KMP MOK enrollment under UEFI Secure Boot (auto-fallback if --root-pw failed)
  opensuse_ensure_mok_enrolled

  echo -e "\n[6/6] Configuring Wayland/Gamescope KMS (nvidia-drm.modeset=1 nvidia-drm.fbdev=1)..."
  if [[ -f /etc/default/grub ]]; then
    opensuse_add_kernel_arg "nvidia-drm.modeset=1"
    opensuse_add_kernel_arg "nvidia-drm.fbdev=1"

    if command -v sdbootutil >/dev/null 2>&1 && [[ -d /boot/efi/loader ]]; then
      sdbootutil add-all-kernels || sdbootutil update-all-entries || true
    elif command -v grub2-mkconfig >/dev/null 2>&1 && [[ -d /boot/grub2 ]]; then
      grub2-mkconfig -o /boot/grub2/grub.cfg
    else
      echo "[!] Could not auto-regenerate bootloader config; verify /etc/default/grub manually."
    fi
  elif command -v sdbootutil >/dev/null 2>&1 && [[ -f /etc/kernel/cmdline ]]; then
    grep -q 'nvidia-drm.modeset=1' /etc/kernel/cmdline || sed -i 's|$| nvidia-drm.modeset=1|' /etc/kernel/cmdline
    grep -q 'nvidia-drm.fbdev=1' /etc/kernel/cmdline || sed -i 's|$| nvidia-drm.fbdev=1|' /etc/kernel/cmdline
    sdbootutil update-all-entries || true
  fi

  dracut --force
}

# Main Execution
detect_distro
create_nvidia_backup_snapshot

if [[ "$DISTRO" == "fedora" ]]; then
  install_nvidia_fedora
else
  install_nvidia_opensuse
fi

echo -e "\n=== Verification ==="
if modinfo -F version nvidia >/dev/null 2>&1; then
  echo "Built NVIDIA kernel module version: $(modinfo -F version nvidia)"
else
  echo "[!] Module not yet visible for running kernel ($(uname -r))."
  if [[ "$DISTRO" == "fedora" ]]; then
    echo "    If a newer kernel was just installed, reboot into it and run: sudo akmods --force"
  else
    echo "    If a newer kernel was just installed, reboot into it so the matching KMP loads."
  fi
fi

if [[ "$BACKUP_CREATED" == "1" ]]; then
  echo -e "\nPre-install backup saved at: ${BACKUP_DIR}"
fi
if [[ "$MOK_ENROLL_PENDING" == "1" ]]; then
  echo ""
  echo "[!] ACTION REQUIRED ON REBOOT (UEFI Secure Boot MOK Enrollment):"
  echo "    1. Reboot your PC."
  echo "    2. On the blue MOK Manager screen, choose: Enroll MOK -> Continue -> Yes."
  if [[ "$DISTRO" == "fedora" || "$MOK_CUSTOM_PW_USED" == "1" ]]; then
    echo "    3. Enter the one-time MOK password you created during setup (US keyboard layout), then reboot."
  else
    echo "    3. Enter your root password (US keyboard layout), then reboot."
  fi
  echo "    4. After booting into Linux, verify with: nvidia-smi"
else
  echo "Done! Reboot now, then verify with: nvidia-smi"
fi
