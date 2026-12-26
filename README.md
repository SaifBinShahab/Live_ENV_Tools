# Live ENV Tools

Small helper scripts for fixing a Linux system from a live USB or live CD.

They are meant to be run from a terminal in the live environment. Run them as
root (`sudo`). If you are already logged in as root, you can leave `sudo` out.

**This guide is for fixing boot problems.** Read each prompt before answering
yes, and make sure you pick the right disk.

---

## What the tools do

There are two scripts:

1. **`mount-system-disk.sh`** — finds the installed Linux system and mounts it
   under `/mnt` so the other tools can work on it.
2. **`boot-repair.sh`** — checks the boot setup, can reinstall GRUB (the boot
   menu), and can reinstall kernels and initramfs files.

A normal repair goes like this:

```text
mount-system-disk.sh  ->  boot-repair.sh (check/reinstall)
```

The default target folder is `/mnt`. You can change it with `-t DIR` if needed.

---

## Before you start

- Boot the live USB and open a terminal.
- Go to the folder containing these scripts.
- Run commands with `sudo` (or become root first).
- Use `--dry-run` first if you want to see what will happen without changing
  anything.
- Make sure the live USB is not the disk you are trying to repair. Pick the
  disk that holds your installed Linux system.

```bash
cd /path/to/Live_ENV_Tools
```

---

## Quick start

### 1. Mount the installed system

```bash
sudo ./mount-system-disk.sh
```

The script will show the disk it found and ask you to confirm. If it finds more
than one possible system disk, it will ask you to choose one.

If your disk is encrypted, it will ask for the passphrase.

### 2. Check what is wrong

```bash
sudo ./boot-repair.sh
```

This only checks the system and prints problems. It does not change anything.

### 3. Repair

Reinstall the GRUB boot loader and regenerate its menu:

```bash
sudo ./boot-repair.sh --reinstall
```

Reinstall kernels and initramfs files:

```bash
sudo ./boot-repair.sh --reinstall-boot
```

You can run both together:

```bash
sudo ./boot-repair.sh --reinstall --reinstall-boot
```

When you are done, unmount the system and reboot:

```bash
sudo umount -R /mnt
sudo reboot
```

---

## Tool 1: `mount-system-disk.sh`

This script finds the Linux system disk, unlocks encrypted disks if needed, and
mounts the system under `/mnt`.

It mounts the main system, `/boot`, the EFI boot partition (when present),
`/home`, and the system folders needed for repair work.

### Basic use

```bash
sudo ./mount-system-disk.sh
```

### Useful options

| Option | What it does |
| --- | --- |
| `-t DIR` | Mount under a different folder (default: `/mnt`) |
| `-k FILE` | Use a key file for an encrypted disk instead of typing a passphrase |
| `-y` | Answer yes to confirmation prompts |
| `-n` | Dry run: print what it would do, without doing it |
| `-h` | Show help |

### Examples

Preview the plan first:

```bash
sudo ./mount-system-disk.sh --dry-run
```

Mount under `/target` instead of `/mnt`:

```bash
sudo ./mount-system-disk.sh -t /target
```

Use a key file:

```bash
sudo ./mount-system-disk.sh -k /path/to/keyfile
```

**Note:** If `/mnt` is already mounted, the script will refuse to mount over it.
Unmount it first or pick another folder.

---

## Tool 2: `boot-repair.sh`

This script works on the system mounted under `/mnt` (or the folder given with
`-t`).

If `/mnt` is not mounted yet, `boot-repair.sh` will try to run
`mount-system-disk.sh` for you. Running the mount step yourself first is still
fine and makes it easier to see which disk is being used.

### Check only (safe)

```bash
sudo ./boot-repair.sh
```

This prints:

- which disk is mounted
- whether the system uses UEFI or BIOS
- where the EFI boot partition is
- whether GRUB, the kernel, or initramfs files look missing
- what it suggests you do

### Reinstall GRUB

```bash
sudo ./boot-repair.sh --reinstall
```

This repairs the boot loader and regenerates the boot menu. It asks for
confirmation before changing anything.

On most systems it runs the normal GRUB install step. On Fedora-family systems
that use UEFI, it protects Secure Boot instead of running the normal command:

