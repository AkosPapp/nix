{
  config,
  lib,
  pkgs,
  nixosConfigurations ? {},
  configName ? "",
  ...
}: let
  inherit (lib) mkIf mkOption types;

  cfg = config.MODULES.services.prometheus;

  # Every scrape job (this module's plus contributors') reaches
  # services.prometheus.scrapeConfigs ONLY through stampHost. Why (2026-11-26 hub): every
  # host scrapes its own exporters at the SAME instance="127.0.0.1:9100", so hub-side
  # selectors would mix machines; external_labels ride outbound remote_write only, never
  # local scrapes - so `host` is baked into the scrape targets themselves.
  stampHost = jobs:
    map (job:
      job
      // {
        static_configs = map (sc:
          sc
          // {
            labels = (sc.labels or {}) // {host = config.networking.hostName;};
          })
        (job.static_configs or []);
      })
    jobs;

  # ---- hub push/receive topology (2026-11-26, observability hub on akos01) -------------
  # Loki fleet-push doctrine mirrored (loki.nix, audit #6): each host keeps scraping its
  # OWN services, the SERIES ride remote_write to the hub where one Grafana reads the
  # fleet. Push auth is open, so the hub port opens ONLY to declared pushers - hosts
  # whose remoteWriteTargets name this host, derived from the flake (remoteWriteFrom
  # overrides the derivation for pushers the flake cannot see, e.g. microVMs).
  myHostIP = config.MODULES.networking.tailscale.hostIP or null;
  myAddrs = lib.filter (a: a != null && a != "") [myHostIP config.networking.hostName];
  pointsHere = url: lib.any (a: lib.hasInfix "://${a}:" url || lib.hasInfix "://${a}/" url) myAddrs;

  derivedRemoteWriteSources = lib.unique (
    lib.filter (ip: ip != null && ip != "") (
      lib.flatten (
        lib.mapAttrsToList (
          h: hc:
            lib.optionals
            (h != configName && lib.any pointsHere (hc.config.MODULES.services.prometheus.remoteWriteTargets or []))
            [hc.config.MODULES.networking.tailscale.hostIP or null]
        )
        nixosConfigurations
      )
    )
  );

  isV4 = s: builtins.match "[0-9]+(\\.[0-9]+){3}" s != null;
  # iptables/ip6tables -s accepts only addresses/CIDRs; catch typos at eval time, not at
  # the next switch (loki.nix carries the identical twin of this guard for the push port).
  isAddrOrCidr = s: builtins.match "([0-9]+(\\.[0-9]+){3}(/[0-9]{1,2})?|[0-9a-fA-F:]*:[0-9a-fA-F:]*(/[0-9]{1,3})?)" s != null;

  # Hub IPv4 literals THIS host dials (loopback excluded), parsed from its own
  # remoteWriteTargets. The service-graph `prometheus-remote-write-push` outbound edge
  # reads this - undeclared egress is SG-DRIFT too (loki fleetAggregators precedent).
  # URL-derived, so guests naming a hub literally are covered without seeing the flake.
  remoteWritePeers = lib.unique (
    builtins.filter (s: isV4 s && s != "127.0.0.1") (
      map (
        url: let
          m = builtins.match "https?://([^/:]+).*" url;
        in
          if m == null
          then ""
          else builtins.head m
      )
      cfg.remoteWriteTargets
    )
  );
