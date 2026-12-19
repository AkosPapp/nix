"""Append-only file logger for $MUSIC_ROOT/logs/glue.log."""
from __future__ import annotations

import datetime as _dt
import threading

from . import config

_lock = threading.Lock()


def log(msg: str) -> None:
    try:
        config.ensure_dirs()
        path = config.within_root(config.logs_dir() / "glue.log")
        stamp = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with _lock, open(path, "a", encoding="utf-8") as fh:
            fh.write(f"{stamp} {msg}\n")
    except Exception:  # never let logging break a fetch
        pass
