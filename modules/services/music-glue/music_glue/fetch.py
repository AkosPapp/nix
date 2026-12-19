"""Fetch pipeline: cap check → dedupe → download (≤2 concurrent) → opus →
tag → move into library → state.db + log → mpc update."""
from __future__ import annotations

import re
import threading
from pathlib import Path

from . import config, db, lyrics as lyr, logger as lg, mpdctl, radio, ytdlp

download_slots = threading.Semaphore(2)

_SPOT_URL = config.SPOT_URL
_ARTIST_TITLE = re.compile(r"^\s*(.+?)\s+-\s+(.+?)\s*$")

# Noise yt-dlp search results carry in video titles: bracketed suffixes and a
# redundant "Artist - " prefix (flat search has no clean track title).
_SUFFIX_NOISE = re.compile(
    r"\s*[\[(](?:official|lyrics?|audio|video|hd|hq|4k|remaster(?:ed)?(?:\s*\d{4})?|"
    r"visuali[sz]er|mv|tds|explicit|clean)"
    r"[^\])]*[\])]\s*$", re.IGNORECASE)


def clean_titles(title: str, artist: str) -> tuple[str, str]:
    """Reduce a YouTube-style video title to a bare track title.

    Strips trailing bracketed noise like '(Official Video)' repeatedly, then a
    leading '<artist> - ' prefix (case-insensitive, tolerant of a leading
    "Topic:"/'vevo' channel decoration in the artist field). Returns
    (clean_title, cleaned_artist); never empty.
    """
    t = (title or "").strip()
    a = (artist or "").strip()
    # channel decorations: "Jungle - Topic" -> "Jungle"
    a = re.sub(r"\s+-\s+Topic$", "", a, flags=re.IGNORECASE)
    while True:
        nt = _SUFFIX_NOISE.sub("", t).strip(" -–—|")
        if nt == t:
            break
        t = nt
    for cand in (a, a.split(" ft.")[0], a.split(" feat.")[0]):
        if not cand:
            continue
        m = re.match(r"^\s*" + re.escape(cand) + r"\s*[-–—]\s*(.+)$", t,
                     re.IGNORECASE)
        if m and m.group(1).strip():
            t = m.group(1).strip()
            break
    return (t or (title or "Unknown").strip() or "Unknown", a or "Unknown")


def _check_cap() -> None:
    with db.connect() as conn:
        st = db.library_status(conn)
    if st["over_cap"]:
        raise config.FetchRefused(
            f"library uses {st['used_gb']} GB, over MAX_LIBRARY_GB={st['max_gb']} — "
            f"delete tracks to continue")


def _canon(url: str, source: str) -> str | None:
    m = _SPOT_URL.search(url or "")
    if m:
        return f"sp:{m.group(2)}:{m.group(3)}"
    vid = ytdlp._video_id(url or "")
    if vid:
        return ("sc:" if source == "soundcloud" else "yt:") + vid
    return None


