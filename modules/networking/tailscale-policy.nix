# Declarative tailnet POLICY + tailnet DNS: the Nix config is the source of truth for the
# Tailscale policy file (grants, tagOwners, hosts, tests) and - only after explicit
# adoption - the tailnet console's DNS settings. One host (the authority, hp since
# 2026-12-08) renders the COMPLETE policy from the flake's evaluated inventory;
# `tailscale-sync` (packages/tailscale-sync.py) ships it to the Tailscale Cloud API behind
# local preflight + the official validation endpoint + ETag-guarded writes. Nothing here
# touches the tailnet at evaluation or activation time: the API is called ONLY when an
# operator runs the tool.
#
# Doctrine (the rules that make this safe to extend):
#   * The policy endpoint REPLACES the file wholesale, so exactly one config may own it.
#     `authority` names the single writer; enabling the module anywhere else is an
#     evaluation error. Two writers silently clobber each other - never split it.
#   * Hosts contribute VALUES; aggregation, deterministic serialisation, the generated
#     fleet sections and the schema/reference checks that make typos fail evaluation
#     instead of failing open at apply all live here (AGENTS.md rules 1 + 2).
#   * Permissions key off STABLE tags and explicit aliases (flake peer name -> its tailnet
#     IP), never off mutable DNS hostnames. Device tags are declared via
#     MODULES.networking.tailscale.tags; the fleet's role tags (tag:management & friends)
#     are DERIVED from the same inventory service-graph.nix reads, so a new server with a
#     tailnet IP is covered by the baseline grants without writing a grant.
#   * The fleet baseline mirrors the fleet's CURRENT posture (any tailnet member may reach
#     peers' ssh/traefik/dns/routes - what the packet filter's built-in edges allow today),
#     so adoption changes NOTHING on the wire while making the grant set explicit and
#     tested. Narrowing (e.g. ssh only for a populated group:operators) is a reviewed
#     follow-up that must come WITH enrollment - never smuggled in as "adoption".
#   * DNS is preserve-by-default: `dns.manage = false` until a reviewed adoption, and even
#     then only explicitly-set fields are touched. Foreign split-DNS zones, global
#     nameservers you never declared and live search paths survive; removals require
#     naming them under `dns.remove`.
#   * The API token lives nowhere near this file: sops key `tailscale_api_access_token`
#     (the owner's 2026-12-08 name), mounted 0400 root on the authority host only. The
#     sync tool opens the file itself; the token never crosses a Nix string, a store path,
#     argv, stdout or the generated policy.
#   * Robot/PLC boundaries: the lab robots (r4uai*) are NOT tailnet nodes - they ride
#     NetBird and hp's advertised subnet route, and the fleet's `*:*` transit grant to
#     route gateways is the only path their lab traffic crosses this policy. Robot
#     isolation and the safety plane stay enforced by the lab network + NetBird + the
#     service-graph filter, exactly as before this module; nothing here is, or may be used
#     as, a safety interlock, e-stop or motion-control path. If a robot gateway is ever
#     genuinely enrolled on the tailnet: give it tag:robot, own it under tagOwners, and
#     author its grants AND deny-assertions (lateral movement, management reachability)
#     in the SAME change.
{
  config,
  lib,
  pkgs,
  nixosConfigurations,
  configName,
  ...
}: let
  inherit
    (lib)
    concatLists
    concatMapStringsSep
    concatStringsSep
    filterAttrs
    literalExpression
    mapAttrsToList
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    optional
    optionalAttrs
    optionalString
    types
    unique
    ;

  cfg = config.MODULES.networking.tailscalePolicy;
  tsCfg = config.MODULES.networking.tailscale;

  # `admins` = every authenticated user: it is the CURRENT wire posture's audience and so
  # the right src for the fleet-baseline GRANTS. It must NEVER be a tagOwners value: that
  # lets any device self-assign tag:management (which grants `*:*`), a privilege
  # escalation the handoff's schema explicitly avoids. Tag assignment belongs to admins.
  admins = ["autogroup:member"];
  tagManagers = ["autogroup:admin"];

  # ---- validators ----------------------------------------------------------------------
  # Strict and dependency-free (builtins.match, anchored). packages/tailscale-sync.py
  # re-checks the same shapes at runtime (defense in depth): a mistake dies at evaluation.
  mTag = "tag:[A-Za-z0-9_-]+";
  mGroup = "group:[A-Za-z0-9@._-]+";
  mAutogroup = "autogroup:[A-Za-z0-9-]+";
  mSvc = "svc:[A-Za-z0-9_-]+";
  # keyless SSO logins are plain `name@github` / `name@passkey` - no dot required
  mUser = "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+";
  mIpset = "ipset:[a-zA-Z0-9_-]+";
  mAlias = "[a-z][a-z0-9-]*";
  mDomain = "[A-Za-z]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z]([A-Za-z0-9-]*[A-Za-z0-9])?)*";
  octet = "25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9]";
  isIPv4 = s: builtins.match "(${octet})\\.(${octet})\\.(${octet})\\.(${octet})" s != null;
  # Pragmatic IPv6 shape check: hex + colons ONLY (no embedded-v4 form), at least three
  # colon-split pieces or a "::". Deliberately REJECTS "100.1.2.3:22" (dots + one colon =
  # v4-with-port, not v6) - splitDest's ambiguity rule depends on that distinction.
  isIPv6 = s:
    builtins.match "[0-9A-Fa-f:]+" s != null && (builtins.length (lib.splitString ":" s) >= 3 || lib.hasInfix "::" s);
  isIP = s: isIPv4 s || isIPv6 s;
  isPrefixBits = s: builtins.match "12[0-8]|1[01][0-9]|[1-9]?[0-9]" s != null;
  isCIDR = s: let
    parts = lib.splitString "/" s;
  in
    builtins.length parts == 2 && isIP (builtins.head parts) && isPrefixBits (lib.last parts);
  isDomain = s: builtins.match mDomain s != null;

  # "80" / "80-90" -> { from, to }; null = invalid. Port 0 is allowed on purpose: it is
  # the ICMP destination convention of native tests (the python twin allows it too - the
  # two validators must not disagree on the SAME grammar or the tool's checks would fire
  # on configs that evaluate clean, and vice versa).
  portRange = tok: let
    m = builtins.match "([0-9]{1,5})(-([0-9]{1,5}))?" tok;
  in
    if m == null
    then null
    else let
      lo = builtins.fromJSON (builtins.head m);
      hi =
        if builtins.elemAt m 2 == null
        then lo
        else builtins.fromJSON (builtins.elemAt m 2);
    in
      if lo > 65535 || hi > 65535 || hi < lo
      then null
      else {
        from = lo;
        to = hi;
      };

  # Parse `selector:port[-port]` incl. bracketed IPv6 -> {sel, port, kind} or null.
  # kind = "v6" only for the bracketed form; an UNBRACKETED IPv6 with a port is
  # ambiguous ("fd7a::1:443" - is the last group the port?) and rejected, which is exactly
  # what the policy syntax reference requires brackets for.
  splitDest = d: let
    # NB POSIX ERE: `\[` / `\*` are invalid escapes - use character classes.
    v6m = builtins.match "[[]([0-9A-Fa-f:]+)[]]:([0-9]+(-[0-9]+)?)" d;
    m2 = builtins.match "(.+):([0-9]+(-[0-9]+)?)" d; # greedy: splits at the LAST colon
    plainSel =
      if m2 == null
      then null
      else builtins.head m2;
  in
    if v6m != null
    then {
      sel = builtins.head v6m;
      port = builtins.elemAt v6m 1;
      kind = "v6";
    }
    else if m2 == null
    then null
    else if plainSel != null && isIPv6 plainSel
    then null # unbracketed v6 + port: ambiguous, rejected
    else {
      sel = plainSel;
      # group 2 is the full port/range; group 3 is its optional "-NNN" tail (null
      # for a single port) - so last-of-list is wrong here, index explicitly.
      port = builtins.elemAt m2 1;
      kind = "plain";
    };

  # ---- submodule types -----------------------------------------------------------------
  grantType = types.submodule {
    options = {
      src = mkOption {
        type = types.listOf types.str;
        example = ["tag:management" "group:operators" "hp"];
        description = "Source selectors: tags, groups, users, autogroups, svc:, host aliases, IPs/CIDRs.";
      };
      dst = mkOption {
        type = types.listOf types.str;
        description = "Destination selectors (same grammar; ports live in `ip`).";
      };
      ip = mkOption {
        type = types.listOf types.str;
        default = ["*:*"];
        example = ["tcp:22" "tcp:443" "udp:53"];
        description = "IP permissions as `proto:port[-port]`, `proto:*` or `*:*`. Broad values trip the tool's review flags.";
      };
      srcPosture = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Posture condition names (must be declared in `postures`).";
      };
      via = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "App-connector/router `via` targets.";
      };
      app = mkOption {
        type = types.attrsOf types.raw;
        default = {};
        description = "Application-layer grants, passed through verbatim (native escape hatch).";
      };
      doc = mkOption {
        type = types.str;
        default = "";
        description = "Why this grant exists; surfaces in plan diffs. Never rendered (JSON has no comments).";
      };
    };
  };

  aclType = types.submodule {
    options = {
      action = mkOption {
        type = types.enum ["accept" "check"];
        default = "accept";
        description = "Legacy ACL rule action.";
      };
      proto = mkOption {
        type = types.nullOr (types.enum ["tcp" "udp" "icmp"]);
        default = null;
        description = "Protocol; null = *.";
      };
      src = mkOption {
        type = types.listOf types.str;
        description = "Source selectors (modern field name; the legacy `users` spelling is not accepted here).";
      };
      dst = mkOption {
        type = types.listOf types.str;
        description = "Destinations as selector or selector:port[-port].";
      };
      srcPosture = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Posture condition names.";
      };
      doc = mkOption {
        type = types.str;
        default = "";
        description = "Why this legacy rule exists (migration carriers only - prefer grants).";
      };
    };
  };

  sshRuleType = types.submodule {
    options = {
      action = mkOption {
        type = types.enum ["check" "accept"];
        default = "check";
        description = "`check` re-authorizes per checkPeriod; `accept` grants silently.";
      };
      src = mkOption {
        type = types.listOf types.str;
        description = "Who may open Tailscale SSH sessions.";
      };
      dst = mkOption {
        type = types.listOf types.str;
        description = "Which nodes (selectors).";
      };
      users = mkOption {
        type = types.listOf types.str;
        example = ["akos@" "root"];
        description = "OS usernames granted. NOT network reachability - pair with a tcp:22 grant, a reachability test and an sshTests entry.";
      };
      checkPeriod = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "48h";
        description = "Re-check period (`48h`, `30m`, `always`).";
      };
      doc = mkOption {
        type = types.str;
        default = "";
        description = "Why this SSH rule exists.";
      };
    };
  };

  checkType = types.submodule {
    options = {
      doc = mkOption {
        type = types.str;
        default = "";
        description = "What this assertion protects against; shown in plan diffs and named in validation failures.";
      };
      src = mkOption {
        type = types.str;
        description = "The identity the test runs as (tag, group, user, autogroup, alias).";
      };
      proto = mkOption {
        type = types.enum ["tcp" "udp" "icmp"];
        default = "tcp";
        description = ''
          Explicit protocol. A native test WITHOUT proto checks "TCP or UDP", not "both" -
          anything where the distinction matters (DNS!) must be declared once per protocol.
          ICMP destinations use port 0.
        '';
      };
      srcPostureAttrs = mkOption {
        type = types.attrsOf types.raw;
        default = {};
        description = "Posture attributes assumed when evaluating.";
      };
      accept = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Concrete `selector:port[-port]` destinations this src MUST reach. No wildcards, no CIDRs; IPv6 bracketed as [addr]:port.";
      };
      deny = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Concrete destinations this src must NOT reach - an assertion of ABSENCE of an allow (grants are additive; this is NOT an overriding deny rule).";
      };
    };
  };

  sshCheckType = types.submodule {
    options = {
      doc = mkOption {
        type = types.str;
        default = "";
        description = "What this SSH assertion protects.";
      };
      src = mkOption {
        type = types.str;
        description = "Identity attempting the SSH session.";
      };
      dst = mkOption {
        type = types.listOf types.str;
        description = "Destination node selectors.";
      };
      accept = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "OS usernames that must connect without re-check.";
      };
      check = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "OS usernames that must require re-check.";
      };
      deny = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "OS usernames that must be refused.";
      };
      srcPostureAttrs = mkOption {
        type = types.attrsOf types.raw;
        default = {};
        description = "Posture attributes assumed.";
      };
    };
  };

  # ---- inventory ------------------------------------------------------------------------
  # Peers are read exactly the way service-graph.nix reads them (flake specialArgs map).
  # The authority renders for the WHOLE fleet; microVM guests see nixosConfigurations={}
  # and can never be authorities, so a guest can never render a partial policy (never
  # deploy a half-assembled policy because one host's module failed).
  # A fleet node's policy-relevant facts. Self is read from `config` directly (never
  # through the flake map - the fixed point is the same anyway, and this keeps a
  # guest-configured authority impossible by construction); peers through specialArgs.
  nodeFacts = h: hc: {
    name = h;
    ip = hc.config.MODULES.networking.tailscale.hostIP or null;
    onTailnet =
      (hc.config.MODULES.networking.tailscale.enable or false)
      && (hc.config.MODULES.networking.tailscale.hostIP or null) != null
      && !lib.hasPrefix "iso" h;
    tags = hc.config.MODULES.networking.tailscale.tags or [];
    sshPorts = hc.config.services.openssh.ports or [];
    traefikEnable = hc.config.MODULES.networking.traefik.enable or false;
    traefikDomain = hc.config.MODULES.networking.traefik.domain or h;
    traefikHttp = hc.config.PORTS.traefikHttp or 80;
    traefikHttps = hc.config.PORTS.traefikHttps or 443;
    dashPort = hc.config.PORTS.traefikDashboard or 8888;
    dnsEnable = hc.config.MODULES.networking.dns.enable or false;
    dnsPort = hc.config.PORTS.dns or 53;
    # Advertised subnet-route prefixes: the TU/AirLab transit rides the tuvpn server's
    # lanTransit set (hp); `tailscale.advertisedRoutes` is the generic declaration for
    # machines reconciled outside that timer. Policy-side knowledge only - the actual
    # `tailscale set` stays operational state (tuvpn module / runbook).
    routePrefixes =
      (hc.config.MODULES.networking.tailscale.advertisedRoutes or [])
      ++ (lib.optionals (hc.config.MODULES.networking.tuvpn.server.enable or false)
        (hc.config.MODULES.networking.tuvpn.server.lanTransit.prefixes or []));
    exitNode = hc.config.MODULES.networking.dns.splitDns.advertiseExitNode or false;
    # audience tag -> [service names] on this host's Traefik listener
    audiences = hc.config.MODULES.networking.traefik.privateAudience or {};
  };

  # The AUTHORITY ITSELF belongs in the inventory: its alias is referenced by its own
  # grants/tests (members-ssh-hp is THE recovery-path assertion) and an authority that
  # forgot itself would ship a policy locking its own writer out.
  selfView = {
    config = {
      MODULES.networking.tailscale = tsCfg;
      MODULES.networking.traefik = config.MODULES.networking.traefik;
      MODULES.networking.dns = config.MODULES.networking.dns;
      MODULES.networking.tuvpn = config.MODULES.networking.tuvpn;
      services.openssh.ports = config.services.openssh.ports or [];
      PORTS = config.PORTS;
    };
  };

  peers = builtins.filter (v: v.onTailnet) (
    [(nodeFacts configName selfView)]
    ++ mapAttrsToList nodeFacts (filterAttrs (h: _: h != configName && !lib.hasPrefix "iso" h) nixosConfigurations)
  );

  # All fleet hosts' declared device tags, keyed by host name (for the bundle's tag-drift
  # report AND the audience-check gating). The authority's OWN tags come from the live
  # config - the flake map is the peers' view, which is not the evaluated truth here.
  tagsByHost =
    (lib.mapAttrs (_: hc: hc.config.MODULES.networking.tailscale.tags or []) (
      filterAttrs (h: _: !lib.hasPrefix "iso" h) nixosConfigurations
    ))
    // {
      "${configName}" = tsCfg.tags;
    }
    # non-flake tailnet devices declare their tags right on the rule that names them
    # (otherwise the drift report reads an assigned tag as undeclared DRIFT - the report
    # and the inventory would disagree about the same device).
    // builtins.listToAttrs (map (d: {
        name = d.name;
        value = d.tags;
      })
      cfg.deviceRules);

  peerAliasHosts = builtins.listToAttrs (map (v: {
      name = v.name;
      value = v.ip;
    })
    peers);

  fleetRoleTags = ["tag:management" "tag:private-ingress" "tag:dns" "tag:route"];

  # ---- deterministic ordering -------------------------------------------------------------
  # builtins.toJSON serialises attrsets with keys sorted and lists as-given, so stable
  # output = sorted attrs (automatic) + every list sorted or built from sorted inputs.
  # Ordering (documented, relied on by the diff): map keys alphabetical; grants: role
  # first (fixed order) then per-peer by name then audience by tag then typed in
  # declaration order; tests/sshTests: unique, sorted by canonical JSON.
  sortRecords = xs: builtins.sort (a: b: builtins.toJSON a < builtins.toJSON b) (unique xs);
  cstrSort = xs: builtins.sort (a: b: a < b) (unique xs);

  # ---- fleet baseline ----------------------------------------------------------------------
  # Per-peer grants mirror today's wire posture; the tag grants carry ROLE semantics for
  # devices that enrolled tags. Both exist until roles are enrolled everywhere - dropping
  # the alias twins early would lock the fleet out of itself mid-adoption.
  peerGrants = concatLists (map (
      v:
        (optional (v.sshPorts != []) {
          src = admins;
          dst = [v.name];
          ip = map (pt: "tcp:${toString pt}") v.sshPorts;
          doc = "Fleet baseline: tailnet members SSH ${v.name} (${v.ip}).";
        })
        ++ [
          {
            src = admins;
            dst = [v.name];
            ip = ["tcp:${toString v.traefikHttp}" "tcp:${toString v.traefikHttps}"];
            doc = "Fleet baseline: tailnet members reach ${v.name}'s Traefik listener.";
          }
          {
            src = admins;
            dst = [v.name];
            ip = ["udp:${toString v.dnsPort}" "tcp:${toString v.dnsPort}"];
            doc = "Fleet baseline: tailnet members query ${v.name}'s dnsmasq (both protocols; clients fall back to TCP).";
          }
        ]
        # Route/exit transit: matches the CURRENT posture (the packet filter admits the whole
        # tailnet to hp's routed prefixes). It is deliberately per-peer and tagged by alias,
        # not a global *:*, so narrowing it later is a one-line, reviewable diff.
        ++ optional (v.routePrefixes != [] || v.exitNode) {
          src = admins;
          dst = [v.name];
          ip = ["*:*"];
          doc = "Fleet baseline: tailnet members transit ${v.name}'s advertised routes${optionalString v.exitNode " / exit node"}. This is what keeps the AirLab robot net and the TU tunnel reachable from the tailnet; it is NOT a safety boundary.";
        }
    )
    peers);

  roleGrants = [
    {
      src = admins;
      dst = ["tag:management"];
      ip = ["tcp:22"];
      doc = "Role grant: members reach management-tagged devices over ssh.";
    }
    {
      src = admins;
      dst = ["tag:private-ingress"];
      ip = ["tcp:80" "tcp:443"];
      doc = "Role grant: members reach private-ingress-tagged devices.";
    }
    {
      src = admins;
      dst = ["tag:dns"];
      ip = ["udp:53" "tcp:53"];
      doc = "Role grant: members query dns-tagged resolvers (both protocols).";
    }
    {
      src = admins;
      dst = ["tag:route"];
      ip = ["*:*"];
      doc = "Role grant: members transit route/exit-node-tagged gateways.";
    }
  ];

  # Concrete TEST SOURCES. Native tests reject every `autogroup:*` selector as src -
  # measured against acl/validate 2026-12-08: `src=autogroup:member` and
  # `src=autogroup:admin` both answer "user or host is invalid: unknown user or host",
  # while a host alias, a `tag:` and a user email all run. autogroup:member is still a
  # legal GRANT src (probed: accepted) - it is only unusable in `tests`. The member
  # population a test can name is therefore the un-tagged devices: tagged machines live
  # in autogroup:tagged, not autogroup:member, so a tagged src would contradict the very
  # grant it pins.
  memberTestSrcs = cstrSort (
    (map (v: v.name) (builtins.filter (v: (tagsByHost.${v.name} or []) == []) peers))
    ++ (map (d: d.name) cfg.deviceRules)
  );
  # one concrete member to stand in for the population (labelled in every doc string)
  memberTestSrc = builtins.head (memberTestSrcs ++ []);

  # The ACCEPTANCE tests of the legacy member-reachability posture. They assert "a member
  # can reach X" and therefore belong to fleet.defaultGrants - under an explicit
  # whitelist they would contradict it.
  peerAcceptChecks = builtins.listToAttrs (concatLists (map (
      v:
        (optional (v.sshPorts != [] && memberTestSrcs != []) {
          name = "members-ssh-${v.name}";
          value = {
            doc = "Recovery path (representative src ${memberTestSrc}): a tailnet member can SSH ${v.name}.";
            src = memberTestSrc;
            proto = "tcp";
            accept = map (pt: "${v.name}:${toString pt}") v.sshPorts;
          };
        })
        ++ lib.optionals (v.traefikEnable && memberTestSrcs != []) [
          {
            name = "members-https-${v.name}";
            value = {
              doc = "The private Traefik listener on ${v.name} is reachable from the tailnet (representative src ${memberTestSrc}).";
              src = memberTestSrc;
              proto = "tcp";
              accept = ["${v.name}:${toString v.traefikHttps}"];
            };
          }
        ]
        ++ lib.optionals (v.traefikEnable && memberTestSrcs != []) [
          {
            name = "members-http-${v.name}";
            value = {
              doc = "The HTTP redirect listener on ${v.name} is reachable (catch-all bounce intact; representative src ${memberTestSrc}).";
              src = memberTestSrc;
              proto = "tcp";
              accept = ["${v.name}:${toString v.traefikHttp}"];
            };
          }
        ]
        ++ lib.optionals (v.dnsEnable && memberTestSrcs != []) [
          {
            name = "members-dns-udp-${v.name}";
            value = {
              doc = "Split DNS: UDP/53 to ${v.name}'s dnsmasq answers (explicit per protocol: proto-less tests pass on EITHER transport; representative src ${memberTestSrc}).";
              src = memberTestSrc;
              proto = "udp";
              accept = ["${v.name}:${toString v.dnsPort}"];
            };
          }
        ]
        ++ lib.optionals (v.dnsEnable && memberTestSrcs != []) [
          {
            name = "members-dns-tcp-${v.name}";
            value = {
              doc = "Split DNS: TCP/53 to ${v.name}'s dnsmasq answers (truncation fallback; representative src ${memberTestSrc}).";
              src = memberTestSrc;
              proto = "tcp";
              accept = ["${v.name}:${toString v.dnsPort}"];
            };
          }
        ]
    )
    peers));

  # Which NAMES an ipset stands for. Grants address peers by ipset (`ipset:servers`), tests
  # must address them by alias, so "does this grant reach X" needs the ipset expanded to
  # peer names by IP (mesh + device + hand-written ipsets all hold tailnet IPs).
  ipsetMemberNames = lib.mapAttrs (
    _: ips:
      builtins.filter (n: builtins.elem (peerAliasHosts.${n} or null) ips) (builtins.attrNames peerAliasHosts)
  ) (cfg.ipsets // optionalAttrs (cfg.serverMesh.enable && meshMemberIps != []) {servers = meshMemberIps;} // deviceIpsets);

  # Does a FINAL grant let `src` reach `dstName:perm`? Grants are additive with no deny, so
  # a deny-assertion whose src HOLDS such a grant fails the official validator
  # ("want: Drop, got: Accept" - measured 2026-12-08 for src=akos01 against the mesh *:*).
  # The negative control must therefore name a src with genuinely no path, computed against
  # the real grant set so control and grants can never lie about the same edge. Self-reach
  # counts (a `hp -> hp *:*` grant really does let hp reach hp:8888; probed same day).
  dstCovers = g: dstName:
    builtins.elem "*" g.dst
    || builtins.elem dstName g.dst
    || builtins.any (
      s:
        lib.hasPrefix "ipset:" s
        && builtins.elem dstName (ipsetMemberNames.${lib.removePrefix "ipset:" s} or [])
    )
    g.dst;

  # one grant permission ("*", "*:*", "tcp:*", "tcp:22", "tcp:8000-8100") covers the
  # concrete ask proto/port? (NB POSIX ERE via builtins.match: [*] not \\*)
  permCovers = perm: wantProto: wantPort: let
    star = builtins.match "([^:]+):[*]" perm;
    one = builtins.match "([^:]+):([0-9]+)(-([0-9]+))?" perm;
  in
    if perm == "*" || perm == "*:*"
    then true
    else if star != null
    then builtins.head star == wantProto
    else if one != null && builtins.head one == wantProto
    then let
      lo = builtins.fromJSON (builtins.elemAt one 1);
      hi =
        if builtins.elemAt one 3 == null
        then lo
        else builtins.fromJSON (builtins.elemAt one 3);
    in
      lo <= wantPort && hi >= wantPort
    else false;

  srcHasGrantTo = src: dstName: wantProto: wantPort:
    builtins.any (
      g:
        (builtins.elem src g.src || builtins.elem "autogroup:member" g.src)
        && dstCovers g dstName
        && builtins.any (p: permCovers p wantProto wantPort) (g.ip or ["*:*"])
    )
    grantsFinal;

  # The always-on negative control per peer: an ordinary member may NOT reach the Traefik
  # dashboard port (loopback-bound by design). The src is the first candidate that holds no
  # grant to that port; a peer every candidate legitimately reaches gets no control (a
  # vacuous deny would fail validation, and honesty beats coverage theatre).
  peerDenyChecks = builtins.listToAttrs (concatLists (map (
      v: let
        candidates = builtins.filter (s: ! srcHasGrantTo s v.name "tcp" v.dashPort) memberTestSrcs;
      in
        optional (candidates != []) {
          name = "members-no-overreach-${v.name}";
          value = {
            doc = "No accidental broad grant on ${v.name}: the dashboard port is loopback-bound; src ${builtins.head candidates} holds no grant to it.";
            src = builtins.head candidates;
            proto = "tcp";
            deny = ["${v.name}:${toString v.dashPort}"];
          };
        }
    )
    peers));

  # audience-tagged private ingress. The grant targets the ACTUAL listener host/port:
  # tag membership implies reach to EVERY hostname on that host's Traefik (grants cannot
  # split HTTP vhosts on one IP:port - see the shared-audience assertion + the traefik
  # module docs). The deny twin pins the honest boundary: an audience device must hold no
  # ssh beyond the ingress ports (only where no *:* transit grant legitimately covers it).
  audienceByTag = lib.foldl' (
    acc: v:
      lib.foldl' (a2: tag:
        a2
        // {
          "${tag}" = a2.${tag} or [] ++ [v];
        })
      acc (unique (builtins.attrValues v.audiences))
  ) {} (builtins.filter (v: v.audiences != {}) peers);

  audienceGrants =
    mapAttrsToList (tag: vs: {
      src = [tag];
      dst = map (v: v.name) vs;
      ip = concatLists (map (v: ["tcp:${toString v.traefikHttp}" "tcp:${toString v.traefikHttps}"]) vs);
      doc = "Audience grant (auto): devices carrying ${tag} reach the private Traefik listener of every host serving an ${tag} service.";
    })
    audienceByTag;

  # A native test's src must resolve to real entities server-side, so audience CHECKS are
  # generated only once some host actually DECLARES the tag (it still needs enrollment to
  # go green - but it will fail loudly, not as "unknown src"). Grants stay inert until a
  # device carries the tag; that asymmetry is intentional and documented in the runbook.
  declaredTags = cstrSort (concatLists (mapAttrsToList (_: t: t) tagsByHost));
  tagResolvable = tag: builtins.elem tag declaredTags;

  audienceChecks = builtins.listToAttrs (concatLists (mapAttrsToList (
      tag: vs: let
        flatTag = builtins.replaceStrings [":"] ["-"] tag;
      in
        # optionals (plural): splice the pair-list, don't nest it (the `optional` singular
        # wraps the whole list as one element - breaks listToAttrs; grantsFinal note).
        lib.optionals (tagResolvable tag) (concatLists (map (
            v:
              [
                {
                  name = "audience-${flatTag}-ingress-${v.name}";
                  value = {
                    doc = "${tag} devices reach the ingress listener on ${v.name} (positive half of the audience boundary).";
                    src = tag;
                    proto = "tcp";
                    accept = ["${v.name}:${toString v.traefikHttps}"];
                  };
                }
              ]
              ++ optional (!(v.routePrefixes != [] || v.exitNode) && v.sshPorts != []) {
                name = "audience-${flatTag}-no-ssh-${v.name}";
                value = {
                  doc = "${tag} devices hold NO management access to ${v.name}: being allowed the ingress listener must never imply ssh (absence assertion).";
                  src = tag;
                  proto = "tcp";
                  deny = map (pt: "${v.name}:${toString pt}") v.sshPorts;
                };
              }
          )
          vs))
    )
    audienceByTag));

  # The generated checks that belong to the DEFAULT-GRANT posture are split out above
  # (peerAcceptChecks); audience checks stay always-on. `generatedChecks` is what the
  # render actually splices in, gated per posture by checksFinal.
  generatedChecks = peerAcceptChecks // audienceChecks;

  # ---- the whitelist model: serverMesh + deviceRules -------------------------------------
  # The 2026-12-08 "explicit whitelist" shapes. They generate grants AND the native tests
  # that pin them, so a role can never be half-written (a grant without its deny-assertion
  # silently rots). Roles key on DEVICE aliases, never on the owning user: one identity
  # (AkosPapp@github) owns every device in this tailnet, so `autogroup:admin`/user selectors
  # would hand the leaf devices everything the servers have. Aliases name concrete machines.
  managementDeviceNames = map (d: d.name) (builtins.filter (d: d.role == "management") cfg.deviceRules);
  mgmtPeers = builtins.filter (d: d.role == "management") cfg.deviceRules;

  meshMembers = builtins.filter (v: builtins.elem v.name cfg.serverMesh.members) peers;
  meshMemberIps = map (v: v.ip) meshMembers;
  meshIpset = optionalAttrs (cfg.serverMesh.enable && meshMemberIps != []) {
    servers = meshMemberIps;
  };

  # every host in the mesh reaches every host in the mesh (both directions). One grant,
  # ipset-scoped: adding a third server is one line in serverMesh.members.
  meshGrants = lib.optionals (cfg.serverMesh.enable && meshMembers != []) (
    map (v: {
      src = [v.name];
      dst = ["ipset:servers"];
      ip = ["*:*"];
      doc = "Server mesh (auto): ${v.name} reaches the server set on everything (observability push, replication, scrapes) - and nothing outside it.";
    })
    meshMembers
  );

  # A native test's src/dst must be CONCRETE entities (ipsets are not valid test
  # selectors - targets-and-selectors reference, verified 2026-12-08), so the mesh is
  # pinned pairwise with aliases.
  # (self-pairs skipped: a test from a node to itself is not a meaningful assertion)
  meshChecks = builtins.listToAttrs (concatLists (map (
      a:
        map (b: {
          name = "mesh-${a.name}-to-${b.name}-ssh";
          value = {
            doc = "Server mesh (auto): ${a.name} reaches ${b.name}'s ssh - the replication/ops path stays alive.";
            src = a.name;
            proto = "tcp";
            accept = map (pt: "${b.name}:${toString pt}") (
              if b.sshPorts != []
              then b.sshPorts
              else [22]
            );
          };
        }) (builtins.filter (b: b.name != a.name) meshMembers)
    )
    meshMembers));

  # inbound-only devices: reachable on their service ports, they start nothing.
  # WHO may reach them is the strictEgress question (owner decision 2026-12-08: STRICT):
  # Tailscale grants are additive with no deny and no "everyone-except" selector, so
  # admitting `autogroup:member` would admit the servers too and contradict their
  # no-egress rule. Strict: management devices + extraSources only (a new member reaches
  # a leaf once it is management or listed). Loose (strictEgress=false): whole tailnet.
  leafSources = d:
    if cfg.serverMesh.strictEgress
    then managementDeviceNames ++ d.extraSources
    else ["autogroup:member"] ++ d.extraSources;

  inboundGrants = concatLists (map (d:
    optional (d.role == "inbound-only") {
      src = leafSources d;
      dst = [d.name];
      ip = d.dports;
      doc = "Device ${d.name} (inbound-only, auto${optionalString cfg.serverMesh.strictEgress ", strict egress"}): management devices${optionalString (d.extraSources != []) " + ${concatStringsSep ", " d.extraSources}"} reach its service ports (${concatStringsSep ", " d.dports}); ${d.name} itself starts nothing, and servers dial nothing to reach it.";
    })
  cfg.deviceRules);

  # management devices: dst `*` = every tailnet node AND every approved subnet route
  # (the lab robots' 10.210.0.0/24 rides hp's lanTransit; TU/lab prefixes ride
  # autoApprovers) - "access to everything", per the owner's 2026-12-08 call. One grant
  # per management device so the plan diff attributes changes to a device.
  managementGrants =
    map (name: {
      src = [name];
      dst = ["*"];
      ip = ["*:*"];
      doc = "Management (auto): ${name} reaches every tailnet node and approved route (servers, leaves, lab robots via subnet routes). Admin devices only.";
    })
    managementDeviceNames;

  # Ops back-reach: a few fleet services are DIAL-INTO-CLIENT by design - syncthing
  # pushes to the phone/laptop's :22000, znapzend pushes a replica to the laptop's :22.
  # Granting `*:*` back would gut the "servers start nothing" rule, and granting nothing
  # breaks those services, so the carve-out is exactly those ports (owner rule: strict
  # but non-breaking). Every other server->device dial stays denied.
  managementBackReachGrants = lib.optionals (managementDeviceNames != [] && meshMembers != []) (
    map (v: {
      src = [v.name];
      dst = managementDeviceNames;
      ip = cfg.serverMesh.opsPorts;
      doc = "Ops back-reach (auto): server ${v.name} may dial management devices' replication ports only (${concatStringsSep ", " cfg.serverMesh.opsPorts}) - syncthing push / replica push. Not general egress.";
    })
    meshMembers
  );

  deviceAliasHosts = builtins.listToAttrs (map (d: {
      name = d.name;
      # a rule naming a flake peer reuses the peer alias; IPs must agree (assertion below)
      value = builtins.head d.ips;
    })
    cfg.deviceRules);

  deviceIpsets = builtins.listToAttrs (map (d: {
    name = d.name;
    value = d.ips;
  }) (builtins.filter (d: builtins.length d.ips > 1) cfg.deviceRules));

  stripProto = p: builtins.replaceStrings ["tcp:" "udp:" "icmp:"] ["" "" ""] p;
  stripColon = s: builtins.replaceStrings [":" "." "/"] ["-" "-" "-"] s;
  # A native-test destination must be a CONCRETE single port: the validator rejects a
  # range as a test destination ("address baumit-j3011:8080-8090: invalid port" probed
  # 2026-12-08) even though the SAME range is legal in a GRANT ip. So a `proto:lo-hi`
  # contributes its two ENDPOINTS to tests; a single port passes through. Grants keep the
  # full range - only the assertions pin endpoints, which is exactly the documented
  # "representative concrete ports" discipline.
  concretePorts = dports:
    builtins.concatMap (p: let
      m = builtins.match "(tcp|udp|icmp):([0-9]+)(-([0-9]+))?" p;
    in
      if m == null || builtins.elemAt m 3 == null
      then [p]
      else [
        "${builtins.head m}:${builtins.elemAt m 1}"
        "${builtins.head m}:${builtins.elemAt m 3}"
      ])
    dports;
  firstPort = dports: stripProto (builtins.head (concretePorts dports));
  # concrete `proto:port` (no `*`), which the generated deny/accept tests need
  allConcretePorts = dports:
    dports != [] && builtins.all (p: builtins.match "(tcp|udp|icmp):[0-9]{1,5}(-[0-9]{1,5})?" p != null) dports;
  sshPortsOf = v:
    if v.sshPorts != []
    then v.sshPorts
    else [22];

  # Positive + negative assertions for the whitelist. The deny tests are the part a
  # whitelist always forgets: they are what makes "leaf" and "server" a guarantee
  # Tailscale itself re-checks on every future change, console included.
  # Test src/dst must be CONCRETE (see the serverMesh note), hence alias-pairwise.
  deviceChecks = builtins.listToAttrs (concatLists (map (
      d:
        if d.role == "management"
        then
          map (v: {
            name = "mgmt-${d.name}-reaches-${v.name}-ssh";
            value = {
              doc = "Management (auto): ${d.name} reaches ${v.name}'s ssh - the role means admin reach to every server.";
              src = d.name;
              proto = "tcp";
              accept = map (pt: "${v.name}:${toString pt}") (sshPortsOf v);
            };
          })
          meshMembers
        else
          # an inbound device: leaf pins + its explicit denyTargets
          ([
              {
                # the leaf starts nothing - no ssh out to any server or management device
                name = "inbound-${d.name}-leaf-no-outbound";
                value = {
                  doc = "Inbound-only (auto): ${d.name} starts NO connection to any server or management device - leaf, never a pivot.";
                  src = d.name;
                  proto = "tcp";
                  deny = map (v: "${v.name}:22") meshMembers ++ map (m: "${m.name}:22") mgmtPeers;
                };
              }
            ]
            ++ lib.optionals (!cfg.serverMesh.strictEgress && memberTestSrcs != []) [
              {
                # loose posture only: members reach the leaf (under strict egress an ordinary
                # member has no grant - an accept test would fail, which is the point)
                name = "inbound-${d.name}-reachable";
                value = {
                  doc = "Inbound-only (auto): an ordinary member (representative src ${memberTestSrc}) reaches ${d.name}'s first service port (${firstPort d.dports}).";
                  src = memberTestSrc;
                  proto = "tcp";
                  accept = ["${d.name}:${firstPort d.dports}"];
                };
              }
            ]
            ++ map (t: {
              name = "inbound-${d.name}-deny-${stripColon t}";
              value = {
                doc = "Inbound-only (auto): ${d.name} must never reach ${t} (declared denyTarget - e.g. the lab robots behind a subnet router).";
                src = d.name;
                proto = "tcp";
                deny = [t];
              };
            })
            d.denyTargets
            ++ lib.optionals (d.icmpReach && managementDeviceNames != []) [
              {
                name = "inbound-${d.name}-icmp-probe";
                value = {
                  doc = "Inbound-only (auto): management may still ping ${d.name} - diagnostics on industrial gear must stay possible.";
                  src = builtins.head managementDeviceNames;
                  proto = "icmp";
                  accept = ["${d.name}:0"];
                };
              }
            ]
            # pin the inbound grant: each management device reaches the leaf's ports (a
            # console edit cannot silently cut admin access to the device)
            ++ lib.optionals (managementDeviceNames != []) (
              map (m: {
                name = "inbound-${d.name}-mgmt-reaches-${m.name}";
                value = {
                  doc = "Inbound-only (auto): management device ${m.name} reaches ${d.name}'s service ports.";
                  src = m.name;
                  proto = "tcp";
                  accept = map (pt: "${d.name}:${stripProto pt}") (concretePorts d.dports);
                };
              })
              mgmtPeers
            )
            # server isolation: each mesh server must NOT dial this LEAF device.
            # Management devices are deliberately NOT
            # pinned here - the ops back-reach (replication ports) is a real server->device
            # dial the owner's flows need; leaves have no such exception.
            ++ lib.optionals (cfg.serverMesh.enable && d.role == "inbound-only") (map (m: {
                name = "server-${m.name}-no-dial-${d.name}";
                value = {
                  doc = "Server isolation (auto): ${m.name} starts NOTHING toward ${d.name} (leaf device) - servers only talk to each other and to the replication ports of management devices.";
                  src = m.name;
                  proto = "tcp";
                  deny = map (pt: "${d.name}:${stripProto pt}") (concretePorts d.dports);
                };
              })
              meshMembers))
    )
    cfg.deviceRules));

  # split DNS for the fleet's Traefik zones (the console state dns.nix documents as manual,
  # now declarative; only PUSHED when dns.manage).
  fleetSplitDNS = builtins.listToAttrs (map (v: {
    name = v.traefikDomain;
    value = [v.ip];
  }) (builtins.filter (v: v.dnsEnable) peers));

  # ---- render ---------------------------------------------------------------------------
  # A grant must carry a non-empty `ip` OR `app` - the API validator rejects an empty one
  # ("ip and app can not both be empty", measured 2026-12-08), so `*:*` is emitted EXPLICITLY
  # (the live console policy spells it out too), never elided as an assumed default.
  renderGrant = g: let
    ip = g.ip or ["*:*"];
  in
    {
      src = g.src;
      dst = g.dst;
      ip = ip;
    }
    // optionalAttrs ((g.srcPosture or []) != []) {srcPosture = g.srcPosture;}
    // optionalAttrs ((g.via or []) != []) {via = g.via;}
    // optionalAttrs ((g.app or {}) != {}) {app = g.app;};

  renderAcl = a:
    {
      action = a.action or "accept";
      proto =
        if a.proto or null == null
        then "*"
        else a.proto;
      src = a.src;
      dst = a.dst;
    }
    // optionalAttrs ((a.srcPosture or []) != []) {srcPosture = a.srcPosture;};

  renderSsh = s:
    {
      action = s.action or "check";
      src = s.src;
      dst = s.dst;
      users = s.users;
    }
    // optionalAttrs (s.checkPeriod or null != null) {checkPeriod = s.checkPeriod;};

  # `or` defaults because generated checks are plain attrsets (only the typed ones pass
  # through the submodule); both shapes carry the same fields in practice.
  renderCheck = c:
    {
      src = c.src;
      proto = c.proto or "tcp";
    }
    // optionalAttrs ((c.srcPostureAttrs or {}) != {}) {srcPostureAttrs = c.srcPostureAttrs;}
    // optionalAttrs ((c.accept or []) != []) {accept = c.accept;}
    // optionalAttrs ((c.deny or []) != []) {deny = c.deny;};

  renderSshCheck = c:
    {
      src = c.src;
      dst = c.dst;
    }
    // optionalAttrs ((c.srcPostureAttrs or {}) != {}) {srcPostureAttrs = c.srcPostureAttrs;}
    // optionalAttrs ((c.accept or []) != []) {accept = c.accept;}
    // optionalAttrs ((c.check or []) != []) {check = c.check;}
    // optionalAttrs ((c.deny or []) != []) {deny = c.deny;};

  knownSections = [
    "acls"
    "attrConfig"
    "autoApprovers"
    "defaultSrcPosture"
    "derpMap"
    "disableIPv4"
    "externalTailnets"
    "grants"
    "groups"
    "hosts"
    "ipsets"
    "nodeAttrs"
    "oneCGNATRoute"
    "postures"
    "randomizeClientPort"
    "ssh"
    "sshTests"
    "tagOwners"
    "tests"
  ];

  # The authority's typed view; shared by both config blocks.
  # NB: lib.optionals (plural) - `optional` would wrap the whole list as ONE element.
  # defaultGrants=false (hp since 2026-12-08's explicit whitelist) drops the legacy
  # member-reachability grants and their acceptance tests; aliases, audience machinery,
  # the overreach deny-controls and split-DNS stay regardless.
  grantsFinal =
    lib.optionals (cfg.fleet.enable && cfg.fleet.defaultGrants) (roleGrants ++ peerGrants)
    ++ lib.optionals cfg.fleet.enable audienceGrants
    # the whitelist model (independent of defaultGrants; it is the alternative to it)
    ++ meshGrants
    ++ inboundGrants
    ++ managementGrants
    ++ managementBackReachGrants
    ++ cfg.grants;
  checksFinal =
    (optionalAttrs (cfg.fleet.enable && cfg.fleet.defaultGrants) peerAcceptChecks)
    // (optionalAttrs cfg.fleet.enable peerDenyChecks)
    // (optionalAttrs cfg.fleet.enable audienceChecks)
    // (optionalAttrs cfg.serverMesh.enable meshChecks)
    // deviceChecks
    // cfg.checks;
  sshChecksFinal = cfg.sshChecks;

  peerServiceNames = h: (nixosConfigurations.${h}.config.MODULES.networking.traefik.services or {});
