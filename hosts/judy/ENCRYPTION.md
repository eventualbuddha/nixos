# Encrypting judy's root partition in place

judy's root partition (`nvme0n1p2`, btrfs holding `/`, `/home` and `/nix`) is
converted to LUKS2 without moving the data, using `cryptsetup reencrypt`.
`configuration.nix` declares the LUKS device
(`boot.initrd.luks.devices.cryptroot`) behind `encrypted`, so once the
partition is encrypted the next boot asks for the passphrase and mounts
everything as before.

## 0. Before you start

- **Take a fresh backup.** Reencryption rewrites every block. It is resumable
  after a crash or power loss, but a backup is what covers the case where it
  isn't. Run judy's restic backup to the NAS and confirm it finished:

  ```sh
  sudo systemctl start restic-backups-judy
  sudo systemctl status restic-backups-judy    # inactive (dead), status=0/SUCCESS
  ```
- **Plug in the charger.**
- **Choose the passphrase now and put it in 1Password.** There is no other way
  in: no TPM slot, no recovery key.
- Have a NixOS installer USB stick (the graphical or minimal ISO; both include
  `cryptsetup` and `btrfs`).

## 1. Install the generation that expects LUKS

Set `encrypted = true;` at the top of `configuration.nix`, commit it, then:

```sh
cd ~/nixos && ./apply.sh
```

From here on, judy's **default** boot entry expects an encrypted partition.
If you reboot normally before step 2 is done, it will fail to unlock. Pick the
previous generation in the systemd-boot menu to get back in.

## 2. Encrypt, from the USB stick

Boot the stick (on the Framework: F12 at power-on for the boot menu). The
minimal installer drops you at a shell. `./encrypt-root.sh` does all of steps
2 and 3. It's on judy's /boot, which encryption never touches. Copy it into the
live system's RAM before running it, since bash reads a script as it goes:

```sh
sudo -i
mount /dev/nvme0n1p1 /mnt && cp /mnt/encrypt-root.sh /tmp && umount /mnt
bash /tmp/encrypt-root.sh
```

It checks the partition (PARTUUID and btrfs UUID) before changing anything,
asks you to type `ENCRYPT`, then asks for the new passphrase twice and once
more to check the result. If it's interrupted, run it again: it resumes. If
/boot doesn't have it (`cp /path/to/encrypt-root.sh /boot` from judy puts it
there), or to do it by hand, the manual steps follow.

```sh
sudo -i

# Confirm the target before touching it: 930.5G, btrfs, no other partition.
lsblk -o NAME,SIZE,FSTYPE,PARTUUID /dev/nvme0n1
# nvme0n1p2 must show PARTUUID eeea21b8-5b9c-43b8-8d66-025a64aed0e7

# Shrink btrfs to make room for the LUKS header. btrfs only resizes while
# mounted. 64M is more than the 32M the header takes, so there is a margin.
mount /dev/nvme0n1p2 /mnt
btrfs filesystem resize -64M /mnt
umount /mnt

# Encrypt in place. Asks for the new passphrase twice, then shows progress.
# Expect roughly 15-60 minutes for the 930G partition.
cryptsetup reencrypt --encrypt --type luks2 --reduce-device-size 32M /dev/nvme0n1p2
```

If it is interrupted (power loss, crash), boot the stick again and resume:

```sh
cryptsetup reencrypt --resume-only /dev/nvme0n1p2
```

## 3. Check, grow back, reboot

```sh
cryptsetup open /dev/nvme0n1p2 cryptroot
mount /dev/mapper/cryptroot /mnt
btrfs subvolume list /mnt              # expect home and nix (and the rest)
btrfs filesystem resize max /mnt       # reclaim the margin from step 2
umount /mnt
cryptsetup close cryptroot
reboot                                  # and pull the stick
```

judy should ask for the passphrase early in boot, then come up as before.

## 4. Afterwards

```sh
lsblk -o NAME,TYPE,FSTYPE,MOUNTPOINTS   # nvme0n1p2 crypto_LUKS -> cryptroot crypt btrfs
sudo cryptsetup luksDump /dev/nvme0n1p2 # one keyslot, LUKS2
```

Back up the LUKS header **off this disk** (to the NAS or 1Password). If the
header is damaged, the passphrase alone can't recover the data:

```sh
sudo cryptsetup luksHeaderBackup /dev/nvme0n1p2 --header-backup-file judy-luks-header.img
```
