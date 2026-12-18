# scratch-artifacts: build-artifact directories (.venv, node_modules, target,
# ...) live in a mirror tree on the scratch dataset; the working tree keeps a
# symlink to each. Two legs, one binary (packages/scratch-artifacts):
#
#   * scratch-artifacts-watch - a fanotify daemon that redirects an artifact
#     directory the moment it is created under a watched root;
#   * scratch-artifacts-sweep - a periodic reconciliation pass (boot, resume,
#     and every sweepInterval after) that moves what the events could not:
#     directories that predate enabling, ones created while the machine slept
#     or the daemon was down, ones the watcher deferred because a compiler
#     raced in, and swaps interrupted by a crash.
#
# Why (legion5 owner decision 2026-12-17 - read before enabling elsewhere):
#   zroot/scratch is a dataset with ZERO snapshot or replication jobs (the
#   znapzend schedule covers zroot/root + zroot/persist/* only), so anything
#   moved there is out of the snapshot/replication churn by construction, and
#   `rm -rf /scratch/artifacts/<project>` becomes the cleanup verb instead of
#   `cargo clean` across forty repositories (the live census at ~/Projects
#   depth<=4 measured ~1.6G; deeper trees exist). It is the SAME physical
#   disk: this does NOT reduce SSD wear and nobody should claim it does - the
#   wins are snapshot/replication volume, COW churn off the root dataset, and
#   the one-shot cleanup. With 37G free on zroot/scratch today the owner
#   should either set a zfs quota on it or treat /scratch/artifacts as the
#   first tree to `rm -rf` when space runs short.
#
# The honest ceiling (verified live against kernel 6.18.67 on this machine):
# FAN_CREATE is an INFORMATIONAL event - it fires after mkdir and cannot veto
# or redirect the syscall, and directory creates can only be marked
# filesystem-wide (FAN_MARK_FILESYSTEM). The daemon therefore "redirects at
# create time" by moving the freshly-created (still empty) directory into the
# mirror with a single atomic renameat2(RENAME_EXCHANGE) against a temp
# symlink - the path is never even momentarily absent, and the creator's next
# path lookup lands in the mirror through the link. Content written into a
# PRE-EXISTING directory never fires FAN_CREATE, and an open fd into a moved
# directory cannot be redirected: that is the ceiling of an informational
# event, and exactly why the sweeper is part of the mechanism, not a nicety.
# A crash between the exchange and the content carry leaves a
# `.scratch-swap-*` directory that the next sweep reclaims.
#
# The gate (what counts as an artifact) is gitignore-aware: inside a git work
# tree a candidate directory moves IFF `git check-ignore` reports it ignored -
# the repo's own ignore rules ARE the permission slip, so a committed
# .cargo/config.toml is never touched while an ignored .next/ moves even
# though the name is nowhere in this config; outside any repo only the strict
# `outsideNames` fallback set moves. check-ignore runs in per-repo batches
# with a TTL cache, never per event. Full contract: the C file's header.
#
# Enable per host (legion5 only for now; hp/akos01 have no /scratch at all -
# enabling there fails the units on their RequiresMountsFor before the daemon
# ever opens the fanotify group, and the module's own assertions catch a
# nonsense root list instead).
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) concatStringsSep mkEnableOption mkIf mkOption types;
  cfg = config.MODULES.system.scratchArtifacts;

  # Keep in sync with default_names[] / default_outside_names[] in
  # packages/scratch-artifacts/scratch-artifacts.c (the binary's own defaults,
  # for hand-running). The module renders both lists explicitly.
  # `.cargo` is NOT a default: it is a configuration directory (repos commit
  # .cargo/config.toml); cargo's output lands in target/, and a repo that
  # genuinely ignores .cargo/ gets it through the gitignore gate anyway.
  defaultNames = [
    ".venv"
    "venv"
    "node_modules"
    "target"
    ".cache"
    "__pycache__"
    ".direnv"
    ".nox"
    ".mypy_cache"
    ".pytest_cache"
    ".ruff_cache"
    ".build"
  ];
  defaultOutsideNames = [
    ".venv"
    "venv"
    "node_modules"
    "target"
    ".cache"
    "__pycache__"
    ".direnv"
    ".nox"
    ".mypy_cache"
    ".pytest_cache"
    ".ruff_cache"
  ];
  # Never candidates: a work tree and a nix result symlink are not build
  # output. Hard-wired (not an option) on purpose - a host that could disable
  # it would only shoot itself.
  excludeNames = [".git" "result"];

  # ExecStart is a plain string here (the fleet's shape on this lock - see
  # split-dns.nix; this nixpkgs has no list-valued execStart alias) and systemd
  # splits it on whitespace with NO shell involved. Every argument below is
  # therefore asserted whitespace-free; quoting would be passed through
  # literally, which is worse, so none is used.
  commonArgs =
    builtins.concatMap (r: ["--root" r]) cfg.roots
    ++ [
      "--scratch"
      (toString cfg.scratchDir)
      "--min-idle"
      (toString cfg.minIdleSeconds)
      "--cache-ttl"
      (toString cfg.cacheTtl)
    ]
    ++ builtins.concatMap (n: ["--name" n]) cfg.names
    ++ builtins.concatMap (n: ["--outside" n]) cfg.outsideNames
    ++ builtins.concatMap (n: ["--exclude" n]) excludeNames
    ++ lib.optionals cfg.strictNames ["--strict-names"];

  # Fail-visible guard for a missing scratch dataset (review finding 4,
  # 2026-12-18). The binary mkdir -p's the mirror root (make_dirs() in
  # packages/scratch-artifacts/scratch-artifacts.c:1528), so with the dataset
  # away the boot-catch sweep re-creates the whole artifact mirror INSIDE the
  # snapshotted root dataset - the exact churn this module exists to avoid -
  # and the documented cleanup verb (`rm -rf <scratchDir>/<project>`) would
  # then delete from that root. The units must fail instead of writing.
  #
  # RequiresMountsFor (both units below) is the primary gate; this pre-start
  # is the backstop that checks the thing that actually matters: the mirror's
  # nearest existing ancestor must be on a DIFFERENT filesystem than `/`
  # (measured 2026-12-18 on legion5: / dev 32, /scratch and its mirror root
  # dev 44). See the two units' comments for why the dependency alone is not
  # trusted to cover every mount path.
  #
  # Why not the fleet's other precedent (modules/services/slurm.nix:503-509,
  # a tmpfiles `z` rule): `z` only adjusts a path that already exists as a
  # mount point, so with the dataset absent and no shadow directory yet it is
  # a no-op - and the daemon's own mkdir -p then creates the shadow it was
  # supposed to prevent. No tmpfiles rule here: it can neither see the
  # device difference nor stop a later mkdir, and a rule that touched the
  # directory at all could widen the shadow.
  scratchMountGuard = pkgs.writeShellScript "scratch-artifacts-mount-guard" ''
    set -eu
    scratch=${lib.escapeShellArg (toString cfg.scratchDir)}
    stat=${pkgs.coreutils}/bin/stat
    # The mirror root may legitimately not exist yet on a first enable (the
    # binary creates it), so judge the nearest EXISTING ancestor. If no
    # component of the path exists, that ancestor is `/` itself, which is
    # exactly the case this guard must refuse.
    p=$scratch
    while [ ! -d "$p" ] && [ "$p" != / ]; do
      up=''${p%/*}
      p=''${up:-/}
    done
    if [ "$("$stat" -c %d "$p")" = "$("$stat" -c %d /)" ]; then
      # stderr, not logger: journald keeps unit stderr at level err, which
      # survives any LogLevelMax=warning a host later sets on these units.
      echo "scratch-artifacts: $p is on the root filesystem - the scratch dataset behind $scratch is not mounted; refusing to mirror build artifacts into it" >&2
      exit 1
    fi
  '';
in {
  options.MODULES.system.scratchArtifacts = {
    enable = mkEnableOption ''
      build-artifact redirection into a scratch-dataset mirror: a fanotify
      create-time hook (directories named in `names` under `roots` are moved
      into <scratchDir>/<abs path> and symlinked back, gated by each
      repository's gitignore rules) plus a reconciling sweeper timer.
      Requires a non-scratching dataset mounted where the mirror root lives
      (legion5: zroot/scratch at /scratch). Inert by default on every host.
    '';

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ../../packages/scratch-artifacts/default.nix {};
      description = "The scratch-artifacts derivation (one binary, `watch` + `sweep`).";
    };

    roots = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["/home/akos/Projects"];
      description = ''
        Trees to reconcile and watch. The fanotify mark is filesystem-wide
        (the kernel offers no per-directory mark for FAN_CREATE), so `roots`
        filters candidates in userspace before any name or git work; keep it
        to the working trees that actually hold build output. A root inside
        the mirror is refused.
      '';
    };

    scratchDir = mkOption {
      type = types.path;
      default = "/scratch/artifacts";
      description = ''
        Mirror root: each artifact directory lands at
        <scratchDir>/<its canonical absolute path> - a plain path mirror,
        injective, self-describing, and `rm -rf`-able per project (the
        cleanup verb this whole module exists to enable). MUST live on a
        filesystem other than the root: both units gain
        RequiresMountsFor=<scratchDir> plus an ExecStartPre that fails the
        unit when the path's nearest existing ancestor is still on `/`
        (verified 2026-12-18 - with a `nofail` scratch mount, without that
        gate a missing dataset silently mirrors everything into the
        snapshotted root and makes the `rm -rf` cleanup verb destructive
        there).
      '';
    };

    names = mkOption {
      type = types.listOf types.str;
      default = defaultNames;
      description = ''
        Candidate directory names. Inside a git work tree these are advisory:
        the repo's gitignore verdict governs (under strictNames, both must
        match). Outside any repo, only outsideNames applies. `.git` and
        `result` are permanently excluded, and the daemon never descends into
        a matched directory.
      '';
    };

    outsideNames = mkOption {
      type = types.listOf types.str;
      default = defaultOutsideNames;
      description = ''
        Names moved when NO git work tree governs the path - the strict set:
        no repo governance means no permission slip, so ambiguous words
        (build, dist, out) and configuration directories (.cargo) stay
        untouched.
      '';
    };

    strictNames = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Inside a git work tree, require BOTH the name list AND the gitignore
        verdict, instead of the gitignore verdict alone.
      '';
    };

    minIdleSeconds = mkOption {
      type = types.ints.unsigned;
      default = 300;
      example = 120;
      description = ''
        A non-empty candidate directory must have been quiet this long before
        it moves, so a build's directory is never yanked away mid-write.
        Directories caught mid-write are logged "deferred" and moved by a
        later sweep.
      '';
    };

    cacheTtl = mkOption {
      type = types.ints.unsigned;
      default = 300;
      description = ''
        Lifetime of the gitignore and work-tree verdicts the daemon caches
        between fanotify bursts. A .gitignore edit takes effect within this
        many seconds (the sweeper re-asks with the same cache).
      '';
    };

    sweepInterval = mkOption {
      type = types.str;
      default = "15min";
      example = "1h";
      description = ''
        Reconciliation period. Persistent=true makes the first pass after a
        boot (or resume, once the timer next ticks) catch up on everything
        the machine missed while asleep or while the daemon was down.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.roots != [];
        message = "MODULES.system.scratchArtifacts.roots must not be empty when enabled: the fanotify mark is filesystem-wide anyway, and with no roots there is nothing this service is allowed to redirect.";
      }
      {
        assertion = let
          values = cfg.roots ++ cfg.names ++ cfg.outsideNames;
        in
          builtins.all (v: !builtins.elem " " (lib.stringToCharacters v)) values;
        message = "MODULES.system.scratchArtifacts: roots/names/outsideNames must not contain spaces - ExecStart is rendered as a whitespace-split systemd string, not a shell command.";
      }
      {
        assertion = !(builtins.any (r: lib.hasPrefix (toString cfg.scratchDir) r) cfg.roots);
        message = "MODULES.system.scratchArtifacts.roots must not contain the mirror ${toString cfg.scratchDir} or anything under it - watching the mirror would feed the daemon its own events.";
      }
    ];

    systemd.services.scratch-artifacts-watch = {
      description = "Redirect new build-artifact directories into ${toString cfg.scratchDir} (fanotify create hook)";
      wantedBy = ["multi-user.target"];
      # The mirror root lives on a ZFS dataset: start once the filesystems
      # are mounted, not in parallel with mounting them.
      after = ["local-fs.target"];
      wants = ["local-fs.target"];
      # Dated 2026-12-18 (review finding 4): zroot/scratch mounts `nofail`
      # (hosts/legion5/disko.nix:74-78), so when it is away local-fs.target
      # still comes up and this unit would happily run - and because the
      # binary mkdir -p's the mirror root, "run" means mirroring the whole
      # artifact tree into the snapshotted root dataset. RequiresMountsFor
      # adds Requires+After on the mount unit covering <scratchDir>
      # (systemd's RequiresMountsFor semantics: it requires the mount unit
      # to be active, not merely ordered after local-fs). It is not a
      # complete guarantee: a mount of the same path performed outside
      # systemd's mount-unit machinery (an out-of-band `mount --bind`, a
      # zfs mount with the generator bypassed) keeps the unit "satisfied"
      # while the dataset is still absent, and a plain shadow directory
      # left under /scratch is itself under the /scratch mount unit. The
      # ExecStartPre below is the load-bearing check: it refuses to start
      # unless the nearest existing ancestor of the mirror root is on a
      # different device than /. Either way the outcome is loud, never a
      # silent write to zroot: a dependency-failed start leaves the unit
      # inactive with "start request repeated too quickly"/dependency errors
      # in the journal, and an ExecStartPre refusal hits Restart=on-failure +
      # RestartSec=5s + startLimitIntervalSec=0 and retries forever.
      # (verified 2026-12-18: this nixpkgs has no `requiresMountsFor` service
      # option - it is a free-form Unit-section key, so it goes through
      # unitConfig like the fleet's other raw Unit keys.)
      unitConfig.RequiresMountsFor = toString cfg.scratchDir;
      # A restart is wanted when the binary changes (the unit's ExecStart
      # text already triggers it) and transient fanotify failures (scratch
      # momentarily away) must not permanently give up.
      restartTriggers = [cfg.package];
      startLimitIntervalSec = 0;
      serviceConfig = {
        ExecStartPre = "+${scratchMountGuard}";
        ExecStart = "${cfg.package}/bin/scratch-artifacts watch " + concatStringsSep " " commonArgs;
        Restart = "on-failure";
        RestartSec = "5s";
        # What the daemon must keep: writes to `roots` (under /home) and to
        # the mirror (under /scratch), and root's own capabilities - the
        # fanotify group needs CAP_SYS_ADMIN and handle resolution needs
        # CAP_DAC_READ_SEARCH, so the sandbox must not strip capabilities.
        # ProtectSystem=full (read-only /usr /etc /boot only), NOT strict:
        # strict also locks /home and /scratch, which is everything the daemon
        # writes (measured 2026-12-18 on the sweep twin: first redirect EROFS).
        # ProtectHome would hide the roots, so it stays off; NoNewPrivileges
        # costs nothing (root never execs anything that needs the bit).
        ProtectSystem = "full";
        ProtectHome = false;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };

    systemd.services.scratch-artifacts-sweep = {
      description = "Reconcile build-artifact redirects into ${toString cfg.scratchDir} (move what events missed)";
      after = ["local-fs.target"];
      wants = ["local-fs.target"];
      # Dated 2026-12-18 (review finding 4): same gate as the watch unit above,
      # and this one is the more dangerous leg - the boot-catch sweep (OnBootSec
      # = "1min") is what would re-create the whole ~1.6G mirror under
      # zroot/root while the dataset is away. See the watch unit's comment for
      # the guarantee and its limits; here a guard failure fails the oneshot
      # loudly in the journal and the next timer tick retries.
      unitConfig.RequiresMountsFor = toString cfg.scratchDir;
      serviceConfig = {
        Type = "oneshot";
        ExecStartPre = "+${scratchMountGuard}";
        # Idempotent by construction: every pass only touches real directories
        # the gate allows and logs what it kept, so re-running is the design.
        ExecStart = "${cfg.package}/bin/scratch-artifacts sweep " + concatStringsSep " " commonArgs;
        # full, not strict: strict read-only mounts the WHOLE hierarchy bar the
        # API fs (systemd docs; measured 2026-12-18 on legion5 - under strict the
        # first sweep died EROFS writing /scratch, which is off /usr /etc /boot
        # and only needs the classic trio locked).
        ProtectSystem = "full";
        ProtectHome = false;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };

    systemd.timers.scratch-artifacts-sweep = {
      wantedBy = ["timers.target"];
      timerConfig = {
        # Boot catch-up: the first enable's ~1.6G migration happens here,
        # shortly after the filesystems are up.
        OnBootSec = "1min";
        OnUnitActiveSec = cfg.sweepInterval;
        # Missed ticks (suspend, daemon down) run once on the next wake.
        Persistent = true;
      };
    };
  };
}
