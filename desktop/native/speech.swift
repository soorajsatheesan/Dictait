// Dictait's zero-Python native speech worker (Parakeet Unified English 0.6B via libtranscribe.dylib).
// Speaks newline-delimited JSON on stdin/stdout, compatible with macos/backend/worker.py's protocol.
//
//   dictait-speech [--lib <path>] [--model <path>] [--threads <n>] [--prepare]
//   dictait-speech --bench <wav> [--runs <n>]
import Accelerate
import Darwin
import Foundation

// Conservative English sound key. Only infer near spellings of explicit entries.
func soundKey(_ word: String) -> String {
    let normalized = word.lowercased().replacingOccurrences(of: "ph", with: "f")
        .replacingOccurrences(of: "ck", with: "k").replacingOccurrences(of: "sh", with: "s")
    var key = ""
    for c in normalized {
        let next: Character
        switch c {
        case "a","e","i","o","u","y": next = "a"
        case "c","q": next = "k"
        case "z": next = "s"
        default: next = c
        }
        if key.last != next { key.append(next) }
    }
    return key
}

func nearNames(_ text: String, words: [String:String]) -> String {
    var names: [String:[String:String]] = [:]
    for (alias, word) in words where alias.count >= 5 && word.first?.isUppercase == true &&
        alias.allSatisfy({ $0.isASCII && $0.isLetter }) {
        names[soundKey(alias), default: [:]][alias] = word
    }
    guard !names.isEmpty else { return text }
    let regex = try! NSRegularExpression(pattern: #"(?<![\w@./-])[A-Za-z]{5,40}(?![\w@/-]|\.[A-Za-z])"#)
    let result = NSMutableString(string: text)
    for match in regex.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
        let token = result.substring(with: match.range).lowercased()
        guard words[token] == nil, let options = names[soundKey(token)], Set(options.values).count == 1,
              let name = options.values.first, options.keys.contains(where: { $0.difference(from: token).count <= 2 }) else { continue }
        result.replaceCharacters(in: match.range, with: name)
    }
    return result as String
}

// Only explicit vocabulary entries may change literal dictation. Match the original once
// so an inserted spelling never triggers another rule. Keep the raw result for undo.
func personalSpelling(_ original: String, _ request: [String: Any]) -> String {
    guard !original.isEmpty, let entries = request["vocabulary"] as? [[String: Any]], !entries.isEmpty else { return original }
    var words: [String: String] = [:]
    for entry in entries.prefix(350) {
        guard let word = (entry["word"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !word.isEmpty, word.count <= 100 else { continue }
        let aliases = (entry["alias"] as? String ?? "").components(separatedBy: "|")
        for term in aliases + [word] {
            let key = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty, key.count <= 100, words[key] == nil { words[key] = word }
        }
    }
    guard !words.isEmpty else { return original }
    let text = request["phonetic"] as? Bool == true ? nearNames(original, words: words) : original
    let alternatives = words.keys.sorted { $0.utf16.count > $1.utf16.count }
        .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
    let pattern = #"(?<![\w@])(?:"# + alternatives + #")(?![\w@])"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return text }
    let source = text as NSString
    let result = NSMutableString(string: text)
    for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
        if let word = words[source.substring(with: match.range).lowercased()] {
            result.replaceCharacters(in: match.range, with: word)
        }
    }
    return result as String
}

// Match speech before spelling corrections so saved links and signatures stay verbatim.
func renderDictation(_ raw: String, _ request: [String: Any]) -> (text: String, standalone: Bool) {
    guard let entries = request["snippets"] as? [[String: Any]], !entries.isEmpty, !raw.isEmpty else {
        return (personalSpelling(raw, request), false)
    }
    let now = Date()
    func expand(_ content: String) -> String {
        guard content.contains("{{") else { return content }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let date = formatter.string(from: now)
        formatter.dateFormat = "HH:mm"
        return content.replacingOccurrences(of: "{{date}}", with: date)
            .replacingOccurrences(of: "{{time}}", with: formatter.string(from: now))
    }
    let prefix = #"(?:insert|paste)[\W_]{1,3}"#
    var patterns: [String] = [], contents: [String] = []
    let rules = entries.prefix(100).compactMap { item -> (String, String)? in
        guard let trigger = item["trigger"] as? String, let content = item["content"] as? String,
              trigger.count <= 60, !content.isEmpty else { return nil }
        return (trigger, content)
    }.sorted { $0.0.count > $1.0.count }
    for (trigger, content) in rules {
        let tokens = trigger.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard !tokens.isEmpty else { continue }
        let phrase = tokens.joined(separator: #"[\W_]{0,3}"#)
        let optional = "(?:" + prefix + ")?"
        let whole = #"^[\W_]*(?:(?:please|okay|ok|um+|uh+)[\W_]+)?"# + optional + #"(?:my[\W_]+)?"# + phrase + #"[\W_]*$"#
        if raw.range(of: whole, options: [.regularExpression, .caseInsensitive]) != nil {
            return (expand(content), true)
        }
        patterns.append("(" + (tokens.count == 1 ? prefix : optional) + phrase + ")")
        contents.append(content)
    }
    let pattern = #"(?<![\w@])(?:"# + patterns.joined(separator: "|") + #")(?![\w@])"#
    guard !patterns.isEmpty, let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
        return (personalSpelling(raw, request), false)
    }
    let source = raw as NSString
    var result = "", cursor = 0
    for match in regex.matches(in: raw, range: NSRange(location: 0, length: source.length)) {
        guard let i = contents.indices.first(where: { match.range(at: $0 + 1).location != NSNotFound }) else { continue }
        result += personalSpelling(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), request)
        result += expand(contents[i])
        cursor = NSMaxRange(match.range)
    }
    return (result + personalSpelling(source.substring(from: cursor), request), false)
}

