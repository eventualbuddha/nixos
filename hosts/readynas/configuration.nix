# readynas -- the house NAS (ReadyNAS 314), migrated off ReadyNAS OS 6 (Debian
# 8, EOL) on 2026-11-21. Serves the existing data volume over SMB exactly as
# ReadyNAS OS did: same shares, same paths, same Samba accounts and passwords,
# same IP, same SSH host keys. Consumers that must keep working unchanged:
#   backup  mounts //192.168.86.35/data read-only (as admin) and backs it up
#   home    mounts //192.168.86.35/data read-write; its encode script also
#           SSHes in as root@192.168.86.35 to run `sh` on /data/Videos
#   LAN     media players browse the shares as guest
#
# HOW IT BOOTS (the unusual part). The firmware only boots an internal USB
# flash stick that holds ReadyNAS OS's SYSLINUX + kernel. We leave that, and
# ReadyNAS OS itself (on md0), completely untouched. Instead:
#   1. firmware -> SYSLINUX -> ReadyNAS OS boots as it always did;
#   2. its nixos-kexec.service (installed by hand on md0; script in
#      ~/Documents/remote-backup-planning/readynas-kexec/) writes
#      /data/.nixos/boot/nixos-attempt and kexecs the kernel/initrd/cmdline that
#      `boot.loader.external` below keeps in /boot/kexec/;
#   3. NixOS boots; nixos-boot-ok.service deletes nixos-attempt once SSH is up.
# If NixOS fails (panic -> reboot after 10 s, watchdog reset, a power cut
# mid-boot, or a manual power cycle), ReadyNAS OS finds nixos-attempt still
# there, renames it nixos-failed-<time> and tries NixOS ONCE more. If that
# fails too (a failed flag under an hour old), it STAYS UP: a broken NixOS
# falls back to the old OS, reachable over SSH, without a serial console, and
# the readynas-heartbeat check below goes down. A later reboot of ReadyNAS OS
# tries NixOS again. To stop booting NixOS: touch
# /data/.nixos/boot/nixos-disabled.
#
# Not a desktop: does not import ../common.nix (same as planb/backup/home).

{
  config,
  lib,
  pkgs,
  ...
}:

let
  # Where boot.loader.external leaves the current generation for ReadyNAS OS to
  # kexec. Inside the .nixos subvolume, so ReadyNAS OS sees it at
  # /data/.nixos/boot/kexec.
  kexecDir = "/boot/kexec";

  # Every share as ReadyNAS OS had it (/etc/frontview/samba/Shares.conf). The
  # four media shares force world-writable modes so anything any device drops
  # in stays usable by every other device.
  mediaShare = path: comment: {
    inherit path comment;
    "guest ok" = "yes";
    writeable = "yes";
    "admin users" = "+admin";
    "follow symlinks" = "yes";
    "force create mode" = "0666";
    "create mask" = "0666";
    "force directory mode" = "0777";
    "directory mask" = "0777";
  };
