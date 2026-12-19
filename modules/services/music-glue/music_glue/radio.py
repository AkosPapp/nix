"""Radio-style fetching: resolve a seed (Spotify / YouTube / YT-Music / text) to a
canonical 'Artist - Title', enumerate a radio mix with yt-dlp, then hand the
candidates to the ordinary fetch_track pipeline.

Spotify is metadata-only (spec §2): we read artist/title with
`spotdl meta track <url>`, never the deprecated recommendations API.
"""
from __future__ import annotations

import json
import re
import shutil
import subprocess

from . import config, logger as lg, ytdlp

META_TIMEOUT = 120


def _require(cmd: str) -> str:
    exe = shutil.which(cmd)
    if not exe:
        raise RuntimeError(f"{cmd} not found on PATH")
    return exe


def meta_info(url: str) -> dict:
    """yt-dlp -J --no-download for a single video → {title, artist, id}."""
    exe = _require("yt-dlp")
    proc = subprocess.run(
        [exe, "-J", "--no-download", "--no-playlist", url],
        capture_output=True, text=True, timeout=META_TIMEOUT)
    if proc.returncode != 0:
        raise RuntimeError(f"yt-dlp metadata failed: {proc.stderr.strip()[-300:]}")
    info = json.loads(proc.stdout or "{}")
    title = info.get("title") or ""
    artist = info.get("artist") or info.get("channel") or info.get("uploader") or "Unknown"
    # "Artist - Title" pattern in the video title wins (common upload style)
    if " - " in title:
        head, tail = title.split(" - ", 1)
        if head.strip() and tail.strip():
            artist, title = head.strip(), tail.strip()
    return {"id": info.get("id", ""), "title": title, "artist": artist}


def spotify_meta(url: str) -> dict:
    """spotdl v7: `spotdl meta track <url>` → {title, artist} (no audio, no API recs)."""
    exe = _require("spotdl")
    proc = subprocess.run([exe, "meta", "track", url],
                          capture_output=True, text=True, timeout=META_TIMEOUT)
    if proc.returncode != 0:
        raise RuntimeError(f"spotdl meta failed: {proc.stderr.strip()[-300:]}")
    out = proc.stdout
    title = artist = ""
    # spotdl's human output prints lines like "Title: ...", "Artists: ...";
    # accept JSON too in case a future version emits it.
    try:
        data = json.loads(out)
        title = data.get("name") or data.get("title") or ""
        artists = data.get("artists") or []
        artist = artists[0].get("name") if artists and isinstance(artists[0], dict) else str(artists[0] if artists else "")
    except (json.JSONDecodeError, AttributeError, IndexError):
        for line in out.splitlines():
            low = line.lower().strip()
            if low.startswith("title:") and not title:
                title = line.split(":", 1)[1].strip()
            elif low.startswith("artist") and not artist:
                artist = line.split(":", 1)[1].strip()
    if not title:
        raise RuntimeError("could not parse spotdl meta output")
    return {"title": title, "artist": artist or "Unknown"}


def resolve_seed(seed: str, source: str = "ytm") -> dict:
    """Seed → {title, artist, video_id|None, backend}.

    backend: "ytm" (YouTube Music search) or "youtube".
    """
    seed = seed.strip()
    if config.SPOT_URL.search(seed):
        meta = spotify_meta(seed)
        meta.update(video_id=None, backend="ytm")
        return meta
    if seed.startswith("http"):
        meta = meta_info(seed)
        backend = "youtube" if "youtube.com" in seed and "music.youtube" not in seed else "ytm"
        meta.update(video_id=meta.get("id"), backend=backend)
        return meta
    # free text: "Artist - Title" or use recommend/MB resolution upstream
    m = re.match(r"^\s*(.+?)\s+-\s+(.+?)\s*$", seed)
    if m:
        artist, title = m.group(1).strip(), m.group(2).strip()
    else:
        from . import recommend
        rows = recommend.artist_top_recordings(seed, 1)
        title = rows[0]["title"] if rows else seed
        artist = rows[0]["artist"] if rows else seed
        lg.log(f"radio seed text resolved to {artist} - {title}")
    return {"title": title, "artist": artist, "video_id": None,
            "backend": "ytm" if source == "ytm" else "youtube"}


def find_video_id(title: str, artist: str, backend: str) -> str | None:
    """Resolve 'Artist - Title' to a video id with a yt-dlp search (count 1)."""
    prefix = "ytmsearch" if backend == "ytm" else "ytsearch"
    exe = _require("yt-dlp")
    proc = subprocess.run(
        [exe, "-J", "--flat-playlist", f"{prefix}1:{artist} - {title}"],
        capture_output=True, text=True, timeout=ytdlp.SEARCH_TIMEOUT)
    if proc.returncode != 0:
        return None
    results = ytdlp.parse_results(json.loads(proc.stdout or "[]"), backend)
    return results[0]["id"] if results else None


def mix_candidates(seed_id: str, backend: str, count: int) -> list[dict]:
    """Enumerate a radio mix, overfetching 2x so the caller can skip.

    YTM: music.youtube.com/watch?v=ID&list=RDAMVM ID, falling back to RD ID.
    """
    urls = []
    if backend == "ytm":
        urls.append(f"https://music.youtube.com/watch?v={seed_id}&list=RDAMVM{seed_id}")
    urls.append(f"https://www.youtube.com/watch?v={seed_id}&list=RD{seed_id}")
    exe = _require("yt-dlp")
    for u in urls:
        proc = subprocess.run(
            [exe, "-J", "--flat-playlist", "--playlist-end", str(count * 2), u],
            capture_output=True, text=True, timeout=ytdlp.SEARCH_TIMEOUT)
        if proc.returncode != 0:
            continue
        results = ytdlp.parse_results(json.loads(proc.stdout or "[]"), "youtube")
        results = [r for r in results if r["id"] and r["id"] != seed_id]
        if results:
            return results
    return []


def search_candidates(titles: list[dict], backend: str) -> list[dict]:
    """Mix quirk fallback: search each candidate title (one yt-dlp call each)."""
    out: list[dict] = []
    for t in titles[:10]:
        q = f"{t.get('artist', '')} - {t.get('title', '')}".strip(" -")
        try:
            got = ytdlp.search(q, "soundcloud" if backend == "soundcloud" else "youtube", 1)
        except Exception as e:
            lg.log(f"radio fallback search failed for {q}: {e}")
            continue
        out.extend(got)
    return out
