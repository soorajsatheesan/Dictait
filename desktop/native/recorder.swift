// Native microphone capture for Dictait and dictait-helper.
// Replaces Chromium's Web Audio AudioContext/AudioWorklet & AudioService process,
// requests 16 kHz mono Float32 directly from Core Audio,
// feeds RMS levels straight into NativeHUD (zero IPC per frame), and writes WAV files
// directly to Recovery/pending (zero multi-MB IPC copy through Electron).
import Accelerate
import AudioToolbox
import CoreAudio
import Foundation
import QuartzCore

private let kRecRate: Double = 16_000
private let kRecRateInt = 16_000
private let kRecCuts: [(after: Double, pause: Double)] = [(12.0, 0.85), (20.0, 0.55)]
private let kRecPieceLimit: Double = 28.0
private let kRecPreroll: Double = 0.4
private let kRecCutPreroll: Double = 0.25
private let kRecMinVoiced: Double = 0.2

private func levelFromRMS(_ rms: Float) -> Float {
    let db = 20.0 * log10f(rms + 1e-9)
    return max(0, min(1, (db + 52.0) / 40.0))
}

final class NativeRecorder {
    static let shared = NativeRecorder()

    var onLevel: ((Float, Bool) -> Void)?
    var onPiece: ((String, Int, Int) -> Void)? // (path, bytes, index)
    var onStreamPCM: ((String, [Float]) -> Void)? // (sessionID, 16 kHz mono f32 samples), delivered on ioQueue
    var onEnded: (() -> Void)?

    private let queue = DispatchQueue(label: "org.dictait.helper.recorder")
    private let ioQueue = DispatchQueue(label: "org.dictait.helper.recorder.io", qos: .userInitiated)
    private let lock = NSLock()
    private let captureQueue = DispatchQueue(label: "org.dictait.helper.recorder.capture", qos: .userInitiated)
    private var inputQueue: AudioQueueRef?
    private var active = false
    private var monitor = false
    private var generation = 0
    private var cancelledGeneration = 0
    private var sessionID = ""
    private var pendingDir = ""
    private var samples: [Float] = []
    private var streamAccum: [Float] = []
    private var streamStarted = false
    private var levelAccum: [Float] = []
    private var levelReadPos = 0
    private var quietSamples = 0
    private var voicedSamples = 0
    private var floor: Float = 0
    private var minimumSpeechRMS: Float = 0.004
    private var pieces = 0
    private var lastIpcLevelTime: CFTimeInterval = 0

    func start(device: String?, monitor: Bool, session: String, pendingDir: String, completion: @escaping (Result<String, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopInternal(discard: true)
            do {
                let name = try self.startInternal(device: device, monitor: monitor, session: session, pendingDir: pendingDir)
                completion(.success(name))
            } catch {
                self.stopInternal(discard: true)
                completion(.failure(error))
            }
        }
    }

    func stop(completion: @escaping (String?, Int, Int) -> Void) {
        stopWithTail { path, bytes, pieces, _ in completion(path, bytes, pieces) }
    }

    func stopWithTail(completion: @escaping (String?, Int, Int, [Float]) -> Void) {
        queue.async { [weak self] in
            guard let self else { completion(nil, 0, 0, []); return }
            let result = self.stopInternal(discard: false)
            completion(result.path, result.bytes, result.pieces, result.streamTail)
        }
    }

    func cancel() {
        queue.async { [weak self] in
            _ = self?.stopInternal(discard: true)
        }
    }

