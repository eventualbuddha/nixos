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

  importCmd = pkgs.writeShellApplication {
    name = "vx-bundle-import";
    runtimeInputs = [
      pkgs.git
      pkgs.coreutils
      pkgs.gawk
    ];
    text = ''
      ${checkRepo}
      # --check: exit 3 when there is no clone of REPO here.
      if [ "''${2:-}" = --check ]; then
        [ -e "$HOME/code/$repo/.git" ] || exit 3
        exit 0
      fi
      cd "$HOME/code/$repo"
      max=$((2 * 1024 * 1024 * 1024))
      f=$(mktemp --tmpdir vx-bundle.XXXXXX)
      trap 'rm -f "$f"' EXIT
      head -c $((max + 1)) >"$f"
      size=$(stat -c %s "$f")
      if [ "$size" -gt "$max" ]; then
        echo "$repo: bundle is over $max bytes; not imported" >&2
        exit 1
      fi

      # A named remote so tools list vxbuild/*, with a URL that can never resolve: there is
      # no path to vxbuild. Pushes default to origin, since a branch made from vxbuild/X
      # tracks vxbuild.
      git config remote.vxbuild.url /dev/null/vxbuild-arrives-by-vx-bundle
      git config remote.vxbuild.fetch '+refs/heads/*:refs/remotes/vxbuild/*'
      git config remote.vxbuild.skipFetchAll true
      if ! git config remote.pushDefault >/dev/null; then
        git config remote.pushDefault origin
      fi

      before=$(git for-each-ref --format='%(objectname) %(refname)' refs/remotes/vxbuild/)
      if [ "$size" -eq 0 ]; then
        git for-each-ref --format='delete %(refname)' refs/remotes/vxbuild/ | git update-ref --stdin
      else
        # The bundle needs vxbuild's origin/* commits, which vxdev may not have fetched yet.
        if ! git bundle verify -q "$f" >/dev/null 2>&1; then
          git fetch -q origin
          if ! out=$(git bundle verify -q "$f" 2>&1); then
            printf '%s\n' "$out" >&2
            exit 1
          fi
        fi
        git -c transfer.fsckObjects=true fetch -q --prune --no-tags --no-write-fetch-head \
          --no-recurse-submodules "$f" '+refs/heads/*:refs/remotes/vxbuild/*'
      fi
      after=$(git for-each-ref --format='%(objectname) %(refname)' refs/remotes/vxbuild/)

      # One line per ref that appeared, moved or went away.
      awk -v repo="$repo" '
        NR == FNR { if ($2 != "") old[$2] = $1; next }
        $2 != "" { new[$2] = $1 }
        END {
          for (r in new) if (old[r] != new[r]) printf "%s: %s %s\n", repo, substr(r, 14), substr(new[r], 1, 12)
          for (r in old) if (!(r in new)) printf "%s: %s removed\n", repo, substr(r, 14)
        }' <(printf '%s\n' "$before") <(printf '%s\n' "$after")
    '';
  };
in
{
  home.packages = [
    exportCmd
    importCmd
  ];
}
