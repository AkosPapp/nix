# omp AS the Hermes user: the owner's ask 2026-12-12 ("make omp in the hermes
# environment have access to all of hermes skills and tools, I want to be able to
# use omp instead of the hermes cli and have it work basically the same way").
#
# What "the hermes environment" concretely is on hp, and how each part reaches
# omp (no copies - Rule 2: every fact below is READ from the module that owns it):
#
#   models + keys      the fleet catalogue (/etc/omp/models.yml + the config.yml
#                      overlay: gateway-pinned model, medium effort, retry)
#                      RENDERED into the hermes HOME - not symlinked, because
#                      the omniroute provider must dial LOOPBACK there (the jail
#                      paragraph below; render-config.py's header has the
#                      proofs) - plus mnemopi injected so the account gets
#                      the same memory SETUP as the laptop profile (a per-HOME
#                      store: same brain-shape, not the same memories). The
#                      shared models.yml spells apiKey as a `!cat <sops mount>`
#                      command value (omp.nix, 2026-12-16); the hermes uid cannot
#                      read the sops mount, so the renderer rewrites those entries
#                      back to env-var NAMES and a root-side refresh unit writes
#                      the names + values into a 0600
#                      keys.env under the hermes HOME (audit #7 doctrine: the
#                      minted key files are 0600 root, so only root reads them;
#                      the hermes uid gets its own copy of ITS identity -
#                      hermes.apiKeyFile, the same credential the gateway's .env
#                      refresh installs, so CLI and omp share ONE revocable
#                      gateway identity).
#   MCP servers        translated at refresh time FROM Hermes' live config.yaml
#                      mcp_servers into omp's mcp.json dialect (documents,
#                      matrix-reader, vault-search, playwright, coroot, whatever a
#                      host adds later). Placeholder credentials in headers
#                      ("''${COROOT_MCP_API_KEY}") resolve root-side from the same
#                      sops mounts the hermes units get - omp sends header values
#                      VERBATIM, no env indirection (measured 2026-11-15). A new
#                      hermes MCP server becomes an omp one on the next switch or
#                      config.yaml touch, with NO change to this module.
#   skills             ~/.omp/agent/skills (omp's native user-skills root, verified
#                      on omp 18.18.9) gets symlinks of EVERY SKILL.md pack the
#                      Hermes side sees, category dirs flattened (email/himalaya ->
#                      himalaya): /etc/agent-skills (documents/pdf/docx/xlsx/md2pdf),
#                      /etc/hermes-skills (+ desktop), and $HERMES_HOME/skills -
#                      the runtime skills Hermes authored (matrix-digest,
#                      research/coroot-alert-triage, note-taking/obsidian, herdr,
#                      ...). Fleet-curated packs win name collisions; Hermes'
#                      .archive tombstones are skipped.
#   tools              zero work: the agent tool set (jq/tesseract/ffmpeg/poppler/
#                      office CLI family/X11 apps) is environment.systemPackages
#                      already; an interactive hermes login has them on PATH (the
#                      gateway's closed sandbox PATH is the units' problem, not
#                      the shell's).
#   network            the login shell runs as the hermes uid, so it rides the
#                      hermes-egress jail: loopback 53/8102/8096/8112/8153/8155 +
#                      the pinned coroot peer are RETURNed by their owning
#                      modules, public internet falls through. NO tailnet
#                      widening anywhere - and none needed: since 2026-12-22 the
#                      gateway is dialed as the canonical PUBLIC clientBaseUrl
#                      (Cloudflare edge, jail fall-through). SearXNG stays
#                      rendered onto loopback - its tailnet name resolves to
#                      this box's own 100.64/10 address, which the jail
#                      correctly refuses; the same process listens on
#                      PORTS.searx on loopback, the RETURN the jail DOES allow
#                      (this feed's only egress addition, a loopback RETURN).
#                      omp-as-hermes dials what hermes dials: loopback + public,
#                      nothing on the tailnet except coroot.
#
# Why a refresh unit and not LoadCredential: the access path is INTERACTIVE
# (ssh hermes@hp over MODULES.services.hermes-agent.sshAccess, or the herdr hub
# dialing the hermes machine row), not a unit's process - there is no
# $CREDENTIALS_DIRECTORY at exec time. Root re-stamps keys.env + mcp.json at
# activation and whenever Hermes' config.yaml churns (path unit, the
# hermes-gateway-api-egress-sync precedent), the same start-time-refresh answer
# hermes-agent.nix chose for .env.
#
# `hermes` itself stays installed and untouched - parity, not replacement: the
# gateway keeps serving Matrix/cron/Webapp while the owner drives omp against the
# same model, keys, memory, MCP surface and skill packs.
{
  config,
  lib,
  pkgs,
  pkgs-unstable,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;

  cfg = config.MODULES.services.hermesOmp;
  # The FORK's option set (stateDir/user/group/package/settings) - apiKeyFile
  # is OUR module's option, read from MODULES below, never from here.
  hermes = config.services.hermes-agent;
  ourHermes = config.MODULES.services.hermes-agent;

  hermesHome = "${hermes.stateDir}/.hermes";
  ompHome = "${hermes.stateDir}/.omp/agent";

  # The gateway key Hermes itself uses (the dotenv twin root refreshes into
  # $HERMES_HOME/.env; on a host without a minted key, the fleet sops secret the
  # omp module mounts anyway).
  keySource =
    if ourHermes.apiKeyFile != null
    then ourHermes.apiKeyFile
    else config.sops.secrets."omniroute_api_key".path;

  # Header-placeholder sources: present wherever their owning module declared
  # them; a missing secret means the server needs it and is skipped (see the
  # translator), never guessed.
  corootKeyPath = config.sops.secrets."coroot/agent_api_key".path or null;
  vaultTokenPath = config.sops.secrets."vault-search-token".path or null;

  refreshScript = pkgs.writeShellScript "hermes-omp-refresh" ''
    set -eu
    install -d -m 0700 -o ${hermes.user} -g ${hermes.group} ${ompHome} ${ompHome}/skills ${ompHome}/extensions

    # --- keys.env (0600 hermes): env names models.yml resolves + the memory key
    key_line="$(cat '${keySource}' 2>/dev/null || true)"
    futlab_line="$(cat ${config.sops.secrets.futurelab_api_key2.path} 2>/dev/null || true)"
    {
      [ -n "$key_line" ] && echo "OMPI_OMNIROUTE_API_KEY=''${key_line#OMNIROUTE_API_KEY=}"
      [ -n "$futlab_line" ] && echo "OMPI_FUTURELAB_API_KEY=''${futlab_line#FUTURELAB_API_KEY=}"
      [ -n "$key_line" ] && echo "MNEMOPI_EMBEDDING_API_KEY=''${key_line#OMNIROUTE_API_KEY=}"
      true
    } > ${ompHome}/keys.env.tmp
    chown ${hermes.user}:${hermes.group} ${ompHome}/keys.env.tmp
    chmod 0600 ${ompHome}/keys.env.tmp
    mv -f ${ompHome}/keys.env.tmp ${ompHome}/keys.env

    # --- keys/<provider> (0600 hermes): the RESTORE-proof spelling -----------
    # herdr-core's agent restore replays the resolved argv (bun cli.js
    # --restore) and BYPASSES this profile's wrapper, so an env-name apiKey
    # resolves EMPTY in restored sessions and the gateway answers
    # `401 Invalid API key (type=AUTH_002)` (owner report 2026-12-20; root's
    # catalogue got exactly this fix on 2026-12-16 - omp.nix's header). The
    # hermes uid cannot read root's /run/secrets mounts, so the `!cat` targets
    # are per-provider copies owned by hermes itself; keys.env stays for
    # interactive sessions and the mnemopi env name.
    install -d -m 0700 -o ${hermes.user} -g ${hermes.group} ${ompHome}/keys
    write_key() {
      [ -n "$2" ] || return 0
      printf "%s" "$2" > ${ompHome}/keys/$1.tmp
      chown ${hermes.user}:${hermes.group} ${ompHome}/keys/$1.tmp
      chmod 0600 ${ompHome}/keys/$1.tmp
      mv -f ${ompHome}/keys/$1.tmp ${ompHome}/keys/$1
    }
    [ -n "$key_line" ] && write_key omniroute "''${key_line#OMNIROUTE_API_KEY=}"
    [ -n "$futlab_line" ] && write_key futurelab "''${futlab_line#FUTURELAB_API_KEY=}"
    true

    # --- mcp.json: Hermes' LIVE config.yaml, translated to omp's dialect ------
    # Placeholder credentials resolve from the sops mounts root reads here (the
    # env vars carry the paths; absent = this host has no such feed).
    export VS_TOK_PATH=${lib.escapeShellArg (
      if vaultTokenPath != null
      then vaultTokenPath
      else ""
    )}
    export COROOT_KEY_PATH=${lib.escapeShellArg (
      if corootKeyPath != null
      then corootKeyPath
      else ""
    )}
    ${hermes.package.passthru.hermesVenv}/bin/python3 <<'PY' > ${ompHome}/mcp.json.tmp
    import json
    import os
    import re

    import yaml

    secrets = {}
    for env_name, key in (("VS_TOK_PATH", "VAULT_SEARCH_TOKEN"), ("COROOT_KEY_PATH", "COROOT_MCP_API_KEY")):
        path = os.environ.get(env_name, "")
        if path:
            try:
                with open(path) as f:
                    secrets[key] = f.read().strip()
            except OSError:
                pass  # secret not seeded on this host yet; a server needing it is skipped

    try:
        with open("${hermesHome}/config.yaml") as f:
            servers = (yaml.safe_load(f) or {}).get("mcp_servers") or {}
    except OSError:
        servers = {}

    out = {}
    for name, s in servers.items():
        if not isinstance(s, dict) or s.get("enabled") is False:
            continue
        # url FIRST: the fork's own config carries BOTH keys for
        # http-singleton servers (matrix-reader: a command shape the loader
        # ignores because url wins, and whose stdio env would name unit-only
        # /run/credentials paths). Matching the loader's precedence avoids
        # skipping a server whose working endpoint is right there.
        if s.get("url"):
            entry = {"type": "http", "url": str(s["url"])}
            headers = {}
            skip = False
            for k, v in (s.get("headers") or {}).items():
                v = str(v)
                for ref, val in secrets.items():
                    v = v.replace("''${" + ref + "}", val)
                if re.search(r"\$\{?[A-Z_]+\}?", v):
                    skip = True  # unresolved placeholder -> never ship a broken auth header
                headers[k] = v
            if skip:
                continue
            if headers:
                entry["headers"] = headers
        elif s.get("command"):
            env = {k: str(v) for k, v in (s.get("env") or {}).items()}
            # A stdio server whose env names $CREDENTIALS_DIRECTORY files CANNOT
            # run from a login shell - that dir belongs to the gateway unit and
            # is root-only; skip it honestly rather than launch it broken.
            if any("/run/credentials/" in v for v in env.values()):
                continue
            entry = {"type": "stdio", "command": str(s["command"]), "args": [str(a) for a in (s.get("args") or [])]}
            if env:
                entry["env"] = env
        else:
            continue
        if s.get("timeout"):
            entry["timeout"] = int(s["timeout"]) * 1000  # hermes: seconds; omp: ms
        out[name] = entry

    print(json.dumps({"mcpServers": out}, indent=1))
    PY
    chown ${hermes.user}:${hermes.group} ${ompHome}/mcp.json.tmp
    chmod 0600 ${ompHome}/mcp.json.tmp
    mv -f ${ompHome}/mcp.json.tmp ${ompHome}/mcp.json

    # --- models.yml + config.yml: RENDERED, not symlinked --------------------
    # The shared files cannot be symlinks: the shared config.yml carries no
    # mnemopi block on hp (omnirouteMemory is enabled per-profile), so the
    # renderer injects it. The gateway URL no longer needs a jail rewrite -
    # since 2026-12-22 the catalogue spells it as the canonical public
    # clientBaseUrl (Cloudflare edge; the publicDefault=allow jail falls
    # through to ACCEPT, same as futurelab always did), and the renderer just
    # stamps the same canonical URL so a stale pre-2026-12-22 shared file
    # still lands on the failover-following endpoint. (The old loopback
    # rewrite existed only because omniroute.hp resolved to this box's own
    # tailnet IP, which the jail REJECTs; see the script's header.)
    # Store inputs make fleet settings changes trigger this renderer on switch.
    ${hermes.package.passthru.hermesVenv}/bin/python3 ${./hermes-omp/render-config.py} \
      ${config.environment.etc."omp/models.yml".source} ${config.environment.etc."omp/config.yml".source} \
      ${ompHome}/models.yml.tmp ${ompHome}/config.yml.tmp \
      "${config.MODULES.services.omniroute.clientBaseUrl}" "${cfg.embeddingModel}" \
      ${lib.escapeShellArg (
      if config.MODULES.services.searx.enable or false
      then "http://127.0.0.1:${toString config.PORTS.searx}"
      else ""
    )} ${ompHome}/keys
    chown ${hermes.user}:${hermes.group} ${ompHome}/models.yml.tmp ${ompHome}/config.yml.tmp
    chmod 0644 ${ompHome}/models.yml.tmp ${ompHome}/config.yml.tmp
    mv -f ${ompHome}/models.yml.tmp ${ompHome}/models.yml
    mv -f ${ompHome}/config.yml.tmp ${ompHome}/config.yml

    # --- extensions (the fleet-managed twins, symlinked like omp.nix's L+) ---
    ln -sfn /etc/omp/extensions/codex-quota-gate.ts ${ompHome}/extensions/codex-quota-gate.ts
    ln -sfn /etc/omp/extensions/cooldown-watch.ts ${ompHome}/extensions/cooldown-watch.ts

    # --- skills: EVERY pack Hermes sees, into omp's native skills root -------
    # Hermes organizes its runtime packs in CATEGORY dirs (email/himalaya,
    # research/coroot-alert-triage, note-taking/obsidian, ... - the ones the
    # owner's usage stats show heaviest); a top-level glob misses them all
    # (flagged by the 2026-12-12 parity audit: 15/80 linked). Find every SKILL.md
    # leaf (top-level packs sit at depth 2, category packs at 3; deeper nesting
    # is not Hermes' layout), FLATTEN by leaf name, FIRST source wins so the
    # nix-curated fleet docx/pdf/xlsx keep priority over the bundled runtime
    # twins; prune Hermes' .archive tombstones. The links are rebuilt whole on
    # every refresh: models.yml was just re-rendered above, so every existing
    # symlink is older than it - one `! -newer` sweep deletes the lot, and the
    # loop relinks from scratch. Fresh packs (created minutes ago, like
    # akos-fitness-calendar was during the audit) arrive, removed ones vanish.
    find ${ompHome}/skills -maxdepth 1 -type l ! -newer ${ompHome}/models.yml -delete 2>/dev/null || true
    for src in /etc/agent-skills /etc/hermes-skills ${hermesHome}/skills; do
      [ -d "$src" ] || continue
      while IFS= read -r leaf; do
        name="$(basename "$(dirname "$leaf")")"
        case "$name" in .*) continue ;; esac
        if [ -e ${ompHome}/skills/"$name" ] || [ -L ${ompHome}/skills/"$name" ]; then
          continue  # first source already claimed this name
        fi
        ln -s "$(dirname "$leaf")" ${ompHome}/skills/"$name"
      done < <(find "$src" -path "*/.archive" -prune -o -mindepth 1 -maxdepth 3 -name SKILL.md -print 2>/dev/null | sort)
    done
  '';
