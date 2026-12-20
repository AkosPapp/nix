# The journal's disk cap, fleet-wide.
# journald ships with no fleet-size ceiling on NixOS: SystemMaxUse is unset, so
# the only bound is the partition. legion5's /var/log/journal reached 2.6G with
# nobody watching (measured 2026-12-17); a noisy service week later there is no
# free space to page on. One cap everywhere: 512M used, entries older than two
# weeks dropped. The fleet's long-term log store is Loki (hp hub, Alloy/loki
# spine ships journald there); the local journal is the last-two-weeks working
# set, so a cap loses nothing that is not already replicated.
#
# nixpkgs 26.11 REMOVED services.journald.extraConfig (mkRemovedOptionModule ->
# "Use services.journald.settings.Journal"); these are freeform [Journal] keys.
# Keys merge per-attribute, so a second module writing a DIFFERENT
# settings.Journal key composes fine; writing the SAME key would hard-conflict
# at eval, which is the desired loud failure.
# Require persistent storage explicitly: on 2026-12-19 legion5's fresh /var/log
# dataset lacked /var/log/journal, so Storage=auto lost both frozen boots.
#
# Off by default like every sibling here; each host that wants the cap flips it.
{
  config,
  lib,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;

  cfg = config.MODULES.system.journal;
in {
  options.MODULES.system.journal = {
    enable = mkEnableOption "the fleet journald disk cap (SystemMaxUse/MaxRetentionSec, modules/system/journal.nix)";

    maxUse = mkOption {
      type = types.str;
      default = "512M";
      example = "1G";
      description = "journald SystemMaxUse: total on-disk size of the persistent journal.";
    };

    maxRetention = mkOption {
      type = types.str;
      default = "2 weeks";
      example = "1month";
      description = "journald MaxRetentionSec: age past which journal entries are dropped (systemd.time(7) span).";
    };

    auditBridge = mkOption {
      type = types.bool;
      default = false;
      description = ''
        journald's native kernel-audit ingestion via systemd-journald-audit.socket,
        which duplicates every kernel audit record into the journal as
        _TRANSPORT=audit (NO _SYSTEMD_UNIT). Default off because the fleet already
        ships that stream once: audit-forward (modules/security/audit.nix)
        systemd-cat's the key-filtered records onto the journal, every Loki/Grafana
        consumer keys on unit=~"audit-forward.*" (verified: no dashboard queries the
        unit-less copy), and auditd owns the on-disk /var/log/audit ring
        independently. Measured hp 2026-12-18: the native copy ran 15.7 MB/h
        (every SYSCALL/CWD/PATH record, unfiltered) beside the forward copy's
        7.8 MB/h - pure journald/Loki write volume with zero consumers. Disabling
        only unsubscribes journald (see the unit override below); it deliberately
        does NOT use the journald.conf Audit= key: per journald.conf(5),
        Audit=false makes journald TURN OFF kernel auditing entirely - that would
        kill auditd's stream and the fleet's whole IDS spine, not just the copy.
        Flip true only where `journalctl _TRANSPORT=audit` itself must be a
        queryable surface.
      '';
    };

    seal = mkOption {
      type = types.bool;
      default = false;
      description = ''
        journald Seal: a keyed HMAC hash-chain per journal file so
        `journalctl --verify` can prove no entry was edited or removed. Cost: a
        per-record HMAC over the whole stream (files were KEYED-HASH on hp and
        legion5, measured 2026-12-17) plus sealed files cannot be repaired by
        journald after a power-loss partial write. Default off: the fleet treats
        the journal as a 512M/2-week working-set cache replicated to Loki, not
        evidence; flip per host only where a tamper-evident local log is actually
        required (with Seal=no, `journalctl --verify` just reports "not sealed").
      '';
    };
  };

  config = mkIf cfg.enable {
    # The auditBridge switch: journald's audit feed arrives ONLY through this
    # socket-activated netlink fd. journald.service carries After= but no
    # Requires/Wants on it (verified live), so disabling is boot-safe.
    # mkForce: nixpkgs pins enable=true at normal priority for every unit in
    # additionalUpstreamSystemUnits (boot/systemd/journald.nix lists this
    # socket), so a plain same-priority declaration is a loud eval clash;
    # this is the intended override seam.
    systemd.units."systemd-journald-audit.socket".enable = lib.mkForce cfg.auditBridge;

    services.journald.settings.Journal = {
      SystemMaxUse = cfg.maxUse;
      MaxRetentionSec = cfg.maxRetention;
      Storage = "persistent";
      Seal = lib.boolToString cfg.seal;
      # Compress stays at systemd's default (yes -> ZSTD, confirmed
      # COMPRESSED-ZSTD on hp's live headers 2026-12-17): already the best
      # write-reduction setting journald has, no knob needed. Rate limiting
      # likewise stays at the built-in 10000 msgs/30s - the fleet's chatty
      # units (split-dns et al.) were fixed at the source instead, not with a
      # limiter that would drop real signals during storms too.
    };
  };
}