private func emitDictation(_ raw: String, id: String, request: [String: Any], ms: Int) {
    let result = renderDictation(raw, request)
    emit("result", ["id": id, "text": result.text, "raw": raw, "instructions": 0, "stt_ms": ms,
                    "total_ms": ms, "warning": NSNull(), "language": "en", "persist_memory": !result.standalone,
                    "mode": result.standalone ? "snippet" : "dictation"])
}

private let kSampleRate = 16_000
private let kMaxSeconds = 181
private let kParakeetFile = "parakeet-unified-en-0.6b-Q8_0.gguf"
private let kExtSlotStream: Int32 = 1
private let kExtKindParakeetBuffered: UInt32 = 1_396_853_584
private let kTimestampsNone: Int32 = 0

// Redirect stdout to stderr before loading native libs so C/ggml logs never corrupt JSON lines.
private let protoFD: Int32 = {
    let fd = dup(STDOUT_FILENO)
    dup2(STDERR_FILENO, STDOUT_FILENO)
    return fd
}()

private let outputLock = NSLock()
private func emit(_ event: String, _ fields: [String: Any] = [:]) {
    var payload = fields
    payload["event"] = event
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]) else { return }
    outputLock.lock()
    defer { outputLock.unlock() }
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var written = 0
        while written < raw.count {
            let n = Darwin.write(protoFD, base.advanced(by: written), raw.count - written)
            if n <= 0 { break }
            written += n
        }
    }
    var nl: UInt8 = 10
    _ = Darwin.write(protoFD, &nl, 1)
}

private func nowMs() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
}

// MARK: - C ABI Bridge (transcribe.cpp 0.6.x)