    private func startInternal(device: String?, monitor: Bool, session: String, pendingDir: String) throws -> String {
        guard let resolved = resolveInputDevice(preferred: device) else {
            throw NSError(domain: "DictaitRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone found. Check your input device in System Settings → Sound."])
        }
        func check(_ status: OSStatus) throws {
            guard status == noErr else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Could not start \(resolved.name). Check your microphone settings and try again."])
            }
        }

        // Changing AVAudioEngine's input device can leave its tap on the old
        // Bluetooth format (16 kHz vs 48 kHz) and raise a fatal exception.
        // AudioQueue binds by UID and converts to our fixed PCM format itself.
        var format = AudioStreamBasicDescription(mSampleRate: kRecRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
            mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var created: AudioQueueRef?
        try check(AudioQueueNewInputWithDispatchQueue(&created, &format, 0, captureQueue) { [weak self] aq, buffer, _, _, _ in
            let count = Int(buffer.pointee.mAudioDataByteSize) / MemoryLayout<Float>.stride
            if count > 0 {
                let samples = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
                self?.handleBuffer(UnsafeBufferPointer(start: samples, count: count))
            }
            if AudioQueueEnqueueBuffer(aq, buffer, 0, nil) != noErr {
                self?.inputStopped()
            }
        })
        guard let aq = created else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioQueueErr_CannotStart)) }
        inputQueue = aq // stopInternal disposes it on every subsequent error.
        if device != nil {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var uid: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout.size(ofValue: uid))
            try check(AudioObjectGetPropertyData(resolved.id, &address, 0, nil, &size, &uid))
            guard let value = uid else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioQueueErr_InvalidDevice)) }
            defer { value.release() }
            try check(AudioQueueSetProperty(aq, kAudioQueueProperty_CurrentDevice, &uid, size))
        }
        for _ in 0..<3 {
            var buffer: AudioQueueBufferRef?
            try check(AudioQueueAllocateBuffer(aq, 512 * format.mBytesPerFrame, &buffer))
            guard let buffer else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioQueueErr_InvalidBuffer)) }
            try check(AudioQueueEnqueueBuffer(aq, buffer, 0, nil))
        }

        lock.lock()
        self.active = true
        self.monitor = monitor
        self.generation += 1
        self.sessionID = session
        self.pendingDir = pendingDir
        self.samples.removeAll(keepingCapacity: true)
        self.samples.reserveCapacity(monitor ? 0 : kRecRateInt * 32)
        self.streamAccum.removeAll(keepingCapacity: true)
        self.streamAccum.reserveCapacity(monitor || onStreamPCM == nil ? 0 : 8704)
        self.streamStarted = false
        self.levelAccum.removeAll(keepingCapacity: true)
        self.levelAccum.reserveCapacity(4096)
        self.levelReadPos = 0
        self.quietSamples = 0
        self.voicedSamples = 0
        self.floor = 0
        // Allow 6 dB quieter speech on the built-in mic in quiet rooms.
        self.minimumSpeechRMS = resolved.transport == "builtin" ? 0.002 : 0.004
        self.pieces = 0
        self.lastIpcLevelTime = 0
        lock.unlock()

        try check(AudioQueueAddPropertyListener(aq, kAudioQueueProperty_IsRunning, { context, aq, property in
            guard let context else { return }
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioQueueGetProperty(aq, property, &running, &size) == noErr, running == 0 else { return }
            let recorder = Unmanaged<NativeRecorder>.fromOpaque(context).takeUnretainedValue()
            recorder.inputStopped()
        }, Unmanaged.passUnretained(self).toOpaque()))
        try check(AudioQueueStart(aq, nil))
        return resolved.name
    }

    private func inputStopped() {
        lock.lock()
        let gen = generation
        lock.unlock()
        queue.async { [weak self] in
            guard let self, self.active, self.generation == gen else { return }
            self.stopInternal(discard: true)
            self.onEnded?()
        }
    }

    private func handleBuffer(_ block: UnsafeBufferPointer<Float>) {
        lock.lock()
        guard active else { lock.unlock(); return }
        let isMonitor = monitor
        let hasStream = !isMonitor && onStreamPCM != nil
        levelAccum.append(contentsOf: block)
        var pendingLevels: [(Float, Bool)] = []
        var piecesToWrite: [([Float], Int, String, String)] = []
        var streamChunks: [([Float], String)] = []
        let now = CACurrentMediaTime()
        let ipcInterval: CFTimeInterval = isMonitor ? 0.045 : 0.10

        while levelAccum.count - levelReadPos >= 512 {
            let start = levelReadPos
            let hadVoice = voicedSamples > 0
            var sumSq: Float = 0
            levelAccum.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                vDSP_svesq(base.advanced(by: start), 1, &sumSq, 512)
                if !isMonitor {
                    samples.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: start), count: 512))
                }
            }
            levelReadPos += 512
            let rms = sqrtf(sumSq / 512.0)
            let lvl = levelFromRMS(rms)
            let sendIPC = (now - lastIpcLevelTime) >= ipcInterval
            if sendIPC { lastIpcLevelTime = now }
            pendingLevels.append((lvl, sendIPC))

            guard !isMonitor else { continue }
            // Use the same noise estimate for streaming and saved audio.
            floor = (floor == 0 || rms < floor) ? rms : floor + (rms - floor) * 0.002
            let quiet = rms < min(0.025, max(minimumSpeechRMS, floor * 2.8))
            if hasStream {
                if !streamStarted {
                    if !quiet || hadVoice {
                        streamStarted = true
                        let keep = min(samples.count, Int(kRecRate * kRecPreroll) + 512)
                        streamAccum.append(contentsOf: samples.suffix(keep))
                    }
                } else {
                    streamAccum.append(contentsOf: samples.suffix(512))
                }
                if streamAccum.count >= 8192 {
                    var chunk: [Float] = []
                    swap(&chunk, &streamAccum)
                    streamAccum.reserveCapacity(8704)
                    streamChunks.append((chunk, sessionID))
                }
            }

            if let cut = considerCutLocked(length: 512, quiet: quiet) {
                piecesToWrite.append(cut)
            }
        }
        if levelReadPos == levelAccum.count {
            levelAccum.removeAll(keepingCapacity: true)
            levelReadPos = 0
        } else if levelReadPos >= 4096 {
            levelAccum.removeFirst(levelReadPos)
            levelReadPos = 0
        }
        let gen = generation
        lock.unlock()

        for (lvl, sendIPC) in pendingLevels {
            onLevel?(lvl, sendIPC)
        }
        if !streamChunks.isEmpty {
            let cb = onStreamPCM
            ioQueue.async { [weak self] in
                guard let self, self.isGenerationLive(gen) else { return }
                for (chunk, sid) in streamChunks { cb?(sid, chunk) }
            }
        }
        for (pcm, idx, dir, sid) in piecesToWrite {
            ioQueue.async { [weak self] in
                guard let self, self.isGenerationLive(gen) else { return }
                var mutable = pcm
                if let written = writeWAVFile(samples: &mutable, dir: dir, name: String(format: "%@-%05d.wav", sid, idx)) {
                    guard self.isGenerationLive(gen) else {
                        try? FileManager.default.removeItem(atPath: written.path)
                        return
                    }
                    self.onPiece?(written.path, written.bytes, idx)
                }
            }
        }
    }

    private func considerCutLocked(length: Int, quiet: Bool) -> ([Float], Int, String, String)? {
        if quiet {
            quietSamples += length
        } else {
            quietSamples = 0
            voicedSamples += length
        }
        let seconds = Double(samples.count) / kRecRate
        let pause = Double(quietSamples) / kRecRate
        let voiced = Double(voicedSamples) / kRecRate

        if voiced < kRecMinVoiced && seconds >= 2.0 {
            let keep = Int(kRecRate * kRecPreroll)
            if samples.count > keep {
                samples.removeFirst(samples.count - keep)
            }
            quietSamples = min(quietSamples, samples.count)
            return nil
        }
        let shouldCut = seconds >= kRecPieceLimit || kRecCuts.contains { seconds >= $0.after && pause >= $0.pause }
        guard shouldCut else { return nil }

        let keepQuiet = min(quietSamples, Int(kRecRate * kRecCutPreroll))
        let preroll: [Float] = keepQuiet > 0 && samples.count >= keepQuiet ? Array(samples.suffix(keepQuiet)) : []
        let emitPCM: [Float]? = voiced >= kRecMinVoiced ? samples : nil
        samples = preroll
        samples.reserveCapacity(kRecRateInt * 32)
        quietSamples = preroll.count
        voicedSamples = 0
        if let emitPCM {
            let idx = pieces
            pieces += 1
            return (emitPCM, idx, pendingDir, sessionID)
        }
        return nil
    }

    @discardableResult
    private func stopInternal(discard: Bool) -> (path: String?, bytes: Int, pieces: Int, streamTail: [Float]) {
        if let aq = inputQueue {
            // Synchronous disposal drains callbacks before we consume the final samples.
            AudioQueueDispose(aq, true)
            inputQueue = nil
        }
        lock.lock()
        let wasActive = active
        let isMonitor = monitor
        let hasStream = !isMonitor && onStreamPCM != nil
        let didStream = streamStarted
        let dir = pendingDir
        let sid = sessionID
        let pieceCount = pieces
        var finalSamples: [Float] = []
        swap(&finalSamples, &samples)
        var tail: [Float] = []
        swap(&tail, &streamAccum)
        let leftover = (!discard && !isMonitor && levelReadPos < levelAccum.count) ? Array(levelAccum[levelReadPos..<levelAccum.count]) : []
        if !leftover.isEmpty {
            finalSamples.append(contentsOf: leftover)
        }
        if !discard && hasStream {
            if didStream {
                if !leftover.isEmpty { tail.append(contentsOf: leftover) }
            } else {
                tail = finalSamples
            }
        } else {
            tail.removeAll(keepingCapacity: false)
        }
        active = false
        streamStarted = false
        if discard { cancelledGeneration = generation }
        samples.removeAll(keepingCapacity: false)
        streamAccum.removeAll(keepingCapacity: false)
        levelAccum.removeAll(keepingCapacity: false)
        levelReadPos = 0
        quietSamples = 0
        voicedSamples = 0
        floor = 0
        pieces = 0
        lock.unlock()

        // Drain any in-flight pause-cut WAV writes or stream chunks so they always precede the stop reply.
        if !discard && (pieceCount > 0 || hasStream) {
            ioQueue.sync {}
        }
        guard wasActive, !discard, !isMonitor else { return (nil, 0, pieceCount, []) }
        if finalSamples.isEmpty && pieceCount == 0 { return (nil, 0, 0, []) }
        guard let written = writeWAVFile(samples: &finalSamples, dir: dir, name: "\(sid)-final.wav") else {
            return (nil, 0, pieceCount, tail)
        }
        return (written.path, written.bytes, pieceCount, tail)
    }

    private func isGenerationLive(_ gen: Int) -> Bool {
        lock.lock()
        let live = gen > cancelledGeneration
        lock.unlock()
        return live
    }
}

