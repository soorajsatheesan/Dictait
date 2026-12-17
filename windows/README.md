# Dictait for Windows

Dictait runs on 64-bit Windows 10 and later. Extract the **whole** ZIP, including `_internal`, and open **Dictait.exe**. Windows must allow microphone access for desktop apps. Python is bundled.

1. In **Setup**, download Parakeet for streaming English (about 731 MB), or Whisper Base, Small or Medium for multilingual transcription on stop. After setup the model works offline.
2. Keep Dictait open. Press **Ctrl+Alt+Space** twice to start and stop. Paste with **Ctrl+V**. Use the on-screen button if the shortcut is taken.
3. Open **Studio** with **Ctrl+7**, choose Draft or a prompt section, and click Capture to collect multiple takes. Stop capture before returning to normal clipboard dictation.
4. Add spellings in Vocabulary, e.g. `Suraj => Sooraj`. Import names under Projects or add `Atlas => user profile => UserProfile`. The matched title is sampled when recording starts. Snippets support `{{date}}`, `{{time}}` and `\n`.
5. Enable phonetic matching, developer commands or correction suggestions in Setup. If learning is enabled, paste within five seconds and keep the same field focused while correcting the name. Dictait uses Windows UI Automation to check a supported non-password field after ten seconds. For unsupported apps, use Review edit in Dictation. Approve repeated changes before they affect future text.

Audio is held in memory for each take. Each take is limited to five minutes. The app saves models, rules, spelling pairs and Studio blocks in `%LOCALAPPDATA%\Dictait`. Windows clipboard history and sync settings apply. Updates on GitHub opens the releases page. Replace the app directory to update.

## Run from source

Install Python 3.12 (64-bit), open PowerShell in the repository root, then:

```powershell
py -3.12 -m venv .venv
.\.venv\Scripts\python -m pip install -r windows/requirements.txt
.\.venv\Scripts\python -m windows.app
```

## Package on Windows

`windows/build.ps1` packages a portable ZIP using PyInstaller and checks that the frozen app imports its audio and speech libraries. The Windows and Release workflows run it on GitHub; neither the Python runtime nor models need to be uploaded from a maintainer's computer. Models are downloaded by the user in setup.
