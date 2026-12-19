# vault-search: semantic (embedding) search over the fleet's Obsidian notes
# vault (owner ask 2026-12-12). Per-device plugin indexes were rejected: every
# candidate plugin re-embeds the vault per device (laptop + phone each needing
# an embed endpoint). The vault IS the syncthing notes share (hermes-agent.nix),
# so ONE indexer on hp embeds each changed chunk ONCE through the local
# OmniRoute gateway into sqlite (incremental; the model stamp in meta rebuilds
# all when the catalog model changes) and a loopback MCP + REST daemon
# (:PORTS.vaultSearch) serves that single index to omp, Hermes, and - the only
# remote face - Traefik at https://vault-search.<domain>.
#
# Auth: loopback is token-free (both harness feeds live on hp's loopback; the
# mcp-perplexity gate exists because ITS clients are off-host - ours are not).
# Anything through Traefik carries X-Forwarded-For and must present
# X-Vault-Token == the sops token (vault-search/token); the daemon binds
# 127.0.0.1, so XFF cannot be forged around Traefik, and VS_REQUIRE_TOKEN=1
# fails an unseeded token CLOSED.
#
# Service graph: NO new edge - every dial is loopback or Traefik's builtin
# `https-tailnet` edge, so no SG-DRIFT entry in either role.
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

  # The Obsidian client plugin: Obsidian loads exactly main.js + manifest.json
  # from <vault>/.obsidian/plugins/<id>/. Staged through the /etc mount doctrine
  # (a unit source naming a bare /nix/store path is not realized by the toplevel;
  # /etc is - the agent-documents office_mcp.py precedent).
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

  # The minted gateway key is root-only (keysDir 0700, audit #7); each unit
  # copies it into the shared StateDirectory. VS_KEY_RETRIES bounds the wait
  # for the omniroute seed unit's first mint.
  keyCopy = pkgs.writeShellScript "vault-search-gateway-key" ''
    set -u
    for _ in $(seq 1 "''${VS_KEY_RETRIES:-60}"); do
      [ -s ${config.MODULES.services.omniroute.keys.${cfg.keyName}.filePath} ] && break
      sleep 2
    done
    # || true: a serve daemon with no key yet still answers /health and reports
    # the key error per query; the switch must not wait on a broken gateway.
    # flock: both units' preStart write the SAME copy; the lock keeps a torn
    # read (which would look like a 401) impossible.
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
      # "Instruct: <task>\nQuery: <q>" prefix. The task is passed bare (the
      # daemon composes the prefix) - a real newline is not portable in a
      # systemd Environment= line.
      VS_QUERY_TASK = "Retrieve relevant passages from the notes vault";
    }
    // lib.optionalAttrs zotero.receive {
      VS_ZOTERO_ROOT = zoteroMirror;
    };

  # The ONE host that runs the server (the amp.nix/mcpPerplexity cross-host
  # derivation); lazy, so a client that sets client.url never forces it.
  serverHost = builtins.head (
    builtins.attrValues (
      lib.filterAttrs (
        _: hc: (hc.config.MODULES.services.vaultSearch.enable or false) && (hc.config.MODULES.services.vaultSearch.exposeTailnet or false)
      )
      nixosConfigurations
    )
  );

  # The fleet server's Traefik route for clients; the Obsidian plugin dials the
  # /mcp-less REST twin.
  serverUrl = serverHost.config.MODULES.networking.traefik.urlOf "vault-search" + "/mcp";
  serverBaseUrl = serverHost.config.MODULES.networking.traefik.urlOf "vault-search";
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
      semantic embedding search over the notes vault: a timer-driven indexer
      embeds changed markdown chunks through the local OmniRoute gateway into a
      sqlite index, and a loopback MCP + REST daemon serves it to the harness
      feeds and (with exposeTailnet) to tailnet clients carrying the sops gate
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
        dashboard row). The module declares the row itself.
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
        Obsidian's per-device state; the attachment tree (binary blobs, text
        extraction out of scope); and logseq's `bak` history (stale duplicates
        would split the top-k).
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
        <vault>/.obsidian/plugins/vault-search/, jq-merges "vault-search" into
        community-plugins.json and seeds data.json (server URL + gate token
        from the sops mount). Files land owned as the vault's stat'd
        owner:group, mode 0664; on hp that is the syncthing share, so the
        plugin reaches the phone too (its .obsidian syncs - hosts/hp's
        ignorePatterns). A device whose .obsidian is syncthing-ignored
        (legion5) names its own vault path here. Missing vault dirs are a
        logged skip, retried at the next switch/boot.
      '';
    };

    client = {
      users = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["akos"];
        description = ''
          LOCAL omp users to connect to the fleet's vault-search server: an
          activation unit merges a server entry (URL = `client.url`, header
          token from the sops mount) into each user's ~/.omp/agent/mcp.json,
          root-side so the token never enters the Nix store (omp sends header
          values verbatim - no env indirection). Requires the token sops
          secret here; does NOT imply `enable`.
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
        MODULES.services.omp.mcp. Loopback URL, token-free, so no secret enters
        the world-readable /etc JSON. Empty = no omp feed.
      '';
    };

    hermesFeed = mkOption {
      type = types.bool;
      default = config.MODULES.services.hermes-agent.enable or false;
      defaultText = literalExpression "MODULES.services.hermes-agent.enable";
      description = ''
        Register the loopback MCP server with this host's Hermes
        (services.hermes-agent.mcpServers) and add PORTS.vaultSearch to the
        unit's loopback egress allowlist (hermes-agent's firewall rejects
        unlisted loopback dials; the trilium precedent).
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

      # Kick the first pass at activation instead of waiting out the boot timer.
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
          # Short key wait: with no db AND no key the daemon still serves and
          # reports honestly.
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
            # The public landing card's only outbound link (vault_search.py's
            # VS_HOMEPAGE_URL).
            VS_HOMEPAGE_URL =
              if config.MODULES.services.homepage.enable or false
              then config.MODULES.networking.traefik.urlOf "homepage"
              else "";
            # FastMCP's DNS-rebinding guard checks the Host header on /mcp; the
            # tailnet face arrives with the Traefik service hostname.
            VS_ALLOWED_HOSTS = config.MODULES.networking.traefik.hostOf "vault-search";
            # The route is live, so an unloaded gate token must KILL the daemon
            # (vault_search.py's closed-fail), not leave it serving token-free.
            VS_REQUIRE_TOKEN = "1";
          };
      };

      # --- harness feeds ------------------------------------------------------------
      # omp: the managed-mcp.json feed (omp-mcp-merge deep-merges; user servers survive).
      MODULES.services.omp.mcp.servers = mkIf (cfg.ompUsers != []) {
        vault-search = {
          type = "http";
          url = "http://127.0.0.1:${toString config.PORTS.vaultSearch}/mcp";
          timeout = 60000; # a query embeds itself: one gateway round trip
        };
      };

      # Hermes: the fork's remote-MCP dialect (the mcpServers.matrix-reader url
      # pattern).
      services.hermes-agent.mcpServers = mkIf cfg.hermesFeed {
        vault-search = {
          url = "http://127.0.0.1:${toString config.PORTS.vaultSearch}/mcp";
        };
      };

      # hermes-agent's egress filter (see hermesFeed): the MCP URL above is
      # unreachable without this.
      MODULES.services.hermes-agent.extraAllowedLoopbackPorts = mkIf cfg.hermesFeed [
        config.PORTS.vaultSearch
      ];

      # --- the tailnet face ---------------------------------------------------------
      MODULES.networking.traefik.services = mkIf cfg.exposeTailnet {
        vault-search = "http://127.0.0.1:${toString config.PORTS.vaultSearch}";
      };
    })

    # -------------------------------------------------------- Obsidian plugin ----
    # Its OWN branch, not inside `enable`: a client host (legion5) installs the
    # plugin into its local vault without running the indexer/daemon. The gate
    # token rides the SHARE by design on hp (the phone's Obsidian needs its own
    # copy - .obsidian syncs there deliberately per hosts/hp's ignorePatterns);
    # on a syncthing-ignored device the files are simply local.
    # NOTE (measured on the 1.15.1 bundle): community-plugins.json is the
    # enable-list, but the plugin manager only LOADS it when the vault's
    # restricted mode is off, and that flag lives in Electron localStorage
    # ("enable-plugin-<vaultId>", outside the vault) - Nix cannot seed it.
    # The owner turns restricted mode off once per device per vault.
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
        # A plugin-bytes change moves neither the /etc path nor the unit
        # script, so the RemainAfterExit oneshot would sit out the switch
        # (measured 2026-12-12: vault copy stale until restarted by hand) -
        # the mount itself is the trigger.
        restartTriggers = [obsidianPluginFiles];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          tok="$(cat ${config.sops.secrets."vault-search-token".path})"
          # The FLEET server's route (a host that IS the server derives its own).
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
                # data.json: re-assert only baseUrl+token (user settings survive).
                # 0660 - the token lives here, and .obsidian is group hermes on the share.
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
    # The mcp-perplexity client doctrine: root-side merge of the entry + token
    # into each user's ~/.omp/agent/mcp.json, never through /etc (world-readable
    # + attic-cached; the token would enter the Nix store, which audit #7 forbids).
    (mkIf (cfg.client.users != []) {
      sops.secrets."vault-search-token" = {
        key = cfg.tokenSecret;
        mode = "0400";
        restartUnits = ["vault-search-client-merge.service"];
      };

      systemd.services."vault-search-client-merge" = {
        description = "Merge the fleet vault-search MCP server into omp users' mcp.json";
        wantedBy = ["multi-user.target"];
        # Every installer of ~/.omp/agent/mcp.json is a read-modify-write on
        # ONE file (the legion5 "cannot change ownership" activation race of
        # 2026-11-15) - serialized on purpose; ordering after a unit that does
        # not exist here is a systemd no-op.
        after = [
          "local-fs.target"
          "systemd-tmpfiles-setup.service"
          "omp-mcp-merge.service"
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
