# Service-HA storage prerequisites (plan step 2): the shared DRBD 9
# resource renderer + cluster inventory gate, consumed by BOTH the x86
# data hosts (auto-imported: every file under modules/ lands in the fleet
# module list) and the aarch64 witness images (hosts/witnesses/pi.nix
# imports this file explicitly).
#
# Disabled by default: `enable` ships false everywhere. Flipping it is the
# separately authorized act, and fail-closed assertions block activation
# until the ACTIVE cluster members all carry distinct tailnet CGNAT IPv4s
# (100.64.0.0/10). Membership is explicit per member in
# hosts/ha-inventory.nix (`active`): an active member with a missing or
# invalid address fails enablement - selected peers are never silently
# dropped - while a reserved-inactive one is excluded from the rendered
# mesh entirely (no inactive member remains as of 2026-12-21: pi3 joined
# with its address recorded).
#
# The version pair (LINBIT driver 9.3.4 built against each host's own
# kernel + drbd-utils 9.34.0) is INSTALLED for cluster members while
# disabled - same posture the witness images take, so enabling is a config
# flip, never a closure change. Installed means exactly that: the .ko is
# on disk, never in boot.kernelModules, no drbdadm unit, no listener, no
# firewall rule, until enable AND the inventory gate are both true.
#
# Host-specific values (which box is preferred/standby, actual tailnet
# IPs, witness enrollment records) live in hosts/ha-inventory.nix; this
# module reads them but hardcodes no host name.
{
  config,
  lib,
  options,
  pkgs,
  nixosConfigurations ? {},
  configName ? "",
  ...
}: let
  cfg = config.MODULES.system.serviceHa;

  inventory = import ../../hosts/ha-inventory.nix {inherit nixosConfigurations;};

  # Resources this host takes over (RUNBOOK §10 cutover; empty until then,
  # which is what keeps the whole step-3 machinery inert this round).
  managedResources = lib.attrNames (lib.filterAttrs (_: v: v) cfg.manage);

  # The promoter placement: the SAME generator behind `nix build
  # .#ha-placement` (imported, not duplicated - unit names and policies
  # can never drift between the audit artifact and the live config).
  placement = import ../../hosts/ha-placement.nix {inherit pkgs;};
  placementFarm = placement.farm;

  # True when THIS host is the non-preferred (dormant) partner of resource
  # r in the placement table: listed in preferred-nodes but not first. The
  # preferred head may run the app outside the promoter's start (activation
  # quirks like a sops restartTriggers hit must reach it there unchanged);
  # the dormant side gets the belt-and-braces mount condition (app unit map
  # below). A host absent from the table entirely is never "dormant partner".
  dormantPartnerOf = r: let
    prefs = placement.preferredNodes.${r} or [];
  in
    builtins.elem configName prefs && builtins.head prefs != configName;

  # drbd-reactor main config: snippets dir narrowed to the managed
  # resources only (unmanaged resources must never be auto-started);
  # drift-monitoring off - the snippets are immutable store paths.
  reactorSnippets = pkgs.linkFarm "drbd-reactor-managed" (
    map (r: {
      name = "${r}.toml";
      path = "${placementFarm}/${r}.toml";
    })
    managedResources
  );
  # NO log file: upstream opens `file` with File::open, and NixOS' /dev/log
  # is a socket - the open fails ENXIO ("No such device or address") and the
  # daemon dies at startup (measured in the VM rehearsal, 2026-12-21). The
  # default sink is stderr, which systemd already pipes into the journal.
  reactorMainConfig = (pkgs.formats.toml {}).generate "drbd-reactor.toml" {
    snippets = toString reactorSnippets;
    snippets-monitoring-interval = 0;
  };

  # name -> { nodeId, role, active, ip }: witness IPs are the per-host
  # option OVERLAID on the inventory (entry present overrides, missing
  # falls back to the recorded inventory value, including its null).
  # membersOverride is an internal test seam (tests/service-ha-inventory)
  # to evaluate a future topology (e.g. pi3 activated) without editing the
  # inventory; production never sets it.
  members =
    if cfg.membersOverride != null
    then cfg.membersOverride
    else
      lib.mapAttrs (
        name: m:
          m
          // {
            ip =
              if m.role == "witness"
              then cfg.witnesses.${name} or m.ip
              else m.ip;
          }
      )
      inventory.members;

  # Exact tailnet-IPv4 validator: 100.64.0.0/10 - first octet 100, second
  # 64..127, last two 0..255 with no leading zeros. DRBD replication
  # addresses may only ever be tailnet addresses (plan step 2 binding).
  # [.] (bracketed, literal in every regex flavour) rather than \.: the
  # escape is eaten by the Nix string layer in this tree's Nix, so a bare .
  # would let 100x77x244x21 through.
  isTailnetIpv4 = s:
    builtins.match "100[.](6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])[.](25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])[.](25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"
    s
    != null;

  # ACTIVE topology: only active members render into resources, count for
  # peer sets, or are required by the gate. The 4-node minimum (2 data +
  # 2 diskless witnesses) keeps `quorum majority` meaningful in DRBD's own
  # sense (RUNBOOK §4.4): diskful voters and diskless tiebreakers are
  # counted separately - both diskful peers up is quorate on its own, and
  # after losing one diskful peer the survivor RETAINS quorum only with the
  # majority of tiebreakers on its side (2 of the 3 in the live mesh since
  # pi3 joined 2026-12-21; both, in the earlier 2-witness mesh) and only
  # if it was previously quorate. A lone data host without tiebreaker
  # majority can never win authority.
  activeMembers = lib.filterAttrs (_: m: m.active) members;
  dataMembers = lib.filterAttrs (_: m: m.role == "data") activeMembers;
  activeWitnesses = lib.filterAttrs (_: m: m.role == "witness") activeMembers;

  # IP checks live in VALUE position only (assertions, renderedConfig,
  # exposed gate): forcing them from a module-level mkIf condition would
  # force nixosConfigurations.<self>.config.<...> - the full checked-
  # config wrapper of this very eval - while the module system is still
  # evaluating conditions: infinite recursion the moment enable=true on a
  # data host. Names/ids/roles/active are inventory literals, safe in
  # conditions; the ip fields are lazy attrset values, safe in defaults.
  memberIps = map (m: m.ip) (lib.attrValues activeMembers);
  knownIps = lib.filter (ip: ip != null) memberIps;
  allIpsKnown = memberIps != [] && knownIps == memberIps;
  allIpsTailnet = allIpsKnown && lib.all isTailnetIpv4 knownIps;
  allIpsDistinct = allIpsKnown && (lib.length (lib.unique knownIps) == builtins.length knownIps);
  ipGate = allIpsKnown && allIpsTailnet && allIpsDistinct;
  nodeIds = map (m: m.nodeId) (lib.attrValues members);
  # 0..4 by doctrine across the FULL inventory (ids are reserved even for
  # inactive members); distinctness guards a copy-paste of the id map.
  nodeIdsDoctrine =
    lib.sort (a: b: a < b) nodeIds
    == [
      0
      1
      2
      3
      4
    ];
  dataPairIsDeclared =
    lib.sort (a: b: a < b) (lib.attrNames dataMembers)
    == lib.sort (a: b: a < b) [cfg.preferredHost cfg.standbyHost]
    && cfg.preferredHost != cfg.standbyHost;
  # The two data nodes AND at least two active witnesses are required (the
  # floor, not the shape: the live mesh carries all three since 2026-12-21,
  # and the floor keeps the gate green through a deliberate de-activation).
  topologySized = dataPairIsDeclared && (lib.length (lib.attrNames activeWitnesses) >= 2);

  # NOT config.services.tailscale.enable: reading it drags
  # networking.nftables.enable (the firewall backend default consults it,
  # and this module's witness block can set it) -> infinite recursion once
  # a data host enables the module. The option's DECLARATIONS are the
  # right fact: tailscale.nix unconditionally declares
  # services.tailscale.package, so it only exists if the tailscale module
  # is actually in the eval (witness profile and fleet profile both do;
  # anything else enabling serviceHa fails the gate).
  tailscaleModulePresent =
    (options.services.tailscale or {})
    ? package;

  # condition-safe half: inventory-structure facts only
  topologyChecks = {
    inherit
      nodeIdsDoctrine
      topologySized
      tailscaleModulePresent
      ;
    selfIsMember = activeMembers ? ${configName};
  };
  topologyGate = lib.all (x: x) (lib.attrValues topologyChecks);
  # full gate (structure + addresses): value position only
  fullChecks =
    topologyChecks
    // {
      inherit
        allIpsKnown
        allIpsTailnet
        allIpsDistinct
        ;
    };
  gatePasses = topologyGate && ipGate;

  # The one resource-text renderer for the whole cluster. drbdadm refuses
  # peers whose rendered resource text differs, so every member (data
  # hosts and witnesses import this same module) must produce
  # byte-identical config from the same facts - over the ACTIVE members
  # only. Grammar verified against the pinned drbd-utils 9.34.0 parser
  # (drbdadm dump, DRBD_DRIVER_VERSION_OVERRIDE=9.3.4). Data members
  # (node id 0/1) carry internal metadata on the reserved ZFS zvols;
  # witnesses are diskless (`disk none`, no meta-disk).
  renderResource = name: {
    minor,
    port,
    ... # volsize (zvol sizing) is a storage-side fact, not mesh text:
    # the renderer MUST stay byte-identical across a volsize bump or the
    # two data hosts would diverge their /etc/drbd.conf during a resize.
  }: let
    # Resync throughput for initial/online recovery (window GO 2026-12-21).
    # The DRBD 9.2+ default resync-rate is 250 KiB/s per volume; the omniroute
    # initial resync crawled at 111 KiB/s for ~40 h (measured hp<->akos01
    # 2026-12-21: out-of-sync 15.85 GiB, done: 0.33->3.74->0.33 % churn). The
    # 9.2 resync-speed option the task brief names does not exist in this
    # drbd-utils 9.34.0 grammar (probed live on akos01: `after { resync-speed; }`
    # and `net { resync-rate; }` are BOTH parse errors); the accepted, byte-
    # identical-across-members location is the per-data-host `disk { ... }`
    # block under the volume (see the volume-scoped form below, which
    # `drbdadm dump` round-trips clean). 100M KiB/s is well past anything the
    # tailnet + zvol disks can saturate (measured link floor is the limiter,
    # not this number) - c-plan-ahead 10 keeps the dynamic rate limiter
    # responsive, c-min-rate 5M stops it throttling to 250k when the source
    # sees app load. Witness (diskless) hosts render NO disk block, so they
    # never gain this option and the mesh text stays byte-identical.
    resyncOptions = "resync-rate 100M; c-plan-ahead 10; c-max-rate 100M; c-min-rate 5M;";
    peerBlock = hostName: m: ''
      on ${hostName} {
        node-id ${toString m.nodeId};
        volume 0 {
          device /dev/drbd${toString minor};
          disk ${
        if m.role == "data"
        then "/dev/zvol/zroot/ha/${name}"
        else "none"
      };${lib.optionalString (m.role == "data") "\n    meta-disk internal;\n    disk {\n      ${resyncOptions}\n    }"}
        }
        address ${m.ip}:${toString port};
      }'';
  in ''
    resource ${name} {
      options {
        quorum majority;
        on-no-quorum io-error;
        on-no-data-accessible io-error;
        # on-suspended-primary-outdated force-secondary (window GO
        # 2026-12-21): with on-no-quorum io-error a quorum-lost Primary
        # whose peer outran it (it becomes "outdated") would otherwise sit
        # SUSPENDED holding io-error forever - drbd-reactor logged the
        # matching WARN and LINBIT's quorum doctrine pairs force-secondary
        # with the promoter's on-quorum-loss=shutdown: demotion proceeds
        # (the promote ExecStop runs drbdadm secondary anyway), so the
        # node hands authority over instead of wedging the resource.
        on-suspended-primary-outdated force-secondary;
        auto-promote no;
      }

      startup {
        wfc-timeout 0;
        degr-wfc-timeout 0;
      }

      net {
        protocol C;
      }

    ${lib.concatMapStringsSep "\n" (h: peerBlock h activeMembers.${h}) (builtins.attrNames activeMembers)}

      connection-mesh {
        hosts ${lib.concatStringsSep " " (builtins.attrNames activeMembers)};
      }
    }
  '';

  # Peer IPs as seen from this box (self excluded): the exact allow set for
  # the replication edges - never a bare tailnet CIDR, never the LAN.
  peerIps = lib.filter (ip: ip != null) (
    map (m: m.ip) (lib.attrValues (lib.filterAttrs (n: _: n != configName) activeMembers))
  );

  # Driver+utils prerequisite: anyone in the inventory (active or reserved)
  # ships the version pair; enablement itself requires ACTIVE membership
  # (selfIsMember gate check).
  isMember = members ? ${configName};
  # Rehearsal-found defect (2026-12-21, tests/service-ha.nix): nixpkgs'
  # pkgs.drbd is configured --without-distro (pkgs/by-name/dr/drbd/package.nix),
  # so scripts/Makefile.in SKIPS its whole systemd install branch - the package
  # ships no unit files and no lib/drbd/scripts at all. The takeover chain is
  # built on those templates: drbd-reactor writes drop-ins under
  # drbd-promote@<res>.service.d/ and drbd-services@<res>.target.d/ (it only
  # creates the drop-in dirs, never the templates themselves) and upstream's
  # drbd-promote@ chains through drbd@<res>.target/.service + the
  # drbd-service-shim.sh. Without them, `systemctl start ha-vaultwarden.target`
  # dies at "Unit drbd-promote@vaultwarden.service not loaded" - the promoter
  # could never start a workload on the real hosts either. Vendored from the
  # SAME source pin (drbd-utils 9.34.0 tarball, packages/drbd-utils-units/)
  # with upstream scripts/Makefile.in's substitutions: sbindir -> the system
  # bin dir, LIBDIR -> the unit-package's lib/drbd. Templates carrying no
  # @...@ placeholder ship verbatim. Managed-data configs only; witnesses
  # never need the promoter units.
  promoterShim = let
    src = ../../packages/drbd-utils-units/drbd-service-shim.sh.in;
  in
    pkgs.runCommand "drbd-service-shim.sh" {nativeBuildInputs = [pkgs.gnused];} ''
      # NixOS has no /bin/bash: point the shebang at the real one.
      substitute ${src} $out \
        --replace-fail '@sbindir@' '/run/current-system/sw/bin' \
        --replace-fail '#!/bin/bash' '#!${pkgs.bash}/bin/bash'
      chmod +x $out
    '';
  unitsDir = ../../packages + "/drbd-utils-units";
  renderDrbdUnit = t:
    pkgs.runCommand t {nativeBuildInputs = [pkgs.gnused];} ''
      # plain --replace: upstream's scripts/Makefile.in sed applies BOTH
      # expressions to EVERY template unconditionally (some, like
      # drbd@.service, carry only @libdir@); a per-file pattern audit would
      # have to track upstream's file set - the lenient render cannot
      # silently miss a placeholder that IS present (it is substituted too).
      substitute ${unitsDir + "/${t}.in"} $out \
        --replace '@sbindir@' '/run/current-system/sw/bin' \
        --replace '@libdir@' '/run/current-system/sw/lib/drbd'
      grep -qE '@[a-z0-9_]+@' $out && { echo "drbd unit render left a template placeholder"; exit 1; } || true
    '';
  # systemd.drop-ins from here for EVERY instance of the demote-or-escalate
  # template: the reactor's own drop-in only hardcodes /usr/lib paths when
  # secondary-force is set (it is not), but keep the shim path authoritative
  # anyway by clearing+re-issuing ExecStart AFTER its name sorts last is NOT
  # possible from /etc (reactor.conf in /run sorts with /etc's files; use a
  # name beyond it). Verified in the VM test instead: with the placement as
  # shipped the reactor writes no ExecStart line here at all, so the vendored
  # template's own substituted path is authoritative - no override needed.
  # '@' (and '%') are illegal in store-path file names, so the vendored
  # files spell the template instance marker "-at" and are installed under
  # their real unit names from here.
  promoterUnitFiles =
    (map (t: {
        name = builtins.replaceStrings ["-at"] ["@"] t;
        path = renderDrbdUnit t;
      }) [
        "drbd-at.service"
        "drbd-promote-at.service"
        "drbd-demote-or-escalate-at.service"
      ])
    ++ [
      {
        name = "drbd@.target";
        path = unitsDir + "/drbd-at.target";
      }
      {
        name = "drbd-services@.target";
        path = unitsDir + "/drbd-services-at.target";
      }
    ];
  # The whole set as one systemd.packages input: units where systemd looks
  # for them, the shim where the units' absolute paths say it lives
  # (/run/current-system/sw/lib/drbd/scripts == this package's lib/drbd/
  # scripts once in the system env).
  drbdUnitsPkg = pkgs.buildEnv {
    name = "drbd-promoter-units";
    paths = [];
    postBuild = ''
      ${lib.concatMapStringsSep "\n" (u: ''
          install -Dm644 ${u.path} $out/lib/systemd/system/${u.name}
        '')
        promoterUnitFiles}
      install -Dm755 ${promoterShim} $out/lib/drbd/scripts/drbd-service-shim.sh
    '';
  };

  # service-graph exists on the fleet only; witnesses never import it, so
  # the option-existence probe keeps the edge block fleet-only without an
  # eval error on the Pi configs.
  hasServiceGraph = (options.MODULES.security.serviceGraph.allow or null) != null;

  # Upstream 6.18.60's transitional net.h declares proto_ops.bind with
  # struct sockaddr_unsized while ops->connect still takes struct sockaddr
  # (verified in the vanilla linux-6.18.60 tarball; the grafix patch does
  # not touch net.h), but DRBD 9.3.4's kernel-compat casts BOTH arguments
  # to unsized on any kernel where the type exists. Its two transport
  # ops->connect casts therefore fail -Wincompatible-pointer-types exactly
  # here (measured on 6.18.60-hardened1). 6.18.68 - the witness kernel -
  # fully reverted the annotation before connect was touched, so the Pi
  # kmods build unpatched and their derivations are NOT rewritten by this.
  # Packaging-only scoped fix: rewrite ONLY the two connect call sites to
  # "(struct sockaddr *)", the actual declared parameter type on this
  # kernel; bind sites keep their unsized cast (which bind requires here).
  # --replace-fail: if upstream text drifts, the build FAILS LOUDLY rather
  # than silently shipping a stale or half-patched module. Cocci's compat
  # pass only ever rewrites sockaddr_unsized occurrences (never plain
  # sockaddr -> unsized), so it cannot revert these two lines; the bind
  # rewrites it performs on unsized-absent kernels are untouched.
  # Gate: exact kernel whose build is known-broken; the next hardened bump
  # either needs no fix (upstream reverted, like 6.18.68) or fails loudly.
  drbdKernelModule = let
    kmodDirVersion = config.boot.kernelPackages.kernel.modDirVersion;
  in
    if kmodDirVersion == "6.18.60-hardened1"
    then
      config.boot.kernelPackages.drbd.overrideAttrs
      (
        old: {
          postPatch =
            (old.postPatch or "")
            + ''
              substituteInPlace drbd/drbd_transport_tcp.c \
                --replace-fail 'socket->ops->connect(socket, (struct sockaddr_unsized *) &peer_addr' \
                                 'socket->ops->connect(socket, (struct sockaddr *) &peer_addr'
              substituteInPlace drbd/drbd_transport_lb-tcp.c \
                --replace-fail 'sock->ops->connect(sock, (struct sockaddr_unsized *) &peer_addr' \
                                 'sock->ops->connect(sock, (struct sockaddr *) &peer_addr'
            '';
        }
      )
    else config.boot.kernelPackages.drbd;