private typealias LogCallback = @convention(c) (Int32, UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void
private let silentLog: LogCallback = { level, msg, _ in
    // Forward only native errors (level == 3) to stderr.
    if level == 3, let msg {
        let line = String(cString: msg)
        if !line.isEmpty {
            let out = line.hasSuffix("\n") ? line : line + "\n"
            FileHandle.standardError.write(Data(out.utf8))
        }
    }
}

private final class TranscribeLib {
    typealias FnVersion = @convention(c) () -> UnsafePointer<CChar>?
    typealias FnStatusStr = @convention(c) (Int32) -> UnsafePointer<CChar>?
    typealias FnLogSet = @convention(c) (LogCallback?, UnsafeMutableRawPointer?) -> Void
    typealias FnInitBackends = @convention(c) (UnsafePointer<CChar>?) -> Int32
    typealias FnParamsInit = @convention(c) (UnsafeMutableRawPointer) -> Void
    typealias FnModelLoad = @convention(c) (UnsafePointer<CChar>, UnsafeRawPointer, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> Int32
    typealias FnSessionInit = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> Int32
    typealias FnRun = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<Float>?, Int32, UnsafeRawPointer) -> Int32
    typealias FnFullText = @convention(c) (UnsafeMutableRawPointer) -> UnsafePointer<CChar>?
    typealias FnGetTimings = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
    typealias FnAcceptsExt = @convention(c) (UnsafeMutableRawPointer, Int32, UInt32) -> Bool
    typealias FnStreamBegin = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer) -> Int32
    typealias FnStreamFeed = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<Float>?, Int32, UnsafeMutableRawPointer) -> Int32
    typealias FnStreamFinalize = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
    typealias FnStreamGetText = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
    typealias FnStreamReset = @convention(c) (UnsafeMutableRawPointer) -> Void

    let handle: UnsafeMutableRawPointer
    let version: FnVersion
    let statusString: FnStatusStr
    let logSet: FnLogSet
    let initBackends: FnInitBackends
    let modelLoadParamsInit: FnParamsInit
    let sessionParamsInit: FnParamsInit
    let runParamsInit: FnParamsInit
    let streamParamsInit: FnParamsInit
    let streamUpdateInit: FnParamsInit
    let streamTextInit: FnParamsInit
    let timingsInit: FnParamsInit
    let parakeetBufExtInit: FnParamsInit?
    let modelLoadFile: FnModelLoad
    let sessionInit: FnSessionInit
    let run: FnRun
    let fullText: FnFullText
    let getTimings: FnGetTimings
    let acceptsExtKind: FnAcceptsExt?
    let streamBegin: FnStreamBegin
    let streamFeed: FnStreamFeed
    let streamFinalize: FnStreamFinalize
    let streamGetText: FnStreamGetText
    let streamReset: FnStreamReset

    init(path: String) throws {
        guard let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown error"
            throw NSError(domain: "DictaitSpeech", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to load \(path): \(err)"])
        }
        self.handle = h
        func req<T>(_ name: String) throws -> T {
            guard let sym = dlsym(h, name) else {
                throw NSError(domain: "DictaitSpeech", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing symbol \(name) in \(path)"])
            }
            return unsafeBitCast(sym, to: T.self)
        }
        func opt<T>(_ name: String) -> T? {
            guard let sym = dlsym(h, name) else { return nil }
            return unsafeBitCast(sym, to: T.self)
        }
        version = try req("transcribe_version")
        statusString = try req("transcribe_status_string")
        logSet = try req("transcribe_log_set")
        initBackends = try req("transcribe_init_backends")
        modelLoadParamsInit = try req("transcribe_model_load_params_init")
        sessionParamsInit = try req("transcribe_session_params_init")
        runParamsInit = try req("transcribe_run_params_init")
        streamParamsInit = try req("transcribe_stream_params_init")
        streamUpdateInit = try req("transcribe_stream_update_init")
        streamTextInit = try req("transcribe_stream_text_init")
        timingsInit = try req("transcribe_timings_init")
        parakeetBufExtInit = opt("transcribe_parakeet_buffered_stream_ext_init")
        modelLoadFile = try req("transcribe_model_load_file")
        sessionInit = try req("transcribe_session_init")
        run = try req("transcribe_run")
        fullText = try req("transcribe_full_text")
        getTimings = try req("transcribe_get_timings")
        acceptsExtKind = opt("transcribe_model_accepts_ext_kind")
        streamBegin = try req("transcribe_stream_begin")
        streamFeed = try req("transcribe_stream_feed")
        streamFinalize = try req("transcribe_stream_finalize")
        streamGetText = try req("transcribe_stream_get_text")
        streamReset = try req("transcribe_stream_reset")

        if let vPtr = version() {
            let v = String(cString: vPtr)
            guard v.hasPrefix("0.6.") else {
                throw NSError(domain: "DictaitSpeech", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unsupported libtranscribe version \(v) (expected 0.6.x)"])
            }
        }
        logSet(silentLog, nil)
        let dir = (path as NSString).deletingLastPathComponent
        let st = dir.withCString { initBackends($0) }
        if st != 0 {
            throw error(st, "transcribe_init_backends")
        }
    }

    func error(_ status: Int32, _ context: String) -> NSError {
        let msg = statusString(status).map { String(cString: $0) } ?? "status \(status)"
        return NSError(domain: "DictaitSpeech", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "\(context): \(msg)"])
    }
}

private final class Engine {
    let lib: TranscribeLib
    let model: UnsafeMutableRawPointer
    let session: UnsafeMutableRawPointer
    let runParams: UnsafeMutableRawPointer
    let streamParams: UnsafeMutableRawPointer
    let streamUpdate: UnsafeMutableRawPointer
    let streamText: UnsafeMutableRawPointer
    let bufExt: UnsafeMutableRawPointer?
    var activeStreamID: String?

