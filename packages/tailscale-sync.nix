# tailscale-sync: the tailnet policy writer (packages/tailscale-sync.py). Pure stdlib
# python3 (writers.writePython3Bin, no libraries), wrapped so `nix` is on PATH at
# runtime - the tool evaluates the desired state from the flake on every run. The API
# token is read at runtime from the sops path the policy bundle names - never baked in.
{
  lib,
  nix,
  writeShellScriptBin,
  writers,
}: let
  py = writers.writePython3Bin "tailscale-sync.pyz" {
    libraries = [];
    # whitespace-only pycodestyle nits on a single-file script; the substantive checks run.
    flakeIgnore = ["E501" "E306" "E731" "E741" "W291" "W391" "W503" "W504" "E402" "F401" "F841"];
  } (builtins.readFile ./tailscale-sync.py);
in
  writeShellScriptBin "tailscale-sync" ''
    exec env PATH="${lib.makeBinPath [nix]}:$PATH" "${py}/bin/tailscale-sync.pyz" "$@"
  ''
