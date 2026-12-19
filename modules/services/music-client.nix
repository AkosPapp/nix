# music-client: the fleet's Navidrome TUI (ostui, mpv-backed) on client hosts
# (legion5), wired into the noctalia desktop (modules/wm/noctalia.nix). The
# integration is MPRIS: `ostui --mpris` registers org.mpris.MediaPlayer2.ostui
# on the SESSION dbus bus (source remote/mpris2.go), and the noctalia media
# widget shows/controls any MPRIS player - so playback from the terminal gets
# the same now-playing/prev/pause surface as the GUI players. Two consequences:
# the flag must only be used inside the graphical session (ostui exits(1) when
# dbus registration fails, e.g. from a raw TTY or ssh - run `music` in a
# terminal there), and `pkgs.playerctl` ships alongside so scripts/noctalia
# tooling can drive or inspect the player the same way.
#
# The login is declarative: sops renders a clapconf TOML (auth + server) into
# cfg.configPath under /run - nothing hand-edited lands in $HOME (clapconf
# would otherwise auto-load ~/.config/ostui/config.toml; the wrapper always
# passes --config explicitly), and the password never enters the Nix store.
# `plaintext = false` sends the password as a Navidrome token, never raw.
#
# Why a dedicated `ostui` navidrome account: phone/TUI listens stay
# attributable there (scrobble=true in the rendered config), separate from the
# owner's own account. The server half (modules/services/music.nix) serves it
# through the fleet Traefik at https://navidrome.hp; no firewall opens and no
# service-graph entry here - that route is the server's own tailnet face. TLS
# verifies out of the box because legion5 trusts the fleet step-ca root
# (modules/networking/step-ca.nix sets security.pki fleet-wide).
{
  config,
  lib,
  pkgs,
  nixosConfigurations,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types literalExpression;

  cfg = config.MODULES.services.music.client;

  # The ONE host running the music server (the vault-search cross-host
  # doctrine); lazy, and null-safe so a microVM guest (nixosConfigurations = {})
  # or a host that overrides serverUrl never forces it. The assertion below
  # turns "no server found and none configured" into a readable error.
  musicServer = let
    hosts = builtins.attrValues (
      lib.filterAttrs (_: hc: hc.config.MODULES.services.music.enable or false) nixosConfigurations
    );
  in
    if hosts == []
    then null
    else builtins.head hosts;

  # The wrapper IS the UX: `music` from any graphical-session terminal.
  ostuiWrapper = pkgs.writeShellScriptBin "music" ''
    exec ${pkgs.ostui}/bin/ostui --mpris --config ${cfg.configPath} "$@"
  '';
in {
  options.MODULES.services.music.client = {
    enable = mkEnableOption ''
      the ostui Navidrome TUI on a fleet client host: a `music` wrapper
      (ostui --mpris, mpv playback) plus playerctl, with a declarative login
      rendered by sops; the session-bus MPRIS registration is what folds
      terminal playback into the noctalia media widget
    '';

    serverUrl = mkOption {
      type = types.nullOr types.str;
      default =
        if musicServer == null
        then null
        else musicServer.config.MODULES.networking.traefik.urlOf "navidrome";
      defaultText = literalExpression "the music host's Traefik route (derived through nixosConfigurations)";
      example = "https://navidrome.hp";
      description = "Base URL of the fleet Navidrome (OpenSubsonic) server.";
    };

    username = mkOption {
      type = types.str;
      default = "ostui";
      description = ''
        Navidrome account the TUI logs in as; a dedicated account keeps phone
        and TUI listens attributable and separate from the owner's plays.
      '';
    };

    passwordSecret = mkOption {
      type = types.str;
      default = "music/ostui_password";
      description = "sops key holding that account's password (seeded fleet-wide).";
    };

    desktopUser = mkOption {
      type = types.str;
      default = "akos";
      description = "The graphical user the rendered login config is owned by (0400 - no other account reads the password).";
    };

    configPath = mkOption {
      type = types.str;
      default = "/run/secrets/ostui.navidrome.toml";
      description = "Where the sops template (the ostui clapconf TOML) is rendered; the wrapper passes it as --config.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.serverUrl != null;
        message = "MODULES.services.music.client: no host has MODULES.services.music.enable, so serverUrl cannot be derived - set MODULES.services.music.client.serverUrl.";
      }
      {
        assertion = config.users.users ? "${cfg.desktopUser}";
        message = "MODULES.services.music.client: desktopUser `${cfg.desktopUser}` is not a user on this host (the 0400 login config needs an owner).";
      }
    ];

    environment.systemPackages = [
      pkgs.playerctl
      ostuiWrapper
    ];

    # The account password stays root-only; it exists solely to fill the
    # placeholder in the rendered template below.
    sops.secrets."music-ostui-password" = {
      key = cfg.passwordSecret;
      mode = "0400";
      owner = "root";
    };

    # ostui's config shape (repo config-example.toml): [auth] + [server];
    # scrobble=true so the dedicated account actually records the listens.
    sops.templates."ostui.navidrome.toml" = {
      path = cfg.configPath;
      owner = cfg.desktopUser;
      mode = "0400";
      content = ''
        [auth]
        username = '${cfg.username}'
        password = '${config.sops.placeholder."music-ostui-password"}'
        plaintext = false

        [server]
        host = '${cfg.serverUrl}'
        scrobble = true
      '';
    };
  };
}