    init(libPath: String, modelPath: String, threads: Int32) throws {
        let localLib = try TranscribeLib(path: libPath)
        lib = localLib

        let loadParams = UnsafeMutableRawPointer.allocate(byteCount: 32, alignment: 8)
        loadParams.initializeMemory(as: UInt8.self, repeating: 0, count: 32)
        defer { loadParams.deallocate() }
        localLib.modelLoadParamsInit(loadParams)
        // backend = 0 (AUTO -> Metal on Apple Silicon), no_mmap = false

        var mPtr: UnsafeMutableRawPointer?
        let loadFn = localLib.modelLoadFile
        let mStatus = modelPath.withCString { loadFn($0, loadParams, &mPtr) }
        guard mStatus == 0, let m = mPtr else { throw lib.error(mStatus, "loading model") }
        model = m

        let sParams = UnsafeMutableRawPointer.allocate(byteCount: 24, alignment: 8)
        sParams.initializeMemory(as: UInt8.self, repeating: 0, count: 24)
        defer { sParams.deallocate() }
        lib.sessionParamsInit(sParams)
        sParams.storeBytes(of: threads, toByteOffset: 8, as: Int32.self)

        var sPtr: UnsafeMutableRawPointer?
        let sStatus = lib.sessionInit(model, sParams, &sPtr)
        guard sStatus == 0, let s = sPtr else { throw lib.error(sStatus, "opening session") }
        session = s

        runParams = UnsafeMutableRawPointer.allocate(byteCount: 112, alignment: 8)
        runParams.initializeMemory(as: UInt8.self, repeating: 0, count: 112)
        lib.runParamsInit(runParams)
        runParams.storeBytes(of: kTimestampsNone, toByteOffset: 12, as: Int32.self)

        streamParams = UnsafeMutableRawPointer.allocate(byteCount: 24, alignment: 8)
        streamParams.initializeMemory(as: UInt8.self, repeating: 0, count: 24)
        lib.streamParamsInit(streamParams)

        if let initExt = lib.parakeetBufExtInit,
           let accepts = lib.acceptsExtKind,
           accepts(model, kExtSlotStream, kExtKindParakeetBuffered) {
            let ext = UnsafeMutableRawPointer.allocate(byteCount: 32, alignment: 8)
            ext.initializeMemory(as: UInt8.self, repeating: 0, count: 32)
            initExt(ext)
            ext.storeBytes(of: Int32(560), toByteOffset: 20, as: Int32.self) // chunk_ms
            ext.storeBytes(of: Int32(560), toByteOffset: 24, as: Int32.self) // right_ms
            streamParams.storeBytes(of: ext, toByteOffset: 8, as: UnsafeMutableRawPointer?.self)
            bufExt = ext
        } else {
            bufExt = nil
        }

        streamUpdate = UnsafeMutableRawPointer.allocate(byteCount: 48, alignment: 8)
        streamUpdate.initializeMemory(as: UInt8.self, repeating: 0, count: 48)
        lib.streamUpdateInit(streamUpdate)

        streamText = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        streamText.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
        lib.streamTextInit(streamText)

        // Warm encoder/decoder Metal kernels with 1 s of silence.
        let silence = [Float](repeating: 0, count: kSampleRate)
        _ = try transcribeSlice(silence)
    }

    private func transcribeSlice(_ pcm: [Float]) throws -> String {
        guard !pcm.isEmpty else { return "" }
        return try pcm.withUnsafeBufferPointer { buf in
            try transcribeBuffer(buf.baseAddress, count: buf.count)
        }
    }

    private func transcribeBuffer(_ ptr: UnsafePointer<Float>?, count: Int) throws -> String {
        guard count > 0, let ptr else { return "" }
        let status = lib.run(session, ptr, Int32(count), runParams)
        guard status == 0 else { throw lib.error(status, "transcribe_run") }
        guard let cstr = lib.fullText(session) else { return "" }
        return String(cString: cstr).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Transcribe audio, splitting >40 s clips at the quietest frame near 26–30 s to avoid
    /// Parakeet's super-linear encoder growth past ~50 s (supports_long_form == false).
    func transcribe(_ pcm: [Float]) throws -> String {
        guard !pcm.isEmpty else { return "" }
        let maxDirect = 40 * kSampleRate
        if pcm.count <= maxDirect {
            return try transcribeSlice(pcm)
        }
        return try pcm.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return "" }
            var parts: [String] = []
            var offset = 0
            let targetMin = 26 * kSampleRate
            let targetMax = 30 * kSampleRate
            let step = 320 // 20 ms
            while offset < buf.count {
                let remaining = buf.count - offset
                if remaining <= maxDirect {
                    let text = try transcribeBuffer(base.advanced(by: offset), count: remaining)
                    if !text.isEmpty { parts.append(text) }
                    break
                }
                let lo = offset + targetMin
                let hi = min(buf.count - step, offset + targetMax)
                var bestCut = lo
                var bestEnergy: Float = .greatestFiniteMagnitude
                var pos = lo
                while pos <= hi {
                    var sumSq: Float = 0
                    vDSP_svesq(base.advanced(by: pos), 1, &sumSq, vDSP_Length(step))
                    if sumSq < bestEnergy {
                        bestEnergy = sumSq
                        bestCut = pos + step / 2
                    }
                    pos += step
                }
                let text = try transcribeBuffer(base.advanced(by: offset), count: bestCut - offset)
                if !text.isEmpty { parts.append(text) }
                offset = bestCut
            }
            return parts.joined(separator: " ")
        }
    }

    func resetStream() {
        if activeStreamID != nil {
            lib.streamReset(session)
            activeStreamID = nil
        }
    }

    func beginStream(id: String) throws {
        resetStream()
        let status = lib.streamBegin(session, runParams, streamParams)
        guard status == 0 else { throw lib.error(status, "stream_begin") }
        activeStreamID = id
    }

    func feedStream(id: String, pcm: [Float]) throws -> (changed: Bool, text: String) {
        if activeStreamID != id { try beginStream(id: id) }
        guard !pcm.isEmpty else { return (false, "") }
        lib.streamUpdateInit(streamUpdate)
        let status = pcm.withUnsafeBufferPointer { buf in
            lib.streamFeed(session, buf.baseAddress, Int32(buf.count), streamUpdate)
        }
        guard status == 0 else { throw lib.error(status, "stream_feed") }
        let changed = streamUpdate.load(fromByteOffset: 8, as: UInt8.self) != 0
        guard changed else { return (false, "") }
        return (true, readStreamText())
    }

    func finishStream(id: String) throws -> String {
        guard activeStreamID == id else { return "" }
        lib.streamUpdateInit(streamUpdate)
        let status = lib.streamFinalize(session, streamUpdate)
        defer { resetStream() }
        guard status == 0 else { throw lib.error(status, "stream_finalize") }
        return readStreamText()
    }

    private func readStreamText() -> String {
        lib.streamTextInit(streamText)
        guard lib.streamGetText(session, streamText) == 0 else { return "" }
        guard let ptr = streamText.load(fromByteOffset: 8, as: UnsafePointer<CChar>?.self) else { return "" }
        let len = Int(streamText.load(fromByteOffset: 16, as: UInt.self))
        guard len > 0 else { return "" }
        let bytes = UnsafeBufferPointer(start: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self), count: len)
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Audio I/O & Silence Trimming (vDSP)

