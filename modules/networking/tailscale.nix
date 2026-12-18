{
  config,
  pkgs,
  pkgs-unstable,
  lib,
  nixosConfigurations,
  configName,
  ...
}: let
  serveSubmodule = {config, ...}: {
    options = {
      type = lib.mkOption {
        type = lib.types.enum ["serve" "funnel"];
        default = "serve";
        description = "Type identifier for this submodule; must be 'serve' or 'funnel'.";
      };

      target = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Target for the serve command (e.g., 'https://localhost:3000', '/path/to/file', or 'text:Hello').";
      };

      httpPort = lib.mkOption {
        type = lib.types.nullOr lib.types.int;
        default = null;
        description = "Expose an HTTP server at the specified port. only with 'serve' type.";
      };

      httpsPort = lib.mkOption {
        type = lib.types.nullOr lib.types.int;
        default = null;
        description = "Expose an HTTPS server at the specified port.";
      };

      service = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Serve for a service with distinct virtual IP instead on node itself.";
      };

      setPath = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Appends the specified path to the base URL for accessing the underlying service.";
      };

      tcpPorts = lib.mkOption {
        type = lib.types.listOf lib.types.int;
        default = [];
        description = "Expose TCP forwarders at the specified ports.";
      };

      tlsTermTcpPorts = lib.mkOption {
        type = lib.types.listOf lib.types.int;
        default = [];
        description = "Expose TLS-terminated TCP forwarders at the specified ports.";
      };

      tun = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Forward all traffic to the local machine (default false). Only supported for services.";
      };

      yes = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Update without interactive prompts (default false).";
      };

      extraArgs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = "Additional arbitrary flags passed to 'tailscale serve'.";
      };
    };
  };
