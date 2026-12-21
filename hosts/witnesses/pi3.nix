# pi3 card: shared witness profile, DRBD STAYS OFF. Its inventory id 4 is
# reserved and inactive (hosts/ha-inventory.nix): enabling here would trip
# the module's fail-closed assertion (not an ACTIVE member) at eval. Joining
# = flip `active` + record the enrolled IP there, then enable here - one
# deliberate edit pair, never automatic.
{
  imports = [./pi.nix];
  WITNESS.enableDrbd = false;
}
