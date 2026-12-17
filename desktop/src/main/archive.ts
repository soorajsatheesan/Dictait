import { randomUUID } from 'node:crypto'
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import type { Archive, ArchivedNote, HistoryEntry, MemoryMode } from '@shared/types'
import { NOTES, SUPPORT } from './paths'

// Everyday words that older versions learned as "terms" (Let, So, First); hidden, never deleted.
// Kept identical to COMMON in macos/backend/memory.py so native and Python filtering agree.
const COMMON = new Set(`a about actually add after again ah ahh all alright also am an and any anything are as ask at awesome back bad basically be because
been before being both build bureau but by call can check clean close come cool could day definitely did do does done dude each
eight er erm even every everyone everything fine first five for four from get give go going good got great guys had has have he
hello her here hey hi him his hmm hmmm how i if in into is it its just keep kind know last left let like literally little look looks
made make many maybe me mean mess mine more most much my need needed new next nice nine no nope not now number of off oh ohh ok okay
old on one only or other our ours out over please point pretty probably put read really right run said same say second section
sections see send set seven she should show six so someone something soon sooo sort start still stop stuff such sure take tell ten
test than thank thanks that the their them then there these they thing things think third this those three through to today tomorrow
too try turn two uh uhh uhhh um umm ummm up us use very want was we well were what when where which who why will with would write
yeah yep yes yesterday yet you your monday tuesday wednesday thursday friday saturday sunday`.split(/\s+/))

const FILLER_RE = /^(?:u+h+|u+m+|h+m+|s+o+|a+h+|o+h+|e+r+m*|y+e+a+h*|([a-z])\1{2,})$/i

/**
 * Compact ~2.2 MB sorted newline-delimited ASCII Buffer replacing a ~55.7 MB RSS V8 Set<string>.
 * Loaded only if a legacy term lacks a persisted `worthy` flag or a new native note indexes entities.
 */
let dictBuf: Buffer | null = null
let dictLoaded = false

function compareSlice(buf: Buffer, a: number, aLen: number, b: number, bLen: number): number {
  const n = aLen < bLen ? aLen : bLen
  for (let i = 0; i < n; i++) {
    const d = buf[a + i] - buf[b + i]
    if (d !== 0) return d
  }
  return aLen - bLen
}

function loadDictBuffer(): Buffer | null {
  if (dictLoaded) return dictBuf
  dictLoaded = true
  try {
    const raw = readFileSync('/usr/share/dict/words')
    // Scan bytes directly with zero per-word JS string allocations to avoid a ~50 MB V8 RSS spike.
    let cap = Math.max(1024, (raw.length / 8) | 0)
    let starts = new Uint32Array(cap)
    let lens = new Uint32Array(cap)
    let count = 0
    let total = 0
    let outOfOrder = 0
    let s = 0
    for (let i = 0; i <= raw.length; i++) {
      if (i !== raw.length && raw[i] !== 10) continue
      const len = i - s
      if (len > 0 && raw[s] >= 97 && raw[s] <= 122) {
        let ok = true
        for (let j = s; j < i; j++) {
          if (raw[j] < 32 || raw[j] > 126) { ok = false; break }
        }
        if (ok) {
          if (count === cap) {
            cap *= 2
            const ns = new Uint32Array(cap); ns.set(starts); starts = ns
            const nl = new Uint32Array(cap); nl.set(lens); lens = nl
          }
          if (count > 0 && compareSlice(raw, starts[count - 1], lens[count - 1], s, len) > 0) outOfOrder++
          starts[count] = s
          lens[count] = len
          count++
          total += len + 1
        }
      }
      s = i + 1
    }
    if (outOfOrder > 0 && outOfOrder <= 256) {
      for (let i = 1; i < count; i++) {
        const si = starts[i], li = lens[i]
        if (compareSlice(raw, starts[i - 1], lens[i - 1], si, li) <= 0) continue
        let j = i - 1
        while (j >= 0 && compareSlice(raw, starts[j], lens[j], si, li) > 0) {
          starts[j + 1] = starts[j]
          lens[j + 1] = lens[j]
          j--
        }
        starts[j + 1] = si
        lens[j + 1] = li
      }
    } else if (outOfOrder > 256) {
      const order = new Uint32Array(count)
      for (let i = 0; i < count; i++) order[i] = i
      order.sort((a, b) => compareSlice(raw, starts[a], lens[a], starts[b], lens[b]))
      const ns = new Uint32Array(count), nl = new Uint32Array(count)
      for (let i = 0; i < count; i++) { ns[i] = starts[order[i]]; nl[i] = lens[order[i]] }
      starts = ns; lens = nl
    }
    const out = Buffer.allocUnsafe(total > 0 ? total - 1 : 0)
    let pos = 0
    for (let i = 0; i < count; i++) {
      if (i > 0) out[pos++] = 10
      raw.copy(out, pos, starts[i], starts[i] + lens[i])
      pos += lens[i]
    }
    dictBuf = out
  } catch {
    dictBuf = null
  }
  return dictBuf
}

