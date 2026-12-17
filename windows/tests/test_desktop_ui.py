import os
import sys
import tempfile
import unittest
from unittest.mock import Mock
import tkinter as tk
from voice_shortcuts.ui import App, read, write


@unittest.skipUnless(sys.platform in ("win32", "darwin") or os.getenv("DISPLAY"), "Run with Xvfb on Linux")
class DesktopUI(unittest.TestCase):
    def test_capture_copy_and_approve(self):
        with tempfile.TemporaryDirectory() as folder:
            root = tk.Tk()
            self.addCleanup(root.destroy)
            root.withdraw()
            app = App(root, directory=folder, smoke=True)
            root.update()
            app.copy = Mock(return_value=True)
            app.transition("ready", "Ready")
            app.capture()
            for phrase in ("Alpha", "Beta"):
                app.recording = Mock(ended=True)
                app.finish(app.recording, phrase)
            app.copy.assert_not_called()
            self.assertEqual(read(app.block), "Alpha\n\nBeta")
            app.capture()
            app.section.set("Context")
            app.switch(None)
            write(app.block, "Review")
            app.copy_prompt()
            app.copy.assert_called_once_with("Context\nReview")
            app.options["learning"].set(True)
            app.option("learning")
            for _ in range(2):
                app.last = "Suraj"
                write(app.result, "Sooraj")
                app.review()
            self.assertEqual(app.suggestions.get(), "suraj => Sooraj")
            app.resolve(True)
            self.assertEqual(app.studio.render("Suraj"), "Sooraj")
