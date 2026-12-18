{
  config,
  pkgs,
  lib,
  pkgs-unstable,
  ...
}: {
  options = {
    USERS.akos.enable = lib.mkOption {
      default = false;
      type = lib.types.bool;
      description = "Enable the user akos";
    };
  };

  config = lib.mkIf config.USERS.akos.enable {
    # Deliberately-accepted vulnerable pins (2026-10-24 audit #7):
    # - electron-39.8.10: logseq (retired 2026-12-17) was this pin's only user;
    #   kept until an eval proves nothing else in the profile still builds on
    #   electron_39 - dropping the entry takes any electron_39 app down with an
    #   eval error.
    # - firefox-esr-140-bin (26.11 bump): zotero 10.0.9 hardcodes its EOL ESR140
    #   (reached end-of-life 2026-10-13; pkgs/by-name/zo/zotero/package.nix calls
    #   firefox-esr-140-bin.nix directly - no switchable newer-ESR variant exists).
    #   The pin is version-pinned, so every ESR bump needs the string updated.
    # Everything else audit #7 flagged is gone: the global allowBroken in
    # profiles/global.nix and the allowBroken of flake.nix's pkgs-unstable.
    nixpkgs.config.permittedInsecurePackages = [
      "electron-39.8.10"
      "firefox-esr-140-bin-unwrapped-140.17.0esr"
    ];

    services.input-remapper.enable = true;
    services.input-remapper.enableUdevRules = true;

    programs.nix-ld.enable = true;
    programs.nix-ld.libraries = with pkgs; [
      stdenv.cc.cc.lib # libstdc++, libgcc_s
      zlib
      openssl
      icu
      curl
      libunwind
    ];

    users.users.akos = {
      isNormalUser = true;
      shell = pkgs.zsh;
      description = "Papp Akos";
      extraGroups = [
        "dialout"
        "networkmanager"
        "wheel"
        "libvirtd"
        "docker"
        "input"
        "uinput"
        "plugdev"
        "vboxusers"
        "openrazer"
        "scanner"
        "lp"
        # Capture without root: programs.wireshark (enabled below) setcaps the
        # dumpcap wrapper for THIS group only; membership alone did nothing
        # until the module existed (dialog "CAP_NET_RAW may be required",
        # legion5 2026-12-18). Needs a re-login after the switch.
        "wireshark"
      ];
      # Was a committed yescrypt hash shared verbatim with root on hp and legion5
      # (2026-10-24 audit #1). The value is a sops secret now, distinct from root's, and the
      # exposed password is rotated. neededForUsers because the users-activation script reads
      # this file before sops' normal activation phase runs. mutableUsers = false means
      # `passwd` does NOT survive a rebuild: rotate by
      #   sops set sops/secrets.yaml '["passwords","akos"]' '"$(mkpasswd -m yescrypt)"'
      # (in this repo, as a recipient) and re-deploying.
      hashedPasswordFile = config.sops.secrets."passwords/akos".path;
      # The herdr HUB's outbound key (hp; private half lives ONLY in sops there, mounted by
      # MODULES.services.herdr.sshKeySecret) is trusted for akos too, because hp's catalog
      # row for this laptop is machines.legion5.user = "akos" (hosts/hp/default.nix): the
      # phone-driven hub must reach akos's herdr server - where this laptop's agents
      # actually live - not root's empty one here. Public half only; same human owns both
      # ends; revocation = delete the line, redeploy.
      openssh.authorizedKeys.keys = [
        (lib.removeSuffix "\n" (builtins.readFile ./herdr-hub.pub))
        (lib.removeSuffix "\n" (builtins.readFile ./herdr-mobile.pub))
      ];
    };
    sops.secrets."passwords/akos" = {
      neededForUsers = true;
      mode = "0400";
    };
    nix.settings.trusted-users = ["akos"];
    programs.zsh.enable = true;
    # The NixOS capture story: group + security.wrappers.dumpcap
    # (cap_net_raw,cap_net_admin+eip, group wireshark, g+x). package is the
    # GUI so the wrapper wraps the very dumpcap the GUI spawns, not the
    # module's wireshark-cli default - a CLI/GUI split would leave the GUI
    # calling its own un-capped dumpcap.
    programs.wireshark = {
      enable = true;
      package = pkgs.wireshark;
    };
    services.gnome.gnome-keyring.enable = true;

    fonts.packages = with pkgs; [
      noto-fonts
      noto-fonts-color-emoji
    ];

    MODULES = {
      fonts.nerdfonts.enable = true;
      games.steam.enable = true;
      hardware.perifirals.keyboards.kanata.enable = true;
      hardware.perifirals.mice.razer.enable = true;
      hardware.perifirals.mice.openmouse.enable = true;
      networking.usbip.enable = true;
      networking.tuvpn.enable = true;
      system.bluetooth.enable = true;
      system.gpg.enable = true;
      system.pipewire.enable = true;
      security.sops.enable = true;
      # The coding-agent harness set for this user consolidated onto omp ALONE
      # (2026-11-19): opencode, pi, kilo, cline, codex, claude-code and amp are
      # retired here; their modules were deleted from the repo 2026-12-17
      # (owner call). To bring a harness back, re-add its module and its
      # enable block (git history carries the exact pins and rationale
      # comments).
      # oh-my-pi (pi's fork, `omp`): the same gateway pair through ITS native
      # models.yml - built-in discovery replaces pi's extension (openai-models-list
      # reads omniroute's /v1/models), keys stay out of the store (models.yml's
      # `!cat <sops mount>` apiKey command values, resolved by omp itself so
      # Herdr-resumed sessions keep working), and the
      # default model is pinned through a PI_CONFIG_FILES settings overlay so
      # omp does not boot on "first model with a valid key" (pi.nix doctrine).
      # The default is the module's gateway-route pin (omniroute/futurelab/
      # qwen3.8-flash-next) on EVERY host (owner call 2026-12-10): sessions pay
      # the gateway hop to ride its cap, keys and call logs uniformly. The
      # direct futurelab provider stays configured and reachable for whatever
      # is not a chat session; mnemopi's embeddings go through the gateway too,
      # via omnirouteMemory.
      services.omp = {
        enable = true;
        users = ["akos"];
        omnirouteMemory.enable = true;
        # NO fallback chains anywhere (the codex->qwen chain removed
        # 2026-12-17, owner call). Doctrine: a gateway route gets no silent
        # fallback - a stalled gateway should surface as such, not silently
        # re-route around the cap, keys and call logs the gateway hop exists
        # to provide.
        # The owner's role map (2026-12-17); merge semantics and the effort
        # suffix spelling are documented in extraModelRoles
        # (modules/services/omp.nix) - these pins win there for the names
        # listed. The `web` role stays on the module's webSearchModel
        # default (SearXNG).
        extraModelRoles = {
          default = "omniroute/futurelab/qwen3.8-flash-next:medium";
          smol = "omniroute/futurelab/qwen3.8-flash-next:low";
          tiny = "omniroute/futurelab/qwen3.8-flash-next:minimal";
          commit = "omniroute/futurelab/qwen3.8-flash-next:minimal";
          task = "omniroute/futurelab/qwen3.8-flash-next:medium";
          vision = "omniroute/codex/gpt-6.2-sol:medium";
          slow = "omniroute/codex/gpt-6.2-sol:high";
          plan = "omniroute/codex/gpt-6.3-astra:high";
          advisor = "omniroute/codex/gpt-6.3-astra:high";
        };
      };
      # The document/office capability (modules/services/agent-documents.nix):
      # office CLIs + skills + the `documents` MCP for omp, all wired by the
      # module - see it for the full surface.
      services.agentDocuments.enable = true;
      # Blender MCP (modules/services/blender-mcp.nix): registers the
      # mcp-for-blender server with every enabled harness and keeps the add-on
      # installed here, where blender is installed (cad block below). Off on
      # hosts without the akos user, so the "blender installed" precondition
      # holds by construction.
      services.blenderMcp = {
        enable = true;
        users = ["akos"];
      };
      virtualisation.docker.enable = true;
      virtualisation.virtualbox.enable = true;
      wm.niri.enable = true;
      dev.platformio.enable = true;
      dev.md2pdf.enable = true;
    };

    systemd.services.systemd-udev-settle.enable = false;
    systemd.services.NetworkManager-wait-online.enable = false;

    environment.systemPackages = with pkgs; [
      # helpful tools
      starship
      ripgrep
      # noctalia v5 bar plugins shell out to these and run with a minimal
      # PATH (only ~/.local/bin + system sw); measured 2026-12-07: the
      # tailscale plugin's status widget failed on missing jq, the zed
      # provider needs sqlite3 (Zed's project db - Lathe keeps its own
      # equivalent, imported from Zed on first launch). The ad-hoc ~/.local/bin
      # symlinks point at GC-able store paths - packages are the fix.
      jq
      sqlite
      # omp is deliberately absent: MODULES.services.omp installs and
      # configures it.
      httm
      mpv
      fd
      fzf
      htop
      btop-cuda
      devcontainer
      ncdu
      deploy-rs
      alejandra
      nil
      nixd
      rclone
      # ad-hoc transfer to a machine that isn't a host in this fleet (its own relay
      # otherwise, `--relay`/`--noc` to point it at one of ours over the tailnet).
      pkgs-unstable.croc
      immich-go
      immich-cli
      # (no bare `md2pdf` here: pkgs.md2pdf is the old Python/WeasyPrint tool
      # without real math rendering; the pandoc+Chromium one is installed via
      # MODULES.dev.md2pdf below)

      # system tools
      libnotify
      usbutils
      sshpass
      sshfs
      lsof
      cryptsetup
      openssl
      nmap
      iperf2
      netcat
      file
      tree
      dig
      pciutils
      acpi
      wget
      # curl + ffmpeg ship via modules/wm/niri; zip/unzip via
      # modules/services/agent-documents; fuse via programs.fuse (turned on by
      # xdg.portal). Rule 2: the user file never restates a system-installed
      # binary.
      killall
      wifi-qr
      openconnect
      networkmanager-openconnect
      oath-toolkit

      # PDF worksheet kit for the TU coursework (~/TU, ANA/ADM): the dev-shell
      # flake that used to provide it was deleted 2026-11-26 (owner ask) and
      # its tools moved here - poppler for task-text extraction, qpdf for
      # repair/page surgery; pypdf+fontTools ride in the profile python below
      # (fontTools silences the CFF-encoding warnings), and `uv` (already in
      # the list) stays the escape hatch for `uv run --with <pkg>`. md2pdf +
      # brave deliberately stay the system ones (own CSS, local MathJax -
      # the flake never overrode them either).
      poppler-utils
      qpdf

      (python313.withPackages (
        ps:
          with ps; [
            pdfrw
            pagelabels
            ipykernel
            pypdf
            fonttools
          ]
      ))
      uv

      # git
      gitFull
      git-lfs
      gh

      # dev tools
      pkgs-unstable.foxglove-cli
      pkgs-unstable.foxglove-studio
      pkgs-unstable.rerun
      pkgs-unstable.vscode
      # Lathe (Zed fork) replaces zed-editor (2026-12-17); its own repo-pinned
      # package - see packages/lathe.nix for the bump procedure.
      (pkgs.callPackage ../packages/lathe.nix {})
      pkgs-unstable.picocom
      pkgs-unstable.xxd
      pkgs-unstable.rpi-imager
      pkgs-unstable.gparted
      pkgs-unstable.perf-tools
      pkgs-unstable.direnv
      pkgs-unstable.devenv
      pkgs-unstable.vscode-extensions.vadimcn.vscode-lldb
      pkgs.vscode-extensions.vadimcn.vscode-lldb.adapter
      lldb
      gdb

      # user tools
      geogebra6
      zotero
      dracula-theme
      bitwarden-desktop
      # syncthing ships via nixpkgs' services.syncthing module itself
      # (environment.systemPackages = [cfg.package]).
      obs-studio
      signal-desktop
      # Electron 42 probes the xdg-desktop-portal Secret API first; portal-gnome only registers
      # it under a GNOME session, so under niri the probe fails and Element refuses to open its
      # keyring-encrypted config ("unsupported keyring"). gnome-keyring's plain Secret Service
      # works here - point Element straight at it. Same fix applies to any other Electron app
      # that shows the dialog: override with commandLineArgs "--password-store=gnome-libsecret".
      (element-desktop.override {commandLineArgs = "--password-store=gnome-libsecret";})
      # Do not re-add joplin: retired fleet-wide 2026-11-26 (its sync target too);
      # the notes job lives in the Obsidian vault synced by Syncthing. History in
      # git and hosts/hp/default.nix.
      obsidian
      onlyoffice-desktopeditors
      libreoffice
      freerdp
      # kitty ships via profiles/global (fleet-wide).
      nautilus
      thunderbird
      # cad tools
      freecad
      librecad
      blender

      # browsers
      # firefox comes from programs.firefox below (its policies.json needs the module's wrapper).
      brave

      # network tools
      # wireshark moved to programs.wireshark below (2026-12-18): the module
      # ships the same GUI AND the setcap'd dumpcap the capture dialog asks
      # for; a bare profile package gives neither the group nor the wrapper.
      networkmanagerapplet

      # graphics tools
      inkscape
      gimp
    ];

    boot.extraModulePackages = [pkgs.perf];

    # qemu
    boot.binfmt.emulatedSystems = ["aarch64-linux"];

    MODULES.networking.netbird.enable = true;

    # Brave and Firefox do their own DNS resolution and bypass systemd-resolved - Firefox with
    # its built-in DoH (default: maximal), Brave with "Use secure DNS" - so both get a public
    # NXDOMAIN for the internal robo4you.at views (e.g. grafana.futurelab.robo4you.at) while
    # every CLI tool resolves fine. Firefox keeps DoH but excludes the zone, so those names fall
    # back to the system resolver; Chromium has no per-domain DoH exclusion, so Brave's secure
    # DNS and built-in client are switched off and it uses getaddrinfo like everything else.
    # Verify after a switch at brave://policy and about:support (or about:policies).
    programs.firefox = {
      enable = true;
      policies.DNSOverHTTPS = {
        Enabled = true;
        ProviderURL = "https://mozilla.cloudflare-dns.com/dns-query";
        ExcludedDomains = ["robo4you.at"];
      };
    };
    environment.etc."brave/policies/managed/dns.json".text = builtins.toJSON {
      BuiltInDnsClientEnabled = false;
      DnsOverHttpsMode = "off";
    };
  };
}
