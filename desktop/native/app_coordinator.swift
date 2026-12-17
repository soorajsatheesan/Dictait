// Native Swift Coordinator & HUDController (100% parity with desktop/src/main/coordinator.ts
// and desktop/src/main/hud.ts). Calls helper.swift, NativeHUD, and NativeRecorder directly in-process
// (zero IPC hop for hotkeys, AX focus/paste, CoreAudio inputs, NSSound, HUD, and audio capture).
import AppKit
import AVFoundation
import Foundation
import ServiceManagement

struct LiveState {
    var live = ""
    var note = ""
    var holding = false
    var holdStartedAt: Double? = nil
    var editing = false
    var translating = false
    var appName = ""
    var destination: [String: Any]? = nil
    var deliveredTo: [String: Any]? = nil
    var microphone = ""
    var micQuiet = false
}

// MARK: - HUD Controller

final class HUDController {
    private weak var coordinator: AppCoordinator?
    private var visible = false
    private var custom: (kind: String, title: String, detail: String)?
    private var dismissal: DispatchWorkItem?
    private var reveal: DispatchWorkItem?
    private var processingAt: Double?
    private var trackingTimer: Timer?
    private var positioning = false
    private var currentDisplay: (x: Double, y: Double, w: Double, h: Double)?
    private var cachedScreens: [[String: Double]] = []
    private var lastSentKey = ""
    private var activeIconCache: [String: String] = [:]

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        cachedScreens = screens()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.cachedScreens = screens()
            if self.visible {
                self.placeNearCursor()
                self.sendState()
            }
        }
    }

    func notify(title: String, detail: String, kind: String = "info", duration: Double = 3.5) {
        guard let phase = coordinator?.phase, !["recording", "transcribing", "cleaning", "requestingMicrophone"].contains(phase) else { return }
        dismissal?.cancel()
        custom = (kind, title, detail)
        show()
        let item = DispatchWorkItem { [weak self] in self?.custom = nil; self?.hide() }
        dismissal = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    func onLiveChanged() {
        if visible { sendState() }
    }

    func update(requested: Bool = false) {
        guard let c = coordinator else { return }
        custom = nil
        dismissal?.cancel(); dismissal = nil
        let phase = c.phase
        if phase == "transcribing" || phase == "cleaning" {
            if processingAt == nil { processingAt = nowEpochMs() }
            reveal?.cancel()
            let remaining = (180.0 - (nowEpochMs() - (processingAt ?? nowEpochMs()))) / 1000.0
            if remaining > 0 {
                let item = DispatchWorkItem { [weak self] in self?.reveal = nil; self?.show() }
                reveal = item
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: item)
            } else {
                show()
            }
            return
        }
        processingAt = nil
        reveal?.cancel(); reveal = nil
        switch phase {
        case "recording", "requestingMicrophone":
            show()
        case "preparing":
            if requested || visible { show() }
        case "ready", "failed":
            if !requested && !visible { return }
            show()
            let (kind, _, _) = content()
            let lingering = kind == "failed" || kind == "empty" || !c.microphoneAllowed
            let dur = kind == "copied" ? 6.5 : lingering ? 6.0 : 2.0
            let item = DispatchWorkItem { [weak self] in self?.hide() }
            dismissal = item
            DispatchQueue.main.asyncAfter(deadline: .now() + dur, execute: item)
        default:
            break
        }
    }

    private func content() -> (String, String, String) {
        if let custom { return custom }
        guard let c = coordinator else { return ("info", "Ready", "") }
        let pasteLast = ShortcutUtil.keys(c.shortcuts["pasteLast"] ?? ShortcutUtil.defaults["pasteLast"]!).joined()
        let phase = c.phase
        let message = c.message
        switch phase {
        case "recording":
            return ("recording", !c.capture.isEmpty ? "Studio · " + c.capture : c.live.editing ? "Editing selection" : c.live.translating ? "Translating" : "Listening", "")
        case "requestingMicrophone":
            return ("microphone", "Allow microphone", "Choose Allow in the prompt")
        case "transcribing", "cleaning":
            let elapsed = Int((nowEpochMs() - (processingAt ?? nowEpochMs())) / 1000.0)
            let title = elapsed < 1 ? "Finishing your dictation"
                : c.live.translating ? "Translating to English"
                : phase == "cleaning" ? (c.live.editing ? "Rewriting your selection" : "Polishing your words")
                : "Turning speech into text"
            let detail = elapsed >= 8 ? "Still working on this Mac · \(elapsed)s" : "On this Mac"
            return ("transcribing", title, detail)
        case "preparing":
            return ("preparing", "Warming up", "Loading local models")
        case "failed":
            return ("failed", "Needs attention", message)
        case "ready":
            if message.hasPrefix("Removed your last dictation") { return ("done", "Removed your last dictation", "") }
            if message.hasPrefix("Nothing to undo") || message.hasPrefix("Your last dictation was edited") ||
               message.hasPrefix("Your last dictation isn’t") || message.hasPrefix("Couldn’t remove your last") {
                return ("info", "Nothing removed", message.replacingOccurrences(of: "Nothing to undo. ", with: ""))
            }
            if message.hasPrefix("Pasted") || message.hasPrefix("Replaced") || message.hasPrefix("Updated your last dictation.") {
                let app = c.live.deliveredTo?["appName"] as? String
                let notice = c.notice.trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = (!notice.isEmpty && notice.count <= 90) ? notice : "\(pasteLast) pastes your last dictation again"
                let verb = (message.hasPrefix("Replaced") || message.hasPrefix("Updated")) ? "Rewritten in" : "Pasted into"
                let title = (app != nil && !app!.isEmpty) ? "\(verb) \(app!)" : "Paste sent"
                return ("done", title, detail)
            }
            if message.hasPrefix("Selection unchanged") {
                let rest = message.replacingOccurrences(of: "Selection unchanged.", with: "").replacingOccurrences(of: "Selection unchanged", with: "").trimmingCharacters(in: .whitespaces)
                return ("empty", "Selection unchanged", rest.isEmpty ? "Try the instruction again" : rest)
            }
            if message.hasPrefix("Copied") || message.contains("new version is on the clipboard") {
                return ("copied", "Copied · ready to paste", "Focus a text box, then ⌘V · \(pasteLast) repeats the last dictation")
            }
            if message.hasPrefix("Recording cancelled.") { return ("cancelled", "Cancelled", "") }
            if message.hasPrefix("No speech") || message.hasPrefix("No audio") { return ("empty", "Didn’t catch that", "Try again a little closer") }
            if message.hasPrefix("Enable Dictait") { return ("failed", "Microphone is off", "Allow it in Privacy & Security") }
            return ("info", "Ready", message)
        default:
            return ("info", "Ready", message)
        }
    }

    private func screenDescriptor(for screen: NSScreen?) -> [String: Any] {
        guard let screen else { return ["hasNotch": false, "notchWidth": 0, "notchHeight": 0] }
        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let f = screen.frame
        let topY = primaryH - (f.origin.y + f.height)
        if let match = cachedScreens.first(where: {
            abs(($0["x"] ?? 0) - f.origin.x) < 2 && abs(($0["y"] ?? 0) - topY) < 2 &&
            abs(($0["width"] ?? 0) - f.width) < 2 && abs(($0["height"] ?? 0) - f.height) < 2
        }), let nw = match["notchWidth"], nw > 0 {
            return ["hasNotch": true, "notchWidth": nw, "notchHeight": match["notchHeight"] ?? 0]
        }
        return ["hasNotch": false, "notchWidth": 0, "notchHeight": 0]
    }

    private func placeOnScreen(_ screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let f = screen.frame
        currentDisplay = (x: Double(f.origin.x), y: Double(primaryH - (f.origin.y + f.height)), w: Double(f.width), h: Double(f.height))
    }

    private func placeNearCursor() {
        let mouse = NSEvent.mouseLocation
        let hit = NSScreen.screens.first { $0.frame.contains(mouse) }
        placeOnScreen(hit)
    }

    private func show() {
        if !visible { placeNearCursor() }
        visible = true
        if trackingTimer == nil {
            let t = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.followFocus() }
            RunLoop.main.add(t, forMode: .common)
            trackingTimer = t
        }
        followFocus()
        sendState()
    }

    private func followFocus() {
        guard !positioning, visible else { return }
        positioning = true
        axQueue.async { [weak self] in
            let info = activeWindowInfo()
            DispatchQueue.main.async {
                guard let self else { return }
                self.positioning = false
                guard self.visible, let c = self.coordinator else { return }
                if let b = info["bounds"] as? [String: Double],
                   let x = b["x"], let y = b["y"], let w = b["width"], let h = b["height"], w > 0, h > 0 {
                    let primaryH = NSScreen.screens.first?.frame.height ?? 0
                    let center = NSPoint(x: x + w / 2, y: primaryH - (y + h / 2))
                    self.placeOnScreen(NSScreen.screens.first { $0.frame.contains(center) })
                } else {
                    self.placeNearCursor()
                }
                if ["recording", "transcribing", "cleaning"].contains(c.phase),
                   var dest = info["destination"] as? [String: Any] {
                    let app = (dest["app"] as? String) ?? ""
                    if (dest["iconUnchanged"] as? Bool) == true, !app.isEmpty, let cached = self.activeIconCache[app] {
                        dest["icon"] = cached
                    } else if let icon = dest["icon"] as? String, !icon.isEmpty, !app.isEmpty {
                        if self.activeIconCache.count >= 64, let oldest = self.activeIconCache.keys.first { self.activeIconCache.removeValue(forKey: oldest) }
                        self.activeIconCache[app] = icon
                    }
                    c.setDestination(dest)
                }
                self.sendState()
            }
        }
    }

    func hide() {
        dismissal?.cancel(); dismissal = nil
        guard visible else { return }
        visible = false
        trackingTimer?.invalidate(); trackingTimer = nil
        lastSentKey = ""
        NativeHUD.shared.hide()
    }

    private func sendState() {
        guard let c = coordinator else { return }
        if let pAt = processingAt, nowEpochMs() - pAt < 180, visible { return }
        let (kind, title, detail) = content()
        let dest = c.phase == "ready" ? c.live.deliveredTo : c.live.destination
        let scKey = c.live.translating ? "translate" : "dictate"
        let scStr = ShortcutUtil.keys(c.shortcuts[scKey] ?? ShortcutUtil.defaults[scKey]!).joined(separator: " ")
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let matchedScreen: NSScreen? = currentDisplay.flatMap { d in
            NSScreen.screens.first { abs($0.frame.origin.x - d.x) < 2 && abs((primaryH - ($0.frame.origin.y + $0.frame.height)) - d.y) < 2 }
        } ?? NSScreen.main ?? NSScreen.screens.first
        let scr = screenDescriptor(for: matchedScreen)
        let key = "\(visible)|\(kind)|\(title)|\(detail)|\(c.recordingStartedAt ?? -1)|\(c.live.live)|\(c.live.note)|\(c.live.holding)|\(c.live.holdStartedAt ?? -1)|\(c.live.editing)|\(c.live.translating)|\(c.live.microphone)|\(c.live.micQuiet)|\(scStr)|\(dest?["app"] as? String ?? "")|\(dest?["appName"] as? String ?? "")|\(dest?["editable"] as? Bool ?? false)|\(currentDisplay?.x ?? 0)|\(currentDisplay?.y ?? 0)|\(scr["hasNotch"] as? Bool ?? false)"
        if key == lastSentKey { return }
        lastSentKey = key
        var state: [String: Any] = [
            "visible": visible, "kind": kind, "title": title, "detail": detail,
            "startedAt": c.recordingStartedAt as Any? ?? NSNull(),
            "screen": scr,
            "live": c.live.live, "note": c.live.note, "holding": c.live.holding,
            "holdStartedAt": c.live.holdStartedAt as Any? ?? NSNull(),
            "editing": c.live.editing, "translating": c.live.translating,
            "microphone": c.live.microphone, "micQuiet": c.live.micQuiet,
            "shortcut": scStr
        ]
        if let dest { state["destination"] = dest }
        var req: [String: Any] = ["state": state]
        if let d = currentDisplay {
            req["displayX"] = d.x; req["displayY"] = d.y; req["displayW"] = d.w; req["displayH"] = d.h
        }
        NativeHUD.shared.update(req)
    }

    func destroy() {
        hide()
        reveal?.cancel(); reveal = nil
    }
}

