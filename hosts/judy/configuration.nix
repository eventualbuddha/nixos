# Host-specific config for "judy". Everything shared across machines lives in
# ../common.nix -- this file should only grow hardware quirks specific to this
# box (GPU driver, extra kernel params, etc).

{
  lib,
  pkgs,
  inputs,
  ...
}:

let
  # judy's own vxsuite guest's address on the `vmguard` bridge -- a static DHCP
  # reservation keyed on that guest's MAC in the network definition, exactly as
  # on work (modules/vmguard/NOTES.md item 7). Deliberately the same number work
  # uses: the subnet is isolated and per-host, so there is no collision, and
  # keeping both hosts identical is what lets a guest image move between them
  # without its baked-in proxy config needing a thought.
  guestAddr = "192.168.124.179";

  # Whether the root partition is LUKS yet. Flip to true only as part of the
  # procedure in ./ENCRYPTION.md: with it on, the default boot entry expects an
  # encrypted partition and will not boot an unencrypted one.
  encrypted = true;
in
{
  imports = [
    ./hardware-configuration.nix
    ../common.nix
    ../../modules/vmguard.nix
    ../../modules/healthchecks.nix
    inputs.nix-flatpak.nixosModules.nix-flatpak
  ];

  networking.hostName = "judy";

  # Framework publishes BIOS/EC updates for the Laptop 12 on LVFS.
  services.fwupd.enable = true;

  # The vxsuite VM runs on work, on a libvirt network only work can route to.
  # Reach it through the TCP relay work publishes on the tailnet (:2222 ->
  # guest:22, hosts/work/configuration.nix). User, agent forwarding and
  # connection multiplexing come from the `Host vx` block in ../common.nix;
  # this supplies the address, which is the one part that differs per machine.
  #
  # This used to be `ProxyJump vx-host.ts`. Three reasons it isn't:
  #
  #   - Two authentications means two YubiKey touches. The key here is
  #     touch-only by design -- setup-ssh-yubikey.sh sets no FIDO PIN and
  #     deliberately omits `-O verify-required` -- so every signature costs a
  #     tap: one to authenticate to work, one to the guest. Through the relay
  #     there is no second hop and no second tap.
  #   - Two SSH handshakes per connection, which is the cost
  #     home/desktop/tunnels.nix's master unit exists to amortise and which its
  #     comments called out by name.
  #   - The relay is the path a phone has to use regardless (an iOS client that
  #     won't do ProxyJump with a 1Password key is what prompted building it).
  #     If judy kept a different path, a broken relay would only ever be
  #     discovered from the couch, away from the machine that can fix it.
  #     Sharing it means it fails at a desk instead.
  #
  # What this gives up: work's sshd was a second gate on guest access, and now
  # tailnet membership plus a guest credential is enough. That gate went the
  # moment the relay existed for the phone -- keeping it for judy alone would
  # have protected the machine under physical control while the losable one
  # went without, which is backwards. The answer to a lost device is a
  # per-device guest key to revoke, not judy's transport.
  #
  # Not a DNAT rule on work, which is what the previous version of this comment
  # ruled out: libvirt's `LIBVIRT_FWI/FWO ... -j REJECT` pair rewrites and then
  # drops a DNAT'd packet on its way into virbr-guard. Those are FORWARD-chain
  # rules, and the relay's connection to the guest is locally-originated OUTPUT
  # traffic they never see -- which is why the Fedora-era userspace forward
  # worked for years while DNAT did not.
  #
  # 100.79.161.93 is work's tailnet address, the same one the `vx-host.ts`
  # block in ../common.nix carries. Keep the two in step.
  #
  # `vx.judy` is the second guest: judy runs a vxsuite VM of its own, behind its
  # own copy of the egress proxy (../../modules/vmguard.nix). That makes judy the
  # one machine where ../common.nix's "one name, one host" rule for `vx` cannot
  # hold -- there are two hosts to name. `vx` keeps meaning work's guest, which
  # is the one with the history and the one every other machine's `vx` also
  # reaches; judy's local guest gets the qualified name rather than the bare one,
  # so nothing that already works changes meaning.
  #
  # No relay and no ProxyJump for `vx.judy`: the guest is on this machine's own
  # virbr-guard, so it is a direct hop, and the YubiKey-tap argument above
  # doesn't arise. Everything else about both aliases -- user, agent forwarding,
  # connection multiplexing -- comes from the `Host vx vx.*` block in
  # ../common.nix, whose pattern was widened to cover the qualified name.
  #
  # `IdentityFile` + `IdentitiesOnly` pin a plain (non-FIDO) ed25519 key, which
  # is the one place here that deliberately does not want a YubiKey. Every
  # other credential on this machine is touch-only on purpose, but this guest is
  # a local, disposable build VM opened dozens of times a session, and without
  # `IdentitiesOnly` ssh would offer ~/.ssh/id_ed25519_sk first and demand a tap
  # per connection. What the key can reach bounds the trade: an isolated libvirt
  # network no other machine can route to, holding no credential of its own --
  # the GitHub PAT stays host-side in the proxy. The key is generated by hand
  # (`ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_vx`) and its public half goes
  # in the guest's authorized_keys, so neither half is declared here.
  programs.ssh.extraConfig = ''
    Host vx
      HostName 100.79.161.93
      Port 2222

    Host vx.judy
      HostName ${guestAddr}
      IdentityFile ~/.ssh/id_ed25519_vx
      IdentitiesOnly yes
  '';

  # The root partition is LUKS2, unlocked with a passphrase typed at boot. This
  # is what makes the passphrase-less ~/.ssh/id_ed25519 (the `Host *` block in
  # ../common.nix) an acceptable trade: a stolen laptop's disk is unreadable
  # without that passphrase. No TPM unlock on purpose: it would boot a thief
  # straight to the login screen, leaving the key behind the login alone.
  #
  # The btrfs filesystem inside keeps its UUID, so the mounts in
  # ./hardware-configuration.nix are unchanged. The partition is named by
  # PARTUUID, which encryption does not change. (/boot stays unencrypted, as
  # it must for the firmware to read it.)
  boot.initrd.luks.devices = lib.mkIf encrypted {
    cryptroot.device = "/dev/disk/by-partuuid/eeea21b8-5b9c-43b8-8d66-025a64aed0e7";
  };

  # --- Backups: judy -> readynas -> planb ------------------------------------
  #
  # /home/brian to the NAS's append-only restic server (hosts/readynas), not
  # straight to planb: judy is usually off overnight, so its backups run in the
  # daytime, and the NAS is on the LAN where planb is behind the uplink. backup's
  # nightly NAS -> planb run then carries this repo offsite with the rest of
  # /data. Client-side encrypted, so the copy of ~/.ssh/id_ed25519 in it is as
  # safe on either box as the LUKS volume keeps it here.
  #
  # Secrets (root-only, NOT in the store / git; escrow both in 1Password):
  #   /root/restic/judy.pass  repo ENCRYPTION key. Lose it = lose the backup.
  #   /root/restic/judy.env   RESTIC_REST_USERNAME=judy / RESTIC_REST_PASSWORD=...
  #                           (the `judy` entry in readynas's /data/restic/.htpasswd).
  #
  # Excluded: caches, container images, toolchains and package downloads, all
  # of which rebuild or re-download themselves.
  services.restic.backups.judy = {
    repository = "rest:http://readynas:8000/judy/";
    passwordFile = "/root/restic/judy.pass";
    environmentFile = "/root/restic/judy.env";
    initialize = true;
    paths = [ "/home/brian" ];
    exclude = [
      "/home/brian/.cache"
      "/home/brian/.local/share/containers"
      "/home/brian/.local/share/Trash"
      "/home/brian/.var/app/*/cache"
      "/home/brian/.rustup"
      "/home/brian/.cargo/registry"
      "/home/brian/.cargo/git"
      "/home/brian/.npm"
      "/home/brian/go/pkg/mod"
      "**/node_modules"
    ];
    extraBackupArgs = [ "--exclude-caches" ];
    # A laptop is often asleep or off at any fixed hour. Persistent runs a
    # missed backup at the next boot or resume.
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };

  # Dead man's switch (../../modules/healthchecks.nix). Check "judy -> readynas":
  # daily, with a grace long enough to cover the laptop being shut for a few
  # days. URL in /root/healthchecks/restic-backups-judy.url.
  services.healthchecks-ping.restic-backups-judy = { };

  # judy has 16G RAM and no swap, which meant a heavy from-source build (e.g.
  # bambu-studio's CGAL/OpenCASCADE/wxWidgets dependency tree) could blow past
  # physical memory and get OOM-killed instead of paging out. zram gives the
  # kernel somewhere to page under pressure without needing a swap partition.
  zramSwap.enable = true;

  # judy's touchpad scrolls too far per swipe. niri's scroll-factor scales the
  # distance of finger-sourced scroll events only, so apps still see a finger
  # source and keep their kinetic (inertial) scrolling.
  home-manager.users.brian.programs.niri.settings.input.touchpad.scroll-factor = 0.2;

  # bambu-studio (wxGTK3) crashes on startup under niri's native Wayland: an
  # early wx log-flush pops a message-box dialog whose underlying GTK window
  # fails to realize, leaving a NULL widget that crashes wx's cleanup path.
  # xwayland-satellite gives it a real X11 display to run through instead --
  # niri only needs to implement xdg_wm_base + wm_viewporter for this to
  # work, which even the plain nixpkgs niri build already does, so no need
  # to switch to niri-flake's niri-unstable package for this.
  home-manager.users.brian.systemd.user.services.xwayland-satellite = {
    Unit = {
      Description = "Xwayland outside your Wayland";
      BindsTo = "graphical-session.target";
      PartOf = "graphical-session.target";
      After = "graphical-session.target";
      Requisite = "graphical-session.target";
    };
    Service = {
      Type = "notify";
      NotifyAccess = "all";
      ExecStart = "${pkgs.xwayland-satellite}/bin/xwayland-satellite :0";
      StandardOutput = "journal";
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };

  # Bambu Studio: only judy has a Bambu printer, so keep this off other hosts.
  # Installed from Flathub (Bambu's official build) rather than nixpkgs, whose
  # build often misses the binary cache and then compiles for hours. Forced
  # onto X11 through xwayland-satellite (above), since it crashes on niri's
  # native Wayland.
  services.flatpak.packages = [ "com.bambulab.BambuStudio" ];
  services.flatpak.update.auto = {
    enable = true;
    onCalendar = "weekly";
  };
  services.flatpak.overrides.settings."com.bambulab.BambuStudio" = {
    Context.sockets = [
      "x11"
      "!wayland"
    ];
    Environment.GDK_BACKEND = "x11";
  };
  # Flatpak only mounts the X11 socket when DISPLAY is set on the host side,
  # and the niri session leaves it unset. This entry shadows Flathub's
  # exported one to set it for Bambu alone, leaving every other app on native
  # Wayland. It has to live in ~/.local/share (XDG_DATA_HOME): the Flatpak
  # export dirs come ahead of the home-manager profile in XDG_DATA_DIRS, so
  # an xdg.desktopEntries entry would lose to Flathub's.
  home-manager.users.brian.xdg.dataFile."applications/com.bambulab.BambuStudio.desktop".text = ''
    [Desktop Entry]
    Name=BambuStudio
    GenericName=3D Printing Software
    Icon=com.bambulab.BambuStudio
    Exec=env DISPLAY=:0 flatpak run --branch=stable --arch=x86_64 --command=entrypoint --file-forwarding com.bambulab.BambuStudio @@u %U @@
    Terminal=false
    Type=Application
    MimeType=model/stl;model/3mf;application/vnd.ms-3mfdocument;application/prs.wavefront-obj;application/x-amf;x-scheme-handler/bambustudio;model/step;
    Categories=Graphics;3DGraphics;Engineering;
    Keywords=3D;Printing;Slicer;slice;printer;convert;gcode;stl;obj;amf;SLA
    StartupNotify=false
    StartupWMClass=bambu-studio
  '';

  # Discord's official (Electron) client, judy only. Runs natively on Wayland
  # through the NIXOS_OZONE_WL / ELECTRON_OZONE_PLATFORM_HINT session variables
  # home/desktop/niri.nix sets.
  # BlueBubbles: iMessage client for the server on mini (../mini).
  home-manager.users.brian.home.packages = [
    pkgs.discord
    pkgs.bluebubbles
  ];

  # --- Prompt ----------------------------------------------------------------
  #
  # judy keeps the gruvbox-rainbow preset it has always had; home/core/shell.nix
  # sets tokyo-night as the default, which work takes as-is and the vxsuite VM
  # overrides with a purple recolor. Three machines, three prompts, so a
  # terminal is identifiable at a glance -- which is the whole point, given
  # judy reaches the other two over ssh.
  home-manager.users.brian.programs.starship.settings = fromTOML (
    builtins.readFile ../../home/core/starship-gruvbox-rainbow.toml
  );
}
