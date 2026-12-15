# `omp-deploy <user@host>`: install (or UPDATE) the fleet-pinned omp on any
# ssh-reachable Linux/macOS box. Owner rule 2026-11-15: it does the EXACT same
# thing as the curl one-liner, so this command has NO behavior the curl path
# lacks. The whole convenience is fetching the hub's served installer bytes
# (the funnel header-token endpoint; the token rides a header, never a URL log
# line) and piping them into the target over ssh stdin - byte-identical to what
# `curl <url> | sh` executes on a box that could reach the funnel itself. No env
# overrides by design: the key, version check, config and smoke test are the
# installer script running ON the target, so the two paths can never drift.
# The target mints/adopts `omp-<its own hostname>` at the hub's mint daemon and
# DIES if the mint is unreachable (owner ruling 2026-11-15: the installer ships
# no baked omniroute key; a box that cannot mint cannot reach the gateway
# either). The hub re-renders the script on every activation, so a fetch always
# carries the CURRENT nix pin - a re-run of either path IS the update. NixOS
# targets are refused BY THE INSTALLER ITSELF (declare MODULES.services.omp
# instead); this command just passes that verdict through.
#
# The pre-clean of the INSTALLER-OWNED config files (owner rulings 2026-11-23 +
# 2026-12-15, so a re-run is always a fresh config and a drifted/half-configured
# config can never survive) lives IN THE SERVED INSTALLER (its section 0z), not
# here: omp-deploy is then byte-for-byte the curl one-liner again, and the curl
# path, omp-deploy and the box's own `omp-update` (section 2f) all wipe
# identically. Narrowed 2026-12-01 (keep omp sessions) and 2026-12-04 (keep
# hand-added MCP servers). See that script section for the file-by-file why.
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

        # The pre-clean (the header's one exception to "byte-identical to curl|sh",
        # narrowed 2026-12-01/-04, moved INTO the installer 2026-12-15) now lives
        # in the served script's section 0z, so the curl one-liner, omp-deploy and
        # the box's own omp-update all wipe identically - and the wipe happens only
        # AFTER the installer's mint succeeded (the old ssh-side rm ran before the
        # installer existed on the box: a hub-unreachable deploy used to leave the
        # target configless, now it leaves the old one untouched).
        echo "omp-deploy: piping it to ''${TARGET} over ssh - the box runs the EXACT curl|sh script"
        printf '%s\n' "$SCRIPT" | ssh $SSHOPTS -- "$TARGET" "sh -s"

        echo "omp-deploy: done. On the box: new shell (or source ~/.bashrc), then run 'omp'."
      '')
    ];
  };
}
