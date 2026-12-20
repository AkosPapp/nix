"""music-glue MCP server (stdio, or streamable-HTTP over Tailscale).

Run with:  python -m music_glue.server   (transport from GLUE_TRANSPORT, below)
Tools (22): search_tracks, fetch_track, fetch_spotify, fetch_radio, recommend,
record_feedback, note_taste, taste_profile, library_status, search_lyrics,
index_library, scrobble_status, create_playlist, plus the Navidrome listening
side (star_track, scrobble_track, now_playing) and DJ queue control
(queue_state, queue_set, queue_skip, queue_next, queue_seek, queue_shuffle).
"""
from __future__ import annotations

import os
import re
import tempfile

from mcp.server.fastmcp import FastMCP

from . import (config, db, fetch, lyrics, mpdctl, navidrome,
               recommend as rec, scrobbler, ytdlp)

# Host/port are read at import time (not in main()) because FastMCP decides
# its DNS-rebinding allow-list from the constructor host: a Tailscale-IP bind
# must be visible before the app object exists.
_GLUE_HOST = os.environ.get("GLUE_HOST") or "127.0.0.1"
_GLUE_PORT = int(os.environ.get("GLUE_PORT") or 8765)

mcp_app = FastMCP(
    "music-glue",
    host=_GLUE_HOST,
    port=_GLUE_PORT,
    instructions=(
        "Music library glue: search (search_tracks), fetch by URL or "
        "'artist - title' (fetch_track), Spotify import (fetch_spotify), "
        "radio-style batches (fetch_radio), recommendations (recommend), "
        "feedback (record_feedback), taste notes (note_taste) and taste "
        "profile (taste_profile), library stats (library_status), "
        "lyrics-based semantic search (search_lyrics) and corpus backfill "
        "(index_library); the LISTENING side on Navidrome itself: star_track, "
        "scrobble_track (finished listen or now-playing ping) and "
        "now_playing, as the dedicated hermes account; and DJ QUEUE CONTROL "
        "on the owner's session (API key): queue_state, queue_set, "
        "queue_skip, queue_next, queue_seek, queue_shuffle — these edit the "
        "SERVER-side play queue (savePlayQueue), honored by OpenSubsonic "
        "clients that poll getPlayQueue/indexBasedQueue (Sculpt on iOS, "
        "Feishin), NOT by the navidrome web player, whose queue lives in "
        "browser localStorage (upstream navidrome #6394). There is no "
        "volume/seek playback control: MPD server-side playback is dead and "
        "navidrome 0.65 has no Subsonic jukebox endpoint — the queue is all "
        "the remote control there is. "
        "All state lives under $MUSIC_ROOT."),
)


@mcp_app.tool()
def search_tracks(query: str, source: str = "youtube", limit: int = 10) -> list[dict]:
    """Search for tracks without downloading. source: youtube | soundcloud | any.
    Returns [{id, title, artist, duration, url, source}]."""
    if source not in ("youtube", "soundcloud", "any"):
        raise ValueError("source must be youtube | soundcloud | any")
    if source == "any":
        yt = ytdlp.search(query, "youtube", limit)
        try:
            sc = ytdlp.search(query, "soundcloud", limit)
        except Exception:
            sc = []
        return (yt + sc)[:limit]
    return ytdlp.search(query, source, limit)


@mcp_app.tool()
def fetch_track(url: str) -> dict:
    """Fetch one track: full URL (YouTube/SoundCloud) or 'artist - title'.
    Downloads best audio, converts to Opus, tags + cover art, stores under
    library/, dedupes via state.db, updates MPD. Returns {status, path (rel.
    to library), title, artist, ...}."""
    return fetch.fetch_track(url)


@mcp_app.tool()
def fetch_spotify(url: str) -> dict:
    """Import a Spotify track/album/playlist URL with spotdl (Spotify metadata,
    YouTube Music matching, tagging done by spotdl). Returns
    {status, count, tracks:[{status, path, title, artist}]}."""
    return fetch.fetch_spotify(url)


