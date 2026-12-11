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

      git rev-parse --show-toplevel >/dev/null
      case "$(git remote get-url origin)" in
        https://github.com/eventualbuddha/nixos|https://github.com/eventualbuddha/nixos.git) ;;
        *) echo "origin is not ${repoUrl}." >&2; exit 1 ;;
      esac

      git fetch -q origin main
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
in
{
  environment.systemPackages = [ nixos-deploy nixos-approve ];
}
