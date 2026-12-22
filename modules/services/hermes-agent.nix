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

  # Singleton service (matrix-reader.service below), reached over loopback MCP URLs: two
  # processes logged in as the same E2EE device invalidate each other and race on its
  # sqlite crypto store.
  matrixReader = pkgs.writeShellScriptBin "matrix-reader" ''
    exec ${hermes.package.passthru.hermesVenv}/bin/python3 ${./hermes-agent/matrix-reader.py} "$@"
  '';

  # Strips the fork's conditional-repr keys from the on-disk webapp block;
  # incident and mechanics at the hermes-webapp-strip-legacy activation script
  # below.
  stripLegacyWebapp = pkgs.writeShellScriptBin "hermes-webapp-strip-legacy" ''
    exec ${hermes.package.passthru.hermesVenv}/bin/python3 ${./hermes-agent/strip_legacy_webapp.py} "$@"
  '';

  # Restarts the service user's RUNNING user manager when it lacks any of the
  # deliberate userExtraGroups - full rationale at the activation site below.
  healUserManagerGroups = pkgs.writeShellScript "hermes-heal-user-manager" ''
    set -u
    systemctl=${pkgs.systemd}/bin/systemctl
    uid=$(${pkgs.coreutils}/bin/id -u ${hermes.user} 2>/dev/null) || exit 0
    unit="user@$uid.service"
    "$systemctl" is-active --quiet "$unit" || exit 0
    mgr=$("$systemctl" show -p MainPID --value "$unit")
    [ "$mgr" != "0" ] || exit 0
    # The manager's OWN supplementary gids (what every transient unit inherits).
    have=$(${pkgs.coreutils}/bin/tr "\0" " " < /proc/$mgr/status | ${pkgs.gnused}/bin/sed -n "s/^Groups:[[:space:]]*//p")
    for g in ${lib.escapeShellArgs cfg.userExtraGroups}; do
      gid=$(${pkgs.gawk}/bin/awk -F: -v g="$g" '$1 == g {print $3}' /etc/group)
      [ -n "$gid" ] || continue
      case " $have " in
        *" $gid "*) ;;
        *) echo "hermes-agent: user@$uid lacks group $g ($gid) - restarting the manager"
           "$systemctl" restart "$unit"; exit 0 ;;
      esac
    done
  '';

  # The sandbox the Hermes units run in (gateway + the matrix reader's twin shape); the
  # uid and HERMES_HOME are shared, so the egress filter below covers every one of them.
  # 2026-12-19: the deprecated dashboard backend unit (hermes-backend) is gone fleet-wide -
  # the gateway's Webapp (settings.webapp, below) serves the browser workspace from the
  # gateway process itself.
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
    InaccessiblePaths =
      ["-/run/secrets.d" "-/run/secrets" "-/run/docker.sock" "-/run/postgresql" "-/srv" "-/mnt" "-/media"]
      ++ lib.optionals cfg.sshAccess.linger ["/run/user"];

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
    # @pkey needed: @system-service carries no pkey_* on systemd 262 (measured
    # hp 2026-12-12 via `systemd-analyze syscall-filter`) and Chromium >= 140
    # hard-aborts at startup (status=6/ABRT) when its allocator's pkey_alloc is
    # seccomp-killed - how the agent's browser tool died here (kernel audit:
    # SECCOMP uid=971 syscall=330). Three local memory-protection-key
    # syscalls; no fs/net capability.
    SystemCallFilter = ["@system-service" "@pkey"];
    SystemCallArchitectures = "native";
    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
  };

  # The loopback ports Hermes (and every command it runs) may dial; everything else
  # on this host, the tailnet and the LAN is refused - see the firewall block below.
  # Synapse's compat splitter when MAS owns the auth: that is where matrix.clientUrl
  # points and /login actually lives.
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

  # Cron workers attach to the gateway's loopback API, which binds an EPHEMERAL port, so the
  # egress filter below killed cron ("GatewayClientError: no local fallback"). This sub-chain
  # carries the current port, re-synced by the path-triggered hermes-gateway-api-egress-sync
  # units on gateway_state.json writes, plus a timer backstop. Never in the gateway's
  # ExecStartPost: with Type=simple the whole start transaction is bounded by
  # TimeoutStartSec and a waiting post crash-looped hermes-agent on 2026-10-19.
  # Empty chain = no-op, so a stale sync only degrades cron.
  gatewayApiEgressChain = "hermes-gateway-api";

  # audit #7: refresh the minted gateway key into $HERMES_HOME/.env root-side
  # before any reader loads it. Delete-then-append keeps the line unique (the fork's
  # docs warn a secret file must not enter .env twice); a not-yet-minted file is a
  # warning not a failure (the seed unit mints it in the same switch's start phase).
  # This rewrite channel is what the fork's .env semantics force: .env OVERRIDES the
  # process environment, so a systemd EnvironmentFile= would be masked by the stale
  # activation-time line.
  #
  # The apiKeyFile twin is a DOTENV file - its content is already the full
  # `OMNIROUTE_API_KEY=sk-...` line, appended VERBATIM. (Measured hp 2026-11-26: an
  # earlier version printf-prefixed it, double-keying the line -> every omniroute
  # request 401'd; the interactive `hermes` CLI died with it.)
  #
  # Runs at EVERY hermes-agent start (ExecStartPre below) AND after every activation
  # (the refresh service further down). The second hook is load-bearing: the fork's
  # activation rewrites .env from the sops template, which with apiKeyFile set
  # carries no OMNIROUTE line - any switch that does not restart the unit silently
  # deletes the key (measured hp 2026-11-26: switch #2 of a deploy dropped it and
  # the gateway degraded until the next unit start).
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

  # The agent's + cron's + admin shells' tool set, merged exactly once here: a
  # consumer writing `systemd.services.hermes-agent.path` directly would replace
  # the whole list. Capability modules feed their tools through the options this
  # module reads (extraPackages / agentToolFeeds).
  agentTools = with pkgs;
    [
      poppler-utils # pdftotext, pdfimages, pdfinfo
      pdfgrep
      jq
      (tesseract.override {enableLanguages = cfg.ocrLanguages;}) # scanned-PDF OCR
      # This nixpkgs' plain ffmpeg is the full build (libx264/x265, freetype/drawtext),
      # verified against the locked flake's derivation - no need for ffmpeg-full here.
      ffmpeg
    ]
    ++ cfg.extraPackages;

  # The notes share bind (see the notes options): the sandbox sees stateDir and nothing
  # else, so the share is bind-mounted into it. "-" = keep the unit up when the folder
  # is not materialised yet.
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

    userExtraGroups = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["music"];
      description = ''
        Deliberate supplementary GROUPS on the hermes account itself (user-DB),
        so contexts outside the units' namespaces - herdr's hc-* terminal panes
        in the user manager - share them. Keep it minimal: everything else
        belongs in a unit's SupplementaryGroups, which this module forces to []
        on the account by design.
      '';
    };

    model = mkOption {
      type = types.str;
      default = "futurelab/main";
      description = ''
        Default model, spelled the way the OmniRoute gateway lists it (the same
        connection-prefixed id every harness uses). Any other model the API key
        may use can be picked per chat with `/model`.
      '';
    };

    modelContextLength = mkOption {
      type = types.nullOr types.ints.positive;
      default = (config.MODULES.services.modelCatalog.lookup cfg.model).contextLength or null;
      defaultText = lib.literalExpression "the fleet model catalogue's contextLength for MODULES.services.hermes-agent.model";
      description = ''
        Context window pinned for `model` in Hermes' provider config. Authoritative
        over whatever the gateway reports, so Hermes compresses at the fleet
        catalogue's number (the same entry omp/paseo use) instead of a wildcard
        route's guess. null omits the pin.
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
        Model ids that get a per-model context_length pin in Hermes' provider
        config, on TOP of live /model discovery (the whole gateway listing stays
        switchable; these rows just arrive pre-described). Needed because the
        picker's probe is disk-cached and served at any age (measured in the
        fork's models.py 2026-12-12: hp's cache row was 30 days old), so without
        pins a fresh gateway model compresses at Hermes' name-guess window.
        Defaults to the fleet model catalogue (chat rows with a stated
        contextLength; Rule 2 - the numbers stay in model-catalog.nix).
      '';
    };

    apiKeySecret = mkOption {
      type = types.str;
      default = "omniroute_api_key";
      description = ''
        sops secret holding the OmniRoute inference key Hermes authenticates with
        (its dashboard ACL scopes the switchable models). Defaults to the shared
        fleet key; a dedicated per-agent key is the cheap scoping step. Superseded
        on the gateway host by `apiKeyFile` (audit #7).
      '';
    };

    apiKeyFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = lib.literalExpression "config.MODULES.services.omniroute.keys.hermes.envFilePath";
      description = ''
        Path to a dotenv file holding the OmniRoute key as one
        `OMNIROUTE_API_KEY=sk-...` line. Set on the GATEWAY host to ride a
        nix-minted per-service key (MODULES.services.omniroute.keys - audit #7);
        the shared key's sops mount is then dropped. null (default) = the
        apiKeySecret sops behavior.
        Rotation: the fork rewrites .env on EVERY activation, so a re-minted value
        lands with another switch; the first activation after enabling runs BEFORE
        the seed unit's first mint - restart hermes-agent once after that mint.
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
        Loopback TCP PORT RANGES (inclusive) the hermes uid may dial beyond the
        single-port allowlist - the agent's own dev-loop (it builds web apps and
        must curl them end-to-end, owner handoff 2026-12-12). The chain is
        owner-uid-matched so this cannot widen another user's reach; keep ranges
        narrow and prefer a service's own single port when one exists.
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
        units alongside the stateDir, notes share and apiKeyFile binds (consumers:
        hermes-desktop's X socket + runtime dir). A `-` prefix keeps the unit up when
        the source is absent. This feed option exists because two modules writing the
        same serviceConfig BindPaths leaf is an eval-time conflict.
      '';
    };

    extraAllowedUsers = mkOption {
      type = types.listOf types.str;
      default = [];
      example = lib.literalExpression ''[ "@coroot:''${config.MODULES.services.matrix.serverName}" ]'';
      description = ''
        Additional Matrix IDs the gateway authorizes as senders, appended to
        MATRIX_ALLOWED_USERS (the admin account). Consumers that legitimately wake
        the agent with agent turns use this instead of widening
        GATEWAY_ALLOW_ALL_USERS (coroot-alerts.nix admits the @coroot alert bot).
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
        Pinned tailnet egress holes for the agent: each entry is ONE destination
        ip:port RETURNed BEFORE the private-range REJECTs (publicDefault=allow
        jail, destination pinned, never a range widening). Consumers that give
        Hermes a tailnet data source append theirs (coroot-alerts.nix pins the
        Coroot server's API port).
      '';
    };

    backgroundReview = mkEnableOption ''
      Hermes' background self-review thread (re-reads the whole conversation after a
      turn to curate skills/memory). Off fleet-wide: measured 2026-11-27 the review
      calls queue behind interactive traffic on the gateway's 4-slot semaphore, time
      out as 503 SEMAPHORE_TIMEOUTs, and their retries triple the offered load - zero
      reviews completed 03:30-12:00 while producing ~115 failed/retry lines (owner
      ask: keep the cap at 4, trim hermes' load).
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
        Packages appended to the agent's tool set: on the Hermes units' PATH and in
        environment.systemPackages. Capability modules that OWN agent-side tools
        feed through it (agent-documents' office CLI set, hermes-desktop's X tools).
      '';
    };

    agentToolFeeds = mkOption {
      type = types.listOf types.package;
      default = [];
      internal = true;
      example = lib.literalExpression "config.MODULES.services.agentDocuments.unitToolFeeds";
      description = ''
        Packages on the UNITS' closed PATH (`path =`) only, NOT in
        environment.systemPackages - for tool names that collide with a
        system-profile provider (agent-documents' `python` shim vs the akos
        profile's jupyter python3, users/akos.nix; `path =` prepends and shadows).
      '';
    };

    notes = {
      enable = mkEnableOption ''
        a Syncthing-maintained notes share inside the agent's sandbox: bind-mounted into
        <stateDir>/notes, writable by file modes - the WHOLE vault (share root 2775, pulls
        0664), because the agent is the owner's co-editor, not a guest with a playpen
        (owner call 2026-11-27, replacing the old agent-only `hermes/` folder +
        grant/revoke doctrine). The share itself is wired up per-host through
        MODULES.services.syncthing.shares
      '';

      editableShares = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["attachments"];
        description = ''
          Share-relative directory names that ALSO get the agent-write treatment
          (tmpfiles creates them 2775; new files inherit group-write via syncthing's
          UMask=0002). Only needed for trees arriving from devices without the fleet
          umask (e.g. a phone whose umask 022 lands 0644); everything created on this
          host is 0664 anyway.
        '';
      };

      shareDir = mkOption {
        type = types.str;
        default = "/var/lib/notes";
        description = ''
          Where this host's syncthing keeps the notes share. Deliberately next to the
          other /var/lib shares rather than inside the hermes state dir: a share under
          /var/lib/hermes would mean either a group-writable hermes home (a
          network-facing daemon could delete the agent's state) or an execute-only
          POSIX ACL, which these ZFS datasets do not support. World-readable for the
          same reason dashboardsDir is: inside the agent's user namespace foreign uids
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
        a host-side bind of the notes share onto <stateDir>/notes, so a plain shell on the
        host (root ssh, `ls /var/lib/hermes/notes`) sees the vault too. Without it that path
        is only the empty mountpoint - the merged view exists solely inside the Hermes units'
        mount namespaces - and on hp 2026-11-26 the owner read the empty dir as data loss.
        The bind stacks the same source the units already use, so agent-side nothing changes.
      '';
    };

    # The Webapp: the gateway process serves the full browser workspace itself -
    # the fork's replacement for the deprecated web dashboard
    # (gateway/webapp_listener.py). ONE stable listener on PORTS.hermesWebapp
    # inside hermes-agent.service, bundle from the store (the read-only store is
    # exactly why `hermes webapp`'s build step must never run). The Webapp IS the
    # gateway, so browser and Matrix/cron share one conversation and one queue.
    # Sign-in (web_server_boundary.should_require_auth): loopback binds are
    # local-only, a non-loopback `webapp.public_url` engages the gate - served
    # through Traefik we set it and ride the dashboard's basic-auth provider.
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
    # Why that account and not root: the gateway's interactive client authenticates
    # its control socket by peer uid (hermes_cli/gateway_runtime_discovery.py:
    # SO_PEERCRED must equal the caller's uid) and resolves config through
    # $HOME/.hermes - so only the hermes uid can ATTACH to the live agent (measured
    # on hp 2026-11-10: `hermes gateway attach` as hermes returns state:"ready";
    # as root there is not even a `hermes` on PATH). The pane/terminal story on top
    # of it is herdr - see MODULES.services.herdr (hosts/hp wires both).
    sshAccess = {
      enable = mkEnableOption ''
        SSH login for the Hermes service account itself (authorized keys via
        sshAccess.authorizedKeys), so an interactive terminal - ssh/mosh from the
        laptop, or a hub-dialed herdr session from the phone - runs `hermes` AS the
        gateway's uid and attaches to the live agent
      '';

      linger = mkEnableOption ''
        a persistent user manager for SSH-launched tools such as herdr-core.
        Hermes services keep the user bus masked so scheduled workers stay in their sandbox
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
          /etc/ssh/authorized_keys.d/<user>, NOT $HOME/.ssh: the home IS the stateDir
          and upstream creates it 2770, which sshd's StrictModes rejects for pubkey
          auth - the .d lookup skips that check (measured on hp 2026-11-10: login OK
          against the untouched 2770). What bounds this account is exactly what bounds
          the agent: uid egress through the hermes-egress chain and no sudo.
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
      # mautrix[encryption] for the Matrix adapter and the matrix-reader MCP server (both
      # run on this venv). The gateway's own E2EE stays off (MATRIX_E2EE_MODE below);
      # the reader is the one that decrypts.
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
            # Canonical clientBaseUrl (omniroute.nix) since 2026-12-22 - was the
            # loopback port. The jail permits this by design: akosp.app resolves to
            # Cloudflare's edge (public internet), and the hermes-egress chain is
            # publicDefault=allow, so public flows fall through to ACCEPT exactly
            # like the futurelab direct URL always has. No widening: the loopback
            # spelling only existed because omniroute.hp resolved to this box's own
            # tailnet IP, which the jail rejects; the failover-following public URL
            # never touches the reject ranges. Trade, stated: with the lab internet
            # down hermes loses the gateway even while the gateway runs beside it
            # (the old loopback survived that); accepted for DRBD-takeover survival,
            # which loopback could not give in the split-placement case (gateway on
            # akos01, hp up).
            api = config.MODULES.services.omniroute.clientBaseUrl;
            key_env = "OMNIROUTE_API_KEY";
            transport = "chat_completions";
            default_model = cfg.model;
            # What /model offers: whatever this key may use, straight from the gateway.
            discover_models = true;
            # Per-model metadata pins (NOT an allowlist - the fork's
            # _models_config_is_allowlist treats a mapping as metadata, only
            # list/string shapes pin the picker; verified against hp's live
            # config.yaml). Every pickerModels id gets the catalogue's context
            # window; see pickerModels for why the pins exist.
            models =
              lib.listToAttrs (map (n: {
                name = n;
                value.context_length =
                  (config.MODULES.services.modelCatalog.lookup n).contextLength or null;
              }) (lib.filter (n: (config.MODULES.services.modelCatalog.lookup n).contextLength or null != null) cfg.pickerModels))
              # cfg.model's pin last: a host modelContextLength override must win
              # over the catalogue-derived pickerModels row for the same id (and a
              # model outside the catalogue still gets its pin).
              // lib.optionalAttrs (cfg.modelContextLength != null) {
                ${cfg.model}.context_length = cfg.modelContextLength;
              };
          };
        };
        # Commands run in this service's own sandbox (see serviceConfig below), not a container:
        # the Google skills work by running commands, and a rootless container
        # runtime would need the setuid helpers and user namespaces the sandbox takes away.
        terminal.backend = "local";
        # The switch must be written explicitly: the fork fail-OPENS when the key is
        # absent (agent/background_review.py's task.get("enabled", default=True)).
        # Measured rationale on the option.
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

      # Loopback HTTP, not stdio: stdio would give every Hermes unit its own reader
      # (see the matrix-reader let binding for the singleton reason).
      mcpServers.matrix-reader = {
        url = "http://127.0.0.1:${toString config.PORTS.matrixReader}/mcp";
      };

      # backend.mode stays the fork's "none": the deprecated `hermes dashboard` backend
      # (and with it the hermes-backend unit the fork generates only for a non-none mode)
      # is replaced by the gateway's Webapp - the fork's own
      # `hermes gateway migrate --backends` refuses to touch Nix units and instructs
      # exactly this config shape (owner ask 2026-12-19).
    };
    services.hermes-agent.settings.dashboard = {
      # The sign-in provider the Webapp rides (webapp_listener reuses the dashboard's
      # basic-auth): a single username, password + session secret from the env file
      # (HERMES_DASHBOARD_BASIC_AUTH_*). Hermes' docs rate this provider for trusted
      # networks / VPNs, which is what this is - it is never on the Funnel side.
      # dashboard.public_url is NOT set: it named the dead hermes.hp; the Webapp's own
      # gate engages from webapp.public_url below (a stale copy of the old value may
      # linger in config.yaml - the fork's merge never deletes - but it is inert: it
      # only widens Host acceptance for a name nothing serves the app under).
      basic_auth.username = "akos";
    };

    # The gateway reads providers/model from config.yaml AT START ONLY (the fork
    # carries no config-change reload), and config.yaml lives under /var/lib, so a
    # settings-only switch never touches the unit file. Trigger narrowly on the
    # model identity - a trigger over the whole rendered settings would restart the
    # gateway on every unrelated settings switch (same lesson as the webapp trigger).
    systemd.services.hermes-agent.restartTriggers =
      [
        (pkgs.writeText "hermes-model-trigger" (builtins.toJSON [
          cfg.model
          cfg.modelContextLength
          cfg.pickerModels
        ]))
      ]
      # The webapp trigger (below), merged here because both write this same list leaf.
      ++ lib.optionals cfg.webapp.enable [
        (pkgs.writeText "hermes-webapp-trigger" (builtins.toJSON cfg.webapp))
      ];

    # The webapp listener decides its bind at gateway START, so enabling it needs
    # its own trigger (rides the list above; scoped to the webapp options for the
    # same reason as the model trigger).
    # NOT mkIf: services.hermes-agent.settings is a deepConfigType that folds RAW
    # attrsets (recursiveUpdate), so a nested conditional's internal repr
    # (`_type: if`) landed in config.yaml verbatim and the listener saw no enabled
    # block (measured on hp 2026-12-12). The fork's own consumers use
    # lib.optionalAttrs for exactly this reason.
    services.hermes-agent.settings.webapp =
      (
        if cfg.webapp.enable
        then {
          enabled = true;
          host = "127.0.0.1";
          # The PORTS registry row IS the fork's DEFAULT_PORT (9120).
          port = config.PORTS.hermesWebapp;
        }
        else {enabled = false;}
      )
      // lib.optionalAttrs (cfg.webapp.enable && cfg.webapp.exposeTailnet) {
        # The non-loopback public URL ENGAGES the sign-in gate (the fork's
        # June-2026 hardening refuses to trust a loopback-only bind); the gate is
        # the dashboard's basic_auth above - the same credential hermes-app.hp asks for.
        public_url = traefik.urlOf "hermes-app";
      };

    # Self-heal the additive-merge trap the mkIf leak left behind (measured
    # 2026-12-12): the fork's activation merge never deletes, so a poisoned webapp
    # block survives every later fixed deploy, and a settings-only change does not
    # move the restart trigger - the gateway boots poisoned forever. The fork merges
    # config.yaml at activation (before any unit starts) and a start does NOT
    # rewrite it, so strip-then-start is deterministic and the merge re-adds the
    # clean nix keys right after.
    system.activationScripts.hermes-webapp-strip-legacy = lib.mkIf cfg.webapp.enable (lib.stringAfter
      ["users"]
      ''
        [ ! -f ${hermesHome}/config.yaml ] || ${stripLegacyWebapp}/bin/hermes-webapp-strip-legacy ${hermesHome}/config.yaml || true
      '');

    # A RUNNING user manager keeps the credentials it was started with: NixOS
    # activation rewrites /etc/passwd but never restarts user@<uid>, so every
    # hc-* transient unit spawned afterwards (herdr's terminal panes - they
    # take groups from the manager, not from the units) keeps the STALE group
    # set (measured 2026-12-20: user@971 alive since Dec 14, terminals stuck
    # at groups=hermes after music joined the account; state.db writes died
    # "readonly database"). Heal it: if the live manager is missing any
    # userExtraGroups gid, restart the manager. Cost: herdr hold panes die on
    # the switch that changes these groups - correct, since the alternative is
    # silently broken agent terminals forever.
    system.activationScripts.hermes-user-manager-groups =
      mkIf
      (cfg.enable && cfg.userExtraGroups != [])
      (lib.stringAfter ["users"] ''
        ${healUserManagerGroups} || true
      '');

    # Service-graph doctrine: no new edge. Tailnet clients dial Traefik's 443
    # (builtin https-tailnet edge); Traefik's proxy hop is loopback, exempt
    # from the iifname-gated chains, and the listener never dials out.
    # (Dotted form: the attrset-leaf `services = {...}` below owns that option;
    # both spellings of the same leaf is THE redefine trap of AGENTS.md.)
    MODULES.networking.traefik.services.hermes-app =
      mkIf (cfg.webapp.enable && cfg.webapp.exposeTailnet) "127.0.0.1:${toString config.PORTS.hermesWebapp}";

    # WARNING for anyone adding leaves near here: a `a.b.c = mkIf false x`
    # definition drops the leaf but keeps the EMPTY intermediate attrsets in the
    # merged freeform attrs. With webapp off, the three leaves below used to
    # emit an empty `[http.services.hermes-app.loadBalancer]`, and Traefik 3.8
    # rejected the whole dynamic file ("loadBalancer cannot be a standalone
    # element") - every *.hp vhost 404'd (hp incident 2026-12-19; a /run
    # repair pin had hidden it since Dec 17). The generator now prunes empty
    # tables fleet-wide - see modules/networking/traefik.nix pruneEmpty.
    #
    # The host-header defence (_is_accepted_host): Traefik sends the backend address
    # (the defence's first branch) instead of trusting which set webapp.public_url
    # lands in - the dashboard precedent above.
    services.traefik.dynamicConfigOptions.http.services.hermes-app.loadBalancer.passHostHeader =
      mkIf (cfg.webapp.enable && cfg.webapp.exposeTailnet) false;

    # Measured 2026-12-17: the initial renderer eagerly loads a 3.3 MB main
    # bundle plus transport/SDK chunks, all sent uncompressed over HTTPS.
    # Compress static code/fonts only: never buffer chat streams or compress
    # authenticated HTML/JSON together with reflected input.
    services.traefik.dynamicConfigOptions.http.middlewares.hermes-app-assets.compress = mkIf (cfg.webapp.enable && cfg.webapp.exposeTailnet) {
      encodings = ["gzip"];
      includedContentTypes = ["text/javascript" "application/javascript" "text/css" "font/ttf" "font/woff" "font/woff2"];
    };
    services.traefik.dynamicConfigOptions.http.routers.hermes-app.middlewares =
      mkIf (cfg.webapp.enable && cfg.webapp.exposeTailnet) ["hermes-app-assets"];

    # The gateway key + the bot's password (same underlying value as in matrix.nix),
    # rendered into the env file the module copies into $HERMES_HOME/.env at
    # activation. audit #7 (2026-11-14): with apiKeyFile set the shared fleet key
    # drops out of this path entirely; the minted key enters .env at every GATEWAY
    # START instead (the ExecStartPre refresh on the unit below) - the only channel
    # both correct and restart-fresh under the fork's .env semantics (see the
    # gatewayKeyRefresh let binding).
    sops.secrets.${cfg.apiKeySecret} = mkIf (cfg.apiKeyFile == null) {};
    sops.secrets.${cfg.dashboardPasswordSecret} = {};
    sops.secrets.${cfg.dashboardSessionSecret} = {};
    sops.templates."hermes.env" = {
      content =
        lib.concatStringsSep "\n"
        (
          # The gateway key rides here only on the sops path; with apiKeyFile set the
          # minted key enters .env via the ExecStartPre refresh (exactly one
          # OMNIROUTE_API_KEY line per source - a stale placeholder would win over
          # the real value against a not-yet-minted file).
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
      restartUnits = ["hermes-agent.service"];
    };

    # The agent's tool set is also handy in admin shells; the units run a closed
    # PATH and do not use this.
    environment.systemPackages = agentTools;

    systemd.tmpfiles.rules = lib.optionals cfg.notes.enable (
      [
        # The share itself: setgid so files syncthing lands in it inherit group=hermes, and
        # 2775 so the agent can create/replace anywhere in the vault (owner call 2026-11-27;
        # world-readable still carries reads inside the agent's user namespace, where foreign
        # uids show up as nobody).
        "d ${cfg.notes.shareDir} 2775 ${cfg.notes.shareOwner} ${hermes.group} - -"
        # Recursive OWNERSHIP fix (modes untouched): folders the AGENT creates are
        # hermes:hermes, and syncthing (deliberately not in the hermes group, least
        # privilege - see syncthing.nix's UMask comment) then can't write its
        # .syncthing.<name>.tmp into them (hp 2026-11-30, vault drift since the
        # 11-27 restructure). Z re-asserts shareOwner over the whole tree on every
        # boot/switch; no ACLs - hp's zroot is acltype=off and setfacl EOPNOTSUPP'd.
        # The continuous version of this rule is the hermes-notes-perms timer below.
        "Z ${cfg.notes.shareDir} - ${cfg.notes.shareOwner} ${hermes.group} - -"
      ]
      ++ map (d: "d ${cfg.notes.shareDir}/${d} 2775 ${cfg.notes.shareOwner} ${hermes.group} - -") cfg.notes.editableShares
    );

    # The standing version of the tmpfiles rules above, on a timer: the Z line only
    # runs at boot/switch and hp 2026-12-12 proved the gap is real (the agent created
    # folders 0700, syncthing's scans stuck at "permission denied" until the next
    # activation). Every few minutes: ownership back to shareOwner:hermes over the
    # tree and 2775 on EVERY directory (the `d` rules only reach the root +
    # editableShares). File modes stay untouched: 0600 files are the agent's drafts,
    # and syncthing replaces files by rename-through-the-directory, so directory
    # perms are all the sync needs. Root-side (+); idempotent, so no restartUnits.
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
        # 5min repair loop; the tools are silent by design, so warning drops only
        # systemd's per-run bookkeeping (49 kB/day on hp, measured 2026-12-17).
        LogLevelMax = "warning";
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
    # See notes.hostView: a real bind so the HOST sees the vault at the agent's path,
    # not just the empty mountpoint. Ordered before the Hermes units so their
    # namespace copies mount on the same source regardless of who gets there first;
    # wantedBy multi-user + After tmpfiles because the bind's SOURCE is created by
    # the tmpfiles rules above (a local-fs-time mount would race them on a fresh
    # host). Deliberately NO tmpfiles rule for the mountpoint: once the bind is live
    # the mountpoint IS the share root, and tmpfiles `d` runs after local-fs - its
    # 0755-hermes first draft would have re-chmod'd the mounted vault out from under
    # syncthing. A declared .mount carries no [Install] section, so the companion
    # oneshot below creates the mountpoint instead.
    systemd.mounts = lib.optionals (cfg.notes.enable && cfg.notes.hostView) [
      {
        name = notesViewMountUnit;
        what = cfg.notes.shareDir;
        where = "${hermes.stateDir}/notes";
        type = "none";
        options = "bind";
        wantedBy = ["multi-user.target"];
        after = ["systemd-tmpfiles-setup.service"];
        before = ["hermes-agent.service"];
      }
    ];

    systemd.services."var-lib-hermes-notes-mountpoint" = lib.mkIf (cfg.notes.enable && cfg.notes.hostView) {
      description = "Create the mountpoint of ${notesViewMountUnit}";
      # CAPITAL keys: lowercase execStart renders verbatim into [Service] and
      # systemd refuses the unit ("Unknown key 'execStart'... Refusing" -
      # systemd-analyze verify on hp 2026-12-12).
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.coreutils}/bin/mkdir -p ${hermes.stateDir}/notes";
      };
      # THE DEFAULT DEPENDENCIES ARE A BOOT KILLER HERE (measured on hp
      # 2026-12-20): mount units default-order Before=local-fs.target, but a
      # plain service defaults to After=sysinit.target basic.target - and
      # sysinit runs AFTER local-fs. The resulting cycle
      # (mount -> mountpoint -> sysinit -> ... -> local-fs -> mount) makes
      # systemd DELETE an arbitrary job from the boot transaction to break it:
      # this boot it deleted docker.socket, so dockerd never started and
      # omniroute crash-looped "docker API ... no such file or directory"
      # (bad gateway on omniroute.hp) until docker was started by hand.
      # DefaultDependencies=no leaves exactly the wantedBy+Before edges above:
      # the helper joins only the mount's transaction (nixpkgs' own pattern
      # for bind-mount mountpoint units).
      unitConfig.DefaultDependencies = "no";
      wantedBy = [notesViewMountUnit];
      before = [notesViewMountUnit];
    };

    # The SSH account can keep a user manager for Herdr. The service sandbox hides
    # its sockets so cron falls back to plain children of the gateway. The login shell,
    # however, MUST be real: Paseo exports the passwd shell as $SHELL into every agent
    # it spawns and Hermes' terminal tool runs commands through it - a forced nologin
    # killed every terminal() call. bash as login shell opens nothing: no password, no
    # groups, and keys only if sshAccess is on.
    # The passwd-groups force below is the jail doctrine (no accidental wheel/
    # users membership from stray modules) - but it also blocks the ONE grant
    # that must exist OUTSIDE the unit's namespaces: herdr's terminal panes run
    # as hc-* transient units in the hermes USER manager, which take groups
    # from the user DB, not from hermes-agent.service's SupplementaryGroups
    # (measured 2026-12-20: an agent terminal was `groups=hermes` only and its
    # state.db writes died "readonly database"). Consumers feed the deliberate
    # exceptions through this option - same trust level as the unit lines.
    users.users.${hermes.user} =
      {
        shell = mkForce "${pkgs.bash}/bin/bash";
        linger = mkForce cfg.sshAccess.linger;
        extraGroups = mkForce cfg.userExtraGroups;
        # The hermes CLI on the service user's per-user profile so Paseo terminal
        # profiles can launch `hermes chat`/`--tui` as this user (HERMES_HOME and
        # the gateway key come from the daemon's environment).
        packages = [hermes.package];
      }
      // lib.optionalAttrs cfg.sshAccess.enable {
        # Rendered to /etc/ssh/authorized_keys.d/${hermes.user} - the only key
        # lookup that works through the group-writable 2770 stateDir home (see the
        # option docs). The hub's ssh hop is pinned by modules/services/herdr.nix.
        openssh.authorizedKeys.keys = cfg.sshAccess.authorizedKeys;
      };

    systemd.services.hermes-agent = {
      after = [config.services.matrix-synapse.serviceUnit "omniroute.service" "matrix-provision-users.service" "matrix-reader.service"];
      wants = ["matrix-provision-users.service" "matrix-reader.service"];

      # The Hermes units run with a closed PATH (systemPackages is not in it), so
      # every tool terminal() or cron may execute must be listed on the unit.
      path = agentTools ++ cfg.agentToolFeeds;

      serviceConfig =
        sandbox
        // optionalAttrs (cfg.notes.enable || cfg.apiKeyFile != null || cfg.extraSandboxBinds != []) {
          # The notes share is bound read-write; write access is carried by the file
          # modes (2775 everywhere since the owner call of 2026-11-27, pulls 0664 -
          # the kernel still denies the hermes uid anything outside the group bits).
          # What modes cannot enforce: the units run UMask=0077, so agent-written
          # files are 0600 and invisible to syncthing as `other` - the agent's notes
          # workflow chmods its own files 644 as it writes them.
          #
          # audit #7: the minted key gets a READ-ONLY bind (TemporaryFileSystem masks
          # /var/lib, so without it the root-side ExecStartPre could not see the key;
          # ro + 0600-root means only that pre-step reads it). `-` prefix: absent yet
          # = start anyway.
          #
          # It MUST be BindReadOnlyPaths, NOT `BindPaths=<src>:<dst>:ro`: systemd
          # 260.5 (measured hp 2026-11-26) rejects the trailing `ro` flag and DROPS
          # THE WHOLE BIND - the rotation channel was silently dead since at least
          # Nov 24 until this spelling. The flagless BindPaths entries (stateDir,
          # notes src:dst, X11, desktop) mount fine.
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
        # audit #7: root-side refresh into .env before the gateway's env loads.
        // lib.optionalAttrs (cfg.apiKeyFile != null) {
          ExecStartPre = "+${gatewayKeyRefresh}";
        };
    };

    # Re-assert the minted key line AFTER every activation: switch-to-configuration
    # restarts sysinit-reactivation.target at the end of every successful switch
    # (herdr.nix doctrine), and the fork's own activation - which rewrites .env
    # WITHOUT the OMNIROUTE line on the apiKeyFile path - runs earlier, so this unit
    # always sees the file after the fork touched it. The gateway re-reads .env per
    # request, so no restart is needed.
    systemd.services."hermes-gateway-key-refresh" = lib.mkIf (cfg.apiKeyFile != null) {
      description = "Re-assert the minted gateway key in $HERMES_HOME/.env after activation";
      wantedBy = ["multi-user.target" "sysinit-reactivation.target"];
      serviceConfig = {
        Type = "oneshot";
        # NO RemainAfterExit (hp incident 2026-12-16): with it the unit stays
        # `active (exited)` across activations, and re-reaching
        # sysinit-reactivation.target never starts an already-active unit - the
        # 12:14 switch's fork-side .env rewrite therefore dropped the OMNIROUTE
        # line with no re-assert, and Hermes 401'd on every request ("custom
        # rejected the credentials" on the phone). Plain oneshot ends inactive,
        # so every reactivation runs it for real.
        ExecStart = gatewayKeyRefresh;
      };
    };

    # The gateway records its freshly-bound loopback api port in gateway_state.json on
    # every start; sync the egress allow-rule OUT of the gateway's start transaction
    # (a waiting ExecStartPost exceeded TimeoutStartSec and crash-looped the gateway,
    # 2026-10-19): a oneshot triggered on that file's changes, timer as backstop.
    # Each run is one non-blocking check.
    systemd.services.hermes-gateway-api-egress-sync = {
      description = "Allow hermes egress to the gateway's current loopback API port";
      after = ["firewall.service"];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${syncGatewayApiEgress}/bin/hermes-egress-sync-gateway-api";
        # 2min backstop timer + every gateway restart; the script's only output is
        # stderr failures (kept: level err), everything else is systemd's 4-line
        # per-run bookkeeping - 268 kB/day on hp, measured 2026-12-17.
        LogLevelMax = "warning";
      };
      # Fail-soft by design, so the default start-limit must not weaponize that
      # softness: measured 2026-12-12, a double gateway restart churned
      # gateway_state.json fast enough to trip it and the FAILED unit rolled back
      # the whole activation. Two iptables commands cannot merit a rollback.
      unitConfig.StartLimitIntervalSec = 0;
    };

    systemd.paths.hermes-gateway-api-egress-sync = {
      description = "Sync hermes egress rule when the gateway advertises a new API port";
      wantedBy = ["multi-user.target"];
      # The PATH's own counter of triggered-unit starts - where the limit that
      # latched on 2026-12-12 lived (see the service note).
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

    # (No hermes-backend unit: the fork generates one only for backend.mode != "none",
    # and the fleet retired the deprecated dashboard on 2026-12-19 - the Webapp lives
    # inside hermes-agent.service. Consumers that used to widen its sandbox - gymlog,
    # vault-search, music, hermes-desktop, coroot-alerts - carry the same settings on
    # hermes-agent.service alone.)

    # The Matrix reader: both E2EE sessions (@hermes read+DM-to-admin, @akos
    # read-only) as one loopback MCP server - the single owner of those devices and
    # crypto stores. Runs as the hermes user, so the egress chain below covers it too.
    systemd.services.matrix-reader = {
      description = "Hermes Matrix reader (E2EE MCP server on loopback)";
      after = [config.services.matrix-synapse.serviceUnit];
      requires = [config.services.matrix-synapse.serviceUnit];
      wantedBy = ["multi-user.target"];
      # UpheldBy, not just wantedBy: stopping Synapse pulls this down as a Requires=
      # dependent, but a NixOS activation only (re)starts units *it* changed - an
      # unchanged dependent stays dead across every later switch (hp 2026-10-26 22:54:
      # a switch stopped the reader mid Synapse churn and four further switches never
      # brought it back; Hermes was chat-blind for 21 h). The reader backs off against
      # a warming homeserver, so no crash-loop.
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
        # The Hermes sandbox shape, minus agent-specific parts.
        # MemoryDenyWriteExecute stays off: python-olm's cffi glue does libffi calls at runtime.
        UMask = "0077";
        ProtectSystem = "strict";
        ProtectHome = true;
        TemporaryFileSystem = ["/var/lib:ro"];
        BindPaths = [hermes.stateDir];
        # Notes share, hard read-only: the reader only ever reads notes.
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

    # The deprecated name, kept alive for bookmarks only: https://hermes.hp now 301s to
    # the Webapp (owner ask 2026-12-19 - the dashboard behind the name is gone, the app
    # lives at hermes-app.hp). Needs a DNS answer (dnsmasq address= via dns.aliases) so
    # step-ca can issue the cert and browsers can find the redirect; Traefik answers the
    # router itself, no backend service (noop@internal).
    MODULES.networking.dns.aliases = mkIf (cfg.webapp.enable && cfg.webapp.exposeTailnet) ["hermes"];
    services.traefik.dynamicConfigOptions.http.middlewares.hermes-legacy-redirect.redirectRegex =
      mkIf (
        cfg.webapp.enable && cfg.webapp.exposeTailnet
      ) {
        permanent = true;
        # Go-expand replacement: $1 re-emits the old path (it always carries the
        # leading slash, so none is added here).
        regex = "^https://hermes\\.hp(/.*)?$";
        replacement = "https://${traefik.hostOf "hermes-app"}$1";
      };
    services.traefik.dynamicConfigOptions.http.routers.hermes-legacy =
      mkIf (
        cfg.webapp.enable && cfg.webapp.exposeTailnet
      ) {
        rule = "Host(`${traefik.hostOf "hermes"}`)";
        entryPoints = ["websecure"];
        service = "noop@internal";
        middlewares = ["hermes-legacy-redirect"];
        tls.certResolver = "stepca";
      };

    # Per-uid egress filter: the sandbox can't express "these loopback ports only", the
    # firewall can. Applies to the gateway, every command the agent runs (same uid),
    # and the matrix-reader: loopback allowlist + DNS + the public internet; nothing
    # else on this host, the tailnet or the LAN.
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
      # Pinned tailnet destinations consumers declared (extraAllowedTailnetPeers):
      # one ip:port each, RETURNed before the private-range REJECTs.
      ${lib.concatMapStringsSep "\n" (p: ''
          iptables -w -A hermes-egress -d ${p.address} -p tcp --dport ${toString p.port} -m comment --comment "${p.name}" -j RETURN
        '')
        cfg.extraAllowedTailnetPeers}
      ${lib.optionalString config.MODULES.services.paseo-hermes.enable ''
        # paseo-hermes.nix: the Hermes-owned Paseo daemon (uid hermes) dials this host's own
        # relay through the Funnel - the funnel FQDN resolves to this machine's tailnet IP
        # here, so the destination is pinned to hostIP:tcp/${toString config.PORTS.paseoRelayFunnel} instead
        # of widening 100.64.0.0/10. A deliberate hole in the private-range block.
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
