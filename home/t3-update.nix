# Nightly `t3 update` for T3's background service (t3code.service).
#
# `t3 up` installed that service into ~/.t3 by hand; it is what the T3 iOS app
# reaches this machine through, and it never updates itself. The desktop app
# does update itself, but it runs on a home of its own
# (hosts/work/configuration.nix sets t3code.home), so its updates never reach
# ~/.t3 either. This timer runs `t3 update --yes`, which downloads the newest
# release, points the service at it and restarts it.
#
# A restart kills whatever agents the service is running, so the update is
# skipped while any are. T3 runs each agent in a transient scope under
# app-t3code-agents.slice, and when it cannot (systemd-run fails) as a
# plain child of t3code.service. Both are checked: any task in the slice, or
# any process in the service's cgroup that is not one of T3's own (its runtime
# and the tools it downloads, such as cloudflared). The second check also
# catches the short-lived git commands the server runs, so a run can be skipped
# for nothing; the cost is one night's delay, the right side to err on.
#
# Imported by hosts that run that service: work (hosts/work/configuration.nix,
# which also enables lingering so the user manager is up at 3am) and the vxdev
# guest (hosts/vxdev/home.nix, which adds the proxy env it needs).
{ pkgs, config, ... }:

let
  t3Home = "${config.home.homeDirectory}/.t3";

  update = pkgs.writeShellApplication {
    name = "t3-service-update";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.systemd
    ];
    text = ''
      home=${t3Home}

      # The newest runtime rather than ~/.t3/bin/t3: that one was written by the
      # desktop app, which now runs on another home and may rewrite it to point
      # there. Same approach as the guest's `t3` (hosts/vxdev/home.nix).
      versions="$home/runtime/versions"
      latest=$(find "$versions" -mindepth 1 -maxdepth 1 -type d -printf "%f\n" 2>/dev/null | sort -V | tail -n 1)
      t3="$versions/$latest/t3"
      if [ -z "$latest" ] || [ ! -x "$t3" ]; then
        echo "no T3 runtime in $versions; nothing to update" >&2
        exit 0
      fi

      if ! systemctl --user is-active --quiet t3code.service; then
        echo "t3code.service is not running; leaving it alone"
        exit 0
      fi

      agentTasks=$(systemctl --user show -P TasksCurrent app-t3code-agents.slice 2>/dev/null || true)
      if [ -n "$agentTasks" ] && [ "$agentTasks" != "[not set]" ] && [ "$agentTasks" -gt 0 ]; then
        echo "skipping: $agentTasks task(s) in app-t3code-agents.slice (agents running)"
        exit 0
      fi

      cgroup=$(systemctl --user show -P ControlGroup t3code.service)
      while read -r pid; do
        exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || continue
        case "$exe" in
          "$home"/runtime/* | "$home"/tools/*) ;;
          *)
            echo "skipping: pid $pid ($exe) running under t3code.service (agent?)"
            exit 0
            ;;
        esac
      done < "/sys/fs/cgroup$cgroup/cgroup.procs"

      exec "$t3" update --yes --base-dir "$home"
    '';
  };
in
{
  systemd.user.services.t3-update = {
    Unit = {
      Description = "Update T3 Code's background service unless agents are running";
      # A missed run is caught up at boot (Persistent below), possibly before
      # the network is up. User units cannot wait on network-online.target, so
      # a failed download is retried a few times instead.
      StartLimitIntervalSec = "2h";
      StartLimitBurst = 4;
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${update}/bin/t3-service-update";
      Restart = "on-failure";
      RestartSec = "15min";
    };
  };

  systemd.user.timers.t3-update = {
    Unit.Description = "Nightly update of T3 Code's background service";
    Timer = {
      OnCalendar = "*-*-* 03:00:00";
      RandomizedDelaySec = "20min";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