def fetch_track(url: str, source: str | None = None,
                update_mpd: bool = True) -> dict:
    """Fetch one track by URL or 'Artist - Title' query (searched on YouTube).

    Returns {status: fetched|skipped, path: <relative to library/>, ...}.
    `update_mpd=False` defers the `mpc update --wait` to the caller (used by
    fetch_radio so a batch updates the MPD database once, not per track).
    """
    query = None
    if not url.startswith("http"):
        m = _ARTIST_TITLE.match(url)
        if not m:
            raise ValueError("pass a URL or 'artist - title'")
        query = url
        url = ""  # resolved below via search
    if not url:
        results = ytdlp.search(query, "youtube", 1)
        if not results:
            raise RuntimeError(f"no search results for {query!r}")
        url = results[0]["url"]
    src = source or ("soundcloud" if "soundcloud.com" in url else "youtube")
    canon = _canon(url, src)

    with db.connect() as conn:
        existing = db.find_track(conn, canonical_id=canon)
    if existing:
        db_log("fetch_track", url or query, "skipped", existing["path"])
        return {"status": "skipped", "path": existing["path"],
                "title": existing["title"], "artist": existing["artist"],
                "reason": "already in library"}

    _check_cap()
    lg.log(f"fetch_track start url={url} query={query}")
    with download_slots:
        workdir = config.cache_dir() / "dl"
        info = ytdlp.download(url, workdir)
        raw_path = Path(info["_path"])
        rd = (info.get("requested_downloads") or [{}])[0]
        title = rd.get("title") or info.get("title") or "Unknown"
        artist = (rd.get("artist") or info.get("artist")
                  or info.get("uploader") or info.get("channel") or "Unknown")
        title, artist = clean_titles(title, artist)
        album = rd.get("album") or info.get("album")
        duration = rd.get("duration") or info.get("duration")
        cover_url = ((info.get("thumbnails") or [{}])[-1].get("url")
                     if info.get("thumbnails") else None)
        opus_path = ytdlp.library_dest(artist, album, title, ".opus")
        tmp_opus = workdir / f"{opus_path.stem}.{info.get('id', 'tmp')}.opus"
        ytdlp.to_opus(raw_path, tmp_opus)
        ytdlp.tag_file(tmp_opus, title=title, artist=artist, album=album,
                       cover_url=cover_url)
        raw_path.unlink(missing_ok=True)
        opus_path.parent.mkdir(parents=True, exist_ok=True)
        if opus_path.exists():
            tmp_opus.unlink(missing_ok=True)
            with db.connect() as conn:
                row = db.find_track(conn, artist=artist, title=title)
            rel = ytdlp.rel_path(opus_path)
            db_log("fetch_track", url, "skipped", rel)
            return {"status": "skipped", "path": rel, "title": title,
                    "artist": artist, "reason": "file already present"}
        tmp_opus.rename(opus_path)

    rel = ytdlp.rel_path(opus_path)
    track_id = None
    with db.connect() as conn:
        track_id = db.insert_track(conn, source=src, canonical_id=canon, url=url,
                                   title=title, artist=artist, album=album,
                                   duration=duration or ytdlp.probe_duration(opus_path),
                                   path=rel, fmt="opus",
                                   nbytes=opus_path.stat().st_size)
        db.log_fetch(conn, "fetch_track", url, "ok", rel)
    lyr.index_track(track_id, title, artist, duration)
    mpd_updated = mpdctl.update_wait() if update_mpd else False
    lg.log(f"fetch_track ok path={rel} mpc_updated={mpd_updated}")
    return {"status": "fetched", "path": rel, "title": title, "artist": artist,
            "album": album, "mpc_updated": mpd_updated}


