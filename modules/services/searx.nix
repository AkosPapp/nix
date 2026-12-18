{
  config,
  pkgs,
  pkgs-unstable,
  options,
  lib,
  ...
}: {
  options = {
    MODULES.services.searx = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable searx search engine";
      };
    };
  };

  config = lib.mkIf config.MODULES.services.searx.enable (
    let
      port = config.PORTS.searx;
    in {
      MODULES.networking.traefik.enable = true;
      MODULES.networking.traefik.services.searx = "127.0.0.1:${toString port}";
      # Metasearch waits for external engines (request_timeout 4.0 below), not a
      # local CRUD endpoint - hence a 5s objective. Availability stays separate.
      MODULES.services.corootAlerts.latencySlis."_:Unknown:searx" = {
        histogramQuery = ''container_http_inbound_requests_duration_seconds_total_bucket{container_id="/system.slice/searx.service"}'';
        objectiveBucket = 5.0;
      };

      services.searx = {
        enable = true;
        # Engine scrapers break often; the stable channel's searxng lags unstable by months.
        package = pkgs-unstable.searxng;
        environmentFile = config.sops.templates."searx.env".path;

        settings = {
          server = {
            port = port;
            bind_address = "127.0.0.1";
            secret_key = "$SEARX_SECRET_KEY"; # substituted from environmentFile at start
            base_url = config.MODULES.networking.traefik.urlOf "searx";
            # Only reachable via Traefik on LAN/tailnet; the limiter would just see the proxy IP.
            limiter = false;
          };

          # JSON format for API calls from scripts and agents
          search = {
            formats = [
              "html"
              "json"
            ];
            suspended_times = {
              SearxEngineAccessDenied = 3600;
              SearxEngineCaptcha = 3600;
              SearxEngineTooManyRequests = 600;
            };
          };

          outgoing = {
            request_timeout = 4.0;
            max_request_timeout = 10.0;
          };

          # 2026-12-17: yahoo consistently returned HTTP 500 and qwant denied access
          # on both hosts. Keep working bing/DDG/brave/google-cse coverage; their
          # transient CAPTCHA/rate limits are not evidence of a dead engine.
          # Upstream marks mojeek inactive (PoW CAPTCHA); disabled=false cannot enable it.
          engines = [
            {
              name = "bing";
              disabled = false;
            }
            {
              name = "qwant";
              disabled = true;
            }
            {
              name = "yahoo";
              disabled = true;
            }
            {
              # 2026-12-17: every recorded query returned HTTP 403 on both hosts.
              # Wikipedia infoboxes and the working web engines remain available.
              name = "wikidata";
              disabled = true;
            }
          ];

          general = {
            instance_name = "My Searx Instance";
          };
        };
        domain = config.MODULES.networking.traefik.urlOf "searx";

        # Local instance for caching.
        redisCreateLocally = true;
      };

      sops.secrets."searx/secret_key" = {};
      sops.templates."searx.env" = {
        content = ''
          SEARX_SECRET_KEY=${config.sops.placeholder."searx/secret_key"}
        '';
        restartUnits = ["searx-init.service" "searx.service"];
      };
    }
  );
}
