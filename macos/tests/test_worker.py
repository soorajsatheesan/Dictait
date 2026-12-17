"""Failure and privacy checks; no model downloads required."""
import io
import json
import tempfile
import unittest
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
import worker
import numpy as np


class UnifiedTests(unittest.TestCase):
    def test_local_weights_take_priority_offline(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(Path, "home", return_value=Path(directory)):
            model = Path(directory) / ".t3/userdata/speech/models" / worker.PARAKEET_FILE
            model.parent.mkdir(parents=True)
            model.touch()
            self.assertEqual(worker.parakeet_path(self.fail), model)
            own = Path(directory) / "Library/Application Support/Dictait/models" / worker.PARAKEET_FILE
            own.parent.mkdir(parents=True)
            own.touch()
            self.assertEqual(worker.parakeet_path(self.fail), own)

    def test_language_is_fixed_even_with_a_stale_hint(self):
        engine = worker.Engine("parakeet", memory=False)
        engine.stt = Mock()
        engine.stt.run.return_value.text = "Hello there."
        audio = np.zeros(16000, dtype=np.float32)
        self.assertEqual(engine.transcribe(audio, "hi"), "Hello there.")
        engine.stt.run.assert_called_once_with(audio, timestamps="none")
        self.assertEqual(engine.detected_language, "en")


class FakeEngine:
    def __init__(self):
        self.calls = 0

    def transcribe(self, audio, language, previous=""):
        self.calls += 1
        self.previous = previous
        return "I has 12 apples."

    def clean(self, text):
        return "I have 12 apples.", None


class ChunkEngine:
    """Returns one transcript piece per call, like consecutive parts of a long dictation."""
    smart_formatting = True
    clean_long = worker.Engine.clean_long

    def __init__(self, pieces):
        self.pieces = iter(pieces)
        self.prompts = []
        self.edits = []

    def transcribe(self, audio, language, previous=""):
        self.prompts.append(previous)
        return next(self.pieces)

    def clean(self, text, budget=2.5, smart=None):
        return text[:1].upper() + text[1:], None

    def edit(self, selection, instruction):
        self.edits.append((selection, instruction))
        return selection.upper(), None


def run_session(engine, directory, pieces, **final):
    """Send all but the last piece as chunks, then finish; returns the events."""
    paths = [make_wav(directory, name=f"part{index}.wav") for index in range(pieces)]
    requests = [{"command": "chunk", "id": "s", "index": index, "path": str(path)} for index, path in enumerate(paths[:-1])]
    requests.append({"command": "transcribe", "id": "s", "path": str(paths[-1]), **final})
    output = io.StringIO()
    worker.serve(engine, [json.dumps(request) for request in requests], output)
    assert all(path.exists() for path in paths), "The app owns the audio; the worker only reads it."
    return [json.loads(line) for line in output.getvalue().splitlines()]


def make_wav(directory, rate=16000, silent=False, name="audio.wav"):
    path = Path(directory) / name
    samples = np.zeros(16000, dtype="<i2") if silent else (np.sin(np.arange(16000) * 0.1) * 5000).astype("<i2")
    with wave.open(str(path), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(rate)
        audio.writeframes(samples.tobytes())
    return path


class WorkerTests(unittest.TestCase):
    def run_request(self, engine, path, **kwargs):
        output = io.StringIO()
        request = {"command": "transcribe", "id": "test", "path": str(path), **kwargs}
        worker.serve(engine, [json.dumps(request)], output)
        return [json.loads(line) for line in output.getvalue().splitlines()]

    def test_stt_only_keeps_literal_chunks_and_skips_rewrites(self):
        engine = worker.Engine(memory=False)
        self.assertFalse(engine.cleanup_enabled)
        engine.stt = Mock()
        engine.stt.run.side_effect = [SimpleNamespace(text="Um, Maya, Maya."), SimpleNamespace(text="Scratch that.")]
        engine.clean = Mock(side_effect=AssertionError("unexpected cleanup"))
        with tempfile.TemporaryDirectory() as directory:
            event = run_session(engine, directory, 2, vocabulary=[{"word": "Maia", "alias": "Maya"}],
                                context="mid sentence", smart_formatting=False, cleanup=False)[-1]
        self.assertEqual(event["raw"], "Um, Maya, Maya. Scratch that.")
        self.assertEqual(event["text"], "Um, Maia, Maia. Scratch that.")
        engine.clean.assert_not_called()

    def test_personal_spellings_across_literal_chunks(self):
        engine = worker.Engine(memory=False)
        engine.stt = Mock()
        engine.stt.run.side_effect = [SimpleNamespace(text="SURAJ at Truff"), SimpleNamespace(text="Air, Truffa and Surajit.")]
        rules = [{"word": "Sooraj", "alias": "Suraj"}, {"word": "Truffaire", "alias": "Truffa | Truff air"}]
        with tempfile.TemporaryDirectory() as directory:
            result = run_session(engine, directory, 2, vocabulary=rules, smart_formatting=False, cleanup=False)[-1]
        self.assertEqual(result["raw"], "SURAJ at Truff Air, Truffa and Surajit.")
        self.assertEqual(result["text"], "Sooraj at Truffaire, Truffaire and Surajit.")

    def test_literal_snippet_keeps_saved_text_and_expands_local_time(self):
        engine = worker.Engine(memory=False)
        engine.stt = Mock()
        engine.stt.run.side_effect = [SimpleNamespace(text=t) for t in
                                       ("Please insert status log.", "Suraj, insert signature.", "My signature matters.")]
        options = dict(smart_formatting=False, cleanup=False, vocabulary=[{"word": "Sooraj", "alias": "Suraj"}],
                       snippets=[{"trigger": "status log", "content": "{{date}} {{time}}"},
                                 {"trigger": "signature", "content": "Suraj LLC"}])
        with tempfile.TemporaryDirectory() as directory:
            whole, inline, plain = [run_session(engine, directory, 1, **options)[-1] for _ in range(3)]
        self.assertEqual(whole["mode"], "snippet")
        self.assertRegex(whole["text"], r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$")
        self.assertEqual(inline["text"], "Sooraj, Suraj LLC.")
        self.assertEqual(plain["text"], plain["raw"])

    def test_transcript_delivered_and_audio_left_to_the_app(self):
        with tempfile.TemporaryDirectory() as directory:
            path = make_wav(directory)
            events = self.run_request(FakeEngine(), path)
            self.assertEqual(events[0]["event"], "transcribed")
            self.assertEqual(events[-1]["text"], "I have 12 apples.")
            self.assertEqual(events[-1]["raw"], "I has 12 apples.")
            # The app deletes it after delivery, or keeps it for a retry if the dictation fails.
            self.assertTrue(path.exists())

    def test_cleanup_failure_preserves_raw(self):
        engine = FakeEngine()
        with tempfile.TemporaryDirectory() as directory, patch.object(engine, "clean", side_effect=RuntimeError("failed")):
            events = self.run_request(engine, make_wav(directory))
            self.assertEqual(events[-1]["text"], "I has 12 apples.")
            self.assertIn("cleanup failed", events[-1]["warning"])

    def test_cleanup_can_be_skipped(self):
        engine = FakeEngine()
        with tempfile.TemporaryDirectory() as directory, patch.object(engine, "clean", side_effect=AssertionError("must not run")):
            events = self.run_request(engine, make_wav(directory), cleanup=False)
            self.assertEqual(events[-1]["text"], "I has 12 apples.")
            self.assertIsNone(events[-1]["warning"])

    def test_cleanup_unchanged_marker_preserves_the_dictation(self):
        engine = worker.Engine(memory=False)
        engine.llm = Mock()
        engine.tokenizer = Mock()
        engine.tokenizer.encode.return_value = list(range(10))
        engine.prompt = Mock(return_value=[1, 2, 3])
        text = "Please send the invoice before Tuesday."

        def unchanged(*args, **kwargs):
            yield SimpleNamespace(text="<unchanged>", finish_reason="stop")

        modules = {
            "mlx_lm": SimpleNamespace(stream_generate=unchanged),
            "mlx_lm.sample_utils": SimpleNamespace(make_sampler=Mock()),
        }
        with patch.dict(sys.modules, modules):
            self.assertEqual(engine.clean(text), (text, None))

    def test_incomplete_model_output_still_keeps_the_requested_list(self):
        engine = worker.Engine(memory=False)
        engine.llm = Mock()
        engine.tokenizer = Mock()
        engine.tokenizer.encode.return_value = [1]
        engine.prompt = Mock(return_value=[1, 2, 3])

        def incomplete(*args, **kwargs):
            yield SimpleNamespace(text="1. Call Maya.", finish_reason="length")

        modules = {
            "mlx_lm": SimpleNamespace(stream_generate=incomplete),
            "mlx_lm.sample_utils": SimpleNamespace(make_sampler=Mock()),
        }
        with patch.dict(sys.modules, modules):
            self.assertEqual(engine.clean("Hey Dictait, number these. Call Maya. Send the deck."),
                             ("1. Call Maya.\n2. Send the deck.", None))

    def test_reviewed_correction_keeps_changes_beyond_the_first_240_characters(self):
        engine = FakeEngine()
        prefix = "Keep the rest of this sentence unchanged. " * 8
        original = prefix + "Ask queen."
        corrected = prefix + "Ask Qwen."
        with tempfile.TemporaryDirectory() as directory:
            self.run_request(engine, make_wav(directory), examples=[{"original": original, "corrected": corrected}])
        self.assertEqual(engine.examples[0]["original"], original)
        self.assertEqual(engine.examples[0]["corrected"], corrected)

    def test_practice_memory_off_never_reads_or_writes_the_memory_store(self):
        engine = FakeEngine()
        engine.memory = Mock()
        with tempfile.TemporaryDirectory() as directory:
            events = self.run_request(engine, make_wav(directory), memory="off")
        self.assertEqual(events[-1]["event"], "result")
        self.assertEqual(engine.memory.mock_calls, [])

    def test_note_indexing_yields_to_new_dictation_and_preserves_fallback_terms(self):
        from memory import fallback_entities

        engine = worker.Engine()
        engine.memory = Mock()
        engine.llm = Mock()
        engine.tokenizer = Mock()
        text = "Ask Maya about Dictait."
        pending = Mock(side_effect=[False, False, True])
        tokens = []
        closed = []

        def stream_generate(*args, **kwargs):
            try:
                for token in ('[', '{"term":"Maya"}', ']'):
                    tokens.append(token)
                    yield SimpleNamespace(text=token)
            finally:
                closed.append(True)

        modules = {
            "mlx_lm": SimpleNamespace(stream_generate=stream_generate),
            "mlx_lm.sample_utils": SimpleNamespace(make_sampler=Mock()),
        }
        with patch.dict(sys.modules, modules):
            engine.index_memory(text, "en", note_id="saved", input_pending=pending)

        self.assertEqual(tokens, ['[', '{"term":"Maya"}'])
        self.assertEqual(closed, [True])
        engine.memory.attach_terms.assert_called_once_with("saved", fallback_entities(text), text=text)
        engine.memory.write_note.assert_called_once_with("saved")

    def test_silence_never_reaches_models(self):
        engine = FakeEngine()
        with tempfile.TemporaryDirectory() as directory:
            events = self.run_request(engine, make_wav(directory, silent=True))
            self.assertEqual(engine.calls, 0)
            self.assertEqual(events[-1]["text"], "")

    def test_failed_audio_is_kept_for_a_retry_and_the_error_is_visible(self):
        with tempfile.TemporaryDirectory() as directory:
            path = make_wav(directory, rate=8000)
            events = self.run_request(FakeEngine(), path)
            self.assertEqual(events[-1]["event"], "error")
            self.assertIn("16 kHz", events[-1]["message"])
            self.assertTrue(path.exists())

    def test_bad_request_does_not_kill_worker(self):
        output = io.StringIO()
        worker.serve(FakeEngine(), ["not json", '{"command":"unknown","id":"second"}'], output)
        events = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual(len(events), 2)
        self.assertEqual(events[1]["id"], "second")

    def test_number_changes_and_explanations_are_rejected(self):
        self.assertFalse(worker.valid_edit("Pay 120.50 tomorrow", "Pay 125.50 tomorrow."))
        self.assertFalse(worker.valid_edit("hello", "Here is the corrected text: Hello."))
        self.assertFalse(worker.valid_edit("hello", "<think>edit</think>Hello."))
        self.assertTrue(worker.valid_edit("i has 12 apples", "I have 12 apples."))

    def test_writing_commands_require_wake_word_and_never_hijack_ordinary_speech(self):
        self.assertEqual(worker.writing_intent("Hey Dictait, summarize this: We need a local app with notes."), ("summary", "We need a local app with notes."))
        self.assertEqual(worker.writing_intent("We need notes and a graph. Hey Dictait, make this into bullet points."), ("bullets", "We need notes and a graph"))
        self.assertEqual(worker.writing_intent("We ship once it is signed, hey Dictait, make this into bullet points."), ("bullets", "We ship once it is signed"))
        self.assertEqual(worker.writing_intent("Dictait, in bullet points: plan, build, ship."), ("bullets", "plan, build, ship."))
        self.assertEqual(worker.writing_intent("We plan, then we build. Hey Dictait, make this a list."), ("bullets", "We plan, then we build"))
        self.assertEqual(worker.writing_intent("Open the app. Click record. Hey Dictait, number these."), ("numbered", "Open the app. Click record"))
        self.assertEqual(worker.writing_intent("Dictait, make this shorter: the meeting moved to Friday because Maya is away."), ("concise", "the meeting moved to Friday because Maya is away."))
        self.assertEqual(worker.writing_intent("Thanks for the update. Hey Dictait, make it more formal."), ("formal", "Thanks for the update"))
        self.assertEqual(worker.writing_intent("Hey Dictait, could you split this up into paragraphs? The release is ready."),
                         ("paragraphs", "The release is ready."))
        self.assertEqual(worker.writing_intent("The release is ready. Hey Dictait, could you convert this into an email?"),
                         ("email", "The release is ready"))
        self.assertEqual(worker.writing_intent("Hey Dictait, understand and summarize this. Hey Dictait, make it into points. We need notes and a graph."),
                         ("summary_bullets", "We need notes and a graph."))
        # Ordinary prompts to AI assistants or coworkers must NEVER be swallowed as Dictait commands.
        for ordinary in [
            "We need a list of names for the party.",
            "The sidebar text is overflowing. Make it shorter.",
            "Look at the user feedback. Summarize this.",
            "The onboarding copy feels stiff. Make it more casual.",
            "Read the diff carefully. Put it in bullet points.",
            'I told Maya to summarize this report.',
            '"Summarize this" is the phrase he used.',
        ]:
            self.assertEqual(worker.writing_intent(ordinary), ("cleanup", ordinary), ordinary)
        self.assertEqual(worker.writing_intent("Hey Dictait, make this into points: keep it local", False),
                         ("cleanup", "Hey Dictait, make this into points: keep it local"))

    def test_summary_and_numbering_have_appropriate_edit_guards(self):
        raw = "We are building a local desktop application with a graph and searchable notes. " * 3
        self.assertTrue(worker.valid_edit(raw, "Local desktop app with a graph and searchable notes.", "summary"))
        self.assertFalse(worker.valid_edit(raw, "Done.", "cleanup"))
        self.assertTrue(worker.valid_edit("Call Maya at 3. Send 2 notes.", "1. Call Maya at 3.\n2. Send 2 notes.", "numbered"))
        self.assertTrue(worker.valid_edit("Meet at 2, no 3.", "Meet at 3."))
        self.assertTrue(worker.valid_edit("We need 2 notes. We need 2 notes.", "We need 2 notes."))
        self.assertFalse(worker.valid_edit("Pay 125.50 tomorrow", "Pay 120.50 tomorrow.", "summary"))

    def test_explicit_day_correction_does_not_become_an_alternative(self):
        self.assertEqual(worker.clear_self_corrections("Meet Monday, no, Tuesday."), "Meet Tuesday.")
        self.assertEqual(worker.clear_self_corrections("Monday or Tuesday works."), "Monday or Tuesday works.")
        self.assertEqual(worker.clear_self_corrections("Thanks, no problem."), "Thanks, no problem.")

    def test_space_shortcut_keeps_its_modifier(self):
        raw = "Press Control Space to record. Press Control Space again to finish."
        self.assertEqual(worker.preserve_space_shortcut(raw, "Press Control Space to record. Press Space again to finish."), raw)
        separate = "Press Control Space to record. Press Space to insert a space."
        self.assertEqual(worker.preserve_space_shortcut(separate, separate), separate)

    def test_request_passes_personal_writing_preferences(self):
        engine = FakeEngine()
        with tempfile.TemporaryDirectory() as directory:
            self.run_request(engine, make_wav(directory), smart_formatting=False, writing_style="Keep it casual")
            self.assertFalse(engine.smart_formatting)
            self.assertEqual(engine.writing_style, "Keep it casual")

    def test_trim_retains_speech_and_padding(self):
        speech = np.full(16000, 0.1, dtype=np.float32)
        audio = np.concatenate([np.zeros(8000), speech, np.zeros(8000)])
        trimmed = worker.trim_silence(audio)
        self.assertEqual(len(trimmed), 16000 + 6400)
        self.assertTrue(np.allclose(trimmed[3200:19200], speech))

    def test_pieces_stream_live_text_and_finish_as_one_dictation(self):
        engine = ChunkEngine(["first we plan.", "then we build.", "finally we ship."])
        with tempfile.TemporaryDirectory() as directory:
            events = run_session(engine, directory, 3)
        self.assertEqual([event["event"] for event in events], ["partial", "chunk", "partial", "chunk", "transcribed", "result"])
        self.assertEqual(events[2]["text"], "first we plan. then we build.")
        # Short sessions get one cleanup over the whole text, with full context.
        self.assertEqual(events[-1]["text"], "First we plan. then we build. finally we ship.")
        # Later pieces stand alone: feeding Whisper the dictation so far makes it repeat itself.
        self.assertEqual(engine.prompts, ["", "", ""])

    def test_long_dictations_are_tidied_in_stretches(self):
        stretch = " ".join(["word"] * 120) + "."
        engine = ChunkEngine([stretch, stretch, stretch, "the end."])
        with tempfile.TemporaryDirectory() as directory:
            events = run_session(engine, directory, 4)
        paragraphs = events[-1]["text"].split("\n\n")
        self.assertEqual(len(paragraphs), 2)
        self.assertEqual(len(paragraphs[0].split()), 240)
        self.assertTrue(paragraphs[1].endswith("the end."))

    def test_scratch_that_reaches_back_across_pieces(self):
        engine = ChunkEngine(["We meet at five.", "No, scratch that.", "We meet at six."])
        with tempfile.TemporaryDirectory() as directory:
            events = run_session(engine, directory, 3)
        self.assertEqual(events[-1]["raw"], "We meet at six.")

    def test_context_guides_first_piece_and_joins_the_sentence(self):
        engine = ChunkEngine(["Then we ship."])
        with tempfile.TemporaryDirectory() as directory:
            events = run_session(engine, directory, 1, context="We plan first and")
        self.assertEqual(engine.prompts, ["We plan first and"])
        self.assertEqual(events[-1]["text"], " then we ship.")

    def test_instruction_over_a_selection_rewrites_it(self):
        engine = ChunkEngine(["Make this louder."])
        with tempfile.TemporaryDirectory() as directory:
            events = run_session(engine, directory, 1, selection="quiet words")
        self.assertEqual(events[-1]["mode"], "edit")
        self.assertEqual(events[-1]["text"], "QUIET WORDS")
        self.assertEqual(engine.edits, [("quiet words", "Make this louder.")])

    def test_plain_speech_over_a_selection_replaces_it(self):
        engine = ChunkEngine(["see you at six."])
        with tempfile.TemporaryDirectory() as directory:
            events = run_session(engine, directory, 1, selection="old text")
        self.assertNotIn("mode", events[-1])
        self.assertEqual(engine.edits, [])

    def test_short_auto_transcription_keeps_language_and_vocabulary_hint(self):
        engine = worker.Engine("whisper", memory=False)
        engine.stt = Mock()
        engine.vocabulary = [{"word": "Maya"}]
        audio = object()
        with patch.object(engine, "whisper_single_window", return_value=("Bonjour Maya.", "fr")) as single_window:
            self.assertEqual(engine.transcribe(audio, "auto", "Un message"), "Bonjour Maya.")
        single_window.assert_called_once_with(audio, "Maya. Un message")
        engine.stt.transcribe.assert_not_called()
        self.assertEqual(engine.detected_language, "fr")

    def test_short_auto_transcription_falls_back_with_detected_language(self):
        engine = worker.Engine("whisper", memory=False)
        engine.stt = Mock()
        engine.stt.transcribe.return_value = {"language": "hi", "segments": [{"text": "नमस्ते।"}]}
        with patch.object(engine, "whisper_single_window", return_value=(None, "hi")):
            self.assertEqual(engine.transcribe(object(), "auto"), "नमस्ते।")
        self.assertEqual(engine.stt.transcribe.call_args.kwargs["language"], "hi")
        self.assertEqual(engine.detected_language, "hi")

    def test_whisper_loops_collapse_to_one_copy(self):
        loop = "In bullet points. Third, who is the third person to climb Everest? " * 9 + "Third, who is the third person to climb"
        self.assertEqual(worker.collapse_repeats(loop), "In bullet points. Third, who is the third person to climb Everest?")
        self.assertEqual(worker.collapse_repeats("Go go go go now."), "Go now.")
        similar = "Who climbed first? Who climbed second? Who climbed third?"
        self.assertEqual(worker.collapse_repeats(similar), similar)

    def test_silence_garbage_from_a_real_session_is_removed(self):
        vocab = [{"word": "Sooraj"}, {"word": "Satheesan"}, {"word": "Truffaire"}]
        garbage = ("Sooraj, We'll be right back. Sooraj, We'll be right back. Hi, I'm the same. Sooraj, We'll be right back. "
                   "Sooraj, You Don't Can You, You Don't Can You, You Don't Sooraj, You'll Be Able, It's Sooraj, You'll Be "
                   "Sooraj, We'll be back to the next video. Sooraj, We'll be right back. Sooraj, You Can't Do, I Do, I Do, I Do, I "
                   "Sooraj, We'll be right back.")
        self.assertEqual(worker.scrub_hallucinations(garbage, vocab), "")
        self.assertEqual(worker.scrub_hallucinations("Sooraj, Now. Now. Now. Now.", vocab), "")
        # Real speech around a hallucinated outro survives, and the outro goes.
        mixed = "Ship the build on Friday. Thanks for watching."
        self.assertEqual(worker.scrub_hallucinations(mixed, vocab), "Ship the build on Friday.")

    def test_real_sentences_that_mention_outro_words_are_kept(self):
        vocab = [{"word": "Sooraj"}]
        for text in ["You'll be fine once the build finishes.",
                     "Please subscribe to the newsletter so the team gets release notes every Friday morning.",
                     "Sooraj will review the pull request tomorrow.",
                     "Thanks, Maya."]:
            self.assertEqual(worker.scrub_hallucinations(text, vocab), text)

    def test_prompt_words_alone_in_a_doubtful_segment_are_dropped(self):
        words = {"sooraj", "truffaire"}
        self.assertFalse(worker.keep_segment({"text": " Sooraj, now.", "no_speech_prob": 0.3, "avg_logprob": -0.6}, words))
        self.assertTrue(worker.keep_segment({"text": " Sooraj, call Truffaire.", "no_speech_prob": 0.02, "avg_logprob": -0.2}, words))

    def test_title_case_drift_is_lowered_but_names_stay(self):
        fixed = worker.fix_spurious_title_case("Build While Downloading Looks Like A Mess For Maya On GitHub.", [{"word": "Maya"}])
        self.assertTrue(fixed.startswith("Build while downloading looks like a mess"))
        self.assertIn("Maya", fixed)
        self.assertIn("GitHub", fixed)
        self.assertEqual(worker.fix_spurious_title_case("Send the UI notes to Priya today."), "Send the UI notes to Priya today.")

    def test_stock_silence_phrases_are_dropped_but_real_thanks_kept(self):
        self.assertFalse(worker.keep_segment({"text": " Thank you.", "no_speech_prob": 0.4, "avg_logprob": -0.3}))
        self.assertTrue(worker.keep_segment({"text": " Thank you.", "no_speech_prob": 0.01, "avg_logprob": -0.2}))
        self.assertFalse(worker.keep_segment({"text": " Anything.", "no_speech_prob": 0.7, "avg_logprob": -1.4}))

    def test_breath_and_room_noise_never_reach_whisper(self):
        rng = np.random.default_rng(1)
        breath = rng.normal(0, 0.003, 32000).astype(np.float32)
        self.assertEqual(len(worker.trim_silence(breath)), 0)
        speech = np.concatenate([breath, np.full(16000, 0.1, dtype=np.float32), breath])
        self.assertGreater(len(worker.trim_silence(speech)), 16000)

    def test_edits_that_drop_items_are_rejected(self):
        raw = "Who climbed Everest first? Who climbed Everest second? Who climbed Everest third?"
        self.assertFalse(worker.valid_edit(raw, "- Who climbed Everest first?", "bullets"))
        self.assertTrue(worker.valid_edit(raw, "- Who climbed Everest first?\n- Who climbed Everest second?\n- Who climbed Everest third?", "bullets"))
        self.assertEqual(worker.writing_intent("Okay, hey Dictait, in bullet points. One. Two."), ("bullets", "One. Two."))
        spoken = "Number 1, who climbed first? Second, who climbed next? 3. Who climbed last?"
        self.assertEqual(worker.list_items(spoken), ["Who climbed first?", "Who climbed next?", "Who climbed last?"])
        self.assertTrue(worker.valid_edit(spoken, "- Who climbed first?\n- Who climbed next?\n- Who climbed last?", "bullets"))
        self.assertFalse(worker.valid_edit("Order 3 boxes. Pay 40 dollars.", "- Order boxes.\n- Pay dollars.", "bullets"))

    def test_restated_words_replace_only_when_explicitly_signaled(self):
        fix = worker.resolve_restatements
        self.assertEqual(fix("Check if they are under GitHub's permission. No, permitted. Then ship."), "Check if they are under GitHub's permitted. Then ship.")
        self.assertEqual(fix("Send the deck to the finance team. Actually, marketing team. Keep it short."), "Send the deck to the marketing team. Keep it short.")
        self.assertEqual(fix("The build uses the electron framework. Electron app, I mean."), "The build uses the electron app.")
        self.assertEqual(fix("We met Truffair yesterday. Sorry, Truffaire."), "We met Truffaire yesterday.")
        # Unmarked short follow-up sentences must NEVER be spliced into the previous sentence.
        for text in [
            "Look at the error message. Error happens.",
            "Check the config file. Config broken.",
            "That was great. Thanks. See you soon.",
            "Ship it on Monday. Okay. Tuesday works too.",
            "Call me. Now.",
        ]:
            self.assertEqual(fix(text), text, text)

    def test_voice_commands_stand_alone_only(self):
        self.assertEqual(worker.apply_voice_commands("Keep this. Drop this! Scratch that."), "Keep this.")
        self.assertEqual(worker.apply_voice_commands("Please delete that file."), "Please delete that file.")
        self.assertEqual(worker.apply_voice_commands("One. New paragraph. Two."), "One.\n\nTwo.")
        self.assertTrue(worker.looks_like_instruction("Could you make this shorter"))
        self.assertFalse(worker.looks_like_instruction("Maya said hello"))

    def test_text_fits_the_sentence_it_continues(self):
        self.assertEqual(worker.fit_to_context("Then we ship.", "We plan and"), " then we ship.")
        self.assertEqual(worker.fit_to_context("Maya agreed.", "Thanks,", [{"word": "Maya"}]), " Maya agreed.")
        self.assertEqual(worker.fit_to_context("Hello.", "Done. "), "Hello.")
        self.assertEqual(worker.fit_to_context("I agree.", "Yes and"), " I agree.")

    def test_cancelled_long_dictation_is_discarded(self):
        engine = ChunkEngine(["thrown away.", "fresh start."])
        with tempfile.TemporaryDirectory() as directory:
            first, second = make_wav(directory, name="a.wav"), make_wav(directory, name="b.wav")
            requests = [{"command": "chunk", "id": "same", "index": 0, "path": str(first)},
                        {"command": "discard", "id": "same"},
                        {"command": "transcribe", "id": "same", "path": str(second)}]
            output = io.StringIO()
            worker.serve(engine, [json.dumps(request) for request in requests], output)
            events = [json.loads(line) for line in output.getvalue().splitlines()]
            self.assertEqual(events[-1]["raw"], "fresh start.")

    def test_parts_join_without_breaking_sentences(self):
        self.assertEqual(worker.join_parts(["We met", "and agreed.", "", "Next steps."]), "We met and agreed.\n\nNext steps.")

    def test_shutdown_stops_reading(self):
        output = io.StringIO()
        worker.serve(FakeEngine(), ['{"command":"shutdown"}', "bad"], output)
        self.assertEqual(output.getvalue(), "")



class NoteTaker:
    """Says one fixed transcript and records what it was asked to clean and rewrite."""
    smart_formatting = True
    follow = worker.Engine.follow

    def __init__(self, said, llm=True):
        self.said = said
        self.llm = object() if llm else None
        self.cleanup_error = None
        self.context = ""
        self.cleaned, self.edits = [], []

    def transcribe(self, audio, language, previous=""):
        return self.said

    def clean(self, text, budget=2.5, smart=None, intent=None):
        self.cleaned.append((text, intent))
        return f"[{intent or 'cleanup'}] {text}", None

    def edit(self, selection, instruction):
        self.edits.append((selection, instruction))
        return selection.upper(), None


class HeyInstructionTests(unittest.TestCase):
    def run_request(self, engine, **kwargs):
        with tempfile.TemporaryDirectory() as directory:
            output = io.StringIO()
            request = {"command": "transcribe", "id": "hey", "path": str(make_wav(directory)), **kwargs}
            worker.serve(engine, [json.dumps(request)], output)
            return json.loads(output.getvalue().splitlines()[-1])

    def test_instruction_applies_to_what_was_said_before_it(self):
        segments = worker.split_directives("The login breaks on refresh. The token isn't stored. Hey Dictait, make bullet points of that. "
                                           "Also the settings page is slow.")
        self.assertEqual(segments, [["The login breaks on refresh. The token isn't stored.", ["make bullet points of that"]],
                                    ["Also the settings page is slow.", []]])

    def test_instruction_at_the_start_applies_to_what_follows(self):
        self.assertEqual(worker.split_directives("Hey Dictait, make this a numbered list. Buy milk. Call mom."),
                         [["Buy milk. Call mom.", ["make this a numbered list"]]])

    def test_ordinary_hey_stays_text(self):
        for said in [
            "Hey Sarah, can you send me the deck?",
            "Hey, make sure you bring the docs.",
            "Hey there, how are you?",
            "Hey, fix it tomorrow please.",
            "Hey, put it on the list. Thanks!",
            "Hey, keep it brief on the call.",
            "Hey, write an email to Sarah about the launch.",
            "Hey, make the button shorter.",
            "Hey, can you summarize that?",
            "They make it short.",
        ]:
            self.assertEqual(worker.split_directives(said), [[said, []]], said)

    def test_scopes_reach_back_to_the_last_sentence_or_everything(self):
        self.assertEqual(worker.split_directives("First thing. Second thing. Hey Dictait, put the last sentence in a table."),
                         [["First thing.", []], ["Second thing.", ["put the last sentence in a table"]]])
        self.assertEqual(worker.split_directives("One. Hey Dictait, bullet that. Two. Hey Dictait, summarize everything."),
                         [["One.\n\nTwo.", ["bullet that", "summarize everything"]]])

    def test_instructions_map_to_tuned_intents(self):
        self.assertEqual(worker.directive_intent(["keep it quick"]), "concise")
        self.assertEqual(worker.directive_intent(["make this a numbered list"]), "numbered")
        self.assertEqual(worker.directive_intent(["summarize that and make it bullet points"]), "summary_bullets")
        self.assertEqual(worker.directive_intent(["turn this into a prompt for Codex"]), "prompt")
        self.assertEqual(worker.directive_intent(["put this in a table"]), "custom")
        self.assertEqual(worker.directive_intent(["make it shorter and more formal"]), "custom")

    def test_instruction_is_followed_and_never_typed(self):
        engine = NoteTaker("I need to meet Maya on Tuesday. Hey Dictait, keep it quick. Also bring the deck.")
        event = self.run_request(engine)
        self.assertEqual(engine.cleaned, [("I need to meet Maya on Tuesday.", "cleanup"), ("Also bring the deck.", "cleanup")])
        self.assertEqual(engine.edits, [("[cleanup] I need to meet Maya on Tuesday.", worker.SHORTER)])
        self.assertEqual(event["text"], "[CLEANUP] I NEED TO MEET MAYA ON TUESDAY. [cleanup] Also bring the deck.")
        self.assertEqual(event["instructions"], 1)
        self.assertNotIn("dictait", event["text"].lower())

    def test_tuned_instruction_uses_its_cleanup_prompt(self):
        engine = NoteTaker("Open the app. Click record. Hey Dictait, number these.")
        self.assertEqual(self.run_request(engine)["text"], "[numbered] Open the app. Click record.")
        self.assertEqual(engine.edits, [])

    def test_unusual_instruction_goes_to_the_editor(self):
        engine = NoteTaker("Rent is 900, food is 300. Hey Dictait, put this in a table.")
        event = self.run_request(engine)
        self.assertEqual(engine.edits, [("[cleanup] Rent is 900, food is 300.", "put this in a table")])
        self.assertEqual(event["text"], "[CLEANUP] RENT IS 900, FOOD IS 300.")

    def test_without_cleanup_instructions_are_still_not_typed(self):
        engine = NoteTaker("Buy milk. Call mom. Hey Dictait, bullet points.", llm=False)
        event = self.run_request(engine, cleanup=False)
        self.assertEqual(event["text"], "- Buy milk.\n- Call mom.")

    def test_lists_start_their_own_paragraph(self):
        engine = NoteTaker("We ship Friday. Hey Dictait, bullet that. Then we rest.")
        engine.clean = lambda text, budget=2.5, smart=None, intent=None: ("- " + text if intent == "bullets" else text, None)
        self.assertEqual(self.run_request(engine)["text"], "- We ship Friday.\n\nThen we rest.")

    def test_natural_points_command_preserves_each_spoken_item(self):
        engine = NoteTaker("Hey Dictait, make this points, one. Make it more accurate, two, make it faster, three. Make it more intuitive.", llm=False)
        result = self.run_request(engine, cleanup=False)
        self.assertEqual(result["text"], "- Make it more accurate\n- Make it faster\n- Make it more intuitive.")

    def test_points_command_inside_dictation_keeps_surrounding_prose(self):
        engine = NoteTaker("We need two changes. Hey Dictait, make this points, first fix spelling. Second check number 3.5. "
                           "New paragraph. The deadline is Friday.", llm=False)
        result = self.run_request(engine, cleanup=False)
        self.assertEqual(result["text"], "We need two changes.\n\n- Fix spelling.\n- Check number 3.5.\n\nThe deadline is Friday.")

    def test_hey_points_with_spoken_items_is_not_a_previous_dictation_edit(self):
        engine = NoteTaker("Hey Dictait, make this points, one, check the logs, two, restart the app.", llm=False)
        result = self.run_request(engine, cleanup=False, previous_output="Earlier text.")
        self.assertEqual(result["text"], "- Check the logs\n- Restart the app.")
        self.assertEqual(engine.edits, [])

    def test_spoken_numbers_stay_prose_without_explicit_list_command(self):
        raw = "First, check the logs. Second, restart the app."
        self.assertEqual(self.run_request(NoteTaker(raw), cleanup=False)["text"], raw)
        ordered = "One. Call Maya. Two, send the file."
        self.assertEqual(self.run_request(NoteTaker(ordered), cleanup=False)["text"], ordered)
        # Explicit wake-word list command creates a list and starts on a new line after text.
        explicit = "Hey Dictait, number these. One. Call Maya. Two, send the file."
        self.assertEqual(self.run_request(NoteTaker(explicit), cleanup=False, context="After this")["text"],
                         "\n1. Call Maya.\n2. Send the file.")
        self.assertEqual(self.run_request(NoteTaker(explicit), cleanup=False, context="After this\n")["text"],
                         "1. Call Maya.\n2. Send the file.")
        self.assertEqual(self.run_request(NoteTaker(explicit), cleanup=False, smart_formatting=False)["text"], explicit)

    def test_polite_list_questions_work_at_either_end_without_cleanup(self):
        for raw, expected in [
            ("Hey Dictait, can you make this points? One, call Maya. Two, send the deck.", "- Call Maya.\n- Send the deck."),
            ("Call Maya. Send the deck. Hey Dictait, could you number these?", "1. Call Maya.\n2. Send the deck."),
            ("Hey Dictait, could you make this a numbered list? Call Dr. Maya; check version 3.5; send the deck.",
             "1. Call Dr. Maya\n2. Check version 3.5\n3. Send the deck."),
            ("Dictait, make this numbered points. One, call Maya. Two, send the deck.", "1. Call Maya.\n2. Send the deck."),
            ("Hey Dictait, bullet points. Call Maya. Send the deck.", "- Call Maya.\n- Send the deck."),
            ("Hey Dictait, numbered list. Call Maya. Send the deck.", "1. Call Maya.\n2. Send the deck."),
            ("Hey Dictait, could you make this a numbered list? Call Maya, send the deck.", "1. Call Maya\n2. Send the deck."),
            ("Dictait, make this numbered points. Call Maya, if she's free.", "1. Call Maya, if she's free."),
        ]:
            with self.subTest(raw=raw):
                self.assertEqual(self.run_request(NoteTaker(raw, llm=False), cleanup=False)["text"], expected)

    def test_spoken_breaks_survive_at_the_edges_of_cleaned_text(self):
        engine = NoteTaker("New line. Call Maya. New paragraph.")
        engine.clean = lambda text: (text.strip(), None)
        self.assertEqual(self.run_request(engine, context="Draft")["text"], "\nCall Maya.\n\n")
        self.assertEqual(self.run_request(NoteTaker("New paragraph.", llm=False))["text"], "\n\n")
        self.assertEqual(self.run_request(NoteTaker("New Line Call Maya New Paragraph"), cleanup=False)["text"],
                         "\nCall Maya\n\n")
        literal = "New line items should be added to the new paragraph"
        self.assertEqual(worker.apply_voice_commands(literal), literal)
        self.assertFalse(worker.valid_edit("Call Maya.\n\nSend the deck.", "Call Maya. Send the deck."))

    def test_points_shorthand_does_not_repeat_duplicate_numbered_lines(self):
        raw = "Dictait, points. 1. Make it accurate. 2. Make it faster. 3. Make it clearer. 3. Make it clearer."
        self.assertEqual(self.run_request(NoteTaker(raw), cleanup=False)["text"],
                         "- Make it accurate.\n- Make it faster.\n- Make it clearer.")

    def test_plain_prose_and_decimal_values_are_not_list_labels(self):
        for raw in ("First impressions matter. Second place can still be good.",
                    "One cup is enough. Two cups is too much.",
                    "Number one hit of the summer. Number two came out in June.",
                    "Bullet points look clear on the page.",
                    "Numbered lists help me stay organized.",
                    "The update is 1.2. The next one is 2.3."):
            self.assertIsNone(worker.format_spoken_list(raw))
        self.assertEqual(worker.format_spoken_list("Hey Dictait, make this points: Number 1, get in at 3.5. Point two, check 2 inputs."),
                         "- Get in at 3.5.\n- Check 2 inputs.")

    def test_follow_up_rewrites_the_last_paste(self):
        engine = NoteTaker("Hey Dictait, make that shorter.")
        event = self.run_request(engine, previous_output=" we will meet maya on tuesday at the office")
        self.assertEqual(event["mode"], "followup")
        self.assertEqual(engine.edits, [("we will meet maya on tuesday at the office", "make that shorter")])
        self.assertEqual(event["text"], " WE WILL MEET MAYA ON TUESDAY AT THE OFFICE")

    def test_follow_up_with_nothing_recent_types_nothing(self):
        event = self.run_request(NoteTaker("Hey Dictait, make that shorter."))
        self.assertEqual((event["mode"], event["text"]), ("followup", ""))

    def test_follow_ups_need_wake_word_and_clear_reference(self):
        self.assertEqual(worker.followup_instruction("Hey Dictait, add a line about the deadline to that."), "add a line about the deadline to that")
        self.assertEqual(worker.followup_instruction("Hey Dictait, turn it into bullets."), "turn it into bullets")
        self.assertIsNone(worker.followup_instruction("Hey, add a line about the deadline to that."))
        self.assertIsNone(worker.followup_instruction("Hey, can you summarize that?"))
        self.assertIsNone(worker.followup_instruction("Hey Dictait, add me to the channel."))
        self.assertIsNone(worker.followup_instruction("Hey Dictait, can you send that file?"))

    def test_smart_formatting_off_types_hey_as_said(self):
        engine = NoteTaker("Hey Dictait, make that shorter.")
        engine.smart_formatting = False
        event = self.run_request(engine, smart_formatting=False, previous_output="text")
        self.assertNotIn("mode", event)
        self.assertEqual(engine.cleaned, [("Hey Dictait, make that shorter.", None)])

    def test_hey_before_an_instruction_over_a_selection_still_edits(self):
        self.assertTrue(worker.looks_like_instruction("Hey, make this shorter."))

    def test_restatements_do_not_corrupt_normal_short_sentences(self):
        fix = worker.resolve_restatements
        for text in [
            "I saw John. I left.",
            "I fixed the bug in the app. The app works.",
            "We shipped the feature today. Shipped it.",
            "Let's check the code. Good code.",
        ]:
            self.assertEqual(fix(text), text, text)

    def test_valid_edit_allows_spoken_heres_icant_numbers_and_hindi(self):
        self.assertTrue(worker.valid_edit("here's the plan for tomorrow", "Here's the plan for tomorrow."))
        self.assertTrue(worker.valid_edit("i can't make it to the meeting", "I can't make it to the meeting."))
        self.assertTrue(worker.valid_edit("Pay 1000 dollars", "Pay 1,000 dollars."))
        self.assertTrue(worker.valid_edit("Meet at five", "Meet at 5."))
        self.assertFalse(worker.valid_edit("Meet at five", "Meet at 6."))
        # Hindi coverage catches dropped words instead of trivially returning 1.0.
        raw_hi = "आज मौसम बहुत अच्छा है और हम शाम को बाजार जाएंगे और खाना खाएंगे।"
        self.assertFalse(worker.valid_edit(raw_hi, "आज मौसम।"))
        self.assertTrue(worker.valid_edit(raw_hi, raw_hi))

    def test_spoken_self_corrections_are_not_negations(self):
        self.assertTrue(worker.valid_edit("Let's meet at five, no, at six.", "Let's meet at six."))
        self.assertTrue(worker.valid_edit("Send it to Bob, no, Alice.", "Send it to Alice."))
        self.assertTrue(worker.valid_edit("Send it to Bob—no, wait, Alice.", "Send it to Alice."))
        self.assertFalse(worker.valid_edit("Did you send it? No. I forgot.", "Did you send it? I forgot."))

    def test_cleanup_preserves_negations_and_allows_expanded_contractions(self):
        self.assertFalse(worker.valid_edit("Do not send the invoice.", "Do send the invoice."))
        self.assertFalse(worker.valid_edit("Maya can attend.", "Maya cannot attend."))
        self.assertFalse(worker.valid_edit("I won't send it, and Sam won't either.", "I’ll send it, and Sam won't either."))
        self.assertTrue(worker.valid_edit("I can’t attend.", "I cannot attend."))
        self.assertTrue(worker.valid_edit("I won't attend.", "I will not attend."))
        self.assertTrue(worker.valid_edit("Pick no. 2.", "Pick number 2."))

    def test_voice_commands_preserve_question_exclamation_and_decimals(self):
        self.assertEqual(worker.apply_voice_commands("Are you coming? New paragraph. Let me know."), "Are you coming?\n\nLet me know.")
        self.assertEqual(worker.apply_voice_commands("Watch out! New line. Next step."), "Watch out!\nNext step.")
        self.assertEqual(worker.apply_voice_commands("Keep this. The version is 3.5. Scratch that."), "Keep this.")
        self.assertEqual(worker.apply_voice_commands("Keep this. Meet Dr. Smith tomorrow. Scratch that."), "Keep this.")

    def test_spoken_punctuation_preserves_literal_mentions(self):
        raw = "Where is the file, question mark. I found it, exclamation point."
        self.assertEqual(worker.apply_voice_commands(raw), "Where is the file? I found it!")
        literal = "The phrase, question mark, appears on the slide."
        self.assertEqual(worker.apply_voice_commands(literal), literal)

    def test_scratch_the_last_line_removes_the_whole_line(self):
        raw = "Keep this. New line. Remove this sentence. Remove this one too. Scratch the last line. Keep the next line."
        self.assertEqual(worker.normalize_dictation(raw), "Keep this.\nKeep the next line.")


class Speaker:
    """Says one fixed transcript and records what cleanup, translation and editing were asked to do."""
    smart_formatting = True
    clean_long = worker.Engine.clean_long
    follow = worker.Engine.follow

    def __init__(self, said, cleaned=None, translated="Translated."):
        self.said = said
        self.cleaned_as = cleaned
        self.translated = translated
        self.llm = object()
        self.cleanup_error = None
        self.context = ""
        self.cleaned, self.translations, self.edits = [], [], []
        self.languages = []

    def transcribe(self, audio, language, previous=""):
        self.languages.append(language)
        return self.said

    def clean(self, text, budget=2.5, smart=None, intent=None):
        self.cleaned.append(text)
        return (self.cleaned_as(text) if self.cleaned_as else text), None

    def translate(self, text):
        self.translations.append(text)
        return self.translated, None

    def edit(self, selection, instruction):
        self.edits.append((selection, instruction))
        return selection, None


CALENDLY = {"trigger": "my calendly", "content": "https://calendly.com/maya/30min"}
SIGNATURE = {"trigger": "signature", "content": "Best,\nMaya\nhttps://maya.dev"}


class SnippetTests(unittest.TestCase):
    def run_request(self, engine, **kwargs):
        with tempfile.TemporaryDirectory() as directory:
            output = io.StringIO()
            request = {"command": "transcribe", "id": "s", "path": str(make_wav(directory)), **kwargs}
            worker.serve(engine, [json.dumps(request)], output)
            return json.loads(output.getvalue().splitlines()[-1])

    def test_snippets_are_bounded(self):
        many = [{"trigger": f"t{i}", "content": "x" * 5000} for i in range(150)]
        snippets = worker.normalize_snippets(many + ["bad", {"trigger": "...", "content": "x"}, {"trigger": "ok", "content": "  "}])
        self.assertEqual(len(snippets), 100)
        self.assertEqual(len(snippets[0]["content"]), 2000)
        self.assertEqual(worker.normalize_snippets("nope"), [])

    def test_a_whole_dictation_trigger_pastes_the_snippet_exactly_without_cleanup(self):
        for said in ["Insert my Calendly.", "my calendly", "Paste, my calendly!", "Please insert my, Calendly."]:
            engine = Speaker(said)
            event = self.run_request(engine, snippets=[CALENDLY, SIGNATURE])
            self.assertEqual((event["mode"], event["text"]), ("snippet", CALENDLY["content"]), said)
            self.assertEqual(engine.cleaned, [])
        engine = Speaker("Signature.")
        engine.memory = Mock(**{"vocabulary.return_value": []})
        event = self.run_request(engine, snippets=[SIGNATURE], context="Thanks for the help.")
        self.assertEqual(event["text"], " Best,\nMaya\nhttps://maya.dev")
        engine.memory.remember.assert_not_called()

    def test_inline_triggers_are_kept_away_from_cleanup(self):
        engine = Speaker("You can book time at my calendly whenever you like.",
                         cleaned=lambda text: text.replace("You can book", "Book").replace("whenever", "when"))
        event = self.run_request(engine, snippets=[CALENDLY])
        self.assertEqual(engine.cleaned, ["You can book time at {{SNIPPET_0}} whenever you like."])
        self.assertEqual(event["text"], "Book time at https://calendly.com/maya/30min when you like.")

    def test_cleanup_that_loses_a_placeholder_falls_back_to_the_spoken_words(self):
        engine = Speaker("Here is my calendly for Friday.", cleaned=lambda text: "Here is the link for Friday.")
        event = self.run_request(engine, snippets=[CALENDLY])
        self.assertEqual(event["text"], "Here is https://calendly.com/maya/30min for Friday.")

    def test_triggers_never_match_inside_words_and_single_words_need_insert(self):
        protect = worker.protect_snippets
        self.assertEqual(protect("Visit mycalendlyx today.", [CALENDLY]), ("Visit mycalendlyx today.", []))
        self.assertEqual(protect("My signature move is a spin.", [SIGNATURE]), ("My signature move is a spin.", []))
        self.assertEqual(protect("Thanks. Insert signature.", [SIGNATURE]), ("Thanks. {{SNIPPET_0}}.", [SIGNATURE["content"]]))
        self.assertIsNone(worker.snippet_for("Send my calendly link", [CALENDLY]))
        self.assertIsNone(worker.restore_snippets("{{SNIPPET_0}} and {{SNIPPET_0}}", ["x"]))
        self.assertEqual(worker.restore_snippets("{{ snippet_0 }}!", ["x"]), "x!")

    def test_long_dictations_expand_triggers_after_their_stretches_are_tidied(self):
        engine = ChunkEngine(["word " * 230 + "then my calendly.", "more words.", "done."])
        with tempfile.TemporaryDirectory() as directory:
            events = run_session(engine, directory, 3, snippets=[CALENDLY])
        self.assertIn("then https://calendly.com/maya/30min.", events[-1]["text"])
        self.assertTrue(events[-1]["text"].endswith("\n\nMore words. done."))  # Joined from tidied stretches.


class UndoAndTranslateTests(unittest.TestCase):
    run_request = SnippetTests.run_request

    def test_undo_that_requires_wake_word_or_explicit_dictation_reference(self):
        for said in ["Hey Dictait, undo that.", "hey dictait, undo that please", "Dictait, undo that.", "Okay, revert my last dictation."]:
            self.assertTrue(worker.is_undo_command(said), said)
        for said in ["Undo that.", "Hey, undo that.", "Please undo that file change and push.", "I want to undo that.", "Hey, undo the migration."]:
            self.assertFalse(worker.is_undo_command(said), said)

    def test_undo_that_asks_the_app_to_remove_the_last_paste(self):
        engine = Speaker("Hey Dictait, undo that.")
        engine.memory = Mock(**{"vocabulary.return_value": []})
        event = self.run_request(engine, previous_output="Sent.")
        self.assertEqual((event["mode"], event["text"]), ("undo", ""))
        self.assertEqual((engine.cleaned, engine.edits), ([], []))
        engine.memory.remember.assert_not_called()
        engine = Speaker("Hey Dictait, undo that.")
        engine.smart_formatting = False
        self.assertNotIn("mode", self.run_request(engine, smart_formatting=False))

    def test_whisper_translation_that_reads_as_english_is_only_tidied(self):
        engine = Speaker("I will reach the office by six.")
        event = self.run_request(engine, task="translate", language="en")
        self.assertEqual(engine.languages, ["auto"])
        self.assertEqual((engine.cleaned, engine.translations), (["I will reach the office by six."], []))
        self.assertEqual(event["text"], "I will reach the office by six.")

    def test_untranslated_speech_goes_to_the_cleanup_model(self):
        for said in ["मैं छह बजे तक ऑफिस पहुंच जाऊंगा।", "Quiero llegar a la oficina mañana temprano con mi hermano."]:
            engine = Speaker(said, translated="I will reach the office by six.")
            event = self.run_request(engine, task="translate", language="hi")
            self.assertEqual(engine.languages, ["hi"])
            self.assertEqual(engine.translations, [said])
            self.assertEqual(event["text"], "I will reach the office by six.")

    def test_translation_skips_spoken_commands_and_snippets(self):
        engine = Speaker("Hey, undo that.")
        event = self.run_request(engine, task="translate", snippets=[CALENDLY])
        self.assertNotIn("mode", event)

    def test_whisper_is_asked_to_translate(self):
        engine = worker.Engine("whisper", memory=False)
        engine.stt = Mock()
        engine.stt.transcribe.return_value = {"language": "hi", "segments": [{"text": "I am coming."}]}
        engine.task = "translate"
        with patch.object(engine, "whisper_single_window", return_value=(None, "hi")):
            self.assertEqual(engine.transcribe(object(), "hi"), "I am coming.")
        self.assertEqual(engine.stt.transcribe.call_args.kwargs["task"], "translate")
        self.assertTrue(worker.looks_english("Can you send me the file by tomorrow?"))
        self.assertFalse(worker.looks_english("Je veux aller au magasin demain matin."))

    def test_cleanup_model_translation_returns_only_the_english(self):
        engine = worker.Engine(memory=False)
        engine.llm = Mock()
        engine.tokenizer = Mock()
        engine.tokenizer.encode.return_value = [1, 2, 3]

        def answer(*args, **kwargs):
            yield SimpleNamespace(text="<dictation>I will come tomorrow.</dictation>", finish_reason="stop")

        modules = {"mlx_lm": SimpleNamespace(stream_generate=answer), "mlx_lm.sample_utils": SimpleNamespace(make_sampler=Mock())}
        with patch.dict(sys.modules, modules):
            self.assertEqual(engine.translate("मैं कल आऊंगा।"), ("I will come tomorrow.", None))
        engine.llm = None
        self.assertEqual(engine.translate("मैं कल आऊंगा।")[0], "मैं कल आऊंगा।")


class AccuracyAndIntentProtectionTests(unittest.TestCase):
    def test_ai_app_long_speech_never_silently_switches_to_bullet_prompt_mode(self):
        engine = worker.Engine(memory=False)
        engine.llm = Mock()
        engine.tokenizer = Mock()
        engine.tokenizer.encode.return_value = list(range(60))
        engine.app_kind = "ai"
        seen_intents = []
        original_prompt = engine.prompt

        def capture_prompt(text, intent="cleanup"):
            seen_intents.append(intent)
            return [1, 2, 3]

        engine.prompt = capture_prompt
        long_speech = (" ".join(["check the accuracy of the transcription engine because it keeps changing my normal words and turning things into bullet points"] * 3)) + "."

        def unchanged(*args, **kwargs):
            yield SimpleNamespace(text="<unchanged>", finish_reason="stop")

        modules = {
            "mlx_lm": SimpleNamespace(stream_generate=unchanged),
            "mlx_lm.sample_utils": SimpleNamespace(make_sampler=Mock()),
        }
        with patch.dict(sys.modules, modules):
            text, warning = engine.clean(long_speech)
        self.assertEqual(seen_intents, ["cleanup"])
        self.assertEqual(text, long_speech)
        self.assertIsNone(warning)
        self.assertIsNotNone(original_prompt)

    def test_valid_edit_blocks_unrequested_bullets_and_hallucinated_rewording(self):
        raw = "What I am seeing is a lot of unwanted polishing and my intent is changed a lot."
        # Unrequested bullet list invented during cleanup must be hard-rejected.
        self.assertFalse(worker.valid_edit(raw, "- Unwanted polishing.\n- Intent changed a lot.", "cleanup", "light"))
        self.assertFalse(worker.valid_edit(raw, "- Unwanted polishing.\n- Intent changed a lot.", "cleanup", "balanced"))
        # Hallucinated / heavily rephrased content words ("polished money", "voices") must be rejected in light mode.
        self.assertFalse(worker.valid_edit(raw, "What I am seeing is a lot of polished money and my voices are changing.", "cleanup", "light"))
        # Faithful punctuation + filler cleanup passes cleanly.
        self.assertTrue(worker.valid_edit("um what i am seeing is a lot of unwanted polishing and my intent is changed a lot",
                                          "What I am seeing is a lot of unwanted polishing, and my intent is changed a lot.",
                                          "cleanup", "light"))

    def test_valid_edit_accepts_compound_numbers_and_unpunctuated_self_corrections(self):
        self.assertTrue(worker.valid_edit("Meet at five, no at six.", "Meet at six.", "cleanup", "light"))
        self.assertTrue(worker.valid_edit("We need twenty five boxes.", "We need 25 boxes.", "cleanup", "light"))
        self.assertTrue(worker.valid_edit("Ship version 2, no, version 3 tomorrow.", "Ship version 3 tomorrow.", "cleanup", "light"))

    def test_delete_this_stays_text_for_ai_and_code_apps(self):
        raw = "Look at line 40. Delete this."
        self.assertEqual(worker.apply_voice_commands(raw), raw)
        self.assertEqual(worker.normalize_dictation("Keep this. Scratch that.", smart=False), "Keep this. Scratch that.")

    def test_selection_edit_ignores_normal_replacement_dictation(self):
        for replacement in [
            "Add a retry button to the settings page.",
            "Fix the bug in worker.py.",
            "Make sure we test on macOS.",
            "Put the config in JSON.",
        ]:
            self.assertFalse(worker.looks_like_instruction(replacement), replacement)
        for edit_cmd in [
            "Make this shorter.",
            "Can we make this sound more confident?",
            "I want this to be more formal.",
            "Translate to Hindi",
            "Hey Dictait, rewrite with bullet points.",
            "Fix grammar",
        ]:
            self.assertTrue(worker.looks_like_instruction(edit_cmd), edit_cmd)

    def test_whisper_prompt_preserves_personal_vocabulary_and_never_slices_mid_word(self):
        personal = [f"CustomTerm{i}" for i in range(15)]
        previous = "This is a long preceding paragraph before the cursor that should never push personal vocabulary off the front of the prompt."
        prompt, kept = worker._build_whisper_prompt(personal, previous)
        self.assertTrue(prompt.startswith("CustomTerm0, CustomTerm1"))
        self.assertIn("CustomTerm0", kept)
        self.assertLessEqual(len(prompt), 460)

    def test_memory_terms_never_overwrite_raw_transcript_or_pollute_whisper_prompt(self):
        engine = worker.Engine("whisper", memory=False)
        engine.stt = Mock()
        engine.stt.transcribe.return_value = {"language": "en", "segments": [{"text": "check accuracy and settings."}]}
        engine.memory = Mock()
        engine.memory.vocabulary.return_value = [{"word": "Accuracy", "alias": ""}, {"word": "Settings", "alias": ""}]
        engine.memory.remember.return_value = "n1"
        engine.memory.stats.return_value = {"terms": 2, "links": 0, "notes": 1}
        with tempfile.TemporaryDirectory() as directory:
            path = make_wav(directory)
            output = io.StringIO()
            req = {"command": "transcribe", "id": "m", "path": str(path), "language": "en", "cleanup": False,
                   "vocabulary": [{"word": "Dictait", "alias": ""}]}
            worker.serve(engine, [json.dumps(req)], output)
            events = [json.loads(line) for line in output.getvalue().splitlines()]
        # Auto-tagged memory terms must NOT enter Whisper's prompt or force-capitalize raw STT.
        prompt_used = engine.stt.transcribe.call_args.kwargs["initial_prompt"]
        self.assertIn("Dictait", prompt_used)
        self.assertNotIn("Accuracy", prompt_used)
        self.assertEqual(events[-2]["text"], "check accuracy and settings.")

    def test_fit_to_context_preserves_proper_nouns_and_days(self):
        # Ubuntu wamerican contains lowercase google. Exercise the same case on macOS.
        with patch("memory.in_dictionary", return_value=True):
            self.assertEqual(worker.fit_to_context("Google announced it.", "I heard that"), " Google announced it.")
        self.assertEqual(worker.fit_to_context("Monday works.", "Let's meet on"), " Monday works.")
        self.assertEqual(worker.fit_to_context("Then we ship.", "We plan and"), " then we ship.")

    def test_session_locks_detected_language_across_chunks(self):
        seen_languages = []

        class LangEngine(ChunkEngine):
            detected_language = None

            def transcribe(self, audio, language, previous=""):
                seen_languages.append(language)
                self.detected_language = "en"
                return next(self.pieces)

        engine = LangEngine(["first chunk.", "second chunk."])
        with tempfile.TemporaryDirectory() as directory:
            paths = [make_wav(directory, name="a.wav"), make_wav(directory, name="b.wav")]
            requests = [
                {"command": "chunk", "id": "lang", "index": 0, "path": str(paths[0]), "language": "auto"},
                {"command": "transcribe", "id": "lang", "path": str(paths[1]), "language": "auto"},
            ]
            output = io.StringIO()
            worker.serve(engine, [json.dumps(r) for r in requests], output)
        self.assertEqual(seen_languages, ["auto", "en"])

if __name__ == "__main__":
    unittest.main()