function inDictionary(word: string): boolean {
  const buf = loadDictBuffer()
  if (!buf || buf.length === 0 || word.length === 0) return false
  for (let i = 0; i < word.length; i++) if (word.charCodeAt(i) > 127) return false
  const has = (needle: string): boolean => {
    let lo = 0, hi = buf.length
    const nLen = needle.length
    while (lo < hi) {
      const mid = (lo + hi) >>> 1
      let start = buf.lastIndexOf(10, mid > 0 ? mid - 1 : 0) + 1
      if (mid === 0) start = 0
      else if (buf[mid - 1] === 10) start = mid
      let end = buf.indexOf(10, mid)
      if (end < 0) end = buf.length
      const eLen = end - start
      const minLen = eLen < nLen ? eLen : nLen
      let cmp = 0
      for (let i = 0; i < minLen; i++) {
        const d = buf[start + i] - needle.charCodeAt(i)
        if (d !== 0) { cmp = d; break }
      }
      if (cmp === 0) cmp = eLen - nLen
      if (cmp === 0) return true
      if (cmp < 0) lo = end + 1
      else hi = start > 0 ? start - 1 : 0
    }
    return false
  }
  if (has(word)) return true
  const stems: string[] = []
  if (word.endsWith('ies')) stems.push(word.slice(0, -3) + 'y')
  if (word.endsWith('es')) stems.push(word.slice(0, -2))
  if (word.endsWith('s')) stems.push(word.slice(0, -1))
  if (word.endsWith('ed')) stems.push(word.slice(0, -2), word.slice(0, -1))
  if (word.endsWith('ing')) stems.push(word.slice(0, -3), word.slice(0, -3) + 'e')
  return stems.some((s) => s.length >= 3 && has(s))
}

function isFiller(word: string): boolean {
  return COMMON.has(word) || FILLER_RE.test(word)
}

