#!/usr/bin/env bash
# Run from a live ISO OUTSIDE the chroot: detect/mount target partitions
# (skipping already-mounted ones), enter chroot automatically for repairs,
# prune orphaned kernel versions, recursively clean stale /boot artifacts,
# and fix initramfs, BLS/UKI, GRUB2/shim, and NVRAM entries.
set -Eeuo pipefail
IFS=$'\n\t'

TARGET_ROOT="${TARGET_ROOT:-/mnt}"
KEYFILE=""
ASSUME_YES=0
AUTO_REPAIR=1
DRY_RUN=0
SKIP_DISCOVERY=0
FORCE_REINSTALL=0
ALLOW_FORCE_GRUB_INSTALL=0
KEEP_KERNELS=2

# GPT partition type GUIDs used for role detection.
ESP_GUID=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
ROOT_GUID=4f68bce3-e8cd-4db1-96e7-fbcaf984b709
BOOT_GUID=bc13c2ff-59e6-4262-a352-b275fd6f7172
HOME_GUID=933ac7e1-2eb4-4f13-b844-0e14e2aef915
SWAP_GUID=0657fd6d-a4ab-43c4-84e5-0933c84b4f4f

RESOLV_COPIED=0
RESOLV_BACKUP=""

log()  { printf '[*] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $0 [options]

Run from a live ISO outside the target chroot. Mounts missing partitions,
prepares VFS/efivars/DNS, audits /boot & /boot/efi, prunes stale/old
kernels, cleans /boot recursively, and executes chrooted repairs.

Options:
  -t, --target DIR          Mount target (default: $TARGET_ROOT)
  -k, --keyfile FILE        LUKS keyfile (otherwise passphrase is prompted)
  -s, --skip-mount          Skip disk/LUKS/LVM discovery (still checks VFS/efivars)
  -r, --force-reinstall     Force full reinstall/upgrade of grub/shim/kernels
  -K, --keep-kernels N      Keep N newest installed kernels when pruning (default: $KEEP_KERNELS)
      --force-grub-install  Allow grub2-install --force on Fedora/RHEL (Secure Boot OFF)
      --prompt-each         Prompt before every individual chroot repair step
  -y, --yes                 Assume yes for all confirmation prompts
  -n, --dry-run             Print commands without executing state changes
  -h, --help                Show this help
EOF
}

while (($#)); do
  case $1 in
    -t|--target)               [[ $# -ge 2 ]] || die "$1 needs an argument"; TARGET_ROOT=$2; shift 2 ;;
    -k|--keyfile)              [[ $# -ge 2 ]] || die "$1 needs an argument"; KEYFILE=$2; shift 2 ;;
    -s|--skip-mount)           SKIP_DISCOVERY=1; shift ;;
    -r|--force-reinstall)      FORCE_REINSTALL=1; shift ;;
    -K|--keep-kernels)         [[ $# -ge 2 && $2 =~ ^[1-9][0-9]*$ ]] || die "$1 needs a positive integer"; KEEP_KERNELS=$2; shift 2 ;;
    --force-grub-install)      ALLOW_FORCE_GRUB_INSTALL=1; shift ;;
    --prompt-each)             AUTO_REPAIR=0; shift ;;
    -y|--yes)                  ASSUME_YES=1; shift ;;
    -n|--dry-run)              DRY_RUN=1; shift ;;
    -h|--help)                 usage; exit 0 ;;
    *)                         die "Unknown option: $1 (try --help)" ;;
  esac
done

cleanup_chroot_dns() {
  if ((RESOLV_COPIED)) && ! ((DRY_RUN)); then
    rm -f "$TARGET_ROOT/etc/resolv.conf" 2>/dev/null || true
    if [[ -n $RESOLV_BACKUP && -e $RESOLV_BACKUP ]]; then
      mv -f "$RESOLV_BACKUP" "$TARGET_ROOT/etc/resolv.conf" 2>/dev/null || true
    fi
    RESOLV_COPIED=0
  fi
}
trap cleanup_chroot_dns EXIT

confirm() {
  ((ASSUME_YES)) && return 0
  local ans=""
  read -r -p "$1 [y/N] " ans || return 1
  [[ ${ans,,} == y || ${ans,,} == yes ]]
}

confirm_repair() {
  ((ASSUME_YES || AUTO_REPAIR)) && return 0
  confirm "$1"
}

