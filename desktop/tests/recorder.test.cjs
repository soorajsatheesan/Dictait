const { test } = require('node:test')
const assert = require('node:assert/strict')
const { buildSync } = require('esbuild')
const vm = require('node:vm')
const path = require('node:path')
const code = buildSync({ entryPoints: [path.join(__dirname, '../src/renderer/src/hud/recorder.ts')], bundle: true, platform: 'node', format: 'cjs', write: false }).outputFiles[0].text

function fixture() {
  let stopped = 0, node
  const track = { label: 'Test microphone', stop: () => { stopped++ }, addEventListener() {} }
  const stream = { getTracks: () => [track], getAudioTracks: () => [track] }
  class AudioContext {
    state = 'running'
    sampleRate = 16000
    audioWorklet = { addModule: async () => {} }
    destination = {}
    createMediaStreamSource() { return { connect() {} } }
    createGain() { return { gain: { value: 1 }, connect() {} } }
    close() { this.state = 'closed'; return Promise.resolve() }
  }
  class AudioWorkletNode {
    constructor() {
      node = this
      this.port = { onmessage: null, postMessage: () => this.port.onmessage?.({ data: { flushed: true } }) }
    }
    connect(target) { return target }
    disconnect() {}
  }
  const module = { exports: {} }
  vm.runInNewContext(code, { module, exports: module.exports, URL, AudioContext, AudioWorkletNode,
    navigator: { mediaDevices: { getUserMedia: async () => stream } }, document: { baseURI: 'https://dictait.local/' }, window: { setTimeout, clearTimeout } })
  const recorder = new module.exports.Recorder()
  return { recorder, stopped: () => stopped, message: () => node.port.onmessage, samples: () => ({ data: { samples: new Float32Array(64000), rms: .1 } }) }
}

test('mic monitoring reports levels without retaining audio or producing model chunks', async () => {
  const f = fixture()
  let levels = 0, pieces = 0
  f.recorder.onLevel = () => { levels++ }
  f.recorder.onPiece = () => { pieces++ }
  await f.recorder.start(null, true)
  for (let i = 0; i < 10; i++) f.message()(f.samples())
  assert.equal(levels, 10)
  assert.equal(pieces, 0)
  assert.equal(f.recorder.chunks.length, 0)
  assert.equal(f.recorder.deviceName, 'Test microphone')
  assert.equal((await f.recorder.stop()).audio, null)
  assert.equal(f.stopped(), 1)
})

test('queued messages from a cancelled recorder cannot reach the next recording', async () => {
  const f = fixture()
  await f.recorder.start()
  const staleMessage = f.message()
  f.recorder.cancel()
  await f.recorder.start()
  let levels = 0
  f.recorder.onLevel = () => { levels++ }
  staleMessage(f.samples())
  assert.equal(levels, 0)
  assert.equal(f.recorder.chunks.length, 0)
  f.message()(f.samples())
  assert.equal(levels, 1)
  f.recorder.cancel()
})

test('resample upsamples 8 kHz audio smoothly without zero-stuffing', () => {
  const module = { exports: {} }
  vm.runInNewContext(code, { module, exports: module.exports })
  const input = new Float32Array([0.2, 0.4, 0.6, 0.8])
  const out = module.exports.resample(input, 8000, 16000)
  assert.equal(out.length, 8)
  for (let i = 0; i < out.length; i++) {
    assert.ok(out[i] >= 0.19 && out[i] <= 0.81, `unexpected sample ${out[i]} at ${i}`)
  }
})

test('normal dictations under 12 seconds stay whole across natural breathing pauses', async () => {
  const f = fixture()
  let pieces = 0
  f.recorder.onPiece = () => { pieces++ }
  await f.recorder.start()
  // 4 s speech + 0.6 s natural pause + 4 s speech = 8.6 s total: must NOT split mid-sentence.
  f.message()({ data: { samples: new Float32Array(64000), rms: 0.1 } })
  f.message()({ data: { samples: new Float32Array(9600), rms: 0.001 } })
  f.message()({ data: { samples: new Float32Array(64000), rms: 0.1 } })
  assert.equal(pieces, 0)
  const stopped = await f.recorder.stop()
  assert.equal(stopped.pieces, 0)
  assert.ok(stopped.audio && stopped.audio.byteLength > 44)
})

test('resample downsamples 48 kHz audio cleanly to 16 kHz without distortion', () => {
  const module = { exports: {} }
  vm.runInNewContext(code, { module, exports: module.exports })
  const input = new Float32Array(480).fill(0.5)
  const out = module.exports.resample(input, 48000, 16000)
  assert.equal(out.length, 160)
  for (let i = 0; i < out.length; i++) {
    assert.ok(Math.abs(out[i] - 0.5) < 0.01, `unexpected DC gain ${out[i]} at ${i}`)
  }
})

test('resample handles tiny lengths and keeps high SNR across common sample rates', () => {
  const module = { exports: {} }
  vm.runInNewContext(code, { module, exports: module.exports })
  const { resample } = module.exports
  for (const len of [0, 1, 2, 7, 16]) {
    const out = resample(new Float32Array(len), 48000, 16000)
    assert.ok(ArrayBuffer.isView(out) && Number.isFinite(out[0] ?? 0))
  }
  for (const sr of [8000, 22050, 44100, 48000, 96000]) {
    const input = new Float32Array(sr)
    for (let i = 0; i < sr; i++) input[i] = Math.sin(2 * Math.PI * 440 * i / sr) * 0.7
    const out = resample(input, sr, 16000)
    assert.ok(Math.abs(out.length - 16000) <= 2)
    let sig = 0, err = 0
    for (let i = 200; i < out.length - 200; i++) {
      const ref = Math.sin(2 * Math.PI * 440 * i / 16000) * 0.7
      sig += ref * ref
      err += (out[i] - ref) ** 2
    }
    const snr = 10 * Math.log10(sig / err)
    assert.ok(snr > 35, `low SNR ${snr.toFixed(1)} dB at ${sr} Hz`)
  }
})
