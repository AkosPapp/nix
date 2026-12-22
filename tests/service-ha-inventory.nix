# Synthetic inventory-gate test for modules/system/service-ha.nix (plan
# step 2, eval-time only - nothing built or run, no deployment).
#
# ACTIVE-topology model (hosts/ha-inventory.nix `active`): the shipped mesh
# is all five enrolled members (hp, akos01, pi1, pi2, pi3 - pi3 activated
# 2026-12-21 with its recorded address). Tests here exercise:
#   * actual five-node happy path (production IPs, gate green, config renders)
#   * fail-closed on an ACTIVE member with a missing / duplicate / invalid
#     selected address (never silently dropped)
#   * the future five-node mesh via the internal membersOverride seam
#   * disabled = nothing observable; non-member = nothing at all
# plus the enabled-path probes on the REAL flake configs (dataEnabled /
# witnessEnabled) and the parser proof target (renderedFile4 / renderedFile5).
#
# Run: nix eval --impure --expr 'import ./tests/service-ha-inventory.nix {}'
{system ? "x86_64-linux"}: let
  flake = builtins.getFlake (toString ./..);
  pkgs = flake.inputs.nixpkgs.legacyPackages.${system};
  lib = pkgs.lib;
  nixosSystem = flake.inputs.nixpkgs.lib.nixosSystem;

  portsModule = ../modules/networking/ports.nix;
  serviceHaModule = ../modules/system/service-ha.nix;

  # Fake fleet view: only what hosts/ha-inventory.nix reads.
  fakePeers = dataIp: {
    hp = {config.MODULES.networking.tailscale.hostIP = dataIp.hp;};
    akos01 = {config.MODULES.networking.tailscale.hostIP = dataIp.akos01;};
  };

  goodData = {
    hp = "100.92.36.52";
    akos01 = "100.83.255.5";
  };
  # active witnesses as shipped in the inventory (all three since 2026-12-21)
  goodWitnesses = {
    pi1 = "100.77.244.21";
    pi2 = "100.107.55.82";
    pi3 = "100.108.178.69";
  };
  # stand-in third witness for the synthetic override meshes below
  # (production pi3 is ACTIVE now; the seam keeps testing other shapes)
  futurePi3 = "100.64.99.73";

  mkNode = {
    name,
    dataIp ? goodData,
    witnesses ? {},
    enable ? true,
    membersOverride ? null,
    extraModules ? [],
  }:
    nixosSystem {
      inherit system;
      specialArgs = {
        nixosConfigurations = fakePeers dataIp;
        configName = name;
      };
      modules =
        [
          {nixpkgs.pkgs = pkgs;}
          portsModule
          serviceHaModule
          {
            # minimal per-node surface the gate reads; root FS + bootloader
            # satisfy the generic bootability assertions so forcing toplevel
            # exercises ONLY the service-ha ones.
            services.tailscale.enable = true;
            fileSystems."/" = {
              device = "/dev/vda1";
              fsType = "ext4";
            };
            boot.loader.grub.devices = ["/dev/vda"];
            MODULES.system.serviceHa = {
              inherit
                enable
                witnesses
                membersOverride
                ;
            };
          }
        ]
        ++ extraModules;
    };

  evalOk = f: (builtins.tryEval f).success;
  nodeThrows = args: !(evalOk (mkNode args).config.system.build.toplevel.drvPath);

  # ---- actual five-node happy path (all members active in the inventory) ----
  witnessCfg = (mkNode {name = "pi1";}).config.MODULES.system.serviceHa;
  dataCfg = (mkNode {name = "hp";}).config.MODULES.system.serviceHa;

  gateGreen = dataCfg.gatePasses && witnessCfg.gatePasses;
  # The rendered text must be byte-identical across members (drbdadm rule).
  rendersEqual = witnessCfg.renderedConfig == dataCfg.renderedConfig;

  countSub = needle: hay: (builtins.length (lib.splitString needle hay)) - 1;

  # five-node mesh: 3 diskless witnesses x 2 resources => 6 "disk none",
  # 2 data members x 2 resources => 4 "meta-disk internal", pi3 rendered.
  render4 =
    countSub "disk none;" dataCfg.renderedConfig
    == 6
    && countSub "meta-disk internal;" dataCfg.renderedConfig == 4
    && countSub "address ${goodWitnesses.pi3}:7790;" dataCfg.renderedConfig == 1
    && countSub "address ${goodWitnesses.pi3}:7791;" dataCfg.renderedConfig == 1
    && countSub "address ${goodData.hp}:7790;" dataCfg.renderedConfig == 1
    && countSub "address ${goodWitnesses.pi1}:7791;" dataCfg.renderedConfig == 1
    && countSub "hosts akos01 hp pi1 pi2 pi3;" dataCfg.renderedConfig == 2;

  # ---- fail-closed on a broken SELECTED (active) member ----
  # forcing toplevel.drvPath throws when an assertion fails, i.e. the exact
  # "nixos-rebuild refuses to activate" behaviour.
  activeMissing = nodeThrows {
    name = "pi1";
    witnesses = {pi2 = null;}; # active pi2 loses its IP -> never dropped
  };
  activeDuplicate = nodeThrows {
    name = "pi1";
    witnesses = {pi2 = goodWitnesses.pi1;}; # duplicate of an active peer
  };
  activeOctet = nodeThrows {
    name = "pi1";
    witnesses = {pi2 = "100.200.1.5";}; # second octet outside /10
  };
  activeShape = nodeThrows {
    name = "pi1";
    witnesses = {pi2 = "10.0.0.9";}; # not CGNAT at all
  };
  activeLeadingZero = nodeThrows {
    name = "pi1";
    witnesses = {pi2 = "100.077.244.22";};
  };
  missingData = nodeThrows {
    name = "pi1";
    dataIp = goodData // {akos01 = null;}; # active data host not on tailnet
  };
  # fewer than two active witnesses (only pi1) fails the topology gate
  tooFewWitnesses = nodeThrows {
    name = "pi1";
    membersOverride = {
      hp = {
        nodeId = 0;
        role = "data";
        active = true;
        ip = goodData.hp;
      };
      akos01 = {
        nodeId = 1;
        role = "data";
        active = true;
        ip = goodData.akos01;
      };
      pi1 = {
        nodeId = 2;
        role = "witness";
        active = true;
        ip = goodWitnesses.pi1;
      };
      pi2 = {
        nodeId = 3;
        role = "witness";
        active = false;
        ip = null;
      };
      pi3 = {
        nodeId = 4;
        role = "witness";
        active = false;
        ip = null;
      };
    };
  };
  # the shipped five-member inventory evaluates (pi3 active + recorded)
  inactiveDoesNotBlock = evalOk (
    (mkNode {name = "pi1";}).config.system.build.toplevel.drvPath
  );

  # ---- future five-node mesh via the internal override seam ----
  fiveMembers = {
    hp = {
      nodeId = 0;
      role = "data";
      active = true;
      ip = goodData.hp;
    };
    akos01 = {
      nodeId = 1;
      role = "data";
      active = true;
      ip = goodData.akos01;
    };
    pi1 = {
      nodeId = 2;
      role = "witness";
      active = true;
      ip = goodWitnesses.pi1;
    };
    pi2 = {
      nodeId = 3;
      role = "witness";
      active = true;
      ip = goodWitnesses.pi2;
    };
    pi3 = {
      nodeId = 4;
      role = "witness";
      active = true;
      ip = futurePi3;
    };
  };
  fiveCfg =
    (
      mkNode {
        name = "pi1";
        membersOverride = fiveMembers;
      }
    )
    .config
    .MODULES
    .system
    .serviceHa;
  render5 =
    fiveCfg.gatePasses
    # 3 diskless witnesses x 2 resources + 2 data x 2 resources
    && countSub "disk none;" fiveCfg.renderedConfig == 6
    && countSub "meta-disk internal;" fiveCfg.renderedConfig == 4
    && countSub "address ${futurePi3}:7790;" fiveCfg.renderedConfig == 1
    && countSub "hosts akos01 hp pi1 pi2 pi3;" fiveCfg.renderedConfig == 2;

  # ---- shipped posture: disabled / non-member ----
  disabledToleratesMissing = evalOk (
    (mkNode {
      name = "pi2";
      enable = false;
      witnesses = {pi1 = null;}; # even a broken active inventory stays evaluable
    })
    .config
    .system
    .build
    .toplevel
    .drvPath
  );
  quietWhenDisabled = let
    c =
      (mkNode {
        name = "hp";
        enable = false;
      }).config;
  in
    !c.services.drbd.enable
    && (c.networking.firewall.interfaces.tailscale0.allowedTCPPorts or []) == []
    && !(c.networking.nftables.enable or false)
    && !lib.elem "drbd" c.boot.kernelModules
    && !(c.systemd.services ? drbd)
    && c.services.drbd.config == "";
  memberShipsPackages = let
    c =
      (mkNode {
        name = "pi1";
        enable = false;
      }).config;
    names = map (p: baseNameOf p);
  in
    lib.any (n: lib.hasInfix "-drbd-" n) (names c.boot.extraModulePackages)
    && lib.any (n: lib.hasInfix "-drbd-" n) (names c.environment.systemPackages)
    && !c.services.drbd.enable;
  nonMemberQuiet = let
    c =
      (mkNode {
        name = "legion5";
        enable = false;
      }).config;
  in
    (lib.filter (p: lib.hasInfix "-drbd-" (baseNameOf p)) (names' c))
    == []
    && c.MODULES.system.serviceHa.renderedConfig == "";
  names' = c: map (p: baseNameOf p) c.environment.systemPackages;

  # ---- enabled path on the REAL production configs (five active nodes) ----
  # extendModules over the shipped nixosConfigurations enabling serviceHa.
  # With the shipped inventory the gate is already green (all five active),
  # so these are the PRODUCTION edges/ports/config - no synthetic IP needed.
  # (hp/pi1 ship serviceHa.enable=false, hence the extendModules seam.)
  hpFull =
    (flake.nixosConfigurations.hp.extendModules {
      modules = [{MODULES.system.serviceHa.enable = true;}];
    })
    .config;
  piFull =
    (
      flake.nixosConfigurations.pi1.extendModules {
        modules = [{WITNESS.enableDrbd = true;}];
      }
    )
    .config;

  drbdEdges = builtins.filter (e: lib.hasPrefix "drbd-replication" e.name) hpFull.MODULES.security.serviceGraph.allow;
  inEdge = lib.findFirst (e: e.name == "drbd-replication") null drbdEdges;
  outEdge = lib.findFirst (e: e.name == "drbd-replication-out") null drbdEdges;
  expectedPeers = lib.sort (a: b: a < b) [
    "100.83.255.5" # akos01
    "100.77.244.21" # pi1
    "100.107.55.82" # pi2
    "100.108.178.69" # pi3 (enrolled + active since 2026-12-21)
  ]; # the four OTHER active members (self hp excluded)

  dataEnabled =
    hpFull.services.drbd.enable
    && countSub "connection-mesh" hpFull.services.drbd.config == 2
    && countSub "100.108.178.69" hpFull.services.drbd.config == 2 # pi3 in both resources
    && (hpFull.systemd.services.drbd.serviceConfig.ExecStartPre or "") != ""
    && lib.elem "tailscaled.service" hpFull.systemd.services.drbd.requires
    && lib.all (pt: lib.elem pt hpFull.networking.firewall.interfaces.tailscale0.allowedTCPPorts) [7790 7791]
    && map (e: e.name) drbdEdges == ["drbd-replication" "drbd-replication-out"]
    && lib.sort (a: b: a < b) inEdge.ports == [7790 7791]
    && inEdge.direction == "inbound"
    && outEdge.direction == "outbound"
    && lib.sort (a: b: a < b) inEdge.from == expectedPeers
    && !lib.any (ip: lib.hasInfix "/" ip) inEdge.from
    && !(hpFull.networking.nftables.enable or false) # witness-only peer gate
    && lib.elem "drbd" hpFull.boot.kernelModules;

  witnessEnabled =
    piFull.services.drbd.enable
    && piFull.networking.nftables.enable
    && countSub "100.83.255.5" piFull.networking.nftables.ruleset == 1
    && countSub "100.107.55.82" piFull.networking.nftables.ruleset == 1
    && countSub "100.92.36.52" piFull.networking.nftables.ruleset == 1
    && countSub "100.108.178.69" piFull.networking.nftables.ruleset == 1
    && countSub "priority -10" piFull.networking.nftables.ruleset == 1
    && countSub "100.77.244.21" piFull.networking.nftables.ruleset == 0 # self never peers itself
    && piFull.services.drbd.config == hpFull.services.drbd.config # byte-identical
    && piFull.networking.firewall.interfaces.tailscale0.allowedTCPPorts == [7790 7791]
    && (piFull.systemd.services.drbd.serviceConfig.ExecStartPre or "") != ""
    && !((piFull.MODULES.security or {}) ? serviceGraph); # no graph module on the Pi

  # ---- parser proof targets: real store files for drbdadm to parse ----
  renderedFile4 = builtins.toFile "ha-4node-drbd.conf" dataCfg.renderedConfig;
  renderedFile5 = builtins.toFile "ha-5node-drbd.conf" fiveCfg.renderedConfig;

  all =
    gateGreen
    && rendersEqual
    && render4
    && render5
    && activeMissing
    && activeDuplicate
    && activeOctet
    && activeShape
    && activeLeadingZero
    && missingData
    && tooFewWitnesses
    && inactiveDoesNotBlock
    && disabledToleratesMissing
    && quietWhenDisabled
    && memberShipsPackages
    && nonMemberQuiet
    && dataEnabled
    && witnessEnabled;
in
  builtins.trace "service-ha synthetic inventory gate: ${
    if all
    then "ALL PASS"
    else "FAILURE"
  }"
  {
    inherit
      all
      gateGreen
      rendersEqual
      render4
      render5
      activeMissing
      activeDuplicate
      activeOctet
      activeShape
      activeLeadingZero
      missingData
      tooFewWitnesses
      inactiveDoesNotBlock
      disabledToleratesMissing
      quietWhenDisabled
      memberShipsPackages
      nonMemberQuiet
      dataEnabled
      witnessEnabled
      renderedFile4
      renderedFile5
      ;
  }
