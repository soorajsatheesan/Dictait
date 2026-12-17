import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process'
import { accessSync, closeSync, constants, createWriteStream, existsSync, mkdirSync, openSync, renameSync, rmSync, statSync, unlinkSync } from 'node:fs'
import { join } from 'node:path'
import { findParakeetModel, MODELS, PARAKEET_FILE, paths, SUPPORT } from './paths'

export type WorkerEvent = Record<string, unknown> & { event?: string }

const PARAKEET_URL = `https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/main/${PARAKEET_FILE}`

/**
 * Persistent local speech worker speaking JSON lines over pipes. No network port.
 * Uses the zero-Python native Swift `dictait-speech` binary (linked to libtranscribe.dylib)
 * for default Parakeet STT-only mode; falls back to `worker.py` for Whisper or Qwen cleanup.
 */
export class ModelWorker {
  onEvent: (event: WorkerEvent) => void = () => {}
  private process: ChildProcessWithoutNullStreams | null = null
  private exiting: Promise<void> = Promise.resolve()
  private log: number | null = null
  private generation = 0

  start(backend: string, cleanup: boolean, cleanupModel = 'fast'): void {
    const useNative = this.canUseNative(backend, cleanup)
    if (!useNative) {
      try { accessSync(paths.python, constants.X_OK) } catch {
        throw new Error(
          backend === 'parakeet' && !cleanup
            ? 'The speech engine is missing. Reinstall Dictait, or run install-macos.sh from the source.'
            : 'Whisper and grammar cleanup need the optional MLX Python runtime. Run `desktop/scripts/bundle-python.sh --mlx --user` or `./install-macos.sh --with-mlx`.'
        )
      }
      if (!existsSync(paths.worker)) throw new Error('The model worker is missing. Reinstall Dictait.')
    }
    const prior = this.stop()
    const token = this.generation
    const launch = () => {
      if (token !== this.generation) return
      if (useNative) void this.spawnNative(token)
      else this.spawnPython(backend, cleanup, cleanupModel, token)
    }
    if (prior) void prior.then(launch)
    else launch()
  }

  private canUseNative(backend: string, cleanup: boolean): boolean {
    if (backend !== 'parakeet' || cleanup || process.env.DICTAIT_PYTHON_WORKER === '1') return false
    if (!existsSync(paths.speech)) return false
    try { accessSync(paths.speech, constants.X_OK) } catch { return false }
    return Boolean(paths.nativeLib)
  }

  private openLog(): number {
    mkdirSync(SUPPORT, { recursive: true })
    const logPath = join(SUPPORT, 'worker.log')
    try { if (statSync(logPath).size > 1_000_000) unlinkSync(logPath) } catch { /* no log yet */ }
    this.log = openSync(logPath, 'a')
    return this.log
  }

  private async ensureParakeetModel(token: number): Promise<string> {
    const existing = findParakeetModel()
    if (existing) return existing
    mkdirSync(MODELS, { recursive: true })
    const dest = join(MODELS, PARAKEET_FILE)
    const part = `${dest}.part`
    this.onEvent({ event: 'status', message: 'Downloading Parakeet Unified English 0.6B…' })
    const response = await fetch(PARAKEET_URL)
    if (!response.ok || !response.body) {
      throw new Error(`Could not download Parakeet Unified (${response.status}). Check your internet connection and try again.`)
    }
    const total = Number(response.headers.get('content-length')) || 731_357_568
    const file = createWriteStream(part, { mode: 0o600 })
    const reader = response.body.getReader()
    let received = 0, reported = 0
    try {
      for (;;) {
        if (token !== this.generation) throw new Error('Cancelled.')
        const { done, value } = await reader.read()
        if (done) break
        if (!file.write(value)) {
          await new Promise<void>((resolve, reject) => {
            file.once('drain', resolve)
            file.once('error', reject)
          })
        }
        received += value.byteLength
        if (received - reported > total / 100) {
          reported = received
          this.onEvent({ event: 'download', model: 'speech model', done: received, total })
        }
      }
      await new Promise<void>((resolve, reject) => file.end((err?: Error | null) => (err ? reject(err) : resolve())))
      renameSync(part, dest)
      this.onEvent({ event: 'download', model: 'speech model', done: total, total })
      return dest
    } catch (error) {
      await reader.cancel().catch(() => {})
      file.destroy()
      try { rmSync(part, { force: true }) } catch { /* ignore */ }
      throw error
    }
  }

