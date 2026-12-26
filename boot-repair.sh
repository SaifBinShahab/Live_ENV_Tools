#!/usr/bin/env bash
# Diagnose and repair GRUB2 boot configuration on a mounted target system.
# Auto-detects the EFI System Partition and a separate /boot from the target
# fstab, mounted state, or disk layout, mounts what is missing, and reinstalls
# GRUB2 (plus its configuration) after explicit confirmation. On Fedora-family
# UEFI systems it reinstalls the signed shim/grub2 packages instead of running
# grub2-install, preserving Secure Boot. Built for live ISO sessions.
set -Eeuo pipefail
IFS=$'\n\t'

TARGET_ROOT="${TARGET_ROOT:-/mnt}"
MODE=auto
REINSTALL=0
ASSUME_YES=0
DRY_RUN=0

ESP_GUID=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
CHROOT_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

log()  { printf '[*] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $0 [options]

Inspect the GRUB2 setup of a mounted target system, auto-detect its EFI System
Partition and /boot partition, and optionally reinstall GRUB2.

Options:
  --reinstall          Reinstall GRUB2 and regenerate grub.cfg (asks first);
                       Fedora UEFI uses signed package reinstall, not grub2-install
  -t, --target DIR     Target root mount point (default: $TARGET_ROOT)
  --mode MODE          Boot mode: auto, efi, or bios (default: $MODE)
  -y, --yes            Assume yes for confirmation prompts
  -n, --dry-run        Print actions instead of running them
  -h, --help           Show this help

If DIR is not mounted, the script runs mount-system-disk.sh (when available)
to detect and mount the target system first.
EOF
}

while (($#)); do
  case $1 in
    --reinstall)  REINSTALL=1; shift ;;
    -t|--target)  [[ $# -ge 2 ]] || die "$1 needs an argument"; TARGET_ROOT=$2; shift 2 ;;
    --mode)       [[ $# -ge 2 ]] || die "$1 needs an argument"; MODE=$2; shift 2 ;;
    -y|--yes)     ASSUME_YES=1; shift ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            die "Unknown option: $1 (try --help)" ;;
  esac
done

case $MODE in
  auto|efi|bios) ;;
  *) die "Invalid mode '$MODE' (use auto, efi, or bios)." ;;
esac

confirm() {
  ((ASSUME_YES)) && return 0
  local ans
  IFS=$' \t\n' read -r -p "$1 [y/N] " ans || return 1
  [[ ${ans,,} == y || ${ans,,} == yes ]]
}

