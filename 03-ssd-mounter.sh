#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo bash $0" >&2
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

USER_UID="$(id -u "$TARGET_USER")"
USER_GID="$(id -g "$TARGET_USER")"

# Find the parent disk hosting / so we don't accidentally list OS partitions
ROOT_SRC="$(findmnt -no SOURCE / | sed 's/\[.*\]//')"
ROOT_PKNAME="$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null || true)"
while [[ -n "$ROOT_PKNAME" ]] && lsblk -no PKNAME "/dev/$ROOT_PKNAME" >/dev/null 2>&1; do
  NEXT_PK="$(lsblk -no PKNAME "/dev/$ROOT_PKNAME" | head -n1)"
  [[ -z "$NEXT_PK" ]] && break
  ROOT_PKNAME="$NEXT_PK"
done

declare -a CAND_DEV CAND_SIZE CAND_FSTYPE CAND_UUID CAND_LABEL CAND_MNT CAND_MODEL CAND_IN_FSTAB
declare -a MOUNTED_THIS_RUN=()

fstab_active() {
  grep -v '^[[:space:]]*#' /etc/fstab 2>/dev/null || true
}

scan_candidates() {
  CAND_DEV=()
  CAND_SIZE=()
  CAND_FSTYPE=()
  CAND_UUID=()
  CAND_LABEL=()
  CAND_MNT=()
  CAND_MODEL=()
  CAND_IN_FSTAB=()

  local line NAME PKNAME TYPE SIZE FSTYPE UUID LABEL MOUNTPOINT MODEL in_fstab
  while IFS= read -r line; do
    NAME="" PKNAME="" TYPE="" SIZE="" FSTYPE="" UUID="" LABEL="" MOUNTPOINT=""
    eval "$line"
    # Keep only real partitions with a filesystem + UUID, excluding root disk, swap, and EFI
    [[ "${TYPE:-}" != "part" ]] && continue
    [[ -z "${FSTYPE:-}" || -z "${UUID:-}" ]] && continue
    [[ "${FSTYPE}" == "swap" || "${FSTYPE}" == "vfat" || "${FSTYPE}" == "crypto_LUKS" ]] && continue
    [[ -n "$ROOT_PKNAME" && "${PKNAME:-}" == "$ROOT_PKNAME" ]] && continue
    [[ "${MOUNTPOINT:-}" == "/" || "${MOUNTPOINT:-}" == "/boot"* ]] && continue

    MODEL=""
    if [[ -n "${PKNAME:-}" && -b "/dev/${PKNAME}" ]]; then
      MODEL="$(lsblk -dno MODEL "/dev/${PKNAME}" 2>/dev/null | xargs || true)"
    fi
    [[ -z "$MODEL" ]] && MODEL="Unknown"

    if fstab_active | grep -q "UUID=${UUID}"; then
      in_fstab="yes"
    else
      in_fstab="no"
    fi

    CAND_DEV+=("$NAME")
    CAND_SIZE+=("${SIZE:-?}")
    CAND_FSTYPE+=("$FSTYPE")
    CAND_UUID+=("$UUID")
    CAND_LABEL+=("${LABEL:-<no-label>}")
    CAND_MNT+=("${MOUNTPOINT:-<unmounted>}")
    CAND_MODEL+=("$MODEL")
    CAND_IN_FSTAB+=("$in_fstab")
  done < <(lsblk -P -p -o NAME,PKNAME,TYPE,SIZE,FSTYPE,UUID,LABEL,MOUNTPOINT)
}

print_candidates() {
  echo ""
  printf "%-4s %-16s %-8s %-8s %-14s %-16s %-8s %s\n" "#" "DEVICE" "SIZE" "FSTYPE" "LABEL" "MOUNTED" "FSTAB" "MODEL"
  echo "----------------------------------------------------------------------------------------------------"
  local i
  for i in "${!CAND_DEV[@]}"; do
    printf "%-4d %-16s %-8s %-8s %-14s %-16s %-8s %s\n" \
      "$((i + 1))" "${CAND_DEV[$i]}" "${CAND_SIZE[$i]}" "${CAND_FSTYPE[$i]}" \
      "${CAND_LABEL[$i]}" "${CAND_MNT[$i]}" "${CAND_IN_FSTAB[$i]}" "${CAND_MODEL[$i]}"
  done
}

