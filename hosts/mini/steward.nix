# steward: local-first email (Fastmail JMAP) and Reminders assistant on mini.
#
# Runs as user launchd agents for `donovan` so future Apple Reminders access
# (`remctl`) shares the logged-in iCloud session. The binary lives in a Nix
# profile updated by `steward-deploy`, matching summer's pattern on `home` so
# this public flake does not pin a tailnet-only Forgejo input.
#
# Out-of-store config and secrets:
#   ~/.config/steward/config.toml
#   ~/.config/steward/fastmail.token   (chmod 600)
#   ~/.local/state/steward/state.db
{
  config,
  lib,
  pkgs,
  ...
}:

let
  home = config.home.homeDirectory;
  stewardProfile = "${home}/.local/state/nix/profiles/steward";
  configDir = "${home}/.config/steward";
  stateDir = "${home}/.local/state/steward";
  logDir = "${stateDir}/logs";

  stewardRun = pkgs.writeShellApplication {
    name = "steward-run";
    text = ''
      bin="${stewardProfile}/bin/steward"
      if [ ! -x "$bin" ] || [ ! -f "${configDir}/config.toml" ]; then
        exit 0
      fi
      exec "$bin" "$@"
    '';
  };

  stewardDeploy = pkgs.writeShellApplication {
    name = "steward-deploy";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.openssh
    ];
    text = ''
      export PATH="/nix/var/nix/profiles/default/bin:$PATH"

      repo="$HOME/code/steward"
      ref="''${1:-origin/main}"

      if [ ! -d "$repo/.git" ]; then
        mkdir -p "$(dirname "$repo")"
        git clone ssh://git@code.tail42107.ts.net:2222/brian/steward.git "$repo"
      fi

      cd "$repo"
      git fetch -q origin
      sha="$(git rev-parse "$ref^{commit}")"
      if [ "$ref" = "origin/main" ]; then
        git merge -q --ff-only "$sha" || true
      fi

      out="$(nix build --no-link --print-out-paths "git+file://$repo?rev=$sha")"

      mkdir -p "$(dirname "${stewardProfile}")"
      nix-env -p "${stewardProfile}" --set "$out"
      nix-env -p "${stewardProfile}" --delete-generations +10
      echo "deployed steward $(git log -1 --oneline "$sha")"
    '';
  };
in
{
  home.packages = [
    pkgs.ollama
    pkgs.sqlite
    stewardDeploy
  ];

  home.file.".local/bin/steward" = {
    executable = true;
    text = ''
      #!/bin/sh
      bin="${stewardProfile}/bin/steward"
      if [ ! -x "$bin" ]; then
        echo "steward: not deployed yet; run steward-deploy first." >&2
        exit 127
      fi
      exec "$bin" "$@"
    '';
  };

  home.activation.stewardDirs = lib.hm.dag.entryBefore [ "setupLaunchAgents" ] ''
    run mkdir -p ${lib.escapeShellArg logDir}
  '';

  # Loopback-only local LLM server; unloads idle models after 5m to keep RAM free.
  launchd.agents.ollama = {
    enable = true;
    config = {
      ProgramArguments = [
        "${lib.getExe pkgs.ollama}"
        "serve"
      ];
      EnvironmentVariables = {
        OLLAMA_HOST = "127.0.0.1:11434";
        OLLAMA_KEEP_ALIVE = "5m";
      };
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      LowPriorityIO = true;
      StandardOutPath = "${logDir}/ollama.log";
      StandardErrorPath = "${logDir}/ollama.log";
    };
  };

  launchd.agents.steward-sync = {
    enable = true;
    config = {
      ProgramArguments = [
        "${lib.getExe stewardRun}"
        "sync"
      ];
      EnvironmentVariables = {
        HOME = home;
      };
      StartInterval = 900;
      ProcessType = "Background";
      LowPriorityIO = true;
      StandardOutPath = "${logDir}/sync.log";
      StandardErrorPath = "${logDir}/sync.log";
    };
  };

  launchd.agents.steward-digest = {
    enable = true;
    config = {
      ProgramArguments = [
        "${lib.getExe stewardRun}"
        "digest"
      ];
      EnvironmentVariables = {
        HOME = home;
      };
      StartCalendarInterval = [
        {
          Hour = 7;
          Minute = 0;
        }
      ];
      ProcessType = "Background";
      LowPriorityIO = true;
      StandardOutPath = "${logDir}/digest.log";
      StandardErrorPath = "${logDir}/digest.log";
    };
  };
}
