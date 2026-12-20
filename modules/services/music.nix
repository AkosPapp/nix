# music: the fleet's streaming stack on the server host (owner ask 2026-12-19).
# Navidrome streams $musicRoot/library to phones/laptops over the Subsonic API,
# and the vendored music-glue MCP daemon (modules/services/music-glue/, from the
# owner's standalone /home/akos/Projects/music flake project) gives the agents
# the LIBRARY-EDITING half: search/fetch (yt-dlp/spotdl -> tagged Opus),
# recommendations, taste notes, feedback and playlists, all writing under the
# same root Navidrome serves, so a fetched track is on the phone minutes later
# (the scanner watches the folder; playlists land as library/playlists/*.m3u
# which Navidrome imports on scan - the glue's create_playlist mirrors MPD
# playlists there deliberately, per the music project's README).
#
# Who dials whom (all loopback, so NO service-graph edge and NO firewall open -
# the same reasoning as vault-search.nix's header; the tailnet faces below are
# Traefik's builtin https-tailnet edge):
#   * Hermes (sandboxed uid hermes): loopback MCP -> glue, and WRITES the
#     library through a rw BindPaths of $musicRoot at <stateDir>/music (the
#     extraSandboxBinds feed), carrying writes by FILE MODES - the fleet's
#     user-namespace doctrine: the hermes sandbox has no PrivateUsers, so the
#     group bits apply (hermes-agent.nix notes option), hence 2775 dirs /
#     0664 files + SupplementaryGroups=["music"] on the hermes unit (the
#     vault-search zotero pattern). The glue unit itself runs UMask=0002 so
#     its own fetches are group-writable without a repair pass.
#   * omp (root on the server host): the same MCP URL through the managed
#     mcp.json feed (cfg.ompUsers).
#   * Navidrome (upstream nixpkgs module): reads the library via the OTHER
#     bits (the module unit has PrivateUsers, where foreign gids show up as
#     nobody - 0664/2775 is exactly what a uid-mismatched reader needs; no
#     widening added).
#   * Laptops/phones: https://navidrome.<domain> (Traefik - named for the app,
#     owner call 2026-12-19) + the ostui TUI (see
#     modules/services/music-client.nix).
#
# The accounts are declarative (music-users.service below): the nixpkgs module
# leaves first-login to the web UI, which is a manual step that survives no
# rebuild; navidrome's own `user create` CLI prompts on a REAL TTY
# (cmd/user.go term.ReadPassword - systemd cannot drive it), so the unit talks
# the native API instead, shapes verified against navidrome master 2026-12-19:
#   POST /auth/createAdmin {username,password}  (server/auth.go - first admin
#     only, 403 once setup is complete, 200 carries the session payload)
#   POST /auth/login       {username,password}  (-> {"token": ...})
#   GET/POST /api/user     (native_api.go rx("/user"); JWT header
#     X-ND-Authorization; model/user.go JSON: userName, name, isAdmin, and the
#     write-only `password` field (NewPassword, `json:"password,omitempty"`)
#   The scanner watcher is always on (conf/configuration.go has no
#   "watchedSystem" key - the selective watcher defaults true since 0.58; only
#   WatcherWait/ScanOnStartup are tunable, and ScanOnStartup defaults true).
#
# Secrets: four sops keys - music/{admin_password,hermes_password,
# ostui_password,listenbrainz_token}. The navidrome unit deliberately gets NO
# environmentFile: the nixpkgs module sandboxes it with RootDirectory=
# /run/navidrome (only Data/Cache/MusicFolder are bound in), so a /run/secrets
# path would not resolve inside - the root-side music-users unit reads the
# mounts instead and nothing secret ever enters the store. The glue's gateway
# key rides the omniroute keys.<name>.envFilePath dotenv (systemd parses
# EnvironmentFile= as PID1; the keys dir stays 0700 root - the homepage/
# vault-search audit #7 channel).
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types literalExpression;

  cfg = config.MODULES.services.music;

  traefik = config.MODULES.networking.traefik;

  # mcp_1 (1.x), NOT the top-level mcp: stable's mcp 2.x renamed mcp.server.fastmcp
  # (the same ABI pin as vault-search.nix / mcp-perplexity.nix, and the music
  # project's own "Pin mcp<2" note). httpx+mutagen are the glue's pyproject deps.
  pythonEnv = pkgs.python3.withPackages (ps: [
    ps.mcp_1
    ps.mutagen
    ps.httpx
  ]);

  # The flake-proven invocation: the package dir rides PYTHONPATH, so the vendored
  # source is copied into the wrapper (a unit ExecStart naming ./music-glue directly
  # would NOT be realized by the toplevel - the /etc-mount doctrine's store-path rule
  # applies to env vars too in spirit; writeShellScriptBin makes the closure explicit).
  glue = pkgs.writeShellScriptBin "music-glue" ''
    exec env PYTHONPATH="${./music-glue}" ${pythonEnv}/bin/python -m music_glue.server "$@"
  '';

  # Idempotent repair of the shared root's ownership+modes. tmpfiles alone fixes
  # only the dirs it creates, never their existing children - and hp's library
  # ARRIVED by rsync from legion5's /scratch/music as root/uid-1000 owned 0644
  # (measured 2026-12-19, 59 files/205MB); without this pass neither the glue
  # (writes) nor hermes (group edits) could touch a byte. 76-200 MB: the walk
  # costs well under a second; it rides every switch, which is also what heals
  # future imports (an owner rsync/scp of new albums needs no manual chmod ever).
  relabel = pkgs.writeShellScript "music-relabel" ''
    set -e
    ${pkgs.coreutils}/bin/chown -R music:music ${cfg.musicRoot}
    ${pkgs.findutils}/bin/find ${cfg.musicRoot} -type d -exec ${pkgs.coreutils}/bin/chmod 2775 '{}' +
    ${pkgs.findutils}/bin/find ${cfg.musicRoot} -type f -exec ${pkgs.coreutils}/bin/chmod 0664 '{}' +
  '';

  # Declarative navidrome accounts over the native API (header comment: why not
  # the CLI / first-login UI). Runs root: it is the only reader of the mounted
  # passwords, and it never echoes them. Restart=on-failure + the retry wait
  # make a cold boot race (navidrome still opening its port) self-healing.
  usersBootstrap = pkgs.writeShellScript "music-users" ''
    set -eu
    BASE="http://127.0.0.1:${toString config.PORTS.navidrome}"
    ADMIN_PW="$(cat ${config.sops.secrets."music-admin-password".path})"
    OSTUI_PW="$(cat ${config.sops.secrets."music-ostui-password".path})"
    AGENT_PW="$(cat ${config.sops.secrets."music-hermes-password".path})"
    DJ_KEY="$(cat ${config.sops.secrets."music-dj-api-key".path})"
    # jq reads these via env.*; the prefix form would leak them to a command's
    # environment only, and the login retry below reuses ADMIN_PW - export once.
    export ADMIN_PW OSTUI_PW AGENT_PW DJ_KEY

    # Up = any HTTP answer at all (navidrome answers 200 on / with a redirect;
    # 000 is curl's "cannot connect" sentinel). 120x2s covers a cold first-run
    # (initial setup + DB create) on a busy box.
    for _ in $(seq 1 120); do
      code=$(${pkgs.curl}/bin/curl -s -o /dev/null -w '%{http_code}' "$BASE/" || true)
      [ "$code" != "000" ] && break
      sleep 2
    done
    [ "$code" != "000" ] || { echo "navidrome never answered on $BASE" >&2; exit 1; }

    # AUTH SHAPE (measured against a live 0.65.0 on legion5 2026-12-20): the JWT
    # goes in X-ND-Authorization WITH the "Bearer " prefix (server/auth.go
    # tokenFromHeader only strips a bearer prefix, a bare token authenticates as
    # nobody -> 401), and GET /api/user answers a BARE JSON array (not the
    # {data:[]} the generic rest.GetAll docs suggested).
    AUTH="X-ND-Authorization: Bearer"
    # First admin (idempotent: 403 once setup has run, incl. a re-run of this unit).
    body=$(${pkgs.jq}/bin/jq -cn '{username: "${cfg.adminUser}", password: env.ADMIN_PW}')
    token=""
    resp=$(mktemp)
    code=$(${pkgs.curl}/bin/curl -s -o "$resp" -w '%{http_code}' \
      -X POST -H 'Content-Type: application/json' -d "$body" "$BASE/auth/createAdmin" || true)
    case "$code" in
      200 | 201) token=$(${pkgs.jq}/bin/jq -r '.token // empty' "$resp") ;;
      403) ;; # already initialized; log in to manage the rest
      *) echo "createAdmin failed ($code)" >&2; rm -f "$resp"; exit 1 ;;
    esac
    rm -f "$resp"

    if [ -z "$token" ]; then
      # login is rate-limited (authrequestlimit=5 per window, server/auth.go):
      # ONE attempt, then a window-long wait and one more - a 2s retry loop was
      # what turned the first failed run into a 429 wall on the next.
      for _ in 1 2; do
        token=$(echo "$body" | ${pkgs.curl}/bin/curl -s -X POST -H 'Content-Type: application/json' \
          -d @- "$BASE/auth/login" | ${pkgs.jq}/bin/jq -r '.token // empty')
        [ -n "$token" ] && break
        sleep 70
      done
      [ -n "$token" ] || { echo "could not log in as ${cfg.adminUser} (admin password rotated outside nix?)" >&2; exit 1; }
    fi

    existing=$(${pkgs.curl}/bin/curl -s -H "$AUTH $token" "$BASE/api/user" \
      | ${pkgs.jq}/bin/jq -r '.[].userName' 2> /dev/null || true)

    create() { # $1 user  $2 password  (values ride jq env.*: no shell text ever
      # lands inside a jq filter, and the password never appears in argv)
      local user="$1" pass="$2"
      if printf '%s\n' "$existing" | ${pkgs.gnugrep}/bin/grep -Fxq -- "$user"; then return 0; fi
      ND_USER="$user" ND_PASS="$pass" ${pkgs.jq}/bin/jq -cn \
        '{userName: env.ND_USER, name: env.ND_USER, isAdmin: false, password: env.ND_PASS}' \
        | ${pkgs.curl}/bin/curl -sf -X POST -H "$AUTH $token" \
            -H 'Content-Type: application/json' -d @- "$BASE/api/user" >/dev/null \
        || { echo "could not create navidrome user $user" >&2; exit 1; }
      echo "created navidrome account $user"
    }
    create "${cfg.tuiUser}" "$OSTUI_PW"
    create "${cfg.agentUser}" "$AGENT_PW"

    # The DJ player row (see the djPlayer option): declarative owner-side
    # queue auth. POST /api/player REQUIRES an apiKey in the body (react-admin
    # expects to generate it; a POST without one 400s - measured live
    # 2026-12-20), so the key comes from sops, not the server. PUT keeps the
    # row in sync with sops on every run (rotation = sops edit + switch, the
    # template's restartUnits re-runs this unit). Ownership is by userId (the
    # userName field is a read-join, structs:"-" in model/player.go - a body
    # with only userName creates an UNOWNED row), so resolve the admin's id
    # from /api/user first; rows page at 10 without listAll (rest/params.go).
    users=$(${pkgs.curl}/bin/curl -s -H "$AUTH $token" "$BASE/api/user?listAll=true" \
      | ${pkgs.jq}/bin/jq -c 'if type == "array" then . else .data // [] end')
    admin_id=$(printf '%s' "$users" | ${pkgs.jq}/bin/jq -r \
      --arg u "${cfg.adminUser}" '.[] | select(.userName == $u or .name == $u) | .id' | head -1)
    [ -n "$admin_id" ] || { echo "admin user ${cfg.adminUser} not found via api/user" >&2; exit 1; }
    players=$(${pkgs.curl}/bin/curl -s -H "$AUTH $token" "$BASE/api/player?listAll=true" \
      | ${pkgs.jq}/bin/jq -c 'if type == "array" then . else .data // [] end')
    dj_row=$(printf '%s' "$players" | ${pkgs.jq}/bin/jq -c \
      --arg c "${cfg.djPlayer}" --arg uid "$admin_id" \
      '[.[] | select(.client == $c and .userId == $uid)] | last // empty')
    if [ -z "$dj_row" ]; then
      ${pkgs.jq}/bin/jq -cn --arg uid "$admin_id" --arg nm "DJ glue" \
        '{name: $nm, client: "${cfg.djPlayer}", userId: $uid, apiKey: env.DJ_KEY}' \
        | ${pkgs.curl}/bin/curl -sf -X POST -H "$AUTH $token" \
            -H 'Content-Type: application/json' -d @- "$BASE/api/player" >/dev/null \
        || { echo "could not create the ${cfg.djPlayer} player" >&2; exit 1; }
      echo "created DJ player ${cfg.djPlayer}"
    else
      # PUT replaces the row: send the WHOLE record back with only the key
      # overridden (a partial body nulled name/client on the web player's row
      # when I tried it - measured live 2026-12-20). hasApiKey is a read-only
      # flag (db:"-", structs:"-") - harmless in the body.
      dj_id=$(printf '%s' "$dj_row" | ${pkgs.jq}/bin/jq -r .id)
      printf '%s' "$dj_row" | ${pkgs.jq}/bin/jq -c '. + {apiKey: env.DJ_KEY}' \
        | ${pkgs.curl}/bin/curl -sf -X PUT -H "$AUTH $token" \
            -H 'Content-Type: application/json' -d @- "$BASE/api/player/$dj_id" >/dev/null \
        || { echo "could not re-key the ${cfg.djPlayer} player" >&2; exit 1; }
    fi
  '';
