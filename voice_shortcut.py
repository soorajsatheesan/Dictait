#!/usr/bin/env python3
"""Open the resident Linux app, or toggle it from a desktop shortcut."""
import sys
from voice_shortcuts.config import data_directory
from voice_shortcuts.platforms import LinuxInstance


def main(toggle=False):
    instance = LinuxInstance(data_directory(), b"toggle" if toggle else b"show")
    if not instance.owner:
        return
    try:
        from voice_shortcuts.ui import run
        run(instance, toggle)
    finally:
        instance.close()


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        from voice_shortcuts.ui import run
        run(smoke=True)
    else:
        main("--toggle" in sys.argv)
