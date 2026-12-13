{
  config,
  inputs,
  lib,
  nixosConfigurations,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkMerge mkOption types;
  cfg = config.MODULES.services.gymlog;
  port = toString config.PORTS.gymlog;
  state = "/var/lib/gymlog";
  preferences = "/var/lib/gymlog-config";
  hermesEnabled = config.MODULES.services.hermes-agent.enable;
  plansDir = if hermesEnabled then preferences else state;
  migratePlan = pkgs.writeShellScript "gymlog-migrate-plan" ''
    set -eu
    old=${state}/plans.json
    new=${preferences}/plans.json
    if [ -f "$old" ] && [ ! -e "$new" ]; then
      tmp=$(${pkgs.coreutils}/bin/mktemp ${preferences}/.plans.XXXXXX)
      trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
      ${pkgs.coreutils}/bin/install -m 0640 "$old" "$tmp"
      # Publish the full file without replacing a plan Hermes already wrote.
      ${pkgs.coreutils}/bin/ln -T "$tmp" "$new" || test -f "$new"
    fi
  '';
  hermes = config.services.hermes-agent;
  app = pkgs.applyPatches {
    name = "gymlog-app";
    src = inputs.gymlog + "/app";
    patches = [../../packages/gymlog-mobile-targets.patch];
  };
  python = pkgs.python3.withPackages (ps: [ps.flask ps.gunicorn]);
  mcpPython = pkgs.python3.withPackages (ps: [ps.mcp_1]);
  dashboardSource = nixosConfigurations.${cfg.dashboardHost}.config;
  hermesUnit = {
    after = ["gymlog.service"];
    wants = ["gymlog.service"];
    serviceConfig = {
      BindReadOnlyPaths = [state];
      BindPaths = [preferences];
      SupplementaryGroups = ["gymlog"];
    };
  };
in {
  options.MODULES.services.gymlog = {
    enable = mkEnableOption "GymLog workout PWA behind private Traefik ingress";
    dashboardHost = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Fleet host running GymLog whose remote-written metrics this Grafana displays.";
    };
  };

  config = mkMerge [
    (mkIf cfg.enable {
      users.groups.gymlog = {};
      users.users.gymlog = {
        isSystemUser = true;
        group = "gymlog";
      };

      systemd.services.gymlog = {
        description = "GymLog workout tracker";
        wantedBy = ["multi-user.target"];
        environment = {
          WORKOUT_DATA_FILE = "${state}/logs.json";
          WORKOUT_PLANS_FILE = "${plansDir}/plans.json";
          WORKOUT_CONFIG_FILE = "${preferences}/config.json";
        };
        serviceConfig = {
          User = "gymlog";
          Group = "gymlog";
          StateDirectory = "gymlog";
          StateDirectoryMode = "0750";
          UMask = "0027";
          ExecStartPre = lib.optionals hermesEnabled ["+${pkgs.util-linux}/bin/runuser -u ${hermes.user} -g gymlog -- ${migratePlan}"];
          # The JSON store uses a process-local lock; only threads may share it.
          ExecStart = "${python}/bin/gunicorn --chdir ${app} --bind 127.0.0.1:${port} --workers 1 --threads 4 server:app";
          Restart = "on-failure";
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
        };
      };

      MODULES.networking.traefik = {
        enable = true;
        services.gymlog = "127.0.0.1:${port}";
      };
      # Bind the route to VPN source IPs as well as the private entry point.
      # Prometheus scrapes directly; never proxy its personal metrics.
      services.traefik.dynamicConfigOptions.http = {
        middlewares.gymlog-vpn.ipAllowList.sourceRange = ["100.64.0.0/10" "fd7a:115c:a1e0::/48"];
        routers.gymlog = {
          middlewares = ["gymlog-vpn"];
          rule = lib.mkForce ''Host(`${config.MODULES.networking.traefik.hostOf "gymlog"}`) && !PathRegexp(`(?i)^/metrics(/|$)`)'';
        };
      };
      MODULES.services.prometheus.scrapeJobs = mkIf config.MODULES.services.prometheus.enable [
        {
          job_name = "gymlog";
          static_configs = [{targets = ["127.0.0.1:${port}"];}];
        }
      ];
    })
    (mkIf (cfg.enable && hermesEnabled) {
      # Hermes edits plans and preferences, never the workout history.
      systemd.tmpfiles.rules = ["d ${preferences} 2750 ${hermes.user} gymlog - -"];
      services.hermes-agent.mcpServers.gymlog = {
        command = "${mcpPython}/bin/python";
        args = ["${../../packages/gymlog-mcp.py}" state preferences];
      };
      systemd.services.hermes-agent = hermesUnit;
      systemd.services.hermes-backend = hermesUnit;
    })
    (mkIf (cfg.dashboardHost != null) {
      assertions = [
        {
          assertion = config.MODULES.services.grafana.enable && dashboardSource.MODULES.services.gymlog.enable;
          message = "GymLog dashboard requires local Grafana and a GymLog-enabled dashboardHost.";
        }
      ];
      MODULES.services.grafana.providedDashboards."gymlog.json" = pkgs.writeText "gymlog-dashboard.json" (builtins.replaceStrings ["@GYMLOG_HOST@"] [cfg.dashboardHost] (builtins.readFile ../../dashboards/gymlog.json));
    })
  ];
}
