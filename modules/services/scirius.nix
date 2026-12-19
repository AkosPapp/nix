# Stamus Scirius CE - the ruleset-management web UI for the fleet's NATIVE Suricata on hp
# (modules/security/service-graph.nix owns the engine; this module deliberately does NOT
# take it over). One digest-pinned official image (ghcr.io/stamusnetworks/scirius, python
# 3.11, linux/amd64) in a docker container like coroot-clickhouse/omniroute, talking to
# three host locals - postgres (its DB), rabbitmq (celery broker), and nothing else: the
# UI itself rides nginx (loopback vhost) behind Traefik, so scirius.<host> gets the
# fleet's usual tailnet DNS + step-ca cert for free.
#
# Why no engine takeover: SURICATA_UNIX_SOCKET defaults to OFF (MODULES.services.scirius.
# suricataSocket = null). Upstream's local_settings.py gives the setting a non-null default
# anyway (/var/run/suricata.socket) and create_db always registers a "Suricata" member, so
# the UI shows a red sensor entry until a host sets the option - that is the honest state:
# scirius manages RULES FILES here (/var/lib/scirius/rules -> the container's /rules), and
# whoever feeds hp's native suricata its rules keeps doing that. Flipping suricataSocket
# makes the container's suri_reloader push live reloads to that socket - from that moment
# the ENGINE CONFIG IS SCIRIUS-OWNED and the service-graph suricata unit stops being the
# sole owner. Off until the owner decides (RUNBOOK: set the option, point hp's suricata at
# the rules dir, verify reloads arrive over the socket).
#
# sops keys (sops/secrets.yaml, one file fleet-wide):
#   scirius/secret_key      Django SECRET_KEY (docker local_settings.py reads the env).
#   scirius/admin_password  DJANGO_SUPERUSER_PASSWORD - the UI login. Consumed at FIRST
#                           boot (the image's create_db runs once, gated on
#                           /data/scirius.data) and, since 2026-12-18, again by the shim
#                           if a half-finished first boot left that marker without the
#                           user (see sciriusStart); rotate afterwards via the UI or
#                           `manage.py changepassword` in the container, NOT by re-editing
#                           sops - the shim only creates a MISSING user, never resets a
#                           password.
#   scirius/db_password     role password for the `scirius` database; declared here AND
#                           through MODULES.services.postgres.consumers (owner postgres) -
#                           same key file, two readers (sops-nix merges the declarations).
#   Install:  sops --set '["scirius"]["secret_key"] "<rand>"' sops/secrets.yaml   (etc.)
#
# RabbitMQ is module-internal (services.rabbitmq.enable rides this flip): the image's
# celery broker URL is HARDCODED in local_settings.py to
#   amqp://guest:guest@rabbitmq:5672//
# so (a) a broker must answer the hostname `rabbitmq` -> --add-host rabbitmq:127.0.0.1,
# (b) it must listen on PORTS.rabbitmq = 5672 (the module pins services.rabbitmq.port from
# the registry; moving the number without moving the image's URL only breaks celery), and
# (c) guest/guest is exactly right here: nixpkgs' module binds 127.0.0.1 by default and
# rabbitmq itself refuses guest from any non-loopback peer, so there is no credential to
# manage. The management plugin stays off (no 15672 listener, no PORTS entry).
#
# Loopback doctrine: every hop - Traefik -> nginx(:8156) -> gunicorn(:8157, bind rewritten
# below, docker --add-host rabbitmq:127.0.0.1) -> postgres/rabbitmq(:127.0.0.1) - is
# loopback, so no SERVICE_GRAPH edge is declared (verified in the renderer: the lo tap is
# bpf-scoped to Traefik's PUBLIC entry-point ports and the SURICATA edge rules only see
# tailnet flows; a docker host-network container binds no tailnet listener). Nothing adds
# a firewall rule. The image's own healthcheck (curl 127.0.0.1:8000) is disabled via
# --no-healthcheck because the entrypoint shim moves gunicorn off :8000 - docker would
# report a healthy server as unhealthy.
#
# Statics: STATIC_AUTHENTICATED stays 0 (the image default) and the host nginx serves
# /static/ from the shared collectstatic volume; there is deliberately NO /protected-static/
# location here - setting the flag to 1 without re-adding an internal location 404s every
# asset behind an unresolvable X-Accel-Redirect.
#
# The entrypoint shim (see sciriusStart below) exists because upstream hardcodes BOTH the
# bind (-b 0.0.0.0:8000 - a host-network container would sit on every tailnet interface,
# unprotected by Django's own protections and invisible to nginx) and the worker count
# (-w 2*nproc+1 = 17 fat Django workers on hp's 8 cores, ~2-3G idle for a single-admin UI).
# The shim patches exactly those tokens out of the image's own script at container start,
# so all of create_db/migrate_db/suri_reloader logic stays upstream-owned - with ONE
# additive exception: a post-create_db check that re-runs createsuperuser if a half-done
# first boot left /data/scirius.data behind without the admin user (see sciriusStart).
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption mkForce types;

  cfg = config.MODULES.services.scirius;

  dataDir = "/var/lib/scirius";

  # The whole env the container needs: SECRET_KEY + superuser password + DB credentials
  # through ONE root-only sops template (the unit's --env-file is read by dockerd at run
  # time, so nothing lands in the store or argv), everything non-secret in `environment`.
  envTemplate = "scirius.env";

  # Upstream's start-scirius.sh verbatim-except-two-tokens, rewritten at container start:
  #   1. bind 0.0.0.0:8000 -> 127.0.0.1:$SCIRIUS_BIND (header: why), and
  #   2. -w $(nproc*2+1)   -> -w $SCIRIUS_WORKERS (the shim runs inside the image's bash,
  #      so those two shell refs expand at CONTAINER time from the unit's env - the store
  #      copy of this script stays host-portable, no secret, bind-mounted :ro).
  # The `exit 65` guard makes a future upstream rewrite of that gunicorn line a loud
  # container failure instead of a silently-exposed :8000.
  sciriusStart = pkgs.writeShellScript "scirius-start" ''
    set -eu
    src=/opt/scirius/docker/scirius/bin/start-scirius.sh
    dst=/tmp/start-scirius-loopback.sh
    # The upstream gunicorn argv is
    #   gunicorn -w $(($(nproc --all) * 2 + 1)) -t 120 -b 0.0.0.0:8000 scirius.wsgi
    # Match the span between `-w ` and the literal bind: robust against the arithmetic
    # substitution's exact shape, and anchored on `gunicorn -w ` so the DEBUG branch's
    # `runserver 0.0.0.0:8000` (no `-b`) is never touched.
    sed -E \
      -e 's~gunicorn -w .* -b 0\.0\.0\.0:8000~gunicorn -w ''${SCIRIUS_WORKERS} -t 120 -b 127.0.0.1:''${SCIRIUS_BIND}~' \
      "$src" > "$dst"
    grep -q -- "-b 127.0.0.1:" "$dst" || {
      echo "scirius-start: upstream gunicorn line changed; bind/worker patch is stale." >&2
      exit 65
    }
    # Idempotent superuser bootstrap (review 2026-12-18 item 6). Upstream's create_db
    # runs only while /data/scirius.data is absent and touches that marker LAST - but
    # start-scirius.sh has no `set -e` (verified at the pinned digest's source,
    # upstream rev 6eb9ae10 2024-12-07): if its inline create_superuser line fails
    # transiently (DB not yet dial-able) the marker is still written and the UI is
    # loginless forever, because the else-branch only ever runs migrate_db. So when the
    # marker exists (schema present) but the bootstrap user does not, re-run
    # createsuperuser --noinput before the server starts, gated on the same
    # DJANGO_SUPERUSER_* env the image's own create_db uses. An inconclusive check
    # (unreachable DB at container start) stays non-fatal on purpose: Restart=always
    # re-runs this shim at the next start, and blocking here would loop the container
    # against a postgres that simply needs a few more seconds.
    if [ -e /data/scirius.data ] \
      && [ -n "''${DJANGO_SUPERUSER_USERNAME:-}" ] \
      && [ -n "''${DJANGO_SUPERUSER_EMAIL:-}" ] \
      && [ -n "''${DJANGO_SUPERUSER_PASSWORD:-}" ]; then
      have="$(
        cd /opt/scirius \
          && python manage.py shell -c 'import os; from django.contrib.auth.models import User; print(User.objects.filter(username=os.environ["DJANGO_SUPERUSER_USERNAME"]).exists())' 2>/dev/null \
          | tail -n 1 || true
      )"
      if [ "$have" = "False" ]; then
        echo "scirius-start: /data/scirius.data exists but user ''${DJANGO_SUPERUSER_USERNAME} does not; running createsuperuser --noinput." >&2
        (cd /opt/scirius && python manage.py createsuperuser --noinput) >&2
      elif [ "$have" != "True" ]; then
        echo "scirius-start: superuser bootstrap check inconclusive (DB unreachable?); deferring to the upstream path." >&2
      fi
    fi
    exec bash "$dst" "$@"
  '';
