# PLAN §1.5 / the agent spine: ONE entry per fleet agent model, consumed by every module that
# has to describe that model to a harness - omp.nix (its provider catalogue), paseo.nix
# (the installer scripts), paseo-machine.nix (declared harness machines) and
# hermes-agent.nix (Hermes' own LiteLLM provider block). Before this lived here
# the qwen3.8-flash-next numbers were restated five times (hp, akos, paseo install defaults, paseo-machine on legion5, hermes)
# and drift between them means one harness compacts early or one gateway rejects a request.
#
# Entries carry the FACTS (window sizes, thinking levels, modalities, price); the dialect each
# consumer renders them in (omp's thinkingLevelMap, Hermes'
# context_length) stays in the consumer module - it's the numbers that must not duplicate.
#
# Keyed by the model's gateway name (the fleet-canonical spelling; it was LiteLLM's
# deployment name until phase 3 put OmniRoute in its place, 2026-11-09 - the ids the
# gateway answers /v1/models with are unchanged); `directName` carries the bare id the
# upstream itself lists, for fronts that don't route through the gateway.
{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;

  cfg = config.MODULES.services.modelCatalog;

  modelSubmodule = {name, ...}: {
    options = {
      gatewayName = mkOption {
        type = types.str;
        default = name;
        description = "The name on the wire for the fleet gateway (OmniRoute) front - by default the catalogue key itself.";
      };

      directName = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "qwen3.8-flash-next";
        description = ''
          Name this model answers to at its upstream directly (the bare id, where
          the gateway's spelling adds the vendor prefix). Null for models that are
          only reachable through the gateway.
        '';
      };

      contextLength = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 262144;
        description = "Context window in tokens, as documented by whoever serves the model.";
      };

      outputLength = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 32768;
        description = "Max output tokens.";
      };

      thinkingLevels = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["low" "medium" "xhigh"];
        description = ''
          reasoning_effort values the serving stack implements, weakest first. Empty = the
          model is presented as non-reasoning. A level listed here but not implemented is a
          request the gateway rejects, so this is the authoritative list for every harness.
        '';
      };

      thinkingDefault = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "xhigh";
        description = "Level a session starts on; must be one of thinkingLevels.";
      };

      thinkingWire = mkOption {
        type = types.enum ["qwen-chat-template" "openai-reasoning-effort"];
        default = "qwen-chat-template";
        description = ''
          HOW the effort level travels on the wire: vLLM's qwen chat template
          takes it as chat_template_kwargs.reasoning_effort and RAISES on
          enable_thinking:false (omp.nix's qwen compat triple + requiresEffort),
          while OpenAI-dialect models take top-level reasoning_effort with the
          field simply omitted when off. Consumers render their thinking blocks
          from this (omp.nix's ompThinkingFromLevels); a wrong choice is a
          gateway-side schema rejection or silently-ignored effort, not a
          validation error, so the row must state the serving stack's truth.
        '';
      };

      modalities = mkOption {
        type = types.nullOr (types.attrsOf (types.listOf types.str));
        default = null;
        example = {
          input = ["text" "image" "video"];
          output = ["text"];
        };
        description = "What the model may be sent and returns.";
      };

      cost = mkOption {
        type = types.nullOr (types.attrsOf types.float);
        default = null;
        example = {
          input = 0.0;
          output = 0.0;
          cache_read = 0.0;
          cache_write = 0.0;
        };
        description = ''
          USD per million tokens (the catalogue's shared keys: input, output, cache_read,
          cache_write).
          Internal/zero-billed gateways state 0 explicitly - null makes harnesses fall back to
          a models.dev price for an id they do not know, which is usually wrong.
        '';
      };
    };
  };
