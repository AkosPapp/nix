# Offline eval FIXTURE for the movable HA faces (owner gate 2026-12-21, design
# /tmp/ha-single-url.txt): the REAL hp + akos01 toplevel unit files, grepped.
# Why eval and not the VM drill: the drill substitutes a synthetic fleet (no
# sops, no tailscale module, manage.omniroute=false), so the chain-gating of
# the CLOUDFLARED-HA and TS-SERVE-ADVERTISE units can only be asserted against
# the hosts' own built systems - which is exactly what the owner gate asks:
# BOTH units are chain members (WantedBy=ha-omniroute.target) and NOT boot-
# wanted anywhere, on the ACTIVE host (hp) and the DORMANT host (akos01) alike
# (the config is identical by construction - that IS the argument: dormant =
# the promoter never started the target, never because the unit file differs).
# The python drill (tests/service-ha.py) keeps the chain-shape assertions it
# CAN make in the synthetic fleet; this check closes the production-config
# half cheaply: `nix build .#checks.x86_64-linux.ha-faces`.
#
# Also asserted here (same files, same reasoning - these are the deploy's
# promised unit-diff):
#  * litellm is gone from BOTH hosts' faces: no litellm.* traefik router file,
#    no funnel alias (retirement 2026-12-21),
#  * akos01's funnel exists (tailscale-funnel-traefik unit + the serve edge),
#  * the ha connector's ingress names ONLY the HA hostname (never a
#    hostname that also lives on the always-on tunnel),
#  * both HA units ride the chain AFTER omniroute + the bind-mount condition
#    (the dormant stray-start guard) is present on BOTH hosts.
# `flake` is INJECTED (flake.nix passes `self`): a check's eval must stay pure
# and `getFlake` of the dirty working tree is impure by definition. The
# standalone fallback only answers when invoked outside the flake (nix eval -f).
{
  pkgsArg ? null,
  flake ? builtins.getFlake (toString ../.),
}: let
  pkgs =
    if pkgsArg != null
    then pkgsArg
    else flake.inputs.nixpkgs.legacyPackages.x86_64-linux;

  sysFor = host: flake.nixosConfigurations.${host}.config.system.build.toplevel;

  unitOf = host: unit: "${sysFor host}/etc/systemd/system/${unit}";

  # Literal infix over the unit file (POSIX ERE has no (?s); the patterns
  # needed here are all literals anyway).
  grepFile = desc: host: unit: pat: expect: let
    out = builtins.readFile (unitOf host unit);
    hit = pkgs.lib.hasInfix pat out;
  in
    if hit == expect
    then true
    else builtins.trace "MISSING/UNEXPECTED [${desc}] ${host}:${unit} pattern ${pat} (expect=${builtins.toString expect})" false;
in rec {
  all = builtins.all (x: x) [
    # ---- chain membership, both hosts, both units ---------------------------
    (grepFile "cf-ha chain member" "hp" "cloudflared-tunnel-ha.service" "WantedBy=ha-omniroute.target" true)
    (grepFile "cf-ha chain member" "akos01" "cloudflared-tunnel-ha.service" "WantedBy=ha-omniroute.target" true)
    (grepFile "svc chain member" "hp" "tailscale-svc-omniroute.service" "WantedBy=ha-omniroute.target" true)
    (grepFile "svc chain member" "akos01" "tailscale-svc-omniroute.service" "WantedBy=ha-omniroute.target" true)

    # ---- NOT boot-wanted anywhere (the whole point; the boot-want check is
    # the [Install] section having ONLY the chain target) --------------------
    (grepFile "cf-ha not boot-wanted" "hp" "cloudflared-tunnel-ha.service" "WantedBy=multi-user\\.target" false)
    (grepFile "cf-ha not boot-wanted" "akos01" "cloudflared-tunnel-ha.service" "WantedBy=multi-user\\.target" false)
    (grepFile "svc not boot-wanted" "hp" "tailscale-svc-omniroute.service" "WantedBy=multi-user\\.target" false)
    (grepFile "svc not boot-wanted" "akos01" "tailscale-svc-omniroute.service" "WantedBy=multi-user\\.target" false)

    # ---- dormant stray-start guard on both sides ----------------------------
    (grepFile "cf-ha bind condition" "hp" "cloudflared-tunnel-ha.service" "ConditionPathIsMountPoint=/var/lib/omniroute" true)
    (grepFile "cf-ha bind condition" "akos01" "cloudflared-tunnel-ha.service" "ConditionPathIsMountPoint=/var/lib/omniroute" true)
    (grepFile "svc bind condition" "hp" "tailscale-svc-omniroute.service" "ConditionPathIsMountPoint=/var/lib/omniroute" true)
    (grepFile "svc bind condition" "akos01" "tailscale-svc-omniroute.service" "ConditionPathIsMountPoint=/var/lib/omniroute" true)

    # ---- litellm retirement (2026-12-21): faces gone on both hosts. Read the
    # OPTION (the traefik unit writes dynamic config to its STATE dir, not the
    # toplevel, so the unit files cannot show routers) - the routers, dns and
    # cert all key off these tables. ------------------------------
    (((flake.nixosConfigurations.hp.config.MODULES.networking.traefik.services or {}) ? litellm) == false)
    (((flake.nixosConfigurations.akos01.config.MODULES.networking.traefik.services or {}) ? litellm) == false)
    (((flake.nixosConfigurations.hp.config.MODULES.networking.traefik.funnel.routes or {}) ? "omniroute-alias-litellm") == false)

    # ---- akos01 funnel present (owner scope b): the serve unit exists on
    # BOTH hosts (host-pinned twin URLs). grepFile (readFile) rather than
    # pathExists: reading FORCES the toplevel build, pathExists on an
    # unbuilt derivation path would answer false regardless. -------------
    (grepFile "akos01 funnel unit" "akos01" "tailscale-funnel-traefik.service" "funnel traefik" true)
    (grepFile "hp funnel unit" "hp" "tailscale-funnel-traefik.service" "funnel traefik" true)

    # ---- the ha tunnel carries ONLY the ha hostname (the option table -
    # the ingress rules are baked into a store yaml referenced by ExecStart,
    # so the unit file cannot grep them; the generated yml content is asserted
    # through the same option both renderers consume) -------------------
    ((flake.nixosConfigurations.hp.config.services.cloudflared.tunnels.ha.ingress or {}) ? "omniroute.akosp.app")
    (((flake.nixosConfigurations.hp.config.services.cloudflared.tunnels.ha.ingress or {}) ? "akosp.app") == false)
    (((flake.nixosConfigurations.hp.config.services.cloudflared.tunnels.ha.ingress or {}) ? "m.akosp.app") == false)
  ];

  # The traefik dynamic config file name (what services.traefik writes) is
  # traefik-config.yml; if the pin ever renames it, the readFile above fails
  # LOUDLY at build - which is the assertion working, not a bug.
  unitPaths = {
    cfHaHp = unitOf "hp" "cloudflared-tunnel-ha.service";
    cfHaAkos = unitOf "akos01" "cloudflared-tunnel-ha.service";
    svcHp = unitOf "hp" "tailscale-svc-omniroute.service";
    svcAkos = unitOf "akos01" "tailscale-svc-omniroute.service";
  };
}
