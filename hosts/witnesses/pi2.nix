# pi2 card: shared witness profile + DRBD enable. GO 2026-12-21: pi2 is an
# ACTIVE cluster member (hosts/ha-inventory.nix, id 3, enrolled IP recorded;
# plain RPi 3B board - stock firmware set covers its CYW43430 radio). Flash/
# rebuild only at GO.
{
  imports = [./pi.nix];
  WITNESS.enableDrbd = true;
}
