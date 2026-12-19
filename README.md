<p align="center">
  <img src="docs/images/icon.png" width="112" alt="Dictait app icon">
</p>

<h1 align="center">Dictait</h1>

<p align="center">
  <b>Think aloud. Stay in flow.</b> Private dictation that stays live when you switch apps.<br>
  Press <kbd>⌃</kbd> <kbd>Space</kbd> in any app, check code or logs without stopping, and clean text lands at your cursor.<br>
  Speech recognition and cleanup run entirely on your device. No account, no cloud, no subscription.
</p>

<p align="center">
  <a href="https://www.dictait.online"><img alt="Website" src="https://img.shields.io/badge/website-dictait.online-EDEDEE?labelColor=111113"></a>
  <a href="https://github.com/soorajsatheesan/Dictait/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/soorajsatheesan/Dictait?color=222227&label=release&labelColor=111113"></a>
  <img alt="macOS 14+ on Apple Silicon" src="https://img.shields.io/badge/macOS-14%2B%20·%20Apple%20Silicon-111113">
  <img alt="Windows and Linux Studio" src="https://img.shields.io/badge/Windows%20%26%20Linux-Parakeet%20%2B%20Studio-111113">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-111113"></a>
</p>

<p align="center">
  <a href="https://www.dictait.online">
    <img src="docs/images/hero.jpg" width="880" alt="Dictait website — Think aloud. Stay in flow. with the looping launch film">
  </a>
</p>

<p align="center">
  <a href="https://www.dictait.online"><b>Watch the 21-second launch film at dictait.online →</b></a>
</p>

---

## Install

