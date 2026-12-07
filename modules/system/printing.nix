{
  config,
  pkgs,
  lib,
  ...
}: {
  options = {
    MODULES.system.printing.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable printing support";
    };
  };

  config = lib.mkIf config.MODULES.system.printing.enable {
    services.printing = {
      enable = true;
      drivers = with pkgs; [
        gutenprint
        canon-cups-ufr2
        cups-filters
        pkgs.samsung-unified-linux-driver_4_01_17
        ptouch-driver
      ];
    };

    hardware.sane.enable = true;
    hardware.sane.extraBackends = with pkgs; [
      samsung-unified-linux-driver_4_01_17
    ];

    environment.systemPackages = with pkgs; [
      hplipWithPlugin
      # xsane dropped at the 26.11 bump: it builds against gtk2, which 26.11 marks
      # broken (removal before 27.05, NixOS/nixpkgs#410814) and its new problems
      # framework refuses to evaluate. simple-scan below is the maintained frontend.
      simple-scan
      dbus
      cups-pk-helper
      avahi
      libjpeg
      libthreadar
      libusb1
      sane-airscan
      libtool
      python313Packages.notify2
      sane-backends
    ];

    services.avahi = {
      enable = true;
      nssmdns4 = true;
    };
  };
}