private func loadPCM(request: [String: Any]) throws -> [Float] {
    if let b64 = request["pcm_b64"] as? String {
        guard let data = Data(base64Encoded: b64) else {
            throw NSError(domain: "DictaitSpeech", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid base64 audio."])
        }
        return decodeF32LE(data)
    }
    guard let path = request["path"] as? String else {
        throw NSError(domain: "DictaitSpeech", code: 10, userInfo: [NSLocalizedDescriptionKey: "Missing audio path."])
    }
    let fmt = (request["format"] as? String)?.lowercased()
    let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    if fmt == "f32le" || path.lowercased().hasSuffix(".f32") {
        return decodeF32LE(data)
    }
    return try decodeWAV(data)
}

private func decodeF32LE(_ data: Data) -> [Float] {
    let count = min(data.count / 4, kSampleRate * kMaxSeconds)
    guard count > 0 else { return [] }
    return [Float](unsafeUninitializedCapacity: count) { dst, initializedCount in
        _ = data.copyBytes(to: UnsafeMutableRawBufferPointer(dst).bindMemory(to: UInt8.self), count: count * 4)
        initializedCount = count
    }
}

private func decodeWAV(_ data: Data) throws -> [Float] {
    guard data.count >= 44 else {
        throw NSError(domain: "DictaitSpeech", code: 11, userInfo: [NSLocalizedDescriptionKey: "Expected mono 16 kHz, 16-bit PCM WAV audio."])
    }
    func readU16(_ off: Int) -> UInt16 {
        UInt16(data[off]) | (UInt16(data[off + 1]) << 8)
    }
    func readU32(_ off: Int) -> UInt32 {
        UInt32(data[off]) | (UInt32(data[off + 1]) << 8) | (UInt32(data[off + 2]) << 16) | (UInt32(data[off + 3]) << 24)
    }
    guard data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46, // RIFF
          data[8] == 0x57, data[9] == 0x41, data[10] == 0x56, data[11] == 0x45 else { // WAVE
        throw NSError(domain: "DictaitSpeech", code: 11, userInfo: [NSLocalizedDescriptionKey: "Invalid WAV header."])
    }
    var pos = 12
    var fmtOK = false
    var dataOffset = -1
    var dataSize = 0
    while pos + 8 <= data.count {
        let size = Int(readU32(pos + 4))
        let body = pos + 8
        if data[pos] == 0x66 && data[pos + 1] == 0x6d && data[pos + 2] == 0x74 && data[pos + 3] == 0x20 { // "fmt "
            if body + 16 <= data.count {
                let format = readU16(body)
                let channels = readU16(body + 2)
                let rate = Int(readU32(body + 4))
                let bits = readU16(body + 14)
                fmtOK = (format == 1 && channels == 1 && rate == kSampleRate && bits == 16)
            }
        } else if data[pos] == 0x64 && data[pos + 1] == 0x61 && data[pos + 2] == 0x74 && data[pos + 3] == 0x61 { // "data"
            dataOffset = body
            dataSize = min(size, max(0, data.count - body))
            break
        }
        guard size <= data.count - body else { break }
        let pad = size & 1
        if size > data.count - body - pad { break }
        pos = body + size + pad
    }
    guard fmtOK, dataOffset >= 0 else {
        throw NSError(domain: "DictaitSpeech", code: 12, userInfo: [NSLocalizedDescriptionKey: "Expected mono 16 kHz, 16-bit PCM WAV audio."])
    }
    let frames = dataSize / 2
    guard frames <= kSampleRate * kMaxSeconds else {
        throw NSError(domain: "DictaitSpeech", code: 13, userInfo: [NSLocalizedDescriptionKey: "Audio pieces are limited to three minutes; long dictations arrive in chunks."])
    }
    guard frames > 0 else { return [] }
    var scale: Float = 1.0 / 32768.0
    return [Float](unsafeUninitializedCapacity: frames) { dst, initializedCount in
        guard let dstBase = dst.baseAddress else { initializedCount = 0; return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { initializedCount = 0; return }
            let src = base.advanced(by: dataOffset).assumingMemoryBound(to: Int16.self)
            vDSP_vflt16(src, 1, dstBase, 1, vDSP_Length(frames))
            vDSP_vsmul(dstBase, 1, &scale, dstBase, 1, vDSP_Length(frames))
            initializedCount = frames
        }
    }
}

/// Adaptive energy gate with DC-offset removal, burst validation, and single-buffer crossfade compaction.
private func trimSilence(_ audio: [Float]) -> [Float] {
    guard audio.count >= 1600 else { return [] }
    let frameSize = 320 // 20 ms
    let nFrames = (audio.count + frameSize - 1) / frameSize
    var rms = [Float](repeating: 0, count: nFrames)
    var means = [Float](repeating: 0, count: nFrames)
    audio.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return }
        for i in 0..<nFrames {
            let start = i * frameSize
            let len = min(frameSize, audio.count - start)
            var sumSq: Float = 0
            var mean: Float = 0
            let ptr = base.advanced(by: start)
            vDSP_svesq(ptr, 1, &sumSq, vDSP_Length(len))
            vDSP_meanv(ptr, 1, &mean, vDSP_Length(len))
            rms[i] = sqrtf(sumSq / Float(frameSize))
            means[i] = mean * Float(len) / Float(frameSize)
        }
    }
    let sortedRaw = rms.sorted()
    let p15Idx = min(nFrames - 1, Int(Double(nFrames - 1) * 0.15))
    let quietCutoff = sortedRaw[p15Idx] + 1e-6
    var dcSum: Float = 0
    var dcCount = 0
    for i in 0..<nFrames where rms[i] <= quietCutoff {
        dcSum += means[i]
        dcCount += 1
    }
    let dcBias = dcCount > 0 ? dcSum / Float(dcCount) : 0
    let sortedRms: [Float]
    if abs(dcBias) > 0.0005 && abs(dcBias) < 0.05 {
        for i in 0..<nFrames {
            let v = max(0, rms[i] * rms[i] - 2 * dcBias * means[i] + dcBias * dcBias)
            rms[i] = sqrtf(v)
        }
        sortedRms = rms.sorted()
    } else {
        sortedRms = sortedRaw
    }
    let maxRms = sortedRms.last ?? 0
    guard maxRms >= 0.004 else { return [] }
    let noise = sortedRms[p15Idx]
    let threshold = max(Float(0.004), min(Float(0.015), noise * 3.5))

    var activeCount = 0
    var bursts: [(Int, Int)] = []
    var bStart = -1
    var bPrev = -1
    var bCount = 0
    for i in 0..<nFrames where rms[i] > threshold {
        activeCount += 1
        if bStart < 0 {
            bStart = i; bPrev = i; bCount = 1
        } else if i - bPrev <= 10 {
            bPrev = i; bCount += 1
        } else {
            if bCount >= 5 { bursts.append((bStart, bPrev)) }
            bStart = i; bPrev = i; bCount = 1
        }
    }
    if bCount >= 5 { bursts.append((bStart, bPrev)) }
    guard activeCount >= 8, !bursts.isEmpty else { return [] }

    var merged: [(Int, Int)] = [bursts[0]]
    for (sf, ef) in bursts.dropFirst() {
        let last = merged[merged.count - 1]
        if sf - last.1 < 70 {
            merged[merged.count - 1] = (last.0, ef)
        } else {
            merged.append((sf, ef))
        }
    }
    if merged.count == 1 {
        let s = max(0, merged[0].0 * frameSize - 3200)
        let e = min(audio.count, (merged[0].1 + 1) * frameSize + 3200)
        return Array(audio[s..<e])
    }
    var slices: [(Int, Int)] = []
    for (sf, ef) in merged {
        let s = max(0, sf * frameSize - 3200)
        let e = min(audio.count, (ef + 1) * frameSize + 3200)
        if let last = slices.last, s <= last.1 {
            slices[slices.count - 1] = (last.0, max(last.1, e))
        } else {
            slices.append((s, e))
        }
    }
    let fade = 160
    var total = slices[0].1 - slices[0].0
    for (s, e) in slices.dropFirst() {
        let n = e - s
        total += n - ((total >= fade && n >= fade) ? fade : 0)
    }
    return [Float](unsafeUninitializedCapacity: total) { dst, initializedCount in
        guard let dstBase = dst.baseAddress else { initializedCount = 0; return }
        audio.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress else { initializedCount = 0; return }
            let firstLen = slices[0].1 - slices[0].0
            memcpy(dstBase, srcBase.advanced(by: slices[0].0), firstLen * MemoryLayout<Float>.stride)
            var pos = firstLen
            for (s, e) in slices.dropFirst() {
                let n = e - s
                if pos >= fade && n >= fade {
                    let inv = 1.0 / Float(fade - 1)
                    for k in 0..<fade {
                        let r = Float(k) * inv
                        dstBase[pos - fade + k] = dstBase[pos - fade + k] * (1.0 - r) + srcBase[s + k] * r
                    }
                    if n > fade {
                        memcpy(dstBase.advanced(by: pos), srcBase.advanced(by: s + fade), (n - fade) * MemoryLayout<Float>.stride)
                    }
                    pos += n - fade
                } else {
                    memcpy(dstBase.advanced(by: pos), srcBase.advanced(by: s), n * MemoryLayout<Float>.stride)
                    pos += n
                }
            }
            initializedCount = pos
        }
    }
}

