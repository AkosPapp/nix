# vault-search: semantic (embedding) search over the fleet's Obsidian notes vault
# (owner ask 2026-12-12). The plugin route was rejected on the facts: Obsidian's
# own search is text-only, Copilot's embedding features drifted behind paid tiers,
# and every candidate plugin re-indexes the vault PER DEVICE (laptop + phone each
# needing their own embed endpoint). The doctrine instead: the vault IS the
# syncthing notes share (hermes-agent.nix notes), hp already lands every device's
# edits at /var/lib/notes, so ONE indexer on hp embeds each changed chunk ONCE
# through this host's OmniRoute (futurelab/qwen3-embedding-4b - the same model
# mnemopi embeds session memory with), and every client searches that single index.
#
# Chain (the mcp-perplexity daemon shape):
#   vault-search-index.service  oneshot: walk share -> heading-aware chunk ->
#                    gateway /v1/embeddings -> sqlite (incremental: unchanged
#                    files are one stat(); the model stamp in meta rebuilds all
#                    when the catalog model changes).
#   vault-search-index.timer    every VS_INDEX_INTERVAL (syncthing churn is
#                    cheap to re-walk; a real edit re-embeds only its file).
#   vault-search.service        loopback :PORTS.vaultSearch streamable-HTTP MCP
#                    (/mcp, tool vault_search) + REST twin (POST /search) +
#                    GET /health; query embedded with the Qwen3 instruct prefix,
#                    cosine top-k over the in-memory matrix (reloaded on db
#                    mtime - re-indexing never restarts the daemon).
#       <- omp on hp        (MODULES.services.omp.mcp feed, managed mcp.json)
#       <- Hermes on hp     (services.hermes-agent.mcpServers url entry)
#       <- https://vault-search.<domain> via Traefik (the ONLY remote face;
#          tailnet clients carry the sops gate token)
#
# Auth: direct loopback is token-free (both harness feeds live on hp's loopback;
# the mcp-perplexity gate exists because ITS clients are off-host - ours are not).
# Anything arriving through Traefik carries X-Forwarded-For and must present
# X-Vault-Token == the shared sops token (sops vault-search/token). The daemon
# binds 127.0.0.1, so there is no tailnet path around Traefik in which to forge
# the XFF, and VS_REQUIRE_TOKEN=1 makes an unseeded/empty token fail the daemon
# CLOSED instead of leaving the route open.
#
# Service graph: NO new edge (the mcp-perplexity conclusion): the daemon never
# leaves loopback - the gateway embedding dial is 127.0.0.1:PORTS.omniroute,
# Traefik's proxy hop is loopback (exempt from the iifname-gated chains), and
# tailnet clients dial Traefik's 443, which is the builtin `https-tailnet` edge,
# not this port. No SG-DRIFT entry in either role.
{
  config,
  lib,
  pkgs,
  nixosConfigurations,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkMerge mkOption types literalExpression;

  cfg = config.MODULES.services.vaultSearch;

  # mcp_1 (1.29), NOT the top-level mcp: stable 26.11's mcp 2.3.0 removed
  # mcp.server.fastmcp (the same ABI pin and reasoning as
  # modules/services/mcp-perplexity.nix). numpy is the daemon's cosine matrix.
  pythonEnv = pkgs.python3.withPackages (ps: [
    ps.mcp_1
    ps.uvicorn
    ps.numpy
  ]);

  script = "${./vault-search}/vault_search.py";
  zotero = cfg.zotero;
  zoteroShare = "/research/zotero-snapshot";
  zoteroMirror = "/var/lib/zotero-library";
  zoteroClientSnapshot = "${toString zotero.libraryDir}/.fleet-export";
  zoteroPlugin = pkgs.runCommand "zotero-ai-search.xpi" {nativeBuildInputs = [pkgs.zip];} ''
    cd ${./vault-search/zotero}
    zip -qr "$out" bootstrap.js manifest.json locale
  '';
  zoteroServer = lib.findFirst (h: h.config.MODULES.services.vaultSearch.zotero.receive) null (builtins.attrValues nixosConfigurations);

  # The Obsidian client plugin (obsidian/main.js + manifest.json): plain
  # CommonJS, no build step - Obsidian loads exactly these two files from
  # <vault>/.obsidian/plugins/<id>/. Staged through the /etc mount doctrine
  # (agent-documents' office_mcp.py precedent): a tmpfiles/unit source naming a
  # bare /nix/store path is not realized by the toplevel; /etc is.
  obsidianPluginFiles = pkgs.linkFarm "vault-search-obsidian" [
    {
      name = "manifest.json";
      path = ./vault-search/obsidian/manifest.json;
    }
    {
      name = "main.js";
      path = ./vault-search/obsidian/main.js;
    }
  ];

  # The minted gateway key is root-only (keysDir 0700, audit #7), so each unit
  # gets it copied into the SHARED StateDirectory by the same root-side script;
  # VS_KEY_RETRIES bounds how long the unit waits for the omniroute seed unit's
  # first mint (a fresh host indexes ~2 min after boot either way - the timer).
  keyCopy = pkgs.writeShellScript "vault-search-gateway-key" ''
    set -u
    for _ in $(seq 1 "''${VS_KEY_RETRIES:-60}"); do
      [ -s ${config.MODULES.services.omniroute.keys.${cfg.keyName}.filePath} ] && break
      sleep 2
    done
    # || true: a serve daemon with no key yet still answers /health and reports
    # the key error per query; the switch must not wait on a broken gateway.
    # flock: both units' preStart write the SAME copy; a torn read would look
    # like a 401 forever (the daemon re-reads per embed, so it would survive a
    # later rewrite, but the lock keeps the window at zero).
    ${pkgs.util-linux}/bin/flock /var/lib/vault-search/.keylock \
      install -m 0600 -o vault-search -g vault-search \
      ${config.MODULES.services.omniroute.keys.${cfg.keyName}.filePath} \
      /var/lib/vault-search/gateway.key || true
  '';

  commonEnv =
    {
      VS_DB = "/var/lib/vault-search/index.db";
      VS_ROOT = cfg.vaultDir;
      VS_UPSTREAM = "http://127.0.0.1:${toString config.PORTS.omniroute}/v1";
      VS_KEY_FILE = "/var/lib/vault-search/gateway.key";
      VS_MODEL = cfg.model;
      VS_PORT = toString config.PORTS.vaultSearch;
      VS_CHUNK_MAX_CHARS = toString cfg.chunkMaxChars;
      VS_EMBED_BATCH = toString cfg.embedBatch;
      VS_SKIP_DIRS = lib.concatStringsSep ":" cfg.skipDirs;
      # Qwen3-Embedding is asymmetric: passages embed bare, queries ride the
      # "Instruct: <task>\nQuery: <q>" prefix (omp.nix's mnemopi block names the
      # task for memories; this is the vault-task twin). The task is passed bare -
      # the daemon composes the prefix - because a real newline in a systemd
      # Environment= line is not portable.
      VS_QUERY_TASK = "Retrieve relevant passages from the notes vault";
    }
    // lib.optionalAttrs zotero.receive {
      VS_ZOTERO_ROOT = zoteroMirror;
    };

  # The fleet server's URL for client hosts: the Traefik route of the ONE host
  # that runs the service (the amp.nix/mcpPerplexity cross-host derivation).
  # Lazy: only forced when a client host leaves client.url unset.
  serverUrl = builtins.head (
    map (
      hc:
        hc.config.MODULES.networking.traefik.urlOf "vault-search" + "/mcp"
    ) (
      builtins.attrValues (
        lib.filterAttrs (
          _: hc: (hc.config.MODULES.services.vaultSearch.enable or false) && (hc.config.MODULES.services.vaultSearch.exposeTailnet or false)
        )
        nixosConfigurations
      )
    )
  );

  # Same route without the /mcp suffix: the Obsidian plugin dials REST /search
  # (serverBaseUrl derives the fleet route for CLIENT hosts too - the plugin
  # feed must not force the local Traefik options on a client box).
  serverBaseUrl = builtins.head (
    map (hc: hc.config.MODULES.networking.traefik.urlOf "vault-search") (
      builtins.attrValues (
        lib.filterAttrs (
          _: hc: (hc.config.MODULES.services.vaultSearch.enable or false) && (hc.config.MODULES.services.vaultSearch.exposeTailnet or false)
        )
        nixosConfigurations
      )
    )
  );
