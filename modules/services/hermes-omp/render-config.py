#!/usr/bin/env python3
"""Render the Hermes account's omp config from the fleet-managed originals.

Written by MODULES.services.hermesOmp (the hermes-omp-refresh unit). Reads
/etc/omp/models.yml + /etc/omp/config.yml (the catalogue + settings overlay
omp.nix publishes) and writes HERMES-SPECIFIC copies, for two reasons the
shared files cannot be plain symlinks (both measured on hp 2026-12-12, in the
first day of this module):

  1. Egress jail. The hermes uid rides hermes-egress, which REJECTs every
     100.64.0.0/10 destination except pinned ip:port holes. models.yml spells
     the gateway as https://omniroute.hp/v1, and on the gateway host that name
     resolves to the machine's OWN tailnet IP:443 - no hole, connection dead
     (verified: `sudo -u hermes curl https://omniroute.hp/v1/models` -> 000).
     The jail DOES RETURN 127.0.0.1:PORTS.omniroute, and it is literally the
     same gateway process Traefik fronts there - so the hermes copy of the
     catalogue dials loopback instead of the tailnet name. Same route, same
     key, no firewall widening. (futurelab's public direct URL is untouched:
     the jail falls through to ACCEPT for public internet.)

  2. Memory. mnemopi (omp's session memory) is enabled per-host by
     MODULES.services.omp.omnirouteMemory, and on hp that means root's own
     config.yml does NOT carry the block. The hermes account gets it injected
     here so its parity promise holds without flipping root's behavior: same
     embedding model + instruct prefix as the laptop profile's block (omp.nix
     is the literal source), loopback embedding endpoint, per-account memory
     store (the DB lives under each HOME - this is the same BRAIN-SHAPED
     memory, not the same memories; nothing shared or synced).
"""

import sys

import yaml


def main() -> None:
    models_src, config_src, out_models, out_config, gateway_base, embed_model = sys.argv[1:7]

    with open(models_src) as f:
        models = yaml.safe_load(f) or {}
    providers = models.get("providers") or {}
    for pname, provider in providers.items():
        if not isinstance(provider, dict):
            continue
        # The shared catalogue's apiKey is a `!cat <sops mount>` command value;
        # the hermes uid cannot read root/secretOwner-only sops mounts, so point
        # it back at the env-name spelling its 0600 keys.env supplies.
        provider["apiKey"] = f"OMPI_{pname.upper()}_API_KEY"
    omniroute = providers.get("omniroute")
    if isinstance(omniroute, dict):
        omniroute["baseUrl"] = gateway_base
    with open(out_models, "w") as f:
        yaml.safe_dump(models, f, sort_keys=False)

    with open(config_src) as f:
        config = yaml.safe_load(f) or {}
    config["memory"] = {"backend": "mnemopi"}
    config["mnemopi"] = {
        "embeddingApiUrl": gateway_base,
        "embeddingModel": embed_model,
        # Verbatim the laptop profile's spelling (omp.nix's overlayYaml):
        # asymmetric Qwen3 embedding, query-side instruct prefix.
        "embeddingQueryPrefix": "Instruct: Retrieve relevant memories for the query\nQuery: ",
        "embeddingInputType": False,
    }
    # Same jail logic as the catalogue: the overlay's searxng endpoint is the
    # tailnet name (https://searx.hp), which the hermes-egress REJECTs. SearXNG
    # listens on loopback (PORTS.searx) behind that name; pass that spelling in
    # (empty arg = this host has no SearXNG, leave the overlay value alone).
    searx_loopback = sys.argv[7] if len(sys.argv) > 7 else ""
    if searx_loopback and isinstance(config.get("searxng"), dict):
        config["searxng"]["endpoint"] = searx_loopback
    with open(out_config, "w") as f:
        yaml.safe_dump(config, f, sort_keys=False)


if __name__ == "__main__":
    main()