// MARK: - App Coordinator

final class AppCoordinator {
    var stored: [String: Any]
    var studio = Studio.load()
    var capture = ""
    private var learningGeneration = 0

    func studioAction(_ action: String, _ value: String) -> String {
        var next = studio
        switch action {
        case "capture":
            guard (phase == "ready" || (phase == "failed" && value.isEmpty)), value.isEmpty || Studio.sections.contains(value) else { return "Finish recording first." }
            capture = value
            emitState()
            return ""
        case "developer": next.developer = value == "on"
        case "phonetic": next.phonetic = value == "on"
        case "learning":
            next.learning = value == "on"
            learningGeneration += 1
            if !next.learning { next.corrections.removeAll() }
        case "dismiss": next.corrections.removeValue(forKey: value)
        case "projects":
            guard value.count <= 40000, value.split(separator: "\n").count <= 150 else { return "Keep up to 150 project rules." }
            for line in value.split(separator: "\n") {
                let parts = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count != 3 || !parts.allSatisfy({ !$0.isEmpty && $0.count <= 100 }) {
                    return "Each line needs project => spoken form => spelling, up to 100 characters per field."
                }
            }
            next.projects = value
        default:
            guard Studio.sections.contains(action), value.count <= 100000 else { return "Invalid section or over 100,000 characters." }
            next.blocks[action] = value
        }
        do { try next.save() } catch { return "Couldn’t save Studio changes." }
        studio = next
        emitState()
        return ""
    }

