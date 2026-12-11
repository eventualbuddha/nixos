# mini: the M1 Mac mini. Hosts the UTM VMs and is the one machine that talks to
# Apple (iCloud, Xcode). Reached as `mini` over the tailnet; a KVM covers the
# FileVault unlock after a power loss.
#
#   sudo darwin-rebuild switch --flake ~/nixos#mini
{
  pkgs,
  inputs,
  ...
}:

let
  user = "donovan";
in
{
  imports = [
    ./forgejo-runner.nix
    ./photos-backup.nix
  ];

  # Determinate Nix owns the daemon and /etc/nix/nix.conf.
  nix.enable = false;

  nixpkgs.hostPlatform = "aarch64-darwin";
  nixpkgs.config.allowUnfree = true;

  system.primaryUser = user;

  networking = {
    hostName = "mini";
    computerName = "mini";
    localHostName = "mini";
  };

  # Listed so nix-darwin applies `shell`. nix-darwin deletes known users that
  # are no longer declared, so never drop this user while it is here.
  users.knownUsers = [ user ];
  users.users.${user} = {
    uid = 502;
    home = "/Users/${user}";
    shell = pkgs.fish;

    # sshd also reads ~/.ssh/authorized_keys; keep that file absent.
    openssh.authorizedKeys.keys = [
      # judy, plain login key
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICUY9X3E8/7sbdQBj5P4ZxTWlZlMtflmEFW0hV3izOLs brian@judy"
      # judy, YubiKey login key
      "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIEulPeKr/e/wXjt/eyDyOrt0UodGzqndfWexz9Aa4v2JAAAABHNzaDo= brian@judy"
      # 1Password
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINBvZDmCn71NMskaJHNVGxvMHiwRvyF/SjA/hFgCkX2K"
    ];
  };

  programs.fish.enable = true;
  # programs.fish does not add fish to /etc/shells on nix-darwin.
  environment.shells = [ pkgs.fish ];

  # For masApps below; `mas get` needs root.
  environment.systemPackages = [ pkgs.mas ];

  # GUI apps only; CLI tools come from nixpkgs. The lists are authoritative.
  homebrew = {
    enable = true;
    onActivation = {
      # Not "zap": a stray edit should not delete an app's data.
      cleanup = "uninstall";
      autoUpdate = false;
      upgrade = false;
    };

    brews = [ ];

    # UTM is installed by hand (4.7.4); the cask would replace it under the
    # running VMs, so adopt it only with the VMs stopped.
    #
    # BlueBubbles (iMessage server for judy's client) is installed by hand from
    # its GitHub release and updates itself; Homebrew disabled its cask. Its
    # "Dynamic DNS" address is http://mini.tail42107.ts.net:1234, so clients
    # reach it only over the tailnet.
    casks = [
      "1password"
      "ghostty"
      "t3-code"
      "visual-studio-code"
    ];

    # Undeclared App Store apps are uninstalled too (which needs root and fails
    # the switch). Tailscale stays the App Store build: changing it means
    # re-joining the tailnet mini is reached over.
    masApps = {
      Tailscale = 1475387142;
      Xcode = 497799835;
      # Unused here; delete the app by hand, then drop this line.
      "1Password for Safari" = 1569813296;
    };
  };

  # Lets a switch run unattended over SSH. Root-equivalent for ${user}, since
  # darwin-rebuild activates whatever flake it is given.
  security.sudo.extraConfig = ''
    ${user} ALL=(root) NOPASSWD: /run/current-system/sw/bin/darwin-rebuild
  '';

  # After the Nix paths.
  environment.systemPath = [ "/opt/homebrew/bin" ];

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = { inherit inputs; };
    users.${user} = import ./home.nix;
    backupFileExtension = "pre-nix";
  };

  system.stateVersion = 6;
}
