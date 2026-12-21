# pi1 card: shared witness profile + DRBD enable. GO 2026-12-21: pi1 is an
# ACTIVE cluster member (hosts/ha-inventory.nix, id 2, enrolled IP recorded),
# so the fail-closed gate renders the mesh. Flash/rebuild only at GO.
{
  imports = [./pi.nix];
  WITNESS.enableDrbd = true;
}
