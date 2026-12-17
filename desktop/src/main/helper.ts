import { execFileSync, spawn, type ChildProcessWithoutNullStreams } from 'node:child_process'
import { EventEmitter } from 'node:events'
import { closeSync, existsSync, mkdirSync, openSync, statSync, unlinkSync } from 'node:fs'
import { join } from 'node:path'
import { paths, SUPPORT } from './paths'
import type { ModifierKey } from '@shared/shortcuts'
import type { Destination, HudState } from '@shared/types'

export interface FocusInfo {
  app: string
  appName: string
  editable: boolean | null
  before: string
  selected: string
  secure?: boolean
  window: string
  url?: string
  document?: string
}

export interface NativeScreen {
  x: number
  y: number
  width: number
  height: number
  notchWidth: number
  notchHeight: number
  menuBarHeight: number
}

export interface HelperCapabilities {
  nativeHud: boolean
  nativeRecorder: boolean
  nativeSound: boolean
}

export type Delivery = 'pasted' | 'no-target' | 'untrusted' | 'failed'
export type Replacement = 'replaced' | 'changed' | 'gone' | 'untrusted' | 'failed'

export interface InputDevice {
  name: string
  transport: 'builtin' | 'bluetooth' | 'usb' | 'virtual' | 'other'
  default: boolean
}

export type HotKeySpec = {
  name: string
  code: number
  modifiers: ('control' | 'option' | 'shift' | 'command')[]
} | {
  name: string
  modifierKey: ModifierKey
  holdMs: number
}

export type MediaHold = Record<string, unknown>

/**
 * The persistent native companion (desktop/native/{main,helper,hud,recorder}.swift):
 * global shortcuts, focused text field, ⌘V, CoreAudio input cache, NSSound cues,
 * native NSPanel HUD, and AVAudioEngine microphone capture.
 */
export class NativeHelper extends EventEmitter {
  lastDeliveryDestination: Destination | null = null
  private child: ChildProcessWithoutNullStreams | null = null
  private log: number | null = null
  private next = 1
  private pending = new Map<number, { resolve: (value: Record<string, unknown>) => void; timer: NodeJS.Timeout }>()
  private hotkeys: HotKeySpec[] = []
  private stopped = false
  private restarts = 0
  private iconCache = new Map<string, string>()

  get isRunning(): boolean {
    return Boolean(this.child && this.child.exitCode === null && this.child.stdin.writable)
  }

  get binaryExists(): boolean {
    try { return existsSync(paths.helper) } catch { return false }
  }

  start(): void {
    if (this.child || this.stopped) return
    let child: ChildProcessWithoutNullStreams
    try {
      let stderr: number | 'ignore' = 'ignore'
      try {
        mkdirSync(SUPPORT, { recursive: true })
        const logPath = join(SUPPORT, 'helper.log')
        try { if (statSync(logPath).size > 512_000) unlinkSync(logPath) } catch { /* no log yet */ }
        if (this.log !== null) { try { closeSync(this.log) } catch { /* ignore */ } }
        this.log = openSync(logPath, 'a')
        stderr = this.log
      } catch { stderr = 'ignore' }
      child = spawn(paths.helper, ['serve'], { stdio: ['pipe', 'pipe', stderr] }) as unknown as ChildProcessWithoutNullStreams
    } catch {
      return
    }
    this.child = child
    let buffer = ''
    child.stdout.setEncoding('utf8')
    child.stdout.on('data', (chunk: string) => {
      buffer += chunk
      let newline: number
      while ((newline = buffer.indexOf('\n')) >= 0) {
        const line = buffer.slice(0, newline)
        buffer = buffer.slice(newline + 1)
        try { this.receive(JSON.parse(line)) } catch { /* not protocol output */ }
      }
    })
    child.on('error', () => this.exited(child))
    child.on('exit', () => this.exited(child))
    if (this.hotkeys.length) void this.registerHotkeys(this.hotkeys).then((registered) => this.emit('hotkeys-registered', registered))
  }

