#!/usr/bin/env python3
"""Reconcile Coroot's per-project alerting wiring from the Nix-given facts.

Runs hourly (and at boot) on the Coroot SERVER host as coroot-alert-configure, with the
bearer key of the "alerts-reconciler" service account (coroot-alerts.nix's derived auth
config file creates it; the secret rides LoadCredential). The integration is DB state, not
config-file state: declaring a project through the config file would replace its
UI-generated api_keys and make its settings read-only in the UI (bootstrap.go), which the
fleet does not want - so coroot-alerts.nix keeps only the service account in config and
this script drives the REST API the same way the UI does, idempotently:

  GET  /api/user                               -> every project id
  PUT  /api/project/<id>/integrations          -> base_url (links in notifications)
  PUT  /api/project/<id>/integrations/webhook  -> hp receiver url + token header + JSON
                                                  templates for alerts and incidents
  POST /api/project/<id>/application_categories-> route alerts+incidents to the webhook
                                                  for every category, EXCEPT the quiet
                                                  ones (coroot routes per category; the
                                                  integration's on/off flags merely
                                                  "allow" the destination - without this
                                                  POST nothing is ever sent). The body is
                                                  the GET view echoed back with webhook
                                                  routing forced on; a quiet category is
                                                  instead upserted (idempotent, same API
                                                  the UI "new category" uses) with all
                                                  three notification kinds off, and the
                                                  loop skips it - so the hourly pass can
                                                  never re-arm an app nobody expects up.

Quiet categories come from the "quiet_categories" credential (mounted by the unit from the
Nix-rendered JSON, MODULES.services.corootAlerts.quietCategories): an object of
name -> custom_patterns (app ids are "<namespace>/<name>", "_" for the empty systemd
namespace, matched per space-separated glob by db/application_categories.go). The
notification pipeline drops every alert/incident whose app's category has notifications
off (notifications/alerts.go, incidents.go), so nothing reaches the webhook (and hence no
Matrix message); the alerts and incidents themselves are still computed and visible in the
Coroot UI. Malformed config (not an object of str -> str) fails the pass loudly.

All settings are DB-persisted, so an occasional failure just retries next hour; exit 0
only when every step succeeded (the unit's Restart=OnFailure drives the backoff). The
one exception is the SLOLatency loop: an app id that doesn't exist in a project (or a
changed SLO endpoint shape) must not stop the integrations/quiet-category reconcile for
every project, so each (project, app) sync is isolated - it prints to stderr and moves
on. Credential-class failures (401, 5xx) still abort the whole run loudly.
"""

import json
import os
import pathlib
import sys
import urllib.error
import urllib.request

COROOT = os.environ["COROOT_ALERTS_COROOT_URL"].rstrip("/")
WEBHOOK_URL = os.environ["COROOT_ALERTS_WEBHOOK_URL"].rstrip("/") + os.environ.get("COROOT_ALERTS_WEBHOOK_PATH", "/")
BASE_URL = os.environ.get("COROOT_ALERTS_BASE_URL", COROOT)
TEMPLATE = os.environ.get("COROOT_ALERTS_TEMPLATE", "{{ json . }}")
CREDS = pathlib.Path(os.environ["CREDENTIALS_DIRECTORY"])

KEY = (CREDS / "admin_key").read_text().strip()
TOKEN = (CREDS / "webhook_token").read_text().strip()
if not (KEY and TOKEN):
    raise SystemExit("empty bearer key or webhook token credential")

# Absent credential (quietCategories = {}, the fleet default) -> nothing quiet.
QUIET_FILE = CREDS / "quiet_categories"
QUIET = json.loads(QUIET_FILE.read_text()) if QUIET_FILE.exists() else {}
if not isinstance(QUIET, dict) or not all(isinstance(k, str) and isinstance(v, str) for k, v in QUIET.items()):
    raise SystemExit("quiet_categories credential must be a JSON object of name -> custom_patterns")

LATENCY_FILE = CREDS / "latency_slis"
LATENCY_SLIS = json.loads(LATENCY_FILE.read_text()) if LATENCY_FILE.exists() else {}


class PerAppError(Exception):
    """An error scoped to one (project, app): the SLO reconcile isolates these."""


