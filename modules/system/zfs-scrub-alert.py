#!/usr/bin/env python3
"""ZFS scrub watchdog -> the fleet's Matrix alert door (coroot-alerts webhook).

One script, two entry points, so "scrub found errors" and "scrub never ran" reach the
same @coroot DM the owner reads today:

  * zfs-scrub-alert.py scrub-finish <pool>  - run by the zed hook
    /etc/zfs/zed.d/scrub_finish-coroot-alert.sh the moment a scrub ends: alerts at once
    if the pool is unhealthy or the scan finished with data errors (and, when
    ZFS_SCRUB_NOTIFY_SUCCESS=1, posts a clean-completion note).
  * zfs-scrub-alert.py check                - the hourly systemd timer: evaluates every
    pool (health, scan errors, stuck scrub, and STALENESS - last successful scrub
    older than ZFS_SCRUB_STALE_AFTER). This is the half zed cannot cover: a broken or
    never-started scrub emits no event at all, so only a periodic look catches it.

The POST body is a Coroot AlertTemplateValues document ({status, rule_name, severity,
summary, application{name,namespace,kind}, details[]}), which
modules/services/coroot-alerts/receiver.py renders into the "Coroot alerts" Matrix DM -
the fleet's proven alert route (there is no Alertmanager yet, and the Prometheus rules
dir is runtime-syncthing state, not git, so a rule-based route would reach nobody).

Delivery dedupe lives in $ZFS_SCRUB_STATE_DIR (one JSON file per pool holding the last
alerted condition): a condition that persists is announced once, only a CHANGED
condition or the recovery (bad -> clean posts an OK) sends again - the hourly re-check
must not spam the room across a multi-day outage. State is written only after a
successful POST, so an unreachable receiver retries on the next tick.

Exit codes: 0 = nothing to send or all sent; 1 = an alert failed to deliver.
"""

import json
import os
import pathlib
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

ZPOOL = os.environ.get("ZFS_SCRUB_ZPOOL", "zpool")
HOST = socket.gethostname()
STATE_DIR = pathlib.Path(os.environ.get("ZFS_SCRUB_STATE_DIR", "/var/lib/zfs-scrub-check"))
STALE_AFTER = int(os.environ.get("ZFS_SCRUB_STALE_AFTER", "777600"))  # 9d
NOTIFY_SUCCESS = os.environ.get("ZFS_SCRUB_NOTIFY_SUCCESS", "0") == "1"
TOKEN_FILE = os.environ.get("ZFS_SCRUB_ALERT_TOKEN_FILE") or (os.environ["CREDENTIALS_DIRECTORY"] + "/webhook_token")
URL = os.environ["ZFS_SCRUB_ALERT_URL"]

# "scrub repaired 0B in 00:10:56 with 0 errors on Mon Dec 14 04:57:45 2026"
# "resilvered 512G in 00:10:56 with 0 errors on <date>" (same tail shape)
SCAN_DONE = re.compile(r"with (\d+) errors on (\w{3} \w{3} +\d+ \d+:\d+:\d+ \d{4})$")
# "scan: scrub in progress since Thu Dec 17 03:00:00 2026"; with autotrim running
# OpenZFS prints the AMBIGUOUS "TRIM or scrub in progress" - the trim alternative,
# anchored first and case-insensitive, claims that line for the trim branch (a TRIM
# must not mask scrub staleness; daily autotrim would otherwise silence the watch).
SCAN_IN_PROGRESS = re.compile(r"(trim|scrub|resilver) in progress", re.IGNORECASE)
HISTORY_CMD = re.compile(r"^(\d{4}-\d{2}-\d{2}\.\d{2}:\d{2}:\d{2}) zpool scrub\b")


def zpool_run(*args, pool=None):
    argv = [ZPOOL, *[str(a) for a in args]] + ([pool] if pool else [])
    r = subprocess.run(argv, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"{' '.join(argv)}: {r.stderr.strip() or r.stdout.strip()}")
    return r.stdout


def history_scrub_epoch(pool):
    """Start epoch of the most recent `zpool scrub <pool>` command, or None.

    zpool 2.4 has no scrub-timestamp pool property (verified on the fleet's 2.4.5:
    only last_scrubbed_txg), and the `scan:` status line stops showing the last
    scrub once a later scan (resilver, TRIM) takes its place - the command history
    is the durable "when did scrubbing last run" source, used as the staleness
    fallback and for in-progress age. It records the START, so the measured age is
    conservative (never under-flags).
    """
    best = None
    try:
        for line in zpool_run("history", pool=pool).splitlines():
            m = HISTORY_CMD.match(line.strip())
            if m:
                best = m.group(1)
    except RuntimeError:
        return None
    if best is None:
        return None
    try:
        return int(time.mktime(time.strptime(best, "%Y-%m-%d.%H:%M:%S")))
    except ValueError:
        return None


def scan_line(pool):
    for line in zpool_run("status", pool=pool).splitlines():
        stripped = line.strip()
        if stripped.startswith("scan:"):
            return " ".join(stripped[5:].split())
    return ""


def parse_scan_date(text):
    try:
        return int(time.mktime(time.strptime(text, "%a %b %d %H:%M:%S %Y")))
    except ValueError:
        return None


