# Shared system configuration, imported by every host in hosts/<name>/configuration.nix.
# Host files should only contain what's actually specific to that machine:
# ./hardware-configuration.nix, networking.hostName, and any hardware quirks
# (GPU driver, extra kernel params, etc).

{
  config,
  pkgs,
  inputs,
  ...
}:

let
  # The ArtCraft apps, built against this pkgs. Their file dialogs (rfd) dlopen
  # libdbus to reach the xdg-desktop-portal, but upstream's package.nix puts
  # `dbus` -- whose `out` output has no libraries -- on the RPATH, so the
  # dialog never opens. `dbus.lib` is where libdbus-1.so actually lives.
  artcraft = import "${inputs.artcraft}/default.nix" { inherit pkgs; };
  artcraftApps = map
    (app: artcraft.${app}.overrideAttrs (old: {
      runtimeDependencies = old.runtimeDependencies ++ [ pkgs.dbus.lib ];
    }))
    [
      "vectorcraft"
      "photocraft"
      "pdfcraft"
      "designcraft"
    ];
in
{
  imports = [
    inputs.artcraft.nixosModules.default
    ../modules/nixos-deploy.nix
  ];

  # Bootloader.
  boot = {
    loader.systemd-boot.enable = true;
    loader.efi.canTouchEfiVariables = true;

    # Use latest kernel.
    kernelPackages = pkgs.linuxPackages_latest;
  };

  networking.networkmanager.enable = true;

  # Set your time zone.
  time.timeZone = "America/Los_Angeles";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";

  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_US.UTF-8";
    LC_IDENTIFICATION = "en_US.UTF-8";
    LC_MEASUREMENT = "en_US.UTF-8";
    LC_MONETARY = "en_US.UTF-8";
    LC_NAME = "en_US.UTF-8";
    LC_NUMERIC = "en_US.UTF-8";
    LC_PAPER = "en_US.UTF-8";
    LC_TELEPHONE = "en_US.UTF-8";
  };

  i18n.supportedLocales = [
    "en_US.UTF-8/UTF-8"
  ];

  # Enable the X11 windowing system.
  services.xserver.enable = true;

  # GNOME, as a second session. niri (below) is the desktop this config is
  # built around; GDM lists both at the login screen, so either can be picked.
  services.displayManager.gdm.enable = true;
  services.desktopManager.gnome.enable = true;

  # GNOME's keyring provides an SSH agent, and gcr loads ~/.ssh keys into it on
  # demand. It advertises FIDO/"sk" keys but cannot sign with them -- there is
  # no security-key provider behind it -- so once it picks up
  # id_ed25519_sign_sk, signing dies with "agent refused operation". That is a
  # hard failure, not a slow path: `ssh-keygen -Y sign` uses the agent whenever
  # the agent claims the key, with no fallback to reading the file. It is also
  # an intermittent-looking one, since the key is only loaded on first use --
  # commits sign fine right up until something touches the agent.
  #
  # Every key on these machines is an sk key, so the gcr agent has nothing it
  # can usefully hold. OpenSSH's own agent does support them.
  services.gnome.gcr-ssh-agent.enable = false;
  programs.ssh.startAgent = true;

  # niri, the primary session. This also wires up desktop portals/polkit
  # and registers a Wayland session entry that GDM will list.
  #
  # Using nixpkgs' own `niri` package (not niri-flake's niri-stable/cache build):
  # niri-flake's pinned build wants an older libdisplay-info that's been removed
  # from the nixpkgs revision we're on, so we build from the same nixpkgs tree as
  # everything else instead of niri-flake's separately-pinned one.
  programs.niri.enable = true;
  programs.niri.package = pkgs.niri;

  # Flatpak, for apps not in nixpkgs (e.g. Fastmail's Flathub build). A
  # second, non-declarative package manager living alongside everything
  # else here -- used only for the handful of things that need it.
  services.flatpak.enable = true;

  # Keep systemd-tmpfiles' 10-day /tmp cleanup away from Chromium's (and so
  # Helium's) process-singleton dirs. A browser left running for 10+ days
  # otherwise has its /tmp/org.chromium.Chromium.*/SingletonCookie aged
  # out; the next launch then sees a cookie mismatch, decides the running
  # browser is gone, and starts a second one on the same profile -- which
  # greets you with "didn't shut down correctly" and fights the first over
  # the profile. `x` excludes the path (and its contents) from cleaning.
  systemd.tmpfiles.rules = [ "x /tmp/org.chromium.Chromium.*" ];

  # virt-manager (libvirt/QEMU-KVM), for local VMs. OVMF (UEFI guest firmware)
  # ships by default now, no separate opt-in needed.
  virtualisation.libvirtd.enable = true;
  # Virtual TPMs for the guests, so a guest key can be used but not copied out.
  virtualisation.libvirtd.qemu.swtpm.enable = true;
  programs.virt-manager.enable = true;

  # No libvirt SSH proxy (`ssh qemu/<domain>` over vsock). Nothing here uses
  # it, since the guests are reached by address (`Host vx`, `Host debian13`),
  # and the `Include` it adds to /etc/ssh/ssh_config breaks ssh inside
  # appimage-run's sandbox (see programs.appimage below). The sandbox runs in a
  # user namespace where root-owned files appear to be owned by nobody, and ssh
  # refuses an included config file with that owner: "Bad owner or permissions
  # on .../30-libvirt-ssh-proxy.conf", and then it exits.
  #
  # systemd's equivalent (`ssh vsock/<cid>`, `ssh machine/<name>`) adds an
  # Include of its own and breaks ssh the same way. It is unused here too.
  virtualisation.libvirtd.sshProxy = false;
  programs.ssh.systemd-ssh-proxy.enable = false;

  # virtiofsd, for `<filesystem><driver type='virtiofs'/>` shares -- the vxsuite
  # VM mounts ~/code/vxsuite and ~/code/election-definitions that way. libvirt
  # looks for the vhost-user backend's JSON descriptor in a fixed set of
  # directories rather than on $PATH, so merely installing the package isn't
  # enough; `vhostUserPackages` is what puts the descriptor somewhere libvirt
  # actually searches. Without this, starting such a domain fails with
  # "Unable to find a satisfying virtiofsd".
  virtualisation.libvirtd.qemu.vhostUserPackages = [ pkgs.virtiofsd ];

  # USB passthrough from virt-manager's console ("Redirect USB device").
  # spice-gtk shells out to `spice-client-glib-usb-acl-helper` to chown the
  # device node, and that helper has to be privileged -- upstream ships it
  # setuid, which the store cannot do. Without this, redirection fails with the
  # helper simply not being found: nothing installs it onto PATH otherwise, so
  # the error names a missing binary rather than a missing privilege.
  #
  # This option is the whole fix -- it puts a `cap_fowner+ep` wrapper in
  # /run/wrappers/bin and installs spice-gtk for its polkit actions. Capability
  # rather than full setuid, but the grant is still real: as upstream's
  # description says, it lets unprivileged users hand *any* USB device on the
  # machine to a VM. Acceptable on single-user desktops; it is the reason this
  # is opt-in rather than on by default.
  virtualisation.spiceUSBRedirection.enable = true;

  # Shared container config (/etc/containers/{policy.json,registries.conf,...}).
  # podman is a home-manager package from home/toolchains.nix, which installs
  # the binary but nothing system-level -- and containers/image refuses to run
  # without a signature policy, so `podman run` dies with "no policy.json file
  # found at any of the following". Every NixOS host here imports ../home and
  # therefore has podman, so this belongs in common rather than per-host.
  virtualisation.containers.enable = true;

  # Tailscale. `trustedInterfaces` skips the firewall for anything already
  # on the tailnet; the UDP port is opened so peers can connect directly
  # instead of relaying through a DERP server. Authenticating this machine
  # (`sudo tailscale up`, opens a browser login) is a one-time manual step --
  # not something to script.
  services.tailscale.enable = true;
  networking.firewall.trustedInterfaces = [ "tailscale0" ];
  networking.firewall.allowedUDPPorts = [ config.services.tailscale.port ];

  # brian as tailscaled's operator, so `tailscale serve` and `tailscale file
  # get` run without sudo -- which work's vx-t3-serve user unit
  # (home/vx-t3.nix) and the Taildrop receiver (home/desktop/taildrop.nix)
  # depend on. It had been set by hand once on work and lived only in
  # /var/lib/tailscale; declared, it is re-applied by tailscaled-set.service on
  # every switch, and `tailscale set` touches only the flags it is given.
  services.tailscale.extraSetFlags = [ "--operator=brian" ];

  # MagicDNS answers tailnet names and forwards the rest to the system base
  # config, which under DHCP is the router -- whose resolver answers in ~1s
  # against 23ms here. IPv4 only: neither machine has an IPv6 default route.
  networking.nameservers = [
    "1.1.1.1"
    "1.0.0.1"
  ];

  # Those nameservers reach tailscaled only once network-local-commands has
  # registered them with resolvconf, and nothing otherwise orders the two:
  # tailscaled waits on NetworkManager-wait-online, which is not itself
  # ordered after network.target.
  systemd.services.tailscaled.after = [ "network-local-commands.service" ];

  # Keep DNS out of nsncd's worker pool. On NixOS every glibc NSS lookup --
  # user, group, AND hostname -- funnels through the nscd socket to nsncd,
  # which serves them all from 8 worker threads with a 10s handoff timeout.
  # resolv.conf points at Tailscale MagicDNS (100.100.100.100), which goes
  # dark for a while after every resume until tailscaled reconnects; a burst
  # of DNS lookups then wedges all 8 workers, and even purely local lookups
  # queue behind them for the full 10s. Caught live: nvim frozen 10s inside
  # getpwuid() -> __nscd_open_socket -> wait_on_socket while opening a
  # buffer's swapfile (hang-recorder.log, 2026-09-01 08:59, four minutes
  # after resume). Same stack on any NixOS host with this setup, which is
  # why it hit both judy and work but never the non-NixOS boxes.
  #
  # NSNCD_IGNORE_HOSTS makes nsncd refuse the five host-lookup request types
  # so glibc falls back to resolving in-process: slow DNS then only blocks
  # the app doing the lookup, never the shared pool. The trade: in-process
  # fallback can't load out-of-tree NSS modules (libnss_mymachines/
  # myhostname have no well-known path on NixOS), so hosts resolution
  # becomes /etc/hosts + DNS -- which is everything we actually use; glibc
  # ships its own files/dns modules and NixOS writes the hostname into
  # /etc/hosts. passwd/group lookups still go through nsncd, NSS modules
  # intact.
  systemd.services.nscd.environment.NSNCD_IGNORE_HOSTS = "true";

  # 1Password (CLI + GUI, with polkit/browser-integration wrappers).
  programs._1password.enable = true;
  programs._1password-gui = {
    enable = true;
    polkitPolicyOwners = [ "brian" ];
  };

  # Lets dynamically-linked binaries (e.g. Mason-installed LSP servers used by
  # LazyVim) run on NixOS.
  programs.nix-ld.enable = true;

  # Configure keymap in X11
  services.xserver.xkb = {
    layout = "us";
    variant = "";
  };

  # Enable CUPS to print documents.
  services.printing.enable = true;

  # Enable sound with pipewire.
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  # Shells.
  programs.fish.enable = true;

  # Define a user account. Don't forget to set a password with `passwd`.
  users.users."brian" = {
    isNormalUser = true;
    description = "Brian Donovan";
    extraGroups = [
      "networkmanager"
      "wheel"
      "libvirtd"
    ];
    shell = pkgs.fish;
    packages = with pkgs; [
      #  thunderbird
    ];
    openssh.authorizedKeys.keys = [
      # 1Password key
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINBvZDmCn71NMskaJHNVGxvMHiwRvyF/SjA/hFgCkX2K"
      # judy key (plain ed25519, no passphrase -- see the `Host *` block in hosts/common.nix)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICUY9X3E8/7sbdQBj5P4ZxTWlZlMtflmEFW0hV3izOLs brian@judy"
    ];
  };

  programs.ssh = {
    extraConfig = ''
      # The vxsuite VM, a libvirt guest on work.
      #
      # `HostName` is deliberately NOT set here. `vmguard` is an isolated
      # network -- no `<forward>` in its XML -- so the guest's address is
      # routable only from work itself, and every other machine reaches it
      # through the TCP relay work publishes on the tailnet
      # (hosts/work/configuration.nix). Those are different addresses, so each
      # host file supplies its own.
      #
      # It could not be defaulted here and overridden per host anyway:
      # ssh_config is first-value-wins, and the order these `extraConfig`
      # fragments get concatenated is not something the module system promises.
      # A default would be silently honoured or silently ignored depending on
      # evaluation order. What stays here is only what is the same everywhere.
      #
      # The alias is still `vx` on every machine rather than one name for local
      # and another for remote: one name, one host, reached the way each
      # machine can reach it.
      #
      # ControlMaster/ControlPath: home/desktop/tunnels.nix's per-connection `ssh -W`
      # forwards would otherwise renegotiate a full handshake every time a
      # browser tab reconnects to localhost:3000. Sharing one connection makes
      # a reconnect a new channel on an existing one instead.
      #
      # `no` rather than `auto`, though: `tunnel-frontend-master.service` is the
      # only thing that creates the master, connecting with
      # `-o ControlMaster=yes` and parking it on this ControlPath. Everything
      # else -- the forwards and interactive `ssh vx` alike -- is purely a
      # client, using that connection when it's there and making an ordinary one
      # when it isn't (ssh falls back on its own if the ControlPath won't open).
      #
      # `auto` lets whoever arrives first own the socket, which put master
      # setup and teardown inside the browser's request path; home/desktop/tunnels.nix
      # has the failure that came of it. It also had a sharp edge for
      # interactive use: interrupting an attempt that never authenticated --
      # Ctrl-C at an unexpected password prompt, a killed `ssh` -- could leave a
      # backgrounded master parked here that answered on the socket but could
      # never open a session, so every later `ssh vx` blocked on it instead of
      # failing. Nothing but the unit creates a master now, so neither happens.
      # `ssh -O check vx` still says whether one is up, and
      # `systemctl --user restart tunnel-frontend-master` replaces it.
      #
      # No ControlPersist: that governs how long an auto-started master lingers
      # after its last client, and this master isn't auto-started -- it lives
      # exactly as long as the unit does.
      # `vx.*` is here so a machine running a second guest can name it without
      # restating any of the above. judy is the one that does -- it has a
      # vxsuite VM of its own behind its own egress proxy, reached as `vx.judy`
      # -- and the bare `vx` still means work's guest everywhere, including
      # there. The multiplexing settings are inert for the qualified names:
      # `ControlMaster no` makes every alias a pure client, and only
      # tunnel-frontend-master.service ever creates a master, for `vx` alone.
      Host vx vx.*
        User vx
        ForwardAgent yes
        ControlMaster no
        ControlPath ~/.ssh/cm-%r@%h:%p

      # work itself, over Tailscale. `vx` no longer jumps through this -- it
      # goes to work's relay on port 2222 instead -- but this is still how to
      # reach work's own shell from judy or a phone.
      Host vx-host.ts
        HostName 100.79.161.93
        User brian

      # The Mac Mini (UTM host for the backup VM). Its tailnet name is still
      # `vx-mini-2` from when it was a work machine, hence the alias.
      Host mini
        HostName 100.108.13.88
        User donovan

      # The ReadyNAS authorizes keys for root only (hosts/readynas), so a bare
      # `ssh readynas` would otherwise try brian and be refused.
      Host readynas
        User root

      # The machines that get deployed to and administered by hand, where a
      # session is many short ssh/scp/rsync/nixos-rebuild connections in a row.
      # Reusing one authenticated connection per host makes that one
      # authentication rather than one per command. `backup`, `planb` and
      # `home` resolve through MagicDNS, so they need no HostName.
      #
      # Named hosts only, never a catch-all: ssh_config is first-value-wins, so
      # a `Host *` `ControlMaster auto` here would beat the `ControlMaster no`
      # that the `vx` block above depends on whenever it came first, and hand
      # every browser connection to localhost:3000 its own master and its own
      # authentication.
      Host mini backup planb home
        ControlMaster auto
        ControlPath ~/.ssh/cm-%r@%h:%p
        ControlPersist 8h
        ServerAliveInterval 30

      # SSH logins use a plain, passphrase-less ed25519 key per machine
      # (~/.ssh/id_ed25519, generated by hand), not the YubiKey. Deliberately
      # promptless: T3 Code and herdr each open one connection per host with
      # multiplexing forced off, so a reconnect was a burst of identical touch
      # (or 1Password approval) prompts that couldn't be tied to any particular
      # request -- friction without meaningful assurance. The trade is that
      # whoever can read the file can log in wherever it's authorized.
      #
      # IdentitiesOnly so ssh never falls through to ~/.ssh/id_ed25519_sk (or an
      # sk key sitting in the agent) and asks for a tap after all. IdentityFile
      # is cumulative rather than first-value-wins, so `vx.judy` still adds its
      # own key on top of this one, and `-i` still works.
      #
      # Git signing is separate and unchanged: it still uses the YubiKey via
      # ~/.ssh/id_ed25519_sign_sk (home/core/git.nix).
      Host *
        IdentityFile ~/.ssh/id_ed25519
        IdentitiesOnly yes
    '';
  };

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = { inherit inputs; };
    users."brian" = import ../home;
    # Pre-existing dotfiles (e.g. ~/.config/fish/config.fish) get backed up
    # with this suffix instead of making activation fail outright.
    backupFileExtension = "backup";
  };

  # Install firefox.
  programs.firefox.enable = true;

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  # Fonts: Nerd Font (ghostty/noctalia glyphs) + broad Unicode/emoji coverage.
  fonts.packages = with pkgs; [
    nerd-fonts.jetbrains-mono
    noto-fonts
    noto-fonts-color-emoji
  ];

  # The ArtCraft module, for its /usr/share/fonts link to the system fonts: the
  # apps' text tools look only there, not through fontconfig. The apps
  # themselves are `artcraftApps` above, installed below.
  programs.artcraft = {
    enable = true;
    apps = [ ];
  };

  # Run AppImages directly: binfmt hands any AppImage that gets exec'd to
  # appimage-run. home/desktop/t3code.nix is why. T3 Code updates itself by
  # replacing its own AppImage file, then relaunches it with a plain exec, and
  # the URL-handler .desktop entry it writes for itself does the same. Without
  # binfmt, both of those are an ELF that cannot find its loader on NixOS.
  #
  # One change from stock appimage-run: its bubblewrap sandbox builds a fresh
  # /etc and symlinks in only nixpkgs' list of host entries, and /etc/ssh is
  # not on that list. So anything an AppImage runs `ssh` for silently loses
  # every alias in programs.ssh.extraConfig. T3's SSH environments reported
  # "Could not resolve hostname vx" because of this. The symlink goes to
  # /.host-etc, where the sandbox already mounts the real /etc read-only, the
  # same way nixpkgs links in the rest. ssh_config's own symlinks into
  # /etc/static resolve because /etc/static is on that list. It also depends
  # on virtualisation.libvirtd.sshProxy being off; see above.
  programs.appimage = {
    enable = true;
    binfmt = true;
    package = pkgs.appimage-run.override {
      buildFHSEnv =
        args:
        pkgs.buildFHSEnv (
          args
          // {
            extraBwrapArgs = (args.extraBwrapArgs or [ ]) ++ [ "--symlink /.host-etc/ssh /etc/ssh" ];
          }
        );
    };
  };

  # List packages installed in system profile. To search, run:
  # $ nix search wget
  environment.systemPackages =
    with pkgs;
    [
      vim # Do not forget to add an editor to edit configuration.nix! The Nano editor is also installed by default.
      wget
      curl
      neovim
      git
      pam_u2f # provides `pamu2fcfg`, used to enroll a YubiKey below
    ]
    ++ artcraftApps;

  # YubiKey for sudo + GUI polkit prompts only (not GDM login).
  # control = "sufficient" (this is NixOS's own default -- restated here so it's
  # obvious that password auth always still works, key or no key).
  security.pam.u2f = {
    enable = false; # keep the global default off; opt in per-service below
    control = "sufficient";
    # cue=false: with it on, the password fell back to *visibly echoing* on
    # screen every time the key wasn't touched (reliably reproducible) --
    # the "touch your device" reminder writes to the tty outside PAM's
    # normal conversation flow, and something in that path was leaving
    # echo in the wrong state by the time pam_unix's password prompt ran.
    # Auth itself was never affected, only the on-screen echo.
    settings.cue = false;
  };
  security.pam.services.sudo.u2f.enable = true;
  security.pam.services.polkit-1.u2f.enable = true;

  # On-screen "your YubiKey wants a touch" notification, for both machines.
  # Every touch-gated operation here is silent by default -- sudo and polkit
  # via pam_u2f, git signing and ssh via the sk- keys -- and the only feedback
  # is the key itself blinking, wherever it happens to be plugged in. pam_u2f's
  # own `cue` is not the answer: it is disabled deliberately (see the echo bug
  # noted on security.pam.u2f above), and it would only ever cover the tty
  # case, never a polkit dialog or a `git commit` from an editor.
  #
  # This detects touch requests by listening on /dev/hidraw* for them as per
  # the FIDO spec, so one mechanism covers all of the above rather than just
  # one path. It runs as a systemd user service and reads the device through
  # the uaccess ACL systemd already grants the logged-in user, so it needs no
  # privileges of its own. Verified against a real signing request: the U2F
  # watcher fires the moment the key is asked for a touch.
  #
  # It also ships GPG and ssh-agent watchers, which will log that they are
  # disabled -- there is no gpg-agent here and nothing uses the OpenPGP
  # applet. Harmless; the U2F watcher is the one that matters.
  #
  # The detector's own libnotify output is deliberately off. It sends a plain
  # normal-urgency notification with hardcoded text, which under noctalia's
  # theme renders dark-on-dark and is easy to miss -- exactly the thing this is
  # supposed to prevent. noctalia's notification filters cannot fix that: they
  # gate what is allowed through (toast/history/sound/dnd) and can override the
  # duration, but they do not restyle anything.
  #
  # Instead the detector's unix socket is consumed directly. It emits fixed
  # 5-byte events (U2F_1/U2F_0, and the GPG/MAC equivalents), which is enough
  # to raise a *critical* urgency notification on the way in and retract it on
  # the way out. Critical is the part that matters: noctalia styles it
  # distinctly from normal, so the prompt actually stands out.
  # Notifications go out over org.freedesktop.Notifications, served by
  # noctalia under niri and by gnome-shell under GNOME.
  programs.yubikey-touch-detector = {
    enable = true;
    libnotify = false;
  };

  systemd.user.services.yubikey-touch-notify = {
    description = "Show a critical notification while the YubiKey waits for a touch";
    # Connecting to the socket is what socket-activates the detector, so this
    # must not start before the socket unit exists.
    requires = [ "yubikey-touch-detector.socket" ];
    after = [
      "yubikey-touch-detector.socket"
      "graphical-session.target"
    ];
    partOf = [ "graphical-session.target" ];
    wantedBy = [ "graphical-session.target" ];
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = 2;
      ExecStart = pkgs.writeShellScript "yubikey-touch-notify" ''
        set -uo pipefail

        # -t 0 means the toast never expires on its own, so every shown
        # notification must be closed explicitly when the touch completes --
        # otherwise a stale "touch your key" prompt sits on screen forever.
        # The id from --print-id is what makes that retraction possible.
        id=""
        while IFS= read -r -N 5 msg; do
          case "$msg" in
            U2F_1|GPG_1|MAC_1)
              id=$(${pkgs.libnotify}/bin/notify-send --print-id \
                     --urgency=critical --expire-time=0 --app-name=YubiKey \
                     --icon=${pkgs.yubikey-touch-detector}/share/icons/hicolor/128x128/apps/yubikey-touch-detector.png \
                     "Touch your YubiKey" "Waiting for a touch to continue")
              ;;
            U2F_0|GPG_0|MAC_0)
              if [ -n "$id" ]; then
                ${pkgs.glib}/bin/gdbus call --session \
                  --dest org.freedesktop.Notifications \
                  --object-path /org/freedesktop/Notifications \
                  --method org.freedesktop.Notifications.CloseNotification "$id" \
                  >/dev/null 2>&1 || true
                id=""
              fi
              ;;
          esac
        done < <(${pkgs.socat}/bin/socat -u UNIX-CONNECT:"$XDG_RUNTIME_DIR/yubikey-touch-detector.socket" -)
      '';
    };
  };

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  # programs.gnupg.agent = {
  #   enable = true;
  #   enableSSHSupport = true;
  # };

  # List services that you want to enable:

  # Enable the OpenSSH daemon.
  services.openssh.enable = true;

  # Keys only.
  #
  # BOTH settings, not just PasswordAuthentication. `UsePAM` is on (it is the
  # NixOS default and this does not change it), and keyboard-interactive
  # reaches PAM's password stack by a separate path -- so turning off only the
  # first leaves `ssh` still offering a password prompt, which is the failure
  # mode where the setting looks applied and is not.
  #
  # Both were previously at their NixOS defaults, which is to say both were
  # `true`. Every key that needs to reach these machines is already in
  # `users.users.brian.openssh.authorizedKeys.keys` above.
  #
  # The guest is not covered by this -- hosts/vxdev is standalone home-manager
  # on Debian and owns nothing under /etc -- so it does the same thing from an
  # activation step. See `disableSshPasswordAuth` in hosts/vxdev/home.nix.
  services.openssh.settings = {
    PasswordAuthentication = false;
    KbdInteractiveAuthentication = false;
  };

  # Open ports in the firewall.
  # networking.firewall.allowedTCPPorts = [ ... ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It's perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "26.05"; # Did you read the comment?

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
}
