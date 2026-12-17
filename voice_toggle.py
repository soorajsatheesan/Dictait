#!/usr/bin/env python3
"""Super+I toggles the single resident Dictait instance."""
import os
import socket

# Fast path: signal an already-running instance without importing Tk or speech modules.
_base = os.environ.get("XDG_DATA_HOME") or os.path.join(os.path.expanduser("~"), ".local", "share")
_sock_path = os.path.join(_base, "Dictait", "control.sock")
if os.path.exists(_sock_path):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as _s:
            _s.sendto(b"toggle", _sock_path)
        raise SystemExit(0)
    except OSError:
        pass

from voice_shortcut import main

if __name__ == "__main__":
    main(toggle=True)
