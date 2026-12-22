# The HA faces registry (owner ask 2026-12-22, design local://faces-abstraction.md):
# `MODULES.networking.haFaces.<name>` is the ONLY faces API hosts touch. One
# `enable` line per face; hostname, origin port, takeover-chain coupling,
# bind-mount guard, tunnel identity, DNS records and the service-graph edges
# all default from the attr name + config.PORTS + serviceHa.
#
# This module REPLACES the two singletons it absorbed (modules/networking/
# tailscale-svc.nix and modules/networking/dns/cloudflare-ha-tunnel.nix,
# deleted 2026-12-22): their config bodies moved here verbatim (every comment
# carried) and became a per-attr renderer loop. omniroute's rendered units
# (`tailscale-svc-omniroute.service`, `cloudflared-tunnel-ha.service`,
# `cloudflare-ha-dns-sync`) and its ingress bytes are unchanged - the ha-faces
# eval fixture pins exactly that (tests/ha-faces-eval.nix §5.3).
#
# Why the gate trio is what it is (kept from the singleton headers; the live
# drill 2026-12-21 18:44, defects D1/D2, is the evidence):
#   * wantedBy = ha-<res>.target via mkForce - the promoter is the ONLY
#     starter; nothing is boot-wanted, so the dormant host's face units are
#     born inactive (DRBD quorum forbids two Primaries);
#   * PartOf = the same target - WantedBy only pulls the START direction;
#     stop propagation (manual `stop ha-<res>.target` AND the evict/demote
#     stop of drbd-services@<res>.target, which the reactor's generated
#     `ha-<res>.target PartOf= drbd-services@<res>.target` chains into)
#     reaches the faces and un-advertises/deregisters them;
#   * ConditionPathIsMountPoint on the DRBD bind - the dormant-side
#     stray-start guard (a sops restartUnits request becomes a START during
#     activation; the bind is only mounted on the Primary).
#
# TLS for the tailscale faces: `tailscale serve --https=443` auto-mints the
# tailnet-CA leaf for <svcName>.<tailnet-domain> (verified live 2026-12-21:
# hp already holds hp.tail546fb.ts.net's leaf under this exact mechanism).
#
# Why one tunnel PER RESOURCE (CF faces): Cloudflare routes per-tunnel with
# no per-connector health gating (doc-validated in the deleted singleton's
# header). N chain-gated connectors sharing ONE tunnel would give a replica
# registered for vaultwarden omniroute requests it cannot serve (split-chain
# is the COMMON steady state) - wrong-ingress 404s (no retry) or cross-host
# 502s. A per-resource tunnel means each hostname's replica set = exactly the
# connectors gated on that hostname's volume. omniroute keeps tunnel `ha`
# (uuid from the facts file), so nothing about it changes.
#
# One-time server-side steps per NEW face (the module cannot do these):
#   * tailscale face: `PUT /api/v2/tailnet/<tailnet>/services/svc:<name>`
#     body {"name":"svc:<name>","ports":["tcp:443"]} (RUNBOOK-tailscale-
#     policy.md "Services"); `tailscale-sync` VALIDATES svc: destinations but
#     never creates them;
#   * cloudflare face: `cloudflared tunnel create <tunnelName>` + its
#     credentials JSON in sops + the uuid line in hosts/ha-faces.nix.
{
  config,
  options,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkIf mkOption mkForce mapAttrsToList types literalExpression;

  cfg = config.MODULES.networking.haFaces;

  # SYSTEM config under a name the face submodule can still see: inside a
  # submodule function `config` is the face's OWN config, so the top-level
  # facts (PORTS, the tailnet domain) must ride the closure binding.
  topConfig = config;

  # Fleet facts that are NOT derivable (tunnel uuids, credentials keys, the
  # omniroute /v1 path pin): hosts/ha-faces.nix, same doctrine as
  # hosts/ha-placement.nix (Rule 2: the modules import it for defaults, hosts
  # write one `enable` line).
  faces = import ../../hosts/ha-faces.nix;

  # Same defense the singletons used: only touch the edge table where the
  # module exists (the VM-test and witness module lists are hand-picked).
  hasServiceGraph = (options.MODULES.security.serviceGraph.allow or null) != null;

  enabledTailscale = lib.filterAttrs (_: f: f.enable && f.tailscale.enable) cfg;
  enabledCloudflare = lib.filterAttrs (_: f: f.enable && f.cloudflare.enable) cfg;

  # types.submodule calls its module function with `{name, config, options}`
  # (the jailType pattern), NOT positionally - `name` is the face attr name.
  faceSubmodule = {
    name,
    config,
    ...
  }: {
    options = {
      enable = mkOption {
        type = types.bool;
        # Derived master switch: naming a face with a sub-face enabled turns it
        # on (that is the one-line promise of the host example); an explicit
        # `false` records the intent while arming nothing.
        default = config.tailscale.enable || config.cloudflare.enable;
        defaultText = literalExpression "tailscale.enable || cloudflare.enable";
        description = "Master switch for the whole face attr; defaults to true when either sub-face is enabled. Both faces off = the attr documents intent only.";
      };

      resource = mkOption {
        type = types.str;
        default = name;
        defaultText = literalExpression "the face attr name";
        example = "omniroute";
        description = ''
          Key into MODULES.system.serviceHa.resources/manage; names the chain
          `ha-<resource>.target` the faces ride. Explicit override ONLY when
          the app attr name differs from the resource name (homepageHa ->
          "omniroute": the board follows the gateway volume).
        '';
      };

      origin = mkOption {
        type = types.str;
        default = "http://127.0.0.1:${toString topConfig.PORTS.${name}}";
        defaultText = literalExpression "http://127.0.0.1:PORTS.<face attr name>";
        example = "http://127.0.0.1:8222";
        description = ''
          Loopback backend both faces proxy to. NEVER Traefik: a dormant
          takeover partner may not even have the edge entry point, and the
          chain must not depend on it (the dormant-partner argument from
          cloudflare-ha-tunnel.nix, carried). Derived from the flat PORTS
          registry by attr name.
        '';
      };

      appUnit = mkOption {
        type = types.str;
        default = "${config.resource}.service";
        defaultText = literalExpression "\"${<resource>}.service\"";
        example = "homepage-dashboard-ha.service";
        description = "App unit ordered-after on start (advertise/route only once the backend listens) and ordered-BEFORE on stop (un-advertise before the app dies - the graceful drain order). Override when the backend unit differs from `<resource>.service`.";
      };

      conditionPath = mkOption {
        type = types.nullOr types.str;
        default = "/var/lib/${config.resource}";
        defaultText = literalExpression "\"/var/lib/<resource>\"";
        description = "Stray-start guard, identical to the takeover app units: only start while the DRBD bind is mounted (i.e. only ever on the Primary). null drops it, which is only sane for a resource that never fails over.";
      };

      domain = mkOption {
        type = types.str;
        default = faces.cloudflareHa.domain;
        defaultText = literalExpression "hosts/ha-faces.nix cloudflareHa.domain";
        example = "akosp.app";
        description = "Cloudflare zone the public hostname of the CF face lives in.";
      };

      tailscale = {
        enable = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Advertise `svc:<svcName>` from this host while the takeover chain
            is up (identically enabled on every data host of the resource;
            only the Primary's unit can ever run, so the service's endpoint
            set always names exactly the host holding the volume). The tailnet
            service object + its ACL come from MODULES.networking.
            tailscalePolicy + the one-time API create (RUNBOOK-tailscale-
            policy.md "Services").
          '';
        };

        svcName = mkOption {
          type = types.str;
          default =
            faces.faces.${name}.tailscale.svcName
            or name;
          defaultText = literalExpression "hosts/ha-faces.nix faces.<name>.tailscale.svcName, else the face attr name";
          example = "homepage";
          description = "The `svc:` object must exist on the tailnet under exactly `svc:<name>` with tcp:443 among its declared ports (one-time API create); MagicDNS becomes `https://<name>.<tailnet-domain>/`. Override for a prettier VIP when the face attr name is internal vocabulary.";
        };

        httpsPort = mkOption {
          type = types.port;
          default = 443;
          description = "The HTTPS port this host serves for the service (must be among the ports the svc: object declares).";
        };

        url = mkOption {
          type = types.str;
          readOnly = true;
          internal = true;
          default = "https://${config.tailscale.svcName}.${topConfig.MODULES.networking.tailscale.tailnetDnsName}";
          defaultText = literalExpression "https://<svcName>.<tailnetDnsName>";
          description = "Internal: THE derived tailnet face URL - tile hrefs read this instead of restating a hostname (homepage HA board, modules/services/homepage.nix).";
        };
      };

      cloudflare = {
        enable = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Run a promoter-gated cloudflared connector for this face's tunnel
            while Primary, so the public hostname follows the volume (<25s
            blip, drill-measured). One `enable` + the facts line in
            hosts/ha-faces.nix; enable identically on every data host (the
            two hosts are replicas of ONE tunnel).
          '';
        };

        label = mkOption {
          type = types.str;
          default = name;
          defaultText = literalExpression "the face attr name";
          example = "omniroute";
          description = "Public record label: the hostname served is `<label>.<domain>`.";
        };

        paths = mkOption {
          type = types.listOf types.str;
          default = faces.faces.${name}.cloudflare.paths or [];
          defaultText = literalExpression "hosts/ha-faces.nix faces.<name>.cloudflare.paths, else [ ]";
          example = ["^/v1(/|$)"];
          description = ''
            Anchored Go regexes a request path must match to reach the origin
            on this face's hostname; anything else 404s at the connector
            (cloudflared matches `path` UNANCHORED, so each regex carries its
            own `^` and a trailing boundary). Non-empty is ASSERTED when
            `enable` - a public face that exposes everything by default is
            the bug (owner bug 2026-12-22: the bare /v1 pin went in exactly
            because a hostname-only rule served /login, /home, /api).
          '';
        };

        tunnelName = mkOption {
          type = types.str;
          default =
            if name == "omniroute"
            then "ha" # the live tunnel (uuid f711c867-...): renaming would orphan it
            else "ha-${config.resource}";
          defaultText = literalExpression "\"ha\" for omniroute (its existing tunnel), else \"ha-<resource>\"";
          description = "Names the account tunnel and the unit `cloudflared-tunnel-<tunnelName>`. One tunnel PER RESOURCE - see this file's header for the doc-validated why (no per-connector health gating).";
        };

        tunnelUuid = mkOption {
          type = types.str;
          default = (faces.tunnels.${config.cloudflare.tunnelName} or {}).uuid or "";
          defaultText = literalExpression "hosts/ha-faces.nix tunnels.<tunnelName>.uuid";
          example = "00000000-0000-0000-0000-000000000000";
          description = ''
            Tunnel UUID of this face's dedicated tunnel (created once with
            `cloudflared tunnel create <tunnelName>` using the account cert,
            recorded in hosts/ha-faces.nix `tunnels`). Also the DNS target
            (`<uuid>.cfargotunnel.com`) the records CNAME to. NEVER reuse a
            per-host tunnel's UUID: the fail-closed argument requires these
            hostnames to share a tunnel with NO always-on connector.
          '';
        };

        credentialsSecret = mkOption {
          type = types.str;
          default =
            (faces.tunnels.${config.cloudflare.tunnelName} or {}).credentialsSecret
            or "cloudflare/${config.cloudflare.tunnelName}_tunnel_credentials";
          defaultText = literalExpression "hosts/ha-faces.nix tunnels.<tunnelName>.credentialsSecret, else \"cloudflare/<tunnelName>_tunnel_credentials\"";
          description = "sops secret holding the tunnel's credentials JSON (printed once by `cloudflared tunnel create`; every data host is a replica and needs it).";
        };

        certPemSecret = mkOption {
          type = types.str;
          default = "cloudflare/cert_pem";
          description = "sops secret with the Cloudflare account origin certificate (`cloudflared tunnel login`) for this face's tunnel DNS-record upserts - the same file cloudflare.nix's sync uses; it authorizes every tunnel in the account.";
        };

        metricsPort = mkOption {
          type = types.port;
          default = topConfig.PORTS.cloudflaredHaMetrics;
          defaultText = literalExpression "PORTS.cloudflaredHaMetrics";
          description = ''
            Loopback metrics port for this tunnel's connector (two cloudflared
            instances cannot share one). One HA tunnel per host can ride the
            default; enabling a SECOND cloudflare face (a second tunnel)
            requires registering a PORTS entry - asserted.
          '';
        };

        url = mkOption {
          type = types.str;
          readOnly = true;
          internal = true;
          default = "https://${config.cloudflare.label}.${config.domain}";
          defaultText = literalExpression "https://<label>.<domain>";
          description = "Internal: THE derived public face URL - tile hrefs read this instead of restating a hostname (homepage HA board).";
        };
      };
    };
  };

  # ---- cloudflare renderers, one per TUNNEL (a tunnel may carry several
  # faces; today each carries one) ------------------------------------------
  tunnelNames = lib.unique (lib.mapAttrsToList (_: f: f.cloudflare.tunnelName) enabledCloudflare);
  facesOfTunnel = t: lib.filterAttrs (_: f: f.cloudflare.tunnelName == t) enabledCloudflare;
  firstOf = t: builtins.head (lib.attrValues (facesOfTunnel t));

  # The ingress renderer carried from cloudflare-ha-tunnel.nix (comments its):
  # one exact-hostname rule per (hostname, allowed path) + the 404 catch-all.
  tunnelRenderer = t: let
    facesHere = facesOfTunnel t;
    f0 = firstOf t;
    unitName = "cloudflared-tunnel-${t}";
    fullHost = label: "${label}.${f0.domain}";
    # face entries normalized to {label, service, allowedPaths} - the exact
    # per-hostname map shape the ingress layer consumes (§4: haFaces paths
    # feed that field directly).
    entries =
      lib.mapAttrsToList (name: f: {
        label = f.cloudflare.label;
        service = f.origin;
        allowedPaths = f.cloudflare.paths;
      })
      facesHere;
    rules =
      builtins.concatMap (
        e:
          if e.allowedPaths == []
          then [
            {
              hostname = fullHost e.label;
              service = e.service;
            }
          ]
          else
            map (path: {
              hostname = fullHost e.label;
              inherit (e) service;
              inherit path;
            })
            e.allowedPaths
      )
      entries;
    ingressJson = builtins.toJSON {
      tunnel = f0.cloudflare.tunnelUuid;
      credentials-file = "/run/credentials/${unitName}.service/credentials.json";
      protocol = "http2";
      metrics = "127.0.0.1:${toString f0.cloudflare.metricsPort}";
      ingress = rules ++ [{service = "http_status:404";}];
    };
    # THE file the live connector runs (ExecStart mkForce'd below), exported
    # through the read-only `haFaceIngressFiles` option so the ha-faces check
    # asserts the actual rendered bytes - path policy AND that the 404
    # catch-all sits AFTER every hostname rule (cloudflared ingress order is
    # load-bearing).
    ingressConfigFile = pkgs.writeText "cloudflared-${t}.yml" ingressJson;
    # For the LIVE `ha` tunnel every generated name below stays exactly as the
    # singleton module spelled it (2026-12-22 cutover): the unit file, script
    # and config bytes must not churn for a face that did not change - only a
    # SECOND tunnel gets the suffixed variants.
    nameSuffix =
      if t == "ha"
      then ""
      else "-${t}";
    recordFile = pkgs.writeText "cloudflare-ha-dns-records${nameSuffix}" (
      lib.concatMapStringsSep "\n" fullHost (lib.attrNames facesHere)
    );
    # Mirror of cloudflare.nix's dnsSync - the retry loop and the trailing-
    # newline `while read` trap documented there are why the shape is what it
    # is (a single transient WAN blip must not fail an oneshot and roll back a
    # healthy switch; measured hp 2026-11-13). Both data hosts run it: `route
    # dns --overwrite-dns` is an idempotent upsert and both declare the SAME
    # records, so last-writer-wins is a no-op.
    dnsSync = pkgs.writeShellScript "cloudflare-ha-dns-sync${nameSuffix}" ''
      set -u
      PATH="${lib.makeBinPath [pkgs.cloudflared pkgs.coreutils]}"

      conf=$(mktemp -d)
      trap 'rm -rf "$conf"' EXIT
      install -m600 ${config.sops.secrets.${f0.cloudflare.certPemSecret}.path} "$conf/cert.pem"

      fail=0
      while IFS= read -r name || [ -n "$name" ]; do
        [ -n "$name" ] || continue
        ok=0
        for try in 1 2 3; do
          if TUNNEL_ORIGIN_CERT="$conf/cert.pem" cloudflared tunnel route dns --overwrite-dns \
              ${f0.cloudflare.tunnelUuid} "$name" < /dev/null; then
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
    inherit unitName nameSuffix ingressConfigFile dnsSync;
    credsSecret = f0.cloudflare.credentialsSecret;
    certSecret = f0.cloudflare.certPemSecret;
    # The nixpkgs cloudflared module supplies the unit skeleton (DynamicUser,
    # LoadCredential of the tunnel key, Restart=on-failure); ExecStart is
    # mkForce'd below for protocol + metrics pinning exactly as cloudflare.nix
    # does for its tunnel (its comments own the reasons: QUIC never completes
    # from this network, and the metrics address must be whatever PORTS says).
    tunnel = {
      credentialsFile = config.sops.templates."cloudflared-${t}-credentials.json".path;
      # The nixpkgs skeleton's own yaml is only a skeleton here (its unit
      # supplies DynamicUser + LoadCredential; the real config is
      # ingressConfigFile, mkForce'd into ExecStart) - but it must still be
      # fail-closed: the nixpkgs schema has ONE `path` per hostname, so a
      # face with several allowedPaths is joined into one alternation regex
      # (Go regexes alternate with |; the components carry their own
      # anchors). Full-passthrough entries ([]) stay path-less.
      ingress = builtins.listToAttrs (map (e: {
          name = fullHost e.label;
          value = {
            service = e.service;
            path =
              if e.allowedPaths == []
              then null
              else lib.concatStringsSep "|" e.allowedPaths;
          };
        })
        entries);
      default = "http_status:404";
    };
    connectorUnit = {
      # THE gate (see the file header for the drill evidence). The nixpkgs
      # module ships WantedBy=multi-user.target (boot-start); mkForce replaces
      # it with the promoter's target so the unit is reachable ONLY through
      # the chain - configured identically on both hosts, started on exactly
      # one (the Primary).
      wantedBy = mkForce ["ha-${f0.resource}.target"];
      after = ["ha-${f0.resource}.target" "sops-install-secrets.service" f0.appUnit];
      # sops-install-secrets.service is transient - after= ONLY (a requires=/
      # wants= ref fails any later start; measured 2026-10-24, cloudflare.nix).
      startLimitIntervalSec = 0;
      unitConfig = lib.filterAttrs (_: v: v != null) {
        PartOf = "ha-${f0.resource}.target";
        # Dormant-side stray-start guard (see the header for the measured
        # START-on-restart semantics). systemd.unit(5) spells the key
        # ConditionPathIsMountPoint - a typo ("...IsMounted") is silently
        # IGNORED by systemd and re-opens the hole (the omniroute twin 2026-12-21).
        ConditionPathIsMountPoint = f0.conditionPath;
      };
      serviceConfig.ExecStart = mkForce "${config.services.cloudflared.package}/bin/cloudflared tunnel --config=${ingressConfigFile} --no-autoupdate run";
    };
    dnsUnitName = "cloudflare-ha-dns-sync${nameSuffix}";
    dnsUnit = {
      description = "Converge Cloudflare DNS records for the ${f0.domain} HA tunnel${
        if t == "ha"
        then ""
        else " ${t}"
      }";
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
    template = {
      mode = "0400";
      content = config.sops.placeholder.${f0.cloudflare.credentialsSecret};
      # Rotation restarts the connector - on the node where the chain (and so
      # this unit) is actually up; the dormant host's stray restart-attempt is
      # skipped by the condition below.
      restartUnits = [unitName];
    };
  };

  # ONE render per tunnel, consumed by the option-value maps below (never by
  # a config-list element: iterating this module's OWN option in a position
  # the module system key-extracts is a hard cycle - measured 2026-12-22, the
  # generated maps live in value positions only).
  rendered = lib.listToAttrs (map (t: {
      name = t;
      value = tunnelRenderer t;
    })
    tunnelNames);

  # The tailscale unit for one face (verbatim from the absorbed
  # tailscale-svc.nix; the per-face gate trio + the serve/drain lifecycle).
  tailscaleUnit = n: f: let
    svcName = f.tailscale.svcName;
    unitName = "tailscale-svc-${svcName}";
    chainTarget = "ha-${f.resource}.target";
  in {
    name = unitName;
    value = {
      description = "Tailscale Service host for svc:${svcName} (DRBD-gated)";
      wantedBy = mkForce [chainTarget];
      after = [chainTarget "tailscaled.service" f.appUnit];
      # NOT before= appUnit: `after = [appUnit]` already orders stop in the
      # REVERSE direction (this unit stops BEFORE the app dies on chain
      # stop), which is the drain order we want. unitConfig keys do NOT
      # reverse (systemd.service(5)) - so ExecStop's drain/clear calls always
      # run while the app still exists (they must: control-plane work, not a
      # local dial).
      unitConfig = lib.filterAttrs (_: v: v != null) {
        # Stop PROPAGATION (measured live drill 2026-12-21 18:44, defect D2):
        # WantedBy only pulls the start direction - a chain stop left this
        # unit (and the CF twin) happily running on the demoted node. PartOf=
        # on the promoter's target is the documented reverse edge: stop /
        # restart of the target stops us with it. The chain of propagation is
        # complete: the reactor generates `ha-<res>.target PartOf=
        # drbd-services@<res>.target`, so BOTH stop paths (`systemctl stop
        # ha-<res>.target` and the evict/demote stop of
        # `drbd-services@<res>.target`) reach the faces, and the `after =
        # [chainTarget appUnit]` order reverses on stop, so withdrawal runs
        # while the app still lives.
        PartOf = chainTarget;
        ConditionPathIsMountPoint = f.conditionPath;
      };
      # Block on the tailnet like the serve module does (tailscaled reports
      # active before it rejoined; a serve call then fails) - same until-loop.
      serviceConfig = let
        ts = "${config.services.tailscale.package}/bin/tailscale";
        waitTailnet = "${pkgs.bash}/bin/bash -c 'until ${ts} ip -4 >/dev/null 2>&1; do sleep 1; done'";
        svc = "svc:${svcName}";
        ep = "--service=${svc} --https=${toString f.tailscale.httpsPort}";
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
        # verified on the live CLI) applies the endpoint config and returns,
        # so a oneshot fits. State is then PROVED with `get-config` rather
        # than trusted from the exit code. Retries are safe: re-running serve
        # with the same flags updates the same endpoint config (idempotent per
        # kb/1552), and a transient control-plane refusal self-heals.
        ExecStart = pkgs.writeShellScript "${unitName}-start" ''
          set -u
          for delay in 1 2 4 8 16; do
            # --bg is the deterministic form (the flag exists on this CLI,
            # verified on hp 1.106.5): apply-and-return, no attached UI proc.
            timeout 30 ${ts} serve ${ep} --bg --yes ${f.origin} >/dev/null 2>&1 || true
            # The apply is what counts: get-config must now name the target.
            if timeout 15 ${ts} serve get-config ${gcfg} 2>/dev/null | grep -qF ${lib.escapeShellArg f.origin}; then
              echo "${unitName}: advertising ${svc} tcp:${toString f.tailscale.httpsPort} -> ${f.origin}"
              exit 0
            fi
            sleep "$delay"
          done
          echo "${unitName}: ${svc} endpoint config did not converge" >&2
          exit 1
        '';
        # Graceful removal, svc-scoped: drain (stop accepting new conns,
        # existing ones ride out) THEN clear this service's handler set. NOT
        # bare `serve clear` without the svc arg and never `reset`: those wipe
        # the device's WHOLE serve config including the funnels, which are not
        # ours. Best-effort (|| true): if the tailnet is unreachable the
        # device dying with the host removes the endpoint by itself anyway.
        # Measured live-drill defect D1 2026-12-21 18:44: the previous form
        # `serve --service=svc:X --https=443 off` is INVALID on tailscale
        # 1.106.5 (rc=1, "invalid argument format"), so the advertisement
        # never left a gracefully-stopped node and the svc VIP kept
        # round-robining to the dead origin - svc lane 502 for ~10 min after
        # an otherwise-clean restore, until a manual drain+clear. Both
        # subcommands take the `svc:<name>` as a POSITIONAL (trailing `--yes`
        # errors "invalid number of arguments"; flag-first is the
        # proven-working form, re-verified rc=0 on akos01 2026-12-21).
        ExecStop = pkgs.writeShellScript "${unitName}-stop" ''
          set -x
          timeout 30 ${ts} serve --yes drain ${svc} || true
          timeout 30 ${ts} serve --yes clear ${svc} || true
        '';
      };
      startLimitIntervalSec = 0;
    };
  };

  # The per-face tailnet-proxy edge (see the absorbed module's comment:
  # svc-VIP traffic is PROXIED onto this host's tailscale0 at httpsPort; the
  # POLICY layer decides who reaches the svc).
  tailscaleEdges = n: f: {
    name = "tailscale-svc-${f.tailscale.svcName}";
    ports = [f.tailscale.httpsPort];
    # tailnet v4 CGNAT + v6 ULA (service-graph.nix's own tailnet4/6 pair):
    # every connection to the svc VIP arrives proxied from a tailnet peer.
    from = ["100.64.0.0/10" "fd7a:115c:a1e0::/48"];
  };
