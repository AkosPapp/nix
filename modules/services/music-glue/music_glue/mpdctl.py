"""Thin, best-effort mpc wrappers (MPD update after fetch; volume/seek helpers)."""
from __future__ import annotations

import shutil
import subprocess

from . import logger as lg


def _mpc() -> list[str] | None:
    exe = shutil.which("mpc")
    return [exe] if exe else None


def update_wait() -> bool:
    """Run `mpc update --wait`; True on success. Tolerates MPD being down."""
    cmd = _mpc()
    if not cmd:
        return False
    try:
        proc = subprocess.run(cmd + ["update", "--wait"],
                              capture_output=True, text=True, timeout=300)
        ok = proc.returncode == 0
        if not ok:
            lg.log(f"mpc update failed: {proc.stderr.strip()[-200:]}")
        return ok
    except Exception as e:  # MPD down / timeout — fetch still succeeded
        lg.log(f"mpc update error: {e}")
        return False


def _mpc_arg(*args: str) -> dict:
    cmd = _mpc()
    if not cmd:
        return {"ok": False, "error": "mpc not found on PATH"}
    try:
        proc = subprocess.run(cmd + list(args), capture_output=True, text=True, timeout=10)
    except Exception as e:
        return {"ok": False, "error": str(e)}
    if proc.returncode != 0:
        return {"ok": False, "error": (proc.stderr or proc.stdout).strip()[-200:]}
    return {"ok": True, "output": proc.stdout.strip()}


def volume(value: int | None = None) -> dict:
    """Get volume (no arg) or set it to value (0-100)."""
    if value is None:
        return _mpc_arg("volume")
    v = max(0, min(int(value), 100))
    return _mpc_arg("volume", str(v))


def seek(seconds: int) -> dict:
    """Seek within the current song to absolute seconds."""
    return _mpc_arg("seek", str(int(seconds)))