in {
  options.MODULES.services.modelCatalog = {
    models = mkOption {
      type = types.attrsOf (types.submodule modelSubmodule);
      default = {
        # The fleet's interactive model: FutureLab's Aqueduct gateway (self-hosted at
        # https://futurelab.robo4you.at), reached either through the fleet gateway
        # ("futurelab/..." on OmniRoute) or at Aqueduct directly (the bare id - the
        # prefix only exists in the gateway's spelling). vLLM-served, so thinking
        # rides the chat_template_kwargs dialect both fronts pass through unchanged.
        "futurelab/qwen3.8-flash-next" = {
          directName = "qwen3.8-flash-next";
          contextLength = 524288;
          outputLength = 32768;
          thinkingLevels = ["low" "medium" "xhigh"];
          thinkingDefault = "xhigh";
          modalities = {
            input = ["text" "image" "video"];
            output = ["text"];
          };
          cost = {
            input = 0.0;
            output = 0.0;
            cache_read = 0.0;
            cache_write = 0.0;
          };
        };
        # The ChatGPT-subscription codex family (owner ask 2026-12-12: Hermes on
        # codex/gpt-6.2-sol). Every number below is the GATEWAY'S OWN /v1/models
        # row (curl'd from hp 2026-12-12) - the serving stack is ChatGPT's, so
        # its limits/efforts/prices, not models.dev's, are authoritative; the
        # effort tiers ride as capability overrides the seed unit does NOT write
        # for this connection (codex stays dashboard-only). directName is null
        # on purpose: bare ids misroute to the "openai" connection on this
        # gateway (omniroute.nix header), so there is no correct non-gateway
        # spelling. thinkingWire = openai-reasoning-effort: these answer the
        # top-level reasoning_effort field (the cx/*-low..max suffixed aliases
        # route off the same rows server-side), NOT the qwen chat-template
        # kwargs - omp would otherwise send effort where the backend ignores it.
        # The subscription bills zero locally but the cost rows gate omp's
        # model_cost_guard.
        "codex/gpt-6.2-sol" = {
          directName = null;
          contextLength = 500000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 2.0;
            output = 10.0;
            cache_read = 0.1;
            cache_write = 2.5;
          };
        };
        "codex/gpt-6.2-astra" = {
          directName = null;
          contextLength = 272000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 8.0;
            output = 40.0;
            cache_read = 0.4;
            cache_write = 10.0;
          };
        };
        # 2026-12-17: context/effort/modalities read live off the gateway's
        # /v1/models row (872000 window; effort tiers low..max + "persistent";
        # the -high/-low id variants are not catalog entries, house style).
        # max_output_tokens came back null; 128000 mirrors the 6.x siblings.
        # Costs are the 6.2-astra numbers - the gateway row repeats them and
        # the subscription bills zero locally either way (model_cost_guard gate).
        "codex/gpt-6.3-astra" = {
          directName = null;
          contextLength = 872000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max" "persistent"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 8.0;
            output = 40.0;
            cache_read = 0.4;
            cache_write = 10.0;
          };
        };
        "codex/gpt-6.1-sol" = {
          directName = null;
          contextLength = 872000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max" "ultra"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 2.0;
            output = 10.0;
            cache_read = 0.1;
            cache_write = 2.5;
          };
        };
        "codex/gpt-6.1-terra" = {
          directName = null;
          contextLength = 872000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max" "ultra"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 1.0;
            output = 5.0;
            cache_read = 0.05;
            cache_write = 1.25;
          };
        };
        "codex/gpt-6-sol" = {
          directName = null;
          contextLength = 872000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 2.0;
            output = 10.0;
            cache_read = 0.2;
            cache_write = 2.5;
          };
        };
        "codex/gpt-6-astra" = {
          directName = null;
          contextLength = 872000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max" "ultra"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 10.0;
            output = 50.0;
            cache_read = 1.0;
            cache_write = 12.5;
          };
        };
        "codex/gpt-6-luna" = {
          directName = null;
          contextLength = 872000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 0.1;
            output = 0.5;
            cache_read = 0.01;
            cache_write = 0.125;
          };
        };
        "codex/gpt-5.6-sol" = {
          directName = null;
          contextLength = 872000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max" "ultra"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 5.0;
            output = 30.0;
            cache_read = 0.5;
            cache_write = 6.25;
          };
        };
        "codex/gpt-5.6-terra" = {
          directName = null;
          contextLength = 872000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max" "ultra"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 2.0;
            output = 12.0;
            cache_read = 0.2;
            cache_write = 2.5;
          };
        };
        "codex/gpt-5.6-luna" = {
          directName = null;
          contextLength = 872000;
          outputLength = 128000;
          thinkingWire = "openai-reasoning-effort";
          thinkingLevels = ["low" "medium" "high" "xhigh" "max"];
          modalities = {
            input = ["text" "image"];
            output = ["text"];
          };
          cost = {
            input = 0.2;
            output = 1.2;
            cache_read = 0.02;
            cache_write = 0.25;
          };
        };
        # The fleet's embedding model (omp/mnemopi's memory vectors, the vault
        # search index): vLLM-served behind Aqueduct, reached ONLY through the
        # gateway. directName is deliberately null even though the same Aqueduct
        # front answers the bare id: every harness renders the static futurelab
        # provider's model list from `directName != null` rows, and an embedding
        # model in that list is a chat picker that dies on the first message.
        # Consumers that embed (omp.nix's mnemopi block,
        # MODULES.services.vaultSearch) name the gateway spelling directly.
        "futurelab/qwen3-embedding-4b" = {
          directName = null;
          contextLength = 32768;
          modalities = {
            input = ["text"];
            output = [];
          };
          cost = {
            input = 0.0;
            output = 0.0;
            cache_read = 0.0;
            cache_write = 0.0;
          };
        };
      };
      description = ''
        The fleet's agent-model fact table, keyed by each model's gateway name. Consumers
        (omp.nix's default catalogue, paseo.nix, paseo-machine.nix, hermes-agent.nix)
        default their own model parameters from here; they only ever restate them for a model
        this table does not list.
      '';
    };

    lookup = mkOption {
      type = types.functionTo types.anything;
      internal = true;
      default = name: let
        hits = lib.filter (m: m.gatewayName == name || (m.directName or null) == name) (lib.attrValues cfg.models);
      in
        if hits == []
        then {}
        else builtins.head hits;
      description = "Find a model entry by either spelling of its name; {} when the table does not list it.";
    };
  };
}
