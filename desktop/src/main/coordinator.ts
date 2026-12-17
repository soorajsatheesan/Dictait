import { app, clipboard, globalShortcut, shell, systemPreferences } from 'electron'
import { spawn } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { EventEmitter } from 'node:events'
import { mkdirSync, readdirSync, statSync, writeFile, writeFileSync } from 'node:fs'
import { basename, dirname, join } from 'node:path'
import {
  HOLD_TO_TALK_MS, MAX_DICTATION_SECONDS, SNIPPET_CHARS, SNIPPET_LIMIT, TRIGGER_CHARS, type AppState, type HistoryEntry, type Microphone,
  type Phase, type RecorderOptions, type CorrectionDraft, type Destination, type Settings, type Snippet, type Suggestion, type Tones,
  type UpdateStatus, type VocabularyEntry, type WordResult
} from '@shared/types'
import {
  ACTION_NAMES, checkShortcut, DEFAULT_SHORTCUTS, sameShortcut, shortcutAccelerator, shortcutKeys, shortcutName,
  type ShortcutAction, type Shortcuts
} from '@shared/shortcuts'
import { getMemoryStats, readArchive, saveNativeDictation } from './archive'
import { NativeHelper, type FocusInfo, type HotKeySpec, type MediaHold, type Replacement } from './helper'
import { loadPersonal, newID, savePersonal, type Personalization } from './personal'
import { SUPPORT } from './paths'
import {
  audioSeconds, deleteRecording, keepRecording, listRecordings, recordingFiles, recoverInterrupted, removeFiles, writePending
} from './recovery'
import { loadSettings, saveSettings, type Stored } from './settings'
import { ModelWorker, type WorkerEvent } from './worker'

export type RecorderStopResult = Buffer | { path: string; bytes: number } | null

/** Audio capture lives in native dictait-helper (or the indicator's renderer fallback). */
export interface RecorderBridge {
  start(options: RecorderOptions): Promise<void>
  stop(): Promise<RecorderStopResult>
  cancel(): void
}

/** What the island shows besides the phase. */
export interface LiveState {
  live: string
  note: string
  holding: boolean
  holdStartedAt: number | null
  editing: boolean
  /** Recording with the translate shortcut. */
  translating: boolean
  appName: string
  destination: Destination | null
  deliveredTo: Destination | null
  microphone: string
  micQuiet: boolean
}

/** Valid 44-byte 16 kHz mono 16-bit PCM WAV with 0 samples, used to finalize an already-chunked session. */
function emptyWAV(): Buffer {
  const buffer = Buffer.alloc(44)
  buffer.write('RIFF', 0, 'ascii')
  buffer.writeUInt32LE(36, 4)
  buffer.write('WAVE', 8, 'ascii')
  buffer.write('fmt ', 12, 'ascii')
  buffer.writeUInt32LE(16, 16)
  buffer.writeUInt16LE(1, 20)
  buffer.writeUInt16LE(1, 22)
  buffer.writeUInt32LE(16_000, 24)
  buffer.writeUInt32LE(32_000, 28)
  buffer.writeUInt16LE(2, 32)
  buffer.writeUInt16LE(16, 34)
  buffer.write('data', 36, 'ascii')
  buffer.writeUInt32LE(0, 40)
  return buffer
}

/** Which tone applies in which app, by bundle identifier. */
const toneApps: Record<keyof Tones, RegExp> = {
  ai: /^(com\.openai\.chat|com\.openai\.codex|com\.anthropic\.claudefordesktop|com\.t3tools\.t3code|com\.google\.GeminiMacOS|ai\.perplexity\.mac)$/,
  messaging: /^(com\.apple\.MobileSMS|com\.tinyspeck\.slackmacgap|net\.whatsapp\.WhatsApp|desktop\.WhatsApp|com\.hnc\.Discord|ru\.keepcoder\.Telegram|org\.telegram\.desktop|com\.facebook\.archon|com\.microsoft\.teams2?|us\.zoom\.xos|com\.apple\.iChat)$/,
  email: /^(com\.apple\.mail|com\.microsoft\.Outlook|com\.readdle\.smartemail-Mac|com\.superhuman\.electron|it\.bloop\.airmail2|com\.mimestream\.Mimestream)$/,
  code: /^(com\.microsoft\.VSCode|com\.todesktop\.230313mzl4w4u92|com\.apple\.dt\.Xcode|com\.jetbrains\..*|com\.apple\.Terminal|com\.googlecode\.iterm2|dev\.warp\.Warp-Stable|com\.sublimetext\.4|dev\.zed\.Zed|com\.exafunction\.windsurf|com\.mitchellh\.ghostty)$/,
  docs: /^(com\.apple\.Notes|notion\.id|md\.obsidian|com\.microsoft\.Word|com\.apple\.iWork\.Pages|com\.apple\.TextEdit|net\.shinyfrog\.bear|com\.craft\.craft|com\.ulyssesapp\.mac)$/
}

/** In a browser the tab decides, by its window title. */
const browsers = /^(com\.apple\.Safari|com\.google\.Chrome|com\.brave\.Browser|company\.thebrowser\.(Browser|dia)|org\.mozilla\.firefox|com\.microsoft\.edgemac|com\.operasoftware\.Opera|com\.vivaldi\.Vivaldi|ai\.perplexity\.comet)$/
const tabURLs: [keyof Tones, RegExp][] = [
  ['ai', /(?:^|\/\/|\.)(chatgpt\.com|chat\.openai\.com|claude\.ai|gemini\.google\.com|perplexity\.ai|t3\.chat|grok\.com|copilot\.microsoft\.com|poe\.com)\b/i],
  ['email', /(?:^|\/\/|\.)(mail\.google\.com|outlook\.(?:live|office|office365)\.com|mail\.proton\.me|fastmail\.com|mail\.superhuman\.com|app\.hey\.com)\b/i],
  ['messaging', /(?:^|\/\/|\.)(app\.slack\.com|web\.whatsapp\.com|discord\.com|web\.telegram\.org|teams\.microsoft\.com|messenger\.com)\b/i],
  ['code', /(?:^|\/\/|\.)(github\.com|gitlab\.com|linear\.app)\b/i],
  ['docs', /(?:^|\/\/|\.)(docs\.google\.com|notion\.so|notion\.site|coda\.io|paper\.dropbox\.com)\b/i]
]
const tabTitles: [keyof Tones, RegExp][] = [
  ['ai', /\b(ChatGPT|Claude|Gemini|Perplexity|Codex|T3 Chat|Grok|Copilot)\b/i],
  ['email', /\b(Gmail|Outlook|Proton Mail|Fastmail|Superhuman|Hey\.com)\b|\bInbox\b/i],
  ['messaging', /\b(Slack|WhatsApp|Discord|Messenger|Telegram|Microsoft Teams)\b/i],
  ['docs', /\b(Google Docs|Notion|Confluence|Coda|Dropbox Paper|Quip)\b/i]
]
/** A terminal running an AI coding agent: Claude Code marks its title with ✳. */
const agentTitles = /✳|\b(claude|codex|gemini|aider|opencode)\b/i

/** The kind of app the text is going into, for its tone and how Dictait writes there. */
export function appKind(bundle: string, title = '', url = ''): keyof Tones | '' {
  if (browsers.test(bundle)) {
    if (url) {
      const fromURL = tabURLs.find(([, pattern]) => pattern.test(url))?.[0]
      if (fromURL) return fromURL
    }
    return tabTitles.find(([, pattern]) => pattern.test(title))?.[0] ?? ''
  }
  for (const [kind, pattern] of Object.entries(toneApps) as [keyof Tones, RegExp][]) {
    if (pattern.test(bundle)) return kind === 'code' && agentTitles.test(title) ? 'ai' : kind
  }
  return ''
}

const GENERIC_PATH_SEGMENTS = new Set([
  'users', 'desktop', 'documents', 'downloads', 'projects', 'code', 'dev', 'src', 'app', 'lib', 'out',
  'dist', 'build', 'bin', 'main', 'index', 'public', 'private', 'var', 'tmp', 'home', 'volumes'
])

