import { BrowserWindow, ipcMain, screen, type Display } from 'electron'
import { execFile } from 'node:child_process'
import { join } from 'node:path'
import { DEFAULT_SHORTCUTS, shortcutKeys, type Shortcuts } from '@shared/shortcuts'
import type { HudKind, HudScreen, HudState, RecorderCommand, RecorderOptions } from '@shared/types'
import type { Coordinator, RecorderBridge, RecorderStopResult } from './coordinator'
import type { NativeScreen } from './helper'
import { paths } from './paths'
import { PENDING } from './recovery'

/** Transparent canvas the island morphs inside; it never takes clicks or focus. */
export const HUD_SIZE = { width: 520, height: 180 }

/**
 * The recording indicator: a black island that grows out of the camera notch
 * (or the top edge on displays without one). Prefers the native Swift NSPanel +
 * AVAudioEngine inside dictait-helper (zero Electron renderer/GPU/AudioService when idle),
 * falling back to an Electron BrowserWindow when unavailable or in preview/test mode.
 */
export class RecordingHUD implements RecorderBridge {
  private window: BrowserWindow | null = null
  private ready: Promise<void> | null = null
  private rendererReady: (() => void) | null = null
  private nativeReady = false
  private nativeChecked = false
  private tracking: NodeJS.Timeout | null = null
  private positioning = false
  private dismissal: NodeJS.Timeout | null = null
  private retract: NodeJS.Timeout | null = null
  private visible = false
  private processingAt: number | null = null
  private reveal: NodeJS.Timeout | null = null
  private nextRequest = 0
  private screens: NativeScreen[] = []
  private currentDisplay: { x: number; y: number; width: number; height: number } | undefined
  private lastSentKey = ''
  private custom: { kind: HudKind; title: string; detail: string } | null = null
  private state: HudState = {
    visible: false, kind: 'info', title: '', detail: '', startedAt: null, screen: { hasNotch: false, notchWidth: 0, notchHeight: 0 },
    live: '', note: '', holding: false, holdStartedAt: null, editing: false, translating: false, destination: null, microphone: '', micQuiet: false,
    shortcut: '⌃ Space'
  }
  private pending = new Map<string, { resolve: (value: unknown) => void; reject: (error: Error) => void; timer: NodeJS.Timeout; requestId: number }>()
  private cleanups: (() => void)[] = []

  constructor(private model: Coordinator, private preload: string, private rendererURL: string | undefined, private rendererDir: string) {
    const onIpc = (channel: string, listener: (...args: any[]) => void) => {
      ipcMain.on(channel, listener)
      this.cleanups.push(() => ipcMain.removeListener?.(channel, listener))
    }
    onIpc('hud:ready', (event: Electron.IpcMainEvent) => {
      if (event.sender !== this.window?.webContents) return
      this.lastSentKey = ''
      this.send()
      this.rendererReady?.()
      this.rendererReady = null
    })
    onIpc('hud:hidden', (event: Electron.IpcMainEvent) => {
      if (event.sender !== this.window?.webContents || this.visible) return
      if (this.retract) { clearTimeout(this.retract); this.retract = null }
      this.window?.hide()
    })
    const onLive = () => { if (this.visible && !this.custom) this.send() }
    model.on('live', onLive)
    this.cleanups.push(() => model.removeListener?.('live', onLive))
    onIpc('recorder:started', (event: Electron.IpcMainEvent, device: string, requestId: number) => {
      if (event.sender !== this.window?.webContents) return
      if (this.settle(event.sender, 'start', null, requestId)) this.model.setMicrophoneDevice(typeof device === 'string' ? device : '')
    })
    onIpc('recorder:failed', (event: Electron.IpcMainEvent, message: string, requestId: number) => this.settle(event.sender, 'start', new Error(String(message)), requestId))
    onIpc('recorder:data', (event: Electron.IpcMainEvent, audio: ArrayBuffer | null, requestId: number) => this.settle(event.sender, 'stop', audio ? Buffer.from(audio) : null, requestId))
    onIpc('recorder:piece', (event: Electron.IpcMainEvent, audio: ArrayBuffer, index: number) => {
      if (event.sender === this.window?.webContents && audio) this.model.piece(Buffer.from(audio), Number(index) || 0)
    })
    onIpc('recorder:ended', (event: Electron.IpcMainEvent) => { if (event.sender === this.window?.webContents) this.model.microphoneEnded() })
    onIpc('recorder:level', (event: Electron.IpcMainEvent, level: number) => {
      if (event.sender === this.window?.webContents && Number.isFinite(level)) this.model.acceptLevel(level)
    })

    const helper = model.helper
    if (helper && typeof helper.on === 'function') {
      const onLevel = (level: number) => { if (this.useNative) this.model.acceptLevel(level) }
      const onPiece = (filePath: string, bytes: number, index: number) => { if (this.useNative) this.model.pieceFile(filePath, bytes, index) }
      const onEnded = () => { if (this.useNative) this.model.microphoneEnded() }
      helper.on('recorder-level', onLevel)
      helper.on('recorder-piece', onPiece)
      helper.on('recorder-ended', onEnded)
      this.cleanups.push(
        () => helper.removeListener?.('recorder-level', onLevel),
        () => helper.removeListener?.('recorder-piece', onPiece),
        () => helper.removeListener?.('recorder-ended', onEnded)
      )
    }

    const refresh = () => this.loadScreens()
    screen.on('display-added', refresh)
    screen.on('display-removed', refresh)
    screen.on('display-metrics-changed', refresh)
    this.cleanups.push(
      () => screen.removeListener?.('display-added', refresh),
      () => screen.removeListener?.('display-removed', refresh),
      () => screen.removeListener?.('display-metrics-changed', refresh)
    )
    this.loadScreens()
  }

