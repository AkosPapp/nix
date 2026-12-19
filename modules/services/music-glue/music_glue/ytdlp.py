"""yt-dlp search + download, ffmpeg→Opus conversion, mutagen tagging."""
from __future__ import annotations

import json
import re
import shutil
import subprocess
from pathlib import Path

from . import config, logger as lg

YTDLP_TIMEOUT = 600  # seconds for a download
SEARCH_TIMEOUT = 60


def _require(cmd: str) -> str:
    exe = shutil.which(cmd)
    if not exe:
        raise RuntimeError(f"{cmd} not found on PATH")
    return exe


def _extractor_key(url: str) -> str:
    if "soundcloud.com" in url:
        return "soundcloud"
    return "youtube"


def _video_id(url: str) -> str | None:
    m = re.search(r"(?:v=|youtu\.be/|shorts/|embed/)([\w-]{6,})", url)
    return m.group(1) if m else None


def search(query: str, source: str = "youtube", limit: int = 10) -> list[dict]:
    """yt-dlp flat search. Returns [{id,title,artist,duration,url,source}]."""
    exe = _require("yt-dlp")
    limit = max(1, min(int(limit), 50))
    prefix = "scsearch" if source == "soundcloud" else "ytsearch"
    proc = subprocess.run(
        [exe, "-J", "--flat-playlist", f"{prefix}{limit}:{query}"],
        capture_output=True, text=True, timeout=SEARCH_TIMEOUT)
    if proc.returncode != 0:
        raise RuntimeError(f"yt-dlp search failed: {proc.stderr.strip()[-400:]}")
    data = json.loads(proc.stdout or "[]")
    return parse_results(data, source)


def parse_results(data: dict | list, source: str) -> list[dict]:
    """Turn a `yt-dlp -J --flat-playlist` document into result rows."""
    entries = data.get("entries", data) if isinstance(data, dict) else data
    out: list[dict] = []
    for e in entries or []:
        if not e:
            continue
        title = e.get("title") or e.get("track") or ""
        # artist heuristic: "Artist - Title" in the YouTube title, else uploader/channel
        artist = e.get("artist") or e.get("channel") or e.get("uploader") or "Unknown"
        if e.get("title") and " - " in title:
            head, tail = title.split(" - ", 1)
            if head.strip():
                artist, title = head.strip(), tail.strip()
        vid = e.get("id") or ""
        out.append({
            "id": vid,
            "title": title,
            "artist": artist,
            "duration": e.get("duration"),
            "url": e.get("url") or (f"https://www.youtube.com/watch?v={vid}" if vid and source != "soundcloud" else ""),
            "source": source,
        })
    return out


def download(url: str, workdir: Path) -> dict:
    """Download best audio for `url` into workdir (must be under MUSIC_ROOT/cache).

    Returns yt-dlp's JSON info dict; the media file path is info["_path"].
    """
    exe = _require("yt-dlp")
    config.within_root(workdir)
    workdir.mkdir(parents=True, exist_ok=True)
    outtmpl = str(workdir / "%(id)s.%(ext)s")
    proc = subprocess.run(
        [exe, "-f", "bestaudio/best", "--no-playlist", "-J", "--no-simulate",
         "-P", str(workdir),
         "-o", outtmpl, "--no-write-playlist-metafiles", url],
        capture_output=True, text=True, timeout=YTDLP_TIMEOUT)
    if proc.returncode != 0:
        raise RuntimeError(f"yt-dlp download failed: {proc.stderr.strip()[-400:]}")
    info = json.loads(proc.stdout or "{}")
    path = info.get("requested_downloads", [{}])[0].get("filepath") or info.get("_path")
    if not path or not Path(path).exists():
        raise RuntimeError("yt-dlp finished but produced no file")
    info["_path"] = str(config.within_root(path))
    return info


def to_opus(src: Path, dst: Path) -> Path:
    """Convert any audio file to Opus in an .opus container via ffmpeg."""
    exe = _require("ffmpeg")
    config.within_root(src)
    config.within_root(dst)
    dst.parent.mkdir(parents=True, exist_ok=True)
    proc = subprocess.run(
        [exe, "-hide_banner", "-loglevel", "error", "-y", "-i", str(src),
         "-c:a", "libopus", "-b:a", "128k", "-application", "audio", str(dst)],
        capture_output=True, text=True, timeout=YTDLP_TIMEOUT)
    if proc.returncode != 0 or not dst.exists():
        raise RuntimeError(f"ffmpeg opus encode failed: {proc.stderr.strip()[-400:]}")
    return dst


