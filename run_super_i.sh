#!/bin/bash
# GNOME shortcut and application launcher share a single resident process.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
PY="$DIR/venv/bin/python3"
[ -x "$PY" ] || PY=python3
if [[ "$1" == --show ]]; then
    exec "$PY" "$DIR/voice_shortcut.py"
fi
exec "$PY" "$DIR/voice_toggle.py"
