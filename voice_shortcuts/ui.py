"""Dictait desktop. All Tk operations run on the UI thread."""
import os
import queue
import threading
import tkinter as tk
from tkinter import ttk

from .audio import Recording
from .config import IDLE_SECONDS
from .paste import copy_to_clipboard
from .platforms import HOTKEY, WINDOWS, WindowsKeys, foreground_title, observe_paste
from .studio import Studio, SECTIONS, project_rules
from .stt import MODELS, SpeechEngine, import_faster_whisper


class EventQueue:
    """Thread-safe queue with an optional POSIX wakeup pipe for zero-polling Tk loops."""
    def __init__(self, notify=False):
        self._q = queue.SimpleQueue()
        self.read_fd = None
        self._write_fd = None
        if notify and os.name != "nt":
            try:
                r, w = os.pipe()
                os.set_blocking(r, False)
                os.set_blocking(w, False)
                self.read_fd, self._write_fd = r, w
            except OSError:
                self.read_fd = self._write_fd = None

    def put(self, item):
        self._q.put(item)
        fd = self._write_fd
        if fd is not None:
            try:
                os.write(fd, b"\x01")
            except OSError:
                pass

    def get_nowait(self):
        return self._q.get_nowait()

    def empty(self):
        return self._q.empty()

    def drain_signal(self):
        fd = self.read_fd
        if fd is None:
            return
        while True:
            try:
                if not os.read(fd, 4096):
                    break
            except OSError:
                break

    def close(self):
        for attr in ("read_fd", "_write_fd"):
            fd = getattr(self, attr)
            if fd is not None:
                setattr(self, attr, None)
                try:
                    os.close(fd)
                except OSError:
                    pass


def editor(parent, height=6):
    widget = tk.Text(parent, wrap="word", height=height, width=42, undo=True, font=("TkDefaultFont", 11),
                     padx=12, pady=10, relief="solid", bd=1, highlightthickness=0)
    widget.pack(fill="both", expand=True, pady=6)
    return widget


def read(widget):
    return widget.get("1.0", "end-1c")


def write(widget, value):
    widget.delete("1.0", "end")
    widget.insert("1.0", value)
    widget.edit_reset()


def label(parent, text):
    ttk.Label(parent, text=text, wraplength=635, justify="left").pack(anchor="w", pady=5)


def row(parent):
    bar = ttk.Frame(parent)
    bar.pack(fill="x", pady=5)
    return bar


def button(parent, title, command):
    b = ttk.Button(parent, text=title, command=command)
    b.pack(side="left", padx=(0, 6))
    return b