in {
  options.MODULES.services.hermesOmp = {
    enable = mkEnableOption ''
      omp as the Hermes service account: a login-shell `omp` configured from the
      fleet gateway catalogue/overlay (rendered for the account's egress reach),
      every Hermes MCP server (translated from Hermes' live config.yaml at
      activation), every Hermes skill pack, the account's own minted gateway key
      identity, and mnemopi memory on the fleet embedding model. Requires
      MODULES.services.omp and MODULES.services.hermes-agent on the same host
    '';

    embeddingModel = mkOption {
      type = types.str;
      default = "futurelab/embed";
      description = ''
        The gateway embedding model the injected mnemopi block names - the fleet
        embedding model (its facts live in MODULES.services.modelCatalog; the
        laptop profile's omp.nix omnirouteMemory block spells the same id).
      '';
    };
  };

  config = mkIf cfg.enable {
    # The feed's ONE deliberate egress addition, and it is loopback-only: the
    # overlay's web-search endpoint (searxng) is a tailnet name the jail
    # refuses, and the renderer rewrites it to 127.0.0.1:PORTS.searx - which
    # needs the RETURN rule to exist. Same shape as every other loopback hole
    # hermes-agent's allowlist carries (the vault-search feed set the
    # precedent). No tailnet widening anywhere.
    MODULES.services.hermes-agent.extraAllowedLoopbackPorts =
      lib.optionals (config.MODULES.services.searx.enable or false) [config.PORTS.searx];

    assertions = [
      {
        assertion = config.MODULES.services.modelCatalog.lookup cfg.embeddingModel != {};
        message = "MODULES.services.hermesOmp.embeddingModel = \"${cfg.embeddingModel}\" is not in MODULES.services.modelCatalog (AGENTS.md Rule 2).";
      }
      {
        assertion = config.MODULES.services.hermes-agent.enable;
        message = "MODULES.services.hermesOmp prepares the Hermes service account's omp: enable MODULES.services.hermes-agent on this host.";
      }
      {
        assertion = config.MODULES.services.omp.enable;
        message = "MODULES.services.hermesOmp reuses this host's omp install (/etc/omp/models.yml + the module's package): enable MODULES.services.omp on the same host.";
      }
      # The wrapper is the account's profile PATH story; without sshAccess (or
      # herdr's machine row) nothing can log in as hermes interactively.
      {
        assertion = config.MODULES.services.hermes-agent.sshAccess.enable;
        message = "MODULES.services.hermesOmp's omp is for the INTERACTIVE hermes account: enable MODULES.services.hermes-agent.sshAccess (keys) so there is a login path that can use it.";
      }
    ];

    systemd.services.hermes-omp-setup = {
      description = "Refresh the Hermes account's omp config (keys, MCP translated from hermes config.yaml, skill symlinks)";
      # No secret-mount dependency: hp's sops-nix stages secrets from the
      # ACTIVATION script (before any wanted unit starts), and the
      # systemd-activation variant is wanted by sysinit.target, which every
      # multi-user unit orders behind by DefaultDependencies. The explicit
      # needs here: the users (keys.env chown), the seed unit (fresh mint
      # before the key copy), and hermes-agent (config.yaml merged by ITS
      # activation runs before all units start; after= only serializes the
      # first-boot order with the gateway reading the same file).
      after = [
        "systemd-tmpfiles-setup.service"
        "omniroute-seed-providers.service"
        "hermes-agent.service"
      ];
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = refreshScript;
      };
      # Observed twice (2026-12-12): when deploy-rs stops then immediately
      # starts this oneshot inside the activation, the stop/start race left the
      # files from the PREVIOUS script generation - a re-run (systemctl restart,
      # or the path unit's next config.yaml touch) converges. Self-healing by
      # design: every managed file is rewritten whole on any run, so the worst
      # case is a stale minute, not drift.
      # Path-triggered refreshes can burst (a settings-heavy switch); a latched
      # start-limit here would fail the unit and roll back a healthy activation
      # (the hermes-gateway-api-egress-sync lesson of 2026-12-12). A failed
      # refresh just means a stale mcp.json until the next touch - no rollback
      # material.
      unitConfig.StartLimitIntervalSec = 0;
      path = [pkgs.coreutils];
    };

    # config.yaml is written by the fork's ACTIVATION merge; the gateway process
    # never rereads it, and neither did our translation until this watcher.
    systemd.paths.hermes-omp-setup = {
      description = "Re-translate Hermes' mcp_servers when hermes config.yaml changes";
      wantedBy = ["multi-user.target"];
      pathConfig = {
        PathModified = "${hermesHome}/config.yaml";
        TriggerLimitIntervalSec = "60s";
        TriggerLimitBurst = "20";
      };
    };

    # The login-shell wrapper, ONLY on the Hermes account's profile PATH:
    # /etc/profiles/per-user/hermes/bin precedes /run/current-system/sw/bin in a
    # login shell, so `omp` for hermes is this one; root's own omp is untouched.
    # PI_CONFIG_FILES points at the account's RENDERED config (loopback gateway,
    # mnemopi) - not the shared /etc overlay, which would send it back through
    # the tailnet address the jail refuses. models.yml resolves relatively from
    # the same dir (omp.nix's catalogue convention).
    users.users.${hermes.user}.packages = [
      (pkgs.writeShellScriptBin "omp" ''
        set -a
        [ -f ${ompHome}/keys.env ] && . ${ompHome}/keys.env
        set +a
        export NODE_EXTRA_CA_CERTS="''${NODE_EXTRA_CA_CERTS:-/etc/ssl/certs/ca-certificates.crt}"
        export PI_CONFIG_FILES=${ompHome}/config.yml
        # python3 on the PATH (owner report 2026-12-19): omp's `eval` tool execs a
        # PATH python3 for Python cells, and hp's system has NONE (python lives
        # only in per-service envs) - without this the session opens with
        # "Python eval unavailable ... JavaScript only". Same nodejs reasoning:
        # the profile belongs to the wrapper, not the machine.
        export PATH="${pkgs.python3}/bin:${pkgs-unstable.nodejs}/bin:''${PATH}"
        exec ${config.MODULES.services.omp.package}/bin/omp "$@"
      '')
    ];
  };
}
