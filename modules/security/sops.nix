{
  config,
  pkgs,
  pkgs-unstable,
  lib,
  ...
}: {
  options = {
    MODULES.security.sops.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable SOPS";
    };
  };

  config = lib.mkIf config.MODULES.security.sops.enable {
    sops = {
      defaultSopsFile = ../../sops/secrets.yaml;
      defaultSopsFormat = "yaml";
      validateSopsFiles = true;
      age = {
        sshKeyPaths = ["/etc/ssh/ssh_host_ed25519_key"];
        keyFile = "/var/lib/sops-nix/key.txt";
        generateKey = true;
      };
    };

    environment.systemPackages = with pkgs; [
      sops
      age
      ssh-to-age
    ];
  };
}
