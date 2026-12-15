{
  config,
  lib,
  nixosConfigurations,
  configName,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;

  cfg = config.MODULES.services.syncthing;

  # Devices not managed by this flake, known by a short name so shares can write
  # `extra_devices = [ "phone" ];` instead of repeating the raw ID.
  knownExtraDevices = {
    phone = {
      id = "FFN5JPO-A6HOB7Z-YHKKFVG-YOVO5QD-HLXXIBQ-743QUQI-53REPOE-LGLFWQQ";
      name = "Phone";
      # Pinned to the phone's tailnet IP (owner's call 2026-11-26): a MagicDNS
      # name made every host depend on the resolver, and "dynamic" cannot work
      # with fleet-wide discovery/relays off. Tailscale keeps IPs stable; update
      # this literal if the phone ever gets a new tailnet IP.
      addresses = ["tcp://100.113.16.42:${toString config.PORTS.syncthingSync}"];
    };
  };

  extraDeviceSubmodule = types.submodule {
    options = {
      id = mkOption {
        type = types.str;
        description = "Syncthing device ID of a device that isn't managed by this flake (e.g. a phone).";
      };

      addresses = mkOption {
        type = types.listOf types.str;
        default = [];
        description = ''
          Addresses to reach this device at (e.g. "tcp://100.x.x.x:22000"). Since discovery is
          disabled, leaving this empty means Syncthing has no way to find the device.
        '';
      };

      name = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Display name for this device in the Syncthing GUI. Leave null to fall back to an
          auto-generated placeholder based on the device ID.
        '';
      };
    };
  };

  extraDeviceType =
    types.coercedTo types.str (
      s:
        if builtins.hasAttr s knownExtraDevices
        then knownExtraDevices.${s}
        else {
          id = s;
          addresses = [];
        }
    )
    extraDeviceSubmodule;

  shareSubmodule = types.submodule {
    options = {
      path = mkOption {
        type = types.str;
        description = "Absolute path of the directory to sync.";
      };

      type = mkOption {
        type = types.enum ["sendreceive" "sendonly" "receiveonly"];
        default = "sendreceive";
        description = "Synchronization direction for this device's copy.";
      };
      ignorePerms = mkOption {
        type = types.bool;
        default = false;
        description = "Use receiver-side permissions instead of mirroring source mode bits.";
      };

      extra_devices = mkOption {
        type = types.listOf extraDeviceType;
        default = [];
        description = "Devices not managed by this flake that this folder should also be shared with.";
      };

      override_path = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Store this folder at a different absolute path on this one machine, instead of at
          `path`. `path` still identifies the folder (peer matching, folder ID/label) - only the
          on-disk location changes here, for machines that need this share mounted somewhere
          other than the path every other host agrees on.
        '';
      };

      copyOwnershipFromParent = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Passed straight through to Syncthing's own `copyOwnershipFromParent` folder setting:
          new files/directories it writes inherit ownership from this folder's own directory
          instead of staying owned by whichever user runs Syncthing (see the top-level `user`
          option). Requires the directory to already be owned by the intended user.
        '';
      };

      ignorePatterns = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        description = ''
          Passed straight through to Syncthing's own `ignorePatterns` folder setting: a list of
          ignore patterns (see <https://docs.syncthing.net/users/ignoring.html>). Leave null to
          manage ignores via the WebUI instead.
        '';
      };
    };
  };

  shareType =
    types.coercedTo types.str (path: {
      inherit path;
      extra_devices = [];
    })
    shareSubmodule;

  # every host defined in the flake, so folders/devices can be wired up automatically
  allHostNames = builtins.attrNames nixosConfigurations;
  hostConfig = host: nixosConfigurations.${host}.config;
  hostSyncthing = host: (hostConfig host).MODULES.services.syncthing;

  hostAddress = host: let
    ip = (hostConfig host).MODULES.networking.tailscale.hostIP or null;
  in
    if ip == null
    then "dynamic"
    else "tcp://${ip}:${toString config.PORTS.syncthingSync}";

  # other hosts in the flake that have syncthing enabled and a known device ID
  peerHosts =
    builtins.filter (
      host:
        host
        != configName
        && (hostSyncthing host).enable
        && (hostSyncthing host).deviceID != ""
    )
    allHostNames;

  peerDevices = builtins.listToAttrs (map (host: {
      name = host;
      value = {
        id = (hostSyncthing host).deviceID;
        addresses = [(hostAddress host)];
      };
    })
    peerHosts);

  extraDeviceName = id: "extra-${builtins.substring 0 7 id}";

  # knownExtraDevices are registered everywhere (connectable) - folder access
  # still comes only from a share's own extra_devices list.
  allExtraDevices = lib.unique (lib.flatten (map (share: share.extra_devices) cfg.shares) ++ builtins.attrValues knownExtraDevices);

  extraDevices = builtins.listToAttrs (map (d: {
      name = extraDeviceName d.id;
      value =
        {
          id = d.id;
          addresses = d.addresses;
        }
        // lib.optionalAttrs (d.name != null) {inherit (d) name;};
    })
    allExtraDevices);

  folders = builtins.listToAttrs (map (share: {
      name = share.path;
      value = {
        path =
          if share.override_path != null
          then share.override_path
          else share.path;
        devices =
          (builtins.filter (host: builtins.elem share.path (map (s: s.path) (hostSyncthing host).shares)) peerHosts)
          ++ (map (d: extraDeviceName d.id) share.extra_devices);
        inherit (share) copyOwnershipFromParent ignorePatterns type ignorePerms;
      };
    })
    cfg.shares);

  sharePaths = map (s: s.path) cfg.shares;

  overridePaths = builtins.filter (p: p != null) (map (s: s.override_path) cfg.shares);
