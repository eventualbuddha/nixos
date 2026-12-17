# The receiving end of `vx-bundle` (./vx-bundle.nix): reads a bundle on stdin
# into `<remote>/*` in the clone at `<parent>/REPO`. Used on vxdev for vxbuild's
# branches and on work for vxdev's.
{
  pkgs,
  name,
  remote,
  # A shell word, expanded at run time (e.g. "$HOME/code").
  parent,
}:

pkgs.writeShellApplication {
  inherit name;
  runtimeInputs = [
    pkgs.git
    pkgs.coreutils
    pkgs.gawk
  ];
  text = ''
    repo=''${1:?usage: $0 REPO}
    if ! [[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      echo "bad repo name: $repo" >&2
      exit 2
    fi
    # --check: exit 3 when there is no clone of REPO here.
    if [ "''${2:-}" = --check ]; then
      [ -e "${parent}/$repo/.git" ] || exit 3
      exit 0
    fi
    cd "${parent}/$repo"
    max=$((2 * 1024 * 1024 * 1024))
    f=$(mktemp --tmpdir vx-bundle.XXXXXX)
    trap 'rm -f "$f"' EXIT
    head -c $((max + 1)) >"$f"
    size=$(stat -c %s "$f")
    if [ "$size" -gt "$max" ]; then
      echo "$repo: bundle is over $max bytes; not imported" >&2
      exit 1
    fi

    # A named remote so tools list ${remote}/*, with a URL that can never resolve: there is
    # no path to ${remote}. Pushes default to origin, since a branch made from ${remote}/X
    # tracks ${remote}.
    git config remote.${remote}.url /dev/null/${remote}-arrives-by-vx-bundle
    git config remote.${remote}.fetch '+refs/heads/*:refs/remotes/${remote}/*'
    git config remote.${remote}.skipFetchAll true
    if ! git config remote.pushDefault >/dev/null; then
      git config remote.pushDefault origin
    fi

    before=$(git for-each-ref --format='%(objectname) %(refname)' refs/remotes/${remote}/)
    if [ "$size" -eq 0 ]; then
      git for-each-ref --format='delete %(refname)' refs/remotes/${remote}/ | git update-ref --stdin
    else
      # The bundle needs the sender's origin/* commits, which may not be fetched here yet.
      if ! git bundle verify -q "$f" >/dev/null 2>&1; then
        git fetch -q origin
        if ! out=$(git bundle verify -q "$f" 2>&1); then
          printf '%s\n' "$out" >&2
          exit 1
        fi
      fi
      git -c transfer.fsckObjects=true fetch -q --prune --no-tags --no-write-fetch-head \
        --no-recurse-submodules "$f" '+refs/heads/*:refs/remotes/${remote}/*'
    fi
    after=$(git for-each-ref --format='%(objectname) %(refname)' refs/remotes/${remote}/)

    # One line per ref that appeared, moved or went away.
    awk -v repo="$repo" '
      NR == FNR { if ($2 != "") old[$2] = $1; next }
      $2 != "" { new[$2] = $1 }
      END {
        for (r in new) if (old[r] != new[r]) printf "%s: %s %s\n", repo, substr(r, 14), substr(new[r], 1, 12)
        for (r in old) if (!(r in new)) printf "%s: %s removed\n", repo, substr(r, 14)
      }' <(printf '%s\n' "$before") <(printf '%s\n' "$after")
  '';
}
