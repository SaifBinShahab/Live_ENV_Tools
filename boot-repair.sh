#!/usr/bin/env bash
# Diagnose and repair GRUB2 boot configuration on a mounted target system.
# Auto-detects the EFI System Partition and a separate /boot from the target
# fstab, mounted state, or disk layout, mounts what is missing, and reinstalls
# GRUB2 (plus its configuration) after explicit confirmation. On Fedora-family
# UEFI systems it reinstalls the signed shim/grub2 packages instead of running
# grub2-install, preserving Secure Boot. With --reinstall-boot it also
# reinstalls kernel/initramfs packages and regenerates initramfs. Built for
# live ISO sessions.
set -Eeuo pipefail
IFS=$'\n\t'

TARGET_ROOT="${TARGET_ROOT:-/mnt}"
MODE=auto
REINSTALL=0
REINSTALL_BOOT=0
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
  --reinstall-boot     Reinstall installed kernel/initramfs packages and
                       regenerate initramfs (alias: --reinstall-kernels)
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
    --reinstall)        REINSTALL=1; shift ;;
    --reinstall-boot|--reinstall-kernels) REINSTALL_BOOT=1; shift ;;
    -t|--target)        [[ $# -ge 2 ]] || die "$1 needs an argument"; TARGET_ROOT=$2; shift 2 ;;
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
IS_DEB_FAMILY=0
case " ${TARGET_ID} ${TARGET_ID_LIKE} " in
  *" debian "*|*" ubuntu "*|*" linuxmint "*|*" pop "*)
    IS_DEB_FAMILY=1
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

# GRUB and boot-file tools present inside the target.
GRUB_INSTALL=""; GRUB2_MKCONFIG=""; UPDATE_CMD=""; DNF_CMD=""; APT_GET=""
UPDATE_INITRAMFS=""; DRACUT_CMD=""; RPM_CMD=""
if ! GRUB_INSTALL=$(find_target_cmd grub-install grub2-install); then
  GRUB_INSTALL=""
fi
if ! GRUB2_MKCONFIG=$(find_target_cmd grub2-mkconfig); then
  GRUB2_MKCONFIG=""
fi
if ! UPDATE_CMD=$(find_target_cmd update-grub); then
  if ! UPDATE_CMD=$(find_target_cmd grub-mkconfig grub2-mkconfig); then
    UPDATE_CMD=""
  fi
fi
SKIP_GRUB_REINSTALL=0
if ((FEDORA_UEFI)) && [[ -n $GRUB2_MKCONFIG ]]; then
  SKIP_GRUB_REINSTALL=1
fi
if ((IS_FEDORA_FAMILY)); then
  if ! DNF_CMD=$(find_target_cmd dnf dnf5); then
    DNF_CMD=""
  fi
  if ! RPM_CMD=$(find_target_cmd rpm); then
    RPM_CMD=""
  fi
fi
if ((IS_DEB_FAMILY)); then
  if ! APT_GET=$(find_target_cmd apt-get); then
    APT_GET=""
  fi
  if ! UPDATE_INITRAMFS=$(find_target_cmd update-initramfs); then
    UPDATE_INITRAMFS=""
  fi
fi
if ((IS_DEB_FAMILY || IS_FEDORA_FAMILY)); then
  if ! DRACUT_CMD=$(find_target_cmd dracut); then
    DRACUT_CMD=""
  fi
fi

# efibootmgr is used to check/recreate UEFI firmware boot entries. Prefer the
# live environment's copy; otherwise use the target's copy inside the chroot
# once pseudo-filesystems are mounted.
EFIBOOTMGR=""; EFIBOOTMGR_IN_CHROOT=0
if [[ $RESOLVED_MODE == efi ]]; then
  if command -v efibootmgr >/dev/null 2>&1; then
    EFIBOOTMGR=$(command -v efibootmgr)
  elif EFIBOOTMGR=$(find_target_cmd efibootmgr); then
    EFIBOOTMGR_IN_CHROOT=1
  else
    EFIBOOTMGR=""
  fi
fi

# Versioned kernel/module packages installed in Debian/Ubuntu targets. Meta
# packages (linux-image-amd64, linux-image-generic, ...) are tracked separately
# as an upgrade fallback when old versioned packages are no longer in the repo.
declare -a DEB_KERNEL_PKGS=() DEB_KERNEL_META_PKGS=()
if ((IS_DEB_FAMILY)) && [[ -r $TARGET_ROOT/var/lib/dpkg/status ]]; then
  while IFS=$'\t' read -r pkg_kind pkg_name; do
    [[ -n ${pkg_name:-} ]] || continue
    case $pkg_kind in
      kernel) DEB_KERNEL_PKGS+=("$pkg_name") ;;
      meta)   DEB_KERNEL_META_PKGS+=("$pkg_name") ;;
    esac
  done < <(awk '
    BEGIN { RS=""; FS="\n" }
    {
      pkg=""; st="";
      for (i=1; i<=NF; i++) {
        if ($i ~ /^Package: /) pkg=substr($i, 10);
        else if ($i ~ /^Status: /) st=substr($i, 9);
      }
      if (st != "install ok installed") next;
      if (pkg ~ /^linux-(image|modules-extra|modules)-([0-9]|unsigned-[0-9])/)
        print "kernel\t" pkg;
      else if (pkg ~ /^linux-image-/ && pkg !~ /^(linux-image-(unsigned-|signed-)?[0-9])/)
        print "meta\t" pkg;
    }' "$TARGET_ROOT/var/lib/dpkg/status")
fi

# Choose the grub.cfg path for direct grub-mkconfig invocations. Base this on
# the target's config tool/distro rather than only on directories that happen
# to exist now: a separate /boot mounted later can hide or replace them.
case ${UPDATE_CMD##*/} in
  grub2-mkconfig)            GRUB_CFG=/boot/grub2/grub.cfg ;;
  grub-mkconfig|update-grub) GRUB_CFG=/boot/grub/grub.cfg ;;
  *)
    if ((IS_FEDORA_FAMILY)); then
      GRUB_CFG=/boot/grub2/grub.cfg
    elif ((IS_DEB_FAMILY)); then
      GRUB_CFG=/boot/grub/grub.cfg
    elif [[ -d $TARGET_ROOT/boot/grub2 && ! -d $TARGET_ROOT/boot/grub ]]; then
      GRUB_CFG=/boot/grub2/grub.cfg
    else
      GRUB_CFG=/boot/grub/grub.cfg
    fi
    ;;
