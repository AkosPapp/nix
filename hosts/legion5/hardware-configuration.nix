{
  config,
  lib,
  modulesPath,
  pkgs,
  ...
}: {
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
    ./disko.nix
  ];

  config = {
    boot = {
      loader = {
        grub = {
          enable = true;
          efiSupport = true;
          device = "nodev";
          useOSProber = true;
          # measured 2026-10-31: /boot is a 1 GiB vfat ESP and GRUB copies every
          # generation's kernel+initrd into /boot/kernels (forced by install-grub.pl
          # since / and /boot are separate); this filled it (31 gens x up to 191 MB
          # initrd) and the boot-loader install died mid-copy, so its own cleanup
          # of stale kernels never ran and switch could never recover. nixpkgs'
          # default limit here is 100 ("all of them"). 4 gens ~= 4*(13 MB kernel +
          # 191 MB initrd) = ~820 MB worst case, leaving headroom on the ESP.
          configurationLimit = 4;
        };
        efi. canTouchEfiVariables = true;
      };
      kernelParams = [
        # amdgpu deliberately NOT blacklisted (owner ask 2026-12-12): the Fn+Q
        # profile drives the hardware mux via MODULES.hardware.legionGpuMode,
        # which needs the iGPU live to drive the panel in iGPU-only boots. The
        # blacklist dated from the 2025-03 initial import, before the
        # gpu-unlock/nvidia-open era, and its only effect was to make the
        # prime block below inert.
        #  "nvidia.NVreg_PreserveVideoMemoryAllocations=1"
        #  "nvidia.NVreg_TemporaryFilePath=/var/tmp"
      ];
    };

    PROFILES.zroot.enable = true;

    fileSystems = {
      "/boot" = {
        fsType = "vfat";
        options = ["fmask=0022" "dmask=0022"];
      };
    };

    swapDevices = [
      {device = "/dev/disk/by-label/NIXOS_SWAP";}
    ];

    networking = {
      networkmanager.enable = true;
    };
    hardware.cpu.amd.updateMicrocode =
      lib.mkDefault config.hardware.enableRedistributableFirmware;

    powerManagement.cpuFreqGovernor = "performance";
    hardware.cpu.x86.msr.enable = true;
    hardware.cpu.x86.msr.settings.allow-writes = "on";

    environment.systemPackages = with pkgs; [
      nvitop
    ];
    environment.sessionVariables = {
      WLR_NO_HARDWARE_CURSORS = "1"; # Common fix for NVIDIA + Wayland
    };
    # ++ [config.hardware.nvidia.package];

    # boot.initrd.kernelModules = ["nvidia"];
    # boot.extraModulePackages = [config.hardware.nvidia.package];
    hardware.graphics.enable = true;
    services.xserver.videoDrivers = [
      "modesetting"
      "nvidia"
    ];
    hardware.nvidia = {
      # Modesetting is required.
      modesetting.enable = true;

      # Nvidia power management. Experimental, and can cause sleep/suspend to fail.
      # Enable this if you have graphical corruption issues or application crashes after waking
      # up from sleep. This fixes it by saving the entire VRAM memory to /tmp/ instead
      # of just the bare essentials.
      powerManagement.enable = lib.mkForce true;

      # Fine-grained power management. Turns off GPU when not in use.
      # Experimental and only works on modern Nvidia GPUs (Turing or newer).
      powerManagement.finegrained = false;

      # Use the NVidia open source kernel module (not to be confused with the
      # independent third-party "nouveau" open source driver).
      # Support is limited to the Turing and later architectures. Full list of
      # supported GPUs is at:
      # https://github.com/NVIDIA/open-gpu-kernel-modules#compatible-gpus
      # Only available from driver 515.43.04+
      # OPEN since 2026-12-11: the proprietary kernel module's ACPI notify handler
      # corrupts its own RM alternate stack when Notify() calls overlap (kernel >=
      # 6.8 lets them run in parallel on several CPUs; NVIDIA/open-gpu-kernel-modules#1627
      # documents the exact oops family, proprietary-only - the open build does not
      # use the shared alternate stack). Measured on legion5 2026-12-07 19:55 +
      # 2026-12-11 16:01: "BUG: kernel NULL pointer dereference" / "unable to handle
      # page fault" in rm_acpi_notify+0x18b on the kacpi_notify workqueue - the same
      # events a lid close/dock/AC plug generates on this board - plus the follow-on
      # wedges: nvidia-modeset blocked 122s+ (2026-12-08), an nvKmsResume oops in
      # nvidia-sleep.sh (2026-11-30), and the "screen stays black after lid close,
      # VT switch fixes it" symptom. mkForce: modules/hardware/nvidia.nix fleet-
      # assigns open = false; hp has no GPU, legion5 is the only NVIDIA host.
      open = lib.mkForce true;

      #nvidiaPersistenced = true;
      # The open kernel modules REQUIRE GSP (nixpkgs asserts it); was false from
      # the "try false first for stability" era of the proprietary module.
      gsp.enable = true;

      # Enable the Nvidia settings menu,
      # accessible via `nvidia-settings`.
      nvidiaSettings = lib.mkForce true;

      # Optionally, you may need to select the appropriate driver version for your specific GPU.
      package = config.boot.kernelPackages.nvidiaPackages.latest;
      # The old prime.sync block is gone (2026-12-12): the eDP is muxed to one
      # GPU at firmware level (nvidia in default mode, the iGPU in iGPU-only
      # mode - modules/hardware/legion-gpu-mode.nix), so PRIME is never in
      # play on this panel; and with amdgpu blacklisted it was dead code.
    };

    # Console-root password from sops, distinct from the akos account's (2026-10-24 audit #1;
    # the old hash was committed and shared with hp's root and akos). Rotate:
    #   sops set sops/secrets.yaml '["passwords","root"]' '"$(mkpasswd -m yescrypt)"'
    # and re-deploy. neededForUsers: users-activation runs before sops' normal phase.
    sops.secrets."passwords/root" = {
      neededForUsers = true;
      mode = "0400";
    };
    users.users.root.hashedPasswordFile = config.sops.secrets."passwords/root".path;
  };
}
