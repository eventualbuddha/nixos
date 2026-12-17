# `vx-bundle`: brings vxbuild's commits to vxdev, as remote-tracking refs
# `vxbuild/<branch>` in the same repo there. vxbuild holds no GitHub write
# access, so work done there is reviewed and pushed from vxdev (vmguard NOTES 79).
# It also brings vxdev's `nixos` branches to ~/nixos here as `vxdev/<branch>`,
# since this repo is approved and deployed from this host.
#
# Both guests are assumed compromised, and neither may reach the other: vxdev
# can read private repos and vxbuild's egress is checked by host name only, so
# any path from vxdev into vxbuild would be an unlogged way out. So this side
# opens both connections, and bytes only ever flow vxbuild -> work -> vxdev:
# nothing vxdev prints is sent to vxbuild. Branch names never reach a command
# line; the import takes every branch in the bundle by refspec.
#
# It covers every clone under ~/code on vxbuild that vxdev also has a clone of
# by the same name. Whether vxdev has one only decides which repos this side
# asks vxbuild for; vxdev's output still never reaches vxbuild.
#
# A user timer runs it every minute. It sends only when the sender's branches or
# origin/* have moved since the last send, and skips quietly while a guest is
# shut off. `vx-bundle --force [REPO...]` resends regardless; naming repos limits
# the vxbuild -> vxdev leg to them.
{ pkgs, ... }:

let
  # vxdev -> work: vxdev's ~/code/nixos into ~/nixos.
  importFromVxdev = import ./vx-bundle-import.nix {
    inherit pkgs;
    name = "vx-bundle-import-vxdev";
    remote = "vxdev";
    parent = "$HOME";
  };

  vx-bundle = pkgs.writeShellApplication {
    name = "vx-bundle";
    runtimeInputs = [ pkgs.coreutils ];
    # $repo is meant to expand here: it is checked before use and the guests run fixed commands.
    excludeShellChecks = [ "SC2029" ];
    text = ''
      # The system's ssh and virsh: the `Host vxbuild`/`Host vxdev` aliases are
      # in /etc/ssh/ssh_config, and LIBVIRT_DEFAULT_URI may not be set here.
      ssh() {
        /run/current-system/sw/bin/ssh -o BatchMode=yes -o ConnectTimeout=10 \
          -o ControlMaster=no -o ControlPath=none -o ForwardAgent=no \
          -o ClearAllForwardings=yes "$@"
      }
      running() {
        [ "$(/run/current-system/sw/bin/virsh -c qemu:///system domstate "$1" 2>/dev/null)" = running ]
      }

      state=''${XDG_STATE_HOME:-$HOME/.local/state}/vx-bundle
      mkdir -p "$state"

      force=
      if [ "''${1:-}" = --force ]; then
        force=1
        shift
      fi

      if ! running vxdev; then
        echo "vxdev is not running; nothing to do"
        exit 0
      fi

      status=0

      # vxdev -> work, for nixos only.
      vxdev_to_work() {
        local repo=nixos rc refs fingerprint pipe
        "${importFromVxdev}/bin/vx-bundle-import-vxdev" "$repo" --check || return 0
        rc=0
        refs=$(ssh vxdev .nix-profile/bin/vx-bundle-export "$repo" --refs) || rc=$?
        if [ "$rc" -ne 0 ]; then
          echo "$repo: could not list branches on vxdev (exit $rc)" >&2
          return 1
        fi
        fingerprint=$(printf '%s' "$refs" | sha256sum | cut -d' ' -f1)
        if [ -z "$force" ] && [ "$(cat "$state/vxdev-$repo" 2>/dev/null || true)" = "$fingerprint" ]; then
          return 0
        fi
        set +e
        ssh vxdev .nix-profile/bin/vx-bundle-export "$repo" \
          | "${importFromVxdev}/bin/vx-bundle-import-vxdev" "$repo"
        pipe=("''${PIPESTATUS[@]}")
        set -e
        if [ "''${pipe[0]}" -ne 0 ] || [ "''${pipe[1]}" -ne 0 ]; then
          echo "$repo: transfer from vxdev failed (export exit ''${pipe[0]}, import exit ''${pipe[1]})" >&2
          return 1
        fi
        printf '%s\n' "$fingerprint" >"$state/vxdev-$repo"
        echo "$repo: received from vxdev"
      }
      vxdev_to_work || status=1

      if ! running vxbuild; then
        exit "$status"
      fi

      named=$#
      if [ $# -eq 0 ]; then
        list=$(ssh vxbuild .nix-profile/bin/vx-bundle-export --list) || {
          echo "could not list repos on vxbuild" >&2
          exit 1
        }
        mapfile -t found <<<"$list"
        set -- "''${found[@]}"
      fi

      for repo in "$@"; do
        [ -n "$repo" ] || continue
        if ! [[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
          echo "bad repo name: $repo" >&2
          status=1
          continue
        fi

        rc=0
        refs=$(ssh vxbuild .nix-profile/bin/vx-bundle-export "$repo" --refs) || rc=$?
        if [ "$rc" -ne 0 ]; then
          echo "$repo: could not list branches on vxbuild (exit $rc)" >&2
          status=1
          continue
        fi
        fingerprint=$(printf '%s' "$refs" | sha256sum | cut -d' ' -f1)
        if [ -z "$force" ] && [ "$(cat "$state/$repo" 2>/dev/null || true)" = "$fingerprint" ]; then
          continue
        fi

        rc=0
        ssh vxdev .nix-profile/bin/vx-bundle-import "$repo" --check || rc=$?
        if [ "$rc" -eq 3 ]; then
          if [ "$named" -gt 0 ]; then
            echo "$repo: no clone on vxdev; skipped"
          fi
          continue
        elif [ "$rc" -ne 0 ]; then
          echo "$repo: could not check for a clone on vxdev (exit $rc)" >&2
          status=1
          continue
        fi

        set +e
        ssh vxbuild .nix-profile/bin/vx-bundle-export "$repo" \
          | ssh vxdev .nix-profile/bin/vx-bundle-import "$repo"
        pipe=("''${PIPESTATUS[@]}")
        set -e
        if [ "''${pipe[0]}" -ne 0 ] || [ "''${pipe[1]}" -ne 0 ]; then
          echo "$repo: transfer failed (export exit ''${pipe[0]}, import exit ''${pipe[1]})" >&2
          status=1
          continue
        fi
        # The refs listed above, not whatever was bundled: if a branch moved in
        # between, the next run sees a new fingerprint and sends again.
        printf '%s\n' "$fingerprint" >"$state/$repo"
        echo "$repo: sent"
      done
      exit "$status"
    '';
  };
in
{
  home.packages = [ vx-bundle ];

  systemd.user.services.vx-bundle = {
    Unit.Description = "Bring vxbuild's branches to vxdev as vxbuild/*, and vxdev's nixos branches here as vxdev/*";
    Service = {
      Type = "oneshot";
      ExecStart = "${vx-bundle}/bin/vx-bundle";
    };
  };

  systemd.user.timers.vx-bundle = {
    Unit.Description = "Run vx-bundle every minute";
    Timer = {
      OnBootSec = "2min";
      OnUnitInactiveSec = "1min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