esac
GRUB_CFG_DIR=${GRUB_CFG%/*}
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

# Find the preferred EFI loader on the ESP: shim first (Secure Boot), then
# GRUB, then the removable-media fallback loader. Prints a path relative to the
# ESP root, e.g. /EFI/fedora/shimx64.efi.
detect_efi_loader_path() {
  local esp_root=$1 id=${2:-$BOOTLOADER_ID} d b f pattern
  local -a dirs=()
  if [[ -n $id && -d $esp_root/EFI/$id ]]; then
    dirs+=("$esp_root/EFI/$id")
  fi
  if [[ -d $esp_root/EFI ]]; then
    for d in "$esp_root"/EFI/*; do
      [[ -d $d ]] || continue
      b=$(basename "$d")
      [[ -n $id && $b == "$id" ]] && continue
      [[ ${b,,} == boot ]] && continue
      dirs+=("$d")
    done
  fi
  for d in "$esp_root/EFI/BOOT" "$esp_root/EFI/boot"; do
    [[ -d $d ]] || continue
    dirs+=("$d")
  done

  for pattern in 'shim*.efi' 'grub*.efi' 'boot*.efi'; do
    for d in "${dirs[@]}"; do
      f=$(find "$d" -maxdepth 1 -type f -iname "$pattern" -print -quit 2>/dev/null || true)
      if [[ -n $f ]]; then
        printf '%s\n' "${f#"$esp_root"}"
        return 0
      fi
    done
  done
  return 1
}

# Convert /EFI/fedora/shimx64.efi to the backslash form efibootmgr expects.
to_efi_loader_path() {
  local p=${1#/}
  printf '\\%s\n' "$(printf '%s' "$p" | sed 's|/|\\|g')"
}

target_boot_label() {
  local label=""
  if [[ -r $TARGET_ROOT/etc/os-release ]]; then
    label=$(awk -F= '$1=="NAME"{gsub(/"/, "", $2); print $2; exit}' "$TARGET_ROOT/etc/os-release")
  fi
  [[ -n $label ]] || label=$BOOTLOADER_ID
  printf '%s\n' "$label"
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

PLANNED_EFI_LOADER=""
if [[ $RESOLVED_MODE == efi && -n $ESP_DEV ]] && is_mountpoint "$TARGET_ROOT$ESP_MP"; then
  PLANNED_EFI_LOADER=$(detect_efi_loader_path "$TARGET_ROOT$ESP_MP" || true)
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
if ((!BOOT_NEEDS_MOUNT)) && [[ -d $TARGET_ROOT/boot ]]; then
  if [[ -z $(find "$TARGET_ROOT/boot" -maxdepth 1 -type f \
    \( -name 'vmlinuz*' -o -name 'Image*' \) -print -quit 2>/dev/null) ]]; then
    ISSUES+=("No kernel image (vmlinuz/Image) found in /boot (use --reinstall-boot to reinstall it).")
  fi
  if [[ -z $(find "$TARGET_ROOT/boot" -maxdepth 1 -type f \
    \( -name 'initrd*' -o -name 'initramfs*' \) -print -quit 2>/dev/null) ]]; then
    ISSUES+=("No initramfs/initrd image found in /boot (use --reinstall-boot to reinstall it).")
  fi
fi

# Blocking prerequisites for the requested actions.
if ((REINSTALL)); then
  if ((FEDORA_UEFI)); then
    if ((!SKIP_GRUB_REINSTALL)) && [[ -z $DNF_CMD ]]; then
      FATALS+=("dnf (or dnf5) was not found inside $TARGET_ROOT for the Fedora UEFI signed bootloader reinstall.")
    fi
  elif [[ -z $GRUB_INSTALL ]]; then
    FATALS+=("grub-install (or grub2-install) was not found inside $TARGET_ROOT.")
  fi
elif ((!REINSTALL_BOOT)); then
  if ((FEDORA_UEFI)); then
    if ((!SKIP_GRUB_REINSTALL)) && [[ -z $DNF_CMD ]]; then
      FATALS+=("dnf (or dnf5) was not found inside $TARGET_ROOT for the Fedora UEFI signed bootloader reinstall.")
    fi
  elif [[ -z $GRUB_INSTALL ]]; then
    FATALS+=("grub-install (or grub2-install) was not found inside $TARGET_ROOT.")
  fi
fi
if ((REINSTALL_BOOT)); then
  if ((IS_DEB_FAMILY)); then
    if [[ -z $APT_GET ]]; then
      FATALS+=("apt-get was not found inside $TARGET_ROOT for kernel/initramfs reinstall.")
    fi
    if [[ -z $UPDATE_INITRAMFS && -z $DRACUT_CMD ]]; then
      FATALS+=("update-initramfs (or dracut) was not found inside $TARGET_ROOT.")
    fi
    if ((${#DEB_KERNEL_PKGS[@]} == 0)); then
      FATALS+=("No installed versioned linux-image/linux-modules packages found in $TARGET_ROOT/var/lib/dpkg/status.")
    fi
  elif ((IS_FEDORA_FAMILY)); then
    if [[ -z $DNF_CMD ]]; then
      FATALS+=("dnf (or dnf5) was not found inside $TARGET_ROOT for kernel reinstall.")
    fi
    if [[ -z $RPM_CMD ]]; then
      FATALS+=("rpm was not found inside $TARGET_ROOT for kernel package detection.")
    fi
    if [[ -z $DRACUT_CMD ]]; then
      FATALS+=("dracut was not found inside $TARGET_ROOT for initramfs regeneration.")
    fi
  else
    FATALS+=("Kernel/initramfs reinstall is not supported on target distro '${TARGET_ID:-unknown}' (supported: Debian/Ubuntu and Fedora/RHEL families).")
  fi
fi
if [[ -z $UPDATE_CMD ]]; then
  ISSUES+=("No update-grub or grub-mkconfig found inside the target; grub.cfg cannot be regenerated.")
fi
if ((!BOOT_NEEDS_MOUNT)); then
  if [[ ! -s $TARGET_ROOT/boot/grub/grub.cfg && ! -s $TARGET_ROOT/boot/grub2/grub.cfg ]]; then
    ISSUES+=("GRUB configuration file not found or empty under /boot.")
  fi
  if [[ ! -d $TARGET_ROOT$GRUB_CFG_DIR ]]; then
    ISSUES+=("GRUB configuration directory $GRUB_CFG_DIR is missing (will create it before regenerating grub.cfg).")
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
  if ((SKIP_GRUB_REINSTALL)); then
    printf '  install mode: Fedora UEFI - grub2-mkconfig present; regenerate config only\n'
  else
    printf '  install mode: Fedora UEFI signed packages (grub2-install skipped)\n'
    if [[ -n $DNF_CMD ]]; then
      printf '  package mgr : %s\n' "$DNF_CMD"
    fi
  fi
elif [[ -n $GRUB_INSTALL ]]; then
  printf '  grub-install: %s\n' "$GRUB_INSTALL"
fi
if [[ -n $UPDATE_CMD ]]; then
  printf '  config tool : %s\n' "$UPDATE_CMD"
fi
if ((REINSTALL_BOOT)); then
  if ((IS_DEB_FAMILY)); then
    printf '  boot files  : %d kernel package(s) via %s, initramfs via %s\n' \
      "${#DEB_KERNEL_PKGS[@]}" "${APT_GET:-none}" "${UPDATE_INITRAMFS:-${DRACUT_CMD:-none}}"
  elif ((IS_FEDORA_FAMILY)); then
    printf '  boot files  : kernel packages via %s, initramfs via %s\n' \
      "${DNF_CMD:-none}" "${DRACUT_CMD:-none}"
  fi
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

if ((!REINSTALL && !REINSTALL_BOOT)); then
  if ((${#FATALS[@]})); then
    printf '\nResolve the blocking problems above before running repairs.\n'
    exit 1
  fi
  printf '\nRun "%s --reinstall" to reinstall GRUB2.\n' "$(basename "$0")"
  printf 'Run "%s --reinstall-boot" to reinstall kernels/initramfs and regenerate grub.cfg.\n' "$(basename "$0")"
  exit 0
fi

if ((${#FATALS[@]})); then
  die "Blocking problems must be fixed before repairs can run."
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
printf 'Ensure   : %s%s and any missing initramfs output directories\n' \
  "$TARGET_ROOT" "$GRUB_CFG_DIR"
if [[ $RESOLVED_MODE == efi ]]; then
  if ((NO_NVRAM)); then
    printf 'UEFI entry : skipped (efivarfs unavailable; booted without UEFI?)\n'
  elif [[ -z $EFIBOOTMGR ]]; then
    printf 'UEFI entry : skipped (efibootmgr not found)\n'
  else
    if [[ -n $PLANNED_EFI_LOADER ]]; then
      efi_plan_loader=$(to_efi_loader_path "$PLANNED_EFI_LOADER")
    else
      efi_plan_loader="\\EFI\\${BOOTLOADER_ID}\\shim/grub*.efi"
    fi
    printf 'UEFI entry : ensure %s exists in firmware boot entries (create only if missing)\n' \
      "$efi_plan_loader"
  fi
fi
printf 'Commands (inside chroot %s):\n' "$TARGET_ROOT"
if ((REINSTALL)); then
  if ((FEDORA_UEFI)); then
    if ((SKIP_GRUB_REINSTALL)); then
      printf '  (grub2-mkconfig is installed; skipping signed package reinstall, regenerating config only)\n'
    else
      printf '  '
      printf '%q ' "$DNF_CMD" reinstall -y 'shim-*' 'grub2-efi-*' 'grub2-common'
      printf '\n'
      printf '  (signed bootloader packages; grub2-install intentionally skipped for Secure Boot)\n'
      printf '  (falls back to dnf upgrade if reinstall reports package not found)\n'
    fi
  else
    printf '  '
    printf '%q ' "$GRUB_INSTALL" "${INSTALL_ARGS[@]}"
    printf '\n'
  fi
fi
if ((REINSTALL_BOOT)); then
  if ((IS_DEB_FAMILY)); then
    printf '  '
    printf '%q ' "$APT_GET" install --reinstall -y --no-install-recommends "${DEB_KERNEL_PKGS[@]}"
    printf '\n'
    printf '  (falls back to upgrading the kernel packages if reinstall reports package not found)\n'
    if [[ -n $UPDATE_INITRAMFS ]]; then
      printf '  '
      printf '%q ' "$UPDATE_INITRAMFS" -c -k all
      printf '\n'
    else
      printf '  '
      printf '%q ' "$DRACUT_CMD" --force --regenerate-all
      printf '\n'
    fi
  elif ((IS_FEDORA_FAMILY)); then
    printf '  %s reinstall -y <installed kernel packages>\n' "$DNF_CMD"
    printf '  (falls back to dnf upgrade if reinstall reports package not found)\n'
    printf '  '
    printf '%q ' "$DRACUT_CMD" --force --regenerate-all
    printf '\n'
  fi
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

# Recreate directories under /boot that package/tool reinstall expects. A
# separate /boot mounted above may be missing them (e.g. after /boot was
# recreated), causing dracut to fail writing its output, grub2-editenv to fail
# resolving /boot/grub2, and grub2-mkconfig to fail creating grub.cfg.new.
ensure_boot_layout() {
  local mid="" root kver
  run mkdir -p "$TARGET_ROOT/boot" "$TARGET_ROOT$GRUB_CFG_DIR"
  if [[ $RESOLVED_MODE == efi && -n $ESP_MP ]]; then
    run mkdir -p "$TARGET_ROOT$ESP_MP/EFI/Linux"
  fi

  if [[ -s $TARGET_ROOT/etc/machine-id ]]; then
    IFS= read -r mid < "$TARGET_ROOT/etc/machine-id" || mid=""
  fi
  mid=${mid//[[:space:]]/}
  [[ -n $mid && $mid != uninitialized ]] || mid=Default

  local -a layout_roots=("$TARGET_ROOT/boot")
  if [[ -n $ESP_MP && $ESP_MP != /boot ]]; then
    layout_roots+=("$TARGET_ROOT$ESP_MP")
  fi
  if [[ $RESOLVED_MODE == efi && $ESP_MP != /efi && -d $TARGET_ROOT/efi ]]; then
    layout_roots+=("$TARGET_ROOT/efi")
  fi

  for root in "${layout_roots[@]}"; do
    [[ -d $root/loader/entries ]] || continue
    run mkdir -p "$root/$mid"
    for kver in "$TARGET_ROOT"/lib/modules/*; do
      [[ -d $kver ]] || continue
      run mkdir -p "$root/$mid/${kver##*/}"
    done
  done
}