in {
  options.MODULES.services.music = {
    enable = mkEnableOption ''
      the fleet music stack: Navidrome streaming $musicRoot/library behind
      Traefik, plus the music-glue MCP daemon (search/fetch/playlist tools)
      that lets Hermes and omp edit the library; declarative accounts, no
      manual first-login
    '';

    musicRoot = mkOption {
      type = types.str;
      default = "/var/lib/music";
      description = ''
        Shared root of the glue's state (library/, playlists/, cache/, logs/,
        state.db, mpd/) and Navidrome's MusicFolder (library/). One root, two
        writers, coordinated by FILE MODES only (2775/0664, group music) - the
        fleet's no-ACLs ZFS doctrine (hermes-agent.nix notes.shareDir). The
        glue enforces it as a hard jail itself (config.py within_root).
      '';
    };

    adminUser = mkOption {
      type = types.str;
      default = "akos";
      description = "The navidrome first-admin account the bootstrap creates (owner's own login; password music/admin_password).";
    };

    djPlayer = mkOption {
      type = types.str;
      default = "dj-glue";
      description = ''
        Navidrome `client` id of the declarative DJ player row (per-device API
        key holder, round-3 design 2026-12-20): the music-glue authenticates
        its OWNER queue ops (getPlayQueue/savePlayQueue are per-user; the bot
        cannot see the owner's queue) with sops `music/dj_api_key`, which this
        player row carries for the admin account. Revoking the key in the web
        UI or rotating it in sops + switch re-keys the row (music-users rides
        the template's restartUnits). The same key is what the Feishin desktop
        client logs in with on legion5 (music-client.nix), which is also what
        makes the DJ's queue edits VISIBLE: the navidrome web player keeps its
        queue in localStorage and never syncs it (upstream discussion #6394),
        Feishin polls getPlayQueue.
      '';
    };

    agentUser = mkOption {
      type = types.str;
      default = "hermes";
      description = "Navidrome account for the agent side (password music/hermes_password), so agent-driven plays/scrobbles stay attributable apart from the owner's.";
    };

    tuiUser = mkOption {
      type = types.str;
      default = "ostui";
      description = "Navidrome account the client TUIs log in as (modules/services/music-client.nix; password music/ostui_password).";
    };

    maxLibraryGb = mkOption {
      type = types.ints.positive;
      default = 100;
      description = "The glue's hard fetch cap (MAX_LIBRARY_GB, the music project's disk guard), checked before every download.";
    };

    llmModel = mkOption {
      type = types.str;
      default = "futurelab/qwen3.8-flash-next";
      description = ''
        The gateway chat model the glue's recommender filtering uses
        (LLM_MODEL). Named here, priced/windowed from
        MODULES.services.modelCatalog (AGENTS.md Rule 2); the minted key's
        ACL carries it alongside the embedding model.
      '';
    };

    embeddingModel = mkOption {
      type = types.str;
      default = "futurelab/qwen3-embedding-4b";
      description = "The gateway embedding model for the glue's lyrics-embedding search (EMBEDDING_MODEL; the vault-search twin - the fleet's single embedding row).";
    };

    keyName = mkOption {
      type = types.str;
      default = "musicGlue";
      description = ''
        The MODULES.services.omniroute.keys entry this service calls the
        gateway with (audit #7; the module declares the row, scoped to
        llmModel+embeddingModel, envVar LLM_API_KEY - which is also what the
        glue's EMBEDDINGS_API_KEY falls back to, so one key covers both legs).
      '';
    };

    listenbrainzSecret = mkOption {
      type = types.str;
      default = "music/listenbrainz_token";
      description = "sops key holding the ListenBrainz user token (personalized recommendations; unset-on-hp would just disable that leg).";
    };

    exposeTailnet = mkOption {
      type = types.bool;
      default = config.MODULES.networking.traefik.enable or false;
      defaultText = literalExpression "config.MODULES.networking.traefik.enable";
      description = "Route https://navidrome.<domain> through the fleet Traefik (the server's only non-loopback face).";
    };

    hermesFeed = mkOption {
      type = types.bool;
      default = true;
      description = "Wire Hermes to the glue: the MCP server entry, the loopback egress allow, and the rw library bind into the agent's sandbox (each already gated on services.hermes-agent.enable).";
    };

    ompUsers = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["root"];
      description = "omp users that get the music-glue server in their managed mcp.json (the vault-search ompUsers pattern).";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = config.MODULES.services.omniroute.enable && config.MODULES.services.omniroute.seed.enable;
        message = "MODULES.services.music keys the gateway through MODULES.services.omniroute.keys.${cfg.keyName} - the recommendation/embedding legs need the gateway + its mint unit (or run the music host on the gateway's box, hp).";
      }
      {
        assertion = config.MODULES.services.modelCatalog.lookup cfg.llmModel != {};
        message = "MODULES.services.music.llmModel = \"${cfg.llmModel}\" is not in MODULES.services.modelCatalog - its facts would exist nowhere (AGENTS.md Rule 2).";
      }
      {
        assertion = config.MODULES.services.modelCatalog.lookup cfg.embeddingModel != {};
        message = "MODULES.services.music.embeddingModel = \"${cfg.embeddingModel}\" is not in MODULES.services.modelCatalog - its facts would exist nowhere (AGENTS.md Rule 2).";
      }
      {
        assertion = !cfg.exposeTailnet || config.MODULES.networking.traefik.enable;
        message = "MODULES.services.music.exposeTailnet needs MODULES.networking.traefik.enable - the route is Navidrome's only remote face.";
      }
    ];

    users.users.music = {
      isSystemUser = true;
      group = "music";
    };
    users.groups.music = {};
    # The library is group-readable for the other bits' sake too (navidrome's
    # PrivateUsers unit sees foreign gids as nobody; 0664 keeps `other` read).
    users.users.navidrome.extraGroups = ["music"];
    # Group membership on the ACCOUNT, not only the unit (agent report
    # 2026-12-20): herdr's terminal panes run as hc-* transient units in the
    # hermes USER manager, which take their groups from the user DB - the unit
    # SupplementaryGroups line below reaches hermes-agent.service only, so
    # without this the agent's own terminals hit "readonly database" on the
    # music-owned state.db. Fed through hermes-agent's own option (it forces
    # the account's extraGroups to [] by jail doctrine; a cross-module
    # users.users.hermes line here would silently lose to that mkForce).
    MODULES.services.hermes-agent.userExtraGroups =
      mkIf config.services.hermes-agent.enable ["music"];

    systemd.tmpfiles.rules = [
      "d ${cfg.musicRoot} 2775 music music - -"
      "d ${cfg.musicRoot}/library 2775 music music - -"
      "d ${cfg.musicRoot}/playlists 2775 music music - -"
      "d ${cfg.musicRoot}/mpd 2775 music music - -"
      "d ${cfg.musicRoot}/cache 2775 music music - -"
      "d ${cfg.musicRoot}/logs 2775 music music - -"
    ];

    systemd.services.music-relabel = {
      description = "Repair the music root's group ownership+modes (rsync/imports arrive foreign)";
      wantedBy = ["multi-user.target"];
      after = ["systemd-tmpfiles-setup.service"];
      before = ["navidrome.service" "music-glue.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = relabel;
      };
    };

    services.navidrome = {
      enable = true;
      # Loopback bind + Traefik (the header's doctrine; the music flake's
      # navidrome ran 0.0.0.0, the fleet never does). Port 4533 == PORTS'
      # registered upstream default.
      settings = {
        Address = "127.0.0.1";
        Port = config.PORTS.navidrome;
        MusicFolder = "${cfg.musicRoot}/library";
        Scanner.ScanOnStartup = true;
        # Prometheus endpoint on the SAME loopback bind (measured on 0.65.0:
        # Prometheus.Enabled -> /metrics served unauthenticated, navidrome_*
        # + go_* families). No password: the port binds loopback and the only
        # reader is this host's prometheus; Traefik never proxies the root
        # path's /metrics anywhere the tailnet could reach it without the
        # app's own auth (the router serves the SPA, the API needs a token).
        Prometheus.Enabled = true;
      };
      openFirewall = false;
    };

    # The host's Prometheus scrapes it (through the scrapeJobs stamping funnel
    # per AGENTS.md; streams ride remoteWriteTargets to the hub). Coroot and
    # Grafana pick the series up wherever the hub aggregates them.
    MODULES.services.prometheus.scrapeJobs = mkIf config.MODULES.services.prometheus.enable [
      {
        job_name = "navidrome";
        static_configs = [{targets = ["127.0.0.1:${toString config.PORTS.navidrome}"];}];
      }
    ];

    sops.secrets = {
      # Only music-users.service (root-side) reads these three; see header.
      "music-admin-password" = {
        key = "music/admin_password";
        owner = "root";
        mode = "0400";
      };
      "music-ostui-password" = {
        key = "music/ostui_password";
        owner = "root";
        mode = "0400";
      };
      "music-hermes-password" = {
        key = "music/hermes_password";
        owner = "root";
        mode = "0400";
      };
      # The owner-side queue credential (djPlayer above): an nds_- API key,
      # revocable in the web UI, NOT the admin login password. Seeded via
      # `sops set` 2026-12-20; rotation = set + switch (see djPlayer).
      "music-dj-api-key" = {
        key = "music/dj_api_key";
        owner = "root";
        mode = "0400";
      };
    };
    # The token leg for the glue: the template's placeholder is filled by sops at
    # activation; the unit gets the rendered dotenv (restartUnits re-renders +
    # restarts on rotation, the bootstrap-installers pattern).
    sops.secrets."music-listenbrainz" = {
      key = cfg.listenbrainzSecret;
      owner = "root";
      mode = "0400";
    };
    sops.templates."music-glue.env" = {
      owner = "root";
      # The LISTENING side's credentials (navidrome.py): the GLUE carries them
      # so the agent never needs the navidrome password in its own env (the
      # sops mount stays root-only 0400; PID1 renders this dotenv, systemd
      # loads it at unit start - the agent process cannot read either file).
      content = ''
        LISTENBRAINZ_TOKEN=${config.sops.placeholder."music-listenbrainz"}
        NAVIDROME_URL=http://127.0.0.1:${toString config.PORTS.navidrome}
        NAVIDROME_USER=${cfg.agentUser}
        NAVIDROME_PASSWORD=${config.sops.placeholder."music-hermes-password"}
        # Owner-side (akos) queue creds for the DJ tools: the nds_ key rides as
        # Subsonic apiKey= (navidrome 0.65 resolves it to the key's player
        # owner, no u/t/s - server/subsonic/middlewares.go authenticateAPIKey).
        # music-users is in restartUnits so a rotation RE-KEYS the player row
        # too, not just this file.
        NAVIDROME_OWNER_URL=http://127.0.0.1:${toString config.PORTS.navidrome}
        NAVIDROME_OWNER_USER=${cfg.adminUser}
        NAVIDROME_OWNER_KEY=${config.sops.placeholder."music-dj-api-key"}
        NAVIDROME_OWNER_CLIENT=${cfg.djPlayer}
      '';
      restartUnits = ["music-glue.service" "music-users.service"];
    };

    systemd.services.music-glue = {
      description = "music-glue MCP server (library editing for Hermes/omp; fetches via yt-dlp/spotdl, embeds via OmniRoute)";
      wantedBy = ["multi-user.target"];
      after = [
        "network.target"
        "music-relabel.service"
        "omniroute.service"
        "omniroute-seed-providers.service"
      ];
      serviceConfig = {
        ExecStart = "${glue}/bin/music-glue";
        User = "music";
        Group = "music";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [cfg.musicRoot];
        UMask = "0002"; # fetched tracks land 0664 without waiting for the next relabel
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
        RestrictNamespaces = true;
        LockPersonality = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        Restart = "on-failure";
        RestartSec = "2s";
      };
      # Closed PATH: the glue resolves its tools via shutil.which.
      path = [
        pkgs.mpc
        pkgs.yt-dlp
        pkgs.spotdl
        pkgs.ffmpeg
        pkgs.jq
      ];
      environment = {
        # The fleet narrowing of the music project's transport: the project's
        # spec §9 bound HTTP on a Tailscale IP because its consumers were
        # remote; here both harnesses live on this box's loopback, so 0.0.0.0
        # (the flake's default) would only widen exposure - keep 127.0.0.1.
        GLUE_TRANSPORT = "http";
        GLUE_HOST = "127.0.0.1";
        GLUE_PORT = toString config.PORTS.musicGlue;
        MUSIC_ROOT = cfg.musicRoot;
        MAX_LIBRARY_GB = toString cfg.maxLibraryGb;
        LLM_BASE_URL = "http://127.0.0.1:${toString config.PORTS.omniroute}/v1";
        LLM_MODEL = cfg.llmModel;
        EMBEDDING_MODEL = cfg.embeddingModel;
        MPD_HOST = "127.0.0.1"; # no MPD on the server (yet): mpc calls fail soft by design
      };
      # (spelled EnvironmentFile= like the systemd directive; the freeform
      # converter silently DROPS unknown camelCase keys - my earlier
      # `environmentFiles` rendered no directive at all and the glue came up
      # keyless; measured 2026-12-19)
      serviceConfig.EnvironmentFile = [
        config.MODULES.services.omniroute.keys.${cfg.keyName}.envFilePath
        config.sops.templates."music-glue.env".path
      ];
    };

    # The gateway credential (audit #7), declared HERE so one host `enable`
    # line mints + scopes it to exactly the two models the glue may dial with.
    # envVar LLM_API_KEY: the dotenv twin lands in the glue's environmentFiles
    # and the glue reads exactly that name (config fallback chain EMBEDDINGS_API_KEY
    # -> LLM_API_KEY, lyrics.py).
    MODULES.services.omniroute.keys.${cfg.keyName} = {
      models = [cfg.llmModel cfg.embeddingModel];
      envVar = "LLM_API_KEY";
    };

    systemd.services.music-users = {
      description = "Create/verify the declarative navidrome accounts (${cfg.adminUser}, ${cfg.tuiUser}, ${cfg.agentUser})";
      wantedBy = ["multi-user.target"];
      after = ["navidrome.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = usersBootstrap;
        # NO Restart= on purpose (measured 2026-12-19 deploy): a failing oneshot
        # with Restart keeps its queued start job alive, and the activation
        # transaction waits on it until deploy-rs kills the switch - a first-run
        # bootstrap bug once wedged the WHOLE hp switch. The script's own waits
        # cover cold-boot races; a real failure stays visible as a failed unit
        # and heals on the next switch (the script is idempotent).
      };
    };

    # --- harness feeds -------------------------------------------------------------
    # omp: the managed-mcp.json feed (omp-mcp-merge deep-merges; user servers survive).
    MODULES.services.omp.mcp.servers = mkIf (cfg.ompUsers != []) {
      music-glue = {
        type = "http";
        url = "http://127.0.0.1:${toString config.PORTS.musicGlue}/mcp";
        timeout = 120000; # a fetch_track rides a yt-dlp download: minutes, not ms
      };
    };

    services.hermes-agent.mcpServers = mkIf (cfg.hermesFeed && config.MODULES.services.hermes-agent.enable) {
      music-glue = {
        url = "http://127.0.0.1:${toString config.PORTS.musicGlue}/mcp";
      };
    };

    # hermes-agent's egress filter (hermesFeed): the MCP URL above is
    # unreachable without this (the vault-search precedent). Navidrome's port
    # too (agent report 2026-12-20): the CLI/terminal side of the agent dials
    # the Subsonic API directly (ostui-style debugging, curl checks), and it
    # died REJECT until listed.
    MODULES.services.hermes-agent.extraAllowedLoopbackPorts = mkIf (cfg.hermesFeed && config.MODULES.services.hermes-agent.enable) [
      config.PORTS.musicGlue
      config.PORTS.navidrome
    ];

    # The library-editing half inside the sandbox: the shared root becomes
    # <stateDir>/music for the gateway unit (BindPaths = rw), writable by the
    # group bits (the header's doctrine), visible to the agent at the same path
    # its own terminal's $HOME-relative reads use.
    MODULES.services.hermes-agent.extraSandboxBinds = mkIf (cfg.hermesFeed && config.MODULES.services.hermes-agent.enable) [
      "${cfg.musicRoot}:${config.services.hermes-agent.stateDir}/music"
    ];
    # mkAfter: vault-search's zotero line writes the SAME list leaf with a plain
    # definition - without ordered concat the later merge would fail (duplicate
    # definition) or, worst case, replace it and drop a group.
    systemd.services.hermes-agent.serviceConfig.SupplementaryGroups = mkIf (cfg.hermesFeed && config.MODULES.services.hermes-agent.enable) (lib.mkAfter ["music"]);

    # --- the tailnet face ----------------------------------------------------------
    MODULES.networking.traefik.services = mkIf cfg.exposeTailnet {
      navidrome = "http://127.0.0.1:${toString config.PORTS.navidrome}";
    };
    # Prometheus metrics ride the app's OWN listener (no separate bind), so the
    # navidrome.hp router would otherwise hand /metrics + version info to every
    # tailnet browser (measured 2026-12-20: 200 through Traefik). The Prometheus
    # scrape dials LOOPBACK, so a higher-priority deny router on exactly that
    # path costs nothing and closes the face (the funnel-*-funnel-denied
    # pattern; a password on the endpoint would only move the secret around).
    services.traefik.dynamicConfigOptions.http.routers.navidrome-metrics-denied = mkIf cfg.exposeTailnet {
      rule = "Host(`${traefik.hostOf "navidrome"}`) && Path(`/metrics`)";
      entryPoints = ["websecure"];
      service = "noop@internal";
      # Traefik's default priority is the rule's LENGTH (the plain
      # Host(`navidrome.hp`) router sits at ~19; a priority=2 here LOST to it -
      # measured 2026-12-20). Well above any Host rule this app can grow.
      priority = 100;
      tls.certResolver = "stepca";
    };
  };
}
