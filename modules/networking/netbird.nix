# Shared NetBird client policy. DNS belongs to split-dns/dnsmasq, never to NetBird's
# resolver manager (fleet rule since 2026-11-10). Enrollment and network selections
# persist in /var/lib/netbird; identities/setup keys are never put into the Nix store.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.MODULES.networking.netbird;

  # netbird.service reaching "active" only means the daemon process came up; the management
  # connection and the peer-network list land seconds later (verified 2026-12-18 review: a cold
  # boot ran `networks select` inside that window, it failed, and the oneshot never re-ran until
  # reboot, leaving legion5's airlab-k8s-lb silently unselected). Retry until the daemon answers;
  # 60 attempts at 5 s cover any realistic link-up, and exhaustion exits non-zero so the unit
  # fails visibly in the journal.
  selectNetworks = pkgs.writeShellScript "netbird-select-networks" ''
    export PATH="${lib.makeBinPath [pkgs.netbird pkgs.coreutils]}"
    for _ in $(seq 1 60); do
      if netbird networks select --append ${lib.escapeShellArgs cfg.selectedNetworks}; then
        exit 0
      fi
      sleep 5
    done
    echo "netbird: 'networks select --append' still failing after 60 attempts (5 minutes); networks not selected" >&2
    exit 1
  '';

  deselectNetworks = pkgs.writeShellScript "netbird-deselect-networks" ''
    export PATH="${lib.makeBinPath [pkgs.netbird pkgs.coreutils]}"
    for _ in $(seq 1 60); do
      if netbird networks deselect ${lib.escapeShellArgs cfg.deselectedNetworks}; then
        exit 0
      fi
      sleep 5
    done
    echo "netbird: 'networks deselect' still failing after 60 attempts (5 minutes); networks still selected" >&2
    exit 1
  '';
in {
  options.MODULES.networking.netbird = {
    enable = lib.mkEnableOption "NetBird client with fleet split-DNS ownership and subnet-route support";
    managementUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://netbird.robo4you.at";
      description = "Management endpoint used by the NetBird CLI for interactive enrollment; no credentials included.";
    };
    selectedNetworks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Advertised NetBird network IDs to append to the saved selection after the daemon starts; other selections remain unchanged.";
    };
    # Deselect counterpart of selectedNetworks, 2026-12-21. NetBird persists the network
    # selection in /var/lib/netbird, so a one-off `netbird networks deselect` is not
    # declarative: a fresh enrollment or a re-selection pass lands the unwanted route back.
    # Same retry loop as selection; deselecting an already-deselected ID exits 0, so the
    # unit converges idempotently on every boot.
    deselectedNetworks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Advertised NetBird network IDs to remove from the saved selection after the daemon starts.";
    };
    remoteSessionHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "SSH hosts for which to install netbird-<host>-extend commands. Each command forwards the browser callback and renews the remote root NetBird session using PKCE without disconnecting the tunnel.";
    };
  };
  config = lib.mkIf cfg.enable {
    environment.systemPackages = map (host:
      pkgs.writeShellApplication {
        name = "netbird-${host}-extend";
        runtimeInputs = [pkgs.openssh];
        text = ''
          echo "Open the printed sign-in URL on this laptop. Keep this command running until renewal completes."
          exec ssh -t \
            -o ExitOnForwardFailure=yes \
            -o ControlMaster=no -o ControlPath=none \
            -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
            -L 127.0.0.1:53000:127.0.0.1:53000 \
            ${lib.escapeShellArg "root@${host}"} \
            'env DISPLAY=:99 BROWSER=true netbird login --extend --no-browser'
        '';
      })
    cfg.remoteSessionHosts;
    services.netbird = {
      enable = true;
      useRoutingFeatures = "client";
      clients.default = {
        autoStart = true;
        port = config.PORTS.netbirdWireguard;
        environment = {
          NB_DISABLE_DNS = "true";
          NB_MANAGEMENT_URL = cfg.managementUrl;
        };
        config.DisableDNS = true;
      };
    };
    systemd.services.netbird-select-networks = lib.mkIf (cfg.selectedNetworks != []) {
      wantedBy = ["multi-user.target"];
      after = ["netbird.service"];
      requires = ["netbird.service"];
      partOf = ["netbird.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${selectNetworks}";
      };
    };
    systemd.services.netbird-deselect-networks = lib.mkIf (cfg.deselectedNetworks != []) {
      wantedBy = ["multi-user.target"];
      after = ["netbird.service"];
      requires = ["netbird.service"];
      partOf = ["netbird.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${deselectNetworks}";
      };
    };
  };
}
