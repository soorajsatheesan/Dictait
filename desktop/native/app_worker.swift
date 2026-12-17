// Speech worker controller for dictait-speech (default native Parakeet via libtranscribe.dylib)
// and optional Python worker.py fallback (Whisper / Qwen cleanup).
// Supports automatic idle hibernation (default 180 s) so deep-idle Dictait holds ~10 MB RAM
// (1 process), waking dictait-speech in ~85 ms in parallel when the dictation hotkey is pressed.
import Foundation

final class SpeechWorker: NSObject, URLSessionDownloadDelegate {
    var onEvent: (([String: Any]) -> Void)?

    private(set) var nativeMode = false
    private let queue = DispatchQueue(label: "org.dictait.app.worker")
    private var proc: Process?
    private var stdinPipe: Pipe?
    private var logHandle: FileHandle?
    private var generation = 0
    private var isNative = false
    private var isReady = false
    private var hibernated = false
    private var wantIdle = false
    private var lastBackend = "parakeet"
    private var lastCleanup = false
    private var lastCleanupModel = "fast"
    private var pendingMessages: [[String: Any]] = []
    private var idleTimer: DispatchSourceTimer?
    private var downloadSession: URLSession?
    private var downloadToken = 0
    private var lastReportedBytes: Int64 = 0

    let idleUnloadSeconds: Double = {
        if let raw = ProcessInfo.processInfo.environment["DICTAIT_IDLE_UNLOAD_SECONDS"], let v = Double(raw) {
            return max(0, v)
        }
        return 180.0
    }()

    func canUseNative(backend: String, cleanup: Bool) -> Bool {
        if backend != "parakeet" || cleanup || ProcessInfo.processInfo.environment["DICTAIT_PYTHON_WORKER"] == "1" { return false }
        return FileManager.default.isExecutableFile(atPath: AppPaths.speechBinary) && AppPaths.findNativeLib() != nil
    }

