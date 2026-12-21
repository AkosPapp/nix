# The DRBD-gated public face: a SECOND Cloudflare tunnel whose ONLY connectors
# ride the service-HA takeover chain, so one public hostname follows the volume
# between hp and akos01 with zero client changes (owner ask 2026-12-21, design
# /tmp/ha-single-url.txt).
#
# Why a dedicated tunnel and not a hostname on the existing per-host tunnel
# (validated against the Cloudflare docs the same day, tunnel-availability
# page): tunnel replicas ALL point to the same tunnel and share its one ingress
# config; public hostnames CNAME to <uuid>.cfargotunnel.com, i.e. routing is
# per-TUNNEL and there is no per-connector gating or health steering (closest
# replica wins, retries "with other replicas", no guarantee which). A hostname
# on hp's always-on `hp` tunnel would therefore keep routing to hp's registered
# connector when hp is up but the omniroute chain is NOT - a 502 with no
# failover path, the exact opposite of the point. The hostname must live on a
# tunnel whose only connectors are promoter-gated. That is this module: both
# data hosts run an identical connector for tunnel `ha`, each unit started
# exclusively by its own ha-<resource>.target, so at most ONE connector can
# ever be registered (DRBD quorum forbids two Primaries), and Cloudflare's
# replica list tracks the volume by construction.
#
# The gating reuses the two mechanisms service-ha proved for the app units:
#   * wantedBy = the promoter's ha-<res>.target (mkForce'd - no boot want
#     anywhere; the promoter is the only starter, a stop of the chain wants-
#     downs the connector, which closes its four CF connections and drops it
#     from the replica list in <5s);
#   * ConditionPathIsMountPoint on the DRBD bind dir - the dormant-side
#     stray-start guard. A sops restartUnits request against a stopped unit
#     becomes a START during activation (switch-to-config-ng semantics,
#     measured 2026-12-21); on the dormant host the bind is not mounted, so
#     the connector cannot register and 502-spam the shared hostname. On the
#     active host the chain always mounts first, so the condition is trivially
#     true.
#
# Backend: the app's own loopback port, NOT Traefik's `cloudflare` entry point
# (cloudflare.nix's choice). That entry point only exists when
# traefik.cloudflare.services is non-empty - akos01 has none and must not grow
# the whole akosp.app record-naming story - and this tunnel carries single
# hostnames with no Host-based fan-out to do. Cost, stated honestly: these
# hostnames bypass Traefik's access logs and the edge coroot SLI.
#
# DNS records are converged by a oneshot with the same upsert+retry doctrine as
# cloudflare.nix's cloudflare-dns-sync (same account cert.pem, `route dns
# --overwrite-dns`), so there is no runbook-only step to rot.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) literalExpression mkEnableOption mkIf mkOption mkForce types;

  cfg = config.MODULES.networking.cloudflareHa;

  # The tunnel identity is a FLEET fact (identical on every data host by
  # definition - they are replicas of ONE tunnel), so it lives in
  # hosts/ha-faces.nix and only defaults from here; hosts write `enable` +
  # values they actually differ on (the ha-placement.nix precedent).
  faces = import ../../../hosts/ha-faces.nix;

  unitName = "cloudflared-tunnel-${cfg.tunnelName}";

  fullHost = label: "${label}.${cfg.domain}";

  # label -> {hostname, service}: one exact-hostname ingress rule per routed
  # record (cloudflared refuses a lone "*" when a fallback exists - same
  # lesson cloudflare.nix carries), plus the 404 catch-all in the config.
  rules =
    lib.mapAttrsToList (label: service: {
      hostname = fullHost label;
      inherit service;
    })
    cfg.hostnames;

  ingressJson = builtins.toJSON {
    tunnel = cfg.tunnel.uuid;
    credentials-file = "/run/credentials/${unitName}.service/credentials.json";
    protocol = "http2";
    metrics = "127.0.0.1:${toString cfg.metricsPort}";
    ingress =
      map (r: {inherit (r) hostname service;}) rules
      ++ [{service = "http_status:404";}];
  };

  recordFile = pkgs.writeText "cloudflare-ha-dns-records" (
    lib.concatMapStringsSep "\n" fullHost (lib.attrNames cfg.hostnames)
  );

  # Mirror of cloudflare.nix's dnsSync - the retry loop and the trailing-
  # newline `while read` trap documented there are why the shape is what it
  # is (a single transient WAN blip must not fail an oneshot and roll back a
  # healthy switch; measured hp 2026-11-13). Both data hosts run it: `route
  # dns --overwrite-dns` is an idempotent upsert and both declare the SAME
  # records, so last-writer-wins is a no-op.
  dnsSync = pkgs.writeShellScript "cloudflare-ha-dns-sync" ''
    set -u
    PATH="${lib.makeBinPath [pkgs.cloudflared pkgs.coreutils]}"

    conf=$(mktemp -d)
    trap 'rm -rf "$conf"' EXIT
    install -m600 ${config.sops.secrets.${cfg.certPemSecret}.path} "$conf/cert.pem"

    fail=0
    while IFS= read -r name || [ -n "$name" ]; do
      [ -n "$name" ] || continue
      ok=0
      for try in 1 2 3; do
        if TUNNEL_ORIGIN_CERT="$conf/cert.pem" cloudflared tunnel route dns --overwrite-dns \
            ${cfg.tunnel.uuid} "$name" < /dev/null; then
          ok=1
          break
        fi
        [ "$try" -lt 3 ] && { echo "cloudflare-ha-dns: $name: attempt $try failed, retrying in 15s" >&2; sleep 15; }
      done
      if [ "$ok" != 1 ]; then
        echo "cloudflare-ha-dns: $name: route failed" >&2
        fail=1
      fi
    done < ${recordFile}
    exit $fail
  '';
