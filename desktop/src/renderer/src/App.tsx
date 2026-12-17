import { AnimatePresence, MotionConfig, motion } from 'motion/react'
import { lazy, Suspense, useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { RefreshCw } from 'lucide-react'
import { DEFAULT_SHORTCUTS, shortcutKeys } from '@shared/shortcuts'
import type { Section } from '@shared/types'
import { Sidebar } from './components/Sidebar'
import { SearchField, ToastProvider } from './components/ui'
import { compact, wordCount } from './lib/format'
import { visibleGraphSlice } from './lib/graph'
import { smooth } from './lib/motion'
import { api, useAppState, useArchive } from './lib/store'
import { NotesView } from './views/Notes'
import { CorrectionReview } from './components/CorrectionReview'

const GraphView = lazy(() => import('./views/Graph').then((m) => ({ default: m.GraphView })))
const SettingsView = lazy(() => import('./views/Settings').then((m) => ({ default: m.SettingsView })))
const VocabularyView = lazy(() => import('./views/Vocabulary').then((m) => ({ default: m.VocabularyView })))
const SnippetsView = lazy(() => import('./views/Snippets').then((m) => ({ default: m.SnippetsView })))
const SetupView = lazy(() => import('./views/Setup').then((m) => ({ default: m.SetupView })))
const StudioView = lazy(() => import('./views/Studio').then((m) => ({ default: m.StudioView })))
const PracticeView = lazy(() => import('./views/Practice').then((m) => ({ default: m.PracticeView })))

const titles: Record<Section, string> = { notes: 'Notes', graph: 'Graph', vocabulary: 'Vocabulary', snippets: 'Snippets', settings: 'Settings', practice: 'Practice', studio: 'Studio' }
const placeholders: Partial<Record<Section, string>> = { notes: 'Search your dictations', graph: 'Find a term or note', vocabulary: 'Find a word', snippets: 'Find a snippet' }
const order: Section[] = ['notes', 'graph', 'vocabulary', 'snippets', 'settings', 'practice', 'studio']

function initialSection(): Section {
  const value = new URLSearchParams(location.search).get('section')?.toLowerCase()
  return order.includes(value as Section) ? (value as Section) : 'notes'
}

export function App() {
  const state = useAppState()
  const archive = useArchive()
  const [section, setSection] = useState<Section>(initialSection)
  const [search, setSearch] = useState('')
  const [selectedNote, setSelectedNote] = useState<string | null>(null)
  const [selectedTerm, setSelectedTerm] = useState<number | null>(null)
  const searchInput = useRef<HTMLInputElement>(null)

  const go = useCallback((next: Section) => { setSection(next); setSearch('') }, [])
  useEffect(() => api.onNavigate(go), [go])

  // ⌘F focuses search. ⌘1–6 come from the app menu; previews handle them here. Ignore while a modal overlay is open.
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (document.querySelector('dialog[open], .setup')) return
      if (event.metaKey && event.key.toLowerCase() === 'f') { event.preventDefault(); searchInput.current?.focus(); searchInput.current?.select() }
      if (api.preview && event.metaKey && /^[1-6]$/.test(event.key)) { event.preventDefault(); go(order[Number(event.key) - 1]) }
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [go])

  const graphSummary = useMemo(() => {
    if (section !== 'graph') return { terms: [] as typeof archive.terms, links: 0 }
    const { terms } = visibleGraphSlice(archive)
    const termIDs = new Set(terms.map((term) => term.id))
    let links = 0
    for (const link of archive.links) if (termIDs.has(link.source) && termIDs.has(link.target)) links++
    return { terms, links }
  }, [section, archive])

  // A graph opened from the menu starts on the busiest term visible in the graph.
  useEffect(() => {
    if (section === 'graph' && selectedTerm === null && !selectedNote && graphSummary.terms.length) setSelectedTerm(graphSummary.terms[0].id)
  }, [section, graphSummary.terms]) // eslint-disable-line react-hooks/exhaustive-deps

  const stats = useMemo(() => {
    const weekAgo = Date.now() - 7 * 86_400_000
    let words = 0, week = 0
    for (const note of archive.notes) {
      const count = wordCount(note.body)
      words += count
      if (note.created >= weekAgo) week += count
    }
    return { words, week }
  }, [archive.notes])

  const subtitle = (() => {
    switch (section) {
      case 'notes': return archive.notes.length ? `${archive.notes.length.toLocaleString()} dictations · ${compact(stats.words)} words · ${compact(stats.week)} this week` : 'Everything you dictate, kept on this Mac.'
      case 'graph': return `${graphSummary.terms.length.toLocaleString()} terms · ${graphSummary.links.toLocaleString()} connections`
      case 'vocabulary': return state ? `${state.vocabulary.length} personal ${state.vocabulary.length === 1 ? 'word' : 'words'} · ${state.rememberedTerms} learned` : ''
      case 'snippets': return 'Say a short phrase, get the exact text you saved.'
      case 'settings': return 'Private by design. Everything runs on this Mac.'
      case 'studio': return 'Collect dictations, compose a prompt and customize how Dictait listens.'
      case 'practice': return 'Get comfortable with dictation, one sentence at a time.'
    }
  })()

  const openTerm = (id: number) => { setSelectedTerm(id); setSelectedNote(null); go('graph') }
  const showInGraph = (id: string) => { setSelectedNote(id); setSelectedTerm(null); go('graph') }
  const openInNotes = (id: string) => { setSelectedNote(id); go('notes') }

  return (
    <MotionConfig reducedMotion="user">
      <ToastProvider>
        <div className="app">
          <Sidebar section={section} onNavigate={go} state={state}
            counts={{ notes: archive.loaded ? archive.notes.length : undefined, vocabulary: state?.vocabulary.length, snippets: state?.snippets.length }} />
          <main className="content">
            <header className="header">
              <div className="header-titles">
                <AnimatePresence mode="popLayout" initial={false}>
                  <motion.div key={section} initial={{ opacity: 0, y: 8 }} animate={{ opacity: 1, y: 0 }} exit={{ opacity: 0, y: -8, transition: { duration: 0.1 } }} transition={smooth}>
                    <h1 className="display header-title">{titles[section]}</h1>
                    <p className="header-subtitle">{subtitle}</p>
                  </motion.div>
                </AnimatePresence>
              </div>
              <div className="header-actions">
                {placeholders[section] && <SearchField ref={searchInput} value={search} onChange={setSearch} placeholder={placeholders[section]!} />}
                {!['settings', 'practice', 'snippets', 'studio'].includes(section) && (
                  <button type="button" className="icon-btn" onClick={archive.reload} aria-label="Refresh" title="Refresh local notes"><RefreshCw size={14} strokeWidth={2} /></button>
                )}
              </div>
            </header>
            {archive.error && (section === 'notes' || section === 'graph') && <div className="banner">{archive.error}</div>}
            <AnimatePresence mode="wait" initial={false}>
              <motion.div key={section} className="view" initial={{ opacity: 0, y: 6 }} animate={{ opacity: 1, y: 0 }} exit={{ opacity: 0, transition: { duration: 0.09 } }} transition={smooth}>
                {section === 'notes' && (
                  <NotesView shortcut={shortcutKeys(state?.settings.shortcuts.dictate ?? DEFAULT_SHORTCUTS.dictate)}
                    retryKeys={shortcutKeys(state?.settings.shortcuts.retryLast ?? DEFAULT_SHORTCUTS.retryLast)} recovered={state?.recovered ?? []} archive={archive} search={search} selected={selectedNote} onSelect={setSelectedNote} onOpenTerm={openTerm} onShowInGraph={showInGraph} />
                )}
                <Suspense fallback={null}>
                  {section === 'graph' && (
                    <GraphView archive={archive} search={search} selectedTerm={selectedTerm} selectedNote={selectedNote}
                      onSelectTerm={setSelectedTerm} onSelectNote={setSelectedNote} onOpenInNotes={openInNotes} />
                  )}
                  {section === 'vocabulary' && state && <VocabularyView vocabulary={state.vocabulary} search={search} />}
                  {section === 'snippets' && state && <SnippetsView snippets={state.snippets} search={search} />}
                  {section === 'studio' && state?.studio && <StudioView studio={state.studio} vocabulary={state.vocabulary} />}
                  {section === 'settings' && state && <SettingsView state={state} onPractice={() => go('practice')} />}
                  {section === 'practice' && state && <PracticeView state={state} />}
                </Suspense>
              </motion.div>
            </AnimatePresence>
          </main>
        </div>
        <AnimatePresence>{state && !state.settings.setupDone && <Suspense fallback={null}><SetupView key="setup" state={state} onPractice={() => go('practice')} /></Suspense>}</AnimatePresence>
        {state?.correction && <CorrectionReview key={state.correction.id} draft={state.correction} learning={state.settings.learnCorrections} />}
      </ToastProvider>
    </MotionConfig>
  )
}
