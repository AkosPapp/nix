"""MPD → ListenBrainz scrobbler (spec §5.4).

Run standalone:  python -m music_glue.scrobbler
Env: LISTENBRAINZ_TOKEN (required; exit 1 if unset), MUSIC_ROOT (default
/scratch/music), MPD_HOST/MPD_PORT (default 127.0.0.1:6600),
SCROBBLE_POLL_SECONDS (default 5), LISTENBRAINZ_API_BASE (default
https://api.listenbrainz.org; overridable for tests).

Scrobble rule
-------------
The loop polls MPD (`status` + `currentsong`) every SCROBBLE_POLL_SECONDS and
accumulates wall-clock seconds while state == 'play'; 'pause' does NOT accrue.
Song identity is (Artist, Title) only — seeks within the same song do not
start a new session, and a track is submitted at most once per play session.

When the song changes or playback stops, the finished session is judged:
if accrued >= duration/2 for duration <= 480s, else >= 240s (Last.fm
convention; unknown duration uses 240s), the listen is submitted with
listened_at = now - min(accrued, 14400), clamped to [now-14d+60s, now]
(ListenBrainz rejects listens older than 14 days or in the future).
Sessions that don't reach the threshold (skips) are NOT submitted but are
still written to the scrobbles audit table with status='skipped'.

Submit failures: 429/5xx retried with backoff (max 3 attempts), then stored
as status='error'; other 4xx stored immediately as 'error'. MPD being down or
restarting is tolerated: polls fail softly, the client reconnects with
exponential backoff, the loop never crashes. SIGTERM/SIGINT tear down cleanly.

Every decision lands as one row in `scrobbles` (state.db) — the audit log the
glue MCP tool scrobble_status() reads.
"""
from __future__ import annotations

import datetime as _dt
import os
import signal
import socket
import sys
import threading
import time

from . import config, db

DEFAULT_BASE = "https://api.listenbrainz.org"
_MAX_BACKOFF_SECONDS = 60.0
_LONG_TRACK_SECONDS = 480.0     # <=: threshold is half the duration
_FLAT_THRESHOLD_SECONDS = 240.0  # >: (and unknown duration) threshold is 240s
_MAX_ACCRUED_SECONDS = 14400.0   # listened_at never more than 4h in the past
_MAX_LISTEN_AGE_SECONDS = 14 * 86400  # LB rejects listens older than 14 days


def _log(msg: str) -> None:
    """Same append-only pattern as logger.log, but to logs/scrobbler.log."""
    try:
        config.ensure_dirs()
        path = config.within_root(config.logs_dir() / "scrobbler.log")
        stamp = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(f"{stamp} {msg}\n")
    except Exception:  # never let logging break the loop
        pass


# ---------------------------------------------------------------- rule (pure)
def should_scrobble(accrued: float, duration: float | None) -> bool:
    """Last.fm-style threshold: half the duration for tracks <= 480s, else
    a flat 240s (also used when the duration is unknown)."""
    if duration and 0 < duration <= _LONG_TRACK_SECONDS:
        return accrued >= duration / 2
    return accrued >= _FLAT_THRESHOLD_SECONDS


def clamp_listened_at(now: float, accrued: float) -> int:
    """listened_at = now - min(accrued, 4h), clamped so LB accepts it:
    never in the future, never older than 14 days."""
    ts = int(now) - int(min(max(accrued, 0.0), _MAX_ACCRUED_SECONDS))
    lo = int(now) - _MAX_LISTEN_AGE_SECONDS + 60
    return max(lo, min(ts, int(now)))


def build_payload(artist: str, title: str, album: str | None,
                  listened_at: int) -> dict:
    """ListenBrainz /1/submit-listens body for a single listen."""
    meta: dict = {"artist_name": artist, "track_name": title}
    if album:
        meta["release_name"] = album
    meta["additional_info"] = {"submission_client": "music-glue"}
    return {"listen_type": "single",
            "payload": [{"listened_at": int(listened_at),
                         "track_metadata": meta}]}


# ---------------------------------------------------------------- MPD client
def parse_fields(lines: str | list[str]) -> dict:
    """Parse `key: value` MPD response lines; keys lowercased, first
    occurrence wins (currentsong may repeat Artist: for performers)."""
    if isinstance(lines, str):
        lines = lines.splitlines()
    out: dict[str, str] = {}
    for line in lines:
        line = line.strip()
        if not line or ":" not in line:
            continue
        key, _, val = line.partition(":")
        key = key.strip().lower()
        if key and key not in out:
            out[key] = val.strip()
    return out


def _to_float(s: str | None) -> float | None:
    try:
        v = float(s)
    except (TypeError, ValueError):
        return None
    return v if v > 0 else None


class MpdError(RuntimeError):
    """ACK from the MPD daemon."""