in {
  options.MODULES.networking.cloudflareHa = {
    enable = mkEnableOption ''
      a DRBD-gated Cloudflare Tunnel connector: cloudflared for tunnel
      `${cfg.tunnelName}` starts ONLY when the takeover chain of `chainTarget`
      starts (and stops with it), so every hostname in `hostnames` follows the
      shared volume instead of a fixed host. One `enable` + the UUID + the
      hostname map per data host; the two hosts MUST carry identical
      hostnames/uuid (they are replicas of the same tunnel). One-time:
      `cloudflared tunnel create ${cfg.tunnelName}`, its credentials JSON in
      sops, then this module's DNS-sync does the records - see
      hosts/hp/RUNBOOK/RUNBOOK-cloudflare.md.
    '';

    domain = mkOption {
      type = types.str;
      default = faces.cloudflareHa.domain;
      defaultText = lib.literalExpression "hosts/ha-faces.nix cloudflareHa.domain";
      example = "akosp.app";
      description = "Cloudflare zone the HA hostnames live in.";
    };

    tunnelName = mkOption {
      type = types.str;
      default = faces.cloudflareHa.tunnelName;
      defaultText = lib.literalExpression "hosts/ha-faces.nix cloudflareHa.tunnelName";
      description = "Tunnel name (names the cloudflared unit `cloudflared-tunnel-<name>`); the account holds the tunnel under exactly this name.";
    };

    tunnel.uuid = mkOption {
      type = types.str;
      default = faces.cloudflareHa.uuid;
      defaultText = lib.literalExpression "hosts/ha-faces.nix cloudflareHa.uuid";
      example = "00000000-0000-0000-0000-000000000000";
      description = ''
        Tunnel UUID of the dedicated HA tunnel (created once with
        `cloudflared tunnel create ${cfg.tunnelName}` using the account cert
        from `cloudflared tunnel login`). Also the DNS target
        (`<uuid>.cfargotunnel.com`) the records CNAME to. NEVER reuse a
        per-host tunnel's UUID here: the whole fail-closed argument above
        requires these hostnames to share a tunnel with NO always-on
        connector.
      '';
    };

    hostnames = mkOption {
      type = types.attrsOf types.str;
      default = {omniroute = "http://127.0.0.1:${toString config.PORTS.omniroute}";};
      defaultText = literalExpression "{ omniroute = \"http://127.0.0.1:PORTS.omniroute\"; }";
      example = literalExpression ''
        { omniroute = "http://127.0.0.1:\${toString config.PORTS.omniroute}"; }
      '';
      description = ''
        Record label (below `domain`) -> origin backend URL, served identically
        on every host that enables this module (one tunnel, one ingress -
        replicas are interchangeable by Cloudflare's design). The backend is
        usually the app's own loopback port from `config.PORTS`: the chain must
        not depend on Traefik (whose `cloudflare` entry point a dormant
        takeover partner may not even have).
      '';
    };

    chainTarget = mkOption {
      type = types.str;
      default = "ha-omniroute.target";
      example = "ha-vaultwarden.target";
      description = "The promoter-owned target this connector rides: started with the chain, stopped with it. Owning the volume IS the serve right.";
    };

    appUnit = mkOption {
      type = types.str;
      default = "omniroute.service";
      example = "vaultwarden.service";
      description = "The app unit the backend points at. Order-after only (the chain wants both; this keeps the window where CF could route to a not-yet-listening port empty).";
    };

    conditionPath = mkOption {
      type = types.nullOr types.str;
      default = "/var/lib/omniroute";
      example = "/var/lib/vaultwarden";
      description = ''
        Path the connector may only start with mounted (the DRBD bind of the
        same resource) - the dormant-side guard. null drops it, which is only
        sane for a resource that never fails over; leave it set.
      '';
    };

    credentialsSecret = mkOption {
      type = types.str;
      default = faces.cloudflareHa.credentialsSecret;
      defaultText = lib.literalExpression "hosts/ha-faces.nix cloudflareHa.credentialsSecret";
      description = "sops secret holding the HA tunnel's credentials JSON (printed once by `cloudflared tunnel create`; every data host is a replica and needs it).";
    };

    certPemSecret = mkOption {
      type = types.str;
      default = "cloudflare/cert_pem";
      description = "sops secret with the account origin certificate (`cloudflared tunnel login`) for the DNS-record upserts - the same file cloudflare.nix's sync uses; it authorizes every tunnel in the account.";
    };

    metricsPort = mkOption {
      type = types.port;
      default = config.PORTS.cloudflaredHaMetrics;
      defaultText = lib.literalExpression "PORTS.cloudflaredHaMetrics";
      description = "Loopback metrics port for this connector (the always-on tunnel has its own - two cloudflared instances cannot share one); prometheus.nix scrapes both.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.domain != "";
        message = "MODULES.networking.cloudflareHa.domain must name the Cloudflare zone.";
      }
      {
        assertion = cfg.tunnel.uuid != "";
        message = ''
          MODULES.networking.cloudflareHa.tunnel.uuid is unset. Create the
          dedicated HA tunnel once (`cloudflared tunnel create ${cfg.tunnelName}`
          with the account cert), put its credentials JSON into sops as
          `${cfg.credentialsSecret}`, and record the UUID. Design doc
          /tmp/ha-single-url.txt; RUNBOOK-cloudflare.md.
        '';
      }
      {
        assertion = cfg.hostnames != {};
        message = "MODULES.networking.cloudflareHa: no hostnames declared - the tunnel would carry nothing.";
      }
    ];

    # Creds for the daemon + the account cert for the DNS sync. The template
    # exists because sops writes secret VALUES verbatim and cloudflared wants
    # one JSON file on disk (identical reason to cloudflare.nix's twin).
    sops.secrets.${cfg.credentialsSecret} = {};
    sops.secrets.${cfg.certPemSecret} = {};
    sops.templates."cloudflared-${cfg.tunnelName}-credentials.json" = {
      mode = "0400";
      content = config.sops.placeholder.${cfg.credentialsSecret};
      # Rotation restarts the connector - on the node where the chain (and so
      # this unit) is actually up; the dormant host's stray restart-attempt is
      # skipped by the condition below.
      restartUnits = [unitName];
    };

    # The nixpkgs cloudflared module supplies the unit skeleton (DynamicUser,
    # LoadCredential of the tunnel key, Restart=on-failure); ExecStart is
    # mkForce'd below for protocol + metrics pinning exactly as cloudflare.nix
    # does for its tunnel (its comments own the reasons: QUIC never completes
    # from this network, and the metrics address must be whatever PORTS says).
    services.cloudflared = {
      enable = true;
      tunnels.${cfg.tunnelName} = {
        credentialsFile = config.sops.templates."cloudflared-${cfg.tunnelName}-credentials.json".path;
        ingress = builtins.listToAttrs (map (r: {
            name = r.hostname;
            value = {service = r.service;};
          })
          rules);
        default = "http_status:404";
      };
    };

    systemd.services.${unitName} = {
      # THE gate. The nixpkgs module ships WantedBy=multi-user.target
      # (boot-start); mkForce replaces it with the promoter's target so the
      # unit is reachable ONLY through the chain - configured identically on
      # both hosts, started on exactly one (the Primary). Same re-home
      # service-ha performs for the app takeover units, same mkForce
      # requirement (a plain assignment loses to the module's boot want).
      wantedBy = mkForce [cfg.chainTarget];
      after = [cfg.chainTarget "sops-install-secrets.service" cfg.appUnit];
      # sops-install-secrets.service is transient - after= ONLY (a requires=/
      # wants= ref fails any later start; measured 2026-10-24, cloudflare.nix).
      startLimitIntervalSec = 0;
      unitConfig = lib.filterAttrs (_: v: v != null) {
        # Stop PROPAGATION (measured live drill 2026-12-21 18:44, defect D2):
        # WantedBy only pulls the start direction - the demoted hp's
        # connector stayed registered on the SAME tunnel all window (its
        # ActiveEnter was 17:25, never stopped), pointing at a dead origin,
        # and CF round-robined => ~50% 502s on the shared hostname. PartOf=
        # on the promoter's target is the documented reverse edge: stop of
        # the target stops us. The reactor generates
        # `ha-<res>.target PartOf= drbd-services@<res>.target`, so both stop
        # paths (plain `stop ha-<res>.target` and the evict/demote stop of
        # `drbd-services@<res>.target`) reach the connector; `after =
        # [chainTarget appUnit]` reverses on stop, so the connector
        # deregisters BEFORE the origin dies.
        PartOf = cfg.chainTarget;
        # Dormant-side stray-start guard (see the header for the measured
        # START-on-restart semantics). systemd.unit(5) spells the key
        # ConditionPathIsMountPoint - a typo ("...IsMounted") is silently
        # IGNORED by systemd and re-opens the hole (the omniroute twin 2026-12-21).
        ConditionPathIsMountPoint = cfg.conditionPath;
      };
      serviceConfig.ExecStart = mkForce "${config.services.cloudflared.package}/bin/cloudflared tunnel --config=${
        pkgs.writeText "cloudflared-${cfg.tunnelName}.yml" ingressJson
      } --no-autoupdate run";
    };

    # Zone convergence for the HA hostnames (idempotent; runs on both hosts).
    systemd.services.cloudflare-ha-dns-sync = {
      description = "Converge Cloudflare DNS records for the ${cfg.domain} HA tunnel";
      after = ["network-online.target" "sops-install-secrets.service"];
      wants = ["network-online.target"];
      wantedBy = ["multi-user.target"];
      # A oneshot re-runs on every switch whose generated script changed, i.e.
      # when the declared records, the tunnel UUID or the certificate change
      # (same convergence contract as cloudflare-dns-sync).
      script = "${dnsSync}";
      serviceConfig = {
        Type = "oneshot";
      };
    };
  };
}
