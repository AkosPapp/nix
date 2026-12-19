"""Environment configuration and path policy.

Every path the glue server touches must resolve inside $MUSIC_ROOT.
MUSIC_ROOT is read lazily from the environment so tests can override it.
"""
from __future__ import annotations

import os
import re
from pathlib import Path

USER_AGENT = (
    "music-glue/0.1 (self-hosted personal music agent; "
    "private use; https://github.com/akos/music-agent)"
)


class PathEscapeError(RuntimeError):
    """Raised when a path would be written outside $MUSIC_ROOT."""


class FetchRefused(RuntimeError):
    """Raised when a fetch is refused (e.g. library over the size cap)."""


def music_root() -> Path:
    return Path(os.environ.get("MUSIC_ROOT", "/scratch/music"))


def library_dir() -> Path:
    return music_root() / "library"


def cache_dir() -> Path:
    return music_root() / "cache"


def logs_dir() -> Path:
    return music_root() / "logs"


def state_db_path() -> Path:
    return music_root() / "state.db"


def max_library_bytes() -> int:
    try:
        gb = float(os.environ.get("MAX_LIBRARY_GB", "100"))
    except ValueError:
        gb = 100.0
    return int(gb * 1_000_000_000)


def ensure_dirs() -> None:
    root = music_root()
    for d in (root, library_dir(), cache_dir(), logs_dir()):
        d.mkdir(parents=True, exist_ok=True)


def within_root(p: Path | str) -> Path:
    """Resolve p and guarantee it stays inside $MUSIC_ROOT, else raise."""
    root = music_root().resolve()
    rp = Path(p).expanduser().resolve()
    if rp != root and root not in rp.parents:
        raise PathEscapeError(f"refusing to touch path outside MUSIC_ROOT: {rp}")
    return rp


SPOT_URL = re.compile(r"open\.spotify\.com/(intl-[a-z]+/)?(track|album|playlist)/([\w-]+)")

_BAD_CHARS = re.compile(r'[\\/:*?"<>|\x00-\x1f]')


def sanitize(name: str, max_len: int = 120) -> str:
    """Filesystem-safe component: no separators/control chars, collapsed space."""
    s = _BAD_CHARS.sub(" ", str(name)).strip(" .")
    s = re.sub(r"\s+", " ", s)
    s = s[:max_len].strip(" .")
    return s or "Unknown"
