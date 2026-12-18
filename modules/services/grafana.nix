{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types literalExpression;

  cfg = config.MODULES.services.grafana;

  exportDashboards = pkgs.writeShellScriptBin "grafana-export-dashboards" ''
    set -euo pipefail

    GRAFANA_URL="http://127.0.0.1:${toString config.PORTS.grafana}"   # hit it locally, skip the proxy
    ADMIN_PASSWORD="$(cat ${config.sops.secrets."grafana/admin_password".path})"
    AUTH="admin:$ADMIN_PASSWORD"
    OUT_DIR="${cfg.dashboardsDir}"

    mkdir -p "$OUT_DIR"

    ${pkgs.curl}/bin/curl -s -u "$AUTH" "$GRAFANA_URL/api/search?type=dash-db" | \
    ${pkgs.jq}/bin/jq -r '.[] | "\(.uid)\t\(.folderTitle // "")"' | \
    while IFS=$'\t' read -r uid folder; do
      # Unfoldered dashboards come back with an empty folderTitle and belong at the
      # provisioner's root, NOT a "General" subfolder: that name is Grafana's reserved
      # pseudo-folder, foldersFromFilesStructure refuses to create it ("A folder with that
      # name already exists"), and that aborts provisioning for EVERY dashboard.
      if [ -n "$folder" ]; then
        mkdir -p "$OUT_DIR/$folder"
        target="$OUT_DIR/$folder/$uid.json"
      else
        target="$OUT_DIR/$uid.json"
      fi
      ${pkgs.curl}/bin/curl -s -u "$AUTH" "$GRAFANA_URL/api/dashboards/uid/$uid" | \
        ${pkgs.jq}/bin/jq '.dashboard | del(.id)' \
        > "$target"
      echo "Exported $uid → ''${folder:+$folder/}"
    done
  '';
in {
  options.MODULES.services.grafana = {
    enable = mkEnableOption "Grafana monitoring dashboard";

    dashboardsDir = mkOption {
      type = types.str;
      default = "/var/lib/grafana-dashboards";
      description = ''
        Directory Grafana provisions dashboards from. Syncthing-synced to every other
        Grafana host, so dropping or editing a dashboard JSON here propagates everywhere.
      '';
    };

    providedDashboards = mkOption {
      type = types.attrsOf types.path;
      default = {};
      example = literalExpression ''{ "fleet-ids.json" = ../../dashboards/ids.json; }'';
      description = ''
        Git-provisioned dashboards: name -> store path of a dashboard JSON, rendered into
        /etc/grafana-fleet-dashboards and served by a second (read-only) file provider, so
        fleet boards are reviewed and versioned instead of drifting through the Syncthing
        `dashboardsDir`. Concern-owner modules contribute here (IDS board from
        service-graph, edge board from traefik). NOTE: the JSONs live in top-level
        dashboards/, NOT modules/ - the flake auto-imports EVERY file under modules/ as a
        NixOS module, so a .json there gets `import`ed as Nix and fails the whole eval.
      '';
    };

    defaultDashboardPath = mkOption {
      type = types.nullOr types.str;
      # The git-provided Fleet Overview (uid fleet-overview-v2): /etc/grafana-fleet-dashboards
      # is populated by the same switch that re-renders grafana.ini, so the path can never
      # dangle the way the old syncthing-seeded system-overview-v1.json default did (that
      # file existed only as a one-off grafana-export-dashboards artifact). Grafana
      # reads this file directly as the home dashboard - it is not a provider save, so the
      # uid does not have to be unique against the dashboardsDir copies.
      default = "/etc/grafana-fleet-dashboards/fleet-overview.json";
      example = "/var/lib/grafana-dashboards/system-overview-v1.json";
      description = ''
        Absolute path to a dashboard JSON (e.g. one provisioned under `dashboardsDir`) to
        use as Grafana's home dashboard instead of the built-in welcome page. Null keeps
        Grafana's default.
      '';
    };
  };

  config = mkIf cfg.enable {
    sops.secrets."grafana/secret_key" = {
      mode = "0400";
      owner = "grafana";
    };

    sops.secrets."grafana/admin_password" = {
      mode = "0400";
      owner = "grafana";
    };

    services.grafana = {
      enable = true;
      settings = {
        server = {
          http_port = config.PORTS.grafana;
          http_addr = "127.0.0.1";
          domain = config.MODULES.networking.traefik.hostOf "grafana";
          root_url = config.MODULES.networking.traefik.urlOf "grafana";
        };
        analytics.reporting_enabled = false;
        security = {
          admin_user = "admin";
          secret_key = "$__file{${config.sops.secrets."grafana/secret_key".path}}";
          admin_password = "$__file{${config.sops.secrets."grafana/admin_password".path}}";
        };
        dashboards = lib.optionalAttrs (cfg.defaultDashboardPath != null) {
          default_home_dashboard_path = cfg.defaultDashboardPath;
        };
      };

      provision = {
        enable = true;
        datasources.settings.datasources = [
          {
            name = "Prometheus";
            type = "prometheus";
            # Deliberately NO uid pin: existing rows were provisioned without one and
            # changing it would orphan the live row (dashboards break). Fleet dashboards
            # therefore reference prometheus by TYPE, which resolves to this isDefault
            # row; loki/loki-fleet are uid-pinned and referenced by uid.
            access = "proxy";
            url = "http://127.0.0.1:${toString config.PORTS.prometheus}";
            isDefault = true;
          }
        ];

        dashboards.settings = {
          apiVersion = 1;
          providers = [
            {
              name = "synced";
              folder = "Synced";
              type = "file";
              disableDeletion = false;
              allowUiUpdates = false;
              updateIntervalSeconds = 30;
              options = {
                path = cfg.dashboardsDir;
                foldersFromFilesStructure = true;
              };
            }
            {
              # Git-tracked fleet boards (MODULES.services.grafana.providedDashboards):
              # read-only from /etc, deleted from the UI when the repo drops them.
              name = "fleet";
              folder = "Fleet";
              type = "file";
              disableDeletion = true;
              allowUiUpdates = false;
              updateIntervalSeconds = 30;
              options = {
                path = "/etc/grafana-fleet-dashboards";
                foldersFromFilesStructure = false;
              };
            }
          ];
        };
      };
    };

    # World-readable so grafana can read files whatever uid Syncthing writes as. The
    # .stfolder marker rides along for the same reason as prometheus.nix's rulesDir
    # (legion5 2026-11-30: a tmpfiles-pre-created share never gets the marker and never syncs).
    systemd.tmpfiles.rules = [
      "d ${cfg.dashboardsDir} 0755 ${config.services.syncthing.user} ${config.services.syncthing.group} - -"
      "d ${cfg.dashboardsDir}/.stfolder 0755 ${config.services.syncthing.user} ${config.services.syncthing.group} - -"
    ];

    # Git-tracked boards land in /etc for the "fleet" provider above. The entry must be
    # an attrset ({source = ...}): assigning a bare PATH to an environment.etc submodule
    # makes the module loader `import` the path as a MODULE FILE (measured 2026-11-12:
    # the dashboard JSON then dies Nix parsing).
    environment.etc =
      lib.mapAttrs' (name: source: {
        name = "grafana-fleet-dashboards/${name}";
        value = {inherit source;};
      })
      cfg.providedDashboards;

    # Pulls every dashboard currently in Grafana's own DB out into dashboardsDir, so it's picked
    # up by the "synced" file provisioner above and propagated to every other machine via
    # Syncthing. Needs to read the admin_password secret, so run as root (or grafana).
    environment.systemPackages = [exportDashboards];

    MODULES.services.syncthing.enable = true;
    MODULES.services.syncthing.shares = [cfg.dashboardsDir];

    # The core fleet boards. Registered here (not as the option default - a `default` is
    # shadowed the moment any module ASSIGNS providedDashboards, which traefik/service-graph/
    # coroot all do) and merged with theirs via the attrsOf // merge. Concern-owners may
    # register more from their own modules. fleet-overview is ALSO the home dashboard
    # (defaultDashboardPath), service-detail is its per-unit drill-down; audit +
    # ids-events are the auditd/suricata boards (uids fleet-audit-v1 / fleet-ids-drill-v1).
    MODULES.services.grafana.providedDashboards = {
      "fleet-overview.json" = ../../dashboards/fleet-overview.json;
      "service-detail.json" = ../../dashboards/service-detail.json;
      "audit.json" = ../../dashboards/audit.json;
      "ids-events.json" = ../../dashboards/ids-events.json;
    };

    MODULES.networking.traefik.enable = true;
    MODULES.networking.traefik.services.grafana = "127.0.0.1:${toString config.PORTS.grafana}";
  };
}