efibootmgr_query() {
  if ((EFIBOOTMGR_IN_CHROOT)); then
    env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$EFIBOOTMGR" "$@" 2>/dev/null
  else
    "$EFIBOOTMGR" "$@" 2>/dev/null
  fi
}

run_efibootmgr() {
  if ((EFIBOOTMGR_IN_CHROOT)); then
    run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$EFIBOOTMGR" "$@"
  else
    run "$EFIBOOTMGR" "$@"
  fi
}

# Make sure firmware has a UEFI boot manager entry pointing at the installed
# shim/GRUB loader. Needed when the firmware boot entry was lost or never
# created (e.g. Fedora UEFI where grub2-install is intentionally skipped).
ensure_uefi_boot_entry() {
  local esp_root loader_path loader_win label disk pk partnum entries
  [[ $RESOLVED_MODE == efi ]] || return 0
  if ((NO_NVRAM)); then
    warn "Skipping UEFI boot entry update: efivarfs is unavailable (not booted in UEFI mode?)."
    return 0
  fi
  if [[ -z $EFIBOOTMGR ]]; then
    warn "efibootmgr not found; skipping UEFI boot entry check/creation."
    return 0
  fi
  if [[ -z $ESP_DEV || -z $ESP_MP ]]; then
    warn "No EFI System Partition available; skipping UEFI boot entry creation."
    return 0
  fi

  esp_root="$TARGET_ROOT$ESP_MP"
  if ! loader_path=$(detect_efi_loader_path "$esp_root"); then
    warn "No EFI loader (shim/grub) found on $ESP_MP; skipping UEFI boot entry creation."
    return 0
  fi
  loader_win=$(to_efi_loader_path "$loader_path")

  entries=$(efibootmgr_query -v || true)
  if [[ -n $entries ]] && printf '%s\n' "$entries" | grep -qiF "File($loader_win)"; then
    log "UEFI boot entry for $loader_win already exists."
    return 0
  fi

  pk=$(lsblk -no PKNAME "$ESP_DEV" 2>/dev/null | head -n1 | tr -d '[:space:]' || true)
  partnum=$(lsblk -no PARTN "$ESP_DEV" 2>/dev/null | head -n1 | tr -d '[:space:]' || true)
  if [[ -z $pk || -z $partnum ]]; then
    warn "Could not determine disk/partition number for ESP $ESP_DEV; skipping UEFI boot entry creation."
    return 0
  fi
  disk=/dev/$pk
  label=$(target_boot_label)

  log "Creating UEFI boot entry '$label' -> $loader_win ($disk partition $partnum)..."
  run_efibootmgr --create --disk "$disk" --part "$partnum" \
    --label "$label" --loader "$loader_win" \
    || die "Failed to create UEFI boot entry with efibootmgr."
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

ensure_boot_layout

if [[ $RESOLVED_MODE == efi && -n $ESP_DEV ]] && is_mountpoint "$TARGET_ROOT$ESP_MP"; then
  BOOTLOADER_ID=$(detect_bootloader_id "$TARGET_ROOT$ESP_MP")
fi

if ((REINSTALL)); then
  if [[ $RESOLVED_MODE == efi ]]; then
    INSTALL_ARGS=(--target="$GRUB_TARGET" --efi-directory="$ESP_MP" --bootloader-id="$BOOTLOADER_ID" --recheck)
    ((NO_NVRAM)) && INSTALL_ARGS+=(--no-nvram)
  else
    INSTALL_ARGS=(--target="$GRUB_TARGET" --recheck "$ROOT_DISK")
  fi
fi

if ((REINSTALL)); then
  if ((FEDORA_UEFI)); then
    if ((SKIP_GRUB_REINSTALL)); then
      log "grub2-mkconfig is installed; skipping signed bootloader package reinstall and regenerating config only."
    else
      log "Reinstalling signed Fedora bootloader packages (grub2-install skipped for Secure Boot)..."
      if ! run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$DNF_CMD" \
        reinstall -y 'shim-*' 'grub2-efi-*' 'grub2-common'; then
        if ((DRY_RUN)); then
          die "Unexpected failure in dry-run dnf reinstall."
        fi
        warn "dnf reinstall failed (packages may not be available); trying dnf upgrade instead."
        run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$DNF_CMD" \
          upgrade -y 'shim-*' 'grub2-efi-*' 'grub2-common' \
          || die "dnf reinstall/upgrade of shim-*/grub2-efi-* packages failed."
      fi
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
fi

if ((REINSTALL_BOOT)); then
  if ((IS_DEB_FAMILY)); then
    log "Reinstalling kernel packages: $(IFS=' '; printf '%s' "${DEB_KERNEL_PKGS[*]}")"
    if ! run env PATH="$CHROOT_PATH" DEBIAN_FRONTEND=noninteractive chroot "$TARGET_ROOT" "$APT_GET" \
      install --reinstall -y --no-install-recommends "${DEB_KERNEL_PKGS[@]}"; then
      if ((DRY_RUN)); then
        die "Unexpected failure in dry-run apt-get reinstall."
      fi
      warn "apt-get reinstall failed (package may not be available); trying upgrade instead."
      if ((${#DEB_KERNEL_META_PKGS[@]})); then
        log "Upgrading kernel meta packages: $(IFS=' '; printf '%s' "${DEB_KERNEL_META_PKGS[*]}")"
        run env PATH="$CHROOT_PATH" DEBIAN_FRONTEND=noninteractive chroot "$TARGET_ROOT" "$APT_GET" \
          install -y --no-install-recommends "${DEB_KERNEL_META_PKGS[@]}" \
          || die "apt-get reinstall/upgrade of kernel packages failed."
      else
        run env PATH="$CHROOT_PATH" DEBIAN_FRONTEND=noninteractive chroot "$TARGET_ROOT" "$APT_GET" \
          install --only-upgrade -y --no-install-recommends "${DEB_KERNEL_PKGS[@]}" \
          || die "apt-get reinstall/upgrade of kernel packages failed."
      fi
    fi
    if [[ -n $UPDATE_INITRAMFS ]]; then
      log "Regenerating initramfs with update-initramfs..."
      if ! run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$UPDATE_INITRAMFS" -c -k all; then
        if ((DRY_RUN)); then
          die "Unexpected failure in dry-run update-initramfs."
        fi
        warn "update-initramfs -c -k all failed; retrying with -u -k all."
        run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$UPDATE_INITRAMFS" -u -k all \
          || die "update-initramfs failed."
      fi
    else
      log "Regenerating initramfs with dracut..."
      run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$DRACUT_CMD" --force --regenerate-all \
        || die "dracut failed."
    fi
  elif ((IS_FEDORA_FAMILY)); then
    if ((DRY_RUN)); then
      log "Reinstalling installed kernel packages..."
      printf '[dry-run] %q reinstall -y <installed kernel packages> (in chroot %s)\n' "$DNF_CMD" "$TARGET_ROOT"
    else
      declare -a fedora_kpgs=()
      mapfile -t fedora_kpgs < <(env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$RPM_CMD" \
        -qa --qf '%{NAME}\n' 2>/dev/null \
        | awk '/^kernel-(core|modules-core|modules-extra|modules)$/ && !seen[$0]++')
      if ((${#fedora_kpgs[@]} == 0)); then
        die "No installed kernel-core/kernel-modules packages found inside $TARGET_ROOT."
      fi
      log "Reinstalling kernel packages: $(IFS=' '; printf '%s' "${fedora_kpgs[*]}")"
      if ! run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$DNF_CMD" reinstall -y "${fedora_kpgs[@]}"; then
        if ((DRY_RUN)); then
          die "Unexpected failure in dry-run dnf reinstall."
        fi
        warn "dnf reinstall failed (packages may not be available); trying dnf upgrade instead."
        run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$DNF_CMD" upgrade -y "${fedora_kpgs[@]}" \
          || die "dnf reinstall/upgrade of kernel packages failed."
      fi
    fi
    log "Regenerating initramfs with dracut..."
    run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$DRACUT_CMD" --force --regenerate-all \
      || die "dracut failed."
  fi
fi

if [[ -n $UPDATE_CMD ]]; then
  log "Regenerating GRUB configuration..."
  run env PATH="$CHROOT_PATH" chroot "$TARGET_ROOT" "$UPDATE_CMD" "${UPDATE_ARGS[@]}" \
    || die "Failed to regenerate GRUB configuration."
else
  warn "No update-grub or grub-mkconfig found in the target; skipped grub.cfg regeneration."
fi

ensure_uefi_boot_entry

if ((DRY_RUN)); then
  log "Dry run complete; no changes were made."
else
  log "Repair completed successfully for $TARGET_ROOT."
fi
