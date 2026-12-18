# Periodic `docker system prune` for the fleet's docker hosts.
#
# Sibling of modules/nix/gc.nix: same shape (oneshot + Persistent timer, an age
# threshold as the only lever) because the problem is the same - engines never
# free anything on their own. hp measured 54GB reclaimable in images plus 3.8GB
# build cache on 2026-12-17, most of it dangling `omniroute:next` layers the
# nightly docker-images-update pull leaves behind and superseded version-pinned
# images (litellm, n8n, paperless, a 6-month-old 20GB robodog devcontainer pair).
#
# Why `-a` (all unused images, not just dangling): the hosts' containers are all
# declared via virtualisation.oci-containers, and prune never touches an image a
# container (running OR stopped) references - only genuinely unreferenced images
# go. After an image update the OLD pinned tag/digest is exactly that dead
# weight; without -a the versioned garbage (the bulk of hp's 54GB) is untouchable,
# since only the untagged leftovers are "dangling". Evidence gate held on both
# hosts 2026-12-17: `docker ps -a` shows zero stopped containers (hp: 1 running,
# akos01: 2 running), so no digest-pinned unit can lose its image to the sweep -
# coroot-clickhouse on akos01 runs a 22-month-old clickhouse:24.3 and prune -a
# leaves it alone precisely because the container references it.
#
# What -a CAN delete here is only images whose consumers are dormant: manual
# `docker compose`/devcontainer projects under ~/Projects (robodog etc.) - the
# next `compose up`/devcontainer open re-pulls or rebuilds them, a cost, not a
# breakage - and the `until` floor bounds even that: an image pulled for work
# this week is never eaten mid-project.
#
# NEVER `-v`: volumes hold state that is not re-creatable from a registry
# (coroot-clickhouse-data/-logs, coroot-data, n8n-sandbox-tls on hp;
# coroot-clickhouse-data/-logs on akos01). `system prune` without -v leaves all
# volumes in place, and that is non-negotiable for this module.
#
# Off by default like every sibling here; each docker host flips it.
{
  config,
  pkgs,
  lib,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;

  cfg = config.MODULES.virtualisation.docker-gc;

  # Follow the configured oci-containers backend, never assume docker - same
  # seam docker-images-update.nix uses.
  backend = config.virtualisation.oci-containers.backend;
  backendCmd =
    if backend == "docker"
    then "${config.virtualisation.docker.package or pkgs.docker}/bin/docker"
    else "${config.virtualisation.podman.package or pkgs.podman}/bin/podman";
in {
  options.MODULES.virtualisation.docker-gc = {
    enable = mkEnableOption "periodic docker system prune of unused images and build cache (modules/virtualization/docker-gc.nix); volumes are NEVER pruned";

    dates = mkOption {
      type = types.str;
      default = "sun 05:30";
      example = "weekly";
      description = "Calendar schedule for the prune run (systemd.time(7)); Persistent=true catches up missed runs. Default sits after the 04:15 docker-images-update pull so fresh images exist before the sweep looks at them.";
    };

    until = mkOption {
      type = types.str;
      default = "168h";
      example = "72h";
      description = "Age passed to --filter until=: only images/containers/build cache older than this are pruned, so anything pulled for live work in the last week survives even under -a (systemd.time(7) span).";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = backend == "docker";
        message = ''
          MODULES.virtualisation.docker-gc is written for the docker engine;
          virtualisation.oci-containers.backend is "${backend}".
        '';
      }
    ];

    systemd.services.docker-gc = {
      description = "Prune unused docker images and build cache (never volumes)";
      # Wakes docker if a host came up without it; insurance, not a boot dependency.
      requires = ["${backend}.service"];
      after = ["${backend}.service"];
      path = [backendCmd];
      serviceConfig = {
        Type = "oneshot";
      };
      # -f: unattended. -a: also unused (not just dangling) images - safe per the
      # header (referenced images are exempt by construction). No -v: EVER.
      script = ''
        ${backendCmd} system prune -f -a --filter until=${cfg.until}
      '';
    };

    systemd.timers.docker-gc = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = cfg.dates;
        RandomizedDelaySec = "30m";
        Persistent = true;
      };
    };
  };
}
