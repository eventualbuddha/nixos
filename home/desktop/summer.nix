{
  lib,
  pkgs,
  ...
}:

# Keeps summer's desktop app current when it's installed with
# `nix profile add <summer>#desktop`. summer's CI builds every commit on main on
# home, which serves its store as a binary cache (hosts/home); this upgrades the
# profile once home has main's build, so it's downloaded rather than compiled.
# A running app keeps its old build until it's restarted.
let
  cache = "http://home.tail42107.ts.net:5000";
in
{
  systemd.user.services.summer-desktop-upgrade = {
    Unit.Description = "Upgrade summer's desktop app from home's build";
    Service = {
      Type = "oneshot";
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "summer-desktop-upgrade";
          runtimeInputs = [
            pkgs.git
            pkgs.jq
            pkgs.nix
            pkgs.openssh
          ];
          text = ''
            if ! url="$(nix profile list --json | jq -er '.elements.desktop.originalUrl')"; then
              echo "summer's desktop app isn't installed"
              exit 0
            fi
            out="$(nix eval --refresh --raw "$url#desktop.outPath")"
            if ! nix path-info --store "${cache}" "$out" >/dev/null 2>&1; then
              echo "home hasn't built $out yet"
              exit 0
            fi
            nix profile upgrade desktop
          '';
        }
      );
    };
  };

  systemd.user.timers.summer-desktop-upgrade = {
    Unit.Description = "Upgrade summer's desktop app from home's build";
    Timer = {
      OnStartupSec = "5min";
      OnUnitActiveSec = "1h";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
