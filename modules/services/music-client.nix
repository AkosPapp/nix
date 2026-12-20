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

    dj.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Keep a music session alive through the whole graphical login
        (MODULES.services.music.client.dj): a detached tmux session `music`
        running the `music` wrapper, started with the desktop session and
        restarted if the player dies. This is what makes the noctalia media
        widget USEFUL without opening a terminal: the session bus always has
        org.mpris.MediaPlayer2.ostui, so play/pause/skip from the bar work from
        the moment of login, and a phone listening on navidrome.<domain> shows
        up as the live stream (ostui scrobbles as the `ostui` account). The
        full TUI is one command away whenever wanted: `tmux attach -t music`
        (detach stays Ctrl-b d). tmux carries no --autoplay on purpose: login
        must not start blasting music, queueing is the user's (or the phone's).
      '';
    };

    djSession = mkOption {
      type = types.str;
      default = "music";
      description = "Name of the detached tmux session hosting the player.";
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
      # The launcher story (fuzzel / noctalia's launcher list $XDG data dirs):
      # "music" opens a kitty running the TUI. The PLAYER itself needs no
      # launch at all (dj unit below) - this is for actually driving the TUI.
      (pkgs.makeDesktopItem {
        name = "navidrome-music";
        desktopName = "Music (Navidrome)";
        genericName = "Fleet music player";
        comment = "ostui TUI against the fleet Navidrome";
        exec = "${pkgs.kitty}/bin/kitty --title music -e ${ostuiWrapper}/bin/music";
        icon = "audio-x-generic";
        categories = ["AudioVideo" "TerminalEmulator"];
        terminal = false;
      })
    ];

    # The always-on listening surface (dj option). TUIs need a PTY, and systemd
    # services have none - tmux is the standard trick, and it doubles as the
    # attach story. Session-bus service: it dies WITH the graphical session
    # (partOf), starts with it (after=), and the wrapper's --mpris fails fast
    # outside a session, so the Restart below can never loop on a headless tty.
    systemd.user.services.navidrome-dj = mkIf cfg.dj.enable {
      description = "Fleet music player (detached ostui session, MPRIS for noctalia)";
      partOf = ["graphical-session.target"];
      after = ["graphical-session.target" "pipewire.service"];
      wants = ["pipewire.service"];
      wantedBy = ["graphical-session.target"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # NO shell semantics exist in a plain ExecStart string (measured on
        # legion5 2026-12-20: a `||` there reaches tmux as a literal argv and
        # the player never starts) - so the start is a script: create the
        # session, and when it already exists, make sure a player runs in it
        # (respawn-pane -k: harmless while one is alive, revives a dead pane).
        ExecStart = pkgs.writeShellScript "navidrome-dj-start" ''
          if ! ${pkgs.tmux}/bin/tmux has-session -t ${cfg.djSession} 2>/dev/null; then
            ${pkgs.tmux}/bin/tmux new-session -d -s ${cfg.djSession} ${ostuiWrapper}/bin/music
          else
            ${pkgs.tmux}/bin/tmux respawn-pane -k -t ${cfg.djSession} ${ostuiWrapper}/bin/music
          fi
        '';
        # kill-session's exit is irrelevant at stop; hence the script.
        ExecStop = pkgs.writeShellScript "navidrome-dj-stop" ''
          ${pkgs.tmux}/bin/tmux kill-session -t ${cfg.djSession} 2>/dev/null || true
        '';
      };
    };
    systemd.user.timers.navidrome-dj-ensure = mkIf cfg.dj.enable {
      description = "Respawn the ostui pane if the player process died";
      partOf = ["graphical-session.target"];
      wantedBy = ["graphical-session.target"];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "1min";
        Unit = "navidrome-dj-ensure.service";
      };
    };
    systemd.user.services.navidrome-dj-ensure = mkIf cfg.dj.enable {
      description = "Ensure the music tmux pane runs the player";
      serviceConfig = {
        Type = "oneshot";
        # pane_current_command is exactly the wrapper's exec'd binary name
        # ("ostui"); anything else (dead shell after a crash, exited player)
        # gets a respawn. A user who QUIT ostui from inside the TUI gets it back
        # within a minute by design - the bar widget is the product here;
        # permanent removal is `systemctl --user stop navidrome-dj`.
        ExecStart = pkgs.writeShellScript "navidrome-dj-ensure" ''
          if ! ${pkgs.tmux}/bin/tmux has-session -t ${cfg.djSession} 2>/dev/null; then
            ${pkgs.tmux}/bin/tmux new-session -d -s ${cfg.djSession} ${ostuiWrapper}/bin/music || true
          elif [ "$(${pkgs.tmux}/bin/tmux display-message -p -t ${cfg.djSession} '#{pane_current_command}')" != "ostui" ]; then
            ${pkgs.tmux}/bin/tmux respawn-pane -k -t ${cfg.djSession} ${ostuiWrapper}/bin/music || true
          fi
        '';
      };
    };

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