def call(method, path, body=None):
    req = urllib.request.Request(
        COROOT + path,
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={
            "Content-Type": "application/json",
            # api/auth.go GetUser: "Authorization: Bearer <api key>" resolves the service
            # account, and the Admin role covers Settings+Integrations edit everywhere.
            "Authorization": "Bearer " + KEY,
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            raw = r.read()
            return json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")[:300]
        # 400/404 on an app-scoped path means that (project, app) simply isn't there;
        # the SLO loop catches PerAppError and skips it. Anything else (401 = bad key,
        # 5xx = coroot down) breaks every project, so it must fail the run loudly.
        if e.code in (400, 404):
            raise PerAppError(f"{method} {path}: HTTP {e.code}: {detail}") from None
        raise SystemExit(f"{method} {path}: HTTP {e.code}: {detail}") from None
    except OSError as e:
        raise SystemExit(f"{method} {path}: {e}") from None


def main():
    user = call("GET", "/api/user")
    projects = [p["id"] for p in (user or {}).get("projects", [])]
    if not projects:
        raise SystemExit("no projects visible to the reconciler - coroot not ready?")

    for pid in projects:
        for app_id, sli in LATENCY_SLIS.items():
            path = f"/api/project/{pid}/app/{pid}:{app_id}/inspection/SLOLatency/config"
            try:
                desired = {
                    "custom": True,
                    "histogram_query": sli["histogramQuery"],
                    "objective_bucket": sli["objectiveBucket"],
                    "objective_percentage": sli["objectivePercentage"],
                }
                got = call("GET", path)
                # A missing "form"/"configs" (fresh app with no SLO yet, or a changed
                # API shape) reads as "no current config", so we POST the desired one.
                current = ((got or {}).get("form") or {}).get("configs")
                if not current or any(current[0].get(k) != v for k, v in desired.items()):
                    call("POST", path, {"configs": [desired], "default": False})
            except (PerAppError, KeyError, AttributeError, TypeError) as exc:
                print(
                    f"coroot-alert-configure: SLO {pid}:{app_id} skipped: {exc}",
                    file=sys.stderr,
                    flush=True,
                )
                continue
        call("PUT", f"/api/project/{pid}/integrations", {"base_url": BASE_URL})
        call(
            "PUT",
            f"/api/project/{pid}/integrations/webhook",
            {
                "url": WEBHOOK_URL,
                "custom_headers": [{"key": "x-coroot-token", "value": TOKEN}],
                "alerts": True,
                "incidents": True,
                "deployments": False,
                "alert_template": TEMPLATE,
                "incident_template": TEMPLATE,
            },
        )
        for name, patterns in QUIET.items():
            # Upsert: POST application_categories is save-or-update by name, so this both
            # creates the category and re-syncs its patterns and its OFF switches every
            # pass. Dropping one glob here makes its apps fall back to "application"
            # (CalcApplicationCategory matches custom patterns first) and notify again.
            call(
                "POST",
                f"/api/project/{pid}/application_categories",
                {
                    "action": "",
                    "id": name,
                    "name": name,
                    "builtin": False,
                    "default": False,
                    "builtin_patterns": "",
                    "custom_patterns": patterns,
                    "notification_settings": {
                        "alerts": {"enabled": False, "webhook": {"enabled": False}},
                        "incidents": {"enabled": False, "webhook": {"enabled": False}},
                        "deployments": {"enabled": False},
                    },
                },
            )
        for cat in call("GET", f"/api/project/{pid}/application_categories") or []:
            if cat["name"] in QUIET:
                continue  # the one loop that could re-arm a quiet app - skip it
            ns = cat.get("notification_settings") or {}
            for kind in ("alerts", "incidents"):
                block = ns.setdefault(kind, {})
                block["enabled"] = True
                block["webhook"] = {"enabled": True}
            call(
                "POST",
                f"/api/project/{pid}/application_categories",
                {
                    "action": "",
                    "id": cat["name"],
                    "name": cat["name"],
                    "builtin": cat.get("builtin", False),
                    "default": cat.get("default", False),
                    "builtin_patterns": cat.get("builtin_patterns", ""),
                    "custom_patterns": cat.get("custom_patterns", ""),
                    "notification_settings": ns,
                },
            )
    print(
        f"coroot-alert-configure: wired {len(projects)} project(s) -> {WEBHOOK_URL}"
        f" ({len(QUIET)} quiet categor{'y' if len(QUIET) == 1 else 'ies'})",
        flush=True,
    )


if __name__ == "__main__":
    sys.exit(main())
