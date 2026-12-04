#!/usr/bin/env bash
# Encrypt judy's root partition in place (LUKS2), from the NixOS installer USB.
# ./ENCRYPTION.md is the procedure around it; this is its step 2-3 in one go.
#
# Run as root from the live system, NOT from judy itself. It lives on judy's
# /boot (the ESP, which encryption never touches); copy it into the live
# system's RAM before running, because bash reads a script as it goes:
#
#   mount /dev/nvme0n1p1 /mnt && cp /mnt/encrypt-root.sh /tmp && umount /mnt
#   bash /tmp/encrypt-root.sh
#
# Safe to re-run: an interrupted reencryption is resumed, a finished one skips
# straight to the checks at the end.
#
# ROOT_PARTUUID and ROOT_FSUUID can be overridden from the environment, which is
# only for testing it against a scratch image.
set -euo pipefail

ROOT_PARTUUID="${ROOT_PARTUUID:-eeea21b8-5b9c-43b8-8d66-025a64aed0e7}"
ROOT_FSUUID="${ROOT_FSUUID:-64f395f7-4e3c-4979-8a35-aa0c9ef02ab4}"
MAPPER=cryptroot
# Room for the LUKS2 header (32M, twice its default size) plus a margin, taken
# off the end of btrfs before the data shifts to make space for the header.
HEADER=32M
SHRINK=64M

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run as root (sudo -i first)"

dev="$(readlink -f "/dev/disk/by-partuuid/${ROOT_PARTUUID}" 2>/dev/null || true)"
[[ -b "$dev" ]] || die "no partition with PARTUUID ${ROOT_PARTUUID}"
say "Target: $dev (PARTUUID ${ROOT_PARTUUID})"
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS "$dev"

if findmnt -rn -S "$dev" >/dev/null || [[ -n "$(lsblk -no MOUNTPOINTS "$dev" | tr -d '[:space:]')" ]]; then
  die "$dev is mounted. Boot the installer USB and run this from there, not from judy."
fi

tmp="$(mktemp -d)"
cleanup() {
  mountpoint -q "$tmp" && umount "$tmp"
  [[ -e /dev/mapper/$MAPPER ]] && cryptsetup close "$MAPPER"
  rmdir "$tmp"
}
trap cleanup EXIT

if cryptsetup isLuks "$dev"; then
  if cryptsetup luksDump "$dev" | grep -q 'online-reencrypt'; then
    say "Reencryption was interrupted. Resuming; enter the passphrase you chose."
    cryptsetup reencrypt --resume-only "$dev"
  else
    say "Already LUKS and not mid-reencryption: skipping to the checks."
  fi
else
  fstype="$(blkid -o value -s TYPE "$dev" || true)"
  fsuuid="$(blkid -o value -s UUID "$dev" || true)"
  [[ "$fstype" == btrfs ]] || die "$dev is '${fstype:-unknown}', expected btrfs"
  [[ "$fsuuid" == "$ROOT_FSUUID" ]] || die "btrfs UUID is $fsuuid, expected $ROOT_FSUUID"

  echo
  echo "This encrypts $dev in place. Have a backup and the charger plugged in."
  read -r -p "Type ENCRYPT to continue: " answer
  [[ "$answer" == ENCRYPT ]] || die "not confirmed"

  say "Shrinking btrfs by $SHRINK to make room for the LUKS header"
  mount "$dev" "$tmp"
  btrfs filesystem resize "-$SHRINK" "$tmp"
  umount "$tmp"

  say "Encrypting. Choose the passphrase (asked twice). This takes a while."
  cryptsetup reencrypt --encrypt --type luks2 --reduce-device-size "$HEADER" "$dev"
fi

say "Unlocking to check the result; enter the passphrase"
cryptsetup open "$dev" "$MAPPER"
inner="$(blkid -o value -s UUID "/dev/mapper/$MAPPER" || true)"
[[ "$inner" == "$ROOT_FSUUID" ]] || die "unlocked filesystem UUID is '$inner', expected $ROOT_FSUUID"

mount "/dev/mapper/$MAPPER" "$tmp"
say "Subvolumes:"
btrfs subvolume list "$tmp"
say "Growing btrfs back to fill the partition"
btrfs filesystem resize max "$tmp"
btrfs filesystem show "$tmp"
umount "$tmp"
cryptsetup close "$MAPPER"

say "Done. $dev is LUKS2, with btrfs ${ROOT_FSUUID} inside."
echo "Reboot, pull the USB stick, and enter the passphrase when judy asks."
