"""Exercise the live queue with synthetic PCM, without a microphone or model download."""
from importlib.util import find_spec
from pathlib import Path
import queue
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import MagicMock, patch

from voice_shortcuts.audio import Recording
from voice_shortcuts.stt import SpeechEngine


@unittest.skipUnless(find_spec("numpy") and find_spec("soxr"), "Install desktop dependencies for audio tests")
class StreamTests(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.engine = SpeechEngine(td.name)
        self.engine.session = MagicMock()
        self.engine.model = MagicMock()
        self.stream = self.engine.session.stream.return_value.__enter__.return_value
        self.stream.text.side_effect = lambda: SimpleNamespace(full="Hello world" if self.stream.finalize.called else "Hello")
        self.events = queue.Queue()
        self.recording = Recording(self.engine, self.events)

    def test_preview_tail_and_resampling(self):
        self.recording.rate = 48000
        for _ in range(48):
            self.recording.audio(bytes(2000), 1000, None, False)
        self.recording.stop()
        # Load native dependencies before patch.dict restores sys.modules.
        import numpy
        import soxr
        provider = SimpleNamespace(ParakeetBufferedStreamOptions=MagicMock())
        with patch.dict("sys.modules", {"transcribe_cpp": provider}):
            self.recording.decode()
        self.assertEqual(self.events.get_nowait(), ("preview", (self.recording, "Hello")))
        self.assertEqual(self.events.get_nowait(), ("result", (self.recording, "Hello world")))
        self.assertEqual(sum(len(c.args[0]) for c in self.stream.feed.call_args_list), 16000)
        self.stream.finalize.assert_called_once()
        self.assertFalse(list(Path(self.engine.directory).glob("*.wav")))

    def test_whisper_uses_memory(self):
        self.engine.session = None
        self.engine.model.transcribe.return_value = ([SimpleNamespace(text=" Hello ")], None)
        self.recording.audio(bytes(32000), 16000, None, False)
        self.recording.stop()
        self.recording.decode()
        self.assertEqual(self.events.get_nowait()[1][1], "Hello")
        samples = self.engine.model.transcribe.call_args.args[0]
        self.assertEqual((len(samples), str(samples.dtype)), (16000, "float32"))

    def test_unload_and_offline_wake(self):
        self.engine.model_name = "parakeet"
        session, model = self.engine.session, self.engine.model
        self.engine.unload()
        session.close.assert_called_once()
        model.close.assert_called_once()
        self.recording.stop()
        with patch.object(self.engine, "prepare") as prepare:
            self.recording.decode()
            prepare.assert_called_once_with("parakeet", allow_download=False)