def tag_file(path: Path, *, title: str, artist: str, album: str | None,
             genre: str | None = None, date: str | None = None,
             tracknumber: str | None = None, cover_url: str | None = None) -> None:
    """Embed tags + cover art with mutagen. Best-effort cover download via yt-dlp's own thumbnail if local copy absent."""
    from mutagen import File as MFile  # deferred: keeps import light for tests
    from mutagen.id3 import ID3, TIT2, TPE1, TALB, TCON, TDRC, TRCK, APIC, error as ID3Error
    from mutagen.flac import FLAC
    from mutagen.mp4 import MP4, MP4Cover
    from mutagen.oggopus import OggOpus

    audio = MFile(str(path))
    if isinstance(audio, OggOpus):
        audio["title"] = title
        audio["artist"] = artist
        if album:
            audio["album"] = album
        if genre:
            audio["genre"] = genre
        if date:
            audio["date"] = date
        if tracknumber:
            audio["tracknumber"] = tracknumber
    elif isinstance(audio, MP4):
        tags = {"\xa9nam": [title], "\xa9ART": [artist]}
        if album:
            tags["\xa9alb"] = [album]
        if genre:
            tags["\xa9gen"] = [genre]
        audio.tags = tags  # type: ignore[assignment]
    else:
        try:
            audio.update({"TITLE": title, "ARTIST": artist, **({"ALBUM": album} if album else {})})
            audio.save()
        except Exception:
            pass
    # cover: try a local thumbnail yt-dlp may have left, else fetch cover_url
    cover = _load_cover(path, cover_url)
    if cover:
        data, mime = cover
        if isinstance(audio, OggOpus):
            import base64
            audio["metadata_block_picture"] = [
                base64.b64encode(_flac_picture(data, mime)).decode()]
        elif isinstance(audio, MP4):
            audio.tags["covr"] = [MP4Cover(data, imageformat=MP4Cover.FORMAT_JPEG)]  # type: ignore[index]
        else:
            try:
                id3 = ID3(str(path))
                id3.add(TIT2(encoding=3, text=title))
                id3.add(TPE1(encoding=3, text=artist))
                if album:
                    id3.add(TALB(encoding=3, text=album))
                if genre:
                    id3.add(TCON(encoding=3, text=genre))
                if date:
                    id3.add(TDRC(encoding=3, text=date))
                if tracknumber:
                    id3.add(TRCK(encoding=3, text=tracknumber))
                id3.add(APIC(encoding=3, mime=mime, type=3, desc="cover", data=data))
                id3.save(str(path), v2_version=4)
            except ID3Error:
                pass
        audio.save()


def _flac_picture(data: bytes, mime: str) -> bytes:
    """Build a FLAC PICTURE metadata block (type 3 = front cover)."""
    import struct
    type_ = 6 if "png" in mime else 3
    mtype = {"image/jpeg": 3, "image/png": 6}.get(mime, 3)
    mlen = len(mime.encode())
    dlen = len(data)
    return struct.pack(">I", mtype) + struct.pack(">I", mlen) + mime.encode() \
        + struct.pack(">I", 0) + struct.pack(">I", 0) + struct.pack(">I", 0) \
        + struct.pack(">I", dlen) + data


def _load_cover(audio_path: Path, cover_url: str | None):
    # sidecar left by yt-dlp --embed-thumbnail style runs: <stem>.* (jpg/png)
    for cand in audio_path.with_name(audio_path.stem + ".jpg"), \
                audio_path.with_name(audio_path.stem + ".png"):
        if cand.exists():
            mime = "image/png" if cand.suffix == ".png" else "image/jpeg"
            return cand.read_bytes(), mime
    if cover_url and cover_url.startswith("http"):
        try:
            import httpx
            r = httpx.get(cover_url, timeout=15, follow_redirects=True,
                          headers={"User-Agent": config.USER_AGENT})
            r.raise_for_status()
            mime = r.headers.get("content-type", "image/jpeg").split(";")[0]
            return r.content, mime
        except Exception:
            return None
    return None


def library_dest(artist: str, album: str | None, title: str, ext: str) -> Path:
    """library/Artist/Album-or-Singles/Title.ext, sanitized, validated inside root."""
    album_part = config.sanitize(album) if album else "Singles"
    dest = config.library_dir() / config.sanitize(artist) / album_part / (config.sanitize(title) + ext)
    return config.within_root(dest)


def rel_path(abs_path: Path) -> str:
    return str(Path(abs_path).resolve().relative_to(config.library_dir().resolve()))


def probe_duration(path: Path) -> float | None:
    try:
        proc = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration",
             "-of", "default=noprint_wrappers=1:nokey=1", str(path)],
            capture_output=True, text=True, timeout=30)
        return float(proc.stdout.strip())
    except Exception:
        return None
