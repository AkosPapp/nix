{
  config,
  pkgs,
  lib,
  ...
}: {
  options = {
    MODULES.wm.dwm.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable the dwm window manager.";
    };
  };

  config = lib.mkIf config.MODULES.wm.dwm.enable {
    services.xserver.windowManager.dwm.package = pkgs.dwm.overrideAttrs {
      src = pkgs.fetchFromGitHub {
        owner = "PPAPSONKA";
        repo = "dwm";
        # 2026-12-17: fork head (was d0e8c14, 2024-04); builds against 26.11's
        # dwm 6.8 derivation.
        rev = "9562abdc3f0e631ab9cb2f448a333e28043b70cd";

        sha256 = "sha256-53HNv5t6OAid9tS20lZkh4xQoFKVqiERyEQn+PLEDC0=";
      };
    };
    environment.systemPackages = with pkgs; [
      dmenu
      dunst
      dwmblocks
      kitty
      libnotify
      rofi
      sxhkd
      wmctrl
      xdotool
      xorg.libXi
      xorg.libXinerama
      xorg.libXrender
      xorg.libXtst
      xorg.libxcb
      xorg.xev
      xorg.xhost
      xorg.xinit
      xorg.xmodmap
      xorg.xrdb
    ];

    services.xserver.enable = true;
    services.picom = {
      enable = true;
      vSync = true;
      backend = "glx";
    };
    services.xserver.windowManager.dwm.enable = true;
    programs.slock.enable = true;
  };
}
