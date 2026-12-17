import type { Archive, ArchivedNote, ArchivedTerm } from '@shared/types'

export const MAX_GRAPH_NOTES = 150

/** Terms shown in the graph: terms from the visible note slice plus any terms-only entries (not tied to older notes). */
export function visibleGraphSlice(archive: Pick<Archive, 'notes' | 'terms'>): { notes: ArchivedNote[]; terms: ArchivedTerm[] } {
  const notes = archive.notes.slice(0, MAX_GRAPH_NOTES)
  const used = new Set<number>()
  for (const note of notes) for (const id of note.terms) used.add(id)
  const allNoteTerms = new Set<number>()
  for (const note of archive.notes) for (const id of note.terms) allNoteTerms.add(id)
  const terms = archive.terms.filter((term) => used.has(term.id) || !allNoteTerms.has(term.id))
  return { notes, terms }
}
