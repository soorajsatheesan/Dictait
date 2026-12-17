"""Desktop integration. Accessibility probes are opt-in and never inspect password fields."""
import ctypes
import os
from pathlib import Path
import socket
import subprocess
import sys
import threading

WINDOWS = sys.platform == "win32"
HOTKEY = "Ctrl+Alt+Space" if WINDOWS else "Super+I"


class WindowsKeys:
    """Keep WM_HOTKEY off Tk's message pump so it cannot swallow shortcuts."""
    def __init__(self, events):
        self.thread_id = None
        self.ready = threading.Event()

        def listen():
            from ctypes import wintypes
            user = ctypes.windll.user32
            self.thread_id = ctypes.windll.kernel32.GetCurrentThreadId()
            msg = wintypes.MSG()
            user.PeekMessageW(ctypes.byref(msg), None, 0, 0, 0)
            if not user.RegisterHotKey(None, 1, 0x4003, 0x20):
                events.put(("shortcut_error", None))
                self.ready.set()
                return
            self.ready.set()
            try:
                while user.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
                    if msg.message == 0x0312 and msg.wParam == 1:
                        events.put(("toggle", None))
            finally:
                user.UnregisterHotKey(None, 1)

        self.thread = threading.Thread(target=listen, daemon=True)
        self.thread.start()

    def close(self):
        self.ready.wait(1)
        if self.thread.is_alive() and self.thread_id:
            ctypes.windll.user32.PostThreadMessageW(self.thread_id, 0x0012, 0, 0)
            self.thread.join(1)


class LinuxInstance:
    """A per-user lock and datagram socket. Never signal a PID from a project file."""
    def __init__(self, directory, command):
        import fcntl
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.lock = (directory / "instance.lock").open("a")
        self.path = directory / "control.sock"
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        try:
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            import time
            for _ in range(25):
                try:
                    self.sock.sendto(command, str(self.path))
                    break
                except (FileNotFoundError, ConnectionRefusedError):
                    time.sleep(0.04)
            else:
                raise RuntimeError("Dictait is already running but cannot receive the shortcut.")
            self.sock.close()
            self.lock.close()
            self.owner = False
            return
        self.owner = True
        self.path.unlink(missing_ok=True)
        self.sock.bind(str(self.path))
        self.path.chmod(0o600)
        self.sock.setblocking(False)

    def receive(self):
        try:
            return self.sock.recv(32)
        except BlockingIOError:
            return None

    def close(self):
        if self.owner:
            self.sock.close()
            self.path.unlink(missing_ok=True)
            self.lock.close()
            self.owner = False


def foreground_title():
    if WINDOWS:
        user = ctypes.windll.user32
        user.GetForegroundWindow.restype = ctypes.c_void_p
        buf = ctypes.create_unicode_buffer(512)
        user.GetWindowTextW(ctypes.c_void_p(user.GetForegroundWindow()), buf, len(buf))
        return buf.value
    try:
        name = subprocess.check_output(["xdotool", "getactivewindow", "getwindowname"],
                                       stderr=subprocess.DEVNULL, timeout=.4, text=True).strip()
        if name:
            return name
    except (OSError, subprocess.SubprocessError, UnicodeError):
        pass
    return (linux_probe("title") or [""])[0]


def linux_probe(mode, start=0, size=0):
    # Use the distro's AT-SPI bindings even from an isolated speech venv.
    import json
    try:
        data = subprocess.check_output(
            ["/usr/bin/python3", "-I", str(Path(__file__).with_name("atspi.py")), mode, str(start), str(size)],
            stderr=subprocess.DEVNULL, timeout=1.5, text=True)
        return json.loads(data)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def field(start, size):
    """Return an opaque field ID, start, character count and only the requested slice."""
    if not WINDOWS:
        return linux_probe("field", start, size)
    import uiautomation as auto
    with auto.UIAutomationInitializerInThread():
        control = auto.GetFocusedControl()
        if not control or control.IsPassword or control.ProcessId == os.getpid():
            return None
        pattern = control.GetValuePattern()
        if not pattern or pattern.IsReadOnly:
            return None
        value = pattern.Value
        if len(value) > 100000:
            return None
        identity = (control.ProcessId, tuple(control.GetRuntimeId()))
        return identity, start, len(value), value[start:start+size] if start >= 0 else value


def observe_paste(expected, cancel, events):
    """Look only for the delivered words, then check the same control for one edit."""
    try:
        for _ in range(5):
            if cancel.wait(1):
                return
            snapshot = field(-1, len(expected))
            if not snapshot:
                continue
            identifier, start, count, value = snapshot
            if start < 0:
                if value.count(expected) != 1:
                    continue
                start = value.index(expected)
                value = value[start:start+len(expected)]
            if value == expected:
                break
        else:
            return
        if cancel.wait(10):
            return
        updated = field(start, len(expected) + 32)
        if not updated or updated[0] != identifier or abs(updated[2] - count) > 32:
            return
        size = len(expected) + updated[2] - count
        if size > 0 and not cancel.is_set():
            events.put(("edit", (cancel, expected, updated[3][:size])))
    except Exception:
        # Unsupported controls, disabled accessibility or a closed app: manual review remains available.
        return
