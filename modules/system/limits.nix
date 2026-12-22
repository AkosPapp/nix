# LIMITS - the resource-limit registry (PLAN.md §1), deliberately mirroring
# modules/networking/ports.nix: one attrset, everything derived and asserted from it.
#
# How it works:
#   - `LIMITS` IS the table: the fleet-wide §1.3 defaults arrive as the option's default value,
#     so a host tunes a single field (LIMITS.ollama.memMax = "12G") and submodule merging keeps
#     the rest of the row. Each row says WHEN it applies here (a predicate over the usual
#     enable options) and WHICH units/container it caps; inactive rows are inert. Predicates,
#     not "does the unit exist" probes: reading config.systemd.services from a module that
#     WRITES it would recurse, and nested definitions mint ghost units (see the generation
#     block below).
#   - Opt a row out explicitly (a deliberate coverage choice, mirroring PORTS):
#         LIMITS.ollama = lib.mkForce { when = _: false; };
#   - `MODULES.system.limits.memoryBudget` (set per host) turns it into an eval-time assertion:
#     the sum of every ACTIVE row's MemoryHigh must fit the machine - "catch drift at eval
#     time, not at 03:00 when OOM kills prometheus".
#   - Docker containers ride under docker.service, so unit-level caps never reach them; rows with
#     a dockerName get the equivalent `--memory`/`--cpus`/`--pids-limit` flags instead (§1.5's
#     slice alternative). `nice` rows get Nice=19 + IOSchedulingClass=idle in place of the bfq
#     IOWeight machinery (§1.6).
#   - §1.7 observability (PSI collector, pressure alerts) lives in prometheus.nix / grafana.nix.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption mkIf mkMerge types;

  cfg = config.MODULES.system.limits;

  rowType = types.submodule {
    options = {
      when = mkOption {
        type = types.nullOr (types.functionTo types.bool);
        default = null;
        description = ''
          Predicate over the host's config deciding whether this row is active here.
          CONTRACT: must be total - never throw. Guard every option read with `or false`
          (builtins.tryEval does NOT catch missing-attribute errors on this nix, and the
          predicate is called while merging this module's config on every host, including
          ones where the inspected module is not imported at all).
        '';
      };
      units = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        description = "systemd units this row caps; all must exist whenever `when` is true.";
      };
      dockerName = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "OCI container this row caps via --memory/--cpus/--pids-limit instead of unit cgroup options (containers ride under docker.service, unreachable from unit caps).";
      };
      cpuOnly = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = "Quota only, no memory wall - the §1.5 ollama reasoning (also privileged eBPF agents).";
      };
      tasks = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "TasksMax / --pids-limit. Counts THREADS too, so thread-heavy runtimes need slack.";
      };
      cpu = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "200%";
        description = "CPUQuota / --cpus.";
      };
      memHigh = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "768M";
        description = "MemoryHigh - the throttle line; reclaim pressure starts here.";
      };
      memMax = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "MemoryMax / --memory - the wall. Budget-checked when MODULES.system.limits.memoryBudget is set.";
      };
      nice = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = "Nice=19 + IOSchedulingClass=idle for background-IO services (§1.6).";
      };
      note = mkOption {
        type = types.str;
        default = "";
        description = "Why the row looks the way it does.";
      };
    };
  };

  toBytes = s: let
    m = builtins.match "([0-9]+)([KMG]?)" s;
    mult =
      {
        "" = 1;
        K = 1024;
        M = 1024 * 1024;
        G = 1024 * 1024 * 1024;
      }
    .${
        builtins.elemAt m 1
      };
  in
    assert m != null;
      (builtins.fromJSON (builtins.head m)) * mult;

  # --cpus wants "1.5" where CPUQuota wants "150%". Integer math with a hand-built decimal:
  # nix >= 2.34 truncates int/int unconditionally where it used to yield a rational (measured
  # 2026-10-30: 150/100 -> 1, 50/100 -> 0), so the old `toString (pct / 100)` silently shaves
  # omniroute's 150% row to --cpus=1 on every docker host - and a 0 renders as UNLIMITED to
  # docker, so a sub-100% row escapes its cap entirely rather than shrink it.
  cpusFromQuota = q: let
    m = builtins.match "([0-9]+)%" q;
    pct = builtins.fromJSON (builtins.head m);
    whole = pct / 100;
    frac = pct - whole * 100;
    decimals =
      if frac < 10
      then "0${toString frac}"
      else toString frac;
  in
    assert m != null;
      if frac == 0
      then toString whole
      else "${toString whole}.${decimals}";

  # §1.3's "boring tier, one default", parameterised by unit + predicate.
  # 2026-11-11: high 256M -> 512M - the throttle line sat INSIDE the working set of two
  # members (redis/netbird churn past 256M under real traffic), the below-the-set
  # permanent-reclaim failure immichMl documents. Fleet services that never all spike at
  # once; the ZFS ARC on top of them is shrinkable cache, not contention (owner decision
  # 2026-11-11). The max line keeps the actual wall.
  boring = unit: when: {
    inherit when;
    units = [unit];
    tasks = 128;
    cpu = "100%";
    memHigh = "512M";
    memMax = "768M";
  };

  # Small Go binaries that must answer while everything else burns.
  # 2026-10-27: the old numbers (tasks=16, high=32M, max=64M) strangled akos01's pair -
  # node-exporter peaked at 39M, postgres-exporter sat pinned at 64M (memory.events:
  # 3.78M/6.7M high-hits) and ran 15 threads against the 16-task cap; both froze
  # mid-scrape: backlog 4096/4096, prometheus targets down, coroot pressure alerts.
  # 2026-11-11: high 96M -> 160M - akos01's node-exporter carries the full scrape surface
  # now and sits at 116M steady (coroot still alerting "high memory stall", PSI avg300
  # ~90%); the high line was throttling a healthy exporter into reclaim. 160M keeps a
  # real margin over the working set (max 192M still can't eat the box).
  tiny = unit: when: {
    inherit when;
    units = [unit];
    tasks = 64;
    cpu = "25%";
    memHigh = "160M";
    memMax = "192M";
    note = "monitoring must survive everyone else - tiny but guaranteed.";
  };

  # ---------------------------------------------------------------- the §1.3 table ---------
  # One row per unit group; rows never span units with different lifetimes (that would write
  # empty serviceConfig attrs into units absent on some hosts).
  table =
    {
      synapse = {
        when = c: (c.services.matrix-synapse.enable or false);
        units = ["matrix-synapse"];
        tasks = 192;
        cpu = "200%";
        memHigh = "1536M";
        memMax = "2G";
        note = "synapse threads heavily.";
      };
      matrixMas = {
        when = c: (c.MODULES.services.matrix.enable or false) && (c.MODULES.services.matrix.mas.enable or false);
        units = ["matrix-mas"];
        tasks = 192;
        cpu = "200%";
        memHigh = "1G";
        memMax = "1536M";
        note = "MAS is python.";
      };
      postgresql = {
        when = c: (c.services.postgresql.enable or false);
        units = ["postgresql"];
        tasks = 96;
        cpu = "200%";
        memHigh = "1G";
        memMax = "1536M";
        note = "96 = 64 backend slots (max_connections pinned to 64 by the assertion below) + bgworkers/autovacuum/threads.";
      };
      traefik = {
        when = c: (c.services.traefik.enable or false);
        units = ["traefik"];
        tasks = 128;
        cpu = "100%";
        memHigh = "256M";
        memMax = "384M";
      };
      ollama = {
        when = c: (c.MODULES.services.ollama.enable or false);
        units = ["ollama"];
        tasks = 512;
        cpu = "700%";
        cpuOnly = true;
        note = "§1.5 exception: a memory wall below model+KV size doesn't sandbox, it kills inference. Quota only until the catalogue stabilises, then memMax = largest model + 20%.";
      };
      immichServer = {
        when = c: (c.services.immich.enable or false);
        units = ["immich-server"];
        tasks = 256;
        cpu = "200%";
        # 2026-11-11: 1G/1536M -> 1536M/2G. The below-the-working-set throttle
        # immichMl documents, on the server half: MemoryCurrent 1234M against
        # MemoryHigh 1G, cgroup PSI some/avg300 pinned near 90% (coroot's "high
        # memory stall" alert live, not stale). High sits above the observed set;
        # max keeps 512M of burst room.
        memHigh = "1536M";
        memMax = "2048M";
      };
      immichMl = {
        when = c: (c.services.immich.machine-learning.enable or false);
        units = ["immich-machine-learning"];
        tasks = 256;
        cpu = "200%";
        # 2026-10-27: the CLIP/face worker's steady-state RSS is ~900M (measured on
        # akos01) - capping BELOW the working set keeps the unit in permanent reclaim,
        # which surfaced as gunicorn WORKER TIMEOUT + coredumps on hp and a CLOSE-WAIT
        # storm (ML calls dying mid-request). High now sits above the observed set; max
        # leaves room for one model load burst.
        memHigh = "1280M";
        memMax = "2048M";
        note = "ML does not need the moon - but it does need its model resident.";
      };
      redisImmich = boring "redis-immich" (c: (c.services.redis.servers.immich.enable or false));
      redisImmichExporter = boring "redis-immich-latency-exporter" (c: c.services.redis.servers.immich.enable or false);
      redisSearx = boring "redis-searx" (c: (c.services.redis.servers.searx.enable or false));
      # The loopback installer/mcp daemons: thin ASGI proxies (uvicorn + mcp) - memory
      # is the connection pool, not a model, so the boring tier's floor is ample. One
      # row each so a runaway cannot pile onto the gateway container.
      installerMint = boring "installer-mint" (c: (c.MODULES.services.installerMint.enable or false));
      mcpPerplexity = boring "mcp-perplexity" (c: (c.MODULES.services.mcpPerplexity.enable or false));
      gymlog = tiny "gymlog" (c: c.MODULES.services.gymlog.enable);
      zoteroExport = boring "zotero-library-export" (c: c.MODULES.services.vaultSearch.zotero.export);
      # The vault-search pair (modules/services/vault-search.nix): ONE row for the
      # daemon + its indexer oneshot - same-lifetime pair, and the budget counts the
      # 512M throttle line once while capping both units. The working sets are an f32
      # vector matrix (~18MB at measured note counts) plus a gateway round trip's
      # JSON - the boring tier's floor is ample, as for the thin ASGI daemons above.
      vaultSearch = {
        when = c: (c.MODULES.services.vaultSearch.enable or false);
        units = ["vault-search" "vault-search-index"];
        tasks = 128;
        cpu = "100%";
        memHigh = "512M";
        memMax = "768M";
      };
      # The music pair (modules/services/music.nix, owner ask 2026-12-19).
      # Navidrome is the heavier leg: its transcoder spawns ffmpeg per
      # client-hung bitrate and the scanner walks the whole library on startup
      # (watched dirs ride inotify, not CPU), so it earns 2 cores while the
      # thin MCP daemon rides the boring tier with its indexer-adjacent twins.
      navidrome = {
        when = c: (c.MODULES.services.music.enable or false);
        units = ["navidrome"];
        tasks = 256;
        cpu = "200%";
        memHigh = "512M";
        memMax = "768M";
      };
      musicGlue = boring "music-glue" (c: (c.MODULES.services.music.enable or false));

      grafana = {
        when = c: (c.services.grafana.enable or false);
        units = ["grafana"];
        # Grafana 13's Go plugin subprocesses exhausted this cgroup's 128 tasks
        # on 2026-12-12 (pids.events max=682, Go newosproc, Traefik 502s).
        tasks = 256;
        cpu = "100%";
        memHigh = "384M";
        memMax = "512M";
      };
      prometheus = {
        when = c: (c.services.prometheus.enable or false);
        units = ["prometheus"];
        tasks = 128;
        cpu = "200%";
        memHigh = "1536M";
        memMax = "2G";
        note = "tsdb churns, but the fleet retention doesn't need 3G.";
      };
      loki = {
        when = c: (c.services.loki.enable or false);
        units = ["loki"];
        tasks = 128;
        cpu = "200%";
        memHigh = "1536M";
        memMax = "2G";
      };
      coroot = {
        when = c: (c.MODULES.services.coroot.enable or false);
        # Native unit since 2026-10-27 (was the docker-coroot container).
        units = ["coroot"];
        tasks = 256;
        cpu = "200%";
        memHigh = "768M";
        memMax = "1G";
      };
      corootAlerts = {
        # The receiver unit on the agent host (the room cache + two tiny HTTP legs per alert).
        when = c: (c.MODULES.services.corootAlerts.enable or false);
        units = ["coroot-alerts"];
        tasks = 64;
        cpu = "50%";
        memHigh = "64M";
        memMax = "96M";
      };
      corootAlertConfigure = {
        # The hourly REST reconciler on the SERVER host (serverHalfActive is the module's
        # derived "the wiring half runs here" flag - a separate row per side because the
        # row contract demands every named unit exists whenever `when` is true).
        when = c: (c.MODULES.services.corootAlerts.serverHalfActive or false);
        units = ["coroot-alert-configure"];
        tasks = 64;
        cpu = "50%";
        memHigh = "64M";
        memMax = "96M";
      };
      corootClickhouse = {
        when = c: (c.MODULES.services.coroot.enable or false);
        units = ["docker-coroot-clickhouse"];
        dockerName = "coroot-clickhouse";
        # tasks >= 512 + slack: ClickHouse's BackgroundSchedulePool asks the global thread
        # pool for exactly its background_schedule_pool_size (512 on 8 vcpu), and aborts
        # with "Couldn't get 512 threads from global thread pool" when --pids-limit caps
        # mid-startup. That abort segfault-looped the container on akos01 for ~40 min
        # (2026-10-25, exit 139 every minute, reproduced in isolation).
        tasks = 1024;
        cpu = "200%";
        memHigh = "1G";
        memMax = "3G";
        note = "ClickHouse caches aggressively; the High line is what keeps it honest. memMax 3G matches the server-wide <max_server_memory_usage> cap in coroot.nix's drop-in.";
      };
      corootNodeAgent = {
        when = c: (c.MODULES.services.coroot.enable or false) || (c.MODULES.services.coroot.agentEnable or false);
        # Native unit on hosts since 2026-10-27 (was the docker-coroot-node-agent container).
        units = ["coroot-node-agent"];
        tasks = 128;
        cpu = "50%";
        cpuOnly = true;
        note = "privileged eBPF: capping its memory turns observability into an outage source.";
      };
      omniroute = {
        when = c: (c.MODULES.services.omniroute.enable or false);
        units = ["omniroute"];
        dockerName = "omniroute";
        tasks = 128;
        cpu = "600%";
        memHigh = "3584M";
        memMax = "4G";
        # 2026-11-30: 2560M/3G -> 3584M/4G with OMNIROUTE_MEMORY_MB 2048 -> 3072.
        # Keep this row and that env coherent: wall = heap + ~1G off-heap (rss peak
        # measured 1.4G under a 2G heap; 6.4G free on hp); omniroute.nix carries the
        # paired history.
        # Invariants from the 2026-11 incidents:
        # - The chat-admission guard reads this container's OWN --memory limit and
        #   sheds 503 "resource_pressure" at 85% (high) / 92% (critical) of it
        #   (2026-11-11 hp shed every /v1/chat/completions when the old wall put the
        #   trip inside the daily peak). Size so the healthy window covers the peak
        #   +40%: the guard sheds (visible) before the OOM kills (silent).
        # - The :latest image leaks ~36M/day (coroot RSS ramp 735M -> 989M over
        #   2026-11-13..19; kernel OOM at the then-1G wall on 11-20). Upstream,
        #   unfixed - watch the 503 "resource_pressure" alert as the leak's
        #   signature, and re-tighten this row when a fix lands.
        # - The [HEALTHZ] event-loop stalls are app-internal, not resource
        #   starvation: strace during a timeout showed ~68% futex + munmap churn
        #   from the worker-pool lifecycle (upstream, unfixed); CPU quota only
        #   amplified (throttle-freezes stall the loop), and bigger heap = rarer V8
        #   majors, which is what the 11-29/11-30 raises buy - headroom, not a cure.
      };
      trilium = {
        when = c: (c.MODULES.services.trilium.enable or false);
        units = ["trilium"];
        dockerName = "trilium";
        tasks = 128;
        cpu = "100%";
        memHigh = "256M";
        memMax = "384M";
      };
      scirius = {
        when = c: (c.MODULES.services.scirius.enable or false);
        units = ["scirius"];
        dockerName = "scirius";
        # gunicorn master + MODULES.services.scirius.gunicornWorkers (3) sync workers +
        # suri_reloader + the python manage.py migration pass on first boot. Upstream's
        # own 2*nproc+1 default (hp: 17 fat Django workers) is replaced by the module's
        # entrypoint shim (see scirius.nix); ~350M per Django worker sizing: wall = 1G
        # + headroom. The UI's heavy operations (ruleset tarball builds) are offloaded
        # to celery - that's the separate sciriusCelery row.
        tasks = 192;
        cpu = "200%";
        memHigh = "1G";
        memMax = "1536M";
      };
      sciriusCelery = {
        when = c: (c.MODULES.services.scirius.enable or false);
        units = ["scirius-celery"];
        dockerName = "scirius-celery";
        # celery --concurrency=2 prefork pool; ruleset updates are bursty CPU (tar
        # extraction, rule parsing) on a personal-NDR queue depth. Nothing latency-
        # critical rides it, so it sits below the UI row.
        tasks = 128;
        cpu = "100%";
        memHigh = "512M";
        memMax = "768M";
      };
      rabbitmq = {
        when = c: (c.services.rabbitmq.enable or false);
        units = ["rabbitmq"];
        # BEAM's scheduler + async thread pools make erlang task-hungry even when idle;
        # traffic here is scirius's own celery queue (one admin, periodic ruleset jobs),
        # so the memory tier stays boring with thread slack on top.
        tasks = 192;
        cpu = "100%";
        memHigh = "512M";
        memMax = "768M";
        note = "scirius.nix's celery broker (loopback-only, module-internal); grows a real workload only if a second rabbit consumer ever ships.";
      };
      joplin = {
        when = c: (c.MODULES.services.joplin.enable or false);
        units = ["joplin"];
        dockerName = "joplin";
        # An Electron desktop plus a streamed session. The GPU encode (render node
        # passed) would fit 100%, but the software fallback full-readbacks and
        # x264-encodes on CPU - one core was hp's "slideshow" config (measured
        # 2026-10-27), so the row carries slack for it. Idle session ~1G: memHigh
        # just above (1536M broke hp's 18G budget sum the same night), wall 2G.
        tasks = 256;
        cpu = "300%";
        memHigh = "1280M";
        memMax = "2G";
      };
      slurmctld = {
        when = c: (c.MODULES.services.slurm.enable or false);
        units = ["slurmctld"];
        tasks = 256;
        cpu = "100%";
        memHigh = "256M";
        memMax = "512M";
        note = "single-node controller: no fan-out, but it has to answer sinfo while the machine is loaded, so it is boring-tier with a little slack";
      };
      slurmd = {
        when = c: (c.MODULES.services.slurm.enable or false);
        units = ["slurmd"];
        tasks = 512;
        cpu = "100%";
        memHigh = "256M";
        memMax = "512M";
        # Only the launcher is capped here. The job processes are transient `slurmstepd-*` scopes
        # that slurmd asks the SYSTEM manager to start in slurm.slice (cgroup.conf CgroupSlice),
        # so they are not children of this unit and no LIMITS row can name a transient scope -
        # that ceiling lives in MODULES.services.slurm.jobSlice instead.
        note = "the launcher, not the workload; jobs are scoped in slurm.slice (see modules/services/slurm.nix)";
      };
      homepage = boring "homepage-dashboard" (c: (c.services.homepage-dashboard.enable or false));
      # The HA/external board (modules/services/homepage.nix `instances.ha`,
      # design local://faces-abstraction.md §1b): the same node-process
      # runtime as the main board, so the same boring-tier row, predicate
      # derived from the instance attr it renders for.
      homepageHa = boring "homepage-dashboard-ha" (c: (c.MODULES.services.homepage.instances.ha.enable or false));
      searx = boring "searx" (c: (c.services.searx.enable or false));
      sftpgo = {
        when = c: (c.services.sftpgo.enable or false);
        units = ["sftpgo"];
        tasks = 128;
        cpu = "100%";
        memHigh = "256M";
        memMax = "512M";
      };
      transmission = {
        when = c: (c.services.transmission.enable or false);
        units = ["transmission"];
        tasks = 128;
        cpu = "100%";
        memHigh = "256M";
        memMax = "512M";
        nice = true;
        note = "the §1.6 alternative to bfq/IOWeight: idle scheduling instead of fairness weights.";
      };
      syncthing = {
        when = c: (c.services.syncthing.enable or false);
        units = ["syncthing"];
        tasks = 128;
        cpu = "100%";
        memHigh = "512M";
        memMax = "768M";
        nice = true;
        note = "second IO abuser (§1.6); rescan storms must not starve ZFS.";
      };
      hermes = {
        when = c: (c.MODULES.services.hermes-agent.enable or false);
        units = [
          "hermes-agent"
          "hermes-webui"
        ];
        tasks = 256;
        cpu = "200%";
        memHigh = "1G";
        memMax = "1536M";
        note = "LLM-directed executors; the existing hermes sandbox is the wall's inner face.";
      };
      # The notes-vault permission repair oneshot (hermes-agent.nix): a find+chmod+chown
      # over the vault tree every 5 min - the whole vault is a few thousand small files,
      # so the tiny tier's floor is generous; it just must never eat the ARC's day.
      hermesNotesPerms = tiny "hermes-notes-perms" (c: (c.MODULES.services.hermes-agent.notes.enable or false));
      paseo = {
        when = c: (c.MODULES.services.paseo.enable or false);
        units = ["paseo-daemon"];
        tasks = 256;
        cpu = "200%";
        memHigh = "1G";
        memMax = "1536M";
      };
      paseoHermes = {
        when = c: (c.MODULES.services.paseo-hermes.enable or false);
        units = ["paseo-hermes"];
        tasks = 256;
        cpu = "200%";
        memHigh = "1G";
        memMax = "1536M";
      };
      # Hermes' virtual desktop (modules/services/hermes-desktop.nix), two rows by
      # lifetime: the display plumbing is small and static (Xvfb's 1600x1000x24
      # framebuffer ~6.4M + openbox/xterm/x11vnc); the Playwright unit carries a
      # HEADED Chromium whose working set is renderer + tile cache - 3G is the
      # everyday-tab ceiling; an agent that opens fifty tabs OOMs the unit instead
      # of the ZFS ARC's day.
      hermesDesktop = {
        when = c: (c.MODULES.services.hermes-desktop.enable or false);
        units = [
          "hermes-xvfb"
          "hermes-openbox"
          "hermes-desktop-term"
          "hermes-x11vnc"
          "hermes-novnc"
        ];
        tasks = 128;
        cpu = "100%";
        memHigh = "384M";
        memMax = "640M";
      };
      hermesPlaywright = {
        when = c: (c.MODULES.services.hermes-desktop.enable or false);
        units = ["hermes-playwright"];
        tasks = 512; # Chromium's process fleet (zygote off, still one proc/tab)
        cpu = "300%";
        memHigh = "2G";
        memMax = "3G";
      };
      vaultwarden = {
        when = c: (c.services.vaultwarden.enable or false);
        units = ["vaultwarden"];
        tasks = 64;
        cpu = "100%";
        memHigh = "128M";
        memMax = "256M";
      };
      fastdds = {
        when = c: (c.MODULES.services.fastdds.enable or false);
        units = ["docker-fastdds_discovery"];
        dockerName = "fastdds_discovery";
        tasks = 64;
        cpu = "50%";
        memHigh = "128M";
        memMax = "256M";
      };
      dnsmasq = {
        when = c: (c.services.dnsmasq.enable or false);
        units = ["dnsmasq"];
        tasks = 16;
        cpu = "25%";
        memHigh = "32M";
        memMax = "64M";
      };
      tuvpn = {
        when = c: (c.MODULES.networking.tuvpn.server.enable or false);
        units = ["tuvpn"];
        tasks = 64;
        # >100% on purpose: the whole reason the tunnel exists is bulk throughput for the
        # tailnet's TU-bound traffic, and the AnyConnect datachannel is single-threaded TLS
        # on one core - the rest is the vpnc-script/oathtool fork bursts at dial time.
        cpu = "200%";
        memHigh = "64M";
        memMax = "128M";
        note = "openconnect idles ~20M; the on-demand start (MODULES.networking.tuvpn.server) means this row is only active while someone is actually tunneled.";
      };
      firefly = {
        when = c: (c.services.firefly-iii.enable or false);
        units = [
          "phpfpm-firefly-iii"
          "firefly-iii-cron"
        ];
        tasks = 128;
        cpu = "100%";
        memHigh = "384M";
        memMax = "512M";
      };
      nginx = boring "nginx" (c: (c.services.nginx.enable or false));
      smartd = tiny "smartd" (c: (c.services.smartd.enable or false));
      herdrRegistrySync = tiny "herdr-registry-sync" (c: c.MODULES.services.herdr.enable && c.MODULES.services.herdr.coreRegistry.user != null);
      netbird = boring "netbird" (c: c.MODULES.networking.netbird.enable);
    }
    // lib.genAttrs [
      "mautrix-whatsapp"
      "mautrix-signal"
      "mautrix-slack"
      "mautrix-discord"
      "mautrix-mattermost"
      "mautrix-jabber"
    ] (
      n: {
        when = c: (c.services.${n}.enable or false);
        units = [n];
        tasks = 64;
        cpu = "50%";
        memHigh = "192M";
        memMax = "256M";
        note = "one go process per bridge.";
      }
    )
    // {
      exportersNode = tiny "prometheus-node-exporter" (c: (c.services.prometheus.exporters.node.enable or false));
      exportersZfs = tiny "prometheus-zfs-exporter" (c: (c.services.prometheus.exporters.zfs.enable or false));
      exportersTailscale = tiny "prometheus-tailscale-exporter" (c: (c.services.prometheus.exporters.tailscale.enable or false));
      exportersNginx = tiny "prometheus-nginx-exporter" (c: (c.services.prometheus.exporters.nginx.enable or false));
      exportersPhpFpm = tiny "prometheus-php-fpm-exporter" (c: (c.services.prometheus.exporters.php-fpm.enable or false));
      exportersPostgres = tiny "prometheus-postgres-exporter" (c: (c.services.prometheus.exporters.postgres.enable or false));
    };

  # FIELD-WISE row merge. Why not `default = table` on the option: on nixpkgs 26.05 the
  # moment a host defines ANY dotted key under an attrsOf option (LIMITS.ollama.memMax),
  # the option's default MAP is dropped entirely - the table vanishes and every row whose
  # instance the host did not name disappears from config.LIMITS (verified empirically,
  # same landmine as modules/security/jail.nix). So the option defaults to {} and every
  # consumer reads rows through this merge: table row overlaid by the non-default (non-
  # null / non-"" ) fields the host wrote. Unit-KEY generation still reads the raw static
  # table so no config value ever decides which options this module defines.
  # mirrors every rowType field's post-submodule default, so merged rows always have the
  # full key set even when a table entry elides a field.
  rowDefaults = {
    units = [];
    cpuOnly = false;
    nice = false;
    note = "";
    dockerName = null;
    tasks = null;
    cpu = null;
    memHigh = null;
    memMax = null;
  };
  effectiveRow = name: let
    merged =
      rowDefaults
      // (table.${name} or {})
      // lib.filterAttrs (
        _: v: v != null && v != ""
      ) (config.LIMITS.${name} or {});
  in
    merged
    // {
      when = merged.when or (_: false);
    };
