# oh-my-pi (`omp`) with a fully declarative config - the omp twin of
# modules/services/pi.nix. omp (github.com/can1357/oh-my-pi) is a pi fork, so
# the gateway doctrine is pi's: one keyless catalogue in the store, per-user
# symlinks, and provider keys exported from sops mounts by a package wrapper.
#
# Differences from pi that matter here (each verified against the 18.16.0
# bundle and docs/models.md + docs/environment-variables.md on 2026-11-05):
#   * The agent dir is ~/.omp/agent (PI_CODING_AGENT_DIR relocates the default
#     profile's dir; sessions and settings stay user-writable).
#   * The model catalogue file is models.yml (YAML wins; a models.json at the
#     same location is migrated once on first run - this module never renders
#     one, so no migration and no clobbering of a migrated pre-Nix file).
#   * models.yml `apiKey` is an omp "command config" value (`!cat <path>`),
#     resolved by omp's own shell-command resolver against the sops-nix mount,
#     and never in the store. This replaced the env-name spelling OMPI_<PROVIDER>
#     _API_KEY on 2026-12-16: Herdr-core's agent restore replays the resolved
#     foreground argv (bun .../cli.js --restore), bypassing the package wrapper
#     and every env export in it, so omp launched with no keys and sent the
#     literal env name as its bearer token -> 401 Authentication Required
#     (measured on legion5 2026-12-16). The wrapper still exports the old
#     OMPI_* names for compatibility with fleet scripts/environments; omp
#     itself no longer needs them. (The OMPI_ prefix keeps the names clear of
#     the generic OMNIROUTE_API_KEY the pi wrapper exports in the same login
#     session; no $ sigil - that is pi's resolver.)
#   * Discovery is BUILT IN (`discovery.type: openai-models-list` reads
#     {baseUrl}/v1/models) - the pi-models-discovery extension is a pi-only
#     piece and is not configured here.
#   * The default model is pinned through the settings LAYER OVERLAY file
#     (/etc/omp/config.yml -> modelRoles.default) handed to omp via
#     PI_CONFIG_FILES (also exported in environment.variables, same Herdr
#     resume reason as above) plus a render-time sops template carrying the
#     mnemopi embedding key when omnirouteMemory is on. An overlay outranks the
#     user's global config.yml but
#     yields to runtime/CLI flags (docs/config-usage.md precedence), so `omp
#     --model` and /model still win; without a pin omp picks "first available
#     model with a valid key" (the very accident documented in pi.nix).
#   * omp auto-adds implicit local providers (ollama, llama.cpp, LM Studio)
#     unless they're configured, and ships a bundled catalogue for dozens of
#     built-in providers; only models whose provider has a resolvable
#     credential are selectable, so unconfigured built-ins are harmless.
{
  config,
  lib,
  pkgs,
  pkgs-unstable,
  ...
}: let
  inherit
    (lib)
    mkEnableOption
    mkIf
    mkOption
    literalExpression
    types
    ;

  cfg = config.MODULES.services.omp;
  caBundle = "/etc/ssl/certs/ca-certificates.crt";

  catalog = config.MODULES.services.modelCatalog.models;

  # The endpoint's tokenless loopback alias for the omp installer, read for the
  # update gate's upstreamPath (below). Field-level submodule read, so this does
  # NOT force the `script` field this very module defines (the same read the
  # bootstrap page already makes; no eval cycle).
  ompInstallerPublicPath = config.MODULES.services.bootstrapInstallers.scripts.omp.publicPath or null;

  windowsInstallerPath = "/install-omp.ps1";
  windowsFunnelFilename = "omp-windows.ps1";
  windowsBootstrapScript = let
    data = {
      inherit (cfg.bootstrap) version mintUrl mcpUrl;
      herdrCore = {
        inherit (cfg.bootstrap.windows.herdrCore) version sha256;
        url = "https://releases.herdr.dev/core/${cfg.bootstrap.windows.herdrCore.version}/herdr-core-windows-x86_64.zip";
      };
      operatorKeys = lib.concatStringsSep "\n" cfg.bootstrap.windows.operatorKeys + "\n";
      models = {providers = bootstrapProvidersYaml;};
      settings = bootstrapConfigYaml;
      desktopControl = {consentCountdownSeconds = cfg.bootstrap.windows.consentCountdownSeconds;};
      desktop = {
        inherit (cfg.bootstrap.windows.desktop) version sha256 commit python;
      };
      files =
        {
          "extensions/codex-quota-gate.ts" = codexQuotaGateSource;
          "extensions/cooldown-watch.ts" = cooldownWatchSource;
        }
        // lib.mapAttrs' (name: _: lib.nameValuePair "skills/${name}/SKILL.md" (fleetSkillText name)) cfg.effectiveFleetSkills;
    };
  in
    builtins.replaceStrings ["@@FLEET_DATA@@" "@@MINT_TOKEN@@" "@@SEARCH_TOKEN@@"] [
      (builtins.toJSON data)
      mintTokenDefault
      (lib.optionalString (cfg.bootstrap.mcpUrl != null) "$MCP_PERPLEXITY_TOKEN")
    ]
    (builtins.readFile ./omp-bootstrap-windows.ps1);

  bootstrapPage = let
    installers = config.MODULES.services.bootstrapInstallers;
    inherit (config.MODULES.networking) traefik;
    publicPath = installers.scripts.omp.publicPath;
    command = text: ''
      <div class="command">
        <pre>${lib.escapeXML text}</pre>
        <button type="button" aria-live="polite" hidden>Copy</button>
      </div>
    '';
  in ''
    <!doctype html>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Install omp</title>
    <style>
      body { font: 15px/1.6 system-ui, sans-serif; max-width: 44rem; margin: 3rem auto; padding: 0 1rem;
             background: #101418; color: #d8dee6; }
      h1 { font-size: 1.3rem; }
      p.lead { color: #8b97a8; }
      .command { display: flex; flex-wrap: wrap; align-items: flex-start; gap: .5rem; margin: .75rem 0 1rem; }
      pre { flex: 1 1 24rem; min-width: 0; margin: 0; background: #1a2027; border: 1px solid #2a3340;
            border-radius: 8px; padding: .7rem .9rem; white-space: pre-wrap; overflow-wrap: anywhere; }
      button { font: inherit; color: #d8dee6; background: #252e39; border: 1px solid #526173;
               border-radius: 8px; padding: .45rem .8rem; cursor: pointer; }
      button:hover { background: #344255; }
      code { color: #9ecbff; }
      small { color: #6b7686; }
    </style>
    <h1>omp - the fleet coding agent</h1>
    <p class="lead">Installs the pinned omp CLI and the fleet gateway config (the
    public OmniRoute funnel). Runs on <strong>any Linux/macOS box, with or without
    Tailscale, with or without curl</strong> (it self-fetches the binary via python3
    when curl is missing), mints <strong>its own gateway API key named after the
    machine</strong> (<code>omp-&lt;hostname&gt;</code>, revocable per device on the
    OmniRoute dashboard), and wires <strong>live web search</strong> (a self-hosted,
    free search MCP server behind the same funnel). Refuses NixOS hosts (declare
    <code>MODULES.services.omp</code> there instead).</p>
    ${lib.optionalString (installers.headerTokens ? "omp.sh") ''
      <p>Copy-paste, works anywhere (the token rides a HEADER, never a URL anyone logs):</p>
      ${command ''          curl -fsSL -H "X-Install-Token: $BOOTSTRAP_INSTALL_TOKEN" \
                ${traefik.funnel.urlOf "/install/omp.sh"} | sh''}
    ''}
    ${lib.optionalString (publicPath != null) ''
      <p>On the tailnet, the same install without the header:</p>
      ${command "curl https://${traefik.domain}${publicPath} | sh"}
    ''}
    ${lib.optionalString cfg.bootstrap.windows.enable ''
      <h2>Windows</h2>
      <p>Run in PowerShell on Windows 10/11 x64 or Windows 11 ARM64. The command
      uses the public Tailscale Funnel; Windows needs neither Tailscale nor the fleet CA.
      It installs <code>omp</code> (fleet settings, minted gateway key), the Windows-MCP
      desktop server, and <code>hc</code> (herdr-core) so agents here and on every other
      fleet machine message each other over plain <code>ssh</code>
      (<code>hc run --on &lt;machine&gt; --bg --name worker omp</code>,
      <code>hc send &lt;machine&gt;/&lt;terminal&gt;</code>). To let the fleet dial <em>back</em>
      while you are logged into this box's desktop, start its core once from a terminal
      there (<code>hc server start</code>) - hc refuses to spawn an elevated core over
      ssh into an active desktop session by design.
      <strong>Run it ONCE from an Administrator PowerShell</strong> to also enable the
      OpenSSH server with the fleet operator keys; later runs are user-scoped updates.
      Launch <code>omp</code> from your signed-in, unlocked desktop to use Windows-MCP:
      it can see the screen and drive apps through mouse and keyboard input, but opens
      no network listener beyond sshd.</p>
      ${command "& ([scriptblock]::Create((irm -UseBasicParsing -ErrorAction Stop -Headers @{'X-Install-Token' = '$BOOTSTRAP_INSTALL_TOKEN'} '${traefik.funnel.urlOf "/install/${windowsFunnelFilename}"}')))"}
    ''}
    <p>From a fleet box that can ssh the target (installs it there, same per-device key mint):</p>
    ${command "omp-deploy [-J root@${traefik.domain}] user@host"}
    <small>Generated by the fleet hub (modules/services/bootstrap-installers.nix);
    re-rendered at every activation and secret rotation. This box mints its own
    gateway key (<code>omp-&lt;hostname&gt;</code>) at install time; if the hub's
    mint endpoint is unreachable the install aborts (no shared fallback key).</small>
    <script>
      for (const command of document.querySelectorAll(".command")) {
        const pre = command.querySelector("pre");
        const button = command.querySelector("button");
        button.hidden = false;
        button.addEventListener("click", async () => {
          try {
            await navigator.clipboard.writeText(pre.textContent.trim());
            button.textContent = "Copied!";
          } catch {
            const range = document.createRange();
            range.selectNodeContents(pre);
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            button.textContent = "Press Ctrl+C or ⌘C";
          }
        });
      }
    </script>
  '';

  # One catalogue entry as omp's models.yml wants it. omp is a pi fork, so
  # pi's schema constraints apply: cost keys are camelCase (pi.nix's piCost is
  # the template) and
  # the input enum is text|image - a catalogue "video" would fail validation
  # of the WHOLE file (see pi.nix header).
  ompModelFromCatalog = m: {
    contextWindow = m.contextLength;
    maxTokens = m.outputLength;
    # The model's REAL effort surface (pi.nix's thinkingLevelMap is the twin).
    # Raw levels ride along; the providers' ompModel renders them into omp's
    # `thinking:` block + wire compat (see ompThinkingFromLevels).
    thinkingLevels = m.thinkingLevels;
    input =
      if m.modalities == null
      then null
      else builtins.filter (x: builtins.elem x ["text" "image"]) m.modalities.input;
    cost =
      if m.cost == null
      then null
      else {
        input = m.cost.input or 0;
        output = m.cost.output or 0;
        cacheRead = m.cost.cache_read or 0;
        cacheWrite = m.cost.cache_write or 0;
      };
  };

  # The fleet gateway set: same gateways and sops keys as
  # modules/services/pi.nix, so every harness offers the identical set.
  # futurelab is the static Aqueduct endpoint; omniroute is discovery-only
  # (its model ids are a gateway property, restated nowhere here).
  defaultProviders = {
    futurelab = {
      baseUrl = "https://futurelab.robo4you.at/v1";
      # Aqueduct key 2 of 3; the per-harness key split is documented in pi.nix's
      # defaultProviders comment (the gateways carry all three keys and rotate
      # per request).
      apiKeySecret = "futurelab_api_key2";
      api = "openai-completions";
      # One-model endpoint; nothing to discover. Keyed by directName: the
      # wire id at the Aqueduct front (the "futurelab/" prefix is only the
      # catalogue key/gateway spelling); facts come from the shared table
      # (AGENTS.md Rule 2), same wholesale map as pi.nix.
      models = lib.mapAttrs' (
        _: m: lib.nameValuePair m.directName (ompModelFromCatalog m)
      ) (lib.filterAttrs (_: m: m.directName != null) catalog);
    };
    omniroute = {
      baseUrl = "https://omniroute.hp/v1";
      apiKeySecret = "omniroute_api_key";
      api = "openai-completions";
      models = {};
      modelOverrides = ompGatewayModelOverrides;
      discovery = {
        type = "openai-models-list";
      };
    };
  };

  # thinkingLevels -> omp's per-model thinking surface, one source for both
  # delivery paths (static models.yml rows and bootstrap pins). omp's bundled
  # ladder for the qwen3.8 family guesses minimal..high, which offers levels
  # the vLLM template has no idea what to do with and HIDES the template's
  # xhigh (measured on 19.2.1 `omp models` before this existed: both qwen3.8
  # rows advertised "minimal,low,medium,high"). The `thinking:` block
  # (ModelThinkingSchema: mode + ordered efforts) pins the picker to the
  # model's REAL surface - the shared catalog's thinkingLevels; no
  # defaultLevel on purpose (MODULES.services.omp.defaultThinkingLevel is the
  # fleet's starting effort and a per-model default would shadow it). The
  # compat is the catalog header's vLLM dialect ("thinking rides the
  # chat_template_kwargs dialect both fronts pass through"): the
  # qwen-chat-template thinkingFormat sends chat_template_kwargs.reasoning_effort
  # ONLY (openai-shared.ts - top-level fields are what NIM-style schema
  # validators reject), which is what the Aqueduct/vLLM template actually
  # reads. Without it omp's effort selections rode the top-level
  # reasoning_effort field the template ignores (measured in the gateway's
  # call logs: thinking requests with NO effort field at all).
  # requiresEffort mirrors omp's OWN bundled rule for this family on vLLM
  # (catalog rules/classes/qwen.kdl: thinking-requires-effort #true - the
  # Qwen 3.8 template RAISES on enable_thinking:false), which the rule's
  # provider/host matching never applies to our custom endpoints: without it,
  # thinking-off would send chat_template_kwargs.enable_thinking=false (the
  # qwen-chat-template disable mode) and die server-side.
  # Takes the CATALOGUE ENTRY, not just the levels: the effort field's wire
  # position depends on the serving stack (MODULES.services.modelCatalog
  # .thinkingWire). The codex family answers top-level reasoning_effort like
  # any OpenAI-dialect model (measured on the gateway 2026-12-12: the effort-
  # suffixed ids cx/gpt-6.2-sol-low..max route off the same row), so they get
  # no qwen chat_template_kwargs compat, and `requiresEffort` stays false -
  # omitting the field is legal there (provider default effort), unlike the
  # qwen template that raises on thinking-off.
  ompThinkingFromLevels = m: let
    supportedEfforts = ["minimal" "low" "medium" "high" "xhigh" "max"];
    levels = builtins.filter (effort: builtins.elem effort supportedEfforts) (m.thinkingLevels or []);
    qwen = (m.thinkingWire or "qwen-chat-template") == "qwen-chat-template";
  in
    lib.optionalAttrs (levels != []) {
      reasoning = true;
      thinking =
        {
          mode = "effort";
          efforts = levels;
        }
        // lib.optionalAttrs qwen {requiresEffort = true;};
      compat =
        {
          supportsReasoningEffort = true;
        }
        // lib.optionalAttrs qwen {
          thinkingFormat = "qwen-chat-template";
          qwenTemplateReasoningEffort = true;
        };
    };

  # The models.yml `providers:` map in omp's dialect. Every model fact is a
  # nullOr option, so fields are EMITTED ONLY WHEN SET (a `m.x or y` fallback
  # would never fire - the option exists and simply holds null, and
  # generators.toYAML would render that null into the file). Wire api comes
  # from the provider-level block; ids not in the attr name need the explicit
  # `id` row (attr name is the display/direct key).
  ompModel = pname: name: m:
    {
      id =
        if m.id == null
        then name
        else m.id;
      name = "${pname}/${name}";
    }
    // lib.optionalAttrs (m.reasoning != null) {inherit (m) reasoning;}
    // lib.optionalAttrs (m.input != null && m.input != []) {inherit (m) input;}
    // lib.optionalAttrs (m.contextWindow != null) {inherit (m) contextWindow;}
    // lib.optionalAttrs (m.maxTokens != null) {inherit (m) maxTokens;}
    // ompThinkingFromLevels m
    // lib.optionalAttrs (m.cost != null) {inherit (m) cost;};

  # omp's provider-level `modelOverrides` are patches MERGED over discovered
  # rows (model-patch.ts:303 replaces `thinking` wholesale), so the omniroute
  # provider - whose whole model set comes from the gateway's /v1/models - can
  # pin the fleet models' thinking surface without a static row. The gateway's
  # effort_tiers are correct here (the seed unit PATCHes them from this same
  # catalog), but omp's /v1/models discovery reads only
  # supported_reasoning_levels (model-discovery.ts) - it never sees them - so
  # the discovered qwen3.8 row shipped the bundled minimal..high guess.
  # Keyed by the gateway id ("futurelab/..." = the futurelab node's namespace).
  ompGatewayModelOverrides = lib.filterAttrs (_: override: override != {}) (lib.mapAttrs (_: ompThinkingFromLevels) catalog);

  providersYaml =
    lib.mapAttrs (
      pname: p:
        {
          baseUrl = p.baseUrl;
          # An omp command config value read straight from the sops mount, not
          # an env name: Herdr-resumed agent processes bypass the wrapper's env
          # (see the header's 2026-12-16 note). Keyless providers keep the
          # historical env-name spelling.
          apiKey =
            if p.apiKeySecret != null
            then "!cat ${lib.escapeShellArg config.sops.secrets.${p.apiKeySecret}.path}"
            else "OMPI_${lib.toUpper pname}_API_KEY";
          api = p.api;
        }
        // lib.optionalAttrs (p.models != {}) {
          models =
            lib.mapAttrsToList
            (name: m: ompModel pname name m)
            p.models;
        }
        // lib.optionalAttrs (p.modelOverrides != {}) {modelOverrides = p.modelOverrides;}
        // lib.optionalAttrs (p.discovery or {} != {}) {discovery = p.discovery;}
    )
    cfg.providers;

  # Resolve "provider/id" for the overlay (the fleet default routes every host
  # through the gateway since 2026-12-10 - see the defaultModel option).
  # The name still DERIVES from the futurelab provider's first STATIC catalog
  # entry (deterministic-default doctrine, pi.nix): the gateway row and the
  # direct row are the same model, so the static list keeps the choice stable
  # across gateway discovery outages. A host without the futurelab provider
  # (gateway-only override) must name its default explicitly.
  defaultModel =
    if cfg.defaultModel != null
    then cfg.defaultModel
    else if cfg.providers ? futurelab && cfg.providers.futurelab.models != {}
    then "omniroute/futurelab/${builtins.head (builtins.attrNames cfg.providers.futurelab.models)}"
    else throw "MODULES.services.omp.defaultModel is null and no futurelab provider with static models exists to derive it from";

  # The settings overlay: default model pinned as omp's `default` role
  # (modelRoles is the settings record; Roles.default is the starting model).
  # The merge happens INSIDE modelRoles: a top-level `//` is shallow, so
  # `{modelRoles.default = ...;} // {modelRoles.smol = ...;}` replaces the
  # whole left table and silently drops `default` (measured on legion5
  # 2026-11-10: pinning defaultModel made smallModel follow by its own
  # default and the overlay shipped only smol - omp then booted on "first
  # model with a valid key", the exact accident the pin exists to prevent).
  # The settings every managed omp ships so a FRESH ~/.omp never asks a
  # question (owner ask 2026-11-28).
  # Verified in the 19.0.0 bundle: the setup wizard gates on the SETTINGS
  # value `setupVersion` (read from the full config stack, PI_CONFIG_FILES
  # overlay included) vs CURRENT_SETUP_VERSION=3; all six scenes
  # (providers, model, glyph-mode minVersion 1; composer-shape 2; theme 1;
  # auto-update 3) are skipped when setupVersion >= their minVersion.
  # startup.setupWizard=false is the belt: the scene picker returns [] on it
  # even after an omp bump raises CURRENT - a managed omp then stays
  # question-free until this number is bumped alongside the pin (deliberate:
  # a fully-managed install never meets an interactive prompt; bump both
  # together when the fleet WANTS the new wizard). dev.autoqaConsent pre-
  # answers the Auto-QA (qa.omp.sh) consent prompt with the owner's standing
  # choice. BUMP setupVersion WITH the package pin whenever CURRENT rises.
  onboardingGate = {
    setupVersion = 3;
    startup.setupWizard = false;
    dev.autoqaConsent = "granted";
  };

  # The cooldown-wait block, ONE attr: the overlay is a shallow `//` chain, and
  # dotted keys (`retry.maxDelayMs = ...`) inside it get wholesale replaced by a
  # later `retry.<x>` attrset (measured 2026-11-29: the render carried only the
  # fallbackChains). Build the section once, merge it as a single value.
  #
  # "All credentials for model X are cooling down" is OmniRoute's 503
  # (model_cooldown) when every upstream key for the model is rate-limited
  # (omniroute issue #15634). Owner call 2026-11-29: the harness must WAIT the
  # cooldown out, never die on it. omp already treats 503 as retryable (cli.js
  # rDe(): e>=500) and re-sends with exponential backoff, but retry.maxDelayMs
  # 300000 FAILS FAST when the provider's Retry-After exceeds 5 min (turn-
  # recovery.ts: a server-hint/usage wait over maxDelayMs is a dead end unless
  # retry.waitForUsageReset) - raise it to 10 min so OmniRoute's per-provider
  # cooldown (<=10 min, issue #19566) is honored verbatim.
  #
  # maxRetries is then the patience knob: the saga's ORDINARY backoff sleep is
  # capped by a hardcoded bundle constant (RETRY_BACKOFF_MAX_DELAY_MS = 8000,
  # session/retry-fallback-chains.ts) and maxDelayMs does NOT widen it (verified
  # in the 19.2.1 sources: 10 retries ride ~1 min, not ~8.5). Measured r4uai00
  # 2026-12-02: with the fleet 30
  # the box died on "Retry failed after 30 attempts: ECONNRESET" during a
  # gateway restart-storm - 30 x <=8s sleeps rides only ~4 min, less than an
  # hp deploy. 1000 attempts = hours of polling at <=8s intervals, each
  # attempt one cheap HTTP call. An Esc still dies instantly (abortInProgress
  # short-circuits the saga before the counter is consulted), so an unbounded
  # count cannot trap a session (owner ask 2026-12-02: retry long, keep working).
  #
  # waitForUsageReset (owner ask 2026-12-06): the omniroute codex-pool quota 429
  # ("All codex accounts reached configured quota threshold", reset in hours -
  # measured retry-after-ms=14153000) still died at the maxDelayMs gate: the
  # wait-vs-cap predicate (cli.js U()) only rides past the cap when this flag is
  # true AND the provider reported a reset time; both hold here (the client
  # parses the reset out of the error's retry-after-ms, pool usage info present
  # for oauth credentials). The "after 1 attempts" in the old abort is the
  # counter reset between turns: attempt 1 marks the pool blocked, attempt 2 has
  # the usage info - which is where the wait now takes over. Held waits stay
  # abortable (Esc short-circuits the saga), so even a 4h sleep cannot trap a
  # session.
  retrySection =
    {
      maxDelayMs = 600000;
      maxRetries = 1000;
      waitForUsageReset = true;
    }
    // lib.optionalAttrs (cfg.fallbackChains != {}) {fallbackChains = cfg.fallbackChains;};

  # Fullscreen keeps the composer visible and resumes by drawing the viewport.
  # Disable the transcript dump on exit for clients on slow terminal links.
  terminalPreferences = {
    tui = {
      screen = "fullscreen";
      exitTranscript = false;
    };
    composer.tokenRate = true;
  };

  overlayYaml =
    {
      modelRoles =
        {
          default = defaultModel;
        }
        // lib.optionalAttrs (cfg.smallModel != null) {smol = cfg.smallModel;}
        // lib.optionalAttrs (cfg.webSearchModel != null) {web = cfg.webSearchModel;}
        // cfg.extraModelRoles; # last: the host's explicit map wins on name collisions
    }
    // onboardingGate
    // terminalPreferences
    // {
      # The overlay layer outranks ~/.omp/agent/config.yml (PI_CONFIG_FILES
      # precedence), so /settings edits hold for the session and reset to the
      # fleet pin on the next start - the same managed-config trade as the
      # modelRoles pin.
      defaultThinkingLevel = cfg.defaultThinkingLevel;
    }
    // lib.optionalAttrs cfg.omnirouteMemory.enable {
      memory.backend = "mnemopi";
      mnemopi = {
        embeddingApiUrl = cfg.providers.omniroute.baseUrl;
        embeddingModel = "futurelab/qwen3-embedding-4b";
        embeddingQueryPrefix = "Instruct: Retrieve relevant memories for the query\nQuery: ";
        embeddingInputType = false;
      };
    }
    // lib.optionalAttrs (cfg.searxngEndpoint != null) {
      searxng.endpoint = cfg.searxngEndpoint;
    }
    // lib.optionalAttrs (!cfg.browserNative) {
      # MODULES.services.playwrightMcp's precondition: with the prelude on, omp
      # drops the playwright MCP server at load (browserNative option docs).
      browser.enabled = false;
    }
    // {
      retry = retrySection;
    };

  # --- bootstrap installer (MODULES.services.omp.bootstrap) ---------------------------
  # A curl|bash script the hub serves token-gated at /install/<token>/omp.sh
  # (MODULES.services.bootstrapInstallers), which installs the pinned omp CLI on a
  # plain Linux/macOS box and writes the SAME effective config this module generates on
  # NixOS hosts. The $OMPI_<PROVIDER>_API_KEY placeholders are literal text in the
  # stored template; the endpoint's render unit envsubst's them from sops at activation,
  # so no key ever enters the Nix store (the doctrine paseo's machine.sh used).
  #
  # Deliberate deviations from the nix-generated config (documented at each site in the
  # script itself): the key is INLINED (0600) instead of exported from a sops mount by
  # the package wrapper - a plain box has no sops; the gateway baseUrl is the public
  # funnel URL instead of the tailnet one (reachable without Tailscale, and its Let's
  # Encrypt cert is publicly trusted, so Bun's bundled roots accept it and the
  # NODE_EXTRA_CA_CERTS pin is unnecessary); only MODULES.services.omp.bootstrap.
  # providers ship (see bootstrap.providers); retry.fallbackChains are NOT
  # shipped (they name the direct provider; the gateway route itself is the
  # installed box's resilience),
  # plus one deviation of its own: bootstrap.defaultModel ships as a STATIC
  # models.yml entry beside the provider's discovery block (bootstrapPinModels
  # below), which the nix render does not need (its hosts reach omniroute.hp
  # over the tailnet in milliseconds).
  #
  # The pinned role model -> one static models.yml entry, facts from the fleet
  # catalogue via lookup (AGENTS.md Rule 2 - no restated numbers here). The
  # shipped omniroute provider is discovery-only, and that discovery rides the
  # PUBLIC funnel: measured on r4uai00 2026-11-23, the 800 KB /v1/models times
  # out far more often than it answers from the lab wifi (four 30s timeouts,
  # one 4.5s success; ~/.omp/logs then carries "model discovery failed for
  # provider omniroute ... operation timed out" and omp boots "No model
  # selected").
  # A static entry merges with discovery results (verified live on r4uai00 the
  # same day: `omp models` listed all 1293 gateway models AND resolved the pin
  # with both present), so the pin resolves whether discovery succeeds or not.
  # A pin the catalogue does not list still ships as a bare {id,name} row -
  # selectable, omp's own context defaults - so a custom defaultModel never
  # breaks the hub's eval; add it to the catalogue to get its real facts.
  bootstrapPinEntry = pname: modelName: let
    m = config.MODULES.services.modelCatalog.lookup modelName;
    hit = m != {};
    wireId =
      if !hit
      then modelName
      else if pname == "futurelab" && m.directName != null
      then m.directName
      else m.gatewayName;
  in
    {
      id = wireId;
      name = "${pname}/${modelName}";
    }
    //
    # optionalAttrs per field like ompModel does: a wholesale
    # ompModelFromCatalog would render `contextWindow: null` for a catalogue
    # entry that leaves a fact unset (every field there is nullOr). thinkingLevels
    # is the exception that must NOT render raw (omp's schema wants a `thinking:`
    # block) - ompModelFromCatalog emits it, so drop it and merge the rendered
    # thinking/compat/reasoning trio instead.
    (
      if !hit
      then {}
      else
        removeAttrs (lib.filterAttrs (_: v: v != null && v != []) (ompModelFromCatalog m)) ["thinkingLevels"]
        // ompThinkingFromLevels m
    );

  # The pin names (default + smol, deduped) routed through provider `pname`,
  # as static entries for that provider - [] when the provider owns no pin.
  bootstrapPinModels = pname: let
    pins =
      lib.unique
      (lib.filter
        (n: n != null && lib.hasPrefix "${pname}/" n)
        [
          cfg.bootstrap.defaultModel
          cfg.bootstrap.smallModel
        ]);
  in
    map (n: bootstrapPinEntry pname (lib.removePrefix "${pname}/" n)) pins;

  bootstrapProvidersYaml = lib.genAttrs cfg.bootstrap.providers (
    pname:
    # NOT `providersYaml.${pname} or throw ...`: a dynamic select followed by `or`
    # parses as a function application (measured on this nixpkgs), which calls the
    # provider set instead of falling back.
      (
        if ! builtins.hasAttr pname providersYaml
        then throw "MODULES.services.omp.bootstrap.providers names '${pname}', which is not in MODULES.services.omp.providers"
        else providersYaml.${pname}
      )
      // {
        # A `$`-free SIGIL, not the value and not an env name: envsubst ignores it (no
        # `$`) and the quoted heredoc never expands it, so it survives into models.yml
        # for the installer's own sed pass, which fills it with the resolved per-box
        # key (OMPI_KEY_<PROV>, set in section 2). A literal - not an env-name
        # apiKey - is what works over non-interactive `ssh host omp` (this module's
        # header).
        apiKey = "@@OMPI_${lib.toUpper pname}_API_KEY@@";
        baseUrl =
          if builtins.hasAttr pname cfg.bootstrap.baseUrlOverride
          then cfg.bootstrap.baseUrlOverride.${pname}
          else cfg.providers.${pname}.baseUrl;
      }
      # The pin entry merged into the provider's model list (empty for a
      # provider that ships no pin, so a bare `// {}` never materialises an
      # `models: []` key that would contradict the module's emit-only-when-set
      # rule for providers with no static models).
      // lib.optionalAttrs (bootstrapPinModels pname != []) {
        models =
          (
            if providersYaml.${pname} ? models
            then providersYaml.${pname}.models
            else []
          )
          ++ bootstrapPinModels pname;
      }
  );
  bootstrapConfigYaml = lib.generators.toYAML {} (
    {
      modelRoles =
        {
          default = cfg.bootstrap.defaultModel;
        }
        // lib.optionalAttrs (cfg.bootstrap.smallModel != null) {smol = cfg.bootstrap.smallModel;}
        // cfg.extraModelRoles; # same precedence as the overlay: installed boxes ride the fleet map
    }
    // onboardingGate # the installer must produce a fully-set-up ~/.omp too (owner ask 2026-11-28)
    // terminalPreferences
    // {defaultThinkingLevel = cfg.defaultThinkingLevel;} # the fleet effort pin, installed boxes included
    // {
      # 2026-12-10: the gateway->direct chain for the fleet default model ships
      # to installed boxes too. The "tailnet-only" exclusion above is about the
      # omniroute.hp host names; the CHAIN target here is the funnel URL's
      # provider, and calling futurelab directly requires the box to HAVE the
      # futurelab provider - bootstrap.providers is gateway-only by default, so
      # ship the chain only when it is not.
      retry =
        lib.attrsets.getAttrs ["maxDelayMs" "maxRetries" "waitForUsageReset"] retrySection
        // lib.optionalAttrs (
          builtins.elem "futurelab" cfg.bootstrap.providers
          && cfg.fallbackChains ? "${cfg.bootstrap.defaultModel}"
        ) {
          fallbackChains = lib.getAttrs [cfg.bootstrap.defaultModel] cfg.fallbackChains;
        };
    }
  );
  # The `$<mint proxy tokenVar>` string the installer's OMPI_MINT_TOKEN default
  # expands through at render time (see the bootstrap script's mint step). Built
  # here, not inline in the indented string: the nix lexer's `$` handling inside
  # ''-strings is a foot-gun (measured 2026-11-15 - see the script's mint step).
  # The proxy entry is self-registered by installerMint; the or-defaults keep this
  # from forcing a proxies.mint that a non-minting hub never declares.
  mintTokenDefault = "$" + ((config.MODULES.services.bootstrapInstallers.proxies.mint or {}).tokenVar or "INSTALL_MINT_TOKEN");
  ompBootstrapScript = ''
    #!/usr/bin/env bash
    # omp bootstrap installer - GENERATED by the fleet hub (modules/services/omp.nix,
    # MODULES.services.omp.bootstrap). Do not edit the served copy; re-run it to update.
    # Re-run IS the update path (owner design 2026-11-15): the hub re-renders this
    # script on every activation, so whatever it serves carries the CURRENT nix pin.
    # A re-run replaces the binary iff its version differs from the pin (a
    # self-updated or older omp snaps back to the fleet version) and rewrites EVERY
    # config file from the nix render (models.yml, env, managed-config.yml,
    # config.yml) - EXCEPT mcp.json, which is MERGED (owner ask 2026-12-04): only
    # the fleet's own `perplexity` key is re-asserted, hand-added /mcp-add servers
    # survive; user data (sessions, history) is never touched.
    # config.yml (omp's native user config) is fleet-OWNED: same bytes as the
    # overlay, written unconditionally (why: see section 2d; owner ask 2026-12-01).
    # Installs the fleet-pinned omp CLI and writes the same config MODULES.services.omp
    # renders on NixOS hosts: ~/.omp/agent/models.yml (provider catalogue, keys inlined,
    # 0600) + ~/.omp/agent/managed-config.yml (the modelRoles pin, exported as
    # PI_CONFIG_FILES so the overlay outranks the user's global config.yml).
    # Deviations from the nix config and their reasons: see the module comment
    # above; plus no web-search model pin (searx.hp is tailnet-only - installed
    # boxes keep omp's own search order and use the funnel MCP server below for
    # free search).
    # POSIX sh by design (2026-11-14, the owner's `curl https://hp/install-omp.sh | sh`):
    # no `set -o pipefail`, no `[ a -ef b ]`, no bash-only expansions - Debian's /bin/sh
    # is dash and died on the pipefail line when the script was first piped through sh.
    set -u

    log() { printf 'omp-bootstrap: %s\n' "$*"; }
    die() { printf 'omp-bootstrap: %s\n' "$*" >&2; exit 1; }

    # NixOS boxes declare this config; installing over it would fight the module
    # (same refusal doctrine as the paseo uninstallers).
    [ -e /etc/NIXOS ] && die "this is NixOS - declare MODULES.services.omp instead of running this installer."

    OMP_VERSION='${cfg.bootstrap.version}'
    BUILD_URL="''${OMPI_BUILD_URL:-https://build.stencil.so}"
    INSTALL_DIR="''${OMPI_INSTALL_DIR:-$HOME/.omp/bin}"

    # --- 0. the fetcher + the per-device key -------------------------------------------
    # Use whatever the box actually has. A bare Ubuntu/macOS host often lacks curl
    # (the owner's baumit-pi, 2026-11-15: no curl, no jq, only python3), and the omp
    # build service 403s python's default User-Agent, so every HTTP path here sends a
    # curl/ UA. python3 (stdlib urllib + hashlib + json) is the primary: it resolves
    # the manifest, downloads and checksums in one shot; curl+sha256sum is the
    # fallback for python-less hosts.
    have() { command -v "$1" >/dev/null 2>&1; }
    if ! have python3 && ! have curl && ! have wget; then
      die "need one of python3, curl or wget to fetch the omp binary"
    fi

    # The per-device key (owner design 2026-11-15): the SAME copied command, run on
    # ANY device - even one with no Tailscale - asks the hub's mint endpoint for a
    # gateway key NAMED AFTER THIS BOX (`omp-<hostname>`), so revocation is per
    # device on the dashboard. The mint token rides a header (never a URL anyone
    # logs); the endpoint is idempotent per name. The mint is the omniroute
    # provider's ONLY credential: the installer ships NO baked fallback key
    # (owner ruling 2026-11-15: a box that cannot reach the mint endpoint cannot
    # reach the gateway either - a baked shared key would only install a box
    # whose harness 401s forever).
    # Only the gateway provider (omniroute) is minted - the only one bootstrap
    # ships by default and the only one the daemon can create.
    #
    # The ENABLED flag is rendered as a literal (not the block wrapped in
    # optionalString): a nix indented string strips its OWN common indent, so a
    # multi-line interpolated block containing a heredoc terminator would land the
    # terminator indented and the heredoc would never close - measured here the same
    # day. A runtime guard keeps the heredoc in the outer string, aligned like the
    # fetcher's. When the hub registers no mintProxy the flag is 0 and this is inert.
    OMPI_MINT_ENABLED=${
      if cfg.bootstrap.mintUrl != null
      then "1"
      else "0"
    }
    OMPI_MINT_URL=${lib.escapeShellArg (cfg.bootstrap.mintUrl or "")}
    OMPI_MINT_KEY=""
    if [ "$OMPI_MINT_ENABLED" = 1 ]; then
      # envsubst fills the baked default from the render's env (the mintProxy's
      # tokenVar is declared in apiKeys/fileApiKeys - asserted there); an explicit
      # OMPI_MINT_TOKEN in the caller's environment outranks it (testing/rotation).
      # The `$NAME` below is built by NIX (mintTokenDefault = "$" + tokenVar):
      # a bare $ + name is what envsubst expands at render, and interpolating it
      # sidesteps the indented-string lexer traps measured here the same day.
      OMPI_MINT_TOKEN="''${OMPI_MINT_TOKEN:-${mintTokenDefault}}"
      OMPI_MINT_NAME="''${OMPI_MINT_NAME:-omp-$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)}"
      OMPI_MINT_NAME="$(printf '%s' "$OMPI_MINT_NAME" | tr -c 'A-Za-z0-9._-' '-' | sed 's/^-*//;s/-\{2,\}/-/g;s/-*$//' | cut -c1-60)"
      # Retry loop (owner incident 2026-11-24, r4uai00): the mint daemon answers in
      # milliseconds (hp journal: "adopted omp-r4uai00" logged instantly), but the
      # funnel relay stalls the RESPONSE for wifi boxes - three consecutive "read
      # operation timed out" client-side while the daemon had already answered 200.
      # With omp-deploy's pre-clean wipe, a one-try mint means a re-deploy that
      # loses this race leaves the box with NO omp at all, so the mint gets 3 tries
      # (the daemon is idempotent per name - a retry just adopts). Inside the
      # installer, not omp-deploy: the curl path retries the same way (owner rule:
      # the ssh command has no behavior the curl path lacks).
      OMPI_MINT_TRIES=0
      while [ -z "$OMPI_MINT_KEY" ] && [ "$OMPI_MINT_TRIES" -lt 3 ]; do
        OMPI_MINT_TRIES=$((OMPI_MINT_TRIES + 1))
        if [ "$OMPI_MINT_TRIES" -gt 1 ]; then
          log "mint attempt $((OMPI_MINT_TRIES - 1)) failed - retrying ($OMPI_MINT_TRIES of 3)"
          sleep 5
        fi
        if have python3; then
          OMPI_MINT_KEY="$(MINT_URL="$OMPI_MINT_URL" MINT_NAME="$OMPI_MINT_NAME" MINT_TOKEN="$OMPI_MINT_TOKEN" python3 - <<'OMPI_MINT_EOF'
    import json
    import os
    import sys
    import urllib.parse
    import urllib.request
    url = os.environ["MINT_URL"] + "?" + urllib.parse.urlencode({"name": os.environ["MINT_NAME"]})
    req = urllib.request.Request(url, headers={
        "X-Mint-Token": os.environ["MINT_TOKEN"],
        "User-Agent": "curl/8.5.0",
    })
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            print(json.loads(r.read().decode()).get("key", ""))
    except Exception as e:  # noqa: BLE001 - the sh layer retries, then dies on an empty key
        print("omp-bootstrap: NOTE mint request failed (%s)" % e, file=sys.stderr)
    OMPI_MINT_EOF
    )" || OMPI_MINT_KEY=""
        elif have curl; then
          # compact JSON from the daemon (separators=(",",":")) - one sed grabs the key.
          OMPI_MINT_KEY="$(curl -fsS --max-time 30 -H "X-Mint-Token: $OMPI_MINT_TOKEN" "$OMPI_MINT_URL?name=$OMPI_MINT_NAME" \
            | sed -n 's/.*"key":"\([^"]*\)".*/\1/p' 2>/dev/null || true)"
        fi
      done
      if [ -n "$OMPI_MINT_KEY" ]; then
        log "per-device gateway key '$OMPI_MINT_NAME' minted/adopted at the hub"
      else
        # No baked fallback by design - see the doctrine at section 0. Fail loudly.
        die "could not mint a gateway key in 3 tries (endpoint unreachable, rate-limited, or no python3/curl) - install aborted; nothing to fall back to by design"
      fi
    fi

    # --- 0z. the pre-clean: a re-run is ALWAYS a fresh config (owner rulings
    # 2026-11-23 + 2026-12-15) --------------------------------------------------------
    # Every file below is one this script rewrites UNCONDITIONALLY, so deleting it
    # first guarantees the hub's render wins: a drifted/half-configured config can
    # never survive an update (owner rule 2026-12-15: a deployed box must match the
    # fleet's current state as closely as possible). LIVES IN THE INSTALLER (not in
    # omp-deploy's ssh line, where it started): the curl one-liner, omp-deploy and
    # the installed omp-update now pre-clean identically (AGENTS.md rule 2 - one
    # list, three delivery paths). The BINARY is deliberately absent: section 1's
    # EXACT-pin check owns it (version drift re-downloads, equality is the match),
    # which keeps a re-run cheap. NOT mcp.json (section 2b MERGES its own key into
    # it; the file must survive for the merge) and NOT the rest of ~/.omp (sessions,
    # history, caches and hand-added MCP servers survive). config.yml.lock is
    # deliberately absent too: a live omp session flocks it, and the rewrites below
    # preserve inodes via cp/`>`, so the lock stays shared. Runs AFTER the mint (a
    # hub-unreachable box dies with its working config intact - an improvement over
    # the old ssh-side wipe, which hit the box before the installer even ran).
    rm -f "$HOME/.omp/agent/models.yml" "$HOME/.omp/agent/env" "$HOME/.omp/agent/managed-config.yml" "$HOME/.omp/agent/config.yml" \
      "$HOME/.omp/agent/extensions/codex-quota-gate.ts" "$HOME/.omp/agent/extensions/cooldown-watch.ts" \
      ${lib.concatMapStringsSep " " (name: "\"$HOME/.omp/agent/skills/${name}/SKILL.md\"") (lib.attrNames cfg.effectiveFleetSkills)}
    log "cleared installer-owned config (binary pinned by section 1; sessions, history and hand-added MCP servers kept)"

    # --- 1. the pinned omp binary ---------------------------------------------------
    # Pinned to the fleet's nixpkgs version so installed boxes speak the same models.yml
    # dialect the hub generates. Resolves the prebuilt for this OS/arch from the build
    # service and verifies its sha256 before installing (glibc/musl + arch detection
    # match the upstream installer's rules). EXACT version equality (not grep -q like
    # the old check, where pin 18.18.1 substring-matched a self-updated 18.18.1x):
    # mismatch (older, or omp's self-update drifted) re-downloads the pinned build -
    # a re-run of this script IS the update path.
    case "$(uname -s)" in
      Linux)  P=linux ;;
      Darwin) P=darwin ;;
      *)      die "unsupported OS: $(uname -s)" ;;
    esac
    case "$(uname -m)" in
      x86_64|amd64) A=x86_64 ;;
      arm64|aarch64) A=arm64 ;;
      *) die "unsupported architecture: $(uname -m)" ;;
    esac
    if [ "$P" = linux ] && { [ -f /etc/alpine-release ] || { have ldd && ldd --version 2>&1 | grep -qi musl; }; }; then
      P=linux-musl
    fi
    TARGET="$P-$A"

    HAVE_VER=""
    if [ -x "$INSTALL_DIR/omp" ]; then
      # `omp --version` prints `omp/<version>`; strip to the bare version and
      # compare the WHOLE string (substring matching let 18.18.1x pass as 18.18.1).
      HAVE_VER="$("$INSTALL_DIR/omp" --version 2>/dev/null | sed -n 's|^omp/||p' | head -n 1)"
    fi
    if [ "$HAVE_VER" = "$OMP_VERSION" ]; then
      log "omp $OMP_VERSION already at $INSTALL_DIR/omp - skipping the download"
    else
      [ -n "$HAVE_VER" ] && log "existing omp v$HAVE_VER != fleet pin v$OMP_VERSION - replacing it"
      log "installing omp v$OMP_VERSION for $TARGET into $INSTALL_DIR"
      mkdir -p "$INSTALL_DIR"
      API_URL="$BUILD_URL/api/products/omp/versions/$OMP_VERSION/$TARGET"
      if have python3; then
        # resolve -> download -> verify -> move, all in python (no curl/jq needed).
        python3 - "$API_URL" "$INSTALL_DIR" <<'OMPI_FETCH_EOF' || die "the omp fetch failed from $API_URL"
    import sys, json, hashlib, urllib.request, os
    api, destdir = sys.argv[1], sys.argv[2]
    def get(url):
        req = urllib.request.Request(url, headers={"User-Agent": "curl/8.5.0"})
        return urllib.request.urlopen(req, timeout=180).read()
    meta = json.loads(get(api).decode())
    f = meta["file"]; url = meta["download"]
    data = get(url)
    if hashlib.sha256(data).hexdigest() != f["sha256"]:
        sys.exit("sha256 mismatch for " + f["name"])
    tmp = os.path.join(destdir, ".omp.download")
    open(tmp, "wb").write(data)
    os.chmod(tmp, 0o755)
    os.replace(tmp, os.path.join(destdir, "omp"))
    print("downloaded", f["name"])
    OMPI_FETCH_EOF
      else
        # curl/wget + sha256sum path: fetch the manifest, pull name/sha/url without jq
        # (the response is flat JSON; a tiny grep/sed extracts the three string fields).
        MANIFEST="$( (have curl && curl -fsSL "$API_URL") || (have wget && wget -q -O - "$API_URL") )" \
          || die "the omp manifest fetch failed from $API_URL"
        BINARY="$(printf '%s' "$MANIFEST" | tr -d '\n' | sed -n 's/.*"file":{[^}]*"name":"\([^"]*\)".*/\1/p')"
        EXPECTED_SHA="$(printf '%s' "$MANIFEST" | tr -d '\n' | sed -n 's/.*"sha256":"\([0-9a-f]\{64\}\)".*/\1/p')"
        DOWNLOAD_URL="$(printf '%s' "$MANIFEST" | tr -d '\n' | sed -n 's/.*"download":"\([^"]*\)".*/\1/p' | sed 's#\\u0026#\&#g')"
        [ -n "$EXPECTED_SHA" ] && [ -n "$DOWNLOAD_URL" ] || die "could not parse the build manifest from $API_URL"
        DL="$INSTALL_DIR/.omp.download.$$"
        ( have curl && curl -fsSL --connect-timeout 10 --max-time 300 "$DOWNLOAD_URL" -o "$DL" ) \
          || ( have wget && wget -q -T 300 -O "$DL" "$DOWNLOAD_URL" ) \
          || die "the omp binary download failed"
        ACTUAL_SHA="$( (sha256sum "$DL" || shasum -a 256 "$DL") 2>/dev/null | cut -d' ' -f1 )"
        [ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] || { rm -f "$DL"; die "sha256 mismatch for $BINARY"; }
        chmod 755 "$DL"; mv -f "$DL" "$INSTALL_DIR/omp"
      fi
      [ -x "$INSTALL_DIR/omp" ] || die "install produced no binary at $INSTALL_DIR/omp"
    fi
    # An omp earlier on PATH (brew, bun -g, ...) keeps winning over this install.
    ACTIVE_OMP="$(command -v omp 2>/dev/null || true)"
    # Same file? `-ef` is bash-only (the script must survive `curl | sh` on dash). stat
    # -c is GNU (BSD stat uses -f), so if either stat fails the check just stays quiet.
    if [ -n "$ACTIVE_OMP" ] && [ -e "$INSTALL_DIR/omp" ]; then
      A_ID="$(stat -c '%d:%i' "$ACTIVE_OMP" 2>/dev/null || true)"
      B_ID="$(stat -c '%d:%i' "$INSTALL_DIR/omp" 2>/dev/null || true)"
      if [ -n "$A_ID" ] && [ -n "$B_ID" ] && [ "$A_ID" != "$B_ID" ]; then
        log "NOTE: 'omp' resolves to $ACTIVE_OMP, not this install - remove it or put $INSTALL_DIR first on PATH."
      fi
    fi

    # --- 2. the config nix generates ---------------------------------------------------
    # The minted per-device key (section 0) IS this box's omniroute credential - no
    # baked installer fallback exists (owner ruling 2026-11-15; the install already
    # died if the mint failed, so OMPI_MINT_KEY is non-empty by here). Providers the
    # hub does NOT route through the mint keep the sops-baked key the renderer
    # envsubst'd into this script ($OMPI_<PROV>_API_KEY; apiKeyFiles/fileApiKeys
    # source). No third override stage: omp-deploy stopped minting client-side (same
    # day, owner rule "the same thing as the curl command") so EVERY caller resolves
    # its key exactly one way.
    # The result is written into models.yml as a LITERAL, not as an env reference:
    # models.yml is what reaches omp over a non-interactive `ssh host omp` (no rc
    # file runs there), and the fork's apiKey spelling resolves an env NAME first
    # then falls back to the literal (this module's header).
    mkdir -p "$HOME/.omp/agent"
    chmod 700 "$HOME/.omp/agent"
    ${lib.concatMapStringsSep "\n"
      (pname: let
        up = lib.toUpper pname;
        minted = pname == "omniroute" && cfg.bootstrap.mintUrl != null;
      in ''
        ${
          if minted
          then ''OMPI_KEY_${up}="$OMPI_MINT_KEY"''
          else ''
            # envsubst fills the RHS at render time:
            OMPI_KEY_${up}="$OMPI_${up}_API_KEY"''
        }
      '')
      cfg.bootstrap.providers}
    # Keys were substituted into this script by the hub's renderer (envsubst from sops),
    # so the heredocs below are QUOTED - nothing here expands, nothing logs a secret.
    # (Heredoc bodies/terminators are indented like the rest of this Nix indented string:
    # nix strips the common indent, so bash and the emitted files still see column 0.)
    # The @@OMPI_<PROV>_API_KEY@@ sigils below mark where each resolved key goes:
    # envsubst ignores that spelling (no $) and the quoted heredoc never expands it, so
    # only the sed pass after the heredoc touches it. Gateway keys are [A-Za-z0-9.-], so
    # no sed metacharacter can ride in through them.
    {
      echo '# GENERATED BY the fleet hub omp bootstrap installer (modules/services/omp.nix).'
      echo '# Re-run the installer to update; edits are overwritten.'
      cat <<'OMPI_MODELS_EOF'
    ${lib.generators.toYAML {} {providers = bootstrapProvidersYaml;}}
    OMPI_MODELS_EOF
    } > "$HOME/.omp/agent/models.yml"
    ${lib.concatMapStringsSep "\n"
      (pname: let
        up = lib.toUpper pname;
      in ''
        sed -i "s|@@OMPI_${up}_API_KEY@@|$OMPI_KEY_${up}|" "$HOME/.omp/agent/models.yml"
      '')
      cfg.bootstrap.providers}
    # The same values, machine-readable for anything that wants them from the env (rc
    # files source this; interactive omp still prefers models.yml).
    {
      ${lib.concatMapStringsSep "\n"
      (pname: let
        up = lib.toUpper pname;
      in ''printf 'OMPI_${up}_API_KEY=%s\n' "$OMPI_KEY_${up}"'')
      cfg.bootstrap.providers}
    } > "$HOME/.omp/agent/env"
    ${lib.optionalString (cfg.bootstrap.mcpUrl != null) ''
        # --- 2b. the fleet web-search MCP server -----------------------------------------
        # The gate is the hub's funnel /install/mcp (X-Mcp-Token), the SAME gate the
        # mcp-perplexity daemon documents; the token is envsubst'd in at render (it is
        # in the endpoint's allowlist via the server module's apiKeys entry). omp sends
        # mcp.json header values VERBATIM (no dollar-brace expansion, measured
        # 2026-11-15), so the token is written literally into this box's 0600 mcp.json.
        # The @@MCP_TOKEN@@ sigil (no $) survives envsubst + the quoted heredoc; only
        # the sed fills it, so the token never rides the script's argv/log and gateway
        # tokens' charset is sed-safe ([A-Za-z0-9._-]). MERGE semantics (owner ask
        # 2026-12-04: hand-added MCP servers must survive re-deploys): the installer
        # re-asserts ONLY its own `perplexity` key into the existing mcp.json (same
        # doctrine as the nix side's omp-mcp-merge unit, which deep-merges declared
        # servers over the user file); every other key the user (or /mcp add) put there
        # is kept untouched. An unparseable existing file is backed up and replaced -
        # not ours to interpret, same as the nix merge unit. python3 (stdlib json) is
        # the merger, jq the fallback; with neither we can only do the old wholesale
        # overwrite, and say so.
        OMPI_MCP_URL=${lib.escapeShellArg cfg.bootstrap.mcpUrl}
        OMPI_MCP_TOKEN="$MCP_PERPLEXITY_TOKEN"
        OMPI_MCP_TARGET="$HOME/.omp/agent/mcp.json"
        OMPI_MCP_FRAG="$HOME/.omp/agent/.mcp.json.installer.$$"
        cat > "$OMPI_MCP_FRAG" <<'OMPI_MCP_EOF'
      {"mcpServers":{"perplexity":{"type":"http","url":"@@MCP_URL@@","headers":{"X-Mcp-Token":"@@MCP_TOKEN@@"}}}}
      OMPI_MCP_EOF
        sed -i "s|@@MCP_URL@@|$OMPI_MCP_URL|; s|@@MCP_TOKEN@@|$OMPI_MCP_TOKEN|" "$OMPI_MCP_FRAG"
        OMPI_MCP_MERGED=""
        if have python3; then
          OMPI_MCP_MERGED="$(OMPI_MCP_TARGET="$OMPI_MCP_TARGET" OMPI_MCP_FRAG="$OMPI_MCP_FRAG" python3 - <<'OMPI_MCP_MERGE_EOF'
      import json, os
      target, frag = os.environ["OMPI_MCP_TARGET"], os.environ["OMPI_MCP_FRAG"]
      with open(frag) as f:
          fleet = json.load(f)
      current = {}
      if os.path.exists(target):
          try:
              with open(target) as f:
                  current = json.load(f)
              if not isinstance(current, dict):
                  raise ValueError("not an object")
          except Exception:
              # Unparseable is not ours to interpret - back it up, start from the fragment.
              os.replace(target, target + ".omp-installer-backup")
              current = {}
      servers = current.setdefault("mcpServers", {})
      # Shallow per-server-key merge: the fleet key is re-asserted (overwritten),
      # every other key the user added survives verbatim.
      servers.update(fleet.get("mcpServers", {}))
      print(json.dumps(current, indent=2))
      OMPI_MCP_MERGE_EOF
        )" || OMPI_MCP_MERGED=""
        fi
        if [ -z "$OMPI_MCP_MERGED" ] && have jq; then
          if [ -s "$OMPI_MCP_TARGET" ] && jq -e . "$OMPI_MCP_TARGET" >/dev/null 2>&1; then
            OMPI_MCP_MERGED="$(jq -s '.[0] * .[1]' "$OMPI_MCP_TARGET" "$OMPI_MCP_FRAG")" || OMPI_MCP_MERGED=""
          else
            [ -f "$OMPI_MCP_TARGET" ] && cp -f "$OMPI_MCP_TARGET" "$OMPI_MCP_TARGET.omp-installer-backup" 2>/dev/null || true
            OMPI_MCP_MERGED="$(cat "$OMPI_MCP_FRAG")"
          fi
        fi
        if [ -n "$OMPI_MCP_MERGED" ]; then
          printf '%s\n' "$OMPI_MCP_MERGED" > "$OMPI_MCP_TARGET"
        else
          # No python3 and no jq: the old wholesale overwrite is all this box can get -
          # back the existing file up first so a hand-added server is recoverable.
          [ -s "$OMPI_MCP_TARGET" ] && cp -f "$OMPI_MCP_TARGET" "$OMPI_MCP_TARGET.omp-installer-backup" 2>/dev/null || true
          cp -f "$OMPI_MCP_FRAG" "$OMPI_MCP_TARGET"
          log "NOTE: no python3/jq - mcp.json was OVERWRITTEN (previous file moved to mcp.json.omp-installer-backup)"
        fi
        rm -f "$OMPI_MCP_FRAG"
        chmod 600 "$OMPI_MCP_TARGET"
        [ -n "$OMPI_MCP_TOKEN" ] && log "web search: the perplexity MCP gate is wired into mcp.json"
    ''}
    # --- 2c. the codex quota gate ------------------------------------------------------
    # The fleet's codex-quota-gate extension (modules/services/omp-codex-quota-gate.ts
    # is the single source - the SAME bytes nix links onto NixOS users' ~/.omp):
    # colored 5h Codex quota bar in the status line and opt-in pacing against a
    # budget line. /codex-usage shows the bar, and /codex-usage on|off toggles
    # pacing for the whole session, including subagents. omp scans its native
    # ~/.omp/agent/extensions dir at startup. The quoted heredoc makes the file's
    # backticks/$ sequences land verbatim. An installer-owned file: re-runs
    # rewrite it (and omp-deploy pre-cleans it), hand edits are expected to be
    # lost - disable with omp's disabledExtensions setting instead of editing.
    mkdir -p "$HOME/.omp/agent/extensions"
    cat > "$HOME/.omp/agent/extensions/codex-quota-gate.ts" <<'OMPI_GATE_EOF'
    ${codexQuotaGateSource}
    OMPI_GATE_EOF
    chmod 644 "$HOME/.omp/agent/extensions/codex-quota-gate.ts"
    log "codex quota gate installed: pacing defaults to off, /codex-usage on|off toggles it for the session and its subagents"
    # --- 2d. the cooldown watchdog -----------------------------------------------------
    # The fleet's cooldown-watch extension (modules/services/omp-cooldown-watch.ts
    # is the single source - the SAME bytes nix links onto NixOS users' ~/.omp):
    # OmniRoute's "all credentials ... are cooling down" rides inside a 200 SSE
    # stream, so omp's own status-based retry never fires on it and the turn dies
    # with a red banner; this extension waits the cooldown out (10 min patience,
    # 10s polls, Esc cancels) and resumes the session with a synthetic continue.
    # Same installer-owned-file semantics as the gate: re-runs rewrite it, omp's
    # disabledExtensions setting is the disable switch.
    cat > "$HOME/.omp/agent/extensions/cooldown-watch.ts" <<'OMPI_COOLDOWN_EOF'
    ${cooldownWatchSource}
    OMPI_COOLDOWN_EOF
    chmod 644 "$HOME/.omp/agent/extensions/cooldown-watch.ts"
    log "cooldown watchdog installed: gateway cooldowns auto-resume instead of ending the turn"
    ${bootstrapSkillsSection}
    cat > "$HOME/.omp/agent/managed-config.yml" <<'OMPI_CONFIG_EOF'
    ${bootstrapConfigYaml}
    OMPI_CONFIG_EOF
    # models.yml carries the provider key(s); env repeats them for env-style callers.
    chmod 600 "$HOME/.omp/agent/models.yml" "$HOME/.omp/agent/env" "$HOME/.omp/agent/managed-config.yml"
    # The managed overlay is only READ when PI_CONFIG_FILES is exported - the rc
    # lines below cover login shells, but a daemon (herdr/paseo/systemd) or a
    # session that predates the install spawns omp without it, and the bundle
    # default then rules: retry.maxRetries=10 (cli.js schema, measured
    # 19.2.1 - "Retry failed after 10 attempts: ECONNRESET" on an omp-deploy
    # box, 2026-12-01: during a gateway restart-storm every live connection
    # resets, 10 fast backoff attempts ride ~2 min of it and give up while the
    # wedge still holds). So ALSO write omp's NATIVE user config - read
    # unconditionally, no env needed - and do it UNCONDITIONALLY (owner ask
    # 2026-12-01): the installer owns this file, a re-run overwrites it wholesale exactly like
    # models.yml/mcp.json/managed-config.yml already do, and hand edits there
    # are expected to be lost (personal tweaks belong in a file the fleet
    # does not own - or on a NixOS box, in the module). Fleet retry policy
    # (retry.maxRetries 1000, see retrySection) then survives every spawn path.
    cp "$HOME/.omp/agent/managed-config.yml" "$HOME/.omp/agent/config.yml"
    log "~/.omp/agent/config.yml overwritten from the fleet render (retry policy loads without PI_CONFIG_FILES)"
    chmod 600 "$HOME/.omp/agent/config.yml"

    ${lib.optionalString (cfg.bootstrap.pullUrl != null) ''
      # --- 2f. the self-updater ------------------------------------------------------------
      # omp-update re-pulls THIS hub's current rendered installer through the
      # bootstrap-installers `update` gate (funnel /install/update, its own header
      # token - mint-proxy doctrine: the enrollment token never lands on boxes) and
      # runs it, so one command on any deployed box resyncs binary pin + config +
      # extensions + skills to exactly what the hub ships now (owner ask 2026-12-15:
      # roll changes out to already-deployed machines without ssh). The token + URL
      # are literals here: envsubst filled the token at hub render (allowlist via
      # bootstrapInstallers.apiKeys) and pullUrl is a nix string. The fetch is to a
      # FILE, not a pipe: an empty/failed fetch must never exec (the retries die
      # loudly with the current install untouched - the wipe lives INSIDE the
      # pulled script, after a successful fetch). Retry doctrine: owner ask
      # 2026-12-08 (funnel cooldown blips), same 30x/10s patience as omp-deploy.
      OMPI_UPD_NEW="$INSTALL_DIR/.omp-update.new.$$"
      cat > "$OMPI_UPD_NEW" <<'OMPI_UPD_EOF'
      #!/bin/sh
      # GENERATED by the fleet hub's omp bootstrap installer (modules/services/omp.nix,
      # section 2f). Re-pulls the hub's CURRENT installer and runs it: re-run IS the
      # update, from the box itself. Session data and hand-added MCP servers survive;
      # everything installer-owned is rewritten (see the pulled script's 0z section).
      set -u
      OMPI_UPD_URL=${lib.escapeShellArg cfg.bootstrap.pullUrl}
      # The install dir is resolved at RUN time (not baked): this script may be
      # re-run by a pulled installer, and an OMPI_INSTALL_DIR override that was
      # live at the old install must still be honored now. The export below pins
      # the pulled installer to the SAME dir this command lives in, so an update
      # always replaces THIS omp even when the calling shell never sourced the
      # rc's export.
      OMPI_UPD_DIR="''${OMPI_INSTALL_DIR:-$HOME/.omp/bin}"
      OMPI_UPD_TOKEN='$BOOTSTRAP_OMP_UPDATE_TOKEN'
      have() { command -v "$1" >/dev/null 2>&1; }
      OMPI_UPD_TMP="$HOME/.omp/agent/.omp-update.$$"
      rm -f "$OMPI_UPD_TMP"
      OMPI_UPD_TRIES=0
      while : ; do
        if have curl; then
          curl -fsSL -H "X-Omp-Update-Token: $OMPI_UPD_TOKEN" --connect-timeout 10 --max-time 120 "$OMPI_UPD_URL" -o "$OMPI_UPD_TMP" || rm -f "$OMPI_UPD_TMP"
        elif have wget; then
          wget -q -T 120 --header="X-Omp-Update-Token: $OMPI_UPD_TOKEN" -O "$OMPI_UPD_TMP" "$OMPI_UPD_URL" || rm -f "$OMPI_UPD_TMP"
        elif have python3; then
          OMPI_UPD_URL="$OMPI_UPD_URL" OMPI_UPD_TOKEN="$OMPI_UPD_TOKEN" python3 - "$OMPI_UPD_TMP" <<'OMPI_UPD_FETCH_EOF'
      import os, sys, urllib.request
      req = urllib.request.Request(os.environ["OMPI_UPD_URL"], headers={
          "X-Omp-Update-Token": os.environ["OMPI_UPD_TOKEN"],
          "User-Agent": "curl/8.5.0",
      })
      data = urllib.request.urlopen(req, timeout=30).read()
      if not data.strip():
          sys.exit("empty response")
      with open(sys.argv[1], "wb") as f:
          f.write(data)
      OMPI_UPD_FETCH_EOF
          [ -s "$OMPI_UPD_TMP" ] || rm -f "$OMPI_UPD_TMP"
        else
          printf 'omp-update: need curl, wget or python3 to reach the hub\n' >&2
          exit 1
        fi
        [ -s "$OMPI_UPD_TMP" ] && break
        OMPI_UPD_TRIES=$((OMPI_UPD_TRIES + 1))
        if [ "$OMPI_UPD_TRIES" -ge 30 ]; then
          printf 'omp-update: hub fetch failed 30 times (offline? token rotated?) - giving up, current install untouched\n' >&2
          exit 1
        fi
        printf 'omp-update: fetch failed (try %s/30) - retrying in 10s\n' "$OMPI_UPD_TRIES" >&2
        sleep 10
      done
      printf 'omp-update: hub installer fetched - re-running it (it reports the fleet pin)\n'
      # The export pins the target dir (OMPI_UPD_DIR) onto the pulled installer.
      OMPI_INSTALL_DIR="$OMPI_UPD_DIR" sh "$OMPI_UPD_TMP"
      OMPI_UPD_RC=$?
      rm -f "$OMPI_UPD_TMP"
      exit $OMPI_UPD_RC
      OMPI_UPD_EOF
        mkdir -p "$INSTALL_DIR"   # a pin-match run skipped section 1's mkdir
        chmod 755 "$OMPI_UPD_NEW"
        # mv (not cat >): an omp-update already RUNNING is a shell reading its own
        # file lazily, and a truncate-in-place rewrite corrupts it mid-execution -
        # the pulled installer replacing its caller is the normal case here.
        mv -f "$OMPI_UPD_NEW" "$INSTALL_DIR/omp-update"
        log "self-updater installed: 'omp-update' resyncs this box with the hub anytime"
    ''}
    # --- 3. PATH + the overlay pin ------------------------------------------------------
    # PI_CONFIG_FILES points omp at the managed overlay (docs/config-usage.md layering:
    # it outranks the user's global config.yml but yields to --model//model), mirroring
    # the nix wrapper's export of /etc/omp/config.yml. Appended to both rc files, same
    # marker-guarded doctrine as the hub's machine.sh.
    for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
      grep -q 'omp bootstrap installer' "$rc" 2>/dev/null && continue
      {
        echo ""
        echo '# added by the fleet hub omp bootstrap installer'
        echo "export PATH=\"$INSTALL_DIR:\$PATH\""
        echo 'export PI_CONFIG_FILES="$HOME/.omp/agent/managed-config.yml"'
        echo '[ -f "$HOME/.omp/agent/env" ] && . "$HOME/.omp/agent/env"'
      } >>"$rc"
      log "PATH + PI_CONFIG_FILES appended to $rc"
    done

    # --- 4. smoke ------------------------------------------------------------------------
    "$INSTALL_DIR/omp" --version || die "the installed binary does not run"
    export PI_CONFIG_FILES="$HOME/.omp/agent/managed-config.yml"
    ${lib.concatMapStringsSep "\n"
      (pname: ''export OMPI_${lib.toUpper pname}_API_KEY="$OMPI_KEY_${lib.toUpper pname}"'')
      cfg.bootstrap.providers}
    if "$INSTALL_DIR/omp" models >/dev/null 2>&1; then
      log "catalogue reachable - run 'omp' in a NEW shell (or source your rc) to start"
    else
      log "NOTE: 'omp models' could not list (network? key? the gateway?) - inspect with: $INSTALL_DIR/omp models"
    fi
  '';

  # Provider keys exported from their sops mounts (see pi.nix for why env and
  # not a store-side !command: the value never touches the store, and the
  # discovery HTTP request builds it too). nodejs on PATH mirrors piWrapper
  # (legion5 2026-11-05: `spawn npm ENOENT` when a harness self-installs a
  # declared package).
  #
  # NODE_EXTRA_CA_CERTS is load-bearing (legion5 2026-11-05): omp embeds a Bun
  # runtime that ships Bun's bundled Mozilla roots and ignores NixOS's trust
  # store, so omniroute's model-list probe died with "unable to get local
  # issuer certificate" (the provider vanishes from `omp models` with only a
  # warn line in ~/.omp/logs). The generated /etc/ssl bundle carries the fleet
  # CA that signs omniroute.hp; futurelab answers with a publicly trusted cert
  # and proved unaffected.
  # The fleet's codex-quota-gate extension: ONE source file next to this module
  # (owner's container original, extended with the /codex-usage on|off hold
  # toggle, the colored status bar and the env-name apiKey resolution the fleet
  # render needs). Delivered as ~/.omp/agent/extensions/codex-quota-gate.ts by
  # the NixOS tmpfiles link below AND written by the bootstrap installer, so
  # every omp on every host and every curl|sh/omp-deploy box carries it
  # (AGENTS.md rule 2: one copy, two installers of the same bytes).
  codexQuotaGateSource = builtins.readFile ./omp-codex-quota-gate.ts;

  # The cooldown-watch extension: same one-file-two-paths doctrine as the gate.
  # It exists because OmniRoute's "all credentials ... are cooling down" answer
  # arrives INSIDE a 200 SSE stream, so omp's status-based retryability check
  # never fires on it and the turn dies with a banner instead of waiting the
  # ~10-30s cooldown out (measured on the J3011 2026-12-08; the header of
  # ./omp-cooldown-watch.ts has the full saga).
  cooldownWatchSource = builtins.readFile ./omp-cooldown-watch.ts;

  # Fleet-managed omp skills: the same one-source-two-delivery-paths doctrine as
  # the extensions above (AGENTS.md rule 2), so a curl|sh/omp-deploy box carries
  # the same skills as a NixOS host (owner ruling 2026-12-15 after `deslop` was
  # found missing on a deploy box - it had lived only in the owner's legion5
  # home). Adding a fleet skill: drop ./omp-skills/<name>/SKILL.md, name it
  # below; the tmpfiles feed, the bootstrap installer and omp-deploy's
  # pre-clean list all pick it up from this attrset. `builtinFleetSkills` and
  # `fleetSkills` both default {} (attrsOf default trap, AGENTS.md), and the
  # EFFECTIVE set is builtin // fleetSkills, so a host or hub can override one
  # skill's bytes or add a new one without the other vanishing.
  builtinFleetSkills = {
    deslop = builtins.readFile ./omp-skills/deslop/SKILL.md;
  };

  # Every delivery path writes the SAME bytes: exactly one trailing newline per
  # SKILL.md (writeText adds none, so a host-set skill string missing its final
  # \n would produce a different file than the installer's heredoc needs - the
  # heredoc REQUIRES one or OMPI_SKILL_EOF fuses onto the last line and swallows
  # the rest of the installer). Normalize once, use on both paths.
  fleetSkillText = name: let
    body = cfg.effectiveFleetSkills.${name};
  in
    body + lib.optionalString (!lib.hasSuffix "\n" body) "\n";

  # The installer's skills section: one quoted heredoc per fleet skill, same
  # installer-owned semantics as the extensions (a re-run rewrites; hand edits
  # are expected to be lost; omp-deploy pre-cleans exactly these files). Built
  # by EXPLICIT \n CONCATENATION, not ''-chunks: the heredoc terminator must
  # land at column 0, where a ''-chunk's indent-stripping cannot guarantee it.
  bootstrapSkillsSection =
    lib.concatMapStrings
    (name: let
      t = "$HOME/.omp/agent/skills/${name}";
    in
      "# --- 2e. fleet skill: ${name} -------------------------------------------------\n"
      + "mkdir -p \"${t}\"\n"
      + "cat > \"${t}/SKILL.md\" <<'OMPI_SKILL_EOF'\n"
      + fleetSkillText name
      + "OMPI_SKILL_EOF\n"
      + "chmod 644 \"${t}/SKILL.md\"\n"
      + "log \"fleet skill installed: ${name}\"\n")
    (lib.attrNames cfg.effectiveFleetSkills);

  # The /etc mount the NixOS tmpfiles links point at: same store-realization
  # trick as agent-documents' /etc/agent-skills (a tmpfiles rule naming a bare
  # /nix/store path does not realize it, so the source could be missing at first
  # activation and vanish on GC). linkFarm names with a slash build nested dirs,
  # so each skill arrives as <name>/SKILL.md - omp's scan root layout.
  fleetSkillsEtc = pkgs.linkFarm "omp-fleet-skills" (
    map (name: {
      name = "${name}/SKILL.md";
      path = pkgs.writeText "omp-fleet-skill-${name}" (fleetSkillText name);
    }) (lib.attrNames cfg.effectiveFleetSkills)
  );

  # PI_CONFIG_FILES is also exported globally in environment.variables below:
  # Herdr's resume path runs the resolved bun argv directly, bypassing the
  # wrapper, so the wrapper-only export never reached restored agent panes.
  # The mnemopi overlay is a render-time sops template (secretOwner-readable)
  # because mnemopi's embeddingApiKey resolver has no !command support - only
  # the env fallback used to carry the key, and that env is lost on resume.
  piConfigFiles =
    "/etc/omp/config.yml"
    + lib.optionalString cfg.omnirouteMemory.enable ":${config.sops.templates."omp-mnemopi.yml".path}";

  ompWrapper = pkgs.writeShellScriptBin "omp" ''
    export NODE_EXTRA_CA_CERTS="''${NODE_EXTRA_CA_CERTS:-${caBundle}}"
    ${lib.concatMapStringsSep "\n" (
        pname: let
          p = cfg.providers.${pname};
        in ''export OMPI_${lib.toUpper pname}_API_KEY="$(cat ${config.sops.secrets.${p.apiKeySecret}.path} 2>/dev/null || true)"''
      )
      (lib.attrNames cfg.providers)}
    ${lib.optionalString cfg.omnirouteMemory.enable ''
      export MNEMOPI_EMBEDDING_API_KEY="$OMPI_OMNIROUTE_API_KEY"
    ''}
    export PI_CONFIG_FILES=${lib.escapeShellArg piConfigFiles}
    # python3 on the PATH for omp's Python `eval` cell (it execs a PATH python3;
    # servers carry none - owner report on the hermes twin 2026-12-19, same fix
    # here so root's omp gets Python eval too).
    export PATH="${pkgs.python3}/bin:${pkgs-unstable.nodejs}/bin:''${PATH}"
    exec ${cfg.package}/bin/omp "$@"
  '';

  providerSubmodule = {...}: {
    options = {
      baseUrl = mkOption {
        type = types.str;
        example = "https://omniroute.hp/v1";
        description = "Provider base URL; discovery appends /v1/models to it.";
      };

      apiKeySecret = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "omniroute_api_key";
        description = "Name in sops.secrets mounted and referenced by models.yml as a `!cat` command config value (also exported as OMPI_<PROVIDER>_API_KEY by the omp wrapper for compatibility); null = keyless provider (local servers).";
      };

      api = mkOption {
        type = types.enum ["openai-completions" "openai-responses" "anthropic-messages"];
        default = cfg.defaultApi;
        description = "Wire API the provider's models speak (models.yml provider-level `api`).";
      };

      discovery = mkOption {
        type = types.attrsOf types.anything;
        default = {};
        example = {type = "openai-models-list";};
        description = "omp built-in runtime discovery block; {} disables discovery for this provider.";
      };

      models = mkOption {
        type = types.attrsOf (types.submodule (_: {
          options = {
            id = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Wire model id; defaults to the attribute name.";
            };
            contextWindow = mkOption {
              type = types.nullOr types.ints.positive;
              default = null;
              description = "models.yml contextWindow; null leaves omp's default.";
            };
            maxTokens = mkOption {
              type = types.nullOr types.ints.positive;
              default = null;
              description = "models.yml maxTokens; null leaves omp's default.";
            };
            input = mkOption {
              type = types.nullOr (types.listOf types.str);
              default = null;
              description = "Input modalities; null omits the field.";
            };
            reasoning = mkOption {
              type = types.nullOr types.bool;
              default = null;
              description = "Whether the model accepts thinking; null omits the field.";
            };
            thinkingLevels = mkOption {
              type = types.listOf types.str;
              default = [];
              description = "The model's effort surface (shared catalog thinkingLevels); [] emits no thinking block and inherits omp's bundled ladder.";
            };
            cost = mkOption {
              type = types.nullOr (types.attrsOf types.number);
              default = null;
              description = "Flat price override (input/output/cacheRead/cacheWrite per MTok); null inherits omp's bundled reference.";
            };
          };
        }));
        default = {};
        description = "Static model rows for this provider; {} with a discovery block means fully discovery-driven.";
      };

      modelOverrides = mkOption {
        type = types.attrsOf types.attrs;
        default = {};
        example = lib.literalExpression "ompGatewayModelOverrides";
        description = ''
          omp's provider-level `modelOverrides`: patches merged over every row
          of this provider (static or discovered, keyed by the model id as this
          provider spells it). MODULES.services.omp.ompGatewayModelOverrides
          renders the fleet catalog's thinking surfaces into omp's `thinking:` +
          wire compat for the gateway provider.
        '';
      };
    };
  };
in {
  options.MODULES.services.omp = {
    enable = mkEnableOption ''
      oh-my-pi (the `omp` terminal coding agent, a pi fork) with a fully
      declarative model catalogue: /etc/omp/models.yml symlinked into every
      configured user's ~/.omp/agent, provider keys exported as OMPI_<NAME>_API_KEY
      by the module's omp wrapper from sops mounts, and the default model pinned
      through a PI_CONFIG_FILES settings overlay.
    '';

    package = mkOption {
      type = types.package;
      # buildInputs fix (measured 2026-11-09 at nixpkgs-unstable f4a03c008967): omp's
      # pi-natives cargo crate links zstd-sys and onig_sys against system libraries, and
      # the nixpkgs expression omits both - the build dies in the first crate that probes
      # pkg-config ("system library `libzstd` required by crate `zstd-sys` was not
      # found", then oniguruma). cache.nixos.org had no omp build at this rev, so nobody
      # upstream hit it. Drop the override once the pin's expression lists zstd +
      # oniguruma (and substitutes come back).
      default =
        pkgs-unstable.omp.overrideAttrs
        (
          final: prev: {
            buildInputs =
              (prev.buildInputs or [])
              ++ [
                pkgs-unstable.zstd
                pkgs-unstable.oniguruma
              ];
            # The mid-stream-error retry patches (owner asks 2026-11-30: "make sure
            # omp keeps retrying when it gets an error like this", twice - two
            # different transient failures the shipped classifier files as fatal).
            #
            # (1) OmniRoute's stream-readiness detector answers a stalled/aborted
            # futurelab stream with "Stream ended before producing a non-ping SSE
            # event" - delivered as an SSE error AFTER the keepalive frame already
            # committed HTTP 200, so omp records the turn with NO status. omp's
            # classifier derives UNKNOWN from such a message, and the retry loop
            # only retries Retry-After/Transient/UsageLimit -> the turn DIED on a
            # fully transient failure (session 01a22c28, 2026-11-30 12:15:58,
            # while the gateway's own log shows the upstream completing a retry
            # seconds later). Fix: add OmniRoute's phrasing to the bundle's own
            # transient-stream-drop list lKi (used by BOTH the message classifier
            # and the transport drop checks).
            #
            # (2) "499 Client Closed Request" (owner report 2026-11-30 23:5x): a
            # proxy between omp and the gateway (nginx/CF edge/traefik, whose 499
            # reason phrase this is) dropping the connection mid-request. omp's
            # status classifier qKi() buckets ALL 400-499 as invalid_request_error
            # and the retry gate rDe() (>=500||408||429) returns it un-retried -
            # banner up, turn dead, although the very same bundle synthesizes
            # 499/request_aborted for ITS OWN client-closes, i.e. upstream knows
            # 499 means "a connection ended", not "the request is bad". Fix: rDe()
            # gains ||e===499. Abort-safe, verified in 19.0.0's loop: a genuine
            # user-Esc takes the same synthetic 499 path, but the loop's next act
            # is the backoff sleep K2i(y,signal), which throws "Request was
            # aborted" the instant the (already-aborted) user signal is checked -
            # so a cancel still dies at once, while a proxy-side 499 on a live
            # signal rides out the backoff like any 503.
            #
            # Both anchors are unique in 19.0.0 and the build FAILS if upstream
            # drifts either - no silent un-patch. Revert when upstream ships a
            # configurable retry-status/pattern list.
            postInstall =
              (prev.postInstall or "")
              + ''
                cli="$out/lib/omp/packages/coding-agent/dist/cli.js"
                [ "$(grep -cF 'socket disconnected before secure tls connection/i' "$cli")" = 1 ] \
                  || { echo "omp retry patch: lKi anchor not unique - bundle drifted upstream" >&2; exit 1; }
                sed -i 's#socket disconnected before secure tls connection/i#socket disconnected before secure tls connection|stream ended before producing a non-ping sse event/i#' "$cli"
                grep -qF 'tls connection|stream ended before producing a non-ping sse event/i' "$cli" \
                  || { echo "omp retry patch: injection failed" >&2; exit 1; }
                # Literal-body anchor: `e>=500||e===408||e===429` (the minified
                # gate) occurs EXACTLY ONCE in the 19.0.0 bundle (measured) - the
                # source has it once (packages/utils/src/fetch-retry.ts, `status>=500||
                # status===408||status===429` at :529 in 19.2.1) and the bundle
                # inlines it once. A rename by the next bundle's minifier FAILS
                # THIS CHECK LOUDLY (that is the drift contract, not an accident);
                # do NOT "fix" it with a backreference regex - GNU sed blows its
                # backtracking budget over the 20 MB file (measured 2026-11-30).
                [ "$(grep -cF 'e>=500||e===408||e===429' "$cli")" = 1 ] \
                  || { echo "omp retry patch: retry-status gate anchor not unique - bundle drifted upstream" >&2; exit 1; }
                sed -i 's#e>=500||e===408||e===429#e>=500||e===408||e===429||e===499#' "$cli"
                grep -qF 'e>=500||e===408||e===429||e===499' "$cli" \
                  || { echo "omp retry patch: retry-status gate injection failed" >&2; exit 1; }
              '';
          }
        );
      defaultText = literalExpression ''
        pkgs-unstable.omp (buildInputs += zstd + oniguruma, see comment)
      '';
      description = "omp package the wrapper execs (nixpkgs-unstable; the nix store is read-only, so omp's own updater must stay off).";
    };

    users = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["akos"];
      description = "Users to give the symlinked catalogue, the wrapper, and readable key mounts.";
    };

    providers = mkOption {
      type = types.attrsOf (types.submodule providerSubmodule);
      default = defaultProviders;
      defaultText = literalExpression "the fleet gateway set (futurelab direct + omniroute discovery)";
      description = "Provider catalogue rendered as models.yml `providers:`.";
    };

    mcp.servers = mkOption {
      type = types.attrsOf types.attrs;
      default = {};
      example = {
        blender = {
          type = "stdio";
          command = "mcp-for-blender";
          args = ["--port" "9876"];
        };
      };
      description = ''
        omp's mcp.json dialect (mcpServers stdio/remote entries, keyed by
        server name): deep-merged into every managed ~/.omp/agent/mcp.json at
        activation (jq *), so servers added with /mcp add survive and named
        entries are re-asserted. MODULES.services.blender-mcp feeds the blender
        entry.
      '';
    };

    mcp.removeServers = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["ghidra"];
      description = ''
        The migration seam for RETIRED mcp.servers entries: the merge above is
        additive (jq *), so a name deleted from the managed fragment would
        survive forever in existing ~/.omp/agent/mcp.json. Naming a server here
        dels exactly that key under mcpServers at activation; user-added
        servers are never touched. Keep the entry until every fleet host has
        activated once with it.
      '';
    };

    fleetSkills = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = literalExpression "builtins.readFile ./my-skill/SKILL.md";
      description = ''
        Extra/override fleet-managed omp skills as name -> SKILL.md text,
        merged OVER the repo-vendored builtins (modules/services/omp-skills/;
        attrsOf default
        trap: both default {}, the merge happens in effectiveFleetSkills).
        Delivered like the builtins: /etc mount + L+ link on NixOS, heredoc in
        the bootstrap installer, pre-cleaned by omp-deploy.
      '';
    };

    effectiveFleetSkills = mkOption {
      type = types.attrsOf types.str;
      internal = true;
      default = lib.recursiveUpdate builtinFleetSkills cfg.fleetSkills;
      description = ''
        builtinFleetSkills // fleetSkills - the set every delivery path installs.
        Peers read this cross-host (the flake specialArgs) to know exactly which
        skill files an installer/omp-deploy run owns on a box.
      '';
    };

    browserNative = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether omp's built-in browser prelude (`browser.*` settings, on by
        default) stays enabled in the settings overlay. MODULES.services.playwrightMcp
        sets it false: while the prelude is callable, omp QUIETLY DROPS every
        recognized browser-automation MCP server (name `playwright`, the
        @playwright/mcp package pattern) at config load - docs/mcp-config.md -
        so a host that wires Playwright MCP must ship `browser.enabled: false`
        in the overlay to keep it. The overlay layer outranks the user's own
        config.yml, so the drop-filter stays off even if the user re-enabled
        the prelude locally.
      '';
    };

    defaultApi = mkOption {
      type = types.enum ["openai-completions" "openai-responses" "anthropic-messages"];
      default = "openai-completions";
      description = "Default wire API for provider entries and static models (both gateways front here speak OpenAI chat).";
    };

    omnirouteMemory.enable = mkEnableOption "Mnemopi session memory using FutureLab embeddings through OmniRoute (retained memory text is sent to the embedding endpoint)";

    defaultModel = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "omniroute/futurelab/qwen3.8-flash-next";
      description = ''
        modelRoles.default pin (provider/id). Null derives
        "omniroute/futurelab/<first static model>" from the futurelab provider
        - the fleet default since 2026-12-10 routes every host through the
        gateway; same deterministic-default doctrine as modules/services/pi.nix
        (omp's unpinned fallback is "first model with a valid key", an accident
        of attrset ordering).
      '';
    };

    defaultThinkingLevel = mkOption {
      type = types.enum ["minimal" "low" "medium" "high" "xhigh" "max"];
      default = "medium";
      description = ''
        The overlay's `defaultThinkingLevel` - the reasoning effort every managed
        omp session starts on (omp's own default is high; owner pinned the fleet
        to medium 2026-12-10). The overlay outranks the user config, so /settings
        or a `:level` model tag change it for the session only. The level must
        exist for the model served (futurelab/qwen3.8-flash-next implements
        low/medium/xhigh via the model catalog's reasoning_efforts).
      '';
    };

    smallModel = mkOption {
      type = types.nullOr types.str;
      default = defaultModel;
      defaultText = literalExpression "the derived defaultModel";
      description = "modelRoles.smol pin (omp's fast/background role). Null leaves it to omp.";
    };

    webSearchModel = mkOption {
      type = types.nullOr types.str;
      default = "web/searxng";
      example = null;
      defaultText = literalExpression ''"web/searxng"'';
      description = ''
        modelRoles.web pin: which catalog entry answers omp's native web_search.
        The whole web provider family (parallel, perplexity, searxng, public, ...)
        is catalog models `web/<id>`, and the web_search tool chains providers
        from the model ROLE `web` (measured on omp 18.18.1 2026-11-15:
        providers.webSearchOrder is legacy-migration input only - the ORDER the
        runner reads is the `web` role - while setting modelRoles.web flips the
        tool instantly, verified end-to-end through the PI_CONFIG_FILES overlay
        with `omp search`). Default pins the fleet's FREE self-hosted SearXNG
        (searxngEndpoint below); null leaves it to omp's own order (Parallel
        first, then paid hosted providers).
      '';
    };

    extraModelRoles = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = {
        "task" = "omniroute/codex/gpt-6.2-sol:high";
        "vision" = "omniroute/codex/gpt-6.2-sol:medium";
      };
      description = ''
        Additional omp `modelRoles` entries (role = "provider/model:effort";
        the effort suffix after the LAST colon is optional) merged into the
        settings overlay AND the bootstrap installer config INSIDE the
        modelRoles record - never via a top-level `//` (see the shallow-merge
        warning above overlayYaml). Merged LAST, so on name collision these
        values override the module's own `default` (defaultModel), `smol`
        (smallModel) and `web` (webSearchModel): the host's explicit map is
        authoritative for the names it lists, including `default`. {} keeps
        the roles entirely to the module's own pins.
      '';
    };

    searxngEndpoint = mkOption {
      type = types.nullOr types.str;
      default = "https://searx.hp";
      example = "http://127.0.0.1:8081";
      defaultText = literalExpression ''"https://searx.hp"'';
      description = ''
        omp's searxng.endpoint: the base URL of the SearXNG omp queries
        (it appends /search?format=json itself - do not add a path). The default
        is hp's tailnet router (step-ca cert, trusted fleet-wide through the
        generated /etc/ssl bundle the omp wrapper already exports as
        NODE_EXTRA_CA_CERTS; the fleet DNS resolves *.hp). Null omits the key.
      '';
    };

    fallbackChains = mkOption {
      type = types.attrsOf (types.listOf types.str);
      default = {};
      example = {
        "omniroute/codex/gpt-6.1-sol" = ["omniroute/futurelab/qwen3.8-flash-next"];
        "omniroute/futurelab/qwen3.8-flash-next" = ["futurelab/qwen3.8-flash-next"];
      };
      description = ''
        omp's `retry.fallbackChains` overlay: per-model ordered backups tried
        when the primary fails (provider/id spellings, same as defaultModel).
        The gateway route (omniroute/...) falls back to the SAME model at its
        upstream direct (futurelab/...), so an OmniRoute outage degrades to
        the Aqueduct endpoint instead of ending the session. {} leaves
        fallbacks entirely to the user's own config.yml.
      '';
    };

    secretOwner = mkOption {
      type = types.str;
      default =
        if cfg.users != []
        then builtins.head cfg.users
        else "root";
      defaultText = literalExpression "the first configured user";
      description = "Owner of the mounted provider API-key secrets; same doctrine as modules/services/pi.nix (a non-first-class service account must own its own key files). Must be one of users.";
    };

    secretGroup = mkOption {
      type = types.str;
      default = "users";
      example = "root";
      description = "Group of the mounted provider API-key secrets; see secretOwner.";
    };

    bootstrap = {
      enable = mkEnableOption ''
        the token-gated omp bootstrap installer: registers omp.sh with
        MODULES.services.bootstrapInstallers, so the hub serves
        /install/<enrollment-token>/omp.sh (public funnel) - a curl|bash that installs
        the pinned omp CLI on any Linux/macOS box and writes the same effective config
        this module generates on NixOS hosts (gateway catalogue + modelRoles pin), with
        the provider keys substituted from sops at render time. Also flips
        MODULES.services.bootstrapInstallers.enable: a hub with no other installer
        consumer still gets the endpoint.
      '';

      windows = {
        enable = mkEnableOption "the native Windows omp installer with local Windows desktop MCP";

        operatorKeys = mkOption {
          type = types.listOf types.str;
          default = [
            (lib.removeSuffix "\n" (builtins.readFile ../../users/akos-laptop.pub))
            (lib.removeSuffix "\n" (builtins.readFile ../../users/akos-laptop-ed25519.pub))
            (lib.removeSuffix "\n" (builtins.readFile ../../users/herdr-hub.pub))
          ];
          defaultText = literalExpression "the fleet's operator public keys (users/*.pub)";
          description = ''
            PUBLIC ssh key lines the elevated run of the Windows installer writes to
            administrators_authorized_keys when that file does not exist yet - the
            owner's laptop (both halves) and the herdr hub key (users/herdr-hub.pub,
            the identity hp's machine catalog dials with), so a box installed from
            the one-liner is immediately reachable from the fleet the same way a
            fleet NixOS host is. Never overwritten; these are public halves, safe in
            a funnel-served script.
          '';
        };

        desktop = {
          version = mkOption {
            type = types.str;
            default = "0.9.1";
            description = "windows-mcp (CursorTouch/Windows-MCP) wheel version the installer pins.";
          };

          sha256 = mkOption {
            type = types.str;
            default = "2decd3274276211490c52042ec59b2bd35dd3bc9b43416dff304502df92b4d29";
            description = "sha256 of the windows_mcp wheel at that version (verified against the GitHub release digest 2026-12-21). The venv rides the release commit's own uv.lock - bump commit+version+sha together.";
          };

          commit = mkOption {
            type = types.str;
            default = "56c1a83e436abb7dd5c017d8b013c20dc8a6f3d3";
            description = "Release commit whose uv.lock pins the venv deps (sha256 of the codeload zip: 7c17601b225ccc45ad95de34688bc925911c83f8309631568e38c49908039505, verified 2026-12-21).";
          };

          python = mkOption {
            type = types.str;
            default = "cpython-3.14.10-windows-x86_64-none";
            description = ''
              uv-managed interpreter the venv is built with. x64 on every arch: dxcam
              ships no Windows ARM64 wheel, so ARM64 boxes run the x64 build under
              emulation.
            '';
          };
        };

        consentCountdownSeconds = mkOption {
          type = types.ints.between 0 60;
          default = 0;
          description = ''
            The desktop-control consent countdown the Windows-MCP server shows before an
            AI action takes the mouse/keyboard (0..60s; upstream default 10). Default 0:
            the "AI is about to take control" modal and its wait are SKIPPED (owner
            ruling 2026-12-21). This is the only consent knob: the CLI exposes no flag
            and the control-policy choice does not disable it (verified against the
            v0.9.1 source: open_consent() no-ops at countdown <= 0). What survives is
            upstream's input ledger: a call never runs while the person physically
            holds key/mouse, and acting mid-user-input trips the takeover - the agent
            and the person can still never fight for one desktop.
          '';
        };

        herdrCore = {
          version = mkOption {
            type = types.str;
            default = "0.1.23";
            description = ''
              herdr-core (hc) the Windows installer pins. Kept at the nixpkgs-unstable
              herdr-core version the fleet's NixOS hosts run (modules/services/herdr.nix)
              so machines speak the same protocol generation; bump both together.
            '';
          };

          sha256 = mkOption {
            type = types.str;
            default = "453e31fdb4827b087ae0e8e596e73882fe66be0d6c9e9d27afe4a90f8b31d723";
            description = "sha256 of the windows-x86_64 zip at that version's release URL (verified against releases.herdr.dev 2026-12-21).";
          };
        };
      };

      pagePath = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/omp";
        description = "Tailnet path for the installer command page. Null disables the page.";
      };

      providers = mkOption {
        type = types.listOf types.str;
        default = ["omniroute"];
        example = ["omniroute" "futurelab"];
        description = ''
          Which of MODULES.services.omp.providers the installer ships. Gateway-only by
          default: the futurelab DIRECT provider would hand a raw Aqueduct key to every
          box installed from the enrollment URL, and direct calls bypass the gateway's
          futurelab concurrency cap - add it only deliberately.
        '';
      };

      baseUrlOverride = mkOption {
        type = types.attrsOf types.str;
        default = {omniroute = config.MODULES.services.omniroute.public.baseUrl;};
        defaultText = literalExpression "MODULES.services.omniroute.public.baseUrl";
        description = ''
          provider -> baseUrl the installer writes, when the nix host's baseUrl is not
          what an off-tailnet box should dial (omniroute.hp is tailnet-only, so the
          default ships the funnel URL). Unnamed providers keep their module baseUrl.
        '';
      };

      version = mkOption {
        type = types.str;
        default = cfg.package.version;
        defaultText = literalExpression "MODULES.services.omp.package.version";
        description = ''
          The omp release the installer pins (v<version> tag on the upstream build
          service), so installed boxes speak the same models.yml dialect the hub
          generates. Unlike nix boxes, an installed omp CAN self-update afterwards
          (delta patches) - re-run the installer to snap back to the fleet pin.
        '';
      };

      defaultModel = mkOption {
        type = types.nullOr types.str;
        default = "omniroute/futurelab/qwen3.8-flash-next";
        description = ''
          modelRoles.default the installer writes (provider/id as the shipped catalogue
          spells it). Names - never facts, per AGENTS.md Rule 2 - the fleet's interactive
          model, the same spelling users/akos.nix pins for declared hosts; null omits the
          pin (omp then boots on "first model with a valid key", the accident the pin
          exists to prevent). Besides the role pin, the model is also written into the
          shipped provider's static `models:` list (facts via
          MODULES.services.modelCatalog.lookup), because the shipped omniroute entry is
          discovery-only and the funnel's 800 KB /models listing is unreliable from wifi
          boxes (r4uai00 2026-11-23: timed-out discovery => empty catalogue => "No model
          selected" despite a perfect install).
        '';
      };

      smallModel = mkOption {
        type = types.nullOr types.str;
        default = cfg.bootstrap.defaultModel;
        defaultText = literalExpression "MODULES.services.omp.bootstrap.defaultModel";
        description = "modelRoles.smol the installer writes; null omits it.";
      };

      mintUrl = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = lib.literalExpression "config.MODULES.networking.traefik.funnel.urlOf \"/install/mint\"";
        description = ''
          When set (to the hub's mintProxy endpoint - bootstrap-installers.mintProxy
          must be enabled and serve it), the installer asks it for a PER-DEVICE
          gateway key named `omp-<hostname>` at install time (owner design
          2026-11-15: the copied one-liner works on any device and mints its own
          revocable key). The mint header token is shipped via the mintProxy's
          tokenVar (declared in bootstrapInstallers.apiKeys/fileApiKeys, asserted
          there). With mintUrl set, the mint IS the key: the installer ships no
          omniroute credential and a mint failure dies the install (owner ruling
          2026-11-15). null (default) = no mint step, and then the derived sops
          fallback (providers.omniroute.apiKeySecret) is REQUIRED - the assertion
          rejects a keyless omniroute without a mint.
        '';
      };

      updateTokenSecret = mkOption {
        type = types.str;
        default = "installer/update_token";
        description = ''
          sops key holding the update gate's X-Omp-Update-Token value (the
          tokenVar of the proxies.update gate self-registered below when
          pullUrl is set). Deliberately NOT the enrollment token: a shell on a
          deployed box then buys only the omp installer, never the right to
          fetch other consumers' scripts (the mint-proxy token doctrine).
        '';
      };

      pullUrl = mkOption {
        type = types.nullOr types.str;
        default = config.MODULES.networking.traefik.funnel.urlOf "/install/update";
        defaultText = literalExpression "MODULES.networking.traefik.funnel.urlOf \"/install/update\"";
        description = ''
          The gate URL baked into the installed `omp-update` command (section 2f):
          the funnel face of the proxies.update gate this module self-registers
          when it is non-null (same gate machinery as the mint and mcp proxies,
          its OWN token - the update gate serves ONLY the omp installer). null
          ships no omp-update.
        '';
      };

      mcpUrl = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = lib.literalExpression "config.MODULES.networking.traefik.funnel.urlOf \"/install/mcp\"";
        description = ''
          When set (the hub's MCP gate - modules/services/mcp-perplexity.nix registers
          it), the installer MERGES an entry for the fleet's web-search MCP server
          into the box's ~/.omp/agent/mcp.json (the `perplexity` key is re-asserted
          through that funnel gate with an X-Mcp-Token header, baked from the
          endpoint's $MCP_PERPLEXITY_TOKEN); every other server key in the file -
          hand-added or /mcp-added - survives the merge (owner ask 2026-12-04). null
          (default) = no mcp.json step at all, and an existing file is left
          untouched. The gate URL is always the funnel (works off-tailnet); the
          token is written literally because omp does NOT expand dollar-brace vars
          in mcp.json headers (measured 2026-11-15).
        '';
      };

      apiKeyFiles = mkOption {
        type = types.attrsOf types.str;
        default = {};
        example = lib.literalExpression ''
          {OMPI_OMNIROUTE_API_KEY = config.MODULES.services.omniroute.keys.homepage.filePath;}
        '';
        description = ''
          Env-var name -> FILE path holding the key the installer embeds - the
          file-sourced sibling of the derived sops mapping below (audit #7,
          2026-11-14): on the gateway host point it at a nix-minted per-service
          key (MODULES.services.omniroute.keys.<name>.filePath) and the
          installer ships its OWN credential - revocable without touching the
          laptops' shared omniroute_api_key. A var named here drops out of the
          sops env map (and its sops key is not declared for the render), so the
          two sources cannot fight. Default {} = the old sops behavior, unchanged.
          The render unit fails loudly if a listed file does not exist yet - after
          the first switch (which mints), re-run the switch or `systemctl start
          bootstrap-installers-render` once.
        '';
      };

      apiKeys = mkOption {
        type = types.attrsOf types.str;
        internal = true;
        # Mint-routed providers are DERIVED OUT (owner ruling 2026-11-15): with a
        # mint daemon on the hub, omniroute's key is minted per device at install
        # time, so NO baked installer/shared key exists to render - the installer
        # dies at the mint instead of installing a box that could only 401.
        # Providers the hub does not route through the mint keep the derived
        # sops fallback (original behavior).
        default = lib.listToAttrs (
          builtins.filter
          (a: a.name != "OMPI_OMNIROUTE_API_KEY" || cfg.bootstrap.mintUrl == null)
          (
            map
            (pname: {
              name = "OMPI_${lib.toUpper pname}_API_KEY";
              value = cfg.providers.${pname}.apiKeySecret;
            })
            cfg.bootstrap.providers
          )
        );
        description = "Env-var name -> sops key for each shipped provider's key (derived; the placeholder envsubst expands in the template; vars covered by apiKeyFiles are removed at wiring; a mint-routed omniroute drops out entirely).";
      };
    };
  };

  config = lib.mkMerge [
    (mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.users != [];
          message = "MODULES.services.omp.users must name at least one user (the module renders per-user home links).";
        }
        {
          assertion = builtins.elem cfg.secretOwner cfg.users;
          message = ''
            MODULES.services.omp.secretOwner "${cfg.secretOwner}" is not in MODULES.services.omp.users:
            the sops-nix secret would be owned by an account nobody logs in as, while the omp
            wrapper runs as a user who cannot read it (it then sends an empty key, 401).
          '';
        }
      ];

      # The gateways' API keys, mounted by sops-nix (same secrets as the pi and
      # opencode modules; sops-nix merges the per-module ownership declarations).
      sops.secrets =
        lib.genAttrs (
          lib.unique (
            map (p: p.apiKeySecret) (
              lib.attrValues (lib.filterAttrs (_: p: p.apiKeySecret != null) cfg.providers)
            )
          )
        ) (_: {
          owner = cfg.secretOwner;
          group = cfg.secretGroup;
        });

      # The wrapped omp (OMPI_* exports + overlay pin + nodejs on PATH; see
      # ompWrapper).
      environment.systemPackages = [ompWrapper];
      # On 2026-12-15 a Herdr pane ran omp without the fleet wrapper's
      # environment. Give new login sessions the fleet CA for Bun too.
      environment.variables.NODE_EXTRA_CA_CERTS = lib.mkDefault caBundle;
      # Same reason (2026-12-16): Herdr-core's agent resume replays the
      # resolved store-binary argv, so the wrapper's PI_CONFIG_FILES export is
      # absent in restored panes; the global env restores the settings overlay.
      environment.variables.PI_CONFIG_FILES = piConfigFiles;

      # The mnemopi embedding key cannot be a !command config value (g7r() only
      # resolves env names/literals), so hand omp a secretOwner-readable
      # overlay fragment rendered from sops at activation. It merges deep into
      # the static /etc/omp/config.yml overlay; never in the store. This is
      # only referenced from the global PI_CONFIG_FILES above when
      # omnirouteMemory is enabled.
      sops.templates."omp-mnemopi.yml" = lib.mkIf cfg.omnirouteMemory.enable {
        owner = cfg.secretOwner;
        group = cfg.secretGroup;
        mode = "0400";
        content = ''
          mnemopi:
            embeddingApiKey: ${config.sops.placeholder."${cfg.providers.omniroute.apiKeySecret}"}
        '';
      };

      # Keyless catalogue + settings overlay, world-readable under /etc: they
      # name secret PATHS (`!cat` command config values) and env-var NAMES,
      # never secrets.
      environment.etc."omp/models.yml".text = lib.generators.toYAML {} {providers = providersYaml;};
      environment.etc."omp/config.yml".text = lib.generators.toYAML {} overlayYaml;
      # The codex-quota-gate extension (its source, next to this module, is the
      # SAME bytes the bootstrap installer writes - one file, two delivery paths).
      environment.etc."omp/extensions/codex-quota-gate.ts".text = codexQuotaGateSource;
      environment.etc."omp/extensions/cooldown-watch.ts".text = cooldownWatchSource;
      # Fleet-managed skills (modules/services/omp-skills/): same bytes the
      # bootstrap installer heredocs onto curl|sh boxes (owner ruling 2026-12-15:
      # an omp-deploy box must carry the same skills as a NixOS host). Mounted as
      # a linkFarm dir (agent-documents' /etc/agent-skills precedent) so the
      # store paths below are realized at activation.
      environment.etc."omp/fleet-skills".source = fleetSkillsEtc;

      # L+ replaces whatever is there on every activation (self-healing). The d
      # rules keep the agent dir the user's own - omp needs it for sessions,
      # settings, caches (same pattern as pi.nix). The extensions/ link is a fleet
      # MANAGED file (agent-documents' skills symlinks are the precedent): a
      # hand-dropped file of the same name is overwritten on the next switch;
      # users disable the gate per box with omp's disabledExtensions setting.
      systemd.tmpfiles.rules = lib.flatten (
        map (
          u:
            [
              "d ${config.users.users.${u}.home}/.omp 0700 ${u} ${config.users.users.${u}.group} -"
              "d ${config.users.users.${u}.home}/.omp/agent 0700 ${u} ${config.users.users.${u}.group} -"
              "d ${config.users.users.${u}.home}/.omp/agent/extensions 0700 ${u} ${config.users.users.${u}.group} -"
              "L+ ${config.users.users.${u}.home}/.omp/agent/models.yml - - - - /etc/omp/models.yml"
              "L+ ${config.users.users.${u}.home}/.omp/agent/extensions/codex-quota-gate.ts - - - - /etc/omp/extensions/codex-quota-gate.ts"
              "L+ ${config.users.users.${u}.home}/.omp/agent/extensions/cooldown-watch.ts - - - - /etc/omp/extensions/cooldown-watch.ts"
            ]
            # Fleet skills ride the extensions' doctrine (L+ overwrites a
            # hand-dropped same-named file on every switch) but link the SKILL.md
            # INSIDE the skill dir rather than the dir itself: omp's skill scan
            # wants <root>/<name>/SKILL.md, and an L+ onto a pre-existing real
            # directory (every box that ever had this skill by hand) would fail to
            # replace it. The d rule keeps hand-added sibling files in the dir.
            ++ lib.flatten (
              map (skill: [
                "d ${config.users.users.${u}.home}/.omp/agent/skills 0700 ${u} ${config.users.users.${u}.group} -"
                "d ${config.users.users.${u}.home}/.omp/agent/skills/${skill} 0700 ${u} ${config.users.users.${u}.group} -"
                "L+ ${config.users.users.${u}.home}/.omp/agent/skills/${skill}/SKILL.md - - - - /etc/omp/fleet-skills/${skill}/SKILL.md"
              ])
              (lib.attrNames cfg.effectiveFleetSkills)
            )
        )
        cfg.users
      );

      # mcp.json is user-writable (/mcp add maintains it), so it gets pi.nix's
      # merge doctrine, not L+: deep-merge, user servers survive, declared ones
      # re-asserted. mkIf'd on the VALUES at the ENTRY level: a leaf-level
      # `...text = mkIf cond` still instantiates the etc submodule, and etc.nix
      # forces the source of every ENABLED entry - on a host with no MCP feed the
      # valueless entry died with "omp/mcp-managed.json.source has no value
      # defined" (measured on akos01 2026-11-27). A top-level `//` conditional
      # union is what recursed on legion5 2026-11-06 (forces cfg during key
      # push-down); option-level mkIf is lazy and safe.
      environment.etc."omp/mcp-managed.json" = lib.mkIf (cfg.mcp.servers != {}) {
        text = builtins.toJSON {
          mcpServers = cfg.mcp.servers;
        };
      };

      systemd.services.omp-mcp-merge = lib.mkIf (cfg.mcp.servers != {}) {
        description = "Merge declared omp mcp.json servers (MODULES.services.omp)";
        after = ["local-fs.target" "systemd-tmpfiles-setup.service"];
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "omp-mcp-merge" ''
            set -eu
            ${lib.concatMapStringsSep "\n" (
                u: let
                  home = config.users.users.${u}.home;
                  group = config.users.users.${u}.group;
                  target = "${home}/.omp/agent/mcp.json";
                in ''
                  # ${u}
                  mkdir -p "${home}/.omp/agent"
                  chown ${u}:${group} "${home}/.omp" "${home}/.omp/agent"
                  chmod 0700 "${home}/.omp" "${home}/.omp/agent"
                  tmp="$(mktemp)"
                  if [ -s "${target}" ] && ! ${pkgs.jq}/bin/jq -e . "${target}" >/dev/null 2>&1; then
                    # Unparseable is not ours to interpret - keep it, start from the fragment.
                    cp -f "${target}" "${target}.omp-nixos-backup"
                    cp /etc/omp/mcp-managed.json "$tmp"
                  elif [ -s "${target}" ] && ${pkgs.jq}/bin/jq -s '.[0] * .[1]' "${target}" /etc/omp/mcp-managed.json >"$tmp"; then
                    :
                  else
                    cp /etc/omp/mcp-managed.json "$tmp"
                  fi
                  ${lib.optionalString (cfg.mcp.removeServers != []) ''
                    # removeServers: retires managed names the additive merge
                    # would otherwise strand (see the option description).
                    removed="$(mktemp)"
                    ${pkgs.jq}/bin/jq 'del(${lib.concatMapStringsSep ", " (s: ".mcpServers[${builtins.toJSON s}]") cfg.mcp.removeServers})' "$tmp" > "$removed"
                    mv "$removed" "$tmp"
                  ''}
                  if cmp -s "$tmp" "${target}" 2>/dev/null; then
                    rm -f "$tmp"
                  else
                    install -m 0600 -o ${u} -g ${group} "$tmp" "${target}"
                  fi
                  rm -f "$tmp"
                ''
              )
              cfg.users}
          '';
        };
      };
    })

    # The bootstrap installer rides the token-gated /install endpoint
    # (MODULES.services.bootstrapInstallers), so it is wired independently of
    # MODULES.services.omp.enable: the hub serves installers but runs no omp itself, and
    # still ships it. Per-provider key source (owner ask 2026-11-13: "the exact same
    # config nix generates", then the 2026-11-15 per-device + no-fallback design):
    # omniroute with bootstrap.mintUrl set ships NO baked key at all - the installer
    # mints the box's own `omp-<hostname>` credential and a mint failure aborts the
    # install. Every other shipped provider (and omniroute on a hub without a mint)
    # embeds its apiKeySecret's value, envsubst'd at render.
    (mkIf cfg.bootstrap.enable {
      assertions = [
        {
          assertion = cfg.bootstrap.providers != [];
          message = "MODULES.services.omp.bootstrap.providers must name at least one provider - an installer with no gateway is not an installer.";
        }
        {
          assertion = !cfg.bootstrap.windows.enable || (cfg.bootstrap.providers == ["omniroute"] && cfg.bootstrap.mintUrl != null);
          message = "The Windows omp installer requires the minted OmniRoute provider only; it does not distribute shared provider keys.";
        }
        {
          assertion =
            cfg.bootstrap.providers
            == []
            || builtins.all
            (p:
              cfg.providers.${p}.apiKeySecret
              != null
              || (p == "omniroute" && cfg.bootstrap.mintUrl != null))
            cfg.bootstrap.providers;
          message = ''
            MODULES.services.omp.bootstrap.providers names a keyless provider: the
            bootstrap installer embeds real keys (there is no sops on the target box),
            so every shipped provider must carry an apiKeySecret - the ONE exception
            is omniroute with bootstrap.mintUrl set, whose key is minted per device at
            install time (no baked fallback by design, owner ruling 2026-11-15).
          '';
        }
        {
          # The update gate (2f's omp-update endpoint) proxy_passes the endpoint's
          # tokenless publicPath location; a null publicPath would leave the gate
          # with a null upstreamPath. Fail at eval with the reason, not as an
          # opaque submodule type error.
          assertion = cfg.bootstrap.pullUrl == null || ompInstallerPublicPath != null;
          message = ''
            MODULES.services.omp.bootstrap.pullUrl is set, but
            MODULES.services.bootstrapInstallers.scripts.omp.publicPath is null: the
            update gate has no upstream to proxy. Give publicPath its path (hp:
            "/install-omp.sh") or set bootstrap.pullUrl = null to ship no omp-update.
          '';
        }
      ];

      MODULES.services.bootstrapInstallers.enable = true;
      MODULES.services.bootstrapInstallers.scripts =
        {omp.script = pkgs.writeText "omp.tmpl" ompBootstrapScript;}
        // lib.optionalAttrs cfg.bootstrap.windows.enable {
          omp-windows = {
            extension = "ps1";
            publicPath = windowsInstallerPath;
            script = pkgs.writeText "omp-windows.ps1" windowsBootstrapScript;
          };
        };
      MODULES.services.bootstrapInstallers.headerTokens = lib.optionalAttrs cfg.bootstrap.windows.enable {
        ${windowsFunnelFilename} = windowsInstallerPath;
      };
      MODULES.services.bootstrapInstallers.pages.omp = mkIf (cfg.bootstrap.pagePath != null) {
        path = cfg.bootstrap.pagePath;
        source = pkgs.writeText "omp-page.html" bootstrapPage;
      };
      # The update gate (the installed omp-update's fetch endpoint, installer
      # section 2f): funnel /install/update -> this host's OWN installer vhost,
      # gated by its own header token (never the enrollment token - a deployed
      # box then buys only the omp installer, mint-proxy doctrine). It proxies
      # the endpoint's tokenless publicPath location (already an exact alias on
      # the loopback vhost; the token-path scheme cannot be a proxy target
      # because nginx cannot expand env vars into an upstream path).
      # optionalAttrs over the attrset, NOT `update = mkIf ...`: attrsOf-submodule
      # entries defined through a disabled mkIf still instantiate the submodule
      # (the environment.etc force trap this repo already documented).
      MODULES.services.bootstrapInstallers.proxies = lib.optionalAttrs (cfg.bootstrap.pullUrl != null) {
        update = {
          target = "http://127.0.0.1:${toString config.PORTS.bootstrapInstallers}";
          tokenVar = "BOOTSTRAP_OMP_UPDATE_TOKEN";
          header = "x-omp-update-token";
          upstreamPath = ompInstallerPublicPath;
        };
      };

      # Vars the host switched to a file source (audit #7) leave the sops env map - the
      # endpoint's fileApiKeys path renders them from the minted key file instead.
      MODULES.services.bootstrapInstallers.apiKeys =
        builtins.removeAttrs cfg.bootstrap.apiKeys (lib.attrNames cfg.bootstrap.apiKeyFiles)
        // lib.optionalAttrs (cfg.bootstrap.pullUrl != null) {
          # The endpoint declares the matching sops secret (its apiKeys sweep) and
          # its tokenVar assertion proves the gate never gates on "".
          BOOTSTRAP_OMP_UPDATE_TOKEN = cfg.bootstrap.updateTokenSecret;
        };
      MODULES.services.bootstrapInstallers.fileApiKeys = cfg.bootstrap.apiKeyFiles;

      # The shipped providers' keys must be DECLARED sops secrets for the endpoint's env
      # template to be filled (placeholders only resolve for declared secrets). The
      # endpoint declares them bare too; bare {} merges with the owner/group declaration
      # the (possibly enabled) omp config section makes for the same name. This is why
      # the bootstrap works on a hub that enables neither MODULES.services.omp nor
      # pi (and the retired opencode, hp): the key rides the render path only, root-side, never mounted
      # for a login user here. File-sourced vars (apiKeyFiles) skip the declaration -
      # the omniroute seed unit mints them, there is no sops entry to mount.
      sops.secrets =
        lib.genAttrs
        (lib.unique (
          lib.attrValues (builtins.removeAttrs cfg.bootstrap.apiKeys (lib.attrNames cfg.bootstrap.apiKeyFiles))
        ))
        (_: {});
    })
  ];
}
