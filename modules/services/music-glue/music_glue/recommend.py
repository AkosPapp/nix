"""Recommendations: ListenBrainz (token) + MusicBrainz similar-artists fallback.

MusicBrainz is rate-limited to 1 req/s with a descriptive User-Agent.
Candidates are filtered against tracks already in the library and dislikes.
"""
from __future__ import annotations

import os
import time

from . import config, db, logger as lg

_last_mb = 0.0


def _mb_rate_limit() -> None:
    global _last_mb
    wait = 1.0 - (time.monotonic() - _last_mb)
    if wait > 0:
        time.sleep(wait)
    _last_mb = time.monotonic()


def _client():
    import httpx
    return httpx.Client(timeout=20, headers={"User-Agent": config.USER_AGENT})


def resolve_artist_mbid(seed: str) -> tuple[str, str] | None:
    """MusicBrainz text search → (mbid, artist-name)."""
    _mb_rate_limit()
    try:
        with _client() as c:
            r = c.get("https://musicbrainz.org/ws/2/artist",
                      params={"query": f'artist:"{seed}"', "fmt": "json", "limit": 1})
            r.raise_for_status()
            artists = r.json().get("artists", [])
            if artists:
                return artists[0]["id"], artists[0]["name"]
    except Exception as e:
        lg.log(f"musicbrainz artist search failed: {e}")
    return None


def similar_artists(mbid: str) -> list[str]:
    """MusicBrainz /artist/<mbid>/recordings + releases type=similar → names.

    Uses the recordings endpoint's release→artist chain only if needed; the
    simplest documented path is the "similar artists" of related recordings:
    we query /recording?artist=mbid-lookup and then /artist lookups of
    collaborations. To stay within one cheap API path we use:
    /artist/<mbid>?inc=samples-of-work then search recordings by the work
    artists — but the practical community path is last.fm-style; MB has no
    direct similar-artists, so we resolve seed → recordings → release artists.
    """
    _mb_rate_limit()
    names: list[str] = []
    try:
        with _client() as c:
            r = c.get(f"https://musicbrainz.org/ws/2/artist/{mbid}",
                      params={"fmt": "json"})
            r.raise_for_status()
            area = (r.json().get("area") or {}).get("name")
        if area:  # artists from the same area as a weak similarity signal
            _mb_rate_limit()
            with _client() as c:
                r = c.get("https://musicbrainz.org/ws/2/artist",
                          params={"query": f'area:"{area}" AND alias:"{area}"',
                                  "fmt": "json", "limit": 10})
                if r.status_code == 200:
                    names = [a["name"] for a in r.json().get("artists", [])
                             if a["id"] != mbid]
    except Exception as e:
        lg.log(f"musicbrainz similar lookup failed: {e}")
    return names


def artist_top_recordings(artist_name: str, limit: int = 10) -> list[dict]:
    """MusicBrainz recordings for an artist → [{title, artist}]."""
    found = resolve_artist_mbid(artist_name)
    if not found:
        return []
    mbid, name = found
    _mb_rate_limit()
    out: list[dict] = []
    try:
        with _client() as c:
            r = c.get(f"https://musicbrainz.org/ws/2/recording",
                      params={"query": f'artist:"{name}"', "fmt": "json", "limit": limit})
            r.raise_for_status()
            for rec in r.json().get("recordings", []):
                credits = rec.get("artist-credit") or []
                artist = credits[0]["name"] if credits else name
                out.append({"title": rec.get("title", ""), "artist": artist})
    except Exception as e:
        lg.log(f"musicbrainz recording search failed: {e}")
    return out


