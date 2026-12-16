# `t3` on PATH, running the newest runtime of T3's background service in ~/.t3
# (same wrapper as hosts/vxdev and hosts/mini). It replaces the desktop app's
# link to its own shim (~/.t3-desktop/bin/t3), which cannot mount the AppImage
# under appimage-run. The app links ~/.local/bin/t3 only on first launch or from
# Settings, and leaves a file it did not write alone.
{ ... }:

{
  home.file.".local/bin/t3" = {
    force = true;
    executable = true;
    text = ''
      #!/bin/sh
      # Managed by the nixos repo (home/t3-cli.nix): runs the newest T3 runtime in ~/.t3.
      dir="$HOME/.t3/runtime/versions"
      latest=$(ls -1 "$dir" 2>/dev/null | sort -V | tail -n 1)
      if [ -z "$latest" ] || [ ! -x "$dir/$latest/t3" ]; then
        echo "t3: no T3 runtime in $dir; run \`t3 up\` from a T3 install to set it up." >&2
        exit 127
      fi
      exec "$dir/$latest/t3" "$@"
    '';
  };
}