  private exited(child: ChildProcessWithoutNullStreams): void {
    if (this.child !== child) return
    this.child = null
    this.iconCache.clear()
    for (const [, waiter] of this.pending) { clearTimeout(waiter.timer); waiter.resolve({}) }
    this.pending.clear()
    this.emit('disconnected')
    if (this.stopped || this.restarts > 20) return
    this.restarts++
    setTimeout(() => this.start(), Math.min(5000, 300 * this.restarts)).unref()
  }

  private receive(message: Record<string, unknown>): void {
    const event = message.event
    if (event === 'hotkey') {
      if (message.state === 'cancel') { this.emit('hotkey-cancel', String(message.name)); return }
      this.emit('hotkey', String(message.name), message.state === 'down', parseFocus(message.focus),
        typeof message.at === 'number' ? message.at : Date.now())
      return
    }
    if (event === 'recorder-level') {
      if (typeof message.level === 'number' && Number.isFinite(message.level)) this.emit('recorder-level', message.level)
      return
    }
    if (event === 'recorder-piece') {
      if (typeof message.path === 'string') {
        this.emit('recorder-piece', message.path, Number(message.bytes) || 0, Number(message.index) || 0)
      }
      return
    }
    if (event === 'recorder-ended') {
      this.emit('recorder-ended')
      return
    }
    const waiter = this.pending.get(Number(message.id))
    if (!waiter) return
    this.pending.delete(Number(message.id))
    clearTimeout(waiter.timer)
    waiter.resolve(message)
  }

  /** Fire-and-forget notification when no reply is expected. */
  notify(cmd: string, extra: Record<string, unknown> = {}): boolean {
    this.start()
    const child = this.child
    if (!child || !child.stdin.writable) return false
    child.stdin.write(JSON.stringify({ cmd, ...extra }) + '\n')
    return true
  }

  request(cmd: string, extra: Record<string, unknown> = {}, timeout = 1000): Promise<Record<string, unknown>> {
    this.start()
    const child = this.child
    if (!child || !child.stdin.writable) return Promise.resolve({})
    const id = this.next++
    return new Promise((resolve) => {
      const timer = setTimeout(() => { this.pending.delete(id); resolve({}) }, timeout)
      this.pending.set(id, { resolve, timer })
      child.stdin.write(JSON.stringify({ id, cmd, ...extra }) + '\n')
    })
  }

  async capabilities(): Promise<HelperCapabilities> {
    const reply = await this.request('capabilities', {}, 1500)
    return {
      nativeHud: reply.nativeHud === true,
      nativeRecorder: reply.nativeRecorder === true,
      nativeSound: reply.nativeSound === true
    }
  }

  async screens(): Promise<NativeScreen[]> {
    const reply = await this.request('screens', {}, 1500)
    return Array.isArray(reply.screens) ? (reply.screens as NativeScreen[]) : []
  }

  playSound(name: string): boolean {
    if (!this.isRunning) return false
    return this.notify('sound', { name })
  }

  hudUpdate(state: HudState, display?: { x: number; y: number; width: number; height: number }): boolean {
    return this.notify('hud-update', display
      ? { state, displayX: display.x, displayY: display.y, displayW: display.width, displayH: display.height }
      : { state })
  }

  hudHide(): boolean {
    return this.isRunning ? this.notify('hud-hide') : false
  }

  hudReapply(): boolean {
    return this.isRunning ? this.notify('hud-reapply') : false
  }

  async recorderStart(options: { device?: string | null; monitor?: boolean; session: string; pendingDir: string }): Promise<{ ok: boolean; device?: string; error?: string }> {
    const reply = await this.request('recorder-start', options, 5000)
    if (reply.ok === true) return { ok: true, device: typeof reply.device === 'string' ? reply.device : '' }
    return { ok: false, error: typeof reply.error === 'string' ? reply.error : 'The microphone did not respond. Try again.' }
  }

  async recorderStop(): Promise<{ path: string | null; bytes: number; pieces: number }> {
    const reply = await this.request('recorder-stop', {}, 5000)
    return {
      path: typeof reply.path === 'string' ? reply.path : null,
      bytes: Number(reply.bytes) || 0,
      pieces: Number(reply.pieces) || 0
    }
  }