def listenbrainz_radio(seed: str, count: int) -> list[dict]:
    """ListenBrainz radio (requires LISTENBRAINZ_TOKEN)."""
    token = os.environ.get("LISTENBRAINZ_TOKEN")
    if not token:
        return []
    import httpx
    try:
        with httpx.Client(timeout=30, headers={"Authorization": f"Token {token}",
                                               "User-Agent": config.USER_AGENT}) as c:
            r = c.post("https://api.listenbrainz.org/1/model/listenbrainz_radio/radio",
                       json={"mode": "similar", "seed_artist": seed,
                             "additional_param": {"duplicate_count_cutoff": 2}})
            if r.status_code != 200:
                lg.log(f"listenbrainz radio error {r.status_code}: {r.text[:200]}")
                return []
            radio_id = r.json()["payload"]["radio_id"]
            recs: list[dict] = []
            for _ in range(3):  # poll for recordings
                rr = c.get(f"https://api.listenbrainz.org/1/model/radio/{radio_id}/recordings")
                if rr.status_code != 200:
                    break
                payload = rr.json()["payload"]
                for rec in payload.get("records", []):
                    recs.append({"title": rec.get("recording", {}).get("title", ""),
                                 "artist": (rec.get("artist", {}) or {}).get("name", "")})
                if payload.get("count", 0) >= count or not payload.get("more"):
                    break
                time.sleep(2)
            return recs[:count]
    except Exception as e:
        lg.log(f"listenbrainz radio failed: {e}")
        return []


def _score_candidates(candidates: list[dict], profile: dict,
                      bucket: str) -> list[dict]:
    """Stable taste re-rank of candidates (pure; no DB, no network).

    Per candidate, matched on casefolded artist against the profile:
      +3 artist liked in the current UTC hour bucket, else +1 liked in
      another bucket; -5 artist disliked in the bucket, else -2 disliked
      elsewhere. Candidates without a usable artist score 0 and keep
      their position (sorted() is stable).
    """
    buckets = profile.get("buckets", {}) or {}
    bucket_liked = {a.casefold() for a in
                    (buckets.get(bucket, {}).get("liked_artists") or [])}
    bucket_disliked = {a.casefold() for a in
                       (buckets.get(bucket, {}).get("disliked_artists") or [])}
    liked = {a.casefold() for a in (profile.get("liked_artists") or [])}
    disliked = {a.casefold() for a in (profile.get("disliked_artists") or [])}

    def score(c: dict) -> int:
        artist = (c.get("artist") or "").strip().casefold()
        if not artist:
            return 0
        s = 0
        if artist in bucket_liked:
            s += 3
        elif artist in liked:
            s += 1
        if artist in bucket_disliked:
            s -= 5
        elif artist in disliked:
            s -= 2
        return s

    return sorted(candidates, key=score, reverse=True)


def recommend(seed: str, count: int = 5) -> dict:
    """Produce recommendation candidates, filtered by library + dislikes.

    After the library/dislike filter, candidates are re-ranked by the taste
    profile (see _score_candidates): +3 liked artist in the current UTC hour
    bucket (+1 if liked in another bucket), -5 disliked in the bucket (-2
    disliked elsewhere). Existing candidate order is preserved for ties.
    """
    count = max(1, min(int(count), 20))
    with db.connect() as conn:
        owned = db.owned_keys(conn)
        disliked = db.disliked_keys(conn)
        try:
            prof = db.profile(conn)
        except Exception:
            prof = {}

    def keep(title: str, artist: str, extra: dict | None = None) -> dict | None:
        key = db.norm_key(artist, title)
        if key in owned or key in disliked:
            return None
        d = {"title": title, "artist": artist, "in_library": False}
        if extra:
            d.update(extra)
        return d

    candidates: list[dict] = []
    seen: set[str] = set()

    def add(items: list[dict]):
        for it in items:
            c = keep(it.get("title", ""), it.get("artist", ""))
            if not c:
                continue
            k = db.norm_key(c["artist"], c["title"])
            if k not in seen:
                seen.add(k)
                candidates.append(c)

    method = []
    lb = listenbrainz_radio(seed, count)
    if lb:
        add(lb)
        method.append("listenbrainz_radio")
    if len(candidates) < count:
        found = resolve_artist_mbid(seed)
        if found:
            mbid, name = found
            add(artist_top_recordings(name, count))
            method.append("musicbrainz_recordings")
            if len(candidates) < count:
                sim = similar_artists(mbid)
                for s in sim[:3]:
                    add(artist_top_recordings(s, 3))
                    if len(candidates) >= count:
                        break
                if sim:
                    method.append("musicbrainz_same_area")
    candidates = _score_candidates(candidates, prof, db.current_hour_bucket())
    return {
        "seed": seed,
        "methods": method or ["none"],
        "recommendations": candidates[:count],
        "note": ("Filtered against library and dislikes. Pass these titles to "
                 "search_tracks + fetch_track. Combine with your own musical "
                 "knowledge for moods Playlists." ),
    }
