{
  disko.devices = {
    disk = {
      samsung-980 = {
        type = "disk";
        device = "/dev/disk/by-id/nvme-Samsung_SSD_980_1TB_S649NX0T114882D";
        content = {
          type = "gpt";
          partitions = {
            NIXOS_BOOT = {
              size = "1G";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                extraArgs = ["-n" "NIXOS_BOOT"];
              };
            };
            ZFS = {
              size = "100%";
              content = {
                type = "zfs";
                pool = "zroot";
              };
            };
          };
        };
      };
    };

    zpool = {
      zroot = {
        type = "zpool";
        mountpoint = null;
        datasets = {
          # PLAN §4.3: the persist chain made explicit. These three already exist on the
          # live pool as implicit ancestors of persist/hp/sftpgo (disko creates the parent
          # chain and ZFS inherits mountpoint) - declaring them pins their properties so a
          # re-apply and `zfs get` agree, and the replica plan (persist/hp recursive) has
          # an authored home. dump = §4.1 L3 landing point for the nightly pg_dumpall,
          # recursive-replicated to akos01 as a child of persist/hp.
          #
          # Live-box parity (already-present chain is NOT recreated by disko) - the two
          # manual steps below were applied to the live pool on 2026-10-26:
          #   zfs set mountpoint=/persist zroot/persist      (was the /zroot/persist default)
          #   zfs set mountpoint=/persist/hp zroot/persist/hp
          #   zfs create -o mountpoint=/var/lib/pgdump zroot/persist/hp/dump   # new child
          "persist" = {
            type = "zfs_fs";
            mountpoint = "/persist";
          };
          "persist/hp" = {
            type = "zfs_fs";
            mountpoint = "/persist/hp";
          };
          # dump is what killed the first 2026-10-26 deploy: declaring a dataset makes disko
          # emit a REQUIRED mount for its mountpoint, the dataset did not exist yet, the
          # failing var-lib-pgdump.mount failed local-fs.target, and systemd pulled in
          # emergency.target mid-activation (magic-rollback recovered the box, but only a
          # console reboot did after that). The znapzend-pg-dump ExecStartPre in
          # hosts/hp/default.nix creates the dataset lazily, so this mount is intentionally
          # not load-bearing: nofail turns a missing dump dataset back into a plain
          # `zfs list` gap instead of an emergency shell.
          "persist/hp/dump" = {
            type = "zfs_fs";
            mountpoint = "/var/lib/pgdump";
            mountOptions = ["defaults" "nofail"];
          };
          "persist/hp/sftpgo" = {
            type = "zfs_fs";
            mountpoint = "/var/lib/sftpgo";
          };
          # Unbacked log/metrics siblings (owner call 2026-12-17): journald churn
          # (17G of /var/log today, 16G of it audit) and the local Loki/Prometheus
          # stores were the multi-GB pin on zroot/root's hourly snaps. A top-level
          # dataset sits OUTSIDE every znapzend job's recursive scope (jobs cover
          # zroot/root + zroot/persist/*) with no exclusion list to maintain -
          # the zroot/loki-wal shape on akos01, copied exactly.
          #
          # Live-box parity, same doctrine as zroot/scratch (laptop) and the
          # 2026-10-26 dump incident below: create by hand BEFORE the switch that
          # declares them, or nofail silently degrades the boot to the shadowed
          # root dirs instead of an emergency shell. Validated end-to-end on
          # legion5 2026-12-18 (plan units are whole words: 15min - bare 'm' is
          # MONTHS and znapzend-pre-start dies):
          #   zfs create -o compression=lz4 -o com.sun:auto-snapshot=false \
          #     -o org.znapzend:enabled=off -o mountpoint=/var/log zroot/logs
          #   zfs create -o compression=lz4 -o com.sun:auto-snapshot=false \
          #     -o org.znapzend:enabled=off -o mountpoint=/var/lib/loki zroot/metrics-loki
          #   zfs create -o compression=lz4 -o com.sun:auto-snapshot=false \
          #     -o org.znapzend:enabled=off -o mountpoint=/var/lib/prometheus2 zroot/metrics-prom
          # Carry LIVE data over before switching (mount/unmount + cp are all
          # one-dataset ops; never cp THROUGH a bind of / that already includes the
          # dataset mount - 'are the same file' self-copy trap, measured 2026-12-18):
          #   systemctl stop loki.service prometheus.service
          #   zfs umount zroot/metrics-loki; zfs set mountpoint=/mnt/mig-loki zroot/metrics-loki
          #   cp -a /var/lib/loki/. /mnt/mig-loki/   # same round-trip for metrics-prom
          #   zfs umount zroot/metrics-loki; zfs set mountpoint=/var/lib/loki zroot/metrics-loki
          #   chown -R loki:loki /var/lib/loki; systemctl start loki.service prometheus.service
          # journald's data is a cache - NOT copied; the audit ring IS (sparse cp).
          # After the mount lands, the OLD shadowed dirs on zroot/root are cleaned
          # with the bind trick (no stop/umount of journald needed):
          #   mkdir -p /mnt/oldroot && mount --bind / /mnt/oldroot
          #   du -sh /mnt/oldroot/var/log /mnt/oldroot/var/lib/loki /mnt/oldroot/var/lib/prometheus2  # verify size, then:
          #   rm -rf /mnt/oldroot/var/log/* /mnt/oldroot/var/lib/loki/* /mnt/oldroot/var/lib/prometheus2/*
          #   umount /mnt/oldroot
          # (The bind of / shows the UNDER-mount dirs: non-recursive binds do not
          # carry child mounts. Old znapzend snaps keep pinning the freed space
          # until they age out; `zfs destroy zroot/root@<snap>` hurries that.)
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
          # Loki datadir /var/lib/loki + Prometheus TSDB /var/lib/prometheus2
          # (the nixpkgs stateDir; hp's ExecStart: --storage.tsdb.path=/var/lib/prometheus2/data/).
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
        };
      };
    };
  };
}