  private get useNative(): boolean {
    return !this.window && this.nativeReady && process.env.DICTAIT_ELECTRON_HUD !== '1'
  }

  /** Probe native helper HUD/recorder first; create the Electron BrowserWindow only as fallback. */
  prepare(): Promise<void> {
    if (this.ready) return this.ready
    if (!this.window && !this.nativeChecked && process.env.DICTAIT_ELECTRON_HUD !== '1' && this.model.helper?.binaryExists && typeof this.model.helper?.capabilities === 'function') {
      this.ready = this.model.helper.capabilities().then((caps) => {
        this.nativeChecked = true
        if (caps.nativeHud && caps.nativeRecorder) {
          this.nativeReady = true
          this.lastSentKey = ''
          if (this.visible) this.send()
          return
        }
        return this.prepareElectron()
      }).catch(() => {
        this.nativeChecked = true
        return this.prepareElectron()
      })
      return this.ready
    }
    return this.prepareElectron()
  }

  private prepareElectron(): Promise<void> {
    if (this.window && this.ready) return this.ready
    const window = new BrowserWindow({
      ...HUD_SIZE, show: false, type: 'panel', frame: false, transparent: true, backgroundColor: '#00000000',
      hasShadow: false, resizable: false, movable: false, minimizable: false, maximizable: false, fullscreenable: false,
      focusable: false, skipTaskbar: true, hiddenInMissionControl: true, roundedCorners: false, alwaysOnTop: true, title: 'Dictait recording indicator',
      webPreferences: { preload: this.preload, sandbox: true, contextIsolation: true, backgroundThrottling: false, spellcheck: false }
    })
    window.setIgnoreMouseEvents(true)
    window.setAlwaysOnTop(true, 'screen-saver', 1)
    window.setVisibleOnAllWorkspaces(true, { visibleOnFullScreen: true, skipTransformProcessType: true })
    window.setContentProtection(false)
    this.window = window
    this.ready = new Promise((resolve) => { this.rendererReady = resolve })
    if (this.rendererURL) void window.loadURL(`${this.rendererURL}/hud.html`)
    else void window.loadFile(join(this.rendererDir, 'hud.html'))
    return this.ready
  }

  reapplyWorkspacePolicy(): void {
    if (this.useNative) {
      this.model.helper.hudReapply?.()
      return
    }
    const window = this.window
    if (!window || window.isDestroyed()) return
    window.setVisibleOnAllWorkspaces(false, { skipTransformProcessType: true })
    window.setVisibleOnAllWorkspaces(true, { visibleOnFullScreen: true, skipTransformProcessType: true })
    window.setAlwaysOnTop(true, 'screen-saver', 1)
  }

  get isVisible(): boolean { return this.visible }

  notify(title: string, detail: string, kind: HudKind = 'info', duration = 3500): void {
    if (['recording', 'transcribing', 'cleaning', 'requestingMicrophone'].includes(this.model.state.phase)) return
    if (this.dismissal) clearTimeout(this.dismissal)
    this.custom = { kind, title, detail }
    this.show()
    this.dismissal = setTimeout(() => { this.custom = null; this.hide() }, duration)
  }

