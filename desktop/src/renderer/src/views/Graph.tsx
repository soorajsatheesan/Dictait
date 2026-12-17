import { forceCollide, forceLink, forceManyBody, forceSimulation, forceX, forceY, type Simulation, type SimulationLinkDatum, type SimulationNodeDatum } from 'd3-force'
import { animate, AnimatePresence, motion, useMotionValue } from 'motion/react'
import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { Minus, MousePointerClick, Plus, Scan } from 'lucide-react'
import type { ArchivedNote, ArchivedTerm } from '@shared/types'
import { EmptyState, TermChip } from '../components/ui'
import { dayLabel, timeLabel } from '../lib/format'
import { MAX_GRAPH_NOTES, visibleGraphSlice } from '../lib/graph'
import { kindOf, kinds } from '../lib/kinds'
export { MAX_GRAPH_NOTES, visibleGraphSlice }
import { smooth } from '../lib/motion'
import type { ArchiveModel } from '../lib/store'
import { NoteDetail } from './Notes'

interface GraphNode extends SimulationNodeDatum {
  id: string
  type: 'term' | 'note'
  term?: ArchivedTerm
  note?: ArchivedNote
  r: number
  order: number
}
interface GraphEdge extends SimulationLinkDatum<GraphNode> {
  id: string
  kind: 'cooccur' | 'mention'
  weight: number
}

const MIN_ZOOM = 0.25, MAX_ZOOM = 4

function seed(id: string): number {
  let hash = 2166136261
  for (let index = 0; index < id.length; index++) hash = Math.imul(hash ^ id.charCodeAt(index), 16777619)
  return ((hash >>> 0) % 10_000) / 10_000
}

export function GraphView({ archive, search, selectedTerm, selectedNote, onSelectTerm, onSelectNote, onOpenInNotes }: {
  archive: ArchiveModel; search: string; selectedTerm: number | null; selectedNote: string | null
  onSelectTerm: (id: number | null) => void; onSelectNote: (id: string | null) => void; onOpenInNotes: (id: string) => void
}) {
  // The graph draws the most recent notes plus terms-only entries; Notes searches everything.
  const { notes, terms } = useMemo(() => visibleGraphSlice(archive), [archive])

  const graph = useMemo(() => {
    const termIDs = new Set(terms.map((term) => term.id))
    const nodes: GraphNode[] = [
      ...terms.map((term, order) => ({ id: `t:${term.id}`, type: 'term' as const, term, order, r: 4.5 + Math.min(10, Math.sqrt(term.mentions) * 2.3) })),
      ...notes.map((note, order) => ({ id: `n:${note.id}`, type: 'note' as const, note, order: terms.length + order, r: 4.2 }))
    ]
    const nodesById = new Map(nodes.map((node) => [node.id, node]))
    const edges: GraphEdge[] = []
    for (const link of archive.links) {
      if (termIDs.has(link.source) && termIDs.has(link.target)) edges.push({ id: `l:${link.source}:${link.target}`, source: `t:${link.source}`, target: `t:${link.target}`, kind: 'cooccur', weight: link.weight })
    }
    for (const note of notes) for (const term of note.terms) {
      if (termIDs.has(term)) edges.push({ id: `m:${note.id}:${term}`, source: `n:${note.id}`, target: `t:${term}`, kind: 'mention', weight: 1 })
    }
    const neighbors = new Map<string, Set<string>>()
    for (const edge of edges) {
      const a = edge.source as string, b = edge.target as string
      if (!neighbors.has(a)) neighbors.set(a, new Set())
      if (!neighbors.has(b)) neighbors.set(b, new Set())
      neighbors.get(a)!.add(b); neighbors.get(b)!.add(a)
    }
    return { nodes, nodesById, edges, neighbors }
  }, [terms, notes, archive.links])

  if (archive.loaded && graph.nodes.length === 0) {
    return (
      <div className="graph-empty">
        <EmptyState art="orbit" title="Nothing to connect yet" detail="Names, projects and topics you mention while dictating show up here, linked by the notes they appear in." />
      </div>
    )
  }

  return (
    <div className="graph-view">
      <GraphCanvas graph={graph} search={search} selectedTerm={selectedTerm} selectedNote={selectedNote}
        onSelectTerm={onSelectTerm} onSelectNote={onSelectNote} counts={{ notes: notes.length, terms: terms.length, total: archive.notes.length }} />
      <Inspector archive={archive} selectedTerm={selectedTerm} selectedNote={selectedNote}
        onSelectTerm={onSelectTerm} onSelectNote={onSelectNote} onOpenInNotes={onOpenInNotes} />
    </div>
  )
}