// MARK: - Discovery & CLI

private func findLibrary(explicit: String?) -> String? {
    let fm = FileManager.default
    var candidates: [String] = []
    if let explicit { candidates.append(explicit) }
    if let env = ProcessInfo.processInfo.environment["TRANSCRIBE_LIBRARY"] { candidates.append(env) }
    if let exe = Bundle.main.executablePath {
        let binDir = (exe as NSString).deletingLastPathComponent
        let resDir = (binDir as NSString).deletingLastPathComponent
        candidates.append((resDir as NSString).appendingPathComponent("lib/libtranscribe.dylib"))
    }
    let home = NSHomeDirectory()
    for pyVer in ["3.12", "3.13", "3.11"] {
        candidates.append("\(home)/Library/Application Support/Dictait/runtime/lib/python\(pyVer)/site-packages/transcribe_cpp_native/_native/libtranscribe.dylib")
        candidates.append("/Applications/Dictait.app/Contents/Resources/python/lib/python\(pyVer)/site-packages/transcribe_cpp_native/_native/libtranscribe.dylib")
    }
    candidates.append("/Applications/Dictait.app/Contents/Resources/lib/libtranscribe.dylib")
    for path in candidates where fm.fileExists(atPath: path) {
        return path
    }
    return nil
}

private func findModel(explicit: String?) -> String? {
    let fm = FileManager.default
    let home = NSHomeDirectory()
    var candidates: [String] = []
    if let explicit { candidates.append(explicit) }
    if let env = ProcessInfo.processInfo.environment["DICTAIT_MODEL"], !env.isEmpty { candidates.append(env) }
    candidates.append("\(home)/Library/Application Support/Dictait/models/\(kParakeetFile)")
    candidates.append("\(home)/.t3/userdata/speech/models/\(kParakeetFile)")
    for path in candidates where fm.fileExists(atPath: path) {
        return path
    }
    return nil
}

