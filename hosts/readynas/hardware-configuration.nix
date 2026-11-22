# The ReadyNAS 314 (RN31400): Intel Atom D2701, 2 GB RAM, legacy AMI BIOS (no
# EFI), 4 SATA bays on the ICH's AHCI, two e1000e NICs, no video output.
#
# Written by hand from the 2026-11-21 survey, not by nixos-generate-config:
# there was never a NixOS installer on this box. See
# ~/Documents/remote-backup-planning/nas-migration.md.
#
# DISK LAYOUT (inherited from ReadyNAS OS, deliberately left as it was). Every
# disk carries the same partitions, each a member of a Linux md array:
#   md0    4 GB RAID1   btrfs  ReadyNAS OS's own root. NOT USED, NOT MOUNTED:
#                              it is the fallback OS (see configuration.nix).
#   md1    1 GB RAID10  swap   shared with ReadyNAS OS; swap holds no state.
#   md124..md127 RAID5         the four legs of ONE btrfs filesystem, `data`.
# NixOS itself lives in the `.nixos` subvolume of that data filesystem, so
# installing it touched neither md0 nor the boot flash.

{ lib, ... }:

let
  # The data btrfs. Same UUID whichever OS mounts it.
  dataUuid = "7fa5545f-7b78-43ae-a72d-d5d569768e1a";

  # Mount options for EVERY subvolume of the data filesystem.
  #
  # The filesystem must stay mountable read-write by ReadyNAS OS's 4.4 kernel,
  # because that is the fallback. Its superblock today: incompat_flags 0x21
  # (mixed_backref, big_metadata), compat_ro_flags 0x0, no free-space cache.
  # A modern kernel only adds feature bits when told to, so:
  #   nospace_cache  same as ReadyNAS OS mounts it. Never space_cache=v2: that
  #                  builds a free-space tree (compat_ro FREE_SPACE_TREE),
  #                  which 4.4 can only mount READ-ONLY.
  #   no compress=   zstd would set incompat COMPRESS_ZSTD, unknown to 4.4.
  btrfsOpts = [
    "noatime"
    "nospace_cache"
  ];

  subvol = name: {
    device = "/dev/disk/by-uuid/${dataUuid}";
    fsType = "btrfs";
    options = btrfsOpts ++ [ "subvol=${name}" ];
  };
in
{
  boot.initrd.availableKernelModules = [
    "ahci"
    "sd_mod"
  ];
  boot.kernelModules = [
    "coretemp"
    # The NM10 chipset's TCO watchdog, which systemd arms (configuration.nix).
    "iTCO_wdt"
  ];

  # md in the initrd: the root filesystem sits on the four RAID5 arrays.
  # Assembled by UUID so the md device numbers don't matter. md0/md1 are listed
  # too so they assemble cleanly (md1 is swap; md0 is just left alone).
  boot.swraid = {
    enable = true;
    mdadmConf = ''
      ARRAY /dev/md/root   UUID=b09a86cc:465f5801:5c9cc839:0b27d705
      ARRAY /dev/md/swap   UUID=d7f00e2b:0f6ad610:6fe2ff68:cedf739b
      ARRAY /dev/md/data-0 UUID=c92d2844:ee0acef8:2469f0e4:ac51e6cb
      ARRAY /dev/md/data-1 UUID=56b226b3:1b2f8583:2ce68a46:e91a54a8
      ARRAY /dev/md/data-2 UUID=620b293f:a7d1953f:f23e6b9b:385437dd
      ARRAY /dev/md/data-3 UUID=271e25d5:eb54c5e4:c77f38cd:4b28e8b4
      # No mail on this box. mdadm --monitor reports degraded/failed arrays to
      # the journal instead.
      PROGRAM /run/current-system/sw/bin/logger
    '';
  };

  fileSystems."/" = subvol ".nixos";
  # The volume's top level, exactly where ReadyNAS OS mounted it, so every share
  # path (/data/Videos, ...) and every client (backup, home) is unchanged.
  fileSystems."/data" = subvol "/";
  # The per-user home subvolume, as on ReadyNAS OS (Samba's [home]/[homes]).
  fileSystems."/home" = subvol "home";

  swapDevices = [ { device = "/dev/disk/by-uuid/4da9aa4a-6373-4a43-ae4f-25e50babc471"; } ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = true;
}