private func writeWAVFile(samples: inout [Float], dir: String, name: String) -> (path: String, bytes: Int)? {
    let fm = FileManager.default
    do {
        if !fm.fileExists(atPath: dir) {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let count = samples.count
        let dataBytes = count * 2
        let totalBytes = 44 + dataBytes
        let raw = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 2)
        defer { raw.deallocate() }
        let u8 = raw.assumingMemoryBound(to: UInt8.self)
        func putASCII(_ off: Int, _ s: String) {
            for (i, b) in s.utf8.enumerated() { u8[off + i] = b }
        }
        func putU16(_ off: Int, _ v: UInt16) {
            u8[off] = UInt8(v & 0xff); u8[off + 1] = UInt8((v >> 8) & 0xff)
        }
        func putU32(_ off: Int, _ v: UInt32) {
            u8[off] = UInt8(v & 0xff); u8[off + 1] = UInt8((v >> 8) & 0xff)
            u8[off + 2] = UInt8((v >> 16) & 0xff); u8[off + 3] = UInt8((v >> 24) & 0xff)
        }
        putASCII(0, "RIFF"); putU32(4, UInt32(36 + dataBytes)); putASCII(8, "WAVE")
        putASCII(12, "fmt "); putU32(16, 16); putU16(20, 1); putU16(22, 1)
        putU32(24, UInt32(kRecRateInt)); putU32(28, UInt32(kRecRateInt * 2))
        putU16(32, 2); putU16(34, 16)
        putASCII(36, "data"); putU32(40, UInt32(dataBytes))
        if count > 0 {
            var lo: Float = -1.0
            var hi: Float = 1.0
            var scale: Float = 32767.0
            samples.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                vDSP_vclip(ptr, 1, &lo, &hi, ptr, 1, vDSP_Length(count))
                vDSP_vsmul(ptr, 1, &scale, ptr, 1, vDSP_Length(count))
                let dst = raw.advanced(by: 44).assumingMemoryBound(to: Int16.self)
                vDSP_vfixr16(ptr, 1, dst, 1, vDSP_Length(count))
            }
        }
        let path = (dir as NSString).appendingPathComponent(name)
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var written = 0
        while written < totalBytes {
            let n = Darwin.write(fd, raw.advanced(by: written), totalBytes - written)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            written += n
        }
        return (path, totalBytes)
    } catch {
        return nil
    }
}