in {
  options.MODULES.system.serviceHa = {
    enable = lib.mkEnableOption ''
      DRBD 9 storage prerequisites for the service-HA cluster (resource
      text into /etc/drbd.conf, drbdadm bring-up, replication firewall
      edges). Ships DISABLED everywhere; blocked by assertions until every
      ACTIVE member (hosts/ha-inventory.nix) has its tailnet IP recorded.
      Flipping it opens no LAN port: listeners bind tailnet addresses on
      tailscale0, and every rule names recorded peer IPs only.
    '';

    preferredHost = lib.mkOption {
      type = lib.types.str;
      default = inventory.pair.preferred;
      description = "Data host owning node id 0 (drbdadm `on <name>` name).";
    };

    standbyHost = lib.mkOption {
      type = lib.types.str;
      default = inventory.pair.standby;
      description = "Data host owning node id 1.";
    };

    witnesses = lib.mkOption {
      type = lib.types.attrsOf (lib.types.nullOr lib.types.str);
      default = {};
      description = ''
        Per-card override of the witness tailnet IPs recorded in
        hosts/ha-inventory.nix (name present overrides, missing =
        inventory value; explicit null = force "not enrolled"). Enablement
        fails closed while any ACTIVE member's address is null, malformed,
        or duplicated.
      '';
    };

    manage = lib.mkOption {
      type = lib.types.attrsOf lib.types.bool;
      default = {
        vaultwarden = false;
        omniroute = false;
      };
      description = ''
        Workload takeover per resource (plan step 3): when true AND enable
        AND the inventory gate are all true on a DATA host, install the
        drbd-reactor promoter (watching just the managed resources, via the
        placement TOMLs from hosts/ha-placement.nix) and its unit chain
        (ha-unlock-<res>.service, srv-ha-<res>.mount, var-lib-<res>.mount,
        ha-<res>.target), and remove the app unit from boot (wantedBy []):
        from then on the promoter is the ONLY thing that starts
        <res>.service, on whichever node holds Primary. Default false
        everywhere - flipping it is the cutover act (RUNBOOK §10).
      '';
    };
    reactorPackage = lib.mkOption {
      type = lib.types.raw;
      internal = true;
      default = pkgs.callPackage ../../packages/drbd-reactor.nix {};
      description = "drbd-reactor build (packaged in-repo: absent from pinned nixpkgs, 2026-12-21).";
    };

    resources = lib.mkOption {
      # Fixed, not overridable: the mesh text MUST be identical on every
      # member, so a per-host override here is a divergence bug waiting to
      # happen. Values stay registry-derived (PORTS).
      readOnly = true;
      default = {
        vaultwarden = {
          minor = 0;
          port = config.PORTS.drbdVaultwarden;
          volsize = "4G";
        };
        omniroute = {
          minor = 1;
          port = config.PORTS.drbdOmniroute;
          volsize = "16G";
        };
      };
      description = "Per resource: minor + replication port (both PORTS) + zvol size.";
    };

    # Internal cluster facts, so consumers (witness firewall, promoter
    # wiring, tests) never re-derive the membership math.
    members = lib.mkOption {
      type = lib.types.raw;
      default = members;
      internal = true;
    };
    peerIps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = peerIps;
      internal = true;
    };
    membersOverride = lib.mkOption {
      type = lib.types.nullOr lib.types.raw;
      default = null;
      internal = true;
      description = "Test seam: replace the whole member map (topology simulation).";
    };
    gatePasses = lib.mkOption {
      type = lib.types.bool;
      default = gatePasses;
      internal = true;
    };
    gateFailures = lib.mkOption {
      type = lib.types.attrsOf lib.types.bool;
      default = lib.filterAttrs (_: ok: !ok) fullChecks;
      internal = true;
    };
    renderedConfig = lib.mkOption {
      type = lib.types.str;
      default =
        if gatePasses
        then lib.concatStringsSep "\n" (lib.mapAttrsToList renderResource cfg.resources)
        else "";
      # gatePasses includes ipGate here (value position: safe), so a null
      # address can never appear inside "address <x>:<port>".
      internal = true;
      description = ''
        The exact /etc/drbd.conf text every member must agree on, byte for
        byte. Empty while the inventory gate is red, so a "address null"
        can never render into any config, even as an unused internal.
      '';
    };
  };

  config = lib.mkMerge [
    # ---- driver + utilities installed for cluster members, always ----
    # Gated on membership, NOT enable: hp/akos01/pi1..3 get the version
    # pair in their closure (prerequisite; loading still requires
    # services.drbd enable); non-members (legion5, iso, vms) are
    # untouched. The stock services.drbd module owns the modprobe option,
    # boot.kernelModules "drbd" and the /etc/drbd.conf file - all of which
    # only appear once enable is true.
    (lib.mkIf isMember {
      boot.extraModulePackages = [drbdKernelModule];
      environment.systemPackages = [pkgs.drbd];
    })

    # ---- fail-closed gate: active only when someone flips enable ----
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = allIpsKnown;
          message = "MODULES.system.serviceHa.enable on ${configName}: an ACTIVE member has no recorded tailnet IP (selected peers are never dropped; record it in hosts/ha-inventory.nix or deactivate it): ${lib.generators.toPretty {} (lib.mapAttrs (_: m: m.ip) activeMembers)}.";
        }
        {
          assertion = allIpsTailnet;
          message = "DRBD cluster addresses on ${configName} must all be tailnet IPv4 in 100.64.0.0/10: ${lib.generators.toPretty {} memberIps}.";
        }
        {
          assertion = allIpsDistinct;
          message = "DRBD cluster on ${configName} has duplicate tailnet IPs: ${lib.concatStringsSep ", " knownIps}.";
        }
        {
          assertion = nodeIdsDoctrine;
          message = "DRBD node ids on ${configName} must be exactly 0..4 once each across the whole inventory, reserved ids included (0 hp, 1 akos01, 2..4 witnesses): ${lib.generators.toPretty {} (lib.mapAttrs (_: m: m.nodeId) members)}.";
        }
        {
          assertion = topologySized;
          message = "MODULES.system.serviceHa on ${configName}: need the two declared data hosts active (preferred=${cfg.preferredHost} standby=${cfg.standbyHost}, active data: ${lib.concatStringsSep ", " (lib.attrNames dataMembers)}) AND at least two active witnesses (active: ${lib.concatStringsSep ", " (lib.attrNames activeWitnesses)}).";
        }
        {
          assertion = activeMembers ? ${configName};
          message = "MODULES.system.serviceHa.enable on ${configName}: this host is not an ACTIVE cluster member (hosts/ha-inventory.nix `active`).";
        }
        {
          # manage keys are resource names, nothing else (typos would
          # silently watch nothing).
          assertion = builtins.all (k: cfg.resources ? ${k}) (lib.attrNames cfg.manage);
          message = "MODULES.system.serviceHa.manage on ${configName}: keys must be resource names ${lib.concatStringsSep ", " (lib.attrNames cfg.resources)}, got ${lib.concatStringsSep ", " (lib.attrNames cfg.manage)}.";
        }
        {
          # Only data hosts can take over a workload (witnesses are
          # diskless; a promoter there has nothing to promote).
          assertion = managedResources == [] || (members.${configName} or {role = "nonmember";}).role == "data";
          message = "MODULES.system.serviceHa.manage on ${configName}: only DATA hosts may take over workloads (this member is ${(members.${configName} or {role = "nonmember";}).role}).";
        }
        {
          # Taking over an app that is not configured to run here would
          # empty a wantedBy that never existed and strand the workload.
          assertion = builtins.all (r: config.MODULES.services.${r}.enable or false) managedResources;
          message = "MODULES.system.serviceHa.manage on ${configName}: managed resource(s) ${lib.concatStringsSep ", " (lib.filter (r: !(config.MODULES.services.${r}.enable or false)) managedResources)} have no MODULES.services.<res>.enable here - manage the app only on the host that actually runs it.";
        }
      ];
    })

    # ---- units + config + firewall: enable AND complete inventory ----
    # A half-configured enable trips the assertions above (activation
    # refused by nixos-rebuild) while still shipping NO resource text and
    # NO rule: the renderer would otherwise emit "address null".
    (lib.mkIf (cfg.enable && topologyGate) {
      services.drbd = {
        enable = true;
        config = cfg.renderedConfig;
      };

      # The stock drbd.service unit PATH carries only coreutils/findutils/
      # grep/sed/systemd (measured akos01 2026-12-21: drbdadm's module check
      # logged "sh: line 1: modinfo: command not found" x2). drbdadm probes
      # the loaded driver through modinfo/modprobe, so the unit needs kmod
      # on PATH - appended, the systemd default PATH is kept.
      #
      # Actual readiness, not unit existence - BOTH roles: tailscaled being
      # up does not mean the node has its tailnet address yet (witness
      # approval latency; data-host DHCP-then-enroll), and `drbdadm up`
      # would bind to an address that isn't there. Wait for this member's
      # recorded IP to appear on tailscale0 (bounded; the stock drbd unit's
      # own start is what follows).
      # REBOOT REQUIREMENT (measured on akos01 2026-12-21, first enable
      # switch): modprobe resolves against /lib/modules -> the BOOTED
      # generation's kernel-modules tree, not the new one. Until a reboot
      # into a generation whose tree contains updates/drbd.ko (9.3.4),
      # loading pulls the kernel's in-tree legacy 8.4.11 (/proc/drbd says
      # "8.4.11 api:1/proto:86-101"), and drbdadm 9.34.0 then fails
      # LOUDLY and HARMLESSLY: "new-resource: unrecognized option
      # '--quorum=majority'", create-md hits the same parse wall - no
      # devices, no listeners, module idles at refcount 0, apps untouched.
      # That failed drbd.service is the EXPECTED transient between switch
      # and reboot, not a regression: `systemctl reboot` clears it (witness
      # Pi cards never hit it - their shipped images already boot with
      # updates/drbd.ko 9.3.4, verified on pi1/pi2 the same day).
      systemd.services.drbd = {
        path = [pkgs.kmod];
        requires = ["tailscaled.service"];
        # Rehearsal-found defect (2026-12-21, tests/service-ha.nix last
        # boot-race run): the await-loop in ExecStartPre greps tailscale0,
        # but nothing in this unit (nor the stock one) PULLS
        # network-online.target - tailscaled.service merely being "up" is
        # not the tailnet being configured, and with systemd.network the
        # interface appears asynchronously. Observed live: ExecStartPre
        # still printing `Device "tailscale0" does not exist` while
        # networkd was mid-setup, unit failed at the await loop. Wants it
        # explicitly (networkd's wait-online is bounded; prod tailscaled
        # gets the same honest readiness gate as the test seam):
        after = ["tailscaled.service" "network-online.target"];
        wants = ["network-online.target"];
        # Rehearsal-found defect (2026-12-21, tests/service-ha.nix S0):
        # the stock module renders this as an implicit Type=simple whose
        # ExecStart (`drbdadm up all`) EXITS after configuring - the unit
        # then sits "inactive" the instant it is done, so nothing can ever
        # gate on it being active (the drill's readiness poll timed out on
        # it; drbd-reactor's requires=+after= only saw a dead unit too).
        # A bring-up unit must stay active once done:
        serviceConfig.Type = "oneshot";
        serviceConfig.RemainAfterExit = true;
        serviceConfig.TimeoutStartSec = "300s";
        # drbdadm's kernel-lib state journal (lk_bdev_save) writes under
        # /var/lib/drbd; the dir does not exist on the data hosts, so every
        # create-md/up logs "lk_bdev_save \"/var/lib/drbd\" ..." as a
        # warning (measured on akos01 2026-12-21 first enable). Warning
        # level today, but that journal is what pairs block devices with
        # resources across a crash - StateDirectory= has systemd create and
        # own the path, silencing it honestly rather than cosmetically.
        # (Stock services.drbd renders this unit; this override is
        # additive - everything else from the module stays.)
        serviceConfig.StateDirectory = "drbd";
        # Mesh-text changes must reach the kernel WITHOUT a restart: the
        # window GO 2026-12-21 added on-suspended-primary-outdated to the
        # renderer, and a bare /etc rewrite would leave the kernel running
        # stale options until reboot (the window had to `drbdadm adjust` by
        # hand). ExecReload=adjust + reloadTriggers on the rendered conf
        # derivation: a drbd.conf change activates as a RELOAD (drbdadm
        # adjust all - live resources absorb the new options), never a
        # stop/start - a restart would run ExecStop=`drbdadm down all`,
        # which REFUSES on the open Primary and parks the unit failed
        # (the defect #9 stranding class again). switch-to-config-ng
        # prefers X-ReloadIfChanged over restart; an inactive unit is
        # simply started (adjust on boot is a no-op-safe reconcile).
        reloadIfChanged = true;
        reloadTriggers = [config.environment.etc."drbd.conf".source];
        serviceConfig.ExecReload = "${pkgs.drbd}/bin/drbdadm adjust all";
        serviceConfig.ExecStartPre = pkgs.writeShellScript "drbd-await-tailnet" ''
          set -eu
          own="${activeMembers.${configName}.ip}"
          for _ in $(seq 120); do
            ${pkgs.iproute2}/bin/ip -o -4 addr show dev tailscale0 | grep -qF "inet ''${own}/32 " && exit 0
            sleep 2
          done
          echo "tailscale0 never got ''${own}/32" >&2
          exit 1
        '';
      };

      # LAN-safe by construction: the listener ports are opened ONLY on
      # tailscale0, and only for recorded peer IPs - the wire/LAN side
      # gains no new open port, and no SSH edge is added anywhere here
      # (the existing ssh-tailnet rules are the service-graph's, untouched
      # by this module).
      networking.firewall.interfaces.tailscale0.allowedTCPPorts =
        lib.attrValues (lib.mapAttrs (_: r: r.port) cfg.resources);

      # DRBD backing zvols, declared (window GO 2026-12-21): the seed hit
      # ENOSPC mid-rsync (the omniroute payload densified past the 4G
      # volume); the fix was applied at runtime only, which is exactly the
      # drift this unit removes. create-if-absent + property-check: the
      # unit NEVER shrinks or recreates an existing volume (a volsize
      # mismatch logs loudly instead of touching the data - growing is a
      # deliberate `zfs set`, see the comment at the resource defaults).
      # Ordered before drbd.service (create-md in the enable path needs the
      # devices); host-side-guarded so non-ZFS nodes (the VM drill uses
      # loop-backed stand-ins) skip cleanly.
      systemd.services.ha-zvols = lib.mkIf ((activeMembers.${configName} or {}).role == "data") {
        description = "Ensure the DRBD backing zvols exist at declared sizes (never shrinks)";
        requiredBy = ["drbd.service"];
        before = ["drbd.service"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = pkgs.writeShellScript "ha-zvols" ''
            set -eu
            # host-side guard: no ZFS on this node (drill VMs, retracted
            # pools) -> nothing to declare.
            command -v zfs >/dev/null 2>&1 || { echo "ha-zvols: no zfs tooling - skipping"; exit 0; }
            zfs list zroot/ha >/dev/null 2>&1 || { echo "ha-zvols: zroot/ha absent - skipping (pool not staged)"; exit 0; }
            ${lib.concatMapStringsSep "\n" (r: let
              res = cfg.resources.${r};
            in ''
              if ! zfs list zroot/ha/${r} >/dev/null 2>&1; then
                echo "ha-zvols: creating zroot/ha/${r} at ${res.volsize}"
                zfs create -V ${res.volsize} -o volmode=dev zroot/ha/${r}
              else
                cur=$(zfs get -H -o value volsize zroot/ha/${r})
                if [ "$cur" != "${res.volsize}" ]; then
                  echo "ha-zvols: zroot/ha/${r} is ''${cur}, declared ${res.volsize} - NOT resizing (grow deliberately: zfs set volsize=${res.volsize} zroot/ha/${r})" >&2
                fi
              fi
            '') (builtins.attrNames cfg.resources)}
          '';
        };
      };
    })

    # ---- workload takeover (plan step 3): DATA hosts with manage.<res> ----
    # Nothing here exists while manage is the all-false default (this
    # round's switches change NOTHING on live): no reactor, no units, no
    # /etc file, apps stay wanted-by multi-user.target. Flipping a manage
    # row is the RUNBOOK §10 cutover act on BOTH data hosts at once.
    # No firewall/service-graph edges: drbd-reactor is purely local
    # (events2 socket + systemctl); replication ports were opened by the
    # enable block already.
    (lib.mkIf (cfg.enable && topologyGate && managedResources != [] && (activeMembers.${configName} or {role = "";}).role == "data") {
      # The vendored drbd-utils systemd templates (pkgs.drbd omits them - see
      # promoterUnitFiles): systemd.packages is the canonical unit delivery
      # (systemd's load path scans the system profile's lib/systemd/system,
      # activation daemon-reloads). Templates only - nothing wantedBy boot;
      # the promoter chain instantiates them.
      systemd.packages = [drbdUnitsPkg];
      environment.etc."drbd-reactor.toml".source = reactorMainConfig;
      # the units reference the absolute shim path (rendered @libdir@):
      # /run/current-system/sw/lib/drbd/scripts/drbd-service-shim.sh — ship
      # the same package on the profile so the path resolves.
      environment.systemPackages = [cfg.reactorPackage drbdUnitsPkg];

      # Type=notify is real (upstream sends READY=1 via NOTIFY_SOCKET), so
      # after= ordering downstream sees it as fully started.
      systemd.services = lib.listToAttrs (
        [
          {
            name = "drbd-reactor";
            value = {
              # Rehearsal-found defect (2026-12-21, tests/service-ha.nix
              # S0): the promoter dies at startup on the STOCK exec PATH
              # ("drbd-reactor: Error: failed running drbdadm --version"),
              # and even past that it drives systemctl for every unit
              # action - systemd's unit PATH contains neither. The unit
              # would fail identically on hp/akos01 the moment manage is
              # flipped. Declared explicitly: drbdadm (adjust/promote glue)
              # and systemctl (the whole chain).
              path = [pkgs.drbd pkgs.systemd];
              description = "DRBD event reactor (promoter for ${lib.concatStringsSep ", " managedResources})";
              wantedBy = ["multi-user.target"];
              # Live-cutover-found defect #9 (2026-12-21, akos01 vaultwarden
              # cutover step 4b): this unit used to be requires=drbd.service
              # with no Restart=. At the manage=true switch the activation
              # stops+starts changed units (restartIfChanged), the stop of
              # drbd.service propagated through the hard Requires= into the
              # running reactor, drbd's own start then failed transiently
              # (deviation 4a, stale-minor conflict) and the restart job was
              # cancelled -> reactor sat failed, the promoter stopped
              # driving the chain, and the operator had to reset-failed +
              # restart by hand. Production hazard: the same stranding after
              # ANY reboot or drbd bounce. Fix shape:
              #  - WANTS, not requires: the reactor attaches to events2 and
              #    re-reads state; a restarting/failing drbd.service must not
              #    propagate its stop into the promoter (soft wants keeps the
              #    After= ordering honest: defect #6's lesson stands).
              #  - Restart=always: if the process dies on its own (events2
              #    reader exits 1 on a wedged socket), systemd brings it back;
              #    StartLimitIntervalSec=0 so a long drbd outage cannot tip
              #    it into start-limit-hit (RestartSec=5s would keep the
              #    default 5-per-10s burst just out of reach - do not rely
              #    on that arithmetic).
              after = ["drbd.service" "network-online.target"];
              wants = ["drbd.service" "dbus.service" "network-online.target"];
              restartIfChanged = true;
              # reloadIfChanged is the SAFE activation path for unit edits,
              # verified against the v1.12.0 source (defect #9 analysis):
              # SIGHUP -> CoreExit::Reload -> the main loop re-reads config
              # and start_from_config() RETAINS plugin threads whose config
              # is unchanged (no plugin.stop(), so the stop_services_on_exit
              # path - which would stop drbd-services@<res> and with it
              # vaultwarden - is NEVER taken). switch-to-configuration-ng
              # prefers X-ReloadIfChanged over restart, so a reactor UNIT
              # change reloads the live process instead of killing it; a real
              # CONFIG change still re-runs the plugin (placement edit =
              # brief stop/start of that chain, intended).
              reloadIfChanged = true;
              startLimitIntervalSec = 0;
              serviceConfig = {
                Type = "notify";
                ExecStart = "${cfg.reactorPackage}/bin/drbd-reactor";
                ExecReload = "${pkgs.procps}/bin/kill -HUP $MAINPID";
                Restart = "always";
                RestartSec = "5s";
              };
            };
          }
        ]
        ++
        # Per managed resource the exact start list hosts/ha-placement.nix
        # advertises; the promoter generates drbd-promote@<res> (waits for
        # backing devices, promotes to Primary) + chains these units behind
        # it at runtime. NOTHING here is wantedBy boot: the promoter is the
        # single starter (a unit reachable from multi-user.target would
        # defeat the whole point and double-mount on the wrong node).
        (
          map (r: {
            name = "ha-unlock-${r}";
            # No-op success placeholder: the zvols backing these resources
            # are NOT encrypted today. The name is kept because the placement
            # TOML (and every audit doc) lists it first - when encryption
            # lands, unlock goes here and nothing else moves.
            value = {
              description = "Unlock placeholder for DRBD resource ${r} (zvols unencrypted)";
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${pkgs.coreutils}/bin/true";
              };
            };
          })
          managedResources
        )
        ++ (
          map (r: {
            name = r; # vaultwarden.service / omniroute.service (serviceName pattern verified in each module)
            # The takeover itself: boot-start removed (mkForce beats the plain
            # `wantedBy = [multi-user.target]` the app's own module sets), and
            # re-homed under the promoter's target, which the promoter starts on
            # whichever node just won the Primary role. Requires+After on the
            # bind mount pins ordering so the app can never exec before
            # /var/lib/<res> is the DRBD-backed view; the app's own config,
            # stateDir and everything else are UNTOUCHED (/var/lib/<res> stays
            # the data contract - that is why the bind target is exactly there).
            value = {
              wantedBy = lib.mkForce ["ha-${r}.target"];
              unitConfig =
                {
                  Requires = ["var-lib-${r}.mount"];
                  After = ["var-lib-${r}.mount"];
                }
                # Dormant-side stray-start guard (dry-activate measured on
                # hp 2026-12-21): a sops secret carrying
                # restartUnits=[<res>.service] (vaultwarden's admin token
                # does; any future rotation re-triggers it) makes the
                # activation request a RESTART of the app - and
                # switch-to-config-ng turns a restart request against a
                # not-active unit into a START (main.rs "start units if
                # they were not active previously"). On the dormant
                # (non-preferred) node that start would pull only the bind
                # mount (the empty tmpfiles dir - the bind does NOT need
                # DRBD) and boot the app on an EMPTY local dir: a rogue
                # second instance the promoter never ordered. The mount
                # condition turns any start the chain didn't precede into
                # a silent skip; the promoter's own order (unlock, srv
                # mount, bind, target) makes it trivially true on the
                # active node and after failover. Applied ONLY on the
                # dormant side (configName != head of the placement's
                # preferred-nodes) so the ACTIVE node's app unit stays
                # byte-identical across switches - an inactive unit's
                # file change would otherwise make its next switch
                # restart the live app (§10 abort criterion). Placement
                # edits (evict/homecoming) recompute who carries it.
                // lib.optionalAttrs (dormantPartnerOf r) {
                  # systemd.unit(5) spells this ConditionPathIsMountPoint.
                  # (The first draft wrote ...IsMounted - not a key; the
                  # akos01 §10.2 journal flagged "Unknown key ... ignoring"
                  # on the omniroute twin, which let that unit fire on the
                  # dormant host. Same trap here would have silently
                  # re-opened the rogue-dormant-start hole this guards.)
                  ConditionPathIsMountPoint = "/var/lib/${r}";
                };
            };
          })
          managedResources
        )
        ++
        # Defect #9 self-heal half (accepted shape 2026-12-21): the promoter
        # chain's promote step (drbd-promote@<res>, and its OnFailure
        # demote-or-escalate twin) must SOFT-pull drbd.service. With the
        # reactor's own drbd bond now wants-only, drbd.service can be found
        # failed/inactive when the promoter starts a chain (boot race after
        # the tailnet-wait timed out, or a bounce that consumed the failed
        # unit's start budget). A start job from a Wants= RETRIES the failed
        # drbd.service (reset-failed-free) and the After= orders the promote
        # behind it, so the chain configures the resource itself instead of
        # dying at drbd@<res>.target. Wants (not Requires): a stuck drbd
        # must not cancel the promote job - the promoter re-tries on the
        # next event. Rendered through the units submodule's asDropin
        # strategy (the documented idiom for template INSTANCES): a bare
        # services."drbd-promote@<res>" declaration would render a FULL
        # /etc unit file that SHADOWS the vendored template (ExecCondition
        # promote, ExecStop demote, PartOf - all silently lost, measured
        # before switching). asDropin ships
        # drbd-promote@<res>.service.d/overrides.conf in the generated
        # units dir instead, which systemd merges over the template (and
        # over the reactor's /run drop-in - ExecCondition is an accumulate
        # setting, so the drop-in NEVER replaces it, only adds).
        (
          map (r: {
            name = "drbd-promote@${r}";
            value = {
              overrideStrategy = "asDropin";
              wants = ["drbd.service"];
              after = ["drbd.service"];
              # X-RestartIfChanged=false, and it is load-bearing (dry-run
              # measured on akos01 2026-12-21, pre-fix): the FIRST switch
              # that introduces/changes these drop-ins otherwise sees the
              # ACTIVE drbd-promote@<res> unit as changed and stop+starts
              # it - whose stop phase runs the template's ExecStop (drbdadm
              # secondary), and whose inactive transition propagates through
              # the reactor's BindsTo on drbd-services@<res>.target ->
              # PartOf -> the WHOLE live chain (mounts + app) goes down
              # mid-switch. That is exactly the abort criterion §10 gates
              # on. The drop-in carries pure [Unit] metadata (Wants/After):
              # the activation's daemon-reload applies it to the live unit
              # for the NEXT job anyway - a restart buys nothing. Restart
              # semantics only matter for Exec* changes, and this template's
              # Exec* lines are never drop-in-edited from here.
              restartIfChanged = false;
            };
          })
          managedResources
        )
        ++ (
          map (r: {
            name = "drbd-demote-or-escalate@${r}";
            value = {
              overrideStrategy = "asDropin";
              wants = ["drbd.service"];
              after = ["drbd.service"];
              restartIfChanged = false;
            };
          })
          managedResources
        )
      );

      # (systemd.mounts is a LIST of named submodules, unlike the
      # services/targets attrsets; keys are what/where/type/options.
      # mount units take no ExecStartPre, so the mount points themselves
      # are pre-created by the tmpfiles rule below.)
      systemd.mounts = lib.flatten (
        map (r: [
          {
            # systemd-escape /srv/ha/<res> == srv-ha-<res> (plain
            # ASCII), matching the placement TOML names exactly.
            where = "/srv/ha/${r}";
            what = "/dev/drbd${toString cfg.resources.${r}.minor}";
            type = "ext4";
            options = "noatime";
          }
          {
            where = "/var/lib/${r}";
            what = "/srv/ha/${r}";
            type = "none";
            options = "bind,noatime";
          }
        ])
        managedResources
      );

      # Mount points must exist before the promoter starts the chain
      # (mount(8) fails on a missing target). Both sides need declaring:
      # /srv/ha/<r> never pre-exists, and /var/lib/<r> does NOT exist on a
      # takeover host where the app has never run (measured on hp
      # 2026-12-21: no /var/lib/vaultwarden at all) - the promoter would
      # fail var-lib-<r>.mount exactly when failover needs it. "-" for
      # mode/owner on the /var/lib row: tmpfiles only touches attributes
      # it is given, so an EXISTING app dir (akos01's live one) is never
      # chmod/chown-ed. The mount covers the empty dir anyway; real
      # ownership comes from the ext4 volume underneath.
      systemd.tmpfiles.rules =
        map (r: "d /srv/ha/${r} 0755 root root -") managedResources
        ++ map (r: "d /var/lib/${r} - - - -") managedResources
        # Rehearsal-found defect #7 (2026-12-21, tests/service-ha.nix S5):
        # drbd-reactor's GENERATED drop-ins (secondary-force defaults TRUE in
        # v1.12.0) overwrite the demotion ExecStart/ExecStop with the
        # hardcoded FHS path /usr/lib/drbd/scripts/drbd-service-shim.sh -
        # nonexistent on NixOS. Measured consequence: a quorum-lost Primary
        # could not demote (exec ENOENT), the escalate unit then failed the
        # same way, and FailureAction=reboot-immediate HARD-REBOOTED the node
        # mid-failover - exactly what the drill caught. Serve the upstream
        # path honestly: the same vendored shim symlinked where the generated
        # units (and upstream packaging everywhere) expect it. tmpfiles runs
        # long before drbd-reactor/drbd@ can exec.
        ++ [
          "d /usr/lib/drbd/scripts 0755 root root -"
          "L+ /usr/lib/drbd/scripts/drbd-service-shim.sh - - - - ${promoterShim}"
        ];

      systemd.targets = lib.listToAttrs (
        map (r: {
          name = "ha-${r}";
          value = {
            description = "HA workload stack for ${r} (started by drbd-reactor promoter only)";
          };
        })
        managedResources
      );
    })

    # ---- witness-only peer gate (moved verbatim from the Pi module) ----
    # An `-A INPUT` append would land AFTER the NixOS reject rules and
    # Tailscale's own accepts, so it could never match and would accumulate
    # across activations; instead: a dedicated inet base chain at priority
    # -10 (before any filter hook) with ONE accept requiring all three
    # conditions together (tailscale0 AND recorded peer AND replication
    # port) followed by an unconditional drop of NEW TCP to those ports -
    # separate accepts would OR, letting a peer IP in from the LAN.
    # Witnesses have no service-graph module, so their replication gate is
    # plain nftables here; data hosts get the equivalent via the graph
    # edges below.
    (lib.mkIf (cfg.enable && topologyGate && activeMembers.${configName}.role == "witness") {
      networking.nftables = {
        enable = true;
        # NO full-ruleset flush (2026-12-21, pi-firewall audit): the
        # module's own default mkDefaults flushRuleset = true whenever a
        # raw `ruleset` string is set, and `nft flush ruleset` on every
        # enable/reload would silently wipe the two nft postures this unit
        # does not own: inet ha_exit_guard (pi-exit-guard's LAN-pivot
        # drops - a oneshot that never restarts, so they would stay dead
        # until reboot) and tailscaled's self-managed ts-input/ts-forward/
        # nat tables (CGNAT-spoof drop + exit masquerade) until tailscaled
        # next reapplies. With flushRuleset = false the unit's deletion
        # machinery touches only its own declared tables; everything else
        # survives reloads. This is exactly the 23.11+ default intent -
        # raw-ruleset users are simply required to opt out explicitly.
        # Reload idempotence for that own table comes from the
        # declare-delete-readd preamble below (same pattern the module's
        # own extraDeletions example documents), all in ONE nft transaction:
        # the gate is atomically replaced, never absent mid-reload.
        flushRuleset = false;
        ruleset = ''
          table inet ha_witness
          delete table inet ha_witness
          table inet ha_witness {
            set drbd_ports {
              type inet_service
              elements = { ${
            lib.concatMapStringsSep ", " (r: toString r.port) (lib.attrValues cfg.resources)
          } }
            }
            set drbd_peers {
              type ipv4_addr
              elements = { ${lib.concatMapStringsSep ", " (ip: ip) cfg.peerIps} }
            }
            chain drbd_pre {
              type filter hook input priority -10; policy accept;
              iifname "tailscale0" ip saddr @drbd_peers tcp dport @drbd_ports ct state new accept
              tcp dport @drbd_ports ct state new drop
            }
          }
        '';
      };
    })

    # ---- scoped service-graph edges (data hosts; option exists there) ----
    # Both role directions, ports strictly from PORTS, sources strictly the
    # recorded peer IPs. Inbound edges authorize ONLY the two replication
    # ports from the four named peer tailnet addresses; the ssh-* builtin
    # edges are untouched - a witness never gains SSH here, and no LAN-side
    # interface is ever a tap (taps = tailscale0/wt0 by the module itself).
    (lib.optionalAttrs hasServiceGraph {
      MODULES.security.serviceGraph.allow = lib.mkIf (cfg.enable && topologyGate) [
        {
          # inbound: peers (the other data host + all witnesses) dial this
          # box's replication listeners on tailscale0.
          name = "drbd-replication";
          ports = lib.attrValues (lib.mapAttrs (_: r: r.port) cfg.resources);
          from = peerIps;
        }
        {
          # outbound observation: this box dials the same ports on the
          # peers (DRBD connects are symmetric; the IDS must not SG-DRIFT
          # the fan-out).
          name = "drbd-replication-out";
          direction = "outbound";
          ports = lib.attrValues (lib.mapAttrs (_: r: r.port) cfg.resources);
          from = peerIps;
        }
      ];
    })
  ];
}
