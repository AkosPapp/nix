# Offline evaluation FIXTURE for modules/networking/tailscale-policy.nix: a synthetic
# fleet (four fake hosts, zero real names/IPs/secrets) rendered WITHOUT nixosSystem.
#   nix eval -f tests/tailscale-policy-eval.nix all --json   ->  everything true
# Positive expectations read the built policy bundle (whose derivation-time jq guards are
# themselves part of the test: a rejected bundle fails the eval); rejections are proven
# via `assertionsFired` (evalModules has no check-options module, so a false assertion
# does not THROW here - it must be observed, which is exactly what the helper does).
# The deterministic-bytes comparison across two independent evaluations, the mock-API
# request-order suite and the secret-leak scan live in tests/tailscale-sync-test.py.
# pkgs may be injected (the flake's check does exactly that, keeping eval pure); the
# standalone fallback resolves the repo's own pinned nixpkgs.
{pkgsArg ? null}: let
  pkgs =
    if pkgsArg != null
    then pkgsArg
    else
      import (builtins.getFlake (toString ../.)).inputs.nixpkgs {
        system = "x86_64-linux";
        config = {};
      };
  lib = pkgs.lib;

  # ---- option stubs: only what the policy module reads/writes (its real consumers'
  # systemd halves need a full nixosSystem and are covered by `nix flake check`).
  stubOptions = {
    lib,
    config,
    ...
  }: let
    inherit (lib) mkOption types;
    leaf = t: default:
      mkOption {
        type = t;
        inherit default;
      };
  in {
    options = {
      MODULES.networking.tailscale = {
        enable = leaf types.bool false;
        hostIP = leaf (types.nullOr types.str) null;
        tags = leaf (types.listOf types.str) [];
        advertisedRoutes = leaf (types.listOf types.str) [];
        authKeySecret = leaf (types.nullOr types.str) null;
        tailnetDnsName = leaf types.str "test0000.ts.net";
      };
      MODULES.networking.traefik = {
        enable = leaf types.bool false;
        domain = leaf types.str "";
        services = leaf (types.attrsOf types.raw) {};
        privateAudience = leaf (types.attrsOf types.raw) {};
      };
      MODULES.networking.dns = {
        enable = leaf types.bool false;
        splitDns = {
          enable = leaf types.bool false;
          advertiseExitNode = leaf types.bool false;
        };
      };
      MODULES.networking.tuvpn.server = {
        enable = leaf types.bool false;
        lanTransit.prefixes = leaf (types.listOf types.str) [];
      };
      MODULES.security.sops.enable = leaf types.bool false;
      services.openssh.ports = leaf (types.listOf types.port) [];
      services.tailscale = {
        extraUpFlags = leaf (types.listOf types.str) [];
        authKeyFile = leaf (types.nullOr types.str) null;
      };
      PORTS = leaf (types.attrsOf types.int) {};
      # sops-nix decorates entries with .path; the stub reproduces just that contract.
      sops.secrets = mkOption {
        type = types.attrsOf types.raw;
        default = {};
        apply = v: lib.mapAttrs (name: x: {path = "/run/secrets/${name}";} // x) v;
      };
      environment.systemPackages = leaf (types.listOf types.raw) [];
      assertions = leaf (types.listOf types.raw) [];
      warnings = leaf (types.listOf types.str) [];
    };
  };

  # ---- the synthetic fleet ----------------------------------------------------------
  mkCfg = {
    ip,
    tags ? [],
    sshPorts ? [22],
    traefik ? false,
    traefikServices ? {},
    audience ? {},
    dns ? false,
    routes ? [],
    exitNode ? false,
  }: {
    config = {
      MODULES.networking.tailscale = {
        enable = true;
        hostIP = ip;
        inherit tags;
        advertisedRoutes = routes;
      };
      services.openssh.ports = sshPorts;
      MODULES.networking.traefik = {
        enable = traefik;
        domain = "z-${ip}";
        services = traefikServices;
        privateAudience = audience;
      };
      MODULES.networking.dns = {
        enable = dns;
        splitDns.advertiseExitNode = exitNode;
      };
      MODULES.networking.tuvpn.server.lanTransit.prefixes = routes;
      MODULES.security.sops.enable = true;
      PORTS = {
        traefikHttp = 80;
        traefikHttps = 443;
        dns = 53;
        traefikDashboard = 8888;
      };
    };
  };

  # Peer map: auth is listed like any flake host (the module also reads its SELF facts
  # from `config`, which the eval under test provides).
  nixosConfigurations = {
    auth = mkCfg {
      ip = "100.64.0.1";
      tags = ["tag:route"];
      traefik = true;
      traefikServices = {
        web = "127.0.0.1:8080";
        ops = "127.0.0.1:8081";
      };
      audience = {ops = "tag:ops";};
      dns = true;
      routes = ["10.210.0.0/24"];
    };
    plain = mkCfg {
      ip = "100.64.0.2";
      tags = ["tag:management"];
    };
    hub = mkCfg {
      ip = "100.64.0.3";
      traefik = true;
      dns = true;
      traefikServices = {grafana = "127.0.0.1:3000";};
      audience = {grafana = "tag:ops";};
    };
    edge = mkCfg {ip = "100.64.0.4";};
  };

  evalAt = hostName: extra:
    lib.evalModules {
      modules = [
        stubOptions
        ../modules/networking/tailscale-policy.nix
        {
          _module.args = {
            inherit nixosConfigurations pkgs;
            configName = hostName;
          };
        }
        extra
      ];
    };

  # Every evaluation rides on a VALID baseline so the bundle always builds and a
  # rejection can only come from the layer under test (never from an empty-policy
  # guard). mkDefault throughout: a case may override any single fact (tags = [ ],
  # fleet.enable = false) without colliding with the baseline definition.
  reBase = {
    _module.args = {
      inherit nixosConfigurations pkgs;
      configName = "auth";
    };
    MODULES.networking.tailscale = {
      enable = lib.mkDefault true;
      hostIP = lib.mkDefault "100.64.0.1";
      tags = lib.mkDefault ["tag:route"];
      advertisedRoutes = lib.mkDefault ["10.210.0.0/24"];
    };
    MODULES.networking.traefik = {
      enable = lib.mkDefault true;
      domain = lib.mkDefault "z-100.64.0.1";
      services = lib.mkDefault {
        web = "127.0.0.1:8080";
        ops = "127.0.0.1:8081";
      };
      privateAudience = lib.mkDefault {ops = "tag:ops";};
    };
    MODULES.networking.dns = {
      enable = lib.mkDefault true;
      splitDns.advertiseExitNode = lib.mkDefault false;
    };
    MODULES.networking.tuvpn.server.lanTransit.prefixes = lib.mkDefault ["10.210.0.0/24"];
    services.openssh.ports = lib.mkDefault [22];
    PORTS = lib.mkDefault {
      traefikHttp = 80;
      traefikHttps = 443;
      dns = 53;
      traefikDashboard = 8888;
    };
    MODULES.security.sops.enable = lib.mkDefault true;
    MODULES.networking.tailscalePolicy = {
      enable = lib.mkDefault true;
      authority = lib.mkDefault "auth";
      tailnet = lib.mkDefault "test0000";
      fleet.enable = lib.mkDefault true;
    };
  };

  evalAuth = extra:
    lib.evalModules {
      modules = [
        stubOptions
        ../modules/networking/tailscale-policy.nix
        reBase
        extra
      ];
    };

  baseExtra = {
    MODULES.networking.tailscalePolicy = {
      enable = true;
      authority = "auth";
      tailnet = "test0000";
      fleet.enable = true;
      groups.operators = ["tester@example.com"];
      checks = {
        operators-no-overreach = {
          doc = "Operators may not reach the dashboard port.";
          src = "group:operators";
          proto = "tcp";
          deny = ["plain:8888"];
        };
      };
    };
  };

  base = evalAuth baseExtra;
  bundle = base.config.MODULES.networking.tailscalePolicy.policyBundle;
  policy = builtins.fromJSON (builtins.readFile (bundle + "/policy.json"));
  names = builtins.fromJSON (builtins.readFile (bundle + "/check-names.json"));
  dnsDesired = builtins.fromJSON (builtins.readFile (bundle + "/dns-desired.json"));
  meta = builtins.fromJSON (builtins.readFile (bundle + "/meta.json"));

  # Force ONLY what a rejection can ride on: the collected assertions and the PURE
  # policy render (option type checks + check problems fire through it; the derivation
  # guards stay for the positive cases via bundleOf). deepSeq over a whole config
  # recurses through stdenv and blows the eval stack; readFile of a store path cannot
  # be caught by tryEval, so forcing the derivation here is impossible in pure eval.
  forceCfg = e: let
    c = e.config;
    p = c.MODULES.networking.tailscalePolicy.policyJson;
  in
    lib.deepSeq p (lib.deepSeq c.assertions true);

  rejectedExtra = eval: extra: let
    # tryEval catches eval errors (option type clashes, check-problem throws); the
    # second phase reads assertions - a FALSE assertion is evalModules' only other
    # rejection channel (no check-options module is imported here).
    r = builtins.tryEval (forceCfg (eval extra));
  in
    if !r.success
    then true
    else let
      as = (eval extra).config.assertions;
    in
      !builtins.all (a: a.assertion) as;

  rejected = rejectedExtra evalAuth;
  rejectedAt = hostName: rejectedExtra (evalAt hostName);

  bundleOf = extra: builtins.fromJSON (builtins.readFile ((evalAuth extra).config.MODULES.networking.tailscalePolicy.policyBundle + "/policy.json"));

  expect = cond: msg:
    if cond
    then true
    else builtins.throw "FIXTURE FAIL: ${msg}";

  tests = {
    peerAliases = expect (
      policy.hosts.auth
      == "100.64.0.1"
      && policy.hosts.plain == "100.64.0.2"
      && policy.hosts.hub == "100.64.0.3"
      && policy.hosts.edge == "100.64.0.4"
    ) "peer aliases missing (incl. the authority itself)";

    roleTagOwners = expect (
      policy.tagOwners ? "tag:management"
      && policy.tagOwners ? "tag:private-ingress"
      && policy.tagOwners ? "tag:dns"
      && policy.tagOwners ? "tag:route"
      && policy.tagOwners ? "tag:ops" # audience tag auto-owned
    ) "tagOwners incomplete";

    audienceGrantCoversBothHosts = expect (
      builtins.any (g: g.src == ["tag:ops"] && builtins.elem "auth" g.dst && builtins.elem "hub" g.dst)
      policy.grants
    ) "audience grant misses a serving host";

    # native tests reject autogroup:* as src (probed against the live validator
    # 2026-12-08), so the member checks name a CONCRETE representative device instead.
    selfRecoveryChecks = let
      concrete = t: t.src != "autogroup:member" && t.src != "autogroup:admin";
      ssh = builtins.any (t: concrete t && builtins.elem "auth:22" (t.accept or [])) policy.tests;
      udp = builtins.any (t: concrete t && t.proto == "udp" && builtins.elem "auth:53" (t.accept or [])) policy.tests;
      tcp = builtins.any (t: concrete t && t.proto == "tcp" && builtins.elem "auth:53" (t.accept or [])) policy.tests;
      noAutogroup = builtins.all concrete policy.tests;
    in
      expect (ssh && udp && tcp && noAutogroup) "members-ssh/dns-udp/dns-tcp for the authority itself missing (or an autogroup test src survived)";

    negativeControlPlacement = let
      denyPlain = builtins.any (t: builtins.elem "plain:8888" (t.deny or [])) policy.tests;
      denyAuth = builtins.any (t: builtins.elem "auth:8888" (t.deny or [])) policy.tests;
    in
      expect (denyPlain && !denyAuth) "8888 deny control must exist on plain peers only (auth holds a legitimate *:*)";

    # the transit grant is the full-reach one; the renderer emits its ip EXPLICITLY
    # (`["*:*"]`) because the live API validator rejects a grant with empty ip/app
    # ("ip and app can not both be empty", probed 2026-12-08) - elision would be rejected.
    routeTransitGrant = expect (
      builtins.any (g: g.dst == ["auth"] && g.ip or [] == ["*:*"]) policy.grants
    ) "route peer lacks the transit grant";

    audienceChecksGatedUndeclared = let
      # "tag:ops" is carried by NO host's MODULES.networking.tailscale.tags in this
      # fixture -> the checks must be absent (they would fail validation as unknown src)
      opsChecks = builtins.filter (t: t.src == "tag:ops") policy.tests;
    in
      expect (opsChecks == []) "audience checks generated for an undeclared tag";

    audienceChecksWhenDeclared = let
      p = bundleOf {
        MODULES.networking.tailscale.tags = [
          "tag:route"
          "tag:ops"
        ];
        MODULES.networking.tailscalePolicy = {
          enable = true;
          authority = "auth";
          tailnet = "test0000";
          fleet.enable = true;
        };
      };
    in
      expect (builtins.any (t: t.src == "tag:ops") (p.tests or [])) "declared audience tag lacks its ingress check";

    dnsPreserveDefault = expect (dnsDesired.manage == false) "dns.manage leaked on";

    dnsSplitZones = expect (
      dnsDesired.splitDNS ? "z-100.64.0.1"
      && dnsDesired.splitDNS."z-100.64.0.1" == ["100.64.0.1"]
      && dnsDesired.splitDNS ? "z-100.64.0.3"
    ) "fleet split-DNS zones missing";

    dnsExplicitWinsPerZone = let
      d = builtins.fromJSON (builtins.readFile (
        (evalAuth {
          MODULES.networking.tailscalePolicy = {
            enable = true;
            authority = "auth";
            tailnet = "test0000";
            dns.manage = true;
            dns.splitDNS."z-100.64.0.1" = ["100.64.0.2"];
          };
        }).config.MODULES.networking.tailscalePolicy.policyBundle
        + "/dns-desired.json"
      ));
    in
      expect (d.splitDNS."z-100.64.0.1" == ["100.64.0.2"]) "explicit splitDNS entry must win per-zone";

    unmanagedVsEmpty = let
      # an unmanaged field serialises as null/[] (preserve), NOT as an explicit empty
      d = dnsDesired;
    in
      expect (d.magicDNS == null && d.overrideLocalDNS == null && d.nameservers == [] && d.searchPaths == [])
      "unmanaged DNS fields must stay null/empty (preserve semantics)";

    checkNamesShape = expect (
      builtins.all (n: n ? name && n ? test && n ? doc && n.name != "") names
    ) "check-names entries incomplete";

    sshRulesAndChecksRender = let
      p = bundleOf {
        MODULES.networking.tailscalePolicy = {
          enable = true;
          authority = "auth";
          tailnet = "test0000";
          fleet.enable = true;
          ssh = [
            {
              src = ["group:operators"];
              dst = ["auth"];
              users = ["akos@"];
              checkPeriod = "48h";
            }
          ];
          sshChecks.op-ssh = {
            src = "group:operators";
            dst = ["auth"];
            accept = ["akos@"];
            deny = ["root"];
          };
        };
      };
    in
      expect (p ? ssh && p ? sshTests && p.ssh != [] && p.sshTests != []) "ssh/sshTests sections missing";

    rawPassthrough = let
      p = bundleOf {
        MODULES.networking.tailscalePolicy = {
          enable = true;
          authority = "auth";
          tailnet = "test0000";
          fleet.enable = true;
          raw.derpMap = {
            regions = {};
            omitDefaultRegions = true;
          };
          raw.acls = [
            {
              action = "accept";
              proto = "tcp";
              src = ["autogroup:member"];
              dst = ["plain:9999"];
            }
          ];
        };
      };
    in
      expect (p.derpMap.omitDefaultRegions == true && p.acls or [] != []) "raw section dropped";

    deterministicBytes = let
      # TWO independent evaluations of the same config -> byte-identical policy
      a = builtins.readFile (base.config.MODULES.networking.tailscalePolicy.policyBundle + "/policy.json");
      b = builtins.readFile ((evalAuth baseExtra).config.MODULES.networking.tailscalePolicy.policyBundle + "/policy.json");
    in
      expect (a == b) "bytes unstable across evaluations";

    groupMerge = let
      p = bundleOf {
        MODULES.networking.tailscalePolicy = {
          enable = true;
          authority = "auth";
          tailnet = "test0000";
          groups.operators = ["b@example.com" "tester@example.com"];
        };
      };
    in
      expect (p.groups.operators == ["b@example.com" "tester@example.com"]) "group contributions did not merge dedupe+sort";

    enrollmentPassthrough = let
      e = evalAuth {
        MODULES.networking.tailscale = {
          tags = ["tag:management"];
          authKeySecret = "tailscale/auth_fixture";
        };
        MODULES.networking.tailscalePolicy = {
          enable = true;
          authority = "auth";
          tailnet = "test0000";
          fleet.enable = true;
        };
      };
    in
      # the case's tags override the mkDefault baseline -> exactly this flag
      expect (
        e.config.services.tailscale.extraUpFlags
        == ["--advertise-tags=tag:management"]
        && e.config.services.tailscale.authKeyFile == "/run/secrets/tailscale/auth_fixture"
        && e.config.sops.secrets ? "tailscale/auth_fixture"
        && e.config.sops.secrets."tailscale/auth_fixture".mode == "0400"
      ) "enrollment passthrough broken";

    authorityWiresTokenAndTool = expect (
      base.config.sops.secrets ? "tailscale_api_access_token"
      && base.config.sops.secrets."tailscale_api_access_token".mode == "0400"
      && base.config.environment.systemPackages != []
    ) "authority lacks token mount or the sync tool package";
  };

  rejections = {
    danglingTag = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        grants = [
          {
            src = ["tag:ghost"];
            dst = ["plain"];
          }
        ];
      };
    };
    danglingAlias = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        grants = [
          {
            src = ["autogroup:member"];
            dst = ["nowhere"];
          }
        ];
      };
    };
    wildcardDest = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        checks.x = {
          src = "autogroup:member";
          accept = ["plain:*"];
        };
      };
    };
    cidrDest = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        checks.x = {
          src = "autogroup:member";
          accept = ["10.0.0.0/8:22"];
        };
      };
    };
    bareV6Dest = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        checks.x = {
          src = "autogroup:member";
          accept = ["fd7a:115c:a1e0::1:443"];
        };
      };
    };
    badPort = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        checks.x = {
          src = "autogroup:member";
          accept = ["plain:70000"];
        };
      };
    };
    icmpNeedsPort0 = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        checks.x = {
          src = "autogroup:member";
          proto = "icmp";
          accept = ["plain:22"];
        };
      };
    };
    invalidAliasIp = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        hosts.robot = "10.999.0.1";
      };
    };
    peerAliasClash = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        hosts.plain = "10.0.0.9";
      };
    };
    rawOverridesGenerated = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        raw.hosts = {plain = "10.0.0.9";};
      };
    };
    badRawSection = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        raw.tset = [];
      };
    };
    nonAuthorityEnable = rejectedAt "plain" {
      MODULES.networking.tailscale = {
        enable = true;
        hostIP = "100.64.0.2";
      };
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
      };
    };
    sharedAudienceCollision = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        tailnet = "test0000";
        fleet.enable = true;
        tagOwners."tag:finance" = ["autogroup:admin"];
      };
      MODULES.networking.traefik.privateAudience = {
        ops = "tag:ops";
        web = "tag:finance";
      };
    };
    unknownAudienceService = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        tailnet = "test0000";
        fleet.enable = true;
      };
      MODULES.networking.traefik.privateAudience = {nosuchservice = "tag:ops";};
    };
    # autogroup is a GRANT selector only: the live validator answers "unknown user or
    # host" for an autogroup test src even with an otherwise-perfect destination
    # (probed 2026-12-08), so the module must reject it at evaluation.
    autogroupTestSrc = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        tailnet = "test0000";
        fleet.enable = false;
        checks.x = {
          src = "autogroup:member";
          proto = "tcp";
          accept = ["plain:22"];
        };
      };
    };
    badDnsResolver = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        dns.splitDNS.zone = ["not-an-ip"];
      };
    };
    vacuousCheck = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        checks.nothing = {src = "autogroup:member";};
      };
    };
    badGroupKey = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        groups.operators = ["x@example.com"]; # not group: prefixed
      };
    };
    fleetDisableNoRecovery = rejected {
      MODULES.networking.tailscalePolicy = {
        enable = true;
        authority = "auth";
        tailnet = "test0000";
        fleet.enable = false;
      };
    };
    untaggedAuthKey = rejected {
      MODULES.networking.tailscale.authKeySecret = "tailscale/auth_fixture";
      MODULES.networking.tailscale.tags = []; # authkey enrollment MUST carry a tag
    };
    # positive controls: the acknowledged shared-audience config and a bracketed-v6 test
    # must NOT reject
    sharedAudienceAcknowledged =
      !rejected {
        MODULES.networking.tailscalePolicy = {
          enable = true;
          authority = "auth";
          tailnet = "test0000";
          fleet.enable = true;
          tagOwners."tag:finance" = ["autogroup:admin"];
          sharedAudienceHosts = ["auth"];
        };
        MODULES.networking.traefik.privateAudience = {
          ops = "tag:ops";
          web = "tag:finance";
        };
      };
    bracketedV6Ok =
      !rejected {
        MODULES.networking.tailscalePolicy = {
          enable = true;
          authority = "auth";
          tailnet = "test0000";
          fleet.enable = true;
          checks.v6 = {
            src = "plain"; # a concrete src: autogroup is not a valid native-test src
            accept = ["[fd7a:115c:a1e0::1]:443"];
          };
        };
      };
    reviewFlagAllowed =
      !rejected {
        MODULES.networking.tailscalePolicy = {
          enable = true;
          authority = "auth";
          tailnet = "test0000";
          fleet.enable = true;
        };
      };
  };
in {
  inherit tests rejections policy names dnsDesired meta;
  all = builtins.mapAttrs (_: v: v) (tests // rejections);
  bundle = bundle.outPath;
}