  private async spawnNative(token: number): Promise<void> {
    try {
      const modelPath = await this.ensureParakeetModel(token)
      if (token !== this.generation) return
      const libPath = paths.nativeLib
      if (!libPath) throw new Error('Native speech library (libtranscribe.dylib) not found.')
      const logFd = this.openLog()
      const child = spawn(paths.speech, ['--lib', libPath, '--model', modelPath], {
        env: { ...process.env, DO_NOT_TRACK: '1' },
        stdio: ['pipe', 'pipe', logFd]
      }) as unknown as ChildProcessWithoutNullStreams
      this.attach(child, token)
    } catch (error) {
      if (token !== this.generation) return
      this.onEvent({ event: 'error', message: (error as Error).message })
    }
  }

  private spawnPython(backend: string, cleanup: boolean, cleanupModel: string, token: number): void {
    const logFd = this.openLog()
    const cleanupArgs = cleanup ? ['--cleanup-model', cleanupModel === 'accurate' ? 'accurate' : 'fast'] : ['--no-cleanup']
    const child = spawn(paths.python, ['-B', '-u', paths.worker, '--backend', backend, ...cleanupArgs], {
      env: { ...process.env, PYTHONUNBUFFERED: '1', PYTHONDONTWRITEBYTECODE: '1', PYTHONNOUSERSITE: '1', TOKENIZERS_PARALLELISM: 'false', HF_HUB_DISABLE_TELEMETRY: '1', DO_NOT_TRACK: '1' },
      stdio: ['pipe', 'pipe', logFd]
    }) as unknown as ChildProcessWithoutNullStreams
    this.attach(child, token)
  }

  private attach(child: ChildProcessWithoutNullStreams, token: number): void {
    if (token !== this.generation) {
      child.stdin.end()
      child.kill('SIGTERM')
      return
    }
    this.process = child
    let buffer = ''
    child.stdout.setEncoding('utf8')
    child.stdout.on('data', (chunk: string) => {
      buffer += chunk
      let newline: number
      while ((newline = buffer.indexOf('\n')) >= 0) {
        const line = buffer.slice(0, newline)
        buffer = buffer.slice(newline + 1)
        try {
          const event = JSON.parse(line)
          if (this.process === child) this.onEvent(event)
        } catch { /* non-protocol output */ }
      }
    })
    child.on('exit', () => {
      if (this.process !== child) return
      this.process = null
      this.onEvent({ event: 'error', message: 'The model worker stopped. Click Retry to reload models.' })
    })
    child.on('error', (error) => {
      if (this.process !== child) return
      this.process = null
      this.onEvent({ event: 'error', message: `Could not start the model worker: ${error.message}` })
    })
  }

  send(request: Record<string, unknown>): void {
    const child = this.process
    if (!child || child.exitCode !== null || !child.stdin.writable) throw new Error('The model worker is unavailable. Click Retry.')
    child.stdin.write(JSON.stringify(request) + '\n')
  }

  stop(): Promise<void> | null {
    this.generation++
    const old = this.process
    this.process = null
    if (this.log !== null) { try { closeSync(this.log) } catch { /* already closed */ } this.log = null }
    if (old && old.exitCode === null) {
      const done = new Promise<void>((resolve) => {
        const finish = () => { clearTimeout(killer); resolve() }
        old.once('exit', finish)
        old.once('error', finish)
        const killer = setTimeout(() => {
          if (old.exitCode === null) old.kill('SIGKILL')
          resolve()
        }, 2000)
        killer.unref()
      })
      try { old.stdin.write('{"command":"shutdown"}\n') } catch { /* ignore */ }
      old.stdin.end()
      old.kill('SIGTERM')
      this.exiting = done
      return done
    }
    return this.exiting
  }
}
