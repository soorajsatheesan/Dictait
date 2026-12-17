"""Capture never performs inference, filesystem work or UI calls on the audio thread."""
import queue
import threading
from .config import RATE, MAX_SECONDS


class Recording:
    def __init__(self, engine, events):
        self.engine = engine
        self.events = events
        self.frames = queue.SimpleQueue()
        self.samples = 0
        self.stream = None
        self.ended = False
        self.rate = RATE

    def audio(self, data, frames, timing, status):
        if self.ended:
            return
        if status:
            self.events.put(("audio_warning", self))
        count = min(frames, self.rate * MAX_SECONDS - self.samples)
        if count:
            self.frames.put(bytes(data)[:count*2])
            self.samples += count
            if self.samples == self.rate * MAX_SECONDS:
                self.events.put(("limit", self))

    def start(self):
        import sounddevice as sd
        try:
            sd.check_input_settings(channels=1, dtype="int16", samplerate=RATE)
        except sd.PortAudioError:
            self.rate = int(sd.query_devices(kind="input")["default_samplerate"])
        self.stream = sd.RawInputStream(channels=1, dtype="int16", samplerate=self.rate,
                                        callback=self.audio, finished_callback=self.finished)
        try:
            self.stream.start()
        except Exception:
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
        import numpy as np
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
                import soxr
                self.converter = soxr.ResampleStream(self.rate, RATE, 1, dtype="int16")
                self.flushed = False
            result = self.engine.decode(self, preview)
        except Exception:
            result = None
        self.events.put(("result", (self, result)))
