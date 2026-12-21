"""Batching suite for the coroot-alerts receiver (no network, no secrets, no real webhook).

Run:  python3 tests/coroot-alerts-batch-test.py
Boots the REAL receiver as a subprocess with COROOT_ALERTS_DRY_RUN=1 (every would-be
Matrix message is printed to stdout as a `DRYRUN {json}` line and nothing else touches the
homeserver), POSTs synthetic coroot payloads over loopback with short hold/cap windows,
and asserts on the exact DRYRUN records + the state-dir spool. Covers the 2026-12-21
incident shape: 10 recoveries in a burst -> exactly 1 message; isolated recovery -> 1
message after the window; continuous trickle -> cap forces the flush; firing alerts stay
immediate; a spool surviving a restart flushes (stale spool => one catch-up message on
boot, immediately).
"""

import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
RECEIVER = os.environ.get(
    "COROOT_ALERTS_RECEIVER", os.path.join(REPO, "modules", "services", "coroot-alerts", "receiver.py")
)
TOKEN = "synthetic-token-9d4c-never-leak"
PORT = int(os.environ.get("COROOT_ALERTS_TEST_PORT", "18931"))
BASE = f"http://127.0.0.1:{PORT}"

FAILURES = []


def check(name, cond, detail=""):
    status = "PASS" if cond else "FAIL"
    print(f"{status}: {name}" + (f"  [{detail}]" if detail and not cond else ""))
    if not cond:
        FAILURES.append(name)


def alert_payload(n, status="OK", severity="WARNING"):
    """A coroot AlertTemplateValues document; status OK means 'resolved'."""
    return {
        "status": status,
        "project_name": "default",
        "application": {"namespace": "_", "kind": "systemd-unit", "name": f"synthetic-{n}"},
        "rule_name": f"synthetic-rule-{n}",
        "severity": severity,
        "summary": f"synthetic alert {n}",
        "details": [{"name": "value", "value": "1"}],
        "duration": "5m",
        "url": "http://coroot.example/alert",
    }


class Runner:
    """One receiver subprocess with its own state dir; collects DRYRUN lines from stdout."""

    def __init__(self, hold, max_hold, state_dir=None):
        self.tmp = pathlib.Path(tempfile.mkdtemp(prefix="coroot-batch-test."))
        (self.tmp / "token").write_text(TOKEN + "\n")
        (self.tmp / "password").write_text("unused-in-dry-run\n")
        self.owns_state = state_dir is None
        self.state = pathlib.Path(state_dir) if state_dir else self.tmp / "state"
        self.state.mkdir(parents=True, exist_ok=True)
        env = dict(
            os.environ,
            COROOT_ALERTS_PORT=str(PORT),
            COROOT_ALERTS_LISTEN="127.0.0.1",
            COROOT_ALERTS_MATRIX_URL="http://127.0.0.1:1",  # never dialed: dry-run returns pre-login
            COROOT_ALERTS_MATRIX_BOT_ID="@coroot:test",
            COROOT_ALERTS_MATRIX_ADMIN_ID="@akos:test",
            COROOT_ALERTS_MATRIX_AGENT_ID="",
            COROOT_ALERTS_DIAGNOSE_ON="WARNING,CRITICAL",
            COROOT_ALERTS_STATE_DIR=str(self.state),
            COROOT_ALERTS_TOKEN_FILE=str(self.tmp / "token"),
            COROOT_ALERTS_PASSWORD_FILE=str(self.tmp / "password"),
            COROOT_ALERTS_DRY_RUN="1",
            COROOT_ALERTS_RECOVERY_HOLD_SECONDS=str(hold),
            COROOT_ALERTS_RECOVERY_MAX_HOLD_SECONDS=str(max_hold),
        )
        for k in ("CREDENTIALS_DIRECTORY", "COROOT_ALERTS_PROMPT"):
            env.pop(k, None)
        self.log = []
        self.messages = []  # (t_start_relative, parsed DRYRUN record)
        self.proc = subprocess.Popen(
            [sys.executable, RECEIVER], env=env, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, text=True,
        )
        self.t0 = time.time()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait_for_health()

    def _pump(self):
        for line in self.proc.stdout:
            self.log.append(line.rstrip())
            if line.startswith("DRYRUN "):
                self.messages.append((time.time() - self.t0, json.loads(line[len("DRYRUN "):])))

    def wait_for_health(self, timeout=10):
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(BASE + "/healthz", timeout=2) as r:
                    if r.status == 200:
                        return
            except (urllib.error.URLError, OSError):
                if self.proc.poll() is not None:
                    raise RuntimeError("receiver died on boot:\n" + "\n".join(self.log))
                time.sleep(0.15)
        raise RuntimeError("receiver never became healthy:\n" + "\n".join(self.log))

    def post_alert(self, payload):
        req = urllib.request.Request(
            BASE + "/",
            data=json.dumps(payload).encode(),
            method="POST",
            headers={"Content-Type": "application/json", "x-coroot-token": TOKEN},
        )
        try:
            with urllib.request.urlopen(req, timeout=5) as r:
                return r.status
        except urllib.error.HTTPError as e:
            return e.code

    def wait_messages(self, n, timeout):
        """Wait until at least n DRYRUN messages were seen; returns them all."""
        deadline = time.time() + timeout
        while len(self.messages) < n and time.time() < deadline:
            time.sleep(0.05)
        return list(self.messages)

    def spool(self):
        try:
            return json.loads((self.state / "pending-recoveries.json").read_text())
        except (OSError, ValueError):
            return None

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        shutil.rmtree(self.tmp, ignore_errors=True)


