"""Regression tests for Windows/Linux startup, caching, memory, and event-loop optimizations."""
import hashlib
import importlib
import importlib.util
import os
from pathlib import Path
import queue
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, patch
import wave

from voice_shortcuts.audio import Recording
from voice_shortcuts.studio import Studio
from voice_shortcuts.stt import SpeechEngine, import_faster_whisper
from voice_shortcuts.ui import EventQueue


class OptimizationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_parakeet_checksum_stamp_skips_rehash_until_modified(self):
        engine = SpeechEngine(self.root)
        model_dir = engine.model_path("parakeet")
        model_dir.mkdir(parents=True)
        model_file = model_dir / "parakeet-unified-en-0.6b-Q8_0.gguf"
        payload = b"fake-parakeet-model-bytes"
        model_file.write_bytes(payload)
        digest = hashlib.sha256(payload).hexdigest()

        fake_session = MagicMock()
        fake_model = MagicMock()
        fake_model.session.return_value = fake_session
        fake_mod = SimpleNamespace(Model=MagicMock(return_value=fake_model), set_log_callback=MagicMock())

        with patch.dict("sys.modules", {"transcribe_cpp": fake_mod}), patch("voice_shortcuts.stt.DIGEST", digest):
            with patch("voice_shortcuts.stt.checksum", wraps=lambda p: hashlib.sha256(p.read_bytes()).hexdigest()) as hashed:
                engine.prepare("parakeet")
                self.assertEqual(hashed.call_count, 1)
                settings_mtime = (self.root / "settings.json").stat().st_mtime_ns
                engine.unload()
                fake_session.close.assert_called_once()
                fake_model.close.assert_called_once()
                # Wake after idle unload must reuse the verified stamp instead of hashing the whole GGUF again.
                engine.prepare("parakeet")
                self.assertEqual(hashed.call_count, 1)
                # settings.json should not be rewritten when the model is unchanged.
                self.assertEqual((self.root / "settings.json").stat().st_mtime_ns, settings_mtime)

            # Mutating the file invalidates the stamp and triggers a fresh hash (which rejects the mismatch).
            engine.unload()
            model_file.write_bytes(payload + b"!")
            with self.assertRaises(ValueError):
                engine.prepare("parakeet")

    def test_prepare_is_idempotent_and_warm_async_deduplicates(self):
        engine = SpeechEngine(self.root)
        path = engine.model_path("base")
        path.mkdir(parents=True)
        for name in ("model.bin", "config.json", "tokenizer.json"):
            (path / name).touch()
        started = threading.Event()
        release = threading.Event()
        calls = []

        def slow_whisper(*args, **kwargs):
            calls.append((args, kwargs))
            started.set()
            release.wait(2)
            return MagicMock()

        with patch.dict("sys.modules", {"faster_whisper": SimpleNamespace(WhisperModel=slow_whisper)}):
            engine.model_name = "base"
            engine.warm_async()
            engine.warm_async()
            self.assertTrue(started.wait(1))
            release.set()
            engine.prepare("base")
            engine.prepare("base")
        self.assertEqual(len(calls), 1)

    def test_custom_parakeet_model_env(self):
        custom = self.root / "custom.gguf"
        custom.write_bytes(b"custom")
        engine = SpeechEngine(self.root)
        with patch.dict("os.environ", {"DICTAIT_MODEL": str(custom)}):
            self.assertTrue(engine.is_downloaded("parakeet"))

    def test_import_faster_whisper_works_without_pyav(self):
        import types
        wav_path = self.root / "sample.wav"
        with wave.open(str(wav_path), "wb") as out:
            out.setnchannels(1)
            out.setsampwidth(2)
            out.setframerate(16000)
            out.writeframes(b"\x00\x40" * 16)

        fw = types.ModuleType("faster_whisper")
        fw_audio = types.ModuleType("faster_whisper.audio")
        fw_transcribe = types.ModuleType("faster_whisper.transcribe")
        fw.WhisperModel = object
        fw.audio = fw_audio
        fw.transcribe = fw_transcribe
        real_import = importlib.__import__

        def fake_import(name, globals=None, locals=None, fromlist=(), level=0):
            if name == "faster_whisper":
                if "av" not in sys.modules:
                    raise ModuleNotFoundError("av")
                sys.modules["faster_whisper"] = fw
                sys.modules["faster_whisper.audio"] = fw_audio
                sys.modules["faster_whisper.transcribe"] = fw_transcribe
                return fw
            if name == "faster_whisper.audio":
                return fw_audio if fromlist else fw
            if name == "faster_whisper.transcribe":
                return fw_transcribe if fromlist else fw
            return real_import(name, globals, locals, fromlist, level)

        saved = {k: sys.modules.pop(k) for k in list(sys.modules) if k in ("av", "faster_whisper", "faster_whisper.audio", "faster_whisper.transcribe")}
        try:
            with patch("voice_shortcuts.stt.find_spec", return_value=None), patch("builtins.__import__", side_effect=fake_import):
                loaded = import_faster_whisper()
                self.assertIs(loaded, fw)
                self.assertTrue(callable(fw_transcribe.decode_audio))
                if importlib.util.find_spec("numpy") is not None:
                    arr = fw_transcribe.decode_audio(str(wav_path))
                    self.assertEqual((len(arr), str(arr.dtype)), (16, "float32"))
                    self.assertAlmostEqual(float(arr[0]), 0.5, places=4)
        finally:
            for k in ("av", "faster_whisper", "faster_whisper.audio", "faster_whisper.transcribe"):
                sys.modules.pop(k, None)
            sys.modules.update(saved)

    def test_studio_caches_and_invalidates_compiled_rules(self):
        studio = Studio(self.root)
        studio.save(vocabulary="Suraj => Sooraj", snippets="sig => Hi\\n{{date}}")
        self.assertEqual(studio.render("Suraj"), "Sooraj")
        cached_parsed = studio._parsed
        cached_matcher = studio._spell_cache[()]
        # Saving a draft block must not invalidate compiled rule caches.
        studio.store("Draft", "Hello")
        self.assertIs(studio._parsed, cached_parsed)
        self.assertIs(studio._spell_cache[()], cached_matcher)
        # Saving vocabulary must invalidate and reflect immediately.
        studio.save(vocabulary="Suraj => Sooraj\nTruffa => Truffaire")
        self.assertIsNot(studio._parsed, cached_parsed)
        self.assertEqual(studio.render("Truffa"), "Truffaire")

    def test_recording_audio_warning_emits_once(self):
        events = queue.Queue()
        rec = Recording(MagicMock(), events)
        rec.audio(b"\x01\x02\x03\x04", 2, None, True)
        rec.audio(b"\x05\x06\x07\x08", 2, None, True)
        self.assertEqual(events.get_nowait(), ("audio_warning", rec))
        self.assertTrue(events.empty())
        self.assertEqual(rec.samples, 4)

    @unittest.skipIf(os.name == "nt", "POSIX wakeup pipe only")
    def test_event_queue_wakeup_pipe(self):
        import select
        eq = EventQueue(notify=True)
        try:
            self.assertIsNotNone(eq.read_fd)
            self.assertEqual(select.select([eq.read_fd], [], [], 0)[0], [])
            for i in range(10):
                eq.put(("n", i))
            self.assertEqual(select.select([eq.read_fd], [], [], 0.1)[0], [eq.read_fd])
            eq.drain_signal()
            self.assertEqual(select.select([eq.read_fd], [], [], 0)[0], [])
            self.assertEqual([eq.get_nowait() for _ in range(10)], [("n", i) for i in range(10)])
            self.assertTrue(eq.empty())
        finally:
            eq.close()
            eq.close()


if __name__ == "__main__":
    unittest.main()
