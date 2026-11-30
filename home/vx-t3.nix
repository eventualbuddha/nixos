# The vxsuite guest's T3 Code server, reachable from the T3 iOS app.
#
# Wanted on work only (the host the guest runs on), so it is imported from
# hosts/work/configuration.nix, like ./moshi.nix. judy's `vx` alias is a relay
# hop through work and its own guest is `vx.judy`; neither fits this file.
#
# The iOS app adds an environment only by address + pairing code (`t3 pair`);
# it does no SSH. The constraint is the one ./desktop/vx-files.nix states: the
# guest is assumed compromised, so nothing may give it a channel it can drive
# itself. Two ways to give the app an address were rejected:
#
#   - Signing the guest in (`t3 up --connect` there). The T3 account credential
#     would live in the guest, and that account also reaches *this* machine's
#     T3 server through the relay. It would also need a cloudflared tunnel out
#     through vmguard: a persistent bidirectional socket, which by NOTES 42's
#     rule is an OPEN_HOSTS entry, carrying terminal/filesystem/agent control.
#   - Making the guest a tailnet node. Tailnet grants can stop it initiating
#     to other nodes (receivers enforce them), but it would need vmguard to
#     pass Tailscale's control and DERP hosts, and the proxy cannot tell which
#     tailnet a connection is for: a compromised guest could log tailscaled
#     into someone else's and leave through the same allowed hosts.
#
# So this side initiates everything, the same shape as `vx-ssh-forward` in
# hosts/work/configuration.nix. The guest already runs `t3 serve` on its own
# loopback (127.0.0.1:3773; t3code.service there, see hosts/vxdev/home.nix).
#
#   vx-t3-forward  holds an SSH local forward from 127.0.0.1:${toString localPort}
#                  here to it.
#   vx-t3-serve    publishes that forward tailnet-only over HTTPS with
#                  Tailscale Serve, at https://work.<tailnet>.ts.net:${toString localPort}.
#
# Phone -> tailnet -> Serve (TLS ends here) -> forward -> guest loopback. The
# guest is not a tailnet node, gains no egress, and holds no credential for
# this machine. What the tailnet can now reach is the guest's T3 server, gated
# by its own pairing/session auth: checked 2026-11-20, unauthenticated API calls
# through the forward get 401, and its auth policy is the same whatever host a
# request names.
#
# Pairing a device: `t3 pair --ttl 15m --label <device>` in the guest (`t3` is
# on PATH there, hosts/vxdev/home.nix), then that address and the code in the
# app. Sessions are listed and revoked with `t3 auth session list|revoke`.
#
# Unlike vx-mount this starts at login and restarts on its own. That is only
# reasonable because this machine's key to the guest is a plain id_ed25519,
# not touch-only (judy's to work is), so a reconnect costs no YubiKey tap and
# nobody has to be at the desk for it to come back after a reboot or a guest
# restart.
{ ... }:

let
  # 3773 is T3's own default and work's server already has it.
  localPort = 3774;
  # The system's CLI, so it always matches the running tailscaled. Running it
  # as this user works because brian is tailscaled's operator, which
  # hosts/work/configuration.nix declares (services.tailscale.extraSetFlags).
  # Without it this unit fails with an access-denied error, and the forward is
  # still up but loopback-only.
  tailscale = "/run/current-system/sw/bin/tailscale";
in
{
  systemd.user.services.vx-t3-forward = {
    Unit = {
      Description = "Forward the vxsuite guest's T3 server to 127.0.0.1:${toString localPort}";
      # Restart=always below, but don't let a guest that is off for the day
      # trip the default start limit and leave the unit failed for good.
      StartLimitIntervalSec = 0;
    };
    Service = {
      # BatchMode:            never prompt; a failure is a restart, not a hang.
      # ExitOnForwardFailure: a port already taken is a failed unit, not an
      #                       ssh session that looks up but forwards nothing.
      # ServerAlive*:         a vanished guest is noticed in ~90s.
      # ControlMaster/Path:   its own connection, so it neither depends on nor
      #                       holds open someone's interactive multiplexed one.
      # ForwardAgent=no:      the `Host vx` block forwards the agent; a
      #                       standing background connection should not.
      #
      # /run/current-system's ssh rather than pkgs.openssh, for the same reason
      # as tailscale above: it reads /etc/ssh/ssh_config, which is where the
      # `Host vx` alias lives.
      ExecStart = toString [
        "/run/current-system/sw/bin/ssh -N"
        "-o BatchMode=yes"
        "-o ExitOnForwardFailure=yes"
        "-o ServerAliveInterval=30 -o ServerAliveCountMax=3"
        "-o ControlMaster=no -o ControlPath=none"
        "-o ForwardAgent=no"
        "-L 127.0.0.1:${toString localPort}:127.0.0.1:3773"
        "vx"
      ];
      Restart = "always";
      RestartSec = 15;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # Serve's config lives in tailscaled's state and survives reboots on its own;
  # declaring it here is so it is recorded, re-asserted on login, and removed
  # by stopping the unit. `--bg` makes it a one-shot. `tailscale serve
  # --https=${toString localPort} off` is the manual undo.
  systemd.user.services.vx-t3-serve = {
    Unit = {
      Description = "Publish the vxsuite guest's T3 server on the tailnet (Tailscale Serve, :${toString localPort})";
      Wants = [ "vx-t3-forward.service" ];
      After = [ "vx-t3-forward.service" ];
    };
    Service = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${tailscale} serve --bg --https=${toString localPort} http://127.0.0.1:${toString localPort}";
      ExecStop = "${tailscale} serve --https=${toString localPort} off";
    };
    Install.WantedBy = [ "default.target" ];
  };
}
