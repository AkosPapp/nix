"""SQLite state: schema creation, track lookup/dedupe, fetch log, feedback,
taste profile."""
from __future__ import annotations

import os
import sqlite3
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

from . import config

_SCHEMA_PATH = Path(__file__).with_name("schema.sql")


@contextmanager
def connect():
    config.ensure_dirs()
    db = sqlite3.connect(str(config.state_db_path()), timeout=30)
    db.row_factory = sqlite3.Row
    try:
        db.execute("PRAGMA journal_mode=WAL")
        db.executescript(_SCHEMA_PATH.read_text())
        yield db
        db.commit()
    finally:
        db.close()


def norm_key(artist: str, title: str) -> str:
    return f"{(artist or '').strip().lower()}|{(title or '').strip().lower()}"


def find_track(db: sqlite3.Connection, canonical_id: str | None = None,
               artist: str | None = None, title: str | None = None) -> sqlite3.Row | None:
    """Dedupe lookup: exact canonical id, else case-insensitive artist|title."""
    if canonical_id:
        row = db.execute("SELECT * FROM tracks WHERE canonical_id = ?",
                         (canonical_id,)).fetchone()
        if row:
            return row
    if artist is not None and title is not None:
        return db.execute(
            "SELECT * FROM tracks WHERE lower(artist) = ? AND lower(title) = ?",
            ((artist or '').strip().lower(), (title or '').strip().lower())).fetchone()
    return None


def insert_track(db: sqlite3.Connection, *, source: str, canonical_id: str | None,
                 url: str | None, title: str, artist: str, album: str | None,
                 duration: float | None, path: str, fmt: str | None,
                 nbytes: int | None) -> int:
    cur = db.execute(
        "INSERT INTO tracks(source, canonical_id, url, title, artist, album,"
        " duration, path, format, bytes) VALUES(?,?,?,?,?,?,?,?,?,?)",
        (source, canonical_id, url, title, artist, album, duration, path, fmt, nbytes))
    return int(cur.lastrowid)


def log_fetch(db: sqlite3.Connection, tool: str, source: str, status: str,
              detail: str | None = None) -> None:
    db.execute("INSERT INTO fetch_log(tool, source, status, detail) VALUES(?,?,?,?)",
               (tool, source, status, detail))


def record_feedback(db: sqlite3.Connection, track_ref: str, kind: str) -> int:
    if kind not in ("like", "dislike", "skip"):
        raise ValueError(f"kind must be like/dislike/skip, got {kind!r}")
    row = db.execute("SELECT id FROM tracks WHERE canonical_id = ? OR lower(artist)||'|'||lower(title) = ?",
                     (track_ref, track_ref.lower())).fetchone()
    cur = db.execute("INSERT INTO feedback(track_ref, kind, track_id) VALUES(?,?,?)",
                     (track_ref, kind, row["id"] if row else None))
    return int(cur.lastrowid)


def disliked_keys(db: sqlite3.Connection) -> set[str]:
    """Normalized keys (canonical id or artist|title) that the user disliked."""
    out: set[str] = set()
    rows = db.execute(
        "SELECT f.track_ref AS ref, t.canonical_id AS cid, t.artist AS artist, t.title AS title"
        " FROM feedback f LEFT JOIN tracks t ON t.id = f.track_id"
        " WHERE f.kind = 'dislike'").fetchall()
    for r in rows:
        out.add(r["ref"].lower())
        if r["cid"]:
            out.add(r["cid"].lower())
        if r["artist"] and r["title"]:
            out.add(norm_key(r["artist"], r["title"]))
    return out


def owned_keys(db: sqlite3.Connection) -> set[str]:
    """Canonical ids and artist|title keys of everything already in the library."""
    out: set[str] = set()
    for r in db.execute("SELECT canonical_id, artist, title FROM tracks"):
        if r["canonical_id"]:
            out.add(r["canonical_id"].lower())
        out.add(norm_key(r["artist"], r["title"]))
    return out


def current_hour_bucket(now_utc: datetime | None = None) -> str:
    """UTC hour bucket: night 22-5, morning 5-11, afternoon 11-17,
    evening 17-22. Injectable clock for tests; defaults to real UTC now
    (matching sqlite datetime('now'), which is UTC)."""
    h = (now_utc or datetime.now(timezone.utc)).hour
    if h >= 22 or h < 5:
        return "night"
    if h < 11:
        return "morning"
    if h < 17:
        return "afternoon"
    return "evening"


