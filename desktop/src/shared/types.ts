import type { Shortcut, ShortcutAction, Shortcuts } from './shortcuts'

/** Long dictations are processed in pieces while you speak, so this can be generous. */
export const MAX_DICTATION_SECONDS = 30 * 60
/** Deliberate hold-to-talk; shorter presses keep recording until the next tap. */
export const HOLD_TO_TALK_MS = 1200

export type Phase = 'preparing' | 'ready' | 'requestingMicrophone' | 'recording' | 'transcribing' | 'cleaning' | 'failed'
export type Section = 'notes' | 'graph' | 'vocabulary' | 'snippets' | 'settings' | 'practice' | 'studio'
export type Appearance = 'system' | 'light' | 'dark'
export type MemoryMode = 'notes' | 'terms' | 'off'
export type Backend = 'whisper' | 'whisper-large' | 'parakeet'
export type CleanupLevel = 'light' | 'balanced' | 'polish'
export type CleanupModel = 'fast' | 'accurate'
export type Language = 'auto' | 'en' | 'hi'
/** What happens to other audio while you dictate. */
export type MediaMode = 'keep' | 'duck' | 'pause'

/** How Dictait writes in each kind of app. */
export interface Tones {
  /** AI assistants and coding agents: ChatGPT, Claude, Codex, Claude Code. */
  ai: string
  messaging: string
  email: string
  code: string
  docs: string
}

export interface Settings {
  backend: Backend
  language: Language
  cleanup: boolean
  /** How much cleanup edits your words: light (exact words), balanced (natural grammar), or polish (app-aware). */
  cleanupLevel: CleanupLevel
  /** Local cleanup model tier: fast (2B) or accurate (4B). */
  cleanupModel: CleanupModel
  autoPaste: boolean
  smartFormatting: boolean
  writingStyle: string
  memoryMode: MemoryMode
  learnCorrections: boolean
  appearance: Appearance
  /** Read the text before the cursor as a hint for names, spelling and flow. */
  useContext: boolean
  /** Speak an instruction over selected text to rewrite it. */
  voiceEdits: boolean
  /** Adapt tone to the app you are dictating into. */
  appTones: boolean
  tones: Tones
  /** "auto" avoids Bluetooth headset mics, "system" follows macOS, or a device name. */
  microphone: string
  /** The first-run setup has been completed (or skipped). */
  setupDone: boolean
  /** Check GitHub for new releases and offer them. */
  autoUpdate: boolean
  /** Soft recording start and finish cues. */
  feedbackSounds: boolean
  /** Dictation, paste-last and correction shortcuts. Changed through setShortcut. */
  shortcuts: Shortcuts
  /** Keep other audio playing, lower the volume, or pause media while recording. */
  whileRecording: MediaMode
}

/** App metadata only; no field contents or remembered paste location. */
export interface Destination {
  app: string
  appName: string
  icon: string
  editable: boolean | null
}

export interface CorrectionDraft {
  id: string
  original: string
  corrected: string
}

/** A first-run model download in progress. */
export interface Download {
  model: string
  done: number
  total: number
}

export type UpdatePhase = 'idle' | 'checking' | 'current' | 'available' | 'downloading' | 'installing' | 'failed'

export interface UpdateStatus {
  phase: UpdatePhase
  /** The version on offer, when one is. */
  version: string
  notes: string
  /** 0 to 1 while downloading. */
  progress: number
  error: string
  checkedAt: number | null
}

export interface Microphone {
  name: string
  transport: 'builtin' | 'bluetooth' | 'usb' | 'virtual' | 'other'
  default: boolean
}

export interface HistoryEntry {
  text: string
  /** Uncleaned speech transcript before LLM cleanup, for quick comparison or fallback. */
  raw?: string
  at: number
  app: string
}

export interface Suggestion {
  word: string
  alias: string
  reason: string
}

export interface VocabularyEntry {
  id: string
  word: string
  alias: string
  learned?: boolean
}

/** Say the trigger, get the content, exactly as saved. */
export interface Snippet {
  id: string
  trigger: string
  content: string
}

export const SNIPPET_LIMIT = 100
export const SNIPPET_CHARS = 2000
export const TRIGGER_CHARS = 60

/** The audio of a dictation that failed, kept on this Mac so it can be retried. */
export interface RecoveredRecording {
  id: string
  /** When it was recorded, in milliseconds since the epoch. */
  at: number
  seconds: number
  /** What went wrong, in plain words. */
  reason: string
  /** Recorded with the translate shortcut, so a retry translates too. */
  translate: boolean
}

export interface CorrectionExample {
  id: string
  original: string
  corrected: string
}

export interface StudioState {
  capture: string
  blocks: Record<string, string>
  projects: string
  developer: boolean
  phonetic: boolean
  learning: boolean
  corrections: Record<string, number>
}