@mcp_app.tool()
def fetch_radio(seed: str, count: int = 5, source: str = "ytm") -> dict:
    """Fetch a radio batch from a seed: Spotify track URL, YouTube / YT Music
    video URL, or 'artist - title' / free text. Builds the radio mix with
    yt-dlp (YT Music RDAMVM, YouTube RD), skips owned tracks, fetches up to
    `count` (max 10) via the normal pipeline, then one MPD update.
    Returns {seed, fetched, mpc_updated, tracks:[{status, path, title, ...}]}
    with status fetched | skipped_existing | failed."""
    return fetch.fetch_radio(seed, count, source)


@mcp_app.tool()
def recommend(seed: str, count: int = 5) -> dict:
    """Suggest tracks similar to seed (artist/track/mood). Uses ListenBrainz
    radio when LISTENBRAINZ_TOKEN is set, else MusicBrainz; filters out
    tracks already in the library or disliked. Feed results to
    search_tracks + fetch_track."""
    return rec.recommend(seed, count)


@mcp_app.tool()
def record_feedback(track_ref: str, kind: str, mood: str | None = None) -> dict:
    """Record like | dislike | skip for a track (canonical id such as
    'yt:VIDEOID', 'artist|title', or a library track id number). Optional
    mood ('chill', 'energetic', ...) feeds the taste profile. Dislikes
    filter future recommendations."""
    if kind not in ("like", "dislike", "skip"):
        raise ValueError("kind must be like, dislike or skip")
    with db.connect() as conn:
        fid = db.record_feedback(conn, track_ref, kind)
        db.record_signal(conn, track_ref, kind, mood, db.current_hour_bucket())
    return {"ok": True, "feedback_id": fid, "track_ref": track_ref,
            "kind": kind, "mood": mood}


@mcp_app.tool()
def note_taste(note: str, mood: str | None = None) -> dict:
    """Store a free-text observation about the user's taste (e.g. 'prefers
    mellow synthpop late at night'). Optional mood tag. Returns
    {ok, id}."""
    with db.connect() as conn:
        nid = db.note_taste(conn, note, mood)
    return {"ok": True, "id": nid}


@mcp_app.tool()
def taste_profile() -> dict:
    """The user's taste profile: top liked/disliked artists, per-UTC-hour-bucket
    liked/disliked counts, per-mood like counts, and the last taste notes.
    recommend() weighs this automatically; call it before recommending to
    reason about the result."""
    with db.connect() as conn:
        p = db.profile(conn)
    p["note"] = "hour buckets are UTC"
    return p


@mcp_app.tool()
def library_status() -> dict:
    """Track count, disk usage of $MUSIC_ROOT vs MAX_LIBRARY_GB, and the last
    10 fetch-log entries."""
    with db.connect() as conn:
        return db.library_status(conn)


@mcp_app.tool()
def search_lyrics(query: str, limit: int = 10) -> dict:
    """Find fetched tracks by lyric meaning: embeds the query and ranks stored
    lyric embeddings by cosine similarity. Falls back to LIKE keyword match
    over lyrics when no embedding model is configured; says so if the corpus
    is empty."""
    limit = max(1, min(int(limit), 50))
    try:
        hits = lyrics.search_by_embedding(query, limit)
    except Exception as e:
        hits = None
        note = f"embedding search failed ({e}); using keyword fallback"
    else:
        note = "cosine over lyric embeddings" if hits is not None else None
    if hits is None:
        hits = lyrics.search_by_like(query, limit)
        note = ("no embedding model configured or no embeddings stored; "
                "keyword LIKE fallback over stored lyrics")
        if not hits:
            return {"available": False, "results": [],
                    "message": "no indexed lyrics — set EMBEDDING_MODEL and "
                               "run index_library to build the corpus"}
    return {"available": True, "method": note, "results": hits}


@mcp_app.tool()
def index_library(limit: int = 20) -> dict:
    """Backfill: fetch lyrics (lrclib.net) and embeddings for up to `limit`
    already-fetched tracks that have no embedding yet. Cheap; grows the
    search_lyrics corpus. Embeds only when EMBEDDING_MODEL is set."""
    limit = max(1, min(int(limit), 200))
    with db.connect() as conn:
        rows = conn.execute(
            "SELECT t.id AS id, t.title AS title, t.artist AS artist,"
            " t.duration AS duration FROM tracks t"
            " LEFT JOIN track_embeddings e ON e.track_id = t.id"
            " WHERE e.track_id IS NULL ORDER BY t.id DESC LIMIT ?",
            (limit,)).fetchall()
        todo = [dict(r) for r in rows]
    done = 0
    for t in todo:
        if lyrics.index_track(t["id"], t["title"], t["artist"], t["duration"]):
            done += 1
    return {"scanned": len(todo), "embedded": done,
            "embedding_model": lyrics.embedding_model(),
            "note": None if lyrics.embedding_model() else
            "EMBEDDING_MODEL unset: lyrics stored but not embedded"}


