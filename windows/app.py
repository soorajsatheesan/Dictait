"""Windows launcher for the shared Dictait desktop."""
import ctypes
from ctypes import wintypes
import sys

from voice_shortcuts.ui import App, run


def main():
    if sys.platform != "win32":
        raise SystemExit("Use voice_shortcut.py on Linux.")
    if "--self-test" in sys.argv:
        return run(smoke=True)
    kernel = ctypes.windll.kernel32
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel.CreateMutexW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR]
    kernel.CreateMutexW.restype = wintypes.HANDLE
    mutex = kernel.CreateMutexW(None, False, "Local\\DictaitWindows")
    if not mutex:
        raise SystemExit("Could not create the Dictait instance lock.")
    if kernel.GetLastError() == 183:
        kernel.CloseHandle(mutex)
        return
    try:
        run()
    finally:
        kernel.CloseHandle(mutex)


if __name__ == "__main__":
    main()
