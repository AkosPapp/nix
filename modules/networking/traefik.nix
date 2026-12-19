{
  config,
  lib,
  pkgs,
  pkgs-unstable,
  nixosConfigurations ? {},
  configName ? "",
  ...
}:
with lib; let
  cfg = config.MODULES.networking.traefik;
  ca = config.MODULES.networking.step-ca;

  # "127.0.0.1:8093" -> "http://127.0.0.1:8093"; anything that already carries a scheme is left alone.
  toUrl = target:
    if hasInfix "://" target
    then target
    else "http://${target}";

  # What `stripPrefix` removes from a route's path: `stripPrefixPath` when set, else the path the
  # route claims. See the stripPrefixPath option for when the two differ.
  stripOf = r:
    if r.stripPrefixPath != null
    then r.stripPrefixPath
    else r.pathPrefix;

  # Deep-remove tables that hold neither keys nor array elements. NixOS renders
  # services.traefik.dynamicConfigOptions with pkgs.formats.toml, which faithfully
  # emits `[http.services.foo.loadBalancer]` for the EMPTY attrset a gated leaf
  # (`...loadBalancer.passHostHeader = mkIf false ...` - the leaf vanishes, its
  # intermediate {} survives) leaves behind. Traefik 3.8 rejects such a standalone
  # table and refuses the ENTIRE dynamic file: every *.hp vhost answered 404 on
  # 2026-12-19 (hp) because hermes-agent's webapp-off leaves emitted one. The
  # poison is per-leaf in several modules and recurs with every gated route, so
  # it is pruned once here instead of teaching every contributor to write whole
  # option values under mkIf.
  pruneEmpty = attrs:
    lib.filterAttrs (_: v: v != null) (
      builtins.mapAttrs (
        _: v: let
          pruned =
            if builtins.isAttrs v
            then pruneEmpty v
            else v;
        in
          if pruned == {}
          then null
          else pruned
      )
      attrs
    );