in {
  options.MODULES.services.scirius = {
    enable = mkEnableOption ''
      Stamus Scirius CE next to this host's native Suricata: a digest-pinned container
      (ruleset management UI), a module-internal loopback RabbitMQ (the image's hardcoded
      celery broker), a `scirius` database on the host's own postgres cluster, and an
      nginx loopback vhost published as https://scirius.<host> through Traefik. The
      Suricata engine is NOT taken over unless suricataSocket is set (module header).
    '';

    image = mkOption {
      type = types.str;
      default = "ghcr.io/stamusnetworks/scirius@sha256:1126961127a7020617dfaa9cb95ee8626e6d7f099c71c11ee9575aceec8f07f5";
      description = ''
        Scirius CE image, digest-pinned (tag `master` @ 2024-12-09, linux/amd64 - the same
        pin discipline as omniroute/joplin; bump by resolving a fresh `docker manifest
        inspect ghcr.io/stamusnetworks/scirius:master`, and expect create_db/migrate to run
        against the existing /data on first boot of the new digest).
      '';
    };

    gunicornWorkers = mkOption {
      type = types.ints.positive;
      default = 3;
      description = ''
        gunicorn worker count. Upstream computes 2*nproc+1 on the host's core count
        (hp: 17 workers, ~2-3G idle for what is a single-admin rules UI); the shim
        substitutes this value instead. Sized so the LIMITS.scirius wall is
        workers*~350M + headroom, not core-count arithmetic.
      '';
    };

    suricataSocket = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/run/suricata/suricata-command.socket";
      description = ''
        Path of a live Suricata control socket to hand scirius (readwrite bind mount, same
        path inside the container, plus the SURICATA_UNIX_SOCKET env). Null (default)
        leaves hp's native engine under the service-graph suricata unit's sole ownership -
        the UI then shows its stock "sensor not reloadable" state. Setting this makes the
        container's suri_reloader push ruleset reloads to that socket, i.e. THE ENGINE
        CONFIG BECOMES SCIRIUS-OWNED from that point: read the module header first.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = config.services.postgresql.enable;
        message = ''
          MODULES.services.scirius reuses the host's postgres cluster over the hardened
          loopback scram lines - enable services.postgresql on this host (scirius.nix
          does not bring a database server).
        '';
      }
    ];

    # ---- broker + database ---------------------------------------------------------------
    services.rabbitmq = {
      enable = true;
      # 127.0.0.1 is nixpkgs' default listenAddress; the port is pinned from the registry
      # because the image's broker URL hardcodes 5672 (module header). Management plugin
      # stays off: 15672 would be another loopback port nobody dials.
      port = config.PORTS.rabbitmq;
      # RabbitMQ 4.x denies the deprecated AMQP 0.9.1 feature flags by default, and
      # kombu (the pinned image's celery client, unchanged since the image was built)
      # still declares celery's queues with them - the worker died on
      # queue.declare/internal_error "transient_nonexcl_queues" the moment rabbit
      # actually answered (hp 2026-12-19). The two flags celery trips, permitted
      # explicitly rather than via rabbitmq's blanket "permit all" escape hatch.
      configItems = {
        "deprecated_features.permit.transient_nonexcl_queues" = "true";
        "deprecated_features.permit.consumer_cancel_notify" = "true";
      };
    };

    # rabbitmq.nix pulls in socket-activated epmd, whose default ListenStream [::]:4369
    # trips nixpkgs' own assertion on IPv6-disabled hosts (hp is one: audit-era hardening).
    # Loopback is the only correct answer anyway - a single-node rabbit on the same box is
    # epmd's only client here. BOTH loopbacks: tailscale's MagicDNS hosts line maps the
    # bare hostname to 127.0.0.2 (`127.0.0.2 hp... hp`, measured in the generation's own
    # /etc/hosts on hp 2026-12-19), and rabbit's prelaunch queries
    # erl_epmd:names(hostname()) - which dials the RESOLVED hostname (127.0.0.2), an
    # address ERL_EPMD_ADDRESS cannot influence (measured attempt-3 2026-12-19 01:47:
    # env var + eager epmd both in, still "epmd error for host hp: address"). Listening
    # only on 127.0.0.1 refused exactly that dial and failed hp's whole deploy
    # (rabbitmq BOOT FAILED -> scirius/scirius-celery dependency-failed -> rollback).
    services.epmd.listenStream = [
      "127.0.0.1:${toString config.PORTS.epmd}"
      "127.0.0.2:${toString config.PORTS.epmd}"
    ];
    # ERL_EPMD_ADDRESS covers the emulator's own registration leg (address()-based),
    # the 127.0.0.2 socket the prelaunch names() query - the pair covers both epmd
    # dial styles; the ejabberd/akkoma/plausible env is nixpkgs' own pattern.
    systemd.services.rabbitmq.environment.ERL_EPMD_ADDRESS = "127.0.0.1";
    # ...and nixpkgs only wires Wants=epmd.SOCKET: the first epmd query activates
    # epmd.service, whose ~15s BEAM boot outlives rabbit's query timeout - the
    # 01:33 re-deploy proved it (epmd.service "Started" one second AFTER rabbit's
    # BOOT FAILED). Wants/After the SERVICE makes systemd boot epmd to its
    # ready-notify before rabbit's first dial; the socket stays for anything
    # else on the box (ejabberd-style re-activation later).
    systemd.services.rabbitmq = {
      after = ["epmd.service"];
      wants = ["epmd.service"];
    };

    # scirius role + scirius db on the host cluster, provisioned by postgresql.nix's
    # generic consumer hook (idempotent oneshot, scram password from sops).
    MODULES.services.postgres.enable = true;
    MODULES.services.postgres.consumers.scirius = {
      role = "scirius";
      passwordSecret = "scirius/db_password";
    };

    # ---- secrets ---------------------------------------------------------------------------
    sops.secrets."scirius/secret_key" = {};
    sops.secrets."scirius/admin_password" = {};
    # scirius/db_password is declared by the postgres consumers hook below (0400, owned
    # postgres, for the setup unit); the container never reads the raw file - it gets the
    # value through the template's placeholder expansion.

    # config.sops.placeholder.X interpolates to sops-nix's placeholder TOKEN at eval time
    # (the coroot-enterprise.env precedent); sops expands the token at activation. The
    # rendered env file is store-adjacent (/run), never the Nix store: no secret in a drv.
    sops.templates.${envTemplate} = {
      mode = "0400";
      owner = "root";
      content = ''
        SECRET_KEY=${config.sops.placeholder."scirius/secret_key"}
        DJANGO_SUPERUSER_USERNAME=scirius-admin
        DJANGO_SUPERUSER_EMAIL=scirius@${config.networking.hostName}
        DJANGO_SUPERUSER_PASSWORD=${config.sops.placeholder."scirius/admin_password"}
        DATABASE_NAME=scirius
        DATABASE_USERNAME=scirius
        DATABASE_PASSWORD=${config.sops.placeholder."scirius/db_password"}
        # The image's settings default to an empty host (unix socket - a path the
        # container has no); 127.0.0.1 rides the hardened pg_hba's scram loopback line.
        DATABASE_HOST=127.0.0.1
        DATABASE_PORT=5432
      '';
      restartUnits = ["scirius.service" "scirius-celery.service"];
    };

    # ---- storage ---------------------------------------------------------------------------
    systemd.tmpfiles.rules = [
      # The container runs as root and owns every byte under these; nginx only READS the
      # statics tree, so it needs traversal on the parent (0755) and on the statics dir -
      # a 0700 parent would make the nginx user's alias a permanent 404. The rest stays
      # root-only (0700): /data holds the DB's secrets-adjacent state, /logs is app logs.
      "d ${dataDir} 0755 root root - -"
      "d ${dataDir}/data 0700 root root - -"
      "d ${dataDir}/rules 0700 root root - -"
      "d ${dataDir}/static 0755 root root - -"
      "d ${dataDir}/logs 0700 root root - -"
    ];

    # ---- container ------------------------------------------------------------------------
    virtualisation.docker.enable = true;
    virtualisation.oci-containers.backend = "docker";

    virtualisation.oci-containers.containers.scirius = {
      inherit (cfg) image;
      serviceName = "scirius";
      # sh <path>, NOT path-as-entrypoint: writeShellScript's shebang names nix's bash
      # (/nix/store/...-bash/bin/bash), which exists only on hosts - inside the stamus
      # image the kernel's execve fails on the missing INTERPRETER and docker reports it
      # as "exec /opt/scirius-fleet/scirius-start: no such file or directory" (measured
      # hp 2026-12-19: 23 restarts of a container whose bind file provably existed on
      # the host). `sh file` ignores the shebang line (it is a comment to the reader);
      # the image's own /bin/sh runs the shim, whose final `exec bash` lands on the
      # image's bash as intended.
      entrypoint = "/bin/sh";
      cmd = ["/opt/scirius-fleet/scirius-start"];
      environment =
        {
          # The Traefik hostname (Host header arrives verbatim through nginx), plus the
          # loopback names; 127.0.0.1 is auto-appended by the image's settings.
          ALLOWED_HOSTS = "${config.MODULES.networking.traefik.hostOf "scirius"} localhost 127.0.0.1";
          DEBUG = "False";
          # Hunt pages: off with the core scope (no Elasticsearch/Kibana sidecars here).
          USE_ELASTICSEARCH = "False";
          USE_KIBANA = "False";
          # The two tokens the shim expands inside the container (see sciriusStart).
          SCIRIUS_BIND = toString config.PORTS.sciriusGunicorn;
          SCIRIUS_WORKERS = toString cfg.gunicornWorkers;
        }
        // lib.optionalAttrs (cfg.suricataSocket != null) {
          # Without this the image falls back to its /var/run/suricata.socket default -
          # a path the container has never seen (option description).
          SURICATA_UNIX_SOCKET = cfg.suricataSocket;
        };
      environmentFiles = [config.sops.templates.${envTemplate}.path];
      volumes =
        [
          "${sciriusStart}:/opt/scirius-fleet/scirius-start:ro"
          "${dataDir}/data:/data"
          "${dataDir}/rules:/rules"
          "${dataDir}/static:/static"
          "${dataDir}/logs:/logs"
        ]
        # Same-path mount: the host engine's socket must be dial-able at the exact
        # SURICATA_UNIX_SOCKET value (option description; module header for the ownership
        # consequence).
        ++ lib.optionals (cfg.suricataSocket != null) [
          "${cfg.suricataSocket}:${cfg.suricataSocket}"
        ];
      extraOptions = [
        # Host networking like omniroute/coroot-clickhouse/joplin: no port publishing, and
        # the shim binds gunicorn to 127.0.0.1 only (module header).
        "--network=host"
        # The hardcoded celery broker URL's hostname must resolve; loopback rabbitmq.
        "--add-host=rabbitmq:127.0.0.1"
        # The image's HEALTHCHECK curls :8000, which the shim has just vacated.
        "--no-healthcheck"
        "--log-driver=json-file"
        "--log-opt=max-size=10m"
        "--log-opt=max-file=3"
      ];
    };

    # The app server only listens on loopback AFTER the shim patch; ordering keeps the
    # first create_db from racing the two locals it needs (both units start early anyway,
    # but a raced first boot poisons /data with a half-built DB - the -e guard in
    # create_db then never re-runs).
    systemd.services.scirius = {
      after = ["rabbitmq.service" "postgresql.service" "scirius-postgres-setup.service"];
      requires = ["rabbitmq.service" "postgresql.service" "scirius-postgres-setup.service"];
      serviceConfig = {
        # Same 2026-11-20 omniroute incident lesson (limits.nix header): a docker-run
        # container that gets OOM-killed exits 0 after --rm self-deletes, so the stock
        # on-failure restarts nothing. mkForce over oci-containers' own value.
        Restart = mkForce "always";
        RestartSec = "10s";
      };
    };

    # Celery worker: scirius enqueues the slow ruleset work (source updates, pcap-based
    # jobs) onto the rabbitmq by its hardcoded URL; without a worker those tasks just
    # pile up unseen. Same image, same env - the entrypoint is overridden upstream-style
    # to the celery CLI.
    virtualisation.oci-containers.containers.scirius-celery = {
      inherit (cfg) image;
      serviceName = "scirius-celery";
      entrypoint = "celery";
      cmd = [
        "-A"
        "suricata"
        "worker"
        "--loglevel=info"
        # Two threads per worker process is plenty for a personal NDR box; keeps the
        # pair inside the LIMITS rows (limits.nix).
        "--concurrency=2"
      ];
      environment = {
        ALLOWED_HOSTS = "localhost 127.0.0.1";
        DEBUG = "False";
        USE_ELASTICSEARCH = "False";
        USE_KIBANA = "False";
      };
      environmentFiles = [config.sops.templates.${envTemplate}.path];
      # Same statics/data/rules trees: worker-side code reads settings from the DB and
      # writes generated rulesets for the UI to serve.
      volumes = [
        "${dataDir}/data:/data"
        "${dataDir}/rules:/rules"
        "${dataDir}/logs:/logs"
      ];
      extraOptions = [
        # The image bakes NO WORKDIR (verified: Config.WorkingDir empty, /), so the
        # default cwd is / and `-A suricata` cannot import the app ("Module
        # 'suricata' has no attribute 'celery'", hp 2026-12-19). The apps live in
        # /opt/scirius (the image's own start-scirius.sh cds there); -w is what
        # makes celery find them.
        "-w"
        "/opt/scirius"
        "--network=host"
        "--add-host=rabbitmq:127.0.0.1"
        "--log-driver=json-file"
        "--log-opt=max-size=10m"
        "--log-opt=max-file=3"
      ];
    };

    systemd.services.scirius-celery = {
      after = ["scirius.service" "rabbitmq.service"];
      requires = ["scirius.service" "rabbitmq.service"];
      serviceConfig = {
        Restart = mkForce "always";
        RestartSec = "10s";
      };
    };

    # ---- web front ----------------------------------------------------------------------
    services.nginx.enable = true;
    services.nginx.virtualHosts."scirius.internal" = {
      # Sole (and so default) vhost on its own loopback listener; Traefik's Host header
      # never needs to match it - only 127.0.0.1:PORTS.scirius talks here (same shape as
      # bootstrap-installers.nix).
      listen = [
        {
          addr = "127.0.0.1";
          port = config.PORTS.scirius;
        }
      ];
      locations = {
        # collectstatic output, shared with the container (tmpfiles keeps it o+rx).
        "/static/" = {
          alias = "${dataDir}/static/";
          extraConfig = ''
            expires 30d;
            access_log off;
          '';
        };
        # Full location bodies are written here on purpose: nixpkgs' proxy_pass option
        # would also inject `X-Forwarded-Proto $scheme` = http (nginx terminates nothing)
        # and Django would then treat the admin as insecure. Host forwarding follows
        # matrix.nix's convention ($host - the fleet's nginx linter rejects $http_host as
        # host-spoofable): Django reads the host from X-Forwarded-Host, which Traefik
        # sets to the original scirius.hp (settings.py USE_X_FORWARDED_HOST = True,
        # verified upstream 2026-12-17), so the normalized $host cannot break the
        # ALLOWED_HOSTS check on the way in.
        "/" = {
          extraConfig = ''
            client_max_body_size 100M;
            proxy_pass http://127.0.0.1:${toString config.PORTS.sciriusGunicorn};
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto https;
          '';
        };
      };
    };

    MODULES.networking.traefik.enable = true;
    MODULES.networking.traefik.services.scirius = "127.0.0.1:${toString config.PORTS.scirius}";
  };
}