suggest_mount_point() {
  local label="$1"
  local clean_label="" candidate="" n=2

  if [[ "$label" != "<no-label>" ]]; then
    clean_label="$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+|-+$//g')"
  fi

  if [[ -n "$clean_label" ]] && ! fstab_active | grep -qE "[[:space:]]/mnt/${clean_label}[[:space:]]"; then
    echo "/mnt/${clean_label}"
    return 0
  fi

  if ! fstab_active | grep -qE "[[:space:]]/mnt/games[[:space:]]"; then
    echo "/mnt/games"
    return 0
  fi

  while fstab_active | grep -qE "[[:space:]]/mnt/games${n}[[:space:]]"; do
    n=$((n + 1))
  done
  echo "/mnt/games${n}"
}

count_unconfigured() {
  local i count=0
  for i in "${!CAND_IN_FSTAB[@]}"; do
    [[ "${CAND_IN_FSTAB[$i]}" == "no" ]] && count=$((count + 1))
  done
  echo "$count"
}

mount_partition_by_index() {
  local idx="$1"
  local dev="${CAND_DEV[$idx]}"
  local fstype="${CAND_FSTYPE[$idx]}"
  local uuid="${CAND_UUID[$idx]}"
  local label="${CAND_LABEL[$idx]}"
  local cur_mnt="${CAND_MNT[$idx]}"

  echo ""
  echo "--- Configuring ${dev} (${CAND_SIZE[$idx]}, ${fstype}, label: ${label}) ---"

  if fstab_active | grep -q "UUID=${uuid}"; then
    echo "[!] UUID=${uuid} (${dev}) already exists in /etc/fstab:"
    fstab_active | grep "UUID=${uuid}"
    echo "Skipping ${dev}."
    return 0
  fi

  local default_mnt mount_point
  default_mnt="$(suggest_mount_point "$label")"
  read -rp "Mount point [${default_mnt}]: " mount_point
  mount_point="${mount_point:-$default_mnt}"

  if [[ "$mount_point" != /* ]]; then
    echo "[!] Mount point must be an absolute path (e.g. /mnt/games). Skipping ${dev}." >&2
    return 1
  fi

  if fstab_active | grep -qE "[[:space:]]${mount_point}[[:space:]]"; then
    echo "[!] Mount point '${mount_point}' already exists in /etc/fstab:" >&2
    fstab_active | grep -E "[[:space:]]${mount_point}[[:space:]]" >&2
    echo "Skipping ${dev}."
    return 1
  fi

  local fs_field opts pass needs_chown
  case "$fstype" in
    ext4)
      fs_field="ext4"
      opts="defaults,nofail,noatime,x-systemd.device-timeout=5s"
      pass="2"
      needs_chown=1
      ;;
    btrfs)
      fs_field="btrfs"
      opts="defaults,nofail,noatime,compress=zstd:1,x-systemd.device-timeout=5s"
      pass="0"
      needs_chown=1
      ;;
    xfs)
      fs_field="xfs"
      opts="defaults,nofail,noatime,x-systemd.device-timeout=5s"
      pass="2"
      needs_chown=1
      ;;
    ntfs)
      if modprobe -n ntfs3 >/dev/null 2>&1 || grep -q '[[:space:]]ntfs3$' /proc/filesystems 2>/dev/null; then
        fs_field="ntfs3"
      elif command -v ntfs-3g >/dev/null 2>&1; then
        fs_field="ntfs-3g"
      else
        fs_field="ntfs3"
      fi
      opts="uid=${USER_UID},gid=${USER_GID},rw,exec,umask=000,nofail,x-systemd.device-timeout=5s"
      pass="0"
      needs_chown=0
      echo "[!] Note: NTFS + Proton can break prefixes unless 'compatdata' is symlinked to your Linux home drive."
      ;;
    exfat)
      fs_field="exfat"
      opts="uid=${USER_UID},gid=${USER_GID},rw,exec,umask=000,nofail,x-systemd.device-timeout=5s"
      pass="0"
      needs_chown=0
      ;;
    *)
      echo "[!] Unsupported filesystem '${fstype}' on ${dev}. Skipping." >&2
      return 1
      ;;
  esac

  local fstab_line="UUID=${uuid}  ${mount_point}  ${fs_field}  ${opts}  0  ${pass}"
  echo -e "\nPlanned /etc/fstab entry:\n  ${fstab_line}"
  read -rp "Proceed with ${dev} -> ${mount_point}? [y/N]: " confirm
  if [[ "${confirm,,}" != "y" ]]; then
    echo "Skipped ${dev}."
    return 0
  fi

  if [[ "$cur_mnt" != "<unmounted>" ]]; then
    echo "Unmounting ${dev} from ${cur_mnt}..."
    umount "$dev"
  fi

  mkdir -p "$mount_point"

  local backup="/etc/fstab.bak.$(date +%Y%m%d-%H%M%S)"
  cp -a /etc/fstab "$backup"
  echo "Backed up /etc/fstab -> ${backup}"

  echo "$fstab_line" >> /etc/fstab
  systemctl daemon-reload

  echo "Testing mount for ${mount_point}..."
  if ! mount "$mount_point" || ! findmnt "$mount_point" >/dev/null 2>&1; then
    echo "[!] Mount test failed for ${dev} (${mount_point})! Restoring /etc/fstab from ${backup}..." >&2
    cp -a "$backup" /etc/fstab
    systemctl daemon-reload
    return 1
  fi

  if [[ "$needs_chown" -eq 1 ]]; then
    chown "${TARGET_USER}:${TARGET_USER}" "$mount_point"
  fi

  echo "Mounted successfully: ${dev} -> ${mount_point}"
  findmnt "$mount_point"
  MOUNTED_THIS_RUN+=("$mount_point")
}

# ==============================================================================
# Main Loop
# ==============================================================================
echo "=== Interactive Multi-Drive SSD/HDD Auto-Mounter (user: ${TARGET_USER}) ==="
echo "Scanning for candidate non-OS partitions..."

while true; do
  scan_candidates

  if [[ ${#CAND_DEV[@]} -eq 0 ]]; then
    echo -e "\n[!] No formatted secondary partitions found (excluding OS disk '/dev/${ROOT_PKNAME:-unknown}')."
    echo "Available disks on this machine:"
    lsblk -d -o NAME,SIZE,MODEL,TRAN | grep -vE 'loop|zram' || true
    echo -e "\nIf a drive is brand new/unformatted, format it first (e.g. via KDE Partition Manager or GNOME Disks as ext4 or btrfs), then re-run this script."
    exit 1
  fi

  print_candidates

  REMAINING="$(count_unconfigured)"
  if [[ "$REMAINING" -eq 0 ]]; then
    echo -e "\nAll detected secondary partitions are already configured in /etc/fstab."
    break
  fi

  echo ""
  echo "Tip: Enter a single number (e.g. '1'), multiple numbers (e.g. '1 2 3' or '1,2'),"
  echo "     'a' to configure all unconfigured drives (${REMAINING} remaining), or 'q' to finish."
  read -rp "Select partition(s) to auto-mount: " SELECTION
  [[ "${SELECTION,,}" == "q" || -z "$SELECTION" ]] && break

  declare -a TARGET_INDICES=()
  if [[ "${SELECTION,,}" == "a" ]]; then
    for i in "${!CAND_IN_FSTAB[@]}"; do
      [[ "${CAND_IN_FSTAB[$i]}" == "no" ]] && TARGET_INDICES+=("$i")
    done
  else
    SELECTION="${SELECTION//,/ }"
    for tok in $SELECTION; do
      if ! [[ "$tok" =~ ^[0-9]+$ ]] || (( tok < 1 || tok > ${#CAND_DEV[@]} )); then
        echo "[!] Ignoring invalid selection: '$tok'" >&2
        continue
      fi
      TARGET_INDICES+=("$((tok - 1))")
    done
  fi

  if [[ ${#TARGET_INDICES[@]} -eq 0 ]]; then
    echo "No valid partitions selected."
    continue
  fi

  for idx in "${TARGET_INDICES[@]}"; do
    mount_partition_by_index "$idx" || true
  done

  # Re-scan and check if there are more drives the user wants to mount
  scan_candidates
  REMAINING="$(count_unconfigured)"
  if [[ "$REMAINING" -eq 0 ]]; then
    echo -e "\nAll remaining secondary partitions are now configured in /etc/fstab."
    break
  fi

  echo ""
  read -rp "Mount more drives? (${REMAINING} unconfigured remaining) [y/N]: " MORE_DRIVES
  [[ "${MORE_DRIVES,,}" == "y" ]] || break
done

if [[ ${#MOUNTED_THIS_RUN[@]} -gt 0 ]]; then
  echo -e "\n=== Summary of Newly Mounted Drives ==="
  for mnt in "${MOUNTED_THIS_RUN[@]}"; do
    findmnt "$mnt" || true
  done
  echo -e "\nNext step: In Desktop Mode, open Steam -> Settings -> Storage -> Add Drive and add:"
  for mnt in "${MOUNTED_THIS_RUN[@]}"; do
    echo "  - ${mnt}"
  done
  echo "(Steam will remember all added drives permanently in Gaming Mode.)"
else
  echo -e "\nNo new drives were mounted."
fi