in {
  options.MODULES.networking.traefik = {
    enable = mkEnableOption "Traefik reverse proxy";

    # (declared first so the fleet-edge board block below can read it) peer hosts whose
    # Traefik serves accessLogs - the fleet's public edge. Derivation pattern of loki.nix.
    fleetAccessLogHosts = lib.mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default = lib.mapAttrsToList (h: hc: h) (
        lib.filterAttrs (
          h: hc:
            h
            != configName
            && hc.config.MODULES.networking.traefik.enable or false
            && hc.config.MODULES.networking.traefik.accessLogs.enable or false
        )
        nixosConfigurations
      );
      description = ''
        Flake host names whose Traefik runs the edge-analytics access-log pipeline. The
        observability hub (the Grafana host, see MODULES.services.loki.fleetGrafanaUrl)
        provisions the fleet-edge board when such a peer exists, even without access logs of
        its own: the job=traefik-access streams ride MODULES.services.loki.fleetPushTargets
        into the hub's Loki (hp is the public door, akos01 the dashboard, 2026-11-26).
      '';
    };

    accessLogs = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Write one JSON access-log line per request to
          /var/log/traefik/access.log (mode 0664 traefik:traefik - readable by the Alloy
          group; the journald copy of the same lines stays the `unit=traefik.service`
          fallback on hosts without the Loki spine). The edge-analytics pipeline in
          modules/services/loki.nix tails this file: it is the ONLY place the fleet's
          public requests exist with the real client IP (X-Forwarded-For via the trusted
          cloudflare/funnel entry points -> ClientHost) plus Cloudflare's country header.
        '';
      };

      keepHeaders = mkOption {
        type = types.listOf types.str;
        default = [
          "User-Agent"
          "Referer"
          "Cf-Ipcountry"
          "Cf-Ray"
          "Cf-Connecting-Ip"
          "Sec-CH-UA-Mobile"
          "Sec-CH-UA-Platform"
        ];
        example = ["User-Agent"];
        description = ''
          Request headers recorded into the JSON line (canonicalized names; logged as
          request_<Name>). Everything not listed is dropped by Traefik itself, so cookies
          and Authorization never reach /var/log or Loki.
        '';
      };
    };

    domain = mkOption {
      type = types.str;
      default = config.networking.hostName;
      defaultText = literalExpression "config.networking.hostName";
      description = ''
        Zone this host serves. Every entry in `services` is published as `<name>.<domain>`, so on
        a host called hp the `firefly` entry answers at https://firefly.hp. The DNS server in
        dns.nix is authoritative for this zone and step-ca only issues names inside it.
      '';
    };

    services = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = literalExpression ''
        {
          firefly = "127.0.0.1:8093";
          grafana = "http://127.0.0.1:8030";
        }
      '';
      description = ''
        service name -> backend. The name becomes the subdomain, the value is `host:port` (plain
        HTTP) or a full `scheme://host:port` URL. Each entry gets a DNS record, a router on the
        HTTPS entry point and a certificate from the local step-ca.
      '';
    };

    privateAudience = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = literalExpression ''
        { hermes-dashboard = "tag:operators"; }
      '';
      description = ''
        service name -> audience TAG for a service that must be reachable only by
        devices carrying that tag. On the policy authority (hp) it turns into a grant
        of tcp 80/443 to THIS host's listener for the tag, plus an ingress-allowed and
        a no-ssh deny test (modules/networking/tailscale-policy.nix).

        HONEST BOUNDARY: a Tailscale grant addresses IP:port, not hostname - a device
        allowed to this listener can REQUEST every other <service>.<domain> router on
        it (forged Host/SNI reaches Traefik; only middleware can refuse). So audience
        tags partition the NETWORK path to the listener only; per-hostname isolation
        needs per-router forwardAuth or a separate node/port, and two audiences on one
        host require an explicit sharedAudienceHosts acknowledgement (assertion).
        Nothing about a service is published or hidden based on this option - DNS and
        routing stay as `services` declares them.
      '';
    };

    defaultService = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "homepage";
      description = ''
        Service that the bare zone name (https://hp) redirects to, or null to leave it unrouted.
      '';
    };

    hostOf = mkOption {
      type = types.raw;
      readOnly = true;
      default = name: "${name}.${cfg.domain}";
      description = "Function: service name -> its hostname (`firefly` -> `firefly.hp`).";
    };

    urlOf = mkOption {
      type = types.raw;
      readOnly = true;
      default = name: "https://${cfg.hostOf name}";
      description = "Function: service name -> its public URL (`firefly` -> `https://firefly.hp`).";
    };

    funnel = {
      enable = mkEnableOption ''
        a second, internet-facing entry point behind Tailscale Funnel. tailscaled terminates TLS
        for the node's own ts.net name (a real Let's Encrypt certificate, so any browser trusts
        it) and hands plain HTTP to Traefik's `funnel` entry point on loopback. Only the routes in
        `funnel.routes` exist there - none of the `<service>.<domain>` routers do, so nothing on
        the tailnet side becomes reachable through the Funnel, whatever Host header is sent
      '';

      routes = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            pathPrefix = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "/paseo";
              description = "Path this route claims. null is a catch-all, at the lowest priority.";
            };
            target = mkOption {
              type = types.str;
              description = "Backend, as `host:port` (plain HTTP) or a full URL.";
            };
            stripPrefix = mkOption {
              type = types.bool;
              default = false;
              description = "Remove the path prefix (see `stripPrefixPath`) before forwarding, for backends that live at their own root.";
            };
            stripPrefixPath = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "/omniroute";
              description = ''
                What `stripPrefix` removes; `pathPrefix` itself when null. Set it *shorter* than
                `pathPrefix` to claim a deeper path than the backend serves from its own root:
                omniroute.nix registers the funnel route at `/omniroute/v1` (nothing else the
                proxy serves is reachable from the Funnel) while the backend still receives its
                own `/v1/...`, so only `/omniroute` is stripped. Must be a prefix of
                `pathPrefix` (asserted) or the backend gets a path it never serves and every
                request 404s.
              '';
            };
            tailnetOnly = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Answer only requests that came from the tailnet, not through the Funnel. tailscaled
                marks Funnel requests with `Tailscale-Funnel-Request` (and strips that header from
                anything a client sends), so this is the router rule that tells the two apart.
              '';
            };
          };
        });
        default = {};
        description = "name -> route on the funnel entry point.";
      };

      baseUrl = mkOption {
        type = types.str;
        readOnly = true;
        default = "https://${config.networking.fqdn}:${toString config.PORTS.traefikFunnelPublic}";
        description = ''
          Where the funnel entry point is reachable from anywhere. Not port 443: on the tailscale
          address that is Traefik's own `websecure` listener for every `<service>.<domain>`, and
          a Funnel there would take it over.
        '';
      };

      urlOf = mkOption {
        type = types.raw;
        readOnly = true;
        default = path: cfg.funnel.baseUrl + path;
        description = "Function: path -> its public URL (`/paseo` -> `https://hp.<tailnet>.ts.net:8443/paseo`).";
      };
    };

    cloudflare = {
      services = mkOption {
        type = types.attrsOf types.str;
        default = {};
        example = literalExpression ''
          {
            m = "127.0.0.1:8008";
            "@" = "127.0.0.1:8008";
          }
        '';
        description = ''
          service name -> backend, published on the internet under Cloudflare. The name becomes
          the label below `MODULES.networking.dns.cloudflare.domain` ("@" being the zone itself),
          so `m` answers at https://m.akosp.app; the value is `host:port` or a full URL, same as
          in `services`. Requests arrive through the Cloudflare Tunnel
          (modules/networking/dns/cloudflare.nix), which terminates TLS at Cloudflare's edge and
          forwards plain HTTP here - so these routers carry no TLS and no step-ca certificate,
          and the tunnel module creates the DNS record for each name. The only internet door
          that exists: nothing here listens on a public port.
        '';
      };

      hostOf = mkOption {
        type = types.raw;
        readOnly = true;
        default = name:
          if name == "@"
          then config.MODULES.networking.dns.cloudflare.domain
          else "${name}.${config.MODULES.networking.dns.cloudflare.domain}";
        description = "Function: service name -> its public hostname (`m` -> `m.akosp.app`, `@` -> `akosp.app`).";
      };

      urlOf = mkOption {
        type = types.raw;
        readOnly = true;
        default = name: "https://${cfg.cloudflare.hostOf name}";
        description = "Function: service name -> its public URL (`m` -> `https://m.akosp.app`).";
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      MODULES.networking.traefik.services.traefik = "127.0.0.1:${toString config.PORTS.traefikDashboard}";

      services.traefik = {
        enable = true;

        # The fleet rendering contract: nixpkgs would generate the dynamic file
        # straight from dynamicConfigOptions (formats.toml faithfully emits every
        # empty intermediate table - see pruneEmpty); we hand it the pruned one.
        # ("traefik-dynamic.toml": the file provider dispatches on EXTENSION -
        # nameless it logs "unsupported file extension" and loads NOTHING,
        # every vhost 404; measured 2026-12-19.)
        dynamicConfigFile = (pkgs.formats.toml {}).generate "traefik-dynamic.toml" (
          pruneEmpty config.services.traefik.dynamicConfigOptions
        );

        staticConfigOptions = {
          entryPoints = {
            # Plain HTTP only exists to bounce to HTTPS (the catch-all router below). It is a
            # router rather than an entry point redirect so that other modules can claim specific
            # plain-HTTP paths ahead of it - step-ca.nix serves the root certificate that way, since
            # a phone can't fetch it over HTTPS before it trusts the CA. The ACME http-01 challenge
            # is answered ahead of both.
            web.address = ":${toString config.PORTS.traefikHttp}";
            websecure.address = ":${toString config.PORTS.traefikHttps}";
            traefik.address = "127.0.0.1:${toString config.PORTS.traefikDashboard}";
          };

          # The certificate for every router comes from this host's own step-ca (step-ca.nix).
          # step-ca hands out 90 day certs (see its claims) so the resolver's renewal window matches.
          certificatesResolvers.stepca.acme = {
            caServer = "https://127.0.0.1:${toString config.PORTS.stepCa}/acme/acme/directory";
            storage = "${config.services.traefik.dataDir}/acme.json";
            certificatesDuration = 2160;
            httpChallenge.entryPoint = "web";
          };

          api = {
            dashboard = true;
            insecure = true;
          };

          log.level = "INFO";
          # Unconfigured, Traefik's accessLog writes CLF lines to stdout -> journal (the
          # unit=traefik.service spine). Enabling accessLogs switches to JSON lines in a
          # dedicated file that the edge-analytics pipeline below tails; permissions need no
          # wiring: Traefik's openAccessLogFile creates the file 0664 (pkg/middlewares/
          # accesslog/logger.go), so the DynamicUser alloy reads without group membership.
          accessLog =
            if cfg.accessLogs.enable
            then {
              # The DIRECTORY must pre-exist: the unit runs as the (static) traefik user,
              # which cannot mkdir under root-owned /var/log - measured on hp 2026-11-13:
              # every boot logged "mkdir /var/log/traefik: permission denied" and the whole
              # pipeline (Alloy -> Loki job=traefik-access) silently tailed nothing.
              filePath = "/var/log/traefik/access.log";
              format = "json";
              fields.headers = {
                # Redact by default (the fleet doctrine): cookies and Authorization must
                # never reach /var/log, let alone Loki.
                defaultMode = "drop";
                names = genAttrs cfg.accessLogs.keepHeaders (_: "keep");
              };
            }
            else {};
        };

        dynamicConfigOptions.http = {
          middlewares =
            {
              https-redirect.redirectScheme = {
                scheme = "https";
                permanent = true;
              };
            }
            // optionalAttrs (cfg.defaultService != null) {
              default-service-redirect.redirectRegex = {
                regex = "^.*$";
                replacement = cfg.urlOf cfg.defaultService;
                permanent = false;
              };
            };

          routers =
            {
              http-redirect = {
                rule = "PathPrefix(`/`)";
                entryPoints = ["web"];
                middlewares = ["https-redirect"];
                service = "noop@internal";
                priority = 1;
              };
            }
            // optionalAttrs (cfg.defaultService != null) {
              default-service = {
                rule = "Host(`${cfg.domain}`)";
                entryPoints = ["websecure"];
                middlewares = ["default-service-redirect"];
                service = "noop@internal";
                tls.certResolver = "stepca";
              };
            }
            // mapAttrs (name: _: {
              rule = "Host(`${cfg.hostOf name}`)";
              service = name;
              entryPoints = ["websecure"];
              tls.certResolver = "stepca";
            })
            cfg.services;

          services =
            mapAttrs (_: target: {
              loadBalancer.servers = [{url = toUrl target;}];
            })
            cfg.services;
        };
      };

      # accessLogs' file dir: root-owned /var/log cannot be mkdir'd by the traefik
      # unit (see the accessLog comment), so tmpfiles owns it.
      systemd.tmpfiles.rules = lib.optionals cfg.accessLogs.enable [
        "d /var/log/traefik 0755 traefik traefik - -"
      ];

      # The file itself must not grow forever: hp's access.log hit 487 MB unrotated
      # (measured 2026-12-17, ~50 MB/day of public traffic).
      # Same doctrine as the suricata eve.json rotation in
      # modules/security/service-graph.nix: maxsize with an hourly-checking
      # daily frequency, copytruncate because Traefik keeps a plain fd open with
      # no HUP reopen (hp's fd carries O_APPEND - flags 02102002 - so
      # the truncate leaves no sparse hole), 3 compressed generations keep the
      # on-disk window; Alloy's positions file follows the truncate and the
      # unshipped tail of a mid-rotation chunk is the same bounded, rare gap the
      # EVE rotation documents.
      services.logrotate.settings = lib.optionalAttrs cfg.accessLogs.enable {
        "/var/log/traefik/access.log" = {
          frequency = "daily";
          maxsize = "100M";
          rotate = 3;
          compress = true;
          delaycompress = true;
          copytruncate = true;
          missingok = true;
        };
      };

      systemd.services.traefik = {
        # lego (Traefik's ACME client) reads this to trust step-ca's certificate, which is signed by
        # our own root and so isn't in any default trust store it ships with.
        environment.LEGO_CA_CERTIFICATES = "${ca.rootCertFile}";
        after = ["step-ca.service" "tailscaled.service" "network-online.target"];
        wants = ["step-ca.service" "tailscaled.service" "network-online.target"];
        # http-01 validation connects to <name>.<domain>, which the local DNS answers with this
        # host's tailscale IP. Traefik only asks for certificates once, when it loads its config,
        # so hold it back until that address exists rather than losing the first attempt.
        serviceConfig.ExecStartPre = "+${pkgs.bash}/bin/bash -c 'until ${pkgs-unstable.tailscale}/bin/tailscale ip -4 >/dev/null 2>&1; do sleep 1; done'";
      };

      # Only the tailnet talks to Traefik - the DNS records all point at the tailscale IP.
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [
        config.PORTS.traefikHttp
        config.PORTS.traefikHttps
      ];
    }

    (mkIf (cfg.accessLogs.enable && config.MODULES.services.loki.enable) (let
      host = config.networking.hostName;
      p = config.PORTS;
      geoStage =
        if config.MODULES.services.loki.geoipDatabase != null
        then ''
          // Funnel/tailnet lines carry no CF-IPCountry; resolve them from the mmdb when
          // the operator provided one (MODULES.services.loki.geoipDatabase).
          stage.match {
            selector = "{country!~\"..\"}"
            stage.geoip {
              source  = "client_ip"
              db      = "${config.MODULES.services.loki.geoipDatabase}"
              db_type = "country"
            }
            stage.labels {
              values = { country = "geoip_country_code" }
            }
          }
        ''
        else "";
    in {
      # Where the public's requests actually come from - the analytics spine: Traefik's
      # JSON access log -> Alloy -> Loki job="traefik-access". ClientHost is the REAL
      # client IP on the cloudflare/funnel entry points (forwardedHeaders.trustedIPs
      # above), and Cloudflare stamps the client country at its edge, so no geo database
      # is needed for the public door. Everything here follows the low-cardinality-label
      # contract of modules/services/loki.nix: entrypoint/router/country/device_class/
      # status_class are bounded sets; IPs, URLs and full UAs ride as structured
      # metadata. This is the LOG-side twin of the suricata edge tap (service-graph):
      # Traefik says what it served, the DPI tap says what crossed the wire.
      MODULES.services.loki.extraAlloyBlocks = [
        ''
            loki.source.file "traefik_access" {
              targets = [
                { __path__ = "/var/log/traefik/access.log", job = "traefik-access", host = "${host}" },
              ]
              forward_to = [loki.process.traefik_access.receiver]
            }

            loki.process "traefik_access" {
              forward_to = [loki.write.fleet.receiver]

              stage.json {
                expressions = {
                  entrypoint  = "entryPointName",
                  router      = "RouterName",
                  method      = "RequestMethod",
                  status      = "DownstreamStatus",
                  client_ip   = "ClientHost",
                  url         = "RequestPath",
                  vhost       = "RequestHost",
                  user_agent  = "request_User-Agent",
                  country     = "request_Cf-Ipcountry",
                  cf_ray      = "request_Cf-Ray",
                  ua          = "request_User-Agent",
                }
              }

              stage.label_drop {
                values = ["filename"]
              }
              // ua/status are promoted to labels ONLY to drive the classifiers below and are
              // dropped again afterwards (they ride on as structured metadata) - selectors in
              // stage.match read labels, not the extracted map.
              stage.labels {
                values = {
                  entrypoint = "",
                  router     = "",
                  vhost      = "",
                  country    = "",
                  ua         = "",
                  status     = "",
                }
              }
              stage.structured_metadata {
                values = {
                  client_ip  = "",
                  url        = "",
                  user_agent = "",
                  cf_ray     = "",
                  status     = "",
                }
              }

          ${geoStage}
              // device_class + status_class exactly as the suricata EVE classifier defines
              // them, so the dashboards' legends match across both sources (the "Public Edge"
              // panel mixes traefik-access and suricata-edge streams in one graph). Duration
              // is a Go nanosecond duration in the line ("12.3ms"); it stays in the JSON for
              // query-side parsing - no metric is minted from it here.
              stage.static_labels {
                values = { device_class = "other" }
              }
              stage.match {
                selector = "{ua=~\"(?i).*(mozilla|chrome|safari|firefox|edg).*\"}"
                stage.static_labels {
                  values = { device_class = "desktop" }
                }
              }
              stage.match {
                selector = "{ua=~\"(?i).*(ipad|tablet).*\"}"
                stage.static_labels {
                  values = { device_class = "tablet" }
                }
              }
              stage.match {
                selector = "{ua=~\"(?i).*(mobile|iphone|ipod|android).*\"}"
                stage.static_labels {
                  values = { device_class = "mobile" }
                }
              }
              stage.match {
                selector = "{ua=~\"(?i).*(bot|crawl|spider|scan|curl|wget|python|aiohttp|go-http|okhttp|java|libwww|masscan|zgrab|nuclei|httpx|censys|shodan).*\"}"
                stage.static_labels {
                  values = { device_class = "bot" }
                }
              }
              stage.label_drop {
                values = ["ua"]
              }
              stage.match {
                selector = "{status=~\"2.*\"}"
                stage.static_labels {
                  values = { status_class = "2xx" }
                }
              }
              stage.match {
                selector = "{status=~\"3.*\"}"
                stage.static_labels {
                  values = { status_class = "3xx" }
                }
              }
              stage.match {
                selector = "{status=~\"4.*\"}"
                stage.static_labels {
                  values = { status_class = "4xx" }
                }
              }
              stage.match {
                selector = "{status=~\"5.*\"}"
                stage.static_labels {
                  values = { status_class = "5xx" }
                }
              }
              stage.label_drop {
                values = ["status"]
              }
            }
        ''
      ];

      # Access-log analytics only pay off where there IS public traffic to analyze; the
      # journald copy already covers tailnet-only hosts.
      assertions = [
        {
          assertion = cfg.cloudflare.services != {} || cfg.funnel.enable;
          message = "MODULES.networking.traefik.accessLogs ships edge analytics, but this host publishes nothing publicly (no cloudflare services, no funnel). Tailnet-only access logs already ride journald; leave accessLogs off.";
        }
      ];
    }))

    # The "where do requests come from" board (uid fleet-edge, folder "Fleet"),
    # git-provisioned by modules/services/grafana.nix. Country/device/IP panels read
    # job=traefik-access; the DPI cross-check pairs it with the suricata loopback tap.
    # Lives OUTSIDE the accessLogs block because the Grafana that shows it is the hub's,
    # which does not run access logs itself (2026-11-26 hub split: hp produces the
    # streams, akos01's Grafana renders them). Either the host has the streams locally
    # or the fleet's edge hosts ship theirs here via MODULES.services.loki
    # .fleetPushTargets - fleetAccessLogHosts says which peers do.
    (mkIf (cfg.enable && config.MODULES.services.grafana.enable && (cfg.accessLogs.enable || cfg.fleetAccessLogHosts != [])) {
      MODULES.services.grafana.providedDashboards = {
        "fleet-edge.json" = ../../dashboards/fleet-edge.json;
      };
    })

    (mkIf cfg.funnel.enable {
      assertions =
        mapAttrsToList (name: r: {
          assertion = r.stripPrefixPath == null || (r.pathPrefix != null && hasPrefix r.stripPrefixPath r.pathPrefix);
          message = ''
            MODULES.networking.traefik.funnel.routes.${name}: stripPrefixPath is
            "${toString r.stripPrefixPath}", which does not start the route's own pathPrefix
            "${toString r.pathPrefix}" - stripping it would forward a path the backend never serves.
            Leave it null to strip pathPrefix itself.
          '';
        })
        cfg.funnel.routes;

      MODULES.networking.tailscale.serve = {
        traefik = {
          type = "funnel";
          target = "http://127.0.0.1:${toString config.PORTS.traefikFunnel}";
          httpsPort = config.PORTS.traefikFunnelPublic;
        };
      };

      services.traefik.staticConfigOptions.entryPoints.funnel = {
        # Loopback only; the sole client is tailscaled's Funnel proxy, whose X-Forwarded-* headers
        # (the real client address among them) are trusted for that reason.
        address = "127.0.0.1:${toString config.PORTS.traefikFunnel}";
        forwardedHeaders.trustedIPs = ["127.0.0.1/32"];
      };

      services.traefik.dynamicConfigOptions.http = {
        middlewares =
          {
            # TLS ended in tailscaled; tell the backends the client was on HTTPS.
            funnel-https.headers.customRequestHeaders.X-Forwarded-Proto = "https";
          }
          // mapAttrs' (name: r: nameValuePair "funnel-${name}-strip" {stripPrefix.prefixes = [(stripOf r)];})
          (filterAttrs (_: r: r.stripPrefix && r.pathPrefix != null) cfg.funnel.routes);

        routers =
          mapAttrs' (name: r:
            nameValuePair "funnel-${name}" ({
                rule =
                  (
                    if r.pathPrefix == null
                    then "PathPrefix(`/`)"
                    else "PathPrefix(`${r.pathPrefix}`)"
                  )
                  + optionalString r.tailnetOnly " && !HeaderRegexp(`Tailscale-Funnel-Request`, `.+`)";
                entryPoints = ["funnel"];
                service = "funnel-${name}";
                middlewares = ["funnel-https"] ++ optional (r.stripPrefix && r.pathPrefix != null) "funnel-${name}-strip";
              }
              # Below every path route (their default priority is their rule's length).
              // optionalAttrs (r.pathPrefix == null) {priority = 1;}))
          cfg.funnel.routes
          # A Funnel request to a tailnet-only path fails that route's rule, and would otherwise
          # fall through to the catch-all; this catches it first and answers with nothing.
          // mapAttrs' (name: r:
            nameValuePair "funnel-${name}-funnel-denied" {
              rule = "PathPrefix(`${r.pathPrefix}`)";
              entryPoints = ["funnel"];
              service = "noop@internal";
              priority = 2;
            })
          (filterAttrs (_: r: r.tailnetOnly && r.pathPrefix != null) cfg.funnel.routes);

        services = mapAttrs' (name: r:
          nameValuePair "funnel-${name}" {
            loadBalancer.servers = [{url = toUrl r.target;}];
          })
        cfg.funnel.routes;
      };
    })

    # The internet-facing door that isn't the Funnel: everything arrives from cloudflared over
    # loopback (one ingress rule per routed hostname lands here), Cloudflare's edge has
    # already terminated TLS with its own Universal SSL certificate, and Host decides what
    # answers. No certResolver anywhere - there is no TLS on this entry point to resolve for.
    (mkIf (cfg.cloudflare.services != {}) (let
      # Traefik reserves "@" in object names (name@provider) - a router literally named
      # "cloudflare-@" is rejected as "not fully qualified" and never matches (2026-10-24).
      # The zone apex key "@" therefore gets a safe component name instead.
      cfName = name:
        if name == "@"
        then "cloudflare-apex"
        else "cloudflare-${name}";
    in {
      assertions = [
        {
          assertion = config.MODULES.networking.dns.cloudflare.enable;
          message = "MODULES.networking.traefik.cloudflare.services needs MODULES.networking.dns.cloudflare - without the tunnel there is nothing to reach this entry point.";
        }
      ];

      services.traefik.staticConfigOptions.entryPoints.cloudflare = {
        # Loopback only; the sole client is cloudflared on this machine, whose X-Forwarded-For
        # carries the real client IP (Cloudflare sets it at the edge).
        address = "127.0.0.1:${toString config.PORTS.traefikCloudflare}";
        forwardedHeaders.trustedIPs = ["127.0.0.1/32"];
      };

      services.traefik.dynamicConfigOptions.http = {
        middlewares.cloudflare-https.headers.customRequestHeaders.X-Forwarded-Proto = "https";

        routers = mapAttrs' (name: _:
          nameValuePair (cfName name) {
            rule = "Host(`${cfg.cloudflare.hostOf name}`)";
            entryPoints = ["cloudflare"];
            service = cfName name;
            middlewares = ["cloudflare-https"];
          })
        cfg.cloudflare.services;

        services = mapAttrs' (name: target:
          nameValuePair (cfName name) {
            loadBalancer.servers = [{url = toUrl target;}];
          })
        cfg.cloudflare.services;
      };
    }))
  ]);
}
