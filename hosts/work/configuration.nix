# Host-specific config for "work" -- Framework Desktop, AMD Ryzen AI Max+ 395
# ("Strix Halo") with a Radeon 8060S iGPU, 128 GB unified memory, 2x 2TB NVMe.
# Everything shared across machines lives in ../common.nix.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  # The guest's address on the `vmguard` bridge: a static DHCP reservation
  # keyed on the guest's MAC in the network definition, so it doesn't drift
  # (modules/vmguard/NOTES.md item 7).
  #
  # Bound to a name because two separate things need it and must not drift
  # apart: the `Host vx` block below, and the relay's proxy target.
  guestAddr = "192.168.124.179";
in
{
  imports = [
    ./hardware-configuration.nix
    ../common.nix
    ../../modules/vmguard.nix
  ];

  networking.hostName = "work";

  # --- Disk encryption -------------------------------------------------------
  #
  # Root is a LUKS2 container holding the btrfs volume; only the ESP is
  # cleartext. Unlock methods are enrolled with `systemd-cryptenroll` against
  # the live volume rather than declared here, so adding or revoking one never
  # needs a rebuild:
  #
  #   - recovery passphrase  (always keep one; nothing else can rescue you)
  #   - YubiKey FIDO2        (`--fido2-device=auto`, requires a touch)
  #   - TPM2                 (added only *after* Secure Boot is on -- PCR 7
  #                           measures Secure Boot state, so enrolling while
  #                           it is off would silently invalidate the slot the
  #                           moment it is switched on)
  #
  # The systemd initrd is what makes FIDO2/TPM2 unlock possible. Passphrase
  # entry still works as a fallback whenever no token is present.
  boot.initrd.luks.devices."cryptroot" = {
    device = "/dev/disk/by-partlabel/cryptroot";
    # Pass TRIM through to the SSD. This leaks which blocks are unused to an
    # attacker with repeated physical access -- an accepted trade for not
    # letting a 2TB NVMe degrade into its worst-case write-amplification.
    allowDiscards = true;
    crypttabExtraOpts = [ "fido2-device=auto" ];
  };

  # The ESP is 2 GiB and systemd-boot keeps a kernel + initrd per generation
  # there, so cap how many it retains. Older generations stay in the store and
  # remain switchable with `nixos-rebuild switch --rollback`; they just drop off
  # the boot menu.
  boot.loader.systemd-boot.configurationLimit = 10;

  # --- Hardware --------------------------------------------------------------

  # amdgpu needs redistributable firmware blobs. not-detected.nix already
  # defaults this on, but it is load-bearing enough on this box to be explicit.
  hardware.enableRedistributableFirmware = true;

  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  hardware.bluetooth.enable = true;

  # 125 GiB of RAM and no swap partition. zram gives the kernel somewhere to
  # page under pressure -- mostly insurance for heavy from-source rebuilds and
  # for the vxsuite guest's 64 GiB reservation.
  zramSwap.enable = true;

  # --- Containers ------------------------------------------------------------
  #
  # Docker, for the VotingWorks CI images (votingworks/cimg-debian12-*).
  # Deliberately *not* adding brian to the "docker" group: membership in it is
  # effectively passwordless root, and the Fedora install this replaces used
  # `sudo docker` too. Keep that.
  virtualisation.docker.enable = true;

  # --- The vxsuite VM --------------------------------------------------------
  #
  # This is the machine the VM actually runs on, so `ssh vx` is a direct hop
  # across the bridge. Everything else about the alias -- user, agent
  # forwarding, connection multiplexing -- comes from the `Host vx` block in
  # ../common.nix; only the address is host-specific.
  #
  # The guest is defined in libvirt's own state (`virsh dumpxml vxsuite`), not
  # here -- NixOS has no declarative option for libvirt domains.
  programs.ssh.extraConfig = ''
    Host vx
      HostName ${guestAddr}
  '';

  # --- Inbound SSH to the guest, for clients that can't take two hops --------
  #
  # A TCP listener on work that relays to the guest's sshd, so reaching the
  # guest is one connection rather than a ProxyJump. That exists for two
  # reasons: an iOS SSH client that will not do ProxyJump with a 1Password key
  # (which is what a phone has), and judy, where two hops means two YubiKey
  # touches because the key there is touch-only by design.
  #
  # This does NOT weaken the guest's isolation. vmguard blocks guest->internet;
  # this is host->guest, inbound. The guest still has no route off its own
  # subnet and the egress proxy is still its only way out -- the same point
  # NOTES.md item 7 made about the Fedora-era forward that this restores.
  #
  # `systemd-socket-proxyd`, NOT a DNAT rule, and the distinction is the whole
  # reason this is back. libvirt gives an isolated network a pair of
  # `LIBVIRT_FWI/FWO ... -j REJECT` rules, which drop a DNAT'd packet after it
  # has been rewritten -- so a nat-table forward really is unworkable here
  # without an ACCEPT ordered ahead of rules libvirt reinstalls on every network
  # reload. But those are FORWARD-chain rules, and a userspace relay never
  # produces forwarded traffic: it accepts on the host and opens its own
  # connection to the guest, which is locally-originated OUTPUT traffic the
  # REJECT pair never sees. That is why the Fedora forward worked for years
  # while a DNAT attempt did not. Two mechanisms, one name; the failure of the
  # second says nothing about the first.
  #
  # A dumb TCP relay is also what makes this safe to publish. The client's SSH
  # session terminates at the *guest* and verifies the guest's host key; work
  # carries ciphertext and holds no credential for the guest. A ProxyJump, by
  # contrast, makes work an authenticated hop, and an `ssh -W` relay would make
  # it one too.
  #
  # No `networking.firewall.allowedTCPPorts` entry, on purpose: the firewall
  # default-denies inbound and ../common.nix already lists tailscale0 in
  # `trustedInterfaces`, so binding all interfaces here yields a listener the
  # tailnet can reach and the LAN cannot. That is strictly tighter than the
  # Fedora original, which sat on 0.0.0.0:2222 with nothing in front of it.
  systemd.sockets.vx-ssh-forward = {
    description = "Listen for SSH connections bound for the vxsuite guest";
    wantedBy = [ "sockets.target" ];
    socketConfig.ListenStream = "2222";
  };

  systemd.services.vx-ssh-forward = {
    description = "Relay :2222 to the vxsuite guest's sshd";
    # Started by the socket, so no `wantedBy`. `requires` rather than `wants`:
    # without the passed-in listening fd this process has nothing to serve.
    requires = [ "vx-ssh-forward.socket" ];
    after = [ "vx-ssh-forward.socket" ];
    serviceConfig = {
      # Deliberately no `--exit-idle-time`. It would let the relay stop between
      # sessions and be socket-activated again, which is the tidier shape and
      # the one home/desktop/tunnels.nix uses -- but the clients this exists for
      # are a phone and a laptop holding long, mostly-silent sessions, and an
      # idle process is a much cheaper thing to be wrong about than a dropped
      # connection from the couch.
      ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd ${guestAddr}:22";
      Restart = "on-failure";
      RestartSec = 2;

      # It moves bytes between two sockets and needs nothing else.
      DynamicUser = true;
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
    };
  };

  # --- User identity ---------------------------------------------------------
  #
  # NixOS's isNormalUser default puts brian in the shared "users" group (gid
  # 100). Keep a user-private group instead, as Fedora and most distributions
  # do: with a shared primary group, every group-readable file in the home
  # directory is readable by any other member of "users", which is a strictly
  # worse default even on a single-user machine.
  #
  # Host-scoped deliberately: judy is an existing install whose files already
  # use the NixOS default, and changing it there would orphan their ownership.
  users.groups.brian.gid = 1000;
  users.users.brian = {
    group = "brian";
    extraGroups = [ "users" ]; # keep the membership isNormalUser would have granted
    # Start brian's systemd user manager at boot, not at first login, so the
    # user services that make this machine reachable from elsewhere come up
    # after a reboot with nobody at the desk: T3's background service
    # (t3code.service, installed by `t3 up`; its relay is how the T3 iOS app
    # reaches this machine) and home/vx-t3.nix's forward and Serve units.
    # It had been turned on by hand (/var/lib/systemd/linger/brian, 2026-11-09).
    linger = true;
  };

  # --- The old Fedora install, for reference ---------------------------------
  #
  # The second NVMe still holds the Fedora 44 system this replaced. Nothing was
  # copied out of its home directory on purpose -- dotfiles written against
  # /usr/bin paths do not belong on a system where home-manager owns that
  # config -- so this mount is how to go and fetch a specific file when needed.
  #
  # ro:                it is the rollback target; nothing here should ever write to it.
  # noauto+automount:  mounted on first access to /mnt/fedora, not at boot.
  # nofail:            when this disk is eventually wiped and reused, its
  #                    disappearance must not wedge the boot.
  fileSystems."/mnt/fedora" = {
    device = "/dev/disk/by-uuid/584cb26e-03fc-4d73-b2eb-1a24544133f8";
    fsType = "btrfs";
    options = [
      "subvol=/" # top level, so both the root and home subvolumes are visible
      "ro"
      "nofail"
      "noauto"
      "x-systemd.automount"
      "x-systemd.idle-timeout=60"
    ];
  };

  boot.initrd.systemd.emergencyAccess = true;

  # --- Git identity ----------------------------------------------------------
  #
  # This is the work machine, so commits made here carry the work address
  # instead of the personal one home/core/git.nix defaults to. The signing
  # key generated on this host is listed under both principals in
  # home/core/signing-keys.nix, so commits from either address still verify
  # everywhere.
  home-manager.users.brian.programs.git.settings.user.email = "brian@voting.works";

  # --- moshi-hook ------------------------------------------------------------
  #
  # Wanted on this machine and on the vxsuite guest, but not on judy, so it is
  # imported here rather than from home/ (which is judy+work) or home/core
  # (every machine). See home/moshi.nix for why it is bootstrapped rather than
  # packaged.
  # brian as tailscaled's operator, so `tailscale serve` runs without sudo --
  # which home/vx-t3.nix's vx-t3-serve user unit depends on. It had been set by
  # hand once and lived only in /var/lib/tailscale; declared, it is re-applied
  # by tailscaled-set.service on every switch, and `tailscale set` touches only
  # the flags it is given.
  services.tailscale.extraSetFlags = [ "--operator=brian" ];

  # Taildrop receiver. Files sent to this machine over Tailscale wait in
  # tailscaled's inbox until something runs `tailscale file get`, with no sign
  # they arrived. This unit waits on the inbox, moves each arrival into
  # ~/Downloads (numbering it rather than clobbering a same-named file), and
  # pops a desktop notification. It relies on the operator setting above, since
  # `file get` otherwise needs root.
  home-manager.users.brian.systemd.user.services.taildrop-receive = {
    Unit = {
      Description = "Receive Taildrop files into ~/Downloads";
      PartOf = "graphical-session.target";
      After = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "taildrop-receive";
          runtimeInputs = [
            config.services.tailscale.package
            pkgs.libnotify
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.gnused
            pkgs.xdg-utils
            pkgs.glib # gdbus
          ];
          text = ''
            dir="$HOME/Downloads"
            mkdir -p "$dir"

            # Opens the file manager on the received files with them selected,
            # through the freedesktop FileManager1 interface (Nautilus serves
            # it); falls back to just opening the folder.
            # Percent-encodes a path for a file:// URI, so spaces, quotes and
            # commas in names survive both the URI and gdbus's GVariant text.
            uri_encode() {
              local LC_ALL=C s=$1 out="" c i
              for (( i = 0; i < ''${#s}; i++ )); do
                c=''${s:i:1}
                case $c in
                  [A-Za-z0-9/._~-]) out+=$c ;;
                  *) printf -v c '%%%02X' "'$c"; out+=$c ;;
                esac
              done
              printf '%s' "$out"
            }

            show_in_folder() {
              local uris=() p
              for p in "$@"; do uris+=("'file://$(uri_encode "$p")'"); done
              if (( ''${#uris[@]} )); then
                local IFS=,
                gdbus call --session --dest org.freedesktop.FileManager1 \
                  --object-path /org/freedesktop/FileManager1 \
                  --method org.freedesktop.FileManager1.ShowItems "[''${uris[*]}]" "" &&
                  return
              fi
              xdg-open "$dir"
            }

            # One notification per batch. Clicking it (or "Open") opens the
            # file, or the folder for a batch; "Show in folder" opens the
            # folder with the received files selected. notify-send --wait
            # blocks until it is dismissed, so it runs in the background to
            # keep the receive loop going. It reads the caller's paths array,
            # captured when the subshell forks.
            notify() {
              local title=$1 body=$2 target=$3 image=$4
              local args=(--app-name=Taildrop --icon=folder-download --wait
                --action=default=Open --action=open=Open --action=folder="Show in folder")
              [[ -n $image ]] && args+=(--hint="string:image-path:file://$image")
              (
                case $(notify-send "''${args[@]}" "$title" "$body") in
                  default | open) xdg-open "$target" ;;
                  folder) show_in_folder "''${paths[@]}" ;;
                esac
              ) >/dev/null 2>&1 &
            }

            while true; do
              # Blocks until at least one file is in the inbox, moves all of
              # them, then returns. --verbose prints, per file,
              #   wrote NAME as PATH (N bytes)
              # PATH carries any number suffix --conflict=rename added.
              out=$(tailscale file get --wait --verbose --conflict=rename "$dir" 2>&1)
              echo "$out"

              paths=() sizes=()
              while IFS=$'\t' read -r path bytes; do
                paths+=("$path")
                sizes+=("$(numfmt --to=iec --suffix=B "$bytes")")
              done < <(grep -oE ' as /.* \([0-9]+ bytes\)' <<<"$out" |
                sed -E 's/^ as (.*) \(([0-9]+) bytes\)$/\1\t\2/')

              case ''${#paths[@]} in
                0)
                  notify "Taildrop" "Received files in ~/Downloads" "$dir" "" ;;
                1)
                  image=""
                  [[ $(xdg-mime query filetype "''${paths[0]}" 2>/dev/null) == image/* ]] &&
                    image=''${paths[0]}
                  notify "Received ''${paths[0]##*/}" \
                    "''${sizes[0]} · saved to ~/Downloads" "''${paths[0]}" "$image" ;;
                *)
                  body=""
                  for i in "''${!paths[@]}"; do
                    body+="''${paths[i]##*/} (''${sizes[i]})"$'\n'
                  done
                  notify "Received ''${#paths[@]} files" "''${body%$'\n'}" "$dir" "" ;;
              esac
            done
          '';
        }
      );
      # tailscaled down or logged out makes `file get` fail; back off and retry.
      Restart = "always";
      RestartSec = 10;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };

  # `t3 up` installed T3's background service here, into ~/.t3, and the
  # desktop app will not start on a home that service owns. So the app gets
  # its own and pairs with the service like any other environment. See the
  # option in home/desktop/t3code.nix.
  home-manager.users.brian.t3code.home = "/home/brian/.t3-desktop";

  home-manager.users.brian.imports = [
    ../../home/moshi.nix
    # The guest as a T3 linked environment, over a forward this side holds.
    ../../home/vx-t3.nix
    # Keeps the T3 background service above current, unless agents are running.
    ../../home/t3-update.nix
  ];
}
