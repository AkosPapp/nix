{
  disko.devices = {
    disk = {
      samsung-pm9a1 = {
        type = "disk";
        device = "/dev/disk/by-id/nvme-SAMSUNG_MZVL21T0HCLR-00BL2_S64NNF0X101746";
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
              end = "-32G";
              content = {
                type = "zfs";
                pool = "zroot";
              };
            };
            NIXOS_SWAP = {
              size = "100%";
              content = {
                type = "swap";
                resumeDevice = true; # resume from hiberation from this device
                extraArgs = ["-L" "NIXOS_SWAP"];
              };
            };
          };
        };
      };
    };

    zpool = {
      zroot = {
        datasets = {
          "persist/legion5/system-connections" = {
            type = "zfs_fs";
            mountpoint = "/etc/NetworkManager/system-connections";
          };
          "persist/legion5/home" = {
            type = "zfs_fs";
            mountpoint = "/home";
          };
          "persist/legion5/home/akos" = {
            type = "zfs_fs";
            mountpoint = "/home/akos";
          };
          # Job scratch: a sibling of persist/, not a child. legion5's snapshot/replication scope (hosts/legion5/default.nix, PLAN §4.1-4.2)
          # is zroot/root + zroot/persist/legion5, so a top-level dataset falls outside both with
          # no exclusion rule to maintain - and multi-GB training/inference scratch stays out of
          # the hourly snaps and off the wire to hp. The other half of the reason: /tmp on this
          # box is a directory on zroot/root, i.e. ON the snapshotted dataset, which is why
          # Slurm's TmpFS is pointed here instead (modules/services/slurm.nix).
          #
          # refquota because /home shares this pool: scratch with no ceiling is how a laptop
          # reaches 100% and cannot boot. Raise it with `zfs set refquota=<size> zroot/scratch`.
          #
          # Live-box parity, per PLAN §4.3 (declare in disko, create by hand, keep them equal or
          # the next reboot disagrees): the dataset was created before the switch that declared it
          #   zfs create -o refquota=200G -o mountpoint=/scratch zroot/scratch
          # and `nofail` is here because of hp's 2026-10-26 activation, where a declared dataset
          # that did not exist yet made its required mount fail local-fs.target and pulled the
          # whole switch into emergency.target (see hosts/hp/disko.nix). A missing scratch should
          # cost a job, not the boot.
          "scratch" = {
            type = "zfs_fs";
            mountpoint = "/scratch";
            options.refquota = "200G";
            mountOptions = ["defaults" "nofail"];
          };
          # Unbacked log/metrics siblings (owner call 2026-12-17): journald churn
          # (721M /var/log today, 554M journal) and the local Loki/Prometheus stores
          # were pinning multi-GB in zroot/root's hourly snaps. Top-level datasets sit
          # OUTSIDE every znapzend job's recursive scope (jobs: zroot/root +
          # zroot/persist/legion5) with no exclusion list to maintain - same shape as
          # scratch above and akos01's zroot/loki-wal.
          #
          # Live-box parity, same doctrine as scratch (create BEFORE the switch that
          # declares them; nofail keeps a missing dataset out of local-fs.target,
          # cf. hosts/hp/disko.nix 2026-10-26) - the three zfs create commands and
          # the post-switch bind-trick cleanup of the shadowed old dirs are in
          # hosts/hp/disko.nix verbatim.
          # Freed space keeps being pinned by old znapzend snaps until they age out
          # (7d horizon here); `zfs destroy zroot/root@<snap>` hurries that.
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
          # Loki datadir /var/lib/loki; Prometheus stateDir /var/lib/prometheus2
          # (nixpkgs default; legion5's ExecStart uses the same path).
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