@mcp_app.tool()
def scrobble_status() -> dict:
    """ListenBrainz scrobbler health: {configured (token set), recent (last
    10 scrobbles with title/artist/listened_at/status), pending_errors}.
    The scrobbler itself runs standalone: python -m music_glue.scrobbler."""
    return scrobbler.status_report()


# The LISTENING side against the real player (no MPD here - owner decision
# 2026-12-19): star/scrobble/now-playing through Navidrome's Subsonic API as
# the dedicated `hermes` account (navidrome.py's header; music.nix renders the
# credentials into the glue's env). Queries resolve via search3 first, so an
# id-free "artist - title" string is enough.
@mcp_app.tool()
def star_track(query: str, on: bool = True) -> dict:
    """Star (love) or unstar a track on Navidrome by search query or song id.
    {ok, starred, id, track} or a graceful {error}."""
    return navidrome.star(query, on)


@mcp_app.tool()
def scrobble_track(query: str, minutes_ago: int | None = None,
                   now_playing: bool = False) -> dict:
    """Record a listen of a track (by query or song id) on Navidrome:
    minutes_ago backdates it; now_playing=true sends the playing-now ping
    instead of a finished submission. {ok, kind, track} or {error}."""
    return navidrome.scrobble(query, minutes_ago, now_playing)


@mcp_app.tool()
def now_playing() -> dict:
    """Who is streaming what on the server right now ({playing: [...]});
    Navidrome records listens but does not LIST them over Subsonic - this is
    the only live view."""
    return navidrome.now_playing()


_PLAYLIST_NAME = re.compile(r"[A-Za-z0-9 _-]{1,64}")


