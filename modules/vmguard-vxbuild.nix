# VMGuard for the vxbuild guest: the same addon as ./vmguard.nix under its
# `vxbuild` profile (GitHub only, writes only to votingworks; NOTES 73), on its
# own isolated libvirt network `vxbuild` (bridge virbr-build, 192.168.125.0/24)
# with its own MITM CA in /var/lib/vmguard-vxbuild. Shares
# /etc/vmguard/secrets.env with the vxsuite instance.
#
# `observe` lets any other GET/HEAD through and logs it as OBSERVE, to learn
# the read-only list from a real build; turn it off once that list is filled.
{ lib, pkgs, ... }:

let
  listenHost = "192.168.125.1";
  listenPort = 8080;
  # For the VMs its trusted builds nest inside it: TLS tunnelled, never bumped.
  innerPort = 8081;
  observe = false;
  addon = pkgs.writeTextDir "egress_filter.py" (builtins.readFile ./vmguard/egress_filter.py);
in
{
  systemd.services.vmguard-vxbuild = {
    description = "VMGuard egress proxy for the vxbuild guest";
    wantedBy = [ "multi-user.target" ];
    after = [ "libvirtd.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = {
      VMGUARD_PROFILE = "vxbuild";
      VMGUARD_OBSERVE = if observe then "1" else "0";
      VMGUARD_INNER_PORT = toString innerPort;
      VMGUARD_DENYLOG = "/var/lib/vmguard-vxbuild/requests.log";
    };
    preStart = ''
      for _ in $(seq 1 60); do
        if ${pkgs.iproute2}/bin/ip -4 -o addr show | grep -qF " inet ${listenHost}/"; then
          exit 0
        fi
        sleep 1
      done
      echo "vmguard-vxbuild: ${listenHost} never appeared (is the 'vxbuild' libvirt network started?)" >&2
      exit 1
    '';
    serviceConfig = {
      User = "vmguard";
      Group = "vmguard";
      StateDirectory = "vmguard-vxbuild";
      EnvironmentFile = "/etc/vmguard/secrets.env";
      Restart = "on-failure";
      RestartSec = 2;
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.mitmproxy}/bin/mitmdump"
        "--mode regular@${toString listenPort}"
        "--mode regular@${toString innerPort}"
        "--set confdir=/var/lib/vmguard-vxbuild/mitmproxy-conf"
        # ISOs and images: stream rather than hold whole bodies in memory.
        "--set stream_large_bodies=10m"
        # Model backends for the agents, tunnelled unbumped as in ./vmguard.nix.
        "--ignore-hosts '^api\\.anthropic\\.com:443$'"
        "--ignore-hosts '^platform\\.claude\\.com:443$'"
        "--ignore-hosts '^chatgpt\\.com:443$'"
        "--ignore-hosts '^auth\\.openai\\.com:443$'"
        "--ignore-hosts '^api\\.openai\\.com:443$'"
        "--listen-host ${listenHost}"
        "-s ${addon}/egress_filter.py"
      ];
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
    };
  };

  networking.firewall.interfaces."virbr-build".allowedTCPPorts = [ listenPort innerPort ];

  services.logrotate.settings.vmguard-vxbuild = {
    files = "/var/lib/vmguard-vxbuild/requests.log";
    frequency = "daily";
    rotate = 30;
    maxsize = "100M";
    compress = true;
    missingok = true;
    notifempty = true;
    dateext = true;
    create = "0644 vmguard vmguard";
    su = "vmguard vmguard";
  };
}
