{
  config,
  lib,
  ...
}: {
  options = {
    MODULES.services.i2pd.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable i2pd I2P router";
    };
  };

  config = lib.mkIf config.MODULES.services.i2pd.enable {
    # 26.11 rewrote the upstream i2pd module: the typed `address`/`port`/`bandwidth`/
    # `proto.*` options are gone, everything is free-form `settings` written verbatim to
    # i2pd.conf (keys per https://i2pd.readthedocs.io/en/latest/user-guide/configuration/).
    services.i2pd = {
      enable = true;
      settings = {
        address = "0.0.0.0";
        port = config.PORTS.i2pdRouter;
        # New module takes an integer KBps or the L/O/P/X aliases; 1024 = 1MBps.
        bandwidth = 1024;
        upnp.enabled = true;
        nat = true;
        # old `yggdrasil.enable` was exactly this i2pd.conf key
        meshnets.yggdrasil = true;

        # WebUI accessible over Tailscale
        http = {
          enabled = true;
          address = "127.0.0.1";
          port = config.PORTS.i2pdWebui;
          hostname = config.MODULES.networking.traefik.hostOf "i2pd";
        };

        # Optional but recommended: SAM API for apps that use i2p
        sam = {
          enabled = true;
          address = config.MODULES.networking.tailscale.hostIP;
          port = config.PORTS.i2pdSam;
        };

        httpproxy = {
          enabled = true;
          address = config.MODULES.networking.tailscale.hostIP;
          port = config.PORTS.i2pdHttpProxy;
        };

        socksproxy = {
          enabled = true;
          address = config.MODULES.networking.tailscale.hostIP;
          port = config.PORTS.i2pdSocksProxy;
        };
      };
    };

    # The router's peer port must be reachable for inbound peers; the WebUI itself is
    # loopback-bound and reaches the tailnet only through Traefik.
    networking.firewall.allowedTCPPorts = [config.PORTS.i2pdRouter];
    networking.firewall.allowedUDPPorts = [config.PORTS.i2pdRouter];

    # Yggdrasil mesh network (used by i2pd for additional reachability)
    services.yggdrasil = {
      enable = true;
      persistentKeys = true;
      settings = {
        IfName = "yggdrasil";
        Peers = [
          "tls://ygg7.mk16.de:1338?key=000000086278b5f3ba1eb63acb5b7f6e406f04ce83990dee9c07f49011e375ae"
          "tls://109.176.250.101:65534"
          "quic://94.159.111.184:65535"
        ];
        Listen = [];
      };
    };
    MODULES.networking.traefik.enable = true;
    MODULES.networking.traefik.services.i2pd = "127.0.0.1:${toString config.PORTS.i2pdWebui}";
  };
}