class MpdClient:
    """Minimal stdlib MPD protocol client: greeting, one command per call,
    OK/ACK framing. Any transport hiccup raises ConnectionError so the
    caller can back off and reconnect."""

    def __init__(self, host: str = "127.0.0.1", port: int = 6600,
                 timeout: float = 5.0):
        self.host = host
        self.port = port
        self.timeout = timeout
        self._sock: socket.socket | None = None
        self._buf = b""

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
        self._sock = None
        self._buf = b""

    def _line(self) -> str:
        while b"\n" not in self._buf:
            try:
                chunk = self._sock.recv(4096)
            except OSError as e:
                raise ConnectionError(f"MPD read failed: {e}") from e
            if not chunk:
                raise ConnectionError("MPD closed the connection")
            self._buf += chunk
        line, self._buf = self._buf.split(b"\n", 1)
        return line.decode("utf-8", "replace").rstrip("\r")

    def connect(self) -> None:
        self.close()
        try:
            sock = socket.create_connection((self.host, self.port),
                                            timeout=self.timeout)
        except OSError as e:
            raise ConnectionError(f"cannot reach MPD at "
                                  f"{self.host}:{self.port}: {e}") from e
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self._sock = sock
        greeting = self._line()
        if not greeting.startswith("OK"):
            self.close()
            raise ConnectionError(f"unexpected MPD greeting: {greeting!r}")

    def command(self, name: str) -> list[str]:
        if self._sock is None:
            self.connect()
        try:
            self._sock.sendall((name + "\n").encode("utf-8"))
        except OSError as e:
            self.close()
            raise ConnectionError(f"MPD send failed: {e}") from e
        out: list[str] = []
        while True:
            try:
                line = self._line()
            except ConnectionError:
                self.close()
                raise
            if line == "OK":
                return out
            if line.startswith("ACK"):
                # e.g. currentsong with nothing loaded → ACK before OK in
                # old protocols; treat as empty result instead of failing.
                if "No current song" in line:
                    return out
                self.close()
                raise MpdError(line)
            out.append(line)

    def poll(self) -> dict:
        """One snapshot: {state, artist, title, album, track, duration}."""
        state = parse_fields(self.command("status")).get("state", "stop")
        song = parse_fields(self.command("currentsong"))
        return {
            "state": state,
            "artist": song.get("artist", ""),
            "title": song.get("title", ""),
            "album": song.get("album", ""),
            "track": song.get("track", ""),
            "duration": _to_float(song.get("time") or song.get("duration")),
        }


# ---------------------------------------------------------------- submit
def submit_listen(payload: dict, *, token: str, base: str, client,
                  sleep=time.sleep, attempts: int = 3) -> tuple[bool, str]:
    """POST one single listen. 429/5xx retried with exponential backoff
    (max `attempts` tries); other failures permanent. Returns (ok, detail)."""
    url = base.rstrip("/") + "/1/submit-listens"
    headers = {"Authorization": f"Token {token}",
               "User-Agent": config.USER_AGENT}
    detail = ""
    for attempt in range(attempts):
        try:
            resp = client.post(url, json=payload, headers=headers)
        except Exception as e:  # transport error: retryable
            detail = f"{e.__class__.__name__}: {e}"
            if attempt < attempts - 1:
                sleep(min(2.0 ** attempt, _MAX_BACKOFF_SECONDS))
            continue
        if resp.status_code in (200, 201):
            return True, None
        detail = f"HTTP {resp.status_code}: {resp.text[:200]}"
        retryable = resp.status_code == 429 or resp.status_code >= 500
        if retryable and attempt < attempts - 1:
            sleep(min(2.0 ** attempt, _MAX_BACKOFF_SECONDS))
            continue
        return False, detail
    return False, detail


