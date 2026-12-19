# Weekly ZFS scrubbing + an alert door for it - a scrub that FAILS and a scrub that
# NEVER RUNS both reach the owner's Matrix DM.
#
# Fleet reality this fixes (measured 2026-12-17): akos01 kept zroot but no scrub timer
# at all (it does not ride profiles/zroot.nix; last scrub Nov 12, 35 days stale) and
# nothing on any host announced scrub errors or staleness.
#
# Two detection legs, one alert route:
#   * zed (already running fleet-wide) fires /etc/zfs/zed.d/scrub_finish-coroot-alert.sh
#     the moment a scrub ends -> errors are announced within seconds;
#   * an hourly zfs-scrub-check.timer runs the same script's `check` mode over every
#     pool - health, scan errors, stuck scans, and STALENESS (last successful scrub
#     older than staleAfter). zed cannot cover this leg: a broken/never-started scrub
#     emits no event, so only a periodic look catches "the timer died".
# Both legs POST a Coroot AlertTemplateValues payload to the coroot-alerts receiver
# (modules/services/coroot-alerts.nix) - the fleet's proven Matrix door today: Coroot
# alerts already arrive there as @coroot DMs to @akos (hp runs the receiver; configure.py
# registers exactly this webhook shape). No Alertmanager exists (jail.nix: "when
# Alertmanager lands") and the Prometheus rulesDir is runtime-syncthing state, not git,
# so a metric+rule route would alert nobody today.
#
# The webhook token rides the SAME sops secret coroot-alerts itself reads
# (MODULES.services.corootAlerts.tokenSecret, default "coroot/alerts_token"): the value
# is fleet-wide by contract there, so no second copy of the secret exists to rotate.
#
# Schedule: the module owns services.zfs.autoScrub (interval, default weekly) via
# mkForce, so one option - MODULES.system.zfsScrub.interval - is the calendar knob on
# every host that turns this on; profiles/zroot.nix's weekly line stays for legion5
# (which does not enable this module) and merges value-identically on hp. Hosts stagger
# by naming a weekday there ("Sat 03:00"); Persistent + RandomizedDelaySec stay in
# force. The zed hook shares zed's default script dir (zed.d) under a distinct
# filename - NixOS renders the stock zed.d entries through the same environment.etc
# attrset (pinned zfs.nix ~line 797), so the extra key merges cleanly.
{
  config,
  lib,
  pkgs,
  nixosConfigurations,
  configName,
  ...
}: let
  inherit (lib) mkOption mkIf types;
  cfg = config.MODULES.system.zfsScrub;

  # The receiver host, derived exactly like coroot-alerts.nix derives it from the flake's
  # own configs (AGENTS: cross-host facts flow through nixosConfigurations). microVM
  # guests see nixosConfigurations = {} and fold to no receiver -> the module refuses to
  # evaluate there if enabled (assertion), so it can never be silently mis-configured.
  receiverHosts = builtins.filter (h: nixosConfigurations.${h}.config.MODULES.services.corootAlerts.enable) (builtins.attrNames nixosConfigurations);
  receiverHost = builtins.head (receiverHosts ++ [null]);
  tailnetIP = h: nixosConfigurations.${h}.config.MODULES.networking.tailscale.hostIP or null;
  # Loopback when this host IS the receiver (no tailscale0 hairpin, and the tap never
  # sees the dial); the receiver's tailnet IP otherwise.
  alertUrl =
    if receiverHost == null
    then ""
    else if receiverHost == configName
    then "http://127.0.0.1:${toString config.PORTS.corootAlerts}/"
    else "http://${tailnetIP receiverHost}:${toString config.PORTS.corootAlerts}/";

  # Does coroot-alerts.nix itself declare (mount) the webhook token on THIS host? It
  # declares it under mkIf (receiverOn || serverOn); serverHalfActive is that module's
  # derived export of the server half. Reading the option is collision-safe by design
  # (readOnly + default, no recursion back into this module).
  corootAlertsMountsToken =
    config.MODULES.services.corootAlerts.enable
    || config.MODULES.services.corootAlerts.serverHalfActive;

  alertScript = ./zfs-scrub-alert.py;

  # The environment both entry points need, rendered as a drop-in EnvironmentFile.
  # Paths only - the token itself is mounted via LoadCredential by each unit.
  watcherEnv = pkgs.writeText "zfs-scrub-check.env" ''
    ZFS_SCRUB_ALERT_URL=${alertUrl}
    ZFS_SCRUB_ZPOOL=${config.boot.zfs.package}/sbin/zpool
    ZFS_SCRUB_STALE_AFTER=${toString cfg.staleAfter}
    ZFS_SCRUB_NOTIFY_SUCCESS=${
      if cfg.notifySuccess
      then "1"
      else "0"
    }
    ZFS_SCRUB_STATE_DIR=/var/lib/zfs-scrub-check
    # No token path here: systemd exports CREDENTIALS_DIRECTORY for the LoadCredential'd
    # units and the script defaults to $CREDENTIALS_DIRECTORY/webhook_token (a specifier
    # in this file's CONTENT would never expand - EnvironmentFile is read verbatim).
  '';

  # zed hook: a distinct filename, executed by zed's event dispatch for scrub_finish
  # events (it runs every executable <event>-*.sh in zed.d - the stock
  # scrub_finish-notify.sh is the same convention). zed exports ZEVENT_POOL; the hook
  # re-invokes the SAME evaluation script so the two legs cannot disagree about what
  # counts as broken (no second implementation, Rule 2). python3 is spelled with its
  # store path: zed execs the hook without this unit's PATH, and /usr/bin/env is not a
  # thing on NixOS (the receiver.py precedent).
  zedHook = pkgs.writeShellScript "zfs-scrub-alert-zed-hook" ''
    export ZFS_SCRUB_ALERT_URL=${lib.escapeShellArg alertUrl}
    export ZFS_SCRUB_ZPOOL=${lib.escapeShellArg "${config.boot.zfs.package}/sbin/zpool"}
    export ZFS_SCRUB_STALE_AFTER=${toString cfg.staleAfter}
    export ZFS_SCRUB_NOTIFY_SUCCESS=${
      if cfg.notifySuccess
      then "1"
      else "0"
    }
    export ZFS_SCRUB_STATE_DIR=/var/lib/zfs-scrub-check
    export ZFS_SCRUB_ALERT_TOKEN_FILE=${config.sops.secrets.${config.MODULES.services.corootAlerts.tokenSecret}.path}
    [ -n "''${ZEVENT_POOL:-}" ] || exit 9
    exec ${pkgs.python3}/bin/python3 ${alertScript} scrub-finish "$ZEVENT_POOL"
  '';
