#!/bin/bash
# GNOME shortcut and application launcher share a single resident process.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
CMD="toggle"
if [[ "${1:-}" == --show ]]; then
    CMD="show"
fi
SOCK="${XDG_DATA_HOME:-$HOME/.local/share}/Dictait/control.sock"
PY="$DIR/venv/bin/python3"
[ -x "$PY" ] || PY=python3
# Fast path: bypass Python site initialization when signaling an existing resident instance.
if [[ -S "$SOCK" ]]; then
    FAST_PY="/usr/bin/python3"
    [ -x "$FAST_PY" ] || FAST_PY="$PY"
    if "$FAST_PY" -I -S -B -c 'import _socket,sys;s=_socket.socket(_socket.AF_UNIX,_socket.SOCK_DGRAM);s.sendto(sys.argv[2].encode(),sys.argv[1]);s.close()' "$SOCK" "$CMD" 2>/dev/null; then
        exit 0
    fi
fi
if [[ "$CMD" == show ]]; then
    exec "$PY" -B "$DIR/voice_shortcut.py"
fi
exec "$PY" -B "$DIR/voice_toggle.py"
