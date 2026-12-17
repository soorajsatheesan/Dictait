import { useState } from 'react'
import type { StudioState, VocabularyEntry } from '@shared/types'
import { api } from '../lib/store'
import { useToast } from '../components/ui'

import { composePrompt, promptSections as parts } from '../lib/prompt'
const options = [
  ['phonetic', 'Phonetic memory', 'Match close English spellings of capitalized vocabulary names. Exact aliases take priority.'],
  ['developer', 'Developer mode', 'Try “camel case user settings”, “file name app coordinator dot swift”, “margin 16 pixels” or “function named get user details”. Commands only type text.'],
  ['learning', 'Suggest repeated corrections', 'Check short pastes once after 10 seconds in the same focused, non-password field. Save changed word pairs locally and suggest after two edits. Turning this off clears pending pairs.']
] as const

export function StudioView({ studio, vocabulary }: { studio: StudioState; vocabulary: VocabularyEntry[] }) {
  const toast = useToast()
  const [section, select] = useState(studio.capture || 'Draft')
  const [edited, edit] = useState<string | null>(null)
  const [rules, setRules] = useState(studio.projects)
  const [scanning, scan] = useState(false)
  const saved = studio.blocks[section] || ''
  const value = edited ?? saved
  const dirty = value !== saved
  const prompt = composePrompt({ ...studio.blocks, [section]: value })
  const output = section === 'Draft' ? value : prompt

  async function send(action: string, text: string) {
    try {
      const error = await api.studioAction!(action, text)
      if (error) toast(error)
      return !error
    } catch { toast('Couldn’t update Studio.'); return false }
  }
  async function copy() {
    try { await api.copyText(output); toast('Copied to clipboard.') }
    catch { toast('Couldn’t copy the text.') }
  }
  async function importProject() {
    scan(true)
    try {
      const incoming = await api.importNames!()
      if (incoming) setRules(old => [...new Set([old, incoming].join('\n').split('\n').filter(Boolean))].join('\n'))
      else toast('No project rules added.')
    } catch { toast('Couldn’t read project names.') }
    finally { scan(false) }
  }
  async function approve(pair: string) {
    const [heard, word] = pair.split('|')
    const existing = vocabulary.find(v => v.word.toLowerCase() === word.toLowerCase())
    const alias = [...new Set([...(existing?.alias || '').split('|'), heard].map(a => a.trim()).filter(Boolean))].join(' | ')
    const result = await api.addWord(word, alias, existing?.id)
    toast(result.feedback)
    if (result.ok) await send('dismiss', pair)
  }

  return <div className="vocab scroll-area"><div className="vocab-inner studio">
    <section className="teach">
      <h3 className="display teach-title">Draft &amp; prompt composer</h3>
      <p className="field-help">Choose Draft for a single document or fill in prompt sections. Capture redirects dictation here across apps until you stop or quit. Each recording saves locally.</p>
      {studio.capture && <div className="studio-row"><b>Capturing to {studio.capture}</b>
        <button className="btn secondary" onClick={() => void send('capture', '')}>Stop capture</button></div>}
      <div className="studio-row" role="group" aria-label="Destination">
        {['Draft', ...parts].map(name => <button key={name} className={'btn ' + (name === section ? 'primary' : 'ghost')}
          aria-pressed={name === section} disabled={dirty} onClick={() => { select(name); edit(null) }}>
          {name}{studio.blocks[name] ? ' •' : ''}</button>)}
      </div>
      <label className="field"><span className="field-label">{section}</span>
        <textarea rows={6} maxLength={100000} readOnly={studio.capture === section} value={value}
          placeholder="Start capture, then use your dictation shortcut. Stop capture to edit."
          onChange={e => edit(e.target.value)} /></label>
      <div className="studio-row">
        {dirty ? <>
          <button className="btn primary" onClick={async () => { if (await send(section, value)) edit(null) }}>Save edits</button>
          <button className="btn ghost" onClick={() => edit(null)}>Discard edits</button>
        </> : studio.capture !== section && <button className="btn primary" onClick={() => void send('capture', section)}>Capture to {section}</button>}
        <button className="btn secondary" disabled={!output.trim()} onClick={() => void copy()}>Copy {section === 'Draft' ? 'draft' : 'full prompt'}</button>
      </div>
      {section !== 'Draft' && prompt && <details><summary>Preview full prompt</summary><pre>{prompt}</pre></details>}
    </section>
    <section className="teach">
      <h3 className="display teach-title">Dictation tools</h3>
      {options.map(([key, label, hint]) => <label className="studio-option" key={key}>
        <input type="checkbox" checked={studio[key]} onChange={e => void send(key, e.target.checked ? 'on' : 'off')} />
        <span><strong>{label}</strong><span className="field-help">{hint}</span></span>
      </label>)}
      {Object.entries(studio.corrections).map(([pair, count]) => <div key={pair} className="studio-row">
        <span>{pair.replace('|', ' → ')} · {count} edits</span>
        <button className="btn secondary" onClick={() => void approve(pair)}>Add to vocabulary</button>
        <button className="btn ghost" onClick={() => void send('dismiss', pair)}>Dismiss</button>
      </div>)}
    </section>
    <section className="teach">
      <h3 className="display teach-title">Project vocabulary</h3>
      <p className="field-help">Match a project name in the window title, document path, app or URL. Add one rule per line. Import scans local source names for review. Only saved rules apply.</p>
      <label className="field"><span className="field-label">Project → spoken form → spelling</span>
        <textarea rows={5} value={rules} spellCheck={false} placeholder="Dictait => app coordinator => AppCoordinator" onChange={e => setRules(e.target.value)} /></label>
      <div className="studio-row">
        <button className="btn secondary" disabled={scanning} onClick={() => void importProject()}>{scanning ? 'Scanning…' : 'Import project names'}</button>
        <button className="btn primary" disabled={rules === studio.projects} onClick={async () => { if (await send('projects', rules)) toast('Project rules saved.') }}>Save rules</button>
      </div>
    </section>
  </div></div>
}