  update(requested = false): void {
    this.custom = null
    if (this.dismissal) clearTimeout(this.dismissal)
    this.dismissal = null
    const { phase } = this.model.state
    if (phase === 'transcribing' || phase === 'cleaning') {
      if (this.processingAt === null) this.processingAt = Date.now()
      if (this.reveal) clearTimeout(this.reveal)
      const remaining = 180 - (Date.now() - this.processingAt)
      if (remaining > 0) this.reveal = setTimeout(() => { this.reveal = null; this.show() }, remaining)
      else this.show()
      return
    }
    this.processingAt = null
    if (this.reveal) { clearTimeout(this.reveal); this.reveal = null }
    switch (phase) {
      case 'recording': case 'requestingMicrophone':
        this.show()
        break
      case 'preparing':
        if (requested || this.visible) this.show()
        break
      case 'ready': case 'failed': {
        if (!requested && !this.visible) return
        this.show()
        const { kind } = this.content()
        const lingering = kind === 'failed' || kind === 'empty' || !this.model.state.microphoneAllowed
        this.dismissal = setTimeout(() => this.hide(), kind === 'copied' ? 6500 : lingering ? 6000 : 2000)
        break
      }
    }
  }

  private get shortcuts(): Shortcuts {
    return this.model.stored?.shortcuts ?? DEFAULT_SHORTCUTS
  }

  private content(): { kind: HudKind; title: string; detail: string } {
    if (this.custom) return this.custom
    const pasteLast = shortcutKeys(this.shortcuts.pasteLast).join('')
    const { phase, message } = this.model.state
    switch (phase) {
      case 'recording': return { kind: 'recording', title: this.model.live.editing ? 'Editing selection' : this.model.live.translating ? 'Translating' : 'Listening', detail: '' }
      case 'requestingMicrophone': return { kind: 'microphone', title: 'Allow microphone', detail: 'Choose Allow in the prompt' }
      case 'transcribing': case 'cleaning': {
        const elapsed = Math.floor((Date.now() - (this.processingAt ?? Date.now())) / 1000)
        return { kind: 'transcribing', title: elapsed < 1 ? 'Finishing your dictation' : this.model.live.translating ? 'Translating to English'
          : phase === 'cleaning' ? this.model.live.editing ? 'Rewriting your selection' : 'Polishing your words' : 'Turning speech into text',
          detail: elapsed >= 8 ? `Still working on this Mac · ${elapsed}s` : 'On this Mac' }
      }
      case 'preparing': return { kind: 'preparing', title: 'Warming up', detail: 'Loading local models' }
      case 'failed': return { kind: 'failed', title: 'Needs attention', detail: message }
      case 'ready':
        if (message.startsWith('Removed your last dictation')) return { kind: 'done', title: 'Removed your last dictation', detail: '' }
        if (/^(Nothing to undo|Your last dictation (was edited|isn’t)|Couldn’t remove your last)/.test(message)) {
          return { kind: 'info', title: 'Nothing removed', detail: message.replace(/^Nothing to undo\.\s*/, '') }
        }
        if (/^(Pasted[., ]|Replaced[., ]|Updated your last dictation\.)/.test(message)) {
          const app = this.model.live.deliveredTo?.appName
          const notice = this.model.state.notice?.trim()
          const detail = notice && notice.length <= 90 ? notice : `${pasteLast} pastes your last dictation again`
          return { kind: 'done', title: app ? `${message.startsWith('Replaced') || message.startsWith('Updated') ? 'Rewritten in' : 'Pasted into'} ${app}` : 'Paste sent',
            detail }
        }
        if (message.startsWith('Selection unchanged')) return { kind: 'empty', title: 'Selection unchanged', detail: message.replace(/^Selection unchanged\.?\s*/, '') || 'Try the instruction again' }
        if (message.startsWith('Copied') || message.includes('new version is on the clipboard')) return {
          kind: 'copied', title: 'Copied · ready to paste', detail: `Focus a text box, then ⌘V · ${pasteLast} repeats the last dictation`
        }
        if (message.startsWith('Recording cancelled.')) return { kind: 'cancelled', title: 'Cancelled', detail: '' }
        if (message.startsWith('No speech') || message.startsWith('No audio')) return { kind: 'empty', title: 'Didn’t catch that', detail: 'Try again a little closer' }
        if (message.startsWith('Enable Dictait')) return { kind: 'failed', title: 'Microphone is off', detail: 'Allow it in Privacy & Security' }
        return { kind: 'info', title: 'Ready', detail: message }
    }
  }