    func start(backend: String, cleanup: Bool, cleanupModel: String = "fast") throws {
        let native = canUseNative(backend: backend, cleanup: cleanup)
        nativeMode = native
        if !native {
            let py = AppPaths.findPython()
            if !FileManager.default.isExecutableFile(atPath: py) {
                throw NSError(domain: "DictaitWorker", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    backend == "parakeet" && !cleanup
                        ? "The speech engine is missing. Reinstall Dictait, or run install-macos.sh from the source."
                        : "Whisper and grammar cleanup need the optional MLX Python runtime. Run `desktop/scripts/bundle-python.sh --mlx --user` or `./install-macos.sh --with-mlx`."
                ])
            }
            if !FileManager.default.fileExists(atPath: AppPaths.workerScript) {
                throw NSError(domain: "DictaitWorker", code: 2, userInfo: [NSLocalizedDescriptionKey: "The model worker is missing. Reinstall Dictait."])
            }
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked(hibernating: false)
            self.lastBackend = backend
            self.lastCleanup = cleanup
            self.lastCleanupModel = cleanupModel
            self.isNative = native
            self.hibernated = false
            self.wantIdle = false
            self.pendingMessages.removeAll()
            let token = self.generation
            if native {
                self.spawnNativeLocked(token: token, silentWake: false)
            } else {
                self.spawnPythonLocked(backend: backend, cleanup: cleanup, cleanupModel: cleanupModel, token: token)
            }
        }
    }

    /// Wake a hibernated native worker in parallel with microphone startup (zero perceived latency).
    func ensureWarm() {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelIdleTimerLocked()
            guard self.isNative, self.hibernated, self.proc == nil else { return }
            self.hibernated = false
            self.generation += 1
            let token = self.generation
            self.spawnNativeLocked(token: token, silentWake: true)
        }
    }

    /// Arm the idle-unload timer after returning to ready state (native worker only).
    func markIdle() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantIdle = true
            self.cancelIdleTimerLocked()
            guard self.isNative, self.isReady, self.proc != nil, self.idleUnloadSeconds > 0 else { return }
            self.scheduleIdleTimerLocked()
        }
    }

    private func scheduleIdleTimerLocked() {
        cancelIdleTimerLocked()
        guard isNative, isReady, proc != nil, idleUnloadSeconds > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + idleUnloadSeconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.isNative, self.isReady, self.wantIdle, self.pendingMessages.isEmpty else { return }
            self.stopLocked(hibernating: true)
        }
        timer.resume()
        idleTimer = timer
    }

    func markBusy() {
        queue.async { [weak self] in
            self?.wantIdle = false
            self?.cancelIdleTimerLocked()
        }
    }

    func send(_ request: [String: Any]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantIdle = false
            self.cancelIdleTimerLocked()
            if self.isNative && self.hibernated && self.proc == nil {
                self.hibernated = false
                self.generation += 1
                self.spawnNativeLocked(token: self.generation, silentWake: true)
            }
            if !self.isReady || self.proc == nil {
                self.pendingMessages.append(request)
                return
            }
            self.writeJSONLocked(request)
        }
    }

    func stop() {
        queue.sync {
            self.stopLocked(hibernating: false)
        }
    }

    private func cancelIdleTimerLocked() {
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func writeJSONLocked(_ request: [String: Any]) {
        guard let pipe = stdinPipe, let data = try? JSONSerialization.data(withJSONObject: request) else { return }
        var line = data
        line.append(10)
        try? pipe.fileHandleForWriting.write(contentsOf: line)
    }

    private func stopLocked(hibernating: Bool) {
        cancelIdleTimerLocked()
        generation += 1
        downloadToken += 1
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        isReady = false
        hibernated = hibernating
        let old = proc
        let oldIn = stdinPipe
        proc = nil
        stdinPipe = nil
        try? logHandle?.close()
        logHandle = nil
        if let old, old.isRunning {
            if let oldIn {
                try? oldIn.fileHandleForWriting.write(contentsOf: Data("{\"command\":\"shutdown\"}\n".utf8))
                try? oldIn.fileHandleForWriting.close()
            }
            old.terminate()
        }
    }

    private func openLogLocked() -> FileHandle? {
        AppPaths.ensureDir(AppPaths.support)
        let path = (AppPaths.support as NSString).appendingPathComponent("worker.log")
        if let sz = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int), sz > 1_000_000 {
            try? FileManager.default.removeItem(atPath: path)
        }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let fh = FileHandle(forWritingAtPath: path)
        _ = try? fh?.seekToEnd()
        logHandle = fh
        return fh
    }

    private func spawnNativeLocked(token: Int, silentWake: Bool) {
        guard let libPath = AppPaths.findNativeLib() else {
            emitEvent(["event": "error", "message": "Native speech library (libtranscribe.dylib) not found."])
            return
        }
        guard let modelPath = AppPaths.findParakeetModel() else {
            if silentWake {
                emitEvent(["event": "error", "message": "Parakeet Unified model file is missing."])
                return
            }
            startModelDownloadLocked(token: token, libPath: libPath)
            return
        }
        var env = ProcessInfo.processInfo.environment
        env["DO_NOT_TRACK"] = "1"
        launchProcessLocked(executable: AppPaths.speechBinary, args: ["--lib", libPath, "--model", modelPath], env: env, token: token, silentWake: silentWake)
    }

    private func startModelDownloadLocked(token: Int, libPath: String) {
        AppPaths.ensureDir(AppPaths.models)
        emitEvent(["event": "status", "message": "Downloading Parakeet Unified English 0.6B…"])
        downloadToken = token
        lastReportedBytes = 0
        let cfg = URLSessionConfiguration.ephemeral
        let sess = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        downloadSession = sess
        sess.downloadTask(with: kParakeetURL).resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : 731_357_568
        queue.async { [weak self] in
            guard let self, self.downloadSession === session else { return }
            if totalBytesWritten - self.lastReportedBytes > total / 100 {
                self.lastReportedBytes = totalBytesWritten
                self.emitEvent(["event": "download", "model": "speech model", "done": totalBytesWritten, "total": total])
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let dest = (AppPaths.models as NSString).appendingPathComponent(kParakeetFileName)
        let part = dest + ".part"
        var moveErr: Error?
        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(domain: "DictaitDownload", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Could not download Parakeet Unified (\(http.statusCode)). Check your internet connection and try again."])
            }
            try? FileManager.default.removeItem(atPath: part)
            try FileManager.default.moveItem(at: location, to: URL(fileURLWithPath: part))
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: part)
            try? FileManager.default.removeItem(atPath: dest)
            try FileManager.default.moveItem(atPath: part, toPath: dest)
        } catch {
            try? FileManager.default.removeItem(atPath: part)
            moveErr = error
        }
        queue.async { [weak self] in
            guard let self, self.downloadSession === session else { return }
            let tok = self.downloadToken
            self.downloadSession?.finishTasksAndInvalidate()
            self.downloadSession = nil
            if let moveErr {
                self.emitEvent(["event": "error", "message": moveErr.localizedDescription])
                return
            }
            guard tok == self.generation, let lib = AppPaths.findNativeLib() else { return }
            var env = ProcessInfo.processInfo.environment
            env["DO_NOT_TRACK"] = "1"
            self.launchProcessLocked(executable: AppPaths.speechBinary, args: ["--lib", lib, "--model", dest], env: env, token: tok, silentWake: false)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        queue.async { [weak self] in
            guard let self, self.downloadSession === session else { return }
            self.downloadSession?.invalidateAndCancel()
            self.downloadSession = nil
            self.emitEvent(["event": "error", "message": "Could not download Parakeet Unified: \(error.localizedDescription)"])
        }
    }

    private func spawnPythonLocked(backend: String, cleanup: Bool, cleanupModel: String, token: Int) {
        var args = ["-B", "-u", AppPaths.workerScript, "--backend", backend]
        if cleanup {
            args += ["--cleanup-model", cleanupModel == "accurate" ? "accurate" : "fast"]
        } else {
            args.append("--no-cleanup")
        }
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONNOUSERSITE"] = "1"
        env["TOKENIZERS_PARALLELISM"] = "false"
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        env["DO_NOT_TRACK"] = "1"
        launchProcessLocked(executable: AppPaths.findPython(), args: args, env: env, token: token, silentWake: false)
    }

    private func launchProcessLocked(executable: String, args: [String], env: [String: String], token: Int, silentWake: Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        p.environment = env
        let inPipe = Pipe()
        let outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = openLogLocked() ?? FileHandle.nullDevice
        p.terminationHandler = { [weak self] finished in
            self?.queue.async {
                guard let self, self.proc === finished else { return }
                self.proc = nil
                self.stdinPipe = nil
                self.isReady = false
                self.pendingMessages.removeAll()
                self.emitEvent(["event": "error", "message": "The model worker stopped. Click Retry to reload models."])
            }
        }
        do {
            try p.run()
        } catch {
            emitEvent(["event": "error", "message": "Could not start the model worker: \(error.localizedDescription)"])
            return
        }
        proc = p
        stdinPipe = inPipe
        let reader = outPipe.fileHandleForReading
        let fd = reader.fileDescriptor
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buf = Data()
            var scratch = [UInt8](repeating: 0, count: 16384)
            withExtendedLifetime(outPipe) {
                while true {
                    let n = scratch.withUnsafeMutableBytes { ptr in
                        Darwin.read(fd, ptr.baseAddress, ptr.count)
                    }
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { break }
                    buf.append(scratch, count: n)
                    while let nl = buf.firstIndex(of: 10) {
                        let lineData = buf.prefix(upTo: nl)
                        buf.removeSubrange(...nl)
                        guard !lineData.isEmpty,
                              let event = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { continue }
                        self?.handleLine(event, from: p, silentWake: silentWake)
                    }
                }
            }
            try? reader.close()
        }
    }

    private func handleLine(_ event: [String: Any], from p: Process, silentWake: Bool) {
        queue.async { [weak self] in
            guard let self, self.proc === p else { return }
            let kind = event["event"] as? String ?? ""
            if kind == "ready" {
                self.isReady = true
                let queued = self.pendingMessages
                self.pendingMessages.removeAll()
                for msg in queued { self.writeJSONLocked(msg) }
                if queued.isEmpty && self.wantIdle { self.scheduleIdleTimerLocked() }
                if silentWake { return }
            } else if kind == "status" && silentWake {
                return
            }
            self.emitEvent(event)
        }
    }

    private func emitEvent(_ event: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.onEvent?(event)
        }
    }
}