in {
  options.MODULES.services.syncthing = {
    enable = mkOption {
      type = types.bool;
      default = cfg.shares != [];
      defaultText = lib.literalExpression "config.MODULES.services.syncthing.shares != []";
      description = ''
        Whether to enable Syncthing folder sync. Defaults to on as soon as any `shares` are
        defined; set `false` explicitly to define shares without running the service.
      '';
    };

    deviceID = mkOption {
      type = types.str;
      default = "";
      description = ''
        This machine's Syncthing device ID, used by peers in the flake to wire folders.
        Unknown before the first deploy: leave empty, deploy, read the ID from the GUI
        (Actions -> Show ID on https://syncthing.<host>), set it, redeploy this host and peers.
      '';
    };

    shares = mkOption {
      type = types.listOf shareType;
      default = [];
      description = ''
        Directories to share via Syncthing. Either a plain absolute path, or an attrset of the
        form { path = "/abs/path"; extra_devices = [ ... ]; }.

        Any other machine in the flake that lists the same absolute path is automatically added
        as a peer for that folder - no manual device wiring required.
      '';
      example = [
        "/srv/shared/photos"
        {
          path = "/srv/shared/notes";
          extra_devices = ["AAAAAAA-BBBBBBB-CCCCCCC-DDDDDDD-EEEEEEE-FFFFFFF-GGGGGGG-HHHHHHH"];
        }
      ];
    };

    user = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Unix user to run the Syncthing service as, when the shares belong to someone other
        than the default `syncthing` system user (e.g. a real user's home directory).

        One uid for the whole instance, and NixOS hardens it with `PrivateUsers = true`,
        which maps *only* uid 0 and this configured user to themselves: every other uid is
        inaccessible regardless of file permissions, so running as "root" does NOT grant
        access to other users' files - set this to the actual owner of the shares.
      '';
    };

    group = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Unix group to pair with `user`. Leave null to use Syncthing's own default.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.all (p: lib.hasPrefix "/" p) sharePaths;
        message = "MODULES.services.syncthing.shares: all paths must be absolute (start with '/').";
      }
      {
        assertion = builtins.all (p: lib.hasPrefix "/" p) overridePaths;
        message = "MODULES.services.syncthing.shares: all override_path values must be absolute (start with '/').";
      }
      {
        assertion = (lib.unique sharePaths) == sharePaths;
        message = "MODULES.services.syncthing.shares contains duplicate paths.";
      }
      {
        assertion = config.MODULES.networking.tailscale.hostIP != null;
        message = "MODULES.services.syncthing requires MODULES.networking.tailscale.hostIP to be set on this host.";
      }
    ];

    # The device identity (cert.pem/key.pem, source of the device ID) is generated ahead of
    # time with `syncthing generate` and stored in sops rather than created on first run -
    # that is what lets every host's deviceID be known and wired (peerDevices above) before
    # any of them start. The ID is *not* sensitive (public hash of the cert), but it must be
    # a plain eval-time option: sops decrypts only at activation, so it cannot be the source.
    sops.secrets."syncthing/${configName}/cert" = {
      owner = config.services.syncthing.user;
      group = config.services.syncthing.group;
      mode = "0400";
      restartUnits = ["syncthing.service"];
    };
    sops.secrets."syncthing/${configName}/key" = {
      owner = config.services.syncthing.user;
      group = config.services.syncthing.group;
      mode = "0400";
      restartUnits = ["syncthing.service"];
    };

    services.syncthing = lib.mkMerge [
      {
        enable = true;
        cert = config.sops.secrets."syncthing/${configName}/cert".path;
        key = config.sops.secrets."syncthing/${configName}/key".path;
        guiAddress = "127.0.0.1:${toString config.PORTS.syncthingWebui}";
        openDefaultPorts = false;

        settings = {
          options = {
            # devices are addressed directly over tailscale, public discovery/relays are neither
            # reachable (we only listen on the tailnet) nor needed
            localAnnounceEnabled = false;
            globalAnnounceEnabled = false;
            relaysEnabled = false;
            # -1 = declined; skips the "Allow Anonymous Usage Reporting?" prompt entirely
            urAccepted = -1;
            listenAddresses = [
              "tcp://${config.MODULES.networking.tailscale.hostIP}:${toString config.PORTS.syncthingSync}"
              "quic://${config.MODULES.networking.tailscale.hostIP}:${toString config.PORTS.syncthingSync}"
            ];
          };

          # reached through Traefik, which forwards the public hostname as the Host header
          gui.insecureSkipHostcheck = true;

          devices = peerDevices // extraDevices;
          folders = folders;
        };
      }
      (mkIf (cfg.user != null) {user = cfg.user;})
      (mkIf (cfg.group != null) {group = cfg.group;})
    ];

    # Files finalized into the setgid share dirs (e.g. /var/lib/notes on hp, 2026-11-26) must
    # land 0664 so the sharing group (hermes) can edit via setgid inheritance; systemd's
    # default UMask=0022 made pulls 0644. syncthing itself must never join that group
    # (least privilege), so the process umask is the lever.
    systemd.services.syncthing.serviceConfig.UMask = "0002";

    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [config.PORTS.syncthingSync];
    networking.firewall.interfaces.tailscale0.allowedUDPPorts = [config.PORTS.syncthingSync];

    MODULES.networking.traefik.enable = true;
    MODULES.networking.traefik.services.syncthing = "127.0.0.1:${toString config.PORTS.syncthingWebui}";
  };
}
