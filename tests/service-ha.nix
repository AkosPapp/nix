# Service-HA rehearsal: a four-NODE VM test of the LIVE topology as it exists
# in prod today - two diskful data nodes (hp, akos01 identities, their
# recorded tailnet IPs) plus two diskless witnesses (pi1, pi2; pi3 is the
# deferred reserved id, inactive in the inventory and excluded from the mesh
# by the module itself). The ACTIVE topology is injected through the module's
# internal membersOverride seam (same device tests/service-ha-inventory.nix
# drives), so the renderer, the gate and the takeover chain run UNCHANGED
# code paths; nothing here weakens an assertion.
#
# tailscale: the module's ExecStartPre awaits this member's IP literally on
# `ip -o -4 addr show dev tailscale0`, so every node carries a WireGuard
# netdev NAMED tailscale0 (systemd-networkd .netdev/.network, keys generated
# deterministically for THIS test only) with its recorded 100.64/10 address,
# over the driver's private 192.168.1.0/24 underlay - hermetic, no host
# network. services.tailscale stays enabled so the tailscale MODULE exists
# (the gate's option-declaration probe) and its unit exists for
# drbd.service's requires=, but tailscaled is neutered (ExecStart=sleep): no
# real tailscale networking ever runs.
#
# Backing stores: prod uses /dev/zvol/zroot/ha/<res>. The renderer hardcodes
# that path (by design - byte-identical text everywhere), so the test boots a
# unit that stands up a loop-backed FILE at exactly that device path on the
# data nodes (sparse 1G under /var/lib/ha-drill). No ZFS in the VM; everything
# downstream (create-md, mkfs, promoter, bind) is the real code. omniroute
# gets the same loop treatment as an inert second resource - its mesh text
# must render anyway; the app itself (docker) is deliberately NOT in this
# test (shape proven by dry-eval, per the plan).
#
# vaultwarden is the REAL fleet option surface (MODULES.services.vaultwarden.
# enable, which manage's app-must-be-enabled assertion reads) backed by the
# stock services.vaultwarden unit; the fleet wrapper's sops/traefik pulls
# cannot decrypt committed fleet secrets from a test VM, so the test declares
# the option itself and runs the app with plain config. The takeover chain
# (drbd-reactor + placement TOML + systemd templates) is 1:1 with prod.
#
# Scenarios (HP_AKOS01_FAILOVER_PLAN.md "Verification" item 3, RUNBOOK §10):
#   S1 blank zvols: plain promote REFUSED ("Need access to UpToDate data")
#   S2 10.1 cutover on origin akos01: force-primary bootstrap, mkfs, seed,
#      PROMOTER-DRIVEN chain start (drbd-reactor is the only thing that ever
#      starts vaultwarden), marker via the bind view, /alive 200, hp catches
#      up Secondary/UpToDate
#   S3 witnesses: Diskless clients connected; quorum yes on both data hosts
#   S4 failover: hard-crash akos01 -> within bounds hp's promoter promotes,
#      app serves, marker READABLE (data proof)
#   S5 quorum loss: isolate the Primary from diskful peer AND both witnesses
#      -> writes fail (on-no-quorum io-error, never silently acked); ONE
#      witness returning does NOT restore quorum (tiebreakers retain, never
#      re-establish); diskful peer returning does -> IO resumes, resync
#   S6 start-only: origin rejoined UpToDate must NOT preempt the placement
#      back; `drbd-reactorctl evict --keep-masked` moves it by hand and the
#      data marker proves the move
# (all six implemented in tests/service-ha.py; S0-S6 measured GREEN
#  2026-12-21, see /tmp/ha-drill-test.txt for findings #7/#8)
#
# The kernel is the EXACT prod kernel (MODULES.system.hardenedKernel.enable):
# the rehearsal rehearses the module that prod boots.
#
# Run: nix build --no-link .#checks.x86_64-linux.service-ha
#      (or: nix build -f tests/service-ha.nix -o /tmp/ha-test; then
#       /tmp/ha-test/bin/nixos-test-driver)
# pkgs arrives from the flake (restricted-mode safe: a getFlake of our own
# dirty tree is not allowed inside a fresh nix build's eval).
{pkgs}: let
  lib = pkgs.lib;

  # ---- synthetic (but prod-recorded) mesh facts ----
  # priv/pub: WireGuard keys generated for THIS TEST ONLY (deterministic
  # x25519 over a "drill-wg-<name>" label) - they secure nothing real; the
  # IPs for pi1/pi2/hp/akos01 are the prod inventory values, which the
  # inventory itself already ships in cleartext.
  mesh = {
    akos01 = {
      nodeId = 1;
      role = "data";
      active = true;
      ip = "100.83.255.5";
      priv = "vGdXcPkz3G9W4kHhYq5ALXKOKSANIHtDp1u1tph30yY=";
      pub = "YwKaUTvzhpsg6OqPrl3vsOx4y4su6EjQb6nvk28FISk=";
    };
    hp = {
      nodeId = 0;
      role = "data";
      active = true;
      ip = "100.92.36.52";
      priv = "zMiXzknlPMvsuARlB4nbr9MrwiC69Y7lGctbdbh3ivs=";
      pub = "GXzInxEmUiTq0DAaNZtAVhn23WdV/mtMoeca/ic+kGE=";
    };
    pi1 = {
      nodeId = 2;
      role = "witness";
      active = true;
      ip = "100.77.244.21";
      priv = "7c9hx9+Okr4wlNejotikaXdui3KW2DZoJzp7WdVtBvM=";
      pub = "oS8XlvJhA2fn5BonDZcXId6NEEDczP2HAauwhHlWfHo=";
    };
    pi2 = {
      nodeId = 3;
      role = "witness";
      active = true;
      ip = "100.107.55.82";
      priv = "VvAVKMJcGYWgb2tpYFH47wqw3WnisY8cmhrzU/OFqto=";
      pub = "QttxhhV0W+aTPBV/WRZuW10VtiAD9QT5PxTkQrwzOSY=";
    };
    # reserved, inactive (prod doctrine: id 4 stays reserved, never rendered)
    pi3 = {
      nodeId = 4;
      role = "witness";
      active = false;
      ip = null;
    };
  };

  membersOverride =
    lib.mapAttrs (_: m: {
      inherit (m) nodeId role active ip;
    })
    mesh;

  # Driver underlay: nodes are numbered alphabetically on 192.168.1.0/24 via
  # the auto-assigned eth1 of virtualisation.vlans = [1] (network.nix:
  # 192.168.<vlan>.<nodeNumber>) - akos01=1, hp=2, pi1=3, pi2=4.
  underlay = {
    akos01 = "192.168.1.1";
    hp = "192.168.1.2";
    pi1 = "192.168.1.3";
    pi2 = "192.168.1.4";
  };

  tailscale0Module = name: {
    networking.firewall.allowedUDPPorts = [51820];
    systemd.network.enable = true;
    systemd.network.netdevs.tailscale0 = {
      netdevConfig = {
        Name = "tailscale0";
        Kind = "wireguard";
        Description = "drill stand-in for tailscale0 (WireGuard, synthetic tailnet IPs)";
      };
      # NOT in /etc: systemd-networkd drops privileges to the
      # systemd-network user and "Failed to read private key ... Permission
      # denied; ignoring network device" (measured twice: 0444 -> rejected
      # permissive-mode; 0600 root-owned -> unreadable by the user). The
      # file lands in networkd's own state dir, root:systemd-network 0640,
      # created at boot by the unit below.
      wireguardConfig = {
        PrivateKeyFile = "/var/lib/systemd/network/drill-wg-${name}.key";
        # must be explicit + match the peers' Endpoint port: without it WG
        # picks a random port (measured: "listening port: 33985" while every
        # peer dials 51820 -> 0 bytes received forever).
        ListenPort = 51820;
      };
      wireguardPeers =
        map
        (peer: {
          PublicKey = mesh.${peer}.pub;
          AllowedIPs = ["${mesh.${peer}.ip}/32"];
          Endpoint = "${underlay.${peer}}:51820";
        })
        (lib.attrNames (lib.filterAttrs (n: _: n != name) underlay));
    };
    # AllowedIPs alone does NOT install routes via networkd (measured:
    # tailscale0 up, "Network is unreachable" on the peer /32) - declare
    # host routes to every peer tailnet IP, kernel auto-scopes them link
    # on the NOARP wireguard device.
    # ONE .network for the iface: two units matching tailscale0 collide
    # (measured: the routes unit won and the interface came up with NO
    # address). Address + peer host routes together.
    systemd.network.networks."60-drill-tailscale0" = {
      matchConfig.Name = "tailscale0";
      address = ["${mesh.${name}.ip}/32"];
      routes = map (peer: {
        Destination = "${mesh.${peer}.ip}/32";
      }) (lib.attrNames (lib.filterAttrs (n: _: n != name) underlay));
    };
    # The (test-only, worthless) key is written at boot by a unit ordered
    # BEFORE networkd, root:systemd-network 0640 - readable by networkd's
    # sandboxed user, not world-readable.
    # networkd itself must Want+order-after the key writer (a bare before=
    # on the key unit creates no edge: networkd starts in the sysinit
    # phase and would race past it).
    systemd.services.systemd-networkd = {
      wants = ["ha-drill-wgkey.service"];
      after = ["ha-drill-wgkey.service"];
    };
    systemd.services."ha-drill-wgkey" = {
      description = "DRILL: install the synthetic tailscale0 WG key";
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = pkgs.writeShellScript "ha-drill-wgkey" ''
          set -eu
          install -d -m 0755 -o root -g systemd-network /var/lib/systemd/network
          umask 077
          printf '%s\n' '${mesh.${name}.priv}' > /var/lib/systemd/network/drill-wg-${name}.key.tmp
          chown root:systemd-network /var/lib/systemd/network/drill-wg-${name}.key.tmp
          chmod 0640 /var/lib/systemd/network/drill-wg-${name}.key.tmp
          mv -f /var/lib/systemd/network/drill-wg-${name}.key.tmp /var/lib/systemd/network/drill-wg-${name}.key
        '';
      };
    };
  };

  # The gate probes options.services.tailscale.package's DECLARATION, and
  # the module's drbd unit requires tailscaled.service. The real tailscale
  # module is deliberately NOT imported here: its package ships a unit file
  # that wins the /etc unit collision against any override, and its daemon
  # must never run in the drill (the WG tailscale0 above IS the mesh). This
  # stub provides exactly the two facts service-ha reads (measured live on
  # the first drill run: the real module's package unit collided and killed
  # drbd's start). Prod keeps the real tailscale module - its option-surface
  # identity is covered by the fleet's own eval checks.
  tailscalePresentModule = {
    options,
    pkgs,
    lib,
    ...
  }: {
    options.services.tailscale.package = lib.mkOption {
      type = lib.types.raw;
      default = pkgs.tailscale;
      internal = true;
    };
    config.systemd.services.tailscaled = {
      description = "DRILL: inert tailscaled stand-in (WG tailscale0 carries the mesh)";
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "simple";
        RemainAfterExit = true;
        ExecStart = "${pkgs.coreutils}/bin/true";
      };
    };
  };

  # Boot stand-in for the ZFS zvols: loop files at the exact rendered paths.
  # Required by and ordered before drbd.service: create-md runs INSIDE it on
  # the data nodes so `drbdadm up all` succeeds at first boot - the post-§9
  # steady state the §10 cutover starts from.
  backingModule = {
    systemd.services."ha-drill-backing" = {
      description = "DRILL: loop-backed stand-ins for /dev/zvol/zroot/ha/*";
      # units get systemd's minimal exec PATH, not the system profile
      # (measured first drill run: losetup "command not found" inside the
      # ExecStart script) - declare what the script calls.
      path = [pkgs.util-linux pkgs.drbd pkgs.coreutils];
      requiredBy = ["drbd.service"];
      before = ["drbd.service"];
      after = ["systemd-udev-settle.service" "systemd-tmpfiles-setup.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = pkgs.writeShellScript "ha-drill-backing" ''
          set -eu
          mkdir -p /var/lib/ha-drill /dev/zvol/zroot/ha
          for r in vaultwarden omniroute; do
            f=/var/lib/ha-drill/$r.img
            [ -e "$f" ] || truncate -s 1G "$f"
            dev=$(losetup -j "$f" | cut -d: -f1 || true)
            [ -n "''${dev:-}" ] || dev=$(losetup -f --show "$f")
            ln -sf "$dev" "/dev/zvol/zroot/ha/$r"
          done
          # blank md on first boot only (check-md: exit 20 = no valid md),
          # so VM restarts mid-test keep the on-disk DRBD state (and with it
          # the bitmap/sync facts) exactly like the real zvols would.
          for r in vaultwarden omniroute; do
            if ! drbdadm check-md "$r" >/dev/null 2>&1; then
              # --force: without it drbdmeta prompts "existing data found"
              # when the volume carries a filesystem, and a non-TTY unit
              # dies on its own prompt (measured on post-crash reboot).
              drbdadm create-md --force "$r"
            fi
          done
        '';
      };
    };
  };

  # The fleet option that manage's app-must-be-enabled assertion reads,
  # backed by the stock app unit (see header for the wrapper substitution).
  vaultwardenAppModule = {
    config,
    lib,
    pkgs,
    ...
  }: {
    options.MODULES.services.vaultwarden.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
    };
    config = lib.mkIf config.MODULES.services.vaultwarden.enable {
      services.vaultwarden = {
        enable = true;
        webVaultPackage = pkgs.vaultwarden.webvault;
        config = {
          ROCKET_ADDRESS = "127.0.0.1";
          ROCKET_PORT = config.PORTS.vaultwarden;
          SIGNUPS_ALLOWED = false;
          INVITATIONS_ALLOWED = false;
        };
      };
    };
  };

  # per-node import of the shared module with its two specialArgs bound in
  # place (the tester's per-node specialArgs is shared, not per node):
  # configName = self-membership key; nixosConfigurations satisfies the
  # inventory import's call signature exactly like the flake's fleet loop
  # (the membersOverride seam replaces the values; the import still
  # EVALUATES like prod).
  fakeInventoryPeers = lib.mapAttrs (_: m: {
    config.MODULES.networking.tailscale.hostIP = m.ip;
  }) (lib.filterAttrs (_: m: m.role == "data") mesh);
  serviceHaFor = name: {
    config,
    options,
    pkgs,
    lib,
    ...
  }:
    import ../modules/system/service-ha.nix {
      inherit config options pkgs lib;
      nixosConfigurations = fakeInventoryPeers;
      configName = name;
    };

  nodeModules = name: isData: [
    ../modules/networking/ports.nix
    (serviceHaFor name)
    ../modules/system/hardened-kernel.nix
    ../modules/system/hardened-config.nix
    vaultwardenAppModule
    tailscalePresentModule
    (tailscale0Module name)
    {
      imports = lib.optionals isData [backingModule];
      virtualisation = {
        vlans = [1];
        memorySize =
          if isData
          then 1024
          else 512;
        diskSize =
          if isData
          then 4096
          else 2048;
      };
      # the driver assigns static 192.168.1.x addresses on eth1; dhcpcd has
      # nothing to do and must not fight networkd (tailscale0 lives there)
      networking.useDHCP = false;
      environment.systemPackages = [
        pkgs.jq
        pkgs.curl
        pkgs.util-linux
        pkgs.nftables
        pkgs.wireguard-tools
      ];
      MODULES.system.hardenedKernel.enable = true;
      # the app runs on BOTH data nodes as candidates (takeover removes it
      # from the boot path; the promoter is the only starter)
      MODULES.services.vaultwarden.enable = isData;
      MODULES.system.serviceHa = {
        enable = true;
        membersOverride = membersOverride;
        manage = {
          vaultwarden = isData;
          omniroute = false;
        };
      };
    }
  ];
in
  pkgs.testers.runNixOSTest {
    name = "service-ha";
    nodes = lib.mapAttrs (n: m: {
      imports = nodeModules n (m.role == "data");
    }) (lib.filterAttrs (_: m: m.active) mesh);
    testScript = builtins.readFile ./service-ha.py;
  }