def evaluate(pool, now):
    """(condition, severity, summary) when the pool needs an alert, else None."""
    health = zpool_run("list", "-H", "-o", "health", pool=pool).strip()
    scan = scan_line(pool)

    if health != "ONLINE":
        return ("unhealthy", "critical", f"ZFS pool {pool} on {HOST} is {health} (scan: {scan or 'none'})")

    m_prog = SCAN_IN_PROGRESS.search(scan)
    if m_prog and m_prog.group(1) != "trim":
        # A running scrub/resilver is never stale; a scan RUNNING for twice the stale
        # threshold is its own failure mode (stuck pool), flagged via the history start.
        started = history_scrub_epoch(pool)
        if started is not None and now - started > 2 * STALE_AFTER:
            return (
                "scrub-stuck",
                "warning",
                f"ZFS scrub on {pool} ({HOST}) still in progress after "
                f"{(now - started) // 86400} days: {scan}",
            )
        return None
    # ("trim in progress" falls through: daily autotrim must not mask scrub staleness.)

    m = SCAN_DONE.search(scan)
    if m and int(m.group(1)) > 0:
        # Scan finished with damage the replica could not repair: the loud one
        # (scrub or resilver - the scan line quoted below says which).
        return ("scan-errors", "critical", f"ZFS scan of {pool} on {HOST} finished with {m.group(1)} errors: {scan}")

    if m and scan.startswith("scrub"):
        # "scrub repaired <size> in <time> with 0 errors on <date>" - a clean scrub
        # completion (2.4 always uses this shape, even for 0B repaired).
        last = parse_scan_date(m.group(2))
    else:
        # The scan line is not a clean scrub completion (resilver/TRIM masked it, the
        # scrub was cancelled, or there is none): fall back to the history.
        last = history_scrub_epoch(pool)

    if last is None:
        return ("scrub-stale", "warning", f"No completed ZFS scrub found on {pool} ({HOST}) - never scrubbed as far as history knows")
    if now - last > STALE_AFTER:
        return (
            "scrub-stale",
            "warning",
            f"ZFS scrub on {pool} ({HOST}) is stale: last scrub ran {(now - last) / 86400:.1f} days ago, "
            f"alert threshold is {STALE_AFTER // 86400} days (scan: {scan or 'none'})",
        )
    return None


def deliver(sev, rule_name, summary, pool, status):
    """POST a Coroot AlertTemplateValues payload; True when the receiver took it."""
    try:
        token = pathlib.Path(TOKEN_FILE).read_text().strip()
    except OSError as e:
        print(f"cannot read webhook token ({TOKEN_FILE}): {e}", file=sys.stderr)
        return False
    payload = {
        "status": status,
        "rule_name": rule_name,
        "severity": "OK" if status == "OK" else sev,
        "summary": summary,
        "application": {"namespace": "zfs", "kind": "host", "name": f"{HOST}/{pool}"},
        "details": [
            {"name": "host", "value": HOST},
            {"name": "pool", "value": pool},
        ],
    }
    req = urllib.request.Request(
        URL,
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", "x-coroot-token": token},
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            r.read()
        return True
    except (urllib.error.URLError, OSError) as e:
        print(f"alert POST to {URL} failed: {e}", file=sys.stderr)
        return False


def state_file(pool):
    return STATE_DIR / f"{pool}.json"


def load_state(pool):
    try:
        return json.loads(state_file(pool).read_text())
    except (OSError, ValueError):
        return None


def alert_pool(pool, ev, force_note=False):
    """Deliver condition changes / recoveries for one pool. False => a delivery failed."""
    old = load_state(pool)
    rule = f"ZFS scrub ({pool})"
    if ev is None:
        if old is not None:
            if not deliver("OK", rule, f"{pool} on {HOST} healthy again: '{old['state']}' cleared", pool, "OK"):
                return False
            try:
                state_file(pool).unlink()
            except OSError:
                pass
            return True
        if force_note and NOTIFY_SUCCESS:
            return deliver("info", rule, f"ZFS scrub of {pool} on {HOST} finished clean: {scan_line(pool)}", pool, "firing")
        return True

    if old is not None and old.get("state") == ev[0]:
        return True  # same condition, already announced
    if not deliver(ev[1], f"{rule} {ev[0]}", ev[2], pool, "firing"):
        return False
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        state_file(pool).write_text(json.dumps({"state": ev[0], "at": int(time.time())}))
    except OSError as e:
        print(f"cannot write state for {pool}: {e}", file=sys.stderr)
        return False
    return True


def pool_list():
    override = os.environ.get("ZFS_SCRUB_POOLS", "").split()
    if override:
        return override
    return zpool_run("list", "-H", "-o", "name").split()


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "check"
    now = int(time.time())
    try:
        pools = sys.argv[2:] if mode == "scrub-finish" else pool_list()
    except RuntimeError as e:
        print(str(e), file=sys.stderr)
        return 1
    ok = True
    for pool in pools:
        try:
            ev = evaluate(pool, now)
        except RuntimeError as e:
            print(f"cannot evaluate {pool}: {e}", file=sys.stderr)
            ok = False
            continue
        if not alert_pool(pool, ev, force_note=(mode == "scrub-finish")):
            ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
