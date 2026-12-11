{
  description = "brian's NixOS config: niri + ghostty + noctalia";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    niri.url = "github:sodiboo/niri-flake";

    # For mini. Must match nixpkgs' release, so update the two together.
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # LazyVim starter, seeded into ~/.config/nvim by home/editor.nix. Not a
    # flake -- just a source tree to copy from, pinned so the bootstrap is
    # reproducible and needs no network at activation time.
    lazyvim-starter = {
      url = "github:LazyVim/starter";
      flake = false;
    };

    # The ~/projects worktree manager: binaries, fish function, completions and
    # starship segment, all from its `homeModules.default`. vxdev only.
    proj = {
      url = "github:eventualbuddha/proj";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # The libvirt USB attach/detach CLI, consumed through its `homeModules.default`
    # from home/libvirt.nix. NixOS hosts only (judy, work): the Debian guest in
    # hosts/vxdev has no libvirtd to point it at.
    virsh-usb = {
      url = "github:eventualbuddha/virsh-usb";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # ArtCraft apps (open-source Adobe-suite alternatives), packaged from their
    # release AppImages. Consumed through its `nixosModules.default` from
    # hosts/common.nix; `nix flake update artcraft` picks up new releases.
    artcraft = {
      url = "github:ipeglin/artcraft-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Declarative Flatpak installs and overrides, consumed through its
    # `nixosModules.nix-flatpak` from hosts/judy (Bambu Studio).
    nix-flatpak.url = "github:gmodena/nix-flatpak/?ref=v0.8.0";

    # Hardware profiles for non-PC machines. `planb`, the backup Pi, uses its
    # Raspberry Pi 4 firmware/boot profile (hosts/planb/hardware-configuration.nix).
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";

    # Secure Boot for `home`: signs each generation's UKI with our own keys, so
    # TPM2 (PCR 7) can unlock its LUKS root unattended. hosts/home only.
    lanzaboote = {
      url = "github:nix-community/lanzaboote";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Declarative partitioning for `home`, which is what lets nixos-anywhere
    # install it remotely. hosts/home/disko.nix.
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
      niri,
      nix-darwin,
      ...
    }@inputs:
    let
      # Add a new machine by dropping a hosts/<name>/{configuration.nix,
      # hardware-configuration.nix} (the latter from `nixos-generate-config`
      # on that machine) and adding one line below: `<name> = mkHost "<name>";`.
      # Everything shared (niri/ghostty/noctalia/home-manager/etc.) comes from
      # hosts/common.nix and home/ automatically.
      # Plain nixpkgs instance for the outputs that are not a nixosSystem
      # (standalone home-manager): there is no NixOS around to inherit
      # `nixpkgs.config` from, so allowUnfree has to be set here.
      pkgsFor =
        system:
        import nixpkgs {
          inherit system;
          config.allowUnfree = true;
        };

      mkHost =
        name:
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = { inherit inputs; };
          modules = [
            ./hosts/${name}/configuration.nix
            niri.nixosModules.niri
            home-manager.nixosModules.default
          ];
        };

      # A headless server host, not a desktop. Unlike mkHost it takes the
      # system (planb is aarch64) and pulls in NEITHER the niri module NOR
      # home-manager -- the host's own configuration.nix is self-contained and
      # deliberately does not import hosts/common.nix (the desktop). Its Pi
      # hardware profile comes from nixos-hardware, imported in the host's
      # hardware-configuration.nix via `inputs`.
      mkServer =
        { name, system }:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit inputs; };
          modules = [ ./hosts/${name}/configuration.nix ];
        };
    in
    {
      nixosConfigurations = {
        judy = mkHost "judy";
        work = mkHost "work";

        # The offsite backup Pi. See hosts/planb and
        # ~/Documents/remote-backup-planning/planb-setup.md.
        planb = mkServer {
          name = "planb";
          system = "aarch64-linux";
        };

        # The backup client: an aarch64 UTM VM on the Mac Mini that reads the
        # NAS and pushes to planb. Also the native aarch64 builder for planb.
        # See ~/Documents/remote-backup-planning/backup-vm-setup.md.
        backup = mkServer {
          name = "backup";
          system = "aarch64-linux";
        };

        # The always-on box in the house: summer, Forgejo, the Blu-ray drive.
        # Headless, but unlike planb/backup it also brings in home-manager (from
        # its own configuration.nix) for home/core and its podman containers.
        # See hosts/home/MIGRATION.md.
        home = mkServer {
          name = "home";
          system = "x86_64-linux";
        };

        # The house NAS (ReadyNAS 314), booted by kexec from the untouched
        # ReadyNAS OS. See hosts/readynas and
        # ~/Documents/remote-backup-planning/nas-migration.md.
        readynas = mkServer {
          name = "readynas";
          system = "x86_64-linux";
        };
      };

      # The Mac mini (nix-darwin). See hosts/mini.
      darwinConfigurations.mini = nix-darwin.lib.darwinSystem {
        system = "aarch64-darwin";
        specialArgs = { inherit inputs; };
        modules = [
          ./hosts/mini/configuration.nix
          home-manager.darwinModules.home-manager
        ];
      };

      # Standalone home-manager, for machines that are not NixOS. `vx` is the
      # Debian 12 VM vxsuite is built in -- Debian on purpose, since that is
      # what VotingWorks ships on and parts of the repo assume it. It gets
      # home/core (the portable half) and none of home/desktop.
      #
      #   nix run home-manager/master -- switch --flake ~/nixos#vx@vxdev
      homeConfigurations."vx@vxdev" = home-manager.lib.homeManagerConfiguration {
        pkgs = pkgsFor "x86_64-linux";
        extraSpecialArgs = {
          inherit inputs;
          vmguardProxy = "http://192.168.124.1:8080";
        };
        modules = [ ./hosts/vxdev/home.nix ];
      };
      # The vxbuild guest: the same home as vxdev, behind its own proxy
      # (modules/vmguard-vxbuild.nix).
      homeConfigurations."vx@vxbuild" = home-manager.lib.homeManagerConfiguration {
        pkgs = pkgsFor "x86_64-linux";
        extraSpecialArgs = {
          inherit inputs;
          vmguardProxy = "http://192.168.125.1:8080";
        };
        modules = [ ./hosts/vxdev/home.nix ];
      };
    };
}