@mcp_app.tool()
def create_playlist(name: str, tracks: list[str]) -> dict:
    """Write $MUSIC_ROOT/playlists/<name>.m3u from track refs (canonical id
    like 'yt:ID', 'artist|title', or numeric library id; unmatched refs are
    reported per-entry), plus a Navidrome mirror at
    $MUSIC_ROOT/library/playlists/<name>.m3u (paths rewritten relative to
    that dir) so Navidrome imports the playlist on scan and it syncs to
    phones. name: 1-64 chars of [A-Za-z0-9 _-]. Returns
    {ok, path (rel. to playlists/), added, missing, mirror: "ok"|"failed: ..."}
    and triggers an MPD update. A mirror failure never fails the call."""
    if not _PLAYLIST_NAME.fullmatch(name or ""):
        return {"ok": False,
                "error": "name must be 1-64 chars of [A-Za-z0-9 _-]"}
    with db.connect() as conn:
        added, missing = [], []
        for ref in tracks or []:
            row = conn.execute(
                "SELECT * FROM tracks WHERE canonical_id = ?"
                " OR lower(artist)||'|'||lower(title) = ?",
                (ref, str(ref).lower())).fetchone()
            if row is None and str(ref).strip().isdigit():
                row = conn.execute("SELECT * FROM tracks WHERE id = ?",
                                   (int(ref),)).fetchone()
            (missing if row is None else added).append(
                ref if row is None else row)
        pl_dir = config.music_root() / "playlists"
        pl_dir.mkdir(parents=True, exist_ok=True)
        try:
            target = config.within_root(pl_dir / f"{name}.m3u")
        except config.PathEscapeError as e:
            return {"ok": False, "error": str(e)}
        lines = ["#EXTM3U"]
        for t in added:
            dur = int(t["duration"]) if t["duration"] else -1
            lines.append(f"#EXTINF:{dur},{t['artist']} - {t['title']}")
            lines.append(t["path"])
        fd, tmp = tempfile.mkstemp(dir=str(pl_dir), prefix=".tmp-",
                                   suffix=".m3u")
        try:
            # mkstemp creates 0600 REGARDLESS of the umask (POSIX), and
            # os.replace keeps that mode - the group then could not read the
            # playlist (Navidrome EACCES on its mirror, measured 2026-12-20).
            # The fleet share contract is 0664.
            os.fchmod(fd, 0o664)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write("\n".join(lines) + "\n")
            os.replace(tmp, target)
        except Exception:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        rel = f"{name}.m3u"
        conn.execute("DELETE FROM saved_playlists WHERE name = ?", (name,))
        conn.execute("INSERT INTO saved_playlists(name, path) VALUES(?,?)",
                     (name, rel))
    # Navidrome mirror: .m3u files inside its music folder (library/) are
    # auto-imported on scan (--autoimportplaylists defaults to true), which
    # is how playlists reach phone Subsonic apps. MPD — whose music_directory
    # is library/ — ignores non-audio files there (verified on mpd 0.24.20
    # with library/playlists/x.m3u present: `mpc update` exits 0, `mpc
    # listall` lists only audio, `mpc lsplaylists` stays empty). Track paths
    # in library/ are library-relative,
    # so from library/playlists/ each needs one '../' prefix. Best-effort:
    # a mirror failure is reported, never fatal.
    mirror = "ok"
    try:
        nav_dir = config.library_dir() / "playlists"
        nav_dir.mkdir(parents=True, exist_ok=True)
        nav_lines = ["#EXTM3U"]
        for t in added:
            dur = int(t["duration"]) if t["duration"] else -1
            nav_lines.append(f"#EXTINF:{dur},{t['artist']} - {t['title']}")
            nav_lines.append(f"../{t['path']}")
        fd, tmp = tempfile.mkstemp(dir=str(nav_dir), prefix=".tmp-",
                                   suffix=".m3u")
        try:
            # Same mkstemp-0600 fix as above: this is the file Navidrome's
            # scanner (a different uid, group-music reader) must open.
            os.fchmod(fd, 0o664)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write("\n".join(nav_lines) + "\n")
            os.replace(tmp, config.within_root(nav_dir / f"{name}.m3u"))
        except Exception:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
    except Exception as e:
        mirror = f"failed: {e.__class__.__name__}: {e}"
    mpdctl.update_wait()
    return {"ok": True, "path": rel, "added": len(added), "missing": missing,
            "mirror": mirror}


# ------------------------------------------------------------ DJ queue tools
# These edit the OWNER's SERVER-SIDE play queue through Navidrome's
# savePlayQueue, authenticated with the owner's revocable player API key
# (NAVIDROME_OWNER_KEY; navidrome.py's header). Honored by OpenSubsonic
# clients that poll getPlayQueue / indexBasedQueue (Sculpt on iOS, Feishin);
# NOT by the navidrome web player, which keeps its queue in localStorage
# (upstream navidrome discussion #6394). Refs are glue-local (numeric library
# id, canonical id, "artist|title", or a library-relative path) resolved
# through state.db, then mapped to a navidrome song id via search3 with a
# title confirmation — free-text search alone is lossy (the round-2 star bug
# proved it), so an unresolved ref fails that entry instead of guessing.
def _nav_id_for_row(row) -> dict:
    """Local tracks row -> {ok, id} via search3, refusing a best match whose
    title differs (the search hit must actually be the same song)."""
    hit = navidrome.find_song(f"{row['artist']} {row['title']}".strip())
    if not hit.get("ok"):
        return hit
    want = (row["title"] or "").strip().casefold()
    got = (hit.get("title") or "").strip().casefold()
    if got != want:
        return {"error": f"navidrome matched {hit.get('artist')} - "
                         f"{hit.get('title')} for {row['artist']} - "
                         f"{row['title']}, not the same song"}
    return hit


