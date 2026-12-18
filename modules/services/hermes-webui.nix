{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkForce mkIf mkOption types;
  cfg = config.MODULES.services.hermesWebui;
  agentCfg = config.MODULES.services.hermes-agent;
  hermes = config.services.hermes-agent;
  webui = config.services.hermes-webui;
  sandbox = agentCfg.paseoHermesSandbox;

  # Native auth also protects direct loopback requests; a missing/blank credential
  # must stop startup rather than silently selecting upstream's no-auth default.
  launcher = pkgs.writeShellScript "hermes-webui-authenticated" ''
    set -euo pipefail
    HERMES_WEBUI_PASSWORD="$(cat "$CREDENTIALS_DIRECTORY/password")"
    if [[ -z "''${HERMES_WEBUI_PASSWORD//[[:space:]]/}" ]]; then
      echo "Hermes WebUI requires a nonempty password credential" >&2
      exit 1
    fi
    export HERMES_WEBUI_PASSWORD
    exec ${webui.package}/bin/hermes-webui
  '';
in {
  options.MODULES.services.hermesWebui = {
    enable = mkEnableOption "the alternate Hermes WebUI alongside the existing Hermes interfaces";

    stateDir = mkOption {
      type = types.strMatching "^/.+";
      default = "/var/lib/hermes-webui";
      description = ''
        Separate persistent WebUI sessions, settings and authentication state.
        Hermes Agent's existing HERMES_HOME remains authoritative for its config,
        tools and credentials; WebUI does not install or upgrade the agent.
      '';
    };

    passwordSecret = mkOption {
      type = types.str;
      default = agentCfg.dashboardPasswordSecret;
      defaultText = lib.literalExpression "config.MODULES.services.hermes-agent.dashboardPasswordSecret";
      description = "sops secret for native WebUI password authentication; defaults to the existing Hermes dashboard password.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = agentCfg.enable;
        message = "MODULES.services.hermesWebui requires MODULES.services.hermes-agent on this host.";
      }
      {
        assertion = config.MODULES.networking.traefik.enable;
        message = "MODULES.services.hermesWebui requires Traefik for authenticated tailnet HTTPS.";
      }
      {
        assertion = cfg.stateDir != hermes.stateDir && cfg.stateDir != "${hermes.stateDir}/.hermes";
        message = "Hermes WebUI state must not replace the existing Hermes state or HERMES_HOME.";
      }
    ];

    services.hermes-webui = {
      enable = true;
      user = hermes.user;
      group = hermes.group;
      host = "127.0.0.1";
      port = config.PORTS.hermesAltWebui;
      stateDir = cfg.stateDir;
      hermesHome = "${hermes.stateDir}/.hermes";
      agent = {
        package = hermes.package;
        dir = "${hermes.package.passthru.hermesVenv}/${hermes.package.passthru.python.sitePackages}";
      };
      extraEnvironment = {
        HERMES_WEBUI_SECURE = "1";
        HERMES_WEBUI_SESSION_TTL = "86400";
        HERMES_WEBUI_AUTO_INSTALL = "0";
        HERMES_WEBUI_SKIP_ONBOARDING = "1";
        HERMES_WEBUI_SERVER_CWD = hermes.stateDir;
        # Ownership/modes of the shared agent home belong to hermes-agent.nix.
        HERMES_SKIP_CHMOD = "1";
      };
    };

    sops.secrets.${cfg.passwordSecret} = {};

    MODULES.networking.traefik.services.hermes-webui = "127.0.0.1:${toString webui.port}";

    systemd.services.hermes-webui = {
      after = ["hermes-agent.service"];
      # The same command/tool environment as the existing agent, not a second
      # package catalogue; provider credentials are read from shared HERMES_HOME.
      path = config.systemd.services.hermes-agent.path;
      environment = builtins.removeAttrs config.systemd.services.hermes-agent.environment ["PATH"];
      serviceConfig =
        sandbox
        // {
          ProtectSystem = "strict";
          WorkingDirectory = hermes.stateDir;
          ReadWritePaths = [hermes.stateDir cfg.stateDir];
          BindPaths =
            sandbox.BindPaths
            ++ [cfg.stateDir]
            ++ lib.optionals agentCfg.notes.enable ["-${agentCfg.notes.shareDir}:${hermes.stateDir}/notes"]
            ++ agentCfg.extraSandboxBinds;
          ExecStart = mkForce launcher;
          LoadCredential = ["password:${config.sops.secrets.${cfg.passwordSecret}.path}"];
          RestartSec = 5;
        };
    };
  };
}
