"""Navidrome client (Subsonic API): the agent's LISTENING side - stars and
scrobbles against the real player. No MPD on the server (owner decision
2026-12-19), so this is how an agent records taste and listens.

Shape facts measured against live 0.65.0 + master server/subsonic/api.go
2026-12-20: scrobble/star take SONG IDS (search3 resolves a free-text query
first); `scrobble submission=false` is the now-playing ping; there is NO
getScrobbles/history endpoint (history lives in the native API), so the only
"happening now" read is getNowPlaying.

Env (rendered by modules/services/music.nix into the glue's sops dotenv):
  NAVIDROME_URL       default http://127.0.0.1:4533 (loopback; navidrome.<domain>
                      through Traefik is the human face, the glue lives on the box)
  NAVIDROME_USER      the dedicated `hermes` navidrome account (the bootstrap
                      creates it), so agent plays/stars stay attributable
                      apart from the owner's
  NAVIDROME_PASSWORD  its password; auth rides the Subsonic TOKEN scheme
                      (t=md5(password+salt)), never a plaintext p= in the URL.

Every failure returns an {"error": ...} map - a listening call must never crash
the MCP server over a stopped backend.
"""
from __future__ import annotations

import hashlib
import os
import secrets
import time
from typing import Optional

API_VERSION = "1.16.1"
CLIENT = "music-glue"


def _base() -> str:
    return os.environ.get("NAVIDROME_URL", "http://127.0.0.1:4533").rstrip("/")


def _auth_params() -> Optional[dict]:
    user = os.environ.get("NAVIDROME_USER", "")
    pw = os.environ.get("NAVIDROME_PASSWORD", "")
    if not (user and pw):
        return None
    salt = secrets.token_hex(8)
    token = hashlib.md5((pw + salt).encode("utf-8")).hexdigest()
    return {"u": user, "t": token, "s": salt}


def _call(endpoint: str, extra: Optional[dict] = None) -> dict:
    auth = _auth_params()
    if auth is None:
        return {"error": "NAVIDROME_USER/NAVIDROME_PASSWORD not set on the glue"}
    params = {**auth, "v": API_VERSION, "c": CLIENT, "f": "json"}
    if extra:
        params.update({k: v for k, v in extra.items() if v is not None})
    try:
        import httpx
        with httpx.Client(timeout=15) as client:
            r = client.get(f"{_base()}/rest/{endpoint}.view", params=params)
            payload = r.json()
        data = payload.get("subsonic-response", payload)
        if data.get("status") != "ok":
            err = data.get("error") or {}
            return {"error": err.get("message") or
                    f"status={data.get('status')} http={r.status_code}"}
        return {"ok": True, "data": data}
    except Exception as e:  # noqa: BLE001 - the server must stay up
        return {"error": f"{type(e).__name__}: {e}"}


def find_song(query: str) -> dict:
    """Best song match {id, artist, title, album} for a free-text query."""
    r = _call("search3", {"q": query, "artistCount": 0,
                          "albumCount": 0, "songCount": 1})
    if not r.get("ok"):
        return r
    songs = (r["data"].get("searchResult3") or {}).get("song") or []
    if not songs:
        return {"error": f"no song matched {query!r} on navidrome"}
    s = songs[0]
    return {"ok": True, "id": s["id"], "artist": s.get("artist"),
            "title": s.get("title"), "album": s.get("album")}


def star(query: str, on: bool = True) -> dict:
    """Star (love) or unstar a track by free-text query or raw song id."""
    song = {"id": query} if len(query) >= 20 else find_song(query)
    if not song.get("ok"):
        return song
    r = _call("star" if on else "unstar", {"id": song["id"]})
    if not r.get("ok"):
        return r
    return {"ok": True, "starred": on, "id": song["id"],
            "track": f"{song.get('artist', '')} - {song.get('title', '')}".strip(" -")}


def scrobble(query: str, minutes_ago: Optional[int] = None,
             now_playing: bool = False) -> dict:
    """Record a finished listen by query or song id (navidrome stores it and
    forwards to its own scrobblers). minutes_ago backdates the submission.
    now_playing=True sends the submission=false ping instead (what apps show
    under Playing next)."""
    song = {"id": query} if len(query) >= 20 else find_song(query)
    if not song.get("ok"):
        return song
    extra = {"id": song["id"]}
    if now_playing:
        extra["submission"] = "false"
    elif minutes_ago:
        extra["time"] = str(int((time.time() - minutes_ago * 60) * 1000))
    r = _call("scrobble", extra)
    if not r.get("ok"):
        return r
    return {"ok": True,
            "kind": "now_playing" if now_playing else "scrobbled",
            "track": f"{song.get('artist', '')} - {song.get('title', '')}".strip(" -")}


def now_playing() -> dict:
    """Live plays on the server (who is streaming what, position in minutes).
    The honest read of "what is happening now": navidrome has no Subsonic
    history endpoint - listens are recorded, not listed, over /rest."""
    r = _call("getNowPlaying")
    if not r.get("ok"):
        return r
    entries = (r["data"].get("nowPlaying") or {}).get("entry") or []
    return {"ok": True, "playing": [
        {"artist": e.get("artist"), "title": e.get("title"),
         "album": e.get("album"), "minutes": e.get("minutesSeen"),
         "username": e.get("username")}
        for e in entries]}