def _resolve_track_refs(refs: list) -> dict:
    """Ordered glue refs -> navidrome song ids.
    {ok, ids} or {"error", "failed": [{"ref", "reason"}...]} (fail-soft, the
    caller sees exactly which refs died). A 20+ char ref that misses the
    local db passes through as a raw navidrome song id, mirroring the
    star/scrobble heuristic."""
    ids, failed = [], []
    with db.connect() as conn:
        for ref in refs or []:
            ref = str(ref).strip()
            row = conn.execute(
                "SELECT * FROM tracks WHERE canonical_id = ?"
                " OR lower(artist)||'|'||lower(title) = ? OR path = ?",
                (ref, ref.lower(), ref)).fetchone()
            if row is None and ref.isdigit():
                row = conn.execute("SELECT * FROM tracks WHERE id = ?",
                                   (int(ref),)).fetchone()
            if row is not None:
                hit = _nav_id_for_row(row)
                if hit.get("ok"):
                    ids.append(hit["id"])
                else:
                    failed.append({"ref": ref, "reason": hit.get("error")})
            elif len(ref) >= 20:
                ids.append(ref)
            else:
                failed.append({"ref": ref, "reason": "not in local library"})
    if failed:
        return {"error": "unresolved track refs", "failed": failed}
    if not ids:
        return {"error": "no track refs given"}
    return {"ok": True, "ids": ids}


@mcp_app.tool()
def queue_state() -> dict:
    """The owner's live server-side play queue: {ok, username, current_id,
    position_ms, state, player, queue: [{id, title, artist, album}...]}.
    state/player/positionMs come from getNowPlaying (0.62+ playbackReport).
    {error} when the backend or NAVIDROME_OWNER_KEY is unavailable."""
    return navidrome.queue_state()


@mcp_app.tool()
def queue_set(track_refs: list[str], current_ref: str | None = None,
              position_s: float | None = None) -> dict:
    """REPLACE the owner's server-side play queue with these tracks, in this
    order. Refs are glue-local (library id, canonical id like 'yt:ID',
    'artist|title', or a library path); current_ref (default: first track)
    must be among them; position_s seeks within it. Edits the SERVER queue:
    honored by OpenSubsonic clients that poll getPlayQueue/indexBasedQueue
    (Sculpt, Feishin), NOT the navidrome web player (localStorage queue,
    upstream #6394)."""
    r = _resolve_track_refs(track_refs)
    if not r.get("ok"):
        return r
    ids = r["ids"]
    current_id = ids[0]
    if current_ref:
        rc = _resolve_track_refs([current_ref])
        if not rc.get("ok"):
            return rc
        current_id = rc["ids"][0]
        if current_id not in ids:
            return {"error": "current_ref must be one of track_refs"}
    ms = max(0, int(float(position_s) * 1000)) if position_s is not None else 0
    out = navidrome.queue_set(ids, current_id, ms)
    if out.get("ok"):
        out["size"] = len(ids)
    return out


@mcp_app.tool()
def queue_skip(n: int = 1) -> dict:
    """Skip n tracks forward (negative = back) in the owner's server queue,
    resetting position to 0; the order is preserved. Same client caveats as
    queue_set (works for queue-polling OpenSubsonic clients, not the web
    player)."""
    return navidrome.queue_skip(n)


@mcp_app.tool()
def queue_next(track_ref: str) -> dict:
    """Play track_ref next: insert it right after the current song in the
    owner's server queue and make it current (moved if already queued).
    Glue-local refs like queue_set; same client caveats."""
    r = _resolve_track_refs([track_ref])
    if not r.get("ok"):
        return r
    return navidrome.queue_next(r["ids"][0])


@mcp_app.tool()
def queue_seek(position_s: float) -> dict:
    """Set the owner's server queue resume position (seconds from the start
    of the current song). Honored by queue-polling OpenSubsonic clients; not
    the navidrome web player — there is no real server-side seek on 0.65."""
    return navidrome.queue_seek(position_s)


@mcp_app.tool()
def queue_shuffle(on: bool = True) -> dict:
    """Shuffle the owner's server queue. Navidrome 0.65's playQueue has no
    shuffle FLAG, so on=True reshuffles everything after the current track
    and on=False honestly errors (order cannot be remembered across
    stateless calls — use queue_set to restore it)."""
    return navidrome.queue_shuffle(on)


def main() -> None:
    """stdio by default; GLUE_TRANSPORT=http|streamable-http serves
    streamable-HTTP MCP on GLUE_HOST:GLUE_PORT (default 127.0.0.1:8765).
    There is no auth — keep the bind on Tailscale; never port-forward."""
    config.ensure_dirs()
    if os.environ.get("GLUE_TRANSPORT", "stdio").lower() in ("http", "streamable-http"):
        mcp_app.run(transport="streamable-http")
    else:
        mcp_app.run(transport="stdio")


if __name__ == "__main__":
    main()
