{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) concatStringsSep mkEnableOption mkForce mkIf mkOption optionalAttrs types;

  cfg = config.MODULES.services.hermes-agent;
  hermes = config.services.hermes-agent;
  matrix = config.MODULES.services.matrix;
  traefik = config.MODULES.networking.traefik;

  hermesHome = "${hermes.stateDir}/.hermes";

  # The reader runs as its own singleton service (systemd.services.matrix-reader below) and both
  # Hermes units reach it as a URL-based MCP server over loopback. It must be a singleton: the
  # E2EE state is one device per account plus one sqlite crypto store per session, and two
  # processes logging in as the same device invalidate each other and race on that store.
  matrixReader = pkgs.writeShellScriptBin "matrix-reader" ''
    exec ${hermes.package.passthru.hermesVenv}/bin/python3 ${./hermes-agent/matrix-reader.py} "$@"
  '';

  # One-time self-heal of the mkIf-repr leak (see the activation script using
  # it): the fork's activation merge is ADDITIVE, so a webapp block an old
  # generation wrote as {_type,condition,content} survives every later clean
  # deploy - and a settings-only change does not move the restart trigger,
  # leaving the gateway booted on poisoned config forever (measured on hp
  # 2026-12-12). Strips exactly those three keys from the on-disk webapp block;
  # the activation merge re-asserts the clean nix-managed keys immediately
  # after (activation runs the fork's merge before any unit starts).
  stripLegacyWebapp = pkgs.writeShellScriptBin "hermes-webapp-strip-legacy" ''
    exec ${hermes.package.passthru.hermesVenv}/bin/python3 ${./hermes-agent/strip_legacy_webapp.py} "$@"
  '';

  # The sandbox both Hermes units run in - the gateway and the dashboard backend, which share
  # HERMES_HOME and the uid (so the egress filter below covers both too).
  sandbox = {
    # The module sets these looser for its shared-HERMES_HOME mode (interactive users in the
    # hermes group), which isn't used here.
    ProtectHome = mkForce true;
    UMask = mkForce "0077";

    # ProtectSystem=strict (from the module) makes the filesystem read-only; these make the
    # interesting parts of it unreadable too. /var/lib holds every other service's state,
    # some of it world-readable; /run/secrets holds the world-readable copies other modules
    # make for DynamicUser services (homepage's gateway key among them).
    TemporaryFileSystem = ["/var/lib:ro"];
    BindPaths = [hermes.stateDir];
    InaccessiblePaths = ["-/run/secrets.d" "-/run/secrets" "-/run/docker.sock" "-/run/postgresql" "-/srv" "-/mnt" "-/media"];

    PrivateTmp = true;
    PrivateDevices = true;
    PrivateIPC = true;
    NoNewPrivileges = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    ProtectProc = "invisible";
    ProcSubset = "pid";
    RestrictSUIDSGID = true;
    LockPersonality = true;
    RestrictRealtime = true;
    RestrictNamespaces = true;
    # Off on purpose: the dashboard's chat sessions run Hermes' Node TUI, and V8 has to flip
    # its JIT pages executable - with this on, node aborts at startup (SetPermissions, ENOMEM).
    MemoryDenyWriteExecute = false;
    RemoveIPC = true;
    KeyringMode = "private";
    DevicePolicy = "closed";
    CapabilityBoundingSet = "";
    AmbientCapabilities = "";
    # @system-service carries ptrace/clone3 on systemd 262 but NO pkey_* at
    # all (measured hp 2026-12-12: `systemd-analyze syscall-filter` group scan
    # - @pkey exists, pkey_alloc is in no other group). Chromium >= 140 calls
    # pkey_alloc from its allocator at startup and hard-aborts (status=6/ABRT,
    # "NOTREACHED hit. Did not receive ping from zygote child") when seccomp
    # kills it - which is exactly how the agent's browser tool died under this
    # filter (kernel audit: SECCOMP uid=971 syscall=330). The desktop unit
    # (hermes-playwright) already widened for a full Chrome; the gateway needs
    # @pkey too now that the fork's browser tool launches the same binary.
    # Three local memory-protection-key syscalls; no fs/net capability.
    SystemCallFilter = ["@system-service" "@pkey"];
    SystemCallArchitectures = "native";
    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
  };

  # Not 127.0.0.1: the dashboard only turns its login gate on when bound to something other
  # than 127.0.0.1/::1/localhost. 127.0.0.2 is still loopback (only Traefik on this host reaches
  # it) but counts as "not local" to Hermes, so the gate - and the password - are enforced.
  dashboardHost = "127.0.0.2";

  # Loopback ports Hermes (and every command it runs) may connect to; everything else on this
  # host, the tailnet and the LAN is refused - see the firewall block below. OmniRoute, Synapse
  # (its compat splitter when MAS owns the auth, which is where matrix.clientUrl points and
  # /login actually lives), and the Matrix reader MCP server (matrix-reader.service, also on
  # the hermes uid). (The LiteLLM entry left with phase 3, 2026-11-09.)
  allowedLocalPorts =
    [
      config.PORTS.omniroute
      (
        if config.MODULES.services.matrix.mas.enable
        then config.PORTS.matrixCompat
        else config.PORTS.synapse
      )
      config.PORTS.matrixReader
    ]
    ++ cfg.extraAllowedLoopbackPorts;
  privateRanges = ["127.0.0.0/8" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "100.64.0.0/10" "169.254.0.0/16"];

  # Hermes >= the "restart-safe cron" build: every agent cron run is a worker that attaches to the
  # gateway's own loopback API (gateway/run_api.py: bind port 0 = EPHEMERAL, no config knob). The
  # egress filter below REJECTs loopback except the static allowlist, so cron died with
  # "GatewayClientError: Gateway connection failed; no local fallback". Fix: a sub-chain carrying
  # the gateway's CURRENT api port, re-synced by a PATH-TRIGGERED ONEWOT (see the
  # hermes-gateway-api-egress-sync units) whenever the gateway rewrites gateway_state.json, plus a
  # slow timer backstop. It must NOT live in the gateway's ExecStartPost: with Type=simple the
  # start transaction (post included) is bounded by TimeoutStartSec, and a post that waits for a
  # slow gateway boot crash-looped hermes-agent on 2026-10-19.
  # Empty chain = no-op (falls through), so an absent/stale sync only degrades cron.
  gatewayApiEgressChain = "hermes-gateway-api";

  # audit #7 (2026-11-14): refresh the minted gateway key into $HERMES_HOME/.env,
  # root-side, before any reader loads it. Delete-then-append keeps the line
  # unique (the fork rewrites .env from activation inputs at every switch, and
  # its docs warn a secret file must not enter .env twice); a not-yet-minted file
  # is a warning not a failure (the omniroute seed unit mints it in the same
  # switch's start phase; the NEXT run picks it up). This is the restart-fresh
  # channel the fork's .env semantics force: its loader makes .env OVERRIDE the
  # process environment, so a systemd EnvironmentFile= would be masked by the
  # stale activation-time line - rewrite the line instead.
  #
  # The apiKeyFile twin is a DOTENV file: its content is already the full
  # `OMNIROUTE_API_KEY=sk-...` line (keys.<name>.envFilePath, omniroute.nix), so the
  # line is appended VERBATIM. (Incident note, measured on hp 2026-11-26: an earlier
  # version treated the file as a bare key and printf-prefixed it, double-keying the
  # line into `OMNIROUTE_API_KEY=OMNIROUTE_API_KEY=sk-...` -> every omniroute request
  # 401'd ("key_env set but variable empty" / custom rejected the API key); the
  # interactive `hermes` CLI died with it.)
  #
  # It runs at EVERY hermes-agent start (ExecStartPre below) AND after every
  # activation (the refresh service further down). The second hook is load-
  # bearing, not belt-and-braces: the fork's activation rewrites .env from the
  # sops template at each switch, and with apiKeyFile set that template carries
  # no OMNIROUTE line - so any switch that does not restart the unit (a change
  # to anything else in the config silently deletes the key line; measured on
  # hp 2026-11-26 with a two-switch deploy: switch #2 dropped the line, the
  # running gateway degraded, the CLI lost its provider until the next unit
  # start). ExecStartPre alone only heals at the next restart.
  gatewayKeyRefresh = pkgs.writeShellScript "hermes-gateway-key-refresh" ''
    set -u
    envf="${hermesHome}/.env"
    [ -e "$envf" ] || exit 0
    if ! k="$(cat '${cfg.apiKeyFile}' 2>/dev/null)"; then
      echo "hermes-agent: minted gateway key '${cfg.apiKeyFile}' not readable yet - keeping the .env line from the last activation" >&2
      exit 0
    fi
    grep -v '^OMNIROUTE_API_KEY=' "$envf" > "$envf.tmp" || true
    # $k is the dotenv twin's full line ("$(…)" strips trailing newlines; %s\n
    # re-adds exactly one). NEVER re-prefix it - see the incident note above.
    printf '%s\n' "$k" >> "$envf.tmp"
    # Keep the fork's owner/mode (it chowns .env to the service user).
    chmod --reference="$envf" "$envf.tmp" 2>/dev/null || true
    chown --reference="$envf" "$envf.tmp" 2>/dev/null || true
    mv -f "$envf.tmp" "$envf"
  '';
  gatewayApiEgressJump = ''
    # Never -F here: a firewall restart must keep the port the running gateway bound.
    # Only the sync service (fresh bind, fresh port) flushes and refills it.
    iptables -w -N ${gatewayApiEgressChain} 2>/dev/null || true
    iptables -w -C hermes-egress -j ${gatewayApiEgressChain} 2>/dev/null \
      || iptables -w -I hermes-egress 2 -j ${gatewayApiEgressChain}
  '';
  syncGatewayApiEgress = pkgs.writeShellScriptBin "hermes-egress-sync-gateway-api" ''
        set -u
        IPT=${pkgs.iptables}/bin/iptables
        if [ "''${1:-sync}" = "flush" ]; then
          # Gateway stopped: drop the rule so nothing keeps a free api port open for reuse.
          $IPT -w -F ${gatewayApiEgressChain} 2>/dev/null || true
          exit 0
        fi
        # ONE discovery attempt (never wait - this must stay far below any unit timeout). The
        # gateway control socket authenticates by peer-uid, so ROOT is refused by discovery; the
        # probe therefore drops to the hermes uid (setpriv as root cannot fail on setgroups),
        # while iptables itself stays root. Discovery creates nothing. Not ready -> keep the
        # current rule untouched and let the path/timer re-trigger later.
        port=$(${pkgs.coreutils}/bin/env HOME=/tmp HERMES_HOME=${hermesHome} ${pkgs.util-linux}/bin/setpriv --reuid=${hermes.user} --regid=${hermes.user} --clear-groups ${hermes.package.passthru.hermesVenv}/bin/python3 -c '
    import sys
    from hermes_cli.gateway_runtime import discover_gateway_endpoint
    from urllib.parse import urlsplit
    d = discover_gateway_endpoint(sys.argv[1])
    if d.state != "ready":
        sys.exit(1)
    print(urlsplit(d.endpoint.api_origin).port)' ${hermesHome} 2>/dev/null) || port=""
        if [ -z "$port" ]; then
          echo "hermes-egress: gateway api not ready; keeping current rule" >&2
          exit 0
        fi
        cur="$($IPT -w -S ${gatewayApiEgressChain} 2>/dev/null \
          | ${pkgs.gnugrep}/bin/grep -oE -- '--dport [0-9]+' | ${pkgs.gnugrep}/bin/grep -oE '[0-9]+' | ${pkgs.coreutils}/bin/head -1)" || cur=""
        if [ "$cur" = "$port" ]; then exit 0; fi
        $IPT -w -N ${gatewayApiEgressChain} 2>/dev/null || true
        # firewall.service owns the jump; re-add if missing (chain created after firewall start).
        $IPT -w -C hermes-egress -j ${gatewayApiEgressChain} 2>/dev/null \
          || $IPT -w -I hermes-egress 2 -j ${gatewayApiEgressChain} 2>/dev/null || true
        $IPT -w -F ${gatewayApiEgressChain}
        # ACCEPT, not RETURN: RETURN inside a sub-chain only exits back into hermes-egress,
        # where the packet would fall through to the privateRanges REJECT at the bottom.
        $IPT -w -A ${gatewayApiEgressChain} -d 127.0.0.1 -p tcp --dport "$port" -j ACCEPT \
          || echo "hermes-egress: could not allow gateway api port $port" >&2
        exit 0
  '';

  # PDF and JSON tooling for the Hermes agent, its cron jobs, and admin shells. These land on
  # the units' PATH and in systemPackages; the tesseract language list stays pinned because the
  # wrapper's default is *every* language (~1 GB of traineddata).
  #
  # The capability modules that OWN agent-side tools feed theirs through options this module
  # reads (a consumer writing `systemd.services.hermes-agent.path` directly would replace the
  # whole list, and `path =` is already merged exactly once here): agentDocuments' office CLI
  # set (the `python`/`office-python` shims the bundled document skills' probe needs, docx/xlsx/
  # pdfdo/soffice) and hermes-desktop's X tools (xdotool/xclip/scrot = hands on the display).
  # Both are inert while disabled.
  agentTools = with pkgs;
    [
      poppler-utils # pdftotext, pdfimages, pdfinfo (attr renamed from poppler_utils)
      pdfgrep
      jq
      (tesseract.override {enableLanguages = cfg.ocrLanguages;}) # scanned-PDF OCR
      # This nixpkgs' plain ffmpeg is the full build (libx264/x265, freetype/drawtext),
      # verified against the locked flake's derivation - no need for ffmpeg-full here.
      ffmpeg
    ]
    ++ cfg.extraPackages;

  # The notes share bind (see the notes options): the agent's sandbox sees hermes.stateDir and
  # nothing else, so the share has to be bind-mounted into it. "-" = keep the units up when the
  # folder is missing (e.g. syncthing hasn't materialised it yet on a fresh host).
  notes-bind = "-${cfg.notes.shareDir}:${hermes.stateDir}/notes";

  # systemd unit name of the hostView bind's .mount (see notes.hostView).
  notesViewMountUnit =
    (lib.removePrefix "-" (builtins.replaceStrings ["/"] ["-"] "${hermes.stateDir}/notes"))
    + ".mount";
in {
  options.MODULES.services.hermes-agent = {
    enable = mkEnableOption ''
      Hermes Agent (Nous Research) as a sandboxed system service, chatting over this host's
      Matrix server and thinking through this host's OmniRoute gateway
    '';

    model = mkOption {
      type = types.str;
      default = "futurelab/qwen3.8-flash-next";
      description = ''
        Default model, spelled the way the OmniRoute gateway lists it (the
        connection-prefixed id; "futurelab/..." is the nix-seeded Aqueduct route,
        the same id every harness uses). Any other model the API key may use can
        be picked per chat with `/model` - Hermes lists them from the gateway's
        /v1/models.
      '';
    };

    modelContextLength = mkOption {
      type = types.nullOr types.ints.positive;
      default = (config.MODULES.services.modelCatalog.lookup cfg.model).contextLength or null;
      defaultText = lib.literalExpression "the fleet model catalogue's contextLength for MODULES.services.hermes-agent.model";
      description = ''
        Context window pinned for `model` in Hermes' provider config. The gateway's
        /v1/models reports one for the seeded futurelab row (omniroute.nix's
        provider-models seeding), but the pin stays authoritative here so Hermes
        compresses at the catalogue's number instead of drifting toward whatever a
        wildcard route guesses (1M, which is also Aqueduct's max_model_len); the
        same entry is what omp/paseo use, so Hermes stays in step with them.
        null omits the pin.
      '';
    };

    pickerModels = mkOption {
      type = types.listOf types.str;
      default = let
        catalog = config.MODULES.services.modelCatalog.models;
        chatModel = m: m.modalities == null || builtins.elem "text" (m.modalities.output or []);
      in
        lib.attrNames (lib.filterAttrs (_: m: chatModel m && m.contextLength != null) catalog);
      defaultText = lib.literalExpression "every chat model in MODULES.services.modelCatalog that states a contextLength";
      description = ''
        Model ids Hermes' provider config gets a per-model context_length pin for,
        on TOP of live /model discovery (discover_models stays true - the whole
        gateway listing stays switchable; these rows just arrive pre-described).
        The picker's custom-provider probe is disk-cached with a non-blocking read
        (measured in the fork's models.py 2026-12-12: the GUI serves a
        same-credential cache row of ANY age and warms it in the background - hp's
        row was 30 days old and predated the gpt-6.2 family entirely), so without
        pins a fresh gateway model shows up in /model with Hermes' name-guess
        window until that cache happens to refresh. Defaults to the fleet model
        catalogue (embedding rows excluded: no text output; Rule 2 - the numbers
        stay in model-catalog.nix); a host that wants one more id names it here
        and adds it to the catalogue to give it a window.
      '';
    };

    apiKeySecret = mkOption {
      type = types.str;
      default = "omniroute_api_key";
      description = ''
        sops secret holding the OmniRoute inference key Hermes authenticates with
        (a sk-... key from the gateway's dashboard API-Keys page; the models that
        key's dashboard ACL allows are the models Hermes can switch between).
        Defaults to the shared fleet key so the enable stays self-contained; a
        dedicated per-agent key is the cheap scoping step whenever you mint one
        (Dashboard -> API Keys, then point this at it). (Replaced
        hermes/litellm_api_key at litellm phase 3, 2026-11-09 - the old sops
        entry is dead weight then.) Superseded on the gateway host by
        `apiKeyFile`, which sources the key from a nix-minted per-service key
        instead (audit #7).
      '';
    };

    apiKeyFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = lib.literalExpression "config.MODULES.services.omniroute.keys.hermes.envFilePath";
      description = ''
        Path to a dotenv file holding the OmniRoute inference key as one
        `OMNIROUTE_API_KEY=sk-...` line. Set on the GATEWAY host to Hermes ride a
        per-service key the omniroute seed unit mints (MODULES.services.omniroute.keys -
        audit #7): the file is handed to the fork's environmentFiles, whose activation
        copies it into $HERMES_HOME/.env as root (the hermes units' sandboxes never read
        /var/lib/omniroute). null (default) = the apiKeySecret sops behavior above,
        unchanged for non-gateway hosts. The shared key's sops mount is dropped when
        this is set, so Hermes no longer decrypts the fleet-wide credential.
        Rotation note: the mint unit logs "*** KEY VALUE CHANGED ***" when the value
        re-mints; the fork rewrites .env on EVERY activation, so pick the new value up
        with another switch (or mint-time: first activation after enabling this runs
        BEFORE the seed unit's first mint - restart hermes-agent once after that mint).
      '';
    };

    dashboardPasswordSecret = mkOption {
      type = types.str;
      default = "hermes/dashboard_password";
      description = "sops secret holding the password for the web dashboard (user `akos`).";
    };

    dashboardSessionSecret = mkOption {
      type = types.str;
      default = "hermes/dashboard_session_secret";
      description = ''
        sops secret holding the dashboard's session-signing key (32+ random bytes, hex). Without
        it every restart would log you out.
      '';
    };

    allowedRooms = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["!abcdef:matrix.hp"];
      description = ''
        Room IDs Hermes answers in. Empty means any room the admin invites it to, as long as
        the admin @mentions it there. Set it to your DM room with Hermes once that exists, so
        an @mention in a bridged room can never start an agent turn.
      '';
    };

    extraAllowedLoopbackPortRanges = mkOption {
      type = types.listOf (types.submodule (_: {
        options = {
          start = mkOption {
            type = types.port;
            description = "First port of the inclusive range.";
          };
          end = mkOption {
            type = types.port;
            description = "Last port of the inclusive range.";
          };
        };
      }));
      default = [];
      example = [
        {
          start = 8300;
          end = 8400;
        }
      ];
      description = ''
        Loopback TCP PORT RANGES (inclusive) the hermes uid may dial, beyond the
        single-port allowlist: the agent's own dev-loop (it builds web apps and
        must curl them end-to-end, owner handoff 2026-12-12 - arbitrary 127.0.0.1
        ports die REJECT icmp-port-unreachable from the private-range rule). The
        chain is owner-uid-matched, so this can never widen another user's
        reach; keep ranges narrow and prefer a port on the service's own module
        when one exists.
      '';
    };

    extraAllowedLoopbackPorts = mkOption {
      type = types.listOf types.port;
      default = [];
      example = lib.literalExpression ''[ config.PORTS.trilium ]'';
      description = ''
        Additional loopback ports Hermes (and every command it runs, same uid) may connect to.
        Services that Hermes is meant to talk to append theirs here - trilium.nix adds its ETAPI
        port this way - instead of each growing its own hole in the hermes-egress chain.
      '';
    };

    extraSandboxBinds = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["/tmp/.X11-unix"];
      description = ''
        Extra systemd BindPaths specs (host:container[:flags]) applied to BOTH Hermes
        units alongside the stateDir, notes share and apiKeyFile binds. The consumer is
        modules/services/hermes-desktop.nix, which binds the X socket directory and the
        desktop's runtime dir into the sandbox so the agent's terminal() can reach the
        virtual display; it lives here (not as a direct serviceConfig edit from that
        module) because two modules writing the same serviceConfig leaf is an eval-time
        conflict, and BindPaths composition already belongs to this module's sandbox.
        `-`-prefixed specs are allowed (keep the unit up when the source is absent).
      '';
    };

    extraAllowedUsers = mkOption {
      type = types.listOf types.str;
      default = [];
      example = lib.literalExpression ''[ "@coroot:''${config.MODULES.services.matrix.serverName}" ]'';
      description = ''
        Additional Matrix IDs the gateway authorizes as senders, appended to
        MATRIX_ALLOWED_USERS (which is the admin account). Consumers that legitimately wake the
        agent with agent turns use this instead of widening GATEWAY_ALLOW_ALL_USERS:
        modules/services/coroot-alerts.nix admits the @coroot alert bot (its messages - a
        webhook-shaped prompt plus an explicit @mention - are the alert-diagnosis trigger, and
        its credential lives only in the sops mount of the receiver unit).
      '';
    };

    extraAllowedTailnetPeers = mkOption {
      type = types.listOf (types.submodule (_: {
        options = {
          name = mkOption {
            type = types.str;
            description = "Rule comment / identity of this hole.";
          };
          address = mkOption {
            type = types.str;
            description = "The single tailnet IPv4 destination the agent may dial.";
          };
          port = mkOption {
            type = types.port;
            description = "The single destination port.";
          };
          comment = mkOption {
            type = types.str;
            default = "";
            description = "Why the hole exists (lands in the iptables comment).";
          };
        };
      }));
      default = [];
      description = ''
        Pinned tailnet egress holes for the agent: each entry is ONE destination ip:port
        RETURNed BEFORE the private-range REJECTs, the same shape as the one paseo-hermes
        rule its comment documents (publicDefault=allow jail, destination pinned, no range
        widening). Consumers that give Hermes a tailnet data source append theirs -
        modules/services/coroot-alerts.nix pins the Coroot server's API port this way so the
        agent can actually query the alerting stack during a diagnosis.
      '';
    };

    backgroundReview = mkEnableOption ''
      Hermes' background self-review fork (upstream default: on). After a turn,
      Hermes spawns a `bg-review` thread that re-reads the whole conversation
      (~30K-250K tokens) to curate skills/memory. On this fleet every hermes
      call rides the single 4-slot futurelab gateway semaphore, and measured
      2026-11-27: the review calls queue behind interactive traffic, time out
      as 503 SEMAPHORE_TIMEOUTs, and their retries (attempt 1/3, 120s queue
      budget each) triple the offered load they were supposed to amortize -
      the thread never completed a review between 03:30 and 12:00 while
      producing ~115 failed/retry lines. Off fleet-wide (owner ask 2026-11-27:
      keep the gateway's cap at 4, trim hermes' own load instead); flip true
      per-host if the curation is ever wanted back.
    '';

    ocrLanguages = mkOption {
      type = types.listOf types.str;
      default = ["eng" "deu"];
      description = ''
        Languages the tesseract OCR tool ships. Must always include "eng" (tessdata bug); pin
        the rest - the wrapper's unpinned default is every language, ~1 GB of traineddata.
      '';
    };

    extraPackages = mkOption {
      type = types.listOf types.package;
      default = [];
      description = ''
        Packages appended to the agent's tool set (poppler-utils, pdfgrep, jq, tesseract,
        ffmpeg): put on the Hermes units' PATH and in environment.systemPackages.
        Capability modules that OWN agent-side tools feed through it this way too
        (agent-documents' office CLI set, hermes-desktop's X tools) - both are inert
        while those modules are disabled.
      '';
    };

    agentToolFeeds = mkOption {
      type = types.listOf types.package;
      default = [];
      internal = true;
      example = lib.literalExpression "config.MODULES.services.agentDocuments.unitToolFeeds";
      description = ''
        Packages on the UNITS' closed PATH (`path =`), NOT in agentTools/
        environment.systemPackages - the escape hatch for tool names that
        collide with an existing system-profile provider. That is not
        theoretical: the akos profile ships a jupyter python3 env providing
        bin/python in the system profile (users/akos.nix), so agent-documents'
        `python` shim for Hermes' bundled skills (whose probe is literally
        `python -c "import docx, ..."`, answered by the jupyter env otherwise)
        can only live on the units' PATH, where systemd's `path =` prepends
        and it shadows the system one. Keep this internal; extraPackages
        stays the host-facing knob.
      '';
    };

    notes = {
      enable = mkEnableOption ''
        a Syncthing-maintained notes share inside the agent's sandbox: bind-mounted into
        <stateDir>/notes, writable through the file modes - by default the WHOLE vault
        (share root and everything under it 2775, files pulled 0664 by syncthing's UMask),
        because the agent is the owner's co-editor, not a guest with a playpen (owner call
        2026-11-27, replacing the old 2755-root + agent-only `hermes/` folder + grant/revoke
        doctrine; the same day the vault was restructured into the Joplin-style tree, so no
        `hermes/` folder exists to scope to). The share itself is wired up per-host through
        MODULES.services.syncthing.shares
      '';

      editableShares = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["attachments"];
        description = ''
          Share-relative directory names that ALSO get the agent-write treatment (create/
          replace, not just in-place edit): tmpfiles creates them 2775, and new files
          syncthing lands in them inherit group-write via UMask=0002. Only needed for
          trees arriving from devices without the fleet umask (e.g. Obsidian's attachment
          folder written by a phone/laptop whose umask 022 lands 0644); everything created
          by syncthing or the agent on this host is 0664 anyway.
        '';
      };

      shareDir = mkOption {
        type = types.str;
        default = "/var/lib/notes";
        description = ''
          Where this host's syncthing keeps the notes share. Deliberately next to the other
          /var/lib shares rather than inside the hermes state dir: reaching a share under
          /var/lib/hermes would mean either the hermes group being group-writable (2770 = a
          network-facing daemon could delete the agent's own state) or an execute-only POSIX
          ACL, which these ZFS datasets do not support. The folder is world-readable for the
          same reason dashboardsDir is: the agent runs in a user namespace, where foreign uids
          show up as nobody and only the `other` bits carry.
        '';
      };

      shareOwner = mkOption {
        type = types.str;
        default = "syncthing";
        example = "akos";
        description = ''
          User the tmpfiles modes are set for - the uid this host's syncthing runs the share as.
          A host whose syncthing runs as a person (MODULES.services.syncthing.user) names it here.
        '';
      };

      hostView = mkEnableOption ''
        a host-side bind of the notes share onto <stateDir>/notes, so a plain shell on the host
        (root ssh, `ls /var/lib/hermes/notes`) sees the vault too. Without it that path is only
        the empty bind MOUNTPOINT - the merged view exists solely inside the Hermes units' mount
        namespaces (their BindPaths entry) - and on hp 2026-11-26 the owner read the empty dir
        as data loss. The bind is the same source the units already stack there, so agent-side
        nothing changes; the units keep their own namespace copies either way. (The units' own
        binds need the mountpoint at that path - tmpfiles below creates it.)
      '';
    };

    # The Webapp: the gateway process serves the full browser workspace
    # itself (sessions, agents, capabilities, messaging, artifacts, scheduled
    # jobs, the host file tree, Git review, previews, terminal rail) - the
    # fork's replacement for the deprecated web dashboard (gateway/
    # webapp_listener.py). ONE stable listener on PORTS.hermesWebapp inside
    # hermes-agent.service, bundle from the store (nix/hermes-agent.nix builds
    # it; the read-only store is exactly why `hermes webapp`'s build step must
    # never run). Unlike the backend's dashboard, the Webapp IS the gateway,
    # so the browser and Matrix/cron share one conversation and one queue.
    # Sign-in (web_server_boundary.should_require_auth): loopback binds are
    # local-only, a non-loopback `webapp.public_url` engages the gate - served
    # through Traefik (tailnet) we set it and ride the SAME basic-auth provider
    # dashboard.public_url already uses (HERMES_DASHBOARD_BASIC_AUTH_* env).
    webapp = {
      enable = mkEnableOption ''
        the gateway's browser workspace (Webapp) on 127.0.0.1:PORTS.hermesWebapp,
        exposed as https://hermes-app.<domain> through Traefik with the
        dashboard's basic-auth sign-in (dashboard.password sops secret)
      '';

      exposeTailnet = mkOption {
        type = types.bool;
        default = true;
        description = "Route https://hermes-app.<domain> -> the Webapp through Traefik (its only non-loopback face; sign-in engages because webapp.public_url is then set).";
      };
    };

    # Interactive (SSH) terminal access for the agent's OWN service account.
    # Why the account and not root: the gateway's interactive client authenticates
    # its control socket by peer uid (upstream hermes_cli/gateway_runtime_discovery.py
    # connect_private: SO_PEERCRED must equal the caller's uid, anything else is
    # 'unsafe_control_peer') and resolves its config through $HOME/.hermes - so only
    # the hermes uid can ATTACH to the gateway that chats over Matrix, runs the crons
    # and holds the memory. A root CLI can never join it (and root's own ~/.hermes
    # would only seed a second, keyless brain). Measured on hp 2026-11-10:
    # `hermes gateway attach` as hermes returns state:"ready" + a ws ticket against
    # the systemd gateway; as root there is not even a `hermes` on PATH.
    # The pane/terminal story on top of it is herdr - see MODULES.services.herdr
    # (users.hermes + a machines row dialing this account; hosts/hp wires both).
    sshAccess = {
      enable = mkEnableOption ''
        SSH login for the Hermes service account itself (authorized keys via
        sshAccess.authorizedKeys), so an interactive terminal - ssh/mosh from the
        laptop, or a hub-dialed herdr session from the phone - runs `hermes` AS the
        gateway's uid and attaches to the live agent
      '';

      authorizedKeys = mkOption {
        type = types.listOf types.str;
        default = [];
        example = lib.literalExpression ''
          [
            (lib.removeSuffix "\\n" (builtins.readFile ../../users/herdr-hub.pub))
            (lib.removeSuffix "\\n" (builtins.readFile ../../users/herdr-mobile.pub))
          ]
        '';
        description = ''
          Public keys the account authenticates with (public material; the host names
          its own trust set - hub key, phone key, laptop key). NixOS writes them to
          /etc/ssh/authorized_keys.d/<user>, NOT into $HOME/.ssh: the home IS the
          stateDir and upstream creates it 2770 (setgid), and sshd's StrictModes
          rejects pubkey auth through a group-writable home - the authorized_keys.d
          lookup path skips that check entirely (measured on hp 2026-11-10: login OK
          against the untouched 2770). What still applies to this account is exactly
          what bounds the agent itself: uid 971 egress through the hermes-egress
          chain (no tailnet/LAN lateral moves), no sudo, no linger (the
          restart-safety knob is deliberately off - see the users block).
        '';
      };
    };

    paseoHermesSandbox = mkOption {
      type = types.attrs;
      default = sandbox;
      internal = true;
      description = ''
        The sandbox attrset the Hermes units run in, exported so paseo-hermes.nix reuses it
        verbatim (a Paseo provider's child processes must land in exactly these restrictions
        and under the hermes-egress uid chain).
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = matrix.enable && config.MODULES.services.omniroute.enable;
        message = "MODULES.services.hermes-agent needs MODULES.services.matrix and MODULES.services.omniroute on the same host.";
      }
      {
        # sshAccess is meaningless without a daemon to authenticate against.
        assertion = !cfg.sshAccess.enable || config.services.openssh.enable;
        message = "MODULES.services.hermes-agent.sshAccess needs services.openssh (MODULES.networking.sshd) enabled on this host.";
      }
      {
        # A login-capable account with no keys is just a locked door with the
        # doorframe left in - fail eval rather than ship the half.
        assertion = !cfg.sshAccess.enable || cfg.sshAccess.authorizedKeys != [];
        message = "MODULES.services.hermes-agent.sshAccess.enable needs sshAccess.authorizedKeys (public keys the agent account should trust).";
      }
    ];

    services.hermes-agent = {
      enable = true;
      # mautrix[encryption] for the Matrix adapter and for the matrix-reader MCP server (both run
      # on this venv). The gateway's own E2EE stays off (MATRIX_E2EE_MODE below); the reader is
      # the one that decrypts.
      extraDependencyGroups = ["matrix"];

      settings = {
        model = {
          provider = "custom:omniroute";
          default = cfg.model;
        };
        # The single provider the owner wants (2026-11-26: the futurelab direct
        # fallback chain was stripped from this module at the owner's request -
        # OmniRoute is the only route Hermes may take).
        providers = {
          omniroute = {
            name = "OmniRoute";
            api = "http://127.0.0.1:${toString config.PORTS.omniroute}/v1";
            key_env = "OMNIROUTE_API_KEY";
            transport = "chat_completions";
            default_model = cfg.model;
            # What /model offers: whatever this key may use, straight from the gateway.
            discover_models = true;
            # Per-model metadata pins (NOT an allowlist - the fork's
            # _models_config_is_allowlist treats a mapping as metadata, only
            # list/string shapes pin the picker; verified against hp's live
            # config.yaml, which carried just the futurelab row here while the
            # picker listed 1300+ discovered ids). Every pickerModels id gets
            # the catalogue's context window so a model the 1.5s picker probe
            # never cached still compresses correctly from its first message.
            models =
              lib.listToAttrs (map (n: {
                name = n;
                value.context_length =
                  (config.MODULES.services.modelCatalog.lookup n).contextLength or null;
              }) (lib.filter (n: (config.MODULES.services.modelCatalog.lookup n).contextLength or null != null) cfg.pickerModels))
              # cfg.model's pin, last: modelContextLength's default IS the
              # catalogue window (same number), but a host override must win
              # over the catalogue-derived pickerModels row for the same id -
              # and a modelContextLength for a model the catalogue does not
              # list (a host picking an id outside the table) still gets its.
              // lib.optionalAttrs (cfg.modelContextLength != null) {
                ${cfg.model}.context_length = cfg.modelContextLength;
              };
          };
        };
        # Commands run in this service's own sandbox (see serviceConfig below), not a container:
        # the Google skills work by running commands, and a rootless container
        # runtime would need the setuid helpers and user namespaces the sandbox takes away.
        terminal.backend = "local";
        # Hermes' review fork reads its switch from auxiliary.background_review.enabled
        # (fail-OPEN when the key is absent - agent/background_review.py's
        # task.get("enabled", default=True)), so this must be written explicitly;
        # deepConfigType merges via plain recursiveUpdate, so a bare false is what
        # lands in config.yaml. Measured rationale on the option.
        auxiliary.background_review.enabled = cfg.backgroundReview;
      };

      environment =
        {
          MATRIX_HOMESERVER = matrix.clientUrl;
          MATRIX_USER_ID = matrix.botId;
          # The admin plus any consumer-injected service identity (extraAllowedUsers).
          MATRIX_ALLOWED_USERS = concatStringsSep "," ([matrix.adminId] ++ cfg.extraAllowedUsers);
          MATRIX_E2EE_MODE = "off";
          MATRIX_REQUIRE_MENTION = "true";
          MATRIX_ALLOW_ROOM_MENTIONS = "false";
          # Bridge ghosts and bridge bots never start a turn (they aren't allowlisted either;
          # this just keeps them out of the logs).
          MATRIX_IGNORE_USER_PATTERNS = "^@(whatsapp|signal|slack)_,^@(whatsappbot|signalbot|slackbot):";
        }
        // optionalAttrs (cfg.allowedRooms != []) {
          MATRIX_ALLOWED_ROOMS = lib.concatStringsSep "," cfg.allowedRooms;
        };
      environmentFiles = [config.sops.templates."hermes.env".path];

      # Loopback HTTP, not stdio: stdio would make every Hermes unit spawn its own reader, and
      # two readers can't share one E2EE device/crypto store. The singleton is
      # matrix-reader.service below.
      mcpServers.matrix-reader = {
        url = "http://127.0.0.1:${toString config.PORTS.matrixReader}/mcp";
      };

      # Web UI at https://hermes.<host> (tailnet only, through Traefik), with a password.
      backend = {
        mode = "dashboard";
        host = dashboardHost;
        port = config.PORTS.hermesDashboard;
      };
    };
    services.hermes-agent.settings.dashboard = {
      public_url = traefik.urlOf "hermes";
      # A single username/password, read from the env file (HERMES_DASHBOARD_BASIC_AUTH_*).
      # Hermes' docs rate this provider for trusted networks / VPNs, which is what this is - it
      # is never on the Funnel side.
      basic_auth.username = "akos";
    };

    # The gateway reads providers/model from config.yaml AT START ONLY (the
    # fork carries no config-change reload - the hermes.env restartUnits cover
    # the SECRETS path only), and config.yaml lives under /var/lib, so a
    # settings-only switch never touches the unit file and a running gateway
    # would sit on the OLD default model forever. Trigger narrowly on the
    # model identity (the same scoping lesson as the webapp trigger below: a
    # trigger over the whole rendered settings would restart the gateway on
    # every unrelated settings switch).
    systemd.services.hermes-agent.restartTriggers =
      [
        (pkgs.writeText "hermes-model-trigger" (builtins.toJSON [
          cfg.model
          cfg.modelContextLength
          cfg.pickerModels
        ]))
      ]
      # The webapp block's own trigger (its comment below), merged here because
      # both write this same list leaf.
      ++ lib.optionals cfg.webapp.enable [
        (pkgs.writeText "hermes-webapp-trigger" (builtins.toJSON cfg.webapp))
      ];

    # --- MODULES.services.hermes-agent.webapp (the option block above) --------------
    # The listener decides its bind at gateway START, and the fork carries no
    # config-change restart at all (settings merge into disk at activation, the
    # long-lived gateway never rereads; the hermes.env restartUnits cover the
    # SECRETS path only) - so enabling the Webapp needs its own trigger (it
    # rides the model-identity trigger's list, merged above). Scoped to the
    # webapp options on purpose: a restartTriggers of the whole rendered
    # config would restart the gateway on every unrelated settings switch.
    # NOT mkIf: services.hermes-agent.settings is a deepConfigType whose merge
    # folds RAW attrsets (recursiveUpdate), so a nested conditional is just a
    # plain value to it - its internal repr (`_type: if`) landed in config.yaml
    # verbatim and the listener saw no enabled block (measured on hp 2026-12-12).
    # The fork's own settings consumers use lib.optionalAttrs for exactly this
    # reason (hermes-agent.nix's matrix.environment is the in-repo precedent).
    services.hermes-agent.settings.webapp =
      lib.optionalAttrs cfg.webapp.enable {
        enabled = true;
        host = "127.0.0.1";
        # The PORTS registry row IS the fork's DEFAULT_PORT (9120); naming it
        # here keeps config + registry one fact (a moved registry entry moves
        # the listener, and hosts never restate the number).
        port = config.PORTS.hermesWebapp;
      }
      // lib.optionalAttrs (cfg.webapp.enable && cfg.webapp.exposeTailnet) {
        # The non-loopback public URL is what ENGAGES the sign-in gate (a pure
        # loopback bind would serve unauthenticated to anything that reaches the
        # port - here that's only Traefik, but the fork's June-2026 hardening
        # refuses to trust that, and neither do we). The gate is the dashboard's
        # own provider: basic_auth above, akos + the dashboard.password sops
        # secret, the same credential hermes.hp already asks for.
        public_url = traefik.urlOf "hermes-app";
      };

    # Self-heal the additive-merge trap the mkIf leak left behind (measured
    # 2026-12-12): the fork's activation merge deep-merges nix-OVER disk but
    # NEVER deletes, so a webapp block polluted by an old generation's `_type:
    # if` repr survives every future fixed deploy, and a settings-only change
    # does not move the restart trigger - the gateway then boots poisoned
    # forever. Strip the conditional-repr keys from disk whenever the nix value
    # is a plain attrs block (the current module always is). Runs in the
    # activation script: the fork merges config.yaml at activation (before ANY
    # unit starts) and a start does NOT rewrite the file, so strip-then-start is
    # deterministic; the merge re-adds the clean nix keys right after.
    system.activationScripts.hermes-webapp-strip-legacy = lib.mkIf cfg.webapp.enable (lib.stringAfter
      ["users"]
      ''
        [ ! -f ${hermesHome}/config.yaml ] || ${stripLegacyWebapp}/bin/hermes-webapp-strip-legacy ${hermesHome}/config.yaml || true
      '');

    # Service-graph doctrine: no new edge. Tailnet clients dial Traefik's 443
    # (builtin https-tailnet edge); Traefik's proxy hop is loopback, exempt
    # from the iifname-gated chains, and the listener never dials out.
    # (Dotted form: the attrset-leaf `services = {...}` below owns that option;
    # both spellings of the same leaf is THE redefine trap of AGENTS.md.)
    MODULES.networking.traefik.services.hermes-app =
      mkIf (cfg.webapp.enable && cfg.webapp.exposeTailnet) "127.0.0.1:${toString config.PORTS.hermesWebapp}";

    # The host-header defence (_is_accepted_host): the loopback bind accepts
    # loopback Hosts plus the listener's own trusted public hosts, but the
    # dashboard precedent (passHostHeader=false above, hermes-agent's Traefik
    # block) is the belt - Traefik sends the backend address, the defence's
    # first branch, instead of trusting which set webapp.public_url lands in.
    services.traefik.dynamicConfigOptions.http.services.hermes-app.loadBalancer.passHostHeader =
      mkIf (cfg.webapp.enable && cfg.webapp.exposeTailnet) false;

    # The gateway key + the bot's password (same underlying value as in matrix.nix),
    # rendered into the env file the module copies into $HERMES_HOME/.env at
    # activation (root does the copy, so root-owned).
    # audit #7 (2026-11-14): with apiKeyFile set, the shared fleet key drops out of
    # this path entirely - no sops mount, no placeholder line. The minted key enters
    # $HERMES_HOME/.env at every GATEWAY START instead (the ExecStartPre refresh on the
    # unit below): the fork rewrites .env from activation-time inputs only, and its
    # loader makes .env OVERRIDE the process environment ("stale shell exports" -
    # env_loader.py), so a systemd EnvironmentFile= of the minted path would be masked
    # by the activation snapshot, and the fork's environmentFiles would freeze it until
    # the next switch. Start-time refresh by root is the one channel that is both
    # correct and restart-fresh: the key value rides no sops material at all.
    sops.secrets.${cfg.apiKeySecret} = mkIf (cfg.apiKeyFile == null) {};
    sops.secrets.${cfg.dashboardPasswordSecret} = {};
    sops.secrets.${cfg.dashboardSessionSecret} = {};
    sops.templates."hermes.env" = {
      content =
        lib.concatStringsSep "\n"
        (
          # The gateway key rides here only on the sops path; with apiKeyFile set the minted
          # key enters .env via the fork's environmentFiles copier above (exactly one
          # OMNIROUTE_API_KEY line per source - the fork documents a secret file cannot go
          # into .env twice, and a stale placeholder line would win over the real value
          # against a not-yet-minted file).
          lib.optionals (cfg.apiKeyFile == null) [
            ''OMNIROUTE_API_KEY=${config.sops.placeholder.${cfg.apiKeySecret}}''
          ]
          ++ [
            ''MATRIX_PASSWORD=${config.sops.placeholder.${matrix.botPasswordSecret}}''
            ''HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=${config.sops.placeholder.${cfg.dashboardPasswordSecret}}''
            ''HERMES_DASHBOARD_BASIC_AUTH_SECRET=${config.sops.placeholder.${cfg.dashboardSessionSecret}}''
          ]
        )
        + "\n";
      restartUnits = ["hermes-agent.service" "hermes-backend.service"];
    };

    # The agent's tool set is also handy in admin shells (the units get the tools via their
    # PATH above; systemPackages is not on their closed PATH).
    environment.systemPackages = agentTools;

    systemd.tmpfiles.rules = lib.optionals cfg.notes.enable (
      [
        # The share itself: setgid so files syncthing lands in it inherit group=hermes, and
        # 2775 so the agent can create/replace anywhere in the vault (owner call 2026-11-27;
        # world-readable still carries reads inside the agent's user namespace, where foreign
        # uids show up as nobody).
        "d ${cfg.notes.shareDir} 2775 ${cfg.notes.shareOwner} ${hermes.group} - -"
        # ...and a recursive OWNERSHIP fix (modes untouched): the `d` rules only cover
        # the root + named shares, but folders the AGENT creates land in the vault are
        # hermes:hermes - and syncthing (deliberately NOT in the hermes group, least
        # privilege, see syncthing.nix's UMask comment) then can't write its
        # .syncthing.<name>.tmp into them: "opening temp file: permission denied"
        # (hp Miscellaneous/ 2026-11-30, vault drift since the 11-27 restructure).
        # Z re-asserts shareOwner over the whole tree on every boot/switch; no ACLs
        # here - hp's zroot is acltype=off and setfacl EOPNOTSUPP'd. Between an agent
        # mkdir and the next activation the drift can bite again - the continuous
        # version of these rules is the hermes-notes-perms timer below.
        "Z ${cfg.notes.shareDir} - ${cfg.notes.shareOwner} ${hermes.group} - -"
      ]
      ++ map (d: "d ${cfg.notes.shareDir}/${d} 2775 ${cfg.notes.shareOwner} ${hermes.group} - -") cfg.notes.editableShares
    );

    # The standing version of the tmpfiles rules above, on a timer. The Z line only runs
    # at boot/switch, and hp 2026-12-12 proved the gap is real: the agent (units run
    # UMask=0077) created Recipes/ + Workouts/ as hermes:hermes 0700, syncthing scans as
    # `syncthing` (never in the hermes group, least privilege) and the whole folder stuck
    # at "scan: open /var/lib/notes/Recipes: permission denied" until the next activation.
    # Every few minutes: ownership back to shareOwner:hermes over the tree (same -
    # modes-untouched recursion as the Z rule) and 2775 on EVERY directory (the `d`
    # rules only ever reach the root + editableShares; setgid keeps pulling in new dirs
    # group=hermes, and 0775 group bits are what make agent-created folders writable by
    # syncthing again). File modes are deliberately untouched: 0600 files the agent
    # hasn't chmod'ed 644 yet are its drafts, and syncthing replaces files by
    # rename-through-the-directory, so directory perms are all the sync needs.
    # Root-side (+) like every other chmod/chown here; idempotent, so no restartUnits.
    systemd.services.hermes-notes-perms = lib.mkIf cfg.notes.enable {
      description = "Re-assert syncthing/hermes ownership and 2775 dir modes on the notes vault";
      serviceConfig = {
        Type = "oneshot";
        ExecStart =
          "+"
          + (pkgs.writeShellScript "hermes-notes-perms" ''
            # the share may not exist yet on a fresh host (syncthing hasn't materialised
            # it) - a missing dir is not an error for a standing repair loop.
            [ -d ${cfg.notes.shareDir} ] || exit 0
            ${pkgs.findutils}/bin/find ${cfg.notes.shareDir} -type d -exec ${pkgs.coreutils}/bin/chmod 2775 {} +
            ${pkgs.coreutils}/bin/chown -R ${cfg.notes.shareOwner}:${hermes.group} ${cfg.notes.shareDir}
          '');
      };
    };
    systemd.timers.hermes-notes-perms = lib.mkIf cfg.notes.enable {
      description = "Periodic notes-vault permission repair";
      wantedBy = ["timers.target"];
      # OnBootSec also fires this on every daemon-reload (i.e. every nixos switch),
      # so the tree is repaired at activation AND continuously after.
      timerConfig = {
        OnBootSec = "30s";
        OnUnitInactiveSec = "5min";
      };
    };
    # NOTE (hostView): deliberately NO tmpfiles rule for the <stateDir>/notes mountpoint.
    # systemd creates a .mount unit's mountpoint itself, while tmpfiles `d` would run AFTER
    # local-fs (so, once the bind is live) and its mode/owner would apply to the MOUNTED
    # share root - the same inode - re-chmod/chown it out from under syncthing. Evaluated
    # the same day this shipped: the first draft's `d <stateDir>/notes 0755 hermes hermes`
    # line would have made 2775 syncthing-owned share read-only for the sync daemon.

    # See notes.hostView: a real bind so the HOST sees the vault at the agent's path, not just
    # the empty mountpoint. Ordered before the units so their namespace copies mount on the
    # same source regardless of who gets there first. wantedBy multi-user + After tmpfiles:
    # the share root (the bind's SOURCE) is created by the tmpfiles rules above, which run in
    # sysinit - mounting at local-fs time would race them on a fresh host. A declared .mount
    # unit carries no [Install] section, so a companion oneshot creates its mountpoint: the
    # tmpfiles `d` alternative was evaluated and dropped - once the bind is live the mountpoint
    # IS the share root, and tmpfiles would re-chmod/chown the mounted vault out from under
    # syncthing (the first draft's 0755-hermes line would have done exactly that).
    systemd.mounts = lib.optionals (cfg.notes.enable && cfg.notes.hostView) [
      {
        name = notesViewMountUnit;
        what = cfg.notes.shareDir;
        where = "${hermes.stateDir}/notes";
        type = "none";
        options = "bind";
        wantedBy = ["multi-user.target"];
        after = ["systemd-tmpfiles-setup.service"];
        before = [
          "hermes-agent.service"
          "hermes-backend.service"
        ];
      }
    ];

    systemd.services."var-lib-hermes-notes-mountpoint" = lib.mkIf (cfg.notes.enable && cfg.notes.hostView) {
      description = "Create the mountpoint of ${notesViewMountUnit}";
      # CAPITAL keys: the unit schema options are Type=/ExecStart= - lowercase
      # rendered them verbatim into the [Service] section and systemd refused
      # the unit outright ("Unknown key 'execStart'... Refusing", seen by
      # systemd-analyze verify on hp 2026-12-12 during the playwright triage).
      # It survived unnoticed because tmpfiles creates the mountpoint anyway.
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.coreutils}/bin/mkdir -p ${hermes.stateDir}/notes";
      };
      wantedBy = [notesViewMountUnit];
      before = [notesViewMountUnit];
    };

    # Lingering (a systemd user manager, for restart-safe cron) is not wanted: cron jobs launched
    # in a user manager would run outside every restriction below; without it cron falls back to
    # plain child processes of the gateway, inside the sandbox. The login shell, however, MUST be
    # real: Paseo's daemon (node) exports the passwd shell as $SHELL into every agent it spawns,
    # and Hermes' terminal tool executes commands through $SHELL - a forced nologin there killed
    # every terminal() call ("This account is currently not available"). bash as login shell
    # opens nothing: the account has no password, no groups, linger stays false, and keys only
    # exist if the host turns sshAccess on.
    users.users.${hermes.user} =
      {
        shell = mkForce "${pkgs.bash}/bin/bash";
        linger = mkForce false;
        extraGroups = mkForce [];
        # Put the hermes CLI on the service user's profile (/etc/profiles/per-user/<user>/bin,
        # PATH-independent when referenced by absolute path) so Paseo terminal profiles can launch
        # `hermes chat`/`--tui` as this user. Same package the gateway unit runs; HERMES_HOME and
        # the gateway key in $HERMES_HOME/.env are picked up from the environment of the daemon.
        packages = [hermes.package];
      }
      // lib.optionalAttrs cfg.sshAccess.enable {
        # sshAccess (see the option docs): NixOS renders these into
        # /etc/ssh/authorized_keys.d/${hermes.user} (this nixpkgs line has no
        # checkAuthKeys knob - the .d file IS the mechanism, which is what
        # root's own entry already is on every fleet host). That path is the
        # ONLY key lookup that works here: %h/.ssh/authorized_keys would fall
        # to StrictModes through the group-writable 2770 stateDir home, while
        # the .d file is read root-side (live-tested on hp 2026-11-10: login OK
        # against the untouched 2770). The login shell/PATH the terminal needs
        # already exist for this uid (shell forced to bash above, hermes.package
        # on the per-user profile, $HOME/.hermes = the live HERMES_HOME). The
        # hub's ssh hop is pinned by modules/services/herdr.nix.
        openssh.authorizedKeys.keys = cfg.sshAccess.authorizedKeys;
      };

    systemd.services.hermes-agent = {
      after = [config.services.matrix-synapse.serviceUnit "omniroute.service" "matrix-provision-users.service" "matrix-reader.service"];
      wants = ["matrix-provision-users.service" "matrix-reader.service"];

      # The Hermes units run with a closed PATH; environment.systemPackages is NOT in
      # it, so every tool the agent's terminal() or cron shells may execute has to be
      # listed on the unit itself (the systemd module appends these to the unit PATH).
      path = agentTools ++ cfg.agentToolFeeds;

      serviceConfig =
        sandbox
        // optionalAttrs (cfg.notes.enable || cfg.apiKeyFile != null || cfg.extraSandboxBinds != []) {
          # The two Hermes units get the notes share read-write at the mount, but write access is
          # carried by the file modes: the whole share is 2775 (owner call 2026-11-27 - the agent
          # edits the vault wherever the owner edits it; the old agent-only <share>/hermes folder
          # and its grant/revoke escalation tool are gone, the vault lives in the Joplin-style
          # tree now), syncthing keeps pulls at 0664, and the kernel still denies the hermes uid
          # anything outside the group bits.
          #
          # One agent-side rule this trades away nothing on but cannot be enforced by modes: the
          # units run UMask=0077, so a file the agent writes is 0600 and syncthing, reading as
          # `other`, would never see it. The agent's notes workflow chmods its own files 644 as
          # it writes them.
          #
          # audit #7: the minted key's file gets a READ-ONLY bind for the same reason the
          # share does - TemporaryFileSystem=/var/lib:ro masks the whole state tree, so
          # without the bind the root-side ExecStartPre below could not see the key file.
          # ro + 0600-root means only that pre-step (running +root) ever reads it; the
          # gateway uid sees a path it cannot open. `-` prefix: absent yet = start anyway
          # (first boot before the mint; the pre-step logs it).
          #
          # It MUST be BindReadOnlyPaths, NOT `BindPaths=<src>:<dst>:ro`: systemd 260.5
          # (measured hp 2026-11-26) parses the trailing field of a three-part BindPaths
          # entry as flags it never accepts - "Invalid option string, ignoring setting:
          # ro" - and DROPS THE WHOLE BIND (systemctl show -p BindPaths omits it; the
          # sandbox's mountinfo has no omniroute line; the pre-step logged "key … not
          # readable yet" on every start since at least Nov 24, so the rotation channel
          # was dead and .env carried only activation-time values). BindReadOnlyPaths is
          # the single-field form that survives, and the only BindPaths entries that ever
          # mounted here are the flagless ones (stateDir, notes src:dst, X11, desktop).
          BindPaths =
            sandbox.BindPaths
            ++ lib.optionals cfg.notes.enable [notes-bind]
            ++ cfg.extraSandboxBinds;
          BindReadOnlyPaths = lib.optionals (cfg.apiKeyFile != null) ["-${cfg.apiKeyFile}"];
        }
        // {
          # Root (+): while the gateway is down, drop the egress rule for its old api port.
          # Flush-only, instant, exit-0-always - nothing here may ever block a transition.
          ExecStopPost = "+${syncGatewayApiEgress}/bin/hermes-egress-sync-gateway-api flush";
        }
        # audit #7: refresh the minted gateway key into $HERMES_HOME/.env at EVERY
        # start, root-side, before the gateway's env loads (why start-time is not
        # enough - and the whole incident history - see the gatewayKeyRefresh let
        # binding). The apiKeyFile != null guard lives on the binding itself.
        // lib.optionalAttrs (cfg.apiKeyFile != null) {
          ExecStartPre = "+${gatewayKeyRefresh}";
        };
    };

    # Re-assert the minted key line AFTER every activation. switch-to-configuration
    # restarts sysinit-reactivation.target at the END of every successful switch
    # (measured on hp 2026-11-10, doctrine documented in modules/services/herdr.nix:
    # WantedBy + RemainAfterExit there re-runs units on every activation - same
    # pattern here), and the fork's own activation - which REWRITES .env without
    # the OMNIROUTE line on the apiKeyFile path - runs in the earlier activation
    # script phase, so this unit always sees the file after the fork touched it.
    # The running gateway re-reads .env per request, so no restart is needed.
    systemd.services."hermes-gateway-key-refresh" = lib.mkIf (cfg.apiKeyFile != null) {
      description = "Re-assert the minted gateway key in $HERMES_HOME/.env after activation";
      wantedBy = ["multi-user.target" "sysinit-reactivation.target"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = gatewayKeyRefresh;
      };
    };

    # The gateway records its freshly-bound loopback api port in gateway_state.json on every
    # start. Sync the egress allow-rule OUT of the gateway's own start transaction (a waiting
    # ExecStartPost there exceeded TimeoutStartSec and crash-looped the gateway, 2026-10-19):
    # a oneshot triggered whenever that file changes, with a timer as self-healing backstop.
    # Each sync run is one non-blocking check.
    systemd.services.hermes-gateway-api-egress-sync = {
      description = "Allow hermes egress to the gateway's current loopback API port";
      after = ["firewall.service"];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${syncGatewayApiEgress}/bin/hermes-egress-sync-gateway-api";
      };
      # Fail-soft by design (empty chain = no-op; the timer backstops), so the
      # default start-limit must not weaponize that softness: measured on
      # 2026-12-12, a deploy that restarted the gateway twice in one activation
      # had gateway_state.json churn fast enough to trip the limit, the FAILED
      # unit then rolled back the whole activation. A sync check is two iptables
      # commands; it cannot merit a rollback.
      unitConfig.StartLimitIntervalSec = 0;
    };

    systemd.paths.hermes-gateway-api-egress-sync = {
      description = "Sync hermes egress rule when the gateway advertises a new API port";
      wantedBy = ["multi-user.target"];
      # The start-limit below is the PATH's own counter of the triggered-unit
      # starts - this is where the limit that latched lived (unit-start-limit-hit
      # at 15:15:47 on 2026-12-12, see the service note).
      unitConfig.StartLimitIntervalSec = 0;
      pathConfig = {
        PathModified = "${hermesHome}/gateway_state.json";
        Unit = "hermes-gateway-api-egress-sync.service";
      };
    };

    systemd.timers.hermes-gateway-api-egress-sync = {
      description = "Backstop for the gateway api egress rule sync";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "2min";
        Unit = "hermes-gateway-api-egress-sync.service";
      };
    };

    # The dashboard (web UI) - a separate process from the gateway, same HERMES_HOME.
    systemd.services.hermes-backend = {
      path = agentTools ++ cfg.agentToolFeeds;
      serviceConfig =
        sandbox
        // lib.optionalAttrs (cfg.notes.enable || cfg.extraSandboxBinds != []) {
          BindPaths = sandbox.BindPaths ++ lib.optionals cfg.notes.enable [notes-bind] ++ cfg.extraSandboxBinds;
        };
    };
    systemd.services.hermes-backend.wants = ["matrix-reader.service"];
    systemd.services.hermes-backend.after = ["matrix-reader.service"];

    # The Matrix reader: both E2EE sessions (@hermes read+DM-to-admin, @akos read-only), served
    # as one MCP server over loopback HTTP so it can stay the single owner of those devices and
    # their crypto stores. Runs as the hermes user, so the egress chain below covers it too
    # (it may only reach Synapse on loopback, like everything else here).
    systemd.services.matrix-reader = {
      description = "Hermes Matrix reader (E2EE MCP server on loopback)";
      after = [config.services.matrix-synapse.serviceUnit];
      requires = [config.services.matrix-synapse.serviceUnit];
      wantedBy = ["multi-user.target"];
      # Keep Synapse itself on the hook for this unit, not just the (once-active, then never
      # re-triggered) multi-user.target: stopping Synapse pulls this down as a Requires= dependent,
      # but a NixOS activation only (re)starts units *it* changed - an unchanged dependent stays
      # dead across every later switch too (hp 2026-10-26 22:54: a switch stopped the reader mid
      # Synapse churn and four further switches never brought it back; Hermes was chat-blind for
      # 21 h). UpheldBy re-starts the reader whenever Synapse is up and finds it down; the reader
      # already backs off against a still-warming homeserver, so no crash-loop while Synapse
      # catches up.
      upheldBy = [config.services.matrix-synapse.serviceUnit];
      environment = {
        MATRIX_HOMESERVER = matrix.clientUrl;
        MATRIX_BOT_USER_ID = matrix.botId;
        MATRIX_BOT_PASSWORD_FILES = "/run/credentials/matrix-reader.service/matrix_password";
        MATRIX_ADMIN_USER_ID = matrix.adminId;
        MATRIX_ADMIN_PASSWORD_FILES = "/run/credentials/matrix-reader.service/matrix_admin_password";
        # Olm/Megolm crypto stores for both reader sessions; must survive restarts.
        MATRIX_READER_STATE_DIR = "${hermesHome}/matrix-reader";
        MATRIX_READER_HTTP_PORT = toString config.PORTS.matrixReader;
      };
      serviceConfig = {
        User = hermes.user;
        LoadCredential = [
          "matrix_password:${config.sops.secrets.${matrix.botPasswordSecret}.path}"
          "matrix_admin_password:${config.sops.secrets.${matrix.adminPasswordSecret}.path}"
        ];
        ExecStart = "${matrixReader}/bin/matrix-reader";
        Restart = "always";
        RestartSec = "10s";
        # The Hermes sandbox (see above), minus what is specific to running the agent itself.
        # MemoryDenyWriteExecute stays off: python-olm's cffi glue does libffi calls at runtime.
        UMask = "0077";
        ProtectSystem = "strict";
        ProtectHome = true;
        TemporaryFileSystem = ["/var/lib:ro"];
        BindPaths = [hermes.stateDir];
        # The notes share, hard read-only for the reader - it only ever reads notes (the Hermes
        # units get the read-write bind, see above).
        BindReadOnlyPaths = lib.optionals cfg.notes.enable [notes-bind];
        InaccessiblePaths = ["-/run/secrets.d" "-/run/secrets" "-/run/docker.sock" "-/run/postgresql" "-/srv" "-/mnt" "-/media"];
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateIPC = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        RestrictSUIDSGID = true;
        LockPersonality = true;
        RestrictRealtime = true;
        RestrictNamespaces = true;
        MemoryDenyWriteExecute = false;
        RemoveIPC = true;
        KeyringMode = "private";
        DevicePolicy = "closed";
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        SystemCallFilter = ["@system-service"];
        SystemCallArchitectures = "native";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
      };
    };

    MODULES.networking.traefik.services.hermes = "${dashboardHost}:${toString config.PORTS.hermesDashboard}";
    # The dashboard refuses any Host header but the address it is bound to (its DNS-rebinding
    # defence), so Traefik sends the backend's own address instead of hermes.<host>.
    services.traefik.dynamicConfigOptions.http.services.hermes.loadBalancer.passHostHeader = false;

    # Per-uid egress filter: the sandbox can't express "these loopback ports only", the
    # firewall can. Applies to the gateway and every command the agent runs (same uid), plus
    # the matrix-reader service. OmniRoute, Synapse and the reader on loopback, DNS anywhere,
    # and the public internet (Google,
    # Microsoft, the providers behind the gateway's key never see this host directly anyway).
    # Nothing else on this host, the tailnet or the LAN.
    networking.firewall.extraCommands = ''
      iptables -w -N hermes-egress 2>/dev/null || iptables -w -F hermes-egress
      iptables -w -C OUTPUT -m owner --uid-owner ${hermes.user} -j hermes-egress 2>/dev/null \
        || iptables -w -I OUTPUT -m owner --uid-owner ${hermes.user} -j hermes-egress
      # Replies on connections someone else opened to Hermes (Traefik -> the dashboard) leave
      # from a hermes-owned socket too; only new outbound connections are filtered.
      iptables -w -A hermes-egress -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
      iptables -w -A hermes-egress -d 127.0.0.1 -p udp --dport ${toString config.PORTS.dns} -j RETURN
      iptables -w -A hermes-egress -d 127.0.0.1 -p tcp --dport ${toString config.PORTS.dns} -j RETURN
      ${lib.concatMapStringsSep "\n" (p: "iptables -w -A hermes-egress -d 127.0.0.1 -p tcp --dport ${toString p} -j RETURN") allowedLocalPorts}
      ${lib.concatMapStringsSep "\n" (r: "iptables -w -A hermes-egress -d 127.0.0.1 -p tcp --dport ${toString r.start}:${toString r.end} -j RETURN") cfg.extraAllowedLoopbackPortRanges}
      # Pinned tailnet destinations consumers declared (extraAllowedTailnetPeers): one
      # ip:port each, RETURNed before the private-range REJECTs - the same deliberate
      # single-hole shape as the paseo funnel rule below, never a range widening.
      ${lib.concatMapStringsSep "\n" (p: ''
          iptables -w -A hermes-egress -d ${p.address} -p tcp --dport ${toString p.port} -m comment --comment "${p.name}" -j RETURN
        '')
        cfg.extraAllowedTailnetPeers}
      ${lib.optionalString config.MODULES.services.paseo-hermes.enable ''
        # paseo-hermes.nix: the Hermes-owned Paseo daemon (uid hermes) dials this host's own
        # relay through the Funnel - the funnel FQDN resolves to this machine's tailnet IP
        # here, so the destination is pinned to hostIP:tcp/${toString config.PORTS.paseoRelayFunnel} instead
        # of widening 100.64.0.0/10. The one and only deliberate hole in the private-range block.
        iptables -w -A hermes-egress -d ${config.MODULES.networking.tailscale.hostIP} -p tcp --dport ${toString config.PORTS.paseoRelayFunnel} -j RETURN
      ''}
      # Gateway api-port sub-chain (port rules filled in by hermes-gateway-api-egress-sync before
      # the REJECTs below; empty chain = no-op). The sub-chain survives the -F above, so a
      # firewall restart keeps the live port without needing a gateway restart.
      ${gatewayApiEgressJump}
      # PLAN §3.4: every blocked lateral move is one LOGged journald line (rate-limited) ->
      # Loki -> Grafana before the REJECTs below. Each LOG carries the SAME -d match as its
      # REJECT: this jail is publicDefault=allow, so public flows fall off the chain end
      # ACCEPTed - an unscoped LOG would label them egress-deny and page the audit alert
      # on normal traffic (the bug class jail.nix documents at its own deny block).
      ${lib.concatMapStringsSep "\n" (r: "iptables -w -A hermes-egress -d ${r} -m limit --limit 6/min -j LOG --log-prefix \"egress-deny-hermes: \"\n      iptables -w -A hermes-egress -d ${r} -j REJECT") privateRanges}
      ${lib.optionalString config.networking.enableIPv6 ''
        # Match IPv4's private-network boundary; public IPv6 remains available.
        ip6tables -w -N hermes-egress 2>/dev/null || ip6tables -w -F hermes-egress
        ip6tables -w -C OUTPUT -m owner --uid-owner ${hermes.user} -j hermes-egress 2>/dev/null \
          || ip6tables -w -I OUTPUT -m owner --uid-owner ${hermes.user} -j hermes-egress
        ip6tables -w -A hermes-egress -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
        ip6tables -w -A hermes-egress -d ::1 -p udp --dport ${toString config.PORTS.dns} -j RETURN
        ip6tables -w -A hermes-egress -d ::1 -p tcp --dport ${toString config.PORTS.dns} -j RETURN
        ${lib.concatMapStringsSep "\n" (p: "ip6tables -w -A hermes-egress -d ::1 -p tcp --dport ${toString p} -j RETURN") allowedLocalPorts}
        ${lib.concatMapStringsSep "\n" (r: "ip6tables -w -A hermes-egress -d ::1 -p tcp --dport ${toString r.start}:${toString r.end} -j RETURN") cfg.extraAllowedLoopbackPortRanges}
        ${lib.concatMapStringsSep "\n" (r: "ip6tables -w -A hermes-egress -d ${r} -j REJECT") ["::1/128" "fc00::/7" "fe80::/10"]}
      ''}
    '';
    networking.firewall.extraStopCommands = ''
      ip6tables -w -D OUTPUT -m owner --uid-owner ${hermes.user} -j hermes-egress 2>/dev/null || true
      ip6tables -w -F hermes-egress 2>/dev/null || true
      ip6tables -w -X hermes-egress 2>/dev/null || true
      iptables -w -D OUTPUT -m owner --uid-owner ${hermes.user} -j hermes-egress 2>/dev/null || true
      iptables -w -F hermes-egress 2>/dev/null || true
      iptables -w -X hermes-egress 2>/dev/null || true
      iptables -w -F ${gatewayApiEgressChain} 2>/dev/null || true
      iptables -w -X ${gatewayApiEgressChain} 2>/dev/null || true
    '';
  };
}
