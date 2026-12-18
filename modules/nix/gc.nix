# Daily Nix store garbage collection.
#
# The command is `nix-collect-garbage --delete-older-than 1d`, and that matters
# beyond the gc itself: nix-collect-garbage first PRUNES profile generations
# older than the threshold, then collects. Generations are GC roots, so a plain
# `nix store gc` can never free what old generations pin - the store only
# shrinks when the generations go. Upstream's nix-gc.nix already wires this:
# its service is `exec nix-collect-garbage ${cfg.options}` (verified against
# the pinned 02c087f3fe67), so nix.gc.options carries the exact flag; no
# hand-rolled timer needed - nix-gc.service (oneshot) + nix-gc.timer
# (OnCalendar + Persistent=true) come from NixOS.
#
# Rollback caveat: deleting old generations deletes `nixos-rebuild switch
# --rollback`'s store paths. That is safe here because every enabled host has a
# second rollback path outside the store - hp/akos01 run hourly znapzend
# snapshots (1d=>1h tier, modules/system/znapzend.nix) and legion5 takes local
# zroot snapshots - so a bad generation stays reachable via `zfs rollback`;
# deploy-rs additionally keeps a GC root on the active profile, and anything a
# running unit references is a root too. The GC can never eat a live system.
#
# cachePrune covers what nix.gc never touches: /root/.cache/nix (fetcher/git
# cache, NOT the store) reached 38 GB unmanaged on akos01 (measured 2026-12-17) -
# every channel/registry/CI fetch adds dirs nothing removes.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;

  cfg = config.MODULES.nix.gc;
in {
  options.MODULES.nix.gc = {
    enable = mkEnableOption "automatic Nix store garbage collection (modules/nix/gc.nix)";

    dates = mkOption {
      type = types.str;
      default = "03:30";
      example = "weekly";
      description = "Calendar schedule for the GC run (systemd.time(7)); Persistent=true catches up missed runs.";
    };

    deleteOlderThan = mkOption {
      type = types.str;
      default = "1d";
      example = "7d";
      description = "Age passed to nix-collect-garbage --delete-older-than: older generations and store paths go.";
    };

    cachePrune = mkEnableOption ''
      the fetcher-cache + stale-gcroot sweep beside the store GC (sizing
      evidence in this file's header). Deletes fetcher cache dirs untouched for
      over a week and gcroots/auto symlinks whose target no longer exists; both
      are pure caches, so the sweep is self-healing and only costs a re-download.
    '';
  };

  config = mkIf cfg.enable {
    nix.gc = {
      automatic = true;
      dates = cfg.dates;
      options = "--delete-older-than ${cfg.deleteOlderThan}";
      persistent = true;
    };

    systemd.services.nix-cache-prune = mkIf cfg.cachePrune {
      description = "Prune stale nix fetcher cache dirs and broken auto-gcroots";
      # Separate unit rather than an extra ExecStart on nix-gc.service: nixpkgs
      # renders that one as `exec nix-collect-garbage ...`, and `exec` replaces
      # the process - a chained second line would never run.
      serviceConfig = {
        Type = "oneshot";
        ExecStart = pkgs.writeShellScript "nix-cache-prune" ''
          set -u
          # Fetcher/git cache dirs older than a week (dir mtime = last use).
          # The 2>/dev/null + || true only covers "the cache dir does not exist
          # yet" on a freshly provisioned box.
          ${pkgs.findutils}/bin/find /root/.cache/nix -maxdepth 1 -mindepth 1 -type d -mtime +7 \
            -exec ${pkgs.coreutils}/bin/rm -rf {} + 2>/dev/null || true
          # gcroots/auto entries whose target vanished (deleted profiles, retired
          # deploy-rs roots): a dangling symlink pins nothing and just accumulates.
          for l in /nix/var/nix/gcroots/auto/*; do
            [ -e "$(${pkgs.coreutils}/bin/readlink -f "$l" 2>/dev/null)" ] \
              || ${pkgs.coreutils}/bin/rm -f "$l"
          done
        '';
      };
    };

    systemd.timers.nix-cache-prune = mkIf cfg.cachePrune {
      wantedBy = ["timers.target"];
      # Same schedule as the GC it accompanies; Persistent=true matches nix.gc.
      timerConfig = {
        OnCalendar = cfg.dates;
        Persistent = true;
      };
    };
  };
}
