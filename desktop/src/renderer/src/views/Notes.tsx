import { AnimatePresence, motion } from 'motion/react'
import { memo, useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { Check, Copy, Waypoints } from 'lucide-react'
import type { ArchivedNote, RecoveredRecording } from '@shared/types'
import { EmptyState, Highlight, Keys, TermChip, useToast } from '../components/ui'
import { clock, dayLabel, groupByDay, languageName, longDate, spoken, timeLabel, wordCount } from '../lib/format'
import { kindOf } from '../lib/kinds'
import { smooth, snappy } from '../lib/motion'
import { api, type ArchiveModel } from '../lib/store'
import { Dither } from '../components/Dither'

function filterNotes(notes: ArchivedNote[], search: string): ArchivedNote[] {
  const query = search.trim().toLocaleLowerCase()
  return query ? notes.filter((note) => note.body.toLocaleLowerCase().includes(query)) : notes
}

type ListRow = { kind: 'head'; key: string; label: string } | { kind: 'note'; key: string; note: ArchivedNote }
const EST_HEAD_H = 38
const EST_NOTE_H = 112
const OVERSCAN = 8

export function NotesView({ archive, search, selected, onSelect, onOpenTerm, onShowInGraph, shortcut, retryKeys, recovered }: {
  archive: ArchiveModel; search: string; selected: string | null; onSelect: (id: string) => void
  onOpenTerm: (id: number) => void; onShowInGraph: (id: string) => void
  /** The dictation shortcut as keycaps. */
  shortcut: string[]
  /** The retry shortcut as keycaps. */
  retryKeys: string[]
  /** Failed dictations whose audio is kept for a retry. */
  recovered: RecoveredRecording[]
}) {
  const notes = useMemo(() => filterNotes(archive.notes, search), [archive.notes, search])
  const groups = useMemo(() => groupByDay(notes), [notes])
  const rows = useMemo<ListRow[]>(() => {
    const out: ListRow[] = []
    for (const group of groups) {
      out.push({ kind: 'head', key: `h:${group.key}`, label: group.label })
      for (const note of group.notes) out.push({ kind: 'note', key: note.id, note })
    }
    return out
  }, [groups])
  const current = useMemo(() => notes.find((note) => note.id === selected) ?? notes[0], [notes, selected])
  const list = useRef<HTMLDivElement>(null)
  const heights = useRef(new Map<string, number>())
  const [viewport, setViewport] = useState({ top: 0, height: 800 })

  useEffect(() => {
    const el = list.current
    if (!el) return
    let raf = 0
    const sync = () => {
      raf = 0
      setViewport((prev) => (prev.top === el.scrollTop && prev.height === el.clientHeight ? prev : { top: el.scrollTop, height: el.clientHeight }))
    }
    const onScroll = () => { if (!raf) raf = requestAnimationFrame(sync) }
    sync()
    el.addEventListener('scroll', onScroll, { passive: true })
    const ro = new ResizeObserver(onScroll)
    ro.observe(el)
    return () => { el.removeEventListener('scroll', onScroll); ro.disconnect(); if (raf) cancelAnimationFrame(raf) }
  }, [])

  const measure = useCallback((key: string, el: HTMLElement | null) => {
    if (!el) return
    const h = el.offsetHeight
    if (h > 0 && heights.current.get(key) !== h) heights.current.set(key, h)
  }, [])

  const rowHeight = (row: ListRow) => heights.current.get(row.key) ?? (row.kind === 'head' ? EST_HEAD_H : EST_NOTE_H)
  let totalH = 0
  let startIdx = 0
  let endIdx = rows.length
  let topPad = 0
  let started = false
  const minY = Math.max(0, viewport.top - OVERSCAN * EST_NOTE_H)
  const maxY = viewport.top + viewport.height + OVERSCAN * EST_NOTE_H
  for (let i = 0; i < rows.length; i++) {
    const h = rowHeight(rows[i])
    if (!started && totalH + h >= minY) { startIdx = i; topPad = totalH; started = true }
    totalH += h
    if (started && totalH > maxY) { endIdx = i + 1; break }
  }
  let endY = totalH
  for (let i = endIdx; i < rows.length; i++) endY += rowHeight(rows[i])
  const bottomPad = Math.max(0, endY - totalH)
  const visibleRows = rows.slice(startIdx, endIdx)

  // Arrow keys move through the list unless the user is typing or a modal overlay is open.
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (!['ArrowDown', 'ArrowUp'].includes(event.key) || (event.target as HTMLElement).closest('input, textarea')) return
      if (document.querySelector('dialog[open], .setup')) return
      const index = notes.findIndex((note) => note.id === current?.id)
      const next = notes[Math.max(0, Math.min(notes.length - 1, index + (event.key === 'ArrowDown' ? 1 : -1)))]
      if (!next) return
      event.preventDefault()
      onSelect(next.id)
      const existing = list.current?.querySelector(`[data-note="${CSS.escape(next.id)}"]`)
      if (existing) {
        existing.scrollIntoView({ block: 'nearest', behavior: 'smooth' })
      } else if (list.current) {
        let offset = 0
        for (const row of rows) {
          if (row.key === next.id) break
          offset += rowHeight(row)
        }
        list.current.scrollTo({ top: Math.max(0, offset - list.current.clientHeight / 3), behavior: 'smooth' })
      }
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [notes, rows, current, onSelect])

  if (archive.loaded && archive.notes.length === 0) {
    return (
      <div className="notes-empty scroll-area">
        {recovered.length > 0 && <Recovered recordings={recovered} retryKeys={retryKeys} />}
        <EmptyState title="No dictations yet" detail={<>Click into any text box, press <Keys keys={shortcut} small /> and talk. Press it again to finish. Everything you dictate is kept here.</>} />
      </div>
    )
  }

  return (
    <div className="notes">
      <div className="note-list" ref={list} role="listbox" aria-label="Dictations">
        {recovered.length > 0 && !search.trim() && <Recovered recordings={recovered} retryKeys={retryKeys} />}
        {topPad > 0 && <div style={{ height: topPad }} aria-hidden />}
        {visibleRows.map((row) => row.kind === 'head'
          ? <h3 key={row.key} ref={(el) => measure(row.key, el)} className="eyebrow note-group-label">{row.label}</h3>
          : <NoteRow key={row.key} note={row.note} active={row.note.id === current?.id} search={search} archive={archive} onSelect={onSelect} onMeasure={measure} />
        )}
        {bottomPad > 0 && <div style={{ height: bottomPad }} aria-hidden />}
        {notes.length === 0 && (
          <div className="note-list-empty">
            <p className="muted">Nothing matches “{search.trim()}”.</p>
          </div>
        )}
      </div>
      <div className="note-pane">
        <AnimatePresence mode="popLayout" initial={false}>
          {current && (
            <motion.div key={current.id} className="note-pane-inner" initial={{ opacity: 0, y: 10 }} animate={{ opacity: 1, y: 0 }} exit={{ opacity: 0, transition: { duration: 0.08 } }} transition={smooth}>
              <NoteDetail note={current} archive={archive} search={search} onOpenTerm={onOpenTerm} onShowInGraph={onShowInGraph} />
            </motion.div>
          )}
        </AnimatePresence>
      </div>
    </div>
  )
}

