{
  config,
  lib,
  pkgs,
  ...
}:

let
  home = config.home.homeDirectory;
in
{
  imports = [
    ../../home/core
    ./steward.nix
  ];

  home = {
    username = "donovan";
    homeDirectory = "/Users/donovan";
    stateVersion = "25.05";

    # For TERM=xterm-ghostty over ssh; every ncurses, Apple's included, reads ~/.terminfo.
    file.".terminfo".source = "${pkgs.ghostty-bin.terminfo}/share/terminfo";

    # The App Store Tailscale keeps its CLI inside the app bundle.
    file.".local/bin/tailscale" = {
      executable = true;
      text = ''
        #!/bin/sh
        exec /Applications/Tailscale.app/Contents/MacOS/Tailscale "$@"
      '';
    };

    # The newest server the T3 Code app has installed; same as hosts/vxdev.
    file.".local/bin/t3" = {
      executable = true;
      text = ''
        #!/bin/sh
        dir="$HOME/.t3/runtime/versions"
        latest=$(ls -1 "$dir" 2>/dev/null | sort -V | tail -n 1)
        if [ -z "$latest" ] || [ ! -x "$dir/$latest/t3" ]; then
          echo "t3: no T3 server in $dir; connect from the T3 Code app once to install it." >&2
          exit 127
        fi
        exec "$dir/$latest/t3" "$@"
      '';
    };
  };

  # T3's device hub needs node on the service's PATH. Not home/toolchains.nix:
  # its gcc would shadow Xcode's clang.
  home.packages = [ pkgs.nodejs_26 ];

  programs.home-manager.enable = true;

  programs.starship.settings = fromTOML (
    builtins.readFile ../../home/core/starship-pastel-powerline.toml
  );

  programs.git = {
    # Plain on-disk key (no YubiKey here); the `mini` entry in home/core/signing-keys.nix.
    signing.key = "${home}/.ssh/id_ed25519_sign.pub";
    lfs.enable = true;

    settings = {
      alias = {
        reauthor = "commit --amend --no-edit --no-verify";
        wip = "commit --no-verify -m WIP";
      };
      rebase.autosquash = true;
      merge.conflictstyle = "diff3";
      receive.denyCurrentBranch = "ignore";
      init.defaultBranch = "main";
      diff.external = "difft";
    };
  };

  # Same policy as hosts/common.nix: one plain key per machine, nothing else offered.
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    settings = {
      "opencloud.vm" = {
        HostName = "192.168.64.5";
        User = "opencloud";
      };
      readynas = {
        HostName = "192.168.86.35";
        User = "root";
      };
      # Last: ssh_config is first-value-wins.
      "*" = lib.hm.dag.entryAfter [ "opencloud.vm" "readynas" ] {
        IdentityFile = "~/.ssh/id_ed25519";
        IdentitiesOnly = "yes";
      };
    };
  };
}
