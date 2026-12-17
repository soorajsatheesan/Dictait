"""Shared desktop runtime defaults."""
import os
from pathlib import Path

RATE = 16000
MAX_SECONDS = 300


def _env_int(name, default, minimum=0):
    try:
        value = int(os.environ.get(name, ""))
        return max(minimum, value)
    except ValueError:
        return default


IDLE_SECONDS = _env_int("DICTAIT_IDLE_SECONDS", 180, minimum=0)


def data_directory():
    base = os.environ.get("LOCALAPPDATA") if os.name == "nt" else os.environ.get("XDG_DATA_HOME")
    return Path(base or Path.home() / ".local" / "share") / "Dictait"
