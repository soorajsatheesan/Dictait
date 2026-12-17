#!/bin/bash
# Register only our own GNOME binding. Preserve unrelated custom shortcuts.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
if ! command -v gsettings >/dev/null || ! gsettings list-schemas | grep -qx org.gnome.settings-daemon.plugins.media-keys; then
    echo "Set Super+I to $DIR/run_super_i.sh in your desktop shortcut settings."
    exit 0
fi
python3 - "$DIR/run_super_i.sh" <<'PY'
import ast
import shlex
import subprocess
import sys

schema = "org.gnome.settings-daemon.plugins.media-keys"
key = "custom-keybindings"
def settings(*args):
    return subprocess.check_output(["gsettings", *args], text=True).strip()

current = settings("get", schema, key)
bindings = ast.literal_eval(current.replace("@as ", "", 1))
base = "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/"
path = base + "dictait/"
old = base + "custom99/"
custom = schema + ".custom-keybinding:"
if old in bindings and settings("get", custom + old, "command").strip("'") == sys.argv[1]:
    path = old
for prop, value in (("name","Dictait"), ("command",shlex.quote(sys.argv[1])), ("binding","<Super>i")):
    settings("set", custom + path, prop, repr(value))
if path not in bindings:
    settings("set", schema, key, repr(bindings + [path]))
PY