  private show(): void {
    if (!this.useNative && !this.window) {
      void this.prepare().then(() => { if (this.visible || this.custom) this.show() })
      // If prepare() is still pending, mark visible so once ready it displays immediately.
      if (['recording', 'requestingMicrophone', 'transcribing', 'cleaning', 'preparing'].includes(this.model.state.phase) || this.custom) {
        this.visible = true
      }
      return
    }
    if (this.retract) { clearTimeout(this.retract); this.retract = null }
    if (!this.visible) {
      this.place(screen.getDisplayNearestPoint(screen.getCursorScreenPoint()))
      if (!this.useNative && this.window) {
        if (this.window.isVisible()) this.window.hide()
        this.window.setVisibleOnAllWorkspaces(false, { skipTransformProcessType: true })
        this.window.setVisibleOnAllWorkspaces(true, { visibleOnFullScreen: true, skipTransformProcessType: true })
        this.window.setAlwaysOnTop(true, 'screen-saver', 1)
        this.window.showInactive()
      }
    }
    this.visible = true
    if (!this.tracking) this.tracking = setInterval(() => void this.followFocus(), 400)
    void this.followFocus()
    this.send()
  }

  private place(display: Display): void {
    this.state.screen = this.describe(display)
    const { bounds } = display
    this.currentDisplay = { x: Math.round(bounds.x), y: Math.round(bounds.y), width: Math.round(bounds.width), height: Math.round(bounds.height) }
    if (this.useNative || !this.window) return
    const next = { x: Math.round(bounds.x + (bounds.width - HUD_SIZE.width) / 2), y: Math.round(bounds.y), ...HUD_SIZE }
    const previous = this.window.getBounds()
    if (!previous || previous.x !== next.x || previous.y !== next.y) this.window.setBounds(next)
  }

  private async followFocus(): Promise<void> {
    if (this.positioning || !this.visible) return
    this.positioning = true
    try {
      const { bounds, destination } = await this.model.helper.activeWindow()
      if (!this.visible) return
      if (bounds) {
        const rect = { x: Math.round(bounds.x), y: Math.round(bounds.y), width: Math.round(bounds.width), height: Math.round(bounds.height) }
        if (rect.width > 0 && rect.height > 0) this.place(screen.getDisplayMatching(rect))
      } else {
        this.place(screen.getDisplayNearestPoint(screen.getCursorScreenPoint()))
      }
      if (['recording', 'transcribing', 'cleaning'].includes(this.model.state.phase)) this.model.setDestination(destination)
      if (!this.useNative && this.window && !this.window.isDestroyed() && !this.window.isVisible()) {
        this.window.showInactive()
      }
      this.send()
    } catch {
      // Never leak unhandled rejections if display metrics or helper replies transiently fail.
    } finally {
      this.positioning = false
    }
  }

  hide(): void {
    if (this.dismissal) clearTimeout(this.dismissal)
    this.dismissal = null
    if (!this.visible) return
    this.visible = false
    if (this.tracking) clearInterval(this.tracking)
    this.tracking = null
    this.lastSentKey = ''
    if (this.useNative) {
      this.model.helper.hudHide?.()
      return
    }
    this.send()
    this.retract = setTimeout(() => { if (!this.visible) this.window?.hide() }, 1500)
  }

  private send(): void {
    if (!this.useNative && (!this.window || this.window.isDestroyed())) return
    if (this.processingAt !== null && Date.now() - this.processingAt < 180 && this.visible) return
    const content = this.content()
    const { live, note, holding, holdStartedAt, editing, microphone, micQuiet, destination, deliveredTo } = this.model.live
    const translating = this.model.live.translating === true
    const dest = this.model.state.phase === 'ready' ? deliveredTo : destination
    this.state = { ...this.state, ...content, visible: this.visible, startedAt: this.model.state.recordingStartedAt, live, note, holding, holdStartedAt, editing,
      translating, microphone, micQuiet, destination: dest,
      shortcut: shortcutKeys(this.shortcuts[translating ? 'translate' : 'dictate']).join(' ') }
    const key = JSON.stringify([this.state.visible, this.state.kind, this.state.title, this.state.detail, this.state.startedAt, this.state.screen,
      this.state.live, this.state.note, this.state.holding, this.state.holdStartedAt, this.state.editing, this.state.translating,
      this.state.microphone, this.state.micQuiet, this.state.shortcut, dest?.app, dest?.appName, dest?.editable, this.currentDisplay])
    if (key === this.lastSentKey) return
    if (this.useNative) {
      this.lastSentKey = key
      this.model.helper.hudUpdate?.(this.state, this.currentDisplay)
    } else if (this.window) {
      this.lastSentKey = key
      this.window.webContents.send('hud', this.state)
    }
  }