in
{
  imports = [
    ./hardware-configuration.nix
    ../../modules/healthchecks.nix
  ];

  networking.hostName = "readynas";

  # --- Boot ------------------------------------------------------------------

  # No bootloader: ReadyNAS OS is the bootloader (see the top of this file).
  # On every `switch`/`boot`, copy the new generation's kernel, initrd and
  # command line to ${kexecDir}. Written to a fresh directory and renamed into
  # place, so ReadyNAS OS never sees a kernel from one generation with the
  # initrd of another. The previous generation is kept as ${kexecDir}.old.
  boot.loader.grub.enable = false;
  boot.loader.external = {
    enable = true;
    installHook = pkgs.writeShellScript "readynas-kexec-install" ''
      set -eu
      PATH=${lib.makeBinPath [ pkgs.coreutils ]}
      top=$1
      new=${kexecDir}.new
      rm -rf "$new"
      mkdir -p "$new"
      cp -L "$top/kernel" "$new/bzImage"
      cp -L "$top/initrd" "$new/initrd"
      echo "init=$top/init $(cat "$top/kernel-params")" > "$new/cmdline"
      echo "$top" > "$new/toplevel"
      sync
      if [ -d ${kexecDir} ]; then
        rm -rf ${kexecDir}.old
        mv ${kexecDir} ${kexecDir}.old
      fi
      mv "$new" ${kexecDir}
      sync
    '';
  };

  boot.kernelParams = [
    # ReadyNAS OS's own settings. ttyS0 is the 3.3 V UART header, for the day a
    # console adapter is needed; hpet=disable is what Netgear booted with.
    "console=tty0"
    "console=ttyS0,115200"
    "hpet=disable"
    # A kernel panic reboots after 10 s (-> ReadyNAS OS, which then stays up).
    "panic=10"
  ];

  # Same for the (systemd) initrd: if it can't assemble the arrays or mount the
  # root, it would go to emergency.target and sit there, locked (no
  # emergencyAccess) and invisible without a console. Reboot instead. Device
  # waits time out on their own (90 s), so "root never appears" ends here too.
  boot.initrd.systemd.services.emergency = {
    overrideStrategy = "asDropin";
    serviceConfig.ExecStart = [
      ""
      "${config.boot.initrd.systemd.package}/bin/systemctl --no-block reboot"
    ];
  };
  boot.initrd.systemd.services.rescue = {
    overrideStrategy = "asDropin";
    serviceConfig.ExecStart = [
      ""
      "${config.boot.initrd.systemd.package}/bin/systemctl --no-block reboot"
    ];
  };

  # Hardware watchdog (iTCO_wdt): a hung kernel or PID 1 resets the box, which
  # lands in ReadyNAS OS (see the top of this file) instead of staying dark.
  systemd.settings.Manager = {
    RuntimeWatchdogSec = "60s";
    RebootWatchdogSec = "5min";
  };

  # Tells ReadyNAS OS this boot worked: SSH is listening and the network is up.
  # Until this runs, /boot/nixos-attempt (written by ReadyNAS OS just before
  # the kexec) stays, and the next power-on will stay in ReadyNAS OS.
  systemd.services.nixos-boot-ok = {
    description = "Mark this NixOS boot as good for the ReadyNAS OS kexec hook";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "sshd.service"
    ];
    wants = [ "network-online.target" ];
    requires = [ "sshd.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.coreutils}/bin/rm -f /boot/nixos-attempt";
    };
  };

  systemd.enableEmergencyMode = false;

  # --- Nix / base ------------------------------------------------------------

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # So `nixos-rebuild --target-host root@readynas` (pushing a closure built
    # on judy) is accepted without a signature. Never build on the Atom.
    trusted-users = [
      "root"
      "@wheel"
    ];
  };

  nixpkgs.config.allowUnfree = true;

  time.timeZone = "America/Los_Angeles";
  i18n.defaultLocale = "en_US.UTF-8";

  # 2 GB of RAM: keep the journal small and on disk (so a failed boot can be
  # read from ReadyNAS OS at /data/.nixos/var/log/journal).
  services.journald.settings.Journal = {
    Storage = "persistent";
    SystemMaxUse = "200M";
  };

  # --- Networking ------------------------------------------------------------

  # 192.168.86.35 is hard-coded in backup's and home's configs, so this box
  # must come back at that address no matter what the router decides. Static
  # .35 plus DHCP: the static address guarantees reachability on first boot
  # (no console to find a new lease from), DHCP keeps the router's DNS name
  # `readynas` and its view of the lease.
  networking.useNetworkd = true;
  networking.useDHCP = false;
  systemd.network.networks."10-lan" = {
    matchConfig.MACAddress = "e8:fc:af:e6:24:a8"; # the NIC ReadyNAS OS called eth0
    address = [ "192.168.86.35/24" ];
    gateway = [ "192.168.86.1" ];
    dns = [ "192.168.86.1" ];
    networkConfig = {
      DHCP = "yes";
      IPv6AcceptRA = true;
    };
    # Same client identity ReadyNAS OS used, so the router hands back .35.
    dhcpV4Config.ClientIdentifier = "mac";
    linkConfig.RequiredForOnline = "routable";
  };

  # Same pattern as the other hosts. Authenticating the node
  # (`tailscale up`) is a one-time manual step.
  services.tailscale.enable = true;
  networking.firewall.trustedInterfaces = [ "tailscale0" ];
  networking.firewall.allowedUDPPorts = [ config.services.tailscale.port ];

  # --- Users -----------------------------------------------------------------
  #
  # The accounts that own files on the volume and/or log in to Samba, with
  # ReadyNAS OS's numeric IDs so ownership on disk is unchanged. (uid 100,
  # `netgear@brian-donovan.com`, a ReadyCLOUD account, owns a few dirs; it is
  # not recreated and those dirs just show uid 100.)
  users.groups.admin.gid = 98;
  users.groups.guest.gid = 99;

  users.users.admin = {
    uid = 98;
    group = "admin";
    isSystemUser = true;
    home = "/home/admin";
    description = "ReadyNAS admin (Samba only)";
  };
  users.users.guest = {
    uid = 99;
    group = "guest";
    isSystemUser = true;
    description = "Samba guest account";
  };
  users.users.brian = {
    uid = 101;
    group = "users";
    isSystemUser = true; # a Samba account; SSH logins go to root
    home = "/home/brian";
    description = "Brian Donovan";
  };

  # --- SSH -------------------------------------------------------------------

  # root, key-only, with every key ReadyNAS OS accepted -- including home's
  # `copyparty-sshfs@home` (encode.sh's mobile-sync) -- plus judy's.
  users.users.root.openssh.authorizedKeys.keys = [
    # 1Password key
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINBvZDmCn71NMskaJHNVGxvMHiwRvyF/SjA/hFgCkX2K"
    # judy key (plain ed25519, no passphrase -- see the `Host *` block in hosts/common.nix)
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICUY9X3E8/7sbdQBj5P4ZxTWlZlMtflmEFW0hV3izOLs brian@judy"
    # home: ~/.ssh/readynas_sshfs (encode.sh mobile-sync)
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICA1yyOzbuW24K08bD5uG1gdl5+i9qJHTEG2rOWUNmtA copyparty-sshfs@home"
    # Carried over from ReadyNAS OS's root authorized_keys.
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHVDrcgLASiQ7GZysqzmlNzXyzinE/3fLAF+QSvoXmOS root@aerynos"
    "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDMfDflIKdKdJWYddKfgb0nvRdnN5K/q44ScKuDSrrxniOJLPpvf/QKei7s9AL0aQxMzqLL1M23EtVweMoletDwTYSkMPg1ctM8M/PO1J7I+KKpv0nw59mX7af2Y0DuEX2xMTXnlNJIbIvI9F1ktYLcXuD0lfHC4phReiSkHWVIB9GAHYCvQlYP/kmNo/Cp6auQCGWRyZnohu3iucE/hyXniUOTkuK3Sf8Vrsc4+I93ig8xb/gXxWTjso2LuGCN71W+E3NHUHiko7ppECETPz4qShlSGDEM1dJO19G3kteano0ClGigSLPhWuc+UMH+vNNytZOyTIRvEwOzPcN3njgoPJPSLx+21TLQvooHt4j148DHR8lvHcHY/n8O2JFugNKCXYvD8JEKuJ5MnW1DKvJ3ecQKlq3YDvPWZrCEkkSCW6GP1A/iFUVgA7Pb0rTN+LU7zOsAT+/91kfbQlPdomQeLZI4fM0xyhTiYUAMIN+THOdc08wVZMn5Un4bMGJCzRqsuZz82KUyz7Eh/x+Ymfa/g+ZlEd3VBv1ITeXoLh5SBSg4h7B5n9QYubpMgOrUttRAWfRL3YJr2MOCdY01cILQgBJ2ACtBOv0FUsGmMvll2sABgP1bkvQA/d/l3WF6fo+pJRkGAmAkBgNxkh1TXH5O3AdCRQTdnRPfy6c8LuCUwQ=="
  ];

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
    # ReadyNAS OS's RSA and ECDSA host keys were copied into place at install
    # time, so clients' known_hosts (home's BatchMode encode.sh!) still match.
    # ed25519 is new and generated on first boot.
    hostKeys = [
      {
        type = "rsa";
        path = "/etc/ssh/ssh_host_rsa_key";
      }
      {
        type = "ecdsa";
        path = "/etc/ssh/ssh_host_ecdsa_key";
      }
      {
        type = "ed25519";
        path = "/etc/ssh/ssh_host_ed25519_key";
      }
    ];
  };

  # --- Samba -----------------------------------------------------------------
  #
  # passdb.tdb and secrets.tdb were copied from ReadyNAS OS's
  # /var/lib/samba/private at install time: the first holds the account
  # passwords, the second the machine SID that the NT ACLs stored in
  # security.NTACL xattrs (acl_xattr) refer to. Settings below mirror
  # ReadyNAS OS's generated smb.conf, minus the ReadyNAS-only bits (snapper
  # VFS module, ReadyCLOUD domain stubs, printing).
  services.samba = {
    enable = true;
    openFirewall = true;
    nmbd.enable = true;
    settings = {
      global = {
        "netbios name" = "READYNAS";
        workgroup = "VOLUME";
        "server string" = "%h";
        security = "user";
        "passdb backend" = "tdbsam";
        "map to guest" = "bad user";
        "guest account" = "guest";
        "invalid users" = [ "root" ];
        # Kept from ReadyNAS OS: some LAN media player may still need it.
        "ntlm auth" = "ntlmv1-permitted";
        "server max protocol" = "SMB3";

        # macOS: same VFS stack and fruit settings as before, so resource
        # forks, Finder metadata and name mapping (catia) behave as they did.
        "vfs objects" = "catia fruit streams_xattr acl_xattr btrfs";
        "fruit:copyfile" = "yes";
        "fruit:encoding" = "native";
        "fruit:locking" = "netatalk";
        "ea support" = "yes";
        "store dos attributes" = "yes";
        "inherit acls" = "yes";
        "map acl inherit" = "no";
        "map archive" = "no";
        "map readonly" = "no";
        "dos filemode" = "yes";
        "delete readonly" = "yes";
        "delete veto files" = "yes";
        "veto files" = "/Network Trash Folder/Temporary Items/";
        "unix extensions" = "no";
        "use sendfile" = "yes";
        "smb2 leases" = "yes";
        "oplocks" = "yes";
        "hostname lookups" = "no";
        "template homedir" = "/home/%U";

        "load printers" = "no";
        "printcap name" = "/dev/null";
        "disable spoolss" = "yes";
        "log level" = "0 auth:2";
      };

      homes = {
        browseable = "no";
        writeable = "yes";
        public = "no";
        "valid users" = "%S";
      };
      home = {
        path = "/home";
        comment = "Private user folders";
        writeable = "yes";
        "valid users" = "+admin";
        "admin users" = "+admin";
      };
      data = {
        path = "/data";
        comment = "Volume 'data'";
        writeable = "yes";
        "valid users" = "+admin";
        "admin users" = "+admin";
        # NixOS's own root (and /nix/store) lives here; keep it out of the
        # share, and so out of the backup VM's restic runs.
        "veto files" = "/.nixos/";
      };
      Backups = {
        path = "/data/Backups";
        comment = "";
        "guest ok" = "yes";
        writeable = "yes";
        "admin users" = "+admin";
        "follow symlinks" = "yes";
      };
      Documents = mediaShare "/data/Documents" "Document folder";
      Music = mediaShare "/data/Music" "Music folder";
      Pictures = mediaShare "/data/Pictures" "Picture folder";
      Videos = mediaShare "/data/Videos" "Video folder";
    };
  };

  # Avahi is the mDNS responder; resolved (on by default with networkd) would
  # be a second one on the same port, which makes mDNS unreliable. NetBIOS
  # names come from nmbd, so resolved's LLMNR isn't needed either.
  services.resolved.settings.Resolve = {
    MulticastDNS = false;
    LLMNR = false;
  };

  # Discovery: Bonjour for Macs, WS-Discovery for Windows.
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true;
    publish = {
      enable = true;
      userServices = true;
    };
  };
  services.samba-wsdd = {
    enable = true;
    openFirewall = true;
  };

  # --- restic REST server (local backup target) ------------------------------
  #
  # Where judy backs up: on the LAN, so a daytime backup (when the laptop is
  # actually on) doesn't use the uplink. backup's nightly NAS -> planb run
  # carries these repos offsite as part of /data, so they need no second push.
  #
  # Set up like planb's (hosts/planb/configuration.nix explains the flags):
  # append-only, one htpasswd login per client confined to its own /<user>/
  # repo, and only client-side-encrypted data, so this box holds no key that
  # can read it. Reached over the tailnet only: tailscale0 is a trusted
  # interface and :8000 is not opened on the LAN.
  #
  # Not in a Samba share's own folder (Backups is guest-writable), but under
  # /data, so the `data` share -- which backup mounts as admin, a Samba admin
  # user with root access on that share -- still includes it. Client
  # credentials go in /data/restic/.htpasswd (`htpasswd -B /data/restic/.htpasswd
  # <client>`, then `chown restic:restic`).
  services.restic.server = {
    enable = true;
    listenAddress = "8000";
    dataDir = "/data/restic";
    appendOnly = true;
    privateRepos = true;
    prometheus = false;
  };

  # Don't start until the data volume is mounted, or the server would create an
  # empty dataDir under an unmounted /data and clients would push into it.
  systemd.services.restic-rest-server.unitConfig.RequiresMountsFor = [ "/data" ];

  # --- Disk health -----------------------------------------------------------

  # Each periodic job reports to its own healthchecks.io check, so a broken disk
  # emails. Schedule: btrfs scrub on the 1st, md parity check on the 15th, long
  # SMART self-test on the 22nd; they read every disk end to end, so never
  # together. Replacing a disk: nas-migration.md, "Replacing a disk".

  # smartd only runs the self-tests; readynas-disk-health reads the results.
  services.smartd = {
    enable = true;
    autodetect = true;
    defaults.autodetected = "-a -s (S/../.././04|L/../22/./04)";
  };

  # Checksum scrub of the data volume. Its unit is sandboxed off the network,
  # which the healthchecks pings need.
  services.btrfs.autoScrub = {
    enable = true;
    fileSystems = [ "/data" ];
    interval = "monthly";
  };
  services.healthchecks-ping."btrfs-scrub@data" = { };
  systemd.services."btrfs-scrub@data" = {
    overrideStrategy = "asDropin";
    serviceConfig = {
      PrivateNetwork = false;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
    };
  };

  # Hourly, and on every mdadm event (md-event below). Fails on anything wrong
  # right now (degraded array, parity mismatch, failing SMART, pending sectors,
  # heat), and on any rise in a counter that never goes back down (reallocated
  # sectors, ATA errors, btrfs errors): such a rise fails one run, so it emails
  # once and then recovers.
  services.healthchecks-ping.readynas-disk-health = { };
  systemd.services.readynas-disk-health = {
    description = "Check md arrays, SMART and btrfs error counters";
    path = with pkgs; [
      btrfs-progs
      gawk
      jq
      smartmontools
    ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "readynas-disk-health";
    };
    script = ''
      set +e -u
      state=/var/lib/readynas-disk-health
      fail=0
      bad() { echo "PROBLEM: $*"; fail=1; }
      increased() {
        local f=$state/$1
        if [ -r "$f" ] && [ "$2" -gt "$(cat "$f")" ]; then
          bad "$3 rose from $(cat "$f") to $2"
        fi
        echo "$2" > "$f"
      }

      n=$(grep -c '^md' /proc/mdstat)
      [ "$n" -eq 6 ] || bad "expected 6 md arrays, found $n"
      for md in /sys/block/md*/md; do
        dev=$(basename "$(dirname "$md")")
        level=$(cat "$md/level")
        degraded=$(cat "$md/degraded")
        mismatch=$(cat "$md/mismatch_cnt")
        echo "$dev $level degraded=$degraded sync=$(cat "$md/sync_action") mismatch=$mismatch"
        [ "$degraded" -eq 0 ] || bad "$dev is degraded ($degraded member(s) missing)"
        # md1 is swap, where RAID10 mismatches are normal.
        [ "$level" = raid10 ] || [ "$mismatch" -eq 0 ] || bad "$dev parity mismatch_cnt=$mismatch"
      done

      disks=$(for s in /sys/block/md*/slaves/*; do
        basename "$(dirname "$(readlink -f "$s")")"
      done | sort -u)
      [ "$(echo "$disks" | wc -w)" -eq 4 ] || bad "expected 4 disks in the arrays, found: $disks"
      for d in $disks; do
        j=$(smartctl -j -i -H -A -l error -l selftest "/dev/$d")
        rc=$?
        attr() { jq "[.ata_smart_attributes.table[]? | select(.id == $1) | .raw.value][0] // 0" <<< "$j"; }
        serial=$(jq -r '.serial_number // "unknown"' <<< "$j")
        temp=$(jq '.temperature.current // 0' <<< "$j")
        realloc=$(attr 5)
        pending=$(attr 197)
        offline=$(attr 198)
        errlog=$(jq '.ata_smart_error_log.summary.count // 0' <<< "$j")
        echo "$d $serial temp=$temp realloc=$realloc pending=$pending offline=$offline errlog=$errlog smartctl=$rc"
        # smartctl(8) EXIT STATUS: bits 0-4 and 7 mean "can't read" or "failing
        # now"; 5 and 6 only mean "something happened once", covered below.
        [ $((rc & 159)) -eq 0 ] || bad "$d: smartctl exit status $rc"
        [ "$pending" -eq 0 ] || bad "$d: $pending pending sectors"
        [ "$offline" -eq 0 ] || bad "$d: $offline offline uncorrectable sectors"
        [ "$temp" -le 55 ] || bad "$d: $temp °C"
        increased "$serial.realloc" "$realloc" "$d: reallocated sectors"
        increased "$serial.errlog" "$errlog" "$d: ATA error log count"
      done

      if stats=$(btrfs device stats /data); then
        grep -v ' 0$' <<< "$stats"
        increased btrfs-errors "$(awk '{ s += $2 } END { print s + 0 }' <<< "$stats")" \
          "btrfs error counters (btrfs device stats /data)"
      else
        bad "btrfs device stats /data failed"
      fi

      exit $fail
    '';
  };
  systemd.timers.readynas-disk-health = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "1h";
    };
  };

  # Monthly RAID parity check of every array but swap. md runs the checks one
  # at a time (they share disks), and throttles them under other I/O.
  # readynas-disk-health also flags a mismatch, hourly, until the next check.
  services.healthchecks-ping.readynas-md-check = { };
  systemd.services.readynas-md-check = {
    description = "md RAID parity check";
    serviceConfig = {
      Type = "oneshot";
      ExecStopPost = lib.mkBefore [
        (pkgs.writeShellScript "md-check-cancel" ''
          for md in /sys/block/md*/md; do
            [ "$(cat "$md/sync_action")" != check ] || echo idle > "$md/sync_action"
          done
        '')
      ];
    };
    script = ''
      set -u
      arrays=()
      for md in /sys/block/md*/md; do
        [ "$(cat "$md/level")" = raid10 ] || arrays+=("$md")
      done
      for md in "''${arrays[@]}"; do
        echo check > "$md/sync_action" || echo "$md: could not start check"
      done
      busy() {
        for md in "''${arrays[@]}"; do
          [ "$(cat "$md/sync_action")" = idle ] || return 0
        done
        return 1
      }
      while busy; do sleep 300; done
      fail=0
      for md in "''${arrays[@]}"; do
        n=$(cat "$md/mismatch_cnt")
        echo "$(basename "$(dirname "$md")") mismatch_cnt=$n"
        [ "$n" -eq 0 ] || fail=1
      done
      exit $fail
    '';
  };
  systemd.timers.readynas-md-check = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-15 01:00:00";
      Persistent = true;
    };
  };

  # Dead man's switch (../../modules/healthchecks.nix), check "readynas alive":
  # every 15 min, grace 1h. Only NixOS pings, so it also goes down when the box
  # is stuck on the ReadyNAS OS fallback, not just when it is off. Fails (->
  # fail ping) if the data volume isn't mounted or smbd isn't running. URL in
  # /root/healthchecks/readynas-heartbeat.url.
  services.healthchecks-ping.readynas-heartbeat = { };
  systemd.services.readynas-heartbeat = {
    description = "Heartbeat ping to healthchecks.io";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = [
        "${pkgs.util-linux}/bin/mountpoint -q /data"
        "${pkgs.systemd}/bin/systemctl is-active -q samba-smbd.service"
      ];
    };
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
  };
  systemd.timers.readynas-heartbeat = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "15min";
    };
  };

  environment.systemPackages = with pkgs; [
    btrfs-progs
    mdadm
    smartmontools
    kexec-tools
    rsync
    apacheHttpd # htpasswd, for restic server client logins
    # Called by mdadm --monitor (PROGRAM in hardware-configuration.nix).
    (writeShellScriptBin "md-event" ''
      ${util-linux}/bin/logger -t md-event -- "$*"
      ${systemd}/bin/systemctl start --no-block readynas-disk-health.service
    '')
  ];

  # First NixOS on this box. Do not bump on upgrades.
  system.stateVersion = "26.11";
}
