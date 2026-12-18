# Coroot - full-stack observability: an eBPF agent on every host it should see, plus a
# central server (UI, service map, alerting) backed by ClickHouse for flow/snapshot data.
#
# What it visualises of this fleet, and what it cannot:
#   - Docker services: the agent reads the host cgroup tree and kernel socket probes, so
#     every container shows up with requests, errors, connections and logs.
#   - Service-to-service connections (and the future microVMs' taps): every TCP flow the
#     kernel sees lands in the service map; failed or refused flows - e.g. one blocked by
#     the §7 SERVICE_GRAPH ruleset - appear as connection-error edges, not silently.
#   - NOT the nftables ruleset itself: Coroot observes packets, not rules. The rules live
#     in SERVICE_GRAPH; Coroot shows what that graph let through.
#   - NOT inside a microVM (separate kernel). When §6 lands, each service VM gets its own
#     agent; the host agent only sees the tap side.
#
# Packaging (2026-10-27): server and node agent are NATIVE nixpkgs-unstable packages
# (coroot 1.27.4 / coroot-node-agent 1.36.1, neither exists in nixos-26.05). They were
# docker images before; the agent-server API is versioned together, and one pin keeps
# that pairing guaranteed. ClickHouse stays a container: its volume is the only flow
# history and needs no bump. The docker volumes coroot-data (sqlite) and
# coroot-node-agent-data were lifted/retired by coroot-data-migration; remove by hand
# once the new generation is confirmed good:
#   docker volume rm coroot-data coroot-node-agent-data
#
# OpenTelemetry: since 1.27 the server ingests OTLP/HTTP on the LISTEN port itself -
# /v1/traces, /v1/logs, /v1/metrics, authenticated with a per-project API key in
# x-api-key (UI project settings, or POST /api/project/<id>/api_keys). Traefik already
# publishes the listener as https://coroot.<host>, so instrumented apps need no new port:
#   OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=https://coroot.<host>/v1/traces
#   OTEL_EXPORTER_OTLP_LOGS_ENDPOINT=https://coroot.<host>/v1/logs
#   OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf  OTEL_METRICS_EXPORTER=none
#   OTEL_EXPORTER_OTLP_HEADERS=x-api-key=<key>
# The gRPC listener is disabled (no PORTS entry; OTLP/HTTP covers traces and logs, and
# the node agent always pushed over its own protocol).
{
  config,
  lib,
  pkgs,
  pkgs-unstable,
  nixosConfigurations,
  configName,
  ...
}: let
  inherit (lib) literalExpression mkEnableOption mkIf mkOption types;

  cfg = config.MODULES.services.coroot;

  dataDir = "/var/lib/coroot";
  secretsFile = "${dataDir}/secrets.env";

  # Database instrumentation for the node agent: the systemd agent reads its scrape
  # targets ONLY from --config-file (default /etc/coroot-node-agent/config.yaml, parsed
  # once at startup). It has no config-pull client: the /v1/config endpoint and the UI
  # "Configure Postgres integration" form it feeds serve only the Kubernetes
  # coroot-cluster-agent (verified on 1.38.3 2026-12-17: zero "/v1/config" strings in
  # the node-agent binary; a config.yaml alone produced the full pg_* series on akos01).
  # So wherever this host runs BOTH the agent AND its own corootIntegration postgres
  # cluster, render that file as a sops template (the role password rides sops-nix - the
  # rendered YAML carries only a placeholder; sops expands it at activation and restarts
  # the agent via restartUnits). The config's host is loopback and the target must be a
  # container THIS agent observes, so only the local cluster is ever eligible - a remote
  # cluster's agent handles it there.
  pgIntegration = config.MODULES.services.postgres.corootIntegration;
  agentDbConfigured = pgIntegration.enable && config.services.postgresql.enable && (cfg.enable || cfg.agentEnable);
  # sslmode=disable matches the hardened pg_hba: the role is admitted on loopback by
  # scram over plaintext (TLS would add nothing loopback does not already have). The
  # cluster only listens on loopback (services.postgresql default + the pg_hba TCP
  # lines), and the agent runs on the same host as its own server.
  agentDbConfigYaml = ''
    databases:
      - type: postgres
        host: 127.0.0.1
        port: "${toString pgIntegration.port}"
        credentials:
          username: ${pgIntegration.role}
          password: ${config.sops.placeholder.${pgIntegration.passwordSecret}}
        params:
          sslmode: disable
  '';

  # Hosts running the server half (clickhouse + coroot + its own agent). Multiple servers
  # may coexist (2026-10-25: per-host Coroot UIs by request - each visualises only its own
  # host; agentEnable hosts and microVM guests push to the FIRST server in the list).
  # microVM guests see an empty nixosConfigurations, so they must pass collectorUrl.
  serverHosts = builtins.filter (host: nixosConfigurations.${host}.config.MODULES.services.coroot.enable) (builtins.attrNames nixosConfigurations);
  serverHost =
    if serverHosts != []
    then lib.head serverHosts
    else null;

  # The EE server binary (MODULES.services.coroot.enterprise): coroot-ee is a single
  # static-ish Go binary on the PUBLIC coroot/coroot-ee GitHub releases (verified
  # 2026-11-14: v1.29.2/coroot-ee-amd64 downloads unauthenticated; its sha256 is the
  # default pin). It links liblz4 like nixpkgs' coroot recipe, so run it with nixpkgs lz4
  # on the path. Its CLI/flags/config are flag-compatible with the community server (same
  # codebase, EE gated on the license), so only the ExecStart path swaps.
  eeServer =
    pkgs.runCommand "coroot-ee-${cfg.enterpriseVersion}"
    {
      nativeBuildInputs = [pkgs.autoPatchelfHook];
      buildInputs = [pkgs.lz4];
    }
    ''
      install -Dm755 ${eeBin} $out/bin/coroot-ee
      # Without this: "liblz4.so.1: cannot open shared object file" at exec on a
      # bare NixOS; autoPatchelf bakes buildInputs' lz4 into the RPATH.
      autoPatchelf $out/bin/coroot-ee
    '';
  eeBin = pkgs.fetchurl {
    url = "https://github.com/coroot/coroot-ee/releases/download/v${cfg.enterpriseVersion}/coroot-ee-amd64";
    sha256 = cfg.enterpriseSha256;
  };

  # The server binary: community (pkgs-unstable) or EE (above) when enterprise is on.
  serverPkg =
    if cfg.enterprise
    then eeServer
    else pkgs-unstable.coroot;
  serverBin =
    serverPkg
    + "/bin/${
      if cfg.enterprise
      then "coroot-ee"
      else "coroot"
    }";

  # The ONE --config file coroot gets, rendered from consumer-appended fragments
  # (configFileFragments). null when nobody contributes: coroot runs with pure flags.
  # Top-level keys may appear in more than one fragment (auth today only in
  # coroot-alerts'); fragments win left-to-right, so a duplicated key REPLACES not
  # unions - documented and cheaper than a deep-merge helper for two contributors.
  # builtins.toJSON is fine: JSON is valid YAML (config.go unmarshals via yaml.v3) and
  # $ENV placeholders survive as ordinary string values.
  configFile =
    if cfg.configFileFragments != []
    then
      pkgs.writeText "coroot.yaml" (
        builtins.toJSON (builtins.foldl' (acc: f: acc // f) {} cfg.configFileFragments)
      )
    else null;

  # Agents push to the server: loopback when this host is it, otherwise over Tailscale -
  # the only network these machines share (same reasoning as omniroute.nix).
  collectorUrl =
    if cfg.collectorUrl != null
    then cfg.collectorUrl
    else if cfg.enable
    then "http://127.0.0.1:${toString config.PORTS.coroot}"
    else if serverHost != null
    then "http://${nixosConfigurations.${serverHost}.config.MODULES.networking.tailscale.hostIP}:${toString config.PORTS.coroot}"
    else throw "MODULES.services.coroot: an agent runs on this host, but no flake host has the Coroot server enabled and collectorUrl is null - nowhere to push.";

  # ClickHouse is configured (not just mapped) onto loopback: with host networking it would
  # bind its default 0.0.0.0:9000, which also collides with step-ca's PORTS.stepCa.
  clickhouseConfig = pkgs.writeText "coroot-clickhouse.xml" ''
    <clickhouse>
      <listen_host>127.0.0.1</listen_host>
      <tcp_port>${toString config.PORTS.corootClickhouseNative}</tcp_port>
      <http_port>${toString config.PORTS.corootClickhouseHttp}</http_port>
      <logger>
        <level>warning</level>
        <console>true</console>
      </logger>
      <!-- Coroot queries ClickHouse heavily and its own system-log tables then dominate
           the disk; disabled per Coroot's docker-compose and EE docs. -->
      <query_thread_log remove="remove"/>
      <query_log remove="remove"/>
      <text_log remove="remove"/>
      <trace_log remove="remove"/>
      <metric_log remove="remove"/>
      <asynchronous_metric_log remove="remove"/>
      <session_log remove="remove"/>
      <part_log remove="remove"/>
      <latency_log remove="remove"/>
      <processors_profile_log remove="remove"/>
      <!-- Per-host servers also land on small boxes (akos01: 12 GB shared with
           grafana/loki/prometheus): cap below ClickHouse's ~90%-of-RAM default; single-node
           telemetry stays far below this. -->
      <max_server_memory_usage>3000000000</max_server_memory_usage>
      <profiles>
        <default>
          <log_queries>0</log_queries>
          <log_query_threads>0</log_query_threads>
          <log_processors_profiles>0</log_processors_profiles>
        </default>
      </profiles>
    </clickhouse>
  '';
in {
  options.MODULES.services.coroot = {
    enable = mkEnableOption ''
      a Coroot observability server on this host: ClickHouse + the Coroot app + a local
      coroot-node-agent. Uses the host's own Prometheus (PORTS.prometheus) as its metrics
      datasource and publishes the UI through Traefik (coroot.<this host>). Each enabled
      host is an independent server: its local agent pushes over loopback and the data
      stays local. A host reporting to ANOTHER host's server uses agentEnable instead and
      pushes over Tailscale to the first enabled server host.
    '';

    agentEnable = mkEnableOption ''
      coroot-node-agent only (no server): a privileged eBPF host agent reporting processes,
      containers, network flows, logs and GPU stats to the Coroot server. Loopback-only
      listener; all communication is outbound.
    '';

    collectorUrl = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "http://100.83.255.5:8080";
      description = ''
        Override for the agent's server endpoint. Null (the default) derives it: loopback on the
        server host, the server host's Tailscale IP everywhere else.
      '';
    };

    clickhouseImage = mkOption {
      type = types.str;
      default = "clickhouse/clickhouse-server:24.3";
      description = ''
        ClickHouse image; the tag this fleet's flow-history volume was created under and
        the one Coroot's docker install pinned when the server arrived (verified live on
        akos01 across the 1.9.9 -> 1.27.4 bump: coroot's ClickHouse migrations are
        append-only, a newer server runs an older store fine).
      '';
    };

    configFileFragments = mkOption {
      type = types.listOf (types.attrsOf types.anything);
      default = [];
      description = ''
        Top-level fragments of the single YAML file coroot gets as --config (rendered as
        JSON, which is valid YAML). Deliberately not one open attrs option: the ONLY
        sanctioned content is what consumer modules derive (today: coroot-alerts.nix's
        auth.serviceAccounts plus this module's enterprise corootCloud/ai block), because
        a config file declaring `projects:` REPLACES the project's api_keys and locks its
        settings read-only in the UI (config/bootstrap.go). Coroot expands $ENV_VARS at
        read time (config.go ReadFromFile/os.ExpandEnv), so secrets ride extraEnvFiles and
        appear here only as ''${VAR} placeholders, never in the store-visible file.
      '';
    };

    extraEnvFiles = mkOption {
      type = types.listOf types.path;
      default = [];
      description = ''
        Additional EnvironmentFile entries for the coroot unit - where the $ENV
        placeholders in the config file expand from (sops templates, root-only 0400).
      '';
    };

    enterprise = mkEnableOption ''
      the Coroot ENTERPRISE server binary instead of the community one from pkgs-unstable:
      the coroot-ee release binary (github.com/coroot/coroot-ee, publicly downloadable),
      activated with the sops `coroot/license_key` (LICENSE_KEY env, read by kingpin) and
      the Coroot Cloud integration key (sops `coroot/cloud_api_key`, rendered into the
      --config YAML's corootCloud.apiKey as a $ENV placeholder). x86_64-linux only (the
      pin below is the amd64 asset). Version pairing: pkgs-unstable.coroot should stay on
      the same minor as `enterpriseVersion` - coroot-ee mirrors the community changelog,
      so bump both together (2026-11-14: EE 1.29.2 on community 1.29.0, patch skew only).
    '';

    enterpriseVersion = mkOption {
      type = types.str;
      default = "1.29.2";
      description = "coroot-ee release tag (https://github.com/coroot/coroot-ee/releases); pin enterpriseSha256 with it.";
    };

    enterpriseSha256 = mkOption {
      type = types.str;
      default = "sha256-e3pb2lhPFrRI1igh3wjJCZYzvJplqkyQoSRA/h6PqUU=";
      description = "sha256 of coroot-ee-<arch> for enterpriseVersion (nix hash file on the release asset).";
    };

    licenseKeySecret = mkOption {
      type = types.str;
      default = "coroot/license_key";
      description = ''
        sops key holding the COROOT-... enterprise license; arrives as the LICENSE_KEY
        environment variable through a 0400 sops template (never argv, never the store).
      '';
    };

    cloudApiKeySecret = mkOption {
      type = types.str;
      default = "coroot/cloud_api_key";
      description = ''
        sops key holding the coroot.com org API key (org_...) for the Coroot Cloud
        integration (corootCloud.apiKey in the --config YAML, expanded from
        $COROOT_ENTERPRISE_CLOUD_API_KEY). Powers incident RCA/AI features through
        Coroot's cloud relay.
      '';
    };

    ai = mkOption {
      type = types.nullOr (types.attrsOf types.anything);
      default = null;
      example = literalExpression ''
        {
          provider = "openai_compatible";
          openaiCompatible = {
            baseUrl = "http://127.0.0.1:''${config.PORTS.omniroute}/v1";
            apiKey = "''${COROOT_AI_API_KEY}";
            model = "<model-catalog name>";
          };
        }
      '';
      description = ''
        The `ai:` block rendered into the enterprise server's --config YAML (coroot's ai
        schema: provider anthropic|openai|openai_compatible with an apiKey/baseUrl/model
        sub-block). Null (default) keeps AI off - EE shows "AI disabled" in incident RCA.
        Secret values MUST be $ENV placeholders fed by MODULES.services.coroot.extraEnvFiles
        (the YAML file itself is store-visible).
      '';
    };
  };

  config = lib.mkMerge [
    # ---------------------------------------------------------------- agent (server or not) --
    # Native unit, not a container: eBPF needs the same privileges either way, and as a
    # host service it reads /sys/fs/cgroup directly instead of through docker's /host bind.
    (mkIf (cfg.enable || cfg.agentEnable) {
      assertions = [
        {
          assertion = cfg.enable || serverHosts != [] || cfg.collectorUrl != null;
          message = ''
            MODULES.services.coroot.agentEnable is set but no host in the flake has
            MODULES.services.coroot.enable and collectorUrl is null - the agent would have
            nowhere to push.
          '';
        }
      ];

      # The "who is dialing out" board (uid fleet-connections), from the per-container
      # eBPF TCP counters the agent exposes on its own /metrics (PORTS.corootNodeAgent,
      # scraped by prometheus.nix). Since the 2026-11-26 hub move the series also ride
      # remote_write to the hub, so the hub's Grafana shows any host ($host scopes them).
      MODULES.services.grafana.providedDashboards =
        lib.mkIf
        (config.MODULES.services.grafana.enable && config.MODULES.services.prometheus.enable)
        {
          "fleet-connections.json" = ../../dashboards/fleet-connections.json;
        };

      sops.templates."coroot-node-agent/config.yaml" = lib.mkIf agentDbConfigured {
        mode = "0400";
        owner = "root";
        content = agentDbConfigYaml;
        restartUnits = ["coroot-node-agent.service"];
      };

      systemd.services.coroot-node-agent = {
        description = "Coroot node agent";
        wantedBy = ["multi-user.target"];
        # Push-only, but the collector lives on the tailnet, so tailscaled must be up first;
        # on the server host, start after coroot itself so the first push lands.
        after =
          ["network-online.target" "tailscaled.service"]
          ++ lib.optionals cfg.enable ["coroot.service"];
        wants = ["network-online.target"] ++ lib.optionals cfg.enable ["coroot.service"];
        requires = ["tailscaled.service"];
        serviceConfig = {
          Restart = "always";
          RestartSec = "5s";
          # The only writable state is the WAL spool for push retries.
          StateDirectory = "coroot-node-agent";
          ExecStart = lib.concatStringsSep " " ([
              "${pkgs-unstable.coroot-node-agent}/bin/coroot-node-agent"
              # Loopback: nothing connects TO the agent (it pushes); the port serves plain
              # /metrics. The package default is 0.0.0.0:80 - always override it.
              "--listen=127.0.0.1:${toString config.PORTS.corootNodeAgent}"
              "--collector-endpoint=${collectorUrl}"
              # cgroup v2, this machine's own tree (the docker variant needed /host).
              "--cgroupfs-root=/sys/fs/cgroup"
              "--wal-dir=/var/lib/coroot-node-agent"
            ]
            ++ lib.optionals pgIntegration.enable [
              "--config-file=${config.sops.templates."coroot-node-agent/config.yaml".path}"
            ]);
        };
      };
    })

    # --------------------------------------------------------------------------- server -----
    (mkIf cfg.enable {
      assertions = [
        {
          assertion = config.MODULES.services.prometheus.enable;
          message = ''
            MODULES.services.coroot.enable is set but MODULES.services.prometheus.enable is not -
            the server bootstraps with this host's Prometheus as its metrics datasource and has
            nothing to query without it.
          '';
        }
      ];

      # Only ClickHouse still runs in a container here (module header); since 2026-10-27
      # the agent and server are native units, so an agent-only host needs no docker.
      virtualisation.docker.enable = true;
      virtualisation.oci-containers.backend = "docker";

      systemd.tmpfiles.rules = [
        "d ${dataDir} 0700 root root - -"
      ];

      # Coroot ships a hardcoded default admin password ("admin"), and
      # AUTH_BOOTSTRAP_ADMIN_PASSWORD is consumed at first start only - later restarts keep
      # whatever the UI has. Same lifecycle as omniroute's INITIAL_PASSWORD (audit #9):
      # root-only for the first-login window, dropped from disk after a week. Recovery if
      # missed: `coroot set-admin-password`, or re-add the line and delete the admin row.
      systemd.services.coroot-secrets = {
        description = "Generate Coroot's bootstrap admin password";
        before = ["coroot.service"];
        requiredBy = ["coroot.service"];
        path = [
          pkgs.openssl
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.gnused
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          UMask = "0077";
        };
        script = ''
          if [ -s ${secretsFile} ]; then
            if grep -q '^AUTH_BOOTSTRAP_ADMIN_PASSWORD=' ${secretsFile} \
               && [ "$(( $(date +%s) - $(stat -c %Y ${secretsFile}) ))" -gt 604800 ]; then
              sed -i '/^AUTH_BOOTSTRAP_ADMIN_PASSWORD=/d' ${secretsFile}
            fi
          else
            echo "AUTH_BOOTSTRAP_ADMIN_PASSWORD=$(openssl rand -hex 16)" > ${secretsFile}
          fi
        '';
      };

      # One-time lift of the docker era's sqlite into the native data dir, so the
      # 1.9.9 -> 1.27.4 upgrade keeps the admin user, project and its id. Guarded on the
      # absence of db.sqlite: once the native server writes it this is a no-op forever
      # (module header says how to drop the volume). 2026-10-27: both versions name the
      # file db.sqlite - the first deploy guarded on a non-existent coroot.db and
      # re-copied the volume every boot, which would revert the live DB each restart.
      systemd.services.coroot-data-migration = {
        description = "Move Coroot's sqlite data out of the docker volume (one-time)";
        after = ["docker.service"];
        wants = ["docker.service"];
        requiredBy = ["coroot.service"];
        before = ["coroot.service"];
        path = [pkgs.coreutils];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          if [ ! -e ${dataDir}/db.sqlite ] && [ -d /var/lib/docker/volumes/coroot-data/_data ]; then
            cp -a /var/lib/docker/volumes/coroot-data/_data/. ${dataDir}/
          fi
        '';
      };

      systemd.services.coroot = {
        description = "Coroot server";
        wantedBy = ["multi-user.target"];
        # ClickHouse takes seconds to accept connections; without the ordering the server
        # exits on its first migration attempt and recovers via restart anyway - this just
        # makes first boot quiet.
        after = ["docker-coroot-clickhouse.service" "coroot-data-migration.service" "coroot-secrets.service"];
        requires = ["docker-coroot-clickhouse.service" "coroot-data-migration.service"];
        serviceConfig = {
          Restart = "always";
          RestartSec = "5s";
          # The bootstrap admin password (first start only) arrives through the same
          # root-only env file the container used; kingpin reads env names directly, so no
          # secret lands in the unit or argv. extraEnvFiles (coroot-alerts.nix) carries the
          # service-account keys the --config $ENV placeholders expand from.
          EnvironmentFile =
            [secretsFile]
            ++ cfg.extraEnvFiles
            # if/then/else, NOT lib.optionals: optionals is strict and would force the
            # (undeclared-when-off) sops template on community-only hosts.
            ++ (
              if cfg.enterprise
              then [config.sops.templates."coroot-enterprise.env".path]
              else []
            );
          ExecStart = lib.concatStringsSep " " ([
              "${serverBin}"
              "run"
              # Bind all interfaces on :PORT: remote hosts' agents push here over
              # tailscale0 (the rule below), and nothing else routes to this box. The UI
              # and the OTLP endpoints live on this port too (Traefik fronts coroot.<host>).
              "--listen=:${toString config.PORTS.coroot}"
              "--grpc-disabled"
              "--data-dir=${dataDir}"
              # "global_*" (not "bootstrap_*"): re-applied from config on every start, so
              # a changed PORTS.prometheus actually takes effect instead of living only in
              # the first-run DB row.
              "--global-prometheus-url=http://127.0.0.1:${toString config.PORTS.prometheus}"
              # coroot parses the pair together: a URL without a refresh-interval is fatal
              # at startup (config.go "invalid refresh-interval" - seen live on akos01
              # 2026-10-25). 15s is the documented default.
              "--global-refresh-interval=15s"
              # 2026-10-26 alert storm after the native-server switch: UseClickHouse
              # DEFAULTS TO FALSE, and metrics.go then proxies the agent's remote-write to
              # PROMETHEUS (how the old 1.9.9 docker image worked). But 1.27's world reads
              # the agent series from CLICKHOUSE - with an empty metrics table every app
              # 404s and every check fires at once ("no instances available" x27). Coroot's
              # own manifests run CH as the metrics store; so must we.
              "--global-prometheus-use-clickhouse"
              "--global-clickhouse-address=127.0.0.1:${toString config.PORTS.corootClickhouseNative}"
              "--do-not-check-for-updates"
            ]
            ++ lib.optionals (configFile != null) ["--config=${configFile}"]);
        };
        # Restart on a changed derived config (store path). Secret changes need no trigger:
        # the sops templates carry restartUnits (their /run paths are not store paths).
        restartTriggers = lib.optionals (configFile != null) [configFile];
      };

      virtualisation.oci-containers.containers.coroot-clickhouse = {
        image = cfg.clickhouseImage;
        environment.CLICKHOUSE_SKIP_USER_SETUP = "1";
        volumes = [
          # Must sort AFTER the image's own config.d/docker_related_config.xml: ClickHouse
          # merges config.d alphabetically and that file re-listens on all interfaces,
          # re-exposing 8142/8143 on the host's tailscale IP (flagged "publicly exposed
          # database" on akos01, 2026-10-25). "z-" wins the race.
          "${clickhouseConfig}:/etc/clickhouse-server/config.d/z-coroot.xml:ro"
          "coroot-clickhouse-data:/var/lib/clickhouse"
          "coroot-clickhouse-logs:/var/log/clickhouse-server"
        ];
        extraOptions = [
          "--network=host"
          # The compose file raises nofile for ClickHouse; the XML drop-in has no equivalent.
          "--ulimit=nofile=262144:262144"
        ];
      };

      # Remote agents (other hosts' node-agents) push here.
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [config.PORTS.coroot];

      # Coroot writes its own derived metrics back into this host's Prometheus (POST
      # /api/v1/write); without the receiver that 404s and coroot floods its log (seen
      # live on akos01 2026-10-25). The receiver is exactly one flag - prometheus 3.12
      # rejects a repeated boolean (measured 2026-11-30: a duplicate with
      # prometheus.nix's acceptRemoteWrite writer rolled back every hub activation), so
      # skip ours where the hub module already ships it.
      services.prometheus.extraFlags = lib.optionals (!config.MODULES.services.prometheus.acceptRemoteWrite) [
        "--web.enable-remote-write-receiver"
      ];

      MODULES.networking.traefik.enable = true;
      MODULES.networking.traefik.services.coroot = "127.0.0.1:${toString config.PORTS.coroot}";
    })

    # ------------------------------------------------------------------ enterprise -----
    # Separate mkMerge element: folding it into the server block above would make the
    # coroot unit's config.sops.templates reference unresolvable when enterprise is off -
    # EnvironmentFile uses if/then/else but Nix still evaluates it for the merge, and the
    # template attr is declared only under mkIf cfg.enterprise.
    (mkIf (cfg.enable && cfg.enterprise) {
      assertions = [
        {
          assertion = pkgs.stdenv.hostPlatform.system == "x86_64-linux";
          message = "MODULES.services.coroot.enterprise ships the coroot-ee amd64 release asset; ${pkgs.stdenv.hostPlatform.system} would need its own fetchurl pin.";
        }
      ];

      # The license arrives as LICENSE_KEY (verified in the 1.29.2 asset 2026-11-14: the
      # binary carries both --license-key and LICENSE_KEY) and the Cloud org key as the env
      # the corootCloud.apiKey $ENV placeholder expands from. Both through ONE 0400 sops
      # template: raw sops secret files are bare values, not KEY=VALUE, so they cannot be
      # EnvironmentFile entries directly.
      sops.secrets.${cfg.licenseKeySecret} = {};
      sops.secrets.${cfg.cloudApiKeySecret} = {};
      sops.templates."coroot-enterprise.env" = {
        mode = "0400";
        content = ''
          LICENSE_KEY=${config.sops.placeholder.${cfg.licenseKeySecret}}
          COROOT_ENTERPRISE_CLOUD_API_KEY=${config.sops.placeholder.${cfg.cloudApiKeySecret}}
        '';
        restartUnits = ["coroot.service"];
      };

      # corootCloud: config.go CorootCloud -> cloud.Settings (apiKey required once the
      # block exists; incident auto-investigation stays on by default). `ai` renders
      # verbatim from the option: null keeps EE at "AI disabled"; its secrets must be $ENV
      # placeholders fed by extraEnvFiles (same no-store-secret rule as coroot-alerts.nix).
      MODULES.services.coroot.configFileFragments = [
        (
          {
            corootCloud = {
              apiKey = "\${COROOT_ENTERPRISE_CLOUD_API_KEY}";
            };
          }
          // lib.optionalAttrs (cfg.ai != null) {
            ai = cfg.ai;
          }
        )
      ];
    })
  ];
}