  private loadScreens(): void {
    if (typeof this.model.helper?.screens === 'function' && this.model.helper.binaryExists) {
      void this.model.helper.screens().then((list) => {
        if (!list.length) return
        this.screens = list
        if (this.visible) {
          this.place(screen.getDisplayNearestPoint(screen.getCursorScreenPoint()))
          this.send()
        }
      }).catch(() => { /* keep previous geometry */ })
      return
    }
    execFile(paths.helper, ['screens'], { timeout: 2000 }, (error, stdout) => {
      if (error) return
      try {
        this.screens = JSON.parse(stdout)
        if (this.visible) {
          this.place(screen.getDisplayNearestPoint(screen.getCursorScreenPoint()))
          this.send()
        }
      } catch { /* keep previous geometry */ }
    })
  }

  private describe(display: Display): HudScreen {
    const { bounds } = display
    const native = this.screens.find((item) =>
      Math.abs(item.x - bounds.x) < 2 && Math.abs(item.y - bounds.y) < 2 &&
      Math.abs(item.width - bounds.width) < 2 && Math.abs(item.height - bounds.height) < 2)
    if (native && native.notchWidth > 0) return { hasNotch: true, notchWidth: native.notchWidth, notchHeight: native.notchHeight }
    const menuBar = display.workArea.y - bounds.y
    if (!native && display.internal && menuBar >= 32) return { hasNotch: true, notchWidth: 185, notchHeight: menuBar }
    return { hasNotch: false, notchWidth: 0, notchHeight: 0 }
  }

  // RecorderBridge: native AVAudioEngine when available, else Web Audio inside the indicator's renderer.
  private command(command: RecorderCommand, options?: RecorderOptions): void {
    this.window?.webContents.send('recorder', command, options)
  }

  private request<T>(key: string, command: RecorderCommand, timeout: number, options?: RecorderOptions): Promise<T> {
    const previous = this.pending.get(key)
    if (previous) { clearTimeout(previous.timer); previous.reject(new Error('Superseded.')) }
    const requestId = ++this.nextRequest
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => { this.pending.delete(key); reject(new Error('The microphone did not respond. Try again.')) }, timeout)
      this.pending.set(key, { resolve: resolve as (value: unknown) => void, reject, timer, requestId })
      this.command(command, { ...options, requestId })
    })
  }

  private settle(sender: Electron.WebContents, key: string, value: unknown, requestId: number): boolean {
    if (sender !== this.window?.webContents) return false
    const pending = this.pending.get(key)
    if (!pending || pending.requestId !== requestId) return false
    this.pending.delete(key)
    clearTimeout(pending.timer)
    if (value instanceof Error) pending.reject(value)
    else pending.resolve(value)
    return true
  }

  async start(options: RecorderOptions): Promise<void> {
    await this.prepare()
    if (this.useNative) {
      const result = await this.model.helper.recorderStart({
        device: options.device ?? null,
        monitor: Boolean(options.monitor),
        session: options.session ?? 'mic',
        pendingDir: PENDING
      })
      if (result.ok) {
        this.model.setMicrophoneDevice(result.device ?? '')
        return
      }
      throw new Error(result.error ?? 'Could not start the microphone.')
    }
    await this.request<void>('start', 'start', 5000, options)
  }

  async stop(): Promise<RecorderStopResult> {
    if (this.useNative) {
      const result = await this.model.helper.recorderStop()
      return result.path ? { path: result.path, bytes: result.bytes } : null
    }
    if (!this.window) return null
    return this.request<Buffer | null>('stop', 'stop', 5000)
  }

  cancel(): void {
    if (this.useNative) {
      this.model.helper.recorderCancel()
      return
    }
    const pending = this.pending.get('start')
    if (pending) { clearTimeout(pending.timer); this.pending.delete('start'); pending.reject(new Error('Cancelled.')) }
    this.command('cancel')
  }

  destroy(): void {
    if (this.reveal) clearTimeout(this.reveal)
    if (this.dismissal) clearTimeout(this.dismissal)
    if (this.retract) clearTimeout(this.retract)
    if (this.tracking) clearInterval(this.tracking)
    for (const [, waiter] of this.pending) { clearTimeout(waiter.timer); waiter.reject(new Error('Destroyed.')) }
    this.pending.clear()
    for (const off of this.cleanups) off()
    this.cleanups = []
    if (this.useNative) {
      this.model.helper.recorderCancel?.()
      this.model.helper.hudHide?.()
    }
    this.window?.destroy()
    this.window = null
  }
}
