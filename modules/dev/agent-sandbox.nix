# The fleet's AGENT DEV SANDBOX (owner ask 2026-12-04): a SECOND Docker daemon,
# a devcontainer flow pinned to it, and the RE/debug toolchain (gdb, ghidra,
# ST-Link) wired into omp as MCP servers. Hermes also gets the tools on its
# PATH; the sandbox socket stays out of its reach - the owner named omp as the
# consumer, Hermes the environment to expand.
#
# Isolation doctrine - "it cannot see or kill any random container on the system":
#
#   1. SECOND DAEMON, OWN NAMESPACE TREE. Docker's isolation model is
#      "one daemon per tenant": container ids, networks and volumes belong to
#      the daemon that owns them. This daemon runs as the `agentsandbox`
#      account inside rootlesskit's own user+PID+NET(+mount) namespaces, with
#      its own data-root (/var/lib/agentsandbox/.local/share/docker) and its
#      own socket, so an agent holding ONLY the sandbox socket can list/start/
#      kill only what it launched there. The system daemon (/run/docker.sock,
#      group `docker`) is never opened up - hermes-agent already
#      InaccessiblePaths it, and this module deliberately keeps that socket
#      out of every sandbox-facing CLI.
#   2. ROOTLESS, NOT A SECOND ROOTFUL DOCKERD. A compromised daemon or an
#      escaped sandbox container is confined to the agentsandbox uid + its
#      subuid range instead of host root; a second ROOTFUL daemon would be a
#      second root-capable service - strictly more attack surface. Rootless
#      costs two explicit fleet rules, both paid here: the hardened kernel's
#      unprivileged-userns gate (the boot.kernel.sysctl flip below; verified
#      live on hp 2026-12-04: flip 1 -> `unshare -Ur` works, and the fleet's
#      jails already ride user namespaces via PrivateUsers) and the jail
#      doctrine (point 3).
#   3. EGRESS + LATERAL MOVEMENT. In rootless mode the slirp4netns process
#      performs every container-side dial inside the HOST netns as the
#      agentsandbox uid, and the daemon's own image pulls run as that uid too,
#      so the fleet's uid-owner-match egress chain applies unchanged
#      (modules/security/jail.nix semantics, rendered here directly because
#      the jail table targets per-UNIT rows and this daemon is a USER unit):
#      replies RETURN via conntrack, DNS allowed, public egress per option,
#      and LAN / tailnet / link-local / host-loopback REJECTed+LOGged - which
#      also blocks the daemon from being reached back over loopback. IPv6 gets
#      its own filter (the 2026-11-12 review's lesson).
#
# Storage driver: the sandbox defaults to **fuse-overlayfs** on the classic
# graphdriver (features.containerd-snapshotter=false), because the fleet's
# hosts are all ZFS-rooted: the kernel refuses in-userns overlayfs mounts on
# ZFS, with OR without the userxattr option (probed on hp 2026-12-04 inside
# `unshare -Urm`: EPERM; docker 29's DEFAULT containerd image store has no
# fuse snapshotter, so it dies exactly there when applying a layer). The
# SYSTEM daemon is unaffected by that limit - it runs as root, where overlay-
# on-ZFS mounts (moby#45354 corruption caveat aside, that is pre-existing
# fleet state, not this module's choice). fuse-overlayfs rides the daemon
# wrapper's PATH (nixpkgs' docker bundles it), /dev/fuse is 0666. Blast
# radius of the whole sandbox store stays bounded either way: the data-root
# is disposable and the one image is re-loadable from the Nix store
# (`load-sandbox-image`); `storageDriver` overrides per host (an ext4/btrfs
# sandbox host can pin "overlay2").
#
# Ghidra trio lockstep: the GhidraMCP headless server + extension jar are
# v7.1.0, built against Ghidra 12.2 EXACTLY ("extension only loads in the
# exact Ghidra version it was built for") - neither nixpkgs pool ships it
# (26.05 stable is 12.0.4, unstable 12.2 builds from source), so
# packages/ghidra.nix vendors the upstream release ZIP. The image, the host
# server and the bridge read the same version pins from this module's options;
# bump one without the others and the pair breaks (asserted).
#
# Toolchain doctrine (AGENTS Rule 1/2): hosts flip `enable` + name consumers;
# the daemon, the ghidra unit, the image, the CLIs and the MCP entry shapes
# all live here. Ports come from PORTS; caps from LIMITS.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption mkMerge types literalExpression concatStringsSep optionalString optional;

  cfg = config.MODULES.services.agentSandbox;

  user = "agentsandbox";
  groupName = "agent-sandbox";
  stateDir = "/var/lib/${user}";
  uidStr = builtins.toString cfg.uid;

  # The rootless daemon's socket. The stock unit passes NO --host, so dockerd
  # binds $XDG_RUNTIME_DIR/docker.sock inside the USER MANAGER's /run/user/
  # <uid> - which, unlike system-unit PrivateTmp dirs, is dial-able from the
  # host (hp 2026-12-04: /run/user/971 for hermes is visible in a root shell;
  # the dir itself is 0700, so reachability follows the uid's group story).
  socketPath = "/run/user/${uidStr}/docker.sock";

  # ---- the named CLIs (every entry point through a NAME; no store paths baked anywhere) --
  # The second daemon's CLI. Plain `docker` keeps pointing at the SYSTEM
  # daemon, so the agent's muscle memory can never reach fleet containers by
  # accident; the sandbox is reached through THIS name only.
  agentDocker = pkgs.writeShellScriptBin "agent-docker" ''
    export DOCKER_HOST="unix://${socketPath}"
    exec ${pkgs.docker}/bin/docker "$@"
  '';

  # devcontainer against the SECOND daemon: @devcontainers/cli is a shell-out
  # wrapper - it invokes the `docker` CLI binary directly and inherits
  # DOCKER_HOST (verified against nixpkgs' devcontainer makeWrapper, whose
  # PATH already carries git + docker + docker-compose). This wrapper pins the
  # socket so a forgotten env never means "up against the system daemon".
  agentDevcontainer = pkgs.writeShellScriptBin "agent-devcontainer" ''
    export DOCKER_HOST="unix://${socketPath}"
    exec ${pkgs.devcontainer}/bin/devcontainer "$@"
  '';

  # Loads the nix-built image into the sandbox daemon. streamLayeredImage's
  # outPath IS a script that streams the tarball; feeding it through
  # `load -i <(...)` costs zero network and zero registry, and the closure is
  # only READ at load time - installing the system never ships gigabytes into
  # the daemon. Hardened after the 2026-12-04 incident: a switch restarted
  # this unit WHILE the apply unit was restarting the daemon, the POST hit
  # the old daemon mid-shutdown ("broken pipe"), and the streaming writer sat
  # blocked behind the dead reader for 20 minutes. So: wait for a socket that
  # ANSWERS before every attempt, `timeout` the load itself, retry 3x, and
  # VERIFY with image inspect (a load that "succeeded" against a daemon that
  # was about to die must not count).
  loadSandboxImage = pkgs.writeShellScriptBin "load-sandbox-image" ''
    set -u
    ok=""
    for attempt in 1 2 3; do
      for i in $(seq 1 60); do
        ${agentDocker}/bin/agent-docker version >/dev/null 2>&1 && break
        sleep 2
      done
      if timeout -k 30 3600 ${agentDocker}/bin/agent-docker load -i <(${cfg.image}); then
        if ${agentDocker}/bin/agent-docker image inspect "${cfg.imageName}:latest" >/dev/null 2>&1; then
          echo "agent-sandbox image loaded (attempt $attempt)"
          ok=1
          break
        fi
      fi
      echo "agent-sandbox image load attempt $attempt failed (daemon restart race? fuse slow?) - retrying" >&2
      sleep 15
    done
    [ -n "$ok" ] || { echo "agent-sandbox image NOT loaded after 3 attempts" >&2; exit 1; }
  '';

  # The GhidraMCP headless server, launched the way upstream's own
  # docker/entrypoint.sh does it (plain JVM, no X): com.xebyte.headless.
  # GhidraMCPHeadlessServer with the extension's classpath jar + every Ghidra
  # Framework/Feature/Processor/Debug jar, loopback bind. NO --project: the
  # server starts project-less (entrypoint.sh would pass --project for any
  # existing DIRECTORY and a not-yet-a-Ghidra-project one risks a crash-loop);
  # the agent bootstraps its workspace through the bridge's headless-only
  # create_project tool instead, under GHIDRA_MCP_FILE_ROOT.
  ghidraServer = pkgs.writeShellScriptBin "agent-ghidra-server" ''
    set -eu
    ghidraHome="${cfg.ghidra}/lib/ghidra"
    CP="${cfg.ghidraServerJar}"
    for jar in "$ghidraHome"/Ghidra/Framework/*/lib/*.jar \
               "$ghidraHome"/Ghidra/Features/*/lib/*.jar \
               "$ghidraHome"/Ghidra/Processors/*/lib/*.jar \
               "$ghidraHome"/Ghidra/Debug/*/lib/*.jar; do
      [ -f "$jar" ] && CP="$CP:$jar"
    done
    exec ${cfg.ghidraJava}/bin/java \
      -Xmx4g -XX:+UseG1GC \
      -Duser.name=${user} \
      -Dghidra.home="$ghidraHome" \
      -Dapplication.name=GhidraMCP \
      -classpath "$CP" \
      com.xebyte.headless.GhidraMCPHeadlessServer \
      --port ${toString config.PORTS.agentGhidraMcp} --bind 127.0.0.1 "$@"
  '';

  # The ghidra MCP spawn for omp: a tiny wrapper baking GHIDRA_MCP_URL.
  # Baked as a binary, not as an `env` map in mcp.json, because the omp stdio
  # spawn only guarantees command/args semantics (the blender entry's
  # doctrine: no unverified config surface); the bridge defaults to
  # 127.0.0.1:8089 anyway = PORTS.agentGhidraMcp, the pin keeps them honest.
  ghidraMcpSpawn = pkgs.writeShellScriptBin "agent-ghidra-mcp" ''
    export GHIDRA_MCP_URL="http://127.0.0.1:${toString config.PORTS.agentGhidraMcp}"
    exec ${cfg.bridgePackage}/bin/bridge-mcp-ghidra "$@"
  '';

  # dockerd inside the rootless child gets a resolv.conf FIX-UP wrapper.
  # hp's host /etc/resolv.conf is the split-DNS stub (nameserver 127.0.0.1,
  # measured 2026-12-04); rootlesskit's --copy-up symlinks it into the daemon
  # netns, and with host-loopback disabled that 127.0.0.1 is a black hole -
  # the daemon's own registry resolution (and the containers' embedded-DNS
  # forwarding, which follows the netns resolv.conf) would die. The child is
  # root of its own userns+mountns, so replacing the symlink with a real
  # upstream-DNS file is exactly what upstream's own docs prescribe; the
  # egress chain allows :53 out, so 1.1.1.1/9.9.9.9 resolve only over public
  # DNS - never through fleet resolvers.
  rootlessDockerd = pkgs.writeShellScript "rootless-dockerd" ''
    set -u
    if grep -q '^nameserver 127\.' /etc/resolv.conf 2>/dev/null; then
      rm -f /etc/resolv.conf
      printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' > /etc/resolv.conf
    fi
    exec ${pkgs.docker}/bin/dockerd "$@"
  '';

  # The devcontainer.json served to workspaces: points at the nix-built image
  # (the image must exist in the sandbox daemon - `load-sandbox-image` or the
  # weekly timer first). Fleet convention: write it as .devcontainer/devcontainer.json
  # in the workspace and run `agent-devcontainer up --workspace-folder .`.
  devcontainerJson = pkgs.writeText "devcontainer.json" ''
    {
      "name": "${cfg.imageName}",
      "image": "${cfg.imageName}:latest",
      "remoteUser": "root",
      "workspaceFolder": "/work",
      "workspaceMount": "source=''${localWorkspaceFolder},target=/work,type=bind",
      "customizations": { "vscode": { "extensions": [] } }
    }
  '';

  # ---- the nix-built dev container image ------------------------------------------------
  # The agent's dev environment proper: the RE/debug set + native/ARM
  # toolchains, from ONE closure, no registry, no apt. Contents come from the
  # STABLE pool on purpose - they are the very store paths the host already
  # carries (see systemPackages below), so hp pulls the image almost for free;
  # the genuinely new bytes are the ghidra 12.2 runtime (+ its JDK 25), the
  # ARM toolchain and the bridge wheel. The image's ghidra IS cfg.ghidra - the
  # SAME store path the host server runs - so the two can never drift.
  sandboxImage = pkgs.dockerTools.streamLayeredImage {
    name = cfg.imageName;
    tag = "latest";
    created = "now";
    contents =
      (with pkgs; [
        # shell + the coreutils the devcontainer lifecycle scripts expect
        bashInteractive
        coreutils
        findutils
        gnutar
        gzip
        xz
        procps
        util-linux
        git
        curl
        pkgs.cacert
        # the requested RE/debug set + standard companions
        gdb
        pkgs."stlink" # st-flash / st-util
        openocd
        radare2
        strace
        ltrace
        file
        binutils
        python3
        python3Packages.pip
        # native + ARM build toolchains (arm-none-eabi-{gcc,gdb})
        gcc
        gnumake
        cmake
        ninja
        pkg-config
        pkgs."gcc-arm-embedded"
        # ghidra 12.2 (cfg.ghidra) + the MCP bridge, for a container-local
        # ghidra workflow; JDK 25 because the ghidra zip wrapper pins it:
        cfg.ghidra
        cfg.ghidraJava
        cfg.bridgePackage
      ])
      ++ lib.optional (pkgs ? platformio) pkgs.platformio;
    config = {
      Env = [
        "PATH=/bin:/usr/local/bin"
        "HOME=/root"
        "NIX_SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
        "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
        "GHIDRA_INSTALL_DIR=${cfg.ghidra}/lib/ghidra"
      ];
      WorkingDir = "/work";
      User = "root";
    };
    extraCommands = ''
      # /etc skeleton a dev shell expects (static files; no useradd in the image).
      mkdir -p etc home/root var/log tmp work
      printf 'root:x:0:0:root:/root:/bin/bash\n' > etc/passwd
      printf 'root:x:0:\n' > etc/group
      # The TLS trust anchors. WITHOUT this every https:// in the container
      # dies at cert verification ("unable to get local issuer certificate",
      # measured 2026-12-04 - and curl -s renders it as a bare 000, which
      # looks exactly like a firewall drop and cost a full egress debug).
      # TWO name facts (also measured 2026-12-04, the first attempt shipped a
      # dangling symlink): nixpkgs' nss-cacert bundle is ca-bundle.crt, NOT
      # the FHS ca-certificates.crt curl has compiled in, and /etc/ssl/certs
      # must be a REAL dir here (symlinking the whole store dir gives no
      # place to hang the FHS-named alias). The Env block repeats the paths
      # as SSL_CERT_FILE/NIX_SSL_CERT_FILE for openssl + the nix toolchain.
      mkdir -p etc/ssl/certs
      ln -s ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt etc/ssl/certs/ca-certificates.crt
      ln -s ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt etc/ssl/cert.pem
      chmod 1777 tmp
      chmod 777 work
    '';
  };
in {
  options.MODULES.services.agentSandbox = {
    enable = mkEnableOption ''
      the agent dev sandbox: a second rootless Docker daemon (own namespaces/
      data-root/socket, so an agent holding its socket can never see or kill a
      fleet container), the devcontainer CLI pinned to it (`agent-devcontainer`
      + `agent-docker` + `load-sandbox-image` + /etc/agent-sandbox/devcontainer.json),
      a nix-built dev image (gdb, ghidra 12.2, stlink, openocd, radare2,
      native+ARM toolchains), a host-side GhidraMCP headless server, the
      gdb/ghidra/STM32 MCP servers fed to omp, and the same tool set on the
      Hermes units' PATH
    '';

    uid = mkOption {
      type = types.ints.unsigned;
      default = 930;
      description = ''
        The sandbox account's fixed uid (the socket lives at
        /run/user/<uid>/docker.sock, so the CLIs bake this number).
        INCIDENT 2026-12-04: the first pin was 995, which nixpkgs had
        ALREADY allocated dynamically to node-exporter on hp - two users,
        one uid, no eval-time error (mutableUsers lets it slide), and the
        rootless daemon resolved uid->name to node-exporter, which has no
        subuid range: "No subuid ranges found for user 995". 930 is free on
        all three fleet hosts (measured /etc/passwd 2026-12-04) and far from
        the ~999-downward dynamic allocator's current waterline.
      '';
    };

    consumers = mkOption {
      type = types.listOf types.str;
      default = [];
      example = literalExpression "[ \"root\" ]";
      description = "Documentation-only: the users that drive the sandbox through omp (the MCP feed lands on EVERY enabled omp user - the fleet harness doctrine; hosts set MODULES.services.omp.users).";
    };

    socketGroupMembers = mkOption {
      type = types.listOf types.str;
      default = [];
      example = literalExpression "[ \"akos\" ]";
      description = "Extra users added to `agent-sandbox`. NOTE the socket path (/run/user/<uid>) is 0700 owned by the sandbox uid, so group membership alone dials nothing; the sanctioned human path is a sudo rule (see the module README block) or root. Root always may (it is root).";
    };

    sudoRules = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Render a sudoers.d rule letting `users` run the sandbox CLIs as the
        sandbox account (sudo agent-docker=..., sudo -u agentsandbox). Off by
        default: on hp the named consumer is root's omp, which needs nothing.
      '';
    };

    extraHermesPackages = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Put the dev tool set on the Hermes units' closed PATH via
        hermes-agent's extraPackages feed (the owner's "expand hermes
        environment with some useful developer tools"). Tools only - the
        sandbox socket is deliberately NOT among them.
      '';
    };

    storageDriver = mkOption {
      type = types.nullOr types.str;
      default = "fuse-overlayfs";
      description = ''
        Pin the sandbox daemon's storage driver (daemon.json "storage-driver").
        Default "fuse-overlayfs" is the fleet reality: every host's root is
        ZFS, and the kernel refuses in-userns overlayfs on ZFS - the rootless
        daemon's overlay2 attempt died with "mount ... fstype: overlay, data:
        ...,userxattr: operation not permitted" (measured on hp 2026-12-04,
        probe: same EPERM even manually inside `unshare -Urm`, with and
        without userxattr). fuse-overlayfs is the documented rootless fallback
        and rides the daemon wrapper's PATH already (nixpkgs' docker bundles
        it); /dev/fuse is 0666. A future ext4/btrfs sandbox host can pin
        "overlay2" - or null to let docker autodetect - per host.
      '';
    };

    imageName = mkOption {
      type = types.str;
      default = "agent-sandbox";
      description = "Repo name of the nix-built dev image (loaded by `load-sandbox-image` / the weekly timer).";
    };

    image = mkOption {
      type = types.package;
      default = sandboxImage;
      defaultText = literalExpression "the nix-built streamLayeredImage (gdb, ghidra, stlink, openocd, radare2, native+ARM toolchains)";
      description = "The image derivation to load into the daemon. Override to trim or extend the environment without forking the module.";
    };

    imagesLoadTimer = mkOption {
      type = types.nullOr types.str;
      default = "weekly";
      description = ''
        systemd calendar for re-loading the nix-built image after switches
        (null = manual `load-sandbox-image` only). Persistent=true, so a
        machine that was off at the due time loads the current image on boot.
      '';
    };

    egressPublicTCPPorts = mkOption {
      type = types.listOf types.port;
      default = [80 443];
      description = "Public-dest TCP ports the sandbox uid may reach (daemon pulls + every container's dials via slirp4netns). The LAN/tailnet/link-local/host-loopback REJECTs are unconditional.";
    };

    ghidraEnable = mkOption {
      type = types.bool;
      default = true;
      description = "Run the host-side GhidraMCP headless server + feed its MCP entry to omp. Off = the image still carries ghidra for in-container use.";
    };

    ghidra = mkOption {
      type = types.package;
      default = pkgs.callPackage ../../packages/ghidra.nix {
        java = pkgs.openjdk25; # exists in the stable pool too (25.0.5.1 measured 2026-12-04)
      };
      defaultText = literalExpression "pkgs.callPackage ../../packages/ghidra.nix (12.2 release zip, JDK 25)";
      description = "The Ghidra the host server + the dev image run - MUST be 12.2.x (the extension jar's build version; stable 26.05's ghidra is 12.0.4 and the jar refuses to load there, unstable's builds from source).";
    };

    ghidraJava = mkOption {
      type = types.package;
      default = pkgs.openjdk25;
      description = "The JVM the ghidra server unit runs (Ghidra 12.2 builds against JDK 25).";
    };

    ghidraMcpVersion = mkOption {
      type = types.str;
      default = "7.1.0";
      description = "The bethington/ghidra-mcp release pinned for the server jar + the bridge wheel (locked together, and to ghidra).";
    };

    ghidraServerJar = mkOption {
      type = types.path;
      default =
        (pkgs.runCommand "ghidra-mcp-server-jar-${cfg.ghidraMcpVersion}" {
            nativeBuildInputs = [pkgs.unzip];
          } ''
            unzip -q ${cfg.ghidraExtensionZipSrc} -d unz
            install -D unz/GhidraMCP/lib/GhidraMCP-${cfg.ghidraMcpVersion}.jar $out
          '')
        + "";
      description = "The classpath jar extracted from the release's extension zip (the same artifact the GUI plugin loads); upstream's headless entrypoint runs exactly this.";
    };

    ghidraExtensionZipSrc = mkOption {
      type = types.path;
      internal = true;
      default = pkgs.fetchurl {
        url = "https://github.com/bethington/ghidra-mcp/releases/download/v${cfg.ghidraMcpVersion}/GhidraMCP-${cfg.ghidraMcpVersion}.zip";
        hash = "sha256-AVF2wYQt7GNcpEkH9ar9G+ijt/MHz0AaE61kM2pMGLQ=";
      };
      description = "The pinned extension-zip release asset.";
    };

    # ---- package pins (exposed so hosts/evals can see them; feeds read them) -------------
    bridgePackage = mkOption {
      type = types.package;
      default = pkgs.callPackage ../../packages/ghidra-mcp-bridge.nix {};
      description = "The ghidra-mcp-bridge stdio server (bridge-mcp-ghidra; env pins mcp 1.30).";
    };

    gdbMcpPackage = mkOption {
      type = types.package;
      default = pkgs.callPackage ../../packages/gdb-mcp.nix {};
      description = "The gdb-mcp stdio server (spawns `gdb` from the spawn PATH - the system debugger, see the MCP feed note).";
    };

    stm32McpPackage = mkOption {
      type = types.package;
      default = pkgs.callPackage ../../packages/stm32-gdb-mcp.nix {};
      description = "The stm32-gdb-mcp stdio server (GDB/MI over openocd / st-util backends; ARM toolchain wrapped in).";
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          # The GhidraMCP trio: jar <-> ghidra version lockstep (see the module header).
          assertion = lib.versionAtLeast cfg.ghidra.version "12.2" && lib.versionOlder cfg.ghidra.version "12.3";
          message = "MODULES.services.agentSandbox.ghidra must be 12.2.x for the GhidraMCP ${cfg.ghidraMcpVersion} server jar (the jar only loads against the Ghidra it was built for). Bump ghidra + ghidraMcpVersion + the extension hash together.";
        }
        {
          assertion = builtins.all (u: config.users.users ? ${u}) cfg.socketGroupMembers;
          message = "MODULES.services.agentSandbox.socketGroupMembers names a user this system does not define.";
        }
      ];

      # ---- the account -------------------------------------------------------------------
      users.groups.${groupName} = {};
      users.users.${user} = {
        # isSystemUser, not isNormalUser: this nixpkgs refuses uid<1000 for
        # normal users (assertion, measured 2026-12-04), and the account is a
        # service account with a passwordless lock anyway. The cost is losing
        # the auto subuid/subgid allocation, so the ranges rootless docker
        # needs are stated explicitly (100000..165535 is unclaimed fleet-wide:
        # no host's /etc/subuid carries entries today, measured hp 2026-12-04).
        isSystemUser = true;
        uid = cfg.uid;
        group = groupName;
        subUidRanges = [
          {
            startUid = 100000;
            count = 65536;
          }
        ];
        subGidRanges = [
          {
            startGid = 100000;
            count = 65536;
          }
        ];
        home = stateDir;
        createHome = true;
        # 0755 on /var/lib/agentsandbox itself: the ghidra projects live under
        # it and the OWNER-side tools (agent-docker cp, the ghidra unit) all run
        # as this uid anyway; the bits only matter for root's browsing. /run/
        # user/<uid> stays 0700 (logind creates it).
        homeMode = "755";
        description = "Agent dev sandbox (second rootless docker daemon + ghidra server)";
        shell = pkgs.bash;
        # Declarative linger (this nixpkgs manages the file when non-null): the
        # user manager IS what starts the sandbox daemon at boot. hp precedent:
        # /var/lib/systemd/linger already holds hermes + datalab (measured
        # 2026-12-04); the hermes-module's "never linger" rule is about the
        # gateway sandbox (hermes-agent.nix), not a fresh service account.
        linger = true;
        # isNormalUser + no explicit ranges -> nixpkgs auto-assigns the
        # /etc/subuid + /etc/subgid 65536-wide range rootless docker needs.
      };

      # sudo path for humans who are not root (off by default; the fleet's
      # sandbox consumer on hp is root's omp, which needs nothing).
      security.sudo.extraRules = mkIf cfg.sudoRules [
        {
          groups = ["users"];
          runAs = user;
          commands = [
            {
              command = "/run/current-system/sw/bin/agent-docker";
              options = ["NOPASSWD"];
            }
            {
              command = "/run/current-system/sw/bin/agent-devcontainer";
              options = ["NOPASSWD"];
            }
            {
              command = "/run/current-system/sw/bin/load-sandbox-image";
              options = ["NOPASSWD"];
            }
          ];
        }
      ];

      # The hardened-kernel gate on unprivileged user namespaces (hp's kernel
      # hardening ships 0; verified live 2026-12-04: the flip gives every uid a
      # working `unshare -Ur`, which the fleet's jails already exercise via
      # PrivateUsers - this makes the existing posture explicit for rootless
      # docker).
      boot.kernel.sysctl."kernel.unprivileged_userns_clone" = 1;

      # ---- the SECOND daemon (rootless, user-scoped) -------------------------------------
      virtualisation.docker.rootless = {
        enable = true;
        # Explicit: the storage driver's mount helper must be on the DAEMON's
        # PATH. The nixpkgs dockerd-rootless wrapper usually bundles it, but the
        # sandbox must not depend on that accident (the whole daemon dies at
        # first layer-extraction if the helper is missing).
        extraPackages = [pkgs.fuse-overlayfs];
        # OFF on purpose: the global extraInit would repoint EVERY login
        # shell's DOCKER_HOST at the sandbox, silently redirecting root's plain
        # `docker` away from the system daemon. The sandbox is reached through
        # this module's named CLIs only.
        setSocketVariable = false;
        daemon.settings =
          {
            live-restore = true; # daemon restarts must not kill running agent work
            # The bridge is created INSIDE the daemon's rootless netns (it can
            # never route host-side), so the range is cosmetic - pinned anyway
            # so `docker network inspect` is unambiguous across the two daemons.
            bip = "10.121.0.1/20";
            "default-address-pools" = [
              {
                base = "10.122.0.0/16";
                size = 24;
              }
            ];
            # Docker 29 defaults to the containerd image store, whose only
            # rootless snapshotter is overlayfs+userxattr - exactly the mount
            # the kernel EPERMs on ZFS in a userns (the 2026-12-04 incident:
            # load worked, `docker run` died applying the layer). The classic
            # graphdriver is the path that speaks fuse-overlayfs, so the
            # containerd store stays OFF here (the system daemon's own store
            # is untouched - root can overlay-mount on ZFS fine).
            features.containerd-snapshotter = false;
          }
          // lib.optionalAttrs (cfg.storageDriver != null) {
            storage-driver = cfg.storageDriver;
          };
      };

      # The stock unit is kept AS-IS apart from two pins:
      #   * dockerd-rootless.sh needs the setuid newuidmap/newgidmap (the nixpkgs
      #     module already prepends /run/wrappers to the unit PATH) and resolves
      #     slirp4netns/rootlesskit/fuse-overlayfs through its own wrapper PATH;
      #   * the data-root default is $HOME/.local/share/docker =
      #     /var/lib/agentsandbox/.local/share/docker (the REAL home dir, not the
      #     tmpfs), so images survive reboots with zero ExecStart surgery. The
      #     socket lands at $XDG_RUNTIME_DIR/docker.sock, host-visible by
      #     rootlesskit's /run copy-up symlink (upstream's own documented path,
      #     which the CLIs above name).
      systemd.user.services.docker = {
        environment = {
          # The jail doctrine for sandbox containers: never let them dial OUR
          # host loopback (10.0.2.2 under slirp4netns). Fleet services stay
          # unreachable even if the iptables chain ever regresses. (The agent's
          # ghidra MCP is a HOST-side surface for omp - containers keep their
          # own ghidra via the image, which is why the extension-free bridge
          # inside the image dials nothing fleet.)
          DOCKERD_ROOTLESS_ROOTLESSKIT_DISABLE_HOST_LOOPBACK = "true";
          # netns DNS fix (see rootlessDockerd above): with host-loopback
          # disabled AND a loopback-only stub resolver (/etc/resolv.conf is
          # 127.0.0.1 for the split-DNS dnsmasq), the daemon's own registry
          # resolution would read the copy-up'd stub and die inside the netns.
          DOCKERD = rootlessDockerd;
        };
      };

      # switch-to-configuration does NOT restart user units (the fleet's known
      # gap - same reason herdr's cli.service exists on hp), so an activation
      # whose store path changed leaves the OLD daemon running until the next
      # boot. This root oneshot kicks the user manager after every activation
      # and at boot (after logind's linger has the manager up).
      systemd.services."agent-sandbox-apply" = {
        description = "Reload + start the agent-sandbox rootless docker daemon (user unit)";
        after = ["user@${uidStr}.service"];
        requires = ["user@${uidStr}.service"];
        wantedBy = ["multi-user.target"];
        # The ONLY restart channel user units get on a switch: when the daemon
        # package or the unit's env pins change, this oneshot re-runs and bounces
        # the user daemon. cfg.image is included because the load unit it kicks
        # is async with no wantedBy of its own - an image change must re-fire the
        # kick (live-restore means the bounce never kills running containers).
        restartTriggers = [
          pkgs.docker
          pkgs.rootlesskit
          cfg.image
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = pkgs.writeShellScript "agent-sandbox-apply" ''
            set -u
            # sudo's env_reset DROPS the exported XDG_RUNTIME_DIR (measured on the
            # 2026-12-04 hp activation: systemctl --user died with
            # "$DBUS_SESSION_BUS_ADDRESS and $XDG_RUNTIME_DIR not defined"), so
            # both bus coordinates are re-armed INSIDE the sudo'd env.
            SU="${pkgs.sudo}/bin/sudo -u ${user} env \
              XDG_RUNTIME_DIR=/run/user/${uidStr} \
              DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${uidStr}/bus"
            $SU ${config.systemd.package}/bin/systemctl --user daemon-reload
            # reset-failed first: the daemon's unit has StartLimitBurst=3/60s, so
            # one broken switch (2026-12-04: a uid collision starved rootlesskit
            # of subuid ranges) would otherwise lock every LATER restart out of
            # ever trying again.
            $SU ${config.systemd.package}/bin/systemctl --user reset-failed docker.service 2>/dev/null || true
            # Best-effort by design: this unit runs inside the ACTIVATION, and
            # a hard failure here rolls back a healthy switch (measured twice on
            # 2026-12-04, deploy-rs magic rollback). The user daemon itself has
            # Restart=always, the image-load unit retries every 10s until the
            # socket appears, and every later switch retries here - loud in the
            # journal, non-fatal to the box.
            $SU ${config.systemd.package}/bin/systemctl --user restart docker.service \
              || echo "agent-sandbox: rootless docker did NOT start (journalctl --user -u docker as ${user}; check /etc/subuid + PORT/socket) - activation continues"
            # Kick the image load ASYNC (--no-block): the first load streams the
            # whole nix image and runs for many minutes; blocking here would
            # stall the activation and trip deploy-rs' magic rollback (measured
            # 2026-12-04). The load script waits for the socket itself.
            ${pkgs.sudo}/bin/sudo ${config.systemd.package}/bin/systemctl --no-block start agent-sandbox-image-load.service 2>/dev/null || true
            exit 0
          '';
        };
        path = [pkgs.sudo pkgs.shadow config.systemd.package];
      };

      # ---- the uid-owner egress chain (jail semantics; see module header) ------------------
      networking.firewall.extraCommands = ''
        IPT=${pkgs.iptables}/bin/iptables
        $IPT -w -N agent-sb-eg 2>/dev/null || $IPT -w -F agent-sb-eg
        $IPT -w -C OUTPUT -m owner --uid-owner ${uidStr} -j agent-sb-eg 2>/dev/null \
          || $IPT -w -I OUTPUT -m owner --uid-owner ${uidStr} -j agent-sb-eg
        $IPT -w -A agent-sb-eg -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
        # The jail's loopback posture, not a blanket -o lo RETURN: DNS is the
        # ONE loopback service the sandbox may dial (slirp4netns forwards the
        # containers' resolver to the HOST's 127.0.0.1:53 stub, and the
        # daemon's own resolution follows the resolv.conf written into the
        # netns - see rootlessDockerd; every other fleet port on 127.0.0.1
        # stays REJECTed below).
        $IPT -w -A agent-sb-eg -d 127.0.0.1 -p udp --dport ${toString config.PORTS.dns} -j RETURN
        $IPT -w -A agent-sb-eg -d 127.0.0.1 -p tcp --dport ${toString config.PORTS.dns} -j RETURN
        $IPT -w -A agent-sb-eg -p udp --dport 53 ! -d 127.0.0.0/8 -j RETURN
        $IPT -w -A agent-sb-eg -p tcp --dport 53 ! -d 127.0.0.0/8 -j RETURN
        # Private ranges REJECTed BEFORE the public-port allows (jail order -
        # otherwise :443 to a tailnet/LAN/loopback host would slip through):
        ${concatStringsSep "\n" (map (r: ''
          $IPT -w -A agent-sb-eg -d ${r} -m limit --limit 6/min -j LOG --log-prefix "egress-deny-agent-sandbox: "
          $IPT -w -A agent-sb-eg -d ${r} -j REJECT
        '') ["127.0.0.0/8" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "100.64.0.0/10" "169.254.0.0/16"])}
        ${concatStringsSep "\n" (map (p: "$IPT -w -A agent-sb-eg -p tcp --dport ${toString p} -j RETURN") cfg.egressPublicTCPPorts)}
        $IPT -w -A agent-sb-eg -m limit --limit 6/min -j LOG --log-prefix "egress-deny-agent-sandbox: "
        $IPT -w -A agent-sb-eg -j REJECT
        ${optionalString config.networking.enableIPv6 ''
          IPT6=${pkgs.iptables}/bin/ip6tables
          $IPT6 -w -N agent-sb-eg 2>/dev/null || $IPT6 -w -F agent-sb-eg
          $IPT6 -w -C OUTPUT -m owner --uid-owner ${uidStr} -j agent-sb-eg 2>/dev/null \
            || $IPT6 -w -I OUTPUT -m owner --uid-owner ${uidStr} -j agent-sb-eg
          $IPT6 -w -A agent-sb-eg -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
          $IPT6 -w -A agent-sb-eg -p udp --dport 53 -j RETURN
          $IPT6 -w -A agent-sb-eg -d ::1/128 -j REJECT
          $IPT6 -w -A agent-sb-eg -d fd7a:115c:a1e0::/48 -m limit --limit 6/min -j LOG --log-prefix "egress-deny-agent-sandbox: "
          $IPT6 -w -A agent-sb-eg -d fd7a:115c:a1e0::/48 -j REJECT
          $IPT6 -w -A agent-sb-eg -d fc00::/7 -j REJECT
          $IPT6 -w -A agent-sb-eg -d fe80::/10 -j REJECT
          $IPT6 -w -A agent-sb-eg -m limit --limit 6/min -j LOG --log-prefix "egress-deny-agent-sandbox: "
          $IPT6 -w -A agent-sb-eg -j REJECT
        ''}
      '';
      networking.firewall.extraStopCommands = ''
        ${pkgs.iptables}/bin/iptables -w -D OUTPUT -m owner --uid-owner ${uidStr} -j agent-sb-eg 2>/dev/null || true
        ${pkgs.iptables}/bin/iptables -w -F agent-sb-eg 2>/dev/null || true
        ${pkgs.iptables}/bin/ip6tables -w -D OUTPUT -m owner --uid-owner ${uidStr} -j agent-sb-eg 2>/dev/null || true
        ${pkgs.iptables}/bin/ip6tables -w -F agent-sb-eg 2>/dev/null || true
      '';

      # ---- the GhidraMCP headless server (host-side) --------------------------------------
      # import_file / create_project paths must live under GHIDRA_MCP_FILE_ROOT
      # (the plugin's own path-traversal gate). Script execution stays DISABLED
      # (GHIDRA_MCP_ALLOW_SCRIPTS unset = the plugin's safe default - arbitrary
      # Java inside the server is the one capability the jail doctrine says no to).
      systemd.services.agent-ghidra = mkIf cfg.ghidraEnable {
        description = "GhidraMCP headless server (agent-sandbox RE tools, MODULES.services.agentSandbox)";
        wantedBy = ["multi-user.target"];
        after = ["network.target" "systemd-tmpfiles-setup.service"];
        serviceConfig = {
          User = user;
          Group = groupName;
          # The upstream entrypoint reads GHIDRA_MCP_BIND_ADDRESS/PORT; the
          # agents' create_project/import_file paths must live under
          # GHIDRA_MCP_FILE_ROOT (the plugin's own path-traversal gate).
          Environment = [
            "HOME=${stateDir}/ghidra"
            "GHIDRA_MCP_FILE_ROOT=${stateDir}/ghidra"
          ];
          ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${stateDir}/ghidra/projects";
          ExecStart = "${ghidraServer}/bin/agent-ghidra-server";
          Restart = "always";
          RestartSec = 5;
          # The jail floor, same vocabulary as hermes' sandbox attrset (the unit
          # is this module's own; MODULES.security.jails rows target per-service
          # specs of jail-aware units - this one carries its hardening inline).
          NoNewPrivileges = true;
          PrivateTmp = true;
          PrivateDevices = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          BindPaths = [stateDir];
          InaccessiblePaths = ["-/run/secrets.d" "-/run/secrets" "-/run/docker.sock" "-/run/postgresql" "-/srv"];
          ProtectKernelTunables = true;
          RestrictSUIDSGID = true;
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
          # Java's heap + the G1 arenas need real fd headroom (Ghidra opens a
          # jar per feature):
          LimitNOFILE = 65536;
        };
      };

      systemd.tmpfiles.rules = [
        # The d lines re-assert mode+owner even on EXISTING dirs - load-bearing:
        # createHome does not chown a pre-existing home, and the 2026-12-04
        # rollback left /var/lib/agentsandbox root-owned after the first uid pin
        # (995) collided with node-exporter; without this the daemon's mkdir of
        # .local/share/docker fails on an otherwise healthy switch.
        "d ${stateDir} 0755 ${user} ${groupName} -"
        "d ${stateDir}/ghidra 0755 ${user} ${groupName} -"
        "d ${stateDir}/ghidra/projects 0755 ${user} ${groupName} -"
        # The sanctioned workspace root: bind mounts are resolved by the daemon
        # (agentsandbox uid), and root's own /root is 0700, so devcontainer
        # workspaces must live where the daemon uid can traverse + read. 2775 =
        # and the daemon collaborate; see the runbook.
        "d /srv/agent-sandbox 2775 root ${groupName} -"
      ];

      # /srv on hp rides the ZFS root dataset (measured 2026-12-04: no dedicated
      # mount), so workspaces survive reboots; hermes' jail masks /srv (its
      # InaccessiblePaths), which is correct - the workspace audience is omp on
      # the host + the sandbox containers, not the hermes gateway.

      # ---- the image + its load path -------------------------------------------------------
      # The built stream lives in the Nix store; the daemon learns it through
      # the explicit load (a switch never touches the daemon's disk):
      systemd.services.agent-sandbox-image-load = {
        description = "Load the nix-built agent-sandbox dev image into the sandbox daemon";
        # NOT wantedBy anything (incident 2026-12-04): the FIRST load streams ~95
        # nix store layers and legitimately takes tens of minutes; as a WantedBy
        # dependency of the apply unit it joined the ACTIVATION job graph,
        # switch-to-configuration blocked on it, and deploy-rs' 10-min confirm
        # rolled back a perfectly healthy switch. The apply unit starts this one
        # with --no-block instead, and the weekly timer (Persistent) backstops
        # every case the trigger misses.
        serviceConfig = {
          Type = "oneshot";
          User = user;
          Group = groupName;
          Environment = ["XDG_RUNTIME_DIR=/run/user/${uidStr}"];
          # '-' prefix: a failed load (daemon down, socket not yet there) is
          # logged and forgotten - never anything the box must roll back for.
          ExecStart = "-${loadSandboxImage}/bin/load-sandbox-image";
        };
      };

      systemd.timers.agent-sandbox-image-load = mkIf (cfg.imagesLoadTimer != null) {
        description = "Re-load the nix-built agent-sandbox image (MODULES.services.agentSandbox)";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = cfg.imagesLoadTimer;
          Persistent = true;
          RandomizedDelaySec = "1h";
        };
      };

      environment.etc."agent-sandbox/devcontainer.json".source = devcontainerJson;

      # ---- system profile: the CLIs, the tool set, the MCP servers --------------------------
      environment.systemPackages =
        [
          agentDocker
          agentDevcontainer
          loadSandboxImage
          ghidraMcpSpawn
          cfg.bridgePackage
          cfg.gdbMcpPackage
          cfg.stm32McpPackage
        ]
        ++ (with pkgs; [
          docker # the plain `docker` stays the SYSTEM daemon's CLI
          gdb
          stlink
          openocd
          radare2
          strace
          ltrace
          file
        ]);

      # ---- omp feeds (the owner's named consumer) --------------------------------------------
      # Stable profile paths (mcp-for-blender's 2026-11-28 doctrine: the
      # user-writable ~/.omp/agent/mcp.json must never bake a GC-able store
      # path). The gdb/ghidra/stm32 servers drive the HOST's debugger and probe
      # on purpose - "expand the environment" means gdb attaches to host
      # processes and the agent flashes a board that is plugged into THIS
      # machine; the containers stay the untrusted-code quarantine, and an agent
      # that wants to debug inside one execs the tools there directly.
      MODULES.services.omp.mcp.servers =
        {
          gdb = {
            type = "stdio";
            command = "/run/current-system/sw/bin/gdb-mcp";
          };
          stm32 = {
            type = "stdio";
            command = "/run/current-system/sw/bin/stm32-gdb-mcp";
          };
        }
        // lib.optionalAttrs cfg.ghidraEnable {
          ghidra = {
            type = "stdio";
            # The wrapper bakes GHIDRA_MCP_URL (the bridge -> our loopback
            # agent-ghidra server) instead of relying on mcp.json `env` plumbing.
            command = "/run/current-system/sw/bin/agent-ghidra-mcp";
          };
        };

      # ---- Hermes: tools in, socket out ------------------------------------------------------
      # The owner's "expand hermes environment" - the units' closed PATH is the
      # only PATH a Hermes terminal() sees, so the tools ride extraPackages
      # (agent-documents precedent). The sandbox socket is NOT here (its jail
      # already masks /run/docker.sock; the sandbox CLIs would defeat that mask,
      # so they are deliberately not fed).
      MODULES.services.hermes-agent.extraPackages = mkIf (cfg.extraHermesPackages && config.MODULES.services.hermes-agent.enable) (
        with pkgs; [
          gdb
          stlink
          openocd
          radare2
          strace
          ltrace
          file
          binutils
        ]
      );

      # ---- limits ------------------------------------------------------------------------------
      # The ghidra unit is a SYSTEM unit (User= the sandbox account) and rides
      # the fleet's LIMITS registry via the agentGhidra row in
      # modules/system/limits.nix. The daemon + every container run under the
      # logind slice user-<uid>.slice - host-visible in the cgroup tree even
      # though the units are user ones - so one slice cap covers all of it.
      # (LIMITS rows target system units; user slices are this module's one
      # deliberate direct systemd.slices consumer, documented rather than
      # smuggled into the table.)
      systemd.slices."user-${uidStr}" = {
        unitConfig.Description = "Agent dev sandbox (rootless docker daemon + containers) resource wall";
        sliceConfig = {
          # hp sizing 2026-12-04: bursty agent builds + analyses; the ghidra
          # JVM is NOT in here (system unit, own LIMITS row).
          CPUQuota = "800%";
          MemoryHigh = "8G";
          MemoryMax = "12G";
          TasksMax = 8192;
        };
      };
    }

    # Socket group members, in its own mkMerge element: a whole
    # `users.users =` assignment plus the dotted `users.users.<name> =` leaf
    # in the block above is the duplicate-key trap in one attrset literal
    # (AGENTS.md); as separate definitions the module system merges them.
    {
      users.users = lib.genAttrs cfg.socketGroupMembers (_: {
        extraGroups = [groupName];
      });
    }
  ]);
}
