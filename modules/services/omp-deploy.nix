# `omp-deploy <user@host>`: install (or UPDATE) the fleet-pinned omp on any
# ssh-reachable Linux/macOS box (the owner's `omp-deploy baumit@10.50.1.178`) by
# doing the EXACT same thing as the copied curl one-liner (owner rule 2026-11-15:
# "omp-deploy should always do the exact same thing as installing via the curl
# command" - so this command has NO behavior the curl path lacks), with the ONE
# owner-ordered exception (2026-11-23, after the r4uai00 "No model selected"
# incident): a pre-clean of the INSTALLER-OWNED files under ~/.omp on the
# target, so a deploy is ALWAYS a fresh install and a drifted/half-configured
# config can never survive into the new run. Owner: "delete any omp install
# from the remote if one is already present, and rerun the script" -
# destructive by order, narrowed 2026-12-01 (owner ask: "make it not delete my
# narrowed 2026-12-04 (owner ask: hand-added MCP servers must
# survive redeploys): the wipe lists exactly the files the installer rewrites
# UNCONDITIONALLY (bin binary, agent/{models.yml,env,managed-config.yml,
# config.yml} and the extensions/{codex-quota-gate,cooldown-watch}.ts the installer ships since
# 2026-12-07) instead of `rm -rf ~/.omp`, so session data (agent/sessions,
# agent.db, history.db, terminal-sessions, blobs, ...) AND agent/mcp.json (the
# installer merges its perplexity entry into the existing file since the same
# day) survive a re-deploy.
# Safe to narrow because the installer rewrites every owned file
# unconditionally and its per-device key mint is idempotent (adopt-on-retry).
#
#   1. pre-clean the installer-owned files on the target (the owner exception),
#   2. fetch the hub's served installer bytes (the funnel header-token endpoint;
#      the token rides a header, never a URL log line), and
#   3. pipe them into the target over ssh stdin: `ssh target sh -s`.
#
# Everything else - the per-device key, the version check, the config, the smoke
# test - is the installer script itself running ON the target, identical to what a
# box that curled the script does:
#   * key: the TARGET mints/adopts `omp-<its own hostname>` at the hub's mint
#     daemon with its own python3/curl (proven on the baumit-pi, which reaches the
#     funnel fine) - and DIES if the mint is unreachable (owner ruling 2026-11-15:
#     the installer ships no baked omniroute key; a box that cannot mint cannot
#     reach the gateway either), exactly like a curl|sh box. The previous revision
#     minted CLIENT-side and injected the key through an OMPI_DEPLOY_* env
#     override: a second path (its own name normalization, a value hop through the
#     target's process list, a key minted from THIS box's view) that could drift
#     from the curl behavior. Dropped 2026-11-15; the installer lost its override
#     stage the same day, so no caller CAN deviate anymore (rule 2).
#   * version: the hub re-renders the script on every activation, so a fetch always
#     carries the CURRENT nix pin; on the target the script replaces the binary iff
#     its version differs and rewrites every config file from the nix render - a
#     re-run of either path IS the update.
#   * NixOS targets are refused BY THE INSTALLER ITSELF (declare
#     MODULES.services.omp instead); this command just passes that verdict through.
#
# The target needs no curl, no funnel reach and no token AT INSTALL TIME (only
# afterwards, for inference + its own mint attempt) - fetching here and streaming
# over stdin is the whole convenience this command adds over `curl | sh`.
{
  config,
  lib,
  pkgs,
  nixosConfigurations,
  ...
}: let
  inherit (lib) mkEnableOption mkIf mkOption types;

  cfg = config.MODULES.services.ompDeploy;

  # The gateway host (funnel + omp bootstrap enabled), derived through the flake's
  # own configs (the service-graph/amp cross-host doctrine).
  gatewayHosts =
    lib.filterAttrs (
      _: hc: (hc.config.MODULES.services.omp.bootstrap.enable or false) && (hc.config.MODULES.networking.traefik.funnel.enable or false)
    )
    nixosConfigurations;

  gatewayName =
    if gatewayHosts == {}
    then null
    else builtins.head (builtins.attrNames gatewayHosts);

  gatewayCfg = lib.optionalAttrs (gatewayName != null) gatewayHosts.${gatewayName}.config;