- If `grub2-mkconfig` is installed, it only regenerates the GRUB config.
- Otherwise it reinstalls the signed shim/GRUB packages, then regenerates the
  config.

On UEFI systems, the script also checks the firmware boot entries. If there is
no entry for the installed shim/GRUB loader, it recreates one with
`efibootmgr`. This needs the live system to be booted in UEFI mode and
`efibootmgr` to be available.

### Reinstall kernels and initramfs

```bash
sudo ./boot-repair.sh --reinstall-boot
```

This reinstalls the installed kernel packages and rebuilds initramfs (the
small startup files in `/boot`), then regenerates the GRUB menu.

- Works on Debian/Ubuntu-family and Fedora/RHEL-family systems.
- Needs working network/package repositories inside the mounted system.
- If package reinstall fails because a package is no longer in the
  repositories, the script tries to upgrade the packages instead.

You can also use the alias:

```bash
sudo ./boot-repair.sh --reinstall-kernels
```

### Other options

| Option | What it does |
| --- | --- |
| `--reinstall` | Reinstall/repair GRUB and regenerate the boot menu |
| `--reinstall-boot` | Reinstall kernels and initramfs, then regenerate the boot menu |
| `--reinstall-kernels` | Same as `--reinstall-boot` |
| `-t DIR` | Target system folder (default: `/mnt`) |
| `--mode MODE` | Force `efi`, `bios`, or `auto` (default: `auto`) |
| `-y` | Answer yes to confirmation prompts |
| `-n` | Dry run: show the plan without running commands |
| `-h` | Show help |

### Examples

Preview a GRUB repair:

```bash
sudo ./boot-repair.sh --reinstall --dry-run
```

Preview a kernel/initramfs repair:

```bash
sudo ./boot-repair.sh --reinstall-boot --dry-run
```

Force BIOS mode if auto-detection picked the wrong mode:

```bash
sudo ./boot-repair.sh --reinstall --mode bios
```

---

## Common repair situations

### The system does not show the GRUB menu or boots straight to an error

1. Boot the live USB and open a terminal.
2. Mount the system:

   ```bash
   sudo ./mount-system-disk.sh
   ```

3. Check the system:

   ```bash
   sudo ./boot-repair.sh
   ```

4. Reinstall GRUB:

   ```bash
   sudo ./boot-repair.sh --reinstall
   ```

5. Reboot.

### The GRUB menu appears, but the kernel will not start

This often means files in `/boot` are missing or damaged.

1. Mount the system.
2. Check for missing kernel/initramfs files:

   ```bash
   sudo ./boot-repair.sh
   ```

3. Reinstall kernels and initramfs:

   ```bash
   sudo ./boot-repair.sh --reinstall-boot
   ```

4. If the boot menu still needs fixing, also run:

   ```bash
   sudo ./boot-repair.sh --reinstall
   ```

### Both boot loader and `/boot` files may be damaged

Run both steps together:

```bash
sudo ./boot-repair.sh --reinstall --reinstall-boot
```

### The disk is encrypted

`mount-system-disk.sh` will ask for the passphrase. Type it and press Enter.
If you have a key file, pass it with `-k`:

```bash
sudo ./mount-system-disk.sh -k /path/to/keyfile
```

### There are several disks

Pick the disk that contains your Linux installation. If you are not sure, open
another terminal and check the disks:

```bash
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS
```

Look for the disk with your Linux filesystems (and the small EFI boot
partition on UEFI systems). Then run the script again and choose that disk.

### You are not sure what the script will do

Run it with `--dry-run` first:

```bash
sudo ./boot-repair.sh --reinstall --dry-run
sudo ./boot-repair.sh --reinstall-boot --dry-run
```

It prints the mounts and commands without changing anything.

---

## Finishing up

After a successful repair, unmount everything and reboot:

```bash
sudo umount -R /mnt
sudo reboot
```

If `umount` says the folder is busy, close any other terminals or programs
using `/mnt`, then run it again.

---

## Troubleshooting

### "Run as root" or "Permission denied"

Run the scripts with `sudo`:

```bash
sudo ./mount-system-disk.sh
sudo ./boot-repair.sh
```

Or become root first:

```bash
sudo -i
```

