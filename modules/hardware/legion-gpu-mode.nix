# legion-gpu-mode: choose the Lenovo Legion hardware GPU mux PER BOOT ENTRY
# (NixOS specialisation), not per Fn+Q power profile. Booting the plain entry
# runs dGPU mode (RTX drives the panel, unlock/CUDA as always); booting the
# "gpu-hybrid" entry arms hybrid/auto (Radeon iGPU drives the panel, the RTX
# sleeps until a CUDA app wakes it - ollama/blender keep working via offload).
# Fn+Q keeps doing what the firmware says (fans/power budget) and NEVER
# touches the GPU here (owner call 2026-12-12: mux must be independent of it).
#
# Hardware facts measured on legion5 2026-12-12 (each one closed an option):
#   - the eDP is muxed at firmware level: with igpumode=0 nvidia has
#     boot_vga=1 and owns card0-eDP-1; amdgpu has no connector to the panel,
#     so PRIME-style "iGPU displays, dGPU renders" is impossible in mode 0.
#     There is no vga_switcheroo and no live re-mux: the EC setting latches at
#     POST, so a mode change needs a reboot. Vantage on Windows reboots too.
#   - igpumode SHOW returns the ACTIVE mux mode, not the armed one: a write
#     is accepted silently and only reads back after the next POST. (Measured:
#     echo 1 -> readback 0 until reboot.) So "boot the other entry once to
#     arm, once more to land" - the boot-time arm makes every entry
#     self-stabilizing: whichever entry you boot, that boot re-arms its own
#     mode, so a stray arm (or the leftover Fn+Q-era one) is undone.
#   - EC modes (driver enum default/iGPUOnly/auto, issupportigpumode=3):
#       0 dGPU drives the panel (this fleet's default, gpu-unlock applies)
#       1 iGPU-only: the dGPU is POWERED OFF, not merely idle - no CUDA, no
#         nvidia at all in that boot
#       2 auto/hybrid: iGPU drives the panel; the dGPU wakes for work. This
#         is the only mode where "gpu off but still offloadable" exists.
#   - the dGPU only actually SLEEPS in mode 2 if the NVIDIA driver runtime-PMs
#     it: the gpu-hybrid specialisation therefore adds
#     nvidia.NVreg_DynamicPowerManagement=0x02 to its own kernel params
#     (install-grub builds each specialisation's entry from its OWN params -
#     verified in modules/hardware/nvidia-gpu-unlock.nix stockEntry 2026-10-29),
#     and hardware.nvidia.nvidiaPersistenced stays false (persistenced pins
#     the card awake, defeating the whole mode).
#
# Booting with the panel on the iGPU is clean by construction: amdgpu is in
# the initrd (console before any display server), gpu_unlock no-ops with "no
# supported card" if the dGPU is asleep/off (its known silent failure mode),
# the CDI generator's ExecCondition skips, and suspend/resume goes through
# amdgpu instead of the nvidia nvKmsResume oops path from the lid incidents.
# In hybrid the unlock generally does NOT stick across dGPU sleep (the wake
# resets the tensor selectors - same mechanism as the measured lid-close
# reset), so treat CUDA perf in that mode as stock-locked rate.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.MODULES.hardware.legionGpuMode;
  modeNames = {
    "0" = "dGPU (RTX drives the panel)";
    "1" = "iGPU-only (RTX powered off, no CUDA)";
    "2" = "hybrid (iGPU panel, RTX wakes for CUDA work)";
  };
