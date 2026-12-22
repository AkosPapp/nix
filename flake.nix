{
  description = "My Nixos Configuration";

  inputs = {
    deploy-rs = {
      url = "github:serokell/deploy-rs";
      # Deploy only calls into nixpkgs' lib for a few helpers; forcing it to its
      # own nixpkgs locked a whole second package set into every closure.
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Private source: the operator building hp needs authenticated GitHub access.
    gymlog = {
      url = "git+https://github.com/AkosPapp/gymlog.git";
      flake = false;
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Deliberately NOT follows=nixpkgs(-unstable) despite locking a stale 2025
    # nixpkgs: this fork's flake is from 2025-03 and its copilot-vim plugin
    # hard-references pkgs.nodejs-18_x, removed from both current branches -
    # following re-pins it onto a nixpkgs where it cannot even evaluate
    # (verified 2026-12-17 against both). Its `packages.default` (used by
    # profiles/global.nix) builds only against its own locked nixpkgs_3.
    my-nixvim.url = "github:PPAPSONKA/nixvim";
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";
    nixpkgs-unstable.url = "nixpkgs/nixos-unstable";
    nixpkgs.url = "nixpkgs/nixos-26.11";
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # 26.11 bump (2026-12-07): niri-flake@main is broken against current nixpkgs - its
    # package build hard-references `libdisplay-info_0_2`, which nixpkgs removed 2026-08-04
    # (the day of main's last commit; upstream has been silent since). Pin the open PR
    # #1853 head, which selects the libdisplay-info matching each niri source's Cargo.lock
    # (rebuilding 0.2 from freedesktop gitlab when required, using 0_3 otherwise).
    # Re-point at `github:sodiboo/niri-flake/main` once (if) sodiboo merges - upstream
    # issue #1851 tracks it.
    niri = {
      url = "github:bugeats/niri-flake/7e196a5ce0bf209d3aca844bb31edce5284d6484";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix_autobuild = {
      url = "github:AkosPapp/nix_autobuild";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # PLAN.md §6: firecracker microVMs. Follows this flake's nixpkgs so VM guests and the
    # host share one package set (microvm's modules are overlays on stock NixOS options).
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Upstream tracks nixos-unstable but their own flake.lock pins 02c087f3fe67; mirror
    # that pin here (2026-11-09) rather than following ours or letting it re-resolve:
    # nixpkgs-unstable f4a03c008967 carries the patchelf 0.19.2 -> 0.15.2 revert, and
    # hermes' nix/pm-packages.nix patches patchelf 0.19.2's source with the unreleased
    # NixOS/patchelf#672 fix - at 0.15.2 that patch fails 4/6 hunks, taking down every pm
    # tool (ripgrep/node/pnpm/ffmpeg) and with them hp's /etc. Bump this rev together
    # with `nix flake update hermes-agent` (take whatever THEIR flake.lock locks).
    # Pin the upstream parent of the former fork to keep the runtime and Nix
    # module unchanged apart from its downstream package-manager warning suppression.
    # Bumped to main@bdec7102 (2026-12-17, owner ask: newest version; previous
    # bump 442afe9d 2026-12-16) - their flake.lock still locks the same nixpkgs
    # 02c087f3f, so the override stays.
    hermes-agent = {
      url = "github:NousResearch/hermes-agent/bdec71028897427c0ac284bfadabf0449737725c";
      inputs.nixpkgs.url = "github:NixOS/nixpkgs/02c087f3fe673c9e317f206a627cb6b910336dbe";
    };
    # gpu-unlock (tensor-core throttle removal) as of 2026-10-28 only carries Nix packaging in
    # the still-open PR #186, so this pins that PR's head branch, not a release of the repo.
    # modules/hardware/nvidia-gpu-unlock.nix consumes the flake module behind an opt-in flag.
    # Re-point at `github:Zagitta/gpu-unlock` once (if) the PR merges.
    #
    # Rev matters per-CARD, not just per-PR (legion5 measured 2026-10-29): the branch's earlier
    # head was upstream 1.1.0, whose recipes.c covers GA10x + AD102 only, so it booted and
    # logged `gpu_unlock: no supported card at "0000:01:00.0"` for the RTX 4060 Laptop
    # (10de:28e0). The 2.0.0 rebase added AD107. When a card says "no supported card", check
    # kernel/gpu_unlock/recipes.c in THIS input for its device id before blaming power timing:
    #   nix-instantiate --eval --expr '<gpu-unlock>/kernel/gpu_unlock/recipes.c' --raw | grep 28e0
    gpu-unlock = {
      url = "github:bearice/gpu-unlock/nix-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    hermes-webui = {
      url = "github:nesquena/hermes-webui";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    deploy-rs,
    disko,
    microvm,
    nix_autobuild,
    nixpkgs,
    nixpkgs-unstable,
    self,
    sops-nix,
    ...
  } @ inputs: let
    # `\\.` not `\.`: the latter is an ill-defined Nix string escape (the warning
    # the CI logs showed on every eval 2026-12-16; a future Nix makes it an error).
    nixos-version = builtins.elemAt (builtins.match "([0-9][0-9]\\.[0-9][0-9]).*" inputs.nixpkgs.lib.version) 0;

    system = "x86_64-linux";

    # No allowBroken (2026-10-24 audit #7 - reasoning in profiles/global.nix). immich.nix
    # keeps its own scoped import for the CUDA worker.
    pkgs-unstable = import nixpkgs-unstable {
      inherit system;
      config = {
        allowUnfree = true;
      };
    };

    # Hosts are directories with a default.nix; hosts/vms/ (guest configs, no
    # default.nix) is the only non-machine directory.
    hosts =
      nixpkgs.lib.filterAttrs
      (name: type: type == "directory" && nixpkgs.lib.pathExists ./hosts/${name}/default.nix)
      (builtins.readDir ./hosts);

    module_files =
      builtins.filter
      (path: nixpkgs.lib.hasSuffix ".nix" (builtins.toString path))
      (
        (nixpkgs.lib.filesystem.listFilesRecursive ./modules)
        ++ (nixpkgs.lib.filesystem.listFilesRecursive ./profiles)
        ++ (nixpkgs.lib.filesystem.listFilesRecursive ./users)
      );
    # jq verifies the authority bundle's shape + hash self-consistency (determinism
    # itself is covered by the eval fixture's deterministicBytes case: builtins.toJSON
    # sorts keys, so equal evaluation is byte equality). The mock-API suite runs the
    # real tool + mock binary. Merged into `checks` at the bottom.
    extraChecks = let
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (self.meta.tailscale) authority;
      bundle = self.nixosConfigurations.${authority}.config.MODULES.networking.tailscalePolicy.policyBundle;
    in {
      # Service-HA rehearsal (plan Verification item 3): the live 4-member
      # DRBD mesh in isolated VMs - cutover, promoter chain, witness quorum.
      # KVM-gated by the tester itself (requiredFeatures.kvm auto-true for
      # VM nodes); deterministic and hermetic (synthetic WG mesh on the
      # driver's private underlay, no host network).
      service-ha = (import ./tests/service-ha.nix {inherit pkgs;}).test;
      # The movable-HA-faces eval gate (2026-12-21): real hp+akos01 unit files
      # assert the chain-gated connector/advertisement (WantedBy=ha-omniroute.target,
      # never multi-user, bind-mount condition) + the litellm retirement + the
      # akos01 funnel. Expectations THROW at eval via builtins.all, so BUILDING
      # this check IS the run (the fixture's traces name any failure).
      ha-faces = let
        fixture = import ./tests/ha-faces-eval.nix {
          pkgsArg = pkgs;
          flake = self;
        };
        evalGate = fixture.all;
      in
        # `${true}` interpolates as "1" (Nix bool-to-string), so the script
        # exits by literal code instead of comparing text. The interpolated
        # ingressValidate store path is an input derivation, so BUILDING this
        # check also runs cloudflared's own `tunnel ingress validate` over
        # the rendered HA ingress (2026-12-22 path-policy fix).
        pkgs.runCommand "ha-faces-eval" {} ''
          mkdir -p "$out"
          test -e ${fixture.ingressValidate}
          echo "ha-faces eval gate green (incl. cloudflared ingress validate)" > "$out/result"
          exit ${
            if evalGate
            then "0"
            else "1"
          }
        '';
      # The REAL eval fixture (tests/tailscale-policy-eval.nix): its expectations THROW
      # at eval, so evaluating `all` IS the test run; `bundle` realises the built policy
      # of the synthetic fleet.
      # (nix inside the sandbox via the nix store path is unavailable in restricted
      # builds, so the fixture eval happens at CHECK build time - nix eval already did
      # it when the bundle attr was forced into the derivation's inputs.)
      tailscale-policy-fixture =
        pkgs.runCommand "tailscale-policy-fixture" {
          nativeBuildInputs = [pkgs.jq];
          # `all` is FORCED while building this derivation's env - a failing expectation
          # makes the check fail to realise, before any build runs:
          fixtureAll = builtins.seq ((import ./tests/tailscale-policy-eval.nix {pkgsArg = pkgs;})).all "forced";
          fixtureBundle = ((import ./tests/tailscale-policy-eval.nix {pkgsArg = pkgs;})).bundle;
        } ''
          set -eu
          test "$fixtureAll" = forced
          # structural re-check of the fixture bundle's bytes
          jq -e '.grants | type == "array" and (length > 0)' "$fixtureBundle/policy.json" >/dev/null
          jq -e '.tests | type == "array" and (length > 0)' "$fixtureBundle/policy.json" >/dev/null
          jq -e '.tagOwners | has("tag:ops")' "$fixtureBundle/policy.json" >/dev/null
          # and the real fleet bundle (hp authority) - shape + hash self-consistency
          jq -e '.grants | type == "array" and (length > 0)' ${bundle}/policy.json >/dev/null
          jq -e '.tests | type == "array" and (length > 0)' ${bundle}/policy.json >/dev/null
          jq -e '.tagOwners["tag:management"] | length > 0' ${bundle}/policy.json >/dev/null
          jq -e '.tagOwners["tag:dns"] | length > 0' ${bundle}/policy.json >/dev/null
          jq -e '.hosts | length >= 3' ${bundle}/policy.json >/dev/null
          jq -e '(.hosts | keys) as $h | [.tests[].src] | all(startswith("autogroup:") or startswith("group:") or startswith("tag:") or startswith("svc:") or startswith("@") or IN($h[]))' ${bundle}/policy.json >/dev/null
          jq -e --slurpfile names ${bundle}/check-names.json '
            ($names[0] | length) >= ((.tests // []) | length)' ${bundle}/policy.json >/dev/null
          cmp <(sha256sum ${bundle}/policy.json | cut -d" " -f1) ${bundle}/sha256
          cmp <(sha256sum "$fixtureBundle/policy.json" | cut -d" " -f1) "$fixtureBundle/sha256"
          touch "$out"
        '';
      tailscale-sync-mocks =
        pkgs.runCommand "tailscale-sync-mocks" {
          nativeBuildInputs = [pkgs.python3];
        } ''
          set -eu
          export TAILSCALE_SYNC_TOOL=${./packages/tailscale-sync.py}
          export TAILSCALE_SYNC_TEST_DIR="$TMPDIR"
          python3 ${./tests/tailscale-sync-test.py} > "$out"
          grep -q "0 failed" "$out"
        '';
      # Recovery-coalescing suite for the coroot-alerts receiver (tests/
      # coroot-alerts-batch-test.py): boots the real receiver in DRY-RUN mode on
      # loopback with synthetic payloads - no homeserver, no real webhook.
      coroot-alerts-batch =
        pkgs.runCommand "coroot-alerts-batch" {
          nativeBuildInputs = [pkgs.python3];
        } ''
          set -eu
          export COROOT_ALERTS_RECEIVER=${./modules/services/coroot-alerts/receiver.py}
          python3 ${./tests/coroot-alerts-batch-test.py} > "$out"
          grep -q "0 failed" "$out"
        '';
    };

    # The x86 fleet. Modules' cross-host specialArgs see ONLY this set: every
    # fleet-wide module (tailscale-policy, syncthing, immich, coroot*) iterates
    # attrNames nixosConfigurations and reads MODULES.* off each entry, so a
    # witness leaking in there would fail fleet eval on options it never
    # imports. (Was spelled `self.nixosConfigurations`; the let-binding keeps
    # that identity for the fleet while the flake output also carries the
    # aarch64 witnesses below.)
    fleetConfigurations =
      builtins.mapAttrs (host: _: (nixpkgs.lib.nixosSystem {
        specialArgs =
          {
            inherit
              pkgs-unstable
              system
              nixos-version
              inputs
              ;
            nixosConfigurations = fleetConfigurations;
            # PLAN.md §6: microVM configs for modules/vm/microvm-host.nix (self-reference,
            # lazy - hosts that disable the microvm host never force it).
            microvmConfigurations = self.microvmConfigurations;
            configName = host;
          }
          // inputs;
        modules =
          [
            ./hosts/${host}
            sops-nix.nixosModules.sops
            disko.nixosModules.disko
            nix_autobuild.nixosModules.nix_autobuild
            inputs.hermes-agent.nixosModules.default
            inputs.hermes-webui.nixosModules.default
          ]
          ++ module_files;
      }))
      hosts;

    # Diskless DRBD witnesses (Pi 3B+, service-HA plan): separate nixosSystem
    # loop - aarch64-linux, stock sd-image module, no sops/disko/nix_autobuild/
    # fleet-module wiring. Their specialArgs see the x86 fleet one-way
    # (hosts/witnesses/pi.nix reads hp/akos01 hostIP); the fleet never sees
    # them, so the recursion stops here. Same isolation precedent as
    # microvmConfigurations below.
    witnessConfigurations =
      builtins.mapAttrs
      (
        name: module:
          nixpkgs.lib.nixosSystem {
            system = "aarch64-linux";
            specialArgs = {
              pkgs-unstable = null; # witnesses never reference the unstable set
              system = "aarch64-linux";
              inherit nixos-version;
              nixosConfigurations = fleetConfigurations;
              microvmConfigurations = {};
              configName = name;
            };
            modules = [
              "${nixpkgs}/nixos/modules/installer/sd-card/sd-image-aarch64.nix"
              module
            ];
          }
      )
      # One shared profile (pi.nix); the flake key IS the box's identity,
      # passed to the module as configName (hostname, image name, DRBD `on`
      # name). Per-name files only carry the card's per-box twist (DRBD
      # enable, GO 2026-12-21: pi1/pi2 active members on, pi3 reserved off -
      # enabling an inactive member trips the module's fail-closed assert).
      {
        pi1 = ./hosts/witnesses/pi1.nix;
        pi2 = ./hosts/witnesses/pi2.nix;
        pi3 = ./hosts/witnesses/pi3.nix;
      };
  in {
    formatter.${system} = nixpkgs.legacyPackages.${system}.alejandra;

    # The fleet's Tailscale policy bundle (secret-free, deterministic): the flake-level
    # META options name the authority, and the package builds the SAME derivation the
    # authority's config renders - so `nix build .#tailscale-policy-bundle` works from a
    # checkout on any machine, and `nix run .#tailscale-sync -- check` needs no root.
    meta = {
      tailscale = {
        authority = "hp";
        tailnet = "tail546fb";
      };
    };

    packages.${system} = let
      inherit (self.meta.tailscale) authority tailnet;
      bundle = self.nixosConfigurations.${authority}.config.MODULES.networking.tailscalePolicy.policyBundle;
    in {
      tailscale-policy-bundle = bundle;
      tailscale-sync = nixpkgs.legacyPackages.${system}.callPackage ./packages/tailscale-sync.nix {};
      lathe = nixpkgs.legacyPackages.${system}.callPackage ./packages/lathe.nix {};
      # Offline promoter placement for the hp/akos01 pair (hosts/ha-placement.nix);
      # `nix build .#ha-placement` renders it without touching a live node.
      ha-placement =
        (import ./hosts/ha-placement.nix {
          pkgs = nixpkgs.legacyPackages.${system};
        }).farm;
    };

    apps.${system} = {
      # `nix run .#cloudflare-config` - the whole Cloudflare one-time setup (login, tunnel,
      # sops secrets, UUID into the host config, DNS routes) in one rerunnable command;
      # rerunning it is also how the secrets are refreshed. packages/cloudflare-config.sh.
      cloudflare-config = {
        type = "app";
        program = let
          pkgs = nixpkgs.legacyPackages.${system};
        in "${pkgs.writeShellApplication {
          name = "cloudflare-config";
          runtimeInputs = [
            pkgs.git
            pkgs.cloudflared
            pkgs.jq
            pkgs.nix
            pkgs.sops
          ];
          text = builtins.readFile ./packages/cloudflare-config.sh;
        }}/bin/cloudflare-config";
      };
      # The tailnet policy writer (RUNBOOK-tailscale-policy.md). `check`/`render` need no
      # credentials; only hp's sudo'd `apply` ever mutates the tailnet.
      tailscale-sync = {
        type = "app";
        program = "${self.packages.${system}.tailscale-sync}/bin/tailscale-sync";
      };
      # `nix run .#flash-pi -- piN /dev/sdX` - verify + flash one witness image
      # onto a whole disk, full readback (RUNBOOK-pi-witnesses.md §2). Images live
      # OUTSIDE the store ($PI_DELIVERY, default $HOME/Projects/pi-delivery); sudo
      # is the host setuid wrapper, not nixpkgs. scripts/flash-pi.sh.
      flash-pi = {
        type = "app";
        program = let
          pkgs = nixpkgs.legacyPackages.${system};
        in "${pkgs.writeShellApplication {
          name = "flash-pi";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.util-linux
            pkgs.zstd
            pkgs.pv
            pkgs.gawk
            pkgs.jq
          ];
          text = builtins.readFile ./scripts/flash-pi.sh;
        }}/bin/flash-pi";
      };
    };

    # Fleet (x86) + the three aarch64 witnesses. A bare `.name` flake attribute
    # (nixosConfigurations = ...) cannot be used here because both loops live in
    # the let already; this join is the one the fleet modules' self-reference
    # history expects. deploy.nodes below iterates fleetConfigurations only, so
    # no Pi is ever ssh-activated.
    nixosConfigurations = fleetConfigurations // witnessConfigurations;

    inherit witnessConfigurations;

    # PLAN.md §6: firecracker guests live here, NOT in nixosConfigurations - deploy-rs
    # iterates nixosConfigurations and must never try to ssh-activate a VM from the host
    # list; the microvm host module starts them from its side.
    microvmConfigurations = {
      vm-agents = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {
          inherit system inputs;
          pkgs-unstable = null; # guests never reference the unstable set
          nixos-version = nixos-version;
          nixosConfigurations = {};
          microvmConfigurations = {};
          configName = "vm-agents";
        };
        modules = [./hosts/vms/vm-agents.nix];
      };
    };

    deploy.nodes =
      builtins.mapAttrs (host: config: {
        hostname = host;
        # The magic-rollback waiter starts counting when activation begins, and hp's
        # unit-start phase (postgres, docker-coroot, ollama, the microVMs, ...) runs
        # well past deploy-rs' 30s default - a healthy 2026-10-26 switch was rolled
        # back for taking ~2min. 10min keeps the safety net without eating itself.
        confirmTimeout = 600;
        profiles.system = {
          sshUser = "root";
          user = "root";
          path = deploy-rs.lib.${system}.activate.nixos config;
          # Build on the target (hp is fast enough and already has the substitutes; the laptop
          # does not have to ship the closure).
          remoteBuild = true;
        };
      })
      # fleetConfigurations, NOT the merged nixosConfigurations: the aarch64
      # witnesses are never deploy-rs targets (x86 activate closure + root ssh
      # against an SD-card node would be nonsense; rebuilds ship as images).
      (nixpkgs.lib.attrsets.filterAttrs (name: _: name != "iso") fleetConfigurations);

    # deploy-rs' per-system deploy checks + extraChecks above; both run offline.
    # `nix flake check` runs everything, `nix build .#checks.x86_64-linux.<name>` runs one.
    checks =
      (builtins.mapAttrs (system: deployLib: deployLib.deployChecks self.deploy) deploy-rs.lib)
      // {
        ${system} =
          (builtins.mapAttrs (system': deployLib: deployLib.deployChecks self.deploy) deploy-rs.lib).${system}
          // extraChecks;
      };
  };
}
