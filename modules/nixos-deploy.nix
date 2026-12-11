# nixos-deploy / nixos-approve: deploy only what a human approved on a host.
#
# `main` of eventualbuddha/nixos moves only by `nixos-approve`, which makes a
# merge commit signed with this host's touch-only sk- key. `nixos-deploy` runs
# as root, fetches `main` into a root-owned repo, and switches only if the tip
# carries such a signature and descends from the last deployed commit. Its
# trusted keys and its own code come from the running generation, so a commit
# that changes either takes effect only after the old verifier accepted it.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.nixos-approve-web;
  repoUrl = "https://github.com/eventualbuddha/nixos.git";
  signing = import ../home/core/signing-keys.nix;
  # Only the YubiKey-backed keys: a plain on-disk key (vxdev, mini) proves no touch.
  trusted = lib.filterAttrs (_: k: lib.hasPrefix "sk-" k.key) signing.keys;
  allowedSigners = pkgs.writeText "nixos-deploy-allowed-signers" (signing.render lib trusted);
  host = config.networking.hostName;

  # Isolates git from the invoking user's config (gpg.ssh.program, hooks, ...).
  gitEnv = ''
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    verify_tip() {
      git -C "$1" -c gpg.format=ssh -c gpg.ssh.allowedSignersFile=${allowedSigners} \
        -c gpg.ssh.program=${pkgs.openssh}/bin/ssh-keygen verify-commit "$2" 2>&1
    }
  '';

  nixos-deploy = pkgs.writeShellApplication {
    name = "nixos-deploy";
    runtimeInputs = with pkgs; [ git openssh coreutils util-linux ];
    text = ''
      usage() {
        cat <<EOF
      Usage: nixos-deploy [switch|boot|test|build] [--yes]
             nixos-deploy --trust <commit>

      Fetches main of ${repoUrl}, checks that its tip is signed by a trusted
      YubiKey key and descends from the last deployed commit, then runs
      nixos-rebuild on exactly that commit for ${host}.

      --trust records <commit> as deployed without building. Only for first
      enrolment on a host; check the commit by hand first.
      EOF
      }

      if [[ $EUID -ne 0 ]]; then
        exec /run/wrappers/bin/sudo "$(readlink -f "$0")" "$@"
      fi
      ${gitEnv}
      export HOME=/root

      action=switch yes=0 trust=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          switch|boot|test|build) action=$1 ;;
          --yes|-y) yes=1 ;;
          --trust) trust=''${2:?--trust needs a commit}; shift ;;
          -h|--help) usage; exit 0 ;;
          *) usage >&2; exit 2 ;;
        esac
        shift
      done

      state=/var/lib/nixos-deploy
      repo=$state/repo.git
      install -d -m 700 "$state"
      exec 9>"$state/lock"
      flock -n 9 || { echo "Another nixos-deploy is running." >&2; exit 1; }
      [[ -d $repo ]] || git init -q --bare "$repo"

      echo "Fetching main from ${repoUrl}..."
      git -C "$repo" fetch -q --no-tags "${repoUrl}" "+refs/heads/main:refs/remotes/origin/main"
      tip=$(git -C "$repo" rev-parse refs/remotes/origin/main)

      if [[ -n $trust ]]; then
        sha=$(git -C "$repo" rev-parse --verify "$trust^{commit}")
        git -C "$repo" merge-base --is-ancestor "$sha" "$tip" \
          || { echo "$sha is not on main." >&2; exit 1; }
        echo "$sha" >"$state/deployed"
        echo "$(date -Is) trust $sha" >>"$state/log"
        echo "Recorded $sha as the last deployed commit on ${host}."
        exit 0
      fi

      if [[ ! -s $state/deployed ]]; then
        echo "No deployed commit recorded on ${host}. Enrol once with: nixos-deploy --trust <commit>" >&2
        exit 1
      fi
      last=$(<"$state/deployed")

      if ! out=$(verify_tip "$repo" "$tip"); then
        echo "REFUSING: main ($tip) is not signed by a trusted key." >&2
        echo "$out" >&2
        echo "Approve it from a host with: nixos-approve" >&2
        exit 1
      fi
      if ! git -C "$repo" merge-base --is-ancestor "$last" "$tip"; then
        echo "REFUSING: main ($tip) does not descend from the last deployed commit ($last)." >&2
        exit 1
      fi

      echo "$out"
      if [[ $tip == "$last" ]]; then
        echo "main is the deployed commit ($tip); rebuilding it."
      else
        echo
        git -C "$repo" --no-pager log --oneline --graph "$last..$tip" | head -n 60
        echo
        git -C "$repo" --no-pager diff --stat "$last" "$tip" | tail -n 40
      fi
      echo
      if [[ $yes -ne 1 ]]; then
        read -r -p "nixos-rebuild $action ${host} at $tip? [y/N] " ok </dev/tty
        [[ $ok == [yY]* ]] || { echo "Aborted."; exit 1; }
      fi

      /run/current-system/sw/bin/nixos-rebuild "$action" \
        --flake "git+file://$repo?ref=refs/remotes/origin/main&rev=$tip#${host}"

      if [[ $action == switch || $action == boot ]]; then
        echo "$tip" >"$state/deployed.tmp"
        mv "$state/deployed.tmp" "$state/deployed"
        echo "$(date -Is) $action $tip" >>"$state/log"
        echo "Deployed $tip."
      fi
    '';
  };

  nixos-approve = pkgs.writeShellApplication {
    name = "nixos-approve";
    runtimeInputs = with pkgs; [ git openssh coreutils ];
    text = ''
      if [[ ''${1:-} == -h || ''${1:-} == --help ]]; then
        cat <<EOF
      Usage: nixos-approve [<rev>]

      Shows what <rev> (default HEAD) adds on top of origin/main, then makes a
      merge commit signed with this host's YubiKey key and pushes it to main.
      With <rev> already at origin/main, signs an empty approval commit instead.
      EOF
        exit 0
      fi

      case "$(git remote get-url origin 2>/dev/null)" in
        https://github.com/eventualbuddha/nixos|https://github.com/eventualbuddha/nixos.git) ;;
        *)
          # Not in a checkout: work from a cached clone, so <rev> must be a branch on origin.
          cache=''${XDG_CACHE_HOME:-$HOME/.cache}/nixos-approve/repo.git
          if [[ ! -d $cache ]]; then
            git init -q --bare "$cache"
            git -C "$cache" remote add origin "${repoUrl}"
          fi
          cd "$cache"
          ;;
      esac

      git fetch -q --prune origin
      base=$(git rev-parse origin/main)
      rev=$(git rev-parse --verify "''${1:-HEAD}^{commit}")
      name=$(git describe --all --exact-match "''${1:-HEAD}" 2>/dev/null | sed 's|^heads/||' || echo "$rev")

      if [[ $rev == "$base" ]]; then
        echo "$rev is already origin/main; this signs an empty approval commit on top."
        git --no-pager show --stat --format='%h %s (%an)' "$rev"
      else
        git merge-base --is-ancestor "$base" "$rev" \
          || echo "Note: $name does not contain origin/main; the merge may conflict."
        echo "Commits in $name not on main:"
        git --no-pager log --oneline --graph "$base..$rev"
        echo
        git --no-pager diff --stat "$base...$rev"
        echo
        read -r -p "Show the full diff? [y/N] " show
        if [[ $show == [yY]* ]]; then git diff "$base...$rev"; fi
      fi
      read -r -p "Approve and push to main? This asks for a YubiKey touch. [y/N] " ok
      [[ $ok == [yY]* ]] || { echo "Aborted."; exit 1; }

      tmp=$(mktemp -d)
      trap 'git worktree remove --force "$tmp" >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT
      git worktree add -q --detach "$tmp" "$base"
      if [[ $rev == "$base" ]]; then
        git -C "$tmp" commit -q --allow-empty -S -m "Approve $(git rev-parse --short "$rev")"
      else
        git -C "$tmp" merge -q --no-ff -S -m "Merge $name" "$rev" \
          || { git -C "$tmp" merge --abort || true; echo "Merge failed; rebase $name onto origin/main." >&2; exit 1; }
      fi

      ${gitEnv}
      verify_tip "$tmp" HEAD || { echo "The approval commit is not signed by a trusted key; not pushing." >&2; exit 1; }
      unset GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM
      git -C "$tmp" push -q origin HEAD:refs/heads/main
      echo "main is now $(git -C "$tmp" rev-parse HEAD). Deploy with: nixos-deploy"
    '';
  };

  # Pushes what the web approver signed. Runs as brian, whose GitHub credentials
  # it uses; it can only push commits that already carry a trusted signature.
  nixos-approve-push = pkgs.writeShellApplication {
    name = "nixos-approve-push";
    runtimeInputs = with pkgs; [ git openssh coreutils ];
    text = ''
      src=/var/lib/nixos-approve/repo.git
      sha=$(</var/lib/nixos-approve/approved)
      cache=''${XDG_CACHE_HOME:-$HOME/.cache}/nixos-approve/push.git
      [[ -d $cache ]] || git init -q --bare "$cache"
      git -C "$cache" -c safe.directory="$src" fetch -q --no-tags "$src" "+refs/approved/main:refs/approved/main"
      [[ $(git -C "$cache" rev-parse refs/approved/main) == "$sha" ]] || { echo "approved ref is not $sha" >&2; exit 1; }
      (${gitEnv}
        verify_tip "$cache" "$sha") || { echo "$sha is not signed by a trusted key; not pushing." >&2; exit 1; }
      git -C "$cache" push -q "${repoUrl}" "$sha:refs/heads/main"
      echo "Pushed $sha to main."
    '';
  };

  # Pushes a guest's standalone home-manager config, built from the signed tip of
  # main, so the guest needs neither this repo nor egress to fetch it.
  vm-deploy = pkgs.writeShellApplication {
    name = "vm-deploy";
    runtimeInputs = with pkgs; [ git openssh coreutils nix ];
    text = ''
      usage() {
        cat <<EOF
      Usage: vm-deploy <guest> [--rev <commit>] [--unverified <flake>]

      Builds homeConfigurations."vx@<guest>" from main of ${repoUrl}, after
      checking its tip is signed by a trusted key, copies it to the ssh host
      <guest>, and activates it there. --rev deploys an older signed main
      commit. --unverified <flake> deploys any local flake instead, unchecked.
      Guests: vxdev, vxbuild (ssh hosts of the same name).
      EOF
      }
      guest=''${1:-}; shift || true
      case "$guest" in
        vxdev) target=vxdev ;;
        vxbuild) target=vxbuild ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
      esac
      rev="" flake=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --rev) rev=''${2:?}; shift ;;
          --unverified) flake=''${2:?}; shift ;;
          *) usage >&2; exit 2 ;;
        esac
        shift
      done

      if [[ -z $flake ]]; then
        cache=''${XDG_CACHE_HOME:-$HOME/.cache}/nixos-approve/deploy.git
        [[ -d $cache ]] || git init -q --bare "$cache"
        git -C "$cache" fetch -q --no-tags "${repoUrl}" "+refs/heads/main:refs/remotes/origin/main"
        tip=$(git -C "$cache" rev-parse refs/remotes/origin/main)
        rev=$(git -C "$cache" rev-parse --verify "''${rev:-$tip}^{commit}")
        git -C "$cache" merge-base --is-ancestor "$rev" "$tip" || { echo "$rev is not on main." >&2; exit 1; }
        (${gitEnv}
          verify_tip "$cache" "$rev") || { echo "REFUSING: $rev is not signed by a trusted key." >&2; exit 1; }
        flake="git+file://$cache?ref=refs/remotes/origin/main&rev=$rev"
      fi

      out=$(nix build --no-link --print-out-paths "$flake#homeConfigurations.\"vx@$guest\".activationPackage")
      echo "Copying $out to $target..."
      nix copy --no-check-sigs --to "ssh-ng://$target?remote-program=/nix/var/nix/profiles/default/bin/nix-daemon" "$out"
      # shellcheck disable=SC2029 # $out is meant to expand here
      ssh "$target" ". /etc/profile.d/vmguard.sh; HOME_MANAGER_BACKUP_EXT=pre-hm $out/activate"
      echo "$(date -Is) $guest ''${rev:-unverified} $out" >>"''${XDG_STATE_HOME:-$HOME/.local/state}/vm-deploy.log"
    '';
  };
