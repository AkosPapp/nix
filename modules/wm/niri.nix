{
  config,
  pkgs,
  lib,
  niri,
  pkgs-unstable,
  ...
}: {
  options = {
    MODULES.wm.niri.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable the niri window manager.";
    };
  };

  imports = [niri.nixosModules.niri];
  config = lib.mkIf config.MODULES.wm.niri.enable {
    nixpkgs.overlays = [niri.overlays.niri];

    niri-flake.cache.enable = true;
    programs.niri.package = pkgs.niri-unstable;
    programs.niri.enable = true;
    programs.xwayland.enable = true;
    environment.sessionVariables.NIXOS_OZONE_WL = "1";
    environment.sessionVariables.ELECTRON_OZONE_PLATFORM_HINT = "wayland";
    environment.sessionVariables.OZONE_PLATFORM = "wayland";
    services.upower.enable = true;

    environment.systemPackages = with pkgs; [
      config.programs.niri.package
      curl
      ffmpeg
      fuzzel
      gifski
      grim
      hyprlock
      imagemagick
      noctalia # 26.11: `noctalia-shell` removed (unmaintained name) - upstream renamed to `noctalia` v5
      # mako removed 2026-12-07: its linked user unit + fr.emersion.mako.service
      # D-Bus activation (org.freedesktop.Notifications) raced noctalia's built-in
      # notification daemon for the bus name. Live state also masked (systemctl --user).
      pkgs-unstable.wl-mirror
      slurp
      tesseract
      translate-shell
      wayland-utils
      wayvnc
      wdisplays
      wf-recorder
      wl-clipboard
      wlr-randr
      wl-screenrec
      wofi
      xdg-desktop-portal-gnome
      xwayland-satellite
      zbar
      shikane
    ];

    # PipeWire for screencasting
    MODULES.system.pipewire.enable = true;

    # D-Bus (should already be enabled by default on NixOS)
    services.dbus = {
      enable = true; # Usually implicit
      implementation = "broker"; # Default, can also be "dbus"
    };

    # shikane was only a systemPackage here, so it could run only after a manually
    # executed autostart entry. Own it declaratively as a Wayland session daemon.
    systemd.user.services.shikane = {
      description = "Shikane output profile daemon";
      partOf = ["graphical-session.target"];
      after = ["graphical-session.target"];
      wantedBy = ["graphical-session.target"];
      serviceConfig = {
        ExecStart = "${pkgs.shikane}/bin/shikane";
        Restart = "on-failure";
      };
    };

    # XDG Desktop Portal for screencasting
    xdg.portal = {
      enable = true;
      wlr.enable = false; # Disable wlr portal to avoid conflicts
      extraPortals = [pkgs.xdg-desktop-portal-gnome];
      config = {
        common = {
          default = ["gnome"];
        };
        niri = {
          default = ["gnome" "gtk"];
          "org.freedesktop.impl.portal.ScreenCast" = ["gnome"];
          "org.freedesktop.impl.portal.RemoteDesktop" = ["gnome"];
        };
      };
    };
  };
}
