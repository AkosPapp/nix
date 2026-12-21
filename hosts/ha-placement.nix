# Offline promoter placement for the hp/akos01 pair; applying it activates
# nothing. start-only keeps a running placement put — rebalance is controlled
# only: `drbd-reactorctl evict --keep-masked <resource>`, both disks UpToDate.
# Exposed as `nix build .#ha-placement` (flake.nix).
{pkgs}: let
  tomlFormat = pkgs.formats.toml {};

  # The placement table itself, exposed so modules/system/service-ha.nix can
  # tell which side of the pair is the DORMANT partner of a resource (the
  # non-preferred node) without re-deriving - single source of truth stays
  # this file. {resource -> [preferred node names, first = home]}.
  preferredNodes = {
    vaultwarden = [
      "akos01"
      "hp"
    ];
    omniroute = [
      "hp"
      "akos01"
    ];
  };

  # One .toml per resource (drbd-reactor v1.12.0 schema). Start order = unlock,
  # DRBD mount, state bind mount, app target; the mount unit names are the
  # systemd escapes of /srv/ha/<res> and /var/lib/<res> (plain ASCII here).
  # Vaultwarden's state dir is "vaultwarden" (stateVersion >= 24.11, fleet
  # uses 26.11).
  promoterFile = resource: preferredNodes:
    tomlFormat.generate "${resource}-placement.toml" {
      promoter = [
        {
          resources."${resource}" = {
            start = [
              "ha-unlock-${resource}.service"
              "srv-ha-${resource}.mount"
              "var-lib-${resource}.mount"
              "ha-${resource}.target"
            ];
            preferred-nodes = preferredNodes;
            preferred-nodes-policy = "start-only";
            on-quorum-loss = "shutdown";
            on-drbd-demote-failure = "reboot-immediate";
            stop-services-on-exit = true;
          };
        }
      ];
    };

  # Each app's current home preferred first: gateway -> hp, passwords -> akos01.
  omniroute = promoterFile "omniroute" preferredNodes.omniroute;
  vaultwarden = promoterFile "vaultwarden" preferredNodes.vaultwarden;
in {
  farm = pkgs.linkFarm "ha-placement" [
    {
      name = "omniroute.toml";
      path = omniroute;
    }
    {
      name = "vaultwarden.toml";
      path = vaultwarden;
    }
  ];
  inherit preferredNodes;
}
