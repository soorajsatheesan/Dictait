"""Shared desktop runtime defaults."""
import os
from pathlib import Path

RATE = 16000
MAX_SECONDS = 300
IDLE_SECONDS = 180


def data_directory():
    base = os.environ.get("LOCALAPPDATA") if os.name == "nt" else os.environ.get("XDG_DATA_HOME")
    return Path(base or Path.home() / ".local" / "share") / "Dictait"