# ---------------------------------------------------------------- state loop
class Scrobbler:
    """The poll loop, broken into a testable step(). Inject a fake `mpd`
    (anything with .poll() -> dict), `clock`, and optionally `submit`
    (payload, listened_at, tags) -> (ok, detail) to run without network."""

    def __init__(self, mpd, *, token: str, base: str | None = None,
                 clock=time.time, poll_seconds: float = 5.0,
                 sleep=time.sleep, client=None, submit=None):
        self.mpd = mpd
        self.token = token
        self.base = (base or os.environ.get("LISTENBRAINZ_API_BASE")
                     or DEFAULT_BASE)
        self.clock = clock
        self.poll_seconds = poll_seconds
        self.sleep = sleep
        self._client = client
        self._submit_override = submit
        # session state
        self.ident: str | None = None
        self._song: dict | None = None
        self._accrued = 0.0
        self._last: float | None = None
        self._fails = 0
        self._next_ok_at = 0.0

    # -- one poll iteration; never raises. Returns a small event dict or None.
    def step(self, now: float | None = None) -> dict | None:
        now = self.clock() if now is None else now
        dt = 0.0 if self._last is None else max(0.0, now - self._last)
        self._last = now
        if now < self._next_ok_at:
            return None
        try:
            snap = self.mpd.poll()
        except Exception as e:  # MPD down/restarting: back off, keep state
            self._fails += 1
            delay = min(2.0 ** self._fails, _MAX_BACKOFF_SECONDS)
            self._next_ok_at = now + delay
            _log(f"MPD poll failed ({e}); backing off {delay:.0f}s")
            return None
        self._fails = 0
        state = snap.get("state", "stop")
        title = (snap.get("title") or "").strip()
        ident = (db.norm_key(snap.get("artist", ""), title)
                 if title and state in ("play", "pause") else None)
        event = None
        if ident != self.ident:
            event = self._close_session(now)  # song changed (or stopped)
            self.ident = ident
            self._song = snap if ident else None
            self._accrued = 0.0
        if state == "play" and self.ident:
            self._accrued += dt
        return event

    def _close_session(self, now: float) -> dict | None:
        """Judge the finished session; submit or record; write the audit row."""
        song, accrued = self._song, self._accrued
        self._song, self._accrued = None, 0.0
        if not song:
            return None
        artist = song.get("artist") or "Unknown Artist"
        title = song.get("title") or "Unknown Title"
        ts = clamp_listened_at(now, accrued)
        if should_scrobble(accrued, song.get("duration")):
            payload = build_payload(artist, title, song.get("album"), ts)
            if self._submit_override is not None:
                ok, detail = self._submit_override(payload, ts, song)
            else:
                ok, detail = self._submit_http(payload)
            status = "submitted" if ok else "error"
        else:
            ok, status = False, "skipped"
            detail = f"accrued {accrued:.0f}s below threshold"
        _log(f"scrobble {status}: {artist} - {title} "
             f"(accrued {accrued:.0f}s, dur {song.get('duration')}) {detail or ''}")
        try:
            with db.connect() as conn:
                conn.execute(
                    "INSERT INTO scrobbles(track_ref, artist, title,"
                    " listened_at, status, detail) VALUES(?,?,?,?,?,?)",
                    (db.norm_key(artist, title), artist, title, ts,
                     status, detail))
        except Exception as e:
            _log(f"failed to record scrobble row: {e}")
        return {"artist": artist, "title": title, "accrued": accrued,
                "status": status, "detail": detail}

    def _http_client(self):
        if self._client is None:
            import httpx
            self._client = httpx.Client(timeout=15)
        return self._client

    def _submit_http(self, payload: dict) -> tuple[bool, str]:
        try:
            return submit_listen(payload, token=self.token, base=self.base,
                                 client=self._http_client(), sleep=self.sleep)
        except Exception as e:
            return False, f"{e.__class__.__name__}: {e}"

    def run(self, stop: threading.Event | None = None) -> None:
        while not (stop is not None and stop.is_set()):
            self.step()
            if stop is not None:
                stop.wait(self.poll_seconds)  # wakes early on signal
            else:
                self.sleep(self.poll_seconds)


# ---------------------------------------------------------------- glue tool
_SCROBBLE_JOIN = (
    "SELECT s.id AS id, s.track_ref AS track_ref, s.artist AS artist,"
    " s.title AS title, s.listened_at AS listened_at, s.status AS status,"
    " s.detail AS detail, s.ts AS ts, t.id AS track_id"
    " FROM scrobbles s"
    " LEFT JOIN tracks t"
    "   ON lower(t.artist) || '|' || lower(t.title) = s.track_ref")


def status_report() -> dict:
    """Backing function for the MCP tool scrobble_status(). Never raises."""
    out: dict = {"configured": bool(os.environ.get("LISTENBRAINZ_TOKEN")),
                 "recent": [], "pending_errors": 0}
    try:
        with db.connect() as conn:
            out["recent"] = [dict(r) for r in conn.execute(
                _SCROBBLE_JOIN + " ORDER BY s.id DESC LIMIT 10")]
            out["pending_errors"] = int(conn.execute(
                "SELECT COUNT(*) AS c FROM scrobbles"
                " WHERE status = 'error'").fetchone()["c"])
    except Exception as e:
        out["error"] = f"could not read scrobble state: {e}"
    return out


# ---------------------------------------------------------------- entrypoint
def main() -> None:
    token = (os.environ.get("LISTENBRAINZ_TOKEN") or "").strip()
    if not token:
        print("music_glue.scrobbler: LISTENBRAINZ_TOKEN is not set.\n"
              "Create a free token at https://listenbrainz.org/profile/"
              " and run: export LISTENBRAINZ_TOKEN=<token>",
              file=sys.stderr)
        sys.exit(1)
    config.ensure_dirs()
    try:
        poll = max(1.0, float(os.environ.get("SCROBBLE_POLL_SECONDS", "5")))
    except ValueError:
        poll = 5.0
    try:
        port = int(os.environ.get("MPD_PORT", "6600"))
    except ValueError:
        port = 6600
    mpd = MpdClient(os.environ.get("MPD_HOST", "127.0.0.1"), port)
    sc = Scrobbler(mpd, token=token,
                   base=os.environ.get("LISTENBRAINZ_API_BASE"),
                   poll_seconds=poll)
    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    _log(f"scrobbler starting (mpd {mpd.host}:{mpd.port}, poll {poll}s)")
    try:
        sc.run(stop)
    finally:
        mpd.close()
        _log("scrobbler stopped")


if __name__ == "__main__":
    main()