// MARK: - Main

var libArg: String?
var modelArg: String?
var threadsArg: Int32 = Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)))
var prepareOnly = false
var benchPath: String?
var benchRuns = 5

let args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    switch args[i] {
    case "--lib": if i + 1 < args.count { libArg = args[i + 1]; i += 1 }
    case "--model": if i + 1 < args.count { modelArg = args[i + 1]; i += 1 }
    case "--threads": if i + 1 < args.count, let n = Int32(args[i + 1]) { threadsArg = max(1, n); i += 1 }
    case "--prepare": prepareOnly = true
    case "--bench": if i + 1 < args.count { benchPath = args[i + 1]; i += 1 }
    case "--runs": if i + 1 < args.count, let n = Int(args[i + 1]) { benchRuns = max(1, n); i += 1 }
    default: break
    }
    i += 1
}

_ = protoFD
guard let libPath = findLibrary(explicit: libArg) else {
    emit("error", ["message": "Native speech library (libtranscribe.dylib) not found."])
    _exit(1)
}
guard let modelPath = findModel(explicit: modelArg) else {
    emit("error", ["message": "Parakeet Unified model file not found."])
    _exit(1)
}

private let tStart = nowMs()
private let engine: Engine
do {
    emit("status", ["message": "Preparing speech recognition…"])
    engine = try Engine(libPath: libPath, modelPath: modelPath, threads: threadsArg)
} catch {
    emit("error", ["message": "Model preparation failed: \(error.localizedDescription)"])
    _exit(1)
}
let readyMs = nowMs() - tStart