| Platform | Download | Or |
|---|---|---|
| **macOS** (Apple Silicon, macOS 14+) | [Dictait for Mac (.dmg)](https://github.com/soorajsatheesan/Dictait/releases/latest) | the one-line installer below |
| **Linux** (Debian, Ubuntu, Mint) | [Dictait for Linux (.tar.gz)](https://github.com/soorajsatheesan/Dictait/releases/latest) | [Linux version](#linux-version) |
| **Windows** (10+, 64-bit x86) | [Dictait for Windows (.zip)](https://github.com/soorajsatheesan/Dictait/releases/latest) | [Windows setup](#windows-version) |

The release workflow builds macOS, Windows and Linux downloads on GitHub’s servers, with a `SHA256SUMS.txt` beside the files. The Windows and Linux source includes Studio and live Parakeet. Existing downloads may predate these changes. Source is available through [GitHub](https://github.com/soorajsatheesan/Dictait) or a [ZIP](https://github.com/soorajsatheesan/Dictait/archive/refs/heads/main.zip).

**Apple Silicon Mac (M1 or later), macOS 14 Sonoma or later.**

### One line, no prompts

```bash
curl -fsSL https://raw.githubusercontent.com/soorajsatheesan/Dictait/main/install.sh | sh
```

It downloads the latest release from GitHub, checks it against the published SHA-256, installs it in Applications and opens it. Files fetched this way are not quarantined, so macOS opens Dictait without asking.

### Or download the disk image

1. Download **Dictait-x.y.z-mac-arm64.dmg** from the [latest release](https://github.com/soorajsatheesan/Dictait/releases/latest) and drag Dictait into Applications.
2. Open Dictait. macOS says it can’t verify the developer, because Dictait isn’t notarized by Apple yet. Click **Done**.
3. Open **System Settings → Privacy & Security** and click **Open Anyway**. You only do this once; Dictait then clears the flag from the rest of its bundle itself.

### First launch: the setup stage

Dictait opens with a short checklist, and each line ticks itself off:

| Step | What happens |
|---|---|
| **Microphone** | Allow it once. Dictait listens during dictation or when you explicitly start a short mic test. |
| **Paste where you type** | Turn Dictait on under Accessibility so it can paste at your cursor. Without it, your words wait on the clipboard for ⌘V. |
| **Voice models** | Uses Parakeet Unified English 0.6B alone by default. Qwen loads only when grammar cleanup is enabled. Dictait checks `~/Library/Application Support/Dictait/models/` first, then T3 Code’s speech models, and downloads missing weights once. After this, Dictait works offline. |
| **Try it** | Click into any text box, press ⌃ Space, say a sentence, press it again. |

<p align="center"><img src="docs/images/setup.jpg" width="620" alt="The first-run setup checklist"></p>

### Updates

Dictait checks GitHub for new releases now and then (**Settings → Updates**; you can switch it off). When one is out, **Update now** downloads it, verifies the checksum, swaps the app in place and reopens it. Your notes, vocabulary, settings, models and macOS permissions are kept.

---

## What it does

<p align="center"><img src="docs/images/workflow.jpg" width="880" alt="Switch apps. Keep talking. Dictait stays live while moving between Claude and VS Code"></p>

- **Switch apps. Keep talking.** Built-in speech-to-text dies the second you click another window. Dictait stays live at the system level while you switch from Claude to VS Code to read an error or stack trace, then pastes clean text into whichever field is focused when you finish.
- **Dictate anywhere.** Tap ⌃ Space to start and again to finish, or hold for 1.2 seconds to enter hold-to-talk, then let go to finish. The island drops from the notch, shows your live dot-matrix voice and words as you speak, then pastes clean, punctuated text at the cursor. If no text box has focus, the text is copied instead.
- **Talk the way you talk.** “Scratch that” removes the sentence you just said. “New line” and “new paragraph” break the text. Self-corrections like “at five, no, at six” keep only what you meant.
- **Say what you want.** End or start a dictation with “as bullet points”, “number these”, “summarize this”, “format this as an email”, “make this shorter” or “more formal”.
- **Say “hey” to your note-taker.** Mid-dictation, “hey, make bullet points of that”, “hey, keep it quick” or “hey, put this in a table” applies to what you just said, and the instruction itself is never typed. Right after a paste, “hey, make that shorter” rewrites it in place, unless you’ve edited it since.
- **Edit by voice.** Select text in any app, press ⌃ Space and say what to change. Dictait rewrites the selection in place.
- **Follows your cursor.** Finished text goes into whichever field is focused when transcription completes. Switch apps, threads or text boxes while Dictait is working and it pastes at your current cursor. If no text box is focused, your words stay on the clipboard for ⌘V.
- **Fits where you’re typing.** Reads the sentence before your cursor (never saved, never in password fields) so names and flow match, and adapts to the app: a clear request in ChatGPT, Codex, Claude or Claude Code, casual in chat, polished in email, literal in code. In a browser, the tab decides.
- **Voice snippets without cleanup.** Save a meeting link, signature or reply under a phrase in Snippets. Say “insert signature” mid-sentence or copy it from the card. Use `{{date}}` and `{{time}}` for the current local date and time. Standalone snippets skip Notes. Inline expansions are part of the surrounding dictation.
- **Learns your words.** Add names and terms in Vocabulary. Separate alternate spellings in “Often heard as” with a vertical bar, e.g. `Truffa | Truff air`. Personal spellings apply even with cleanup off. The original transcript stays available.
- **Long dictations.** Up to 30 minutes. Dictait transcribes in pieces at your natural pauses while you keep talking, so stopping only waits for the last few seconds.
- **Paste it again.** ⌃ ⌥ V pastes your last dictation; the menu bar keeps the last ten.
- **See where it lands.** The island shows your current app and confirms its name after a verified paste. Copied-text instructions stay visible for longer, with both paste shortcuts. Recording controls stay visible alongside live words; start and finish sounds can be switched off in Settings.
- **Check your microphone.** Settings has a live level test that stops after 15 seconds without retaining audio or sending it for transcription. If no voice comes through during the first six seconds of dictation, the island shows the active mic and a quiet-input tip. Normal pauses never stop a recording.
- **Review a correction.** Select your corrected dictation and press ⌃ ⌥ L, or choose **Review from clipboard** in Settings. Compare “Heard this” with “You meant this”, adjust the phrase, then confirm to teach future grammar cleanup.
- **Practise inside Dictait.** Open **Practice** (⌘5) for tap-to-record, hold-to-talk and voice-editing lessons. Practice dictations bypass Notes and memory; the text box clears when you leave.
- **Your notes, kept.** With Notes & connections enabled, regular dictations become searchable notes, linked by the people, projects and terms in them. Browse them in **Notes** and **Graph**, or open the folder as an Obsidian vault.

<p align="center"><img src="docs/images/notes.jpg" width="880" alt="The Dictait window: notes with their linked terms"></p>

### Models

| Role | Model | Notes |
|---|---|---|
| Speech (optional) | [Whisper Large v3 Turbo, MLX](https://huggingface.co/mlx-community/whisper-large-v3-turbo) | English, Hindi and broad multilingual coverage |
| Speech (default) | [Parakeet Unified English 0.6B, Q8](https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf) | English only |
| Cleanup (optional) | [Qwen3.5 2B, 4-bit MLX](https://huggingface.co/mlx-community/Qwen3.5-2B-4bit) | Grammar, punctuation, fillers, spoken instructions |

Models load once and stay warm in one worker process. On an M-series Mac a short sentence transcribes in under half a second and is cleaned up in well under a second.

### Privacy

- Audio and text are processed on your Mac. Recordings are deleted as soon as they are transcribed, or when cancelled.
- Nothing listens while idle. There is no account and no telemetry.
- The only network use is downloading the models once, and the update check against GitHub (which you can turn off).
- Notes, vocabulary and settings live in `~/Library/Application Support/Dictait/`. Logs never contain what you said.

---

## Studio on Mac

Open **Studio** with **⌘7** in the native Mac app. With the default local Parakeet worker, all six tools work without an LLM.

- **Multi-recording draft**. Select Draft and choose Capture to Draft. Use your normal dictation shortcut across apps. Each recording appends a paragraph. Stop capture to resume normal pasting, then edit and copy the draft.
- **Prompt composer**. Choose Context, Task, Requirements, Constraints or Output as the capture destination. Preview and copy the filled sections together. Draft stays separate.
- **Phonetic memory**. Enable this to match close English spelling variants of capitalized names in Vocabulary. This uses sound and spelling rules. It does not train a voice model.
- **Correction learning**. Enable suggestions and edit a pasted word in place. Dictait checks the same field once after ten seconds, skipping password fields, unsupported editors and pastes over 500 characters. Starting another recording cancels the check. After two matching edits, review the suggestion in Studio. Only approved pairs enter Vocabulary.
- **Project vocabulary**. Enter one rule per line, such as `Atlas => user profile => UserProfile`. The first field matches part of the focused app name, window title, URL or document path. Import project names scans a selected folder locally for filenames and declarations. Review and save the rules. Reimport to pick up later changes.
- **Developer mode**. Dictate a complete phrase such as “function named get user details”, “file name app coordinator dot swift”, “localhost three thousand” or “hex hash double F zero zero double F”. Dictait types the result without executing commands.

Studio saves text, project rules and correction pairs in `~/Library/Application Support/Dictait/studio.json`, independently of Notes. Quitting stops capture. To clear a section, delete its text and save edits. Turning off correction learning removes pending suggestions.

## Build from source

Needs Python 3.11 to 3.13 and Node 20 or later. Or hand [SETUP.md](SETUP.md) to your coding agent.

```bash
git clone https://github.com/soorajsatheesan/Dictait.git
cd Dictait && ./install-macos.sh
```

The installer creates a private Python runtime, downloads the models, builds the app, signs it locally and installs it in `~/Applications`. Re-run it to update.

```bash
./build-macos.sh                         # build dist/Dictait.app without installing
cd desktop && npm install && npm run dev # work on the interface with live reload
dist/Dictait.app/Contents/MacOS/Dictait --preview setup setup.png light      # render a screen
dist/Dictait.app/Contents/MacOS/Dictait --preview hud:recording island.png   # render the island
"$HOME/Library/Application Support/Dictait/runtime/bin/python" -m unittest discover -s macos/tests
```

### Project layout

```text
desktop/                   Electron app: TypeScript, React, Motion
  src/main/                Menu bar, shortcut, worker pipes, settings, paste, updater
  src/main/updater.ts      Updates from GitHub Releases
  src/renderer/src/views/  Setup, Notes, Graph, Vocabulary, Settings
  src/renderer/src/hud/    The island and microphone capture
  native/helper.swift      Shortcut press and release, text near the cursor, ⌘V, microphones, notch
  resources/brand/         The mark and app icon sources
macos/backend/             The local MLX worker (speech, cleanup, memory); JSON over pipes, no ports
macos/tests/               Worker and memory tests
windows/                   Windows launcher, desktop tests and portable ZIP
voice_shortcuts/           Shared Windows and Linux desktop, native speech and Studio
.github/workflows/         Mac checks, Windows packaging, and releases for all platforms
release.sh                 Build the Mac disk image and Linux bundle
install.sh                 Install the latest release (the one-line installer)
install-macos.sh           Build and install from source
```

### Releasing (maintainers)

1. Bump `version` in `desktop/package.json`.
2. Commit and push to `main`.

The **Release** workflow builds the Mac disk image and Linux bundle on an Apple Silicon runner, and a self-contained Windows ZIP on a Windows runner. It publishes `vX.Y.Z` only after all platforms succeed, with `SHA256SUMS.txt` covering all three. Installed Macs offer the update from **Settings → Updates**; the website’s download buttons and the one-line installer pick it up automatically. Windows and Linux updates are installed manually. `./release.sh` packages Mac and Linux locally; the Windows ZIP is packaged by `windows/build.ps1` on Windows.

To attach the first Windows build to the existing v0.5.0 release, run the **Windows** workflow manually with **publish** enabled. It preserves the Mac/Linux checksums and uploads only the Windows ZIP and the small updated checksum file, all from GitHub’s servers. Later version bumps use **Release** for all platforms together.

The app is signed locally (ad hoc) with a stable identity, so macOS keeps its permissions across updates. With an Apple Developer ID, set `DICTAIT_SIGN_IDENTITY` and `DICTAIT_NOTARY_PROFILE` and `release.sh` signs, notarizes and staples, which removes the first-launch prompt.

---

## Windows version

On 64-bit Windows 10 or later, extract the entire Windows ZIP and run **Dictait.exe**. See [Windows instructions](windows/README.md) for running the current source. Open **Setup** to download a model. Use **Ctrl+Alt+Space** to start and stop recording, then **Ctrl+V** to paste. Models and settings are stored in `%LOCALAPPDATA%\Dictait`.

## Linux version

For Ubuntu, Debian or Mint with Python 3.10–3.13, run these commands from the extracted Linux directory or repository. On X11, install `xclip` in place of `wl-clipboard`.

```bash
sudo apt install python3-venv python3-tk libportaudio2 wl-clipboard python3-pyatspi xdotool
python3 -m venv venv
./venv/bin/python -m pip install -r requirements.txt
./enable-autostart.sh
./run_super_i.sh --show
```

The installer creates a Dictait launcher and registers **Super+I** in GNOME. Other desktops can bind that key to the absolute path of `run_super_i.sh`. Open the launcher again to show the resident app. Super+I starts or stops recording and **Ctrl+V** pastes. Models and settings use `$XDG_DATA_HOME/Dictait` or `~/.local/share/Dictait`. A previously cached Whisper Medium model can be reused.

## Studio on Windows and Linux

Choose **Parakeet** for local English streaming (about 731 MB), or **Whisper** for multilingual transcription on stop. After the model download, recognition works offline. Each take lasts up to five minutes. The app releases idle models after three minutes and queues audio during wake-up.

- **Vocabulary** accepts one rule per line, e.g. `Suraj | Soorajj => Sooraj` or `Truffa => Truffaire`. Enable phonetic matching in Setup for nearby spellings of saved names.
- **Projects** matches window titles, such as `Atlas => app coordinator => AppCoordinator`. Import names from a chosen source folder, review the lines and save. Set a project explicitly when a title is unavailable. Linux detection uses xdotool or AT-SPI, so coverage depends on the compositor and application.
- **Developer mode** in Setup converts complete spoken commands such as “camel case user profile” or “localhost three thousand” to text. It never executes them.
- **Studio** opens with **Ctrl+7**. Choose Draft or a prompt section and start capture. Takes append locally until you stop capture. Edit and save each section, then copy the draft or preview and copy the combined prompt. Draft is excluded from the prompt.
- **Snippets** accepts `signature => Best regards,\nYour name`. Say “insert signature” in a sentence or “signature” alone. Use `{{date}}` and `{{time}}` for local timestamps.
- **Correction learning** is opt-in. Paste within five seconds, edit one name and leave the same field focused for ten seconds. Windows UI Automation and Linux AT-SPI support varies by editor. You can also change a word in Dictation and choose **Review edit**. After two matching changes, approve or dismiss the suggestion. Disabling learning clears pending pairs.

Audio stays in memory. Saved drafts, prompts, rules and pending spelling pairs persist locally in `studio.json`. Clipboard history and sync follow OS settings. The Mac-specific Notes graph, Qwen editing, automatic paste and in-app updater are separate features.

---

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Steal our code. Legally.

Fork it. Remix it. Put your own name on the menu bar. Build the thing you wish this did.

Dictait is [MIT licensed](LICENSE): use it, change it, ship it, even sell it. Keep the copyright and license notice with copies or substantial portions of the code. No permission email required. If you make something useful, we’d love to see it in a pull request.

The models and bundled dependencies keep their own licenses. The MIT license for Dictait does not replace the licenses for Whisper, Parakeet, Qwen or those dependencies.
