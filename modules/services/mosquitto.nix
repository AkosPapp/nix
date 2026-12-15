{
  config,
  lib,
  ...
}: {
  options = {
    MODULES.services.mosquitto.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable the Mosquitto MQTT broker";
    };
  };

  config = lib.mkIf config.MODULES.services.mosquitto.enable {
    services.mosquitto = {
      enable = true;
      listeners = [
        {
          address = "0.0.0.0";
          port = config.PORTS.mosquitto;

          settings.allow_anonymous = true;
          omitPasswordAuth = true;

          acl = ["pattern readwrite #"];
        }
      ];
    };

    networking.firewall.allowedTCPPorts = [config.PORTS.mosquitto];
  };
}
