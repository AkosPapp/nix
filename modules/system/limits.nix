# LIMITS - the resource-limit registry (PLAN.md §1), deliberately mirroring
# modules/networking/ports.nix: one attrset, everything derived and asserted from it.
#
# How it works:
#   - `LIMITS` IS the table: the fleet-wide §1.3 defaults arrive as the option's default value,
#     so a host tunes a single field (LIMITS.ollama.memMax = "12G") and submodule merging keeps
#     the rest of the row. Each row says WHEN it applies here (a predicate over the usual
#     enable options) and WHICH units/container it caps; inactive rows are inert. Predicates,
#     not "does the unit exist" probes, because reading config.systemd.services from a module
#     that WRITES it would recurse - and declaring serviceConfig for units that don't exist
#     here would mint ghost units.
#   - Opt a row out explicitly (a deliberate coverage choice, mirroring PORTS):
#         LIMITS.ollama = lib.mkForce { when = _: false; };
#   - `MODULES.system.limits.memoryBudget` (set per host) turns it into an eval-time assertion:
#     the sum of every ACTIVE row's MemoryMax must fit the machine - "catch drift at eval time,
#     not at 03:00 when OOM kills prometheus".
#   - Docker containers ride under docker.service, so unit-level caps never reach them; rows with
#     a dockerName get the equivalent `--memory`/`--cpus`/`--pids-limit` flags instead (§1.5's
#     slice alternative). `nice` rows get Nice=19 + IOSchedulingClass=idle in place of the bfq
#     IOWeight machinery (§1.6).
#   - §1.5 ollama exception: quota-only (CPU/Tasks), no MemoryMax - a wall below model+KV size
#     doesn't sandbox, it kills inference at 3am.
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
  # 2026-11-11: high 256M -> 512M. The 256M throttle line turned out to be INSIDE the
  # legitimate working set of two members (akos01's node-exporter 116M was the extreme,
  # the tier's daemons generally idle below it, but redis/netbird churn past 256M under
  # real traffic), which is exactly the "capping below the working set keeps a unit in
  # permanent reclaim" failure the immichMl row documents. These are fleet services that
  # never all spike at once; the ZFS ARC on top of them is shrinkable cache, not
  # contention (owner decision 2026-11-11). The max line keeps the actual wall.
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
  # node-exporter peaks at 39M and postgres-exporter sits pinned at 64M (memory.events:
  # 3.78M and 6.7M high-hits!), postgres-exporter runs 15 threads = at a 16-task cap, and
  # both froze mid-scrape: backlog 4096/4096, prometheus targets down, coroot "memory
  # pressure" + "failed to connect" alerts. Still small, but sized above the working set.
  # 2026-11-11: high 96M -> 160M - akos01's node-exporter carries the full scrape surface
  # now and sits at 116M steady (coroot still alerting "high memory stall" on the unit,
  # memory.pressure avg300 ~90%), hp's same-tier processes measure 20-116M. The high line
  # was throttling a healthy exporter into reclaim it doesn't need; 160M keeps the tier
  # honest (max 192M still can't eat the box) with a real margin over the working set.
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
  # empty serviceConfig attrs into units absent on some hosts). The n8n / librechat / vllm rows
  # died with those services (2026-10-24).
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
        # 2026-11-11: 1G/1536M -> 1536M/2G. akos01's coroot alert "high memory stall
        # time" was live, not stale: MemoryCurrent 1234M against MemoryHigh 1G with the
        # cgroup's PSI some/avg300 pinned near 90% - the same below-the-working-set
        # throttle as immichMl's 2026-10-27 note, now on the server half (the 4096-uploads
        # library + the job queue). High sits above the observed set; max keeps 512M of
        # burst room.
        memHigh = "1536M";
        memMax = "2048M";
      };
      immichMl = {
        when = c: (c.services.immich.machine-learning.enable or false);
        units = ["immich-machine-learning"];
        tasks = 256;
        cpu = "200%";
        # 2026-10-27: MemoryHigh was 768M but the CLIP/face worker's steady-state RSS is
        # ~900M measured on akos01 - capping BELOW the working set keeps the unit in
        # permanent reclaim, which surfaced as gunicorn WORKER TIMEOUT + coredumps on hp
        # and a storm of CLOSE-WAIT sockets (immich's ML calls dying mid-request). High is
        # now above the observed set; max leaves room for one model load burst.
        memHigh = "1280M";
        memMax = "2048M";
        note = "ML does not need the moon - but it does need its model resident.";
      };
      redisImmich = boring "redis-immich" (c: (c.services.redis.servers.immich.enable or false));
      redisSearx = boring "redis-searx" (c: (c.services.redis.servers.searx.enable or false));
      # The loopback installer/mcp daemons: thin ASGI proxies (uvicorn + mcp), their
      # memory is the connection pool not a model - the boring tier's floor is ample,
      # and hp's ZFS ARC is the real occupant. Both mint/mcp ride one row each so a
      # runaway cannot pile onto the gateway container.
      installerMint = boring "installer-mint" (c: (c.MODULES.services.installerMint.enable or false));
      mcpPerplexity = boring "mcp-perplexity" (c: (c.MODULES.services.mcpPerplexity.enable or false));
      gymlog = tiny "gymlog" (c: c.MODULES.services.gymlog.enable);
      zoteroExport = boring "zotero-library-export" (c: c.MODULES.services.vaultSearch.zotero.export);
      # The vault-search pair (modules/services/vault-search.nix): ONE row for
      # the daemon + its indexer oneshot - both exist exactly when the module
      # is enabled (the row's same-lifetime rule), and the budget counts the
      # 512M throttle line once while capping both units. The daemon's working
      # set is the in-memory f32 vector matrix (measured ceiling ~600 notes x
      # ~10 chunks x ~3KB = ~18MB + numpy headroom) and the indexer's spike is
      # a gateway round trip's JSON - the boring tier's floor is ample, same
      # reasoning as the thin ASGI daemons above.
      vaultSearch = {
        when = c: (c.MODULES.services.vaultSearch.enable or false);
        units = ["vault-search" "vault-search-index"];
        tasks = 128;
        cpu = "100%";
        memHigh = "512M";
        memMax = "768M";
      };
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
        # Native unit since 2026-10-27 (nixpkgs-unstable package; was the docker-coroot
        # container, whose caps needed --memory flags because units never reach containers).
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
        # 2026-11-30 (owner "make omniroute as fast as possible", second pass):
        # 2560M/3G -> 3584M/4G with OMNIROUTE_MEMORY_MB 2048 -> 3072. Heap trace
        # from the day's wedge cycle: heapUsed 283 -> 988 MB climbing inside the
        # same minutes the [HEALTHZ] event-loop stalls fire (inflight=0), so the
        # V8 majors against the old 2G ceiling ARE the stall; bigger heap =
        # rarer majors. Wall stays = heap + ~1G off-heap (rss peak measured
        # 1.4G under 2G heap; 6.4G free on hp). Keep this row and that env
        # coherent - omniroute.nix's comment carries the paired history.
        # 2026-11-29 (owner ask "as fast as the direct futurelab API, no
        # bottleneck"): 400%/1536M/2G -> 600%/2560M/3G. Measured: [HEALTHZ]
        # "event loop stalled 60/65/188.6s" (rss pinned ~990M, heapUsed 477M,
        # inflight=0) while a 340k-token omp session ran through it - the one
        # Node thread grinding on GC + synchronous SQLite (188M storage.sqlite +
        # ~800M/day call_logs; upstream issues #16612/#10117) plus kernel
        # throttle-freezes at the 1536M MemoryHigh, while the same prompt
        # straight to futurelab answered in 0.25s. The heap rides
        # OMNIROUTE_MEMORY_MB=2048 in omniroute.nix - keep this row and that
        # env coherent (wall = heap 2G + ~1G off-heap/GC headroom).
        # 2026-11-25: cpu 200% -> 400%, mem 1G/1536M -> 1536M/2G after a full day of
        # [HEALTHZ] "event loop stalled 109.7s/191.3s/211.7s" and the WebUI's "Server is
        # unreachable" reconnect loop. Honest split of what each raise fixes:
        # * CPU 200% -> 400% removed a real AMPLIFIER. The 4 V8 compression worker_threads
        # (55s utime each) + GC shared the same 2-core quota as the event loop, and
        # nr_throttled climbed 16 periods/20s (~12% of wall frozen) - every throttled
        # period stalls the loop up to 100ms and the lag compounds across a stream burst.
        # After `docker update --cpus=4` throttle fell to <1 period/30s on hp's 8 cores
        # (68% idle). But it is NOT the root cause: healthz still times out at ~1.1 cores
        # with the workers near-idle, so the loop self-blocks without needing the CPU.
        # * Neither memory NOR GC is implicated: memory.events are all zero (no high/max/
        # oom) and heapUsed sits ~half of the 1024M heap - "more RAM" does not touch the
        # stall. The raise is about the leak + guard headroom (see below).
        # The stall's real signature is app-internal, NOT resource starvation: strace of
        # the main thread while /healthz timed out shows 68% of syscall time in futex
        # (3546 calls/10s, 664 ETIMEDOUT) + a 2750/10s munmap churn, with the process at
        # ~99% stime (1168s kernel vs 2.2s user since boot) and only 46MB total disk I/O.
        # That is worker-pool / V8-lifecycle futex-and-mmap churn (idle-reap 60s + respawn,
        # the "WorkerThread" respawn seen in /proc), not sqlite/WAL disk pressure - the
        # event loop blocks in the kernel and the WebUI's health poll gives up. It is
        # upstream :latest behavior, unfixed; the cap raises buy headroom, not a cure.
        # * Memory 1G/1536M -> 1536M/2G runway, unrelated to this stall: a FRESH 22:56
        # restart already peaks at 950-990M RSS the same day, so the 2026-11-20 "36M/day
        # leak" is partly load working set. At the old 1536M wall the chat-admission
        # guard's 85% trip sat at 1.3G - only 350M over the daily peak, one busy burst
        # from a permanent-503 latch (the 11-11 incident). 1536M High + 2G wall moves the
        # trip to 1.7G (~750M headroom) and keeps the shed-before-OOM ordering.
        # 2026-11-05: owner raised from 100%/384M/512M with the litellm row - it now also fronts
        # the hosted-subscription traffic (codex OAuth connection), so streaming responses sit
        # behind this cap too.
        # 2026-11-09 (phase 3): cpu 150% -> 200% - with litellm.nix deleted this is the ONLY
        # gateway on the hot path of every harness/service request; the 2026-11-05 lesson on
        # litellm's own 150% row (one core throttling request JSON/token handling under a whole
        # box's worth of callers) now applies here.
        # 2026-11-11: raised to 768M/1G after hp shed EVERY /v1/chat/completions with 503
        # "resource_pressure" from 08:55 onward. The 2026-11-10 nightly image pulled in a
        # chat-admission guard that reads its OWN cgroup limit and sheds at 85% (high) / 92%
        # (critical) of --memory; the steady-state anon set of a day's SSE/streaming traffic
        # (measured 620-674M with the container's Node heap at ~386M) sits at 85-92% of the
        # old 768M wall, so the guard latched permanently (memory.events: 121 high hits,
        # 0 oom - the wall was never the problem, the guard's headroom was). It is
        # self-protection worth keeping: sized so the healthy window (<=640M = 62% of 1G)
        # covers the observed peak +40%. /v1/models and the dashboard kept answering
        # throughout - only inference sheds - which is why this looked like "the futurelab
        # model broke" instead of "the gateway is full".
        # 2026-11-20: raised to 1G/1536M after that 62% window silently STOPPED HOLDING: the
        # coroot-node-agent RSS series (container_resources_memory_rss_bytes{container_id=
        # "/docker/omniroute"}) shows the daily peak CLIMBING 735M -> 989M over 11-13..11-19,
        # i.e. a ~36M/day leak, not a traffic burst - the 2026-11-11 "steady-state 620-674M"
        # was already the start of the ramp. At 11-19 23:32 an image recreate reset the ramp
        # (fresh 10M base); by 11-20 16:23 it hit 958M anon-rss, the kernel OOM-killed it at
        # the 1G wall, and omniroute.hp served Bad Gateway until the next manual restart.
        # 1G high sits at the guard's own high-water mark: RSS under the High line is still
        # below 85% of the 1536M wall, so healthy traffic never sheds; the leak now reaches
        # the guard (~1.3G = 85%) before the OOM kills it, which turns this class of outage
        # into visible 503-shedding instead of a silent death. The real leak is upstream
        # (image is :latest, unfixed) - a restart policy (omniroute.nix) now recovers even
        # when it walks past the guard to the wall; watch for the 503 "resource_pressure"
        # alert as the leak's new signature, and re-tighten this row if a fix lands.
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
      joplin = {
        when = c: (c.MODULES.services.joplin.enable or false);
        units = ["joplin"];
        dockerName = "joplin";
        # An Electron desktop plus a streamed session. With the render node passed (hp) the
        # encode is on the GPU and 100% would almost do, but the software fallback (no
        # driDevice) full-readbacks and x264-encodes on CPU - at one core that is the "note app
        # feels like a slideshow" config hp measured 2026-10-27, so the row carries slack for
        # the fallback. Mem: an idle session settles ~1G, so memHigh sits just above it
        # (1536M broke hp's 18G budget sum the same night) and the wall gives real bursts 2G.
        tasks = 256;
        cpu = "300%";
        memHigh = "1280M";
        memMax = "2G";
      };
      agentGhidra = {
        when = c: (c.MODULES.services.agentSandbox.enable or false) && (c.MODULES.services.agentSandbox.ghidraEnable or false);
        units = ["agent-ghidra"];
        # The GhidraMCP headless JVM (modules/dev/agent-sandbox.nix): the unit
        # launches java -Xmx4g, so the throttle sits just above the heap and
        # the wall gives the JVM's off-heap arenas headroom. Analysis is
        # bursty CPU; nothing latency-critical rides it. 2026-12-04 sizing,
        # hp's 23G budget with the sandbox daemon walled separately in its
        # user slice.
        tasks = 512;
        cpu = "400%";
        memHigh = "4G";
        memMax = "6G";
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
          "hermes-backend"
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
      # Hermes' virtual desktop (modules/services/hermes-desktop.nix), two
      # rows by lifetime: the display plumbing is small and static (Xvfb's
      # 1600x1000x24 framebuffer ~6.4M + openbox/xterm/x11vnc), the
      # Playwright unit carries a HEADED Chromium, whose real working set is
      # the renderer + tile cache, sized to the same wall the joplin Selkies
      # container never needed (that one is docker-capped) - 3G is the
      # everyday-tab ceiling; an agent that opens fifty tabs OOMs the unit
      # instead of the ZFS ARC's day.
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
