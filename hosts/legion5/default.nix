{
  pkgs,
  config,
  lib,
  nixosConfigurations,
  configName,
  ...
}: let
  # Every /var/lib/* share any other host in the flake exposes over Syncthing (e.g. Grafana's
  # dashboardsDir, Prometheus's rulesDir), mirrored here read/write so they're all browsable
  # under one directory. Stored under ~/servers instead of literally at /var/lib since none
  # of these services actually run here.
  otherHostNames = builtins.filter (h: h != configName) (builtins.attrNames nixosConfigurations);

  varLibSharePaths = lib.unique (
    lib.flatten (map (
        host:
          map (s: s.path) (
            # The hc bridge already contributes this folder at its active path.
            # A second passive ~/servers mirror would duplicate its Syncthing ID
            # and bypass the bridge's intentionally narrow ignore policy.
            # Same reason /var/lib/prometheus-rules is excluded since 2026-11-29:
            # legion5 started running Prometheus itself (fleet monitoring owner
            # ask), so prometheus.nix contributes that share NATIVELY here; the
            # passive mirror would double-share the folder ID (the assertion in
            # syncthing.nix caught it at eval).
            # /var/lib/grafana-dashboards excluded since 2026-12-18: the fleet
            # boards are git-provided now (providedDashboards -> /etc), and the
            # passive mirror here never materialized on disk - akos01's copy has
            # no peers left, so syncthing just logged "Failed initial scan
            # (folder path missing)" on every start of this laptop.
            builtins.filter (
              s:
                lib.hasPrefix "/var/lib" s.path
                && s.path != "/var/lib/herdr-machine-registry"
                && s.path != "/var/lib/prometheus-rules"
                && s.path != "/var/lib/grafana-dashboards"
            )
            (nixosConfigurations.${host}.config.MODULES.services.syncthing.shares)
          )
      )
      otherHostNames)
  );

  varLibShares =
    map (path: {
      inherit path;
      override_path = "/home/akos/servers${path}";
    })
    varLibSharePaths;
