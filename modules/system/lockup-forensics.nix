{
  config,
  lib,
  ...
}: let
  cfg = config.MODULES.system.lockupForensics;
in {
  options.MODULES.system.lockupForensics = {
    enable = lib.mkEnableOption "kernel lockup diagnostics and EFI pstore crash capture";
    panicOnLockup = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Panic on watchdog-detected CPU lockups and reboot after 30 seconds; may interrupt recoverable stalls.";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.kernel.sysctl =
      {
        "kernel.watchdog" = 1;
        "kernel.nmi_watchdog" = 1;
        "kernel.hung_task_timeout_secs" = 60;
        "kernel.hung_task_warnings" = -1;
        # Keep blocked I/O diagnostic-only: a slow device need not be fatal.
        "kernel.hung_task_panic" = 0;
        "kernel.sysrq" = 24; # diagnostic dumps and sync, not forced crashes
      }
      // lib.optionalAttrs cfg.panicOnLockup {
        "kernel.softlockup_panic" = 1;
        "kernel.hardlockup_panic" = 1;
        "kernel.panic" = 30;
      };
    # Limit the dirty journal window before an abrupt power-off. systemd-pstore
    # already archives EFI crash records on the next boot.
    services.journald.settings.Journal.SyncIntervalSec = "15s";
  };
}