  recorderCancel(): void {
    if (this.isRunning) this.notify('recorder-cancel')
  }

  async registerHotkeys(keys: HotKeySpec[]): Promise<Record<string, boolean>> {
    this.hotkeys = keys
    const reply = await this.request('hotkeys', { keys }, 2000)
    return (reply.registered as Record<string, boolean>) ?? {}
  }

  async focus(): Promise<FocusInfo | null> {
    return parseFocus(await this.request('focus', {}, 2500))
  }

  async deliver(text: string): Promise<Delivery> {
    const reply = await this.request('deliver', { text }, 4000)
    this.lastDeliveryDestination = this.parseDestination(reply.destination)
    const outcome = reply.outcome
    return typeof outcome === 'string' ? outcome as Delivery : 'failed'
  }

  async activeWindow(): Promise<{ bounds: { x: number; y: number; width: number; height: number } | null; destination: Destination | null }> {
    const reply = await this.request('active-window')
    const bounds = reply.bounds as Record<string, number> | undefined
    return {
      bounds: bounds && ['x', 'y', 'width', 'height'].every((key) => Number.isFinite(bounds[key]))
        ? { x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height } : null,
      destination: this.parseDestination(reply.destination)
    }
  }

  async replaceLast(expected: string, text: string): Promise<Replacement> {
    const reply = await this.request('replace-last', { expected, text }, 8000)
    this.lastDeliveryDestination = this.parseDestination(reply.destination)
    const outcome = reply.outcome
    return typeof outcome === 'string' ? outcome as Replacement : 'gone'
  }

  async inputs(): Promise<InputDevice[]> {
    const reply = await this.request('inputs', {}, 1500)
    return Array.isArray(reply.devices) ? (reply.devices as InputDevice[]) : []
  }

  async media(action: 'duck' | 'pause'): Promise<MediaHold | null> {
    const reply = await this.request('media', { action }, action === 'pause' ? 4000 : 2000)
    return reply.ok === true && reply.hold && typeof reply.hold === 'object' ? reply.hold as MediaHold : null
  }

  async releaseMedia(hold: MediaHold): Promise<boolean> {
    return (await this.request('media', hold, 3000)).ok === true
  }

  releaseMediaNow(hold: MediaHold): void {
    try { execFileSync(paths.helper, ['media', JSON.stringify(hold)], { timeout: 3000, stdio: 'ignore' }) } catch { /* best effort */ }
  }

  stop(): void {
    this.stopped = true
    this.child?.stdin.end()
    this.child?.kill()
    this.child = null
  }

  private parseDestination(value: unknown): Destination | null {
    if (!value || typeof value !== 'object') return null
    const info = value as Record<string, unknown>
    if (typeof info.appName !== 'string' || !info.appName) return null
    const app = String(info.app ?? '')
    let icon = ''
    if (info.iconUnchanged === true && app) {
      icon = this.iconCache.get(app) ?? ''
    } else if (typeof info.icon === 'string' && info.icon) {
      icon = info.icon
      if (app) {
        if (this.iconCache.size >= 64) {
          const oldest = this.iconCache.keys().next().value
          if (oldest !== undefined) this.iconCache.delete(oldest)
        }
        this.iconCache.set(app, icon)
      }
    }
    return { app, appName: info.appName, icon, editable: typeof info.editable === 'boolean' ? info.editable : null }
  }
}

function parseFocus(value: unknown): FocusInfo | null {
  if (!value || typeof value !== 'object' || !('app' in value)) return null
  const reply = value as Record<string, unknown>
  return {
    app: String(reply.app ?? ''), appName: String(reply.appName ?? ''),
    editable: typeof reply.editable === 'boolean' ? reply.editable : null,
    before: String(reply.before ?? ''), selected: String(reply.selected ?? ''), secure: Boolean(reply.secure),
    window: String(reply.window ?? ''),
    ...(typeof reply.url === 'string' && reply.url ? { url: reply.url } : {}),
    ...(typeof reply.document === 'string' && reply.document ? { document: reply.document } : {})
  }
}