    // Verify the exact pasted range, then check it once in the same focused field.
    private func observeEdit(_ pasted: String) {
        guard studio.learning, pasted.count <= 500, !pasted.isEmpty else { return }
        learningGeneration += 1
        let generation = learningGeneration
        axQueue.async { [weak self] in
            guard let field = focusedElement(), string(field, kAXSubroleAttribute) != "AXSecureTextField",
                  editable(field) == true,
                  let end = selectedRange(field)?.location, let count = characterCount(field) else { return }
            let start = end - pasted.utf16.count
            guard start >= 0, text(field, in: CFRange(location: start, length: end-start)) == pasted else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.studio.learning, self.learningGeneration == generation else { return }
                axQueue.async {
                    guard let current = focusedElement(), CFEqual(field, current),
                          string(current, kAXSubroleAttribute) != "AXSecureTextField",
                          let length = characterCount(current) else { return }
                    let size = end-start + length-count
                    guard size > 0, abs(length-count) <= 32,
                          let revised = text(current, in: CFRange(location: start, length: size)),
                          let pair = Studio.correction(pasted, revised) else { return }
                    DispatchQueue.main.async {
                        guard self.studio.learning, self.learningGeneration == generation,
                              self.studio.corrections.count < 100 || self.studio.corrections[pair] != nil else { return }
                        self.studio.corrections[pair, default: 0] += 1
                        do { try self.studio.save() } catch { self.notice = "Couldn’t save the spelling suggestion." }
                        self.emitState()
                    }
                }
            }
        }
    }

    var personal: Personalization
    private var personalMtime: TimeInterval = -1

    // Public observable state fields (serialized to AppState JSON for WKWebView)
    var phase = "preparing"
    var message = "Loading your local models…"
    var notice = ""
    var recordingStartedAt: Double? = nil
    var transcript = ""
    var rawTranscript = ""
    var timing = ""
    var detectedLanguage = ""
    var microphoneAllowed = false
    var accessibilityAllowed = false
    var shortcutRegistered = false
    var correctionShortcutRegistered = false
    var launchAtLogin = false
    var loginNeedsApproval = false
    var rememberedTerms = 0
    var recovered: [[String: Any]] = []
    var history: [[String: Any]] = []
    var download: [String: Any]? = nil
    var updateStatus: [String: Any] = ["phase": "idle", "version": "", "notes": "", "progress": 0, "error": "", "checkedAt": NSNull()]
    var correction: [String: Any]? = nil
    var microphoneName = ""
    var micTestActive = false
    var practiceCompleted: [String] = []

    var live = LiveState()
    lazy var hud = HUDController(coordinator: self)
    let worker = SpeechWorker()

    // Callbacks wired by AppDelegate
    var onStateChanged: (([String: Any]) -> Void)?
    var onPhaseChanged: (() -> Void)?
    var onArchiveChanged: (() -> Void)?
    var onLevelChanged: ((Float) -> Void)?
    var onSettingsChanged: (([String: Any]) -> Void)?
    var onCorrectionRequested: (() -> Void)?
    var onOwnFocus: ((@escaping (Bool?) -> Void) -> Void)?
    var onOwnPractice: ((@escaping (Bool) -> Void) -> Void)?

    private var requestID: String?
    private var audioFiles: [String] = []
    private var audioID: String?
    private var audioBytes = 0
    private var audioStartedAt: Double = 0
    private var pieceFailed = false
    private var translating = false
    private var retrying: String?
    private var queuedRetry: String?
    private var watchdog: DispatchWorkItem?
    private var ticker: Timer?
    private var cleanupAvailable = false
    private var lastToggle: Double = 0
    private var recordingToken = 0
    private var deliveryToken = 0
    private var session: String?
    private var pieces = 0
    private var streamingActive = false
    private var target: [String: Any]?
    private var targetGroup: DispatchGroup?
    private var recorderStarting = false
    private var pendingStopAfterStart = false
    private var pressedAt: Double = 0
    private var pressStarted = false
    private var holdTimer: DispatchWorkItem?
    private var bluetoothTipShown = false
    private var practicing = false
    private var audibleFrames = 0
    private var micTestTimer: DispatchWorkItem?
    private var micTestToken = 0
    private var recordingWasHold = false
    private var lastPasted: (text: String, at: Double)?
    private var capturingTimer: DispatchWorkItem?
    private var shortcutNotice = ""
    private var diagTimer: DispatchWorkItem?
    private var archiveTimer: DispatchWorkItem?
    private var mediaHeld: [String: Any]?
    private var mediaHoldActive = false
    private var escapeRegistered = false

    private let skipHotkeys = ProcessInfo.processInfo.environment["DICTAIT_NO_HOTKEYS"] == "1"
    private let streamingDisabled = ProcessInfo.processInfo.environment["DICTAIT_NO_STREAMING"] == "1"

    private static func encodeF32Base64(_ samples: [Float]) -> String {
        guard !samples.isEmpty else { return "" }
        return samples.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return "" }
            return Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: raw.count, deallocator: .none).base64EncodedString()
        }
    }

    init() {
        stored = SettingsStore.load()
        personal = PersonalStore.load()
        personalMtime = PersonalStore.mtime()
        detectedLanguage = (stored["detectedLanguage"] as? String) ?? ""
    }

    var shortcuts: [String: [String: Any]] {
        (stored["shortcuts"] as? [String: [String: Any]]) ?? ShortcutUtil.defaults
    }
    var backend: String { (stored["backend"] as? String) ?? "parakeet" }
    var cleanup: Bool { (stored["cleanup"] as? Bool) ?? false }
    var cleanupModel: String { (stored["cleanupModel"] as? String) ?? "fast" }
    var cleanupLevel: String { (stored["cleanupLevel"] as? String) ?? "light" }
    var smartFormatting: Bool { (stored["smartFormatting"] as? Bool) ?? false }
    var autoPaste: Bool { (stored["autoPaste"] as? Bool) ?? true }
    var memoryMode: String { (stored["memoryMode"] as? String) ?? "notes" }
    var feedbackSounds: Bool { (stored["feedbackSounds"] as? Bool) ?? true }
    var whileRecording: String { (stored["whileRecording"] as? String) ?? "pause" }
    var appearance: String { (stored["appearance"] as? String) ?? "system" }
    var autoUpdate: Bool { (stored["autoUpdate"] as? Bool) ?? true }
    var setupDone: Bool { (stored["setupDone"] as? Bool) ?? false }
    var isLiteralParakeet: Bool { backend == "parakeet" && !cleanup && !smartFormatting && !translating }
    var shortcutName: String { ShortcutUtil.name(shortcuts["dictate"] ?? ShortcutUtil.defaults["dictate"]!) }
    var finishName: String {
        let k = translating ? "translate" : "dictate"
        return ShortcutUtil.name(shortcuts[k] ?? ShortcutUtil.defaults[k]!)
    }

    func stateJSON() -> [String: Any] {
        [
            "studio": ["capture": capture, "blocks": studio.blocks, "projects": studio.projects,
                       "phonetic": studio.phonetic, "developer": studio.developer, "learning": studio.learning,
                       "corrections": studio.corrections.filter { $0.value >= 2 }] as [String: Any],
            "correction": correction as Any? ?? NSNull(),
            "microphoneName": microphoneName,
            "micTestActive": micTestActive,
            "practiceCompleted": practiceCompleted,
            "phase": phase,
            "message": message,
            "notice": notice,
            "recordingStartedAt": recordingStartedAt as Any? ?? NSNull(),
            "transcript": transcript,
            "rawTranscript": rawTranscript,
            "timing": timing,
            "detectedLanguage": detectedLanguage,
            "microphoneAllowed": microphoneAllowed,
            "accessibilityAllowed": accessibilityAllowed,
            "shortcutRegistered": shortcutRegistered,
            "correctionShortcutRegistered": correctionShortcutRegistered,
            "launchAtLogin": launchAtLogin,
            "loginNeedsApproval": loginNeedsApproval,
            "rememberedTerms": rememberedTerms,
            "settings": SettingsStore.publicSettings(from: stored),
            "vocabulary": personal.vocabulary,
            "snippets": personal.snippets,
            "recovered": recovered,
            "history": history,
            "download": download as Any? ?? NSNull(),
            "update": updateStatus,
            "version": AppPaths.version
        ]
    }

    func start() {
        hotKeys.onEvent = { [weak self] name, pressed, at in
            self?.handleHotkey(name: name, down: pressed, at: at)
        }
        modifierTrigger.onEvent = { [weak self] name, state, at in
            if state == "cancel" { self?.handleHotkeyCancel(name: name) }
            else { self?.handleHotkey(name: name, down: state == "down", at: at) }
        }
        NativeRecorder.shared.onLevel = { [weak self] level, sendIPC in
            NativeHUD.shared.pushLevel(level)
            if sendIPC {
                DispatchQueue.main.async { self?.acceptLevel(level) }
            }
        }
        NativeRecorder.shared.onPiece = { [weak self] path, bytes, index in
            DispatchQueue.main.async { self?.pieceFile(path, bytes: bytes, index: index) }
        }
        NativeRecorder.shared.onEnded = { [weak self] in
            DispatchQueue.main.async { self?.microphoneEnded() }
        }
        worker.onEvent = { [weak self] event in self?.handleWorkerEvent(event) }
        if ProcessInfo.processInfo.environment["DICTAIT_NO_WORKER"] != "1" {
            reloadModels()
        }
        if !skipHotkeys {
            installHelperObservers()
        } else {
            installAudioDeviceListener()
        }
        _ = registerShortcut()
        // Defer SMAppService XPC check, login-item setup, and recovery directory scan past the launch tick.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.session == nil { RecoveryStore.recoverInterrupted() }
            self.recovered = RecoveryStore.list()
            if ProcessInfo.processInfo.environment["DICTAIT_NO_WORKER"] == "1" {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let terms = NativeMemory.shared.getStats().terms
                    DispatchQueue.main.async {
                        self?.rememberedTerms = terms
                        self?.setPhase("ready", "\(self?.shortcutName ?? "") to start. Press again to finish.")
                    }
                }
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let ax = AXIsProcessTrusted()
                let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                let login = SMAppService.mainApp.status
                DispatchQueue.main.async {
                    guard let self else { return }
                    let dictate = self.shortcuts["dictate"] ?? ShortcutUtil.defaults["dictate"]!
                    let granted = ax && !self.accessibilityAllowed && dictate["kind"] as? String == "modifier"
                    self.microphoneAllowed = mic
                    self.accessibilityAllowed = ax
                    self.launchAtLogin = login == .enabled
                    self.loginNeedsApproval = login == .requiresApproval
                    if granted { _ = self.registerShortcut() }
                    if AppPaths.isPackaged && (self.stored["configuredLogin"] as? Bool) != true && !self.skipHotkeys {
                        self.setLaunchAtLogin(true)
                        if self.launchAtLogin || self.loginNeedsApproval {
                            self.stored["configuredLogin"] = true
                            SettingsStore.save(self.stored)
                        }
                    }
                    self.emitState()
                    self.writeDiagnostics()
                }
            }
        }
    }

    func emitState() {
        onStateChanged?(stateJSON())
    }

    func setPhase(_ next: String, _ msg: String) {
        if next != "recording" && escapeRegistered {
            escapeRegistered = false
            _ = registerShortcut()
        }
        phase = next
        message = msg
        if next == "ready" { worker.markIdle() }
        else if ["recording", "transcribing", "cleaning"].contains(next) { worker.markBusy() }
        writeDiagnostics()
        emitState()
        hud.update()
        onPhaseChanged?()
    }

    func setUpdate(_ patch: [String: Any]) {
        for (k, v) in patch { updateStatus[k] = v }
        emitState()
    }

    func setDestination(_ dest: [String: Any]?) {
        let p = live.destination
        if (p?["app"] as? String) == (dest?["app"] as? String) &&
           (p?["appName"] as? String) == (dest?["appName"] as? String) &&
           (p?["editable"] as? Bool) == (dest?["editable"] as? Bool) &&
           (p?["icon"] as? String) == (dest?["icon"] as? String) { return }
        live.destination = dest
        hud.onLiveChanged()
    }

    private func refreshPersonalIfChanged() {
        let m = PersonalStore.mtime()
        if m == personalMtime { return }
        personalMtime = m
        personal = PersonalStore.load()
    }

    private func scheduleArchiveRefresh() {
        archiveTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.archiveTimer = nil
            self?.onArchiveChanged?()
        }
        archiveTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    private func playCue(_ name: String) {
        if feedbackSounds { playNativeSound(name) }
    }

    private func writeDiagnostics() {
        diagTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.diagTimer = nil
            let payload: [String: Any] = [
                "accessibility_allowed": self.accessibilityAllowed, "backend": self.backend,
                "cleanup_ready": self.cleanupAvailable, "launch_at_login": self.launchAtLogin,
                "login_needs_approval": self.loginNeedsApproval, "memory_mode": self.memoryMode,
                "microphone_allowed": self.microphoneAllowed, "phase": self.phase,
                "remembered_terms": self.rememberedTerms, "shortcut_registered": self.shortcutRegistered,
                "correction_shortcut_registered": self.correctionShortcutRegistered,
                "microphone_test_active": self.micTestActive
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
                DispatchQueue.global(qos: .utility).async {
                    try? writeAtomicFile(AppPaths.statusFile, data: data)
                }
            }
        }
        diagTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: item)
    }

    // MARK: Shortcuts

    @discardableResult
    func registerShortcut() -> [String: Bool] {
        if capturingTimer != nil { return [:] }
        if skipHotkeys {
            shortcutRegistered = true
            correctionShortcutRegistered = true
            return [:]
        }
        let reg = registerShortcuts(ShortcutUtil.specs(shortcuts, includeEscape: escapeRegistered))
        applyHotkeyStatus(reg)
        return reg
    }

    private func applyHotkeyStatus(_ reg: [String: Bool]) {
        guard capturingTimer == nil else { return }
        let dictate = shortcuts["dictate"] ?? ShortcutUtil.defaults["dictate"]!
        let ok = reg["dictate"] == true
        let advice: String
        if !ok {
            if dictate["kind"] as? String == "modifier" {
                advice = "Dictait can’t watch \(shortcutName). Allow Dictait in Privacy & Security → Accessibility, then click Retry shortcut."
            } else if ShortcutUtil.same(dictate, ShortcutUtil.defaults["dictate"]!) {
                advice = "Control–Space is in use. Choose another shortcut in Settings, or in Keyboard → Keyboard Shortcuts → Input Sources, turn off that shortcut, then click Retry shortcut."
            } else {
                advice = "\(shortcutName) is in use by macOS or another app. Choose another shortcut in Settings."
            }
        } else { advice = "" }
        if !shortcutNotice.isEmpty && notice == shortcutNotice { notice = "" }
        if !advice.isEmpty { notice = advice }
        shortcutNotice = advice
        shortcutRegistered = ok
        correctionShortcutRegistered = reg["learnCorrection"] == true
        emitState()
        writeDiagnostics()
    }

    func setShortcut(action: String, value: Any?) -> [String: Any] {
        guard ShortcutUtil.actions.contains(action) else { return ["ok": false, "feedback": "Unknown shortcut."] }
        switch ShortcutUtil.check(value, allowModifierKey: action == "dictate") {
        case .failure(let err):
            return ["ok": false, "feedback": err.localizedDescription]
        case .success(let sc):
            var current = shortcuts
            let prev = current[action] ?? ShortcutUtil.defaults[action]!
            if let clash = ShortcutUtil.actions.first(where: { $0 != action && ShortcutUtil.same(current[$0] ?? [:], sc) }) {
                return ["ok": false, "feedback": "\(ShortcutUtil.name(sc)) is already set for “\(ShortcutUtil.actionNames[clash] ?? clash)”."]
            }
            capturingTimer?.cancel(); capturingTimer = nil
            current[action] = sc
            stored["shortcuts"] = current
            SettingsStore.save(stored)
            emitState()
            let reg = registerShortcut()
            if skipHotkeys || reg[action] == true {
                onSettingsChanged?(["shortcuts": current])
                return ["ok": true, "feedback": ""]
            }
            current[action] = prev
            stored["shortcuts"] = current
            SettingsStore.save(stored)
            emitState()
            _ = registerShortcut()
            let msg = sc["kind"] as? String == "modifier"
                ? "Dictait can’t watch \(ShortcutUtil.name(sc)) yet. Allow Dictait in Privacy & Security → Accessibility."
                : "\(ShortcutUtil.name(sc)) is already used by macOS or another app. Try a different one."
            return ["ok": false, "feedback": msg]
        }
    }

    func captureShortcut(_ active: Bool) {
        if active {
            capturingTimer?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.captureShortcut(false) }
            capturingTimer = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: item)
            if !skipHotkeys { _ = registerShortcuts([]) }
            return
        }
        guard capturingTimer != nil else { return }
        capturingTimer?.cancel(); capturingTimer = nil
        _ = registerShortcut()
    }

    private func handleHotkeyCancel(name: String) {
        guard name == "dictate" else { return }
        holdTimer?.cancel()
        let started = pressStarted
        pressedAt = 0; pressStarted = false
        live.holding = false; live.holdStartedAt = nil
        hud.onLiveChanged()
        if started && phase == "recording" { cancelRecording() }
    }

    private func handleHotkey(name: String, down: Bool, at rawAt: Double) {
        let at = rawAt > 1e12 ? rawAt : nowEpochMs()
        if name == "escape" { if down && phase == "recording" { cancelRecording() }; return }
        if name == "pasteLast" { if down { pasteLast() }; return }
        if name == "undoLast" { if down { undoLast(fromShortcut: true) }; return }
        if name == "retryLast" { if down { retryFromShortcut() }; return }
        if name == "learnCorrection" { if down { previewCorrection(fromShortcut: true) { _ in } }; return }
        guard name == "dictate" || name == "translate" else { return }
        if down {
            if pressedAt > 0 && !(phase == "ready" && at - pressedAt > 15_000) { return }
            pressedAt = at; pressStarted = false
            hud.update(requested: true)
            if phase == "recording" { stopRecording(); return }
            guard phase == "ready" else { return }
            // Wake hibernated dictait-speech in parallel with microphone startup.
            worker.ensureWarm()
            pressStarted = true
            toggleRecording(fromHotkey: true, translate: name == "translate")
            live.holdStartedAt = pressedAt
            hud.onLiveChanged()
            holdTimer?.cancel()
            let delay = max(0, (kAppHoldToTalkMs - (nowEpochMs() - pressedAt)) / 1000.0)
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.pressStarted, self.phase == "recording" else { return }
                self.recordingWasHold = true
                self.live.holding = true
                self.hud.onLiveChanged()
            }
            holdTimer = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            return
        }
        holdTimer?.cancel()
        let held = pressedAt > 0 && at - pressedAt >= kAppHoldToTalkMs
        if pressStarted && held { recordingWasHold = true }
        pressedAt = 0
        if pressStarted && held && phase == "recording" { stopRecording() }
        pressStarted = false
        live.holding = false; live.holdStartedAt = nil
        hud.onLiveChanged()
    }

    // MARK: Recording

    func reloadModels() {
        if ["recording", "transcribing", "cleaning", "requestingMicrophone"].contains(phase) { return }
        deliveryToken += 1
        watchdog?.cancel(); watchdog = nil
        setPhase("preparing", "Preparing local models. The first download can take a few minutes.")
        do {
            try worker.start(backend: backend, cleanup: cleanup, cleanupModel: cleanupModel)
        } catch {
            setPhase("failed", error.localizedDescription)
        }
    }

    func toggleRecording(fromHotkey: Bool = false, translate: Bool = false) {
        let now = nowEpochMs()
        if !fromHotkey && now - lastToggle < 250 { return }
        lastToggle = now
        if !fromHotkey { hud.update(requested: true) }
        if phase == "recording" { stopRecording(); return }
        guard phase == "ready" else { return }
        worker.ensureWarm()
        refreshPersonalIfChanged()
        notice = ""
        emitState()
        refreshPermissions()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            setPhase("requestingMicrophone", "Choose Allow in the prompt, then speak.")
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.microphoneAllowed = granted
                    self.emitState()
                    if granted { self.beginRecording(translate: translate) }
                    else { self.setPhase("ready", "Enable Dictait in System Settings → Privacy & Security → Microphone.") }
                }
            }
        case .authorized:
            beginRecording(translate: translate)
        default:
            setPhase("ready", "Enable Dictait in System Settings → Privacy & Security → Microphone.")
            requestMicrophone()
        }
    }

    private func chooseMicrophone() -> String? {
        let choice = (stored["microphone"] as? String) ?? "auto"
        let devices = enumerateInputDevices()
        if choice == "system" {
            if let cur = devices.first(where: { $0.isDefault }), cur.transport == "bluetooth", !bluetoothTipShown {
                bluetoothTipShown = true
                live.note = "\(cur.name) records in lower quality over Bluetooth"
                hud.onLiveChanged()
            }
            return nil
        }
        if choice != "auto" {
            return devices.contains(where: { $0.name == choice }) ? choice : nil
        }
        guard let cur = devices.first(where: { $0.isDefault }), cur.transport == "bluetooth" else { return nil }
        guard let better = devices.first(where: { $0.transport == "builtin" }) ?? devices.first(where: { $0.transport == "usb" }) else { return nil }
        live.note = "Using \(better.name) so \(cur.name) keeps full sound"
        hud.onLiveChanged()
        return better.name
    }

    func microphones() -> [[String: Any]] {
        enumerateInputDevices()
            .filter { $0.transport != "virtual" || $0.isDefault }
            .map { ["name": $0.name, "transport": $0.transport, "default": $0.isDefault] }
    }

    private func beginRecording(translate: Bool) {
        stopMicrophoneTest()
        learningGeneration += 1
        recordingToken += 1
        let token = recordingToken
        let startedAt = nowEpochMs()
        let sid = UUID().uuidString.lowercased()
        session = sid
        pieces = 0
        translating = translate
        discardAudio()
        audioID = sid
        audioStartedAt = startedAt
        pieceFailed = false
        target = nil
        practicing = false
        audibleFrames = 0
        recordingWasHold = false
        pendingStopAfterStart = false

        // Inspect focus & practice state in parallel (never blocks recording start or literal Parakeet stop).
        let group = DispatchGroup()
        targetGroup = group
        var fetchedTarget: [String: Any]?
        var fetchedPractice = false
        group.enter()
        axQueue.async {
            fetchedTarget = focus()
            group.leave()
        }
        group.enter()
        if let onOwnPractice {
            onOwnPractice { p in fetchedPractice = p; group.leave() }
        } else {
            group.leave()
        }
        group.notify(queue: .main) { [weak self] in
            guard let self, token == self.recordingToken else { return }
            self.practicing = fetchedPractice
            if let t = fetchedTarget {
                self.target = t
                let voiceEdits = (self.stored["voiceEdits"] as? Bool) ?? false
                let editing = self.capture.isEmpty && voiceEdits && !self.translating && (t["editable"] as? Bool) == true && (t["secure"] as? Bool) != true && !((t["selected"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                self.live.editing = editing
                self.live.appName = (t["appName"] as? String) ?? ""
                self.hud.onLiveChanged()
            }
        }

        live = LiveState(translating: translate)
        recordingStartedAt = startedAt
        escapeRegistered = true
        _ = registerShortcut()
        setPhase("recording", "\(finishName) to finish. Escape to cancel.")
        hud.onLiveChanged()
        playCue("Tink")
        holdMedia()

        let device = chooseMicrophone()
        let useStream = isLiteralParakeet && worker.nativeMode && !streamingDisabled
        streamingActive = useStream
        if useStream {
            worker.send(["command": "stream_begin", "id": sid])
            NativeRecorder.shared.onStreamPCM = { [weak self] streamSid, pcm in
                let b64 = AppCoordinator.encodeF32Base64(pcm)
                guard !b64.isEmpty else { return }
                DispatchQueue.main.async {
                    guard let self, self.streamingActive, self.session == streamSid else { return }
                    self.worker.send(["command": "stream_feed", "id": streamSid, "pcm_b64": b64])
                }
            }
        } else {
            NativeRecorder.shared.onStreamPCM = nil
        }
        recorderStarting = true
        NativeRecorder.shared.start(device: device, monitor: false, session: sid, pendingDir: AppPaths.pending) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.recorderStarting = false
                if token != self.recordingToken || self.phase != "recording" {
                    if self.pendingStopAfterStart {
                        self.pendingStopAfterStart = false
                        self.finishStopRecording()
                    }
                    return
                }
                switch result {
                case .success(let name):
                    let clean = name.isEmpty ? "macOS default microphone" : String(name.prefix(200))
                    self.microphoneName = clean
                    self.live.microphone = clean
                    self.emitState()
                    self.hud.onLiveChanged()
                    if self.pendingStopAfterStart {
                        self.pendingStopAfterStart = false
                        self.finishStopRecording()
                        return
                    }
                    self.ticker?.invalidate()
                    let t = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                        guard let self, token == self.recordingToken, self.phase == "recording" else { return }
                        if nowEpochMs() - startedAt >= 6000 && self.audibleFrames < 3 && !self.live.micQuiet {
                            self.live.micQuiet = true
                            self.hud.onLiveChanged()
                        }
                        if nowEpochMs() - startedAt >= kMaxDictationSeconds * 1000 {
                            self.stopRecording()
                        }
                    }
                    RunLoop.main.add(t, forMode: .common)
                    self.ticker = t
                case .failure(let err):
                    self.pendingStopAfterStart = false
                    self.endRecordingSession()
                    self.discardSession()
                    self.setPhase("ready", err.localizedDescription)
                    NSSound.beep()
                }
            }
        }
    }

    func acceptLevel(_ level: Float) {
        let v = max(0, min(1, level))
        if phase == "recording" && v >= 0.15 {
            audibleFrames += 1
            if audibleFrames >= 3 && live.micQuiet {
                live.micQuiet = false
                hud.onLiveChanged()
            }
        }
        onLevelChanged?(v)
    }

    func startMicrophoneTest(completion: @escaping ([String: Any]) -> Void) {
        guard phase == "ready", !micTestActive else {
            completion(["ok": false, "feedback": "Finish your current dictation before testing the microphone."])
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            requestMicrophone()
            completion(["ok": false, "feedback": "Allow microphone access, then try the mic test again."])
            return
        }
        micTestToken += 1
        let token = micTestToken
        micTestActive = true
        emitState()
        writeDiagnostics()
        let device = chooseMicrophone()
        NativeRecorder.shared.start(device: device, monitor: true, session: "mic", pendingDir: AppPaths.pending) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                guard token == self.micTestToken else {
                    completion(["ok": false, "feedback": "Microphone test stopped."])
                    return
                }
                switch result {
                case .success(let name):
                    self.microphoneName = name
                    self.emitState()
                    let item = DispatchWorkItem { [weak self] in self?.stopMicrophoneTest() }
                    self.micTestTimer = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: item)
                    completion(["ok": true, "feedback": "Speak to check the level. The test stops after 15 seconds."])
                case .failure(let err):
                    self.stopMicrophoneTest()
                    completion(["ok": false, "feedback": err.localizedDescription])
                }
            }
        }
    }

    func stopMicrophoneTest() {
        guard micTestActive else { return }
        micTestToken += 1
        micTestTimer?.cancel(); micTestTimer = nil
        NativeRecorder.shared.cancel()
        micTestActive = false
        emitState()
        writeDiagnostics()
        onLevelChanged?(0)
    }

    private func endRecordingSession() {
        releaseMedia()
        ticker?.invalidate(); ticker = nil
        holdTimer?.cancel(); holdTimer = nil
        recordingStartedAt = nil
        pressStarted = false
        live.holding = false; live.holdStartedAt = nil; live.micQuiet = false
        hud.onLiveChanged()
        onLevelChanged?(0)
    }

    func cancelRecording() {
        guard phase == "recording" else { return }
        recordingToken += 1
        pendingStopAfterStart = false
        endRecordingSession()
        NativeRecorder.shared.cancel()
        discardSession()
        discardAudio()
        setPhase("ready", "Recording cancelled. \(shortcutName) to try again.")
    }

    private func holdMedia() {
        let mode = whileRecording
        guard mode != "keep", !mediaHoldActive else { return }
        mediaHoldActive = true
        mediaQueue.async { [weak self] in
            let reply = Media.handle(["action": mode == "duck" ? "duck" : "pause"])
            DispatchQueue.main.async {
                guard let self else { return }
                if let hold = reply["hold"] as? [String: Any] { self.mediaHeld = hold }
            }
        }
    }

    private func releaseMedia() {
        guard mediaHoldActive else { return }
        mediaHoldActive = false
        let hold = mediaHeld
        mediaHeld = nil
        mediaQueue.async {
            if let hold { _ = Media.handle(hold) }
            else { Media.releaseActiveHold() }
        }
    }

    private func discardSession() {
        if let sid = session, (pieces > 0 || streamingActive) {
            worker.send(["command": "discard", "id": sid])
        }
        session = nil
        pieces = 0
        streamingActive = false
        NativeRecorder.shared.onStreamPCM = nil
    }

    func pieceFile(_ file: String, bytes: Int, index: Int) {
        guard let sid = session, bytes > 44 else { return }
        audioFiles.append(file)
        audioBytes += bytes
        if !streamingActive {
            var req = requestOptions()
            req["command"] = "chunk"; req["id"] = sid; req["index"] = index; req["path"] = file
            worker.send(req)
        }
        pieces += 1
    }

    private func requestOptions() -> [String: Any] {
        let mem = (practicing || !capture.isEmpty) ? "off" : memoryMode
        if isLiteralParakeet {
            return ["language": "en", "cleanup": false, "task": "transcribe", "memory": mem, "smart_formatting": false, "previous_output": ""]
        }
        let bundle = (target?["app"] as? String) ?? ""
        let win = (target?["window"] as? String) ?? ""
        let url = (target?["url"] as? String) ?? ""
        let appTones = (stored["appTones"] as? Bool) ?? true
        let kind = appTones && !bundle.isEmpty ? classifyAppKind(bundle: bundle, title: win, url: url) : ""
        let tones = (stored["tones"] as? [String: String]) ?? [:]
        let tone = kind.isEmpty ? "" : (tones[kind] ?? "")
        let ws = String(((stored["writingStyle"] as? String) ?? "").prefix(300))
        let style = [ws, tone.isEmpty ? "" : "In \((target?["appName"] as? String) ?? ""): \(tone)"].filter { !$0.isEmpty }.joined(separator: "\n")
        let last = (lastPasted != nil && nowEpochMs() - lastPasted!.at < kFollowUpMs) ? lastPasted!.text : ""
        let useContext = capture.isEmpty && ((stored["useContext"] as? Bool) ?? true)
        let learnCorrections = (stored["learnCorrections"] as? Bool) ?? true
        let vocab = personal.vocabulary.map { ["word": $0["word"] ?? "", "alias": $0["alias"] ?? ""] }
        let snips = personal.snippets.map { ["trigger": $0["trigger"] ?? "", "content": $0["content"] ?? ""] }
        let ex = learnCorrections ? personal.examples.map { ["original": $0["original"] ?? "", "corrected": $0["corrected"] ?? ""] } : []
        let before = (useContext && (target?["editable"] as? Bool) == true && (target?["secure"] as? Bool) != true) ? String(((target?["before"] as? String) ?? "").suffix(500)) : ""
        let sel = (live.editing && target != nil) ? String(((target?["selected"] as? String) ?? "").prefix(6000)) : ""
        return [
            "language": (stored["language"] as? String) ?? "en",
            "cleanup": cleanup && cleanupAvailable,
            "cleanup_level": cleanupLevel,
            "vocabulary": vocab,
            "context_terms": useContext ? extractContextTerms(from: target) : [],
            "snippets": snips,
            "task": translating ? "translate" : "transcribe",
            "memory": mem,
            "smart_formatting": smartFormatting,
            "writing_style": style,
            "examples": ex,
            "context": before,
            "selection": sel,
            "app_kind": kind,
            "previous_output": practicing || !capture.isEmpty ? "" : String(last.prefix(6000))
        ]
    }

    private func microphoneEnded() {
        if micTestActive {
            stopMicrophoneTest()
            notice = "The microphone disconnected. Choose another input and test again."
            emitState()
            return
        }
        guard phase == "recording" else { return }
        cancelRecording()
        notice = "The microphone disconnected. Check your input device and try again."
        emitState()
    }

    func stopRecording() {
        guard phase == "recording" else { return }
        endRecordingSession()
        setPhase("transcribing", live.editing ? "Understanding your instruction…"
            : translating ? "Translating to English on this Mac…" : "Turning speech into text on this Mac…")
        if recorderStarting {
            pendingStopAfterStart = true
            return
        }
        finishStopRecording()
    }

    private func finishStopRecording() {
        let proceed: () -> Void = { [weak self] in
            guard let self else { return }
            self.recordingToken += 1
            NativeRecorder.shared.stopWithTail { [weak self] path, bytes, _, tail in
                let tailB64 = tail.isEmpty ? "" : AppCoordinator.encodeF32Base64(tail)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.playCue("Pop")
                    let id = self.session ?? UUID().uuidString.lowercased()
                    let pieceCount = self.pieces
                    let wasStreaming = self.streamingActive
                    self.session = nil; self.pieces = 0; self.streamingActive = false
                    NativeRecorder.shared.onStreamPCM = nil
                    if let path {
                        if bytes <= 44 && pieceCount == 0 && tailB64.isEmpty {
                            self.audioFiles.append(path)
                            self.discardAudio()
                            if wasStreaming { self.worker.send(["command": "discard", "id": id]) }
                            self.setPhase("ready", "No audio recorded. Try again.")
                            return
                        }
                        self.audioFiles.append(path)
                        self.audioBytes += bytes
                        if wasStreaming {
                            var req: [String: Any] = ["command": "stream_finish", "id": id]
                            if !tailB64.isEmpty { req["pcm_b64"] = tailB64 }
                            self.sendRequest(id: id, requests: [req])
                        } else {
                            var req = self.requestOptions()
                            req["command"] = "transcribe"; req["id"] = id; req["path"] = path
                            self.sendRequest(id: id, requests: [req])
                        }
                    } else if wasStreaming && (pieceCount > 0 || !tailB64.isEmpty) {
                        var req: [String: Any] = ["command": "stream_finish", "id": id]
                        if !tailB64.isEmpty { req["pcm_b64"] = tailB64 }
                        self.sendRequest(id: id, requests: [req])
                    } else if pieceCount > 0 {
                        // Write empty 44-byte WAV to finalize chunked session.
                        AppPaths.ensureDir(AppPaths.pending)
                        let emptyPath = (AppPaths.pending as NSString).appendingPathComponent("\(id)-final.wav")
                        let hdr = Data([0x52,0x49,0x46,0x46,36,0,0,0,0x57,0x41,0x56,0x45,0x66,0x6d,0x74,0x20,16,0,0,0,1,0,1,0,0x80,0x3e,0,0,0x00,0x7d,0,0,2,0,16,0,0x64,0x61,0x74,0x61,0,0,0,0])
                        try? hdr.write(to: URL(fileURLWithPath: emptyPath))
                        self.audioFiles.append(emptyPath)
                        self.audioBytes += 44
                        var req = self.requestOptions()
                        req["command"] = "transcribe"; req["id"] = id; req["path"] = emptyPath
                        self.sendRequest(id: id, requests: [req])
                    } else {
                        self.discardAudio()
                        if wasStreaming { self.worker.send(["command": "discard", "id": id]) }
                        self.setPhase("ready", "No audio recorded. Try again.")
                    }
                }
            }
        }
        if !isLiteralParakeet || !studio.projects.isEmpty, let g = targetGroup {
            g.notify(queue: .main, execute: proceed)
        } else if !practicing, let onOwnPractice {
            onOwnPractice { [weak self] p in self?.practicing = p; proceed() }
        } else {
            proceed()
        }
    }

    private func sendRequest(id: String, requests: [[String: Any]]) {
        requestID = id
        let project = studio.rules(target)
        for var request in requests {
            // Apply personal spellings once, after all audio pieces have been joined.
            if request["command"] as? String != "chunk", request["vocabulary"] == nil, !personal.vocabulary.isEmpty {
                request["vocabulary"] = personal.vocabulary.map { ["word": $0["word"] ?? "", "alias": $0["alias"] ?? ""] }
            }
            if request["command"] as? String != "chunk", request["snippets"] == nil, !personal.snippets.isEmpty {
                request["snippets"] = personal.snippets.map { ["trigger": $0["trigger"] ?? "", "content": $0["content"] ?? ""] }
            }
            if request["command"] as? String != "chunk" {
                if !project.isEmpty {
                    request["vocabulary"] = project + (request["vocabulary"] as? [[String: Any]] ?? [])
                }
                request["phonetic"] = studio.phonetic
                if !capture.isEmpty { request["memory"] = "off" }
            }
            worker.send(request)
        }
        watchdog?.cancel()
        let timeout = 180.0 + Double(max(0, requests.count - 1)) * 10.0
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.requestID == id else { return }
            self.worker.stop()
            self.failRequest("Transcription took too long")
        }
        watchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: item)
    }

    private func failRequest(_ msg: String) {
        deliveryToken += 1
        watchdog?.cancel(); watchdog = nil
        requestID = nil
        let kept = keepAudio(reason: msg)
        let retry = ShortcutUtil.keys(shortcuts["retryLast"] ?? ShortcutUtil.defaults["retryLast"]!).joined()
        setPhase("failed", kept ? "\(msg). The recording is saved; \(retry) retries it." : msg)
        NSSound.beep()
    }

    private func keepAudio(reason: String) -> Bool {
        let retried = retrying; retrying = nil
        let files = audioFiles; audioFiles = []
        let kept: [String: Any]?
        if let retried {
            kept = RecoveryStore.keepRecording(id: retried, files: [], at: audioStartedAt, seconds: 0, reason: reason, translate: translating)
        } else if !files.isEmpty, let aid = audioID {
            kept = RecoveryStore.keepRecording(id: aid, files: files, at: audioStartedAt, seconds: RecoveryStore.audioSeconds(bytes: audioBytes, files: files.count), reason: reason, translate: translating)
        } else { kept = nil }
        if kept == nil { RecoveryStore.removeFiles(files) }
        audioBytes = 0
        recovered = RecoveryStore.list()
        emitState()
        return kept != nil
    }

    private func handleWorkerEvent(_ event: [String: Any]) {
        switch event["event"] as? String ?? "" {
        case "status":
            if let m = event["message"] as? String { message = m; emitState() }
        case "download":
            if let done = event["done"] as? NSNumber, let total = event["total"] as? NSNumber {
                download = ["model": (event["model"] as? String) ?? "models", "done": done.int64Value, "total": total.int64Value]
                emitState()
            }
        case "ready":
            cleanupAvailable = (event["cleanup"] as? Bool) ?? false
            if let w = event["warning"] as? String { notice = w }
            download = nil
            if let mem = event["memory"] as? [String: Any], let t = mem["terms"] as? NSNumber {
                rememberedTerms = t.intValue
            } else if (event["native"] as? Bool) == true {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let stats = NativeMemory.shared.getStats()
                    DispatchQueue.main.async { self?.rememberedTerms = stats.terms; self?.emitState() }
                }
            }
            setPhase("ready", "\(shortcutName) to start. Press again to finish.")
            if let q = queuedRetry { queuedRetry = nil; _ = retryRecording(id: q) }
        case "partial":
            let id = event["id"] as? String
            if (id == session || id == requestID), let t = event["text"] as? String {
                live.live = t
                hud.onLiveChanged()
            }
        case "transcribed":
            guard (event["id"] as? String) == requestID else { return }
            if let raw = event["raw"] as? String, !raw.isEmpty {
                live.live = String(raw.suffix(400))
                hud.onLiveChanged()
            }
            if cleanup && cleanupAvailable, let raw = event["raw"] as? String, !raw.isEmpty {
                setPhase("cleaning", live.editing ? "Rewriting your selection…" : translating ? "Translating to English…" : "Organizing your words…")
            }
        case "result":
            guard (event["id"] as? String) == requestID else { return }
            watchdog?.cancel(); watchdog = nil
            requestID = nil
            let recognized = (event["text"] as? String) ?? ""
            let text = studio.developer && event["mode"] as? String == "dictation" && recognized == event["raw"] as? String
                ? Studio.developerText(recognized) : recognized
            let raw = (event["raw"] as? String) ?? ""
            let mode = (event["mode"] as? String) ?? ""
            let warning = (event["warning"] as? String) ?? ""
            let cleanupAudio = {
                if self.pieceFailed && !text.isEmpty { _ = self.keepAudio(reason: "Part of this dictation could not be transcribed") }
                else { self.finishAudio() }
            }
            if mode == "followup" { cleanupAudio(); followUp(text: text, warning: warning); return }
            if mode == "undo" { cleanupAudio(); undoLast(); return }
            if text.isEmpty {
                cleanupAudio()
                setPhase("ready", mode == "edit" ? "Selection unchanged. \(warning)".trimmingCharacters(in: .whitespaces)
                    : "No speech detected. Move closer to the microphone and try again.")
                return
            }
            if !capture.isEmpty && !practicing {
                let error = studioAction(capture, studio.appending(text, to: capture))
                guard error.isEmpty else { failRequest(error); return }
                cleanupAudio()
                transcript = text
                rawTranscript = raw
                setPhase("ready", "Added to Studio · " + capture)
                return
            }
            deliveryToken += 1
            let delivery = deliveryToken
            let followed = (event["instructions"] as? NSNumber)?.intValue ?? 0
            let detected = (event["language"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? detectedLanguage
            let totalSec = ((event["total_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000.0
            let sttSec = ((event["stt_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000.0
            let persistMemory = (event["persist_memory"] as? Bool) == true
            // Start pasting BEFORE deleting temp WAV files or writing SQLite.
            deliverText(text) { [weak self] outcome in
                guard let self, delivery == self.deliveryToken, self.phase != "failed" else { return }
                if self.autoPaste && !self.accessibilityAllowed {
                    self.notice = "Enable Dictait in Privacy & Security → Accessibility to paste automatically. Your text is on the clipboard."
                }
                if outcome == "pasted", mode == "dictation", !self.practicing { self.observeEdit(text) }
                let done = mode == "edit" ? "Replaced." : followed > 0 ? "Pasted, following your instruction\(followed > 1 ? "s" : "")." : "Pasted."
                let msg = outcome == "pasted" ? "\(done) \(self.shortcutName) to dictate again."
                    : outcome == "no-target" ? "Copied. No text box is focused, so press Command–V where you want it."
                    : "Copied. Press Command–V to paste."
                self.setPhase("ready", msg)
                if !persistMemory { self.scheduleArchiveRefresh() }
            }
            cleanupAudio()
            if detected != (stored["detectedLanguage"] as? String) {
                stored["detectedLanguage"] = detected
                SettingsStore.save(stored)
            }
            transcript = text; rawTranscript = raw; detectedLanguage = detected
            timing = String(format: "%.2f s total · %.2f s transcription", totalSec, sttSec)
            notice = warning
            prependHistory(text: text, raw: raw)
            if practicing {
                let lesson = mode == "edit" ? "edit" : recordingWasHold ? "hold" : "tap"
                if !practiceCompleted.contains(lesson) { practiceCompleted.append(lesson) }
            } else if persistMemory && memoryMode != "off" {
                let memMode = memoryMode
                let lang = detected.isEmpty ? "en" : detected
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let count = NativeMemory.shared.saveDictation(text: text, language: lang, mode: memMode)
                    DispatchQueue.main.async {
                        if let count { self?.rememberedTerms = count; self?.emitState() }
                        self?.scheduleArchiveRefresh()
                    }
                }
            }
            emitState()
        case "error":
            if let eid = event["id"] as? String, eid != requestID { return }
            let msg = (event["message"] as? String) ?? "Something went wrong. Click Retry."
            if phase == "recording" {
                recordingToken += 1; endRecordingSession(); NativeRecorder.shared.cancel(); discardSession()
                failRequest(msg)
            } else if requestID != nil {
                failRequest(msg)
            } else {
                deliveryToken += 1; watchdog?.cancel(); watchdog = nil
                setPhase("failed", msg)
                NSSound.beep()
            }
        case "memory":
            if let t = event["terms"] as? NSNumber { rememberedTerms = t.intValue; emitState() }
            writeDiagnostics()
            scheduleArchiveRefresh()
        case "chunk":
            let id = event["id"] as? String
            if id != session && id != requestID { return }
            if let err = event["error"] as? String {
                pieceFailed = true
                notice = "Part of a dictation could not be transcribed: \(err)"
                emitState()
            }
        case "memory_warning":
            notice = (event["message"] as? String) ?? "Could not update local memory."
            emitState()
        default:
            break
        }
    }

    private func prependHistory(text: String, raw: String = "") {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var entry: [String: Any] = ["text": text, "at": nowEpochMs(), "app": (target?["appName"] as? String) ?? ""]
        if !raw.isEmpty && raw.trimmingCharacters(in: .whitespacesAndNewlines) != text.trimmingCharacters(in: .whitespacesAndNewlines) {
            entry["raw"] = raw
        }
        history.insert(entry, at: 0)
        if history.count > 10 { history = Array(history.prefix(10)) }
    }

    func copyText(_ text: String) {
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func deliverText(_ text: String, explicit: Bool = false, completion: @escaping (String) -> Void) {
        lastPasted = nil
        live.deliveredTo = nil
        hud.onLiveChanged()
        if !autoPaste && !explicit { copyText(text); completion("copied"); return }
        let trusted = AXIsProcessTrusted()
        if trusted != accessibilityAllowed { accessibilityAllowed = trusted; emitState() }
        if !trusted { copyText(text); completion("copied"); return }
        let runDeliver: () -> Void = { [weak self] in
            axQueue.async { [weak self] in
                let reply = deliver(text)
                let outcome = (reply["outcome"] as? String) ?? "failed"
                let dest = reply["destination"] as? [String: Any]
                DispatchQueue.main.async {
                    guard let self else { completion("copied"); return }
                    if outcome == "pasted" {
                        self.lastPasted = (text, nowEpochMs())
                        self.live.deliveredTo = dest
                        self.hud.onLiveChanged()
                        completion("pasted")
                    } else {
                        self.copyText(text)
                        completion(outcome == "no-target" ? "no-target" : "copied")
                    }
                }
            }
        }
        if let onOwnFocus {
            onOwnFocus { [weak self] own in
                if own == false { self?.copyText(text); completion("no-target") }
                else { runDeliver() }
            }
        } else {
            runDeliver()
        }
    }

    private func followUp(text: String, warning: String) {
        deliveryToken += 1
        let delivery = deliveryToken
        live.deliveredTo = nil
        guard !text.isEmpty, let last = lastPasted else {
            setPhase("ready", warning.isEmpty ? "Nothing recent to apply that to. Dictate the text and the instruction together." : warning)
            return
        }
        transcript = text; notice = ""; prependHistory(text: text); emitState()
        guard autoPaste && AXIsProcessTrusted() else {
            copyText(text); setPhase("ready", "Copied the new version. Press Command–V where you want it."); scheduleArchiveRefresh(); return
        }
        axQueue.async { [weak self] in
            let reply = replaceLast(expected: last.text, replacement: text)
            let outcome = (reply["outcome"] as? String) ?? "failed"
            let dest = reply["destination"] as? [String: Any]
            DispatchQueue.main.async {
                guard let self, delivery == self.deliveryToken, self.phase != "failed" else { return }
                if outcome == "replaced" {
                    self.lastPasted = (text, nowEpochMs()); self.live.deliveredTo = dest
                    self.setPhase("ready", "Updated your last dictation. \(self.shortcutName) to dictate again.")
                } else if outcome == "gone" {
                    self.deliverText(text) { d in
                        guard delivery == self.deliveryToken else { return }
                        self.setPhase("ready", d == "pasted" ? "Pasted at your current cursor. \(self.shortcutName) to dictate again." : "Copied the new version. Press Command–V where you want it.")
                    }
                } else {
                    self.copyText(text)
                    self.setPhase("ready", outcome == "changed" ? "That text has changed since, so the new version is on the clipboard. Press Command–V to use it." : "Copied the new version. Press Command–V where you want it.")
                }
                self.scheduleArchiveRefresh()
            }
        }
    }

    func pasteLast(index: Int = 0) {
        guard phase == "ready", index >= 0, index < history.count, let text = history[index]["text"] as? String else {
            NSSound.beep(); return
        }
        deliverText(text, explicit: true) { [weak self] outcome in
            guard let self else { return }
            if outcome != "pasted" { self.notice = "Copied your dictation. Press Command–V where you want it." }
            self.setPhase("ready", outcome == "pasted" ? "Pasted. Your last dictation is at your current cursor." : "Copied. Focus a text box, then press Command–V.")
            self.hud.update(requested: true)
        }
    }

    func useRawLast() {
        guard phase == "ready" else { return }
        let raw = ((history.first?["raw"] as? String) ?? rawTranscript).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { NSSound.beep(); return }
        if let last = lastPasted, autoPaste && AXIsProcessTrusted() {
            let leading = String(last.text.prefix(while: { $0.isWhitespace }))
            let replacement = leading + raw
            axQueue.async { [weak self] in
                let reply = replaceLast(expected: last.text, replacement: replacement)
                DispatchQueue.main.async {
                    guard let self else { return }
                    if (reply["outcome"] as? String) == "replaced" {
                        self.lastPasted = (replacement, nowEpochMs())
                        self.transcript = replacement
                        self.setPhase("ready", "Replaced with your original uncleaned words.")
                        self.hud.update(requested: true)
                    } else {
                        self.deliverText(raw, explicit: true) { o in
                            self.setPhase("ready", o == "pasted" ? "Pasted your original uncleaned words." : "Copied your original uncleaned words. Press Command–V to paste.")
                            self.hud.update(requested: true)
                        }
                    }
                }
            }
            return
        }
        deliverText(raw, explicit: true) { [weak self] o in
            self?.setPhase("ready", o == "pasted" ? "Pasted your original uncleaned words." : "Copied your original uncleaned words. Press Command–V to paste.")
            self?.hud.update(requested: true)
        }
    }

    func undoLast(fromShortcut: Bool = false) {
        if fromShortcut && phase != "ready" { NSSound.beep(); return }
        deliveryToken += 1
        let delivery = deliveryToken
        live.deliveredTo = nil
        guard let last = lastPasted else {
            setPhase("ready", "Nothing to undo. Dictait can remove only the text it just pasted.")
            if fromShortcut { hud.update(requested: true) }
            return
        }
        guard AXIsProcessTrusted() else {
            setPhase("ready", "Nothing to undo without Accessibility permission. Allow Dictait in Privacy & Security → Accessibility.")
            if fromShortcut { hud.update(requested: true) }
            return
        }
        axQueue.async { [weak self] in
            let reply = replaceLast(expected: last.text, replacement: "")
            let outcome = (reply["outcome"] as? String) ?? "failed"
            DispatchQueue.main.async {
                guard let self, delivery == self.deliveryToken, self.phase != "failed" else { return }
                if outcome == "replaced" { self.lastPasted = nil }
                let msg = outcome == "replaced" ? "Removed your last dictation."
                    : outcome == "changed" ? "Your last dictation was edited since, so Dictait left it as it is."
                    : outcome == "gone" ? "Your last dictation isn’t in the focused text box. Click back into it and try again."
                    : "Couldn’t remove your last dictation. Press ⌘Z in that app instead."
                self.setPhase("ready", msg)
                if fromShortcut { self.hud.update(requested: true) }
            }
        }
    }

    // MARK: Recovery

    func retryRecording(id: String? = nil) -> [String: Any] {
        let rec = id != nil ? recovered.first(where: { ($0["id"] as? String) == id }) : recovered.first
        guard let rec, let rid = rec["id"] as? String else { return ["ok": false, "feedback": "There’s no failed dictation to retry."] }
        if phase == "failed" {
            queuedRetry = rid
            reloadModels()
            return ["ok": true, "feedback": "Reloading the speech engine, then retrying."]
        }
        if phase == "preparing" { return ["ok": false, "feedback": "The speech engine is still loading. Try again in a moment."] }
        if phase != "ready" { return ["ok": false, "feedback": "Finish the current dictation first, then retry."] }
        let files = RecoveryStore.recordingFiles(rid)
        guard !files.isEmpty else {
            RecoveryStore.delete(rid); recovered = RecoveryStore.list(); emitState()
            return ["ok": false, "feedback": "That recording is no longer on this Mac."]
        }
        stopMicrophoneTest()
        worker.ensureWarm()
        let reqID = UUID().uuidString.lowercased()
        let isTrans = (rec["translate"] as? Bool) ?? false
        retrying = rid; translating = isTrans; audioStartedAt = (rec["at"] as? Double) ?? nowEpochMs()
        pieceFailed = false; practicing = false; recordingWasHold = false
        personal = PersonalStore.load(); notice = ""; emitState()
        axQueue.async { [weak self] in
            let tgt = focus()
            DispatchQueue.main.async {
                guard let self else { return }
                self.target = tgt
                self.live = LiveState(translating: isTrans, appName: (tgt["appName"] as? String) ?? "")
                self.setPhase("transcribing", isTrans ? "Translating your saved recording…" : "Transcribing your saved recording…")
                let opts = self.requestOptions()
                var reqs: [[String: Any]] = []
                for (i, path) in files.dropLast().enumerated() {
                    var r = opts; r["command"] = "chunk"; r["id"] = reqID; r["index"] = i; r["path"] = path
                    reqs.append(r)
                }
                var fin = opts; fin["command"] = "transcribe"; fin["id"] = reqID; fin["path"] = files.last!
                reqs.append(fin)
                self.sendRequest(id: reqID, requests: reqs)
            }
        }
        return ["ok": true, "feedback": "Retrying your saved recording."]
    }

    func retryFromShortcut() {
        let res = retryRecording()
        if (res["ok"] as? Bool) != true {
            hud.notify(title: "Nothing to retry", detail: (res["feedback"] as? String) ?? "")
            NSSound.beep()
        }
    }

    func removeRecording(id: String) -> [String: Any] {
        if id == retrying { return ["ok": false, "feedback": "That recording is being transcribed again."] }
        RecoveryStore.delete(id)
        recovered = RecoveryStore.list(); emitState()
        return ["ok": true, "feedback": "Recording deleted."]
    }

    // MARK: Snippets & Vocabulary

    func saveSnippet(rawTrigger: String, rawContent: String, replaceId: String?) -> [String: Any] {
        let trigger = rawTrigger.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let content = rawContent.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        if !trigger.contains(where: { $0.isLetter || $0.isNumber }) { return ["ok": false, "feedback": "Type the words you’ll say."] }
        if trigger.count > kTriggerChars { return ["ok": false, "feedback": "Keep what you say under \(kTriggerChars) characters."] }
        if trigger.range(of: "^hey\\b", options: [.regularExpression, .caseInsensitive]) != nil {
            return ["ok": false, "feedback": "Start with a word other than “hey”, which Dictait keeps for instructions."]
        }
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ["ok": false, "feedback": "Type the text Dictait should paste."] }
        if content.count > kSnippetChars { return ["ok": false, "feedback": "Keep a snippet under 2,000 characters."] }
        var p = PersonalStore.load()
        let key = PersonalStore.triggerKey(trigger)
        let targetIdx = replaceId.flatMap { rid in p.snippets.firstIndex(where: { ($0["id"] as? String) == rid }) }
        let dupIdx = p.snippets.enumerated().first(where: { $0.offset != targetIdx && PersonalStore.triggerKey(($0.element["trigger"] as? String) ?? "") == key })?.offset
        if let idx = targetIdx ?? dupIdx {
            p.snippets[idx]["trigger"] = trigger
            p.snippets[idx]["content"] = content
            if let ti = targetIdx, let di = dupIdx, ti != di { p.snippets.remove(at: di) }
            return savePersonalSnippets(p, "Updated “\(trigger)”.")
        }
        if p.snippets.count >= kSnippetLimit { return ["ok": false, "feedback": "Dictait keeps up to \(kSnippetLimit) snippets."] }
        p.snippets.append(["id": PersonalStore.newID(), "trigger": trigger, "content": content])
        return savePersonalSnippets(p, "Added “\(trigger)”. Say it in your next dictation.")
    }

    func removeSnippet(id: String) -> [String: Any] {
        var p = PersonalStore.load()
        let label = p.snippets.first(where: { ($0["id"] as? String) == id })?["trigger"] as? String
        p.snippets.removeAll { ($0["id"] as? String) == id }
        return savePersonalSnippets(p, label != nil ? "Removed “\(label!)”." : "Snippet removed.")
    }

    func restoreSnippet(entry: [String: Any], index: Int) -> [String: Any] {
        var p = PersonalStore.load()
        let id = (entry["id"] as? String) ?? ""
        let trigger = (entry["trigger"] as? String) ?? ""
        let content = (entry["content"] as? String) ?? ""
        if p.snippets.contains(where: { ($0["id"] as? String) == id }) { return ["ok": true, "feedback": ""] }
        if p.snippets.count >= kSnippetLimit { return ["ok": false, "feedback": "Dictait keeps up to \(kSnippetLimit) snippets."] }
        if trigger.trimmingCharacters(in: .whitespaces).isEmpty || content.trimmingCharacters(in: .whitespaces).isEmpty || trigger.count > kTriggerChars || content.count > kSnippetChars {
            return ["ok": false, "feedback": "That snippet can’t be restored."]
        }
        let pos = max(0, min(index, p.snippets.count))
        p.snippets.insert(["id": id.isEmpty ? PersonalStore.newID() : id, "trigger": trigger, "content": content], at: pos)
        return savePersonalSnippets(p, "Restored “\(trigger)”.")
    }

    private func savePersonalSnippets(_ p: Personalization, _ feedback: String) -> [String: Any] {
        do { try PersonalStore.save(p); personal = p; personalMtime = PersonalStore.mtime(); emitState(); return ["ok": true, "feedback": feedback] }
        catch { return ["ok": false, "feedback": "Could not save your snippets: \(error.localizedDescription)"] }
    }

    func addWord(rawWord: String, rawAlias: String, replaceId: String?) -> [String: Any] {
        let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        if word.isEmpty { return ["ok": false, "feedback": "Type the word the way you want it spelled."] }
        if word.count > 100 || alias.count > 100 { return ["ok": false, "feedback": "Keep each term under 100 characters."] }
        var p = PersonalStore.load()
        let targetIdx = replaceId.flatMap { rid in p.vocabulary.firstIndex(where: { ($0["id"] as? String) == rid }) }
        let dupIdx = p.vocabulary.enumerated().first(where: { $0.offset != targetIdx && (($0.element["word"] as? String) ?? "").compare(word, options: [.caseInsensitive]) == .orderedSame })?.offset
        if let idx = targetIdx ?? dupIdx {
            p.vocabulary[idx]["word"] = word; p.vocabulary[idx]["alias"] = alias
            if let ti = targetIdx, let di = dupIdx, ti != di { p.vocabulary.remove(at: di) }
            return savePersonalWords(p, "Updated “\(word)”.")
        }
        if p.vocabulary.count >= 200 { return ["ok": false, "feedback": "Your vocabulary supports 200 personal terms."] }
        p.vocabulary.append(["id": PersonalStore.newID(), "word": word, "alias": alias, "learned": false])
        return savePersonalWords(p, "Added “\(word)”. Used from your next dictation.")
    }

    func removeWord(id: String) -> [String: Any] {
        var p = PersonalStore.load()
        let label = p.vocabulary.first(where: { ($0["id"] as? String) == id })?["word"] as? String
        p.vocabulary.removeAll { ($0["id"] as? String) == id }
        return savePersonalWords(p, label != nil ? "Removed “\(label!)”." : "Term removed.")
    }

    func restoreWord(entry: [String: Any], index: Int) -> [String: Any] {
        let word = ((entry["word"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let alias = ((entry["alias"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let id = (entry["id"] as? String) ?? ""
        if word.isEmpty || word.count > 100 || alias.count > 100 { return ["ok": false, "feedback": "Keep each term under 100 characters."] }
        var p = PersonalStore.load()
        if p.vocabulary.contains(where: { ($0["id"] as? String) == id }) { return ["ok": true, "feedback": ""] }
        if p.vocabulary.count >= 200 { return ["ok": false, "feedback": "Your vocabulary supports 200 personal terms."] }
        let pos = max(0, min(index, p.vocabulary.count))
        p.vocabulary.insert(["id": id.isEmpty ? PersonalStore.newID() : id, "word": word, "alias": alias, "learned": (entry["learned"] as? Bool) == true], at: pos)
        return savePersonalWords(p, "Restored “\(word)”.")
    }

    private func savePersonalWords(_ p: Personalization, _ feedback: String) -> [String: Any] {
        do { try PersonalStore.save(p); personal = p; personalMtime = PersonalStore.mtime(); emitState(); return ["ok": true, "feedback": feedback] }
        catch { return ["ok": false, "feedback": "Could not save your vocabulary: \(error.localizedDescription)"] }
    }

    func suggestions() -> [[String: Any]] {
        var known: Set<String> = []
        for e in personal.vocabulary {
            if let w = e["word"] as? String { known.insert(w.lowercased()) }
            if let aliases = e["alias"] as? String {
                for alias in aliases.split(separator: "|") {
                    known.insert(alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                }
            }
        }
        let dismissed = Set((stored["dismissedSuggestions"] as? [String]) ?? [])
        var seen: Set<String> = []
        var result: [[String: Any]] = []
        func offer(_ word: String, _ alias: String, _ reason: String) {
            let k = word.lowercased()
            guard !word.isEmpty, !known.contains(k), !dismissed.contains(k), !seen.contains(k) else { return }
            seen.insert(k)
            result.append(["word": word, "alias": alias, "reason": reason])
        }
        for ex in personal.examples.reversed() {
            if let o = ex["original"] as? String, let c = ex["corrected"] as? String {
                for (heard, written) in changedWords(original: o, corrected: c) { offer(written, heard, "From your correction") }
            }
        }
        let archive = NativeMemory.shared.readArchive()
        if let terms = archive["terms"] as? [[String: Any]] {
            for t in terms {
                let m = (t["mentions"] as? NSNumber)?.intValue ?? 0
                let kind = (t["kind"] as? String) ?? ""
                if m >= 2 && ["person", "project", "organization", "technical"].contains(kind), let name = t["name"] as? String {
                    offer(name, "", "Said \(m) times")
                }
            }
        }
        return Array(result.prefix(8))
    }

    func dismissSuggestion(_ word: String) {
        var arr = (stored["dismissedSuggestions"] as? [String]) ?? []
        let k = String(word.prefix(100)).lowercased()
        if !arr.contains(k) { arr.append(k) }
        if arr.count > 500 { arr = Array(arr.suffix(500)) }
        stored["dismissedSuggestions"] = arr
        SettingsStore.save(stored)
    }

    // MARK: Learning / Corrections

    func learnCorrectionFromClipboard() -> String {
        let corrected = (NSPasteboard.general.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (openCorrectionPreview(corrected, fromShortcut: false)["feedback"] as? String) ?? ""
    }

    func previewCorrection(fromShortcut: Bool = false, completion: @escaping ([String: Any]) -> Void) {
        if phase != "ready" {
            let fb = "Finish dictating before reviewing a correction."
            if fromShortcut { hud.notify(title: "Finish dictating first", detail: fb); NSSound.beep() }
            completion(["ok": false, "feedback": fb]); return
        }
        axQueue.async { [weak self] in
            let f = focus()
            let sel = (f["secure"] as? Bool) == true ? "" : ((f["selected"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                guard let self else { return }
                completion(self.openCorrectionPreview(sel, fromShortcut: fromShortcut))
            }
        }
    }

    private func openCorrectionPreview(_ corrected: String, fromShortcut: Bool) -> [String: Any] {
        func fail(_ msg: String) -> [String: Any] {
            notice = msg; emitState()
            if fromShortcut { hud.notify(title: "Nothing to review", detail: msg); NSSound.beep() }
            return ["ok": false, "feedback": msg]
        }
        if phase != "ready" { return fail("Finish dictating before reviewing a correction.") }
        let keys = ShortcutUtil.name(shortcuts["learnCorrection"] ?? ShortcutUtil.defaults["learnCorrection"]!)
        if transcript.isEmpty { return fail("Dictate a sentence first, then select your corrected version and press \(keys).") }
        if corrected.isEmpty { return fail("Select your corrected dictation and press \(keys), or copy it and use Review from clipboard in Settings.") }
        if corrected == transcript.trimmingCharacters(in: .whitespacesAndNewlines) { return fail("Nothing changed, so there is nothing to learn.") }
        if corrected.count > 1000 { return fail("Review a shorter correction, up to 1,000 characters.") }
        stopMicrophoneTest()
        correction = ["id": PersonalStore.newID(), "original": String(transcript.prefix(1000)), "corrected": corrected]
        notice = ""
        emitState()
        onCorrectionRequested?()
        return ["ok": true, "feedback": "Review the correction before saving it."]
    }

    func saveCorrection(_ value: Any?) -> [String: Any] {
        guard let draft = value as? [String: Any],
              let curID = correction?["id"] as? String, (draft["id"] as? String) == curID,
              let rawO = draft["original"] as? String, let rawC = draft["corrected"] as? String else {
            return ["ok": false, "feedback": "This correction has expired. Select the corrected text and try again."]
        }
        let o = rawO.trimmingCharacters(in: .whitespacesAndNewlines), c = rawC.trimmingCharacters(in: .whitespacesAndNewlines)
        if o.isEmpty || c.isEmpty || o.count > 1000 || c.count > 1000 { return ["ok": false, "feedback": "Use between 1 and 1,000 characters in each version."] }
        if o == c { return ["ok": false, "feedback": "The two versions are identical."] }
        var p = PersonalStore.load()
        p.examples.removeAll { ($0["original"] as? String) == o && ($0["corrected"] as? String) == c }
        p.examples.append(["id": PersonalStore.newID(), "original": o, "corrected": c])
        if p.examples.count > 10 { p.examples = Array(p.examples.suffix(10)) }
        do { try PersonalStore.save(p); personal = p; personalMtime = PersonalStore.mtime() }
        catch { return ["ok": false, "feedback": "Could not save this correction. Try again."] }
        if (stored["learnCorrections"] as? Bool) != true { setSettings(["learnCorrections": true]) }
        correction = nil; notice = ""; emitState()
        return ["ok": true, "feedback": "Correction saved on this Mac. Future grammar cleanup will use it."]
    }

    func dismissCorrection() { correction = nil; emitState() }

    // MARK: Permissions & Settings

    func refreshPermissions() {
        let ax = AXIsProcessTrusted()
        let dictate = shortcuts["dictate"] ?? ShortcutUtil.defaults["dictate"]!
        let granted = ax && !accessibilityAllowed && dictate["kind"] as? String == "modifier"
        let status = SMAppService.mainApp.status
        microphoneAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        accessibilityAllowed = ax
        launchAtLogin = status == .enabled
        loginNeedsApproval = status == .requiresApproval
        emitState()
        writeDiagnostics()
        if granted { _ = registerShortcut() }
    }

    func requestMicrophone() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in DispatchQueue.main.async { self?.refreshPermissions() } }
        } else {
            AppPaths.openPrivacy("Privacy_Microphone")
        }
    }

    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        accessibilityAllowed = trusted; emitState()
        if !trusted { AppPaths.openPrivacy("Privacy_Accessibility") }
    }

    func promptAccessibilityOnce() {
        if autoPaste && !AXIsProcessTrusted() && (stored["promptedAccessibility"] as? Bool) != true && !skipHotkeys {
            stored["promptedAccessibility"] = true
            SettingsStore.save(stored)
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            stored["configuredLogin"] = true
            SettingsStore.save(stored)
        } catch {
            notice = "Could not change launch at login: \(error.localizedDescription)"
        }
        refreshPermissions()
    }

    func setSettings(_ rawPatch: [String: Any]) {
        var patch = SettingsStore.sanitize(rawPatch)
        let prevBackend = backend
        let prevCleanup = cleanup
        let prevCleanupModel = cleanupModel
        let nextCleanup = (patch["cleanup"] as? Bool) ?? prevCleanup
        let reload = (patch["backend"] as? String != nil && patch["backend"] as? String != prevBackend) ||
                     (patch["cleanup"] as? Bool != nil && nextCleanup != prevCleanup) ||
                     (nextCleanup && patch["cleanupModel"] as? String != nil && patch["cleanupModel"] as? String != prevCleanupModel)
        if let t = patch["tones"] as? [String: String] {
            var merged = (stored["tones"] as? [String: String]) ?? SettingsStore.defaultTones
            for (k, v) in t { merged[k] = v }
            patch["tones"] = merged
        }
        let nextBackend = (patch["backend"] as? String) ?? prevBackend
        if nextBackend == "parakeet" { patch["language"] = "en" }
        else if patch["backend"] != nil && prevBackend == "parakeet" && patch["language"] == nil { patch["language"] = "auto" }
        for (k, v) in patch { stored[k] = v }
        SettingsStore.save(stored)
        emitState()
        onSettingsChanged?(patch)
        if (patch["autoPaste"] as? Bool) == true && !AXIsProcessTrusted() { requestAccessibility() }
        if reload { reloadModels() }
    }

    func saveWindowBounds(_ rect: NSRect) {
        stored["windowBounds"] = ["x": Int(rect.origin.x), "y": Int(rect.origin.y), "width": Int(rect.width), "height": Int(rect.height)]
        SettingsStore.save(stored)
    }

    private func discardAudio() {
        RecoveryStore.removeFiles(audioFiles)
        audioFiles = []; audioBytes = 0
    }

    private func finishAudio() {
        discardAudio()
        if let r = retrying {
            RecoveryStore.delete(r); retrying = nil
            recovered = RecoveryStore.list(); emitState()
        }
    }

    func shutdown() {
        deliveryToken += 1
        stopMicrophoneTest()
        watchdog?.cancel(); watchdog = nil
        recordingToken += 1
        endRecordingSession()
        mediaQueue.sync { Media.releaseActiveHold() }
        capturingTimer?.cancel(); capturingTimer = nil
        diagTimer?.cancel(); diagTimer = nil
        archiveTimer?.cancel(); archiveTimer = nil
        NativeRecorder.shared.cancel()
        if (requestID != nil || phase == "recording") && !audioFiles.isEmpty {
            _ = keepAudio(reason: "Dictait quit before this dictation finished")
        } else {
            discardAudio()
        }
        if !skipHotkeys { _ = registerShortcuts([]) }
        hud.destroy()
        worker.stop()
        NativeMemory.shared.close()
    }
}
