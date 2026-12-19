# The Noctalia desktop family (noctalia.dev): the shell, Luciole (its file
# manager), Umbriel (its companion compositor, offered as a session NEXT TO
# niri - nothing here disables niri) and the Noctalia Greeter, which replaces
# the seat TTY login (ly) with the graphical greetd login screen.
#
# Package split (verified on the 26.11 pins 2026-12-19): nixpkgs stable carries
# the shell (5.6), the greeter (1.7.1) AND all three NixOS modules
# (programs.noctalia, programs.umbriel, services.displayManager.noctalia-greeter
# + greetd); Luciole and Umbriel 1.x exist only in nixpkgs-unstable, so those
# two come from the fleet's pkgs-unstable set. Mixing stable's greeter module
# with the unstable compositor is fine: the module only lays down systemd user
# units + the wayland-session entry the package ships.
{
  config,
  lib,
  pkgs-unstable,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.MODULES.wm.noctalia;
in {
  options.MODULES.wm.noctalia = {
    enable = mkEnableOption ''
      the Noctalia desktop family: the noctalia shell as a systemd user service,
      Luciole as THE file manager (inode/directory default), an Umbriel session
      next to niri, and the Noctalia Greeter (greetd) as the display manager
    '';

    greeterSyncUsers = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["akos"];
      description = ''
        Users allowed to push their shell's wallpaper/palette into the greeter
        through polkit WITHOUT an authentication prompt (the greeter module's
        passwordlessSyncUsers). The constrained sync never carries session
        commands, so this is appearance-only privilege.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        # microVM guests see pkgs-unstable = null by design (flake.nix); they
        # would never enable a desktop, but fail loud with the reason anyway.
        assertion = pkgs-unstable != null && pkgs-unstable ? luciole && pkgs-unstable ? umbriel;
        message = "MODULES.wm.noctalia: Luciole and Umbriel come from the nixpkgs-unstable pin; the current pin does not carry them (nix flake update nixpkgs-unstable).";
      }
      {
        # Two display managers on one seat fight for the VT; the greeter module
        # turns on greetd, so the TTY chooser (ly) must be off.
        assertion = !config.services.displayManager.ly.enable;
        message = "MODULES.wm.noctalia: services.displayManager.ly must be off - the Noctalia Greeter (greetd) is this seat's login.";
      }
    ];

    # The shell as a user service on graphical-session.target, so it comes up in
    # BOTH sessions (niri and umbriel). Note for niri hosts: the session's
    # config must NOT also spawn-at-startup "noctalia" - the kdl line predates
    # this module (legion5's carried it until 2026-12-19; removed there when
    # this was switched on) or the shell starts twice per login.
    programs.noctalia = {
      enable = true;
      systemd.enable = true;
      # NetworkManager/bluetooth/UPower/power-profiles-daemon behind the shell's
      # tray widgets - all mkDefault, so hosts that already run them (legion5
      # runs all four) merge value-identically.
      recommendedServices.enable = true;
    };

    # The session entry (share/wayland-sessions/umbriel.desktop -> the greeter's
    # picker shows "Umbriel" next to "Niri") + its systemd user units
    # (programs.umbriel sets systemd.packages) + the matching xdg portal. Pinned
    # to the unstable set deliberately: stable 26.11 carries a 2026-11-18
    # pre-release snapshot of umbriel while the rest of the family (greeter
    # 1.7.x, Luciole 1.2) speaks to the 1.x releases - take compositor AND
    # portal from the same set the file manager comes from, so the session
    # entry, units and portal all agree on one version.
    programs.umbriel = {
      enable = true;
      package = pkgs-unstable.umbriel;
      portalPackage = pkgs-unstable.xdg-desktop-portal-umbriel;
    };

    # Luciole only exists in the unstable set (niri module's package list is the
    # stable set - Rule 2 keeps the exception visible right here, in the module
    # that owns the family).
    environment.systemPackages = [pkgs-unstable.luciole];

    # THE file manager: folders open in Luciole system-wide (xdg.mime writes
    # /etc/xdg/mimeapps.list; a user mimeapps.list [Defaults] entry would still
    # win per-user, and none exists). The package also registers
    # dev.noctalia.luciole-chooser.desktop for the portal file-picker role.
    xdg.mime.defaultApplications."inode/directory" = "dev.noctalia.luciole.desktop";

    services.displayManager.noctalia-greeter = {
      enable = true;
      passwordlessSyncUsers = cfg.greeterSyncUsers;
    };
  };
}
