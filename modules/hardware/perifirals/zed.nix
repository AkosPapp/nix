{
  config,
  lib,
  ...
}: let
  cfg = config.MODULES.hardware.perifirals.zed;
in {
  options.MODULES.hardware.perifirals.zed.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Keep the Stereolabs ZED 2i capture camera (USB vendor 2b03) out of USB runtime suspend.";
  };

  config = lib.mkIf cfg.enable {
    # The default USB power policy (power/control=auto, ~2 s idle delay) runtime-suspends
    # the ZED whenever the UVC pipe is not streaming — churn and wake delay inside the
    # SDK's idle windows (first-open neural-depth optimization, retry gaps). Belt and
    # braces: control=on pins it awake; autosuspend=-1 also covers anything that resets
    # control to auto (the PM init race after add; power-profiles-daemon's profile
    # switches) — on the 2026-10-20 replug test the bare control=on write did not survive
    # re-enumeration. Both re-apply on every enumeration, which is what a replug is.
    # Kernel -71/-110 EPROTO around stream start is the cable/port, not PM.
    # capture/zed/run.sh checks before every docker run; usb_check.py link fails while a
    # positive autosuspend delay is armed.
    services.udev.extraRules = ''
      SUBSYSTEM=="usb", ATTR{idVendor}=="2b03", ATTR{power/control}="on", ATTR{power/autosuspend}="-1"
    '';
  };
}
