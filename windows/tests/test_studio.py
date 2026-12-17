from pathlib import Path
import queue
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

from voice_shortcuts.audio import Recording
from voice_shortcuts.platforms import LinuxInstance, observe_paste
from voice_shortcuts.stt import MAX_SECONDS, RATE
from voice_shortcuts.studio import Studio, project_rules


class StudioTests(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name)
        self.s = Studio(self.root)

    def test_exact_phonetic_and_boundaries(self):
        self.s.save(vocabulary="Suraj | Surajh => Sooraj\nTruffa => Truffaire")
        self.assertEqual(self.s.render("SURAJ, Surajh at Truffa."), "Sooraj, Sooraj at Truffaire.")
        self.assertEqual(self.s.render("Trufaire"), "Trufaire")
        self.s.save(phonetic=True)
        self.assertEqual(self.s.render("Surajj and Trufaire"), "Sooraj and Truffaire")
        text = "Surajit @suraj Suraj@example.com https://truffa.com"
        self.assertEqual(self.s.render(text), text)

    def test_overlapping_spellings_never_cascade(self):
        self.s.save(vocabulary="north => North\nnorth star => Polaris\nPolaris => Other")
        self.assertEqual(self.s.render("north star"), "Polaris")

    def test_projects_and_manual_override(self):
        self.s.save(vocabulary="router => Router", projects="Atlas => router => AtlasRouter\nBeta => router => BetaRouter")
        self.assertEqual(self.s.render("router", "ATLAS editor"), "AtlasRouter")
        self.assertEqual(self.s.render("router", "Mail"), "Router")
        self.s.save(project="Beta")
        self.assertEqual(self.s.render("router", "Atlas"), "BetaRouter")

    def test_import_only_selected_sources(self):
        (self.root / "AppCoordinator.swift").write_text("func readUserData() {}")
        (self.root / "vendor").mkdir()
        (self.root / "vendor" / "HiddenCode.js").write_text("class DoNotImport {}")
        names = project_rules(self.root)
        self.assertIn("app coordinator => AppCoordinator", names)
        self.assertIn("read user data => readUserData", names)
        self.assertNotIn("HiddenCode", names)
        self.assertNotIn("DoNotImport", names)

    def test_developer_commands_are_whole_phrases(self):
        self.assertEqual(self.s.render("NPM run dev."), "NPM run dev.")
        self.s.save(developer=True)
        for raw, expected in [
            ("Create a function called get user details.", "getUserDetails()"),
            ("File name app coordinator dot swift", "app_coordinator.swift"),
            ("Hex hash double F zero zero double F", "#FF00FF"),
            ("Margin sixteen pixels.", "margin: 16px;"),
            ("NPM run dev.", "npm run dev"), ("localhost three thousand", "localhost:3000"),
            ("Local host 3,000", "localhost:3000"), ("snake case user profile", "user_profile"),
            ("I said git status.", "I said git status."), ("localhost 70000", "localhost 70000")
        ]:
            with self.subTest(raw=raw):
                self.assertEqual(self.s.render(raw), expected)

    def test_snippets_keep_verbatim_spelling(self):
        self.s.save(vocabulary="Suraj => Sooraj", snippets="signature => Suraj LLC\\n{{date}} {{time}}\nmy calendar => https://example.org")
        self.assertRegex(self.s.render("Suraj, insert signature."), r"^Sooraj, Suraj LLC\n\d{4}-\d\d-\d\d \d\d:\d\d\.$")
        self.assertEqual(self.s.render("This signature matters."), "This signature matters.")
        self.assertEqual(self.s.render("Please paste my calendar."), "https://example.org")

    def test_corrections_are_opt_in_and_repeat_only(self):
        old, new = "Hi Suraj", "Hi Sooraj"
        self.s.learn(old, new)
        self.assertFalse(self.s.path.exists())
        self.s.save(learning=True)
        self.assertIsNone(self.s.learn(old, new))
        self.assertIsNone(self.s.learn(old, "Hi Sooraj tomorrow"))
        self.assertEqual(self.s.learn(old, new), "suraj => Sooraj")
        self.assertEqual(self.s.render(old), old)
        self.assertNotIn("Hi ", self.s.path.read_text())
        self.s.save(learning=False)
        self.assertEqual(self.s.data["corrections"], {})

    def test_drafts_and_prompts_survive_restart_without_capture(self):
        self.s.capture = "Draft"
        self.s.append("First")
        self.s.append("Second")
        self.s.store("Output", "Markdown")
        self.s.store("Context", "Example")
        restored = Studio(self.root)
        self.assertEqual(restored.capture, "")
        self.assertEqual(restored.data["blocks"]["Draft"], "First\n\nSecond")
        self.assertEqual(restored.prompt(), "Context\nExample\n\nOutput\nMarkdown")

    def test_bad_rules_do_not_overwrite_preferences(self):
        self.s.save(vocabulary="Suraj => Sooraj")
        for bad in ("bad line", " => x", "a => "):
            with self.assertRaises(ValueError):
                self.s.save(vocabulary=bad)
        self.assertEqual(Studio(self.root).render("Suraj"), "Sooraj")

    @patch("voice_shortcuts.platforms.field")
    def test_paste_verification(self, field):
        cancel = Mock()
        cancel.wait.return_value = cancel.is_set.return_value = False
        for dest in ("same", "different"):
            field.side_effect = [("same", -1, 9, "hey Suraj"), (dest, 4, 10, "Sooraj")]
            events = queue.Queue()
            observe_paste("Suraj", cancel, events)
            self.assertEqual(events.empty(), dest != "same")
            if dest == "same":
                self.assertEqual(events.get()[1][1:], ("Suraj", "Sooraj"))

    def test_stop_drains_tail_once_and_honors_limit(self):
        events = queue.Queue()
        recording = Recording(Mock(), events)
        recording.samples = RATE * MAX_SECONDS - 2
        recording.audio(b"abcdef", 3, None, False)
        self.assertEqual(events.get_nowait(), ("limit", recording))
        recording.stop()
        recording.stop()
        recording.audio(b"xx", 1, None, False)
        self.assertEqual(recording.frames.get_nowait(), b"abcd")
        self.assertIsNone(recording.frames.get_nowait())
        self.assertTrue(recording.frames.empty())

    @unittest.skipIf(sys.platform == "win32", "Unix desktop socket")
    def test_single_resident_instance(self):
        primary = LinuxInstance(self.root, b"show")
        self.addCleanup(primary.close)
        self.assertTrue(primary.owner)
        for command in (b"toggle", b"show"):
            self.assertFalse(LinuxInstance(self.root, command).owner)
            self.assertEqual(primary.receive(), command)
        self.assertIsNone(primary.receive())
        primary.close()
        self.assertFalse(primary.path.exists())