in {
  options = {
    MODULES.networking.tailscale = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable Tailscale VPN";
      };
      hostIP = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "The Tailscale IP address of this node.";
      };
      tags = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        example = ["tag:management" "tag:route"];
        description = ''
          STABLE identity tags for this node, fed to `tailscale up
          --advertise-tags` (consumed at enrollment; see the enrollment-passthrough
          block of modules/networking/tailscale-policy.nix for why already-enrolled
          nodes are only reconciled by the explicit `tailscale-sync tags --apply`, and
          why normal rebuilds never touch server-side tag state). Policy references
          tags, never hostnames.
        '';
      };
      advertisedRoutes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        example = ["10.210.0.0/24"];
        description = ''
          Subnet prefixes this node advertises to the tailnet, declared for the POLICY
          side only (the tailscale-policy grants/tests derive route access from it).
          It does NOT run `tailscale set --advertise-routes` - on hp that is the tuvpn
          module's perpetual reconcile writer's job (it survives tailscaled restarts,
          which an extraUpFlags entry would not); set this where the advertisement is
          reconciled elsewhere or manually.
        '';
      };
      authKeySecret = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "tailscale/legion5_auth_key";
        description = ''
          sops key holding a preauth (enrollment) auth key for scripted enrollment.
          Distinct from the policy API token by design: enrollment keys are scoped +
          tag-restricted (asserted with `tags` non-empty), the API token is never on a
          robot. The nixpkgs module consumes it via services.tailscale.authKeyFile and
          only runs `tailscale up` with it while no state file exists - node identity
          survives every rebuild.
        '';
      };
      watchdog = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Restart tailscaled when it has been continuously offline for
            `failures` consecutive checks. Guards against the wedged-session
            failure mode seen on hp (2026-10-25): tailscaled keeps running but
            never recovers its NAT mapping / control connection, so the node
            vanishes from the tailnet for hours with no unit failure anywhere.
          '';
        };
        intervalSec = lib.mkOption {
          type = lib.types.int;
          default = 90;
          description = "How often the watchdog probe runs.";
        };
        failures = lib.mkOption {
          type = lib.types.int;
          default = 4;
          description = "Consecutive offline probes before a restart is attempted.";
        };
        cooldownSec = lib.mkOption {
          type = lib.types.int;
          default = 1800;
          description = "Minimum spacing between automatic tailscaled restarts.";
        };
      };
      tailnetDnsName = lib.mkOption {
        type = lib.types.str;
        default = "tail546fb.ts.net";
        description = "The Tailnet DNS name of this node.";
      };
      cert = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Enable automatic TLS certificate generation via Tailscale.";
        };
        domain = lib.mkOption {
          type = lib.types.str;
          default = config.networking.fqdn;
          description = "The domain name for the TLS certificate.";
        };
        certFile = lib.mkOption {
          type = lib.types.str;
          default = "/var/lib/tailscale/cert.pem";
          description = "Path to the TLS certificate file.";
        };
        keyFile = lib.mkOption {
          type = lib.types.str;
          default = "/var/lib/tailscale/key.pem";
          description = "Path to the TLS key file.";
        };
      };

      serve = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule serveSubmodule);
        default = {};
        description = ''
          Attribute set of `tailscale serve`/`funnel` configurations; the attribute name
          is the service name. Each entry's keys are the serveSubmodule options above.
          Example:
            serve."my-service" = { type = "serve"; httpsPort = 443; yes = true; };
        '';
      };
    };
  };

  config = lib.mkIf config.MODULES.networking.tailscale.enable (
    let
      serveAttrs = config.MODULES.networking.tailscale.serve;
      cfgWatchdog = config.MODULES.networking.tailscale.watchdog;

      # One probe = one tailscale status call. "Offline" NetInfo over N
      # consecutive runs restarts tailscaled; any non-offline probe resets the
      # counter, and a cooldown stops pathological flapping.
      watchdogScript = pkgs.writeShellScript "tailscale-watchdog-check" ''
        set -euo pipefail
        TS="${pkgs-unstable.tailscale}/bin/tailscale"
        JQ="${pkgs.jq}/bin/jq"
        DATE="${pkgs.coreutils}/bin/date"
        LOGGER="${pkgs.util-linux}/bin/logger"
        STATE_DIR="/var/lib/tailscale-watchdog"
        COUNT_FILE="$STATE_DIR/offline-count"
        RESTART_FILE="$STATE_DIR/last-restart"
        THRESHOLD="${toString cfgWatchdog.failures}"
        COOLDOWN="${toString cfgWatchdog.cooldownSec}"
        mkdir -p "$STATE_DIR"

        STATUS="$("$TS" status --json 2>/dev/null)" || true
        if [ -z "$STATUS" ]; then
          echo "status call failed; not counting" >&2
          exit 0
        fi
        STATE="$(printf '%s' "$STATUS" | "$JQ" -r '.BackendState // "Unknown"')"
        OFFLINE="$(printf '%s' "$STATUS" | "$JQ" -r '.NetInfo.Offline // "unknown"')"

        if [ "$STATE" != "Running" ]; then
          echo "backend state '$STATE'; not auto-recoverable without creds, not restarting" >&2
          exit 0
        fi
        if [ "$OFFLINE" != "true" ]; then
          # online, or NetInfo not populated yet (fresh start) - reset the counter
          ${pkgs.coreutils}/bin/rm -f "$COUNT_FILE"
          exit 0
        fi

        N="$(cat "$COUNT_FILE" 2>/dev/null || true)"; N="''${N:-0}"
        N=$((N + 1))
        echo "$N" > "$COUNT_FILE"
        # >&2 on purpose: the unit runs LogLevelMax=warning, so the offline
        # progression - the one message worth seeing from a healthy-but-offline
        # tailnet - must ride stderr (err), not stdout (info, would be dropped).
        echo "offline $N/$THRESHOLD consecutive probes" >&2
        if [ "$N" -lt "$THRESHOLD" ]; then
          exit 0
        fi

        NOW="$("$DATE" +%s)"
        LAST="$(cat "$RESTART_FILE" 2>/dev/null || true)"; LAST="''${LAST:-0}"
        SINCE=$((NOW - LAST))
        if [ "$SINCE" -lt "$COOLDOWN" ]; then
          echo "cooldown active ($SINCE s < $COOLDOWN s); skipping restart" >&2
          exit 0
        fi

        ${pkgs.coreutils}/bin/rm -f "$COUNT_FILE"
        echo "$NOW" > "$RESTART_FILE"
        "$LOGGER" -p warning -t tailscale-watchdog "offline for $THRESHOLD probes; restarting tailscaled"
        "${pkgs.systemd}/bin/systemctl" restart tailscaled.service
      '';

      buildServeFlags = s: let
        opt = name: val: lib.optionalString (val != null) "--${name} ${toString val}";
      in
        lib.concatStringsSep " " (
          lib.filter (x: x != "")
          (
            [
              (opt "http" s.httpPort)
              (opt "https" s.httpsPort)
              (opt "service" s.service)
              (opt "set-path" s.setPath)
              (lib.concatMapStringsSep " " (p: "--tcp ${toString p}") s.tcpPorts)
              (lib.concatMapStringsSep " " (p: "--tls-terminated-tcp ${toString p}") s.tlsTermTcpPorts)
              (lib.optionalString s.tun "--tun")
              (lib.optionalString s.yes "--yes")
            ]
            ++ s.extraArgs
          )
        );

      servicesAttrset =
        lib.mapAttrs' (
          name: s: let
            serviceType = s.type;
            targetArg =
              if s.target != null
              then s.target
              else "";
            svc = {
              description = "Tailscale ${serviceType} ${name}";
              after = ["tailscaled.service" "network-online.target"];
              wants = ["tailscaled.service" "network-online.target"];
              wantedBy = ["multi-user.target"];
              # tailscaled reports "active" before it has rejoined the tailnet, so a
              # serve run then fails immediately: block here until the node has a
              # Tailscale IP, and startLimitIntervalSec = 0 keeps the blocked start's
              # quick failures from tripping systemd's start-limit.
              startLimitIntervalSec = 0;
              serviceConfig = {
                ExecStartPre = "${pkgs.bash}/bin/bash -c 'until ${pkgs-unstable.tailscale}/bin/tailscale ip -4 >/dev/null 2>&1; do sleep 1; done'";
                # Serve and Funnel update one config with an ETag. If both
                # reconnect together, retry inside the unit before reporting failure.
                ExecStart = pkgs.writeShellScript "tailscale-${serviceType}-${name}" ''
                  for delay in 1 2 4; do
                    ${pkgs-unstable.tailscale}/bin/tailscale ${serviceType} ${buildServeFlags s} ${targetArg} && exit 0
                    sleep "$delay"
                  done
                  exec ${pkgs-unstable.tailscale}/bin/tailscale ${serviceType} ${buildServeFlags s} ${targetArg}
                '';
                User = "root";
                Restart = "always";
                RestartSec = 5;
              };
            };
          in
            lib.nameValuePair "tailscale-${serviceType}-${name}" svc
        )
        serveAttrs;

      watchdogService = {
        description = "Stuck-tailnet watchdog: restart tailscaled after continuous offline";
        # No network-online.target ordering: this is a timer-triggered probe, it runs
        # long after boot by definition, and `after =` without a dep made systemd warn
        # "ordered after but doesn't depend on it" on every evaluation (fixed 2026-11-15).
        after = ["tailscaled.service"];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${watchdogScript}";
          User = "root";
          # Healthy probes print NOTHING (the script's echoes all sit behind an
          # offline/failure branch), so warning only drops the systemd bookkeeping
          # lines the 1-min timer generates: 157 kB/day hp + 405 kB/day legion5,
          # measured 2026-12-17. Everything the script wants kept is visible under
          # the cap only because it rides stderr (journal level err) or an explicit
          # logger -p warning; a bare logger call defaults to notice and would be
          # dropped (verified 2026-12-18).
          LogLevelMax = "warning";
        };
        # never let a probe failure blackhole the timer
        unitConfig.StartLimitIntervalSec = 0;
      };
    in {
      services.tailscale = {
        enable = true;
        openFirewall = true;
        extraSetFlags = ["--accept-dns=true" "--accept-routes=true"];
        package = pkgs-unstable.tailscale;
      };

      networking = {
        firewall.checkReversePath = "loose";
        domain = "${configName}.${config.MODULES.networking.tailscale.tailnetDnsName}";
        fqdn = "${configName}.${config.MODULES.networking.tailscale.tailnetDnsName}";
        # MagicDNS's intended bare-name path: with the tailnet domain in the search list,
        # glibc asks `baumit-j3011` AS `baumit-j3011.<tailnetDnsName>` - a real MagicDNS
        # name the split-dns forward answers - instead of leaking the bare name to the
        # public servers (measured on legion5 2026-12-08: a tailnet-only device with no
        # local host-record died as a root-zone NXDOMAIN; the FQDN resolved fine). Dotted
        # names are unaffected (ndots:1). The mechanism was measured per-backend (glibc
        # 2.40, unshare-tested, resolvconf + resolved off): glibc keeps ONE domain list
        # where the LAST of `domain`/`search` wins, and openresolv emits its
        # `domain <selfFqdn>` BEFORE the nixpkgs `search` line - so search already wins.
        # networking.domain stays untouched: networking.fqdn consumers need it, and the
        # self-qualified form still resolves via split-dns host-records / fast local
        # NXDOMAIN (see split-dns.nix).
        search = [config.MODULES.networking.tailscale.tailnetDnsName];
      };

      systemd.services =
        {
          tailscale-cert-renewal = lib.mkIf config.MODULES.networking.tailscale.cert.enable {
            description = "Tailscale Certificate Renewal Service";
            after = ["network.target" "tailscaled.service"];
            wants = ["tailscaled.service"];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "/bin/sh -c \'${pkgs.coreutils}/bin/mkdir -p /var/lib/tailscale && ${pkgs-unstable.tailscale}/bin/tailscale cert --cert-file ${config.MODULES.networking.tailscale.cert.certFile} --key-file ${config.MODULES.networking.tailscale.cert.keyFile} ${config.MODULES.networking.tailscale.cert.domain}\'";
              User = "root";
              Group = "root";
            };
          };
        }
        // servicesAttrset
        // lib.optionalAttrs cfgWatchdog.enable {
          tailscale-watchdog = watchdogService;
        };

      systemd.timers = lib.optionalAttrs cfgWatchdog.enable {
        tailscale-watchdog = {
          description = "Periodic tailscale offline watchdog";
          wantedBy = ["timers.target"];
          timerConfig = {
            Unit = "tailscale-watchdog.service";
            OnBootSec = "5min";
            OnUnitActiveSec = "${toString cfgWatchdog.intervalSec}s";
            AccuracySec = "30s";
          };
        };
      };
    }
  );
}