run() {
  if ((DRY_RUN)); then
    printf '[dry-run]'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

require() { command -v "$1" >/dev/null 2>&1 || die "Required command '$1' not found."; }

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  die "Bash 4.4+ is required (empty arrays under 'set -u')."
fi
((EUID == 0)) || die "Run as root (live ISO session)."
for c in awk blkid chroot env findfs findmnt grep head lsblk mkdir mount sed tr umount; do
  require "$c"
done
[[ $TARGET_ROOT == /* ]] || die "Target must be an absolute path."
[[ $TARGET_ROOT != / ]] || die "Refusing to operate on the live system's own root (/)."

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
declare -a MOUNTED_BY_US=()
cleanup() {
  local i m
  for ((i=${#MOUNTED_BY_US[@]}-1; i>=0; i--)); do
    m=${MOUNTED_BY_US[$i]}
    if is_mountpoint "$m"; then
      umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || warn "Could not unmount $m"
    fi
  done
}
trap cleanup EXIT

is_mountpoint() { findmnt -rn -M "$1" >/dev/null 2>&1; }
mounted_source() { findmnt -no SOURCE -M "$1" 2>/dev/null | head -n1 || true; }
blk_field() { blkid -o value -s "$1" "$2" 2>/dev/null | head -n1 || true; }
lsb_field() { lsblk -n -o "$1" "$2" 2>/dev/null | head -n1 | tr -d '[:space:]' || true; }

resolve_spec() {
  local spec=$1 dev=""
  spec=${spec#\"}; spec=${spec%\"}
  case $spec in
    UUID=*|PARTUUID=*|LABEL=*|PARTLABEL=*)
      dev=$(findfs "$spec" 2>/dev/null || true)
      ;;
    /dev/*)
      [[ -e $spec ]] && dev=$spec
      ;;
  esac
  printf '%s\n' "$dev"
}

# Look up a mount point in the target's fstab; results go to FSTAB_* globals.
FSTAB_SPEC=""; FSTAB_TYPE=""; FSTAB_OPTS=""
fstab_lookup() {
  local want=$1 spec mp fstype opts rest
  FSTAB_SPEC=""; FSTAB_TYPE=""; FSTAB_OPTS=""
  [[ -r $TARGET_ROOT/etc/fstab ]] || return 1
  while IFS=$' \t' read -r spec mp fstype opts rest; do
    [[ -z ${spec:-} || $spec == \#* ]] && continue
    if [[ $mp == "$want" ]]; then
      spec=${spec#\"}; spec=${spec%\"}
      FSTAB_SPEC=$spec; FSTAB_TYPE=$fstype; FSTAB_OPTS=$opts
      return 0
    fi
  done < "$TARGET_ROOT/etc/fstab"
  return 1
}

sanitize_opts() {
  local opts=$1 o
  local -a in=() out=()
  IFS=',' read -r -a in <<< "$opts"
  for o in "${in[@]}"; do
    case $o in
      x-systemd.*|nofail|noauto|defaults|auto) ;;
      *) [[ -n $o ]] && out+=("$o") ;;
    esac
  done
  local IFS=,
  printf '%s\n' "${out[*]}"
}

find_target_cmd() {
  local n rel
  for n in "$@"; do
    for rel in "/usr/sbin/$n" "/sbin/$n" "/usr/bin/$n" "/bin/$n"; do
      if [[ -x "$TARGET_ROOT$rel" ]]; then
        printf '%s\n' "$rel"
        return 0
      fi
    done
  done
  return 1
}

parent_disks() {
  lsblk -sno NAME,TYPE "$1" 2>/dev/null | awk '$2=="disk"{print "/dev/"$1}' || true
}

get_parts() {
  lsblk -ln -o NAME,TYPE "$1" 2>/dev/null | awk '$2=="part"{print "/dev/"$1}' || true
}

get_disks() {
  lsblk -dn -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print "/dev/"$1}' || true
}

# ---------------------------------------------------------------------------
# Locate the mounted target system (auto-mounting it if needed)
# ---------------------------------------------------------------------------
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

if ! is_mountpoint "$TARGET_ROOT"; then
  if ((DRY_RUN)); then
    die "Target root $TARGET_ROOT is not mounted; mount it first or omit --dry-run to auto-mount."
  fi
  MOUNT_TOOL="$SCRIPT_DIR/mount-system-disk.sh"
  if [[ -x $MOUNT_TOOL ]]; then
    log "Target root $TARGET_ROOT is not mounted; auto-mounting via mount-system-disk.sh..."
    mount_args=(-t "$TARGET_ROOT")
    ((ASSUME_YES)) && mount_args+=(-y)
    "$MOUNT_TOOL" "${mount_args[@]}" || die "mount-system-disk.sh failed."
  else
    die "Target root $TARGET_ROOT is not mounted and mount-system-disk.sh was not found next to this script."
  fi
fi

is_mountpoint "$TARGET_ROOT" || die "$TARGET_ROOT is still not a mountpoint."
[[ -d $TARGET_ROOT/etc ]] || die "$TARGET_ROOT does not look like a Linux root (no /etc)."

ROOT_SRC=$(mounted_source "$TARGET_ROOT")
ROOT_SRC=${ROOT_SRC%%\[*}
[[ -n $ROOT_SRC ]] || die "Could not determine the device mounted at $TARGET_ROOT."

log "Target root: $TARGET_ROOT ($ROOT_SRC)"

# Target distribution, used to pick the distro-appropriate GRUB2 install method.
TARGET_ID=""; TARGET_ID_LIKE=""
if [[ -r $TARGET_ROOT/etc/os-release ]]; then
  TARGET_ID=$(awk -F= '$1=="ID"{gsub(/"/, "", $2); print $2; exit}' "$TARGET_ROOT/etc/os-release")
  TARGET_ID_LIKE=$(awk -F= '$1=="ID_LIKE"{gsub(/"/, "", $2); print $2; exit}' "$TARGET_ROOT/etc/os-release")
fi
IS_FEDORA_FAMILY=0
case " ${TARGET_ID} ${TARGET_ID_LIKE} " in
  *" fedora "*|*" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*)
    IS_FEDORA_FAMILY=1
    ;;
esac

# ---------------------------------------------------------------------------
# Detect a separate /boot partition
# ---------------------------------------------------------------------------
BOOT_DEV=""; BOOT_TYPE=""; BOOT_OPTS=""; BOOT_NEEDS_MOUNT=0
if ! is_mountpoint "$TARGET_ROOT/boot" && fstab_lookup /boot; then
  BOOT_SPEC=$FSTAB_SPEC; BOOT_TYPE=$FSTAB_TYPE; BOOT_OPTS=$FSTAB_OPTS
  BOOT_DEV=$(resolve_spec "$BOOT_SPEC")
  if [[ -b $BOOT_DEV ]]; then
    BOOT_OPTS=$(sanitize_opts "$BOOT_OPTS")
    BOOT_NEEDS_MOUNT=1
  else
    warn "fstab /boot entry ($BOOT_SPEC) could not be resolved; assuming /boot is on the root filesystem."
    BOOT_DEV=""
  fi
fi

# ---------------------------------------------------------------------------
# Detect the EFI System Partition (mounted, fstab, then disk scan)
# ---------------------------------------------------------------------------
ESP_DEV=""; ESP_MP=""; ESP_TYPE=""; ESP_OPTS=""; ESP_NEEDS_MOUNT=0
ESP_EXPECTED=0

is_esp_partition() {
  local dev=$1 pt fl ft
  pt=$(lsb_field PARTTYPE "$dev"); pt=${pt,,}
  fl=$(lsb_field PARTFLAGS "$dev"); fl=${fl,,}
  ft=$(blk_field TYPE "$dev"); ft=${ft,,}
  [[ $pt == "$ESP_GUID" ]] && return 0
  [[ $ft =~ ^(vfat|fat|fat16|fat32)$ && ( $fl == *esp* || $fl == *boot* ) ]] && return 0
  return 1
}

# 1) Already mounted under the target at the conventional locations.
for mp in /boot/efi /efi; do
  if is_mountpoint "$TARGET_ROOT$mp"; then
    ESP_MP=$mp
    ESP_DEV=$(mounted_source "$TARGET_ROOT$mp")
    [[ -n $ESP_DEV ]] && break
  fi
done

# 2) Target fstab entry.
if [[ -z $ESP_DEV ]]; then
  for mp in /boot/efi /efi; do
    if fstab_lookup "$mp"; then
      ESP_EXPECTED=1
      esp_spec=$FSTAB_SPEC
      cand=$(resolve_spec "$esp_spec")
      if [[ -b $cand ]]; then
        ESP_DEV=$cand
        ESP_MP=$mp
        ESP_TYPE=$FSTAB_TYPE
        ESP_OPTS=$(sanitize_opts "$FSTAB_OPTS")
        break
      else
        warn "fstab $mp entry ($esp_spec) could not be resolved."
      fi
    fi
  done
fi

# 3) Scan disks for an ESP, preferring the disk that holds the root device.
if [[ -z $ESP_DEV ]]; then
  declare -a root_disks=() esp_opts=()
  mapfile -t root_disks < <(parent_disks "$ROOT_SRC")
  for scope in root all; do
    esp_opts=()
    if [[ $scope == root ]]; then
      [[ ${#root_disks[@]} -gt 0 ]] || continue
      disks=("${root_disks[@]}")
    else
      mapfile -t disks < <(get_disks)
    fi
    for disk in "${disks[@]}"; do
      while IFS= read -r part; do
        [[ -n $part ]] || continue
        if is_esp_partition "$part"; then
          dup=0
          for seen in "${esp_opts[@]}"; do [[ $seen == "$part" ]] && dup=1; done
          ((dup)) || esp_opts+=("$part")
        fi
      done < <(get_parts "$disk")
    done
    ((${#esp_opts[@]})) && break
  done

  if ((${#esp_opts[@]} == 1)); then
    ESP_DEV=${esp_opts[0]}
  elif ((${#esp_opts[@]} > 1)); then
    log "Multiple EFI System Partitions found:"
    PS3="Select ESP number: "
    select pick in "${esp_opts[@]}"; do
      [[ -n ${pick:-} ]] && { ESP_DEV=$pick; break; }
    done
  fi
  if [[ -n $ESP_DEV ]]; then
    ESP_MP=/boot/efi
    ESP_TYPE=$(blk_field TYPE "$ESP_DEV")
  fi
fi

# Normalize ESP state once a device is known.
if [[ -n $ESP_DEV ]]; then
  ESP_EXPECTED=1
  [[ -n $ESP_MP ]] || ESP_MP=/boot/efi
  if ! is_mountpoint "$TARGET_ROOT$ESP_MP"; then
    ESP_NEEDS_MOUNT=1
    if [[ -z $ESP_TYPE ]]; then
      ESP_TYPE=$(blk_field TYPE "$ESP_DEV")
    fi
    if [[ -z $ESP_OPTS ]]; then
      ESP_OPTS=umask=0077
    fi
  fi
fi

# Decide whether the target boots via UEFI or legacy BIOS.
if [[ $MODE == auto ]]; then
  if [[ -n $ESP_DEV || $ESP_EXPECTED == 1 ]]; then
    RESOLVED_MODE=efi
  else
    RESOLVED_MODE=bios
  fi
else
  RESOLVED_MODE=$MODE
fi

# Fedora/RHEL UEFI systems must keep their signed shim/GRUB packages: running
# grub2-install there replaces the signed loader and can break Secure Boot.
FEDORA_UEFI=0
if ((IS_FEDORA_FAMILY)) && [[ $RESOLVED_MODE == efi ]]; then
  FEDORA_UEFI=1
fi

# Target architecture (matches the live ISO in normal use).
case $(uname -m) in
  x86_64|amd64) ARCH=x86_64 ;;
  aarch64|arm64) ARCH=aarch64 ;;
  i386|i686) ARCH=i386 ;;
  armv7l) ARCH=arm ;;
  *) ARCH=$(uname -m) ;;
esac

if [[ $RESOLVED_MODE == efi ]]; then
  case $ARCH in
    x86_64) GRUB_TARGET=x86_64-efi ;;
    aarch64) GRUB_TARGET=arm64-efi ;;
    i386) GRUB_TARGET=i386-efi ;;
    arm) GRUB_TARGET=arm-efi ;;
    *) GRUB_TARGET="$ARCH-efi" ;;
  esac
else
  case $ARCH in
    x86_64|i386) GRUB_TARGET=i386-pc ;;
    *) die "Legacy BIOS boot is only supported on x86 targets (detected $ARCH)." ;;
  esac
fi

# Disk holding the root/boot device, used for BIOS installs.
ROOT_DISK=""
if [[ $RESOLVED_MODE == bios ]]; then
  DISK_SRC=$ROOT_SRC
  if is_mountpoint "$TARGET_ROOT/boot"; then
    DISK_SRC=$(mounted_source "$TARGET_ROOT/boot")
    DISK_SRC=${DISK_SRC%%\[*}
  elif [[ -n $BOOT_DEV ]]; then
    DISK_SRC=$BOOT_DEV
  fi
  mapfile -t _rdisks < <(parent_disks "$DISK_SRC")
  ROOT_DISK=${_rdisks[0]:-}
  ((${#_rdisks[@]} > 1)) && warn "Multiple disks back $DISK_SRC; using $ROOT_DISK for GRUB."
fi

# GRUB tools present inside the target.
GRUB_INSTALL=""; UPDATE_CMD=""; DNF_CMD=""
if ! GRUB_INSTALL=$(find_target_cmd grub-install grub2-install); then
  GRUB_INSTALL=""
fi
if ! UPDATE_CMD=$(find_target_cmd update-grub); then
  if ! UPDATE_CMD=$(find_target_cmd grub-mkconfig grub2-mkconfig); then
    UPDATE_CMD=""
  fi
fi
if ((FEDORA_UEFI)); then
  if ! DNF_CMD=$(find_target_cmd dnf dnf5); then
    DNF_CMD=""
  fi
fi

# Choose the grub.cfg path for direct grub-mkconfig invocations.
if [[ -d $TARGET_ROOT/boot/grub2 && ! -d $TARGET_ROOT/boot/grub ]]; then
  GRUB_CFG=/boot/grub2/grub.cfg
else
  GRUB_CFG=/boot/grub/grub.cfg
fi
if [[ -n $UPDATE_CMD ]]; then
  if [[ ${UPDATE_CMD##*/} == update-grub ]]; then
    UPDATE_ARGS=()
  else
    UPDATE_ARGS=(-o "$GRUB_CFG")
  fi