in {
  options.MODULES.services.vaultSearch.zotero = {
    receive = mkEnableOption "Zotero semantic search over a private synced snapshot";
    export = mkEnableOption "periodic Zotero metadata and attachment export to the search host";
    libraryDir = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Local Zotero data directory used by the Syncthing account.";
    };
  };

  options.MODULES.services.vaultSearch = {
    enable = mkEnableOption ''
      semantic embedding search over the notes vault: a timer-driven indexer on
      this host embeds changed markdown chunks through the local OmniRoute
      gateway into a local sqlite index, and a loopback MCP + REST daemon serves
      it to the harness feeds (omp, Hermes) and, through Traefik as
      https://vault-search.<domain>, to tailnet clients carrying the sops gate
      token. Requires MODULES.services.omniroute on this host.
    '';

    vaultDir = mkOption {
      type = types.str;
      default = config.MODULES.services.hermes-agent.notes.shareDir;
      defaultText = literalExpression "MODULES.services.hermes-agent.notes.shareDir";
      description = "The vault the indexer walks - the syncthing notes share by default (Rule 2: the path is hermes-agent's fact, restated nowhere here).";
    };

    model = mkOption {
      type = types.str;
      default = "futurelab/qwen3-embedding-4b";
      description = ''
        The gateway embedding model. Its facts (window, cost) live in
        MODULES.services.modelCatalog (AGENTS.md Rule 2); the value doubles as
        the index's stamp - changing it rebuilds the db once (the indexer
        detects the stamp and wipes).
      '';
    };

    tokenSecret = mkOption {
      type = types.str;
      default = "vault-search/token";
      description = "sops key holding the X-Vault-Token gate value (only Traefik-facing clients need it).";
    };

    keyName = mkOption {
      type = types.str;
      default = "vaultSearch";
      description = ''
        The MODULES.services.omniroute.keys entry this service calls the gateway
        with (audit #7: nix-minted, scoped to `model`, revocable as one
        dashboard row). The module declares the row itself - one host `enable`
        line is the whole duty.
      '';
    };

    indexInterval = mkOption {
      type = types.str;
      default = "15min";
      example = "hourly";
      description = "systemd OnUnitActiveSec for the re-index timer; an unchanged vault pass costs one stat walk.";
    };

    chunkMaxChars = mkOption {
      type = types.ints.positive;
      default = 1600;
      description = ''
        Heading-aware chunk packing limit in characters (~400 tokens). Qwen3's
        embedding window is far larger; this limit is a RECALL knob - snippets
        this size keep a hit readable and the line offsets exact.
      '';
    };

    embedBatch = mkOption {
      type = types.ints.positive;
      default = 16;
      description = "Chunks per /embeddings request; the first full pass (~600 notes) is a few dozen requests, bounded in memory by this.";
    };

    skipDirs = mkOption {
      type = types.listOf types.str;
      default = [".obsidian" "attachments" "bak"];
      example = [".obsidian"];
      description = ''
        Directory NAMES pruned anywhere in the vault tree. The defaults:
        Obsidian's per-device state (config churn, not notes); the attachment
        tree (Obsidian's binary blobs - text extraction is out of scope here);
        and logseq's `bak` history (stale duplicates of every edited note would
        split the top-k between a note and its own tombstones).
      '';
    };

    exposeTailnet = mkOption {
      type = types.bool;
      default = config.MODULES.networking.traefik.enable or false;
      defaultText = literalExpression "config.MODULES.networking.traefik.enable";
      description = ''
        Publish https://vault-search.<domain> through Traefik (the tailnet face
        + the gate token). Off where there is no Traefik; the loopback MCP feeds
        work either way.
      '';
    };

    obsidianVaults = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["/var/lib/notes"];
      description = ''
        Vault directories to install the Obsidian client plugin into: a
        root-side activation unit copies /etc/vault-search-obsidian/* into
        <vault>/.obsidian/plugins/vault-search/, adds "vault-search" to that
        vault's community-plugins.json (jq merge - hand-managed entries
        survive) and seeds data.json (server URL + gate token from the sops
        mount) so the plugin works with zero manual config. Files land owned
        as the vault's existing owner:group (stat'd, never hardcoded), mode
        0664; on hp that is the syncthing share, so the plugin reaches
        hermes-desktop's Obsidian and - through the share's synced .obsidian
        (hosts/hp's ignorePatterns) - the phone too. A device whose .obsidian
        is syncthing-ignored (legion5) names its own vault path here instead.
        Missing vault dirs (fresh host, folder not landed yet) are a logged
        skip, retried at the next switch/boot.
      '';
    };

    client = {
      users = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["akos"];
        description = ''
          LOCAL omp users to connect to the fleet's vault-search server (the
          gateway host runs the server; a client host like legion5 points at
          it): an activation unit merges a vault-search server entry (URL =
          `client.url`, header token from the sops mount) into each user's
          ~/.omp/agent/mcp.json - root-side, the token never enters the Nix
          store (the mcp-perplexity client doctrine: omp sends header values
          verbatim, so there is no env-indirection option). Requires the token
          sops secret on this host. Does NOT imply `enable` (no indexer, no
          daemon, no gateway assertion here).
        '';
      };

      url = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "https://vault-search.hp/mcp";
        defaultText = literalExpression "the gateway host's vault-search Traefik route (derived through nixosConfigurations)";
        description = "The server URL (client hosts; derived from the host that runs the service).";
      };
    };

    ompUsers = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["root"];
      description = ''
        LOCAL omp users to wire the vault_search MCP server for, via
        MODULES.services.omp.mcp (the managed mcp.json feed). Loopback URL,
        token-free by the daemon's loopback rule, so no secret enters the
        world-readable /etc JSON. Empty = no omp feed.
      '';
    };

    hermesFeed = mkOption {
      type = types.bool;
      default = config.MODULES.services.hermes-agent.enable or false;
      defaultText = literalExpression "MODULES.services.hermes-agent.enable";
      description = ''
        Register the loopback MCP server with this host's Hermes
        (services.hermes-agent.mcpServers, the matrix-reader url pattern) and
        add PORTS.vaultSearch to the unit's loopback egress allowlist
        (extraAllowedLoopbackPorts - hermes-agent's own firewall rejects loopback
        dials not listed there; the trilium precedent).
      '';
    };

    pythonEnv = mkOption {
      type = types.package;
      default = pythonEnv;
      defaultText = "python3.withPackages (mcp_1 + uvicorn + numpy)";
      description = "The daemon + indexer interpreter env.";
    };
  };

  config = mkMerge [
    (mkIf zotero.export {
      assertions = [
        {
          assertion = zotero.libraryDir != null;
          message = "Zotero export requires a local libraryDir.";
        }
      ];
      MODULES.services.syncthing.shares = [
        {
          path = zoteroShare;
          override_path = zoteroClientSnapshot;
          type = "sendonly";
          ignorePerms = true;
          ignorePatterns = [".snapshot-*"];
        }
      ];
      systemd.tmpfiles.rules = [
        "d ${zoteroClientSnapshot} 0700 ${config.services.syncthing.user} ${config.services.syncthing.group} - -"
        "d ${zoteroClientSnapshot}/.stfolder 0700 ${config.services.syncthing.user} ${config.services.syncthing.group} - -"
      ];
      sops.secrets."vault-search-token".key = cfg.tokenSecret;
      sops.templates."zotero-ai-search-token" = {
        content = config.sops.placeholder."vault-search-token";
        owner = config.services.syncthing.user;
        mode = "0400";
      };
      environment.etc."zotero-ai-search-url".text = "https://${zoteroServer.config.networking.fqdn}/zotero/search\n";
      environment.etc."zotero-ai-search-token-path".text = config.sops.templates."zotero-ai-search-token".path;
      environment.etc."zotero-ai-search.xpi".source = zoteroPlugin;
      systemd.services.zotero-library-export = {
        description = "Export a read-only snapshot of the Zotero library";
        serviceConfig = {
          Type = "oneshot";
          User = config.services.syncthing.user;
          UMask = "0077";
          ExecStart = "${pkgs.python3}/bin/python3 ${./vault-search/zotero_export.py} ${lib.escapeShellArg zotero.libraryDir} ${lib.escapeShellArg zoteroClientSnapshot}";
          NoNewPrivileges = true;
        };
      };
      systemd.timers.zotero-library-export = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitInactiveSec = "5min";
        };
      };
    })
    (mkIf zotero.receive {
      assertions = [
        {
          assertion = cfg.enable && cfg.exposeTailnet && config.MODULES.services.sftpgo.tailnetWebdav.enable;
          message = "Zotero search requires vaultSearch and the private Tailscale certificate resolver from tailnetWebdav.";
        }
      ];
      users.groups.zotero-library = {};
      users.users.vault-search.extraGroups = ["zotero-library"];
      MODULES.services.syncthing.shares = [
        {
          path = zoteroShare;
          override_path = zoteroMirror;
          type = "receiveonly";
          ignorePerms = true;
        }
      ];
      systemd.tmpfiles.rules = [
        "d ${zoteroMirror} 2750 ${config.services.syncthing.user} zotero-library - -"
        "d ${zoteroMirror}/.stfolder 2750 ${config.services.syncthing.user} zotero-library - -"
      ];
      systemd.services.vault-search-index.path = [pkgs.poppler-utils];
      systemd.services.vault-search.environment.VS_ZOTERO_ATTACHMENT_ROOT = mkIf cfg.hermesFeed "${config.services.hermes-agent.stateDir}/zotero-library";
      systemd.services.hermes-agent.serviceConfig = mkIf cfg.hermesFeed {
        BindReadOnlyPaths = ["${zoteroMirror}:${config.services.hermes-agent.stateDir}/zotero-library"];
        SupplementaryGroups = ["zotero-library"];
      };
      systemd.services.hermes-backend.serviceConfig = mkIf cfg.hermesFeed {
        BindReadOnlyPaths = ["${zoteroMirror}:${config.services.hermes-agent.stateDir}/zotero-library"];
        SupplementaryGroups = ["zotero-library"];
      };
      services.traefik.dynamicConfigOptions.http = {
        middlewares.zotero-search-vpn.ipAllowList.sourceRange = ["100.64.0.0/10" "fd7a:115c:a1e0::/48"];
        routers.zotero-search = {
          rule = "Host(`${config.networking.fqdn}`) && Path(`/zotero/search`)";
          entryPoints = ["websecure"];
          tls.certResolver = "tailscale";
          middlewares = ["zotero-search-vpn"];
          service = "vault-search";
        };
      };
    })
    # ---------------------------------------------------------------- server ----
    (mkIf cfg.enable {
      assertions = [
        {
          assertion = config.MODULES.services.omniroute.enable;
          message = "MODULES.services.vaultSearch embeds through this host's OmniRoute gateway - enable MODULES.services.omniroute (or run the service on the gateway host, hp).";
        }
        {
          assertion = config.MODULES.services.modelCatalog.lookup cfg.model != {};
          message = "MODULES.services.vaultSearch.model = \"${cfg.model}\" is not in MODULES.services.modelCatalog - its facts would exist nowhere (AGENTS.md Rule 2): add the row or name a listed model.";
        }
        {
          assertion = !cfg.exposeTailnet || config.MODULES.networking.traefik.enable;
          message = "MODULES.services.vaultSearch.exposeTailnet needs MODULES.networking.traefik.enable - the route is the daemon's only remote face.";
        }
      ];

      # The gateway credential (audit #7), declared HERE so one host `enable`
      # line mints + scopes it to exactly the embedding model.
      MODULES.services.omniroute.keys.${cfg.keyName} = {
        models = [cfg.model];
      };

      users.users.vault-search = {
        isSystemUser = true;
        group = "vault-search";
      };
      users.groups.vault-search = {};

      sops.secrets."vault-search-token" = {
        key = cfg.tokenSecret;
        owner = "vault-search";
        group = "vault-search";
        mode = "0400";
        restartUnits = ["vault-search.service"];
      };

      # The vault is world-readable by the notes doctrine (hermes-agent.nix: 2775
      # so user-namespace agents see it); the service user reads the share
      # directly - no bind, no widening. The gateway key leg is root-side (above).
      systemd.services.vault-search-index = {
        description = "Embed changed vault notes into the vault-search index (via OmniRoute)";
        after = [
          "network.target"
          "omniroute.service"
          "omniroute-seed-providers.service"
          "syncthing.service"
          "syncthing@akos.service"
        ];
        serviceConfig = {
          Type = "oneshot";
          User = "vault-search";
          Group = "vault-search";
          DynamicUser = lib.mkForce false;
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          StateDirectory = "vault-search";
          ExecStartPre = "+${keyCopy}";
          ExecStart = "${cfg.pythonEnv}/bin/python3 ${script} index";
          # The first pass embeds the whole vault; the timer re-runs it
          # incrementally. A killed pass loses only its uncommitted file (sqlite
          # commits per file).
          TimeoutStartSec = "45min";
        };
        environment =
          commonEnv
          // {
            VS_KEY_RETRIES = "60"; # the FIRST mint: wait for omniroute-seed
          };
      };

      systemd.timers.vault-search-index = {
        description = "Re-index the vault-search embedding index periodically";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = cfg.indexInterval;
          RandomizedDelaySec = "1min";
        };
      };

      # Kick the first pass at activation instead of waiting out the boot timer
      # (a fresh enable should be searchable in minutes, not "whenever").
      # --no-block: the oneshot is NOT in this unit's transaction - a 45-minute
      # first pass must never hang multi-user.target.
      systemd.services.vault-search-index-start = {
        description = "Trigger the first vault-search index after activation";
        wantedBy = ["multi-user.target"];
        after = ["vault-search.service"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.systemd}/bin/systemctl start --no-block vault-search-index.service";
        };
      };

      systemd.services.vault-search = {
        description = "Vault semantic-search MCP + REST server (loopback; queries embed via OmniRoute)";
        wantedBy = ["multi-user.target"];
        after = ["network.target" "vault-search-index.service"];
        serviceConfig = {
          ExecStart = "${cfg.pythonEnv}/bin/python3 ${script} serve";
          User = "vault-search";
          Group = "vault-search";
          DynamicUser = lib.mkForce false;
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          StateDirectory = "vault-search";
          # Short key wait: with no db AND no key yet the daemon still serves and
          # reports honestly (the indexer-start pass follows within minutes).
          ExecStartPre = "+${keyCopy}";
          Restart = "on-failure";
          RestartSec = "2s";
        };
        environment =
          commonEnv
          // {
            VS_KEY_RETRIES = "10";
            VS_TOKEN_FILE = "/run/secrets/vault-search-token";
          }
          // lib.optionalAttrs cfg.exposeTailnet {
            # FastMCP's DNS-rebinding guard checks the Host header on /mcp; the
            # tailnet face arrives through Traefik with the service hostname
            # (loopback hosts are the daemon's own default, see vault_search.py).
            VS_ALLOWED_HOSTS = config.MODULES.networking.traefik.hostOf "vault-search";
            # The route is live, so an unloaded gate token must KILL the daemon,
            # not leave it serving token-free (vault_search.py's closed-fail).
            VS_REQUIRE_TOKEN = "1";
          };
      };

      # --- harness feeds ------------------------------------------------------------
      # omp: the managed-mcp.json entry (omp-mcp-merge deep-merges; user servers
      # survive). Plain http URL, loopback, no header secret (the daemon's XFF
      # rule makes loopback token-free).
      MODULES.services.omp.mcp.servers = mkIf (cfg.ompUsers != []) {
        vault-search = {
          type = "http";
          url = "http://127.0.0.1:${toString config.PORTS.vaultSearch}/mcp";
          timeout = 60000; # a query embeds itself: one gateway round trip
        };
      };

      # Hermes: the fork's remote-MCP dialect (the mcpServers.matrix-reader url
      # pattern). No credential rides this entry: loopback is token-free, so
      # nothing new enters $HERMES_HOME/.env and there is nothing to rotate.
      services.hermes-agent.mcpServers = mkIf cfg.hermesFeed {
        vault-search = {
          url = "http://127.0.0.1:${toString config.PORTS.vaultSearch}/mcp";
        };
      };

      # Hermes' egress filter REJECTs loopback dials outside its allowlist (the
      # trilium precedent): the MCP URL above is unreachable without this.
      MODULES.services.hermes-agent.extraAllowedLoopbackPorts = mkIf cfg.hermesFeed [
        config.PORTS.vaultSearch
      ];

      # --- the tailnet face ---------------------------------------------------------
      MODULES.networking.traefik.services = mkIf cfg.exposeTailnet {
        vault-search = "http://127.0.0.1:${toString config.PORTS.vaultSearch}";
      };
    })

    # -------------------------------------------------------- Obsidian plugin ----
    # Its OWN branch, not inside `enable`: a client host (legion5 - the laptop
    # whose Obsidian the owner actually uses) installs the plugin into its local
    # vault without running the indexer/daemon. /etc mount (the office_mcp.py
    # realization doctrine) + a root-side installer per named vault. The token
    # comes from the sops mount; the unit runs as root (no User=). The gate
    # token rides the SHARE by design on hp (the phone's Obsidian needs its own
    # copy; per hosts/hp's ignorePatterns comment .obsidian syncs there
    # deliberately); on a syncthing-ignored device (legion5) the files are
    # simply local.
    # NOTE (measured on the 1.15.1 bundle): community-plugins.json is the
    # enable-list, but the plugin manager only LOADS it when the vault's
    # restricted mode is off, and that flag lives in Electron localStorage
    # ("enable-plugin-<vaultId>", vault-keyed, outside the vault) - Nix cannot
    # honestly seed it. The owner turns restricted mode off once per device per
    # vault; from then on every activation re-asserts plugin files + enable.
    (mkIf (cfg.obsidianVaults != []) {
      sops.secrets."vault-search-token" = {
        key = cfg.tokenSecret;
        mode = "0400";
        restartUnits = ["vault-search-obsidian-install.service"];
      };

      environment.etc."vault-search-obsidian".source = obsidianPluginFiles;

      systemd.services.vault-search-obsidian-install = {
        description = "Install the vault-search Obsidian plugin into the named vaults";
        wantedBy = ["multi-user.target"];
        after = ["systemd-tmpfiles-setup.service" "syncthing.service" "syncthing@akos.service"];
        # The plugin bytes changed but the /etc path and the unit script did
        # NOT - the RemainAfterExit oneshot would sit out the switch and leave
        # every vault on the previous main.js (measured 2026-12-12: the
        # debounce ship activated a new /etc mount while the vault copy stayed
        # from 12:43 until the unit was restarted by hand). The mount itself
        # as trigger: any plugin edit re-runs the installer on the next switch.
        restartTriggers = [obsidianPluginFiles];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          tok="$(cat ${config.sops.secrets."vault-search-token".path})"
          # The FLEET server's route (never this box's localhost on a client;
          # a host with both enable+exposeTailnet IS the server, so the same
          # derivation answers correctly).
          url=${lib.escapeShellArg serverBaseUrl}
          ${lib.concatMapStringsSep "\n" (vault: ''
              # ${vault}
              vd="${vault}/.obsidian"
              if [ ! -d "${vault}" ]; then
                echo "vault-search-obsidian: ${vault} not present yet (syncthing has not landed it) - skipping, next activation retries" >&2
              else
                ${pkgs.coreutils}/bin/mkdir -p "$vd/plugins/vault-search"
                owner=$(${pkgs.coreutils}/bin/stat -c '%U:%G' "${vault}")
                ${pkgs.coreutils}/bin/cp /etc/vault-search-obsidian/manifest.json /etc/vault-search-obsidian/main.js "$vd/plugins/vault-search/"
                # data.json: re-assert ONLY baseUrl+token+topK; a user's own plugin
                # settings (keys added by hand) survive the merge. 0660 - the token
                # lives here, and .obsidian is group hermes on the share.
                cfgf="$vd/plugins/vault-search/data.json"
                tmp="$(mktemp)"
                if [ -s "$cfgf" ] && ${pkgs.jq}/bin/jq -e . "$cfgf" >/dev/null 2>&1; then
                  ${pkgs.jq}/bin/jq -c --arg url "$url" --arg tok "$tok" \
                    '. + {baseUrl:$url, token:$tok}' "$cfgf" >"$tmp"
                else
                  ${pkgs.jq}/bin/jq -nc --arg url "$url" --arg tok "$tok" \
                    '{baseUrl:$url, token:$tok, topK:8}' >"$tmp"
                fi
                ${pkgs.coreutils}/bin/install -m 0660 "$tmp" "$cfgf"
                rm -f "$tmp"
                # community-plugins.json: the enable flip, jq-merged. Obsidian reads
                # it on start; a missing/broken file means "none enabled".
                plist="$vd/community-plugins.json"
                tmp="$(mktemp)"
                if [ -s "$plist" ] && ${pkgs.jq}/bin/jq -e . "$plist" >/dev/null 2>&1; then
                  ${pkgs.jq}/bin/jq -c '. + ["vault-search"] | unique' "$plist" >"$tmp"
                else
                  printf '%s\n' '["vault-search"]' >"$tmp"
                fi
                if ! ${pkgs.coreutils}/bin/cmp -s "$tmp" "$plist" 2>/dev/null; then
                  ${pkgs.coreutils}/bin/install -m 0664 "$tmp" "$plist"
                fi
                rm -f "$tmp"
                ${pkgs.coreutils}/bin/chown -R "$owner" "$vd/plugins/vault-search" "$vd/community-plugins.json" 2>/dev/null || true
                ${pkgs.coreutils}/bin/chmod 0664 "$vd/plugins/vault-search/manifest.json" "$vd/plugins/vault-search/main.js"
                echo "vault-search-obsidian: installed into ${vault} (owner $owner)"
              fi
            '')
            cfg.obsidianVaults}
        '';
      };
    })

    # ---------------------------------------------------------------- client ----
    # A host whose omp talks to the fleet server over the tailnet (legion5):
    # the mcp-perplexity client doctrine - root-side merge of the entry + token
    # into each user's ~/.omp/agent/mcp.json, never through /etc
    # (omp/mcp-managed.json is world-readable + attic-cached; the token would
    # enter the Nix store, which audit #7 forbids).
    (mkIf (cfg.client.users != []) {
      sops.secrets."vault-search-token" = {
        key = cfg.tokenSecret;
        mode = "0400";
        restartUnits = ["vault-search-client-merge.service"];
      };

      systemd.services."vault-search-client-merge" = {
        description = "Merge the fleet vault-search MCP server into omp users' mcp.json";
        wantedBy = ["multi-user.target"];
        # Same serialization as mcp-perplexity-client-merge: every installer of
        # ~/.omp/agent/mcp.json is a read-modify-write on ONE file (the
        # legion5 "cannot change ownership" activation race of 2026-11-15);
        # ordering after a unit that does not exist here is a systemd no-op.
        after = [
          "local-fs.target"
          "systemd-tmpfiles-setup.service"
          "omp-mcp-merge.service"
          # The perplexity client merges the SAME file on the same hosts
          # (legion5); read-modify-write, serialized on purpose - after a unit
          # that does not exist here is a systemd no-op (same doctrine).
          "mcp-perplexity-client-merge.service"
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          tok="$(cat /run/secrets/vault-search-token)"
          # Explicit null test (client.url EXISTS with default null; `or`
          # guards MISSING attrs only - the mcp-perplexity measured trap).
          entry=$(jq -nc --arg url ${
            lib.escapeShellArg (
              if cfg.client.url != null
              then cfg.client.url
              else serverUrl
            )
          } --arg tok "$tok" \
            '{"vault-search":{type:"http",url:$url,headers:{"X-Vault-Token":$tok}}}')
          ${lib.concatMapStringsSep "\n" (
              u: let
                home = config.users.users.${u}.home;
                group = config.users.users.${u}.group;
                target = "${home}/.omp/agent/mcp.json";
              in ''
                # ${u}
                mkdir -p "${home}/.omp/agent"
                chown ${u}:${group} "${home}/.omp" "${home}/.omp/agent"
                chmod 0700 "${home}/.omp" "${home}/.omp/agent"
                tmp="$(mktemp)"
                if [ -s "${target}" ] && jq -e . "${target}" >/dev/null 2>&1; then
                  jq -s '.[0] * {mcpServers: (((.[0].mcpServers // {}) * .[1]))}' \
                    "${target}" <(printf '%s' "$entry") >"$tmp"
                else
                  printf '%s' "$entry" | jq '{mcpServers: .}' >"$tmp"
                fi
                if cmp -s "$tmp" "${target}" 2>/dev/null; then
                  rm -f "$tmp"
                else
                  install -m 0600 -o ${u} -g ${group} "$tmp" "${target}"
                fi
                rm -f "$tmp"
              ''
            )
            cfg.client.users}
        '';
        path = [pkgs.jq];
      };
    })
  ];
}
