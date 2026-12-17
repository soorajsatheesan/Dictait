import { execFileSync } from 'node:child_process'
import { mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { DEFAULT_SHORTCUTS, normalizeShortcuts } from '@shared/shortcuts'
import type { Settings } from '@shared/types'
import { SUPPORT } from './paths'

export interface Stored extends Settings {
  unifiedDefaultApplied: boolean
  detectedLanguage: string
  configuredLogin: boolean
  promptedAccessibility: boolean
  dismissedSuggestions: string[]
  windowBounds?: { x: number; y: number; width: number; height: number }
}

const LEGACY_AI_TONE = 'Write it as a clear request to an AI assistant: the goal first, then details and constraints. Keep file names, code terms and commands exact.'
const LEGACY_DOCS_TONE = 'Well structured. Use paragraphs, or a list when the content is a list.'

const defaults: Stored = {
  backend: 'parakeet', language: 'en', cleanup: false, cleanupLevel: 'light', cleanupModel: 'fast',
  autoPaste: true, smartFormatting: false,
  writingStyle: 'Keep my natural tone and wording.', memoryMode: 'notes', learnCorrections: true,
  appearance: 'system', useContext: true, voiceEdits: false, appTones: true, microphone: 'auto',
  setupDone: false, autoUpdate: true, feedbackSounds: true, shortcuts: DEFAULT_SHORTCUTS, whileRecording: 'pause',
  tones: {
    ai: 'Keep my exact wording, intent and structure. Preserve file names, code terms, paths and commands accurately. Do not turn prose into bullet points unless I ask.',
    messaging: 'Natural and conversational, keeping my exact words and intent. No greeting or sign-off unless I say one.',
    email: 'Clean sentences and natural paragraphs in my own voice. Keep greetings and sign-offs I say.',
    code: 'Literal and precise. Keep technical terms, file names, commands and identifiers exact. Never rephrase.',
    docs: 'Keep my natural wording and paragraph flow. Do not turn normal sentences into bullet points unless I ask.'
  },
  unifiedDefaultApplied: true, detectedLanguage: '', configuredLogin: false, promptedAccessibility: false, dismissedSuggestions: []
}

const file = join(SUPPORT, 'settings.json')

/** One-time import of preferences written by the earlier native app (same bundle identifier). */
function legacyPreferences(): Partial<Stored> {
  try {
    const plist = execFileSync('/usr/bin/defaults', ['export', 'org.dictait.mac', '-'], { encoding: 'utf8', timeout: 2000 })
    const values: Record<string, unknown> = {}
    const pattern = /<key>([^<]+)<\/key>\s*(?:<string>([^<]*)<\/string>|<(true|false)\/>)/g
    for (const match of plist.matchAll(pattern)) {
      values[match[1]] = match[3] ? match[3] === 'true' : decode(match[2] ?? '')
    }
    const keys = Object.keys(defaults) as (keyof Stored)[]
    return Object.fromEntries(keys.filter((key) => key in values && typeof values[key] === typeof defaults[key]).map((key) => [key, values[key]]))
  } catch {
    return {}
  }
}

function decode(text: string): string {
  return text.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&amp;/g, '&')
}

function speechSettings(value: Stored): Stored {
  if (value.backend === 'parakeet') value.language = 'en'
  return value
}

export function loadSettings(): Stored {
  try {
    const stored = JSON.parse(readFileSync(file, 'utf8'))
    if (!stored || typeof stored !== 'object' || Array.isArray(stored)) throw new SyntaxError('Invalid settings shape')
    // Anyone upgrading from a version without the setup stage has already set Dictait up.
    if (stored.setupDone === undefined) stored.setupDone = true
    if (!['keep', 'duck', 'pause'].includes(stored.whileRecording)) delete stored.whileRecording
    if (!['whisper', 'whisper-large', 'parakeet'].includes(stored.backend)) delete stored.backend
    if (!['light', 'balanced', 'polish'].includes(stored.cleanupLevel)) delete stored.cleanupLevel
    if (!['fast', 'accurate'].includes(stored.cleanupModel)) delete stored.cleanupModel
    const mergedTones = { ...defaults.tones, ...(stored.tones ?? {}) }
    // Migrate previous aggressive defaults that silently restructured prose into bullets.
    if (mergedTones.ai === LEGACY_AI_TONE) mergedTones.ai = defaults.tones.ai
    if (mergedTones.docs === LEGACY_DOCS_TONE) mergedTones.docs = defaults.tones.docs
    // Move the old automatic default once. Keep explicit language and Large selections.
    let migrated = false
    if (!stored.unifiedDefaultApplied && stored.backend !== undefined) {
      migrated = true
      if (stored.backend === 'whisper' && stored.language === 'auto') {
        stored.backend = 'parakeet'
      }
    }
    const resolved = speechSettings({ ...defaults, ...stored, unifiedDefaultApplied: true, tones: mergedTones, shortcuts: normalizeShortcuts(stored.shortcuts) })
    if (migrated) saveSettings(resolved)
    return resolved
  } catch (error) {
    const code = (error as NodeJS.ErrnoException)?.code
    if (code === 'ENOENT') {
      const legacy = legacyPreferences()
      const migrated = { ...defaults, ...legacy, shortcuts: normalizeShortcuts(null), setupDone: Object.keys(legacy).length > 0 }
      speechSettings(migrated)
      saveSettings(migrated)
      return migrated
    }
    // Transient read failure or corrupt JSON: keep defaults in memory without wiping the file.
    return { ...defaults, setupDone: true, tones: { ...defaults.tones }, shortcuts: normalizeShortcuts(null) }
  }
}

export function saveSettings(value: Stored): void {
  try {
    mkdirSync(SUPPORT, { recursive: true })
    const temporary = `${file}.${process.pid}.${Date.now()}.tmp`
    writeFileSync(temporary, JSON.stringify(value, null, 2), { mode: 0o600 })
    renameSync(temporary, file)
  } catch {
    // Settings are a convenience; failing to persist must not break dictation.
  }
}