else
  UPDATE_ARGS=()
fi

default_bootloader_id() {
  local id=""
  if [[ -r $TARGET_ROOT/etc/os-release ]]; then
    id=$(awk -F= '/^ID=/{gsub(/"/, "", $2); print $2; exit}' "$TARGET_ROOT/etc/os-release")
  fi
  case ${id,,} in
    ubuntu|linuxmint) printf 'ubuntu\n' ;;
    debian)           printf 'debian\n' ;;
    fedora)           printf 'fedora\n' ;;
    rhel|centos|rocky|almalinux) printf '%s\n' "$id" ;;
    *)                printf 'GRUB\n' ;;
  esac
}

detect_bootloader_id() {
  local esp_root=$1 d b
  if [[ -d $esp_root/EFI ]]; then
    for d in "$esp_root"/EFI/*; do
      [[ -d $d ]] || continue
      b=$(basename "$d")
      [[ ${b,,} == boot ]] && continue
      if [[ -n $(find "$d" -maxdepth 1 -type f \
        \( -iname 'grub*.efi' -o -iname 'shim*.efi' \) -print -quit 2>/dev/null) ]]; then
        printf '%s\n' "$b"
        return 0
      fi
    done
  fi
  default_bootloader_id
}

if [[ $RESOLVED_MODE == efi && -n $ESP_DEV ]]; then
  if is_mountpoint "$TARGET_ROOT$ESP_MP"; then
    BOOTLOADER_ID=$(detect_bootloader_id "$TARGET_ROOT$ESP_MP")
  else
    BOOTLOADER_ID=$(default_bootloader_id)
  fi
else
  BOOTLOADER_ID=GRUB
fi

# ---------------------------------------------------------------------------
# Diagnostics
# ---------------------------------------------------------------------------
esp_has_grub() {
  local esp_root=$1
  [[ -d $esp_root/EFI ]] || return 1
  [[ -n $(find "$esp_root/EFI" -maxdepth 2 -type f \
    \( -iname 'grub*.efi' -o -iname 'shim*.efi' \) -print -quit 2>/dev/null) ]]
}

declare -a ISSUES=() FATALS=()
if [[ $RESOLVED_MODE == efi ]]; then
  if [[ -z $ESP_DEV ]]; then
    if [[ $ESP_EXPECTED == 1 ]]; then
      FATALS+=("No EFI System Partition could be found, but the target's fstab expects one.")
    else
      FATALS+=("No EFI System Partition found.")
    fi
  else
    esp_fs=$(blk_field TYPE "$ESP_DEV"); esp_fs=${esp_fs,,}
    if [[ -n $esp_fs && $esp_fs != vfat ]]; then
      ISSUES+=("ESP $ESP_DEV has filesystem '$esp_fs' (GRUB expects vfat/FAT).")
    fi
    if ((ESP_NEEDS_MOUNT)); then
      ISSUES+=("ESP $ESP_DEV is not mounted under the target (will mount at $ESP_MP).")
    elif ! esp_has_grub "$TARGET_ROOT$ESP_MP"; then
      ISSUES+=("No GRUB EFI loader found on ESP $ESP_DEV.")
    fi
  fi

  esp_fstab_ok=0
  for mp in /boot/efi /efi; do
    if fstab_lookup "$mp"; then
      esp_fstab_ok=1
      if [[ -n $ESP_DEV ]]; then
        resolved=$(resolve_spec "$FSTAB_SPEC")
        if [[ -z $resolved ]]; then
          ISSUES+=("Target fstab entry for $mp ($FSTAB_SPEC) cannot be resolved.")
        elif [[ $resolved != "$ESP_DEV" ]]; then
          ISSUES+=("Target fstab $mp points to $resolved, but the selected ESP is $ESP_DEV.")
        fi
      fi
      break
    fi
  done
  if ((!esp_fstab_ok)) && [[ -n $ESP_DEV ]]; then
    esp_uuid=$(blk_field UUID "$ESP_DEV")
    ISSUES+=("Target /etc/fstab has no /boot/efi entry (suggest: UUID=${esp_uuid:-<uuid>} /boot/efi vfat umask=0077 0 2).")
  fi
else
  if [[ -z $ROOT_DISK ]]; then
    FATALS+=("Could not determine the disk holding /boot or root ($ROOT_SRC) for a BIOS install.")
  fi
fi

if ((BOOT_NEEDS_MOUNT)); then
  ISSUES+=("Separate /boot ($BOOT_DEV) is not mounted under the target (will mount at /boot).")
fi
if ((FEDORA_UEFI)); then
  if [[ -z $DNF_CMD ]]; then
    FATALS+=("dnf (or dnf5) was not found inside $TARGET_ROOT for the Fedora UEFI signed bootloader reinstall.")
  fi
elif [[ -z $GRUB_INSTALL ]]; then
  FATALS+=("grub-install (or grub2-install) was not found inside $TARGET_ROOT.")
fi
if [[ -z $UPDATE_CMD ]]; then
  ISSUES+=("No update-grub or grub-mkconfig found inside the target; grub.cfg cannot be regenerated.")
fi
if ((!BOOT_NEEDS_MOUNT)); then
  if [[ ! -s $TARGET_ROOT/boot/grub/grub.cfg && ! -s $TARGET_ROOT/boot/grub2/grub.cfg ]]; then
    ISSUES+=("GRUB configuration file not found or empty under /boot.")
  fi
fi

printf '\n== GRUB2 diagnostics ==\n'
printf '  Target root : %s (%s)\n' "$TARGET_ROOT" "$ROOT_SRC"
if [[ $RESOLVED_MODE == efi ]]; then
  printf '  Boot mode   : UEFI (%s)\n' "$GRUB_TARGET"
else
  printf '  Boot mode   : BIOS (%s on %s)\n' "$GRUB_TARGET" "${ROOT_DISK:-unknown disk}"
fi
if [[ -n $ESP_DEV ]]; then
  if ((ESP_NEEDS_MOUNT)); then
    printf '  ESP         : %s (not mounted; will mount at %s)\n' "$ESP_DEV" "$ESP_MP"
  else
    printf '  ESP         : %s (mounted at %s)\n' "$ESP_DEV" "$ESP_MP"
  fi
fi
if ((FEDORA_UEFI)); then
  printf '  install mode: Fedora UEFI signed packages (grub2-install skipped)\n'
  if [[ -n $DNF_CMD ]]; then
    printf '  package mgr : %s\n' "$DNF_CMD"
  fi
elif [[ -n $GRUB_INSTALL ]]; then
  printf '  grub-install: %s\n' "$GRUB_INSTALL"
fi
if [[ -n $UPDATE_CMD ]]; then
  printf '  config tool : %s\n' "$UPDATE_CMD"
fi

if ((${#FATALS[@]})); then
  printf '\nBlocking problems:\n'
  for msg in "${FATALS[@]}"; do printf '  [x] %s\n' "$msg"; done
fi
if ((${#ISSUES[@]})); then
  printf '\nIssues found:\n'
  for msg in "${ISSUES[@]}"; do printf '  [!] %s\n' "$msg"; done
elif ((${#FATALS[@]} == 0)); then
  printf '\nNo common GRUB2 problems detected.\n'
fi

if ((!REINSTALL)); then
  if ((${#FATALS[@]})); then
    printf '\nResolve the blocking problems above before reinstalling GRUB2.\n'
    exit 1
  fi
  printf '\nRun "%s --reinstall" to reinstall GRUB2 and regenerate its configuration.\n' "$(basename "$0")"
  exit 0
fi

if ((${#FATALS[@]})); then
  die "Blocking problems must be fixed before --reinstall can run."
fi

# ---------------------------------------------------------------------------
# Build the reinstall plan
# ---------------------------------------------------------------------------
declare -a PM_SRC=() PM_DST=() PM_TYPE=() PM_OPTS=() PM_DESC=()
add_plan_mount() {
  PM_SRC+=("$1"); PM_DST+=("$2"); PM_TYPE+=("$3"); PM_OPTS+=("$4"); PM_DESC+=("$5")
}

if ((BOOT_NEEDS_MOUNT)); then
  add_plan_mount "$BOOT_DEV" "$TARGET_ROOT/boot" "$BOOT_TYPE" "$BOOT_OPTS" "separate /boot from fstab"
fi
if [[ $RESOLVED_MODE == efi ]] && ((ESP_NEEDS_MOUNT)); then
  add_plan_mount "$ESP_DEV" "$TARGET_ROOT$ESP_MP" "$ESP_TYPE" "$ESP_OPTS" "EFI System Partition"
fi
if ! is_mountpoint "$TARGET_ROOT/dev"; then
  add_plan_mount /dev "$TARGET_ROOT/dev" "" bind "/dev bind mount"
fi
if ! is_mountpoint "$TARGET_ROOT/proc"; then
  add_plan_mount proc "$TARGET_ROOT/proc" proc "" "proc pseudo-fs"
fi
if ! is_mountpoint "$TARGET_ROOT/sys"; then
  add_plan_mount sysfs "$TARGET_ROOT/sys" sysfs "" "sysfs pseudo-fs"
fi
if ! is_mountpoint "$TARGET_ROOT/dev/pts"; then
  add_plan_mount devpts "$TARGET_ROOT/dev/pts" devpts "" "devpts pseudo-fs"
fi
if ! is_mountpoint "$TARGET_ROOT/run"; then
  add_plan_mount /run "$TARGET_ROOT/run" "" bind "/run bind mount"
fi

NO_NVRAM=0
if [[ $RESOLVED_MODE == efi ]]; then
  if [[ -d /sys/firmware/efi/efivars ]]; then
    if ! is_mountpoint "$TARGET_ROOT/sys/firmware/efi/efivars"; then
      add_plan_mount efivarfs "$TARGET_ROOT/sys/firmware/efi/efivars" efivarfs "" "EFI variables"
    fi
  else
    NO_NVRAM=1
  fi
fi

if [[ $RESOLVED_MODE == efi ]]; then
  INSTALL_ARGS=(--target="$GRUB_TARGET" --efi-directory="$ESP_MP" --bootloader-id="$BOOTLOADER_ID" --recheck)
  ((NO_NVRAM)) && INSTALL_ARGS+=(--no-nvram)
else
  INSTALL_ARGS=(--target="$GRUB_TARGET" --recheck "$ROOT_DISK")
fi

printf '\n== Reinstall plan ==\n'
if ((${#PM_SRC[@]})); then
  printf 'Mounts:\n'
  for i in "${!PM_SRC[@]}"; do
    printf '  - %s -> %s' "${PM_SRC[$i]}" "${PM_DST[$i]}"
    [[ -n ${PM_TYPE[$i]} ]] && printf ' [-t %s]' "${PM_TYPE[$i]}"
    [[ -n ${PM_OPTS[$i]} ]] && printf ' [-o %s]' "${PM_OPTS[$i]}"
    printf ' (%s)\n' "${PM_DESC[$i]}"
  done
fi
printf 'Commands (inside chroot %s):\n' "$TARGET_ROOT"
if ((FEDORA_UEFI)); then
  printf '  '
  printf '%q ' "$DNF_CMD" reinstall -y 'shim-*' 'grub2-efi-*' 'grub2-common'
  printf '\n'
  printf '  (signed bootloader packages; grub2-install intentionally skipped for Secure Boot)\n'
else
  printf '  '
  printf '%q ' "$GRUB_INSTALL" "${INSTALL_ARGS[@]}"
  printf '\n'
fi
if [[ -n $UPDATE_CMD ]]; then
  printf '  '
  printf '%q ' "$UPDATE_CMD" "${UPDATE_ARGS[@]}"
  printf '\n'
else
  printf '  (no configuration generator found; grub.cfg will not be regenerated)\n'
fi
printf '\n'

confirm "Apply this GRUB2 repair plan?" || die "Aborted."

# ---------------------------------------------------------------------------
# Apply the plan
# ---------------------------------------------------------------------------
mount_one() {
  local src=$1 dst=$2 type=$3 opts=$4
  if ((DRY_RUN)); then
    printf '[dry-run] mkdir -p %q\n' "$dst"
    printf '[dry-run] mount'
    [[ -n $type ]] && printf ' -t %q' "$type"
    [[ -n $opts ]] && printf ' -o %q' "$opts"
    printf ' %q %q\n' "$src" "$dst"
    return 0
  fi
  mkdir -p "$dst" || return 1
  local -a args=(mount)
  [[ -n $type ]] && args+=(-t "$type")
  [[ -n $opts ]] && args+=(-o "$opts")
  args+=("$src" "$dst")
  "${args[@]}" || return 1
  MOUNTED_BY_US+=("$dst")
}

for i in "${!PM_SRC[@]}"; do
  if [[ ${PM_TYPE[$i]} == efivarfs ]]; then
    if ! mount_one "${PM_SRC[$i]}" "${PM_DST[$i]}" "${PM_TYPE[$i]}" "${PM_OPTS[$i]}"; then
      warn "Could not mount efivarfs in the target; continuing with --no-nvram."
      NO_NVRAM=1
    fi
  else
    mount_one "${PM_SRC[$i]}" "${PM_DST[$i]}" "${PM_TYPE[$i]}" "${PM_OPTS[$i]}" \
      || die "Failed to mount ${PM_SRC[$i]} at ${PM_DST[$i]}."
  fi
done

if [[ $RESOLVED_MODE == efi ]]; then
  BOOTLOADER_ID=$(detect_bootloader_id "$TARGET_ROOT$ESP_MP")
  INSTALL_ARGS=(--target="$GRUB_TARGET" --efi-directory="$ESP_MP" --bootloader-id="$BOOTLOADER_ID" --recheck)
  ((NO_NVRAM)) && INSTALL_ARGS+=(--no-nvram)
else
  INSTALL_ARGS=(--target="$GRUB_TARGET" --recheck "$ROOT_DISK")
fi

if ((FEDORA_UEFI)); then
  log "Reinstalling signed Fedora bootloader packages (grub2-install skipped for Secure Boot)..."
  run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$DNF_CMD" \
    reinstall -y 'shim-*' 'grub2-efi-*' 'grub2-common' \
    || die "dnf reinstall of shim-*/grub2-efi-* packages failed."
  # Package reinstall may restore a previously missing grub2-mkconfig.
  if [[ -z $UPDATE_CMD ]]; then
    if ! UPDATE_CMD=$(find_target_cmd update-grub); then
      if ! UPDATE_CMD=$(find_target_cmd grub-mkconfig grub2-mkconfig); then
        UPDATE_CMD=""
      fi
    fi
    if [[ -n $UPDATE_CMD ]]; then
      if [[ ${UPDATE_CMD##*/} == update-grub ]]; then
        UPDATE_ARGS=()
      else
        UPDATE_ARGS=(-o "$GRUB_CFG")
      fi
    fi
  fi
elif [[ $RESOLVED_MODE == efi ]]; then
  log "Installing GRUB2 ($RESOLVED_MODE mode)..."
  if ! run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$GRUB_INSTALL" "${INSTALL_ARGS[@]}"; then
    if ((DRY_RUN)); then
      die "Unexpected failure in dry-run grub-install."
    fi
    if [[ " ${INSTALL_ARGS[*]} " != *" --no-nvram "* ]]; then
      warn "grub-install failed; retrying without NVRAM update (--no-nvram)."
      run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$GRUB_INSTALL" "${INSTALL_ARGS[@]}" --no-nvram \
        || die "grub-install failed."
    else
      die "grub-install failed."
    fi
  fi
else
  log "Installing GRUB2 ($RESOLVED_MODE mode)..."
  run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$GRUB_INSTALL" "${INSTALL_ARGS[@]}" \
    || die "grub-install failed."
fi

if [[ -n $UPDATE_CMD ]]; then
  log "Regenerating GRUB configuration..."
  run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$UPDATE_CMD" "${UPDATE_ARGS[@]}" \
    || die "Failed to regenerate GRUB configuration."
else
  warn "No update-grub or grub-mkconfig found in the target; skipped grub.cfg regeneration."
fi

if ((DRY_RUN)); then
  log "Dry run complete; no changes were made."
else
  log "GRUB2 reinstalled successfully for $TARGET_ROOT."
fi
