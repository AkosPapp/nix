# Shared diskless DRBD witness profile for the three Raspberry Pi 3B+ nodes of
# the service-HA plan. One file for all three: the box's identity is the
# flake's configName (pi1/pi2/pi3), so there is no per-host module.
#
# Wiring: flake.nix builds these under witnessConfigurations (aarch64-linux)
# and merges them into the nixosConfigurations output, but the fleet loop's
# specialArgs only ever see the x86 subset and deploy.nodes iterates that
# subset - a witness is never ssh-activated. There is deliberately no
# default.nix in this directory, so the x86 host auto-discovery never picks
# these up. Only modules/networking/ports.nix is shared with the fleet;
# MODULES.*, sops and profiles/global.nix are not imported.
#
# 1 GB Pi 3B+ scope: headless Linux, NetworkManager on both ethernet (DHCP)
# and Wi-Fi (sealed runtime profiles, pi-wifi-decrypt below - the base
# image carries no credentials), key-only SSH, Tailscale (sealed
# single-use key auto-enroll, pi-tailscale-enroll), DRBD driver +
# utilities. No apps, containers, monitoring or local builds.
#
# Provisioning: root has no password (locked hash) and no console autologin;
# the only credential on the base image is users/akos-laptop.pub. A sealed
# card auto-enrolls Tailscale on first boot from its per-card single-use
# key (pi-tailscale-enroll; RUNBOOK §4); a base card without sealed key:
# flash, boot on wired ethernet, `ssh root@<dhcp-lease>` on the LAN, run
# `tailscale up` as root (interactive login URL), then record the address
# in hosts/ha-inventory.nix (piN.ip + piN.active=true together: an ACTIVE
# member with no address fails enable - selected peers are never dropped),
# flip WITNESS.enableDrbd, rebuild. All three witnesses joined by
# 2026-12-21 (pi3 flashed+booted by the owner that day): the shipped mesh
# is the full five-member active set. Node ids stay doctrine: 0 hp,
# 1 akos01, 2..4 = pi1..pi3; never renumber once enrolled.
{
  config,
  lib,
  pkgs,
  modulesPath,
  configName,
  nixosConfigurations,
  nixos-version,
  ...
}: let
  cfg = config.WITNESS;
  haCfg = config.MODULES.system.serviceHa;

  # RPi OS's own Wi-Fi/BT blob set (board-prefixed .bin/.clm_blob/NVRAM
  # incl. 3-model-b-plus, plus the cypress blobs they symlink through).
  piWifiFirmware = pkgs.raspberrypiWirelessFirmware;

  # brcmfmac's board-prefixed request names resolve inside
  # piWifiFirmware; the plain-name fallback (brcmfmac43455-sdio.bin /
  # .clm_blob) is normally served by linux-firmware, where it is nothing
  # but a symlink onto these same cypress blobs. Copy those few MiB of
  # resolved bytes (~6 MB total) instead of installing the 840 MiB
  # umbrella; materialised (not symlinked) so the module's zstd firmware
  # wrapper compresses self-contained files.
  piWifiFirmwareGeneric = pkgs.runCommand "pi-wifi-firmware-generic" {} ''
    mkdir -p $out/lib/firmware/brcm
    cp -L ${piWifiFirmware}/lib/firmware/cypress/cyfmac43455-sdio.bin $out/lib/firmware/brcm/brcmfmac43455-sdio.bin
    cp -L ${piWifiFirmware}/lib/firmware/cypress/cyfmac43455-sdio.clm_blob $out/lib/firmware/brcm/brcmfmac43455-sdio.clm_blob
  '';
