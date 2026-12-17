"""Capture never performs inference, filesystem work or UI calls on the audio thread."""
import queue
import threading
from .config import RATE, MAX_SECONDS

_cached_rate = None  # (default_input_device, sample_rate)


def _choose_rate(sd):
    global _cached_rate
    default_dev = sd.default.device
    dev = default_dev[0] if hasattr(default_dev, "__getitem__") and not isinstance(default_dev, (str, bytes)) else default_dev
    if _cached_rate is not None and _cached_rate[0] == dev:
        return _cached_rate[1]
    try:
        sd.check_input_settings(channels=1, dtype="int16", samplerate=RATE)
        rate = RATE
    except sd.PortAudioError:
        rate = int(sd.query_devices(kind="input")["default_samplerate"])
    _cached_rate = (dev, rate)
    return rate


class Recording:
    def __init__(self, engine, events):
        self.engine = engine
        self.events = events
        self.frames = queue.SimpleQueue()
        self.samples = 0
        self.stream = None
        self.ended = False
        self.warned = False
        self.rate = RATE
        self._np = None

    def audio(self, data, frames, timing, status):
        if self.ended:
            return
        if status and not self.warned:
            self.warned = True
            self.events.put(("audio_warning", self))
        count = min(frames, self.rate * MAX_SECONDS - self.samples)
        if count:
            self.frames.put(bytes(data) if count == frames else memoryview(data)[:count * 2].tobytes())
            self.samples += count
            if self.samples == self.rate * MAX_SECONDS:
                self.events.put(("limit", self))

    def start(self):
        global _cached_rate
        # Wake an unloaded model in parallel with PortAudio device initialization.
        if hasattr(self.engine, "warm_async"):
            self.engine.warm_async()
        import sounddevice as sd
        self.rate = _choose_rate(sd)
        try:
            self.stream = sd.RawInputStream(channels=1, dtype="int16", samplerate=self.rate,
                                            callback=self.audio, finished_callback=self.finished)
            self.stream.start()
        except Exception:
            _cached_rate = None
            self.stop()
            raise
        threading.Thread(target=self.decode, daemon=True).start()

    def finished(self):
        if not self.ended:
            self.events.put(("limit", self))

    def stop(self):
        if self.ended:
            return
        self.ended = True
        try:
            if self.stream:
                try:
                    self.stream.stop()
                finally:
                    self.stream.close()
        finally:
            self.frames.put(None)

    def get(self):
        """Convert unsupported device rates off the PortAudio callback thread."""
        if self.rate == RATE:
            return self.frames.get()
        np = self._np
        if np is None:
            import numpy as np
            self._np = np
        while not self.flushed:
            frame = self.frames.get()
            self.flushed = frame is None
            samples = np.frombuffer(frame or b"", dtype=np.int16)
            output = self.converter.resample_chunk(samples, last=self.flushed)
            if output.size:
                return output.tobytes()
        return None

    def decode(self):
        def preview(text):
            self.events.put(("preview", (self, text)))
        try:
            if self.rate != RATE:
                import numpy as np
                import soxr
                self._np = np
                self.converter = soxr.ResampleStream(self.rate, RATE, 1, dtype="int16")
                self.flushed = False
            result = self.engine.decode(self, preview)
        except Exception:
            result = None
        self.events.put(("result", (self, result)))
