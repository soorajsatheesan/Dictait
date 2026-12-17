#!/bin/bash
# Install a launcher and register the shortcut immediately and at login.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
AUTOSTART="$HOME/.config/autostart"
APPS="$HOME/.local/share/applications"
mkdir -p "$AUTOSTART" "$APPS"
chmod +x "$DIR/register-shortcut.sh" "$DIR/run_super_i.sh"
python3 - "$DIR" "$AUTOSTART/voice-shortcuts.desktop" "$APPS/dictait.desktop" <<'PY'
from pathlib import Path
import sys

root, login, desktop = map(Path, sys.argv[1:])

def command(script):
    path = str(root / script).replace("%", "%%")
    for special in ('\\', '"', '$', chr(96)):
        path = path.replace(special, '\\' + special)
    return '"' + path.replace('\\', '\\\\') + '"'

desktop.write_text((root / 'voice-shortcuts.desktop').read_text().replace('Exec=dictait', 'Exec=' + command('run_super_i.sh')))
login.write_text('[Desktop Entry]\nType=Application\nName=Dictait shortcut\nExec=' + command('register-shortcut.sh') + '\nNoDisplay=true\nX-GNOME-Autostart-enabled=true\n')
PY
"$DIR/register-shortcut.sh"
echo "Open Dictait from your application menu to choose a speech model."
