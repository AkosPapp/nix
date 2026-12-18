# One hardened pg_hba for the whole fleet (PLAN.md §2.1), replacing nixpkgs' defaults of
# `local all all peer` + `host all all 127.0.0.1/32 md5`:
#
#   - "local all all peer" sounds safe but grants every OS user a lane: anyone whose uid has a
#     same-named DB role can walk in, and a service user added later can silently match a role
#     nobody meant to expose. Here every socket path is an explicit line; anything else must
#     present a scram-sha-256 password that exists for no default role.
#   - "md5" on the TCP lines is the retired HMAC-MD5 scheme; the fleet's TCP clients (MAS,
#     roundcube) already know plaintext passwords, so switching the method (and re-hashing the
#     role, which happens at their setup units) costs nothing and gets SCRAM both ways.
#
# Consumers declare their access:
#   socketPeerRoles  - same-named OS user and role over the unix socket (the default for
#                      firefly-iii, matrix-synapse);
#   identMaps        - a system user that is NOT named after the role (a container that runs as
#                      root but connects with its own role, like the old LiteLLM one, needs a map
#                      entry, still scoped to one database).
# A host that enables postgresql without this module keeps nixpkgs' loose defaults - the
# assertion below is there to make that a build error on hosts that have a database at all.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkMerge mkOption mkForce types;

  cfg = config.MODULES.services.postgres;
