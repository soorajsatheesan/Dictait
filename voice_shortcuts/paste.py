"""Linux clipboard providers own the clipboard after the app closes."""
import os
import shutil
import subprocess

_cached_command = None
_checked = False


def _resolve_command():
    global _cached_command, _checked
    if _checked:
        return _cached_command
    _checked = True
    candidates = [["wl-copy"]] if os.getenv("WAYLAND_DISPLAY") or os.getenv("XDG_SESSION_TYPE") == "wayland" else [
        ["xclip", "-selection", "clipboard"], ["xsel", "--clipboard", "--input"]]
    for command in candidates:
        binary = shutil.which(command[0])
        if binary:
            _cached_command = [binary, *command[1:]]
            return _cached_command
    return None


def copy_to_clipboard(text):
    if not text:
        return False
    command = _resolve_command()
    if not command:
        return False
    try:
        subprocess.run(command, input=text.encode("utf-8"), check=True, timeout=2,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return True
    except (OSError, subprocess.SubprocessError):
        return False