if let benchPath {
    do {
        let pcm = trimSilence(try loadPCM(request: ["path": benchPath]))
        var times: [Double] = []
        var text = ""
        for _ in 0..<benchRuns {
            let t0 = nowMs()
            text = try engine.transcribe(pcm)
            times.append(nowMs() - t0)
        }
        times.sort()
        emit("bench", [
            "ready_ms": (readyMs * 10).rounded() / 10,
            "audio_s": (Double(pcm.count) / Double(kSampleRate) * 100).rounded() / 100,
            "median_ms": (times[times.count / 2] * 10).rounded() / 10,
            "min_ms": (times.first! * 10).rounded() / 10,
            "max_ms": (times.last! * 10).rounded() / 10,
            "text": text
        ])
    } catch {
        emit("error", ["message": error.localizedDescription])
        _exit(1)
    }
    _exit(0)
}

emit("ready", ["backend": "parakeet", "cleanup": false, "native": true, "ready_ms": Int(readyMs.rounded()), "memory": [:]])
if prepareOnly { _exit(0) }

var sessions: [String: [String]] = [:]
while let line = readLine(strippingNewline: true) {
    if line.isEmpty { continue }
    var requestID: String?
    do {
        guard let data = line.data(using: .utf8),
              let request = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "DictaitSpeech", code: 20, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON request."])
        }
        requestID = request["id"] as? String
        let command = request["command"] as? String ?? ""
        if command == "shutdown" {
            _exit(0)
        }
        if command == "discard" {
            if let id = requestID {
                sessions.removeValue(forKey: id)
                if engine.activeStreamID == id { engine.resetStream() }
            }
            continue
        }
        if command == "stream_begin" {
            guard let id = requestID else { continue }
            try engine.beginStream(id: id)
            continue
        }
        if command == "stream_feed" {
            guard let id = requestID else { continue }
            let pcm = try loadPCM(request: request)
            let (changed, text) = try engine.feedStream(id: id, pcm: pcm)
            if changed {
                emit("partial", ["id": id, "text": String(text.suffix(400))])
            }
            continue
        }
        if command == "stream_finish" {
            guard let id = requestID else { continue }
            let t0 = nowMs()
            if request["pcm_b64"] != nil || request["path"] != nil {
                let tail = try loadPCM(request: request)
                if !tail.isEmpty { _ = try engine.feedStream(id: id, pcm: tail) }
            }
            let text = try engine.finishStream(id: id)
            let ms = Int((nowMs() - t0).rounded())
            emit("transcribed", ["id": id, "raw": text, "stt_ms": ms])
            emitDictation(text, id: id, request: request, ms: ms)
            continue
        }
        guard command == "chunk" || command == "transcribe" else {
            throw NSError(domain: "DictaitSpeech", code: 21, userInfo: [NSLocalizedDescriptionKey: "Unknown worker command."])
        }
        let id = requestID ?? UUID().uuidString
        let t0 = nowMs()
        if command == "chunk" {
            do {
                let pcm = trimSilence(try loadPCM(request: request))
                let piece = pcm.isEmpty ? "" : try engine.transcribe(pcm)
                if sessions.count >= 32 && sessions[id] == nil, let stale = sessions.keys.first {
                    sessions.removeValue(forKey: stale)
                }
                var list = sessions[id] ?? []
                if !piece.isEmpty { list.append(piece) }
                sessions[id] = list
                let preview = list.joined(separator: " ")
                emit("partial", ["id": id, "text": String(preview.suffix(400))])
                let words = piece.split(whereSeparator: { $0.isWhitespace }).count
                emit("chunk", ["id": id, "index": request["index"] as? Int ?? 0, "words": words, "ms": Int((nowMs() - t0).rounded())])
            } catch {
                emit("chunk", ["id": id, "index": request["index"] as? Int ?? 0, "words": 0, "error": error.localizedDescription])
            }
            continue
        }
        let prior = sessions.removeValue(forKey: id) ?? []
        let pcm = trimSilence(try loadPCM(request: request))
        let piece = pcm.isEmpty ? "" : try engine.transcribe(pcm)
        let raw = (prior + [piece]).filter { !$0.isEmpty }.joined(separator: " ")
        let ms = Int((nowMs() - t0).rounded())
        emit("transcribed", ["id": id, "raw": raw, "stt_ms": ms])
        emitDictation(raw, id: id, request: request, ms: ms)
    } catch {
        emit("error", ["id": requestID ?? NSNull(), "message": error.localizedDescription])
    }
}
_exit(0)