/** Dictations that failed, with their audio kept so they can be transcribed again. */
function Recovered({ recordings, retryKeys }: { recordings: RecoveredRecording[]; retryKeys: string[] }) {
  const toast = useToast()
  const retry = async (id: string) => { toast((await api.retryRecording(id)).feedback) }
  const remove = async (id: string) => { toast((await api.deleteRecording(id)).feedback) }
  return (
    <section className="recovered" aria-label="Recovered recordings">
      <h3 className="eyebrow note-group-label">Couldn’t transcribe</h3>
      {recordings.map((recording) => (
        <div key={recording.id} className="recovered-row">
          <span className="note-row-meta">
            <span>{dayLabel(recording.at)} · {timeLabel(recording.at)}</span>
            <span>{clock(recording.seconds)} of audio{recording.translate ? ' · translation' : ''}</span>
          </span>
          <span className="recovered-reason">{recording.reason}</span>
          <span className="recovered-actions">
            <button type="button" className="btn secondary small" onClick={() => void retry(recording.id)}>Transcribe again</button>
            <button type="button" className="btn ghost small" onClick={() => void remove(recording.id)}>Delete</button>
          </span>
        </div>
      ))}
      <p className="recovered-note">Saved on this Mac for 7 days. Transcribing here copies the words. In any app, <Keys keys={retryKeys} small /> pastes the newest one.</p>
    </section>
  )
}

