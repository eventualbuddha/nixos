# The guest half of `vx-bundle` (./vx-bundle.nix): commits move from vxbuild
# to vxdev as a git bundle that work pipes between two ssh sessions it opens
# itself. Both guests get both commands, since they share hosts/vxdev/home.nix;
# vxbuild only ever runs the export and vxdev only the import.
#
# They live here rather than as inline remote commands because the guests'
# login shell is fish, and these are bash.
{ pkgs, ... }:

let
  checkRepo = ''
    repo=''${1:?usage: $0 REPO}
    if ! [[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      echo "bad repo name: $repo" >&2
      exit 2
    fi
  '';

  exportCmd = pkgs.writeShellApplication {
    name = "vx-bundle-export";
    runtimeInputs = [ pkgs.git ];
    text = ''
      # --list: the clones under ~/code, one per line.
      if [ "''${1:-}" = --list ]; then
        for d in "$HOME"/code/*/; do
          if [ -e "$d.git" ]; then
            basename "$d"
          fi
        done
        exit 0
      fi
      ${checkRepo}
      cd "$HOME/code/$repo"
      # --refs: what the host compares between runs to decide whether to send.
      if [ "''${2:-}" = --refs ]; then
        exec git for-each-ref --format='%(objectname) %(refname)' refs/heads refs/remotes/origin
      fi
      # Every branch, less what GitHub already has. Branches with nothing new
      # are left out of the bundle, so vxdev drops them from vxbuild/*. No
      # output at all means no branch has anything new.
      if [ -n "$(git rev-list -1 --branches --not --remotes=origin)" ]; then
        exec git bundle create -q - --branches --not --remotes=origin
      fi
    '';
  };

  importCmd = import ./vx-bundle-import.nix {
    inherit pkgs;
    name = "vx-bundle-import";
    remote = "vxbuild";
    parent = "$HOME/code";
  };
in
{
  home.packages = [
    exportCmd
    importCmd
  ];
}
