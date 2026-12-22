{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types mapAttrsToList;

  cfg = config.MODULES.services.homepage;
  traefik = config.MODULES.networking.traefik;

  # ONE board renderer, N callers (design local://faces-abstraction.md §1c,
  # extracted verbatim from this module's own grouping pipeline so the default
  # board's services.yaml render is byte-identical before/after - the ha-faces
  # eval fixture pins it): takes a {services, categories, category,
  # fallbackCategory} board and emits the grouped services.yaml value plus the
  # matching settings.layout. The extra `instances.<n>.board` boards are the
  # second caller (the homepage HA/external board); the default board keeps
  # the global `services` map, all ~20 contribution blocks and the Traefik
  # catch-all UNTOUCHED (the catch-all keys on traefik.services = exactly the
  # host-pinned fact, so it is default-board-only BY CONSTRUCTION - an HA board
  # shows only redundant endpoints, an explicit list).
  renderBoard = board: let
    # The tile catalogue minus the `enabled = false` hides (omniroute.nix's
    # subdomainAliases precedent): every group below draws from this set.
    visibleTiles =
      lib.filterAttrs (
        _: s:
          (
            if lib.isAttrs s
            then s.enabled or true
            else true
          )
          != false
      )
      board.services;

    # tile -> group name (unmapped tiles must never vanish: they fall into
    # fallbackCategory, just unsorted).
    groupOf = name: board.category.${name} or board.fallbackCategory;

    # group -> [tile names] for every NAMED category plus the fallback bucket,
    # so "which groups does this host actually show" is one lookup.
    grouped = lib.listToAttrs (
      map (c: {
        name = c;
        value = lib.filter (n: groupOf n == c) (builtins.attrNames visibleTiles);
      })
      (board.categories ++ [board.fallbackCategory])
    );

    # categories order first, the fallback group last, empties dropped.
    usedCategories =
      lib.filter (c: grouped.${c} != []) board.categories
      ++ lib.optionals (grouped.${board.fallbackCategory} != []) [board.fallbackCategory];
  in {
    # services.yaml: one document per group (homepage renders the list order
    # top-to-bottom; `enabled = false` tiles were already dropped by
    # visibleTiles - the hide flag stays a module-side control key only).
    services =
      map (cat: {
        ${cat} =
          map (name: {
            ${name} =
              if lib.isAttrs visibleTiles.${name}
              then builtins.removeAttrs visibleTiles.${name} ["enabled"]
              else visibleTiles.${name};
          })
          grouped.${cat};
      })
      usedCategories;
    # One layout row per populated group (header on: the whole point of the
    # grouping, owner ask 2026-12-20).
    layout = lib.genAttrs usedCategories (_: {
      useEqualHeights = true;
      header = true;
      columns = 3;
      style = "row";
    });
  };

  mainBoard = renderBoard cfg;

  yamlFormat = pkgs.formats.yaml {};

  # The resources+clock widget pair, shared by the default board and every
  # extra board (Rule 2: one definition; the instance mirror below re-renders
  # the exact same list into its own widgets.yaml).
  defaultWidgets = [
    {
      resources = {
        cpu = true;
        memory = true;
        disk = "/";
      };
    }
    {
      datetime = {
        text_size = "xl";
        format = {
          timeStyle = "short";
        };
      };
    }
  ];

  # SYSTEM config under a name the instance submodule can still see: inside a
  # submodule function `config` is the INSTANCE's own config, so PORTS, the
  # nixpkgs package and the host name must ride this closure binding.
  topConfig = config;
in {
  options.MODULES.services.homepage = {
    enable = mkEnableOption "Homepage dashboard";

    services = mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {};
      description = "Additional services to show on the homepage dashboard";
    };

    omnirouteKeyFile = mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = lib.literalExpression "config.MODULES.services.omniroute.keys.homepage.envFilePath";
      description = ''
        Path to a dotenv file holding the OmniRoute key the gateway tile's /v1/models
        probe authenticates with, as `HOMEPAGE_VAR_OMNIROUTE_API_KEY=sk-...`. On the
        GATEWAY host set this to a nix-minted per-service key (audit #7, 2026-11-14):
        the file rides services.homepage-dashboard.environmentFiles, which systemd
        parses root-side at every start (the homepage process itself never reads the
        keys dir, so it may stay 0700 root), and the widget's
        {{HOMEPAGE_VAR_OMNIROUTE_API_KEY}} placeholder is substituted from the unit
        environment. null (default) = the sops-mounted shared omniroute_api_key via
        the old HOMEPAGE_FILE_ mount, unchanged for non-gateway hosts.
      '';
    };

    categories = mkOption {
      type = types.listOf types.str;
      default = [
        "AI & Agents"
        "Chat & Mail"
        "Media & Photos"
        "Observability & Security"
        "Files & Sync"
        "Personal"
        "Docs & Search"
        "System"
      ];
      description = "Order of the homepage groups; a group renders only when this host has a tile in it.";
    };

    category = mkOption {
      type = types.attrsOf types.str;
      default = {
        # The fleet's tile catalogue (owner ask 2026-12-20: group the board).
        # Keyed by the same names as MODULES.services.homepage.services; a tile
        # missing here lands in fallbackCategory, so a new service is never
        # hidden by an unmapped name - only unsorted.
        "hermes-app" = "AI & Agents";
        "hermes-desktop" = "AI & Agents";
        "hermes-webui" = "AI & Agents";
        omniroute = "AI & Agents";
        open-webui = "AI & Agents";
        vault-search = "AI & Agents";
        install-omp = "AI & Agents";
        paseo = "AI & Agents";
        "paseo-c" = "AI & Agents";
        "ultra-trainer.datalab" = "AI & Agents";
        "ultra-trainer.r4uai01" = "AI & Agents";

        matrix = "Chat & Mail";
        element = "Chat & Mail";
        xmpp = "Chat & Mail";
        roundcube = "Chat & Mail";

        navidrome = "Media & Photos";
        immich = "Media & Photos";
        transmission = "Media & Photos";

        grafana = "Observability & Security";
        prometheus = "Observability & Security";
        loki = "Observability & Security";
        coroot = "Observability & Security";
        scirius = "Observability & Security";
        traefik = "Observability & Security";

        sftpgo = "Files & Sync";
        webdav = "Files & Sync";
        syncthing = "Files & Sync";
        ipfs = "Files & Sync";
        "ipfs-gateway" = "Files & Sync";
        nextcloud = "Files & Sync";

        firefly = "Personal";
        gymlog = "Personal";

        searx = "Docs & Search";
        mdbook = "Docs & Search";
        nix = "Docs & Search";
        outline = "Docs & Search";

        homepage = "System";
        ca = "System";
        vaultwarden = "System";
      };
      description = "tile name -> homepage group (see categories); unset tiles fall into fallbackCategory.";
    };

    fallbackCategory = mkOption {
      type = types.str;
      default = "Apps";
      description = ''
        Group for tiles not named in `category`; rendered after every listed category.
        A tile missing from `category` is only unsorted, NEVER hidden - the grouping
        is a view, the services set stays complete.
      '';
    };

    instances = mkOption {
      type = types.attrsOf (types.submodule (
        {
          name,
          config,
          ...
        }: {
          options = {
            enable = mkOption {
              type = types.bool;
              default = false;
              description = "Run this extra homepage board as a second, independent instance (own user, state, config dir, port, unit).";
            };

            port = mkOption {
              type = types.nullOr types.port;
              default = null;
              example = lib.literalExpression "config.PORTS.homepageHa";
              description = ''
                Loopback listener of this board (asserted set when enabled).
                PORTS is a FLAT registry, not a name generator (ports.nix
                header doctrine), so the host names the registry entry
                explicitly (`port = config.PORTS.homepageHa`) instead of the
                module inventing a keyed lookup - design §1b's one honest
                value line.
              '';
            };

            user = mkOption {
              type = types.str;
              default = "homepage-dashboard-${name}";
              defaultText = lib.literalExpression "\"homepage-dashboard-<instance name>\"";
              description = ''
                Static service user (NOT DynamicUser): same audit-#5 doctrine
                as the main board - a 0400 sops secret needs a nameable owner,
                and a random per-boot uid cannot be one. PrivateUsers maps it
                to root inside the namespace, so owner bits still apply.
              '';
            };

            allowedExtraHosts = mkOption {
              type = types.listOf types.str;
              default = [];
              example = lib.literalExpression ''[ (lib.removePrefix "https://" config.MODULES.networking.haFaces.homepageHa.tailscale.url) ]'';
              description = ''
                Extra Host: values this board answers (besides localhost +
                127.0.0.1, which are always in). A board reached through its
                tailnet face receives `Host: <svc>.<tailnet>` and homepage 403s
                unknown hosts (design §7) - the board-content block feeds this
                from the DERIVED face URL option, so no board restates a
                hostname.
              '';
            };

            package = mkOption {
              type = types.raw;
              default = topConfig.services.homepage-dashboard.package;
              defaultText = lib.literalExpression "config.services.homepage-dashboard.package";
              description = "The SAME pinned binary as the main board (the nixpkgs module is always evaluated for it).";
            };

            environmentFiles = mkOption {
              type = types.listOf types.path;
              default = [];
              description = "systemd EnvironmentFile= paths for this board's widgets (e.g. the minted omniroute key dotenv); parsed root-side at start.";
            };

            title = mkOption {
              type = types.nullOr types.str;
              default = "HA";
              defaultText = lib.literalExpression "\"HA\"";
              description = "settings.title of this board (what the header says); the board is meant to read host-independent once viewed through its face URL.";
            };

            board = {
              services = mkOption {
                type = types.attrsOf types.anything;
                default = {};
                description = "Tile catalogue of THIS board (same value shape as the global `services`; contribution blocks for the instance write here, and unlike the default board there is no Traefik catch-all - an HA board is an explicit list by definition).";
              };

              categories = mkOption {
                type = types.listOf types.str;
                default = ["HA & Public" "Access"];
                description = "Group order of this board; a group renders only when the board has a tile in it.";
              };

              category = mkOption {
                type = types.attrsOf types.str;
                default = {};
                description = "tile name -> group for THIS board (same role as the global `category`, no fleet-wide default map - the extra boards are small explicit lists).";
              };

              fallbackCategory = mkOption {
                type = types.str;
                default = "Apps";
                description = "Group for tiles this board does not name in `category`.";
              };
            };

            widgetUnits = mkOption {
              type = types.listOf types.str;
              default = [];
              internal = true;
              description = "Internal owner hook: contribution blocks that mount a HOMEPAGE_FILE_ secret for this board declare their sops owner as `homepage-dashboard-<instance>`; the list itself exists so the intent is greppable (the ha board ships zero such mounts).";
            };
          };
        }
      ));
      default = {};
      example = lib.literalExpression ''
        { ha = { enable = true; port = config.PORTS.homepageHa; }; }
      '';
      description = ''
        Extra homepage boards besides the default one (design
        local://faces-abstraction.md §1b): each renders its own unit
        `homepage-dashboard-<name>` on its own port with its own state/config
        dirs. The RUNTIME lives here once (the nixpkgs module is singleton by
        path - one unit name, one /etc/homepage-dashboard tree - so a second
        board CANNOT reuse it; see the disclosure comment at the unit mirror
        below); the tile CONTENT comes from contribution blocks writing to
        `<instance>.board.services`, exactly like the per-service blocks write
        the global map. attrsOf-trap doctrine: default {} with every field
        default a function of the instance name.
      '';
    };
  };

  config = lib.mkMerge [
    (mkIf cfg.enable {
      # A static service user instead of the nixpkgs module's DynamicUser. The random per-boot
      # uid is why the widget secrets below used to be 0444 world-readable (an unguessable
      # owner cannot be named as a sops owner) - with a fixed uid they are 0400, this user
      # only (2026-10-24 audit #5). The unit keeps PrivateUsers, which maps this uid to root
      # inside the namespace, so the *owner* bits still apply to a 0400 secret on the host.
      users.users.homepage-dashboard = {
        isSystemUser = true;
        group = "homepage-dashboard";
      };
      users.groups.homepage-dashboard = {};

      systemd.services.homepage-dashboard.serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "homepage-dashboard";
        Group = "homepage-dashboard";
      };
      # audit #7: with omnirouteKeyFile set, the key arrives as a systemd environmentFile -
      # a MISSING one fails the start, and on a wiped dataset the mint unit creates it only
      # after the gateway is up. Ordering (not Requires: the tile works without the key, and
      # After= against a unit that does not exist is a no-op on non-gateway hosts).
      systemd.services.homepage-dashboard.after =
        lib.optionals (config.MODULES.services.omniroute.enable && config.MODULES.services.homepage.omnirouteKeyFile != null)
        ["omniroute-seed-providers.service"];

      services.homepage-dashboard = {
        enable = true;
        listenPort = config.PORTS.homepage;

        settings = {
          title = config.networking.hostName or "Homepage";
          headerStyle = "clean";
          hideVersion = true;
          theme = "dark";
          layout = mainBoard.layout;
          quicklaunch = {
            searchDescriptions = true;
            hideInternetSearch = false;
            showSearchSuggestions = true;
            hideVisitURL = false;
            provider = "custom";
            url = "${traefik.urlOf "searx"}/search?q=";
            target = "_blank";
            suggestionUrl = "https://search.brave.com/api/suggest?country=US&count=10&q=";
          };
        };

        services = mainBoard.services;
        widgets = defaultWidgets;
      };

      systemd.services.homepage-dashboard.environment = {
        HOMEPAGE_ALLOWED_HOSTS = lib.mkForce "${traefik.hostOf "homepage"},${config.networking.fqdn},${config.networking.hostName}.airlab,${config.networking.hostName}";
        HOSTNAME = "127.0.0.1";
      };

      MODULES.networking.traefik.enable = true;
      MODULES.networking.traefik.defaultService = "homepage";
      MODULES.networking.traefik.services.homepage = "127.0.0.1:${toString config.PORTS.homepage}";

      MODULES.services.homepage.services.homepage.icon = "${traefik.urlOf "homepage"}/homepage.ico";
    })
    # ---- extra boards (design local://faces-abstraction.md §1b/§1c) --------
    # One mkMerge element per enabled instance: users/groups + the unit + the
    # rendered config tree. GATE TRIO NOTE: the BOARD is boot-wanted
    # (multi-user) on every host that enables it - its config is host-local
    # pure-rendered yaml and it must answer the moment the box is up; only its
    # FACE (haFaces.<instance>) is chain-gated. That asymmetry is the point:
    # the board follows the gateway volume it reports on through the face, and
    # the dormant side's board just sits there serving its own tiles.
    # ---- extra boards (design local://faces-abstraction.md §1b) -----------
    # One render per enabled instance: users/groups + the unit + the rendered
    # config tree. STRUCTURAL NOTE (measured 2026-12-22 while wiring the
    # board): the iterations over `cfg.instances` may only live in OPTION
    # VALUE positions (the RHS attrs below), never as an attrset whose KEYS
    # the module system enumerates on the way to the `instances` prefix -
    # `lib.mkMerge (mapAttrsToList ... cfg.instances)` as a config element is
    # a hard module-system cycle (key-extraction of this module's own config
    # forces the instances option whose definitions key-extraction feeds).
    # GATE: the BOARD is boot-wanted (multi-user) on every host that enables
    # it - its config is host-local pure-rendered yaml and it must answer the
    # moment the box is up; only its FACE (haFaces.<instance>) is chain-gated.
    # That asymmetry is the point: the board follows the gateway volume it
    # reports on through the face, and the dormant side's board just sits
    # there serving its own tiles.
    {
      assertions =
        # Port unset = fail at eval, not at start with `PORT=null`.
        lib.mapAttrsToList (name: inst: {
          assertion = !cfg.enable || !inst.enable || inst.port != null;
          message = "MODULES.services.homepage.instances.${name}: `port` must name the config.PORTS entry (PORTS is a flat registry, the module cannot derive it - design §1b).";
        })
        cfg.instances;

      users.users = lib.pipe cfg.instances [
        (lib.filterAttrs (_: inst: cfg.enable && inst.enable))
        (lib.mapAttrs' (name: inst: {
          name = inst.user;
          value = {
            isSystemUser = true;
            group = inst.user;
          };
        }))
      ];
      users.groups = lib.pipe cfg.instances [
        (lib.filterAttrs (_: inst: cfg.enable && inst.enable))
        (lib.mapAttrs' (name: inst: {
          name = inst.user;
          value = {};
        }))
      ];

      # RULE-2 DISCLOSURE (design §1b): the unit below is a hand-rolled MIRROR
      # of the nixpkgs homepage-dashboard unit, not a reuse. The nixpkgs module
      # is singleton BY PATH - its config lives at the fixed
      # environment.etc."homepage-dashboard/*.yaml" tree and ONE unit name
      # (nixpkgs nixos/modules/services/misc/homepage-dashboard.nix:226-240
      # for the etc tree, :241-310 for the unit) - so a second instance on the
      # same host CANNOT be rendered through it. The shape is that module's,
      # verbatim, with the two names swapped and the DynamicUser trio replaced
      # by a static uid (audit #5 doctrine as in the main board's mkForce
      # above: a 0400 secret needs a nameable owner; PrivateUsers maps it to
      # root inside the namespace, so owner bits still apply). If nixpkgs'
      # unit changes, this mirror is the place to notice (the shared package
      # pin means behavior drift, not version drift).
      systemd.services = lib.pipe cfg.instances [
        (lib.filterAttrs (_: inst: cfg.enable && inst.enable))
        (lib.mapAttrs' (
          name: inst: let
            unitName = "homepage-dashboard-${name}";
            configDir = "/etc/homepage-dashboard-${name}";
            stateDir = "homepage-dashboard-${name}";
            board = renderBoard inst.board;
            allowedHostsStr = lib.concatStringsSep "," (["localhost" "127.0.0.1"] ++ inst.allowedExtraHosts);
          in {
            name = unitName;
            value = {
              description = "Homepage Dashboard (${name} board)";
              after = ["network.target"];
              wantedBy = ["multi-user.target"];

              environment = {
                HOMEPAGE_CONFIG_DIR = configDir;
                NIXPKGS_HOMEPAGE_CACHE_DIR = "/var/cache/${stateDir}";
                PORT = toString inst.port;
                LOG_TARGETS = "stdout";
                HOMEPAGE_ALLOWED_HOSTS = allowedHostsStr;
                HOSTNAME = "127.0.0.1";
              };

              serviceConfig = {
                Type = "simple";
                EnvironmentFile = inst.environmentFiles;
                StateDirectory = stateDir;
                CacheDirectory = stateDir;
                ExecStart = lib.getExe inst.package;
                Restart = "on-failure";
                User = inst.user;
                Group = inst.user;
                # Same hardening keys as nixpkgs' unit (its :259-296), verbatim.
                DevicePolicy = "closed";
                CapabilityBoundingSet = "";
                RestrictAddressFamilies = [
                  "AF_INET"
                  "AF_INET6"
                  "AF_UNIX"
                  "AF_NETLINK"
                ];
                DeviceAllow = "";
                NoNewPrivileges = true;
                PrivateDevices = true;
                PrivateMounts = true;
                PrivateTmp = true;
                PrivateUsers = true;
                ProtectClock = true;
                ProtectControlGroups = true;
                ProtectHome = true;
                ProtectKernelLogs = true;
                ProtectKernelModules = true;
                ProtectKernelTunables = true;
                ProtectSystem = "strict";
                LockPersonality = true;
                RemoveIPC = true;
                RestrictNamespaces = true;
                RestrictRealtime = true;
                RestrictSUIDSGID = true;
                SystemCallArchitectures = "native";
                SystemCallFilter = [
                  "@system-service"
                  "~@resources"
                ];
                ProtectProc = "invisible";
                ProtectHostname = true;
                UMask = "0077";
                # cpu widget requires access to /proc (nixpkgs' own rule, mirrored)
                ProcSubset =
                  if lib.any (w: w.resources.cpu or false) defaultWidgets
                  then "all"
                  else "pid";
              };

              # The nixpkgs upgrade-cache-clear preStart, mirrored (its
              # :303-310 + the issue links there: a stale cache dir after a
              # version bump breaks the board until wiped).
              preStart = ''
                rm -rf "''${NIXPKGS_HOMEPAGE_CACHE_DIR:?}"/*
              '';
            };
          }
        ))
      ];

      # The instance's config tree, same files the nixpkgs module renders
      # (settings/services/widgets/bookmarks), grouped yaml from the SHARED
      # renderBoard, per-instance state dir = no state bleed.
      environment.etc = lib.pipe cfg.instances [
        (lib.filterAttrs (_: inst: cfg.enable && inst.enable))
        (lib.mapAttrsToList (
          name: inst: let
            board = renderBoard inst.board;
            pre = "homepage-dashboard-${name}";
          in [
            {
              name = "${pre}/settings.yaml";
              value.source = yamlFormat.generate "settings-${name}.yaml" {
                title = inst.title;
                headerStyle = "clean";
                hideVersion = true;
                theme = "dark";
                layout = board.layout;
                # No quicklaunch here: its search provider is a host-pinned
                # Traefik URL (the main board's), which an HA board by
                # definition must not carry.
              };
            }
            {
              name = "${pre}/services.yaml";
              value.source = yamlFormat.generate "services-${name}.yaml" board.services;
            }
            {
              name = "${pre}/widgets.yaml";
              value.source = yamlFormat.generate "widgets-${name}.yaml" defaultWidgets;
            }
            {
              name = "${pre}/bookmarks.yaml";
              value.source = yamlFormat.generate "bookmarks-${name}.yaml" [];
            }
            # The nixpkgs etc tree ALSO ships docker/kubernetes/proxmox yaml +
            # custom.css/js (nixpkgs homepage-dashboard.nix:227-238) -
            # homepage COPIES ITS OWN SKELETON into HOMEPAGE_CONFIG_DIR for
            # every required file that is missing, and /etc is read-only: the
            # first boot of the ha board crash-looped on
            # `EROFS ... kubernetes.yaml` (measured akos01 2026-12-22).
            # Mirroring the complete file set makes the skeleton copy a no-op,
            # exactly like the main board's (the nixpkgs module renders it).
            {
              name = "${pre}/docker.yaml";
              value.source = yamlFormat.generate "docker-${name}.yaml" {};
            }
            {
              name = "${pre}/kubernetes.yaml";
              value.source = yamlFormat.generate "kubernetes-${name}.yaml" {};
            }
            {
              name = "${pre}/proxmox.yaml";
              value.source = yamlFormat.generate "proxmox-${name}.yaml" {};
            }
            {
              name = "${pre}/custom.css";
              value.text = "";
            }
            {
              name = "${pre}/custom.js";
              value.text = "";
            }
          ]
        ))
        (lib.concatLists)
        lib.listToAttrs
      ];
    }

    # The HA/external board's CONTENT (design §1c): links ONLY to the
    # movable/tailnet-ANSWERING surfaces - face URL options + Funnel funnels,
    # never traefik.urlOf (host-pinned). An HA board shows redundant
    # endpoints; a host-pinned tile here would be the exact lie this board
    # exists to avoid. Lives here (not a twin module): one module owns all
    # homepage renderers, and every value below is an option read, so even
    # this block restates no fact.
    # GATE NOTE: gated on cfg.enable only, NOT on instances.ha.enable - an
    # mkIf keyed on the same option subtree it contributes to (instances.ha.*)
    # is a module-system cycle (collecting the definitions of instances.ha.*
    # would force the condition that reads instances.ha.*). The tiles land in
    # the (lazy) instance map regardless; a disabled instance renders nothing,
    # the runtime block below gates on inst.enable where the value is READ.
    (mkIf cfg.enable (let
      hf = config.MODULES.networking.haFaces;
    in {
      MODULES.services.homepage.instances.ha.allowedExtraHosts = [
        (lib.removePrefix "https://" hf.homepageHa.tailscale.url)
      ];
      MODULES.services.homepage.instances.ha.board.category = {
        "gateway public" = "HA & Public";
        gateway = "Access";
        vault = "Access";
        board = "Access";
        "install-omp" = "Access";
      };
      MODULES.services.homepage.instances.ha.board.services = {
        # The gateway's public API face: href = the CF face URL, probe = the
        # same public path the tile advertises (clientBaseUrl), key = the
        # gateway host's minted dotenv (hosts set omnirouteKeyFile; the
        # instance's environmentFiles ride the same value - a non-gateway
        # host renders the widget without a key and homepage shows the tile
        # greyed, the honest dormant picture).
        "gateway public" = {
          href = hf.omniroute.cloudflare.url;
          description = "Gateway API (public face, /v1 only)";
          # Backend-served favicons are out of reach here on purpose: the CF
          # face only routes ^/v1, the tailnet face's root sits behind the
          # gateway sign-in - an <img> fetch hits neither usefully (the
          # mdbook/hermes-app icon-gating lesson, 2026-12-19), so the tile
          # rides the bundled simple-icons mark like si-mdbook does.
          icon = "si-openaiproxy";
        };
        gateway = {
          href = hf.omniroute.tailscale.url;
          description = "Gateway (tailnet svc face)";
          icon = "si-openaiproxy";
        };
        vault = {
          href = hf.vaultwarden.tailscale.url;
          description = "Password vault (tailnet only)";
          icon = "si-vaultwarden";
        };
        board = {
          href = hf.homepageHa.tailscale.url;
          description = "This board via its tailnet face";
        };
        "install-omp" = {
          href = config.MODULES.networking.traefik.funnel.urlOf "/omp";
          description = "Install omp (public funnel)";
          icon = "https://raw.githubusercontent.com/can1357/oh-my-pi/main/assets/icon.svg";
        };
      };
      MODULES.services.homepage.instances.ha.environmentFiles =
        lib.optionals (config.MODULES.services.omniroute.enable && cfg.omnirouteKeyFile != null) [cfg.omnirouteKeyFile];
      MODULES.services.homepage.instances.ha.board.services."gateway public".widget = {
        type = "customapi";
        url = "${config.MODULES.services.omniroute.clientBaseUrl}/models";
        headers = {
          Authorization = "Bearer {{HOMEPAGE_VAR_OMNIROUTE_API_KEY}}";
        };
        mappings = [
          {
            field = "data";
            label = "Models";
            format = "size";
          }
        ];
      };
    }))

    (mkIf (cfg.enable && config.MODULES.services.grafana.enable) {
      # A second sops.secrets declaration pointing at the *same* underlying value (via `key`)
      # as grafana.nix's own, because that one is owned by the grafana uid. Readable by the
      # homepage-dashboard uid alone - static since the DynamicUser switch above.
      sops.secrets."homepage/grafana_admin_password" = {
        key = "grafana/admin_password";
        owner = "homepage-dashboard";
        mode = "0400";
      };

      systemd.services.homepage-dashboard.environment.HOMEPAGE_FILE_GRAFANA_PASSWORD =
        config.sops.secrets."homepage/grafana_admin_password".path;

      MODULES.services.homepage.services.grafana = {
        icon = "${traefik.urlOf "grafana"}/public/img/fav32.png";
        widget = {
          type = "grafana";
          version = 2;
          url = "http://127.0.0.1:${toString config.PORTS.grafana}/";
          username = "admin";
          # {{HOMEPAGE_FILE_X}} is homepage's own templating syntax: it substitutes the contents
          # of the file at $HOMEPAGE_FILE_X, so the actual password never has to be embedded in
          # this config (which ends up world-readable in the Nix store).
          password = "{{HOMEPAGE_FILE_GRAFANA_PASSWORD}}";
        };
      };
    })
    (mkIf (cfg.enable && !config.MODULES.services.grafana.enable && config.MODULES.services.loki.fleetGrafanaUrl != null) {
      # This host has no Grafana of its own - the observability hub does (2026-11-26: hp
      # retired its Grafana, akos01 is the fleet's single instance). A plain link tile:
      # the status widget needs a loopback Grafana, so a remote one is href-only.
      MODULES.services.homepage.services.grafana = {
        href = config.MODULES.services.loki.fleetGrafanaUrl;
        icon = "${config.MODULES.services.loki.fleetGrafanaUrl}/public/img/fav32.png";
        description = "Dashboards & logs (hub Grafana)";
      };
    })
    (mkIf (cfg.enable && config.MODULES.services.prometheus.enable) {
      MODULES.services.homepage.services.prometheus = {
        icon = "${traefik.urlOf "prometheus"}/favicon.svg";
        widget = {
          type = "prometheus";
          url = "http://127.0.0.1:${toString config.PORTS.prometheus}/";
        };
      };
    })
    (mkIf (cfg.enable && config.MODULES.services.loki.enable && config.MODULES.services.loki.fleetGrafanaUrl != null) {
      # Loki has no web UI of its own (just an HTTP push/query API) - logs are actually browsed
      # through Grafana's Explore view, on whichever host runs Grafana (here, or the hub -
      # fleetGrafanaUrl resolves the local instance when this host has one).
      MODULES.services.homepage.services.loki = {
        href = "${config.MODULES.services.loki.fleetGrafanaUrl}/explore";
        icon = "loki.png";
      };
    })
    (mkIf (cfg.enable && config.MODULES.networking.traefik.enable) {
      MODULES.services.homepage.services.traefik = {
        icon = "${traefik.urlOf "traefik"}/dashboard/favicon.ico";
        widget = {
          type = "traefik";
          url = "http://127.0.0.1:${toString config.PORTS.traefikDashboard}/";
        };
      };
    })
    (mkIf (cfg.enable && config.MODULES.services.sftpgo.enable) {
      MODULES.services.homepage.services.sftpgo.icon = "${traefik.urlOf "sftpgo"}/static/favicon.png";
      MODULES.services.homepage.services.webdav.icon = "${traefik.urlOf "sftpgo"}/static/favicon.png";
    })
    (mkIf (cfg.enable && config.MODULES.services.i2pd.enable) {
      MODULES.services.homepage.services.i2pd.icon = "https://github.com/PurpleI2P/i2pd-logo/raw/refs/heads/master/i2pd_logo_2_curved.svg";
    })
    (mkIf (cfg.enable && config.MODULES.services.transmission.enable) {
      MODULES.services.homepage.services.transmission = {
        icon = "https://transmissionbt.com/assets/images/Transmission_icon.png";
        widget = {
          type = "transmission";
          url = "http://127.0.0.1:${toString config.PORTS.transmissionRpc}";
          rpcUrl = "/transmission/";
        };
      };
    })
    (mkIf (cfg.enable && config.MODULES.services.ipfs.enable) {
      MODULES.services.homepage.services.ipfs.icon = "https://raw.githubusercontent.com/ipfs/kubo/refs/heads/master/docs/logo/kubo-logo.svg";
      MODULES.services.homepage.services."ipfs-gateway".icon = "https://raw.githubusercontent.com/ipfs/ipfs-webui/refs/heads/main/src/navigation/ipfs-logo.svg";
    })
    (mkIf (cfg.enable && config.MODULES.services.roundcube.enable) {
      MODULES.services.homepage.services.roundcube.icon = "${traefik.urlOf "roundcube"}/skins/elastic/images/favicon.ico";
    })
    (mkIf (cfg.enable && config.MODULES.services.nextcloud.enable) {
      MODULES.services.homepage.services.nextcloud.icon = "${traefik.urlOf "nextcloud"}/core/img/logo/logo.svg";
    })
    (mkIf (cfg.enable && config.MODULES.services.immich.enable) {
      MODULES.services.homepage.services.immich.icon = "immich.png";
    })
    (mkIf (cfg.enable && config.MODULES.services.firefly-iii.enable) {
      MODULES.services.homepage.services.firefly.icon = "firefly-iii.png";
    })
    (mkIf (cfg.enable && config.MODULES.services.firefly-iii.homepageWidget.enable) {
      # Same pattern as the grafana block above: a second declaration pointing at the one
      # underlying token, owned by the homepage-dashboard uid. The token itself has to be
      # minted from inside Firefly III, so this whole block is gated behind an option that is
      # off until someone has done that.
      sops.secrets."homepage/firefly_api_token" = {
        key = "firefly-iii/homepage-api-token";
        owner = "homepage-dashboard";
        mode = "0400";
      };

      systemd.services.homepage-dashboard.environment.HOMEPAGE_FILE_FIREFLY_API_TOKEN =
        config.sops.secrets."homepage/firefly_api_token".path;

      MODULES.services.homepage.services.firefly.widget = {
        type = "firefly";
        url = "http://127.0.0.1:${toString config.PORTS.fireflyIii}";
        key = "{{HOMEPAGE_FILE_FIREFLY_API_TOKEN}}";
      };
    })
    (mkIf (cfg.enable && config.MODULES.services.omniroute.enable) (let
      # audit #7 (2026-11-14): two key paths for the /v1/models probe. Minted (gateway
      # host): the keys.<n>.envFilePath dotenv (line `HOMEPAGE_VAR_OMNIROUTE_API_KEY=...`,
      # set the key's envVar to match) rides environmentFiles - systemd parses it root-
      # side at every start, so the homepage process never needs to read the (0700 root)
      # keys dir and a re-mint lands on a plain restart; the widget placeholder then uses
      # homepage's process-env substitution ({{HOMEPAGE_VAR_*}} - both prefixes verified
      # in the live 1.12.3 bundle). sops (everywhere else, default): the old
      # HOMEPAGE_FILE_ mount, homepage-dashboard-owned 0400.
      minted = cfg.omnirouteKeyFile != null;
    in {
      # Homepage has no gateway widget, but /v1/models is a plain JSON endpoint (any
      # valid OmniRoute inference key authenticates), so customapi can report how many
      # models the gateway currently routes. That count is the gateway's whole
      # connected inventory, not anything host-local. Same pattern as grafana above:
      # a second declaration of the shared sops value, readable by the
      # homepage-dashboard uid alone (2026-10-24 audit #5 doctrine).
      sops.secrets."homepage/omniroute_api_key" = mkIf (!minted) {
        key = "omniroute_api_key";
        owner = "homepage-dashboard";
        mode = "0400";
      };

      services.homepage-dashboard.environmentFiles =
        lib.optionals minted [cfg.omnirouteKeyFile];

      systemd.services.homepage-dashboard.environment.HOMEPAGE_FILE_OMNIROUTE_API_KEY =
        mkIf (!minted) config.sops.secrets."homepage/omniroute_api_key".path;

      MODULES.services.homepage.services.omniroute = {
        icon = "${traefik.urlOf "omniroute"}/favicon.svg";
        # The dashboard itself - unlike litellm's /ui, the gateway's UI is its root.
        href = traefik.urlOf "omniroute";
        description = "AI gateway";
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:${toString config.PORTS.omniroute}/v1/models";
          headers = {
            # The placeholder names whichever env channel feeds the key (see above).
            Authorization = "Bearer {{${
              if minted
              then "HOMEPAGE_VAR"
              else "HOMEPAGE_FILE"
            }_OMNIROUTE_API_KEY}}";
          };
          mappings = [
            {
              field = "data";
              label = "Models";
              format = "size";
            }
          ];
        };
      };
    }))
    (mkIf (cfg.enable && config.MODULES.services.open-webui.enable) {
      # No widget: homepage has no open-webui integration, and everything Open WebUI reports
      # about itself past /health sits behind an API key that would have to be minted by hand in
      # the UI first.
      MODULES.services.homepage.services.open-webui.icon = "open-webui.png";
    })
    (mkIf (cfg.enable && config.MODULES.services.coroot.enable) {
      MODULES.services.homepage.services.coroot = {
        description = "Full-stack observability";
        # Coroot's own vhost serves it unauthenticated at /static; the generic
        # per-service <name>/favicon.ico guess below lands on coroot's HTML 404 page, so
        # pin the real file (surfaces when the tile hits COROOT's UI for the first time).
        icon = "${traefik.urlOf "coroot"}/static/favicon.ico";
      };
    })
    (mkIf (cfg.enable && config.MODULES.services.matrix.enable) {
      # Synapse's root page is only a "it works" stub, so the matrix tile is there to show the
      # homeserver is up; Element is the one to click.
      MODULES.services.homepage.services.element = {
        icon = "element.png";
        description = "Matrix chat (${config.MODULES.services.matrix.serverName})";
      };
      MODULES.services.homepage.services.matrix = {
        icon = "synapse.png";
        description = "Matrix homeserver";
        siteMonitor = "${config.MODULES.services.matrix.clientUrl}/health";
      };
    })
    # mdbook lives under a path of the Funnel URL (traefik.nix's `public`), not as a
    # <service>.<host> entry, so it doesn't get a tile from the catch-all block at the bottom.
    (mkIf (cfg.enable && config.MODULES.services.mdbook.enable) {
      MODULES.services.homepage.services.mdbook = {
        href = traefik.funnel.urlOf "/mdbook/";
        # The simple-icons mdBook mark, NOT the docs' own favicon: that lives
        # behind the Funnel's auth gate, and an <img> fetch carries no cookie to
        # an UNKNOWN site (SameSite=Lax - measured 2026-12-19: the tile icon was
        # always the 302-to-OAuth HTML, naturalWidth 0). A fresh browser with no
        # git.robo4you.at session can't mint the cookie from an image request at
        # all; and mdbook's own page head references its favicons relatively, so
        # on the /mdbook/ mount they 404 too (same day) - the CDN icon is the
        # only one that can actually render.
        icon = "si-mdbook";
        description = "Docs (public, robo4you login)";
      };
    })
    (mkIf (cfg.enable && config.MODULES.services.outline.enable) {
      # Outline is a <service>.<host> entry (traefik.services), so the catch-all block at the
      # bottom already gives it a tile with the tailnet URL as href - override both once it's
      # also on its own Funnel port (outline.nix: no path-prefix support, so it isn't a path on
      # traefik.funnel like mdbook above).
      MODULES.services.homepage.services.outline = {
        href = "${config.MODULES.services.outline.url}/";
        icon = "outline.png";
        description =
          if config.MODULES.services.outline.public.enable
          then "Wiki/notes (public, robo4you login)"
          else "Wiki/notes (tailnet-only)";
      };
    })
    (mkIf (cfg.enable && config.MODULES.services.hermes-agent.enable) {
      # The gateway's Webapp (hermes-app.hp) replaced the deprecated hermes.hp dashboard
      # (owner ask 2026-12-19). Its icon rides the dashboard-icons CDN rather than the
      # gated app: the sign-in gate fronts every path once webapp.public_url is set, and
      # the bundle's own marks live at relative ./apple-touch-icon.png paths, so the
      # catch-all's /favicon.ico guess would 401.
      MODULES.services.homepage.services."hermes-app" = {
        icon = "hermes.png";
        description = "Hermes Webapp - the gateway's browser workspace";
      };
    })
    (mkIf (cfg.enable && traefik.services ? ca) {
      MODULES.services.homepage.services.ca = {
        icon = "${traefik.urlOf "ca"}/favicon.svg";
        description = "Root CA";
      };
    })
    (mkIf (cfg.enable && config.MODULES.services.syncthing.enable) {
      MODULES.services.homepage.services.syncthing.icon = "syncthing.png";
    })
    # Tiles whose backend cannot serve a favicon (owner report + live audit
    # 2026-12-19: every entry here rendered naturalWidth=0). The catch-all's
    # `<url>/favicon.ico` guess only works on apps that actually serve one
    # unauthenticated; these ride the icon CDNs (same path element/loki use) so
    # the tile stays intact even while the backend is down or gated. Gated on
    # the Traefik route existing, so the override vanishes with the service.
    (mkIf (cfg.enable && traefik.services ? gymlog) {
      # The Flask app serves no favicon at all (404 measured).
      MODULES.services.homepage.services.gymlog.icon = "mdi-dumbbell";
    })
    (mkIf (cfg.enable && traefik.services ? scirius) {
      # Scirius lands on an auth-redirect even for /favicon.ico (302 measured -
      # an <img> follows it into HTML).
      MODULES.services.homepage.services.scirius.icon = "mdi-shield-search";
    })
    (mkIf (cfg.enable && (traefik.services ? "vault-search")) {
      # The daemon used to 401 EVERY path through its gate (owner report
      # 2026-12-19: the tile AND a visit to the root looked broken); it now
      # serves a public zero-data landing card + this icon (vault_search.py
      # Gate.PUBLIC_STATIC), so the tile rides the app's own mark.
      MODULES.services.homepage.services."vault-search".icon = "${traefik.urlOf "vault-search"}/favicon.svg";
    })
    (mkIf (cfg.enable && (traefik.services ? "hermes-desktop")) {
      # The page IS a noVNC canvas - and the desktop only runs on demand
      # (wake socket), so a backend-served icon would 502 whenever Hermes is
      # asleep.
      MODULES.services.homepage.services."hermes-desktop".icon = "novnc.png";
    })
    (mkIf (cfg.enable && (traefik.services ? "ultra-trainer.datalab")) {
      # On-demand TensorBoard-style tunnels (hp's coroot quiet-category note):
      # 502 until someone spawns one, so no backend icon can be assumed.
      # QUOTED key: the tile's name contains a dot ("ultra-trainer.datalab");
      # an unquoted `a.b.c` assignment would create a NESTED tile instead.
      MODULES.services.homepage.services."ultra-trainer.datalab".icon = "tensorflow.png";
    })
    (mkIf (cfg.enable && (traefik.services ? "ultra-trainer.r4uai01")) {
      MODULES.services.homepage.services."ultra-trainer.r4uai01".icon = "tensorflow.png";
    })
    {
      # Every Traefik service gets a tile that links to it; the blocks above override the icon
      # (and href, where the landing page isn't the root) for the ones that need it.
      # (A module that wants one of these tiles GONE - e.g. omniroute.nix hiding its
      # subdomainAliases duplicates - merges `enabled = false` into the entry; the
      # render path below drops those. traefik.services values are plain backend
      # strings here, so the flag cannot ride this map itself.)
      MODULES.services.homepage.services =
        lib.mapAttrs (name: _: {
          href = lib.mkDefault (traefik.urlOf name);
          icon = lib.mkDefault "${traefik.urlOf name}/favicon.ico";
        })
        traefik.services;
    }
  ];
}
