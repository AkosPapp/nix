# Tailscale Service advertisement for the DRBD-takeover workloads (owner ask
# 2026-12-21, design /tmp/ha-single-url.txt): publish the gateway as the named
# tailnet service `svc:<name>` (MagicDNS https://<name>.<tailnet>/) whose
# endpoint follows the volume, so tailnet clients configure ONE name once and
# never repoint it again. This module is the advertisement half only - the
# service object itself is created via the Tailscale API (RUNBOOK-tailscale-
# policy.md "Services" section; `tailscale-sync`-style one-time ops), and the
# ACL (`autoApprovers.services` + the tailnet -> svc grant) lives in the policy
# module like every other tailnet fact.
#
# Mechanics (tailscale v1.106 CLI, `tailscale serve --help` + kb/1552 verified
# 2026-12-21): `tailscale serve --service=svc:<name> --https=443 <target>`
# configures AND advertises the node as a service host in one call;
# withdrawal is `serve --yes drain svc:<name>` then `serve --yes clear
# svc:<name>` (the svc-scoped positional subcommands - see ExecStop), and a
# node that simply stops advertising (config cleared, or the device going
# offline - a hard host death closes its WireGuard session and control marks
# it gone) drops out of the endpoint set. Traffic goes ONLY to hosts that are
# currently advertising, so the correctness rule "the dormant host must be
# ABSENT" is enforced exactly like the cloudflared connector is: the unit rides
# the promoter chain (WantedBy=ha-<res>.target via mkForce, nothing boot-
# wanted) and carries the same ConditionPathIsMountPoint stray-start guard.
# Split endpoints (both hosts advertising the same svc) would double-open the
# gateway's SQLite volume - impossible while DRBD holds, because only the
# Primary mounts it and this unit only starts on a mounted bind (and the app
# unit behind it is gated by the identical pair).
#
# TLS: the `--https` endpoint type makes tailscaled serve the tailnet-issued
# leaf for <name>.<tailnet-domain> (the same CA/trust path omniroute.hp vhosts
# already use on member devices - MagicDNS names resolve via the tailnet and
# the leaf chains to the tailnet CA cert every 1.9x client trusts with
# `tailscale cert`-style provisioning; verified live 2026-12-21: hp already
# holds hp.tail546fb.ts.net's leaf under this exact mechanism, so a client
# trusts it with system trust once the tailnet CA is enabled, which it is
# fleet-wide since the omniroute.hp vhosts went in).
#
# LIFECYCLE: ExecStart=oneshot (idempotent `serve --bg` + get-config proof),
# ExecStop removes the endpoint mapping. A graceful chain stop therefore
# un-registers the endpoint BEFORE the app dies (after= on the app unit
# reverses on stop); a hard death needs nothing - the device itself leaves the
# tailnet and control drops it from the service's host set.
{
  config,
  options,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption mkForce types;

  cfg = config.MODULES.networking.tailscaleSvc;

  # Fleet fact, not per-host value (identical on every data host by definition):
  # the svc: name lives in hosts/ha-faces.nix (ha-placement.nix precedent).
  faces = import ../../hosts/ha-faces.nix;

  unitName = "tailscale-svc-${cfg.serviceName}";

  # Same defense service-ha uses: only touch the edge table where the module
  # exists (the VM-test and witness module lists are hand-picked).
  hasServiceGraph = (options.MODULES.security.serviceGraph.allow or null) != null;
in {
  options.MODULES.networking.tailscaleSvc = {
    enable = mkEnableOption ''
      advertise this host as a Tailscale Service host for `svc:${cfg.serviceName}`
      gated on the DRBD takeover chain (starts only while `chainTarget` is up,
      stops - AND un-advertises - with it). Enable identically on every data
      host of the resource; only the Primary's unit can ever be running, so the
      service's endpoint set always names exactly the host holding the volume.
      The tailnet service object + its ACL come from
      MODULES.networking.tailscalePolicy + the one-time API create (see this
      file's header and RUNBOOK-tailscale-policy.md).
    '';

    serviceName = mkOption {
      type = types.str;
      default = faces.tailscaleSvc.serviceName;
      defaultText = lib.literalExpression "hosts/ha-faces.nix tailscaleSvc.serviceName";
      example = "vaultwarden";
      description = "Service name (the `svc:` object must exist on the tailnet under exactly `svc:<name>`, with tcp:443 among its declared ports); MagicDNS becomes `https://<name>.<tailnet-domain>/`.";
    };

    target = mkOption {
      type = types.str;
      default = "http://127.0.0.1:${toString config.PORTS.omniroute}";
      defaultText = lib.literalExpression "http://127.0.0.1:PORTS.omniroute";
      description = "Local endpoint the proxy forwards to (plain HTTP on loopback, same reasoning as cloudflare-ha-tunnel.nix: no Traefik dependency on the dormant partner).";
    };

    httpsPort = mkOption {
      type = types.port;
      default = 443;
      description = "The HTTPS port this host serves for the service (must be among the ports the svc: object declares).";
    };

    chainTarget = mkOption {
      type = types.str;
      default = "ha-omniroute.target";
      description = "Promoter-owned target this advertisement rides (start = advertise, stop = un-advertise).";
    };

    appUnit = mkOption {
      type = types.str;
      default = "omniroute.service";
      description = "App unit ordered-after on start (advertise only once the backend listens) and ordered-BEFORE on stop (un-advertise before the app dies - the graceful drain order).";
    };

    conditionPath = mkOption {
      type = types.nullOr types.str;
      default = "/var/lib/omniroute";
      description = "Stray-start guard, identical to the takeover app units: only start while the DRBD bind is mounted (i.e. only ever on the Primary).";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = config.MODULES.networking.tailscale.enable;
        message = "MODULES.networking.tailscaleSvc needs MODULES.networking.tailscale (tailscaled + the tailscale0 fact).";
      }
    ];

    systemd.services.${unitName} = {
      description = "Tailscale Service host for svc:${cfg.serviceName} (DRBD-gated)";
      wantedBy = mkForce [cfg.chainTarget];
      after = [cfg.chainTarget "tailscaled.service" cfg.appUnit];
      # NOT before= appUnit: `after = [appUnit]` already orders stop in the
      # REVERSE direction (this unit stops BEFORE the app dies on chain stop),
      # which is the drain order we want. unitConfig keys do NOT reverse
      # (systemd.service(5)) - so ExecStop's drain/clear calls always run while
      # the app still exists (they must: control-plane work, not a local dial).
      unitConfig = lib.filterAttrs (_: v: v != null) {
        # Stop PROPAGATION (measured live drill 2026-12-21 18:44, defect D2):
        # WantedBy only pulls the start direction - a chain stop left this
        # unit (and the CF twin) happily running on the demoted node.
        # PartOf= on the promoter's target is the documented reverse edge:
        # stop/restart of the target stops us with it. The chain of
        # propagation is complete: the reactor generates
        # `ha-<res>.target PartOf= drbd-services@<res>.target`, so BOTH stop
        # paths (`systemctl stop ha-<res>.target` and the evict/demote stop
        # of `drbd-services@<res>.target`) reach the faces, and the
        # `after = [chainTarget appUnit]` order reverses on stop, so
        # withdrawal runs while the app still lives.
        PartOf = cfg.chainTarget;
        ConditionPathIsMountPoint = cfg.conditionPath;
      };
      # Block on the tailnet like the serve module does (tailscaled reports
      # active before it rejoined; a serve call then fails) - same until-loop.
      serviceConfig = let
        ts = "${config.services.tailscale.package}/bin/tailscale";
        waitTailnet = "${pkgs.bash}/bin/bash -c 'until ${ts} ip -4 >/dev/null 2>&1; do sleep 1; done'";
        svc = "svc:${cfg.serviceName}";
        ep = "--service=${svc} --https=${toString cfg.httpsPort}";
        # get-config takes ONLY --service (no endpoint flags - CLI usage text
        # verified on hp 1.106.5 the same day the off/serve forms were).
        gcfg = "--service=${svc}";
      in {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "5min";
        TimeoutStopSec = "1min";
        ExecStartPre = waitTailnet;
        # `serve --bg` (kb/1552 says the --service form already defaults to
        # background mode; --bg is stated explicitly anyway - the flag exists,
        # verified on the live CLI) applies the endpoint config and returns, so
        # a oneshot fits. State is then PROVED with `get-config` rather than
        # trusted from the exit code. Retries are safe: re-running serve with
        # the same flags updates the same endpoint config (idempotent per
        # kb/1552), and a transient control-plane refusal self-heals.
        ExecStart = pkgs.writeShellScript "${unitName}-start" ''
          set -u
          for delay in 1 2 4 8 16; do
            # --bg is the deterministic form (the flag exists on this CLI,
            # verified on hp 1.106.5): apply-and-return, no attached UI proc.
            timeout 30 ${ts} serve ${ep} --bg --yes ${cfg.target} >/dev/null 2>&1 || true
            # The apply is what counts: get-config must now name the target.
            if timeout 15 ${ts} serve get-config ${gcfg} 2>/dev/null | grep -qF ${lib.escapeShellArg cfg.target}; then
              echo "${unitName}: advertising ${svc} tcp:${toString cfg.httpsPort} -> ${cfg.target}"
              exit 0
            fi
            sleep "$delay"
          done
          echo "${unitName}: ${svc} endpoint config did not converge" >&2
          exit 1
        '';
        # Graceful removal, svc-scoped: drain (stop accepting new conns, existing
        # ones ride out) THEN clear this service's handler set. NOT bare
        # `serve clear` without the svc arg and never `reset`: those wipe the
        # device's WHOLE serve config including the funnels, which are not
        # ours. Best-effort (|| true): if the tailnet is unreachable the
        # device dying with the host removes the endpoint by itself anyway.
        # Measured live-drill defect D1 2026-12-21 18:44: the previous form
        # `serve --service=svc:X --https=443 off` is INVALID on tailscale
        # 1.106.5 (rc=1, "invalid argument format"), so the advertisement
        # never left a gracefully-stopped node and the svc VIP kept
        # round-robining to the dead origin — svc lane 502 for ~10 min after
        # an otherwise-clean restore, until a manual drain+clear. Both
        # subcommands take the `svc:<name>` as a POSITIONAL (trailing
        # `--yes` errors "invalid number of arguments"; flag-first is the
        # proven-working form, re-verified rc=0 on akos01 2026-12-21).
        ExecStop = pkgs.writeShellScript "${unitName}-stop" ''
          set -x
          timeout 30 ${ts} serve --yes drain ${svc} || true
          timeout 30 ${ts} serve --yes clear ${svc} || true
        '';
      };
      startLimitIntervalSec = 0;
    };

    # Ingress: tailnet peers connect to the SERVICE VIP (routed by control to
    # advertising hosts), but the data plane is a proxy: incoming connections
    # land on THIS host's tailscale0 on the service's port. The existing
    # tailscale-serve edges derive from MODULES.networking.tailscale.serve only,
    # so declare this one explicitly (the serviceGraph `allow` list is the
    # sanctioned per-host-local edge channel - coroot-alerts/xmpp/service-ha
    # precedent). Sources: the whole tailnet range; the POLICY layer (grants)
    # decides who actually reaches svc:omniroute.
    MODULES.security.serviceGraph.allow = lib.optionals hasServiceGraph [
      {
        name = "tailscale-svc-${cfg.serviceName}";
        ports = [cfg.httpsPort];
        # tailnet v4 CGNAT + v6 ULA (service-graph.nix's own tailnet4/6 pair):
        # every connection to the svc VIP arrives proxied from a tailnet peer.
        from = ["100.64.0.0/10" "fd7a:115c:a1e0::/48"];
      }
    ];
  };
}
