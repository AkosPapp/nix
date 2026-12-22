# The DRBD cluster's member facts, declared exactly once (service-HA plan
# step 2). Pure data - no options, no module system - so both the x86 fleet
# loop (via modules/system/service-ha.nix, auto-imported) and the aarch64
# witness loop (hosts/witnesses/pi.nix imports that module) consume the
# same values and render byte-identical resource text.
#
# drbdadm matches `on <name>` against each node's hostname, so the keys ARE
# the real host names - exactly what networking.hostName sets on each box.
#
# Node id doctrine (never renumber once enrolled): 0 = hp, 1 = akos01,
# 2..4 = pi1..pi3 in sorted order. Data-host tailnet IPs are DERIVED from
# each host's own MODULES.networking.tailscale.hostIP, so the pair can
# never drift from the fleet truth. Witness addresses are unknown until
# manual enrollment: null until recorded here by hand after `tailscale up`
# (RUNBOOK §4) - no invented IP ever reaches a shipped image.
#
# `active` is the membership switch: only active members are rendered into
# the resources and REQUIRED by the service-ha gate. An active member with
# a missing/invalid/duplicate address FAILS enablement (selected peers are
# never silently dropped); an inactive one is excluded entirely, so the
# cluster can run at four nodes now and grow to five by flipping `active`
# plus recording the address - one deliberate edit, no partial states.
# DRBD `quorum majority` counts the two DISKFUL voters and the diskless
# TIEBREAKERS separately (RUNBOOK §4.4), not "N equal votes": both data
# hosts up is quorate without any tiebreaker vote; after losing one data
# host, the survivor retains quorum only with the majority of tiebreakers
# connected on its side (2 of the 3 active witnesses pi1+pi2+pi3 as of
# 2026-12-21) and only if it was previously quorate - tiebreaker votes
# never re-establish lost quorum. A lone data host without tiebreaker
# majority can never become the single current primary.
{nixosConfigurations}: {
  # Promoter preference lives in hosts/ha-placement.nix; this pair ordering
  # is the stable node-id assignment: preferred = id 0, standby = id 1.
  pair = {
    preferred = "hp";
    standby = "akos01";
  };

  members = {
    hp = {
      nodeId = 0;
      role = "data";
      active = true;
      ip = nixosConfigurations.hp.config.MODULES.networking.tailscale.hostIP or null;
    };
    akos01 = {
      nodeId = 1;
      role = "data";
      active = true;
      ip = nixosConfigurations.akos01.config.MODULES.networking.tailscale.hostIP or null;
    };
    pi1 = {
      nodeId = 2;
      role = "witness";
      active = true;
      # Enrolled 2026-12-20 (RUNBOOK §4): recorded tailnet address.
      ip = "100.77.244.21";
    };
    pi2 = {
      nodeId = 3;
      role = "witness";
      active = true;
      # Enrolled 2026-12-20 (RUNBOOK §4): recorded tailnet address.
      ip = "100.107.55.82";
    };
    pi3 = {
      nodeId = 4;
      role = "witness";
      active = true;
      # Enrolled 2026-12-21 (RUNBOOK §4): owner flashed+booted the card; it
      # self-enrolled pre-tagged (tag:server,tag:ha-witness, approved by the
      # tailnet policy). Address recorded together with active=true, same
      # doctrine as pi1/pi2. Tiebreaker pool is now 3 -> majority 2: the
      # degraded survivor tolerates losing ONE witness (was 2-of-2, where a
      # single witness dropout froze failover).
      ip = "100.108.178.69";
    };
  };
}
