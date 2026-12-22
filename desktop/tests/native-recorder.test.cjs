// Interactive macOS check: npm run helper && node --test tests/native-recorder.test.cjs
// Use a Bluetooth headset as the default input to reproduce the 16 → 48 kHz switch.
// Monitor mode processes real buffers without saving or transcribing audio.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { execFileSync, spawn } = require('node:child_process')
const { once } = require('node:events')
const path = require('node:path')
const readline = require('node:readline')

test('native recorder receives levels after switching away from the default input', {
  skip: process.platform !== 'darwin', timeout: 15000
}, async (t) => {
  const helper = path.join(__dirname, '../build/bin/dictait-helper')
  const { devices } = JSON.parse(execFileSync(helper, ['inputs']))
  const alternate = devices.find(d => !d.default && d.transport === 'builtin') ??
    devices.find(d => !d.default && d.transport !== 'bluetooth')
  if (!alternate) return t.skip('Connect a second microphone')

  const child = spawn(helper, ['serve'], { stdio: ['pipe', 'pipe', 'inherit'] })
  t.after(() => child.kill())
  const lines = readline.createInterface({ input: child.stdout })[Symbol.asyncIterator]()
  async function receive(matches) {
    while (true) {
      const { value, done } = await lines.next()
      assert.ok(!done, 'Recorder exited before replying')
      const message = JSON.parse(value)
      assert.notEqual(message.event, 'recorder-ended')
      if (matches(message)) return message
    }
  }

  const device = alternate.name
  for (let attempt = 0; attempt < 2; attempt++) {
    child.stdin.write(JSON.stringify({ id: 1, cmd: 'recorder-start', device, monitor: true }) + '\n')
    const started = await receive(m => m.id === 1)
    assert.ok(started.ok, started.error)
    assert.equal(started.device, device)
    for (let i = 0; i < 3; i++) {
      const frame = await receive(m => m.event === 'recorder-level')
      assert.ok(Number.isFinite(frame.level))
    }
    child.stdin.write('{"id":2,"cmd":"recorder-stop"}\n')
    const stopped = await receive(m => m.id === 2)
    assert.ok(stopped.ok, stopped.error)
    assert.equal(stopped.path, null)
  }
  const exited = once(child, 'exit')
  child.stdin.end()
  assert.deepEqual(await exited, [0, null])
})
