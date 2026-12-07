{
  config,
  pkgs,
  options,
  lib,
  ...
}: {
  options = {
    MODULES.system.gpg.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable GnuPG";
    };
  };

  config = lib.mkIf config.MODULES.system.gpg.enable {
    environment.systemPackages = with pkgs; [
      gnupg
      gpgme
      pinentry-tty
      pinentry-qt
      pinentry-all
      pinentry-rofi
    ];
    # 26.11: bare `gcr` removed (split into gcr_3/gcr_4 by GTK ABI). gcr_3 is the
    # GTK3 gcr-prompter this D-Bus activation always shipped; no GTK4 in this pinentry set.
    services.dbus.packages = with pkgs; [gcr_3];
    services.pcscd.enable = true;
    programs.mtr.enable = true;
    programs.gnupg.agent = {
      enable = true;
      enableSSHSupport = true;
    };
  };
}
