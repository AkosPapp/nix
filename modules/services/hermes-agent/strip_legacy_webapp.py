#!/usr/bin/env python3
"""Strip a legacy Nix `mkIf` internal repr from the webapp block of Hermes' config.yaml.

Written by MODULES.services.hermes-agent (the activation script
hermes-webapp-strip-legacy). Why it exists: `services.hermes-agent.settings` is
the fork's deepConfigType, whose merge folds RAW attrsets - so a value wrapped in
a *nested* `mkIf` is just a plain attrset to it, and its internal repr
({_type: "if", condition: ..., content: {...}}) rendered into config.yaml
verbatim (measured on hp 2026-12-12: the Webapp listener never saw an enabled
block). The module now uses lib.optionalAttrs, but the damage outlives the fix:
the fork's activation merge is ADDITIVE (nix overrides keys, never deletes them),
so the stale three keys survive every later clean deploy, and a settings-only
change does not move the unit's restart trigger - the gateway boots poisoned
forever. Idempotent and conservative: touches ONLY the webapp block, ONLY when it
still looks like a conditional repr, and only removes the three repr keys.

Runs as root in the activation script, before any Hermes unit starts (the fork
merges config.yaml at activation too, and the merge re-asserts the nix-managed
keys immediately after this runs).
"""

import sys

import yaml

# The three keys lib.mkIf's internal attrset carries. A block holding BOTH
# _type and content is the leak; anything else is left alone.
LEGACY_KEYS = frozenset({"_type", "condition", "content"})


def strip(path: str) -> int:
    with open(path) as f:
        cfg = yaml.safe_load(f) or {}
    if not isinstance(cfg, dict):
        return 0
    webapp = cfg.get("webapp")
    if not isinstance(webapp, dict) or not LEGACY_KEYS & set(webapp):
        return 0
    # An inner `content` dict is the real block the old definition carried; the
    # activation merge overwrites every key nix manages right after, so we do not
    # need to rescue it - only the unknown runtime keys (if any) beside the repr
    # matter, and those are exactly what is left once the three are gone.
    cleaned = {k: v for k, v in webapp.items() if k not in LEGACY_KEYS}
    if cleaned:
        cfg["webapp"] = cleaned
    else:
        # Nothing but the repr remained: drop the block so the merge writes the
        # clean nix shape from scratch instead of deep-merging into a stub.
        del cfg["webapp"]
    with open(path, "w") as f:
        yaml.safe_dump(cfg, f, sort_keys=True)
    return 1


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: strip_legacy_webapp.py <config.yaml>")
    if strip(sys.argv[1]):
        print(
            "hermes-agent: stripped the legacy mkIf repr from config.yaml's webapp block "
            "(the activation merge re-asserts the managed keys now)",
            file=sys.stderr,
        )