in {
  options.MODULES.system.zfsScrub = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Watch this host's ZFS scrubs: install the zed scrub_finish alert hook and the
        hourly staleness watcher that POST alerts to the coroot-alerts Matrix door.
        Requires some host to run MODULES.services.corootAlerts (the receiver).
      '';
    };

    interval = mkOption {
      type = types.str;
      default = "weekly";
      example = "Sat 03:00";
      description = ''
        Systemd calendar expression for the scrub itself (services.zfs.autoScrub.interval;
        see {manpage}`systemd.time(7)`). Defaults to plain "weekly" - which merges
        value-identically with profiles/zroot.nix's existing weekly line on hp/legion5
        (equal definitions of the same option are fine). Hosts stagger by naming a
        weekday ("Sat 03:00"): the stock unit's OnCalendar takes the expression verbatim,
        and Persistent + RandomizedDelaySec stay in force for offline catch-up. Keep
        staleAfter above one period's span.
      '';
    };

    staleAfter = mkOption {
      type = types.ints.unsigned;
      default = 9 * 86400;
      defaultText = lib.literalExpression "9 * 86400 # 9 days";
      description = ''
        Seconds after which "no successful scrub in this long" alerts. Defaults to one
        week's interval plus two days of catch-up slack (Persistent timers fire late
        after downtime; RandomizedDelaySec adds up to 6h) - raise it together with a
        longer services.zfs.autoScrub.interval.
      '';
    };

    notifySuccess = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Also post an info-severity Matrix note when a scrub finishes clean (weekly
        proof-of-life in the alert room). Off by default: the watcher's silence already
        IS the proof-of-life - it alerts the moment scrubs stop succeeding.
      '';
    };
  };

  config = mkIf cfg.enable {
    # The webhook token secret, declared here ONLY where coroot-alerts.nix does not
    # already declare it: that module mounts the token when the receiver OR the
    # server-half wiring runs on the host (its mkIf (receiverOn || serverOn) block), and
    # akos01 - the Coroot server - therefore already has it. Re-declaring the same
    # sops.secrets leaf from here would be the "attribute already defined" trap.
    sops.secrets.${config.MODULES.services.corootAlerts.tokenSecret} = mkIf (!corootAlertsMountsToken) {
      # Same value fleet-wide by coroot-alerts' own contract ("keep one value
      # fleet-wide" on its tokenSecret option) - we only read the mounted file.
      mode = "0400";
    };

    assertions = [
      {
        assertion = receiverHost != null;
        message = "MODULES.system.zfsScrub needs a coroot-alerts receiver: no flake host enables MODULES.services.corootAlerts.";
      }
      {
        assertion = config.boot.supportedFilesystems.zfs or false;
        message = "MODULES.system.zfsScrub.enable needs boot.supportedFilesystems.zfs (scrub alerts watch ZFS pools).";
      }
    ];

    environment.etc."zfs/zed.d/scrub_finish-coroot-alert.sh" = {
      source = zedHook;
    };

    # The scrub schedule itself. profiles/zroot.nix already declares weekly on
    # hp/legion5; the identical default merges value-identically there, and mkForce
    # keeps the merged value deterministic when a host staggers via cfg.interval (the
    # host then tunes the scrub ONLY through MODULES.system.zfsScrub.interval - the
    # stock option line in the profile is superseded by this module once it is on).
    services.zfs.autoScrub = {
      enable = lib.mkForce true;
      interval = lib.mkForce cfg.interval;
    };

    systemd.services.zfs-scrub-check = {
      description = "Watch ZFS scrub freshness/results and alert via coroot-alerts";
      after = ["network.target" "zfs-import.target"];
      serviceConfig = {
        Type = "oneshot";
        EnvironmentFile = watcherEnv;
        LoadCredential = ["webhook_token:${config.sops.secrets.${config.MODULES.services.corootAlerts.tokenSecret}.path}"];
        ExecStart = "${pkgs.python3}/bin/python3 ${alertScript} check";
        # The per-pool dedupe state (last alerted condition) survives reboots: systemd
        # owns the dir under /var/lib (StateDirectory), the script only writes inside it.
        StateDirectory = "zfs-scrub-check";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        # NO PrivateDevices: the watcher shells out to `zpool list`, whose libzfs
        # opens /dev/zfs - with the private /dev the check died on its first-ever
        # run (hp 2026-12-18 22:47:06: "/dev/zfs and /proc/self/mounts are
        # required"), and a BindPath cannot restore it under PrivateDevices'
        # closed device policy anyway. The rest of the jail stands.
        PrivateDevices = false;
        RestrictAddressFamilies = ["AF_INET"];
        RestrictNamespaces = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallFilter = ["@system-service"];
        CapabilityBoundingSet = "";
        UMask = "0077";
      };
    };
    systemd.timers.zfs-scrub-check = {
      description = "Hourly ZFS scrub freshness watch";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "10min";
        OnUnitActiveSec = "1h";
        RandomizedDelaySec = "5m";
      };
    };

    # Outbound edge doctrine (AGENTS, service-graph): this host's tap sees its OWN
    # outbound POSTs to the receiver - the dial must be declared or Suricata fires
    # SG-DRIFT on every scrub alert (coroot-alerts' own push edge is the precedent).
    MODULES.security.serviceGraph.allow = lib.optionals (receiverHost != null && receiverHost != configName) [
      {
        name = "zfs-scrub-alert-push";
        direction = "outbound";
        ports = [config.PORTS.corootAlerts];
        from = [(tailnetIP receiverHost)];
      }
    ];
  };
}
