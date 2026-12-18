# Publishes T3's background service (t3code.service, 127.0.0.1:3773) on the
# tailnet with Tailscale Serve, at https://work.<tailnet>.ts.net:3773, so the
# iOS app can pair over Tailscale instead of the T3 Connect relay. Access is
# still gated by T3's pairing/session auth: `t3 pair` (`t3` from ./desktop/t3code.nix).
# Same shape as vx-t3-serve in ./vx-t3.nix.
{ ... }:

let
  port = 3773;
  tailscale = "/run/current-system/sw/bin/tailscale";
in
{
  systemd.user.services.t3-serve = {
    Unit = {
      Description = "Publish T3's background service on the tailnet (Tailscale Serve, :${toString port})";
      After = [ "t3code.service" ];
    };
    Service = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${tailscale} serve --bg --https=${toString port} http://127.0.0.1:${toString port}";
      ExecStop = "${tailscale} serve --https=${toString port} off";
    };
    Install.WantedBy = [ "default.target" ];
  };
}
