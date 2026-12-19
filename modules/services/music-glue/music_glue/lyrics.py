"""Lyrics fetch (lrclib.net) + embeddings (OpenAI-compatible API) + cosine index.

All network here is best-effort: lyrics never fail a fetch; embeddings only
run when EMBEDDING_MODEL is configured.
"""
from __future__ import annotations

import math
import os
import struct
import time
from typing import Callable

from . import config, db, logger as lg

LRLIB_URL = "https://lrclib.net/api/get"
LRLIB_SEARCH_URL = "https://lrclib.net/api/search"
_HEADERS = {"User-Agent": config.USER_AGENT}

_last_lrclib = 0.0


def fetch_lyrics(title: str, artist: str, duration: float | None = None) -> str | None:
    """Plain lyrics from lrclib.net; None on any failure (that's normal)."""
    global _last_lrclib
    wait = 1.0 - (time.monotonic() - _last_lrclib)
    if wait > 0:
        time.sleep(wait)
    _last_lrclib = time.monotonic()
    import httpx
    params = {"track_name": title, "artist_name": artist}
    if duration:
        params["duration"] = int(duration)
    try:
        with httpx.Client(timeout=10, headers=_HEADERS) as client:
            r = client.get(LRLIB_URL, params=params)
            if r.status_code == 404:
                r = client.get(LRLIB_SEARCH_URL, params={
                    "track_name": title, "artist_name": artist})
                rows = r.json() if r.status_code == 200 else []
                if not rows:
                    return None
                body = rows[0].get("plainLyrics")
            else:
                r.raise_for_status()
                body = r.json().get("plainLyrics")
        return body.strip() if body and body.strip() else None
    except Exception as e:
        lg.log(f"lrclib fetch failed for {artist} - {title}: {e}")
        return None


def store_lyrics(track_id: int, text: str, source: str = "lrclib") -> None:
    with db.connect() as conn:
        conn.execute(
            "INSERT INTO lyrics(track_id, text, source) VALUES(?,?,?)"
            " ON CONFLICT(track_id) DO UPDATE SET text=excluded.text, source=excluded.source",
            (track_id, text, source))


def embedding_model() -> str | None:
    return os.environ.get("EMBEDDING_MODEL") or None


def _embeddings_config() -> tuple[str, str, str] | None:
    model = embedding_model()
    if not model:
        return None
    base = (os.environ.get("EMBEDDINGS_BASE_URL") or os.environ.get("LLM_BASE_URL") or "").rstrip("/")
    key = os.environ.get("EMBEDDINGS_API_KEY") or os.environ.get("LLM_API_KEY") or ""
    if not base:
        return None
    return base, key, model


def embed_texts(texts: list[str]) -> list[list[float]]:
    """POST {base}/embeddings → vectors. Single function wrapper."""
    cfg = _embeddings_config()
    if not cfg:
        raise RuntimeError("embedding endpoint not configured "
                           "(set EMBEDDING_MODEL and EMBEDDINGS_BASE_URL or LLM_BASE_URL)")
    import httpx
    base, key, model = cfg
    headers = {"User-Agent": config.USER_AGENT}
    if key:
        headers["Authorization"] = f"Bearer {key}"
    with httpx.Client(timeout=60, headers=headers) as client:
        r = client.post(f"{base}/embeddings", json={"model": model, "input": texts})
        r.raise_for_status()
        data = sorted(r.json()["data"], key=lambda d: d.get("index", 0))
        return [d["embedding"] for d in data]


def pack_vec(vec: list[float]) -> bytes:
    return struct.pack(f"<{len(vec)}f", *vec)


def unpack_vec(blob: bytes) -> list[float]:
    n = len(blob) // 4
    return list(struct.unpack(f"<{n}f", blob))


def cosine(a: list[float], b: list[float]) -> float:
    dot = sum(x * y for x, y in zip(a, b))
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(x * x for x in b))
    if na == 0 or nb == 0:
        return 0.0
    return dot / (na * nb)


def embed_track(track_id: int, text: str) -> bool:
    """Embed one track's lyrics into track_embeddings. No-op without a model."""
    model = embedding_model()
    if not model:
        return False
    try:
        vec = embed_texts([text])[0]
    except Exception as e:
        lg.log(f"embedding failed for track {track_id}: {e}")
        return False
    with db.connect() as conn:
        conn.execute(
            "INSERT INTO track_embeddings(track_id, model, dim, vec) VALUES(?,?,?,?)"
            " ON CONFLICT(track_id) DO UPDATE SET model=excluded.model,"
            " dim=excluded.dim, vec=excluded.vec",
            (track_id, model, len(vec), pack_vec(vec)))
    return True


def index_track(track_id: int, title: str, artist: str,
                duration: float | None = None,
                lyrics_fn: Callable | None = None) -> dict:
    """Best-effort lyrics + embedding for one stored track."""
    try:
        text = (lyrics_fn or fetch_lyrics)(title, artist, duration)
    except Exception as e:  # a broken lyrics fetcher must never fail a fetch
        lg.log(f"lyrics fetch raised for {artist} - {title}: {e}")
        return {"indexed": False, "reason": "lyrics fetch raised"}
    if not text:
        return {"indexed": False, "reason": "no lyrics"}
    store_lyrics(track_id, text)
    ok = embed_track(track_id, text)
    return {"indexed": ok, "reason": None if ok else "embeddings not configured/failed"}


def search_by_embedding(query: str, limit: int) -> list[dict] | None:
    """Cosine rank over stored embeddings. None when not available."""
    if not embedding_model():
        return None
    with db.connect() as conn:
        rows = conn.execute(
            "SELECT e.track_id AS tid, e.vec AS vec, t.path AS path,"
            " t.title AS title, t.artist AS artist"
            " FROM track_embeddings e JOIN tracks t ON t.id = e.track_id").fetchall()
    if not rows:
        return None
    qv = embed_texts([query])[0]
    scored = []
    for r in rows:
        s = cosine(qv, unpack_vec(bytes(r["vec"])))
        scored.append({"track_id": r["tid"], "path": r["path"], "title": r["title"],
                       "artist": r["artist"], "score": round(s, 4)})
    scored.sort(key=lambda d: -d["score"])
    return scored[:max(1, limit)]


def search_by_like(query: str, limit: int) -> list[dict]:
    """Degraded fallback: SQL LIKE keyword match over lyrics.text."""
    terms = [t for t in query.split() if len(t) > 2][:5] or [query]
    like_hits: dict[int, dict] = {}
    with db.connect() as conn:
        for term in terms:
            rows = conn.execute(
                "SELECT t.id AS tid, t.path AS path, t.title AS title,"
                " t.artist AS artist, COUNT(*) AS hits"
                " FROM lyrics l JOIN tracks t ON t.id = l.track_id"
                " WHERE l.text LIKE ? GROUP BY t.id", (f"%{term}%",)).fetchall()
            for r in rows:
                cur = like_hits.setdefault(r["tid"], {
                    "track_id": r["tid"], "path": r["path"], "title": r["title"],
                    "artist": r["artist"], "score": 0.0})
                cur["score"] += r["hits"]
    ranked = sorted(like_hits.values(), key=lambda d: -d["score"])[:max(1, limit)]
    for d in ranked:
        d["score"] = float(d["score"])
    return ranked