/** Same rule as the worker: a guessed term must read like a name, not a capitalized ordinary word. */
function nameLike(term: string): boolean {
  const raw = term.match(/[\p{L}\p{N}\p{M}']+/gu) ?? []
  const parts = raw.map((word) => word.toLowerCase())
  if (parts.length === 0) return false
  if (parts.every(isFiller)) return false
  const ordinary = (word: string) => isFiller(word) || inDictionary(word)
  if (parts.length === 1) return !ordinary(parts[0])
  if (parts.some((word) => !ordinary(word))) return true
  const alpha = raw.filter((word) => /\p{L}/u.test(word))
  return alpha.length > 0 && !parts.some(isFiller) && alpha.every((word) => /^\p{Lu}/u.test(word) || /[^\x00-\x7f]/.test(word[0]))
}

function spellingWorthy(term: string, kind: string): boolean {
  if (kind === 'topic') return false
  if (kind === 'person') {
    const raw = term.match(/[\p{L}\p{N}\p{M}']+/gu) ?? []
    const alpha = raw.filter((word) => /\p{L}/u.test(word))
    return alpha.length > 0 && !raw.some((word) => isFiller(word.toLowerCase())) && alpha.every((word) => /^\p{Lu}/u.test(word) || /[^\x00-\x7f]/.test(word[0]))
  }
  return nameLike(term)
}

type SqliteDb = {
  prepare(sql: string): { all(...params: unknown[]): unknown[]; get(...params: unknown[]): unknown; run(...params: unknown[]): { lastInsertRowid?: number | bigint } }
  exec(sql: string): void
  close(): void
}

let cachedRoDb: SqliteDb | null = null
let cachedRoPath = ''
let cachedDataVersion = -1
let cachedArchive: Archive | null = null
let hasWorthyCol: boolean | null = null

function dbFile(): string {
  return join(SUPPORT, 'memory.sqlite3')
}

async function openReadOnly(): Promise<SqliteDb | null> {
  const path = dbFile()
  if (!existsSync(path)) return null
  if (cachedRoDb && cachedRoPath === path) return cachedRoDb
  if (cachedRoDb) { try { cachedRoDb.close() } catch { /* ignore */ } cachedRoDb = null }
  const { DatabaseSync } = await import('node:sqlite')
  cachedRoDb = new DatabaseSync(path, { readOnly: true, timeout: 1000 }) as unknown as SqliteDb
  cachedRoPath = path
  cachedDataVersion = -1
  hasWorthyCol = null
  return cachedRoDb
}

export function closeMemory(): void {
  if (cachedRoDb) {
    try { cachedRoDb.close() } catch { /* ignore */ }
    cachedRoDb = null
  }
  cachedArchive = null
  cachedDataVersion = -1
  hasWorthyCol = null
  if (cachedRwDb) {
    try { cachedRwDb.exec('PRAGMA wal_checkpoint(TRUNCATE)') } catch { /* ignore */ }
    try { cachedRwDb.close() } catch { /* ignore */ }
    cachedRwDb = null
  }
}

/** Fill the menu with already-saved dictations from before the app started. */
export async function readRecentSavedDictations(before: number): Promise<HistoryEntry[]> {
  try {
    const database = await openReadOnly()
    if (!database) return []
    const rows = database.prepare('SELECT body, created FROM notes WHERE created < ? ORDER BY created DESC, rowid DESC LIMIT 2')
      .all(before / 1000) as { body: string; created: number }[]
    return rows.map((row) => ({ text: row.body, at: Number(row.created) * 1000, app: '' }))
  } catch {
    return []
  }
}

export async function getMemoryStats(): Promise<{ terms: number; links: number; notes: number }> {
  try {
    const database = await openReadOnly()
    if (!database) return { terms: 0, links: 0, notes: 0 }
    const count = (table: string) => Number((database.prepare(`SELECT count(*) AS c FROM ${table}`).get() as { c: number } | undefined)?.c ?? 0)
    return { terms: count('terms'), links: count('links'), notes: count('notes') }
  } catch {
    return { terms: 0, links: 0, notes: 0 }
  }
}

/** Reads the SQLite archive read-only, reusing the connection and caching by PRAGMA data_version. */
export async function readArchive(): Promise<Archive> {
  try {
    const database = await openReadOnly()
    if (!database) return { notes: [], terms: [], links: [], error: '' }
    const verRow = database.prepare('PRAGMA data_version').get() as { data_version?: number } | undefined
    const version = Number(verRow?.data_version ?? -2)
    if (cachedArchive && version === cachedDataVersion && version >= 0) {
      return cachedArchive
    }
    if (!hasWorthyCol) {
      const cols = database.prepare('PRAGMA table_info(terms)').all() as { name: string }[]
      hasWorthyCol = cols.some((c) => c.name === 'worthy')
    }
    const noteTerms = new Map<string, number[]>()
    for (const row of database.prepare('SELECT note_id, term_id FROM note_terms').all() as { note_id: string; term_id: number }[]) {
      const list = noteTerms.get(row.note_id)
      if (list) list.push(Number(row.term_id))
      else noteTerms.set(row.note_id, [Number(row.term_id)])
    }
    const notes: ArchivedNote[] = (database.prepare('SELECT id, body, created, language FROM notes ORDER BY created DESC').all() as
      { id: string; body: string; created: number; language: string | null }[])
      .map((row) => ({ id: row.id, body: row.body, created: Number(row.created) * 1000, language: row.language ?? '', terms: noteTerms.get(row.id) ?? [] }))
    const termSQL = hasWorthyCol
      ? 'SELECT id, term, kind, uses, worthy FROM terms ORDER BY uses DESC, last_used DESC'
      : 'SELECT id, term, kind, uses, NULL AS worthy FROM terms ORDER BY uses DESC, last_used DESC'
    const terms = (database.prepare(termSQL).all() as
      { id: number; term: string; kind: string; uses: number; worthy: number | null }[])
      .filter((row) => row.worthy !== null && row.worthy !== undefined ? row.worthy === 1 : spellingWorthy(row.term, row.kind))
      .map((row) => ({ id: Number(row.id), name: row.term, kind: row.kind, mentions: Number(row.uses) }))
    const kept = new Set(terms.map((term) => term.id))
    const links = (database.prepare('SELECT source, target, weight FROM links').all() as { source: number; target: number; weight: number }[])
      .map((row) => ({ source: Number(row.source), target: Number(row.target), weight: Number(row.weight) }))
      .filter((link) => kept.has(link.source) && kept.has(link.target))
    for (const note of notes) note.terms = note.terms.filter((id) => kept.has(id))
    cachedArchive = { notes, terms, links, error: '' }
    cachedDataVersion = version
    return cachedArchive
  } catch {
    if (cachedRoDb) { try { cachedRoDb.close() } catch { /* ignore */ } cachedRoDb = null }
    cachedArchive = null
    cachedDataVersion = -1
    return { notes: [], terms: [], links: [], error: 'The notes archive is not ready yet. It will refresh after the models load.' }
  }
}

// MARK: - Native (zero-Python) SQLite writer

let cachedRwDb: SqliteDb | null = null
let cachedRwPath = ''

async function openReadWrite(): Promise<SqliteDb> {
  const path = dbFile()
  if (cachedRwDb && cachedRwPath === path) return cachedRwDb
  mkdirSync(SUPPORT, { recursive: true })
  const { DatabaseSync } = await import('node:sqlite')
  const db = new DatabaseSync(path, { timeout: 5000 }) as unknown as SqliteDb
  try { chmodSync(path, 0o600) } catch { /* ignore */ }
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous = NORMAL;
    PRAGMA temp_store = MEMORY;
    PRAGMA busy_timeout = 5000;
    PRAGMA foreign_keys = ON;
    CREATE TABLE IF NOT EXISTS terms (
      id INTEGER PRIMARY KEY, term TEXT NOT NULL, normalized TEXT NOT NULL UNIQUE,
      kind TEXT NOT NULL DEFAULT 'term', uses INTEGER NOT NULL DEFAULT 1,
      last_used REAL NOT NULL, language TEXT, worthy INTEGER
    );
    CREATE VIRTUAL TABLE IF NOT EXISTS term_search USING fts5(term, tokenize='unicode61');
    CREATE TABLE IF NOT EXISTS links (
      source INTEGER REFERENCES terms(id), target INTEGER REFERENCES terms(id),
      weight INTEGER NOT NULL DEFAULT 1, PRIMARY KEY(source, target), CHECK(source < target)
    );
    CREATE TABLE IF NOT EXISTS notes (
      id TEXT PRIMARY KEY, body TEXT NOT NULL, created REAL NOT NULL, language TEXT
    );
    CREATE VIRTUAL TABLE IF NOT EXISTS note_search USING fts5(id UNINDEXED, body, tokenize='unicode61');
    CREATE TABLE IF NOT EXISTS note_terms (
      note_id TEXT REFERENCES notes(id) ON DELETE CASCADE,
      term_id INTEGER REFERENCES terms(id), PRIMARY KEY(note_id, term_id)
    );
    CREATE INDEX IF NOT EXISTS idx_links_target ON links(target);
    CREATE INDEX IF NOT EXISTS idx_note_terms_term ON note_terms(term_id);
    CREATE INDEX IF NOT EXISTS idx_notes_created ON notes(created DESC);
    CREATE INDEX IF NOT EXISTS idx_terms_rank ON terms(uses DESC, last_used DESC);
    CREATE INDEX IF NOT EXISTS idx_terms_recent ON terms(last_used DESC, uses DESC);
  `)
  const cols = db.prepare('PRAGMA table_info(terms)').all() as { name: string }[]
  if (!cols.some((c) => c.name === 'worthy')) {
    db.exec('ALTER TABLE terms ADD COLUMN worthy INTEGER')
  }
  hasWorthyCol = true
  // Backfill legacy terms once so future cold readArchive() calls never load /usr/share/dict/words.
  const nullRows = db.prepare('SELECT id, term, kind FROM terms WHERE worthy IS NULL').all() as { id: number; term: string; kind: string }[]
  if (nullRows.length > 0) {
    db.exec('BEGIN IMMEDIATE')
    try {
      const upd = db.prepare('UPDATE terms SET worthy=? WHERE id=?')
      for (const row of nullRows) upd.run(spellingWorthy(row.term, row.kind) ? 1 : 0, row.id)
      db.exec('COMMIT')
      cachedArchive = null
      cachedDataVersion = -1
    } catch {
      try { db.exec('ROLLBACK') } catch { /* ignore */ }
    }
  }
  cachedRwDb = db
  cachedRwPath = path
  return db
}

function fallbackEntities(text: string): string[] {
  const candidates: string[] = []
  for (const sentence of text.split(/(?<=[.!?\n])\s+/)) {
    const alpha = (sentence.match(/\b[A-Za-z]{2,}\b/g) ?? []).slice(1)
    if (alpha.length >= 5 && alpha.filter((w) => w[0] >= 'A' && w[0] <= 'Z' && w !== w.toUpperCase()).length / alpha.length >= 0.8) continue
    for (const match of sentence.match(/\b(?:[A-Z][a-zA-Z0-9]+(?:\s+[A-Z][a-zA-Z0-9]+){0,2}|[a-z]+[A-Z][a-zA-Z0-9]*)\b/g) ?? []) {
      const words = match.split(/\s+/)
      while (words.length && isFiller(words[0].toLowerCase())) words.shift()
      while (words.length && isFiller(words[words.length - 1].toLowerCase())) words.pop()
      if (words.length) candidates.push(words.join(' '))
    }
  }
  return [...new Set(candidates)].filter((t) => t.length > 1 && t.length <= 80 && nameLike(t)).slice(0, 24)
}

function termFilename(term: string, id: number): string {
  const safe = term.replace(/[\x00-\x1f/\\:*?"<>|#[\]]/g, '_').replace(/^[ .]+|[ .]+$/g, '').slice(0, 70)
  return `${safe || 'Term'}-${id}`
}

function formatStamp(epochSec: number): string {
  const d = new Date(epochSec * 1000)
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}-${pad(d.getMinutes())}-${pad(d.getSeconds())}`
}

function writeAtomic(path: string, content: string): void {
  mkdirSync(NOTES, { recursive: true, mode: 0o700 })
  const tmp = `${path}.${process.pid}.${Date.now()}.tmp`
  try {
    writeFileSync(tmp, content, { mode: 0o600 })
    renameSync(tmp, path)
  } catch (err) {
    try { unlinkSync(tmp) } catch { /* ignore */ }
    throw err
  }
}

/** Persist a dictation & extracted proper nouns directly in Node SQLite when running dictait-speech (no Python). */
export async function saveNativeDictation(text: string, language: string, mode: MemoryMode): Promise<{ terms: number } | null> {
  const body = text.trim()
  if (!body || mode === 'off') return null
  const db = await openReadWrite()
  const now = Date.now() / 1000
  const entities = fallbackEntities(body)
  const ids: { id: number; term: string }[] = []
  db.exec('BEGIN IMMEDIATE')
  let noteId: string | null = null
  try {
    const selTerm = db.prepare('SELECT id, term FROM terms WHERE normalized=?')
    const updTerm = db.prepare('UPDATE terms SET uses=uses+1, last_used=?, language=COALESCE(?,language), worthy=1 WHERE id=?')
    const insTerm = db.prepare('INSERT INTO terms(term,normalized,kind,last_used,language,worthy) VALUES(?,?,?,?,?,1)')
    const insFts = db.prepare('INSERT INTO term_search(rowid,term) VALUES(?,?)')
    const seenIds = new Set<number>()
    for (const term of entities) {
      const key = term.toLowerCase()
      const existing = selTerm.get(key) as { id: number; term: string } | undefined
      let tid: number
      if (existing) {
        tid = Number(existing.id)
        updTerm.run(now, language, tid)
      } else {
        const res = insTerm.run(term, key, 'term', now, language)
        tid = Number(res.lastInsertRowid)
        insFts.run(tid, term)
      }
      if (!seenIds.has(tid)) { seenIds.add(tid); ids.push({ id: tid, term }) }
    }
    if (ids.length > 1) {
      const ordered = [...ids].sort((a, b) => a.id - b.id)
      const insLink = db.prepare('INSERT INTO links(source,target) VALUES(?,?) ON CONFLICT(source,target) DO UPDATE SET weight=weight+1')
      for (let i = 0; i < ordered.length; i++) {
        for (let j = i + 1; j < ordered.length; j++) insLink.run(ordered[i].id, ordered[j].id)
      }
    }
    if (mode === 'notes') {
      noteId = randomUUID().replace(/-/g, '')
      db.prepare('INSERT INTO notes VALUES(?,?,?,?)').run(noteId, body, now, language)
      db.prepare('INSERT INTO note_search(id,body) VALUES(?,?)').run(noteId, body)
      if (ids.length) {
        const insNt = db.prepare('INSERT OR IGNORE INTO note_terms VALUES(?,?)')
        for (const item of ids) insNt.run(noteId, item.id)
      }
    }
    db.exec('COMMIT')
  } catch (err) {
    try { db.exec('ROLLBACK') } catch { /* ignore */ }
    throw err
  }
  cachedArchive = null
  cachedDataVersion = -1
  if (noteId) {
    try {
      const title = formatStamp(now)
      const links = ids.map((i) => `[[${termFilename(i.term, i.id)}]]`).join(' ')
      writeAtomic(join(NOTES, `Dictation ${title}-${noteId.slice(0, 8)}.md`), `# Dictation ${title}\n\n${body}\n\n${links}\n\nLanguage: ${language || 'unknown'}\n`)
    } catch { /* markdown vault write is best-effort after durable SQLite commit */ }
  }
  const count = Number((db.prepare('SELECT count(*) AS c FROM terms').get() as { c: number } | undefined)?.c ?? 0)
  return { terms: count }
}
