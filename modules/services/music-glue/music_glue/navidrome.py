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
  NAVIDROME_OWNER_KEY   the owner's (akos) player API key (nds_...), a
                      REVOCABLE credential - never the owner's password.
                      navidrome 0.65 accepts it as a standalone Subsonic
                      credential (apiKey= with no u/t/s; tokenInfo.view proves
                      it maps to the key's owner). Empty -> queue_* tools fail
                      soft.
  NAVIDROME_OWNER_CLIENT  Subsonic `c=` client name for the key, default
                      "dj-glue".

Queue control (0.65.0 measured, server/subsonic/bookmarks.go): savePlayQueue
takes REPEATED id=<songid> + current=<songid> + position=<ms> (NOT songId);
getPlayQueue is the authoritative read (getPlayQueueByIndex measured EMPTY on
0.65 - do not use it). There is NO server-side jukebox/volume/seek on the
Subsonic surface anymore (jukebox.* 404, and MPD server-side playback is dead
per the owner), so the play queue is the only remote control an agent has.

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


def _auth_owner_params() -> Optional[dict]:
    """Owner credentials: player API key only (revocable), no password.
    navidrome 0.65 takes apiKey= in place of u/t/s."""
    key = os.environ.get("NAVIDROME_OWNER_KEY", "")
    if not key:
        return None
    return {"apiKey": key,
            "c": os.environ.get("NAVIDROME_OWNER_CLIENT", "dj-glue")}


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


def _call_owner(endpoint: str, extra: Optional[dict] = None) -> dict:
    """Same request/ok/error shape as _call, authenticated with the owner's
    API key (queue control must act AS the owner's session, not hermes')."""
    auth = _auth_owner_params()
    if auth is None:
        return {"error": "NAVIDROME_OWNER_KEY not set on the glue"}
    params = {**auth, "v": API_VERSION, "f": "json"}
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
    # PARAM NAME IS `query`, NOT the classic Subsonic `q` (owner agent measured
    # on live 0.65.0 2026-12-20): search3 silently IGNORES unknown params, so
    # `q=` returned navidrome's empty-query "random top songs" and EVERY
    # star/scrobble landed on the same wrong track (XXXTENTACION - MOONLIGHT)
    # - poison for taste data. OpenSubsonic spells it `query`; a nonsense
    # query then correctly returns no song instead of a random one.
    r = _call("search3", {"query": query, "artistCount": 0,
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
    # ok:True rides the raw-id dict too - a bare {"id":...} used to fail the
    # guard below and return as a pseudo-error, so raw-id calls (the agent's
    # unstar of the poisoned probe star 2026-12-20) silently did NOTHING.
    song = {"ok": True, "id": query} if len(query) >= 20 else find_song(query)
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
    song = {"ok": True, "id": query} if len(query) >= 20 else find_song(query)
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

# ------------------------------------------------------------ play queue (DJ)
# savePlayQueue param shape measured against live 0.65.0 + upstream
# server/subsonic/bookmarks.go (`ids := p.Strings("id")`): REPEATED id=,
# current=<songid>, position=<ms>. httpx serialises a list value into repeated
# query params, so the extra dict carries "id": [id, id, ...] verbatim.
def _save_queue_params(ids: list, current_id=None, position_ms: int = 0) -> dict:
    """Pure param builder for savePlayQueue — asserted directly by tests."""
    extra: dict = {"id": [str(i) for i in ids]}
    if current_id is not None:
        extra["current"] = str(current_id)
    extra["position"] = str(int(position_ms))
    return extra


def queue_save(ids: list, current_id=None, position_ms: int = 0) -> dict:
    """Replace the owner's server-side play queue (fail-soft)."""
    if not ids:
        return {"error": "queue would be empty (savePlayQueue needs >=1 id)"}
    return _call_owner("savePlayQueue",
                       _save_queue_params(ids, current_id, position_ms))


def _get_queue() -> dict:
    """Raw getPlayQueue (owner auth) -> {ok, current, position, username,
    changed_by, entries:[song...]}. Empty queue -> entries [] (navidrome
    omits `entry` entirely)."""
    r = _call_owner("getPlayQueue")
    if not r.get("ok"):
        return r
    q = r["data"].get("playQueue") or {}
    entry = q.get("entry") or []
    if isinstance(entry, dict):  # single-element JSON quirk
        entry = [entry]
    return {"ok": True, "current": q.get("current"),
            "position": q.get("position"), "username": q.get("username"),
            "changed_by": q.get("changedBy"), "entries": entry}


def queue_state() -> dict:
    """Authoritative queue read: getPlayQueue (order/current/position) merged
    with getNowPlaying for the live state/positionMs/player the queue record
    itself lacks (owner report: those fields exist on 0.62+ entries)."""
    q = _get_queue()
    if not q.get("ok"):
        return q
    np = _call_owner("getNowPlaying")
    live = {}
    if np.get("ok"):
        entries = (np["data"].get("nowPlaying") or {}).get("entry") or []
        if isinstance(entries, dict):
            entries = [entries]
        # Prefer the entry for the queued current song, else the owner's own.
        for e in entries:
            if q.get("current") and e.get("id") == q["current"]:
                live = e
                break
        else:
            for e in entries:
                if e.get("username") == q.get("username"):
                    live = e
                    break
    return {"ok": True,
            "username": q.get("username"),
            "current_id": q.get("current"),
            "position_ms": live.get("positionMs", q.get("position")),
            "state": live.get("state"),
            "player": live.get("playerName"),
            "queue": [{"id": e.get("id"), "title": e.get("title"),
                       "artist": e.get("artist"), "album": e.get("album")}
                      for e in q["entries"]]}


def _state_ids() -> dict:
    """{ok, ids, index, position_ms} for the live queue, or an error map."""
    st = queue_state()
    if not st.get("ok"):
        return st
    ids = [t["id"] for t in st["queue"]]
    if not ids:
        return {"error": "owner play queue is empty - nothing to edit"}
    idx = (ids.index(st["current_id"])
           if st.get("current_id") in ids else 0)
    return {"ok": True, "ids": ids, "index": idx,
            "position_ms": st.get("position_ms") or 0}


def queue_set(ids: list, current_id=None, position_ms: int = 0) -> dict:
    """Full replace of the queue with explicit ids."""
    return queue_save(ids, current_id, position_ms)


def queue_skip(n: int = 1) -> dict:
    """Advance the current-song pointer n tracks down the queue (negative =
    back); position resets to 0. The queue order is preserved."""
    st = _state_ids()
    if not st.get("ok"):
        return st
    idx = max(0, min(len(st["ids"]) - 1, st["index"] + int(n)))
    r = queue_save(st["ids"], st["ids"][idx], 0)
    if not r.get("ok"):
        return r
    return {"ok": True, "current_id": st["ids"][idx], "index": idx,
            "size": len(st["ids"])}


def queue_next(song_id: str) -> dict:
    """Insert song_id directly after the current track and make it current."""
    st = _state_ids()
    if not st.get("ok"):
        return st
    ids = [i for i in st["ids"] if i != song_id]  # move if already queued
    idx = st["index"] + 1
    ids.insert(idx, song_id)
    r = queue_save(ids, song_id, 0)
    if not r.get("ok"):
        return r
    return {"ok": True, "current_id": song_id, "index": idx,
            "size": len(ids)}


def queue_seek(position_s: float) -> dict:
    """Set the queue's resume position (seconds). Clients that poll
    getPlayQueue (OpenSubsonic index-based queue) pick the seek up; the
    navidrome web player keeps its queue in localStorage and will not
    (upstream navidrome #6394)."""
    st = _state_ids()
    if not st.get("ok"):
        return st
    ms = max(0, int(float(position_s) * 1000))
    r = queue_save(st["ids"], st["ids"][st["index"]], ms)
    if not r.get("ok"):
        return r
    return {"ok": True, "position_ms": ms}


def queue_shuffle(on: bool = True) -> dict:
    """Navidrome 0.65's playQueue has NO shuffle field (getPlayQueue returns
    username/current/position/changedBy/entry only), so a server-side shuffle
    toggle cannot be honest here. Emulate ON by reshuffling everything AFTER
    the current track; OFF restores queue order... which we cannot remember
    across stateless calls, so OFF without a payload is refused."""
    if not on:
        return {"error": "navidrome playQueue has no shuffle flag to clear; "
                         "send the ordered ids via queue_set to unshuffle"}
    st = _state_ids()
    if not st.get("ok"):
        return st
    ids = st["ids"]
    head, rest = ids[:st["index"] + 1], ids[st["index"] + 1:]
    secrets.SystemRandom().shuffle(rest)
    new = head + rest
    r = queue_save(new, new[st["index"]], st["position_ms"])
    if not r.get("ok"):
        return r
    return {"ok": True, "shuffled_tail": len(rest),
            "note": "reshuffled after current; web player unaffected (#6394)"}