const NoteRow = memo(function NoteRow({ note, active, search, archive, onSelect, onMeasure }: {
  note: ArchivedNote; active: boolean; search: string; archive: ArchiveModel
  onSelect: (id: string) => void; onMeasure: (key: string, el: HTMLElement | null) => void
}) {
  const terms = note.terms.map((id) => archive.termsById.get(id)).filter(Boolean)
  return (
    <button ref={(el) => onMeasure(note.id, el)} type="button" role="option" aria-selected={active} data-note={note.id} className={`note-row ${active ? 'active' : ''}`} onClick={() => onSelect(note.id)}>
      {active && <motion.span layoutId="note-active" className="note-active" transition={snappy} />}
      <span className="note-row-meta">
        <span>{timeLabel(note.created)}</span>
        <span className="note-row-words">{wordCount(note.body)} words</span>
      </span>
      <span className="note-row-body"><Highlight text={note.body.replace(/\n\s*\n/g, '\n')} query={search} /></span>
      {terms.length > 0 && (
        <span className="note-row-terms">
          {terms.slice(0, 3).map((term) => (
            <span key={term!.id} className="mini-term"><i style={{ background: kindOf(term!.kind).color }} />{term!.name}</span>
          ))}
          {terms.length > 3 && <span className="mini-term more">+{terms.length - 3}</span>}
        </span>
      )}
    </button>
  )
})

export function NoteDetail({ note, archive, search = '', onOpenTerm, onShowInGraph, onOpenInNotes, compact = false }: {
  note: ArchivedNote; archive: ArchiveModel; search?: string; onOpenTerm: (id: number) => void
  onShowInGraph?: (id: string) => void; onOpenInNotes?: (id: string) => void; compact?: boolean
}) {
  const [copied, setCopied] = useState(false)
  useEffect(() => {
    if (!copied) return
    const timer = window.setTimeout(() => setCopied(false), 1600)
    return () => window.clearTimeout(timer)
  }, [copied])
  const words = wordCount(note.body)
  const terms = note.terms.map((id) => archive.termsById.get(id)).filter((term) => term !== undefined)
  return (
    <article className={`note-detail ${compact ? 'compact' : ''}`}>
      {!compact && (
        <Dither className="note-cover" preset="cover" mode="halftone" seed={note.id}>
          <div className="note-cover-time">{dayLabel(note.created)} · {timeLabel(note.created)}</div>
          <div className="note-detail-date display">{longDate(note.created)}</div>
        </Dither>
      )}
      <header className="note-detail-head">
        <div>
          {compact && <div className="eyebrow">{dayLabel(note.created)} · {timeLabel(note.created)}</div>}
        </div>
        <div className="note-actions">
          {onShowInGraph && (
            <button type="button" className="btn ghost" onClick={() => onShowInGraph(note.id)} title="Show in graph">
              <Waypoints size={14} strokeWidth={2} /> Graph
            </button>
          )}
          {onOpenInNotes && (
            <button type="button" className="btn ghost" onClick={() => onOpenInNotes(note.id)}>Open in Notes</button>
          )}
          <button type="button" className={`btn ${copied ? 'success' : 'secondary'}`} onClick={() => { void api.copyText(note.body); setCopied(true) }}>
            <AnimatePresence mode="popLayout" initial={false}>
              <motion.span key={copied ? 'done' : 'copy'} className="btn-swap" initial={{ opacity: 0, scale: 0.7 }} animate={{ opacity: 1, scale: 1 }} exit={{ opacity: 0, scale: 0.7 }} transition={snappy}>
                {copied ? <Check size={14} strokeWidth={2.6} /> : <Copy size={14} strokeWidth={2} />}
              </motion.span>
            </AnimatePresence>
            {copied ? 'Copied' : 'Copy'}
          </button>
        </div>
      </header>
      <div className="note-body selectable"><Highlight text={note.body} query={search} /></div>
      <footer className="note-detail-foot">
        <div className="note-facts">
          <span><b>{words}</b> words</span>
          <span>~{spoken(words)} spoken</span>
          {note.language && <span>{languageName(note.language)}</span>}
        </div>
        {terms.length > 0 && (
          <div className="note-connections">
            <div className="eyebrow">Connections</div>
            <div className="chips">
              {terms.map((term) => <TermChip key={term.id} name={term.name} color={kindOf(term.kind).color} onClick={() => onOpenTerm(term.id)} />)}
            </div>
          </div>
        )}
      </footer>
    </article>
  )
}