in {
  options.MODULES.services.prometheus = {
    enable = mkOption {
      type = types.bool;
      default = config.MODULES.services.immich.enable;
      defaultText = lib.literalExpression "config.MODULES.services.immich.enable";
      description = ''
        Whether to run Prometheus. Defaults to on wherever Immich is enabled, whose metrics
        need a local scraper; override either way to opt in on a host without Immich or to
        run Immich without Prometheus.
      '';
    };

    rulesDir = mkOption {
      type = types.str;
      default = "/var/lib/prometheus-rules";
      description = ''
        Directory Prometheus loads alerting/recording rules from (*.yml, *.yaml). Syncthing
        syncs it to every other Prometheus host; Prometheus reloads on change.
      '';
    };

    scrapeJobs = mkOption {
      type = types.listOf types.attrs;
      default = [];
      apply = stampHost;
      description = ''
        Scrape jobs for THIS host's Prometheus. Contributors (this module, loki.nix,
        paseo.nix) append here; NEVER assign services.prometheus.scrapeConfigs directly.
        The `apply` stamps every target host="<this host>" (see stampHost above) and the
        module funnels the merged, stamped list into scrapeConfigs.
      '';
    };

    remoteWriteTargets = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["http://100.83.255.5:8009/api/v1/write"];
      description = ''
        Tailnet remote-write URLs this host ships its series to (the hub's /api/v1/write;
        needs acceptRemoteWrite there). Empty means "this host is the hub". Audit #6:
        naming a hub HERE is also the push declaration - the hub derives its firewall and
        service-graph allow-list from exactly this option. Pushed series carry the host
        external label, so they never collide with the hub's local scrapes.
      '';
    };

    acceptRemoteWrite = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Accept remote-write pushes from tailnet peers: binds all interfaces with
        --web.enable-remote-write-receiver; the firewall opens the port ONLY to
        remoteWriteSources (derived, cf. Loki's acceptFleetPush/audit #6) and keeps
        loopback for the local Grafana. Off means loopback-only.
      '';
    };

    retentionTime = mkOption {
      type = types.str;
      default = "7d";
      example = "30d";
      description = ''
        TSDB retention for this host's Prometheus, fed to the upstream
        services.prometheus.retentionTime (which renders
        --storage.tsdb.retention.time exactly once in the unit's exec line). A named
        option, not an extraFlags entry: the fleet's duplicate-flag assertion below only
        sees extraFlags, and upstream renders retentionTime alongside them - writing the
        flag in BOTH places would double it on the command line (prometheus 3.x exits 2 on
        repeated flags) with zero assertion to catch it. One writer, this option.
      '';
    };

    remoteWriteFrom = mkOption {
      type = types.nullOr (types.listOf types.str);
      default = null;
      example = ["100.99.0.11"];
      description = ''
        Explicit pusher allow-list, REPLACING the derived remoteWriteSources entirely -
        for pushers the flake cannot see (a microVM guest sees nixosConfigurations = {});
        restate the derived members alongside new ones. IPv4/IPv6 addresses or CIDRs only;
        the empty list fails closed.
      '';
    };

    remoteWriteSources = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default =
        if cfg.remoteWriteFrom != null
        then cfg.remoteWriteFrom
        else derivedRemoteWriteSources;
      description = ''
        EFFECTIVE pusher source list: remoteWriteFrom when set, else the flake hosts whose
        remoteWriteTargets name this host. Read by both the firewall rule and the
        service-graph `prometheus-remote-write` edge so they can never disagree.
      '';
    };

    remoteWritePeers = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default = remoteWritePeers;
      description = ''
        The hub IPv4 literals THIS host dials, derived from its remoteWriteTargets
        (loopback excluded); feeds the service-graph `prometheus-remote-write-push`
        outbound edge. See the remoteWritePeers binding above.
      '';
    };
  };

  config = lib.mkMerge [
    (mkIf cfg.enable {
      services.prometheus = {
        enable = true;
        # The hub binds openly for peer pushes (acceptRemoteWrite gates the port);
        # every other host stays loopback-only.
        listenAddress =
          if cfg.acceptRemoteWrite
          then "0.0.0.0"
          else "127.0.0.1";
        port = config.PORTS.prometheus;

        retentionTime = cfg.retentionTime;

        globalConfig.scrape_interval = "5s";

        # Stamps host="<name>" on every series this host SHIPS (external_labels ride out
        # on remote_write only; local scrapes are stamped by stampHost above). Without it
        # the hub's merged TSDB collides two hosts' identical instance labels.
        globalConfig.external_labels.host = config.networking.hostName;

        extraFlags = [
          "--web.external-url=${config.MODULES.networking.traefik.urlOf "prometheus"}"
          "--web.enable-admin-api"
        ];

        exporters = {
          node = {
            enable = true;
            listenAddress = "127.0.0.1";
            enabledCollectors = [
              "systemd"
              "cpu"
              "diskstats"
              "filesystem"
              "loadavg"
              "meminfo"
              "netdev"
              "netstat"
              "pressure"
              "stat"
              "time"
              "uname"
              "vmstat"
            ];
            port = config.PORTS.prometheusNodeExporter;
            # The default whitelist omits the direct-reclaim counters (allocstall,
            # compact_stall, pgscan/pgsteal_direct) that prove "kswapd is losing": akos01
            # burned 95M allocstall_normal before the 2026-11-11 ARC fix with zero metric
            # coverage (modules/system/zfs-tuning.nix). Default shape plus those prefixes.
            extraFlags = [
              "--collector.vmstat.fields=^(oom_kill|pgpg|pswp|pg.*fault|allocstall|compact_stall|pgscan_direct|pgsteal_direct).*"
            ];
          };
        };
      };
    })

    (mkIf cfg.enable {
      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "node";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.services.prometheus.exporters.node.port}"];
            }
          ];
        }
      ];
    })

    # prometheus 3.x exits 2/INVALIDARGUMENT on a REPEATED boolean flag (measured on
    # akos01 2026-11-30: coroot's + acceptRemoteWrite's receiver flags doubled up and
    # every hub activation rolled back). extraFlags is a list, so any two modules can
    # collide; fail at eval instead.
    (mkIf cfg.enable {
      assertions = let
        flags = config.services.prometheus.extraFlags;
        dupes = lib.filter (f: builtins.length (lib.filter (g: g == f) flags) > 1) (lib.unique flags);
      in [
        {
          assertion = dupes == [];
          message = "services.prometheus.extraFlags carries a duplicate flag (${lib.concatStringsSep ", " dupes}): Prometheus refuses repeated boolean flags; make exactly one module the writer.";
        }
      ];
    })

    # Single-writer doctrine, cf. sshClient.blocks.
    (mkIf cfg.enable {
      services.prometheus.scrapeConfigs = cfg.scrapeJobs;
    })

    (mkIf cfg.enable {
      services.prometheus = {
        enableReload = true;

        # The rules dir is Syncthing-populated at runtime, so promtool can't check it at
        # build time. Prometheus still validates on reload, keeping last-good on a broken file.
        checkConfig = false;
        ruleFiles = ["${cfg.rulesDir}/*.yml" "${cfg.rulesDir}/*.yaml"];
      };

      # The .stfolder marker must be created alongside the share dir: Syncthing only lays
      # one down in dirs IT creates, so a tmpfiles-pre-created share never syncs
      # ("folder marker missing") - hit on legion5 2026-11-30, its first fleet-monitoring
      # day; hp/akos01 escaped only because their dirs predate this rule (grafana.nix's
      # dashboardsDir carries the same fix).
      systemd.tmpfiles.rules = [
        "d ${cfg.rulesDir} 0755 ${config.services.syncthing.user} ${config.services.syncthing.group} - -"
        "d ${cfg.rulesDir}/.stfolder 0755 ${config.services.syncthing.user} ${config.services.syncthing.group} - -"
      ];

      systemd.paths.prometheus-rules-reload = {
        wantedBy = ["multi-user.target"];
        pathConfig.PathChanged = cfg.rulesDir;
      };

      systemd.services.prometheus-rules-reload = {
        after = ["prometheus.service"];
        serviceConfig = {
          Type = "oneshot";
          # Startup reads the rules itself. For a live server, signal it
          # directly instead of blocking the switch on a journal follower.
          ExecCondition = "${pkgs.systemd}/bin/systemctl --quiet is-active prometheus.service";
          ExecStart = "${pkgs.systemd}/bin/systemctl kill --kill-whom=main --signal=HUP prometheus.service";
        };
      };

      MODULES.services.syncthing.enable = true;
      MODULES.services.syncthing.shares = [cfg.rulesDir];
    })

    # ---- hub push/receive (remote_write) ------------------------------------------------
    # A pusher ships its ENTIRE local TSDB; the hub opens /api/v1/write only to declared
    # pushers. Both sides' service-graph edges read remoteWriteSources / remoteWritePeers,
    # the exact lists the firewall below uses (audit #6, loki.nix precedent).
    (mkIf (cfg.enable && cfg.remoteWriteTargets != []) {
      services.prometheus.remoteWrite = map (url: {inherit url;}) cfg.remoteWriteTargets;
    })

    (mkIf (cfg.enable && cfg.acceptRemoteWrite) {
      services.prometheus.extraFlags = ["--web.enable-remote-write-receiver"];

      # Same shape as loki.nix's acceptFleetPush: per-source accepts on tailscale0 via the
      # nixos-fw chain (loopback accepted earlier there); unlisted sources hit default deny.
      # v6 sources only render on IPv6 hosts - enableIPv6=false hosts never create the
      # ip6tables chains, and a bare ip6tables -A would abort the script (jail.nix precedent).
      networking.firewall.extraCommands = lib.concatStringsSep "\n" (map (src: ''
          ${
            if lib.hasInfix ":" src
            then "ip6tables"
            else "iptables"
          } -w -A nixos-fw -i tailscale0 -s ${src} -p tcp --dport ${toString config.PORTS.prometheus} -j nixos-fw-accept
        '')
        (lib.filter (src: !lib.hasInfix ":" src || config.networking.enableIPv6)
          cfg.remoteWriteSources));

      assertions = [
        {
          assertion = lib.all isAddrOrCidr cfg.remoteWriteSources;
          message = ''
            MODULES.services.prometheus.remoteWriteSources must be plain IPv4/IPv6 addresses
            or CIDRs (got: ${toString cfg.remoteWriteSources}). The list is derived from other
            hosts' remoteWriteTargets + tailscale.hostIP, or set explicitly via
            remoteWriteFrom; host names are not usable by iptables -s.
          '';
        }
      ];
    })

    (mkIf (cfg.enable && config.MODULES.networking.traefik.enable) {
      MODULES.networking.traefik.services.prometheus = "127.0.0.1:${toString config.PORTS.prometheus}";

      services.traefik.staticConfigOptions.metrics.prometheus = {
        addEntryPointsLabels = true;
        addRoutersLabels = true;
        addServicesLabels = true;
        # Include the 500ms application objective exactly; Traefik's default
        # buckets jump from 300ms to 1.2s and cannot represent that SLI.
        buckets = [0.1 0.3 0.5 1.2 5.0];
      };

      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "traefik";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.PORTS.traefikDashboard}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.services.syncthing.enable) {
      # Syncthing serves /metrics natively on its GUI/API port - no exporter binary.
      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "syncthing";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.PORTS.syncthingWebui}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.services.nginx.enable) {
      services.nginx.statusPage = true;
      services.nginx.virtualHosts.localhost.listen = [
        {
          addr = "127.0.0.1";
          port = config.PORTS.nginxStatus;
        }
      ];

      services.prometheus.exporters.nginx = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = config.PORTS.prometheusNginxExporter;
        scrapeUri = "http://127.0.0.1:${toString config.PORTS.nginxStatus}/nginx_status";
      };

      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "nginx";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.services.prometheus.exporters.nginx.port}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.services.postgresql.enable) {
      services.prometheus.exporters.postgres = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = config.PORTS.prometheusPostgresExporter;
        runAsLocalSuperUser = true;
      };

      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "postgres";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.services.prometheus.exporters.postgres.port}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.services.nextcloud.enable) {
      sops.secrets."nextcloud/exporter-token" = {
        owner = "nextcloud-exporter";
        mode = "0400";
      };

      services.prometheus.exporters.nextcloud = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = config.PORTS.prometheusNextcloudExporter;
        url = "http://127.0.0.1:${toString config.PORTS.nextcloud}";
        tokenFile = config.sops.secrets."nextcloud/exporter-token".path;
      };

      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "nextcloud";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.services.prometheus.exporters.nextcloud.port}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.services.tailscale.enable) {
      sops.secrets."tailscale/exporter_environment_file" = {
        mode = "0400";
      };
      services.prometheus.exporters.tailscale = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = config.PORTS.prometheusTailscaleExporter;
        environmentFile = config.sops.secrets."tailscale/exporter_environment_file".path;
      };

      # Talks to the Tailscale Cloud API, not local tailscaled, but the unit's default
      # `after = network.target` comes way too early: it retries, start-limit-hits, and
      # stays dead. Wait for real connectivity; never limit retries.
      systemd.services.prometheus-tailscale-exporter = {
        after = ["network-online.target"];
        wants = ["network-online.target"];
        startLimitIntervalSec = 0;
        serviceConfig.RestartSec = 5;
      };

      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "tailscale";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.services.prometheus.exporters.tailscale.port}"];
            }
          ];
        }
      ];
    })

    # One job per connector KIND (2026-12-21): the gates read the MODULES flags,
    # not services.cloudflared.enable - the HA-tunnel module also flips that
    # umbrella flag, and a host carrying only the chain-gated `ha` connector
    # (akos01) would otherwise scrape an always-on-tunnel port that answers
    # there never.
    (mkIf (cfg.enable && (config.MODULES.networking.dns.cloudflare.enable or false)) {
      # cloudflared serves its own metrics, no exporter binary; the listen address is
      # pinned to PORTS.cloudflaredMetrics by cloudflare.nix's `metrics` key (its built-in
      # default is 20241). The tunnel's own view of the public path - "is the Cloudflare
      # door open" - which nothing else can see. Zone analytics would need the
      # cloudflare-exporter, which this nixpkgs does not carry.
      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "cloudflared";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.PORTS.cloudflaredMetrics}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && (config.MODULES.networking.haFaceTunnels or []) != []) {
      # The DRBD-gated connector's metrics (PORTS.cloudflaredHaMetrics, pinned by
      # modules/networking/ha-faces.nix; the gate is "any HA tunnel connector is
      # enabled here"). up=0 on the dormant host is the HONEST series:
      # "this node does not currently hold the public face" - exactly what the
      # failover dashboards want to see flip.
      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "cloudflared-ha";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.PORTS.cloudflaredHaMetrics}"];
            }
          ];
        }
      ];
    })

    # coroot-node-agent's loopback /metrics (PORTS registered by coroot.nix, which leaves
    # it unscraped; the fleet dashboards want the eBPF counters next to node_exporter's).
    # Loopback only - no service-graph edge.
    (mkIf (cfg.enable && (config.MODULES.services.coroot.enable || config.MODULES.services.coroot.agentEnable)) {
      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "coroot-node-agent";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.PORTS.corootNodeAgent}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.MODULES.services.immich.enable) {
      # Immich serves its own metrics natively, no exporter binary - just switch telemetry on.
      services.immich.environment = {
        IMMICH_TELEMETRY_INCLUDE = "all";
        IMMICH_API_METRICS_PORT = toString config.PORTS.prometheusImmichApiExporter;
        IMMICH_MICROSERVICES_METRICS_PORT = toString config.PORTS.prometheusImmichMicroservicesExporter;
      };

      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "immich-api";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.PORTS.prometheusImmichApiExporter}"];
            }
          ];
        }
        {
          job_name = "immich-microservices";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.PORTS.prometheusImmichMicroservicesExporter}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.MODULES.services.firefly-iii.enable) {
      # Firefly III has no metrics endpoint; its DB and nginx are already covered above.
      # What's left is the php-fpm pool, where saturation and worker exhaustion show up
      # first - published over the pool's unix-socket status endpoint.
      services.prometheus.exporters.php-fpm = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = config.PORTS.prometheusPhpFpmExporter;
        extraFlags = [
          "--phpfpm.scrape-uri 'unix://${config.services.phpfpm.pools.firefly-iii.socket};${config.services.firefly-iii.poolConfig."pm.status_path"}'"
        ];
      };

      systemd.services.prometheus-php-fpm-exporter.serviceConfig = {
        # The exporters framework hardens every exporter down to AF_INET/AF_INET6 on the
        # assumption it scrapes over TCP; this one talks FastCGI over a unix socket instead.
        RestrictAddressFamilies = ["AF_UNIX"];
        # That socket is mode 0660 and the exporter runs under a DynamicUser, so joining
        # the socket's group is the only way in. The group is nginx's, not firefly-iii's:
        # with enableNginx the firefly-iii module sets the pool's listen.group to the
        # nginx group (firefly-iii.nix), and the exporter was joining the wrong group -
        # which made it log three "permission denied" errors every scrape for months:
        # 4.8 MB/day of pure failure spam on hp, measured 2026-12-17 (and no metrics,
        # so the php-fpm board was dark too).
        SupplementaryGroups = [config.services.nginx.group];
      };

      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "php-fpm";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.services.prometheus.exporters.php-fpm.port}"];
            }
          ];
        }
      ];
    })

    # No gateway scrape job here on purpose (litellm.nix deleted 2026-11-09): OmniRoute
    # exposes no Prometheus endpoint - /metrics 404s, /api/metrics is
    # management-API-gated (measured 2026-11-09) - so per-model counters/latencies live
    # only in the OmniRoute dashboard until a Grafana panel reads that API.

    (mkIf (cfg.enable && config.MODULES.services.open-webui.enable) {
      # Open WebUI has no /metrics and no exporter; its only instrumentation is OTLP push.
      # Prometheus 3 receives OTLP directly, so no otel-collector in between - the
      # receiver is off unless this flag is passed.
      services.prometheus.extraFlags = ["--web.enable-otlp-receiver"];

      # nixpkgs' open-webui lacks opentelemetry-instrumentation-system-metrics, which
      # open_webui/utils/telemetry/instrumentors.py imports unconditionally - ENABLE_OTEL
      # below would crash-loop the stock package. Patched here (the block that switches
      # OTel on); the override rebuilds the Python app only, not the npm frontend.
      services.open-webui.package = pkgs.open-webui.overridePythonAttrs (old: {
        dependencies = old.dependencies ++ [pkgs.python3Packages.opentelemetry-instrumentation-system-metrics];
      });

      services.open-webui.environment = {
        ENABLE_OTEL = "True";
        # Metrics to Prometheus (the OTLP receiver), traces to Coroot - the fleet's only
        # span store (ClickHouse; grafana OSS cannot store OTLP). Signal-specific env vars
        # do the split: the full path is part of the endpoint.
        ENABLE_OTEL_METRICS = "True";
        ENABLE_OTEL_TRACES =
          if config.MODULES.services.coroot.enable
          then "True"
          else "False";
        # Open WebUI defaults to OTLP/gRPC; Prometheus's receiver speaks HTTP only.
        OTEL_METRICS_OTLP_SPAN_EXPORTER = "http";
        OTEL_OTLP_SPAN_EXPORTER = "http";
        # Used verbatim (no path appended). Samples arrive job="open-webui" via
        # OTEL_SERVICE_NAME's default.
        OTEL_METRICS_EXPORTER_OTLP_ENDPOINT = "http://127.0.0.1:${toString config.PORTS.prometheus}/api/v1/otlp/v1/metrics";
        OTEL_EXPORTER_OTLP_ENDPOINT = "http://127.0.0.1:${toString config.PORTS.coroot}/v1/traces";
        # Match globalConfig.scrape_interval above, not the 10s OTel default, so pushed
        # series match scraped resolution.
        OTEL_METRICS_EXPORT_INTERVAL_MILLIS = "5000";
      };
    })

    (mkIf (cfg.enable && config.MODULES.services.matrix.enable) {
      # Synapse serves metrics on its own loopback listener (matrix.nix), no exporter
      # binary. Mautrix bridges have none since bridgev2; they show via the node
      # exporter's systemd collector and in Loki.
      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "synapse";
          metrics_path = "/_synapse/metrics";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.PORTS.prometheusSynapse}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.MODULES.services.mdbook.enable && config.MODULES.security.idp.enabled) {
      # The mdbook.nix IdP gate serves its own metrics on a separate loopback address.
      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "oauth2-proxy";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.PORTS.prometheusOauth2Proxy}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.boot.supportedFilesystems.zfs or false) {
      services.prometheus.exporters.zfs = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = config.PORTS.prometheusZfsExporter;
        pools = config.boot.zfs.extraPools;
      };

      MODULES.services.prometheus.scrapeJobs = [
        {
          job_name = "zfs";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString config.services.prometheus.exporters.zfs.port}"];
            }
          ];
        }
      ];
    })
  ];
}