in {
  options.MODULES.services.postgres = {
    enable = mkEnableOption ''
      the fleet's hardened PostgreSQL host-based authentication (PLAN.md §2.1): explicit peer
      lines only on the unix socket, scram-sha-256 everywhere else, TCP restricted to loopback.
      Declare each service's access via socketPeerRoles / identMaps.
    '';

    socketPeerRoles = mkOption {
      type = types.listOf types.str;
      default = [];
      example = [
        "matrix-synapse"
        "firefly-iii"
      ];
      description = ''
        Database roles allowed to connect over the unix socket as the same-named OS user
        (peer authentication). Only meaningful when the app's system user and its role share
        a name, which is the convention this repo already follows.
      '';
    };

    identMaps = mkOption {
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            type = types.str;
            description = "Name of the ident map entry.";
          };
          systemUser = mkOption {
            type = types.str;
            description = "The OS uid that connects (e.g. root, for a container).";
          };
          database = mkOption {
            type = types.str;
            description = "The one database the map entry can reach.";
          };
          role = mkOption {
            type = types.str;
            description = "The database role it is mapped to.";
          };
        };
      });
      default = [];
      example = [
        {
          name = "litellm";
          systemUser = "root";
          database = "litellm";
          role = "litellm";
        }
      ];
      description = "System-user-to-role mappings, each still scoped to a single database.";
    };

    preloadLibraries = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["vchord.so"];
      description = ''
        shared_preload_libraries for this host's Postgres. Consumers declare their entry
        here (immich: vchord.so; corootIntegration adds pg_stat_statements) - the module
        owns the settings leaf and mkForce's it, because nixpkgs' immich module defines the
        same leaf with a plain list and two plain definitions of one option is an eval
        error. Declare preload HERE, not on services.postgresql.settings.
      '';
    };

    corootIntegration = {
      enable = mkEnableOption ''
        Coroot's Postgres integration on this host's server (PLAN §4): a login role with
        pg_monitor, pg_stat_statements in every database, and the preload entry - all
        provisioned by a oneshot as the postgres user. The password lives in the sops
        passwordSecret below. Where this host also runs the Coroot node agent,
        coroot.nix feeds role/port/password into the agent's --config-file (a sops-
        rendered /run config.yaml - the systemd agent dials server-side metrics ONLY
        from that file, not from Coroot's UI form, which only the k8s cluster-agent
        consumes); the hardened pg_hba's loopback scram-sha-256 lines already admit the
        role, nothing opens beyond loopback.
      '';

      port = mkOption {
        type = types.port;
        default = 5432;
        defaultText = lib.literalExpression "5432";
        description = "Port the node agent dials for the instrumentation scrape (its own cluster, over loopback).";
      };

      role = mkOption {
        type = types.strMatching "[a-z_][a-z0-9_]*";
        default = "coroot";
        description = ''
          Login role Coroot connects as. Also gets a same-named database: pq-style clients
          default dbname to the username, and without it that first connect fails outright.
          Interpolated into SQL, hence the charset type.
        '';
      };

      passwordSecret = mkOption {
        type = types.str;
        default = "coroot/postgres_password";
        description = "sops secret holding the role's password (installed 0400, owned by postgres).";
      };
    };

    consumers = mkOption {
      type = types.attrsOf (types.submodule (_: {
        options = {
          role = mkOption {
            type = types.strMatching "[a-z_][a-z0-9_]*";
            description = ''
              Login role to provision. The same-named database is created with this role
              as owner (pq clients default dbname to the username; scirius-style apps get
              their full CRUD from ownership, no extra grants). Interpolated into SQL,
              hence the charset type.
            '';
          };
          passwordSecret = mkOption {
            type = types.str;
            description = ''
              sops secret holding the role's password. Installed 0400 owned by postgres
              for this module's setup unit; the CONSUMER app reads the same key through
              its own secret/template declaration (scirius.nix's 0400-root env template).
            '';
          };
        };
      }));
      default = {};
      example = {
        scirius = {
          role = "scirius";
          passwordSecret = "scirius/db_password";
        };
      };
      description = ''
        Generic per-app database provisioning (the corootIntegration pattern minus the
        monitoring extensions): for each entry, an idempotent oneshot runs as the postgres
        OS user over the socket and ensures role + LOGIN + scram password + a database of
        the same name owned by that role. Consumers that reach the cluster over the loopback
        scram TCP lines (containers on the host network) declare themselves here instead of
        restating coroot's heredoc; apps whose OS user and role share a name still use
        socketPeerRoles and need no password at all.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = config.services.postgresql.enable;
        message = ''
          MODULES.services.postgres.enable is set but services.postgresql.enable is not -
          the hardened pg_hba has no server to install it into.
        '';
      }
      {
        assertion = (builtins.length (builtins.catAttrs "name" cfg.identMaps)) == (lib.length (lib.unique (builtins.catAttrs "name" cfg.identMaps)));
        message = "MODULES.services.postgres.identMaps contains duplicate map names.";
      }
    ];

    services.postgresql.identMap =
      lib.concatMapStrings (m: ''
        ${m.name} ${m.systemUser} ${m.role}
      '')
      cfg.identMaps;

    # mkForce: the point is to replace nixpkgs' trailing defaults, which arrive via mkAfter and
    # would otherwise sit below and still match first-few users (postgres's own map line is
    # re-added verbatim; identMap's default "postgres postgres postgres" line stays via mkAfter).
    services.postgresql.authentication = mkForce (
      lib.concatStringsSep "" (
        [
          ''
            # Generated by MODULES.services.postgres - see modules/services/postgresql.nix.
            local   all       postgres            peer map=postgres
          ''
        ]
        ++ map (r: "local   ${r}  ${r}  peer\n") cfg.socketPeerRoles
        ++ map (m: "local   ${m.database}  ${m.role}  peer map=${m.name}\n") cfg.identMaps
        ++ [
          ''
            local   all       all                 scram-sha-256
            host    all       all     127.0.0.1/32  scram-sha-256
            host    all       all     ::1/128       scram-sha-256
          ''
        ]
      )
    );

    # Skipped when the host declares nothing, so hosts without a preload need keep
    # whatever nixpkgs wires by default (mkForce rationale: preloadLibraries' description).
    services.postgresql.settings.shared_preload_libraries = mkIf (cfg.preloadLibraries != []) (
      mkForce (
        lib.unique
        (cfg.preloadLibraries ++ lib.optionals cfg.corootIntegration.enable ["pg_stat_statements"])
      )
    );

    # Coroot's documented companion to the instrumentation: without track_io_timing the
    # per-query blk_read/write time in pg_stat_statements is always zero and Coroot shows
    # a reminder on the Postgres page. Docs: negligible overhead with a fast clocksource.
    services.postgresql.settings.track_io_timing = mkIf cfg.corootIntegration.enable true;

    # ---- Coroot Postgres integration (option description above) ------------------------------
    # The unit runs as the postgres OS user, so the hardened pg_hba's first line
    # (`local all postgres peer map=postgres`) admits it over the socket - no extra rule,
    # and the role it creates can only ever reach the cluster through the loopback scram
    # lines like every other TCP client. Idempotent (IF NOT EXISTS / ALTER / GRANT), so a
    # re-run after rotating the sops password is the whole story:
    #   systemctl restart coroot-postgres-setup
    # hp/akos01 2026-10-27: Coroot's RCA kept showing "It seems this app is a Postgres
    # database... Configure integration" for every app touching 5432 because nothing was
    # provisioned anywhere in the fleet.
    #
    # sops.secrets / systemd.services below are written ONCE each as a subtree: nixpkgs'
    # "attribute already defined" trap fires when a file mixes a leaf definition
    # (`sops.secrets.X = ...`) with a whole-subtree one (`sops.secrets = ...`), so the
    # coroot and generic-consumers provisioning blocks share one definition apiece here
    # (fleet 2026-12-17: the collision cost the whole fleet an eval).
    sops.secrets = mkMerge [
      (mkIf cfg.corootIntegration.enable {
        ${cfg.corootIntegration.passwordSecret} = {
          owner = "postgres";
          mode = "0400";
        };
      })
      (lib.mapAttrs' (
          n: c:
            lib.nameValuePair c.passwordSecret {
              owner = "postgres";
              mode = "0400";
            }
        )
        cfg.consumers)
    ];

    systemd.services = mkMerge [
      (
        mkIf cfg.corootIntegration.enable
        {
          coroot-postgres-setup = {
            description = "Provision Coroot's Postgres monitoring role and pg_stat_statements";
            after = ["postgresql.service"];
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              Type = "oneshot";
              User = "postgres";
              RemainAfterExit = true;
              ExecStart = pkgs.writeShellScript "coroot-postgres-setup" ''
                set -euo pipefail
                psql=${config.services.postgresql.package}/bin/psql
                # Quoted heredoc: the shell must not eat $$ (psql-side DO block) or :'pw'
                # (psql variable, carries the password WITHOUT it ever touching argv).
                "$psql" -v ON_ERROR_STOP=1 -v pw="$(< ${config.sops.secrets.${cfg.corootIntegration.passwordSecret}.path})" <<'SQL'
                DO $$ BEGIN
                  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${cfg.corootIntegration.role}') THEN
                    CREATE ROLE ${cfg.corootIntegration.role} LOGIN;
                  ELSE
                    ALTER ROLE ${cfg.corootIntegration.role} LOGIN;
                  END IF;
                END $$;
                ALTER ROLE ${cfg.corootIntegration.role} PASSWORD :'pw';
                GRANT pg_monitor TO ${cfg.corootIntegration.role};
                SELECT 'CREATE DATABASE ${cfg.corootIntegration.role} OWNER ${cfg.corootIntegration.role}'
                WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${cfg.corootIntegration.role}')\gexec
                SQL
                # pg_stat_statements is per-database; Coroot may connect to any of them, and
                # template1 included means freshly created DBs arrive statement-ready.
                for db in $("$psql" -Atc "SELECT datname FROM pg_database WHERE datallowconn AND datname <> 'template0'"); do
                  "$psql" -d "$db" -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements" >/dev/null
                done
              '';
            };
          };
        }
      )

      # ---- generic per-app consumers (option description above) -------------------------
      # Same doctrine as coroot-postgres-setup: idempotent statements, password via a psql
      # variable from the sops file - never argv - so rotating the sops value +
      # `systemctl restart <name>-postgres-setup` is the whole story. The role's TCP path
      # stays the loopback scram lines; nothing opens here.
      (
        lib.mapAttrs' (
          n: c:
            lib.nameValuePair "${n}-postgres-setup" {
              description = "Provision Postgres role and database for ${n}";
              after = ["postgresql.service"];
              wantedBy = ["multi-user.target"];
              serviceConfig = {
                Type = "oneshot";
                User = "postgres";
                RemainAfterExit = true;
                ExecStart = pkgs.writeShellScript "${n}-postgres-setup" ''
                  set -euo pipefail
                  psql=${config.services.postgresql.package}/bin/psql
                  "$psql" -v ON_ERROR_STOP=1 -v pw="$(< ${config.sops.secrets.${c.passwordSecret}.path})" <<'SQL'
                  DO $$ BEGIN
                    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${c.role}') THEN
                      CREATE ROLE ${c.role} LOGIN;
                    ELSE
                      ALTER ROLE ${c.role} LOGIN;
                    END IF;
                  END $$;
                  ALTER ROLE ${c.role} PASSWORD :'pw';
                  SELECT 'CREATE DATABASE ${n} OWNER ${c.role}'
                  WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${n}')\gexec
                  ALTER DATABASE ${n} OWNER TO ${c.role};
                  SQL
                '';
              };
            }
        )
        cfg.consumers
      )
    ];
  };
}