in {
  imports = [./hardware-configuration.nix];

  # Retired after two hard freezes (2026-12-19): ML worker crashes coincided with
  # repeated NVIDIA platform-power errors. Removing CUDA inference load is a mitigation,
  # not a proven driver fix. The server's local ML worker remains available.
  MODULES.services.immich.machineLearning.enable = false;
  services.immich.machine-learning.enable = false;
  MODULES.security.sops.enable = true;

  # The GPU worker: an RTX 4060 laptop card, 8 GiB, which also drives the desktop session. Ollama
  # sizes memory to the loaded model plus its configured context and spills whatever does not fit
  # onto the CPU, so a model larger than the card answers slowly rather than refusing to start.
  # The CUDA build comes prebuilt from the cache.nixos-cuda.org substituter.
  #
  # Coding/local models, split by how much the task is worth waiting for:
  # - coder: Qwen2.5-Coder-7B, 4.7 GB, dense. The light one - it is the only entry whose weights
  #   nearly fit the ~3.6 GiB the card offers after gpuOverheadMiB, so it is by far the fastest.
  #   Its q8_0 cache costs ~30 KiB per token (28 layers x 4 KV heads x 128), so 64K x 2 parallel
  #   slots is ~3.8 GiB on top of the weights: most of that lands in system RAM. Halving
  #   contextLength is the lever if it feels slow.
  # - gpt-oss: OpenAI's 20B, 13.8 GB, mixture-of-experts with ~3.6B parameters active per token.
  #   For the complex jobs: far more capable than anything dense that fits here, and the small
  #   active share keeps it usable even though most of it sits in RAM. It reasons before
  #   answering, so the first token takes noticeably longer.
  # - heretic: the Q6_K of p-e-w's decensored Qwen3-8B, 6.73 GB. 16384 context.
  # - small-text: Qwen3-4B-2507 Q4_K_M. 8192, the cheap one. receipt-vision
  #   is hp-only again - this host no longer carries a vision model.
  MODULES.services.ollama.enable = true;
  # Keep ~1.5 GiB of the card out of Ollama's layer placement. It sizes a model to the memory free
  # at load time, but the desktop's share swings between ~0.9 and ~2.7 GiB and a vision model's
  # image encoder allocates on top at request time - receipt-vision-7b died with "cudaMalloc
  # failed: out of memory" mid-request. With the reserve, the layers that would not have fit run
  # from system RAM on the CPU instead: slower for the large models, but they answer.
  MODULES.services.ollama.gpuOverheadMiB = 1536;
  MODULES.services.ollama.models = {
    coder = {
      source = "qwen2.5-coder:7b";
      contextLength = 65536;
    };
    "qwen3.5" = {
      source = "hf.co/unsloth/Qwen3.5-9B-GGUF:Q4_1";
      contextLength = 65536;
    };
    gpt-oss = {
      source = "gpt-oss:20b";
      contextLength = 65536;
    };
    heretic = {
      # Ollama's hf.co/ source only pulls GGUF repositories. p-e-w publishes the heretic models as
      # safetensors (p-e-w/Qwen3-8B-heretic is a single model.safetensors), so the pull failed;
      # this is the GGUF build of that same model. Q6_K is 6.73 GB - closer to the original than
      # Q4_K_M (5.03 GB), but already more than the ~5.16 GiB the desktop leaves free before any
      # cache, so Ollama runs a sizeable share of its layers on the CPU and it is the slowest
      # model here. Q4_K_M is the one to go back to if that becomes the bottleneck.
      source = "hf.co/mradermacher/Qwen3-8B-heretic-GGUF:Q6_K";
      # source = "p-e-w/gemma-3-12b-it-heretic"; # also safetensors-only - needs a GGUF build too
      contextLength = 16384;
    };
    small-text = {
      source = "qwen3:4b-instruct-2507-q4_K_M";
      contextLength = 16384;
    };
  };

  # The coding agents ride the gateway providers only, configured once in
  # users/akos.nix (omp), not per-host; omp's implicit local provider still
  # sees these Ollama models over localhost.

  MODULES.nix.substituters.airlab-attic.enable = true;
  # binBash flipped explicit 2026-12-17: was silently enabled via the retired
  # cline module; /bin/bash is agent load-bearing (see modules/system/bin_bash.nix header).
  MODULES.system.binBash.enable = true;
  MODULES.system.printing.enable = true;
  MODULES.hardware.nvidia.enable = true;
  # Legion GPU mux by BOOT ENTRY (modules/hardware/legion-gpu-mode.nix; owner
  # call 2026-12-12 superseded the first Fn+Q-driven version - the mux must be
  # independent of Fn+Q, which stays pure fan/power-budget): the plain entry
  # arms the EC igpumode to 0 (RTX drives the panel, today's behavior); the
  # labelled "GPU hybrid" entry arms mode 2 (Radeon iGPU drives the panel, the
  # RTX runtime-suspends and wakes for CUDA - ollama/blender keep GPU, niri/
  # noctalia/kitty ride the iGPU). The EC latches the setting at POST, so each
  # entry re-arms its own mode at boot and one extra reboot lands a change.
  MODULES.hardware.legionGpuMode.enable = true;
  MODULES.hardware.legionGpuMode.notifyUser = "akos";
  # gpu-unlock: lifts NVIDIA's GeForce half-rate cap on FP16/BF16/TF32 tensor math, applied from
  # the initrd before nvidia binds (modules/hardware/nvidia-gpu-unlock.nix has the measured
  # numbers and every incident below). Set up 2026-10-28, measured 2026-10-29: bf16 24.0 -> 35.6
  # TFLOPS at unchanged board power. Three facts are specific to THIS host:
  #   - the dGPU drives the panel (card1 = nvidia), so the unlock's FLR blanks the screen briefly
  #     on every boot;
  #   - Ada is EXPERIMENTAL upstream and this is the fleet's first Ada card, and the rev matters:
  #     upstream 1.1.0 has no AD107 recipe and here it loaded, did nothing, and logged one
  #     "no supported card" line - hence the flake pin (see flake.nix);
  #   - keepAwake (DPM=0x00) only covers RUNTIME pm. Closing the lid suspends through the
  #     platform's PCIe path and resets the selectors anyway - measured, ratio 6.0 -> 4.07 - so
  #     surviving a lid close is `resume`'s job, not keepAwake's.
  # A failed or unwanted unlock clears only on a FULL power-off (a warm reboot keeps it), which is
  # why the module also installs a labelled "gpu-unlock OFF" boot entry rather than relying on
  # picking an older generation off a menu.
  MODULES.hardware.nvidia.gpuUnlock = {
    enable = true;
    targets = ["0000:01:00.0"];
  };
  MODULES.hardware.perifirals.mice.openmouse.enable = true;
  # ZED 2i capture camera: no USB runtime suspend (see modules/hardware/perifirals/zed.nix).
  MODULES.hardware.perifirals.zed.enable = true;
  # RTL8153 USB NIC (and anything else listed in the module's `devices`) re-attaches to
  # the dockur/windows VM on replug, via its QEMU monitor socket
  # (modules/virtualization/windows-usb-hotplug.nix). Needs the compose file's
  # MONITOR=/storage/monitor.sock + matching id= in ARGUMENTS.
  MODULES.virtualisation.windowsUsbHotplug.enable = true;
  # Slurm on one node: srun/sbatch/salloc against this box's own GPU instead of hand-coordinating
  # with whatever else is holding the card (modules/services/slurm.nix). Loopback-only, so it is
  # invisible to the tailnet and needs no service-graph edge.
  # nodeAttrs is this machine's `slurmd -C` output (taken 2026-10-29) minus the NodeName token:
  # Slurm's RealMemory default is 1 MiB and slurmd marks a node INVAL when the configured numbers
  # exceed what the hardware reports, so they are a hardware fact of THIS host, re-measure after
  # any RAM/board change rather than trusting the value below.
  MODULES.services.slurm = {
    enable = true;
    nodeAttrs = "CPUs=16 Boards=1 SocketsPerBoard=1 CoresPerSocket=8 ThreadsPerCore=2 RealMemory=31393";
    # /scratch is the person's working area; the unbacked dataset and its refquota are in ./disko.nix.
    scratch.owner = "akos";
    # = the disko.nix refquota (200G) in MiB; keep the two in sync when raising the quota
    # (`zfs set refquota=... zroot/scratch` + here). Measured 2026-10-29: without this the
    # node record keeps TmpDisk=0 and slurmctld rejects every --tmp request - slurmd's
    # registration of the real filesystem size does NOT backfill the record. Per-job dirs
    # under /scratch are $SLURM_JOB_ID by convention (Slurm 25.11 removed SLURM_TMPDIR).
    scratch.tmpDiskMB = 204800;
  };
  USERS.akos.enable = true;
  # `omp-deploy root@pi` (modules/services/omp-deploy.nix): installs the fleet-pinned
  # omp onto any ssh-reachable box by running the gateway's served installer there -
  # same script as the browser one-liner, funnel URL + the minted installer key.
  MODULES.services.ompDeploy.enable = true;
  # This laptop's omp joins the fleet web-search MCP gate (mcpPerplexity.nix's client
  # injector: root-side merge of the perplexity entry into ~/.omp/agent/mcp.json, the
  # X-Mcp-Token read from the sops mount so it never hits the store/attic). The URL
  # derives through nixosConfigurations to hp's funnel /install/mcp.
  MODULES.services.mcpPerplexity.client.users = ["akos"];
  # The fleet vault semantic search (modules/services/vault-search.nix's client
  # injector, same doctrine as the perplexity row above): akos's omp dials
  # hp's https://vault-search.hp/mcp over the tailnet, X-Vault-Token from the
  # sops mount (one shared token - hp's daemon gate).
  MODULES.services.vaultSearch = {
    client.users = ["akos"];
    zotero = {
      export = true;
      libraryDir = "/home/akos/Zotero";
    };
    # The laptop's OWN vault gets the Obsidian plugin too (the module's
    # obsidian branch is client-safe: installer + token seed, no daemon).
    # .obsidian is syncthing-ignored here, so this copy stays local to legion5;
    # the phone/hp-side copies ride hp's share install.
    obsidianVaults = ["/home/akos/notes"];
  };
  # Fleet monitoring membership (owner ask 2026-11-29, "akos01 does the entire
  # monitoring"). Same shape as hp's block (hosts/hp/default.nix): local scrape +
  # local TSDB as transport buffer, whole thing remote-written to the hub;
  # journalFleetPush rides the journald spine to the hub's Loki too. The akos01
  # literals are the audit #6 push DECLARATION - both sides' firewall rules and
  # service-graph edges derive from exactly these option lists (prometheus.nix +
  # loki.nix), so no service-graph edit is needed.
  # Battery laptop: the Alloy journal reader persists cursors under /var/lib/alloy,
  # so offline gaps ship in one batch on wake instead of being lost.
  MODULES.services.prometheus = {
    enable = true;
    remoteWriteTargets = [
      "http://100.83.255.5:${toString config.PORTS.prometheus}/api/v1/write"
    ];
  };
  # Short local retention: the hub is the store, this box only buffers reboots.
  # Named MODULES option since 2026-12-17 — one writer, cf. hosts/hp/default.nix.
  MODULES.services.prometheus.retentionTime = "7d";
  MODULES.services.loki = {
    enable = true;
    fleetPushTargets = ["http://100.83.255.5:${toString config.PORTS.loki}/loki/api/v1/push"];
    journalFleetPush = true;
  };
  MODULES.security.serviceGraph = {
    enable = true;
    enforce = true;
  };
  # herdr: the agent multiplexer. Both products, because they are two programs
  # with two separate servers and do NOT share agents - the TUI (`herdr`) runs its own
  # server, the desktop app (`herdr-app`) talks to herdr-core (`hc`) instead. The laptop is
  # the one machine with a desktop session, so it is also the only one that gets the app.
  # The servers start themselves on first use; what this module supplies is linger (so
  # /run/user/<uid> exists at boot, where the core puts its socket) and the 0700 config/state
  # dirs - herdr-core does not repair permissions on directories that already exist, and its
  # state holds saved terminal screens where agent API keys end up on scroll.
  # TUI endpoints are declarative; hc's runtime remote IDs are synchronized with
  # hp/root by the isolated coreRegistry bridge, never with local identity/state.
  MODULES.services.herdr = {
    enable = true;
    # Explicit rather than left to the defaults (which install whatever the current
    # nixpkgs-unstable pin happens to carry): legion5 is where the app is actually wanted,
    # so a pin too old to have herdr-core/herdr-desktop should fail loudly with the one
    # command that fixes it instead of quietly creating ~/.config/herdr-app for a GUI that
    # is not installed.
    installCore = true;
    installApp = true;
    coreRegistry.user = "akos";
    # External SSH routing/public pin, shared with registry peers. The hub's
    # public key must also be authorized for apapp on this unmanaged destination.
    machines.r4uai00 = {
      hostname = "10.210.0.10";
      user = "apapp";
      knownHosts = ["r4uai00 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHaTaGV9iR5N1uZNDtGQ52tC8/YUS9uAjfATPY9ccD+U"];
    };
    users.akos = {
      enable = true;
      # Detached agents keep their conversations across a server restart; the 100 ms stagger
      # is upstream's default and stays, so a restore of several panes does not fire every
      # one of them at the gateway in the same instant.
      cli = {
        enable = true;
        settings = {
          resume_agents_on_restore = true;
          startup_per_agent_delay_ms = 100;
        };
      };
      # The app + its core backend. notes = false so hc stops typing its own status notes
      # into a parent agent's input - agent chains ride MCP/hc already and the extra
      # keystrokes are noise.
      app = {
        enable = true;
        coreConfig = {notes = false;};
      };
    };
  };
  # omp sessions survive a reboot: a user timer records which omp TUIs sit in which
  # herdr-core terminals, and after a machine restart they are replayed (with --restore,
  # so the interrupted turn and subagents resume) into the SAME terminal - the app's
  # spaces/tabs come back with their agents. See modules/services/omp-resume.nix for why
  # the core itself only recovers a shell; the users default to this host's app users
  # (akos), so this is the enable-only case.
  MODULES.services.ompResume.enable = true;
  # Browser control for the agent: a Playwright MCP server driving Brave in
  # its own automation profile (module defaults - see
  # modules/services/playwright-mcp.nix). legion5-only: it opens a visible
  # Brave, which only makes sense on a host with a desktop session.
  MODULES.services.playwrightMcp.enable = true;
  # The paseo cockpit machine lived here 2026-10-26..2026-10-29; retired by request once
  # its purpose (writing harness configs + daemon credentials into the home) became
  # NixOS-declarative. hp keeps its paseo hub + paseo-hermes; only this machine is
  # gone. Leftover state was removed from ~akos after the switch (see
  # packages/paseo/machine/cleanup-home.sh for the canonical list).
  MODULES.networking.tailscale.hostIP = "100.126.232.60";
  # This laptop's public SSH host keys keyed by its tailnet IP - the fact every fleet
  # hub-catalog (modules/services/herdr.nix /etc/herdr/known-hosts) pins when dialing
  # `herdr-legion5`. Regenerate with `ssh-keyscan 100.126.232.60` after any host-key
  # rotation; hp's runtime-known copies (its pre-catalog TOFU pins in /root/.ssh/
  # known_hosts) matched these byte-for-byte on 2026-11-09, same cross-check doctrine as
  # hp's own declaration.
  MODULES.networking.sshClient.hostKeys = [
    "100.126.232.60 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMTPGv+tHfHlRTDrCbRv7V4ZUYzvS2FWag9kectOZJKD"
    "100.126.232.60 ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQCCWjS55y8i2EPTcQFjWVCdR1YIqIDwaqc9lthu76p4G4EKmCCYoF1cbfOeGum7PCpwI/OpkRDZp5HsCpwxs7/03xcAA/xwOxKw15JXggz9q/u4pQk9SmxyZQY8GYuxJdqEw9/621LPzsivj+Kx6o/lGYx7Mw7wP+RuBBfOKKszbgdWakpR4AxQ36EdDp+Ltx80fDeV3pPH2LrtEErSRVXpqPtH49T7+YFlaNvkjqAqa0wk0ZzOfKDxvTrrW5ZSTcTWas1kEP1ybPg4C8xVXWoOodVLGTzQv5teykg9HSSkRkHcMeWi1Rtwu0P02dp2Z4mPSnMGH6jAZtuwlYlLuwcf7IY/FZMtH4rpoZ1KwSK90HogkagB0oP2YwCss46HtQ8ktKg2x7uHfwByXPEFjW0iRNXqNuNUw9VezP3oETHOf96u/ZhuzFq6NPcxIhhjDKIc0h/7J5fm5q1CAysUfLnDKncw7cW5f7HYRBBeZJNROpW675r1ciXG/nyWarNdLJGXxTSbP7AcPRy+lrMovzqTALAs9tURpcaTuMFu2lWci8vPKymLCB4YviTAQF7OGXmZAGpXQVhEV5P9jO6ON0rNKKQrQyc8YTwwC0w1jyblIq5sWifHyrhh/inilJeAIpmliH+EV1mtcC3s6jhKBwdHkcuCytO3S9Dt5i2Bq3f53Q== root@legion5"
  ];
  MODULES.services.syncthing.deviceID = "U6G2UZ4-RX5WVKR-5MAIXOA-4GX6ZL6-PGTAPWD-KXLK3V4-N4EPLT3-GWR7MQ7";
  # Shares live under akos's home directory, which the default "syncthing" system user can't
  # read; run as akos instead (see MODULES.services.syncthing.user's description for why
  # running as root doesn't work for this).
  MODULES.services.syncthing.user = "akos";
  MODULES.services.syncthing.group = "users";
  MODULES.services.syncthing.shares =
    [
      {
        path = "/home/akos/notes";
        copyOwnershipFromParent = true;
        # notes is the Obsidian vault for akos (legion5) and hermes (hp), synced through
        # the same folder by the phone too. Obsidian keeps all its per-device state (plugins,
        # themes, workspace, recent-vault list) in .obsidian/; syncing that would fight
        # device-local settings, so each device's ignorePatterns keep .obsidian - and the
        # vault's .git, which syncthing must not mirror either - fully local. Per-device
        # semantics: this only blocks the files on THIS device's copy.
        ignorePatterns = ["/.git" "/.obsidian"];
        extra_devices = ["phone"];
      }
    ]
    ++ varLibShares;
  PROFILES.zroot.enable = true;
  # Noctalia family (owner ask 2026-12-19): the shell as a user service in both
  # sessions, Luciole as THE file manager, an Umbriel session next to niri, and
  # the Noctalia Greeter (greetd) replacing ly as this seat's login - ly off,
  # the module asserts against the two coexisting. akos gets passwordless
  # wallpaper/palette sync into the greeter (appearance-only, see the module).
  services.displayManager.ly.enable = false;
  MODULES.wm.noctalia = {
    enable = true;
    greeterSyncUsers = ["akos"];
  };
  # The Navidrome TUI (modules/services/music-client.nix, owner ask 2026-12-19):
  # `music` opens ostui against https://navidrome.hp with --mpris, so the noctalia
  # media widget controls the terminal player like any desktop app (that is the
  # integration - no bar config needed). Its own `ostui` navidrome login keeps
  # laptop listens separate from the phone's.
  MODULES.services.music.client.enable = true;
  # + the Feishin desktop client (owner ask 2026-12-20): server-locked to
  # navidrome.hp, logging in as the OWNER with the revocable DJ API key - the
  # same queue the Hermes DJ edits, so "next up" in the bar IS what the DJ set.
  MODULES.services.music.client.feishin.enable = true;
  # ...which makes the headless ostui DJ session redundant HERE (same owner
  # ask): it would register a SECOND MPRIS player on the session bus, and
  # because ostui listens as the `ostui` account while Feishin plays as `akos`,
  # navidrome's per-user playback reporting would never pause one when the
  # other starts - double audio on the laptop speakers and an ambiguous media
  # widget. Feishin is now the desktop's always-claimable player (the DJ's
  # queue_set/queue_skip land on akos's queue and Feishin is exactly the kind
  # of queue-polling client that honors them); the TUI stays one `music` away,
  # by hand, for when the terminal is the interface.
  MODULES.services.music.client.dj.enable = false;

  environment.systemPackages = with pkgs; [
    lenovo-legion
    lm_sensors
    psutils
    runc
    cudatoolkit
  ];

  boot.extraModulePackages = with config.boot.kernelPackages; [
    lenovo-legion-module
  ];

  hardware.graphics = {
    enable = true;
    enable32Bit = true;
    extraPackages = with pkgs; [
      libva-vdpau-driver
      libvdpau-va-gl
    ];
  };

  services.logind.settings.Login = {
    HandleLidSwitch = "sleep";
    HandlePowerKey = "sleep";
  };

  # PLAN §4: L1 snapshots + push of the persist dataset to hp (L2 side - this laptop is
  # the only box with state that hp does not already hold; hp schedules its own retention
  # of the received zroot/persist/legion5). §4.2's laptop row is lighter than the
  # servers because the laptop is often off, and the finer 1h=>1min tier of the old hand
  # config only produced noise across suspend gaps.
  # 2026-12-17 re-plan (owner): cap 7d - the dev box churns garbage fast, the short
  # horizon is the point; the 15m tier recovers an accidental rm in a project with
  # <=15min loss (projects live under zroot/root, covered by both jobs). Known cost:
  # sub-hour tiers make znapzend's pruning sweep wake 4x/hour - snapshot-list
  # enumeration only, cheap CPU. The hp destination inherits this plan (no plan attr =
  # same as local), so the replica caps at 7d too.
  MODULES.system.znapzend = {
    enable = true;
    jobs = [
      {
        dataset = "zroot/root";
        # 2026-12-17: journald + Loki/Prometheus deliberately live in the
        # unbacked zroot siblings (logs/metrics-*) declared in ./disko.nix.
        plan = "2h=>15min,12h=>1h,7d=>1d";
      }
      {
        dataset = "zroot/persist/legion5";
        plan = "2h=>15min,12h=>1h,7d=>1d";
        destinations.hp = {
          host = "root@hp";
          dataset = "zroot/persist/legion5";
        };
      }
    ];
    # The 2.5-month-old syncoid_legion5_* snaps (2026-12-17) can never come back:
    # restore-prefix snaps age out after a week.
    foreignSnapPrune.enable = true;
  };

  # Build-artifact dirs (.venv/node_modules/target/...) under ~/Projects live in
  # zroot/scratch behind symlinks (modules/system/scratch-artifacts.nix); the
  # fanotify watcher redirects at create time, gitignore-gated, and the timer
  # sweeps what it misses. /scratch is unbacked, so rebuildables leave the
  # snapshot/replication path. 1.3G migrated by hand 2026-12-17; the daemon
  # keeps it that way.
  MODULES.system.scratchArtifacts = {
    enable = true;
    roots = ["/home/akos/Projects"];
  };

  services.power-profiles-daemon.enable = true;

  security.pam.loginLimits = [
    {
      domain = "*";
      type = "-";
      item = "rtprio";
      value = "98";
    }
  ];

  boot.kernel.sysctl = {
    "net.core.rmem_max" = 20971520;
    "net.core.rmem_default" = 20971520;
    "net.core.wmem_max" = 20971520;
    "net.core.wmem_default" = 20971520;
  };

  # The VPN-aware split resolver (modules/networking/dns/split-dns.nix): dnsmasq as the system
  # resolver, tailnet zones only while tailscale runs, robo4you.at only while netbird really
  # works, public servers as the fallback. This box roams, so the /airlab forward is the
  # interface-gated one - it only exists while wlo1 holds a lab address. No exit node here.
  # The split-DNS tailnet routes are the tuvpn-via-hp toggle's lever: OFF is the
  # declarative state (tailscaled restarts re-apply it, so the toggle has to have started
  # hp's tunnel first, and a reboot lands back on "direct"), tuvpn-via-hp on flips
  # `tailscale set --accept-routes=true` at runtime. Side effect to remember: this flag
  # accepts EVERY advertised tailnet subnet route, so anything the fleet advertises later
  # (microVMs?) only reaches this laptop while the toggle is on.
  MODULES.networking.dns.splitDns = {
    enable = true;
    tailnetHostRecords."proxmox.robo4you.at" = "10.44.0.3";
    labForward = {
      enable = true;
      interface = "wlo1";
    };
    acceptRoutes = false;
  };
  MODULES.networking.netbird.selectedNetworks = ["airlab-k8s-lb"];
  MODULES.networking.netbird.remoteSessionHosts = ["hp"];
  # The TU VPN's fast path from afar: hp terminates openconnect inside the lab (LAN-adjacent
  # to the gateway, no TCP-in-TCP collapse) and the tailnet carries the transit; the direct
  # openconnect path stays the on-campus one. Both live in ONE wofi entry "TU VPN"
  # (tuvpn-menu, modules/networking/tuvpn.nix), which disconnects both modes before
  # connecting whichever you pick.
  MODULES.networking.tuvpn.viaHost = "hp";

  # Footprint cuts (owner ask 2026-12-17): the 2.6G journal was the trigger;
  # 512M cap + daily store GC.
  MODULES.system.journal.enable = true;
  # 2026-12-19: ARC grew from 4 to 20 GiB in a minute, stalling the desktop
  # despite the fleet's 1 GiB reserve. Leave 6 GiB of breathing room without
  # imposing a fixed cache ceiling.
  MODULES.system.zfsTuning.arcHeadroom = 6 * 1024 * 1024 * 1024;
  # Earlier EFI pstore records (Nov 30 and Dec 7) show NVIDIA modeset/resume
  # and rm_acpi_notify oopses. Neither Dec 19 freeze left a crash record.
  MODULES.system.lockupForensics.enable = true;
  services.fwupd.enable = true;
  MODULES.nix.gc.enable = true;
}
