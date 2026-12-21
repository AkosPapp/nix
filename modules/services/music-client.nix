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

  # Feishin launcher: the package's own electron wrapper, shadowed by one that
  # first sources the sops-rendered env file (SERVER_* + FEISHIN_USER/PASSWORD
  # - the preload reads exactly these, src/preload/local-settings.ts). A
  # missing file just means "launch unseeded" (a fresh switch before first
  # activation must not brick the launcher).
  feishinSeeded = pkgs.writeShellScriptBin "feishin" ''
    ENV_FILE="/run/secrets/feishin.env"
    [ -r "$ENV_FILE" ] && set -a && . "$ENV_FILE" && set +a
    # --password-store=basic: without a Secret Service (gnome-keyring/kwallet)
    # on the session bus, Electron's safeStorage reports UNAVAILABLE and
    # Feishin's passwordSet silently refuses to save (settings/index.ts
    # password-set -> "encryption unavailable"), so every token expiry would
    # mean retyping. The basic store still saves (Chromium "peanuts"
    # obfuscation, not real crypto) - acceptable BECAUSE the stored secret is
    # the revocable DJ API key, not the owner's login password.
    exec ${pkgs.feishin}/bin/feishin --password-store=basic "$@"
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

    feishin.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        The Feishin desktop client (owner ask 2026-12-20) beside the TUI: the
        Electron app installed with the SERVER_LOCK env trio pinned to this
        fleet's Navidrome - the server form opens pre-filled (URL + type +
        name) and not editable; user + key paste happens exactly once
        (`feishin-login` prints both), every later start is automatic. MPRIS
        needs nothing:
        the Linux build registers org.mpris.MediaPlayer2.Feishin
        unconditionally (src/main/features/linux/mpris.ts), which is what folds
        it into the noctalia media widget next to the ostui DJ.
      '';
    };

    feishin.username = mkOption {
      type = types.str;
      default = "akos";
      description = ''
        The Navidrome account the seeded login uses - the OWNER's own account,
        not the ostui bot: Feishin is the human's player, and its server-queue
        edits (the same queue the DJ manages) belong to the account that plays
        them.
      '';
    };

    feishin.passwordSecret = mkOption {
      type = types.str;
      default = "music/dj_api_key";
      description = ''
        sops key holding the password field for the seeded login. Default is
        the owner's revocable Navidrome API KEY (nds_...), not the login
        password: 0.65 accepts a player key in the Subsonic p= param for its
        own user (authenticate -> playerFromPasswordKey; verified live
        2026-12-20), so losing the laptop never loses the password the phone
        types, and revoking in Settings kills Feishin alone.
      '';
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

    environment.systemPackages =
      [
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
      ]
      ++ lib.optionals cfg.feishin.enable [
        feishinSeeded
        # One-time-setup convenience: prints exactly what the pre-filled form
        # still wants (username + the revocable key), readable only by the
        # desktop user (the file it reads is 0400 owned by them).
        (pkgs.writeShellScriptBin "feishin-login" ''
          ENV_FILE="/run/secrets/feishin.env"
          if [ ! -r "$ENV_FILE" ]; then
              echo "not rendered yet (switch needed?)" >&2
              exit 1
            fi
            set -a
            . "$ENV_FILE"
            set +a
            echo "user:     $FEISHIN_USER"
            echo "password: $FEISHIN_PASSWORD"
        '')
        # Same shape as the navidrome-music entry above: a bare makeDesktopItem
        # in the profile feeds $XDG_DATA_DIRS/applications. The package's OWN
        # entry is not installed (raw package not in the profile), so this is
        # the one Feishin any launcher sees - and it always carries the seed
        # wrapper.
        (pkgs.makeDesktopItem {
          name = "feishin";
          desktopName = "Feishin";
          genericName = "Navidrome desktop client";
          comment = "Fleet Navidrome, server-locked";
          exec = "${feishinSeeded}/bin/feishin %u";
          # Absolute icon path: the package is not in a profile, so its hicolor
          # index is not in XDG_DATA_DIRS for a name lookup.
          icon = "${pkgs.feishin}/share/icons/hicolor/512x512/apps/feishin.png";
          categories = ["AudioVideo" "Audio" "Player" "Music"];
          mimeTypes = ["x-scheme-handler/feishin"];
          startupNotify = true;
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

    # Feishin (owner ask 2026-12-20): the desktop Electron client, wired in via
    # the ONLY seed channel upstream gives the desktop build - process env read
    # by the preload (src/preload/local-settings.ts: SERVER_URL / SERVER_TYPE /
    # SERVER_NAME / SERVER_LOCK), which the Add-server form consumes verbatim
    # (add-server-form.tsx reads localSettings.env.*, never localStorage): it
    # opens with this fleet's navidrome URL/type/name ALREADY FILLED and
    # SERVER_LOCK hides the fields, so setup is pasting user + key ONCE
    # (`feishin-login` prints them) and ticking "remember password" - the
    # credential then persists renderer-side and later starts go straight to
    # the library. There is no declarative login submit upstream: the zustand
    # state lives in the renderer's leveldb and the saved password is Chromium
    # safeStorage ciphertext, neither seedable from nix (measured 2026-12-20).
    # FEISHIN_USER/FEISHIN_PASSWORD are NOT app env (no such upstream name) -
    # they ride in the same file purely so `feishin-login` can hand the owner
    # the two values to paste.
    #
    # The secret is the OWNER's revocable navidrome API key (music/dj_api_key,
    # the same key the DJ glue queues with), NOT the login password: Feishin's
    # password field goes into the Subsonic p= param and 0.65 accepts an nds_-
    # key there for its own user (authenticate -> playerFromPasswordKey,
    # verified live 2026-12-20). Revoking in Settings kills Feishin without
    # touching the password the phone still types.
    #
    # Noctalia integration needs NO config: the Linux build registers
    # org.mpris.MediaPlayer2.Feishin unconditionally
    # (src/main/features/linux/mpris.ts - the mediaSession store toggle is
    # explicitly for NON-Linux: "we are using mpris instead", src/main/index.ts
    # ~923), so the noctalia media widget shows and controls Feishin the
    # moment it plays; the ostui DJ unit idles whenever Feishin is the active
    # player (mpv pauses per-user on the owner's own queue anyway).
    # The raw package is deliberately NOT in systemPackages: its bin/feishin
    # would collide with the wrapper (PATH order = coin flip).

    # Rendered per-user 0400: the wrapper sources it at every start, so a key
    # rotation is a `sops edit` + switch, no $HOME surgery.
    sops.templates."feishin.env" = mkIf cfg.feishin.enable {
      # /run/secrets, NOT under ~/.config/feishin: sops-nix mkdir's a template's
      # parent dirs ROOT-owned (measured twice on legion5 2026-12-20: the
      # original path poisoned Electron's userData - every start died EACCES on
      # config.json.tmp), and ~/.config is per-activation-persistent, so even
      # moving the FILE leaves the root-owned DIR to heal by hand. /run/secrets
      # is sops' own turf; the wrapper reads it by absolute path. The
      # activation chown below repairs the dir this generation already broke.
      path = "/run/secrets/feishin.env";
      owner = cfg.desktopUser;
      mode = "0400";
      # EVERY value quoted: the wrapper does `. file` (shell), and
      # `SERVER_NAME=hp navidrome (fleet)` unquoted is a syntax error on
      # source ("near unexpected token `('") that aborts the whole env - and
      # without SERVER_LOCK the seed silently did nothing (measured on the
      # owner's own terminal 2026-12-21).
      content = ''
        SERVER_URL="${cfg.serverUrl}"
        SERVER_TYPE="navidrome"
        SERVER_NAME="hp navidrome (fleet)"
        SERVER_LOCK="true"
        FEISHIN_USER="${cfg.feishin.username}"
        FEISHIN_PASSWORD="${config.sops.placeholder."music-feishin-key"}"
      '';
      # Restart nothing: a desktop app, the next launch picks up the file.
    };

    # Heal the damage the first template path did: it made sops-nix mkdir
    # ~/.config/feishin (Electron's userData) ROOT-owned, and every Feishin
    # start since dies EACCES writing config.json (owner terminal, 2026-12-21).
    # The directory is outside nix's purge, so an activation-time chown is the
    # only declarative fix - idempotent, and a no-op once healed.
    systemd.services.feishin-userdata-heal = mkIf cfg.feishin.enable {
      description = "Repair ownership of ~/.config/feishin (sops mkdir damage)";
      after = ["sops-nix.service"];
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
      };
      path = [ pkgs.coreutils ];
      script = ''
        d=/home/${cfg.desktopUser}/.config/feishin
        if [ -d "$d" ] && [ "$(stat -c %u "$d")" = 0 ]; then
          chown -R ${cfg.desktopUser}: "$d"
          echo "feishin-userdata-heal: re-owned $d"
        fi
        # The old in-$HOME config.env symlink (now a dangling relic pointing at
        # the old rendered name) would shadow nothing but confuses greps - gone.
        rm -f "/home/${cfg.desktopUser}/.config/feishin/config.env" \
              "/home/${cfg.desktopUser}/.config/feishin.env"
      '';
      # Re-run on every switch (activation restarts changed units; this one is
      # new so it runs once now, and the condition makes repeats harmless).
    };

    sops.secrets."music-feishin-key" = mkIf cfg.feishin.enable {
      key = cfg.feishin.passwordSecret;
      mode = "0400";
      owner = "root";
    };
  };
}