def test_burst_then_isolated():
    """10 recoveries inside the window => exactly 1 message; a firing alert amid them =>
    immediate; an isolated recovery after the quiet => its own message, hold-window later."""
    r = Runner(hold=4, max_hold=60)
    try:
        codes = [r.post_alert(alert_payload(i)) for i in range(10)]
        check("burst accepted (202)", all(c == 202 for c in codes), repr(codes))
        fired = r.post_alert(alert_payload("fire", status="FIRING", severity="CRITICAL"))
        check("firing accepted (200)", fired == 200, str(fired))
        t_fire = time.time() - r.t0
        msgs = r.wait_messages(1, 3)
        check("firing delivered immediately, before any batch",
              len(msgs) == 1 and "synthetic-rule-fire" in msgs[0][1]["body"],
              repr([m[1]["body"] for m in msgs]))
        msgs = r.wait_messages(2, 12)
        check("burst => exactly 1 batch message (plus the firing one)", len(msgs) == 2, f"{len(msgs)} messages")
        batch = msgs[1][1]
        check("batch is the admin DM", batch["key"] == "admin-alert")
        check("batch header counts 10", "10 Coroot alerts resolved" in batch["body"], batch["body"][:90])
        check("batch lists all 10 rules", all(f"synthetic-rule-{i}" in batch["body"] for i in range(10)))
        check("batch did not swallow the firing alert's message", len(msgs) == 2)
        n_after = len(r.messages)
        time.sleep(5)
        check("no stray flush after the batch", len(r.messages) == n_after)
        check("spool cleared after flush", r.spool() is None)
        # isolated recovery: arrives verbatim, hold-window after it was posted
        t_solo = time.time() - r.t0
        r.post_alert(alert_payload("solo"))
        msgs = r.wait_messages(3, 10)
        check("isolated delivered", len(msgs) == 3, f"{len(msgs)}")
        solo = msgs[2][1]
        check("isolated keeps full text",
              "synthetic-rule-solo" in solo["body"] and "synthetic alert solo" in solo["body"])
        check("isolated not merged with the burst", "synthetic-rule-0" not in solo["body"])
        waited = msgs[2][0] - t_solo
        check("isolated waited ~hold (not instant)", 3.5 <= waited <= 9.0, f"{waited:.2f}s")
        check("isolated fired well after the burst batch", msgs[2][0] > msgs[1][0] + 4)
        check("nothing waited absurdly long", t_fire < 2.0, f"firing took {t_fire:.2f}s")
    finally:
        r.stop()


def test_cap():
    """Trickle with gaps < hold but total > cap: the flush is forced ~cap after the
    FIRST event even though the window keeps extending; the tail follows after hold."""
    r = Runner(hold=3, max_hold=6)
    try:
        for i in range(6):
            r.post_alert(alert_payload(i))
            time.sleep(1.5)  # 9s of trickling; each gap < hold
        msgs = r.wait_messages(1, 9)
        check("cap forced a flush during the trickle", len(msgs) >= 1, "no message by cap")
        if msgs:
            ts, first = msgs[0]
            check("flush near cap after first event", 5.0 <= ts <= 8.0, f"{ts:.2f}s")
            check("capped batch holds the early events", "synthetic-rule-0" in first["body"])
            check("capped batch is partial", "synthetic-rule-5" not in first["body"], first["body"])
        msgs = r.wait_messages(2, 8)
        check("late remainder flushed as a second batch", len(msgs) == 2, f"{len(msgs)}")
        if len(msgs) == 2:
            check("remainder holds the late events", "synthetic-rule-5" in msgs[1][1]["body"])
    finally:
        r.stop()


def test_spool_restart():
    """Restart-safety: held recoveries live in the state-dir spool; a boot whose spool
    is older than the cap flushes ONE catch-up message immediately."""
    state = pathlib.Path(tempfile.mkdtemp(prefix="coroot-batch-state."))
    try:
        r = Runner(hold=600, max_hold=1800, state_dir=state)  # holds, never flushes in-test
        for i in range(3):
            r.post_alert(alert_payload(i))
        time.sleep(0.6)
        spool = r.spool()
        check("held events spooled to state dir", spool is not None and len(spool) == 3, repr(spool))
        check("nothing delivered while held", len(r.messages) == 0)
        r.proc.kill()
        r.proc.wait()
        r.stop()
        # age the spool past the cap (simulates the unit being down through an outage)
        f = state / "pending-recoveries.json"
        data = json.loads(f.read_text())
        for e in data:
            e["ts"] -= 4000
        f.write_text(json.dumps(data))
        r2 = Runner(hold=3, max_hold=60, state_dir=state)  # boots WITH the stale spool
        try:
            msgs = r2.wait_messages(1, 5)
            check("stale spool => exactly 1 catch-up message on boot", len(msgs) == 1, f"{len(msgs)}")
            body = msgs[0][1]["body"] if msgs else ""
            check("catch-up lists all spooled events", all(f"synthetic-rule-{i}" in body for i in range(3)), body)
            check("catch-up header counts them", "3 Coroot alerts resolved" in body, body[:90])
            waited = msgs[0][0] if msgs else 99
            check("stale spool flushed immediately (not after hold)", waited < 3.0, f"{waited:.2f}s")
            check("spool cleared by the catch-up flush", r2.spool() is None)
        finally:
            r2.stop()
    finally:
        shutil.rmtree(state, ignore_errors=True)


if __name__ == "__main__":
    test_burst_then_isolated()
    test_cap()
    test_spool_restart()
    print(f"\n{3 - len(FAILURES)} passed, {len(FAILURES)} failed" + (f": {FAILURES}" if FAILURES else ""))
    sys.exit(1 if FAILURES else 0)
