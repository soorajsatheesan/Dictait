"""Local model storage and transcription, shared by Windows and Linux."""
import hashlib
import json
import queue
import os
from pathlib import Path
import tempfile
import wave
from .config import MAX_SECONDS, RATE, data_directory

PARAKEET = "parakeet-unified-en-0.6b-Q8_0.gguf"
DIGEST = "4b50b6dd862bf6e346929aaf4f5eaacec003bfa3f56462d6c874b41ef2f38795"
MODELS = {"parakeet": "Parakeet · live English (~731 MB)", "base": "Base · fastest (~150 MB)", "small": "Small · balanced (~500 MB)",
          "medium": "Medium · more accurate (~1.5 GB)"}


class SpeechEngine:
    def __init__(self, directory=None):
        self.directory = Path(directory) if directory else data_directory()
        self.model = None
        self.model_name = None
        self.session = None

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
        path = self.model_path(name)
        if name == "parakeet":
            return (path / PARAKEET).is_file()
        return all((path / filename).is_file() for filename in ("model.bin", "config.json", "tokenizer.json"))

    def prepare(self, name, allow_download=False):
        # A cached model is always opened by path, preventing a hidden network request offline.
        path = self.model_path(name)
        if not self.is_downloaded(name) and not allow_download:
            raise FileNotFoundError("Download a voice model in setup first.")
        session = None
        if name == "parakeet":
            from transcribe_cpp import Model, set_log_callback
            set_log_callback(None)
            file = path / PARAKEET
            if not file.is_file() or checksum(file) != DIGEST:
                if not allow_download:
                    raise ValueError("Please download Parakeet again.")
                from huggingface_hub import hf_hub_download
                hf_hub_download("handy-computer/parakeet-unified-en-0.6b-gguf", PARAKEET,
                                local_dir=str(path), force_download=file.exists())
                if checksum(file) != DIGEST:
                    raise ValueError("Parakeet download did not match its checksum.")
            model = Model(str(file))
            session = model.session(n_threads=max(1, min(4, os.cpu_count() or 4)))
        else:
            if not self.is_downloaded(name):
                from faster_whisper.utils import download_model
                download_model(name, output_dir=str(path))
            from faster_whisper import WhisperModel
            model = WhisperModel(str(path), device="cpu", compute_type="int8")
        self.directory.mkdir(parents=True, exist_ok=True)
        settings = self.directory / "settings.json"
        temporary = settings.with_suffix(".tmp")
        temporary.write_text(json.dumps({"model": name}), encoding="utf-8")
        temporary.replace(settings)
        self.session, self.model, self.model_name = session, model, name

    def unload(self):
        if self.session is not None:
            self.session.close()
            self.model.close()
        self.model = self.session = None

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
            samples = np.frombuffer(audio, dtype="<i2").astype(np.float32) / 32768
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
                    stream.feed(np.frombuffer(pending, dtype="<i2").astype(np.float32) / 32768)
                    pending.clear()
                    current = stream.text().full
                    if current != previous:
                        preview(current)
                        previous = current
            if pending:
                stream.feed(np.frombuffer(pending, dtype="<i2").astype(np.float32) / 32768)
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
    digest = hashlib.sha256()
    with path.open("rb") as src:
        for block in iter(lambda: src.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()
