#!/usr/bin/env bash
# Detect the system disk of a booted live ISO and mount its partitions under a
# target root. Handles multiple EFI disks, LUKS, LVM, btrfs subvolumes and the
# usual pseudo filesystems. Every state-changing step asks for confirmation.
set -Eeuo pipefail
IFS=$'\n\t'

TARGET_ROOT="${TARGET_ROOT:-/mnt}"
KEYFILE=""
ASSUME_YES=0
DRY_RUN=0

# GPT partition type GUIDs used for role detection.
ESP_GUID=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
ROOT_GUID=4f68bce3-e8cd-4db1-96e7-fbcaf984b709
BOOT_GUID=bc13c2ff-59e6-4262-a352-b275fd6f7172
HOME_GUID=933ac7e1-2eb4-4f13-b844-0e14e2aef915
SWAP_GUID=0657fd6d-a4ab-43c4-84e5-0933c84b4f4f

log()  { printf '[*] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $0 [options]

Find the system disk (the disk holding an EFI System Partition), choose one if
several qualify, unlock encrypted containers, and mount root/boot/home/EFI plus
the usual pseudo filesystems under a target directory.

Options:
  -t, --target DIR    Mount target (default: $TARGET_ROOT)
  -k, --keyfile FILE  LUKS keyfile (otherwise the passphrase is prompted)
  -y, --yes           Assume yes for confirmation prompts
  -n, --dry-run       Print mount/unlock commands instead of running them
  -h, --help          Show this help
EOF
}