in {
  options.MODULES.networking.haFaces = mkOption {
    type = types.attrsOf (types.submodule faceSubmodule);
    default = {};
    # attrsOf-trap doctrine (AGENTS): empty map default, every field default
    # is a FUNCTION OF THE ATTR NAME inside the submodule, so the trap cannot
    # starve a host that names one face. Both data hosts MUST carry identical
    # face sets (tunnel replicas / one svc object); the parity is asserted by
    # the test fixture (tests/ha-faces-eval.nix §5.4), not the map.
    description = "Host-independent HA faces of DRBD-takeover services: one enable line per face; hostname, origin port, takeover-chain coupling, bind-mount guard, tunnel and service-graph edges all default from the attr name + config.PORTS + serviceHa.";
  };

  options.MODULES.networking.haFaceIngressFiles = mkOption {
    type = types.attrsOf types.path;
    readOnly = true;
    default = lib.mapAttrs (_: r: r.ingressConfigFile) rendered;
    defaultText = literalExpression "the rendered cloudflared config per enabled HA tunnel";
    description = "Internal/output: the cloudflared config file each HA connector ACTUALLY runs, keyed by tunnel name - exposed so tests/ha-faces-eval.nix asserts the real ingress bytes instead of only the option tables they were derived from.";
  };

  options.MODULES.networking.haFaceTunnels = mkOption {
    type = types.listOf types.str;
    readOnly = true;
    internal = true;
    default = tunnelNames;
    description = "Internal: names of the HA tunnels with a connector enabled here (prometheus.nix gates the cloudflared-ha scrape on it).";
  };

  # EVERY generated map below iterates this module's own option in a VALUE
  # position: the module system forces config-element keys during collection,
  # so a `mkMerge (mapAttrsToList ... cfg)` element is a self-referencing
  # cycle (measured 2026-12-22 - the singleton modules never hit this because
  # they iterated nothing). Filtering to enabled faces happens inside the
  # maps; nothing here depends on the config keys being face-derived.
  config = {
    assertions =
      # §1.1 - the advertisement needs tailscaled (existing singleton pattern).
      (lib.mapAttrsToList (n: f: {
          assertion = !(f.enable && f.tailscale.enable) || config.MODULES.networking.tailscale.enable;
          message = "MODULES.networking.haFaces.${n}.tailscale needs MODULES.networking.tailscale (tailscaled + the tailscale0 fact).";
        })
        cfg)
      # §1.2 - a face whose chain does not exist is SILENTLY inert: systemd
      # drops Wants= on a phantom target without a word. manage.<res> is the
      # switch that installs ha-<res>.target at all.
      ++ (lib.mapAttrsToList (n: f: {
          assertion = !f.enable || (config.MODULES.system.serviceHa.manage.${f.resource} or false);
          message = "MODULES.networking.haFaces.${n}: resource `${f.resource}` is not managed here (MODULES.system.serviceHa.manage.${f.resource}) - ha-${f.resource}.target would not exist and both faces would be silently inert. Enable the takeover or disable the face.";
        })
        cfg)
      # §1.3 - CF face without identity/exposure policy = the bug class the
      # 2026-12-22 owner report proved.
      ++ (lib.mapAttrsToList (n: f: {
          assertion = !f.enable || !f.cloudflare.enable || (f.cloudflare.tunnelUuid != "" && f.cloudflare.paths != []);
          message = ''
            MODULES.networking.haFaces.${n}.cloudflare: needs BOTH the tunnel
            UUID (create it once: `cloudflared tunnel create
            ${f.cloudflare.tunnelName}`, credentials JSON into sops as
            `${f.cloudflare.credentialsSecret}`, uuid into
            hosts/ha-faces.nix tunnels.${f.cloudflare.tunnelName}) AND a
            non-empty `paths` allowlist (a public face that exposes everything
            by default is the owner bug 2026-12-22 verbatim).
          '';
        })
        cfg)
      # §1.4 - one unit per unitName: two faces sharing a svcName collide.
      ++ lib.optionals (
        (lib.length (lib.mapAttrsToList (_: f: f.tailscale.svcName) enabledTailscale))
        != (lib.length (lib.unique (lib.mapAttrsToList (_: f: f.tailscale.svcName) enabledTailscale)))
      ) [
        {
          assertion = false;
          message = "MODULES.networking.haFaces: two enabled tailscale faces share a tailscale.svcName - the tailscale-svc-<svcName> unit would collide.";
        }
      ]
      # Faces sharing one tunnel must ride one chain (the connector unit has a
      # single gate trio; a split chain on a shared tunnel is exactly the
      # wrong-ingress failure the per-resource tunnel rule exists to avoid).
      ++ (lib.optionals (tunnelNames != []) [
        {
          assertion = lib.all (t: (lib.length (lib.unique (lib.mapAttrsToList (_: f: f.resource) (facesOfTunnel t)))) == 1) tunnelNames;
          message = "MODULES.networking.haFaces: faces sharing a cloudflare tunnel must share one `resource` (one connector, one chain gate).";
        }
      ])
      # Two cloudflared connectors on one host cannot share a metrics port.
      ++ lib.optionals (
        (lib.length (lib.mapAttrsToList (_: f: f.cloudflare.metricsPort) enabledCloudflare))
        != (lib.length (lib.unique (lib.mapAttrsToList (_: f: f.cloudflare.metricsPort) enabledCloudflare)))
      ) [
        {
          assertion = false;
          message = "MODULES.networking.haFaces: two enabled cloudflare faces pick the same cloudflare.metricsPort - register a distinct PORTS entry for the second tunnel.";
        }
      ];

    # Creds for the daemon + the account cert for the DNS sync. The template
    # exists because sops writes secret VALUES verbatim and cloudflared wants
    # one JSON file on disk (identical reason to cloudflare.nix's twin).
    sops.secrets = lib.pipe rendered [
      builtins.attrValues
      (lib.concatMap (r: [r.credsSecret r.certSecret]))
      lib.unique
      (map (k: {
        name = k;
        value = {};
      }))
      lib.listToAttrs
    ];
    sops.templates =
      lib.mapAttrs' (t: r: {
        name = "cloudflared-${t}-credentials.json";
        value = r.template;
      })
      rendered;

    # The nixpkgs cloudflared module supplies the unit skeleton (DynamicUser,
    # LoadCredential of the tunnel key, Restart=on-failure); ExecStart is
    # mkForce'd per unit below for protocol + metrics pinning exactly as
    # cloudflare.nix does for its tunnel (its comments own the reasons: QUIC
    # never completes from this network, and the metrics address must be
    # whatever PORTS says).
    services.cloudflared = mkIf (tunnelNames != []) {
      enable = true;
      tunnels = lib.mapAttrs (_: r: r.tunnel) rendered;
    };

    systemd.services =
      lib.mapAttrs' tailscaleUnit (lib.filterAttrs (_: f: f.enable && f.tailscale.enable) cfg)
      // lib.pipe rendered [
        builtins.attrValues
        (lib.concatMap (r: [
          {
            name = r.unitName;
            value = r.connectorUnit;
          }
          {
            name = r.dnsUnitName;
            value = r.dnsUnit;
          }
        ]))
        lib.listToAttrs
      ];

    # Ingress: tailnet peers connect to the SERVICE VIP (routed by control to
    # advertising hosts), but the data plane is a proxy: incoming connections
    # land on THIS host's tailscale0 on the service's port. The existing
    # tailscale-serve edges derive from MODULES.networking.tailscale.serve
    # only, so declare these explicitly (the serviceGraph `allow` list is the
    # sanctioned per-host-local edge channel - coroot-alerts/xmpp/service-ha
    # precedent). Sources: the whole tailnet range; the POLICY layer (grants)
    # decides who actually reaches svc:<name>.
    MODULES.security.serviceGraph.allow = lib.optionals hasServiceGraph (
      map (n: tailscaleEdges n cfg.${n}) (lib.attrNames enabledTailscale)
    );
  };
}
