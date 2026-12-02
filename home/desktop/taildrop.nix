{
  lib,
  pkgs,
  osConfig,
  ...
}:

# Taildrop receiver. Files sent to this machine over Tailscale wait in
# tailscaled's inbox until something runs `tailscale file get`, with no sign
# they arrived. This unit waits on the inbox, moves each arrival into
# ~/Downloads (numbering it rather than clobbering a same-named file), and pops
# a desktop notification: clicking it opens the file, "Show in folder" selects
# it in the file manager. It relies on hosts/common.nix making brian
# tailscaled's operator, since `file get` otherwise needs root.
{
  systemd.user.services.taildrop-receive = {
    Unit = {
      Description = "Receive Taildrop files into ~/Downloads";
      PartOf = "graphical-session.target";
      After = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "taildrop-receive";
          runtimeInputs = [
            osConfig.services.tailscale.package
            pkgs.libnotify
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.gnused
            pkgs.xdg-utils
            pkgs.glib # gdbus
          ];
          text = ''
            dir="$HOME/Downloads"
            mkdir -p "$dir"

            # Percent-encodes a path for a file:// URI, so spaces, quotes and
            # commas in names survive both the URI and gdbus's GVariant text.
            uri_encode() {
              local LC_ALL=C s=$1 out="" c i
              for (( i = 0; i < ''${#s}; i++ )); do
                c=''${s:i:1}
                case $c in
                  [A-Za-z0-9/._~-]) out+=$c ;;
                  *) printf -v c '%%%02X' "'$c"; out+=$c ;;
                esac
              done
              printf '%s' "$out"
            }

            # Opens the file manager on the received files with them selected,
            # through the freedesktop FileManager1 interface (Nautilus serves
            # it); falls back to just opening the folder.
            show_in_folder() {
              local uris=() p
              for p in "$@"; do uris+=("'file://$(uri_encode "$p")'"); done
              if (( ''${#uris[@]} )); then
                local IFS=,
                gdbus call --session --dest org.freedesktop.FileManager1 \
                  --object-path /org/freedesktop/FileManager1 \
                  --method org.freedesktop.FileManager1.ShowItems "[''${uris[*]}]" "" &&
                  return
              fi
              xdg-open "$dir"
            }

            # One notification per batch. Clicking it (or "Open") opens the
            # file, or the folder for a batch; "Show in folder" opens the
            # folder with the received files selected. notify-send --wait
            # blocks until it is dismissed, so it runs in the background to
            # keep the receive loop going. It reads the caller's paths array,
            # captured when the subshell forks.
            notify() {
              local title=$1 body=$2 target=$3 image=$4
              local args=(--app-name=Taildrop --icon=folder-download --wait
                --action=default=Open --action=open=Open --action=folder="Show in folder")
              [[ -n $image ]] && args+=(--hint="string:image-path:file://$image")
              (
                case $(notify-send "''${args[@]}" "$title" "$body") in
                  default | open) xdg-open "$target" ;;
                  folder) show_in_folder "''${paths[@]}" ;;
                esac
              ) >/dev/null 2>&1 &
            }

            while true; do
              # Blocks until at least one file is in the inbox, moves all of
              # them, then returns. --verbose prints, per file,
              #   wrote NAME as PATH (N bytes)
              # PATH carries any number suffix --conflict=rename added.
              out=$(tailscale file get --wait --verbose --conflict=rename "$dir" 2>&1)
              echo "$out"

              paths=() sizes=()
              while IFS=$'\t' read -r path bytes; do
                paths+=("$path")
                sizes+=("$(numfmt --to=iec --suffix=B "$bytes")")
              done < <(grep -oE ' as /.* \([0-9]+ bytes\)' <<<"$out" |
                sed -E 's/^ as (.*) \(([0-9]+) bytes\)$/\1\t\2/')

              case ''${#paths[@]} in
                0)
                  notify "Taildrop" "Received files in ~/Downloads" "$dir" "" ;;
                1)
                  image=""
                  [[ $(xdg-mime query filetype "''${paths[0]}" 2>/dev/null) == image/* ]] &&
                    image=''${paths[0]}
                  notify "Received ''${paths[0]##*/}" \
                    "''${sizes[0]} · saved to ~/Downloads" "''${paths[0]}" "$image" ;;
                *)
                  body=""
                  for i in "''${!paths[@]}"; do
                    body+="''${paths[i]##*/} (''${sizes[i]})"$'\n'
                  done
                  notify "Received ''${#paths[@]} files" "''${body%$'\n'}" "$dir" "" ;;
              esac
            done
          '';
        }
      );
      # tailscaled down or logged out makes `file get` fail; back off and retry.
      Restart = "always";
      RestartSec = 10;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
}