def note_taste(db: sqlite3.Connection, note: str, mood: str | None = None,
               hour_bucket: str | None = None) -> int:
    """Store a free-text taste observation; returns the row id."""
    if hour_bucket is None:
        hour_bucket = current_hour_bucket()
    cur = db.execute(
        "INSERT INTO taste_notes(note, mood, hour_bucket) VALUES(?,?,?)",
        (note, mood, hour_bucket))
    return int(cur.lastrowid)


def record_signal(db: sqlite3.Connection, track_ref: str, kind: str,
                  mood: str | None = None,
                  hour_bucket: str | None = None) -> int:
    """Store a taste signal (like/dislike/skip) with mood + UTC hour bucket."""
    if kind not in ("like", "dislike", "skip"):
        raise ValueError(f"kind must be like/dislike/skip, got {kind!r}")
    if hour_bucket is None:
        hour_bucket = current_hour_bucket()
    cur = db.execute(
        "INSERT INTO taste_signals(track_ref, kind, mood, hour_bucket)"
        " VALUES(?,?,?,?)", (track_ref, kind, mood, hour_bucket))
    return int(cur.lastrowid)


def _top_artists(counts: dict[str, int], names: dict[str, str],
                 limit: int = 10) -> list[str]:
    ranked = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))
    return [names[k] for k, _ in ranked[:limit]]


def profile(db: sqlite3.Connection) -> dict:
    """Taste summary for recommend()/taste_profile().

    taste_signals.track_ref joins tracks the same norm_key-style way
    record_feedback does (lower(artist)||'|'||lower(title) or canonical_id);
    unjoined "artist|title" refs fall back to their artist portion, other
    unjoined refs to the raw ref itself.
    """
    rows = db.execute(
        "SELECT s.kind AS kind, s.hour_bucket AS bucket, s.mood AS mood,"
        " COALESCE(t.artist, s.track_ref) AS artist"
        " FROM taste_signals s LEFT JOIN tracks t"
        " ON t.canonical_id = s.track_ref"
        " OR lower(t.artist)||'|'||lower(t.title) = lower(s.track_ref)"
    ).fetchall()
    liked_all: dict[str, int] = {}
    disliked_all: dict[str, int] = {}
    names: dict[str, str] = {}
    buckets: dict[str, dict] = {}
    mood_liked: dict[str, int] = {}
    for r in rows:
        artist = (r["artist"] or "").strip()
        if "|" in artist:
            artist = artist.split("|", 1)[0].strip()  # raw "artist|title" ref
        if not artist:
            continue
        kind = r["kind"]
        if kind not in ("like", "dislike"):
            continue  # skip carries no taste direction
        key = artist.casefold()
        names.setdefault(key, artist)
        counts = liked_all if kind == "like" else disliked_all
        counts[key] = counts.get(key, 0) + 1
        if kind == "like" and r["mood"]:
            mood_liked[r["mood"]] = mood_liked.get(r["mood"], 0) + 1
        b = r["bucket"]
        if b:
            bb = buckets.setdefault(b, {"liked": 0, "disliked": 0,
                                        "_la": {}, "_da": {}})
            side = "liked" if kind == "like" else "disliked"
            bb[side] += 1
            bc = bb[f"_{side[0]}a"]
            bc[key] = bc.get(key, 0) + 1
    for bb in buckets.values():
        bb["liked_artists"] = _top_artists(bb.pop("_la"), names)
        bb["disliked_artists"] = _top_artists(bb.pop("_da"), names)
    notes = [dict(r) for r in db.execute(
        "SELECT ts, note, mood, hour_bucket FROM taste_notes"
        " ORDER BY id DESC LIMIT 10")]
    return {
        "liked_artists": _top_artists(liked_all, names),
        "disliked_artists": _top_artists(disliked_all, names),
        "buckets": buckets,
        "mood_liked": mood_liked,
        "notes": notes,
    }


def disk_usage_bytes(path: Path) -> int:
    total = 0
    for dirpath, _dirs, files in os.walk(path):
        for f in files:
            try:
                total += (Path(dirpath) / f).stat().st_size
            except OSError:
                pass
    return total


def library_status(db: sqlite3.Connection) -> dict:
    n = db.execute("SELECT COUNT(*) AS c FROM tracks").fetchone()["c"]
    used = disk_usage_bytes(config.music_root())
    cap = config.max_library_bytes()
    recent = [dict(r) for r in db.execute(
        "SELECT ts, tool, source, status, detail FROM fetch_log"
        " ORDER BY id DESC LIMIT 10")]
    return {
        "music_root": str(config.music_root()),
        "tracks": n,
        "used_bytes": used,
        "used_gb": round(used / 1_000_000_000, 2),
        "max_gb": round(cap / 1_000_000_000, 2),
        "over_cap": used > cap,
        "last_fetches": recent,
    }