### "No such file or directory" or "command not found"

Make sure you are in the folder that contains the scripts:

```bash
cd /path/to/Live_ENV_Tools
ls
```

If the scripts are not marked executable, run them with `bash`:

```bash
sudo bash ./mount-system-disk.sh
sudo bash ./boot-repair.sh
```

### `/mnt` is not mounted or does not look like a Linux system

The mount step did not finish, or the wrong disk was chosen.

1. Check what is mounted:

   ```bash
   ls /mnt
   ```

2. Unmount if something is mounted there:

   ```bash
   sudo umount -R /mnt
   ```

3. Run the mount script again and select the correct Linux disk:

   ```bash
   sudo ./mount-system-disk.sh
   ```

4. Check again:

   ```bash
   sudo ./boot-repair.sh
   ```

### "No EFI System Partition found"

This can happen if the wrong disk was selected, the EFI partition is missing,
or the system really uses old BIOS boot mode.

- Check the disks:

  ```bash
  lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS
  ```

- Check that your Linux disk has a small FAT/vfat partition used for EFI boot.
- On a real UEFI system, that partition must exist. On an older BIOS system,
  you can tell the tool to use BIOS mode:

  ```bash
  sudo ./boot-repair.sh --reinstall --mode bios
  ```

Only use `--mode bios` if you are sure the system boots in BIOS/legacy mode.

### `--reinstall` fails with a GRUB or EFI error

- Run with `--dry-run` and read the plan.
- Check that the EFI partition was detected and mounted.
- Try forcing the correct mode (`--mode efi` or `--mode bios`).
- On Fedora with Secure Boot, keep Secure Boot enabled and use the script's
  built-in package reinstall path instead of running `grub2-install` manually.
- If the UEFI boot entry is missing, make sure the live system was booted in
  UEFI mode and that `efibootmgr` is installed (the script uses the target's
  copy when available).

### `--reinstall-boot` fails with package errors

Reinstalling kernels needs network access and working package repositories.

- Check that the live system has network access.
- Check that there is free space:

  ```bash
  df -h /mnt /mnt/boot
  ```

- Run the command again:

  ```bash
  sudo ./boot-repair.sh --reinstall-boot
  ```

If a package is no longer available for reinstall, the script automatically
tries to upgrade it instead. If that also fails, check your network/repository
settings and try again. GRUB reinstall can still be done separately with:

```bash
sudo ./boot-repair.sh --reinstall
```

### `update-grub`, `grub2-mkconfig`, or initramfs command failed

Often this means `/boot` or the root filesystem is full, or a partition was not
mounted properly.

1. Check free space:

   ```bash
   df -h /mnt /mnt/boot
   ```

2. Check that the mount step completed without errors.
3. Free some space if needed, then run the repair again.

### The system still does not boot

1. Check the firmware boot menu (press the boot menu key while starting the
   computer) and make sure your Linux disk/entry is selected.
2. Check whether the firmware is set to UEFI or BIOS/legacy mode and match it
   with `--mode efi` or `--mode bios`.
3. Mount the system again and run both repairs:

   ```bash
   sudo ./mount-system-disk.sh
   sudo ./boot-repair.sh --reinstall --reinstall-boot
   ```

4. Make sure you selected the correct disk, not the live USB.
5. If possible, keep a backup of important files before making more changes.

---

## Quick command reference

```bash
# Enter the tools folder
cd /path/to/Live_ENV_Tools

# Mount the installed system under /mnt
sudo ./mount-system-disk.sh

# Mount with a key file
sudo ./mount-system-disk.sh -k /path/to/keyfile

# Preview mounting
sudo ./mount-system-disk.sh --dry-run

# Check the boot setup (no changes)
sudo ./boot-repair.sh

# Reinstall/repair GRUB
sudo ./boot-repair.sh --reinstall

# Reinstall kernels and initramfs
sudo ./boot-repair.sh --reinstall-boot

# Do both
sudo ./boot-repair.sh --reinstall --reinstall-boot

# Preview without changing anything
sudo ./boot-repair.sh --reinstall --reinstall-boot --dry-run

# Unmount and reboot when finished
sudo umount -R /mnt
sudo reboot
```

---

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE).