in {
  options.MODULES.services.ompDeploy = {
    enable = mkEnableOption ''
      the `omp-deploy <user@host>` command: fetch the hub's served omp installer
      and pipe it into the box over ssh - the curl one-liner, transported.
    '';

    installerUrl = mkOption {
      type = types.nullOr types.str;
      default =
        if gatewayName == null
        then null
        else gatewayCfg.MODULES.networking.traefik.funnel.urlOf "/install/omp.sh";
      defaultText = lib.literalExpression "the gateway host's funnel header-token installer URL";
      example = "https://hp.tail546fb.ts.net:8443/install/omp.sh";
      description = ''
        Fetched HERE (this host reaches the funnel), never on the target. The
        enrollment token travels as the X-Install-Token header (bootstrap-installers
        headerTokens), so no secret appears in any URL.
      '';
    };

    tokenSecret = mkOption {
      type = types.str;
      default = "paseo/enrollment_token";
      description = "sops key holding the installer's enrollment token (must equal the gateway host's MODULES.services.bootstrapInstallers.tokenSecret).";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.installerUrl != null && gatewayName != null;
        message = "MODULES.services.ompDeploy: no gateway host (funnel + omp.bootstrap.enable) exists to derive the installer URL from - set installerUrl by hand.";
      }
    ];

    # Group-readable (wheel): the command runs fine as the interactive user OR root.
    sops.secrets.${cfg.tokenSecret} = {
      group = "wheel";
      mode = "0440";
    };

    environment.systemPackages = [
      (pkgs.writeShellScriptBin "omp-deploy" ''
        # omp-deploy [-J <jump-spec>] <user@host | host>
        #   -J <jump>: ssh ProxyJump for targets this host cannot reach directly
        #       (the owner's pi: `omp-deploy -J root@hp baumit@10.50.1.178`).
        set -euo pipefail

        URL='${cfg.installerUrl}'
        JUMP=""
        TARGET=""
        while [ $# -gt 0 ]; do
          case "$1" in
            -J) JUMP="''${2:-}"; shift 2 ;;
            -h|--help) echo "usage: omp-deploy [-J <jump>] <user@host>" >&2; exit 0 ;;
            *) TARGET="''${1#ssh }"; shift ;;
          esac
        done
        [ -n "$TARGET" ] || { echo "usage: omp-deploy [-J <jump>] <user@host>" >&2; exit 2; }

        SSHOPTS="-o BatchMode=yes -o ConnectTimeout=10"
        [ -n "$JUMP" ] && SSHOPTS="$SSHOPTS -J $JUMP"

        # ssh's own config resolves bare names (this fleet's sshClient Host blocks +
        # the user's ~/.ssh/config), so `omp-deploy pi` works wherever `ssh pi` does.
        echo "omp-deploy: fetching the hub installer (token in a header, never a URL)"
        # Retry the fetch (owner ask 2026-12-08): the funnel rides a single
        # upstream key whose model cooldown answers "all credentials ... cooling
        # down" while saturated, and a transient tunnel blip (hp restarts, the
        # Jetson's tailscale link flapping mid-deploy) made the ONE-SHOT curl
        # abort whole deploys. 30 tries / 10 s apart = ~5 min of patience, long
        # enough to ride a cooldown; -f keeps auth/404 failures failing fast
        # inside each attempt (curl exits non-zero, we just wait and re-ask -
        # the token is static, nothing to renegotiate). Empty output is also a
        # failed attempt: the gate must never pipe an empty script to ssh sh.
        fetch_tries=0
        until SCRIPT="$(curl -fsSL -H "X-Install-Token: $(cat ${config.sops.secrets.${cfg.tokenSecret}.path})" "$URL")" && [ -n "$SCRIPT" ]; do
          fetch_tries=$((fetch_tries + 1))
          if [ "$fetch_tries" -ge 30 ]; then
            echo "omp-deploy: installer fetch failed 30 times (funnel down? token rejected?) - giving up" >&2
            exit 1
          fi
          echo "omp-deploy: installer fetch failed (try $fetch_tries/30) - retrying in 10s" >&2
          sleep 10
        done

        # Fresh install (owner ask 2026-11-23: "delete any omp install from the
        # remote if one is already present, and rerun the script"), narrowed by
        # the owner 2026-12-01 ("make it not delete my omp sessions") and again
        # 2026-12-04 ("i might manually set up some mcp servers on some hosts
        # and i want to keep access to those after redeploying"): the wipe drops
        # exactly the files the INSTALLER rewrites UNCONDITIONALLY - the bin
        # binary plus models.yml, env, managed-config.yml, config.yml - NOT
        # mcp.json anymore (the installer MERGES its own perplexity key into it
        # now, so the file must survive the pre-clean for the merge to have
        # anything to merge), and NOT the whole ~/.omp either, so session data
        # (agent/sessions, agent.db, history.db, terminal-sessions, blobs,
        # caches) and hand-added MCP servers survive a re-deploy. A drifted
        # install still cannot survive: every file listed here is one the
        # installer rewrites unconditionally, so deleting them guarantees the
        # render wins. rm -f: a fresh box has none of them, and absent files
        # must not abort the deploy. config.yml.lock is deliberately NOT listed:
        # a live omp session flocks it (the whole point of keeping sessions
        # alive is that one may be running), and the installer's cp/`>`
        # rewrites preserve inodes, so the lock stays shared. The rc-file lines
        # are marker-guarded in the installer, so leftover lines stay correct.
        echo "omp-deploy: clearing the installer-owned omp files on ''${TARGET} (sessions, history and hand-added MCP servers kept)"
        # shellcheck disable=SC2029
        ssh $SSHOPTS -- "$TARGET" 'rm -f "$HOME/.omp/bin/omp" "$HOME/.omp/agent/models.yml" "$HOME/.omp/agent/env" "$HOME/.omp/agent/managed-config.yml" "$HOME/.omp/agent/config.yml" "$HOME/.omp/agent/extensions/codex-quota-gate.ts" "$HOME/.omp/agent/extensions/cooldown-watch.ts"'

        echo "omp-deploy: piping it to ''${TARGET} over ssh - the box runs the EXACT curl|sh script"
        # sh -s over stdin: byte-identical to what `curl <url> | sh` executes on a
        # box that could reach the funnel itself. No env overrides by design - the
        # installer (and the target's own mint attempt) decides everything, so the
        # two paths can never drift.
        printf '%s\n' "$SCRIPT" | ssh $SSHOPTS -- "$TARGET" "sh -s"

        echo "omp-deploy: done. On the box: new shell (or source ~/.bashrc), then run 'omp'."
      '')
    ];
  };
}