in {
  options = {
    MODULES.networking.tailscalePolicy = {
      enable = mkEnableOption "declarative Tailscale tailnet policy (grants, tests) generated from the NixOS fleet config";

      tailnet = mkOption {
        type = types.str;
        default = tsCfg.tailnetDnsName;
        defaultText = literalExpression "config.MODULES.networking.tailscale.tailnetDnsName";
        description = ''
          Tailnet identifier for Cloud API paths - the full MagicDNS domain
          (`tail546fb.ts.net`), which is what `GET /api/v2/tailnet/{tailnet}/acl`
          accepts (measured 2026-12-08: the first-label form `tail546fb` answers 404
          "tailnet not found"; the tool URL-encodes whatever is set here).
        '';
      };

      authority = mkOption {
        type = types.str;
        default = "";
        description = "Host name whose config is the SINGLE writer of the tailnet policy file.";
      };

      fleet = {
        enable = mkEnableOption "the fleet-derived baseline: peer host aliases, audience machinery, split-DNS zones, role tagOwners and the pre-2026-12-08 member-reachability grants+tests";
        defaultGrants = mkOption {
          type = types.bool;
          default = true;
          description = ''
            The legacy permissive posture: every tailnet member may reach every peer's
            ssh/traefik/dns (plus the role-tag twin grants and their acceptance tests).
            Kept as the default for hosts that want it; the policy authority (hp) sets
            this FALSE since 2026-12-08 - the fleet moved to an explicit whitelist
            (operators group, server mesh, device inbound rules) with deny-assertions
            locking the boundaries in.
          '';
        };
      };

      groups = mkOption {
        type = types.attrsOf (types.listOf types.str);
        default = {};
        example = {operators = ["akos@example.com"];};
        description = "Named groups. Independent contributions concatenate, then dedupe+sort.";
      };

      tagOwners = mkOption {
        type = types.attrsOf (types.listOf types.str);
        default = {};
        example = {"tag:robot" = ["autogroup:admin"];};
        description = "Who may ASSIGN each tag at enrollment. Every tag referenced by grants/checks needs an entry here (reference check).";
      };

      hosts = mkOption {
        type = types.attrsOf types.str;
        default = {};
        example = {ultra-trainer = "100.101.102.103";};
        description = "Host/IP aliases. Peer aliases (flake name -> tailnet IP) are automatic; a typed alias colliding with a peer name is an evaluation error.";
      };

      ipsets = mkOption {
        type = types.attrsOf (types.listOf types.str);
        default = {};
        example = {servers = ["100.92.36.52" "100.83.255.5"];};
        description = ''
          Named IP sets (`ipsets` policy section), referenceable from grants as
          `ipset:<name>` (NOT from tests - native test src/dst must be concrete entities).
          The serverMesh model contributes `ipset:servers` automatically; entries here
          merge with it. Values are IPs or CIDRs.
        '';
      };

      managementGroup = mkOption {
        type = types.str;
        default = "group:operators";
        description = "Reserved: the user-group selector for operator tooling. The deviceRules model deliberately keys management on DEVICE aliases (one user owns every device here), so this option is documentation until a second human joins the tailnet.";
      };

      grants = mkOption {
        type = types.listOf grantType;
        default = [];
        description = "Grant rules (preferred over acls). `doc` is diagnostics-only and stripped before serialisation.";
      };

      # ---- the whitelist model (the 2026-12-08 security posture) -------------------------
      # With fleet.defaultGrants = false nothing is reachable that is not declared here.
      # Two shape-makers cover the fleet's roles; anything else stays plain `grants`.
      serverMesh = {
        enable = mkEnableOption ''
          a full-mesh between the named server hosts (they reach each other on everything,
          in both directions - observability pushes, replication, scrapes) while servers
          dial NOTHING outside the mesh (except the syncthing back-reach answering
          management devices). Generates: ipset `servers`, one grant per member, mesh
          ssh-accept tests, and deny tests pinning the boundary per deviceRule.
        '';
        members = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["hp" "akos01"];
          description = "Flake host names of the servers. Each must be on the tailnet (hostIP set).";
        };
        strictEgress = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Servers dial NOTHING outside the mesh - including leaf devices. Tailscale
            grants are additive and have no deny rules, so "everyone except the servers"
            cannot be expressed with `autogroup:member`: with strictEgress on, inbound
            device rules are granted to MANAGEMENT devices + their extraSources instead
            (a newly enrolled member device reaches a leaf only once it is management or
            listed). Turning it off flips leaf grants to autogroup:member and drops the
            server-no-dial pins - every device can dial every leaf, servers included.
          '';
        };
        opsPorts = mkOption {
          type = types.listOf types.str;
          default = ["tcp:22" "tcp:22000" "udp:22000"];
          example = ["tcp:22" "tcp:22000"];
          description = ''
            The ONLY ports a server may dial toward a management device - the fleet's
            dial-into-client services (syncthing pushes its share to the phone/laptop's
            BEP port; znapzend pushes the laptop replica over ssh). Kept explicit because
            "servers start no connections" and "hp keeps the phone's notes in sync" are
            otherwise contradictory. Empty list = no back-reach at all (those services
            then only work device-initiated).
          '';
        };
      };

      deviceRules = mkOption {
        type = types.listOf (types.submodule {
          options = {
            name = mkOption {
              type = types.str;
              description = "Device alias (also the policy host alias / test selector); flake peers already alias themselves, so for a fleet machine just reuse its name.";
            };
            tags = mkOption {
              type = types.listOf types.str;
              default = [];
              example = ["tag:robot"];
              description = ''
                The tags the enrolled device is DECLARED to carry (durable identity:
                grants/tests may key on the tag instead of the IP-prone alias). These feed
                the tag-drift report only - assignment itself is operational state the
                tool reconciles with `tags --apply` (needs tags.reconcile + a
                tagOwners entry owning every tag). A fleet peer's flake-level
                MODULES.networking.tailscale.tags apply too; a rule naming that peer
                overrides them.
              '';
            };
            ips = mkOption {
              type = types.nonEmptyListOf types.str;
              description = "The device's tailnet IPs (multiple -> also emitted as `ipset:<name>`).";
            };
            role = mkOption {
              type = types.enum ["management" "inbound-only"];
              description = ''
                `management`: starts connections anywhere (dports), and is fully reachable
                back from management peers + mesh servers (syncthing pushes, znapzend pulls,
                admin ssh). `inbound-only`: starts NOTHING; reachable on dports from
                members + management (+ extraSources) only. Machines with no rule at all
                reach nothing and are reached by nobody (deny-by-default).
              '';
            };
            dports = mkOption {
              type = types.listOf types.str;
              default = ["*:*"];
              example = ["tcp:502" "tcp:22"];
              description = "Inbound-only: the ports the device is reachable on (required, be specific; `*:*` is allowed but weakens the model). Management: destination-side restriction, default everything.";
            };
            extraSources = mkOption {
              type = types.listOf types.str;
              default = [];
              description = "inbound-only: additional source selectors beyond members + management (e.g. `tag:robot`).";
            };
            denyTargets = mkOption {
              type = types.listOf types.str;
              default = [];
              example = ["10.210.0.10:22"];
              description = "inbound-only: concrete destinations additionally ASSERTED unreachable from this device (lab robots behind a subnet router - routes without a grant are already denied, this makes it permanent).";
            };
            icmpReach = mkOption {
              type = types.bool;
              default = false;
              description = "inbound-only devices only: assert `group:operators` may ICMP-probe the device (port 0) - diagnostics on industrial gear must stay possible; management reach itself is a dports grant, this test only pins ping.";
            };
            doc = mkOption {
              type = types.str;
              default = "";
              description = "Why this device has this role.";
            };
          };
        });
        default = [];
        example = literalExpression ''
          [
            { name = "phone"; ips = [ "100.113.16.42" ]; role = "management"; }
            { name = "baumit-j3011"; ips = [ "100.77.76.25" ]; role = "inbound-only";
              dports = [ "tcp:502" "tcp:22" ]; denyTargets = [ "10.210.0.10:22" ]; }
          ]
        '';
        description = ''
          The tailnet whitelist per non-server device. Aliases/ipsets, grants AND the
          positive+native deny tests are generated FROM THE ROLE, so the model cannot
          drift half-written. A tagged device may switch a deviceRule to its tag by
          adding the tag to its own grant via grants - the role checks stay alias-based.
        '';
      };

      acls = mkOption {
        type = types.listOf aclType;
        default = [];
        description = "Legacy ACL rules for migrations that still need them. New access goes through grants.";
      };

      ssh = mkOption {
        type = types.listOf sshRuleType;
        default = [];
        description = "Tailscale SSH rules (OS-user authorization - additive to, not the same as, tcp:22 reachability).";
      };

      autoApprovers = {
        routes = mkOption {
          type = types.attrsOf (types.listOf types.str);
          default = {};
          example = {"10.210.0.0/24" = ["autogroup:member"];};
          description = "CIDR -> selector lists whose advertisement is auto-approved. Approving a whole tailnet/CIDR * trips the tool's review flag.";
        };
        exitNode = mkOption {
          type = types.listOf types.str;
          default = [];
          description = "Selectors whose exit-node advertisement is auto-approved.";
        };
        services = mkOption {
          type = types.attrsOf (types.listOf types.str);
          default = {};
          example = {"svc:omniroute" = ["tag:server"];};
          description = ''
            `svc:<name>` (or `tag:<service-tag>`) -> selectors whose Tailscale
            Service HOST advertisement is auto-approved (kb/1552 "Set up
            automatic approval"). The DRBD data hosts advertise the gateway
            service only while the promoter chain runs (modules/networking/
            tailscale-svc.nix); without auto-approval every failover would
            strand the service on a pending-console-approval host, defeating
            the point, so the hosts' tag owns approval for the services it
            hosts. (Added 2026-12-21 with the svc:omniroute takeover work.)
          '';
        };
      };

      postures = mkOption {
        type = types.attrsOf (types.listOf types.str);
        default = {};
        description = "Posture condition definitions referenced by srcPosture.";
      };

      nodeAttrs = mkOption {
        type = types.listOf (types.attrsOf types.raw);
        default = [];
        description = "Native nodeAttrs entries passed through verbatim.";
      };

      raw = mkOption {
        type = types.attrsOf types.raw;
        default = {};
        description = ''
          Forward-compatibility hatch: native policy sections merged VERBATIM. Keys must be
          real policy sections. Map sections (hosts/groups/tagOwners/postures/ipsets...) may
          NOT redefine a generated key (evaluation error - no silent override); list
          sections (acls/grants/ssh/tests/sshTests/nodeAttrs...) are APPENDED; scalars
          (derpMap/disableIPv4...) replace. Adoption preserves live-only sections the repo
          does not manage - the sync's plan shows them as UNMANAGED (kept), never deletes
          them.
        '';
      };

      checks = mkOption {
        type = types.attrsOf checkType;
        default = {};
        example = literalExpression ''
          {
            robot-dns-udp = {
              doc = "Robots resolve names over UDP.";
              src = "tag:robot";
              proto = "udp";
              accept = [ "hp:53" ];
            };
            robot-no-lateral = {
              doc = "A robot can never ssh any management node (absence assertion).";
              src = "tag:robot";
              proto = "tcp";
              deny = [ "hp:22" "akos01:22" ];
            };
          }
        '';
        description = ''
          Named network assertions -> native `tests`. The native schema has no name field:
          names live in the bundle's check-names.json for diagnostics, `doc` carries the
          why into plan diffs. Tailscale re-runs every test on EACH policy change (console
          included), so assertions survive manual edits. NOTE: a test whose src is a tag no
          enrolled device carries yet fails validation ("unknown src") - author robot
          checks in the same change as the enrollment.
        '';
      };

      sshChecks = mkOption {
        type = types.attrsOf sshCheckType;
        default = {};
        description = "Named Tailscale SSH assertions -> native `sshTests` (accept/check/deny OS usernames).";
      };

      sharedAudienceHosts = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["hp"];
        description = "Hosts whose Traefik listener is DELIBERATELY shared by several audience tags - the reviewed acknowledgement of a shared access boundary (see the assertion).";
      };

      reviewFlagsAllow = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["broad-grant-route-transit"];
        description = "Review flags the repo EXPLICITLY accepts (the only sanctioned bypass of the tool's blocking review checks; every entry needs a dated comment where it is set). No --skip/repo-external bypass exists.";
      };

      allowTestRemoval = mkOption {
        type = types.bool;
        default = false;
        description = "Let an apply drop native tests that exist live but not in Nix. The tool hard-blocks test removal otherwise - silently losing assertions is how safety guarantees die.";
      };

      dns = {
        manage = mkOption {
          type = types.bool;
          default = false;
          description = "Opt the console's DNS into sync. Until a reviewed adoption nothing is pushed; afterwards only fields you set are touched - unmanaged resolvers, foreign split-DNS zones and live search paths survive, and removals require explicit dns.remove entries.";
        };
        magicDNS = mkOption {
          type = types.nullOr types.bool;
          default = null;
          description = "MagicDNS preference; null = unmanaged (preserve live). Keep it on unless a specific reason exists.";
        };
        overrideLocalDNS = mkOption {
          type = types.nullOr types.bool;
          default = null;
          description = ''
            NOT MANAGEABLE (kept for declaration only): Tailscale's STABLE DNS API
            (/dns/preferences, verified against the official v2 Go client 2026-12-08)
            carries magicDNS only; overrideLocalDNS lives on the ALPHA
            /dns/configuration endpoint ("subject to change"). tailscale-sync therefore
            REFUSES to write it - flip it in the admin console if ever needed, and note
            the fleet's split-dns hosts run --accept-dns=false and would fight a
            fleet-wide enabling anyway. null (unmanaged) is the only supported value.
          '';
        };
        nameservers = mkOption {
          type = types.listOf types.str;
          default = [];
          description = "Global tailnet nameservers. Empty = unmanaged; non-empty REPLACES the live list (only under dns.manage). Prefer splitDNS for zone-scoped resolvers.";
        };
        searchPaths = mkOption {
          type = types.listOf types.str;
          default = [];
          description = "Tailnet search paths. Empty = unmanaged; non-empty replaces. FQDN setups do not need them.";
        };
        splitDNS = mkOption {
          type = types.attrsOf (types.listOf types.str);
          default = {};
          example = {"airlab" = ["100.92.36.52"];};
          description = "zone -> resolver IPs, merged per-zone into live split DNS (explicit entries win over the generated fleet zones per zone).";
        };
        remove = {
          nameservers = mkOption {
            type = types.bool;
            default = false;
            description = "Explicitly clear the global nameservers list (destructive; needs dns.manage).";
          };
          searchPaths = mkOption {
            type = types.bool;
            default = false;
            description = "Explicitly clear the tailnet search paths.";
          };
          splitDNS = mkOption {
            type = types.listOf types.str;
            default = [];
            example = ["oldzone.internal"];
            description = "Zones to explicitly DELETE from live split DNS. Zones absent from Nix but NOT named here are PRESERVED.";
          };
        };
      };

      tags = {
        reconcile = mkOption {
          type = types.bool;
          default = false;
          description = "Allow `tailscale-sync tags --apply` to rewrite device tags toward MODULES.networking.tailscale.tags. Off: tag drift is REPORTED, never silently fixed; devices keyed by stable node IDs.";
        };
        protectUnmanaged = mkOption {
          type = types.bool;
          default = true;
          description = "Refuse to touch any device carrying a tag no declared tagOwners set explains - it belongs to someone outside this repo.";
        };
      };

      apiTokenSecret = mkOption {
        type = types.str;
        default = "tailscale_api_access_token";
        description = "sops key holding the Cloud API access token (NOT a device auth key); mounted 0400 root on the authority host only.";
      };

      # ---- evaluated artifact consumed by tailscale-sync (secret-free, deterministic) ----
      policyJson = mkOption {
        type = types.attrsOf types.raw;
        internal = true;
        default = {};
        description = "The rendered policy as an attrset (pure-eval view; the byte-stable artifact is policyBundle/policy.json).";
      };

      policyBundle = mkOption {
        type = types.nullOr types.package;
        internal = true;
        default = null;
        description = "Store path with policy.json, sha256, check-names.json, dns-desired.json, meta.json (authority host only). Its build step hard-fails an empty/structure-violating candidate, so a broken policy cannot even be hashed.";
      };
    };
  };

  # Two halves: (1) the POLICY module proper - only ever enabled on the authority;
  # (2) the enrollment passthrough (tags / authKey) - self-guarded and ungated, so a
  # plain tailnet client (a future robot gateway that must NOT own the policy) still
  # gets its stable identity tags and scripted enrollment.
  config = mkMerge [
    (mkIf cfg.enable (mkMerge [
      # ---- schema/reference assertions (enabled host == authority) -------------------------
      {
        assertions =
          [
            {
              assertion = cfg.authority == configName;
              message = ''
                tailscalePolicy is enabled on ${configName} but authority = "${cfg.authority}".
                The policy file is replaced wholesale: only the authority may enable it. Other
                hosts contribute values through the flake inventory, which the authority reads.
              '';
            }
            {
              assertion = tsCfg.enable;
              message = "tailscalePolicy requires MODULES.networking.tailscale.enable.";
            }
            {
              assertion = cfg.tailnet != "";
              message = "tailscalePolicy.tailnet must name the tailnet (every API path embeds it).";
            }
            {
              assertion = config.MODULES.security.sops.enable or false;
              message = "tailscalePolicy authority needs MODULES.security.sops.enable - the API token is a sops secret.";
            }
            {
              assertion = cfg.dns.overrideLocalDNS == null;
              message = "tailscalePolicy.dns.overrideLocalDNS is set, but the STABLE tailnet DNS API cannot write it (alpha endpoint only) - unset it and manage the switch in the admin console (see the option description).";
            }
          ]
          ++ mapAttrsToList (tag: _: {
            assertion = builtins.match mTag tag != null;
            message = "tailscalePolicy.tagOwners key \"${tag}\" is not a tag (tag:<name>).";
          })
          cfg.tagOwners
          ++ mapAttrsToList (name: _: {
            assertion = builtins.match mGroup name != null;
            message = "tailscalePolicy.groups key \"${name}\" must be group:<name>.";
          })
          cfg.groups
          ++ mapAttrsToList (name: _: {
            assertion = builtins.match mAlias name != null;
            message = "tailscalePolicy.hosts alias \"${name}\" is invalid (lowercase letters/digits/hyphens).";
          })
          cfg.hosts
          ++ mapAttrsToList (_: ip: {
            assertion = isIP ip || isCIDR ip;
            message = "tailscalePolicy.hosts: \"${ip}\" is neither an IP nor a CIDR.";
          })
          cfg.hosts
          ++ mapAttrsToList (section: _: {
            assertion = builtins.elem section knownSections;
            message = "tailscalePolicy.raw.${section} is not a policy section. Known: ${concatStringsSep ", " knownSections}.";
          })
          cfg.raw
          ++ mapAttrsToList (zone: rs: {
            assertion = rs != [] && builtins.all isIP rs;
            message = "tailscalePolicy.dns.splitDNS.${zone}: resolvers must be a non-empty list of IPs.";
          })
          cfg.dns.splitDNS
          ++ mapAttrsToList (z: _: {
            assertion = isDomain z;
            message = "tailscalePolicy.dns.splitDNS key \"${z}\" is not a valid domain.";
          })
          cfg.dns.splitDNS
          ++ map (ns: {
            assertion = isIP ns;
            message = "tailscalePolicy.dns.nameservers: \"${ns}\" is not an IP.";
          })
          cfg.dns.nameservers
          ++ mapAttrsToList (n: c: {
            assertion = c.accept != [] || c.deny != [];
            message = "tailscalePolicy.checks.${n} is vacuous (no accept and no deny).";
          })
          cfg.checks
          ++ mapAttrsToList (cr: _: {
            assertion = isCIDR cr;
            message = "tailscalePolicy.autoApprovers.routes key \"${cr}\" is not a CIDR.";
          })
          cfg.autoApprovers.routes;

        warnings =
          optional (cfg.authority == configName && !config.MODULES.networking.dns.splitDns.enable or false && cfg.dns.manage)
          "tailscalePolicy authority manages tailnet DNS while split-dns is off - verify the clients pointed at your dnsmasq can actually reach it.";
      }

      # ---- the authority: aggregation, render, bundle ---------------------------------------
      (mkIf (cfg.authority == configName) (let
        typedAliasClashPeer = builtins.intersectAttrs cfg.hosts peerAliasHosts;

        # device-rule aliases first, so a rule naming a fleet peer resolves; the
        # IP-agreement assertion below makes a mismatch an evaluation error rather than
        # a silent re-pointing of a peer alias.
        finalHosts = peerAliasHosts // deviceAliasHosts // cfg.hosts;
        aliasNames = builtins.attrNames finalHosts;

        ipsetNames = builtins.attrNames finalIpsets;
        finalIpsets = cfg.ipsets // meshIpset // deviceIpsets;

        fleetTagOwners = lib.genAttrs fleetRoleTags (_: tagManagers);
        audienceTagOwners = lib.genAttrs (builtins.attrNames audienceByTag) (_: tagManagers);
        finalTagOwners = lib.mapAttrs (_: owners: cstrSort owners) (fleetTagOwners // audienceTagOwners // cfg.tagOwners);
        finalTagNames = builtins.attrNames finalTagOwners;

        finalGroups = lib.mapAttrs (_: m: cstrSort m) cfg.groups;
        finalGroupNames = builtins.attrNames finalGroups;

        selectorOk = s:
          s
          == "*"
          || builtins.match mTag s != null
          || builtins.match mGroup s != null
          || builtins.match mAutogroup s != null
          || builtins.match mSvc s != null
          || builtins.match mUser s != null
          || (builtins.match mIpset s != null && builtins.elem (lib.removePrefix "ipset:" s) ipsetNames)
          || isIP s
          || isCIDR s
          || builtins.elem s aliasNames
          || builtins.elem s finalTagNames
          || builtins.elem s finalGroupNames;

        # tag declared in tagOwners? (tags a grant/test references must be assignable)
        tagDeclared = s:
          !lib.hasPrefix "tag:" s || builtins.elem s finalTagNames;

        selectorProblems = where: ss:
          builtins.filter (x: x != "") (map (
              s:
                optionalString (!selectorOk s) "${where}: dangling/invalid selector \"${s}\""
                + optionalString (selectorOk s && !tagDeclared s) "${where}: tag \"${s}\" has no tagOwners entry"
            )
            ss);

        # A native-test destination must be concrete selector + port (the validator endpoint
        # rejects wildcards and CIDRs). Error string or null.
        testDestProblem = d: let
          parsed = splitDest d;
          sel =
            if parsed == null
            then null
            else parsed.sel;
          selOk =
            sel
            != null
            && (
              builtins.match mTag sel
              != null
              || builtins.match mGroup sel != null
              || builtins.match mSvc sel != null
              || builtins.match mUser sel != null
              # NO autogroup here: a native-test destination must be concrete and the
              # validator rejects every autogroup selector ("too many colons in address"
              # for `autogroup:member:8888` - probed 2026-12-08). autogroup stays legal in
              # GRANTS (selectorOk below), which the API does accept for it.
              || (parsed.kind == "v6" && isIPv6 sel)
              || (builtins.match mAlias sel != null && (builtins.elem sel aliasNames || builtins.elem sel finalTagNames || builtins.elem sel finalGroupNames))
              || isIP sel
            );
        in
          if lib.hasInfix "/" d
          then "CIDR destination ${d}: native tests require concrete entities"
          else if lib.hasInfix "*" d
          then "wildcard destination ${d}: native tests require concrete ports and entities"
          else if parsed == null
          then "unparseable destination ${d} (want selector:port[-port]; unbracketed IPv6 with a port is ambiguous)"
          else if portRange parsed.port == null
          then "invalid port in destination ${d}"
          else if !selOk
          then "dangling/invalid selector in destination ${d}"
          # `svc:<name>` genuinely contains a colon and is NOT a bare IPv6 -
          # exempt (the python twin's check_dest resolves it via RE_SVC before
          # any colon arithmetic; the two validators must not disagree - and
          # kb/1552 documents svc: as a legal native-test destination). Found
          # 2026-12-21 when the first svc: acceptance test was added.
          else if
            parsed.kind
            == "plain"
            && lib.hasInfix ":" sel
            && !isIPv4 sel
            && builtins.match mSvc sel == null
          then "ambiguous selector (bare IPv6?) in destination ${d} - bracket it"
          else null;

        # A native-test SRC, unlike a grant src, must be a concrete user/host/tag (the
        # validator rejects `autogroup:*` as a test src - see the memberTestSrcs note
        # above). Grants keep the wide selectorOk; checks/tests use this.
        testSrcProblems = where: s:
          lib.optionals (builtins.match mAutogroup s != null) [
            "${where}: \"${s}\" is not a valid native-test src (autogroup is grant-only; use a concrete device alias, tag or user)"
          ]
          ++ lib.optionals (builtins.match mAutogroup s == null) (selectorProblems where [s]);

        checkProblems = concatLists (mapAttrsToList (
            n: c:
              testSrcProblems "checks.${n}.src" c.src
              ++ builtins.filter (x: x != "") (map (d: optionalString (testDestProblem d != null) "checks.${n}: ${testDestProblem d}") (c.accept or []))
              ++ builtins.filter (x: x != "") (map (d: optionalString (testDestProblem d != null) "checks.${n}: ${testDestProblem d}") (c.deny or []))
              # ICMP has no ports; the native syntax uses port 0 and nothing else.
              ++ builtins.filter (x: x != "") (map (
                d:
                  optionalString ((c.proto or "tcp") == "icmp" && !lib.hasSuffix ":0" d) "checks.${n}: icmp destinations must use port 0 (${d})"
              ) ((c.accept or []) ++ (c.deny or [])))
          )
          checksFinal);

        grantProblems =
          concatLists (lib.imap0 (
              i: g:
                selectorProblems "grants[${toString i}].src" g.src
                ++ selectorProblems "grants[${toString i}].dst" g.dst
                ++ builtins.filter (x: x != "") (map (ps: optionalString (!cfg.postures ? ${ps}) "grants[${toString i}]: undeclared posture \"${ps}\"") (g.srcPosture or []))
                ++ builtins.filter (x: x != "") (map (
                  ipp:
                    optionalString (ipp != "*:*" && builtins.match "(tcp|udp|icmp):([0-9]{1,5}|[*])(-([0-9]{1,5}))?" ipp == null)
                    "grants[${toString i}].ip: bad permission \"${ipp}\""
                ) (g.ip or ["*:*"]))
            )
            grantsFinal)
          ++ concatLists (lib.imap0 (
              i: a:
                selectorProblems "acls[${toString i}].src" a.src
                ++ builtins.filter (x: x != "") (map (
                    d: let
                      m = builtins.match "(.+):([0-9]+(-[0-9]+)?)" d;
                      sel =
                        if m == null
                        then d
                        else builtins.head m;
                    in
                      optionalString (!selectorOk sel) "acls[${toString i}].dst: dangling selector in \"${d}\""
                  )
                  a.dst)
            )
            cfg.acls)
          ++ concatLists (lib.imap0 (
              i: s:
                selectorProblems "ssh[${toString i}].src" s.src
                ++ selectorProblems "ssh[${toString i}].dst" s.dst
            )
            cfg.ssh)
          ++ concatLists (mapAttrsToList (
              n: c:
                selectorProblems "sshChecks.${n}.src" [c.src]
                ++ selectorProblems "sshChecks.${n}.dst" c.dst
            )
            sshChecksFinal);

        renderedGrants = map renderGrant grantsFinal;
        renderedAcls = map renderAcl cfg.acls;
        renderedSsh = map renderSsh cfg.ssh;
        renderedTests = sortRecords (map renderCheck (builtins.attrValues checksFinal));
        renderedSshTests = sortRecords (map renderSshCheck (builtins.attrValues sshChecksFinal));

        # Diagnostic name map: every rendered test (canonical JSON) -> local name + doc.
        checkNamePairs =
          map (n: {
            name = n;
            doc = checksFinal.${n}.doc;
            test = renderCheck checksFinal.${n};
          }) (builtins.attrNames checksFinal)
          ++ map (n: {
            name = n;
            doc = sshChecksFinal.${n}.doc;
            test = renderSshCheck sshChecksFinal.${n};
          }) (builtins.attrNames sshChecksFinal);

        # shared-listener audience honesty: hosts carrying 2+ audience tags on one IP:443
        # need per-router forwardAuth OR the explicit acknowledgement (assertion below).
        audienceHostTags = lib.foldl' (
          acc: v:
            acc
            // {
              "${v.name}" = acc."${v.name}" or [] ++ unique (builtins.attrValues v.audiences);
            }
        ) {} (builtins.filter (v: v.audiences != {}) peers);

        # an audience key must name a real service on that host's own Traefik.
        audienceBadRefs = builtins.filter (x: x != "") (concatLists (map (
            v:
              mapAttrsToList (
                svc: tag:
                  optionalString (! (peerServiceNames v.name ? ${svc}))
                  "traefik.privateAudience on ${v.name}: service \"${svc}\" (audience ${tag}) is not in its MODULES.networking.traefik.services"
              )
              v.audiences
          )
          peers));

        dnsSplitFinal = (optionalAttrs cfg.fleet.enable fleetSplitDNS) // cfg.dns.splitDNS;

        # ---- the native policy object ----------------------------------------------------------
        policyBase =
          {
            groups = finalGroups;
            hosts = finalHosts;
            tagOwners = finalTagOwners;
            grants = renderedGrants;
          }
          // optionalAttrs (finalIpsets != {}) {
            # The native file requires the ipset KEYS themselves to carry the `ipset:`
            # prefix (measured against acl/validate 2026-12-08: a bare `servers` key ->
            # "ipsets[\"servers\"]: name must begin with \"ipset:\""). Internal option
            # names stay bare; only the rendered section is prefixed.
            ipsets = lib.mapAttrs' (n: v: lib.nameValuePair ("ipset:" + n) v) finalIpsets;
          }
          // optionalAttrs (renderedAcls != []) {acls = renderedAcls;}
          // optionalAttrs (renderedSsh != []) {ssh = renderedSsh;}
          // optionalAttrs (renderedTests != []) {tests = renderedTests;}
          // optionalAttrs (renderedSshTests != []) {sshTests = renderedSshTests;}
          // optionalAttrs (cfg.postures != {}) {postures = cfg.postures;}
          // optionalAttrs (cfg.nodeAttrs != []) {nodeAttrs = cfg.nodeAttrs;}
          // optionalAttrs (cfg.autoApprovers.routes != {} || cfg.autoApprovers.exitNode != [] || cfg.autoApprovers.services != {}) {
            autoApprovers =
              {}
              // optionalAttrs (cfg.autoApprovers.routes != {}) {routes = cfg.autoApprovers.routes;}
              // optionalAttrs (cfg.autoApprovers.exitNode != []) {exitNode = cfg.autoApprovers.exitNode;}
              // optionalAttrs (cfg.autoApprovers.services != {}) {services = cfg.autoApprovers.services;};
          };

        mapSections = ["attrConfig" "externalTailnets" "groups" "hosts" "ipsets" "postures" "tagOwners"];
        listSections = ["acls" "grants" "nodeAttrs" "ssh" "sshTests" "tests"];

        rawMapClashEntries = concatLists (mapAttrsToList (
            section: v:
              optional (builtins.elem section mapSections && builtins.isAttrs v) (
                map (kk: "${section}.${kk}") (builtins.attrNames (builtins.intersectAttrs (policyBase.${section} or {}) v))
              )
          )
          cfg.raw);
        rawMapClash = builtins.concatStringsSep ", " (builtins.concatLists rawMapClashEntries);

        policyMerged =
          policyBase
          // lib.mapAttrs (
            section: v:
              if builtins.elem section listSections
              then (policyBase.${section} or []) ++ v
              else if builtins.elem section mapSections
              then (policyBase.${section} or {}) // v
              else v
          )
          cfg.raw;

        # tests/sshTests: dedupe + canonical sort (attrOf names are unique; `raw` may duplicate).
        policyFinal =
          policyMerged
          // optionalAttrs (policyMerged ? tests) {tests = sortRecords policyMerged.tests;}
          // optionalAttrs (policyMerged ? sshTests) {sshTests = sortRecords policyMerged.sshTests;};

        policyJson = builtins.toJSON policyFinal;
        checkNamesJson = builtins.toJSON (builtins.sort (a: b: a.name < b.name) checkNamePairs);
        dnsDesiredJson = builtins.toJSON {
          inherit (cfg.dns) manage magicDNS overrideLocalDNS nameservers searchPaths remove;
          splitDNS = dnsSplitFinal;
        };
        metaJson = builtins.toJSON {
          tailnet = cfg.tailnet;
          authority = cfg.authority;
          renderedBy = configName;
          # the REAL sops mount path (sops-nix owns the layout; don't hand-build it)
          apiTokenPath = config.sops.secrets.${cfg.apiTokenSecret}.path;
          tagsByHost = tagsByHost;
          tagOwners = finalTagOwners;
          allowTestRemoval = cfg.allowTestRemoval;
          tagsReconcile = cfg.tags.reconcile;
          tagsProtectUnmanaged = cfg.tags.protectUnmanaged;
          reviewFlagsAllow = cfg.reviewFlagsAllow;
          # sections this repo does NOT render - the sync preserves them verbatim from live.
          unmanagedSections = builtins.filter (s: ! policyFinal ? ${s}) knownSections;
        };

        # One derivation: bytes + hash + side files built TOGETHER, so the hash can never
        # describe different bytes than the ones applied. The jq guards are offline,
        # fail-closed pre-checks: a violating candidate cannot even be hashed/built, hence
        # cannot reach the mutation endpoint. (No live network at build; deterministic.)
        # NB: the attr carrying metaJson is NOT named `meta` - runCommand reserves that
        # name for package metadata and silently drops it from the build env.
        bundle =
          pkgs.runCommand "tailscale-policy-bundle" {
            nativeBuildInputs = [pkgs.jq];
            passAsFile = ["policy" "checkNames" "dnsDesired" "bundleMeta"];
            policy = policyJson;
            checkNames = checkNamesJson;
            dnsDesired = dnsDesiredJson;
            bundleMeta = metaJson;
          } ''
            set -eu
            jq -e 'type == "object"' "$policyPath" >/dev/null
            # not an accidental near-empty policy (guarding "never deploy a partial policy")
            jq -e 'keys | length >= 4' "$policyPath" >/dev/null
            jq -e '.tagOwners | type == "object" and (keys | length > 0)' "$policyPath" >/dev/null
            jq -e '((.grants // []) | type == "array" and (length > 0)) or ((.acls // []) | type == "array" and (length > 0))' "$policyPath" >/dev/null
            # a policy without a single test is never shipped
            jq -e '((.tests // []) + (.sshTests // [])) | length > 0' "$policyPath" >/dev/null
            jq -e '.hosts | type == "object"' "$policyPath" >/dev/null
            jq -e 'all(.tests[]?; has("src"))' "$policyPath" >/dev/null
            mkdir -p "$out"
            install -m 0644 "$policyPath" "$out/policy.json"
            install -m 0644 "$checkNamesPath" "$out/check-names.json"
            install -m 0644 "$dnsDesiredPath" "$out/dns-desired.json"
            install -m 0644 "$bundleMetaPath" "$out/meta.json"
            sha256sum "$out/policy.json" | cut -d" " -f1 > "$out/sha256"
          '';
      in {
        assertions =
          [
            {
              assertion = typedAliasClashPeer == {};
              message = "tailscalePolicy.hosts redefines fleet peer alias(es): ${concatStringsSep ", " (builtins.attrNames typedAliasClashPeer)} - rename the alias.";
            }
            {
              assertion = rawMapClash == "";
              message = "tailscalePolicy.raw redefines generated map-section key(s): ${rawMapClash} - raw may not silently override typed declarations.";
            }
            {
              assertion = (policyFinal.tests or []) == unique (policyFinal.tests or []);
              message = "tailscalePolicy renders duplicate native tests (raw duplicates a typed check?).";
            }
            {
              assertion = audienceBadRefs == [];
              message = "traefik.privateAudience references unknown service(s): ${concatStringsSep "; " audienceBadRefs}";
            }
            {
              assertion = builtins.filter (h: builtins.length (unique audienceHostTags.${h} or []) > 1 && !builtins.elem h cfg.sharedAudienceHosts) (builtins.attrNames audienceHostTags) == [];
              message = let
                offenders = lib.filterAttrs (_: tags: builtins.length (unique tags) > 1) audienceHostTags;
              in ''
                Traefik host(s) ${concatStringsSep ", " (builtins.attrNames offenders)} carry services for multiple audience tags on ONE shared listener (same tailnet IP, same 443). A Tailscale grant cannot separate HTTP hostnames on one IP:port - any device allowed to the listener can REQUEST every hostname it serves (a forged Host/SNI reaches Traefik; only middleware can refuse it). Either isolate audiences on separate hosts/ports, attach per-router forwardAuth (application identity), or acknowledge the shared boundary: MODULES.networking.tailscalePolicy.sharedAudienceHosts = [ ${concatMapStringsSep " " (h: "\"${h}\"") (builtins.attrNames offenders)} ].
              '';
            }
            {
              # recovery-path guard: the fleet baseline always tests members->ssh for every
              # ssh-serving peer; an authority that DISABLES fleet must carry its own
              # acceptance checks instead.
              assertion = cfg.fleet.enable || builtins.any (c: c.accept != []) (builtins.attrValues cfg.checks);
              message = "tailscalePolicy.fleet.enable = false drops the generated recovery checks - declare explicit acceptance checks (members -> peers' ssh/DNS/https) before disabling the fleet baseline.";
            }
            # ---- whitelist-model shape checks -------------------------------------------------
            {
              # a typo'd mesh member would silently drop a server from every grant/test pair
              assertion = cfg.serverMesh.members == map (v: v.name) meshMembers;
              message = "tailscalePolicy.serverMesh.members contains a host that is not an on-tailnet peer of this authority: declared ${builtins.toJSON cfg.serverMesh.members}, resolved ${builtins.toJSON (map (v: v.name) meshMembers)}. Every member needs tailscale.enable + hostIP.";
            }
            {
              # inbound-only without concrete service ports is untestable AND un-pin-able
              assertion = builtins.all (d: ! (d.role == "inbound-only") || (d.dports != [] && allConcretePorts d.dports)) cfg.deviceRules;
              message = "every deviceRules entry with role = \"inbound-only\" needs concrete dports (`tcp:PORT`/`udp:PORT`, no `*:*` / `proto:*`): the generated tests and the strict-egress grant both need a real port to pin.";
            }
            {
              assertion = builtins.all (d: builtins.all (ip: isIP ip || isCIDR ip) d.ips) cfg.deviceRules;
              message = "every deviceRules entry needs valid IP/CIDR `ips`.";
            }
            {
              # an inbound device naming a fleet peer (role=management hosts too): alias reuse
              # is allowed only when the rule agrees with the inventory IP - else a peer's
              # alias would silently re-point.
              assertion =
                builtins.all (
                  d: let
                    peer = builtins.filter (v: v.name == d.name) peers;
                  in
                    peer == [] || builtins.elem (builtins.head peer).ip d.ips
                )
                cfg.deviceRules;
              message = builtins.concatStringsSep "; " (map (
                  d: let
                    peer = builtins.filter (v: v.name == d.name) peers;
                  in
                    optionalString (peer != [] && !builtins.elem (builtins.head peer).ip d.ips)
                    "deviceRules.${d.name}.ips ${builtins.toJSON d.ips} disagrees with the fleet inventory IP ${(builtins.head peer).ip}"
                )
                cfg.deviceRules);
            }
            {
              # management is only ever granted via explicit device rules; if strictEgress is on
              # and there are zero management devices, leaves are reachable by nobody - almost
              # certainly a mistake, so require an explicit acknowledgement.
              assertion = !cfg.serverMesh.strictEgress || managementDeviceNames != [] || cfg.deviceRules == [];
              message = "serverMesh.strictEgress = true with no role = \"management\" deviceRules: the inbound devices would be reachable from nobody (servers are pinned to the mesh). Declare a management device or set strictEgress = false.";
            }
            {
              assertion = builtins.all (k: builtins.all (ip: isIP ip || isCIDR ip) cfg.ipsets.${k}) (builtins.attrNames cfg.ipsets);
              message = "tailscalePolicy.ipsets entries must be lists of IPs/CIDRs.";
            }
          ]
          ++ map (msg: {
            assertion = false;
            message = "tailscalePolicy: ${msg}";
          }) (checkProblems ++ grantProblems);

        MODULES.networking.tailscalePolicy.policyBundle = bundle;
        MODULES.networking.tailscalePolicy.policyJson = policyFinal;

        # The writer identity: sops mounts the token 0400 root on the authority ONLY; the
        # tool (run via sudo) opens the file itself - the token never enters Nix, argv or
        # any rendered artifact.
        sops.secrets.${cfg.apiTokenSecret} = {
          owner = "root";
          group = "root";
          mode = "0400";
        };

        environment.systemPackages = [(pkgs.callPackage ../../packages/tailscale-sync.nix {})];
      }))
    ]))

    # ---- enrollment passthrough (any tailnet host; the CLIENT half) ------------------------
    # tags -> --advertise-tags. Honest scope: tailscaled honors advertise-tags at
    # enrollment (auth-key `tailscale up`); a node ALREADY enrolled keeps its server-side
    # tags across normal rebuilds and `tailscale set` cannot add tags without a full re-up.
    # So: declarative for NEW enrollments, REPORTED (tailscale-sync tags) for the rest,
    # reconciled only by the explicit `tags --apply` (node-ID keyed, unmanaged tags
    # protected). No forced re-auth, no state deletion, node identity preserved.
    (mkIf (tsCfg.tags != []) {
      services.tailscale.extraUpFlags = ["--advertise-tags=${concatMapStringsSep "," (t: t) tsCfg.tags}"];
    })
    # authKeyFile enrollment: a dedicated enrollment tag + a scoped (ideally ephemeral,
    # preapproved, tag-restricted) preauth key in sops. The enrollment key is NOT the API
    # token - robots never receive a policy-writing credential. nixpkgs 26.11's module
    # runs `tailscale up` automatically (tailscaled-autoconnect) only when authKeyFile is
    # set; state survives rebuilds, so the key is used once at first boot, never again.
    (mkIf (tsCfg.authKeySecret != null) {
      sops.secrets.${tsCfg.authKeySecret} = {
        owner = "root";
        group = "root";
        mode = "0400";
      };
      services.tailscale.authKeyFile = config.sops.secrets.${tsCfg.authKeySecret}.path;
      assertions = [
        {
          assertion = tsCfg.tags != [];
          message = "tailscale authKeySecret enrollment requires MODULES.networking.tailscale.tags: enroll scoped devices under scoped tags, never an untagged key.";
        }
      ];
    })
  ];
}