export interface AppState {
  studio?: StudioState
  correction: CorrectionDraft | null
  microphoneName: string
  micTestActive: boolean
  practiceCompleted: ('tap' | 'hold' | 'edit')[]
  phase: Phase
  message: string
  notice: string
  recordingStartedAt: number | null
  transcript: string
  /** Uncleaned speech transcript of the latest dictation, before LLM cleanup. */
  rawTranscript: string
  timing: string
  detectedLanguage: string
  microphoneAllowed: boolean
  accessibilityAllowed: boolean
  shortcutRegistered: boolean
  correctionShortcutRegistered: boolean
  launchAtLogin: boolean
  loginNeedsApproval: boolean
  rememberedTerms: number
  settings: Settings
  vocabulary: VocabularyEntry[]
  snippets: Snippet[]
  /** Failed dictations whose audio is kept for a retry, newest first. */
  recovered: RecoveredRecording[]
  history: HistoryEntry[]
  download: Download | null
  update: UpdateStatus
  version: string
}

export interface ArchivedNote {
  id: string
  body: string
  /** Milliseconds since the epoch. */
  created: number
  language: string
  terms: number[]
}

export interface ArchivedTerm {
  id: number
  name: string
  kind: string
  mentions: number
}

export interface ArchivedLink {
  source: number
  target: number
  weight: number
}

export interface Archive {
  notes: ArchivedNote[]
  terms: ArchivedTerm[]
  links: ArchivedLink[]
  error: string
}

export type HudKind =
  | 'recording' | 'microphone' | 'transcribing' | 'cleaning' | 'preparing'
  | 'done' | 'copied' | 'cancelled' | 'empty' | 'failed' | 'info'

export interface HudScreen {
  hasNotch: boolean
  notchWidth: number
  notchHeight: number
}

export interface HudState {
  visible: boolean
  kind: HudKind
  title: string
  detail: string
  startedAt: number | null
  screen: HudScreen
  /** Words recognised so far, while you are still speaking. */
  live: string
  /** A short tip shown under the waveform, such as which microphone is in use. */
  note: string
  /** The shortcut is being held: letting go finishes. */
  holding: boolean
  /** Key-down time while choosing hold-to-talk. Null after release. */
  holdStartedAt: number | null
  /** Rewriting the selected text rather than dictating. */
  editing: boolean
  /** Recording with the translate shortcut: the words are pasted in English. */
  translating: boolean
  destination: Destination | null
  microphone: string
  micQuiet: boolean
  /** The shortcut that finishes this recording as keycaps, e.g. "⌃ Space" or "Right ⌘". */
  shortcut: string
}

export type RecorderCommand = 'start' | 'stop' | 'cancel'
export interface RecorderOptions { device?: string | null; monitor?: boolean; requestId?: number; session?: string }

export interface WordResult {
  ok: boolean
  feedback: string
}

export interface DictaitAPI {
  studioAction?(action: string, value: string): Promise<string>
  importNames?(): Promise<string>
  preview: boolean
  getState(): Promise<AppState>
  onState(callback: (state: AppState) => void): () => void
  onLevel(callback: (level: number) => void): () => void
  onArchiveChanged(callback: () => void): () => void
  onNavigate(callback: (section: Section) => void): () => void
  readArchive(): Promise<Archive>
  toggleRecording(): void
  cancelRecording(): void
  setSettings(patch: Partial<Settings>): Promise<void>
  setLaunchAtLogin(enabled: boolean): Promise<void>
  openLoginItems(): void
  retryShortcut(): void
  setShortcut(action: ShortcutAction, shortcut: Shortcut): Promise<WordResult>
  /** Pause global shortcuts while the renderer records a new one. */
  captureShortcut(active: boolean): void
  requestMicrophone(): void
  requestAccessibility(): void
  reloadModels(): void
  copyText(text: string): Promise<void>
  learnCorrection(): Promise<string>
  previewCorrection(): Promise<WordResult>
  saveCorrection(draft: CorrectionDraft): Promise<WordResult>
  dismissCorrection(): void
  startMicTest(): Promise<WordResult>
  stopMicTest(): void
  addWord(word: string, alias: string, replaceId?: string): Promise<WordResult>
  removeWord(id: string): Promise<WordResult>
  restoreWord(entry: VocabularyEntry, index: number): Promise<WordResult>
  saveSnippet(trigger: string, content: string, replaceId?: string): Promise<WordResult>
  removeSnippet(id: string): Promise<WordResult>
  restoreSnippet(entry: Snippet, index: number): Promise<WordResult>
  /** Transcribe a kept recording again and deliver it like a new dictation. */
  retryRecording(id: string): Promise<WordResult>
  deleteRecording(id: string): Promise<WordResult>
  openFolder(which: 'notes' | 'memory'): void
  microphones(): Promise<Microphone[]>
  suggestions(): Promise<Suggestion[]>
  dismissSuggestion(word: string): Promise<void>
  checkForUpdates(): Promise<void>
  installUpdate(): void
  // Recording indicator window
  onHud(callback: (state: HudState) => void): () => void
  hudHidden(): void
  onRecorder(callback: (command: RecorderCommand, options?: RecorderOptions) => void): () => void
  recorderStarted(device?: string, requestId?: number): void
  recorderFailed(message: string, requestId?: number): void
  recorderData(audio: ArrayBuffer | null, requestId?: number): void
  recorderPiece(audio: ArrayBuffer, index: number): void
  recorderEnded(): void
  recorderLevel(level: number): void
}

declare global {
  interface Window {
    dictait?: DictaitAPI
  }
}
