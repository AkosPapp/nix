{
  config,
  lib,
  pkgs,
  ...
}: let
  enabled = config.services.redis.servers.immich.enable or false;
  port = config.PORTS.redisImmichExporter;
in {
  config = lib.mkIf enabled {
    # Redis omits empty native histogram buckets. Fill them cumulatively before
    # aggregation so commands with different execution ranges remain comparable.
    systemd.services.redis-immich-latency-exporter = {
      wantedBy = ["multi-user.target"];
      after = ["redis-immich.service"];
      requires = ["redis-immich.service"];
      serviceConfig = {
        User = "redis-immich";
        Group = "redis-immich";
        ExecStart = "${pkgs.python3}/bin/python3 ${./redis-latency-exporter.py} /run/redis-immich/redis.sock ${toString port} ${pkgs.redis}/bin/redis-cli";
        Restart = "on-failure";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
      };
    };
    MODULES.services.prometheus.scrapeJobs = lib.optionals config.MODULES.services.prometheus.enable [
      {
        job_name = "redis-immich";
        static_configs = [{targets = ["127.0.0.1:${toString port}"];}];
      }
    ];
    # BullMQ BZPOPMIN intentionally waits five seconds for work. Native Redis
    # execution time excludes that wait, unlike Coroot's wire-latency histogram.
    MODULES.services.corootAlerts.latencySlis."_:Unknown:redis-immich".histogramQuery = "redis_command_execution_duration_seconds_bucket";
  };
}