function GraphCanvas({ graph, search, selectedTerm, selectedNote, onSelectTerm, onSelectNote, counts }: {
  graph: { nodes: GraphNode[]; nodesById: Map<string, GraphNode>; edges: GraphEdge[]; neighbors: Map<string, Set<string>> }
  search: string; selectedTerm: number | null; selectedNote: string | null
  onSelectTerm: (id: number | null) => void; onSelectNote: (id: string | null) => void
  counts: { notes: number; terms: number; total: number }
}) {
  const container = useRef<HTMLDivElement>(null)
  const canvasRef = useRef<HTMLCanvasElement>(null)
  const ctxRef = useRef<CanvasRenderingContext2D | null>(null)
  const tipEl = useRef<HTMLDivElement>(null)
  const simulation = useRef<Simulation<GraphNode, GraphEdge> | null>(null)
  const positions = useRef(new Map<string, { x: number; y: number }>())
  const fitted = useRef(false)
  const interactingRef = useRef(false)
  const [size, setSize] = useState({ width: 0, height: 0 })
  const sizeRef = useRef(size)
  sizeRef.current = size
  const [hovered, setHovered] = useState<string | null>(null)
  const hoveredIdRef = useRef<string | null>(null)
  hoveredIdRef.current = hovered
  const tx = useMotionValue(0), ty = useMotionValue(0), k = useMotionValue(1)

  const hoveredNode = hovered ? graph.nodesById.get(hovered) : undefined
  const hoveredRef = useRef<GraphNode | undefined>(undefined)
  hoveredRef.current = hoveredNode

  const positionTip = useCallback((node: GraphNode | undefined) => {
    const tip = tipEl.current
    if (!tip || !node) return
    const { width } = sizeRef.current
    const rawX = (node.x ?? 0) * k.get() + tx.get()
    const rawY = (node.y ?? 0) * k.get() + ty.get()
    const clampedX = width > 280 ? Math.max(140, Math.min(width - 140, rawX)) : rawX
    const below = rawY < 110
    tip.style.left = `${clampedX}px`
    tip.style.top = `${rawY}px`
    tip.style.transform = below ? 'translate(-50%, 16px)' : 'translate(-50%, calc(-100% - 14px))'
  }, [k, tx, ty])

  useEffect(() => { positionTip(hoveredNode) }, [hoveredNode, positionTip, size])

  const selectedID = selectedTerm !== null ? `t:${selectedTerm}` : selectedNote ? `n:${selectedNote}` : null
  const query = search.trim().toLocaleLowerCase()
  const focus = useMemo(() => {
    const active = hovered ?? selectedID
    if (active) return new Set([active, ...(graph.neighbors.get(active) ?? [])])
    if (query) {
      return new Set(graph.nodes.filter((node) => (node.term?.name ?? node.note?.body ?? '').toLocaleLowerCase().includes(query)).map((node) => node.id))
    }
    return null
  }, [hovered, selectedID, query, graph])
  const center = hovered ?? selectedID
  const topTerms = useMemo(() => new Set(graph.nodes.filter((node) => node.type === 'term').slice(0, 14).map((node) => node.id)), [graph.nodes])

  const focusRef = useRef<Set<string> | null>(null)
  const centerRef = useRef<string | null>(null)
  const selectedRef = useRef<string | null>(null)
  const topTermsRef = useRef<Set<string>>(topTerms)
  focusRef.current = focus
  centerRef.current = center
  selectedRef.current = selectedID
  topTermsRef.current = topTerms

  const themeRef = useRef<{
    muted: string; text2: string; strong: string; surface: string; bg: string; gridDot: string; font: string; kindColors: Record<string, string>
  }>({ muted: '#888', text2: '#aaa', strong: '#fff', surface: '#18181b', bg: '#070708', gridDot: 'rgba(255,255,255,0.08)', font: 'system-ui, sans-serif', kindColors: {} })
  const vignetteRef = useRef<{ key: string; grad: CanvasGradient } | null>(null)

  const readTheme = useCallback(() => {
    const host = container.current
    if (!host) return
    const styles = getComputedStyle(host)
    const get = (name: string, fallback: string) => styles.getPropertyValue(name).trim() || fallback
    const kindColors: Record<string, string> = {}
    for (const key of Object.keys(kinds)) kindColors[key] = get(`--kind-${key}`, '#a1a1aa')
    themeRef.current = {
      muted: get('--text-3', '#888'),
      text2: get('--text-2', '#aaa'),
      strong: get('--text', '#fff'),
      surface: get('--surface', '#18181b'),
      bg: get('--graph-bg', '#070708'),
      gridDot: get('--grid-dot', 'rgba(255,255,255,0.08)'),
      font: get('--font-ui', 'system-ui, sans-serif'),
      kindColors
    }
    vignetteRef.current = null
  }, [])

  // Render the entire graph (dot grid, edges, nodes, labels, vignette) onto one CPU-backed 2D canvas
  // so WebKit creates zero per-node SVG DOM/compositing layers.
  const drawGraph = useCallback(() => {
    const canvas = canvasRef.current
    if (!canvas) return
    const { width, height } = sizeRef.current
    if (!width || !height) return
    const ratio = window.devicePixelRatio || 2
    const dw = Math.round(width * ratio), dh = Math.round(height * ratio)
    if (canvas.width !== dw || canvas.height !== dh) {
      canvas.width = dw; canvas.height = dh
    }
    const ctx = ctxRef.current?.canvas === canvas ? ctxRef.current : (ctxRef.current = canvas.getContext('2d', { willReadFrequently: true }))
    if (!ctx) return

    const theme = themeRef.current
    const panX = tx.get(), panY = ty.get(), scale = k.get()
    ctx.setTransform(ratio, 0, 0, ratio, 0, 0)
    ctx.fillStyle = theme.bg
    ctx.fillRect(0, 0, width, height)

    // Dot grid in screen space (skip or widen when zoomed very far out).
    let step = 24 * scale
    while (step < 10) step *= 2
    const dotSize = Math.max(1, Math.min(2.5, 1.8 * scale))
    const ox = ((panX % step) + step) % step
    const oy = ((panY % step) + step) % step
    ctx.fillStyle = theme.gridDot
    ctx.beginPath()
    for (let x = ox; x < width; x += step) {
      for (let y = oy; y < height; y += step) ctx.rect(x, y, dotSize, dotSize)
    }
    ctx.fill()

    ctx.translate(panX, panY)
    ctx.scale(scale, scale)

    const activeFocus = focusRef.current
    const activeCenter = centerRef.current
    const activeSelected = selectedRef.current
    const activeHover = hoveredIdRef.current
    const zoomedIn = scale >= 1.45
    const tops = topTermsRef.current

    // 1. Edges (batched by visual bucket).
    const drawEdgesPass = (filter: 'dim' | 'mention' | 'cooccur' | 'lit') => {
      ctx.beginPath()
      for (const edge of graph.edges) {
        const a = typeof edge.source === 'object' ? (edge.source as GraphNode) : graph.nodesById.get(edge.source as string)
        const b = typeof edge.target === 'object' ? (edge.target as GraphNode) : graph.nodesById.get(edge.target as string)
        if (!a || !b) continue
        const lit = activeCenter !== null && (a.id === activeCenter || b.id === activeCenter)
        const dim = activeFocus !== null && !(activeFocus.has(a.id) && activeFocus.has(b.id))
        const bucket = lit ? 'lit' : dim ? 'dim' : edge.kind
        if (bucket !== filter) continue
        const ax = a.x ?? 0, ay = a.y ?? 0, bx = b.x ?? 0, by = b.y ?? 0
        ctx.moveTo(ax, ay)
        if (edge.kind === 'cooccur') ctx.quadraticCurveTo((ax + bx) / 2 + (by - ay) * 0.14, (ay + by) / 2 - (bx - ax) * 0.14, bx, by)
        else ctx.lineTo(bx, by)
      }
      ctx.stroke()
    }
    ctx.strokeStyle = theme.muted
    ctx.setLineDash([])
    if (activeFocus) {
      ctx.globalAlpha = 0.06; ctx.lineWidth = 0.7; drawEdgesPass('dim')
    }
    ctx.globalAlpha = 0.32; ctx.lineWidth = 0.7; drawEdgesPass('mention')
    ctx.globalAlpha = 0.4; ctx.lineWidth = 1.1; ctx.setLineDash([2, 4]); drawEdgesPass('cooccur')
    if (activeCenter) {
      ctx.strokeStyle = theme.strong; ctx.globalAlpha = 0.85; ctx.lineWidth = 1.4; ctx.setLineDash([]); drawEdgesPass('lit')
    }
    ctx.setLineDash([])

    // 2. Note nodes (rotated diamonds, drawn under terms).
    const noteD = 3.6 * Math.SQRT2
    const ringD = 7 * Math.SQRT2
    const drawDiamond = (cx: number, cy: number, d: number) => {
      ctx.moveTo(cx, cy - d); ctx.lineTo(cx + d, cy); ctx.lineTo(cx, cy + d); ctx.lineTo(cx - d, cy); ctx.closePath()
    }
    for (const dimPass of [true, false]) {
      if (dimPass && !activeFocus) continue
      ctx.globalAlpha = dimPass ? 0.16 : 1
      ctx.fillStyle = theme.surface
      ctx.strokeStyle = theme.muted
      ctx.lineWidth = 1.2
      ctx.beginPath()
      for (const node of graph.nodes) {
        if (node.type !== 'note') continue
        const dim = activeFocus !== null && !activeFocus.has(node.id)
        if (dim !== dimPass || node.id === activeSelected || node.id === activeHover) continue
        drawDiamond(node.x ?? 0, node.y ?? 0, noteD)
      }
      ctx.fill()
      ctx.stroke()
    }
    // Highlighted/selected note nodes
    for (const id of [activeHover, activeSelected]) {
      if (!id) continue
      const node = graph.nodesById.get(id)
      if (!node || node.type !== 'note') continue
      const x = node.x ?? 0, y = node.y ?? 0
      const selected = id === activeSelected
      ctx.globalAlpha = 1
      ctx.fillStyle = selected ? theme.strong : theme.surface
      ctx.strokeStyle = theme.strong
      ctx.lineWidth = 1.2
      ctx.beginPath(); drawDiamond(x, y, noteD); ctx.fill(); ctx.stroke()
      if (selected) {
        ctx.lineWidth = 1.5
        ctx.beginPath(); drawDiamond(x, y, ringD); ctx.stroke()
      }
    }

    // 3. Term nodes (halo + dot + optional selection ring).
    const fallbackKind = theme.kindColors.term ?? '#a1a1aa'
    for (const node of graph.nodes) {
      if (node.type !== 'term') continue
      const x = node.x ?? 0, y = node.y ?? 0
      const dim = activeFocus !== null && !activeFocus.has(node.id)
      const selected = node.id === activeSelected
      const isHover = node.id === activeHover
      const baseAlpha = dim ? 0.16 : 1
      const color = theme.kindColors[node.term!.kind] ?? fallbackKind
      ctx.fillStyle = color
      ctx.globalAlpha = baseAlpha * (isHover || selected ? 0.28 : 0.12)
      ctx.beginPath(); ctx.arc(x, y, node.r + 5, 0, Math.PI * 2); ctx.fill()
      ctx.globalAlpha = baseAlpha
      ctx.beginPath(); ctx.arc(x, y, isHover ? node.r * 1.15 : node.r, 0, Math.PI * 2); ctx.fill()
      if (selected) {
        ctx.strokeStyle = theme.strong
        ctx.lineWidth = 1.5
        ctx.beginPath(); ctx.arc(x, y, node.r + 4.5, 0, Math.PI * 2); ctx.stroke()
      }
    }

    // 4. Term labels (stroke-backed for legibility over edges).
    const regularFont = `500 10.5px ${theme.font}`
    const strongFont = `650 10.5px ${theme.font}`
    ctx.textAlign = 'center'
    ctx.textBaseline = 'alphabetic'
    ctx.lineJoin = 'round'
    ctx.lineWidth = 4
    ctx.strokeStyle = theme.bg
    ctx.font = regularFont
    let centerNode: GraphNode | null = null
    for (const node of graph.nodes) {
      if (node.type !== 'term') continue
      if (node.id === activeCenter) { centerNode = node; continue }
      if (!(zoomedIn || tops.has(node.id) || (activeFocus?.has(node.id) ?? false))) continue
      const dim = activeFocus !== null && !activeFocus.has(node.id)
      const x = node.x ?? 0, y = (node.y ?? 0) + node.r + 14
      ctx.globalAlpha = dim ? 0.2 : 1
      ctx.fillStyle = theme.text2
      ctx.strokeText(node.term!.name, x, y)
      ctx.fillText(node.term!.name, x, y)
    }
    if (centerNode && centerNode.term) {
      const x = centerNode.x ?? 0, y = (centerNode.y ?? 0) + centerNode.r + 14
      ctx.globalAlpha = 1
      ctx.font = strongFont
      ctx.fillStyle = theme.strong
      ctx.strokeText(centerNode.term.name, x, y)
      ctx.fillText(centerNode.term.name, x, y)
    }

    // 5. Soft radial edge vignette.
    ctx.setTransform(ratio, 0, 0, ratio, 0, 0)
    const vKey = `${width}x${height}:${theme.bg}`
    let vig = vignetteRef.current
    if (!vig || vig.key !== vKey) {
      const r = Math.max(width, height) * 0.7
      const grad = ctx.createRadialGradient(width * 0.5, height * 0.45, 0, width * 0.5, height * 0.45, r)
      grad.addColorStop(0.55, 'rgba(0,0,0,0)')
      grad.addColorStop(1, theme.bg)
      vig = { key: vKey, grad }
      vignetteRef.current = vig
    }
    ctx.globalAlpha = 0.9
    ctx.fillStyle = vig.grad
    ctx.fillRect(0, 0, width, height)
    ctx.globalAlpha = 1
  }, [graph, tx, ty, k])

  useEffect(() => {
    readTheme()
    drawGraph()
    const scheme = window.matchMedia('(prefers-color-scheme: dark)')
    const onChange = () => { readTheme(); drawGraph() }
    scheme.addEventListener('change', onChange)
    return () => scheme.removeEventListener('change', onChange)
  }, [readTheme, drawGraph])

  // Pan and zoom live in motion values and coalesce tx/ty/k updates to once per animation frame.
  useEffect(() => {
    let raf = 0
    const update = () => {
      raf = 0
      positionTip(hoveredRef.current)
      drawGraph()
    }
    const schedule = () => { if (!raf) raf = requestAnimationFrame(update) }
    update()
    const offs = [tx.on('change', schedule), ty.on('change', schedule), k.on('change', schedule)]
    return () => { offs.forEach((off) => off()); if (raf) cancelAnimationFrame(raf) }
  }, [tx, ty, k, positionTip, drawGraph])

  useEffect(() => {
    const element = container.current
    if (!element) return
    const observer = new ResizeObserver(([entry]) => setSize({ width: entry.contentRect.width, height: entry.contentRect.height }))
    observer.observe(element)
    return () => observer.disconnect()
  }, [])

  const fit = useCallback((animated: boolean) => {
    const { width, height } = size
    if (!width || !height || graph.nodes.length === 0) return
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity
    for (const node of graph.nodes) {
      minX = Math.min(minX, (node.x ?? 0) - node.r); maxX = Math.max(maxX, (node.x ?? 0) + node.r)
      minY = Math.min(minY, (node.y ?? 0) - node.r); maxY = Math.max(maxY, (node.y ?? 0) + node.r + 16)
    }
    const scale = Math.max(MIN_ZOOM, Math.min(1.6, (width - 120) / Math.max(1, maxX - minX), (height - 140) / Math.max(1, maxY - minY)))
    const targetX = width / 2 - ((minX + maxX) / 2) * scale, targetY = height / 2 - ((minY + maxY) / 2) * scale - 10
    if (animated) {
      void animate(k, scale, smooth); void animate(tx, targetX, smooth); void animate(ty, targetY, smooth)
    } else { k.set(scale); tx.set(targetX); ty.set(targetY) }
  }, [size, graph.nodes, k, tx, ty])

  const applyPositions = useCallback(() => {
    for (const node of graph.nodes) {
      positions.current.set(node.id, { x: node.x ?? 0, y: node.y ?? 0 })
    }
    drawGraph()
    positionTip(hoveredRef.current)
  }, [graph, positionTip, drawGraph])

  // A live force layout that settles into place, keeping positions across refreshes.
  useEffect(() => {
    const known = positions.current
    let fresh = 0
    for (const node of graph.nodes) {
      const previous = known.get(node.id)
      if (previous) { node.x = previous.x; node.y = previous.y; continue }
      fresh++
      const angle = seed(node.id) * Math.PI * 2, radius = 40 + seed(node.id + '#') * 160
      node.x = Math.cos(angle) * radius; node.y = Math.sin(angle) * radius
    }
    const sim = forceSimulation<GraphNode>(graph.nodes)
      .force('link', forceLink<GraphNode, GraphEdge>(graph.edges).id((node) => node.id)
        .distance((edge) => (edge.kind === 'mention' ? 36 : 78))
        .strength((edge) => (edge.kind === 'mention' ? 0.65 : Math.min(0.4, 0.1 * edge.weight))))
      .force('charge', forceManyBody<GraphNode>().strength((node) => (node.type === 'term' ? -230 : -50)).distanceMax(460))
      .force('collide', forceCollide<GraphNode>((node) => node.r + (node.type === 'term' ? 12 : 4)))
      .force('x', forceX(0).strength(0.045))
      .force('y', forceY(0).strength(0.065))
      .alphaDecay(0.04)
      .alphaMin(0.02)
      .stop()
    if (fresh > graph.nodes.length / 3) for (let index = 0; index < 120; index++) sim.tick()
    applyPositions()
    sim.alpha(fresh ? 0.3 : 0.05)
    sim.on('tick', applyPositions)
    sim.restart()
    simulation.current = sim
    return () => { sim.stop() }
  }, [graph, applyPositions])

  useEffect(() => {
    if (!fitted.current && size.width && graph.nodes.length) { fitted.current = true; fit(false); k.set(k.get() * 0.9); fit(true) }
  }, [size, graph.nodes.length, fit, k])

  useEffect(() => { drawGraph() }, [focus, center, selectedID, size, drawGraph])

  // Trackpad: pinch zooms around the pointer, two-finger scroll pans.
  useEffect(() => {
    const element = container.current
    if (!element) return
    const onWheel = (event: WheelEvent) => {
      event.preventDefault()
      const rect = element.getBoundingClientRect()
      if (event.ctrlKey || event.metaKey) {
        const px = event.clientX - rect.left, py = event.clientY - rect.top
        const current = k.get(), next = Math.max(MIN_ZOOM, Math.min(MAX_ZOOM, current * Math.exp(-event.deltaY * 0.01)))
        tx.set(px - (px - tx.get()) * (next / current)); ty.set(py - (py - ty.get()) * (next / current)); k.set(next)
      } else {
        tx.set(tx.get() - event.deltaX); ty.set(ty.get() - event.deltaY)
      }
    }
    element.addEventListener('wheel', onWheel, { passive: false })
    return () => element.removeEventListener('wheel', onWheel)
  }, [k, tx, ty])

  const zoomBy = (factor: number) => {
    const { width, height } = size
    const current = k.get(), next = Math.max(MIN_ZOOM, Math.min(MAX_ZOOM, current * factor))
    void animate(tx, width / 2 - (width / 2 - tx.get()) * (next / current), smooth)
    void animate(ty, height / 2 - (height / 2 - ty.get()) * (next / current), smooth)
    void animate(k, next, smooth)
  }

  const hitTest = useCallback((clientX: number, clientY: number): GraphNode | undefined => {
    const rect = container.current?.getBoundingClientRect()
    if (!rect) return undefined
    const scale = k.get()
    const gx = (clientX - rect.left - tx.get()) / scale
    const gy = (clientY - rect.top - ty.get()) / scale
    const minHit = 9 / scale
    // Terms render above notes, so test them first (top-down order).
    let best: GraphNode | undefined
    let bestDist = Infinity
    for (const pass of ['term', 'note'] as const) {
      for (let i = graph.nodes.length - 1; i >= 0; i--) {
        const node = graph.nodes[i]
        if (node.type !== pass) continue
        const dx = gx - (node.x ?? 0), dy = gy - (node.y ?? 0)
        const hr = Math.max(pass === 'term' ? node.r + 4 : 9, minHit)
        const d2 = dx * dx + dy * dy
        if (d2 <= hr * hr && d2 < bestDist) { bestDist = d2; best = node }
      }
      if (best) return best
    }
    return undefined
  }, [graph.nodes, k, tx, ty])

  const onPointerMove = (event: React.PointerEvent<HTMLCanvasElement>) => {
    if (interactingRef.current) return
    const hit = hitTest(event.clientX, event.clientY)
    const nextId = hit?.id ?? null
    if (nextId !== hoveredIdRef.current) setHovered(nextId)
    event.currentTarget.style.cursor = hit ? 'pointer' : 'grab'
  }

  const onPointerLeave = () => {
    if (!interactingRef.current && hoveredIdRef.current !== null) setHovered(null)
  }

  const onPointerDown = (event: React.PointerEvent<HTMLCanvasElement>) => {
    if (event.button !== 0) return
    const target = event.currentTarget
    const hit = hitTest(event.clientX, event.clientY)
    interactingRef.current = true
    target.setPointerCapture(event.pointerId)
    if (hit) {
      target.style.cursor = 'grabbing'
      const activeSim = simulation.current
      const rect = container.current!.getBoundingClientRect()
      const toGraph = (x: number, y: number) => ({ x: (x - rect.left - tx.get()) / k.get(), y: (y - rect.top - ty.get()) / k.get() })
      const grab = toGraph(event.clientX, event.clientY)
      const offsetX = (hit.x ?? 0) - grab.x, offsetY = (hit.y ?? 0) - grab.y
      const originX = event.clientX, originY = event.clientY
      let dragging = false
      const move = (next: PointerEvent) => {
        if (simulation.current !== activeSim) return
        if (!dragging && Math.hypot(next.clientX - originX, next.clientY - originY) < 4) return
        if (!dragging) { dragging = true; activeSim?.alphaTarget(0.25).restart() }
        const point = toGraph(next.clientX, next.clientY)
        hit.fx = point.x + offsetX; hit.fy = point.y + offsetY
      }
      const up = (end: PointerEvent) => {
        interactingRef.current = false
        target.removeEventListener('pointermove', move)
        target.removeEventListener('pointerup', up)
        target.removeEventListener('pointercancel', up)
        target.style.cursor = hitTest(end.clientX, end.clientY) ? 'pointer' : 'grab'
        hit.fx = null; hit.fy = null
        if (simulation.current === activeSim) activeSim?.alphaTarget(0)
        if (dragging) return
        if (hit.type === 'term') { onSelectTerm(hit.term!.id); onSelectNote(null) }
        else { onSelectNote(hit.note!.id); onSelectTerm(null) }
      }
      target.addEventListener('pointermove', move)
      target.addEventListener('pointerup', up)
      target.addEventListener('pointercancel', up)
      return
    }
    target.style.cursor = 'grabbing'
    const startX = event.clientX - tx.get(), startY = event.clientY - ty.get()
    let moved = false
    tx.stop(); ty.stop()
    const move = (next: PointerEvent) => {
      if (Math.abs(next.clientX - startX - tx.get()) + Math.abs(next.clientY - startY - ty.get()) > 2) moved = true
      tx.set(next.clientX - startX); ty.set(next.clientY - startY)
    }
    const up = (end: PointerEvent) => {
      interactingRef.current = false
      target.removeEventListener('pointermove', move)
      target.removeEventListener('pointerup', up)
      target.removeEventListener('pointercancel', up)
      target.style.cursor = hitTest(end.clientX, end.clientY) ? 'pointer' : 'grab'
      if (!moved) { onSelectTerm(null); onSelectNote(null); return }
      void animate(tx, tx.get(), { type: 'inertia', velocity: tx.getVelocity(), power: 0.25, timeConstant: 260 })
      void animate(ty, ty.get(), { type: 'inertia', velocity: ty.getVelocity(), power: 0.25, timeConstant: 260 })
    }
    target.addEventListener('pointermove', move)
    target.addEventListener('pointerup', up)
    target.addEventListener('pointercancel', up)
  }

  const presentKinds = useMemo(() => {
    const tally = new Map<string, number>()
    for (const node of graph.nodes) {
      if (!node.term) continue
      const kind = kinds[node.term.kind] ? node.term.kind : 'term'
      tally.set(kind, (tally.get(kind) ?? 0) + 1)
    }
    return [...tally].sort((a, b) => b[1] - a[1])
  }, [graph.nodes])

  return (
    <div className="graph" ref={container}>
      <canvas
        ref={canvasRef}
        className="graph-edges-canvas graph-canvas"
        data-nodes={graph.nodes.length}
        style={{ width: size.width, height: size.height }}
        role="img"
        aria-label={`Memory graph with ${counts.terms} terms and ${counts.notes} notes`}
        onPointerMove={onPointerMove}
        onPointerLeave={onPointerLeave}
        onPointerDown={onPointerDown}
      />

      <AnimatePresence>
        {hoveredNode?.note && (
          <motion.div ref={tipEl} key={hoveredNode.id} className="graph-tip" initial={{ opacity: 0, y: 4 }} animate={{ opacity: 1, y: 0 }} exit={{ opacity: 0 }} transition={{ duration: 0.12 }}>
            <div className="eyebrow">{dayLabel(hoveredNode.note.created)} · {timeLabel(hoveredNode.note.created)}</div>
            <div className="graph-tip-body">{hoveredNode.note.body.slice(0, 140)}{hoveredNode.note.body.length > 140 ? '…' : ''}</div>
          </motion.div>
        )}
      </AnimatePresence>

      <div className="graph-legend">
        {presentKinds.map(([kind, count]) => (
          <span key={kind} className="legend-item"><i style={{ background: kindOf(kind).color }} />{kindOf(kind).label}<b>{count}</b></span>
        ))}
        {counts.notes > 0 && <span className="legend-item"><i className="legend-note" />Dictation<b>{counts.notes}</b></span>}
        {counts.total > counts.notes && <span className="legend-more">Showing latest {counts.notes} of {counts.total}</span>}
      </div>
      <div className="graph-controls">
        <button type="button" className="icon-btn" onClick={() => zoomBy(1 / 1.3)} aria-label="Zoom out" title="Zoom out"><Minus size={15} /></button>
        <button type="button" className="icon-btn" onClick={() => fit(true)} aria-label="Fit graph" title="Fit to window"><Scan size={14} /></button>
        <button type="button" className="icon-btn" onClick={() => zoomBy(1.3)} aria-label="Zoom in" title="Zoom in"><Plus size={15} /></button>
      </div>
    </div>
  )
}

