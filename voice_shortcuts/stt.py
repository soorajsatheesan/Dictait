"""Local model storage and transcription, shared by Windows and Linux."""
import gc
import hashlib
from importlib.util import find_spec
import json
import os
from pathlib import Path
import queue
import sys
import tempfile
import threading
import types
import wave
from .config import MAX_SECONDS, RATE, data_directory

PARAKEET = "parakeet-unified-en-0.6b-Q8_0.gguf"
DIGEST = "4b50b6dd862bf6e346929aaf4f5eaacec003bfa3f56462d6c874b41ef2f38795"
MODELS = {"parakeet": "Parakeet · live English (~731 MB)", "base": "Base · fastest (~150 MB)", "small": "Small · balanced (~500 MB)",
          "medium": "Medium · more accurate (~1.5 GB)"}
_INV_INT16 = 1.0 / 32768.0


def _default_threads():
    override = os.environ.get("DICTAIT_THREADS", "").strip()
    if override.isdigit() and int(override) > 0:
        return min(32, int(override))
    cpus = os.cpu_count() or 4
    # Avoid hyperthread oversubscription on desktop x86_64 while keeping 4 threads on 4-core/M-series CPUs.
    return max(1, min(8, max(4, cpus // 2), cpus))


def _trim_process_memory():
    """Return freed C/C++ heap pages to the OS after unloading a speech model."""
    gc.collect()
    try:
        import ctypes
        if sys.platform.startswith("linux"):
            libc = ctypes.CDLL("libc.so.6")
            if hasattr(libc, "malloc_trim"):
                libc.malloc_trim(0)
        elif sys.platform == "win32":
            kernel = ctypes.windll.kernel32
            kernel.GetCurrentProcess.restype = ctypes.c_void_p
            kernel.SetProcessWorkingSetSize.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_size_t]
            kernel.SetProcessWorkingSetSize(kernel.GetCurrentProcess(), ctypes.c_size_t(-1), ctypes.c_size_t(-1))
    except Exception:
        pass


def _stamp_path(file):
    return file.with_name(file.name + ".verified")


def _is_verified(file, expected=None):
    if expected is None:
        expected = DIGEST
    try:
        st = file.stat()
        stamp = json.loads(_stamp_path(file).read_text(encoding="utf-8"))
        return stamp.get("sha256") == expected and stamp.get("size") == st.st_size and stamp.get("mtime_ns") == st.st_mtime_ns
    except (OSError, ValueError, TypeError, AttributeError):
        return False


def _write_verified(file, digest):
    try:
        st = file.stat()
        tmp = _stamp_path(file).with_suffix(".tmp")
        tmp.write_text(json.dumps({"sha256": digest, "size": st.st_size, "mtime_ns": st.st_mtime_ns}), encoding="utf-8")
        tmp.replace(_stamp_path(file))
    except OSError:
        pass


def import_faster_whisper():
    """Import faster_whisper without requiring PyAV/FFmpeg when omitted from lean bundles."""
    if "faster_whisper" not in sys.modules and "av" not in sys.modules and find_spec("av") is None:
        sys.modules["av"] = types.ModuleType("av")
        import faster_whisper
        import faster_whisper.audio as fw_audio
        import faster_whisper.transcribe as fw_transcribe

        def _decode_pcm_wav(input_file, sampling_rate=RATE, split_stereo=False):
            import numpy as np
            with wave.open(input_file, "rb") as src:
                if src.getsampwidth() != 2 or src.getnchannels() != 1 or src.getframerate() != sampling_rate:
                    raise RuntimeError("Install PyAV (av) to decode non-16kHz mono PCM audio.")
                samples = np.frombuffer(src.readframes(src.getnframes()), dtype="<i2").astype(np.float32)
                samples *= _INV_INT16
                return (samples, samples) if split_stereo else samples

        fw_audio.decode_audio = _decode_pcm_wav
        fw_transcribe.decode_audio = _decode_pcm_wav
        return faster_whisper
    import faster_whisper
    return faster_whisper


class SpeechEngine:
    def __init__(self, directory=None):
        self.directory = Path(directory) if directory else data_directory()
        self.model = None
        self.model_name = None
        self.session = None
        self._lock = threading.Lock()
        self._warm_lock = threading.Lock()
        self._warming = False

    def _custom_parakeet(self):
        custom = os.environ.get("DICTAIT_MODEL", "").strip()
        if custom:
            candidate = Path(custom).expanduser()
            if candidate.is_file():
                return candidate
        return None

    def saved_model(self):
        try:
            name = json.loads((self.directory / "settings.json").read_text()).get("model")
            return name if name in MODELS else "small"
        except (OSError, ValueError, TypeError, AttributeError):
            return "small"

    def model_path(self, name):
        if name not in MODELS:
            raise ValueError("Choose a supported speech model.")
        target = self.directory / "models" / name
        # Previous Linux installations cached Whisper in the Hugging Face hub.
        if os.name != "nt" and name != "parakeet" and not target.exists():
            hub = Path(os.environ.get("HF_HUB_CACHE", Path(os.environ.get("HF_HOME", Path.home() / ".cache/huggingface")) / "hub"))
            repo = hub / ("models--Systran--faster-whisper-" + name)
            try:
                revision = (repo / "refs/main").read_text().strip()
                if len(revision) == 40 and all(c in "0123456789abcdef" for c in revision):
                    snapshot = repo / "snapshots" / revision
                    if all((snapshot / f).is_file() for f in ("model.bin", "config.json", "tokenizer.json")):
                        return snapshot
            except OSError:
                pass
        return target

    def is_downloaded(self, name):
        if name == "parakeet" and self._custom_parakeet() is not None:
            return True
        path = self.model_path(name)
        if name == "parakeet":
            return (path / PARAKEET).is_file()
        return all((path / filename).is_file() for filename in ("model.bin", "config.json", "tokenizer.json"))

    def warm_async(self):
        """Pre-warm an unloaded model on a background thread (e.g. immediately on hotkey press)."""
        name = self.model_name
        if not name or self.model is not None:
            return
        with self._warm_lock:
            if self._warming or self.model is not None:
                return
            self._warming = True

        def work():
            try:
                with self._lock:
                    if self.model is None and self.model_name == name:
                        self._prepare_locked(name, allow_download=False)
            except Exception:
                pass
            finally:
                with self._warm_lock:
                    self._warming = False

        threading.Thread(target=work, daemon=True).start()

    def prepare(self, name, allow_download=False):
        with self._lock:
            self._prepare_locked(name, allow_download=allow_download)

    def _prepare_locked(self, name, allow_download=False):
        if self.model is not None and self.model_name == name:
            return
        # A cached model is always opened by path, preventing a hidden network request offline.
        path = self.model_path(name)
        if not self.is_downloaded(name) and not allow_download:
            raise FileNotFoundError("Download a voice model in setup first.")
        old_session, old_model = self.session, self.model
        session = None
        if name == "parakeet":
            from transcribe_cpp import Model, set_log_callback
            set_log_callback(None)
            custom = self._custom_parakeet()
            if custom is not None:
                file = custom
            else:
                file = path / PARAKEET
                verified = file.is_file() and _is_verified(file)
                if not verified:
                    if not file.is_file() or checksum(file) != DIGEST:
                        if not allow_download:
                            raise ValueError("Please download Parakeet again.")
                        from huggingface_hub import hf_hub_download
                        hf_hub_download("handy-computer/parakeet-unified-en-0.6b-gguf", PARAKEET,
                                        local_dir=str(path), force_download=file.exists())
                        if checksum(file) != DIGEST:
                            raise ValueError("Parakeet download did not match its checksum.")
                    _write_verified(file, DIGEST)
            model = Model(str(file))
            session = model.session(n_threads=_default_threads())
        else:
            if not self.is_downloaded(name):
                import_faster_whisper()
                from faster_whisper.utils import download_model
                download_model(name, output_dir=str(path))
            WhisperModel = import_faster_whisper().WhisperModel
            kwargs = {"device": "cpu", "compute_type": "int8"}
            override = os.environ.get("DICTAIT_THREADS", "").strip()
            if override.isdigit() and int(override) > 0:
                kwargs["cpu_threads"] = min(32, int(override))
            model = WhisperModel(str(path), **kwargs)
        settings = self.directory / "settings.json"
        if not settings.is_file() or self.saved_model() != name:
            self.directory.mkdir(parents=True, exist_ok=True)
            temporary = settings.with_suffix(".tmp")
            temporary.write_text(json.dumps({"model": name}), encoding="utf-8")
            temporary.replace(settings)
        self.session, self.model, self.model_name = session, model, name
        if old_session is not None:
            old_session.close()
        if old_model is not None and old_session is not None:
            old_model.close()

    def unload(self):
        with self._lock:
            had_model = self.model is not None or self.session is not None
            if self.session is not None:
                self.session.close()
                self.model.close()
            self.model = self.session = None
        if had_model:
            _trim_process_memory()

    def decode(self, chunks, preview):
        """One owner per model session. None marks the last audio frame."""
        import numpy as np
        # Waking on the decoder thread lets the input stream capture the first syllable.
        if self.model is None:
            self.prepare(self.model_name, allow_download=False)
        if self.session is None:
            audio = b"".join(iter(chunks.get, None))
            if not audio:
                return ""
            samples = np.frombuffer(audio, dtype="<i2").astype(np.float32)
            samples *= _INV_INT16
            segments, _ = self.model.transcribe(samples, beam_size=1, vad_filter=True)
            return " ".join(s.text.strip() for s in segments if s.text.strip())
        from transcribe_cpp import ParakeetBufferedStreamOptions
        options = ParakeetBufferedStreamOptions(chunk_ms=560, right_ms=560)
        with self.session.stream(family=options) as stream:
            previous = ""
            pending = bytearray()
            for frame in iter(chunks.get, None):
                pending.extend(frame)
                if len(pending) >= 16384:
                    buf = np.frombuffer(pending, dtype="<i2").astype(np.float32)
                    buf *= _INV_INT16
                    update = stream.feed(buf)
                    pending.clear()
                    if update is None or getattr(update, "result_changed", True):
                        current = stream.text().full
                        if current != previous:
                            preview(current)
                            previous = current
            if pending:
                buf = np.frombuffer(pending, dtype="<i2").astype(np.float32)
                buf *= _INV_INT16
                stream.feed(buf)
            stream.finalize()
            return stream.text().full.strip()

    def transcribe(self, pcm):
        if not pcm:
            return ""
        if self.model is None:
            raise RuntimeError("The voice model is not ready.")
        if self.session is not None:
            frames = queue.SimpleQueue()
            frames.put(pcm)
            frames.put(None)
            return self.decode(frames, lambda _: None)
        self.directory.mkdir(parents=True, exist_ok=True)
        fd, filename = tempfile.mkstemp(suffix=".wav", prefix="recording-", dir=self.directory)
        try:
            with os.fdopen(fd, "wb") as output:
                with wave.open(output, "wb") as recording:
                    recording.setnchannels(1)
                    recording.setsampwidth(2)
                    recording.setframerate(RATE)
                    recording.writeframes(pcm)
            segments, _ = self.model.transcribe(filename, beam_size=1, vad_filter=True)
            return " ".join(segment.text.strip() for segment in segments if segment.text.strip()).strip()
        finally:
            Path(filename).unlink(missing_ok=True)


def checksum(path):
    with path.open("rb") as src:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(src, "sha256").hexdigest()
        digest = hashlib.sha256()
        for block in iter(lambda: src.read(1024 * 1024), b""):
            digest.update(block)
        return digest.hexdigest()
