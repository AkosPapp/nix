# pi3 card: shared witness profile + DRBD enable. GO 2026-12-21: the owner
# flashed+booted the card, it enrolled pre-tagged, and its address is
# recorded with active=true in hosts/ha-inventory.nix (id 4), so the
# fail-closed gate renders the 5-node mesh here. Same posture as
# pi1.nix/pi2.nix: the shipped image carries no mesh (it was built while
# pi3 was inactive), so the card needs this generation installed before it
# can vote - see RUNBOOK §11.
{
  imports = [./pi.nix];
  WITNESS.enableDrbd = true;
}
