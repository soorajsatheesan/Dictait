import { app, shell } from 'electron'
import { existsSync, mkdirSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

/** Shared with the speech worker and dictait-memory.sh; contains personal data. */
export const SUPPORT = join(homedir(), 'Library', 'Application Support', 'Dictait')
export const NOTES = join(SUPPORT, 'Notes')
export const MODELS = join(SUPPORT, 'models')
export const PARAKEET_FILE = 'parakeet-unified-en-0.6b-Q8_0.gguf'

function resource(...parts: string[]): string {
  return app.isPackaged ? join(process.resourcesPath, ...parts) : join(app.getAppPath(), ...parts)
}

function findNativeLib(): string | null {
  const env = process.env.TRANSCRIBE_LIBRARY
  if (env && existsSync(env)) return env
  const candidates = [
    resource('lib', 'libtranscribe.dylib'),
    join(app.getAppPath(), 'build', 'lib', 'libtranscribe.dylib'),
    ...['3.12', '3.13', '3.11'].flatMap((ver) => [
      join(SUPPORT, 'runtime', 'lib', `python${ver}`, 'site-packages', 'transcribe_cpp_native', '_native', 'libtranscribe.dylib'),
      join('/Applications/Dictait.app/Contents/Resources/python/lib', `python${ver}`, 'site-packages', 'transcribe_cpp_native', '_native', 'libtranscribe.dylib')
    ]),
    '/Applications/Dictait.app/Contents/Resources/lib/libtranscribe.dylib'
  ]
  for (const candidate of candidates) {
    if (existsSync(candidate)) return candidate
  }
  return null
}

export function findParakeetModel(): string | null {
  const candidates = [
    join(MODELS, PARAKEET_FILE),
    join(homedir(), '.t3', 'userdata', 'speech', 'models', PARAKEET_FILE)
  ]
  for (const candidate of candidates) {
    if (existsSync(candidate)) return candidate
  }
  return null
}

export const paths = {
  /** The Python bundled into full builds, on-demand MLX runtime, or install-macos.sh runtime. */
  get python() {
    const candidates = [
      join(SUPPORT, 'runtime-mlx', 'bin', 'python3'),
      join(SUPPORT, 'runtime-mlx', 'bin', 'python'),
      ...(app.isPackaged ? [resource('python', 'bin', 'python3')] : []),
      join(SUPPORT, 'runtime', 'bin', 'python')
    ]
    return candidates.find((p) => existsSync(p)) ?? join(SUPPORT, 'runtime', 'bin', 'python')
  },
  get worker() {
    return app.isPackaged ? join(process.resourcesPath, 'backend', 'worker.py') : join(app.getAppPath(), '..', 'macos', 'backend', 'worker.py')
  },
  get helper() { return app.isPackaged ? resource('bin', 'dictait-helper') : resource('build', 'bin', 'dictait-helper') },
  get speech() { return app.isPackaged ? resource('bin', 'dictait-speech') : resource('build', 'bin', 'dictait-speech') },
  get nativeLib() { return findNativeLib() },
  tray(name: string) { return app.isPackaged ? resource('tray', name) : resource('resources', 'tray', name) }
}

export function openFolder(which: 'notes' | 'memory'): void {
  const folder = which === 'notes' ? NOTES : SUPPORT
  try { mkdirSync(folder, { recursive: true }) } catch { /* openPath reports the problem */ }
  void shell.openPath(folder)
}
