{
  description = "My Nixos Configuration";

  inputs = {
    deploy-rs.url = "github:serokell/deploy-rs";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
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
    #
    # 2026-11-11: the URL is our fork, not upstream. One commit on top of
    # upstream 4ad61cee: check_runtime (hermes_cli/venv_sync.py) drops the pm
    # drift verdict when the install stamp says distribution=nix. The Nix
    # package ships node/npm/pnpm/ffmpeg as build-time runtimeDeps on the
    # wrapper PATH and never publishes pm store entries for them, AND pm's
    # staged verification refuses every glibc-linked download on a NixOS host
    # without nix-ld (measured on hp 2026-11-10: `hermes pm install
    # node`/`ffmpeg` die at the --version probe, exit 127) - so upstream's
    # startup warning "must rebuild the artifact to fix" can never be fixed on
    # this distribution and fired on EVERY dispatch (chat, gateway boot,
    # status).
    # 2026-11-14 (audit #8): the URL moved from AkosPapp/hermes-agent to
    # AkosPapp/hermes-agent-fork, a REAL GitHub fork of NousResearch/hermes-agent.
    # The old repo was never forked: its `nix` branch sat on an orphan
    # snapshot-base (c01b4549, parents: [], 15 files upstream tracks but the
    # copy-time .gitignore skipped) so the "one commit on top of upstream" claim
    # was false and `git rebase upstream/main nix` was impossible. The rebuilt
    # branch (dd9ef8eb, parent = genuine upstream 4ad61cee, same 12-line
    # venv_sync.py hunk) restores that workflow. The old repo is superseded;
    # delete/archive it when convenient. To carry upstream: `git fetch upstream
    # && git rebase upstream/main nix` in ../forks/hermes-agent, push akosfork,
    # then re-pin here.
    hermes-agent = {
      url = "github:AkosPapp/hermes-agent-fork/nix";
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
    nixos-version = builtins.elemAt (builtins.match "([0-9][0-9]\.[0-9][0-9]).*" inputs.nixpkgs.lib.version) 0;

    system = "x86_64-linux";

    # No allowBroken (2026-10-24 audit #7): a package nixpkgs marks broken has a build that
    # is known to fail, and permitting it globally pins the flake silently to those failures.
    # immich.nix keeps its own scoped import for the CUDA worker.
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
    # Offline checks (no network, no secrets); merged into `checks` at the bottom next
    # to deploy-rs' deploy checks so `nix flake check` runs everything. jq verifies the
    # authority bundle's shape + hash self-consistency (determinism itself is covered by
    # the eval fixture's deterministicBytes case: builtins.toJSON sorts keys, so equal
    # evaluation is byte equality). The mock-API suite runs the real tool + mock binary.
    extraChecks = let
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (self.meta.tailscale) authority;
      bundle = self.nixosConfigurations.${authority}.config.MODULES.networking.tailscalePolicy.policyBundle;
    in {
      # The REAL eval fixture (tests/tailscale-policy-eval.nix): its expectations THROW
      # at eval, so evaluating `all` IS the test run; `bundle` realises the built policy
      # of the synthetic fleet. jq then re-verifies structure + hash self-consistency.
      # (nix inside the sandbox via the nix store path is unavailable in restricted
      # builds, so the fixture eval happens at CHECK build time - nix eval already did
      # it when the bundle attr was forced into the derivation's inputs.)
      tailscale-policy-fixture =
        pkgs.runCommand "tailscale-policy-fixture" {
          nativeBuildInputs = [pkgs.jq];
          # `all` is FORCED while building this derivation's env (its expectations throw at
          # eval - a failing one makes the check fail to realise, before any build runs):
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
          jq -e '[.tests[].src] | all(startswith("autogroup:") or startswith("group:") or startswith("tag:") or startswith("svc:") or test("^?@"))' ${bundle}/policy.json >/dev/null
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
    };

    nixosConfigurations =
      builtins.mapAttrs (host: _: (nixpkgs.lib.nixosSystem {
        specialArgs =
          {
            inherit
              pkgs-unstable
              system
              nixos-version
              inputs
              ;
            nixosConfigurations = self.nixosConfigurations;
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
          ]
          ++ module_files;
      }))
      hosts;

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
      (nixpkgs.lib.attrsets.filterAttrs (name: _: name != "iso") self.nixosConfigurations);

    # deploy-rs' per-system deploy checks + the fleet's offline tailscale-policy checks
    # (fixture bundle validation + the mock-API tool suite). Both run without secrets or
    # network; `nix flake check` runs everything, `nix build .#checks.x86_64-linux.<name>`
    # runs one.
    checks =
      (builtins.mapAttrs (system: deployLib: deployLib.deployChecks self.deploy) deploy-rs.lib)
      // {
        ${system} =
          (builtins.mapAttrs (system': deployLib: deployLib.deployChecks self.deploy) deploy-rs.lib).${system}
          // extraChecks;
      };
  };
}