run() {
  if ((DRY_RUN)); then
    printf '[dry-run]'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

crun() {
  local -a cmd=(
    chroot "$TARGET_ROOT"
    /usr/bin/env -i
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    HOME=/root
    TERM="${TERM:-xterm-256color}"
    "$@"
  )
  if ((DRY_RUN)); then
    printf '[chroot-exec]'; printf ' %q' "${cmd[@]}"; printf '\n'
  else
    log "chroot -> $*"
    "${cmd[@]}"
  fi
}

require() { command -v "$1" >/dev/null 2>&1 || die "Required command '$1' not found."; }
has_cmd() { command -v "$1" >/dev/null 2>&1; }
target_has() {
  local cmd=$1
  [[ -x "$TARGET_ROOT/bin/sh" ]] || return 1
  chroot "$TARGET_ROOT" /bin/sh -c 'command -v "$1" >/dev/null 2>&1' _ "$cmd"
}

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  die "Bash 4.4+ is required."
fi
((EUID == 0)) || die "Run as root from the live ISO (outside chroot)."
[[ $TARGET_ROOT == /* ]] || die "Target must be an absolute path."
TARGET_ROOT=${TARGET_ROOT%/}
[[ -n $TARGET_ROOT ]] || TARGET_ROOT="/"
[[ -z $KEYFILE || -e $KEYFILE ]] || die "Keyfile not found: $KEYFILE"

# ---------------------------------------------------------------------------
# Mount-state helpers
# ---------------------------------------------------------------------------
is_mounted_at() {
  local dst=$1
  if has_cmd findmnt; then
    findmnt -rn -M "$dst" >/dev/null 2>&1
  elif has_cmd mountpoint; then
    mountpoint -q "$dst" 2>/dev/null
  else
    awk -v m="$dst" '$5 == m { found=1 } END { exit !found }' /proc/self/mountinfo
  fi
}

current_mount_source() {
  local dst=$1
  has_cmd findmnt && findmnt -rn -o SOURCE -M "$dst" 2>/dev/null | head -n1 || true
}

declare -a M_SRC=() M_DST=() M_OPTS=() M_TYPE=()
add_mount() { M_SRC+=("$1"); M_DST+=("$2"); M_OPTS+=("$3"); M_TYPE+=("$4"); }

apply_mount_plan() {
  local i dst src cur_src
  for i in "${!M_SRC[@]}"; do
    src=${M_SRC[$i]}
    dst=${M_DST[$i]}

    if [[ $src == "efivarfs" ]] && ! [[ -d "$TARGET_ROOT/sys/firmware/efi" ]]; then
      warn "No /sys/firmware/efi in target; skipping efivarfs mount."
      continue
    fi

    if is_mounted_at "$dst"; then
      cur_src=$(current_mount_source "$dst")
      if [[ -n $cur_src && $cur_src != "$src" && $src != "proc" && $src != "sysfs" && $src != "devpts" && $src != "efivarfs" ]]; then
        warn "Already mounted at $dst (source: $cur_src, planned: $src) — leaving as-is."
      else
        log "Already mounted: $dst (${cur_src:-active}) — skipping."
      fi
      continue
    fi

    run mkdir -p "$dst"
    local -a args=(mount)
    [[ -n ${M_TYPE[$i]} ]] && args+=(-t "${M_TYPE[$i]}")
    [[ -n ${M_OPTS[$i]} ]] && args+=(-o "${M_OPTS[$i]}")
    args+=("$src" "$dst")
    run "${args[@]}" || warn "Failed mounting $src -> $dst"
  done
}

# ---------------------------------------------------------------------------
# Phase 1: Detect & mount target system (skipping already-mounted targets)
# ---------------------------------------------------------------------------
declare -A FSTYPE=() UUID=() LABEL=() PARTLABEL=() PARTTYPE=() PARTFLAGS=() MOUNTPOINT=()
DISK=""
ROOT_DEV=""
ESP_DEV=""
ESP_DISK=""
ESP_PARTNUM=""
PICK=""

blk_field() { blkid -o value -s "$1" "$2" 2>/dev/null | head -n1 || true; }
lsb_field() { lsblk -n -o "$1" "$2" 2>/dev/null | head -n1 | tr -d '[:space:]' || true; }

load_dev() {
  local d=$1
  FSTYPE[$d]=$(blk_field TYPE "$d")
  UUID[$d]=$(blk_field UUID "$d")
  LABEL[$d]=$(blk_field LABEL "$d")
  PARTLABEL[$d]=$(blk_field PARTLABEL "$d")
  PARTTYPE[$d]=$(lsb_field PARTTYPE "$d")
  PARTFLAGS[$d]=$(lsb_field PARTFLAGS "$d")
  MOUNTPOINT[$d]=$(lsb_field MOUNTPOINT "$d")
}

get_disks() { lsblk -dn -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print "/dev/"$1}'; }
get_parts() { lsblk -ln -o NAME,TYPE "$1" 2>/dev/null | awk '$2=="part"{print "/dev/"$1}'; }

is_esp() {
  local d=$1 pt fl ft mp
  pt=${PARTTYPE[$d]:-}; pt=${pt,,}
  fl=${PARTFLAGS[$d]:-}; fl=${fl,,}
  ft=${FSTYPE[$d]:-}; ft=${ft,,}
  mp=${MOUNTPOINT[$d]:-}
  [[ $pt == "$ESP_GUID" ]] && return 0
  [[ $ft =~ ^(vfat|fat|fat16|fat32)$ && ( $fl == *esp* || $fl == *boot* ) ]] && return 0
  [[ $mp == /boot/efi* ]] && return 0
  return 1
}

classify_role() {
  local d=$1 ft lab pt
  ft=${FSTYPE[$d]:-}; ft=${ft,,}
  lab="${LABEL[$d]:-} ${PARTLABEL[$d]:-}"; lab=${lab,,}
  pt=${PARTTYPE[$d]:-}; pt=${pt,,}

  if is_esp "$d"; then printf 'efi'; return 0; fi
  if [[ $lab == *root* || $lab == /* || $pt == "$ROOT_GUID" ]]; then printf 'root'; return 0; fi
  if [[ $lab == *boot* || $pt == "$BOOT_GUID" ]]; then printf 'boot'; return 0; fi
  if [[ $lab == *home* || $pt == "$HOME_GUID" ]]; then printf 'home'; return 0; fi
  if [[ $ft == swap || $pt == "$SWAP_GUID" ]]; then printf 'swap'; return 0; fi
  printf 'unknown'
}

pick_one() {
  local what=$1; shift
  local -a opts=("$@")
  PICK=""
  ((${#opts[@]})) || return 1
  if ((${#opts[@]} == 1)); then PICK=${opts[0]}; return 0; fi
  log "Multiple $what devices found:"
  local choice
  PS3="Select $what device number: "
  select choice in "${opts[@]}"; do
    [[ -n $choice ]] && { PICK=$choice; return 0; }
  done
  return 1
}

resolve_esp_disk_part() {
  local dev=$1
  ESP_DISK=""
  ESP_PARTNUM=""
  [[ -n $dev && -e $dev ]] || return 1

  dev=$(readlink -f "$dev" 2>/dev/null || printf '%s' "$dev")

  if has_cmd lsblk; then
    local pk
    pk=$(lsblk -no PKNAME "$dev" 2>/dev/null | head -n1 | tr -d '[:space:]' || true)
    if [[ -n $pk ]]; then
      ESP_DISK="/dev/$pk"
      local base=${dev#/dev/}
      if [[ $base =~ ([0-9]+)$ ]]; then
        ESP_PARTNUM="${BASH_REMATCH[1]}"
        return 0
      fi
    fi
  fi

  local base=${dev#/dev/}
  if [[ $base =~ ^(nvme[0-9]+n[0-9]+|mmcblk[0-9]+|loop[0-9]+|md[0-9]+)p([0-9]+)$ ]]; then
    ESP_DISK="/dev/${BASH_REMATCH[1]}"
    ESP_PARTNUM="${BASH_REMATCH[2]}"
    return 0
  elif [[ $base =~ ^([a-z]+)([0-9]+)$ ]]; then
    ESP_DISK="/dev/${BASH_REMATCH[1]}"
    ESP_PARTNUM="${BASH_REMATCH[2]}"
    return 0
  fi
  return 1
}

mount_target_system() {
  for c in lsblk blkid mount mkdir; do require "$c"; done

  log "Scanning block devices..."
  mapfile -t all_disks < <(get_disks)
  ((${#all_disks[@]})) || die "No block devices found."

  declare -A DISK_HAS_ESP=()
  for d in "${all_disks[@]}"; do
    mapfile -t parts_tmp < <(get_parts "$d")
    for p in "${parts_tmp[@]}"; do
      load_dev "$p"
      is_esp "$p" && DISK_HAS_ESP[$d]=1
    done
  done

  declare -a disk_choices=()
  for d in "${all_disks[@]}"; do
    [[ -n ${DISK_HAS_ESP[$d]:-} ]] && disk_choices+=("$d")
  done
  if ((${#disk_choices[@]} == 0)); then
    warn "No disk with an ESP found; falling back to all disks."
    disk_choices=("${all_disks[@]}")
  fi

  if ((${#disk_choices[@]} == 1)); then
    DISK=${disk_choices[0]}
    log "Candidate system disk: $DISK"
    if ! is_mounted_at "$TARGET_ROOT"; then
      confirm "Use $DISK as the system disk?" || die "Aborted."
    fi
  else
    PS3="Select disk number: "
    select DISK in "${disk_choices[@]}"; do [[ -n $DISK ]] && break; done
  fi

  mapfile -t disk_parts < <(get_parts "$DISK")
  ((${#disk_parts[@]})) || die "No partitions found on $DISK."

  declare -a candidates=()
  for p in "${disk_parts[@]}"; do
    if [[ ${FSTYPE[$p]:-} == crypto_LUKS ]]; then
      local uuid=${UUID[$p]:-}
      local name="luks-${uuid//-/}"; name=${name:0:24}
      [[ -n $name ]] || name=cryptroot
      if [[ -e /dev/mapper/$name ]]; then
        log "Already unlocked: /dev/mapper/$name"
      else
        confirm "Unlock LUKS partition $p?" || die "Aborted."
        require cryptsetup
        if [[ -n $KEYFILE ]]; then
          run cryptsetup -d "$KEYFILE" luksOpen "$p" "$name"
        else
          local pass=""
          read -rsp "LUKS passphrase for $p: " pass; printf '\n'
          printf '%s\n' "$pass" | run cryptsetup luksOpen "$p" "$name"
          unset pass
        fi
      fi
      local dev="/dev/mapper/$name"
      load_dev "$dev"
      candidates+=("$dev")
    else
      candidates+=("$p")
    fi
  done

  local need_lvm=0
  for d in "${candidates[@]}"; do [[ ${FSTYPE[$d]:-} == LVM2_member ]] && need_lvm=1; done
  if ((need_lvm)); then
    require vgchange; require lvs
    confirm "Activate LVM volume groups?" && run vgchange -ay
    while IFS= read -r lv; do
      lv=${lv//[[:space:]]/}
      [[ -b $lv ]] || continue
      load_dev "$lv"
      candidates+=("$lv")
    done < <(lvs --noheadings -o lv_path 2>/dev/null)
  fi

  declare -a roots=() boots=() homes=() efis=() unknowns=()
  for d in "${candidates[@]}"; do
    case $(classify_role "$d") in
      efi) efis+=("$d") ;;
      root) roots+=("$d") ;;
      boot) boots+=("$d") ;;
      home) homes+=("$d") ;;
      *) unknowns+=("$d") ;;
    esac
  done
  if ((${#roots[@]} == 0)); then
    for d in "${unknowns[@]}"; do [[ ${FSTYPE[$d]:-} == btrfs ]] && roots+=("$d"); done
  fi

  pick_one "root" "${roots[@]}" || die "No root partition found on $DISK."
  ROOT_DEV=$PICK

  local root_opts="" root_sv=""
  declare -a subvol_mounts=()
  if [[ ${FSTYPE[$ROOT_DEV]:-} == btrfs ]] && ! ((DRY_RUN)); then
    require btrfs
    local tmp
    tmp=$(mktemp -d /tmp/btrfs-inspect.XXXXXX)
    if mount -o subvolid=5,ro "$ROOT_DEV" "$tmp" 2>/dev/null; then
      local -a subvols=()
      while IFS= read -r line; do
        [[ $line == *" path "* ]] && subvols+=("${line##* path }")
      done < <(btrfs subvolume list "$tmp" 2>/dev/null || true)
      umount "$tmp" 2>/dev/null || true

      local cand sv
      for cand in '@' 'root' '@root' 'ROOT' 'rootfs'; do
        for sv in "${subvols[@]}"; do [[ $sv == "$cand" ]] && { root_sv=$sv; break 2; }; done
      done
      [[ -n $root_sv ]] && root_opts="subvol=$root_sv"

      if ((${#homes[@]} == 0)); then
        for cand in '@home' 'home' '@/home' '@root/home' 'root/home'; do
          for sv in "${subvols[@]}"; do
            if [[ $sv == "$cand" && ( -z $root_sv || $sv != "$root_sv"/* ) ]]; then
              subvol_mounts+=("$sv|home"); break 2
            fi
          done
        done
      fi
      if ((${#boots[@]} == 0)); then
        for cand in '@boot' 'boot' '@/boot'; do
          for sv in "${subvols[@]}"; do
            [[ $sv == "$cand" ]] && { subvol_mounts+=("$sv|boot"); break 2; }
          done
        done
      fi
    else
      warn "Could not mount btrfs top-level subvolid=5 on $ROOT_DEV for inspection."
    fi
    rmdir "$tmp" 2>/dev/null || true
  fi

  M_SRC=(); M_DST=(); M_OPTS=(); M_TYPE=()
  add_mount "$ROOT_DEV" "$TARGET_ROOT" "$root_opts" ""
  if ((${#boots[@]})); then
    pick_one "boot" "${boots[@]}" || die "No boot device selected."
    add_mount "$PICK" "$TARGET_ROOT/boot" "" ""
  fi
  for entry in "${subvol_mounts[@]}"; do
    [[ -n $entry ]] || continue
    local sv=${entry%%|*} rel=${entry#*|}
    [[ $sv != "$root_sv" ]] && add_mount "$ROOT_DEV" "$TARGET_ROOT/$rel" "subvol=$sv" ""
  done
  if ((${#homes[@]})); then
    pick_one "home" "${homes[@]}" || die "No home device selected."
    add_mount "$PICK" "$TARGET_ROOT/home" "" ""
  fi
  if ((${#efis[@]})); then
    pick_one "EFI" "${efis[@]}" || die "No EFI device selected."
    ESP_DEV=$PICK
    add_mount "$ESP_DEV" "$TARGET_ROOT/boot/efi" "" ""
  fi

  local missing_mounts=0
  printf '\nPlanned disk/partition mounts (already-mounted paths will be skipped):\n'
  local i
  for i in "${!M_SRC[@]}"; do
    local status="MOUNT"
    if is_mounted_at "${M_DST[$i]}"; then
      status="SKIP (mounted)"
    else
      missing_mounts=1
    fi
    printf '  %-16s %-22s -> %-40s %s %s\n' "$status" "${M_SRC[$i]}" "${M_DST[$i]}" \
      "${M_TYPE[$i]:+-t ${M_TYPE[$i]}}" "${M_OPTS[$i]:+-o ${M_OPTS[$i]}}"
  done

  if ((missing_mounts)); then
    confirm "Apply the missing disk/partition mounts above?" || die "Aborted."
    apply_mount_plan
  else
    log "All planned disk/partition mounts are already active under $TARGET_ROOT."
  fi
}

ensure_chroot_vfs() {
  [[ -d /sys/firmware/efi ]] || warn "Live ISO is NOT booted in UEFI mode; efibootmgr may fail."

  if ! is_mounted_at "$TARGET_ROOT/dev"; then
    run mkdir -p "$TARGET_ROOT/dev"
    run mount --bind /dev "$TARGET_ROOT/dev"
  fi
  if ! is_mounted_at "$TARGET_ROOT/proc"; then
    run mkdir -p "$TARGET_ROOT/proc"
    run mount -t proc proc "$TARGET_ROOT/proc"
  fi
  if ! is_mounted_at "$TARGET_ROOT/sys"; then
    run mkdir -p "$TARGET_ROOT/sys"
    run mount -t sysfs sysfs "$TARGET_ROOT/sys"
  fi
  if ! is_mounted_at "$TARGET_ROOT/dev/pts"; then
    run mkdir -p "$TARGET_ROOT/dev/pts"
    run mount -t devpts devpts "$TARGET_ROOT/dev/pts"
  fi
  if ! is_mounted_at "$TARGET_ROOT/run"; then
    run mkdir -p "$TARGET_ROOT/run"
    run mount --bind /run "$TARGET_ROOT/run"
  fi

  # Mount efivars AFTER /sys so sysfs never shadows it.
  if [[ -d /sys/firmware/efi/efivars ]] && ! is_mounted_at "$TARGET_ROOT/sys/firmware/efi/efivars"; then
    run mkdir -p "$TARGET_ROOT/sys/firmware/efi/efivars"
    run mount --bind /sys/firmware/efi/efivars "$TARGET_ROOT/sys/firmware/efi/efivars" || \
      run mount -t efivarfs efivarfs "$TARGET_ROOT/sys/firmware/efi/efivars" || true
  fi
}

prepare_chroot_dns() {
  [[ -s /etc/resolv.conf ]] || return 0
  if ((DRY_RUN)); then
    printf '[dry-run] copy /etc/resolv.conf -> %q/etc/resolv.conf\n' "$TARGET_ROOT"
    return 0
  fi
  if [[ -L "$TARGET_ROOT/etc/resolv.conf" || -f "$TARGET_ROOT/etc/resolv.conf" ]]; then
    RESOLV_BACKUP=$(mktemp "/tmp/resolv.conf.bak.XXXXXX")
    cp -L "$TARGET_ROOT/etc/resolv.conf" "$RESOLV_BACKUP" 2>/dev/null || true
    rm -f "$TARGET_ROOT/etc/resolv.conf"
  fi
  cp -L /etc/resolv.conf "$TARGET_ROOT/etc/resolv.conf"
  RESOLV_COPIED=1
}

# ---------------------------------------------------------------------------
# Phase 2: Distro, bootloader & tooling detection
# ---------------------------------------------------------------------------
DISTRO_ID="unknown"
DISTRO_FAMILY="unknown"
PKG_MGR="none"
IS_OSTREE=0
BOOTLOADER="unknown"
HAS_UKI=0

detect_target_env() {
  if [[ -r "$TARGET_ROOT/etc/os-release" ]]; then
    # shellcheck disable=SC1090
    DISTRO_ID=$(. "$TARGET_ROOT/etc/os-release" && printf '%s' "${ID:-unknown}")
  fi
  [[ -e "$TARGET_ROOT/ostree/repo" || -d "$TARGET_ROOT/sysroot/ostree" ]] && IS_OSTREE=1

  case "$DISTRO_ID" in
    fedora|rhel|centos|rocky|almalinux) DISTRO_FAMILY="rhel" ;;
    arch|endeavouros|manjaro|garuda)      DISTRO_FAMILY="arch" ;;
    debian|ubuntu|linuxmint|pop)          DISTRO_FAMILY="debian" ;;
    *)                                    DISTRO_FAMILY="unknown" ;;
  esac

  if ((IS_OSTREE)) && target_has rpm-ostree; then
    PKG_MGR="rpm-ostree"
  elif target_has dnf; then
    PKG_MGR="dnf"
  elif target_has pacman; then
    PKG_MGR="pacman"
  elif target_has apt-get; then
    PKG_MGR="apt"
  fi

  if target_has bootctl && [[ -d "$TARGET_ROOT/boot/efi/loader" || -d "$TARGET_ROOT/boot/loader/entries" ]] && ! [[ -f "$TARGET_ROOT/boot/grub2/grub.cfg" ]]; then
    BOOTLOADER="systemd-boot"
  elif target_has grub2-install || target_has grub2-mkconfig; then
    BOOTLOADER="grub2"
  elif target_has grub-install || target_has grub-mkconfig; then
    BOOTLOADER="grub"
  elif target_has bootctl; then
    BOOTLOADER="systemd-boot"
  fi

  if [[ -d "$TARGET_ROOT/boot/efi/EFI/Linux" ]] && compgen -G "$TARGET_ROOT/boot/efi/EFI/Linux/*.efi" >/dev/null; then
    HAS_UKI=1
  fi

  log "Detected: distro=$DISTRO_ID family=$DISTRO_FAMILY ostree=$IS_OSTREE pkg=$PKG_MGR loader=$BOOTLOADER uki=$HAS_UKI"
}

# ---------------------------------------------------------------------------
# Phase 3: Audit /boot & /boot/efi and collect findings
# ---------------------------------------------------------------------------
declare -a FINDINGS=()
declare -a KERNEL_VERS=()
declare -a KEEP_VERS=()
declare -a STALE_VERS=()
MISSING_INITRAMFS=0
STRAY_MACHINE_INITRD=0
MISSING_GRUB_CFG=0
MISSING_EFI_BIN=0
MISSING_BLS=0
EFI_MOUNTED=0
EFIVARS_READY=0

collect_kernel_versions() {
  KERNEL_VERS=()
  KEEP_VERS=()
  STALE_VERS=()

  if [[ -d "$TARGET_ROOT/lib/modules" ]]; then
    local -a raw_vers=()
    local m
    for m in "$TARGET_ROOT/lib/modules"/*; do
      [[ -d "$m" && -f "$m/modules.dep" ]] && raw_vers+=("$(basename "$m")")
    done
    if ((${#raw_vers[@]})); then
      mapfile -t KERNEL_VERS < <(printf '%s\n' "${raw_vers[@]}" | sort -V -r)
      local count=${#KERNEL_VERS[@]}
      local keep_n=$KEEP_KERNELS
      ((keep_n > count)) && keep_n=$count
      KEEP_VERS=("${KERNEL_VERS[@]:0:keep_n}")
      if ((count > keep_n)); then
        STALE_VERS=("${KERNEL_VERS[@]:keep_n}")
      fi
    fi
  fi
}

audit_boot() {
  local boot_dir="$TARGET_ROOT/boot"
  local efi_dir="$TARGET_ROOT/boot/efi"

  [[ -d "$boot_dir" ]] || die "$boot_dir does not exist."
  is_mounted_at "$efi_dir" && EFI_MOUNTED=1
  [[ -d "$TARGET_ROOT/sys/firmware/efi/efivars" ]] && EFIVARS_READY=1

  FINDINGS=()
  MISSING_INITRAMFS=0
  STRAY_MACHINE_INITRD=0
  MISSING_GRUB_CFG=0
  MISSING_EFI_BIN=0
  MISSING_BLS=0

  collect_kernel_versions

  ((EFI_MOUNTED == 0)) && FINDINGS+=("ESP not mounted at /boot/efi")
  ((EFIVARS_READY == 0)) && FINDINGS+=("efivarfs/efivars not accessible in chroot (NVRAM updates may fail)")
  ((${#STALE_VERS[@]})) && FINDINGS+=("Found ${#STALE_VERS[@]} older kernel version(s) beyond keep=$KEEP_KERNELS: ${STALE_VERS[*]}")

  local kv
  for kv in "${KEEP_VERS[@]}"; do
    if [[ ! -f "$boot_dir/vmlinuz-$kv" && ! -f "$TARGET_ROOT/lib/modules/$kv/vmlinuz" ]]; then
      FINDINGS+=("Missing kernel image for $kv")
    fi
    if [[ ! -f "$boot_dir/initramfs-$kv.img" && ! -f "$boot_dir/initrd.img-$kv" ]]; then
      MISSING_INITRAMFS=1
      FINDINGS+=("Missing initramfs image for $kv")
    fi
  done

  if find "$boot_dir" -maxdepth 2 -regextype posix-extended -regex '.*/boot/[0-9a-f]{32}' 2>/dev/null | grep -q .; then
    STRAY_MACHINE_INITRD=1
    FINDINGS+=("Found stray <machine-id> directories under /boot")
  fi

  if [[ "$BOOTLOADER" == "grub2" ]]; then
    [[ -f "$boot_dir/grub2/grub.cfg" ]] || { MISSING_GRUB_CFG=1; FINDINGS+=("Missing /boot/grub2/grub.cfg"); }
    [[ -f "$efi_dir/EFI/fedora/shimx64.efi" || -f "$efi_dir/EFI/fedora/grubx64.efi" ]] || {
      MISSING_EFI_BIN=1; FINDINGS+=("Missing Fedora EFI binaries under /boot/efi/EFI/fedora");
    }
  elif [[ "$BOOTLOADER" == "grub" ]]; then
    [[ -f "$boot_dir/grub/grub.cfg" ]] || { MISSING_GRUB_CFG=1; FINDINGS+=("Missing /boot/grub/grub.cfg"); }
  fi

  if [[ "$DISTRO_FAMILY" == "rhel" ]] && ! ((IS_OSTREE)); then
    if ! compgen -G "$boot_dir/loader/entries/*.conf" >/dev/null; then
      MISSING_BLS=1
      FINDINGS+=("No BLS boot entries found in /boot/loader/entries/")
    fi
  fi

  ((FORCE_REINSTALL)) && FINDINGS+=("Forced full reinstall requested (--force-reinstall)")

  printf '\n=== Boot Audit Findings ===\n'
  if ((${#FINDINGS[@]} == 0)); then
    log "No critical /boot or EFI issues detected."
  else
    local f
    for f in "${FINDINGS[@]}"; do printf '  - %s\n' "$f"; done
  fi
  printf '\n'
}

# ---------------------------------------------------------------------------
# Phase 4: Backup, prune old versions, recursive /boot cleanup & repairs
# ---------------------------------------------------------------------------
backup_boot_efi() {
  local stamp="/root/boot-repair-backup-$(date +%Y%m%d-%H%M%S)"
  confirm_repair "Back up /boot/grub2, /boot/loader, and /boot/efi/EFI to $stamp before modifying?" || return 0
  run mkdir -p "$stamp"
  [[ -d "$TARGET_ROOT/boot/grub2" ]] && run cp -a "$TARGET_ROOT/boot/grub2" "$stamp/grub2" || true
  [[ -d "$TARGET_ROOT/boot/loader" ]] && run cp -a "$TARGET_ROOT/boot/loader" "$stamp/loader" || true
  [[ -d "$TARGET_ROOT/boot/efi/EFI" ]] && run cp -a "$TARGET_ROOT/boot/efi/EFI" "$stamp/EFI" || true
  log "Backup saved at $stamp"
}

prune_old_kernels_and_cleanup_boot() {
  local boot_dir="$TARGET_ROOT/boot"
  [[ -d "$boot_dir" ]] || return 0

  # 1. Remove older kernel packages automatically if beyond KEEP_KERNELS.
  if ((${#STALE_VERS[@]})) && ! ((IS_OSTREE)); then
    if confirm_repair "Remove old kernel versions (${STALE_VERS[*]}) automatically?"; then
      case "$PKG_MGR" in
        dnf)
          local -a rm_pkgs=()
          local kv
          for kv in "${STALE_VERS[@]}"; do
            rm_pkgs+=(
              "kernel-core-$kv" "kernel-modules-$kv" "kernel-modules-core-$kv"
              "kernel-modules-extra-$kv" "kernel-devel-$kv" "kernel-uki-virt-$kv"
            )
          done
          crun dnf remove -y "${rm_pkgs[@]}" || true
          ;;
        pacman)
          warn "Pacman does not keep multi-version kernel packages by default; skipping package removal."
          ;;
        apt)
          local -a apt_pkgs=()
          local kv
          for kv in "${STALE_VERS[@]}"; do
            apt_pkgs+=("linux-image-$kv" "linux-modules-$kv" "linux-modules-extra-$kv")
          done
          crun apt-get purge -y "${apt_pkgs[@]}" || true
          ;;
      esac
    fi
  fi

  # 2. Recursively clean stale /boot artifacts while protecting active mounts & metadata.
  if confirm_repair "Recursively remove stale /boot artifacts (old kernels, stray <machine-id> dirs, broken symlinks, orphaned BLS entries)?"; then
    local -a active_vers=()
    local -a keep_list=("${KEEP_VERS[@]}")
    if ((${#keep_list[@]} == 0)); then
      local v
      for v in "$boot_dir"/vmlinuz-*; do
        [[ -e "$v" ]] || continue
        v=${v##*/vmlinuz-}
        [[ $v == 0-rescue-* ]] && continue
        keep_list+=("$v")
      done
    fi
    active_vers=("${keep_list[@]}")

    # Remove stray <machine-id> directories under /boot (not /boot/efi).
    while IFS= read -r -d '' d; do
      run rm -rf "$d"
    done < <(find "$boot_dir" -maxdepth 1 -mindepth 1 -type d -regextype posix-extended -regex '.*/[0-9a-f]{32}' -print0 2>/dev/null || true)

    # Remove broken symlinks recursively inside /boot (excluding /boot/efi).
    while IFS= read -r -d '' p; do
      run rm -f "$p"
    done < <(find "$boot_dir" -path "$boot_dir/efi" -prune -o -xtype l -print0 2>/dev/null || true)

    # Remove versioned kernel/initramfs/config/System.map/symvers files not in active_vers.
    local -a all_boot_files=()
    while IFS= read -r -d '' p; do
      all_boot_files+=("$p")
    done < <(find "$boot_dir" -path "$boot_dir/efi" -prune -o -path "$boot_dir/grub2" -prune -o -path "$boot_dir/grub" -prune -o -type f -print0 2>/dev/null || true)

    local f base ver matched
    for f in "${all_boot_files[@]}"; do
      base=$(basename "$f")
      [[ $base == *-0-rescue-* || $base == *0-rescue* ]] && continue
      ver=""
      case "$base" in
        vmlinuz-*)        ver=${base#vmlinuz-} ;;
        initramfs-*.img)  ver=${base#initramfs-}; ver=${ver%.img} ;;
        initrd.img-*)     ver=${base#initrd.img-} ;;
        config-*)         ver=${base#config-} ;;
        System.map-*)     ver=${base#System.map-} ;;
        symvers-*.xz)     ver=${base#symvers-}; ver=${ver%.xz} ;;
        *.conf)
          if [[ "$f" == "$boot_dir/loader/entries/"* ]]; then
            ver=${base#*-}
            ver=${ver%.conf}
          fi
          ;;
      esac
      if [[ -n $ver ]]; then
        matched=0
        local av
        for av in "${active_vers[@]}"; do
          if [[ $ver == "$av" || $base == *"$av"* ]]; then
            matched=1
            break
          fi
        done
        if ((matched == 0)); then
          run rm -f "$f"
        fi
      fi
    done

    # Remove empty leftover directories under /boot (excluding /boot/efi and /boot/grub2).
    find "$boot_dir" -path "$boot_dir/efi" -prune -o -path "$boot_dir/grub2" -prune -o -path "$boot_dir/grub" -prune -o -mindepth 1 -type d -empty -delete 2>/dev/null || true
  fi

  collect_kernel_versions
}

pkg_reinstall_or_upgrade_dnf() {
  local -a pkgs=("$@")
  prepare_chroot_dns
  if crun dnf reinstall -y "${pkgs[@]}"; then
    return 0
  fi
  warn "dnf reinstall failed; running dnf upgrade/distro-sync fallback inside chroot for: ${pkgs[*]}"
  crun dnf upgrade -y "${pkgs[@]}" || crun dnf distro-sync -y "${pkgs[@]}"
}

repair_packages_and_bootloader() {
  if ((IS_OSTREE)); then
    log "Ostree/atomic system detected."
    if target_has bootupd && confirm_repair "Run 'bootupd update' inside chroot?"; then
      crun bootupd update
    fi
    return 0
  fi

  case "$PKG_MGR" in
    dnf)
      local -a efi_pkgs=(
        grub2-common grub2-efi-x64 grub2-efi-x64-modules
        grub2-tools grub2-tools-minimal shim-x64 efibootmgr
      )
      if ((MISSING_EFI_BIN || FORCE_REINSTALL)); then
        confirm_repair "Reinstall/upgrade grub2, shim, and efibootmgr inside chroot?" && \
          pkg_reinstall_or_upgrade_dnf "${efi_pkgs[@]}"
      fi
      if ((FORCE_REINSTALL)); then
        confirm_repair "Reinstall/upgrade kernel packages inside chroot?" && \
          pkg_reinstall_or_upgrade_dnf kernel-core kernel-modules kernel-modules-extra
      fi
      ;;
    pacman)
      if ((MISSING_EFI_BIN || FORCE_REINSTALL)) && confirm_repair "Reinstall/upgrade grub and efibootmgr inside chroot?"; then
        prepare_chroot_dns
        crun pacman -Syu --noconfirm grub efibootmgr
      fi
      ;;
    apt)
      if ((MISSING_EFI_BIN || FORCE_REINSTALL)) && confirm_repair "Reinstall/upgrade grub-efi-amd64, shim-signed, efibootmgr inside chroot?"; then
        prepare_chroot_dns
        crun apt-get update && {
          crun apt-get install --reinstall -y grub-efi-amd64 shim-signed efibootmgr ||
            crun apt-get install --only-upgrade -y grub-efi-amd64 shim-signed efibootmgr
        }
      fi
      ;;
    *)
      warn "No supported package manager detected inside chroot; skipping package reinstall."
      ;;
  esac

  if [[ "$BOOTLOADER" == "grub2" ]]; then
    if [[ "$DISTRO_ID" == "fedora" || "$DISTRO_FAMILY" == "rhel" ]]; then
      log "Fedora/RHEL UEFI uses shim-x64 + grub2-efi-x64 packages; skipping grub2-install."
      if ((ALLOW_FORCE_GRUB_INSTALL)) && target_has grub2-install; then
        if confirm "DANGER: Run grub2-install --force inside chroot (ensure Secure Boot is OFF)?"; then
          crun grub2-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=fedora --force
        fi
      fi
    elif target_has grub2-install && ((MISSING_EFI_BIN || FORCE_REINSTALL)); then
      confirm_repair "Run grub2-install inside chroot?" && \
        crun grub2-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=fedora --recheck
    fi
  elif [[ "$BOOTLOADER" == "grub" ]] && target_has grub-install && ((MISSING_EFI_BIN || FORCE_REINSTALL)); then
    confirm_repair "Run grub-install inside chroot?" && \
      crun grub-install --target=x86_64-efi --efi-directory=/boot/efi --recheck
  elif [[ "$BOOTLOADER" == "systemd-boot" ]] && target_has bootctl && ((MISSING_EFI_BIN || FORCE_REINSTALL)); then
    confirm_repair "Run bootctl install inside chroot?" && crun bootctl install
  fi
}

repair_initramfs_and_entries() {
  if ((IS_OSTREE)); then
    log "Skipping manual dracut/kernel-install on ostree system."
    return 0
  fi

  if ((MISSING_INITRAMFS || FORCE_REINSTALL)) && target_has dracut; then
    if confirm_repair "Regenerate initramfs images for kept kernels inside chroot?"; then
      if ((${#KEEP_VERS[@]})); then
        local kv
        for kv in "${KEEP_VERS[@]}"; do
          crun dracut --no-uefi --force "/boot/initramfs-$kv.img" "$kv" || \
            crun dracut --force "/boot/initramfs-$kv.img" "$kv"
        done
      else
        crun dracut --regenerate-all --force
      fi
    fi
  elif ((MISSING_INITRAMFS)) && target_has mkinitcpio; then
    confirm_repair "Regenerate initramfs inside chroot (mkinitcpio -P)?" && crun mkinitcpio -P
  elif ((MISSING_INITRAMFS)) && target_has update-initramfs; then
    confirm_repair "Regenerate initramfs inside chroot (update-initramfs -u -k all)?" && crun update-initramfs -u -k all
  fi

  if ((MISSING_BLS || FORCE_REINSTALL)) && target_has kernel-install && ((${#KEEP_VERS[@]})); then
    if confirm_repair "Re-register BLS entries inside chroot via kernel-install?"; then
      local kv
      for kv in "${KEEP_VERS[@]}"; do
        local vmlinuz="/boot/vmlinuz-$kv"
        [[ -f "$TARGET_ROOT$vmlinuz" ]] || vmlinuz="/lib/modules/$kv/vmlinuz"
        [[ -f "$TARGET_ROOT$vmlinuz" ]] && crun kernel-install add "$kv" "$vmlinuz" || true
      done
    fi
  fi

  if [[ "$BOOTLOADER" == "grub2" ]] && target_has grub2-mkconfig; then
    if ((MISSING_GRUB_CFG || MISSING_INITRAMFS || MISSING_BLS || FORCE_REINSTALL)) && \
       confirm_repair "Regenerate /boot/grub2/grub.cfg inside chroot?"; then
      crun grub2-mkconfig -o /boot/grub2/grub.cfg
    fi
  elif [[ "$BOOTLOADER" == "grub" ]] && target_has grub-mkconfig; then
    if ((MISSING_GRUB_CFG || MISSING_INITRAMFS || FORCE_REINSTALL)) && \
       confirm_repair "Regenerate /boot/grub/grub.cfg inside chroot?"; then
      crun grub-mkconfig -o /boot/grub/grub.cfg
    fi
  fi
}

repair_efibootmgr() {
  target_has efibootmgr || { warn "efibootmgr not available in target; skipping NVRAM repair."; return 0; }
  [[ -d "$TARGET_ROOT/sys/firmware/efi/efivars" ]] || { warn "efivars unavailable; skipping NVRAM repair."; return 0; }

  log "Current NVRAM entries:"
  crun efibootmgr -v || true

  if [[ -z "$ESP_DEV" ]]; then
    ESP_DEV=$(current_mount_source "$TARGET_ROOT/boot/efi")
  fi
  [[ -n "$ESP_DEV" ]] || { warn "Cannot determine ESP device for efibootmgr."; return 0; }
  resolve_esp_disk_part "$ESP_DEV" || { warn "Could not parse disk/part from $ESP_DEV."; return 0; }

  local loader='\EFI\fedora\shimx64.efi'
  [[ -f "$TARGET_ROOT/boot/efi/EFI/fedora/shimx64.efi" ]] || loader='\EFI\fedora\grubx64.efi'
  [[ "$BOOTLOADER" == "systemd-boot" ]] && loader='\EFI\systemd\systemd-bootx64.efi'

  if confirm_repair "Ensure NVRAM boot entry 'Fedora' exists on $ESP_DISK part $ESP_PARTNUM -> $loader?"; then
    if ! chroot "$TARGET_ROOT" efibootmgr 2>/dev/null | grep -qiE 'Fedora'; then
      crun efibootmgr --create --disk "$ESP_DISK" --part "$ESP_PARTNUM" --label "Fedora" --loader "$loader"
    else
      log "NVRAM entry for Fedora already present; skipping duplicate create."
    fi
  fi
}

# ---------------------------------------------------------------------------
# Main (run from live ISO; executes repairs inside chroot automatically)
# ---------------------------------------------------------------------------
if ((SKIP_DISCOVERY)); then
  log "Skipping block discovery (--skip-mount); checking mounts under $TARGET_ROOT"
else
  mount_target_system
fi

ensure_chroot_vfs
detect_target_env
audit_boot

confirm "Proceed with backup, /boot cleanup, and automated chrooted repairs under $TARGET_ROOT?" || die "Aborted."

backup_boot_efi
prune_old_kernels_and_cleanup_boot
repair_packages_and_bootloader
repair_initramfs_and_entries
repair_efibootmgr

log "Automated chrooted repair pass complete. Verify 'efibootmgr -v' and '/boot/loader/entries' before rebooting."
