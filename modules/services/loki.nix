# Loki + Grafana Alloy - the fleet's log spine, and the composition point every other
# log-producing module hangs off:
#
#   * journald of this host rides Alloy -> the LOCAL Loki (job=systemd-journal);
#   * modules contribute tailing/parsing pipelines through
#     MODULES.services.loki.extraAlloyBlocks (the sshClient.blocks pattern: this module is
#     the single writer of /etc/alloy/config.alloy, contributors just append River blocks).
#     Tailed files must be readable by "other": Alloy runs as the static `alloy`
#     service user (static since 2026-12-17, see the jail-break comment on the unit below);
#   * contributed streams are written to `loki.write.fleet`, which pushes every URL in
#     MODULES.services.loki.fleetPushTargets (empty = this host IS the aggregator, and the
#     writer resolves to the local Loki; a pushing host mirrors to the aggregator AND keeps
#     a local copy). Since 2026-11-26 the aggregator is akos01 (the observability hub,
#     where Grafana lives); with MODULES.services.loki.journalFleetPush the journald spine
#     rides the same writer, so the hub holds every host's journal too. Grafana's "Loki
#     (fleet)" datasource (MODULES.services.loki.fleetQueryUrl) is what the IDS/edge
#     dashboards query, so every Grafana in the fleet shows the same IDS and public-edge
#     picture regardless of which host wrote the line.
#
# Cardinality contract for contributors: Loki LABELS stay low-cardinality (event_type,
# signature, country, router...); anything unbounded (client IPs, URIs, full user-agents)
# must live in the log line and be extracted at query time with `| json`.
{
  config,
  lib,
  pkgs,
  nixosConfigurations ? {},
  configName ? "",
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types concatStringsSep;

  cfg = config.MODULES.services.loki;
  dataDir = config.services.loki.dataDir;
  p = config.PORTS;

  # ---- fleet push topology (2026-11-14, audit finding #6) ------------------------------
  # Loki runs with auth_enabled=false (single-node, filesystem storage): whoever can
  # reach the HTTP port can READ every stream and WRITE any labels. Before this,
  # acceptFleetPush opened 8031 on tailscale0 to the WHOLE 100.64.0.0/10, so one
  # compromised tailnet node (a phone, a future guest, anything) could exfiltrate the
  # journald spine or forge the stream labels the IDS dashboards and SG logic key on.
  # The port now opens ONLY to the declared pushers: hosts whose own
  # MODULES.services.loki.fleetPushTargets name this aggregator, resolved from the
  # flake's nixosConfigurations (the cross-host-facts doctrine, cf. amp.nix /
  # modules/services/coroot.nix). fleetPushFrom overrides the derivation.
  myHostIP = config.MODULES.networking.tailscale.hostIP or null;
  # The addresses a push URL may use to name this host: the tailnet IP (what
  # fleetPushTargets actually spell today) and the MagicDNS short name. Both the
  # "http://<addr>:<port>/..." and the portless "http://<addr>/..." shapes count.
  myAddrs = lib.filter (a: a != null && a != "") [myHostIP config.networking.hostName];
  pointsHere = url: lib.any (a: lib.hasInfix "://${a}:" url || lib.hasInfix "://${a}/" url) myAddrs;

  # Other flake hosts that push their fleet streams INTO this Loki.
  derivedFleetPushSources = lib.unique (
    lib.filter (ip: ip != null && ip != "") (
      lib.flatten (
        lib.mapAttrsToList (
          h: hc:
            lib.optionals
            (h != configName && lib.any pointsHere (hc.config.MODULES.services.loki.fleetPushTargets or []))
            [hc.config.MODULES.networking.tailscale.hostIP or null]
        )
        nixosConfigurations
      )
    )
  );

  isV4 = s: builtins.match "[0-9]+(\\.[0-9]+){3}" s != null;
  # iptables/ip6tables -s accepts only addresses/CIDRs; catch typos at eval time, not
  # at the next switch (the firewall script would abort the activation). The v6 arm
  # demands a ':' so hex-looking host names ("cafe") cannot slip through.
  isAddrOrCidr = s: builtins.match "([0-9]+(\\.[0-9]+){3}(/[0-9]{1,2})?|[0-9a-fA-F:]*:[0-9a-fA-F:]*(/[0-9]{1,3})?)" s != null;
  # The aggregators THIS host dials, as IPv4 literals pulled from its own
  # fleetPushTargets. MicroVM guests see nixosConfigurations={} (AGENTS Rule 2), so
  # unlike the pusher derivation this side never needs the flake - the URL carries
  # the address. MagicDNS names are skipped: they cannot become suricata CIDRs.
  fleetAggregators = lib.unique (
    builtins.filter (s: isV4 s && s != "127.0.0.1") (
      map (
        url: let
          m = builtins.match "https?://([^/:]+).*" url;
        in
          if m == null
          then ""
          else builtins.head m
      )
      cfg.fleetPushTargets
    )
  );

  localPushUrl = "http://127.0.0.1:${toString p.loki}/loki/api/v1/push";
  fleetUrls =
    if cfg.fleetPushTargets == []
    then [localPushUrl]
    else cfg.fleetPushTargets;
in {
  options.MODULES.services.loki = {
    enable = mkEnableOption ''
      Loki log aggregation. Comes with a local Grafana Alloy agent that tails this host's own
      systemd journal and pushes it to Loki - promtail (the traditional agent for this) has been
      removed upstream as end-of-life, Alloy is its official replacement.
    '';

    extraAlloyBlocks = mkOption {
      type = types.listOf types.str;
      default = [];
      apply = map lib.trim;
      description = ''
        River config blocks appended, in order, to the generated /etc/alloy/config.alloy -
        the sshClient.blocks doctrine for the Alloy spine: this module is the only writer
        of the file, others contribute source/pipeline blocks. Blocks may reference
        `loki.write.local` and `loki.write.fleet`, which this module always defines. The
        whole file (and thus these blocks) only exists while this module is enabled.
      '';
    };

    retentionPeriod = mkOption {
      type = types.str;
      default = "30d";
      example = "7d";
      description = ''
        limits_config.retention_period for this Loki: how old log data may get before the
        compactor deletes it. The compactor's retention deletion (retention_enabled +
        delete_request_store=filesystem, set unconditionally below) was verified RUNNING
        on akos01 2026-12-17 (expiration.go "smallest retention period" every 15 min) -
        data only "never aged" because nothing was older than the hardcoded 30d when the
        hub's disk ran out; the hub host therefore pins 7d (measured 2026-12-17:
        ~10 GB / 18 days of fleet logs, 7d ~= 4-5 GB steady). Raising it later costs disk
        linearly; lowering it only ever deletes.
      '';
    };

    logLevel = mkOption {
      type = types.str;
      default = "warn";
      example = "info";
      description = ''
        Loki's own server.log_level. Default warn because of self-amplification: Loki's
        INFO chatter (ring heartbeats, per-query plumbing, the compactor's 15-min
        expiration line) rides journald -> Alloy's journal tail -> Loki itself, so the
        store writes its own diary. Measured akos01 2026-12-17: 4 065 loki lines/day of
        ~200k journald lines (~2%). Deliberately NOT paired with a
        journal-tail exclusion of unit="loki.service": the owner reads Loki's own logs in
        the hub, warn is the volume lever, the stream stays complete. Errors and warnings
        still ship: compactor delete failures stay visible. Loki 3.7 rejects a top-level
        log_level key (verified with -verify-config), hence server.log_level.
      '';
    };

    fleetPushTargets = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["http://100.92.36.52:8031/loki/api/v1/push"];
      description = ''
        Loki push URLs the FLEET streams (everything written via loki.write.fleet - IDS,
        public-edge) are shipped to, over the tailnet. Empty means "this host is the
        aggregator": the fleet writer falls back to the local Loki. The receiving hosts
        need MODULES.services.loki.acceptFleetPush. 2026-11-14, audit #6: naming an
        aggregator HERE is also the push declaration - the aggregator derives its
        firewall/service-graph allow-list from exactly this option, so a host that
        points its fleetPushTargets at it is automatically an admitted pusher.
      '';
    };

    acceptFleetPush = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Accept fleet log pushes from tailnet peers: binds Loki's HTTP listener to all
        interfaces, but the firewall opens the port ONLY to the declared pushers
        (MODULES.services.loki.fleetPushSources - derived from the fleet's
        fleetPushTargets, cf. audit #6) and keeps loopback working for the local
        Alloy/Grafana. Without this flag Loki binds loopback and is unreachable from
        any peer.
      '';
    };

    journalFleetPush = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Ship this host's journald spine (loki.process "journal") to
        MODULES.services.loki.fleetPushTargets in addition to the local Loki, so the
        aggregator (and with it the hub's Grafana) sees every host's journal, not just
        the contributed fleet streams. Off by default: the original design kept journals
        local for volume and per-host noise reasons; flip it on hosts where the hub is
        the place you actually read journals (observability-hub topology, 2026-11-26).
        The hub keeps a local copy either way; this only decides the forwarding target.
      '';
    };

    fleetPushFrom = mkOption {
      type = types.nullOr (types.listOf types.str);
      default = null;
      example = ["100.83.255.5" "100.99.0.11"];
      description = ''
        Explicit source allow-list for the fleet push port, REPLACING the
        fleetPushTargets-derived list entirely (audit #6) - set it only when the
        derivation cannot see a pusher, and restate the derived members alongside the
        new ones (listing only a guest IP would silently lock out every derived
        pusher). IPv4 addresses or CIDRs only; v6 entries are ignored on hosts with
        networking.enableIPv6 = false. The case the derivation cannot see is a microVM
        guest: guests deliberately see nixosConfigurations = {} (AGENTS Rule 2), so
        their tailnet IP must be appended HERE on the aggregator, with the mandatory
        duplication comment at the site. The empty list means "no peer may push"
        (fail closed).
      '';
    };

    fleetPushSources = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default =
        if cfg.fleetPushFrom != null
        then cfg.fleetPushFrom
        else derivedFleetPushSources;
      description = ''
        The EFFECTIVE pusher source list for this host's Loki: MODULES.services.loki.fleetPushFrom
        when set, else every flake host (and only hosts) whose own fleetPushTargets
        name this host. Read by the firewall rule above and by the service-graph
        `loki-ingest` edge, so the two can never disagree (single derivation).
      '';
    };

    fleetAggregators = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default = fleetAggregators;
      description = ''
        The IPv4 literals THIS host dials as fleet push targets, extracted from its own
        fleetPushTargets (loopback excluded: it is the local writer, not a peer). The
        service-graph uses this for the `loki-fleet-push` outbound observation: the tap
        on a pushing host sees its own SYNs to the aggregator, and an undeclared egress
        is SG-DRIFT just as much as undeclared ingress (immich precedent, 2026-10-27).
        Derived from URLs, so microVM guests see it too - the push side never needs
        nixosConfigurations.
      '';
    };

    fleetQueryUrl = mkOption {
      type = types.str;
      default = "http://127.0.0.1:${toString p.loki}";
      example = "http://100.92.36.52:8031";
      description = ''
        Base URL of the Loki that holds the fleet streams (where fleetPushTargets land).
        Provisioned into Grafana as the "Loki (fleet)" datasource the IDS/edge dashboards
        pin; on the aggregator host the default loopback URL is already correct.
        2026-11-14, audit #6: a REMOTE fleetQueryUrl is also inbound Loki traffic - the
        Grafana datasource read lands on the aggregator's push port, so only hosts that
        ALSO push (or are added to the aggregator's fleetPushFrom) may query a remote
        fleet Loki; today's remote reader, akos01's Grafana, is covered by its own
        fleetPushTargets. A new query-only host will show up as connection refused on
        the datasource, not as a silent gap.
      '';
    };

    fleetGrafanaUrl = mkOption {
      type = types.nullOr types.str;
      readOnly = true;
      default =
        if config.MODULES.services.grafana.enable
        then config.MODULES.networking.traefik.urlOf "grafana"
        else let
          hubs = lib.filter (u: u != null) (
            lib.mapAttrsToList (
              h: hc:
                if h != configName && hc.config.services.grafana.enable or false
                then hc.config.MODULES.networking.traefik.urlOf "grafana"
                else null
            )
            nixosConfigurations
          );
        in
          if hubs != []
          then lib.head hubs
          else null;
      description = ''
        Where Grafana actually lives for THIS host's UI links: the local instance when
        one runs here, otherwise the observability hub's (the flake host running
        services.grafana). Since 2026-11-26 the hub is akos01 and hp has no Grafana, so
        hp's homepage log/dashboard tiles point across the tailnet at it. null only
        when no flake host runs Grafana at all (microVM guests, which see no
        nixosConfigurations and enable none of this anyway).
      '';
    };
    geoipDatabase = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/var/lib/geoip/GeoLite2-Country.mmdb";
      description = ''
        Path to a MaxMind mmdb (city/country/asn) used by the Traefik edge pipeline
        (modules/networking/traefik.nix) to resolve a client's country when Cloudflare's
        CF-IPCountry header is absent - i.e. Funnel and direct-tailnet traffic. Public
        Cloudflare requests get their country from the header with no database at all, so
        the default (null = skip geo resolution) keeps the public analytics complete.
        The file must exist and be readable by alloy when set; it is not fetched.
      '';
    };
  };

  config = lib.mkMerge [
    (mkIf cfg.enable {
      services.loki = {
        enable = true;
        configuration = {
          auth_enabled = false;

          server = {
            http_listen_address =
              if cfg.acceptFleetPush
              then "0.0.0.0"
              else "127.0.0.1";
            http_listen_port = p.loki;
            # Ring traffic (querier->scheduler/ingester) is process-internal in target=all;
            # bind it to loopback too (it defaulted to 0.0.0.0:9095 - see the common.instance_addr
            # note below for why anything else self-DoSes loki under the fleet's jails).
            grpc_listen_address = "127.0.0.1";
            grpc_listen_port = p.lokiGrpc;
          };

          common = {
            path_prefix = dataDir;
            replication_factor = 1;
            # 2026-10-26, coroot incident anivwpvh: loki auto-detects its ring instance address
            # from the first non-loopback interface = ens18's LAN IP, and dials its OWN
            # scheduler/ingester there. The §3.4 egress jail (modules/security/jail.nix) rightly
            # REJECTs loki dialling the LAN - so target=all rejected itself and every query
            # 500'd (100% availability burn on both hosts). Advertising loopback makes the
            # self-dial a loopback hop (the one thing the jail must allow; see the loki row's
            # allowedLoopbackTCPPorts) instead of a lateral one. This stays loopback even when
            # acceptFleetPush rebinds the HTTP listener: the ring never leaves 127.0.0.1.
            instance_addr = "127.0.0.1";
            storage.filesystem = {
              chunks_directory = "${dataDir}/chunks";
              rules_directory = "${dataDir}/rules";
            };
            ring.kvstore.store = "inmemory";
          };

          schema_config.configs = [
            {
              from = "2024-01-01";
              store = "tsdb";
              object_store = "filesystem";
              schema = "v13";
              index = {
                prefix = "index_";
                period = "24h";
              };
            }
          ];

          limits_config.retention_period = cfg.retentionPeriod;
          server.log_level = cfg.logLevel;
          # 2026-12-17: the hub's concurrent fleet writers exceed the default
          # 4 MiB/s during replay after an outage; retain a bounded 8 MiB/s
          # budget and enough burst capacity for their simultaneous batches.
          limits_config.ingestion_rate_mb =
            if cfg.acceptFleetPush
            then 8
            else 4;
          limits_config.ingestion_burst_size_mb =
            if cfg.acceptFleetPush
            then 16
            else 6;
          # 2026-11-12: the previous out_of_order_time_window is not a Loki
          # config field (the real config validator rejected the whole build).
          # Keep Loki's supported unordered ingestion and its default window;
          # increasing max_chunk_age to widen it also changes memory pressure.
          limits_config.unordered_writes = true;

          compactor = {
            working_directory = "${dataDir}/compactor";
            retention_enabled = true;
            delete_request_store = "filesystem";
          };
        };
      };

      # Remote fleet pushes arrive over tailscale0 only, from the declared pushers
      # (audit #6, see the fleetPushSources derivation at the top). The accept lines live
      # in extraCommands because the per-interface allowedTCPPorts option cannot express a
      # source match; the firewall script flushes nixos-fw before running them (idempotent,
      # the tuvpn/microvm-host precedent) and they land just before the final log-refuse, so
      # an unlisted source hits the default deny. Loopback is blanket-accepted earlier in
      # the same script (`-A nixos-fw -i lo -j nixos-fw-accept`, verified on hp), so the
      # local Alloy/Grafana keep working regardless of this list. The service-graph
      # `loki-ingest` edge reads the SAME MODULES.services.loki.fleetPushSources - the
      # filter and the IDS cannot diverge.
      # v6 sources only render on IPv6 hosts (networking.enableIPv6 = false means the
      # start script never CREATES ip6tables nixos-fw chains - a bare `ip6tables -A`
      # there aborts the whole activation; the jail.nix family-gating precedent).
      networking.firewall.extraCommands = lib.concatStringsSep "\n" (
        lib.optionals cfg.acceptFleetPush (map (src: ''
            ${
              if lib.hasInfix ":" src
              then "ip6tables"
              else "iptables"
            } -w -A nixos-fw -i tailscale0 -s ${src} -p tcp --dport ${toString p.loki} -j nixos-fw-accept
          '')
          (lib.filter (src: !lib.hasInfix ":" src || config.networking.enableIPv6)
            cfg.fleetPushSources))
      );

      assertions = lib.optionals cfg.acceptFleetPush [
        {
          assertion = lib.all isAddrOrCidr cfg.fleetPushSources;
          message = ''
            MODULES.services.loki.fleetPushSources must be plain IPv4/IPv6 addresses
            or CIDRs (got: ${toString cfg.fleetPushSources}). The list is derived from
            other hosts' MODULES.services.loki.fleetPushTargets + tailscale.hostIP, or
            set explicitly via MODULES.services.loki.fleetPushFrom; host names are not
            usable by iptables -s.
          '';
        }
      ];

      # Local agent: reads this host's own journald and pushes it to the Loki instance above,
      # plus the composable `fleet` writer every contributor's blocks forward to.
      # Alloy's NixOS module already grants its service the "systemd-journal" supplementary
      # group, so no extra permission wiring is needed here to read the journal.
      services.alloy.enable = true;
      # Pin the HTTP listen address to PORTS.alloy: Alloy exposes every metric the
      # contributed pipelines mint (stage.metrics on the Suricata EVE tail) on /metrics
      # there, and the prometheus scrape job below reads the same PORTS key.
      services.alloy.extraFlags = ["--server.http.listen-addr=127.0.0.1:${toString p.alloy}"];

      # 2026-12-17: static service user instead of the nixpkgs module's DynamicUser.
      # A DynamicUser's StateDirectory lives under /var/lib/private/alloy (with
      # /var/lib/alloy a symlink onto it), inside audit.nix's jail-break watch - its
      # positions-file churn was 98% of that key's events (see the -p x rule comment in
      # modules/security/audit.nix). A random per-boot uid also means nothing outside
      # the unit can name its files - the same reason homepage.nix went static
      # (2026-10-24 audit #5). The pinned alloy module hardcodes `DynamicUser = true`
      # with no user/group option, so mkForce is the only lever.
      # SupplementaryGroups=systemd-journal (journal tail needs it) is pinned as
      # extraGroups on the user too, so the membership survives regardless of
      # unit-level group handling for static users.
      #
      # The state dir is RENAMED to alloy-state, deliberately: converting
      # /var/lib/alloy in place from the DynamicUser symlink to a real dir is a race
      # that cannot be won (measured on legion5 2026-12-18 with systemd-run: PID1
      # exits 238/STATE_DIRECTORY whenever the path is a symlink, and during an
      # activation the old unit's stop/start cycle re-creates the symlink after any
      # pre-start migration - the switch failed exactly there). Under a fresh name
      # nothing else ever owns or recreates the path, so no ordering can collide.
      # alloy stores its component dir relative to WorkingDirectory, so the pair
      # StateDirectory/WorkingDirectory moves together; the migration below carries
      # data-alloy (positions + storage) over.
      users.users.alloy = {
        isSystemUser = true;
        group = "alloy";
        extraGroups = ["systemd-journal"];
      };
      users.groups.alloy = {};
      systemd.services.alloy.serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "alloy";
        Group = "alloy";
        StateDirectory = lib.mkForce "alloy-state";
        WorkingDirectory = lib.mkForce "%S/alloy-state";
      };

      # One-shot migration (old DynamicUser layouts only): carry the tail positions +
      # component storage from wherever the old unit kept them into the new dir, then
      # unlink the stale /var/lib/alloy symlink and drop the private copy. Positions
      # must survive or the EVE tail re-reads gigabytes from offset 0 (tail_from_end
      # defaults to false). Runs as root (plain oneshot; alloy's User= does not
      # apply). Idempotent: once /var/lib/alloy-state/data-alloy exists, no-op.
      systemd.services.alloy-state-migrate = {
        description = "Carry alloy's DynamicUser state into the static /var/lib/alloy-state";
        wantedBy = ["alloy.service"];
        before = ["alloy.service"];
        serviceConfig = {
          Type = "oneshot";
        };
        script = ''
          new=/var/lib/alloy-state
          mkdir -p "$new"
          if [ ! -e "$new/data-alloy" ]; then
            for src in $(readlink -f /var/lib/alloy 2>/dev/null) /var/lib/private/alloy; do
              if [ -d "$src" ] && [ -e "$src/data-alloy" ]; then
                ${pkgs.coreutils}/bin/mv "$src/data-alloy" "$new/"
                break
              fi
            done
          fi
          # Unlink the stale symlink only while it still points into private/; the
          # old unit may re-create it any time before the switch settles, and a
          # dangling link here is inert (the unit never follows it anymore).
          if [ -L /var/lib/alloy ] && [ "$(readlink /var/lib/alloy)" = "private/alloy" ]; then
            rm -f /var/lib/alloy
          fi
          ${pkgs.coreutils}/bin/rmdir /var/lib/alloy 2>/dev/null || true
          rm -rf /var/lib/private/alloy
          chown -R alloy:alloy "$new"
          chmod 0750 "$new"
        '';
      };

      environment.etc."alloy/config.alloy".text = ''
          // Alloy's own INFO chatter rides the very journal tail it runs (alloy ->
          // journald -> alloy -> loki), so it shares MODULES.services.loki.logLevel with
          // Loki. No CLI flag exists for this on the pinned alloy (verified against
          // `alloy run --help` on akos01 2026-12-17); the River logging block is the
          // first-class knob (alloy validate: ok).
          logging {
            level  = "${cfg.logLevel}"
            format = "logfmt"
          }

          loki.relabel "journal" {
            forward_to = []

            rule {
              source_labels = ["__journal__systemd_unit"]
              target_label  = "unit"
            }

            // Kernel records carry no _SYSTEMD_UNIT, so they'd land label-less on `unit` and
            // the sg-seen drift query ({unit="kernel"} |= "sg-seen") would find nothing.
            // Keep the _KERNEL field one hop longer; loki.process below turns it into
            // unit="kernel" and drops it again.
            rule {
              source_labels = ["__journal__kernel"]
              target_label  = "kernel_field"
            }

            rule {
              source_labels = ["__journal_priority_keyword"]
              target_label  = "level"
            }
          }

          // loki.source.journal drops the __journal_* internals before forwarding, so the
          // stream labels are exactly the ones this spine mints; label_keep pins that set so
          // a future field addition (or the component's auto job label churn) can't explode
          // the index. Measured 2026-11-11 while wiring the IDS dashboards.
          // With journalFleetPush the spine rides `fleet` too (a SECOND endpoint, not a
          // replacement - the local copy stays, per the hub topology's local-first rule).
          loki.process "journal" {
            forward_to = [${concatStringsSep ", " (["loki.write.local.receiver"] ++ lib.optionals cfg.journalFleetPush ["loki.write.fleet.receiver"])}]

            stage.match {
              selector = "{kernel_field=\"kernel\"}"
              stage.static_labels {
                values = { unit = "kernel" }
              }
            }

            // Audit events (modules/security/audit.nix's forwarder) ride this same
            // stream; pull their rule key into a label so the hub's dashboards/alerts
            // select on audit_key= directly instead of re-regexing every query.
            // Cardinality guard: the key universe is bounded by that module's fixed
            // rule set - mount, modules, ptrace, kernel, secret-access, sops-access,
            // jail-break, model-dir, pg-data, svc-exec-<user> (widest family, bounded
            // by MODULES.security.audit.execUsers: 1 value on akos01, 3 on hp) =
            // < 20 label values fleet-wide. Lines without a key= stay unlabelled.
            stage.match {
              selector = "{unit=\"audit-forward.service\"}"
              stage.regex {
                expression = "key=\"(?P<audit_key>[^\"]+)\""
              }
              // One-line map: the alloy fmt check (alloy-config-checked derivation,
              // runs on the real toplevel build) rejects a multi-line single-entry map
              // with "missing ',' in field list" - the runtime `alloy validate`
              // parser accepts it, the fmt checker does not.
              stage.labels { values = { audit_key = "" } }
            }

            stage.label_keep {
              values = ["job", "host", "unit", "level", "audit_key"]
            }
          }

          loki.source.journal "read" {
            forward_to    = [loki.process.journal.receiver]
            relabel_rules = loki.relabel.journal.rules
            // NO path: the empty default is journalctl's own directory resolution
            // (persistent /var/log/journal + runtime /run merged). A positions-FILE
            // path here made newTailer open it as a journal directory and fail
            // every start: "failed to open journal in directory
            // /var/lib/alloy/positions-journal.yml: no such file or directory"
            // (measured 2026-11-30: the component sat unhealthy with
            // target_lines_total=0 on hp for >=7 days - query_range over
            // {job="systemd-journal"} empty - and akos01/legion5 the same way).
            // Alloy persists no cursor either way; the tailer follows from the
            // head of the live journal.
            labels        = {
              job  = "systemd-journal",
              host = "${config.networking.hostName}",
            }
          }

          loki.write "local" {
            endpoint {
              url = "${localPushUrl}"
            }
          }

          // Fleet streams (IDS, public edge, and the journal spine when journalFleetPush
          // is on): pushed to MODULES.services.loki.fleetPushTargets, which defaults to the
          // local Loki on the aggregator. Contributors forward here.
          loki.write "fleet" {
          ${concatStringsSep "\n" (map (url: ''
          endpoint {
            url = "${url}"
          }'')
        fleetUrls)}
          }
        ${concatStringsSep "\n\n" cfg.extraAlloyBlocks}
      '';

      # Rides the scrapeJobs funnel so the hub can tell which host minted each series.
      MODULES.services.prometheus.scrapeJobs = lib.optionals config.MODULES.services.prometheus.enable [
        {
          job_name = "alloy";
          static_configs = [
            {
              targets = ["127.0.0.1:${toString p.alloy}"];
            }
          ];
        }
      ];
    })

    (mkIf (cfg.enable && config.MODULES.services.grafana.enable) {
      services.grafana.provision.datasources.settings.datasources = [
        {
          name = "Loki";
          type = "loki";
          # The pinned uid is load-bearing: provisioned datasources update IN PLACE only
          # when the uid matches, and the synced hand-built dashboards reference "loki" by
          # name. A silent re-key here once orphaned the old row (two "Loki" datasources).
          uid = "loki";
          access = "proxy";
          url = "http://127.0.0.1:${toString p.loki}";
        }
        {
          name = "Loki (fleet)";
          type = "loki";
          uid = "loki-fleet";
          access = "proxy";
          url = cfg.fleetQueryUrl;
        }
      ];
    })

    (mkIf (cfg.enable && config.MODULES.networking.traefik.enable) {
      MODULES.networking.traefik.services.loki = "127.0.0.1:${toString p.loki}";
    })
  ];
}