in {
  imports = [
    ../../modules/networking/ports.nix
    # One renderer + inventory + gate for the whole cluster (plan step 2):
    # the data hosts import the same module through the fleet auto-import,
    # so every member renders byte-identical /etc/drbd.conf text. Witness
    # tailnet IPs come from hosts/ha-inventory.nix unless this card's
    # WITNESS.witnessIPs option overrides them.
    ../../modules/system/service-ha.nix
  ];

  # sd-image-aarch64 imports the installation-CD profile (vim, testdisk,
  # ddrescue, every fsck, efibootmgr, ZFS-on-by-default). Dropped; what
  # the witness still needs is declared explicitly in this module.
  disabledModules = [(modulesPath + "/profiles/base.nix")];

  options = {
    # Per-card DRBD state, unchanged in meaning:
    #   witnessIPs   -> fed into MODULES.system.serviceHa.witnesses (the
    #                   renderer + fail-closed gate live there now)
    #   enableDrbd   -> alias of MODULES.system.serviceHa.enable
    # Both keep their names because RUNBOOK §4 and the injector script
    # speak them.
    WITNESS.witnessIPs = lib.mkOption {
      type = lib.types.attrsOf (lib.types.nullOr lib.types.str);
      default = {};
      description = ''
        Enrolled tailnet IPv4 per witness host name (pi1..pi3). Empty/null =
        not enrolled yet: the shipped default, since manual `tailscale up`
        decides the address. Record the real values here before enabling DRBD.
      '';
    };
    WITNESS.enableDrbd = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Bring the diskless DRBD resources up at boot. Asserts every ACTIVE cluster member's address (hosts/ha-inventory.nix).";
    };
  };

  config = {
    # The shared module's inventory is the fallback; this card's recorded
    # per-witness addresses (set after enrollment) win per name.
    MODULES.system.serviceHa = {
      witnesses = cfg.witnessIPs;
      enable = cfg.enableDrbd;
    };

    # WITNESS.witnessIPs is consumed only through serviceHa.witnesses; an
    # entry naming a non-witness member would silently do nothing, so fail
    # loudly instead.
    assertions = [
      {
        assertion = lib.all (n: haCfg.members.${n} or null != null && (haCfg.members.${n}).role == "witness") (lib.attrNames cfg.witnessIPs);
        message = "WITNESS.witnessIPs on ${configName} names a non-witness member: ${lib.concatStringsSep ", " (lib.attrNames cfg.witnessIPs)}.";
      }
    ];

    system.stateVersion = nixos-version;

    # The flake attribute IS the hostname: pi1, pi2, pi3 (and the `on` names
    # drbdadm matches them by).
    networking.hostName = configName;

    # ---- Network stack: NetworkManager owns both interfaces ----
    # One manager, no competing DHCP clients: NM's stock wired profile
    # does DHCP with its internal client (the NM module forces
    # networking.useDHCP=false, so dhcpcd never spawns). Same NM +
    # Tailscale + resolved combination the hp fleet host runs.
    networking.networkmanager.enable = true;

    # ---- Wi-Fi: onboard Broadcom over SDIO (brcmfmac) ----
    # pi1 is 3B+ (CYW43455); pi2 and pi3 are plain 3B (CYW43430 - pi3's
    # board verified at onboarding 2026-12-21: devicetree model "Model B
    # Rev 1.2", boot line brcmfmac43430). The pinned
    # kernel 6.18.68 builds BRCMFMAC=m for both chips; udev autoloads the
    # driver, so only the firmware must be installed. The shipped
    # raspberrypiWirelessFirmware set carries both chips' board-prefixed
    # blobs (brcmfmac43455-sdio.raspberrypi,3-model-b-plus.* AND
    # brcmfmac43430-sdio.raspberrypi,3-model-b.*), so no per-card variant
    # is needed - stock set as is (see the let-bindings above for the
    # generic 43455 fallback derivation).
    hardware.firmware = [piWifiFirmware piWifiFirmwareGeneric];

    # Signed wireless-regdb (kernel REQUIRE_SIGNED_REGDB=y): the stock
    # option's whole effect is wireless-regdb into hardware.firmware,
    # previously reached via the redistributable umbrella.
    hardware.wirelessRegulatoryDatabase = true;

    # Regulatory domain: FIXED to AT (2026-12-20). Both sites are in
    # Austria. Measured on pi2 (plain RPi 3B, CYW43430):
    # under the world-safe default the chip would not associate - `iw reg
    # set AT` restored the home channel (12), association, DHCP and ping.
    # The pinned tree has no NixOS regdom option (the old wireless module
    # is gone; only ath-user-regd for Atheros), so a systemd unit below
    # does exactly the verified command.

    # Sets the kernel wireless regdom to AT before NetworkManager scans,
    # the verified remedy (see comment above). `iw reg set` only needs
    # cfg80211 (netlink); the value persists and applies to phys
    # registered afterwards, so no race with brcmfmac's udev autoload.
    # The bounded wait keeps it from gating boot on a radio that is slow
    # or absent: missing Wi-Fi must never strand wired + Tailscale (same
    # posture as pi-wifi-unblock).
    systemd.services.pi-wifi-regdom = {
      description = "Set wireless regulatory domain to AT before NetworkManager";
      wantedBy = ["multi-user.target"];
      before = ["NetworkManager.service" "pi-wifi-decrypt.service"];
      after = ["systemd-udevd.service" "local-fs.target"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -u
        IW=${pkgs.iw}/bin/iw
        for _ in $(seq 30); do
          if $IW reg set AT 2>/dev/null; then
            echo "pi-wifi-regdom: regdom set to AT ($($IW reg get | head -2 | tail -1))"
            exit 0
          fi
          sleep 1
        done
        echo "pi-wifi-regdom: cfg80211 never answered; wireless may fail to associate (wired unaffected)" >&2
        exit 0
      '';
    };

    # ---- Image scope: Pi-only hardware ----
    # sd-image.nix force-sets hardware.enableAllHardware (CD-style
    # catch-all initrd module list + the 840 MiB linux-firmware umbrella;
    # the latter is gone - the firmware block above is targeted). For the
    # one fixed SoC: its SD-card hosts (bcm2835, sdhci-iproc, armmmci)
    # and usb-storage/dwc2 are =y builtins in the pinned kernel (its
    # modules.builtin), so boot needs no module staging; brcmfmac and the
    # Pi3B+ lan78xx Ethernet are autoloaded by udev from the stock
    # kernel-modules path at runtime.
    hardware.enableAllHardware = lib.mkForce false;

    # kernel.nix's default initrd list (ahci, sata_*, nvme, virtio...)
    # is another CD-era catch-all; keep only what stage-1 actually needs
    # to find and mount the root on this SoC: the SD-card block driver
    # (mmc_block is =m in the stock kernel - only mmc_core and the host
    # controllers bcm2835/sdhci-iproc/armmmci are =y, so without it there
    # is no /dev/mmcblk0 in stage-1; its rpmb-core dep comes along via
    # modules.dep) and UAS for external USB HDD/SSD (usb-storage and
    # sd_mod are =y; the ZFS pool's future backing).
    boot.initrd.includeDefaultModules = false;
    boot.initrd.availableKernelModules = ["mmc_block" "uas"];

    # NM defaults ModemManager on (pulling its libqmi/boost/glib orbit);
    # a witness has no modem and never will.
    networking.modemmanager.enable = false;

    # ---- Remote updates: registry-free ----
    # The flake eval auto-publishes the pinned nixpkgs SOURCE tree
    # (~200 MiB) in /etc/nix/registry.json + NIX_PATH. Witnesses never
    # run nix builds locally - updates arrive as prebuilt toplevels from
    # the build host (rollback = boot back through extlinux entries) - so
    # cut both links; the source tree leaves the image closure.
    nixpkgs.flake.setFlakeRegistry = false;
    nixpkgs.flake.setNixPath = false;

    # ---- ZFS: staged for a future external HDD/SSD pool ----
    # Module + userspace installed and version-matched (zfs.nix asserts
    # the pair); ext4 SD root untouched. With no zfs fileSystems entries
    # and no extraPools, no zfs-import units exist: nothing scans or
    # imports a pool until an operator declares one. No initrd ZFS - the
    # root never lives on it. forceImportRoot=false: never auto-force an
    # import. zed is the one resident ZFS daemon (the other zfs-* units
    # are no-op oneshots) and has no pool to watch: unhook it from
    # zfs.target - re-add wantedBy when a real pool lands.
    boot.supportedFilesystems.zfs = true;
    boot.zfs.forceImportRoot = false;
    systemd.services.zfs-zed.wantedBy = lib.mkForce [];

    # hostId keys ZFS pool import: unique stable id per card so a disk
    # that migrates never auto-imports on the wrong witness. Never
    # renumber a flashed card.
    networking.hostId =
      {
        pi1 = "d31ba1a1";
        pi2 = "d31ba1a2";
        pi3 = "d31ba1a3";
      }.${
        configName
      };

    # Default ARC grows toward ~1/4 of the 1 GiB RAM under pressure;
    # cap at 128 MiB via modparam so it binds on any load of zfs.ko.
    boot.extraModprobeConfig = ''
      options zfs zfs_arc_max=134217728
    '';

    # Clear any RFKILL soft-block before the network starts so wireless
    # works from first boot; `|| true` keeps it from ever gating the net.
    systemd.services.pi-wifi-unblock = {
      description = "Ensure Wi-Fi RFKILL is unblocked before networking starts";
      wantedBy = ["multi-user.target"];
      before = [
        "NetworkManager.service"
        "pi-wifi-decrypt.service"
        "pi-wifi-regdom.service"
      ];
      after = ["local-fs.target"];
      serviceConfig.Type = "oneshot";
      script = ''
        ${pkgs.util-linux}/bin/rfkill unblock wifi || true
      '';
    };

    # ---- Wi-Fi credentials: age-sealed, tmpfs only ----
    # The offline injector writes only age-encrypted NM keyfiles plus a
    # per-card root-only identity under /var/lib/pi-wifi; this unit
    # decrypts them to tmpfs right before NM starts. Missing or corrupt
    # blobs exit 0 - wired and Tailscale never wait on Wi-Fi secrets.
    #
    # The decrypted PSKs are shared bearer credentials: a lost card
    # cannot be revoked by resealing, both networks' Wi-Fi passwords
    # must be rotated.
    #
    # NM reads /run/NetworkManager/system-connections without extra
    # config (keyfile search path); unit name pi-wifi-decrypt is a
    # contract with the injector.
    systemd.services.pi-wifi-decrypt = {
      description = "Decrypt sealed Wi-Fi profiles into the tmpfs runtime store";
      wantedBy = ["multi-user.target" "NetworkManager.service"];
      before = ["NetworkManager.service"];
      after = ["local-fs.target" "pi-wifi-unblock.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
      };
      script = ''
        set -u
        dir=/var/lib/pi-wifi
        run=/run/NetworkManager/system-connections
        id="$dir/identity.age"
        if [ ! -f "$id" ]; then
          echo "no Wi-Fi identity sealed on this card; Wi-Fi stays down (ethernet unaffected)"
          exit 0
        fi
        mkdir -p -m 0700 "$run"
        for n in 1 2; do
          src="$dir/$n.nmconnection.age"
          [ -f "$src" ] || continue
          tmp="$run/.pi-wifi-$n.tmp.$$"
          if ${pkgs.age}/bin/age --identity "$id" -o "$tmp" -d "$src" 2>/dev/null; then
            chmod 600 "$tmp"
            mv -f "$tmp" "$run/pi-wifi-$n.nmconnection"
            echo "pi-wifi-$n profile ready (runtime tmpfs only)"
          else
            rm -f "$tmp"
            echo "pi-wifi-$n: decrypt failed (identity mismatch or corrupt blob); profile skipped" >&2
          fi
        done
        exit 0
      '';
    };

    # ---- Access: root key-only SSH; locked password; no autologin ----
    # mutableUsers=false keeps /etc/shadow and the authorized_keys drop-in
    # declarative: the locked root hash and the single owner key cannot drift
    # on a card that has been out of reach. openssh.openFirewall (module
    # default true) exposes 22 on the LAN for the initial provisioning ssh.
    users.mutableUsers = false;
    users.users.root.hashedPassword = lib.mkForce "!";
    users.users.root.openssh.authorizedKeys.keys = [
      (lib.removeSuffix "\n" (builtins.readFile ../../users/akos-laptop.pub))
    ];
    services.openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "prohibit-password";
      };
      hostKeys = [
        {
          type = "ed25519";
          path = "/etc/ssh/ssh_host_ed25519_key";
        }
      ];
    };

    # ---- Tailscale: dial-out only; enrollment via pi-tailscale-enroll ----
    # No authKeyFile: it points every host at ONE path from ONE image, so it
    # cannot carry a per-card key (and its stock autoconnect cats the key
    # into argv); a base image without a sealed key keeps interactive
    # `tailscale up`. openFirewall false: the witness only dials the two
    # data hosts; inbound DRBD traffic is peer-only below, never from the LAN.
    services.tailscale = {
      enable = true;
      openFirewall = false;
      # tailscaled's on-disk filch ring buffer attaches ONLY when upstream
      # logtail is enabled (pinned v1.106.3, logpolicy.go:657 -
      # attachFilchBuffer sits in the else-branch of `if disableLogging`,
      # writing tailscaled.{log.conf,*,1,2} into $STATE_DIRECTORY =
      # /var/lib/tailscale). TS_NO_LOGS_NO_SUPPORT=true skips the buffer
      # entirely (the log.conf ID file is still kept there - written once),
      # so the card sees no steady-state debug-log churn. Cost: no vendor
      # support logs (RUNBOOK §7). Node identity/enrollment state in
      # /var/lib/tailscale is untouched - filch is a log transport, not
      # state - so pi-tailscale-enroll and the persisted Running state
      # behave exactly as before.
      disableUpstreamLogging = true;
    };

    # ---- Tailscale exit node (owner ask 2026-12-20) ----
    # Routing FEATURES = server: the module's own effect is the v4+v6
    # ip-forwarding sysctls (tailscale.nix:279-282, mkOverride 97) -
    # nothing else. No route acceptance, no subnet route advertisement:
    # this Pi forwards tailnet traffic out its uplink as an exit node and
    # is not a router for either side's LAN.
    services.tailscale.useRoutingFeatures = "server";

    # SNAT and the forward-accept for exit traffic come from tailscaled's
    # OWN netfilter management (netfilter-mode on by default at v1.106.3)
    # - no second MASQUERADE from us. The one gap that IS ours: forwarded
    # tailnet traffic could otherwise target this site's private ranges
    # (exit SNAT makes every probe look like the Pi itself), so ONE nft
    # table at forward priority -200 drops tailscale0 -> private/link-
    # local v4 + ULA/link-local v6 before tailscale's own -100 chains run.
    # A separate inet table is deterministic against tailscaled (it never
    # rewrites foreign tables); NOT networking.firewall.extraCommands:
    # raw iptables would race tailscaled's own rule ordering.
    # destroy-then-declare = idempotent reactivation (plain re-declare of
    # an existing chain errors EEXIST); microseconds of the rule being
    # briefly absent on switch, fail-open for the drop only.
    systemd.services.pi-exit-guard = {
      description = "Block exit-node forwarding into site-private ranges (nft forward hook)";
      wantedBy = ["multi-user.target"];
      after = ["network-pre.target"];
      before = ["tailscaled.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${pkgs.nftables}/bin/nft -f - <<'EOF'
        table inet ha_exit_guard
        delete table inet ha_exit_guard
        table inet ha_exit_guard {
          set private_v4 {
            type ipv4_addr
            flags interval
            elements = { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 }
          }
          set private_v6 {
            type ipv6_addr
            flags interval
            elements = { fc00::/7, fe80::/10 }
          }
          chain exit_pre {
            type filter hook forward priority -200; policy accept;
            iifname "tailscale0" ip daddr @private_v4 drop
            iifname "tailscale0" meta nfproto ipv6 ip6 daddr @private_v6 drop
          }
        }
        EOF
      '';
    };

    # Persistent advertisement WITHOUT re-auth: `tailscale set` mutates
    # the running prefs and persists them in the state file - no auth
    # round-trip, idempotent, never replays or deletes the sealed key
    # (pi-tailscale-enroll keeps its flow and spent-key cleanup intact).
    # Runs EVERY boot and retries forever until the backend is Running
    # (Restart=on-failure/60s, same posture as enroll): enrollment may
    # happen long after boot (interactive `tailscale up`, late approval),
    # and no state-file condition may skip the unit permanently.
    # Deliberately ONLY --advertise-exit-node: no --exit-node (this box is
    # not using anyone else's exit) and no route/subnet acceptance.
    systemd.services.pi-exit-node = {
      description = "Advertise this witness as a Tailscale exit node (tailscale set, persistent)";
      wantedBy = ["multi-user.target"];
      after = [
        "tailscaled.service"
        "pi-tailscale-enroll.service"
      ];
      wants = ["tailscaled.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = "60s";
        # bounded watch per pass; a non-Running backend exits 1 and the
        # Restart loop re-runs the whole watch every 60s, indefinitely.
        TimeoutStartSec = "400s";
      };
      script = ''
        set -u
        TS=${config.services.tailscale.package}/bin/tailscale
        JQ=${pkgs.jq}/bin/jq
        state() {
          "$TS" status --json --peers=false 2>/dev/null | "$JQ" -r '.BackendState' 2>/dev/null || true
        }
        for _ in $(seq 100); do
          if [ "$(state)" = Running ]; then
            # set persists across boots in tailscaled.state; re-setting
            # the same value is a verified no-op.
            "$TS" set --advertise-exit-node=true
            echo "pi-exit-node: advertise-exit-node set (persistent)"
            exit 0
          fi
          sleep 3
        done
        # still NeedsLogin (approval pending) or Stopped: never force
        # anything; the 60s restart retries until enrolled.
        echo "pi-exit-node: backend not Running within window; retrying after 60s" >&2
        exit 1
      '';
    };

    # pi-wifi-inject.sh seals this card's single-use tagged key at
    # /var/lib/pi-wifi/ts-authkey.age; --auth-key=file: keeps it out of
    # argv, and tailscaled persists enrollment state in /var/lib/tailscale,
    # so once Running this never authenticates again.
    systemd.services.pi-tailscale-enroll = {
      description = "Enroll Tailscale with the card's sealed single-use key";
      wantedBy = ["multi-user.target"];
      after = [
        "local-fs.target"
        "NetworkManager-wait-online.service"
        "pi-wifi-decrypt.service"
        "tailscaled.service"
      ];
      wants = ["tailscaled.service"];
      unitConfig.ConditionPathExists = [
        "/var/lib/pi-wifi/identity.age"
        "/var/lib/pi-wifi/ts-authkey.age"
      ];
      # Type=exec: multi-user.target is reached once the script execs, not
      # held for the bounded watch below; Restart=on-failure retries a
      # failed run after 60 s.
      serviceConfig = {
        Type = "exec";
        Restart = "on-failure";
        RestartSec = "60s";
        UMask = "0077";
      };
      script = ''
        set -u
        TS=${config.services.tailscale.package}/bin/tailscale
        JQ=${pkgs.jq}/bin/jq
        AGE=${pkgs.age}/bin/age
        TIMEOUT=${pkgs.coreutils}/bin/timeout
        dir=/var/lib/pi-wifi
        key="$dir/ts-authkey.age"
        run=/run/pi-tailscale-enroll
        tmp="$run/authkey.tmp"
        trap 'rm -f "$tmp"' EXIT
        state() {
          "$TS" status --json --peers=false 2>/dev/null | "$JQ" -r '.BackendState' 2>/dev/null || true
        }
        deadline=$((SECONDS + 300))
        st="$(state)"
        if [ "$st" = Running ]; then
          rm -f "$key"
          echo "pi-tailscale-enroll: already enrolled; spent sealed key removed"
          exit 0
        fi
        if [ "$st" = Stopped ]; then
          echo "pi-tailscale-enroll: tailscaled in Stopped state; not resetting" >&2
          exit 1
        fi
        # ONE auth attempt per unit run: wait (bounded) for NeedsLogin, then
        # submit exactly once; failure exits 1 so the RestartSec=60 retry is
        # a fresh run - an already-submitted key is never replayed.
        while [ "$(state)" != NeedsLogin ]; do
          if [ "$SECONDS" -ge "$deadline" ]; then
            echo "pi-tailscale-enroll: no NeedsLogin within watch window; retrying" >&2
            exit 1
          fi
          sleep 5
        done
        mkdir -p -m 0700 "$run"
        if ! "$AGE" --identity "$dir/identity.age" -o "$tmp" -d "$key" 2>/dev/null; then
          echo "pi-tailscale-enroll: key decrypt failed (identity mismatch or corrupt blob)" >&2
          exit 1
        fi
        chmod 600 "$tmp"
        # up output suppressed: its error text can echo the auth URL/key.
        if ! "$TIMEOUT" 60 "$TS" up --auth-key="file:$tmp" --hostname="${configName}" >/dev/null 2>&1; then
          rm -f "$tmp"
          echo "pi-tailscale-enroll: auth attempt failed; sealed key kept for retry" >&2
          exit 1
        fi
        rm -f "$tmp"
        # Key accepted: poll only (no further up calls) until Running, which
        # may wait on tailnet approval; then delete the spent single-use blob.
        while [ "$SECONDS" -lt "$deadline" ]; do
          case "$(state)" in
            Running)
              rm -f "$key"
              echo "pi-tailscale-enroll: enrolled; spent sealed key removed"
              exit 0
              ;;
            NeedsMachineAuth)
              echo "pi-tailscale-enroll: waiting for tailnet device approval"
              ;;
            Stopped)
              echo "pi-tailscale-enroll: tailscaled Stopped after auth; not resetting" >&2
              exit 1
              ;;
          esac
          sleep 5
        done
        echo "pi-tailscale-enroll: still not Running within watch window; retrying" >&2
        exit 1
      '';
    };

    # ---- DRBD 9: everything below lives in the shared module ----
    # Driver 9.3.4 + drbd-utils 9.34.0 installation (membership-gated),
    # services.drbd enable/config, the witness-only -10 nftables peer gate
    # (tailscale0 AND recorded peer AND replication port, or drop), the
    # tailscale0-only firewall accepts, and the bounded "wait for my tailnet
    # IP" ExecStartPre all come from modules/system/service-ha.nix (imported
    # above), driven by WITNESS.enableDrbd -> MODULES.system.serviceHa.enable.
    # Witness role stays: no Reactor, no mount, no backing disk.

    # ---- 1 GB minimalism ----
    documentation.enable = false;
    documentation.nixos.enable = false;
    services.cron.enable = false;

    # ---- SD-card wear: steady-state logging must not reach the rootfs ----
    # The card is the only persistent medium (witnesses hold no DRBD data),
    # so the recurring log writers move to lazy-allocated RAM (worst case
    # 32 + 8 + 64 MiB of the 1 GiB, only as used). State that must survive
    # is untouched: /var/lib/tailscale node state, /var/lib/pi-wifi sealed
    # identity (one-shot key cleanup), host keys, machine-id. Boot-scoped
    # logs are the accepted trade (RUNBOOK §7).
    services.journald.settings.Journal = {
      # Never create /var/log/journal; runtime journal in /run only.
      Storage = "volatile";
      # RuntimeMaxUse is the only quota that applies in volatile mode;
      # cap it so a log storm cannot eat the 1 GiB.
      RuntimeMaxUse = "32M";
    };
    # Catch-all: any other writer under /var/log lands on tmpfs, not disk.
    fileSystems."/var/log" = {
      device = "tmpfs";
      fsType = "tmpfs";
      options = [
        "mode=0755"
        "nosuid"
        "nodev"
        "noexec"
        "size=8M"
      ];
    };
    # Cores discarded outright: systemd-coredump buffers through
    # /var/lib/systemd/coredump before any Storage= routing, and even a
    # journal-routed core pressures both the card and the 1 GiB - so
    # ProcessSizeMax=0 stops collection at the source.
    systemd.coredump.settings.Coredump = {
      Storage = "none";
      ProcessSizeMax = 0;
    };
    # Bounded tmpfs /tmp: SSH keygen and mktemp churn skip the rootfs.
    boot.tmp.useTmpfs = true;
    boot.tmp.tmpfsSize = "64M";
    # Periodic writers with no job left: nothing on-disk to rotate, and
    # weekly SD discard buys nothing here.
    services.fstrim.enable = false;
    services.logrotate.enable = false;
    # No atime metadata writes on every read. The sd-image module sets no
    # root options, so this is the whole mount line; first-boot
    # expand-root-partition (the resize unit) finds the root via findmnt
    # and is unaffected.
    fileSystems."/".options = ["noatime"];

    # ---- Raw image padding ----
    # The 8 MiB pre-partition gap only serves boards whose SPL is dd-ed
    # ahead of the table; the Pi loads u-boot.bin from the FAT itself.
    # The 30 MiB FAT holds a ~20 MiB payload (bootcode/start*.elf/dtbs/
    # armstub/u-boot). Overfill is build-gated by the builder's
    # fsck.vfat, so shrinking fails the build, never a deployed card.
    sdImage.firmwarePartitionOffset = 2;
    sdImage.firmwareSize = 26;

    # Unique flashable image name per witness: piN.img[.zst].
    image.baseName = lib.mkDefault configName;
  };
}
