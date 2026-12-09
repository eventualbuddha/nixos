# Forgejo Actions runner for macOS/iOS builds (`runs-on: macos-latest`).
#
# A global runner on code.tail42107.ts.net, registered once via the admin API
# (POST /api/v1/admin/actions/runners). Jobs run directly on the host as the
# hidden, non-admin `ci` user. There is no GUI session for `ci`, so xcodebuild
# builds work but Simulator boots may not.
#
# The token lives outside the store, owned by `ci` (jobs can read it too):
#   /Users/ci/runner/token   (chmod 600, the API's "token" field)
# Re-registering means a new UUID/token pair: update both.
{ lib, pkgs, ... }:

let
  user = "ci";
  home = "/Users/${user}";
  stateDir = "${home}/runner";

  config = pkgs.writeText "forgejo-runner.yaml" (
    builtins.toJSON {
      log.level = "info";
      runner = {
        # One Xcode build at a time; they saturate the M1 on their own.
        capacity = 1;
        timeout = "3h";
        labels = [
          "macos-latest:host"
          "macos-arm64:host"
        ];
      };
      host.workdir_parent = "${home}/work";
      cache.dir = "${home}/cache";
      server.connections.default = {
        url = "https://code.tail42107.ts.net/";
        uuid = "552cbdfd-fc76-4440-b81f-07e405fc277d";
        token_url = "file:${stateDir}/token";
      };
    }
  );
in
{
  users.knownUsers = [ user ];
  users.users.${user} = {
    uid = 550;
    description = "Forgejo Actions runner";
    inherit home;
    createHome = true;
    shell = "/bin/bash";
  };

  # For `xcrun simctl`/xctest without an authorization prompt.
  system.activationScripts.postActivation.text = ''
    dseditgroup -o edit -a ${user} -t user _developer
    install -d -o ${user} -g staff -m 700 ${stateDir}
  '';

  launchd.daemons.forgejo-runner.serviceConfig = {
    ProgramArguments = [
      "${lib.getExe pkgs.forgejo-runner}"
      "daemon"
      "--config"
      "${config}"
    ];
    UserName = user;
    GroupName = "staff";
    WorkingDirectory = stateDir;
    RunAtLoad = true;
    KeepAlive = true;
    # Back off while the token is missing instead of spinning.
    ThrottleInterval = 30;
    StandardOutPath = "${stateDir}/runner.log";
    StandardErrorPath = "${stateDir}/runner.log";
    EnvironmentVariables = {
      HOME = home;
      LANG = "en_US.UTF-8";
      # Jobs inherit this. node runs JS actions (actions/checkout etc.).
      PATH = lib.concatStringsSep ":" [
        (lib.makeBinPath [
          pkgs.nodejs
          pkgs.git
          pkgs.git-lfs
        ])
        "/run/current-system/sw/bin"
        "/opt/homebrew/bin"
        "/usr/bin"
        "/bin"
        "/usr/sbin"
        "/sbin"
      ];
    };
  };
}
