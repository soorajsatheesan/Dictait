"""Linux clipboard providers own the clipboard after the app closes."""
import os
import subprocess


def copy_to_clipboard(text):
    if not text:
        return False
    commands = [["wl-copy"]] if os.getenv("WAYLAND_DISPLAY") or os.getenv("XDG_SESSION_TYPE") == "wayland" else [
        ["xclip", "-selection", "clipboard"], ["xsel", "--clipboard", "--input"]]
    for command in commands:
        try:
            subprocess.run(command, input=text.encode("utf-8"), check=True, timeout=2,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return True
        except (OSError, subprocess.SubprocessError):
            continue
    return False