while (($#)); do
  case $1 in
    -t|--target)   [[ $# -ge 2 ]] || die "$1 needs an argument"; TARGET_ROOT=$2; shift 2 ;;
    -k|--keyfile)  [[ $# -ge 2 ]] || die "$1 needs an argument"; KEYFILE=$2; shift 2 ;;
    -y|--yes)      ASSUME_YES=1; shift ;;
    -n|--dry-run)  DRY_RUN=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             die "Unknown option: $1 (try --help)" ;;
  esac
done

confirm() {
  ((ASSUME_YES)) && return 0
  local ans
  read -r -p "$1 [y/N] " ans || return 1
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
for c in lsblk blkid mount mkdir; do require "$c"; done
[[ $TARGET_ROOT == /* ]] || die "Target must be an absolute path."
if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$TARGET_ROOT" 2>/dev/null; then
  die "$TARGET_ROOT is already a mountpoint; refusing to stack mounts."
fi
[[ -z $KEYFILE || -e $KEYFILE ]] || die "Keyfile not found: $KEYFILE"

# ---------------------------------------------------------------------------
# Device metadata helpers
# ---------------------------------------------------------------------------
declare -A FSTYPE=() UUID=() LABEL=() PARTLABEL=() PARTTYPE=() PARTFLAGS=() MOUNTPOINT=()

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

# ---------------------------------------------------------------------------
# Discover and select the system disk
# ---------------------------------------------------------------------------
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
  warn "No disk with an EFI System Partition was found."
  warn "Falling back to all disks - verify the selection carefully."
  disk_choices=("${all_disks[@]}")
fi

if ((${#disk_choices[@]} == 1)); then
  DISK=${disk_choices[0]}
  log "Candidate system disk: $DISK"
  confirm "Use $DISK as the system disk?" || die "Aborted."
else
  log "Multiple candidate disks:"
  PS3="Select disk number: "
  select DISK in "${disk_choices[@]}"; do
    [[ -n $DISK ]] && break
  done
fi

mapfile -t disk_parts < <(get_parts "$DISK")
((${#disk_parts[@]})) || die "No partitions found on $DISK."

# ---------------------------------------------------------------------------
# Unlock LUKS containers and activate LVM
# ---------------------------------------------------------------------------
declare -a candidates=()
for p in "${disk_parts[@]}"; do
  if [[ ${FSTYPE[$p]:-} == crypto_LUKS ]]; then
    uuid=${UUID[$p]:-}
    name="luks-${uuid//-/}"; name=${name:0:24}
    [[ -n $name ]] || name=cryptroot
    log "Encrypted partition: $p (UUID ${uuid:-unknown})"
    if [[ -e /dev/mapper/$name ]]; then
      log "Already unlocked as /dev/mapper/$name"
    else
      confirm "Unlock $p?" || die "Aborted."
      require cryptsetup
      if [[ -n $KEYFILE ]]; then
        run cryptsetup -d "$KEYFILE" luksOpen "$p" "$name"
      else
        pass=""
        read -rsp "LUKS passphrase for $p: " pass; printf '\n'
        printf '%s\n' "$pass" | run cryptsetup -d - luksOpen "$p" "$name"
        unset pass
      fi
    fi
    dev=/dev/mapper/$name
    load_dev "$dev"
    candidates+=("$dev")
  else
    candidates+=("$p")
  fi
done

need_lvm=0
for d in "${candidates[@]}"; do
  [[ ${FSTYPE[$d]:-} == LVM2_member ]] && need_lvm=1
done
if ((need_lvm)); then
  require vgchange; require lvs
  log "Activating LVM volume groups..."
  run vgchange -ay
  while IFS= read -r lv; do
    lv=${lv//[[:space:]]/}
    [[ -b $lv ]] || continue
    load_dev "$lv"
    candidates+=("$lv")
  done < <(lvs --noheadings -o lv_path 2>/dev/null)
fi

# ---------------------------------------------------------------------------
# Classify each candidate into a role
# ---------------------------------------------------------------------------
classify_role() {
  local d=$1 ft lab pt
  ft=${FSTYPE[$d]:-}; ft=${ft,,}
  lab="${LABEL[$d]:-} ${PARTLABEL[$d]:-}"; lab=${lab,,}
  pt=${PARTTYPE[$d]:-}; pt=${pt,,}
  is_esp "$d" && { printf 'efi'; return; }
  if [[ $lab == *root* || $lab == /* || $pt == "$ROOT_GUID" ]]; then printf 'root'; return; fi
  if [[ $lab == *boot* || $pt == "$BOOT_GUID" ]]; then printf 'boot'; return; fi
  if [[ $lab == *home* || $pt == "$HOME_GUID" ]]; then printf 'home'; return; fi
  if [[ $ft == swap || $pt == "$SWAP_GUID" ]]; then printf 'swap'; return; fi
  printf 'unknown'
}

declare -a roots=() boots=() homes=() efis=() swaps=() unknowns=()
for d in "${candidates[@]}"; do
  case $(classify_role "$d") in
    efi) efis+=("$d") ;;
    root) roots+=("$d") ;;
    boot) boots+=("$d") ;;
    home) homes+=("$d") ;;
    swap) swaps+=("$d") ;;
    *) unknowns+=("$d") ;;
  esac
done

if ((${#roots[@]} == 0)); then
  for d in "${unknowns[@]}"; do
    [[ ${FSTYPE[$d]:-} == btrfs ]] && roots+=("$d")
  done
  ((${#roots[@]})) && warn "No labelled root; assuming btrfs device ${roots[0]} is root."
fi

PICK=""
pick_one() {
  local what=$1; shift
  local -a opts=("$@")
  ((${#opts[@]})) || { PICK=""; return 1; }
  if ((${#opts[@]} == 1)); then PICK=${opts[0]}; return 0; fi
  log "Multiple $what devices found:"
  local choice
  PS3="Select $what device number: "
  select choice in "${opts[@]}"; do
    [[ -n $choice ]] && { PICK=$choice; return 0; }
  done
  return 1
}

pick_one "root" "${roots[@]}" || die "No root partition found on $DISK."
ROOT_DEV=$PICK

# ---------------------------------------------------------------------------
# btrfs subvolume planning
# ---------------------------------------------------------------------------
ROOT_OPTS=""
root_sv=""
declare -a SUBVOL_MOUNTS=()   # entries: "<subvol>|<relative target>"

if [[ ${FSTYPE[$ROOT_DEV]:-} == btrfs ]]; then
  require btrfs
  if ((DRY_RUN)); then
    warn "Dry run: skipping subvolume inspection (root mounts at top level)."
  else
    tmp=$(mktemp -d /tmp/btrfs-inspect.XXXXXX) || die "mktemp failed"
    mount -o subvolid=5,ro "$ROOT_DEV" "$tmp" || die "Cannot inspect $ROOT_DEV"
    subvols=()
    while IFS= read -r line; do
      [[ $line == *" path "* ]] && subvols+=("${line##* path }")
    done < <(btrfs subvolume list "$tmp" 2>/dev/null)
    umount "$tmp" || true
    rmdir "$tmp" || true

    for cand in '@' 'root' '@root' 'ROOT' 'rootfs'; do
      for sv in "${subvols[@]}"; do
        if [[ $sv == "$cand" ]]; then root_sv=$sv; break 2; fi
      done
    done
    if [[ -n $root_sv ]]; then
      ROOT_OPTS="subvol=$root_sv"
    else
      warn "No obvious root subvolume; using btrfs top level."
    fi

    if ((${#homes[@]} == 0)); then
      for cand in '@home' 'home' '@/home' '@root/home' 'root/home'; do
        for sv in "${subvols[@]}"; do
          if [[ $sv == "$cand" ]]; then
            if [[ -z $root_sv || $sv != "$root_sv"/* ]]; then
              SUBVOL_MOUNTS+=("$sv|home")
            fi
            break 2
          fi
        done
      done
    fi

    if ((${#boots[@]} == 0)); then
      for cand in '@boot' 'boot' '@/boot'; do
        for sv in "${subvols[@]}"; do
          if [[ $sv == "$cand" ]]; then SUBVOL_MOUNTS+=("$sv|boot"); break 2; fi
        done
      done
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Build the mount plan
# ---------------------------------------------------------------------------
declare -a M_SRC=() M_DST=() M_OPTS=() M_TYPE=()
add_mount() { M_SRC+=("$1"); M_DST+=("$2"); M_OPTS+=("$3"); M_TYPE+=("$4"); }

add_mount "$ROOT_DEV" "$TARGET_ROOT" "$ROOT_OPTS" ""

if ((${#boots[@]})); then
  pick_one "boot" "${boots[@]}" || die "No boot device selected."
  add_mount "$PICK" "$TARGET_ROOT/boot" "" ""
fi
for entry in "${SUBVOL_MOUNTS[@]}"; do
  [[ -n $entry ]] || continue
  sv=${entry%%|*}; rel=${entry#*|}
  [[ $sv != "$root_sv" ]] && add_mount "$ROOT_DEV" "$TARGET_ROOT/$rel" "subvol=$sv" ""
done
if ((${#homes[@]})); then
  pick_one "home" "${homes[@]}" || die "No home device selected."
  add_mount "$PICK" "$TARGET_ROOT/home" "" ""
fi
if ((${#efis[@]})); then
  pick_one "EFI" "${efis[@]}" || die "No EFI device selected."
  add_mount "$PICK" "$TARGET_ROOT/boot/efi" "" ""
else
  warn "No EFI System Partition on $DISK; /boot/efi will not be mounted."
fi

# Pseudo filesystems. Bind /dev before mounting devpts so devpts lands on the
# target's bind mount rather than the host's /dev.
add_mount "/dev"   "$TARGET_ROOT/dev"     "bind" ""
add_mount "proc"   "$TARGET_ROOT/proc"    "" "proc"
add_mount "sysfs"  "$TARGET_ROOT/sys"     "" "sysfs"
add_mount "devpts" "$TARGET_ROOT/dev/pts" "" "devpts"
add_mount "/run"   "$TARGET_ROOT/run"     "bind" ""

# ---------------------------------------------------------------------------
# Confirm and apply
# ---------------------------------------------------------------------------
printf '\n%s\n' "Planned mounts:"
for i in "${!M_SRC[@]}"; do
  printf '  %-30s -> %-40s' "${M_SRC[$i]}" "${M_DST[$i]}"
  [[ -n ${M_TYPE[$i]} ]] && printf '  [-t %s]' "${M_TYPE[$i]}"
  [[ -n ${M_OPTS[$i]} ]] && printf '  [-o %s]' "${M_OPTS[$i]}"
  printf '\n'
done
printf '\n'
confirm "Apply the above mounts?" || die "Aborted."

for i in "${!M_SRC[@]}"; do
  dst=${M_DST[$i]}
  run mkdir -p "$(dirname "$dst")"
  run mkdir -p "$dst"
  args=(mount)
  [[ -n ${M_TYPE[$i]} ]] && args+=(-t "${M_TYPE[$i]}")
  [[ -n ${M_OPTS[$i]} ]] && args+=(-o "${M_OPTS[$i]}")
  args+=("${M_SRC[$i]}" "$dst")
  run "${args[@]}"
done

log "System mounted at $TARGET_ROOT"
log "Enter it with: chroot $TARGET_ROOT /bin/bash"
