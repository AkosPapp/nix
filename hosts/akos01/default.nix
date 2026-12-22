{
  pkgs,
  config,
  lib,
  ...
}: {
  config = {
    PROFILES.qemu-vm.enable = true;
    # nixpkgs 26.05 removed linuxPackages_hardened ("lack of maintenance"), so
    # modules/system/hardened-kernel.nix rebuilds the pinned kernel with the grafix
    # linux-hardened patchset + the vendored hardened defconfig, keeping the
    # eBPF/kprobe floor coroot/docker/tailscale need. Source and patch are pinned
    # together by the module (owner call 2026-11-12: independently updated flake
    # deps). Takes effect on the NEXT boot; the current generation stays selectable.
    MODULES.system.hardenedKernel.enable = true;
    # 2026-12-18 (owner call): fleet-wide OFF - r4unb02 has been powered off since
    # 2026-12-12 (hp's comment there carries the diagnosis) and every build that
    # wanted it just paid the ssh-ng timeout. Flip back to true after confirming
    # the box is up and reachable (modules/nix/builders/airlab.nix holds the
    # pin/identity doctrine).
    MODULES.nix.builders.airlab = false;
    MODULES.security.sops.enable = true;
    # No X11 / ssh-agent auth on a server (2026-10-24 audit #8).
    MODULES.networking.sshd.x11Forwarding = false;
    MODULES.networking.sshd.agentAuth = false;
    MODULES.networking.tailscale.hostIP = "100.83.255.5";
    # tag:server (2026-12-19): the servers' grouping label (hp, akos01, pi1/pi2/pi3 once
    # enrolled) - marker only (contract at tagOwners."tag:server" in hosts/hp/default.nix);
    # this already-enrolled node re-tags via the reviewed reconcile there, never on rebuild.
    MODULES.networking.tailscale.tags = ["tag:server"];
    # Public SSH host keys keyed by tailnet IP - pinned by every fleet hub catalog
    # (modules/services/herdr.nix). Identity verified 2026-11-10 (keyscan over tailscale0
    # == hp's /root/.ssh/known_hosts pins), not TOFU. The rsa line's comment predates the
    # host's rename from akos01zfs.
    MODULES.networking.sshClient.hostKeys = [
      "100.83.255.5 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHHqlpfnUw96jh5f6doxd+ThejCSC6EwEnxrAPPttMup"
      "100.83.255.5 ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQCexStvKObMSDoxaU3FnygbC/ITflGJChHeHn+6Gpf6RPk01Hf69gs0YWitbutv6G+TNgRheQHjOodpnSHPUQqXdFczoqSC3Ou0LPWUitUHn+aKKkpzzl5iuEaHawH5auZzbYLLMKEopmkEbKn5Haju36u2/3mSc+TXMtOZ+VEZ9ubSxLlfhRQIErJncdmQHJXjphpT8MqxRf6PP6BRB7YSo+vRH/VG0ObN5hnhHzKPirRP3SFkRYjq95JHPuoDtpMdnkuw46pzwwsJMZYgNgMxRyP+P35jK8DzXQ99tpI5AATzY6Zi+bCPv8yN7fERkRRZE00O+V5txVO6df0Gu/MDFoyIpru/RWVnr43hQAQT3H+6NE/7l3KWf1QEe5qi83Mz4AadaFB4cj+aojD0kO6InufnUpiXc2+4dfzTJAH4/o46gMHV29boLQXPlCA3X3HD5wXLm1GYZcqZ3iY1lL2+kYtPSlC+/88whPr5S0kDon8oUhn5bFIX7NJMNgn5vqndpDG1t4iHKXvo0AhbLWMzRc2Mm38pD6fSqqRcpj0hBccJrUe5pqpMt2hiweb56QsVGoED3B7kTn+JjsWnkpb6s1agKGITNQi/DThqCWC2Xy4lE191/Jpvs0IhBxqnshYyzDoJPcfX3ftsHy4fncyQFYgys+qaOA9vC2FnDUNNIw== root@akos01zfs"
    ];
    # Nightly: pull the fastdds discovery-server image (docker-images-update.nix).
    MODULES.virtualisation.docker-images-update.enable = true;
    # Weekly: prune unused images + build cache, volumes never touched (docker-gc.nix).
    MODULES.virtualisation.docker-gc.enable = true;
    # herdr binaries only - no normal user account here (no USERS.akos), so no GUI, and
    # installApp = false keeps vulkan/mesa out of a VM with no display server. hc on PATH
    # makes this box an `hc machine add akos01` target. Why servers stay unmanaged:
    # modules/services/herdr.nix.
    # users.root: the hub (hp) dials as root from its declared catalog; the incoming
    # herdr server needs the 0700 config/state scaffolding (saved screens hold agent
    # scrollback with API keys) plus linger for root's transient units.
    MODULES.services.herdr = {
      enable = true;
      installApp = false;
      users.root = {
        enable = true;
        cli.enable = true;
      };
    };
    # Same phone public key as the hub/laptop; private key stays on the phone.
    users.users.root.openssh.authorizedKeys.keys = [
      (lib.removeSuffix "\n" (builtins.readFile ../../users/herdr-mobile.pub))
    ];
    MODULES.services.syncthing.deviceID = "ZNMNOF4-NH6MXMO-VCFTEPL-4CUQ2DC-Y7VR6WI-NHFOUKS-OK2GXAR-A7SVWQ2";
    MODULES.networking.traefik.enable = true;
    # omp for root (owner ask 2026-11-27; akos has no uid here, same shape as hp's root
    # block). The omniroute provider's default is the canonical clientBaseUrl
    # (https://omniroute.akosp.app/v1 since 2026-12-22) - it follows the DRBD volume,
    # so this config works whichever host is Primary; futurelab keeps the direct path.
    MODULES.services.omp = {
      enable = true;
      users = ["root"];
      secretOwner = "root";
      secretGroup = "root";
    };
    MODULES.services.vaultwarden.enable = true;
    MODULES.services.grafana.enable = true;
    MODULES.services.gymlog.dashboardHost = "hp";
    MODULES.services.homepage.enable = true;
    MODULES.services.prometheus.enable = true;
    # 2026-11-26 (owner ask): this host is the fleet's observability HUB - the single
    # Grafana. Every host remote-writes its TSDB here (acceptRemoteWrite below makes the
    # /api/v1/write receiver + the derived firewall/service-graph admit pushers) and
    # pushes its FLEET logs here (acceptFleetPush); the "Loki (fleet)" datasource is
    # plain loopback over the merged store. The old direction (akos01 mirroring its EVE
    # up to hp as aggregator) is inverted.
    MODULES.services.loki.enable = true;
    MODULES.services.loki.acceptFleetPush = true;
    # journalFleetPush stays off HERE on purpose: this host IS the hub - its journal
    # already lands in the local Loki via loki.write.local, so the fleet writer would
    # only double-write the same store (empty fleetPushTargets + the loopback fleetUrls
    # fallback is exactly the aggregator's declaration).
    MODULES.services.prometheus.acceptRemoteWrite = true;
    # Author the §1.7 PSI-pressure alert rules here; Syncthing ships them to every
    # Prometheus (the hub evaluates them over the merged fleet data).
    MODULES.system.limits.managePressureRules = true;
    # Coroot server - THE fleet aggregation point since 2026-10-26 (hp's server half was
    # disabled; hp + the vm-agents guest push here as agents). UI publishes through
    # Traefik (coroot.<domain>); the local eBPF agent pushes over loopback. Multi-server
    # mode stays supported (modules/services/coroot.nix).
    MODULES.services.coroot.enable = true;
    # 2026-12-03 (owner ask): back to the community server - the EE subscription lapsed
    # (coroot-ee logged "invalid license: subscription inactive" and bannered the UI).
    # community 1.29.x == the enterpriseVersion pin (flag-compatible, append-only
    # migrations), so only ExecStart swaps; the sops license/cloud keys render nothing
    # anymore (module gates them on enterprise). Lost: AI incident RCA. The EE machinery
    # stays in the module for a future license.
    # Coroot RCA -> Postgres metrics for this box's cluster (immich's DB; the agent here
    # collects it). Role/extensions provisioned by postgresql.nix - note the unit is NOT
    # jailed, it talks to the jailed server through the shared /run/postgresql socket.
    # Scrape target: coroot.nix's config.yaml render, not the Coroot UI form (see its header).
    MODULES.services.postgres.corootIntegration.enable = true;
    # PLAN §2 Tier A + §3.4 egress LOG (see modules/security/jail.nix; hp carries the full
    # data-tier set). postgresql here serves the Immich stack over the unix socket; the deny
    # chain only stops NEW outbound flows, replies ride conntrack.
    MODULES.security.jails.postgresql.enable = true;
    MODULES.security.jails.homepage.enable = true;
    # The HA board's own jail row (2026-12-22, design §1b; why not a units-widening
    # of `homepage`: jail.nix:689 comment).
    MODULES.security.jails.homepageHa.enable = true;
    MODULES.security.jails.searx.enable = true;
    MODULES.security.jails.prometheus.enable = true;
    MODULES.security.jails.loki.enable = true;
    MODULES.security.jails.grafana.enable = true;
    MODULES.security.jails.syncthing.enable = true;
    MODULES.security.jails.vaultwarden.enable = true;
    # PLAN §3 (see hp for the rationale; here only the Immich-stack DB user earns an execve
    # key - no code-running agents live on this box).
    # PLAN §7: graph in ENFORCE on this host - flipped deliberately by the 2026-11-13 audit
    # (finding #12: the stale "observe mode, flip after a week" gate prose was the wrong
    # part, not the toggle). Suricata tap on here too since 2026-10-25 - this second tap
    # covers the grafana/loki/prometheus/vaultwarden half of the fleet directly. allow = []
    # holds host-local additions only: cross-host edges live in the fleet table
    # (modules/security/service-graph.nix); undeclared TCP still gets the rate-limited
    # sg-seen log BEFORE the reject, so drift stays observable.
    MODULES.security.serviceGraph = {
      enforce = true;
      enable = true;
      suricata.enable = true;
      allow = [];
    };
    # 2026-11-12: no public door here (no cloudflare services, no funnel), so
    # MODULES.networking.traefik.accessLogs stays off - traefik.nix asserts it.
    # UPDATED 2026-12-21: a Funnel face DID arrive (public.enable below - the
    # assertion's precondition is now met, but accessLogs/suricata-edge stay
    # deliberately OFF here: the hp door is the logged edge, this is the
    # failover belt). The `ha`-tunnel connector + svc advertisement from that
    # change ride the promoter chain, NOT this table's boot path - the units
    # ship their own edges (ha-faces.nix adds the service-proxy ingress).
    MODULES.security.audit.enable = true;
    MODULES.security.audit.execUsers = ["postgres"];
    # PLAN §4: L1 on this box; the hp replica (L2) arrives pushed - no local schedule
    # needed for zroot/persist/hp, znapzend prunes received snapshots at the source.
    MODULES.system.znapzend = {
      enable = true;
      # no dataset of its own - the dir lives on zroot/root and is covered by L1
      pgDumpDir = "/var/lib/pgdump";
      # One-way replication trust, scoped: hp's key (sops znapzend/ssh_key_b64, decoded to
      # /etc/ssh/znapzend/id_ed25519 on hp) may only run replica-shaped `zfs` verbs under
      # zroot/persist/hp here - no shell, no pty, no forwarding, nothing outside the replica
      # (forced-command shell and the authorizedKeys wiring live in
      # modules/system/znapzend.nix).
      acceptPush = {
        enable = true;
        datasetPrefix = "zroot/persist/hp";
        authorizedKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGc2CcdIPHVHIjd9anoANccvB9kL56guCP+vPCfBpboG znapzend-hp-to-akos01";
      };
      jobs = [
        {
          dataset = "zroot/root";
          # 2026-12-17 retention re-plan (owner): NO sub-hour tier on purpose -
          # / is at 97% and immich/loki are write-heavy; COW diffs cost space.
          # 2026-12-17: journald/audit + Loki/Prometheus (beyond the WAL)
          # deliberately live in unbacked zroot siblings (logs/metrics-*),
          # declared in the disko block below.
          plan = "1d=>1h,2w=>1d,4w=>1w";
        }
      ];
      # Restore snaps made here during the 2026-12-17 cleanup age out after a week;
      # znapzend only ever prunes its own labels (module comment).
      foreignSnapPrune.enable = true;
    };

    # Weekly ZFS scrub + stale-scrub alert (modules/system/zfs-scrub.nix).
    # Sat 03:00 staggers vs hp's Sun weekly default; akos01's scrub is 35d
    # stale (since Nov 12) - the first weekly completes the recovery alert.
    MODULES.system.zfsScrub = {
      enable = true;
      interval = "Sat 03:00";
    };

    MODULES.services.fastdds.enable = true;
    # Off per the 2026-10-24 security audit (#2): the broker was anonymous with a
    # readwrite-on-everything ACL, open on every interface. If MQTT comes back, it goes
    # behind a password file (sops) and a tailscale-scoped firewall before akos01 reboots.
    MODULES.services.mosquitto.enable = false;
    MODULES.services.searx.enable = true;
    MODULES.services.immich.enable = true;
    MODULES.nix.substituters.airlab-attic.enable = true;
    MODULES.nix.substituters.airlab-attic.push.enable = true;

    sops.secrets."git.robo4you.at/akos01-nix-autobuild" = {
      mode = "0400";
    };

    services.nix_autobuild = {
      # OFF (2026-10-26): its build loop races manual `deploy --remote-build` runs on this
      # host (contending store/daemon), which aborted an akos01 deploy mid-flight. Flip back
      # on when autobuilding this repo from akos01 is wanted again.
      enable = false;
      settings = {
        repos = [
          {
            url = "github.com/AkosPapp/nix";
            poll_interval_sec = 30;
            branches = ["main"];
            build_depth = 2;
          }
          {
            url = "github.com/AkosPapp/nixvim";
            poll_interval_sec = 30;
            branches = ["main"];
            build_depth = 2;
          }
          {
            url = "github.com/AkosPapp/nix_autobuild";
            poll_interval_sec = 30;
            branches = ["main"];
            build_depth = 2;
          }
          {
            url = "git.robo4you.at/akos.papp/DA2";
            poll_interval_sec = 30;
            branches = ["main"];
            build_depth = 2;
          }
          {
            url = "git.robo4you.at/flyby/blender-sdg";
            poll_interval_sec = 30;
            branches = ["main"];
            build_depth = 2;
            credentials_file = config.sops.secrets."git.robo4you.at/akos01-nix-autobuild".path;
          }
        ];
        n_build_threads = 2;
        builders = ["ssh-ng://builder@r4unb02.airlab"];
        dir = "/tmp/nix_autobuild";
        supported_architectures = ["x86_64-linux"];
        host = "127.0.0.1";
        port = config.PORTS.nixAutobuild;
        copy_to = ["ssh-ng://builder@r4unb02.airlab" "ssh-ng://root@hp"];
      };
    };
    MODULES.networking.traefik.services.nix = "127.0.0.1:${toString config.PORTS.nixAutobuild}";

    networking = {
      useDHCP = true;
    };

    # VPN-aware split DNS (modules/networking/dns/split-dns.nix): dnsmasq as the system
    # resolver, tailnet zones only while tailscale runs, robo4you.at only while netbird
    # really works (its DNS client is disabled in users/akos.nix), public servers as the
    # fallback. The box sits in the lab permanently, so the /airlab forward is static; it
    # advertises the tailnet exit node but accepts no offered routes (its default route is
    # the lab LAN).
    MODULES.networking.dns.splitDns = {
      enable = true;
      acceptRoutes = false;
      advertiseExitNode = true;
      labForward.enable = true;
    };

    environment.systemPackages = with pkgs; [
      wget
      curl
      git
      htop
      tmux
      dnsutils
    ];

    nix.settings = {
      download-buffer-size = 524288000; # 500 MiB
    };

    networking.hostId = "68bf4e0e";
    boot.loader.grub.enable = true;
    boot.supportedFilesystems = ["zfs"];
    boot.zfs.forceImportRoot = false;
    boot.zfs.devNodes = "/dev";
    boot.loader.grub.zfsSupport = true;
    # ARC policy (2026-11-11, owner call): NO zfs_arc_max cap here - this box's files
    # live on a slow CIFS-mounted Ceph drive, so ARC is the difference between 0.1ms and
    # multi-second reads. The 2026-11-11 stall incident (node-exporter >20s hung scrapes
    # at 83% PSI, immich scrape timeouts) needed faster ARC yield, not a smaller ARC:
    # modules/system/zfs-tuning.nix (auto-on with zfs) lifts the reclaim wake-up
    # watermarks so kswapd shrinks the ARC before cgroups stall, and keeps a 1 GiB
    # free-RAM floor the ARC never grows into (arcHeadroom). Measured after: exporters
    # answer in 0.04-0.28s, PSI 0.0, zero direct-reclaim stalls.

    fileSystems."/" = {
      device = "zroot/root";
      fsType = "zfs";
      neededForBoot = true;
    };
    fileSystems."/nix" = {
      device = "zroot/nix";
      fsType = "zfs";
      neededForBoot = true;
    };

    swapDevices = [
      {device = "/dev/disk/by-label/NIXOS_SWAP_VDA";}
      {device = "/dev/disk/by-label/NIXOS_SWAP_VDB";}
    ];

    disko.devices.disk = {
      VDA = {
        device = "/dev/vda";
        type = "disk";
        content = {
          type = "gpt";
          partitions = {
            boot = {
              size = "1M";
              type = "EF02";
            };
            boot-ext4 = {
              size = "1G";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/boot";
                mountOptions = ["defaults"];
              };
            };
            zfs = {
              end = "-16G"; # leave 16G for swap at the end of the disk
              content = {
                type = "zfs";
                pool = "zroot";
              };
            };
            swap = {
              size = "100%";
              content = {
                type = "swap";
                resumeDevice = false;
                extraArgs = ["-L" "NIXOS_SWAP_VDA"]; # unique label per swap partition
              };
            };
          };
        };
      };
      VDB = {
        device = "/dev/vdb";
        type = "disk";
        content = {
          type = "gpt";
          partitions = {
            zfs = {
              end = "-16G"; # leave 16G for swap at the end of the disk
              content = {
                type = "zfs";
                pool = "zroot";
              };
            };
            swap = {
              size = "100%";
              content = {
                type = "swap";
                resumeDevice = false;
                extraArgs = ["-L" "NIXOS_SWAP_VDB"]; # unique label, mirrors VDA
              };
            };
          };
        };
      };
    };

    disko.devices.zpool = {
      zroot = {
        type = "zpool";
        mountpoint = null;
        rootFsOptions = {
          compression = "off";
          "com.sun:auto-snapshot" = "false";
        };

        datasets = {
          root = {
            type = "zfs_fs";
            mountpoint = "/";
            options.canmount = "noauto";
          };
          nix = {
            type = "zfs_fs";
            mountpoint = "/nix";
            options.canmount = "noauto";
          };
          # 2026-12-17: root usage exceeded Loki's 90% WAL cutoff. Keep WAL
          # headroom independent of root and outside its recursive snapshots;
          # Immich/application backup retention stays unchanged.
          loki-wal = {
            type = "zfs_fs";
            mountpoint = "/var/lib/loki/wal";
            options = {
              compression = "lz4";
              refquota = "8G";
              refreservation = "2G";
              "com.sun:auto-snapshot" = "false";
              "org.znapzend:enabled" = "off";
            };
          };
          # Unbacked log/metrics siblings (owner call 2026-12-17, same doctrine as
          # loki-wal above and zroot/scratch on legion5): journald + audit churn and
          # the hub Loki/Prometheus stores must stop pinning zroot/root's snapshots.
          # Top-level datasets are outside the only job's scope (zroot/root).
          # The hub's TSDB (9.1G, the fleet's store) and Loki chunks (467M) move to
          # their own datasets; coroot (719M, genuinely wanted) and immich STAY on the
          # backed root. metrics-loki nests the existing loki-wal mount under
          # /var/lib/loki - systemd orders var-lib-loki.mount before the WAL mount.
          # Caveat: the LIVE loki unit carries a manual ExecStart override pointing at
          # /var/lib/loki/config-repair/loki.json (30d retention drop-in from the
          # Dec-17 disk incident, NOT in this repo). The new mount shadows that file
          # and the switch regenerates the unit anyway - so decide BEFORE the switch
          # whether the repair config survives, and copy it out first if it should.
          #
          # Live-box parity: create the three datasets by hand BEFORE the switch
          # (nofail then downgrades a miss to shadowed-root dirs instead of
          # emergency.target, cf. hosts/hp/disko.nix 2026-10-26) - the zfs create
          # commands and the post-switch bind-trick cleanup of the shadowed old
          # dirs are in hosts/hp/disko.nix verbatim (non-recursive binds expose
          # the UNDER-mount tree, no journald stop).
          # NOTE for /var/lib/loki: the new dataset starts EMPTY, so the WAL mount
          # nests fine but the chunks/rules dirs are re-created by loki on first
          # start (it does not need the old data to boot; the hub store restarts
          # empty - owner accepted losing it, it is the unbacked half of the plan).
          # Freed space keeps being pinned by old znapzend snaps until they age out
          # (4w horizon); `zfs destroy zroot/root@<snap>` hurries it.
          logs = {
            type = "zfs_fs";
            mountpoint = "/var/log";
            options = {
              compression = "lz4";
              "com.sun:auto-snapshot" = "false";
              "org.znapzend:enabled" = "off";
            };
            mountOptions = ["defaults" "nofail"];
          };
          metrics-loki = {
            type = "zfs_fs";
            mountpoint = "/var/lib/loki";
            options = {
              compression = "lz4";
              "com.sun:auto-snapshot" = "false";
              "org.znapzend:enabled" = "off";
            };
            mountOptions = ["defaults" "nofail"];
          };
          metrics-prom = {
            type = "zfs_fs";
            mountpoint = "/var/lib/prometheus2";
            options = {
              compression = "lz4";
              "com.sun:auto-snapshot" = "false";
              "org.znapzend:enabled" = "off";
            };
            mountOptions = ["defaults" "nofail"];
          };
          # immich-pictures = {
          #   type = "zfs_fs";
          #   mountpoint = "/var/lib/immich";
          #   options.compression = "lz4";
          # };
        };
      };
    };

    # Footprint cuts (owner ask 2026-12-17): 512M journal cap + daily store GC.
    # Prometheus retention stays the MODULES default (7d) — the hub's TSDB is the
    # fleet's store; it shrinks only when the owner says so.
    MODULES.system.journal.enable = true;
    MODULES.nix.gc = {
      enable = true;
      # 38 GB /root/.cache/nix fetcher cache incident 2026-12-17 (modules/nix/gc.nix).
      cachePrune = true;
    };
    # Loki retention: the hub holds every host's logs, so it owns the deletion clock.
    # 30d never aged anything (nothing was that old before the manual trim); owner
    # measured ~10 GB / 18 days, so 7d ≈ 4-5 GB steady. hp/legion5 keep the 30d
    # default - their local Loki is only a reboot buffer, the hub is the store.
    MODULES.services.loki.retentionPeriod = "7d";

    # Service-HA DRBD storage prerequisites (plan step 2), GO 2026-12-21:
    # akos01 is data node id 1 (standby) via the hosts/ha-inventory.nix
    # defaults - no per-host overrides; fail-closed gate lives in the module.
    MODULES.system.serviceHa.enable = true;

    # Step-3 takeover (RUNBOOK §10): the promoter owns vaultwarden.service
    # start/stop from the switch that carries this line onward - boot-start
    # is removed (service-ha.nix takeover block), hp carries the symmetric
    # enable+jail+manage so failover to hp works. CAUTION: switching to a
    # closure containing this line STOPS the running vaultwarden.service
    # (activation drops its boot want); the §10 bootstrap + `systemctl
    # start ha-vaultwarden.target` on this (future Primary) node bring it
    # back on the DRBD view. Do not switch without §10 in the window.
    MODULES.system.serviceHa.manage.vaultwarden = true;

    # ---- omniroute dormant takeover partner (step-3 symmetry, 2026-12-21) ----
    # Mirrors the vaultwarden shape (see the §10 block above + hp's
    # "vaultwarden takeover readiness" block): the promoter can only start
    # the ha-omniroute chain on a node that CAN run the gateway, so akos01
    # carries the same app module + the same image + manage=true, and stays
    # DORMANT BY CONSTRUCTION while the volume is Secondary here:
    #   * omniroute.service WantedBy=ha-omniroute.target only (takeover
    #     block) - never boot-started, never activation-started;
    #   * the boot helpers that would otherwise defeat that are dormancy-
    #     guarded in omniroute.nix itself (seed unit: wants + Condition
    #     PathIsMounted under takeover; model-catalog: is-active skip;
    #     watchdog: is-active skip; docker-images-update: no restart of a
    #     stopped unit) - each carries its own dated comment;
    #   * traefik gains omniroute.akos01 + the litellm.akos01 alias (+DNS
    #     +cert), 502 while dormant - an unroutable pointer, not an
    #     exposure; public.enable stays FALSE (the Funnel origin is hp's).
    # Config values = module defaults only (catalog doctrine: no restated
    # model facts). The seed machinery (openrouter/futurelab connections +
    # the management token, sops omniroute_management_key - same file,
    # akos01 is a recipient) mounts and runs HERE on the active role: on a
    # failover switch the seed unit reconciles the nix-declared connections
    # against the volume's live DB (token identical on both hosts, so the
    # management auth is role-agnostic; the per-service keys.<name> rows
    # are NOT declared here - hp owns them, the seed unit never deletes
    # rows it doesn't declare, and the sk- values ride the shared DB).
    # IMAGE: same reference hp's running container uses (verified on hosts
    # 2026-12-21: hp .Image Id 40aac4c0 = akos01's preloaded
    # diegosouzapw/omniroute:next Id 40aac4c0, tag loaded on BOTH - no
    # retag needed, oci "missing" pull policy never reaches the registry
    # while the tag exists locally). :next is a deliberate float (hp's
    # 3.8.55 comment above owns that doctrine); failover version skew is
    # bounded by both hosts running the same nightly puller.
    MODULES.services.omniroute.enable = true;
    MODULES.services.omniroute.image = "diegosouzapw/omniroute:next";
    # akos01's OWN Funnel face (owner scope ask 2026-12-21):
    # https://akos01.<tailnet>:8443/omniroute/v1 - the module wires the loopback
    # funnel entry point, the tailscale serve(map) entry and the service-graph
    # edge (tailscale-serve-traefik derives from it) from this one flag. The
    # funnel ATTR on the tailnet side (nodeAttrs) is granted by the policy
    # authority (hosts/hp/default.nix). HONEST CAVEAT, stated because it is
    # load-bearing for anyone reading this as an HA story: like hp's funnel this
    # is HOST-PINNED - it answers only while the DRBD volume and its gateway run
    # HERE (dormant = Traefik 502). The movable URLs are omniroute.akosp.app
    # (Cloudflare `ha` tunnel, chain-gated connector) and the tailnet service
    # below; this face is the belt for "hp or the CF edge is down AND we failed
    # over". Same path shape as hp's, so an off-tailnet client can hold both.
    MODULES.services.omniroute.public.enable = true;
    # The movable HA faces, configured IDENTICALLY on both data hosts (design
    # local://faces-abstraction.md; the non-derivable values come from
    # hosts/ha-faces.nix): the connector/advertisement units are chain-gated
    # (WantedBy = ha-<res>.target, ConditionPathIsMountPoint on the DRBD
    # bind), so while a volume is Secondary here its faces stay
    # dormant-inactive - the failover switch (the promoter starting the
    # chain) starts them, and nothing boot- or activation-wanted can put a
    # second connector or a second service endpoint on the shared names.
    MODULES.networking.haFaces.omniroute = {
      tailscale.enable = true;
      cloudflare.enable = true;
    };
    MODULES.networking.haFaces.vaultwarden.tailscale.enable = true;
    MODULES.networking.haFaces.homepageHa = {
      resource = "omniroute";
      appUnit = "homepage-dashboard-ha.service";
      tailscale = {
        enable = true;
        svcName = "homepage";
      };
    };
    # The board itself runs on BOTH hosts (this host has homepage.enable =
    # true above): host-local config, boot-wanted; only its FACE follows the
    # volume. Same two lines as hp - the parity is fixture-pinned.
    MODULES.services.homepage.instances.ha = {
      enable = true;
      port = config.PORTS.homepageHa;
    };
    # open-webui.nix defaults enable to omniroute.enable (its docstring),
    # so enabling the gateway here would ALSO boot a second, UNMANAGED chat
    # container on akos01 (WantedBy=multi-user, its own /var/lib volume,
    # outside the takeover) the moment this closure activates. hp set the
    # same explicit false when it retired the UI (owner ask 2026-12-01);
    # the takeover plan covers the gateway volume only - the chat UI stays
    # a hp decision, not a failover side-effect.
    MODULES.services.open-webui.enable = false;
    # ASYMMETRY BY DESIGN until §10.2 runs: hp keeps manage.omniroute=false
    # (its gateway is LIVE traffic - flipping it now would drop the boot
    # want and strand the gateway on an unbootstrapped volume). The §10.2
    # window flips hp's manage.omniroute=true TOGETHER with its bootstrap
    # (force-primary seed, mkfs, rsync) so the stop and the chain start sit
    # in the same window; akos01's flip here is inert because the volume is
    # Secondary + blank here (promoter sees no promotable event; a manual
    # chain start would die at srv-ha-omniroute.mount, exactly like the
    # vaultwarden pre-bootstrap state).
    MODULES.system.serviceHa.manage.omniroute = true;
  };
}