function Inspector({ archive, selectedTerm, selectedNote, onSelectTerm, onSelectNote, onOpenInNotes }: {
  archive: ArchiveModel; selectedTerm: number | null; selectedNote: string | null
  onSelectTerm: (id: number | null) => void; onSelectNote: (id: string | null) => void; onOpenInNotes: (id: string) => void
}) {
  const term = selectedTerm !== null ? archive.termsById.get(selectedTerm) : undefined
  const note = selectedNote ? archive.notesById.get(selectedNote) : undefined
  const connected = useMemo(() => (term ? archive.notes.filter((item) => item.terms.includes(term.id)) : []), [term, archive.notes])
  const related = useMemo(() => {
    if (!term) return []
    return archive.links.filter((link) => link.source === term.id || link.target === term.id)
      .sort((a, b) => b.weight - a.weight).slice(0, 10)
      .map((link) => ({ term: archive.termsById.get(link.source === term.id ? link.target : link.source), weight: link.weight }))
      .filter((item): item is { term: ArchivedTerm; weight: number } => Boolean(item.term))
  }, [term, archive.links, archive.termsById])

  return (
    <aside className="inspector">
      <AnimatePresence mode="popLayout" initial={false}>
        {term ? (
          <motion.div key={`t${term.id}`} className="inspector-inner" initial={{ opacity: 0, x: 12 }} animate={{ opacity: 1, x: 0 }} exit={{ opacity: 0, transition: { duration: 0.08 } }} transition={smooth}>
            <div className="inspector-head">
              <div className="eyebrow kind-eyebrow" style={{ '--kind': kindOf(term.kind).color } as React.CSSProperties}><i />{kindOf(term.kind).label}</div>
              <h2 className="display inspector-title">{term.name}</h2>
              <p className="muted">{term.mentions} {term.mentions === 1 ? 'mention' : 'mentions'} · {connected.length} {connected.length === 1 ? 'dictation' : 'dictations'}</p>
            </div>
            {related.length > 0 && (
              <div className="inspector-block">
                <div className="eyebrow">Often said with</div>
                <div className="chips">
                  {related.map(({ term: other, weight }) => (
                    <TermChip key={other.id} name={other.name} color={kindOf(other.kind).color} meta={weight > 1 ? `×${weight}` : undefined} onClick={() => onSelectTerm(other.id)} />
                  ))}
                </div>
              </div>
            )}
            <div className="inspector-block grow">
              <div className="eyebrow">Dictations</div>
              <div className="inspector-notes">
                {connected.map((item) => (
                  <button key={item.id} type="button" className="inspector-note" onClick={() => { onSelectNote(item.id); onSelectTerm(null) }}>
                    <span className="faint mono">{dayLabel(item.created)} · {timeLabel(item.created)}</span>
                    <span className="inspector-note-body">{item.body}</span>
                  </button>
                ))}
              </div>
            </div>
          </motion.div>
        ) : note ? (
          <motion.div key={`n${note.id}`} className="inspector-inner scroll" initial={{ opacity: 0, x: 12 }} animate={{ opacity: 1, x: 0 }} exit={{ opacity: 0, transition: { duration: 0.08 } }} transition={smooth}>
            <NoteDetail note={note} archive={archive} compact onOpenTerm={(id) => { onSelectTerm(id); onSelectNote(null) }} onOpenInNotes={onOpenInNotes} />
          </motion.div>
        ) : (
          <motion.div key="hint" className="inspector-inner inspector-hint" initial={{ opacity: 0 }} animate={{ opacity: 1 }} exit={{ opacity: 0, transition: { duration: 0.08 } }} transition={smooth}>
            <MousePointerClick size={22} strokeWidth={1.6} className="faint" />
            <h3 className="display">Follow a thread</h3>
            <p className="muted">Pick a term to see where you said it and what it travels with. Diamonds are dictations.</p>
            <ul className="hint-list">
              <li><span>Drag</span> a node to untangle</li>
              <li><span>Pinch</span> or scroll to explore</li>
              <li><span>Hover</span> to light up neighbours</li>
            </ul>
          </motion.div>
        )}
      </AnimatePresence>
    </aside>
  )
}