in {
  options = {
    LIMITS = mkOption {
      type = types.attrsOf rowType;
      default = {};
      example = {
        ollama.memMax = "12G";
      };
      description = ''
        The per-service resource-limit registry (see modules/system/limits.nix for the
        table). The fleet table is the module's own data, NOT this option's default -
        hosts write field overrides here (`LIMITS.ollama.memMax = "12G";`) and the module
        merges them field-wise (see effectiveRow); retire a row with
        `LIMITS.<name> = { when = _: false; };`.
      '';
    };

    MODULES.system.limits = {
      memoryBudget = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "18G";
        description = ''
          When set, eval fails unless the sum of every active LIMITS row's memHigh fits this
          budget. memHigh (the throttle line) and not memMax (the wall) is what this sums,
          because the plan's own §1.3 table breaks a Σ-memMax check on paper: walls are
          allowed to oversubscribe, expected-settling-points are not. The plan's "catch drift
          at eval time, not at 03:00". Null disables (variable-workload desktops).
        '';
      };

      managePressureRules = mkOption {
        type = types.bool;
        default = false;
        description = ''
          §1.7: write the PSI-pressure alerting rules into the Prometheus rules directory
          (/var/lib/prometheus-rules, Syncthing-synced fleet-wide). Enable on exactly one host -
          the one whose Prometheus is the hub - so the file is authored once and syncs outward;
          every host's node-exporter publishes the pressure metrics regardless (the "pressure"
          collector is enabled in prometheus.nix). The Grafana/Alertmanager side consumes them.
        '';
      };
    };
  };

  config = mkMerge [
    # ---- systemd units ----------------------------------------------------------------
    # Generated keys come from the STATIC table, and the mkIf flag sits ON the attrsOf option
    # (`systemd.services = mkIf active { ${u} = ...; }`) - not on the instance or a leaf
    # field: any nested definition (even mkIf-false at the leaf) marks the instance key as
    # declared, which on hosts lacking the unit produces a ghost unit file, and for
    # oci-containers a phantom instance that dies on the required `image`. Flag-at-attrsOf
    # keeps the hidden keys out of the collection walk entirely; the condition itself is
    # total-by-contract (see the when description) and never looked at unless the option is
    # merged. The condition may read config freely (keys can't - collecting this module's
    # attrNames would force the guards through the services attr = unfalsifiable loop).
    (mkMerge (lib.mapAttrsToList (
        name: row:
          mkMerge (map (u:
            mkIf ((effectiveRow name).when config) {
              systemd.services = {
                ${u}.serviceConfig = let
                  r = effectiveRow name;
                in
                  {
                    TasksMax = r.tasks or null;
                    CPUQuota = r.cpu or null;
                    MemoryHigh = r.memHigh or null;
                    MemoryMax = r.memMax or null;
                    # The wall only exists if swap cannot absorb it (zram hosts would OOM-panic
                    # instead of thrash otherwise).
                    MemorySwapMax =
                      if (r.memMax or null) != null
                      then 0
                      else null;
                  }
                  // lib.optionalAttrs (r.nice or false) {
                    Nice = 19;
                    IOSchedulingClass = "idle";
                  };
              };
            })
          row.units or [])
      )
      table))

    # ---- docker flags (unit caps never reach containers under docker.service) ---------
    (mkMerge (lib.mapAttrsToList (
      name: row:
        mkIf ((row.dockerName or null) != null) {
          virtualisation.oci-containers.containers = mkIf ((effectiveRow name).when config) {
            ${row.dockerName}.extraOptions = let
              r = effectiveRow name;
            in
              (lib.optionals (r.cpu or null != null) ["--cpus=${cpusFromQuota r.cpu}"])
              ++ (lib.optionals (r.tasks or null != null) ["--pids-limit=${toString r.tasks}"])
              ++ lib.optionals (! (r.cpuOnly or false) && (r.memMax or null) != null) [
                "--memory=${r.memMax}"
                # --memory-swap is an absolute total, not an addition: equal to --memory is
                # the container form of MemorySwapMax=0.
                "--memory-swap=${r.memMax}"
              ];
          };
        }
    ) (lib.filterAttrs (_: r: (r.dockerName or null) != null) table)))

    # ---- assertions + postgres connection budget ---------------------------------------
    {
      # §1.4, decided deliberately: systemd-oomd OFF. (The plan assumed it was the NixOS
      # default-off; in 26.05 it is actually default-ON, so this is a real decision, not a
      # no-op: oomd would fight MemoryMax semantics and can kill ollama mid-inference when a
      # model load legitimately spikes PSI pressure. The kernel cgroup wall is the
      # enforcement; revisit with swapUsedTarget-only (UserSwapOut off) once these limits
      # have run clean for a week.)
      systemd.oomd.enable = lib.mkForce false;

      assertions = let
        rowKeys = builtins.attrNames (table // config.LIMITS);
        effective = lib.listToAttrs (
          map (n: {
            name = n;
            value = effectiveRow n;
          })
          rowKeys
        );
        activeRows' = lib.filterAttrs (_: e: e.when config) effective;
        appliedUnits' = builtins.concatMap (e: e.units) (builtins.attrValues activeRows');
      in
        lib.mapAttrsToList (name: e: {
          assertion = e.memHigh == null || e.memMax == null || toBytes e.memHigh < toBytes e.memMax;
          message = "LIMITS.${name}: memHigh (${e.memHigh}) must be below memMax (${e.memMax}).";
        })
        effective
        ++ lib.singleton {
          assertion = (lib.length (lib.unique appliedUnits')) == (lib.length appliedUnits');
          message = "Two LIMITS rows cap the same systemd unit - pick one owner.";
        }
        ++ lib.optional (cfg.memoryBudget != null) {
          assertion =
            builtins.foldl' (acc: e:
              acc
              + (
                if e.memHigh == null
                then 0
                else toBytes e.memHigh
              ))
            0 (builtins.attrValues activeRows')
            <= toBytes cfg.memoryBudget;
          message = "Active LIMITS rows' MemoryHigh throttle lines sum above MODULES.system.limits.memoryBudget (${cfg.memoryBudget}): ${lib.concatStringsSep ", " (lib.mapAttrsToList (n: e: "${n}=${toString e.memHigh}") activeRows')}";
        }
        # A LIMITS key the static key-generation never heard of would silently do nothing.
        ++ lib.mapAttrsToList (n: _: {
          assertion = table ? ${n};
          message = "LIMITS.${n} does not match any row of the built-in table (modules/system/limits.nix) - it would be accepted but applied to nothing; add it to the table instead.";
        })
        (removeAttrs config.LIMITS (builtins.attrNames table));

      # TasksMax on postgres only holds if the connection count holds with it; nixpkgs'
      # default max_connections (100) exceeds the 64-backend budget the postgresql row gives.
      services.postgresql.settings.max_connections = mkIf config.services.postgresql.enable (lib.mkOptionDefault 64);
    }

    # ---- §1.7 pressure rules (authored once, synced to every host's Prometheus) --------
    (mkIf cfg.managePressureRules {
      # The rules directory is a Syncthing folder shared across the Prometheus hosts
      # (prometheus.nix), so authoring here reaches all of them; the reload path unit fires on
      # the file appearing/changing.
      systemd.services.limits-pressure-rules = {
        description = "Write PSI-pressure alerting rules into the Prometheus rules dir";
        after = ["syncthing.service"];
        wants = ["syncthing.service"];
        wantedBy = ["multi-user.target"];
        path = [pkgs.coreutils];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = config.services.syncthing.user;
          Group = config.services.syncthing.group;
        };
        script = let
          pressure = short: {
            # host is part of the identity since the hub merge (both hosts' node_exporters
            # share instance="127.0.0.1:9100"; the scrapeJobs funnel stamps host= on every
            # target, and remote_write carries it to the hub's merged TSDB).
            alert = "${short}PressureSustained";
            expr = "rate(node_pressure_${short}_waiting_seconds_total[1m]) > 0.15";
            for = "5m";
            labels = {
              severity = "warning";
            };
            annotations = {
              summary = "{{ $labels.host }} ({{ $labels.instance }}): sustained ${short} PSI pressure";
              description = ''
                The kernel has spent >15% of every second (PSI stall fraction) waiting on
                ${short} for 5 minutes. The LIMITS cgroup caps put the throttle inside the
                offender; this alert names the machine, the cgroup/Coroot view names the
                service (PLAN.md §1.7).
              '';
            };
          };
          yaml = (lib.generators.toYAML {}) {
            groups = [
              {
                name = "limits-pressure";
                rules =
                  map pressure [
                    "memory"
                    "cpu"
                    "io"
                  ]
                  ++ [
                    # The reclaim ground-truth alert PSI can only imply: allocstall_*
                    # counts every time a process ALREADY stalled in direct reclaim
                    # (kswapd woke too late or couldn't keep up). Occasional single
                    # stalls are normal kernel behavior; >1/s sustained 10m is the
                    # 2026-11-11 akos01 signature (uncapped ARC vs tight watermarks:
                    # 95M lifetime allocstall_normal, exporters hung >20s) with the
                    # sign flipped - that incident had ZERO metric coverage, which is
                    # why the vmstat whitelist was widened (prometheus.nix) and this
                    # rule exists. Every zone summed; absent zones just don't add.
                    {
                      alert = "DirectReclaimStalls";
                      # NOT `rate({__name__=~"node_vmstat_allocstall_.*"}[1m])`:
                      # live-tested on this Prometheus 3.12 - any range function over a
                      # multi-name regex selector drops __name__ and dies with
                      # "vector cannot contain metrics with the same labelset" (the
                      # zones are one instance). GoETA union of the explicit names,
                      # `or` chaining first-wins so a host missing a zone just skips it.
                      # `by (host, instance)`, not `by (instance)`: on the hub the series
                      # of BOTH hosts carry instance="127.0.0.1"-style labels, so grouping
                      # by instance alone would add hp's stalls to akos01's into one
                      # phantom series (host= stamped by the scrapeJobs funnel).
                      expr = "sum by (host, instance) (rate(node_vmstat_allocstall_normal[1m]) or rate(node_vmstat_allocstall_movable[1m]) or rate(node_vmstat_allocstall_dma[1m]) or rate(node_vmstat_allocstall_dma32[1m]) or rate(node_vmstat_allocstall_device[1m])) > 1";
                      for = "10m";
                      labels = {
                        severity = "warning";
                      };
                      annotations = {
                        summary = "{{ $labels.host }} ({{ $labels.instance }}): sustained direct-reclaim stalls";
                        description = ''
                          Processes on this host have been stalling in direct reclaim
                          >1x/second for 10 minutes: free memory is dropping faster than
                          kswapd (vm.watermark_scale_factor, MODULES.system.zfsTuning) can
                          claw it back from cache - or from the ZFS ARC on zroot hosts.
                          Correlate: node_vmstat_pgscan_direct rate (who scans), ARC size
                          and node_memory_MemFree (zfs-tuning.nix headroom floor), and the
                          LIMITS row whose cgroup sits on its MemoryHigh.
                        '';
                      };
                    }
                    # The absolute floor under the stall-derived alerts above: MemAvailable
                    # (what the kernel actually has ready WITHOUT reclaim, unlike MemFree)
                    # below 10% of RAM for 10m. The PSI alert can stay green while the host
                    # sits one workload away from thrashing (nobody is WAITING yet), and
                    # the stall rule needs actual stalls; this is the early, boring
                    # threshold. 10% because on the zroot boxes ARC is reclaimable
                    # (zfs-tuning caps its headroom), so what's genuinely low here really
                    # is low; hp has no swap, so the wall after this is the OOM killer.
                    {
                      alert = "LowHostMemory";
                      expr = "node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes < 0.10";
                      for = "10m";
                      labels = {
                        severity = "warning";
                      };
                      annotations = {
                        summary = "{{ $labels.host }} ({{ $labels.instance }}): less than 10% of RAM available";
                        description = ''
                          MemAvailable (free + cheaply reclaimable cache; ZFS ARC counts)
                          has been under 10% of MemTotal for 10 minutes. Before this
                          clears, kswapd is losing or about to: check DirectReclaimStalls
                          and MemoryPressureSustained on the same host, then the LIMITS
                          row sitting on its MemoryHigh (modules/system/limits.nix).
                        '';
                      };
                    }
                  ];
              }
            ];
          };
        in ''
          mkdir -p ${config.MODULES.services.prometheus.rulesDir}
          cat > ${config.MODULES.services.prometheus.rulesDir}/limits-pressure.yml <<'EOF'
          ${yaml}
          EOF
        '';
      };
    })
  ];
}
