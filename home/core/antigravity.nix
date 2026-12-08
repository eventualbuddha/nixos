{
  pkgs,
  lib,
  config,
  ...
}:

let
  binDir = "${config.home.homeDirectory}/.local/bin";
  manifests = "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests";
  platform =
    {
      x86_64-linux = "linux_amd64";
      aarch64-linux = "linux_arm64";
    }
    .${pkgs.stdenv.hostPlatform.system};
in
{
  # Google's Antigravity CLI (`agy`), which T3 Code's Antigravity provider
  # runs. Bootstrapped into ~/.local/bin like ./codex.nix, where it updates
  # itself and T3 Code can update it too. The binary is static, so it runs on
  # NixOS as is.
  #
  # This does what upstream's install.sh (antigravity.google/cli/install.sh)
  # does, minus its last step: that runs `agy install` with no flags, which
  # appends PATH exports to ~/.bashrc, ~/.profile and config.fish.
  # home.sessionPath (./claude-code.nix) already puts binDir on PATH.
  #
  # Not reachable from inside vmguard, so on the vxsuite VM this is a no-op.
  home.activation.bootstrapAntigravity = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    if [ ! -e "${binDir}/agy" ] && [ ! -v DRY_RUN ]; then
      (
        PATH="${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.curl
            pkgs.gnused
            pkgs.gnutar
            pkgs.gzip
          ]
        }:$PATH"
        staging=$(mktemp -d)
        trap 'rm -rf "$staging"' EXIT
        manifest=$(curl -fsSL "${manifests}/${platform}.json") \
          && url=$(printf '%s' "$manifest" | sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p') \
          && sha512=$(printf '%s' "$manifest" | sed -n 's/.*"sha512"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p') \
          && [ -n "$url" ] && [ -n "$sha512" ] \
          && curl -fsSL -o "$staging/agy.tar.gz" "$url" \
          && echo "$sha512  $staging/agy.tar.gz" | sha512sum -c --quiet \
          && tar -xzf "$staging/agy.tar.gz" -C "$staging" antigravity \
          && mkdir -p "${binDir}" \
          && install -m 755 "$staging/antigravity" "${binDir}/agy"
      ) || echo "bootstrapAntigravity: failed to install agy" >&2
    fi
  '';
}