def fetch_spotify(url: str) -> dict:
    """Import a Spotify track/album/playlist URL via spotdl (its metadata,
    YouTube Music matching and tagging included). spotdl default format (mp3)
    is kept; --opus would re-encode lossfully on top of spotdl's own match, so
    we let spotdl tag natively and record whatever it writes."""
    m = _SPOT_URL.search(url or "")
    if not m:
        raise ValueError("not a Spotify track/album/playlist URL")
    canon = f"sp:{m.group(2)}:{m.group(3)}"
    _check_cap()
    lg.log(f"fetch_spotify start url={url}")
    import shutil, subprocess
    exe = shutil.which("spotdl")
    if not exe:
        raise RuntimeError("spotdl not found on PATH")
    outdir = config.within_root(config.cache_dir() / "spotdl")
    outdir.mkdir(parents=True, exist_ok=True)
    with download_slots:
        proc = subprocess.run([exe, "download", url, "--output",
                               str(outdir) + "/{artist}/{album}/{title}.{ext}",
                               "--bitrate", "320k"],
                              capture_output=True, text=True, timeout=3600)
    if proc.returncode != 0:
        detail = proc.stderr.strip()[-400:]
        db_log("fetch_spotify", url, "error", detail)
        lg.log(f"fetch_spotify error: {detail}")
        raise RuntimeError(f"spotdl failed: {detail}")

    fetched = []
    for f in sorted(outdir.rglob("*")):
        if not f.is_file() or f.suffix.lower() not in (".mp3", ".opus", ".m4a", ".flac"):
            continue
        try:
            from mutagen import File as MFile
            tags = MFile(str(f)) or {}
            title = (tags.get("title") or [f.stem])[0] if hasattr(tags, "get") else f.stem
            artist = (tags.get("artist") or ["Unknown"])[0] if hasattr(tags, "get") else "Unknown"
            album = (tags.get("album") or [None])[0] if hasattr(tags, "get") else None
        except Exception:
            title, artist, album = f.stem, "Unknown", None
        dest = ytdlp.library_dest(artist, album, title, f.suffix.lower())
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.exists():
            f.unlink(missing_ok=True)
            rel = ytdlp.rel_path(dest)
            fetched.append({"path": rel, "title": title, "artist": artist,
                            "status": "skipped"})
            continue
        f.rename(dest)
        rel = ytdlp.rel_path(dest)
        with db.connect() as conn:
            tid = db.insert_track(conn, source="spotify", canonical_id=canon + ":" + f.name,
                                  url=url, title=title, artist=artist, album=album,
                                  duration=ytdlp.probe_duration(dest), path=rel,
                                  fmt=f.suffix.lstrip("."), nbytes=dest.stat().st_size)
            db.log_fetch(conn, "fetch_spotify", url, "ok", rel)
        lyr.index_track(tid, title, artist)
        fetched.append({"path": rel, "title": title, "artist": artist, "status": "fetched"})
    # tidy emptied cache tree
    for d in sorted(outdir.rglob("*"), reverse=True):
        if d.is_dir():
            try:
                d.rmdir()
            except OSError:
                pass
    mpd_updated = mpdctl.update_wait() if fetched else False
    db_log("fetch_spotify", url, "ok", f"{len(fetched)} files")
    lg.log(f"fetch_spotify ok url={url} files={len(fetched)} mpc_updated={mpd_updated}")
    return {"status": "ok", "count": len(fetched), "tracks": fetched,
            "mpc_updated": mpd_updated}


def fetch_radio(seed: str, count: int = 5, source: str = "ytm") -> dict:
    """Radio batch: resolve seed → enumerate radio mix → fetch_track pipeline.

    Owned tracks count past as skipped_existing; a failing candidate never
    aborts the batch. MPD is updated once, at the end.
    """
    count = max(1, min(int(count), 10))
    _check_cap()
    resolved = radio.resolve_seed(seed, source)
    lg.log(f"fetch_radio seed={seed!r} → {resolved['artist']} - {resolved['title']}")
    seed_id = resolved.get("video_id")
    backend = resolved.get("backend", "ytm")
    candidates: list[dict] = []
    if not seed_id:
        seed_id = radio.find_video_id(resolved["title"], resolved["artist"], backend)
    if seed_id:
        candidates = radio.mix_candidates(seed_id, backend, count)
    if not candidates:  # mix quirk / unresolved id: search the seed title itself
        candidates = radio.search_candidates([resolved], backend)
    results: list[dict] = []
    fetched = 0
    for cand in candidates:
        if fetched >= count:
            break
        url = cand.get("url") or f"https://www.youtube.com/watch?v={cand['id']}"
        try:
            r = fetch_track(url, update_mpd=False)
        except Exception as e:
            lg.log(f"fetch_radio candidate failed: {url}: {e}")
            results.append({"status": "failed", "title": cand.get("title"),
                            "artist": cand.get("artist"), "error": str(e)[:300]})
            continue
        status = "skipped_existing" if r["status"] == "skipped" else "fetched"
        if status == "fetched":
            fetched += 1
        results.append({"status": status, "path": r.get("path"),
                        "title": r.get("title"), "artist": r.get("artist")})
    with db.connect() as conn:
        db.log_fetch(conn, "fetch_radio", seed, "ok",
                     f"fetched={fetched} results={len(results)}")
    lg.log(f"fetch_radio done seed={seed!r} fetched={fetched}")
    return {"seed": f"{resolved['artist']} - {resolved['title']}",
            "fetched": fetched, "mpc_updated": mpdctl.update_wait(),
            "tracks": results}


def db_log(tool: str, source: str, status: str, detail: str | None = None) -> None:
    with db.connect() as conn:
        db.log_fetch(conn, tool, source, status, detail)
    lg.log(f"{tool} {status}: {source} -> {detail}")