in {
  options.MODULES.hardware.legionGpuMode = {
    enable = lib.mkEnableOption ''
      Boot-entry-driven Lenovo Legion GPU mux: a oneshot arms the EC igpumode
      to `bootMode` at every boot and a labelled specialisation boots the
      hybrid (iGPU desktop + dGPU offload) mode instead. Independent of the
      Fn+Q power profile. Needs the legion_laptop platform driver (nixpkgs
      lenovo-legion-module) and an unblacklisted amdgpu.
    '';

    bootMode = lib.mkOption {
      type = lib.types.enum ["0" "1" "2"];
      default = "0";
      description = "EC igpumode this system arms at boot: 0 = dGPU drives the panel, 1 = iGPU-only (dGPU powered off), 2 = hybrid/auto (iGPU panel, dGPU wakes for CUDA work). Applies at the NEXT POST; the unit re-arms it on every boot so the entry you boot is the mode you converge to.";
    };

    hybridEntry = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Add the labelled boot entry (specialisation) that arms hybrid mode: iGPU desktop with RTX offload for ollama/blender and NVIDIA runtime-PM so the card actually sleeps when idle.";
    };

    notifyUser = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Logged-in desktop user to toast through noctalia when the boot armed a DIFFERENT mode than it booted into (the mode lands only after one more reboot, so silence means no action needed).";
    };
  };

  config = lib.mkIf cfg.enable {
    # The panel can be muxed to the iGPU at boot, so the console needs the
    # driver from the initrd; probe it before nvidia so an iGPU boot gets a
    # console even when nvidia has no device to bind (it loads headless).
    boot.initrd.kernelModules = lib.mkBefore ["amdgpu"];

    systemd.services.legion-gpu-arm = {
      description = "Arm Legion GPU mux for this boot entry";
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "oneshot";
        # explicit interpreter: environment.etc files land 0444 and a direct
        # ExecStart of the symlink died 203/EXEC on the first legion5
        # activation 2026-12-12. The shebang line stays for hand-running it.
        ExecStart = "${pkgs.python3}/bin/python3 /etc/legion-gpu-arm.py";
      };
    };

    environment.etc."legion-gpu-arm.py".text = ''
      #!${pkgs.python3}/bin/python3
      """Arm the Legion EC GPU mux to the mode of THIS boot entry.

      Always writes BOOT_MODE to igpumode. SHOW returns the ACTIVE mux mode,
      never the armed one (measured 2026-12-12: a write only reads back after
      the next POST), so a skip-if-equal test cannot tell "already armed" from
      "armed differently, pending". If active and armed differ the user gets a
      toast: the entry's mode lands after one more reboot.
      """
      import os
      import subprocess
      import time

      BOOT_MODE = ${builtins.toJSON cfg.bootMode}
      MODE_NAMES = ${builtins.toJSON modeNames}

      NOTIFY_USER = ${builtins.toJSON cfg.notifyUser}


      def igpumode_paths():
          # resolve through the driver's bound-devices symlink: no guessing how
          # deep under /sys/devices PNP0C09:00 actually sits
          d = "/sys/bus/platform/drivers/legion"
          try:
              devs = os.listdir(d)
          except OSError:
              return []
          return [
              p
              for p in (os.path.join(d, x, "igpumode") for x in devs)
              if os.path.exists(p) and os.access(p, os.W_OK)
          ]


      def notify(summary, body):
          # noctalia's IPC lives on the user's Wayland/noctalia socket;
          # best-effort toast, never fatal for the arming.
          if not NOTIFY_USER:
              return
          try:
              import pwd

              runtime = f"/run/user/{pwd.getpwnam(NOTIFY_USER).pw_uid}"
              wayland = sorted(
                  f for f in os.listdir(runtime) if f.startswith("wayland-")
              )
              if not wayland:
                  return
              subprocess.run(
                  [
                      "${config.systemd.package}/bin/runuser",
                      "-u",
                      NOTIFY_USER,
                      "--",
                      "${pkgs.noctalia}/bin/noctalia",
                      "msg",
                      "notification-show",
                      summary,
                      body,
                  ],
                  env={
                      **os.environ,
                      "XDG_RUNTIME_DIR": runtime,
                      "WAYLAND_DISPLAY": wayland[0],
                  },
                  timeout=10,
                  check=False,
              )
          except Exception:
              pass


      def main():
          # the EC attribute appears once legion_laptop probes (WMI device)
          deadline = time.monotonic() + 60
          paths = []
          while time.monotonic() < deadline:
              paths = igpumode_paths()
              if paths:
                  break
              time.sleep(2)
          if not paths:
              print("legion-gpu-arm: no writable igpumode (legion_laptop missing?)", flush=True)
              return 1
          with open(paths[0]) as f:
              active = f.read().strip()
          # WRITE UNCONDITIONALLY. SHOW is the active mode, so active ==
          # BOOT_MODE does NOT mean the EC is armed for this entry - it can be
          # armed differently with the change pending (measured 2026-12-12: a
          # manual `echo 1` vanished from readback until the next POST). A
          # skip-if-equal optimisation would therefore let a stray arm survive
          # into the next boot. The write is idempotent and costs one WMI call.
          for p in paths:
              try:
                  with open(p, "w") as f:
                      f.write(BOOT_MODE)
              except OSError as e:
                  print(f"legion-gpu-arm: write {p}: {e}", flush=True)
                  return 1
          if active == BOOT_MODE:
              print(f"legion-gpu-arm: mode {BOOT_MODE} ({MODE_NAMES[BOOT_MODE]}) active; EC re-armed (no-op)", flush=True)
              return 0
          print(
              f"legion-gpu-arm: armed {BOOT_MODE} ({MODE_NAMES[BOOT_MODE]}); active was {active}",
              flush=True,
          )
          notify(
              "GPU mode armed",
              f"Booted mode: {MODE_NAMES.get(active, active)}. Armed for next boot: "
              f"{MODE_NAMES[BOOT_MODE]} - reboot once to land it.",
          )
          return 0


      if __name__ == "__main__":
          raise SystemExit(main())
    '';

    # The labelled "GPU hybrid" boot entry. Same mechanics as gpu-unlock's
    # stockEntry: booting it activates ITS /etc (whose arm script carries
    # bootMode "2"), and install-grub builds the entry from the child's own
    # kernel params, so only this boot mode carries the runtime-PM param.
    specialisation.gpu-hybrid = lib.mkIf (cfg.enable && cfg.hybridEntry) {
      inheritParentConfig = true;
      configuration = {
        MODULES.hardware.legionGpuMode.bootMode = lib.mkForce "2";
        # without driver runtime-PM the dGPU stays D0 even in EC auto mode,
        # i.e. the hybrid entry would save nothing; 0x02 = BCOFF/S0ix sleep
        # when no driver consumer holds the card.
        boot.kernelParams = ["nvidia.NVreg_DynamicPowerManagement=0x02"];
        boot.loader.grub.configurationName = "GPU hybrid (iGPU desktop, RTX offload)";
      };
    };
  };
}
