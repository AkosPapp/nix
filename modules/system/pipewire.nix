{
  config,
  pkgs,
  lib,
  ...
}: {
  options = {
    MODULES.system.pipewire.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable sound support";
    };
  };
  config = lib.mkIf config.MODULES.system.pipewire.enable {
    security.rtkit.enable = true;

    services.pipewire = {
      enable = true;
      pulse.enable = true;
      # `jack.enable` dropped at the 26.11 bump: deprecated (it injected the JACK
      # libs globally via LD_LIBRARY_PATH). Same support now rides the opt-in
      # `pw-jack` wrapper below - apps that want JACK launch through it.
      alsa.enable = true;
      alsa.support32Bit = true;
      wireplumber.enable = true;
      socketActivation = true;
      systemWide = false; # per-user is safer

      wireplumber.extraConfig."51-disable-mic-agc" = {
        "monitor.alsa.rules" = [
          {
            matches = [{"node.name" = "~alsa_input.*";}];
            actions.update-props = {
              # Keep mic gain fixed in software instead of syncing to the
              # hardware capture register, which some codecs auto-adjust
              # (drop in volume on loud input, requiring manual reset).
              "api.alsa.soft-mixer" = true;
            };
          }
        ];
      };
    };

    environment.systemPackages = with pkgs; [
      pipewire.jack # pw-jack
      wireplumber
      pavucontrol
      pulsemixer
      easyeffects
      qpwgraph
    ];
  };
}