in
{
  options.services.nixos-approve-web = {
    enable = lib.mkEnableOption "the tailnet page for approving nixos branches with a passkey";
    rpId = lib.mkOption {
      type = lib.types.str;
      example = "work.tail1234.ts.net";
      description = "This host's tailnet name; passkeys are bound to it.";
    };
    httpsPort = lib.mkOption { type = lib.types.port; default = 8443; };
    port = lib.mkOption { type = lib.types.port; default = 8781; };
    author = lib.mkOption { type = lib.types.str; default = "Brian Donovan <brian@donovans.cc>"; };
    registration = lib.mkEnableOption "/register, to add a passkey; off once yours is registered";
  };

  config = lib.mkMerge [
    {
      environment.systemPackages = [ nixos-deploy nixos-approve vm-deploy ];

      # The signature on main is the gate, so the routine deploy needs no password.
      # `--trust` and the other actions still do.
      security.sudo.extraRules = [{
        users = [ "brian" ];
        commands = [{ command = "${nixos-deploy}/bin/nixos-deploy switch --yes"; options = [ "NOPASSWD" ]; }];
      }];
    }

    (lib.mkIf cfg.enable {
      users.users.nixos-approve = { isSystemUser = true; group = "nixos-approve"; };
      users.groups.nixos-approve = { };

      systemd.services.nixos-approve-web = {
        description = "Passkey approvals for nixos branches";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        path = [ pkgs.git pkgs.openssh ];
        environment = {
          REPO_URL = repoUrl;
          RP_ID = cfg.rpId;
          ORIGIN = "https://${cfg.rpId}:${toString cfg.httpsPort}";
          ALLOWED_SIGNERS = "${allowedSigners}";
          SSH_KEYGEN = "${pkgs.openssh}/bin/ssh-keygen";
          AUTHOR = cfg.author;
          PORT = toString cfg.port;
          REGISTRATION = if cfg.registration then "1" else "0";
        };
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 -I ${./nixos-approve-web.py}";
          User = "nixos-approve";
          Group = "nixos-approve";
          StateDirectory = "nixos-approve";
          StateDirectoryMode = "0755";
          UMask = "0022";
          Restart = "on-failure";
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
        };
      };

      systemd.services.nixos-approve-serve = {
        description = "Expose nixos-approve-web on the tailnet";
        wantedBy = [ "multi-user.target" ];
        after = [ "tailscaled.service" ];
        wants = [ "tailscaled.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.tailscale}/bin/tailscale serve --bg --https=${toString cfg.httpsPort} http://127.0.0.1:${toString cfg.port}";
          ExecStop = "${pkgs.tailscale}/bin/tailscale serve --https=${toString cfg.httpsPort} off";
        };
      };

      systemd.user.paths.nixos-approve-push = {
        wantedBy = [ "default.target" ];
        unitConfig.ConditionUser = "brian";
        pathConfig.PathChanged = "/var/lib/nixos-approve/approved";
      };
      systemd.user.services.nixos-approve-push = {
        unitConfig.ConditionUser = "brian";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${nixos-approve-push}/bin/nixos-approve-push";
        };
      };
    })
  ];
}