class App:
    def __init__(self, root, instance=None, directory=None, smoke=False):
        self.root, self.instance = root, instance
        self.engine = SpeechEngine(directory)
        self.studio = Studio(self.engine.directory)
        self.events = EventQueue(notify=not WINDOWS)
        self.state = "setup"
        self.recording = self.keys = self.overlay = None
        self.cancel_watch = threading.Event()
        self.idle_timer = None
        self._poll_timer = None
        self._use_filehandlers = False
        self._closed = False
        self.pending_start = False
        self.last = self.original = self.context = ""
        self.dropped = False
        root.title("Dictait")
        root.geometry("750x665")
        root.minsize(690, 595)
        root.protocol("WM_DELETE_WINDOW", self.close)
        style = ttk.Style(root)
        style.theme_use("clam")
        style.configure("TNotebook.Tab", padding=(11, 8))
        style.configure("TButton", padding=(8, 6))
        style.configure("Primary.TButton", background="#214c40", foreground="white", padding=(14, 10))
        style.map("Primary.TButton", background=[("active", "#356956"), ("disabled", "#777")])
        body = ttk.Frame(root, padding=18)
        body.pack(fill="both", expand=True)
        top = row(body)
        ttk.Label(top, text="Dictait", font=("TkDefaultFont", 21, "bold")).pack(side="left")
        self.record = ttk.Button(top, style="Primary.TButton", text="Start · " + HOTKEY, command=self.toggle, state="disabled")
        self.record.pack(side="right")
        self.status = tk.StringVar(value="Select a model in Setup to begin.")
        ttk.Label(body, textvariable=self.status, wraplength=640).pack(anchor="w", pady=5)
        self.live = tk.StringVar()
        ttk.Label(body, textvariable=self.live, foreground="#215e52", wraplength=630).pack(anchor="w", pady=3)
        self.tabs = ttk.Notebook(body)
        self.tabs.pack(fill="both", expand=True)
        self.pages = {}
        for title in ("Dictation", "Studio", "Vocabulary", "Projects", "Snippets", "Setup"):
            page = ttk.Frame(self.tabs, padding=14)
            self.pages[title] = page
            self.tabs.add(page, text=title)
        self.setup_page()
        self.dictation_page()
        self.studio_page()
        self.rules = {}
        for title, key, hint in (
            ("Vocabulary", "vocabulary", "One spelling per line. Separate variants with |. Example: Suraj | Soorajj => Sooraj"),
            ("Projects", "projects", "One rule per line. Example: Atlas => user profile => UserProfile. Auto matches the focused window title at recording start. Set a project below for editors that hide their title."),
            ("Snippets", "snippets", "Example: signature => Best regards,\\nYour name. Use {{date}} or {{time}}. Say “signature” alone or “insert signature” in a sentence.")
        ):
            page = self.pages[title]
            label(page, hint)
            if key == "projects":
                bar = row(page)
                ttk.Label(bar, text="Project (blank for Auto)  ").pack(side="left")
                self.project = tk.StringVar(value=self.studio.data["project"])
                ttk.Entry(bar, textvariable=self.project, width=22).pack(side="left", padx=4)
                button(bar, "Import names…", self.scan)
            widget = self.rules[key] = editor(page)
            write(widget, self.studio.data[key])
            button(row(page), "Save " + title.lower(), lambda k=key: self.save_rules(k))
        root.bind("<Control-Key-7>", lambda _: self.tabs.select(self.pages["Studio"]))
        if WINDOWS and not smoke:
            self.keys = WindowsKeys(self.events, on_toggle=self.engine.warm_async)
        if not WINDOWS and self.events.read_fd is not None and hasattr(root, "createfilehandler"):
            try:
                root.createfilehandler(self.events.read_fd, tk.READABLE, self._on_event_fd)
                if self.instance is not None:
                    root.createfilehandler(self.instance.sock, tk.READABLE, self._on_socket_fd)
                self._use_filehandlers = True
            except (tk.TclError, OSError, AttributeError):
                self._use_filehandlers = False
        if not self._use_filehandlers:
            self._schedule_poll()
        if self.engine.is_downloaded(self.name()) and not smoke:
            self.setup(False)
        else:
            self.tabs.select(self.pages["Setup"])

    def setup_page(self):
        page = self.pages["Setup"]
        label(page, "Parakeet streams English while you speak. Whisper transcribes after you stop. Models download once from Hugging Face, then work offline on this computer.")
        name = self.engine.saved_model()
        if not (self.engine.directory / "settings.json").exists():
            import os
            previous = os.getenv("VOICE_WHISPER_MODEL", "medium")
            name = previous if not WINDOWS and previous in MODELS and self.engine.is_downloaded(previous) else "parakeet"
        self.picker = ttk.Combobox(page, state="readonly", values=list(MODELS.values()))
        self.picker.set(MODELS[name])
        self.picker.bind("<<ComboboxSelected>>", lambda _: self.transition("setup", "Load the selected model to start."))
        self.picker.pack(fill="x", pady=6)
        self.load = button(row(page), "Download or load model", self.setup)
        self.options = {}
        for key, title in (("phonetic", "Match close pronunciations of saved names"),
                           ("developer", "Developer mode · format complete spoken commands"),
                           ("learning", "Suggest repeated spelling corrections")):
            flag = self.options[key] = tk.BooleanVar(value=self.studio.data[key])
            ttk.Checkbutton(page, text=title, variable=flag, command=lambda k=key: self.option(k)).pack(anchor="w", pady=3)
        label(page, "Try “function named get user details”, “file name app coordinator dot swift” or “margin sixteen pixels”. Dictait only types commands.")
        label(page, "Learning checks the focused editable field after copying, then checks again 10 seconds later. It keeps changed word pairs locally. Turning it off clears pending pairs. You can also review edits in Dictation.")
        button(row(page), "Updates on GitHub", self._open_updates)

    @staticmethod
    def _open_updates():
        import webbrowser
        webbrowser.open("https://github.com/soorajsatheesan/Dictait/releases/latest")

    def dictation_page(self):
        page = self.pages["Dictation"]
        label(page, "Press " + HOTKEY + " twice to record and stop. Paste with Ctrl+V. Audio stays in memory for up to five minutes per take. Edit a spelling here and choose Review edit to teach Dictait.")
        self.result = editor(page)
        bar = row(page)
        button(bar, "Copy text", lambda: self.copy(read(self.result)))
        button(bar, "Copy original", lambda: self.copy(self.original))
        button(bar, "Review edit", self.review)
        label(page, "Spelling suggestions · review after two matching edits")
        self.suggestions = ttk.Combobox(page, state="readonly")
        self.suggestions.pack(fill="x", pady=4)
        bar = row(page)
        button(bar, "Add to vocabulary", lambda: self.resolve(True))
        button(bar, "Dismiss", lambda: self.resolve(False))
        self.refresh()

    def studio_page(self):
        page = self.pages["Studio"]
        label(page, "Choose a section, then start capture. Each recording appends a paragraph here instead of copying. Stop capture to edit. Saved sections stay on this computer.")
        bar = row(page)
        self.section = ttk.Combobox(bar, values=SECTIONS, state="readonly", width=16)
        self.section.current(0)
        self.section.pack(side="left", padx=(0, 8))
        self.current = SECTIONS[0]
        self.section.bind("<<ComboboxSelected>>", self.switch)
        self.capture_button = button(bar, "Capture to Draft", self.capture)
        self.block = editor(page)
        write(self.block, self.studio.data["blocks"].get(self.current, ""))
        bar = row(page)
        button(bar, "Save edits", self.save_block)
        button(bar, "Copy section", lambda: self.copy(read(self.block)))
        button(bar, "Preview prompt", self.preview)
        button(bar, "Copy full prompt", self.copy_prompt)
        label(page, "Full prompt combines nonempty sections from Context through Output. Draft remains separate.")

    def save(self, **changes):
        try:
            self.studio.save(**changes)
        except (ValueError, OSError) as exc:
            self.status.set(str(exc))
            return False
        self.status.set("Saved locally.")
        return True

    def option(self, key):
        if not self.save(**{key: self.options[key].get()}):
            self.options[key].set(self.studio.data[key])
        self.cancel_watch.set()
        self.refresh()

    def save_rules(self, key):
        changes = {key: read(self.rules[key])}
        if key == "projects":
            changes["project"] = self.project.get().strip()
        return self.save(**changes)

    def scan(self):
        from tkinter import filedialog
        path = filedialog.askdirectory(title="Read source names locally for review")
        if not path:
            return
        self.status.set("Scanning project names locally…")
        def work():
            try:
                self.events.put(("rules", project_rules(path)))
            except OSError:
                self.events.put(("rules", ""))
        threading.Thread(target=work, daemon=True).start()

    def refresh(self):
        items = [pair for pair, n in self.studio.data["corrections"].items() if n >= 2]
        self.suggestions.config(values=items)
        self.suggestions.set(items[0] if items else "")

    def learn(self, old, new):
        try:
            pair = self.studio.learn(old, new)
        except OSError as exc:
            self.status.set(str(exc))
            return
        if pair:
            self.refresh()
            self.status.set("New spelling suggestion in Dictation: " + pair)

    def review(self):
        if not self.studio.data["learning"]:
            self.status.set("Enable correction suggestions in Setup first.")
        elif self.last and read(self.result) != self.last:
            self.cancel_watch.set()
            self.status.set("Reviewed this take. One changed name per edit, twice, creates a suggestion.")
            self.learn(self.last, read(self.result))
            self.last = ""
        else:
            self.status.set("Edit a name in a new dictation before reviewing.")

    def resolve(self, approve):
        pair = self.suggestions.get()
        if not pair:
            return
        counts = self.studio.data["corrections"].copy()
        counts.pop(pair, None)
        changes = dict(corrections=counts)
        if approve:
            widget = self.rules["vocabulary"]
            if read(widget) != self.studio.data["vocabulary"]:
                self.status.set("Save your vocabulary edits first.")
                return
            changes["vocabulary"] = (pair + "\n" + read(widget)).strip()
        if self.save(**changes):
            if approve:
                write(widget, changes["vocabulary"])
            self.refresh()

    def save_block(self):
        value = read(self.block)
        if value == self.studio.data["blocks"].get(self.current, ""):
            return True
        try:
            self.studio.store(self.current, value)
            self.status.set("Saved " + self.current)
            return True
        except (OSError, ValueError) as exc:
            self.status.set(str(exc))
            return False

    def switch(self, _event):
        if not self.save_block():
            self.section.set(self.current)
            return
        self.current = self.section.get()
        write(self.block, self.studio.data["blocks"].get(self.current, ""))
        self.capture_button.config(text="Capture to " + self.current)

    def capture(self):
        if self.state in ("recording", "processing") or not self.save_block():
            return
        active = not self.studio.capture
        self.studio.capture = self.current if active else ""
        self.block.config(state="disabled" if active else "normal")
        self.section.config(state="disabled" if active else "readonly")
        self.capture_button.config(text="Stop capture" if active else "Capture to " + self.current)
        self.status.set("Capturing to " + self.current if active else "Normal dictation restored.")

    def preview(self):
        if self.save_block():
            window = tk.Toplevel(self.root)
            window.title("Prompt preview")
            text = editor(window, 18)
            write(text, self.studio.prompt())
            text.config(state="disabled")
            button(row(window), "Copy prompt", lambda: self.copy(read(text)))

    def copy_prompt(self):
        if self.save_block():
            self.copy(self.studio.prompt())

    def copy(self, value):
        if not value.strip():
            self.status.set("Nothing to copy yet.")
            return False
        try:
            if WINDOWS or not copy_to_clipboard(value):
                self.root.clipboard_clear()
                self.root.clipboard_append(value)
            self.status.set("Copied. Press Ctrl+V to paste.")
            return True
        except tk.TclError:
            self.status.set("Clipboard unavailable. Select and copy the text manually.")
            return False

    def name(self):
        return next(k for k, title in MODELS.items() if title == self.picker.get())

    def idle(self):
        self.idle_timer = None
        if self.state == "ready":
            self.engine.unload()

    def transition(self, state, message):
        if self.idle_timer is not None:
            self.root.after_cancel(self.idle_timer)
            self.idle_timer = None
        if state == "ready" and IDLE_SECONDS > 0:
            self.idle_timer = self.root.after(IDLE_SECONDS * 1000, self.idle)
        self.state = state
        busy = state in ("recording", "processing", "loading")
        self.load.config(state="disabled" if busy else "normal")
        self.picker.config(state="disabled" if busy else "readonly")
        self.capture_button.config(state="disabled" if busy else "normal")
        self.record.config(state="normal" if state in ("ready", "recording") else "disabled",
                           text=("Stop" if state == "recording" else "Start") + " · " + HOTKEY)
        self.status.set(message)
        if not self._use_filehandlers and busy and self._poll_timer is not None:
            self.root.after_cancel(self._poll_timer)
            self._poll_timer = None
            self._schedule_poll()

    def setup(self, allow_download=True):
        if self.state not in ("ready", "setup"):
            return
        name = self.name()
        self.transition("loading", "Preparing local speech model…" if not allow_download else "Downloading or loading model…")
        def work():
            try:
                self.engine.prepare(name, allow_download)
                self.events.put(("ready", None))
            except Exception as exc:
                self.events.put(("setup_error", type(exc).__name__ + ". Check disk space and network, then retry."))
        threading.Thread(target=work, daemon=True).start()

    def toggle(self):
        if self.state == "loading":
            self.pending_start = not self.pending_start
            self.status.set("Will record when ready." if self.pending_start else "Recording cancelled.")
        elif self.state == "setup":
            self.root.deiconify()
            self.tabs.select(self.pages["Setup"])
        elif self.state == "recording":
            self.transition("processing", "Finishing locally…")
            try:
                self.recording.stop()
            except Exception:
                self.dropped = True
        elif self.state == "ready":
            self.cancel_watch.set()
            self.dropped = False
            self.live.set("")
            self.context = ""
            recording = self.recording = Recording(self.engine, self.events)
            self.transition("recording", "Listening · " + (self.studio.capture or "clipboard"))
            try:
                recording.start()
            except Exception:
                self.recording = None
                self.transition("ready", "Microphone unavailable. Check permissions and the default input device.")
                return
            if self.studio.data["projects"] and not self.studio.data["project"]:
                def fetch_context(rec=recording):
                    title = foreground_title()
                    rec.context = title
                    self.events.put(("context", (rec, title)))
                threading.Thread(target=fetch_context, daemon=True).start()
            if self.root.state() != "normal" or not self.root.focus_displayof():
                if self.overlay is None:
                    self.overlay = tk.Toplevel(self.root)
                    self.overlay.overrideredirect(True)
                    self.overlay.attributes("-topmost", True)
                    self.overlay.geometry("+40+40")
                    ttk.Label(self.overlay, textvariable=self.status, padding=10).pack(fill="x")
                    ttk.Label(self.overlay, textvariable=self.live, wraplength=420, padding=10).pack(fill="x")
                else:
                    self.overlay.deiconify()
                    self.overlay.lift()

    def finish(self, recording, raw):
        if recording is not self.recording:
            return
        if not recording.ended:
            try:
                recording.stop()
            except Exception:
                pass
        self.recording = None
        if self.overlay is not None:
            self.overlay.withdraw()
        self.live.set("")
        self.transition("ready", "Transcription failed. Try again." if raw is None else "No speech detected.")
        if not raw:
            return
        self.original = raw
        context = self.context or getattr(recording, "context", "")
        result = self.studio.render(raw, context)
        self.last = result
        write(self.result, result)
        if self.studio.capture:
            try:
                self.studio.append(result)
                self.block.config(state="normal")
                write(self.block, self.studio.data["blocks"][self.current])
                self.block.see("end")
                self.block.config(state="disabled")
                self.status.set("Added to " + self.current + " · capture remains on.")
            except (OSError, ValueError):
                self.status.set("Couldn’t save. Recover the text from Dictation.")
        elif self.copy(result) and self.studio.data["learning"] and len(result) <= 500:
            self.cancel_watch = threading.Event()
            threading.Thread(target=observe_paste, args=(result, self.cancel_watch, self.events), daemon=True).start()
        if self.dropped:
            self.status.set(self.status.get() + " Audio interrupted. Check for missing words.")

    def _schedule_poll(self):
        if self._closed or self._use_filehandlers:
            return
        delay = 16 if self.state in ("recording", "processing", "loading") else 40
        self._poll_timer = self.root.after(delay, self.poll)

    def _on_event_fd(self, _fd, _mask):
        self.events.drain_signal()
        self._drain_events()

    def _on_socket_fd(self, _fd, _mask):
        self._drain_socket()
        self._drain_events()

    def _drain_socket(self):
        if not self.instance or self._closed:
            return
        while True:
            command = self.instance.receive()
            if not command:
                break
            if command == b"toggle":
                if self.state == "ready":
                    self.engine.warm_async()
                self.toggle()
            elif command == b"show":
                self.root.deiconify()
                self.root.lift()

    def _drain_events(self):
        while not self._closed:
            try:
                event, value = self.events.get_nowait()
            except queue.Empty:
                break
            if event == "toggle":
                self.toggle()
            elif event == "shortcut_error":
                self.record.config(text="Start dictation")
                self.status.set("Shortcut unavailable. Use the app button.")
            elif event == "ready":
                self.transition("ready", "Ready · " + self.engine.model_name + " · " + HOTKEY)
                self.tabs.select(self.pages["Dictation"])
                if self.pending_start:
                    self.pending_start = False
                    self.toggle()
            elif event == "setup_error":
                self.pending_start = False
                self.transition("setup", "Couldn’t load model. " + value)
                self.root.deiconify()
                self.tabs.select(self.pages["Setup"])
            elif event == "context" and value[0] is self.recording:
                self.context = value[1]
            elif event == "preview" and value[0] is self.recording:
                self.live.set(value[1][-135:])
            elif event == "limit" and value is self.recording and self.state == "recording":
                self.toggle()
            elif event == "audio_warning" and value is self.recording:
                self.dropped = True
            elif event == "result":
                self.finish(*value)
            elif event == "edit" and not value[0].is_set():
                if value[1] != value[2]:
                    self.learn(value[1], value[2])
                    self.last = ""
            elif event == "rules":
                box = self.rules["projects"]
                box.insert("end", ("\n" if read(box) else "") + value)
                self.status.set("Review and save the imported rules." if value else "No matching project names.")

    def poll(self):
        self._poll_timer = None
        if self._closed:
            return
        try:
            self._drain_socket()
            self._drain_events()
        finally:
            self._schedule_poll()

    def close(self):
        if self.state in ("recording", "processing"):
            from tkinter import messagebox
            if not messagebox.askyesno("Dictait", "Discard the current recording and exit?"):
                return
        if not self.save_block():
            return
        if any(read(box) != self.studio.data[key] for key, box in self.rules.items()) or self.project.get() != self.studio.data["project"]:
            from tkinter import messagebox
            if not messagebox.askyesno("Dictait", "Discard unsaved rule changes?"):
                return
        self._closed = True
        self.cancel_watch.set()
        if self.idle_timer is not None:
            try:
                self.root.after_cancel(self.idle_timer)
            except tk.TclError:
                pass
            self.idle_timer = None
        if self._poll_timer is not None:
            try:
                self.root.after_cancel(self._poll_timer)
            except tk.TclError:
                pass
            self._poll_timer = None
        if self._use_filehandlers and hasattr(self.root, "deletefilehandler"):
            for handle in (self.events.read_fd, self.instance.sock if self.instance else None):
                if handle is not None:
                    try:
                        self.root.deletefilehandler(handle)
                    except (tk.TclError, OSError):
                        pass
        self.events.close()
        if self.keys:
            self.keys.close()
        if self.recording:
            self.recording.stop()
        if self.overlay is not None:
            try:
                self.overlay.destroy()
            except tk.TclError:
                pass
            self.overlay = None
        self.root.destroy()


def run(instance=None, toggle=False, smoke=False):
    import tempfile
    root = tk.Tk()
    if smoke:
        import traceback
        try:
            import sounddevice
            fw = import_faster_whisper()
            _ = fw.WhisperModel
            import onnxruntime
            _ = onnxruntime.InferenceSession
            import transcribe_cpp
            import numpy
            import soxr
            if WINDOWS:
                import uiautomation
            root.withdraw()
            with tempfile.TemporaryDirectory() as folder:
                app = App(root, directory=folder, smoke=True)
                root.update()
                app.capture()
                if app.studio.capture != "Draft":
                    raise AssertionError("Studio capture did not activate Draft")
                app.capture()
                app.close()
            return
        except Exception:
            log = os.environ.get("DICTAIT_SMOKE_LOG")
            if log:
                with open(log, "w", encoding="utf-8") as out:
                    traceback.print_exc(file=out)
            raise
    try:
        app = App(root, instance)
    except (OSError, ValueError) as exc:
        from tkinter import messagebox
        messagebox.showerror("Dictait", "Could not read local settings. " + str(exc))
        root.destroy()
        return
    if toggle and app.state == "loading":
        root.withdraw()
        app.pending_start = True
    root.mainloop()