/** Ephemeral file and project names from the focused IDE/editor window; never persisted to memory. */
export function extractContextTerms(target: FocusInfo | null): string[] {
  if (!target || target.secure) return []
  const found: string[] = []
  const push = (value: string) => {
    const clean = value.trim()
    if (clean.length < 3 || clean.length > 60) return
    if (GENERIC_PATH_SEGMENTS.has(clean.toLowerCase())) return
    found.push(clean)
  }
  if (target.window) {
    for (const match of target.window.matchAll(/\b[\w.-]+\.(?:ts|tsx|js|jsx|cjs|mjs|py|swift|rs|go|md|json|yml|yaml|css|html|sh|sql)\b/gi)) {
      push(match[0])
      push(match[0].replace(/\.[^.]+$/, ''))
    }
  }
  if (target.document) {
    try {
      const decoded = target.document.startsWith('file://')
        ? decodeURIComponent(target.document.replace(/^file:\/\//, ''))
        : target.document
      if (decoded.startsWith('/')) {
        const file = basename(decoded)
        push(file)
        push(file.replace(/\.[^.]+$/, ''))
        let dir = dirname(decoded)
        for (let depth = 0; depth < 3 && dir && dir !== '/'; depth++) {
          push(basename(dir))
          dir = dirname(dir)
        }
        const parent = dirname(decoded)
        try {
          for (const entry of readdirSync(parent).slice(0, 40)) {
            if (entry.startsWith('.') || entry === 'node_modules') continue
            push(entry)
            if (found.length >= 24) break
          }
        } catch { /* directory unreadable or synthetic */ }
      }
    } catch { /* malformed file URL */ }
  }
  return [...new Set(found)].slice(0, 20)
}

/** "Hey, make that shorter" works on the last dictation for this long after it was pasted. */
const FOLLOW_UP_MS = 2 * 60 * 1000

export class Coordinator extends EventEmitter {
  stored: Stored = loadSettings()
  personal: Personalization = loadPersonal()
  private personalMtime = -1
  private diagTimer: NodeJS.Timeout | null = null
  private archiveTimer: NodeJS.Timeout | null = null
  state: AppState
  readonly live: LiveState = { live: '', note: '', holding: false, holdStartedAt: null, editing: false, translating: false, appName: '',
    destination: null, deliveredTo: null, microphone: '', micQuiet: false }
  recorder: RecorderBridge | null = null
  onToggleRequested: () => void = () => {}
  onCorrectionRequested: () => void = () => {}
  onNotice: (title: string, detail: string) => void = () => {}
  /** Answers whether Dictait's own window has a text field in focus, when it is the active app. */
  ownFocus: () => Promise<boolean | null> = async () => null
  ownPractice: () => Promise<boolean> = async () => false
  readonly helper = new NativeHelper()
  private worker = new ModelWorker()
  private requestID: string | null = null
  /** The current dictation's audio, in the order it was spoken. Deleted once its words are delivered. */
  private audioFiles: string[] = []
  private audioID: string | null = null
  private audioBytes = 0
  private audioStartedAt = 0
  /** A piece of the current dictation could not be transcribed, so its audio is kept even on success. */
  private pieceFailed = false
  /** The current recording (or retry) pastes English, whatever language was spoken. */
  private translating = false
  /** The kept recording being transcribed again. */
  private retrying: string | null = null
  /** A retry waiting for the models to reload. */
  private queuedRetry: string | null = null
  private watchdog: NodeJS.Timeout | null = null
  private ticker: NodeJS.Timeout | null = null
  private cleanupAvailable = false
  private lastToggle = 0
  private recordingToken = 0
  private deliveryToken = 0
  /** The worker session for the current recording; long dictations send pieces under it. */
  private session: string | null = null
  private pieces = 0
  /** Recording-time context, selection and tone; delivery always uses the current focus. */
  private target: FocusInfo | null = null
  private targetReady: Promise<void> = Promise.resolve()
  private recorderStarting: Promise<void> = Promise.resolve()
  private pressedAt = 0
  private pressStarted = false
  private holdTimer: NodeJS.Timeout | null = null
  private bluetoothTipShown = false
  private practicing = false
  private audibleFrames = 0
  private micTestTimer: NodeJS.Timeout | null = null
  private micTestToken = 0
  private recordingWasHold = false
  /** The last dictation pasted where it started, for spoken follow-ups. */
  private lastPasted: { text: string; at: number } | null = null
  /** Shortcuts registered with Electron because the native helper did not answer, by action. */
  private fallbacks = new Map<ShortcutAction, string>()
  /** Shortcuts are off while the window records a new one; this timer turns them back on. */
  private capturing: NodeJS.Timeout | null = null
  private shortcutNotice = ''
  /** The current recording's volume or playback change, resolved with how to undo it. */
  private mediaHold: Promise<MediaHold | null> | null = null
  /** Media requests run one after another, so a quick restart never saves an already lowered volume. */
  private mediaQueue: Promise<unknown> = Promise.resolve()
  /** A change made and not yet undone, for undoing it synchronously while quitting. */
  private mediaHeld: MediaHold | null = null

  constructor() {
    super()
    this.state = {
      phase: 'preparing', message: 'Loading your local models…', notice: '', recordingStartedAt: null,
      transcript: '', rawTranscript: '', timing: '', detectedLanguage: this.stored.detectedLanguage,
      microphoneAllowed: false, accessibilityAllowed: false, shortcutRegistered: false, correctionShortcutRegistered: false,
      launchAtLogin: false, loginNeedsApproval: false, rememberedTerms: 0,
      settings: this.settings, vocabulary: this.personal.vocabulary, snippets: this.personal.snippets, recovered: [],
      history: [], download: null, version: app.getVersion(),
      update: { phase: 'idle', version: '', notes: '', progress: 0, error: '', checkedAt: null },
      correction: null, microphoneName: '', micTestActive: false, practiceCompleted: []
    }
  }

  get settings(): Settings {
    const { backend, language, cleanup, cleanupLevel, cleanupModel, autoPaste, smartFormatting, writingStyle, memoryMode, learnCorrections, appearance,
      useContext, voiceEdits, appTones, tones, microphone, setupDone, autoUpdate, feedbackSounds, shortcuts, whileRecording } = this.stored
    return { backend, language, cleanup, cleanupLevel, cleanupModel, autoPaste, smartFormatting, writingStyle, memoryMode, learnCorrections, appearance,
      useContext, voiceEdits, appTones, tones: { ...tones }, microphone, setupDone, autoUpdate, feedbackSounds, shortcuts: { ...shortcuts }, whileRecording }
  }

  /** “Control–Space”, “Right Command”: the dictation shortcut, for messages. */
  get shortcutName(): string {
    return shortcutName(this.stored.shortcuts.dictate)
  }

  /** The shortcut that finishes the current recording. */
  private get finishName(): string {
    return shortcutName(this.stored.shortcuts[this.translating ? 'translate' : 'dictate'])
  }

  start(): void {
    this.helper.on('hotkey', (name: string, down: boolean, focus: FocusInfo | null, at: number) => this.hotkey(name, down, focus, at))
    this.helper.on('hotkey-cancel', (name: string) => this.hotkeyCancelled(name))
    this.helper.on('disconnected', () => {
      this.pressedAt = 0
      this.pressStarted = false
      if (this.holdTimer) clearTimeout(this.holdTimer)
      this.setLive({ holding: false, holdStartedAt: null })
    })
    this.helper.on('hotkeys-registered', (registered: Record<string, boolean>) => this.applyHotkeyStatus(registered))
    this.helper.start()
    void this.registerShortcut()
    this.refreshPermissions()
    // Only a packaged app registers itself; a development build must not become a login item.
    if (app.isPackaged && !this.stored.configuredLogin) {
      this.setLaunchAtLogin(true)
      if (this.state.launchAtLogin || this.state.loginNeedsApproval) this.store({ configuredLogin: true })
    }
    this.worker.onEvent = (event) => this.handle(event)
    recoverInterrupted()
    this.refreshRecovered()
    this.reloadModels()
  }

  /** Surface a short HUD notification from non-window triggers (tray or failed shortcut). */
  notify(title: string, detail: string): void {
    this.onNotice(title, detail)
  }

  /** The updater reports here, so the window and the menu show the same status. */
  setUpdate(patch: Partial<UpdateStatus>): void {
    this.update({ update: { ...this.state.update, ...patch } })
  }

  private update(patch: Partial<AppState>): void {
    Object.assign(this.state, patch)
    this.emit('state', this.state)
  }

  private setLive(patch: Partial<LiveState>): void {
    Object.assign(this.live, patch)
    this.emit('live')
  }

  setDestination(destination: Destination | null): void {
    const previous = this.live.destination
    if (previous?.app === destination?.app && previous?.appName === destination?.appName && previous?.editable === destination?.editable && previous?.icon === destination?.icon) return
    this.setLive({ destination })
  }

  private store(patch: Partial<Stored>): void {
    Object.assign(this.stored, patch)
    saveSettings(this.stored)
  }

  setPhase(phase: Phase, message: string): void {
    if (phase !== 'recording' && globalShortcut.isRegistered('Escape')) globalShortcut.unregister('Escape')
    this.state.phase = phase
    this.state.message = message
    this.writeDiagnostics()
    this.emit('state', this.state)
    this.emit('phase')
  }

  private get isLiteralParakeet(): boolean {
    return this.stored.backend === 'parakeet' && !this.stored.cleanup && !this.stored.smartFormatting && !this.translating
  }

  private refreshPersonalIfChanged(): void {
    try {
      const mtime = statSync(join(SUPPORT, 'personalization.json')).mtimeMs
      if (mtime === this.personalMtime) return
      this.personalMtime = mtime
      this.personal = loadPersonal()
    } catch {
      this.personalMtime = -1
      this.personal = loadPersonal()
    }
  }

  private scheduleArchiveRefresh(): void {
    if (this.archiveTimer) clearTimeout(this.archiveTimer)
    this.archiveTimer = setTimeout(() => {
      this.archiveTimer = null
      this.emit('archive')
    }, 150)
    this.archiveTimer.unref?.()
  }

  private playCue(name: string): void {
    if (!this.stored.feedbackSounds) return
    if (this.helper.playSound?.(name)) return
    playSound(name)
  }

  private writeDiagnostics(): void {
    if (this.diagTimer) clearTimeout(this.diagTimer)
    this.diagTimer = setTimeout(() => {
      this.diagTimer = null
      // Local troubleshooting only: never include audio, dictated text or app destinations.
      const payload = JSON.stringify({
        accessibility_allowed: this.state.accessibilityAllowed, backend: this.stored.backend, cleanup_ready: this.cleanupAvailable,
        launch_at_login: this.state.launchAtLogin, login_needs_approval: this.state.loginNeedsApproval,
        memory_mode: this.stored.memoryMode, microphone_allowed: this.state.microphoneAllowed, phase: this.state.phase,
        remembered_terms: this.state.rememberedTerms, shortcut_registered: this.state.shortcutRegistered,
        correction_shortcut_registered: this.state.correctionShortcutRegistered, microphone_test_active: this.state.micTestActive
      }, null, 2)
      const dest = join(SUPPORT, 'status.json')
      try {
        mkdirSync(SUPPORT, { recursive: true })
        if (typeof writeFile === 'function') writeFile(dest, payload, () => { /* best effort */ })
        else writeFileSync(dest, payload)
      } catch { /* diagnostics are best effort */ }
    }, 50)
    this.diagTimer.unref?.()
  }

  // MARK: Shortcuts

  /** The configured shortcuts (tap or hold to dictate), through the native helper; Electron as a fallback. */
  async registerShortcut(): Promise<Record<string, boolean>> {
    if (this.capturing) return {}
    this.dropFallbacks()
    const { shortcuts } = this.stored
    const registered = await this.helper.registerHotkeys(hotkeySpecs(shortcuts))
    if (this.capturing) return registered
    // If the native helper is unavailable (no answer for a shortcut), register Electron fallbacks.
    // A shortcut the helper could not register is taken, and Electron would fail the same way.
    const run: Record<ShortcutAction, () => void> = {
      dictate: () => this.toggleRecording(), translate: () => this.toggleRecording(false, null, true),
      pasteLast: () => void this.pasteLast(), undoLast: () => void this.undoLast(true), retryLast: () => void this.retryFromShortcut(),
      learnCorrection: () => void this.previewCorrection(null, true)
    }
    for (const action of Object.keys(run) as ShortcutAction[]) {
      const accelerator = shortcutAccelerator(shortcuts[action])
      if (action in registered || !accelerator) continue
      try { if (globalShortcut.register(accelerator, run[action])) this.fallbacks.set(action, accelerator) } catch { /* unsupported key */ }
    }
    this.applyHotkeyStatus(registered)
    return registered
  }

  private dropFallbacks(): void {
    for (const accelerator of this.fallbacks.values()) {
      if (globalShortcut.isRegistered(accelerator)) globalShortcut.unregister(accelerator)
    }
    this.fallbacks.clear()
  }

  private applyHotkeyStatus(registered: Record<string, boolean>): void {
    if (this.capturing) return
    const dictate = this.stored.shortcuts.dictate
    const ok = registered.dictate === true || this.fallbacks.has('dictate')
    const advice = !ok ? dictate.kind === 'modifier'
      ? `Dictait can’t watch ${this.shortcutName}. Allow Dictait in Privacy & Security → Accessibility, then click Retry shortcut.`
      : sameShortcut(dictate, DEFAULT_SHORTCUTS.dictate)
        ? 'Control–Space is in use. Choose another shortcut in Settings, or in Keyboard → Keyboard Shortcuts → Input Sources, turn off that shortcut, then click Retry shortcut.'
        : `${this.shortcutName} is in use by macOS or another app. Choose another shortcut in Settings.`
      : ''
    let notice = this.state.notice
    if (this.shortcutNotice && notice === this.shortcutNotice) notice = ''
    if (advice) notice = advice
    this.shortcutNotice = advice
    this.update({ shortcutRegistered: ok, notice, correctionShortcutRegistered: registered.learnCorrection === true || this.fallbacks.has('learnCorrection') })
    this.writeDiagnostics()
  }

  /** Change one shortcut. One that macOS or another app already owns is refused, keeping the old one. */
  async setShortcut(action: ShortcutAction, value: unknown): Promise<WordResult> {
    if (!Object.hasOwn(DEFAULT_SHORTCUTS, action)) return { ok: false, feedback: 'Unknown shortcut.' }
    const checked = checkShortcut(value, action === 'dictate')
    if ('error' in checked) return { ok: false, feedback: checked.error }
    const { shortcut } = checked
    const previous = this.stored.shortcuts[action]
    const clash = (Object.keys(this.stored.shortcuts) as ShortcutAction[])
      .find((other) => other !== action && sameShortcut(this.stored.shortcuts[other], shortcut))
    if (clash) return { ok: false, feedback: `${shortcutName(shortcut)} is already set for “${ACTION_NAMES[clash]}”.` }
    if (this.capturing) { clearTimeout(this.capturing); this.capturing = null }
    const apply = (next: Shortcuts) => {
      this.store({ shortcuts: next })
      this.update({ settings: this.settings })
    }
    apply({ ...this.stored.shortcuts, [action]: shortcut })
    const registered = await this.registerShortcut()
    if (registered[action] === true || this.fallbacks.has(action)) {
      this.emit('settings', { shortcuts: this.stored.shortcuts })
      return { ok: true, feedback: '' }
    }
    apply({ ...this.stored.shortcuts, [action]: previous })
    await this.registerShortcut()
    return { ok: false, feedback: shortcut.kind === 'modifier'
      ? `Dictait can’t watch ${shortcutName(shortcut)} yet. Allow Dictait in Privacy & Security → Accessibility.`
      : `${shortcutName(shortcut)} is already used by macOS or another app. Try a different one.` }
  }

  /** While the window records a new shortcut, the current ones must not fire or swallow the keys. */
  captureShortcut(active: boolean): void {
    if (active) {
      if (this.capturing) clearTimeout(this.capturing)
    if (this.diagTimer) clearTimeout(this.diagTimer)
    if (this.archiveTimer) clearTimeout(this.archiveTimer)
      // Back on after 30 seconds even if the window never reports back.
      this.capturing = setTimeout(() => this.captureShortcut(false), 30_000)
      this.dropFallbacks()
      void this.helper.registerHotkeys([])
      return
    }
    if (!this.capturing) return
    clearTimeout(this.capturing)
    this.capturing = null
    void this.registerShortcut()
  }

  /** A lone modifier turned out to be part of a shortcut such as ⌘C: undo the start it caused. */
  private hotkeyCancelled(name: string): void {
    if (name !== 'dictate') return
    if (this.holdTimer) clearTimeout(this.holdTimer)
    const started = this.pressStarted
    this.pressedAt = 0
    this.pressStarted = false
    this.setLive({ holding: false, holdStartedAt: null })
    if (started && this.state.phase === 'recording') this.cancelRecording()
  }

  /** Tap to start, tap to finish; or hold while talking and let go to finish. */
  private hotkey(name: string, down: boolean, focus: FocusInfo | null = null, at = Date.now()): void {
    if (name === 'pasteLast') { if (down) void this.pasteLast(); return }
    if (name === 'undoLast') { if (down) void this.undoLast(true); return }
    if (name === 'retryLast') { if (down) void this.retryFromShortcut(); return }
    if (name === 'learnCorrection') { if (down) void this.previewCorrection(focus, true); return }
    if (name !== 'dictate' && name !== 'translate') return
    if (down) {
      // Ignore key auto-repeat until release; recover if a missed key-up left pressedAt stale while idle.
      if (this.pressedAt && !(this.state.phase === 'ready' && at - this.pressedAt > 15_000)) return
      this.pressedAt = at
      this.pressStarted = false
      this.onToggleRequested()
      if (this.state.phase === 'recording') { void this.stopRecording(); return }
      if (this.state.phase !== 'ready') return
      this.pressStarted = true
      this.toggleRecording(true, focus, name === 'translate')
      this.setLive({ holdStartedAt: this.pressedAt })
      if (this.holdTimer) clearTimeout(this.holdTimer)
      this.holdTimer = setTimeout(() => {
        if (this.pressStarted && this.state.phase === 'recording') { this.recordingWasHold = true; this.setLive({ holding: true }) }
      }, Math.max(0, HOLD_TO_TALK_MS - (Date.now() - this.pressedAt)))
      return
    }
    if (this.holdTimer) clearTimeout(this.holdTimer)
    const held = this.pressedAt > 0 && at - this.pressedAt >= HOLD_TO_TALK_MS
    if (this.pressStarted && held) this.recordingWasHold = true
    this.pressedAt = 0
    if (this.pressStarted && held && this.state.phase === 'recording') void this.stopRecording()
    this.pressStarted = false
    this.setLive({ holding: false, holdStartedAt: null })
  }

  reloadModels(): void {
    if (['recording', 'transcribing', 'cleaning', 'requestingMicrophone'].includes(this.state.phase)) return
    this.deliveryToken++
    this.clearWatchdog()
    this.setPhase('preparing', 'Preparing local models. The first download can take a few minutes.')
    try {
      this.worker.start(this.stored.backend, this.stored.cleanup, this.stored.cleanupModel)
    } catch (error) {
      this.setPhase('failed', (error as Error).message)
    }
  }

  /** From the menu, the window or a shortcut. `fromHotkey` skips the repeat guard (the helper debounces). */
  toggleRecording(fromHotkey = false, focus: FocusInfo | null = null, translate = false): void {
    // Key auto-repeat and double clicks must not start and stop in the same breath.
    const now = Date.now()
    if (!fromHotkey && now - this.lastToggle < 250) return
    this.lastToggle = now
    if (!fromHotkey) this.onToggleRequested()
    if (this.state.phase === 'recording') { void this.stopRecording(); return }
    if (this.state.phase !== 'ready') return
    this.refreshPersonalIfChanged()
    this.update({ notice: '', vocabulary: this.personal.vocabulary, snippets: this.personal.snippets })
    this.refreshPermissions()
    const status = systemPreferences.getMediaAccessStatus('microphone')
    if (status === 'not-determined') {
      this.setPhase('requestingMicrophone', 'Choose Allow in the microphone prompt, then speak.')
      void systemPreferences.askForMediaAccess('microphone').then((granted) => {
        this.update({ microphoneAllowed: granted })
        if (granted) void this.beginRecording(focus, translate)
        else this.setPhase('ready', 'Enable Dictait in System Settings → Privacy & Security → Microphone.')
      }).catch(() => {
        this.setPhase('ready', 'Could not request microphone permission. Allow Dictait in Privacy & Security → Microphone.')
      })
    } else if (status === 'granted') {
      void this.beginRecording(focus, translate)
    } else {
      this.setPhase('ready', 'Enable Dictait in System Settings → Privacy & Security → Microphone.')
      this.requestMicrophone()
    }
  }

  // MARK: Recording

  private async beginRecording(captured: FocusInfo | null = null, translate = false): Promise<void> {
    this.stopMicrophoneTest()
    const token = ++this.recordingToken
    const startedAt = Date.now()
    this.session = randomUUID()
    this.pieces = 0
    this.translating = translate
    this.discardAudio()
    this.audioID = this.session
    this.audioStartedAt = startedAt
    this.pieceFailed = false
    this.target = null
    this.practicing = false
    this.audibleFrames = 0
    this.recordingWasHold = false
    // Capture before showing the panel. Native shortcut events already carry their snapshot.
    const focus = captured ? Promise.resolve(captured) : this.helper.focus()
    this.targetReady = this.inspectTarget(focus, token)
    this.setLive({ live: '', note: '', holding: false, holdStartedAt: null, editing: false, translating: translate, appName: '',
      deliveredTo: null, microphone: '', micQuiet: false })
    this.state.recordingStartedAt = startedAt
    this.setPhase('recording', `${this.finishName} to finish. Escape to cancel.`)
    globalShortcut.register('Escape', () => this.cancelRecording())
    this.playCue('Tink')
    this.holdMedia()
    // Look at where the user is while the microphone opens; neither waits for the other.
    try {
      if (!this.recorder) throw new Error('The recorder is not ready yet.')
      this.recorderStarting = (async () => {
        const device = await this.chooseMicrophone()
        if (token !== this.recordingToken) return
        await this.recorder!.start({ device, session: this.session ?? undefined })
      })()
      await this.recorderStarting
    } catch (error) {
      if (token !== this.recordingToken || this.state.phase !== 'recording') return
      this.endRecordingSession()
      this.setPhase('ready', (error as Error).message || 'Could not start the microphone. Check your input device in System Settings → Sound.')
      shell.beep()
      return
    }
    await this.targetReady
    if (token !== this.recordingToken || this.state.phase !== 'recording') return
    this.ticker = setInterval(() => {
      if (Date.now() - startedAt >= 6000 && this.audibleFrames < 3 && !this.live.micQuiet) this.setLive({ micQuiet: true })
      if (Date.now() - startedAt >= MAX_DICTATION_SECONDS * 1000) void this.stopRecording()
    }, 250)
  }

  /** Context before the cursor, the selection (for voice edits) and the app (for tone). */
  private async inspectTarget(focus: Promise<FocusInfo | null>, token: number): Promise<void> {
    const [target, practicing] = await Promise.all([focus, this.ownPractice()])
    if (token !== this.recordingToken) return
    this.practicing = practicing
    if (!target || token !== this.recordingToken) return
    this.target = target
    const editing = this.stored.voiceEdits && !this.translating && target.editable === true && !target.secure && target.selected.trim().length > 0
    this.setLive({ editing, appName: target.appName })
  }

  /** "auto" keeps Bluetooth headsets in high-quality playback by using another microphone. */
  private async chooseMicrophone(): Promise<string | null> {
    const choice = this.stored.microphone
    if (choice === 'system') {
      const devices = await this.helper.inputs()
      const current = devices.find((device) => device.default)
      if (current?.transport === 'bluetooth' && !this.bluetoothTipShown) {
        this.bluetoothTipShown = true
        this.setLive({ note: `${current.name} records in lower quality over Bluetooth` })
      }
      return null
    }
    const devices = await this.helper.inputs()
    if (choice !== 'auto') return devices.some((device) => device.name === choice) ? choice : null
    const current = devices.find((device) => device.default)
    if (current?.transport !== 'bluetooth') return null
    const better = devices.find((device) => device.transport === 'builtin') ?? devices.find((device) => device.transport === 'usb')
    if (!better) return null
    this.setLive({ note: `Using ${better.name} so ${current.name} keeps full sound` })
    return better.name
  }

  async microphones(): Promise<Microphone[]> {
    return (await this.helper.inputs()).filter((device) => device.transport !== 'virtual' || device.default)
  }

  setMicrophoneDevice(name: string): void {
    const microphone = name.slice(0, 200) || 'macOS default microphone'
    this.update({ microphoneName: microphone })
    this.setLive({ microphone })
  }

  acceptLevel(level: number): void {
    const value = Math.max(0, Math.min(1, level))
    if (this.state.phase === 'recording' && value >= 0.15) {
      this.audibleFrames++
      if (this.audibleFrames >= 3 && this.live.micQuiet) this.setLive({ micQuiet: false })
    }
    this.emit('level', value)
  }

  /** A short, level-only check: the recorder never buffers or transcribes test audio. */
  async startMicrophoneTest(): Promise<WordResult> {
    if (this.state.phase !== 'ready' || this.state.micTestActive || !this.recorder) return { ok: false, feedback: 'Finish your current dictation before testing the microphone.' }
    if (systemPreferences.getMediaAccessStatus('microphone') !== 'granted') {
      this.requestMicrophone()
      return { ok: false, feedback: 'Allow microphone access, then try the mic test again.' }
    }
    const token = ++this.micTestToken
    this.update({ micTestActive: true })
    this.writeDiagnostics()
    try {
      this.recorderStarting = (async () => {
        const device = await this.chooseMicrophone()
        if (token !== this.micTestToken) return
        await this.recorder!.start({ device, monitor: true })
      })()
      await this.recorderStarting
      if (token === this.micTestToken) {
        this.micTestTimer = setTimeout(() => this.stopMicrophoneTest(), 15_000)
      }
      return { ok: token === this.micTestToken, feedback: token === this.micTestToken ? 'Speak to check the level. The test stops after 15 seconds.' : 'Microphone test stopped.' }
    } catch (error) {
      if (token !== this.micTestToken) return { ok: false, feedback: 'Microphone test stopped.' }
      this.stopMicrophoneTest()
      return { ok: false, feedback: (error as Error).message }
    }
  }

  stopMicrophoneTest(): void {
    if (!this.state.micTestActive) return
    this.micTestToken++
    if (this.micTestTimer) clearTimeout(this.micTestTimer)
    this.micTestTimer = null
    this.recorder?.cancel()
    this.update({ micTestActive: false })
    this.writeDiagnostics()
    this.emit('level', 0)
  }

  private endRecordingSession(): void {
    this.releaseMedia()
    if (this.ticker) clearInterval(this.ticker)
    this.ticker = null
    if (this.holdTimer) clearTimeout(this.holdTimer)
    if (globalShortcut.isRegistered('Escape')) globalShortcut.unregister('Escape')
    this.state.recordingStartedAt = null
    this.pressStarted = false
    this.setLive({ holding: false, holdStartedAt: null, micQuiet: false })
    this.emit('level', 0)
  }

  cancelRecording(): void {
    if (this.state.phase !== 'recording') return
    this.recordingToken++
    this.endRecordingSession()
    this.recorder?.cancel()
    this.discardSession()
    this.discardAudio()
    this.setPhase('ready', `Recording cancelled. ${this.shortcutName} to try again.`)
  }

  /** Lower or pause other audio for this recording; every way a recording ends calls releaseMedia. */
  private holdMedia(): void {
    const mode = this.stored.whileRecording
    if (mode === 'keep' || this.mediaHold) return
    const hold = this.mediaQueue
      .then(() => this.helper.media(mode === 'duck' ? 'duck' : 'pause'))
      .catch(() => null)
      .then((value) => { this.mediaHeld = value; return value })
    this.mediaHold = hold
    this.mediaQueue = hold
  }

  /** Restore the volume or resume playback, once the change has been made. */
  private releaseMedia(): void {
    const hold = this.mediaHold
    if (!hold) return
    this.mediaHold = null
    this.mediaQueue = hold.then(async (value) => {
      if (!value || this.mediaHeld !== value) return
      this.mediaHeld = null
      await this.helper.releaseMedia(value)
    }).catch(() => { /* helper gone; nothing else to undo */ })
  }

  private discardSession(): void {
    if (this.session && this.pieces) { try { this.worker.send({ command: 'discard', id: this.session }) } catch { /* worker gone */ } }
    this.session = null
    this.pieces = 0
  }

  /** A finished piece of speech, cut at a pause: transcribe it now, while the user keeps talking. */
  piece(audio: Buffer, index: number): void {
    if (!this.session || audio.length <= 44) return
    try {
      const file = writePending(this.session, index, audio)
      this.pieceFile(file, audio.length, index)
    } catch (error) {
      this.update({ notice: `Part of a dictation could not be processed: ${(error as Error).message}` })
    }
  }

  /** Zero-copy piece already written to Recovery/pending by the native AVAudioEngine recorder. */
  pieceFile(file: string, bytes: number, index: number): void {
    if (!this.session || bytes <= 44) return
    try {
      this.audioFiles.push(file)
      this.audioBytes += bytes
      this.worker.send({ command: 'chunk', id: this.session, index, path: file, ...this.requestOptions() })
      this.pieces++
    } catch (error) {
      this.update({ notice: `Part of a dictation could not be processed: ${(error as Error).message}` })
    }
  }

  private requestOptions(): Record<string, unknown> {
    const { language, cleanup, cleanupLevel, memoryMode, smartFormatting, writingStyle, learnCorrections, useContext } = this.stored
    const memory = this.practicing ? 'off' : memoryMode
    if (this.isLiteralParakeet) {
      return { language: 'en', cleanup: false, task: 'transcribe', memory, smart_formatting: false, previous_output: '' }
    }
    const target = this.target
    const kind = target && this.stored.appTones ? appKind(target.app, target.window, target.url ?? '') : ''
    const tone = kind ? this.stored.tones[kind] : ''
    const style = [writingStyle.slice(0, 300), tone && `In ${target?.appName}: ${tone}`].filter(Boolean).join('\n')
    const last = this.lastPasted && Date.now() - this.lastPasted.at < FOLLOW_UP_MS ? this.lastPasted.text : ''
    const contextTerms = useContext ? extractContextTerms(target) : []
    return {
      language, cleanup: cleanup && this.cleanupAvailable, cleanup_level: cleanupLevel,
      vocabulary: this.personal.vocabulary.map(({ word, alias }) => ({ word, alias })),
      context_terms: contextTerms,
      snippets: this.personal.snippets.map(({ trigger, content }) => ({ trigger, content })),
      task: this.translating ? 'translate' : 'transcribe',
      memory, smart_formatting: smartFormatting, writing_style: style,
      examples: learnCorrections ? this.personal.examples.map(({ original, corrected }) => ({ original, corrected })) : [],
      // Text before the cursor never leaves this Mac and is never saved.
      context: useContext && target?.editable && !target.secure ? target.before.slice(-500) : '',
      selection: this.live.editing && target ? target.selected.slice(0, 6000) : '',
      app_kind: kind,
      // Only for "hey dictait, make that shorter"; never saved.
      previous_output: this.practicing ? '' : last.slice(0, 6000)
    }
  }

  /** The input device vanished mid-recording. */
  microphoneEnded(): void {
    if (this.state.micTestActive) {
      this.stopMicrophoneTest()
      this.update({ notice: 'The microphone disconnected. Choose another input and test again.' })
      return
    }
    if (this.state.phase !== 'recording') return
    this.cancelRecording()
    this.update({ notice: 'The microphone disconnected. Check your input device and try again.' })
  }

  private async stopRecording(): Promise<void> {
    if (this.state.phase !== 'recording') return
    this.endRecordingSession()
    this.setPhase('transcribing', this.live.editing ? 'Understanding your instruction…'
      : this.translating ? 'Translating to English on this Mac…' : 'Turning speech into text on this Mac…')
    // A quick second tap can arrive while the microphone or focus snapshot is opening.
    try { await this.recorderStarting } catch { /* stop reports no audio below */ }
    if (!this.isLiteralParakeet) await this.targetReady
    else if (!this.practicing) { try { this.practicing = await this.ownPractice() } catch { /* ignore */ } }
    this.recordingToken++
    let stopped: RecorderStopResult = null
    try { stopped = (await this.recorder?.stop()) ?? null } catch { stopped = null }
    this.playCue('Pop')
    // Pieces cut during the stop flush have arrived by now; IPC keeps its order.
    const id = this.session ?? randomUUID(), pieces = this.pieces
    this.session = null
    this.pieces = 0
    let file: string
    let bytes: number
    if (stopped && typeof stopped === 'object' && 'path' in stopped && typeof stopped.path === 'string') {
      if (stopped.bytes <= 44 && !pieces) {
        this.audioFiles.push(stopped.path)
        this.discardAudio()
        this.setPhase('ready', 'No audio recorded. Try again.')
        return
      }
      file = stopped.path
      bytes = stopped.bytes
    } else {
      let audio: Buffer | null = stopped as Buffer | null
      if (!audio && pieces > 0) audio = emptyWAV()
      if (!audio || (audio.length <= 44 && !pieces)) {
        this.discardAudio()
        this.setPhase('ready', 'No audio recorded. Try again.')
        return
      }
      try { file = writePending(id, 'final', audio) } catch (error) {
        if (pieces) { try { this.worker.send({ command: 'discard', id }) } catch { /* worker gone */ } }
        this.failRequest(`Could not save the end of the recording: ${(error as Error).message}`)
        return
      }
      bytes = audio.length
    }
    this.audioFiles.push(file)
    this.audioBytes += bytes
    this.send(id, [{ command: 'transcribe', id, path: file, ...this.requestOptions() }])
  }

  /** Sends a dictation's work to the worker and watches for it to come back. */
  private send(id: string, requests: Record<string, unknown>[]): void {
    this.requestID = id
    try {
      for (const request of requests) {
        if (request.command === 'transcribe' && !request.vocabulary && this.personal.vocabulary.length) {
          request.vocabulary = this.personal.vocabulary.map(({ word, alias }) => ({ word, alias }))
        }
        if (request.command === 'transcribe' && !request.snippets && this.personal.snippets.length) {
          request.snippets = this.personal.snippets.map(({ trigger, content }) => ({ trigger, content }))
        }
        this.worker.send(request)
      }
      this.watchdog = setTimeout(() => {
        if (this.requestID !== id) return
        this.worker.stop()
        this.failRequest('Transcription took too long')
      }, 180_000 + (requests.length - 1) * 10_000)
    } catch (error) {
      this.failRequest((error as Error).message)
    }
  }

  /** The current dictation failed: keep its audio for a retry and say how to retry it. */
  private failRequest(message: string): void {
    this.deliveryToken++
    this.clearWatchdog()
    this.requestID = null
    const reason = message.replace(/\.?\s*Click Retry[^.]*\.?$/, '').replace(/\.$/, '')
    const kept = this.keepAudio(reason)
    const retry = shortcutKeys(this.stored.shortcuts.retryLast).join('')
    this.setPhase('failed', kept ? `${reason}. The recording is saved; ${retry} retries it.` : message)
    shell.beep()
  }

  /** Moves the current dictation's audio into Recovery, or updates the kept recording being retried. */
  private keepAudio(reason: string): boolean {
    const retried = this.retrying
    this.retrying = null
    const files = this.audioFiles
    this.audioFiles = []
    const kept = retried
      ? keepRecording(retried, [], { at: this.audioStartedAt, seconds: 0, reason, translate: this.translating })
      : files.length && this.audioID ? keepRecording(this.audioID, files,
        { at: this.audioStartedAt, seconds: audioSeconds(this.audioBytes, files.length), reason, translate: this.translating }) : null
    if (!kept) removeFiles(files)
    this.audioBytes = 0
    this.refreshRecovered()
    return Boolean(kept)
  }

  private refreshRecovered(): void {
    this.update({ recovered: listRecordings() })
  }

  private handle(event: WorkerEvent): void {
    switch (event.event) {
      case 'status':
        this.update({ message: typeof event.message === 'string' ? event.message : this.state.message })
        break
      case 'download':
        // First launch: the models arriving, byte by byte.
        if (typeof event.done === 'number' && typeof event.total === 'number') {
          this.update({ download: { model: String(event.model ?? 'models'), done: event.done, total: event.total } })
        }
        break
      case 'ready': {
        this.cleanupAvailable = Boolean(event.cleanup)
        const memory = event.memory as { terms?: number } | undefined
        this.update({ notice: typeof event.warning === 'string' ? event.warning : this.state.notice, rememberedTerms: memory?.terms ?? this.state.rememberedTerms, download: null })
        if (event.native === true && memory?.terms === undefined) {
          void getMemoryStats().then((stats) => this.update({ rememberedTerms: stats.terms }))
        }
        this.setPhase('ready', `${this.shortcutName} to start. Press again to finish.`)
        const queued = this.queuedRetry
        this.queuedRetry = null
        if (queued) void this.retryRecording(queued)
        break
      }
      case 'partial':
        // Words so far, while still speaking (or finishing).
        if ((event.id === this.session || event.id === this.requestID) && typeof event.text === 'string') this.setLive({ live: event.text })
        break
      case 'transcribed':
        if (event.id !== this.requestID) return
        if (typeof event.raw === 'string' && event.raw) this.setLive({ live: event.raw.slice(-400) })
        if (this.stored.cleanup && this.cleanupAvailable && event.raw) {
          this.setPhase('cleaning', this.live.editing ? 'Rewriting your selection…' : this.translating ? 'Translating to English…' : 'Organizing your words…')
        }
        break
      case 'result': {
        if (event.id !== this.requestID) return
        this.clearWatchdog()
        this.requestID = null
        const text = typeof event.text === 'string' ? event.text : ''
        const raw = typeof event.raw === 'string' ? event.raw : ''
        const edit = event.mode === 'edit'
        const warning = typeof event.warning === 'string' ? event.warning : ''
        const cleanupAudio = () => {
          if (this.pieceFailed && text) this.keepAudio('Part of this dictation could not be transcribed')
          else this.finishAudio()
        }
        if (event.mode === 'followup') { cleanupAudio(); void this.followUp(text, warning); return }
        if (event.mode === 'undo') { cleanupAudio(); void this.undoLast(); return }
        if (!text) {
          cleanupAudio()
          this.setPhase('ready', edit ? `Selection unchanged. ${warning}`.trim()
            : 'No speech detected. Move closer to the microphone and try again.')
          return
        }
        // Start pasting before deleting temp WAV files or writing SQLite/markdown notes.
        const delivery = ++this.deliveryToken
        const deliveryPromise = this.deliver(text)
        cleanupAudio()
        const followed = Number(event.instructions ?? 0)
        const detected = typeof event.language === 'string' && event.language ? event.language : this.state.detectedLanguage
        if (detected !== this.stored.detectedLanguage) this.store({ detectedLanguage: detected })
        const total = Number(event.total_ms ?? 0) / 1000, stt = Number(event.stt_ms ?? 0) / 1000
        this.update({
          transcript: text, rawTranscript: raw, detectedLanguage: detected, history: this.historyAfter(text, raw),
          timing: `${total.toFixed(2)} s total · ${stt.toFixed(2)} s transcription`,
          notice: warning
        })
        if (this.practicing) {
          const lesson: AppState['practiceCompleted'][number] = edit ? 'edit' : this.recordingWasHold ? 'hold' : 'tap'
          this.update({ practiceCompleted: [...new Set([...this.state.practiceCompleted, lesson])] })
        } else if (event.persist_memory === true && this.stored.memoryMode !== 'off') {
          const mode = this.stored.memoryMode
          setImmediate(() => {
            void saveNativeDictation(text, detected || 'en', mode).then((stats) => {
              if (stats) this.update({ rememberedTerms: stats.terms })
              this.scheduleArchiveRefresh()
            }).catch((err: Error) => {
              this.update({ notice: `Text is ready, but saving the linked note failed: ${err.message}` })
            })
          })
        }
        void deliveryPromise.then((outcome) => {
          if (delivery !== this.deliveryToken || this.state.phase === 'failed') return
          if (this.stored.autoPaste && !this.state.accessibilityAllowed) {
            this.update({ notice: 'Enable Dictait in Privacy & Security → Accessibility to paste automatically. Your text is on the clipboard.' })
          }
          const done = edit ? 'Replaced.' : followed ? `Pasted, following your instruction${followed > 1 ? 's' : ''}.` : 'Pasted.'
          this.setPhase('ready', outcome === 'pasted' ? `${done} ${this.shortcutName} to dictate again.`
            : outcome === 'no-target' ? 'Copied. No text box is focused, so press Command–V where you want it.'
              : 'Copied. Press Command–V to paste.')
          if (event.persist_memory !== true) this.scheduleArchiveRefresh()
        }).catch(async () => {
          if (delivery !== this.deliveryToken || this.state.phase === 'failed') return
          try { await this.copyText(text) } catch { /* clipboard unavailable */ }
          this.setPhase('ready', 'Copied. Press Command–V to paste.')
          if (event.persist_memory !== true) this.scheduleArchiveRefresh()
        })
        break
      }
      case 'error': {
        if (typeof event.id === 'string' && event.id !== this.requestID) return
        const message = typeof event.message === 'string' ? event.message : 'Something went wrong. Click Retry.'
        if (this.state.phase === 'recording') {
          this.recordingToken++; this.endRecordingSession(); this.recorder?.cancel(); this.discardSession()
          this.failRequest(message)
        } else if (this.requestID) {
          this.failRequest(message)
        } else {
          this.deliveryToken++
          this.clearWatchdog()
          this.setPhase('failed', message)
          shell.beep()
        }
        break
      }
      case 'memory':
        this.update({ rememberedTerms: typeof event.terms === 'number' ? event.terms : this.state.rememberedTerms })
        this.writeDiagnostics()
        this.scheduleArchiveRefresh()
        break
      case 'chunk':
        // A cancelled recording's pieces can still be queued in the worker; they are not news.
        if (event.id !== this.session && event.id !== this.requestID) break
        if (typeof event.error === 'string') {
          this.pieceFailed = true
          this.update({ notice: `Part of a dictation could not be transcribed: ${event.error}` })
        }
        break
      case 'memory_warning':
        this.update({ notice: typeof event.message === 'string' ? event.message : 'Could not update local memory.' })
        break
    }
  }

  // MARK: Delivery

  private historyAfter(text: string, raw = ''): HistoryEntry[] {
    if (!text.trim()) return this.state.history
    return [{ text, ...(raw && raw.trim() !== text.trim() ? { raw } : {}), at: Date.now(), app: this.target?.appName ?? '' }, ...this.state.history].slice(0, 10)
  }

  async copyText(text = this.state.transcript): Promise<void> {
    if (text) await clipboard.writeText(text)
  }

  async deliver(text: string, explicit = false): Promise<'pasted' | 'copied' | 'no-target'> {
    this.lastPasted = null
    this.setLive({ deliveredTo: null })
    if (!this.stored.autoPaste && !explicit) {
      await this.copyText(text)
      return 'copied'
    }
    const trusted = systemPreferences.isTrustedAccessibilityClient(false)
    if (trusted !== this.state.accessibilityAllowed) this.update({ accessibilityAllowed: trusted })
    if (!trusted) {
      await this.copyText(text)
      return 'copied'
    }
    // Only inspect Dictait's own window here; helper.deliver() already checks editable() in a
    // single AX round-trip and returns 'no-target' when nothing editable has focus.
    const own = await this.ownFocus()
    if (own === false) {
      await this.copyText(text)
      return 'no-target'
    }
    const outcome = await this.helper.deliver(text)
    if (outcome === 'pasted') {
      this.lastPasted = { text, at: Date.now() }
      this.setLive({ deliveredTo: this.helper.lastDeliveryDestination ?? null })
      return 'pasted'
    }
    await this.copyText(text)
    return outcome === 'no-target' ? 'no-target' : 'copied'
  }

  private deliveryStale(token: number): boolean {
    return token !== this.deliveryToken || this.state.phase === 'failed'
  }

  /** "Hey, make that shorter": the last dictation, rewritten in place if it is untouched. */
  private async followUp(text: string, warning: string): Promise<void> {
    const delivery = ++this.deliveryToken
    this.setLive({ deliveredTo: null })
    const last = this.lastPasted
    if (!text || !last) {
      this.setPhase('ready', warning || 'Nothing recent to apply that to. Dictate the text and the instruction together.')
      return
    }
    this.update({ transcript: text, notice: '', history: this.historyAfter(text) })
    try {
      const outcome = this.stored.autoPaste && systemPreferences.isTrustedAccessibilityClient(false)
        ? await this.helper.replaceLast(last.text, text) : 'untrusted'
      if (this.deliveryStale(delivery)) return
      if (outcome === 'replaced') {
        this.lastPasted = { text, at: Date.now() }
        this.setLive({ deliveredTo: this.helper.lastDeliveryDestination ?? null })
      }
      if (outcome === 'gone') {
        const delivered = await this.deliver(text)
        if (this.deliveryStale(delivery)) return
        this.setPhase('ready', delivered === 'pasted' ? `Pasted at your current cursor. ${this.shortcutName} to dictate again.`
          : 'Copied the new version. Press Command–V where you want it.')
        this.emit('archive')
        return
      }
      if (outcome !== 'replaced') await this.copyText(text)
      this.setPhase('ready', outcome === 'replaced' ? `Updated your last dictation. ${this.shortcutName} to dictate again.`
        : outcome === 'changed' ? 'That text has changed since, so the new version is on the clipboard. Press Command–V to use it.'
          : 'Copied the new version. Press Command–V where you want it.')
      this.emit('archive')
    } catch {
      if (this.deliveryStale(delivery)) return
      try { await this.copyText(text) } catch { /* clipboard unavailable */ }
      this.setPhase('ready', 'Copied the new version. Press Command–V where you want it.')
      this.emit('archive')
    }
  }

  /** The paste-last shortcut or the menu: put a recent dictation where the cursor is. */
  async pasteLast(index = 0): Promise<void> {
    if (this.state.phase !== 'ready') return
    const entry = this.state.history[index]
    if (!entry) { shell.beep(); return }
    const outcome = await this.deliver(entry.text, true)
    if (outcome !== 'pasted') this.update({ notice: 'Copied your dictation. Press Command–V where you want it.' })
    this.setPhase('ready', outcome === 'pasted' ? 'Pasted. Your last dictation is at your current cursor.' : 'Copied. Focus a text box, then press Command–V.')
    this.onToggleRequested()
  }

  /** Replace the last paste with its uncleaned raw transcript (or paste/copy raw if focus moved). */
  async useRawLast(): Promise<void> {
    if (this.state.phase !== 'ready') return
    const raw = (this.state.history[0]?.raw ?? this.state.rawTranscript ?? '').trim()
    if (!raw) { shell.beep(); return }
    const last = this.lastPasted
    if (last && this.stored.autoPaste && systemPreferences.isTrustedAccessibilityClient(false)) {
      const leading = last.text.slice(0, last.text.length - last.text.trimStart().length)
      const replacement = leading + raw
      const outcome = await this.helper.replaceLast(last.text, replacement)
      if (outcome === 'replaced') {
        this.lastPasted = { text: replacement, at: Date.now() }
        this.update({ transcript: replacement })
        this.setPhase('ready', 'Replaced with your original uncleaned words.')
        this.onToggleRequested()
        return
      }
    }
    const outcome = await this.deliver(raw, true)
    this.setPhase('ready', outcome === 'pasted' ? 'Pasted your original uncleaned words.' : 'Copied your original uncleaned words. Press Command–V to paste.')
    this.onToggleRequested()
  }

  /** "Hey Dictait, undo that" or the undo shortcut: removes Dictait's last paste while it is still there, untouched. */
  async undoLast(fromShortcut = false): Promise<void> {
    if (fromShortcut && this.state.phase !== 'ready') { shell.beep(); return }
    const delivery = ++this.deliveryToken
    this.setLive({ deliveredTo: null })
    const last = this.lastPasted
    let message: string
    if (!last) {
      message = 'Nothing to undo. Dictait can remove only the text it just pasted.'
    } else if (!systemPreferences.isTrustedAccessibilityClient(false)) {
      message = 'Nothing to undo without Accessibility permission. Allow Dictait in Privacy & Security → Accessibility.'
    } else {
      let outcome: Replacement
      try { outcome = await this.helper.replaceLast(last.text, '') } catch { outcome = 'failed' }
      if (this.deliveryStale(delivery)) return
      if (outcome === 'replaced') this.lastPasted = null
      message = outcome === 'replaced' ? 'Removed your last dictation.'
        : outcome === 'changed' ? 'Your last dictation was edited since, so Dictait left it as it is.'
          : outcome === 'gone' ? 'Your last dictation isn’t in the focused text box. Click back into it and try again.'
            : 'Couldn’t remove your last dictation. Press ⌘Z in that app instead.'
    }
    this.setPhase('ready', message)
    if (fromShortcut) this.onToggleRequested()
  }

  /** Transcribes a kept recording again and delivers it like a new dictation, at the current cursor. */
  async retryRecording(id?: string): Promise<WordResult> {
    const recording = id ? this.state.recovered.find((entry) => entry.id === id) : this.state.recovered[0]
    if (!recording) return { ok: false, feedback: 'There’s no failed dictation to retry.' }
    if (this.state.phase === 'failed') {
      // The speech engine stopped with the failure: start it again, then retry.
      this.queuedRetry = recording.id
      this.reloadModels()
      return { ok: true, feedback: 'Reloading the speech engine, then retrying.' }
    }
    if (this.state.phase === 'preparing') return { ok: false, feedback: 'The speech engine is still loading. Try again in a moment.' }
    if (this.state.phase !== 'ready') return { ok: false, feedback: 'Finish the current dictation first, then retry.' }
    const files = recordingFiles(recording.id)
    if (!files.length) {
      deleteRecording(recording.id)
      this.refreshRecovered()
      return { ok: false, feedback: 'That recording is no longer on this Mac.' }
    }
    this.stopMicrophoneTest()
    const request = randomUUID()
    this.retrying = recording.id
    this.translating = recording.translate
    this.audioStartedAt = recording.at
    this.pieceFailed = false
    this.practicing = false
    this.recordingWasHold = false
    this.personal = loadPersonal()
    this.update({ notice: '' })
    // Fit the words to where they will go now: its app and the text before its cursor.
    this.target = await this.helper.focus()
    this.setLive({ live: '', note: '', editing: false, translating: recording.translate, appName: this.target?.appName ?? '', deliveredTo: null })
    this.setPhase('transcribing', recording.translate ? 'Translating your saved recording…' : 'Transcribing your saved recording…')
    const options = this.requestOptions()
    const pieces = files.slice(0, -1).map((path, index) => ({ command: 'chunk', id: request, index, path, ...options }))
    this.send(request, [...pieces, { command: 'transcribe', id: request, path: files.at(-1), ...options }])
    return { ok: true, feedback: 'Retrying your saved recording.' }
  }

  /** The retry shortcut and the menu: the newest kept recording, with feedback in the island. */
  async retryFromShortcut(): Promise<void> {
    const result = await this.retryRecording()
    if (result.ok) return
    this.onNotice('Nothing to retry', result.feedback)
    shell.beep()
  }

  removeRecording(id: string): WordResult {
    if (id === this.retrying) return { ok: false, feedback: 'That recording is being transcribed again.' }
    deleteRecording(id)
    this.refreshRecovered()
    return { ok: true, feedback: 'Recording deleted.' }
  }

  // MARK: Snippets

  /** Adds a snippet, or changes one. Saying a trigger that exists again updates that snippet. */
  saveSnippet(rawTrigger: string, rawContent: string, replaceId?: string): WordResult {
    const trigger = rawTrigger.trim().replace(/\s+/g, ' ')
    const content = rawContent.replace(/\s+$/, '')
    if (!/[\p{L}\p{N}]/u.test(trigger)) return { ok: false, feedback: 'Type the words you’ll say.' }
    if (trigger.length > TRIGGER_CHARS) return { ok: false, feedback: `Keep what you say under ${TRIGGER_CHARS} characters.` }
    if (/^hey\b/i.test(trigger)) return { ok: false, feedback: 'Start with a word other than “hey”, which Dictait keeps for instructions.' }
    if (!content.trim()) return { ok: false, feedback: 'Type the text Dictait should paste.' }
    if (content.length > SNIPPET_CHARS) return { ok: false, feedback: `Keep a snippet under ${SNIPPET_CHARS.toLocaleString('en-US')} characters.` }
    const personal = loadPersonal()
    const target = replaceId ? personal.snippets.find((entry) => entry.id === replaceId) : undefined
    const duplicate = personal.snippets.find((entry) => entry.id !== target?.id && triggerKey(entry.trigger) === triggerKey(trigger))
    const existing = target ?? duplicate
    if (existing) {
      existing.trigger = trigger
      existing.content = content
      if (target && duplicate) personal.snippets = personal.snippets.filter((entry) => entry.id !== duplicate.id)
      return this.saveSnippets(personal, `Updated “${trigger}”.`)
    }
    if (personal.snippets.length >= SNIPPET_LIMIT) return { ok: false, feedback: `Dictait keeps up to ${SNIPPET_LIMIT} snippets.` }
    personal.snippets.push({ id: newID(), trigger, content })
    return this.saveSnippets(personal, `Added “${trigger}”. Say it in your next dictation.`)
  }

  removeSnippet(id: string): WordResult {
    const personal = loadPersonal()
    const entry = personal.snippets.find((item) => item.id === id)
    personal.snippets = personal.snippets.filter((item) => item.id !== id)
    return this.saveSnippets(personal, entry ? `Removed “${entry.trigger}”.` : 'Snippet removed.')
  }

  restoreSnippet(entry: Snippet, index: number): WordResult {
    const personal = loadPersonal()
    if (personal.snippets.some((item) => item.id === entry.id)) return { ok: true, feedback: '' }
    if (personal.snippets.length >= SNIPPET_LIMIT) return { ok: false, feedback: `Dictait keeps up to ${SNIPPET_LIMIT} snippets.` }
    if (!entry.trigger.trim() || !entry.content.trim() || entry.trigger.length > TRIGGER_CHARS || entry.content.length > SNIPPET_CHARS) {
      return { ok: false, feedback: 'That snippet can’t be restored.' }
    }
    personal.snippets.splice(Math.max(0, Math.min(index, personal.snippets.length)), 0,
      { id: entry.id || newID(), trigger: entry.trigger, content: entry.content })
    return this.saveSnippets(personal, `Restored “${entry.trigger}”.`)
  }

  private saveSnippets(personal: Personalization, feedback: string): WordResult {
    try {
      savePersonal(personal)
      this.personal = personal
      this.update({ snippets: personal.snippets })
      return { ok: true, feedback }
    } catch (error) {
      return { ok: false, feedback: `Could not save your snippets: ${(error as Error).message}` }
    }
  }

  // MARK: Permissions and settings

  refreshPermissions(): void {
    const login = app.getLoginItemSettings()
    const accessibility = systemPreferences.isTrustedAccessibilityClient(false)
    // A lone-modifier shortcut is watched with Accessibility; listen again once it is granted.
    const granted = accessibility && !this.state.accessibilityAllowed && this.stored.shortcuts.dictate.kind === 'modifier'
    this.update({
      microphoneAllowed: systemPreferences.getMediaAccessStatus('microphone') === 'granted',
      accessibilityAllowed: accessibility,
      launchAtLogin: login.status ? login.status === 'enabled' : login.openAtLogin,
      loginNeedsApproval: login.status === 'requires-approval'
    })
    this.writeDiagnostics()
    if (granted) void this.registerShortcut()
  }

  requestMicrophone(): void {
    if (systemPreferences.getMediaAccessStatus('microphone') === 'not-determined') {
      void systemPreferences.askForMediaAccess('microphone').then(() => this.refreshPermissions())
    } else {
      openPrivacy('Privacy_Microphone')
    }
  }

  requestAccessibility(): void {
    const trusted = systemPreferences.isTrustedAccessibilityClient(true)
    this.update({ accessibilityAllowed: trusted })
    if (!trusted) openPrivacy('Privacy_Accessibility')
  }

  promptAccessibilityOnce(): void {
    // macOS alone can grant this permission. Prompt once.
    if (this.stored.autoPaste && !systemPreferences.isTrustedAccessibilityClient(false) && !this.stored.promptedAccessibility) {
      this.store({ promptedAccessibility: true })
      systemPreferences.isTrustedAccessibilityClient(true)
    }
  }

  setLaunchAtLogin(enabled: boolean): void {
    try {
      app.setLoginItemSettings({ openAtLogin: enabled })
      this.store({ configuredLogin: true })
    } catch (error) {
      this.update({ notice: `Could not change launch at login: ${(error as Error).message}` })
    }
    this.refreshPermissions()
  }

  setSettings(patch: Partial<Settings>): void {
    const nextCleanup = patch.cleanup ?? this.stored.cleanup
    const reload = (patch.backend !== undefined && patch.backend !== this.stored.backend) ||
      (patch.cleanup !== undefined && patch.cleanup !== this.stored.cleanup) ||
      (nextCleanup && patch.cleanupModel !== undefined && patch.cleanupModel !== this.stored.cleanupModel)
    if (patch.writingStyle !== undefined) patch.writingStyle = patch.writingStyle.slice(0, 300)
    if (patch.tones) patch.tones = { ...this.stored.tones, ...patch.tones }
    if ((patch.backend ?? this.stored.backend) === 'parakeet') patch.language = 'en'
    else if (patch.backend && this.stored.backend === 'parakeet') patch.language ??= 'auto'
    this.store(patch)
    this.update({ settings: this.settings })
    this.emit('settings', patch)
    if (patch.autoPaste && !systemPreferences.isTrustedAccessibilityClient(false)) this.requestAccessibility()
    if (reload) this.reloadModels()
  }

  // MARK: Learning

  /** Clipboard learning also goes through review; nothing is stored until confirmation. */
  async learnCorrectionFromClipboard(): Promise<string> {
    const corrected = (await clipboard.readText()).trim()
    return this.openCorrectionPreview(corrected, false).feedback
  }

  /** Select corrected text in any app and press the correction shortcut (Control–Option–L by default). */
  async previewCorrection(captured: FocusInfo | null = null, fromShortcut = false): Promise<WordResult> {
    if (this.state.phase !== 'ready') {
      const feedback = 'Finish dictating before reviewing a correction.'
      if (fromShortcut) { this.onNotice('Finish dictating first', feedback); shell.beep() }
      return { ok: false, feedback }
    }
    const focus = captured ?? await this.helper.focus()
    const corrected = focus && !focus.secure ? focus.selected.trim() : ''
    return this.openCorrectionPreview(corrected, fromShortcut)
  }

  private openCorrectionPreview(corrected: string, fromShortcut: boolean): WordResult {
    const fail = (message: string): WordResult => {
      this.update({ notice: message })
      if (fromShortcut) { this.onNotice('Nothing to review', message); shell.beep() }
      return { ok: false, feedback: message }
    }
    if (this.state.phase !== 'ready') return fail('Finish dictating before reviewing a correction.')
    const keys = shortcutName(this.stored.shortcuts.learnCorrection)
    if (!this.state.transcript) return fail(`Dictate a sentence first, then select your corrected version and press ${keys}.`)
    if (!corrected) return fail(`Select your corrected dictation and press ${keys}, or copy it and use Review from clipboard in Settings.`)
    if (corrected === this.state.transcript.trim()) return fail('Nothing changed, so there is nothing to learn.')
    if (corrected.length > 1000) return fail('Review a shorter correction, up to 1,000 characters.')
    this.stopMicrophoneTest()
    this.update({ correction: { id: newID(), original: this.state.transcript.slice(0, 1000), corrected }, notice: '' })
    this.onCorrectionRequested()
    return { ok: true, feedback: 'Review the correction before saving it.' }
  }

  saveCorrection(value: unknown): WordResult {
    const draft = value as Partial<CorrectionDraft> | null
    if (!draft || draft.id !== this.state.correction?.id || typeof draft.original !== 'string' || typeof draft.corrected !== 'string') {
      return { ok: false, feedback: 'This correction has expired. Select the corrected text and try again.' }
    }
    const original = draft.original.trim(), corrected = draft.corrected.trim()
    if (!original || !corrected || original.length > 1000 || corrected.length > 1000) return { ok: false, feedback: 'Use between 1 and 1,000 characters in each version.' }
    if (original === corrected) return { ok: false, feedback: 'The two versions are identical.' }
    const personal = loadPersonal()
    personal.examples = [...personal.examples.filter((entry) => entry.original !== original || entry.corrected !== corrected), { id: newID(), original, corrected }].slice(-10)
    try { savePersonal(personal) } catch { return { ok: false, feedback: 'Could not save this correction. Try again.' } }
    this.personal = personal
    if (!this.stored.learnCorrections) this.setSettings({ learnCorrections: true })
    this.update({ correction: null, notice: '' })
    return { ok: true, feedback: 'Correction saved on this Mac. Future grammar cleanup will use it.' }
  }

  dismissCorrection(): void {
    this.update({ correction: null })
  }

  /**
   * Words worth adding to the vocabulary: names fixed in saved corrections (with what was
   * heard instead), and names and terms that keep coming up in notes.
   */
  async suggestions(): Promise<Suggestion[]> {
    const known = new Set(this.personal.vocabulary.flatMap((entry) => [entry.word.toLowerCase(), ...entry.alias.split('|').map(alias => alias.trim().toLowerCase())]))
    const dismissed = new Set(this.stored.dismissedSuggestions)
    const seen = new Set<string>()
    const result: Suggestion[] = []
    const offer = (word: string, alias: string, reason: string) => {
      const key = word.toLowerCase()
      if (!word || known.has(key) || dismissed.has(key) || seen.has(key)) return
      seen.add(key)
      result.push({ word, alias, reason })
    }
    for (const example of this.personal.examples.slice().reverse()) {
      for (const [heard, written] of changedWords(example.original, example.corrected)) offer(written, heard, 'From your correction')
    }
    try {
      const archive = await readArchive()
      for (const term of archive.terms) {
        if (term.mentions >= 2 && ['person', 'project', 'organization', 'technical'].includes(term.kind)) {
          offer(term.name, '', `Said ${term.mentions} times`)
        }
      }
    } catch { /* suggestions are optional */ }
    return result.slice(0, 8)
  }

  dismissSuggestion(word: string): void {
    this.store({ dismissedSuggestions: [...new Set([...this.stored.dismissedSuggestions, word.toLowerCase()])].slice(-500) })
  }

  addWord(rawWord: string, rawAlias: string, replaceId?: string): WordResult {
    const word = rawWord.trim(), alias = rawAlias.trim()
    if (!word) return { ok: false, feedback: 'Type the word the way you want it spelled.' }
    if (word.length > 100 || alias.length > 100) return { ok: false, feedback: 'Keep each term under 100 characters.' }
    const personal = loadPersonal()
    const target = replaceId ? personal.vocabulary.find((entry) => entry.id === replaceId) : undefined
    const duplicate = personal.vocabulary.find((entry) => entry.id !== target?.id && entry.word.localeCompare(word, undefined, { sensitivity: 'accent' }) === 0)
    if (target) {
      target.word = word
      target.alias = alias
      if (duplicate) personal.vocabulary = personal.vocabulary.filter((entry) => entry.id !== duplicate.id)
      return this.savePersonalWords(personal, `Updated “${word}”.`)
    }
    if (duplicate) {
      duplicate.word = word
      duplicate.alias = alias
      return this.savePersonalWords(personal, `Updated “${word}”.`)
    }
    if (personal.vocabulary.length >= 200) return { ok: false, feedback: 'Your vocabulary supports 200 personal terms.' }
    personal.vocabulary.push({ id: newID(), word, alias, learned: false })
    return this.savePersonalWords(personal, `Added “${word}”. Used from your next dictation.`)
  }

  removeWord(id: string): WordResult {
    const personal = loadPersonal()
    const entry = personal.vocabulary.find((item) => item.id === id)
    personal.vocabulary = personal.vocabulary.filter((item) => item.id !== id)
    return this.savePersonalWords(personal, entry ? `Removed “${entry.word}”.` : 'Term removed.')
  }

  restoreWord(entry: VocabularyEntry, index: number): WordResult {
    const word = entry.word.trim(), alias = entry.alias.trim()
    if (!word || word.length > 100 || alias.length > 100) return { ok: false, feedback: 'Keep each term under 100 characters.' }
    const personal = loadPersonal()
    if (personal.vocabulary.some((item) => item.id === entry.id)) return { ok: true, feedback: '' }
    if (personal.vocabulary.length >= 200) return { ok: false, feedback: 'Your vocabulary supports 200 personal terms.' }
    const clean: VocabularyEntry = { id: entry.id || newID(), word, alias, learned: Boolean(entry.learned) }
    personal.vocabulary.splice(Math.max(0, Math.min(index, personal.vocabulary.length)), 0, clean)
    return this.savePersonalWords(personal, `Restored “${clean.word}”.`)
  }

  private savePersonalWords(personal: Personalization, feedback: string): WordResult {
    try {
      savePersonal(personal)
      this.personal = personal
      this.update({ vocabulary: personal.vocabulary })
      return { ok: true, feedback }
    } catch (error) {
      return { ok: false, feedback: `Could not save your vocabulary: ${(error as Error).message}` }
    }
  }

  private clearWatchdog(): void {
    if (this.watchdog) clearTimeout(this.watchdog)
    this.watchdog = null
  }

  /** Deletes the current dictation's audio: it was cancelled, or its words came back. */
  private discardAudio(): void {
    removeFiles(this.audioFiles)
    this.audioFiles = []
    this.audioBytes = 0
  }

  /** The dictation came back, so its audio is no longer needed; a retried recording is done with. */
  private finishAudio(): void {
    this.discardAudio()
    if (!this.retrying) return
    deleteRecording(this.retrying)
    this.retrying = null
    this.refreshRecovered()
  }

  shutdown(): void {
    this.deliveryToken++
    this.stopMicrophoneTest()
    this.clearWatchdog()
    this.recordingToken++
    this.endRecordingSession()
    // The helper stops below, before an asynchronous restore could reach it.
    if (this.mediaHeld) { this.helper.releaseMediaNow(this.mediaHeld); this.mediaHeld = null }
    if (this.capturing) clearTimeout(this.capturing)
    if (this.diagTimer) clearTimeout(this.diagTimer)
    if (this.archiveTimer) clearTimeout(this.archiveTimer)
    this.recorder?.cancel()
    // Words still on their way, or a long dictation cut short: keep the audio for a retry next time.
    if ((this.requestID || this.state.phase === 'recording') && this.audioFiles.length) this.keepAudio('Dictait quit before this dictation finished')
    else this.discardAudio()
    globalShortcut.unregisterAll()
    this.helper.stop()
    this.worker.stop()
  }
}

/** Triggers are the same when their words are, whatever the case or punctuation (as the worker matches them). */
function triggerKey(trigger: string): string {
  return (trigger.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []).join(' ')
}

const COMMON_CORRECTION_STOPWORDS = new Set([
  'the', 'and', 'for', 'that', 'this', 'with', 'from', 'into', 'are', 'was', 'were', 'have', 'has', 'had',
  'not', 'but', 'you', 'your', 'our', 'they', 'their', 'she', 'her', 'him', 'his', 'its', 'who', 'what',
  'when', 'where', 'why', 'how', 'can', 'could', 'will', 'would', 'should', 'all', 'any', 'some', 'just',
  'very', 'too', 'also', 'then', 'than', 'about', 'like', 'well', 'now', 'out', 'use', 'get', 'got', 'make'
])

/**
 * Word pairs a correction changed where the new word looks like a name or technical term,
 * e.g. ("queen", "Qwen") or ("cube control", "kubectl").
 */
export function changedWords(original: string, corrected: string): [string, string][] {
  const a = original.match(/[\p{L}\p{N}][\p{L}\p{N}'’._-]*/gu) ?? []
  const b = corrected.match(/[\p{L}\p{N}][\p{L}\p{N}'’._-]*/gu) ?? []
  // Longest common subsequence, then pair up the single-word replacements between matches.
  const table = Array.from({ length: a.length + 1 }, () => new Array<number>(b.length + 1).fill(0))
  for (let i = a.length - 1; i >= 0; i--) {
    for (let j = b.length - 1; j >= 0; j--) {
      table[i][j] = a[i].toLowerCase() === b[j].toLowerCase() ? table[i + 1][j + 1] + 1 : Math.max(table[i + 1][j], table[i][j + 1])
    }
  }
  const pairs: [string, string][] = []
  let i = 0, j = 0, gapA: string[] = [], gapB: string[] = []
  const flush = () => {
    if (gapB.length === 1 && gapA.length >= 1 && gapA.length <= 3) {
      const target = gapB[0].replace(/[.]$/, '')
      const looksLikeTerm = /[A-Z0-9._-]/.test(target) || (target.length >= 4 && !COMMON_CORRECTION_STOPWORDS.has(target.toLowerCase()))
      if (looksLikeTerm) pairs.push([gapA.join(' '), target])
    }
    gapA = []; gapB = []
  }
  while (i < a.length && j < b.length) {
    if (a[i].toLowerCase() === b[j].toLowerCase()) { flush(); i++; j++ }
    else if (table[i + 1][j] >= table[i][j + 1]) gapA.push(a[i++])
    else gapB.push(b[j++])
  }
  gapA.push(...a.slice(i)); gapB.push(...b.slice(j)); flush()
  return pairs
}

/** Chords for Carbon; a lone modifier for the helper's flagsChanged monitor. */
function hotkeySpecs(shortcuts: Shortcuts): HotKeySpec[] {
  return (Object.keys(shortcuts) as ShortcutAction[]).map((name) => {
    const shortcut = shortcuts[name]
    return shortcut.kind === 'modifier'
      ? { name, modifierKey: shortcut.key, holdMs: HOLD_TO_TALK_MS }
      : { name, code: shortcut.code, modifiers: shortcut.modifiers }
  })
}

export function openPrivacy(anchor: string): void {
  void shell.openExternal(`x-apple.systempreferences:com.apple.preference.security?${anchor}`)
}

function playSound(name: string): void {
  spawn('/usr/bin/afplay', ['-v', '0.6', `/System/Library/Sounds/${name}.aiff`], { stdio: 'ignore' }).unref()
}
