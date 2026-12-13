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

  # Every scrape job the fleet defines lands in MODULES.services.prometheus.scrapeJobs
  # (this module's jobs and other contributors' - loki.nix's alloy job, paseo.nix) and
  # reaches services.prometheus.scrapeConfigs ONLY through `stampHost` below.
  # Why since the 2026-11-26 hub consolidation: both hosts scrape their own exporters at
  # the SAME instance="127.0.0.1:9100", so on the hub (own scrapes + peers' remote_write
  # copies) a bare node_* selector silently mixes two machines. globalConfig.external_labels
  # cannot fix this for LOCAL series (it only rides outbound remote_write), so the `host`
  # label is baked into the scrape targets themselves - every series in the fleet then
  # carries host=<machine>, pushed or scraped.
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
  # Mirror of the Loki fleet-push doctrine (modules/services/loki.nix, audit #6): the
  # Prometheus on a host keeps scraping its OWN services locally (every per-service scrape
  # block below keys off this host's config, and that is exactly right - only hp knows it
  # runs synapse), but the SERIES ride remote_write to the hub, where one Grafana reads
  # the whole fleet. auth is as open as Loki's (no TLS, no credentials on the wire), so
  # the hub's port opens ONLY to the declared pushers - hosts whose own remoteWriteTargets
  # name this host, derived from the flake's nixosConfigurations (the cross-host-facts
  # doctrine). remoteWriteFrom overrides the derivation for pushers the flake cannot see
  # (a microVM guest sees nixosConfigurations = {}).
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

  # The hub IPv4 literals THIS host dials for remote write, from its own target URLs
  # (loopback excluded). The service-graph `prometheus-remote-write-push` outbound edge
  # reads this: the pusher's own tap sees its SYNs to the hub, and undeclared egress is
  # SG-DRIFT just as much as ingress (loki's fleetAggregators precedent). URL-derived, so
  # a guest naming a hub literally is covered without seeing the flake.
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
        Whether to enable Prometheus monitoring. Defaults to on automatically wherever Immich is
        enabled, since Immich's own metrics (see the immich-api/immich-microservices scrape jobs
        below) need a local Prometheus to scrape them - set this to `false` explicitly to run
        Immich without Prometheus, or `true` to opt in on a host without Immich.
      '';
    };

    rulesDir = mkOption {
      type = types.str;
      default = "/var/lib/prometheus-rules";
      description = ''
        Directory Prometheus loads alerting/recording rules from (*.yml, *.yaml). Synced via
        Syncthing to every other machine that also enables Prometheus, so dropping a rules file
        here propagates everywhere; Prometheus reloads automatically when the directory changes.
      '';
    };

    scrapeJobs = mkOption {
      type = types.listOf types.attrs;
      default = [];
      apply = stampHost;
      description = ''
        Scrape jobs for THIS host's Prometheus. Contributors (this module's per-service
        blocks, loki.nix's alloy job, paseo.nix) append here rather than touching
        services.prometheus.scrapeConfigs directly: the option's `apply` stamps every
        target with a host="<this host>" label, the key that keeps two hosts' identical
        instance labels apart once the hub merges local scrapes with pushed series (the
        stampHost comment above). The module funnels the merged list, host-stamped, into
        services.prometheus.scrapeConfigs.
      '';
    };

    remoteWriteTargets = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["http://100.83.255.5:8009/api/v1/write"];
      description = ''
        Prometheus remote-write URLs this host's own series are shipped to, over the tailnet
        (the hub's /api/v1/write, which needs MODULES.services.prometheus.acceptRemoteWrite
        there). Empty means "this host is the hub": nothing is pushed, the local TSDB is the
        store every Grafana reads. 2026-11-14, audit #6 doctrine: naming a hub HERE is also
        the push declaration - the hub derives its firewall/service-graph allow-list from
        exactly this option, so a host that points its remoteWriteTargets at it is
        automatically an admitted pusher. Series arrive at the hub with a `host` external
        label (this host's name) so pushed and locally-scraped data never collide.
      '';
    };

    acceptRemoteWrite = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Accept remote-write pushes from tailnet peers: binds Prometheus' HTTP listener to
        all interfaces and starts it with --web.enable-remote-write-receiver, but the
        firewall opens the port ONLY to the declared pushers (remoteWriteSources - derived
        from the fleet's remoteWriteTargets, cf. Loki's acceptFleetPush/audit #6) and keeps
        loopback working for the local Grafana. Without this flag Prometheus binds loopback
        and no peer can push or scrape it.
      '';
    };

    remoteWriteFrom = mkOption {
      type = types.nullOr (types.listOf types.str);
      default = null;
      example = ["100.99.0.11"];
      description = ''
        Explicit source allow-list for the remote-write port, REPLACING the
        remoteWriteTargets-derived list entirely (audit #6) - set it only when the
        derivation cannot see a pusher (a microVM guest sees nixosConfigurations = {}), and
        restate the derived members alongside the new ones. IPv4/IPv6 addresses or CIDRs
        only. The empty list means "no peer may push" (fail closed).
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
        The EFFECTIVE pusher source list for this hub's write endpoint: remoteWriteFrom when
        set, else every flake host (and only hosts) whose own remoteWriteTargets name this
        host. Read by the firewall rule and the service-graph `prometheus-remote-write` edge
        so the two can never disagree (loki fleetPushSources precedent).
      '';
    };

    remoteWritePeers = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default = remoteWritePeers;
      description = ''
        The hub IPv4 literals THIS host dials for remote write, extracted from its own
        remoteWriteTargets (loopback excluded). The service-graph uses this for the
        `prometheus-remote-write-push` outbound observation; derived from URLs, so guests
        are covered on the client side too.
      '';
    };
  };

  config = lib.mkMerge [
    (mkIf cfg.enable {
      services.prometheus = {
        enable = true;
        # The hub binds openly so peers can remote-write into it (acceptRemoteWrite
        # below); every other host stays loopback-only. The tailnet firewall and the
        # service-graph still gate what actually arrives.
        listenAddress =
          if cfg.acceptRemoteWrite
          then "0.0.0.0"
          else "127.0.0.1";
        port = config.PORTS.prometheus;

        globalConfig.scrape_interval = "5s";

        # The series identity the hub needs to keep pushers apart: hp's node_exporter
        # and akos01's own carry the SAME instance label (127.0.0.1:9100), so without a
        # per-host label the hub's merged TSDB would collide two hosts' streams into one.
        # external_labels ride OUT on remote_write (they never annotate local scrapes),
        # so every series this host ships arrives stamped host="<name>".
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
            # The fleet default vmstat whitelist (^(oom_kill|pgpg|pswp|pg.*fault).*)
            # carries no node_vmstat_allocstall_*/pgscan_direct/pgsteal_direct/
            # compact_stall - the direct-reclaim counters that are the ground truth
            # for "kswapd is losing and processes stall in reclaim" (akos01 burned
            # 95M allocstall_normal before the 2026-11-11 ARC-tuning fix with zero
            # metric coverage - see modules/system/zfs-tuning.nix). Same shape as
            # the default, four extra prefixes; everything already scraped stays.
            extraFlags = [
              "--collector.vmstat.fields=^(oom_kill|pgpg|pswp|pg.*fault|allocstall|compact_stall|pgscan_direct|pgsteal_direct).*"
            ];
          };
        };
      };
    })

    # The node job rides the scrapeJobs funnel like every other job (host-stamped).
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
    # akos01 2026-11-30: coroot's receiver flag + acceptRemoteWrite's receiver flag
    # merged into a doubled --web.enable-remote-write-receiver and every activation of
    # the hub died + rolled back). extraFlags is a list option, so any two modules can
    # collide exactly like this; fail at eval instead.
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

    # The single funnel: every contributor's scrapeJobs, host-stamped by the option's
    # apply, land in the generated prometheus.yml here. Nothing else may assign
    # services.prometheus.scrapeConfigs (the single-writer doctrine, cf. sshClient.blocks).
    (mkIf cfg.enable {
      services.prometheus.scrapeConfigs = cfg.scrapeJobs;
    })

    (mkIf cfg.enable {
      services.prometheus = {
        enableReload = true;

        # ruleFiles glob into a directory that Syncthing populates at runtime, so the files
        # don't exist during the Nix build and promtool can't check them there. Prometheus
        # still validates on reload and keeps the last-good config if a rule file is broken.
        checkConfig = false;
        ruleFiles = ["${cfg.rulesDir}/*.yml" "${cfg.rulesDir}/*.yaml"];
      };

      # The .stfolder MARKER is created alongside the share dir because Syncthing
      # only lays one down in a directory IT creates - a tmpfiles-pre-created share
      # (this rule, first activation of a new sharing host) leaves it missing
      # forever, and the folder then refuses to sync: "folder marker missing (this
      # indicates potential data loss)" - hit on legion5 2026-11-30, the day it
      # joined fleet monitoring (grafana.nix's dashboardsDir rule carries the same
      # fix; hp/akos01 escaped only because their dirs predate this tmpfiles line).
      systemd.tmpfiles.rules = [
        "d ${cfg.rulesDir} 0755 ${config.services.syncthing.user} ${config.services.syncthing.group} - -"
        "d ${cfg.rulesDir}/.stfolder 0755 ${config.services.syncthing.user} ${config.services.syncthing.group} - -"
      ];

      # Reload Prometheus whenever Syncthing adds/updates/removes a rule file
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

      # Sync this machine's rules with every other machine that also enables Prometheus
      MODULES.services.syncthing.enable = true;
      MODULES.services.syncthing.shares = [cfg.rulesDir];
    })

    # ---- hub push/receive (remote_write) ------------------------------------------------
    # A pusher ships its ENTIRE local TSDB (scrapes and OTLP pushes alike) to the hub;
    # the hub opens /api/v1/write to the declared pushers only. Both sides' service-graph
    # edges read MODULES.services.prometheus.remoteWriteSources / remoteWritePeers, the
    # exact lists the firewall uses below (audit #6 doctrine, loki.nix precedent).
    (mkIf (cfg.enable && cfg.remoteWriteTargets != []) {
      services.prometheus.remoteWrite = map (url: {inherit url;}) cfg.remoteWriteTargets;
    })

    (mkIf (cfg.enable && cfg.acceptRemoteWrite) {
      services.prometheus.extraFlags = ["--web.enable-remote-write-receiver"];

      # Same shape as loki.nix's acceptFleetPush: per-source iptables accepts on
      # tailscale0, flushed-and-idempotent via the nixos-fw chain, loopback unaffected
      # (nixos-fw accepts `lo` earlier in the script); an unlisted source hits the
      # default deny. v6 sources only render on IPv6 hosts (enableIPv6=false hosts never
      # create the ip6tables nixos-fw chains - a bare ip6tables -A would abort the whole
      # firewall script; the jail.nix family-gating precedent).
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
      # Syncthing exposes its own Prometheus metrics natively at /metrics on the GUI/API port -
      # no separate exporter binary needed, same as the traefik job above.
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

      # This exporter talks to the Tailscale Cloud API, not the local tailscaled - it only needs
      # working internet/DNS, but the module's default unit is merely `after = network.target`,
      # which is reached well before that on boot. It then fails a burst of quick retries (Restart
      # = "always" with systemd's default RestartSec) and permanently start-limit-hits before
      # network actually comes up. Wait for real connectivity and don't let early failures disable
      # further retries.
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

    (mkIf (cfg.enable && config.services.cloudflared.enable) {
      # cloudflared serves its own Prometheus metrics on every `tunnel run`, no separate
      # exporter binary - the listen address is pinned to PORTS.cloudflaredMetrics by
      # modules/networking/dns/cloudflare.nix's `metrics` config key (cloudflared's built-in
      # default is 20241) - same shape as the traefik/syncthing jobs above. It's the tunnel's own
      # view of the public path: connection/streams up, reconnect counts, request and response
      # bytes - i.e. "is the Cloudflare door actually open", which nothing else can see.
      # (Zone-analytics style metrics would need prometheus-community's cloudflare-exporter,
      # which this nixpkgs does not carry; the tunnel's own numbers are the ones that matter
      # for uptime anyway.)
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

    # coroot-node-agent publishes its own Prometheus /metrics (loopback; PORTS registered
    # by coroot.nix, which deliberately leaves it unscraped - "nothing connects to it"
    # was true until the fleet dashboards wanted agent-side eBPF counters next to
    # node_exporter's). Local scrape only; no service-graph edge needed for loopback.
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
      # Immich exposes its own OTel/Prometheus metrics natively (no separate exporter binary),
      # same as the traefik/syncthing jobs above - just needs telemetry collection switched on.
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
      # Firefly III is a PHP app with no metrics endpoint of its own. Its database and its nginx
      # front end are already covered by the postgres/nginx blocks above (both switch themselves
      # on as soon as firefly-iii.nix enables those services); what's left is the php-fpm pool
      # actually executing the app, which is where request saturation and worker exhaustion show
      # up first. php-fpm publishes that over its own status endpoint on the pool's unix socket.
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
        # That socket is mode 0660, owned by the firefly-iii user and the pool's group - and the
        # exporter runs under a DynamicUser, so joining the group is the only way in.
        SupplementaryGroups = [config.services.firefly-iii.group];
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

    # (litellm's /metrics scrape job lived here; deleted with litellm.nix phase 3
    # 2026-11-09. OmniRoute exposes no Prometheus endpoint - /metrics 404s and
    # /api/metrics is management-API-gated (measured same day) - so gateway-side
    # per-model counters/latencies now live only in the OmniRoute dashboard's own
    # usage pages until a Grafana panel reads that API.)

    (mkIf (cfg.enable && config.MODULES.services.open-webui.enable) {
      # Open WebUI serves no /metrics endpoint and there's no exporter for it; its only
      # instrumentation is OpenTelemetry, which pushes rather than being scraped (request counts
      # and latency histograms per route, plus gauges for total/active/active-today users).
      # Prometheus 3 can receive OTLP directly, so it takes the push itself instead of an
      # otel-collector sitting in between - the receiver is off unless this flag is passed.
      services.prometheus.extraFlags = ["--web.enable-otlp-receiver"];

      # nixpkgs' open-webui is missing opentelemetry-instrumentation-system-metrics, which
      # open_webui/utils/telemetry/instrumentors.py imports unconditionally - so ENABLE_OTEL
      # below turns a working service into a ModuleNotFoundError crash-loop on the stock
      # package. Patched in here rather than in open-webui.nix because this is the block that
      # switches OTel on, and the override costs a local rebuild (of the Python app only - the
      # npm frontend is a separate derivation and still comes from the binary cache).
      services.open-webui.package = pkgs.open-webui.overridePythonAttrs (old: {
        dependencies = old.dependencies ++ [pkgs.python3Packages.opentelemetry-instrumentation-system-metrics];
      });

      services.open-webui.environment = {
        ENABLE_OTEL = "True";
        # Metrics to Prometheus (which is the OTLP receiver), traces to Coroot - coroot's
        # Tracing page is the only span store in the fleet (it runs ClickHouse; grafana OSS
        # cannot store OTLP). Both export verbatim per-signal: the full path is part of the
        # endpoint, so signal-specific env vars do the split.
        ENABLE_OTEL_METRICS = "True";
        ENABLE_OTEL_TRACES =
          if config.MODULES.services.coroot.enable
          then "True"
          else "False";
        # Open WebUI defaults to the OTLP/gRPC exporter, which Prometheus's receiver doesn't
        # speak - it accepts OTLP over HTTP only.
        OTEL_METRICS_OTLP_SPAN_EXPORTER = "http";
        OTEL_OTLP_SPAN_EXPORTER = "http";
        # Passed to the exporters verbatim (no path is appended for us). Samples arrive
        # tagged job="open-webui" from OTEL_SERVICE_NAME's default.
        OTEL_METRICS_EXPORTER_OTLP_ENDPOINT = "http://127.0.0.1:${toString config.PORTS.prometheus}/api/v1/otlp/v1/metrics";
        OTEL_EXPORTER_OTLP_ENDPOINT = "http://127.0.0.1:${toString config.PORTS.coroot}/v1/traces";
        # Match globalConfig.scrape_interval above rather than the 10s OTel default, so pushed
        # series have the same resolution as every scraped one.
        OTEL_METRICS_EXPORT_INTERVAL_MILLIS = "5000";
      };
    })

    (mkIf (cfg.enable && config.MODULES.services.matrix.enable) {
      # Synapse serves its own metrics on a dedicated loopback listener (see matrix.nix), no
      # exporter binary - same shape as the traefik/syncthing/immich jobs above. The mautrix
      # bridges have no metrics endpoint since their bridgev2 rewrite; they show up through the
      # node exporter's systemd collector (unit state) and in Loki via the journal.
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
      # The IdP gate in front of /mdbook (mdbook.nix) serves its own metrics on a separate
      # loopback address (metrics-address there) - request counts and auth outcomes.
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
