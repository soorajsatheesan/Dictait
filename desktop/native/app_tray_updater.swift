// Native NSStatusItem menu bar controller, URLSession + CryptoKit GitHub release updater,
// standard macOS menu bar, and NSApplicationDelegate.
import AppKit
import Carbon
import CryptoKit
import Darwin
import Foundation

// MARK: - Updater

final class NativeUpdater {
    private struct Release { let version: String; let notes: String; let dmg: URL; let name: String; let sums: URL? }
    private let report: ([String: Any]) -> Void
    private let enabled: () -> Bool
    private var release: Release?
    private var busy = false
    private let latestURL = URL(string: "https://api.github.com/repos/\(kRepository)/releases/latest")!

    init(report: @escaping ([String: Any]) -> Void, enabled: @escaping () -> Bool) {
        self.report = report
        self.enabled = enabled
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        func split(_ v: String) -> ([Int], String) {
            var s = v.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
            let parts = s.split(separator: "-", maxSplits: 1)
            let core = parts[0].split(separator: ".").map { Int($0) ?? 0 }
            let pre = parts.count > 1 ? String(parts[1]) : ""
            return (core, pre)
        }
        let (xc, xp) = split(a), (yc, yp) = split(b)
        for i in 0..<max(xc.count, yc.count) {
            let xv = i < xc.count ? xc[i] : 0, yv = i < yc.count ? yc[i] : 0
            if xv != yv { return xv > yv }
        }
        if xp.isEmpty && !yp.isEmpty { return true }
        if !xp.isEmpty && yp.isEmpty { return false }
        if !xp.isEmpty && !yp.isEmpty { return xp.compare(yp, options: .numeric) == .orderedDescending }
        return false
    }

    func start() {
        if ProcessInfo.processInfo.environment["DICTAIT_NO_UPDATER"] == "1" { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) { [weak self] in self?.check(quiet: true) }
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.check(quiet: true) }
    }

    func check(quiet: Bool = false, completion: (() -> Void)? = nil) {
        if busy || (quiet && !enabled()) { completion?(); return }
        if !quiet { report(["phase": "checking", "error": ""]) }
        var req = URLRequest(url: latestURL)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Dictait/\(AppPaths.version)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                defer { completion?() }
                guard let self else { return }
                if let err {
                    if !quiet { self.report(["phase": "failed", "error": "Couldn’t check for updates: \(err.localizedDescription)"]) }
                    return
                }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 404 { self.report(["phase": "current", "checkedAt": nowEpochMs(), "version": ""]); return }
                guard (200...299).contains(code), let data,
                      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    if !quiet { self.report(["phase": "failed", "error": "Couldn’t check for updates: GitHub answered \(code)"]) }
                    return
                }
                let rawTag = (json["tag_name"] as? String) ?? ""
                let ver = rawTag.hasPrefix("v") ? String(rawTag.dropFirst()) : rawTag
                let assets = (json["assets"] as? [[String: Any]]) ?? []
                let dmg = assets.first(where: { (($0["name"] as? String) ?? "").hasSuffix("-mac-arm64.dmg") })
                let sums = assets.first(where: { ($0["name"] as? String) == "SHA256SUMS.txt" })
                guard !ver.isEmpty, let dmg, let dmgStr = dmg["browser_download_url"] as? String, let dmgURL = URL(string: dmgStr),
                      let dmgName = dmg["name"] as? String, Self.isNewer(ver, than: AppPaths.version) else {
                    self.release = nil
                    self.report(["phase": "current", "checkedAt": nowEpochMs(), "version": ""])
                    return
                }
                let notes = String(((json["body"] as? String) ?? "").prefix(4000))
                let sumsURL = (sums?["browser_download_url"] as? String).flatMap { URL(string: $0) }
                self.release = Release(version: ver, notes: notes, dmg: dmgURL, name: dmgName, sums: sumsURL)
                self.report(["phase": "available", "version": ver, "notes": notes, "checkedAt": nowEpochMs(), "error": ""])
            }
        }.resume()
    }

    func install() {
        guard let rel = release, !busy else { return }
        if !AppPaths.isPackaged { report(["phase": "failed", "error": "Updates install into the packaged app, not a development build."]); return }
        let bundle = AppPaths.appBundlePath
        let parent = (bundle as NSString).deletingLastPathComponent
        if !FileManager.default.isWritableFile(atPath: parent) {
            report(["phase": "failed", "error": "Dictait can’t write to \(parent). Download it from the website instead."]); return
        }
        guard let sumsURL = rel.sums else {
            report(["phase": "failed", "error": "This release is missing its checksum file (SHA256SUMS.txt). Download it from GitHub instead."]); return
        }
        busy = true
        report(["phase": "downloading", "progress": 0, "error": ""])
        let work = (NSTemporaryDirectory() as NSString).appendingPathComponent("dictait-update-\(UUID().uuidString)")
        let image = (work as NSString).appendingPathComponent(rel.name)
        let volume = (work as NSString).appendingPathComponent("volume")
        let staged = (parent as NSString).appendingPathComponent(".Dictait-update.app")
        AppPaths.ensureDir(work)
        URLSession.shared.downloadTask(with: rel.dmg) { [weak self] loc, resp, err in
            func fail(_ msg: String) {
                try? FileManager.default.removeItem(atPath: staged)
                try? FileManager.default.removeItem(atPath: work)
                DispatchQueue.main.async {
                    self?.busy = false
                    self?.report(["phase": "failed", "error": "The update didn’t install: \(msg). Your current version is unchanged."])
                }
            }
            guard let self else { return }
            if let err { fail(err.localizedDescription); return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code), let loc else { fail("the download failed (\(code))"); return }
            do {
                try FileManager.default.moveItem(at: loc, to: URL(fileURLWithPath: image))
                let fileData = try Data(contentsOf: URL(fileURLWithPath: image), options: .mappedIfSafe)
                let digest = SHA256.hash(data: fileData).map { String(format: "%02x", $0) }.joined()
                let sumsText = try String(contentsOf: sumsURL, encoding: .utf8)
                var expected: String?
                for line in sumsText.split(separator: "\n") {
                    let parts = line.split(whereSeparator: { $0.isWhitespace })
                    if parts.count >= 2 && parts[1].replacingOccurrences(of: "*", with: "") == rel.name {
                        expected = String(parts[0]).lowercased(); break
                    }
                }
                guard let expected, expected == digest else { fail("the download doesn’t match its published checksum"); return }
                DispatchQueue.main.async { self.report(["phase": "installing", "progress": 1]) }
                func run(_ path: String, _ args: [String]) throws {
                    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
                    try p.run(); p.waitUntilExit()
                    if p.terminationStatus != 0 { throw NSError(domain: "Update", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(path) failed"]) }
                }
                try run("/usr/bin/hdiutil", ["attach", image, "-nobrowse", "-readonly", "-mountpoint", volume, "-quiet"])
                defer { try? run("/usr/bin/hdiutil", ["detach", volume, "-quiet"]) }
                try? FileManager.default.removeItem(atPath: staged)
                try run("/usr/bin/ditto", [(volume as NSString).appendingPathComponent("Dictait.app"), staged])
                try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staged])
                let script = """
                pid="$1"; bundle="$2"; staged="$3"; work="$4"
                i=0; while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 150 ]; do sleep 0.2; i=$((i + 1)); done
                if kill -0 "$pid" 2>/dev/null; then rm -rf "$staged" "$work"; exit 1; fi
                old="${bundle}.previous"; rm -rf "$old"
                if mv "$bundle" "$old" && mv "$staged" "$bundle"; then rm -rf "$old"; else [ -d "$old" ] && mv "$old" "$bundle"; fi
                rm -rf "$work"; open "$bundle"
                """
                let swap = Process(); swap.executableURL = URL(fileURLWithPath: "/bin/sh")
                swap.arguments = ["-c", script, "--", "\(getpid())", bundle, staged, work]
                try swap.run()
                DispatchQueue.main.async { NSApp.terminate(nil) }
            } catch {
                fail(error.localizedDescription)
            }
        }.resume()
    }
}

// MARK: - Closure Menu Item Helper

private final class ActionItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, key: String = "", mods: NSEvent.ModifierFlags = [], enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        self.keyEquivalentModifierMask = mods
        self.target = self
        self.isEnabled = enabled
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { handler() }
}

// MARK: - Status Menu

final class NativeStatusMenu: NSObject, NSMenuDelegate {
    private let coordinator: AppCoordinator
    private let window: NativeDesktopWindow
    private let item: NSStatusItem
    private let menu = NSMenu()
    private let startedAt = nowEpochMs()
    private var icons: [String: NSImage] = [:]

    private static let titles: [String: String] = [
        "preparing": "Getting ready", "ready": "Ready when you are", "requestingMicrophone": "Allow microphone access",
        "recording": "Listening", "transcribing": "Transcribing", "cleaning": "Tidying your words", "failed": "Needs attention"
    ]

    private static let iconSpecs: [String: (name: String, template: Bool)] = [
        "idle": ("trayTemplate", true),
        "busy": ("trayBusyTemplate", true),
        "alert": ("trayAlertTemplate", true),
        "recording": ("trayRecording", false)
    ]

    private func icon(for key: String) -> NSImage {
        if let cached = icons[key] { return cached }
        let spec = Self.iconSpecs[key] ?? ("trayTemplate", true)
        let img = NSImage(contentsOfFile: (AppPaths.trayDir as NSString).appendingPathComponent("\(spec.name).png")) ?? NSImage(size: NSSize(width: 18, height: 18))
        img.isTemplate = spec.template
        icons[key] = img
        return img
    }

    init(coordinator: AppCoordinator, window: NativeDesktopWindow) {
        self.coordinator = coordinator
        self.window = window
        self.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        update()
    }

    func update() {
        let phase = coordinator.phase
        let key = phase == "recording" ? "recording" : phase == "failed" ? "alert" : ["preparing", "transcribing", "cleaning"].contains(phase) ? "busy" : "idle"
        item.button?.image = icon(for: key)
        item.button?.toolTip = "Dictait · \(Self.titles[phase] ?? "Ready") · \(coordinator.shortcutName)"
    }

    private func clip(_ s: String, _ limit: Int) -> String {
        s.count > limit ? String(s.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : s
    }

    private func eq(_ action: String) -> (String, NSEvent.ModifierFlags) {
        if let sc = coordinator.shortcuts[action], let pair = ShortcutUtil.menuEquivalent(sc) { return pair }
        return ("", [])
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let c = coordinator
        c.refreshPermissions()
        let saved = (c.history.count < 2 && c.memoryMode == "notes") ? NativeMemory.shared.readRecentSaved(beforeMs: startedAt) : []
        let editable = c.phase == "ready" || c.phase == "failed"

        func info(_ text: String) {
            let mi = NSMenuItem(title: text, action: nil, keyEquivalent: ""); mi.isEnabled = false; menu.addItem(mi)
        }
        info(Self.titles[c.phase] ?? "Ready")
        info(clip(c.message, 90))
        if !c.notice.isEmpty { info(clip(c.notice, 140)) }

        let recent = (c.history + (c.memoryMode == "notes" ? saved : [])).filter { !((($0["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }.prefix(2)
        if !recent.isEmpty {
            menu.addItem(.separator())
            for entry in recent {
                let text = (entry["text"] as? String) ?? ""
                let label = "Copy “\(clip(text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces), 60))”"
                menu.addItem(ActionItem(label) { c.copyText(text); c.hud.notify(title: "Dictation copied", detail: "Press ⌘V to paste.") })
            }
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem("Open Dictait") { [weak self] in self?.window.show() })
        menu.addItem(ActionItem("Settings…") { [weak self] in self?.window.show(section: "settings") })
        menu.addItem(ActionItem("Practice dictation…") { [weak self] in self?.window.show(section: "practice") })
        let (dk, dm) = eq("dictate")
        menu.addItem(ActionItem(c.phase == "recording" ? "Finish dictation" : "Start dictation", key: dk, mods: dm, enabled: c.phase == "ready" || c.phase == "recording") { c.toggleRecording() })
        if c.phase == "recording" { menu.addItem(ActionItem("Cancel recording") { c.cancelRecording() }) }
        if !c.recovered.isEmpty {
            let (rk, rm) = eq("retryLast")
            menu.addItem(ActionItem("Retry last failed dictation", key: rk, mods: rm, enabled: editable) { c.retryFromShortcut() })
        }
        if c.phase == "failed" { menu.addItem(ActionItem("Retry models") { c.reloadModels() }) }
        if !c.microphoneAllowed { menu.addItem(ActionItem("Allow microphone…") { c.requestMicrophone() }) }
        if c.autoPaste && !c.accessibilityAllowed { menu.addItem(ActionItem("Allow automatic paste…") { c.requestAccessibility() }) }
        if !c.shortcutRegistered || !c.correctionShortcutRegistered { menu.addItem(ActionItem("Retry keyboard shortcuts") { _ = c.registerShortcut() }) }
        if !c.history.isEmpty {
            let canPaste = c.phase == "ready"
            let (pk, pm) = eq("pasteLast")
            menu.addItem(ActionItem("Paste last dictation", key: pk, mods: pm, enabled: canPaste) { c.pasteLast() })
            if (c.history.first?["raw"] as? String) != nil {
                menu.addItem(ActionItem("Use uncleaned original", enabled: canPaste) { c.useRawLast() })
            }
            let sub = NSMenu(); sub.autoenablesItems = false
            for (idx, entry) in c.history.enumerated() {
                let text = ((entry["text"] as? String) ?? "").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                let lbl = clip(text, 60)
                sub.addItem(ActionItem(lbl, enabled: canPaste) { c.pasteLast(index: idx) })
            }
            let parent = NSMenuItem(title: "Recent dictations", action: nil, keyEquivalent: "")
            parent.isEnabled = canPaste; parent.submenu = sub; menu.addItem(parent)
        }
        menu.addItem(.separator())
        func check(_ title: String, _ on: Bool, enabled: Bool = true, _ fn: @escaping () -> Void) -> NSMenuItem {
            let mi = ActionItem(title, enabled: enabled, handler: fn); mi.state = on ? .on : .off; return mi
        }
        menu.addItem(check("Automatic paste", c.autoPaste) { c.setSettings(["autoPaste": !c.autoPaste]) })
        menu.addItem(check("Grammar cleanup", c.cleanup, enabled: editable) { c.setSettings(["cleanup": !c.cleanup]) })
        let lvlSub = NSMenu(); lvlSub.autoenablesItems = false
        lvlSub.addItem(check("Light · keep exact words", c.cleanupLevel == "light", enabled: c.cleanup) { c.setSettings(["cleanupLevel": "light"]) })
        lvlSub.addItem(check("Natural · light grammar", c.cleanupLevel == "balanced", enabled: c.cleanup) { c.setSettings(["cleanupLevel": "balanced"]) })
        lvlSub.addItem(check("Polished · app-aware", c.cleanupLevel == "polish", enabled: c.cleanup) { c.setSettings(["cleanupLevel": "polish"]) })
        let lvlItem = NSMenuItem(title: "Cleanup strength", action: nil, keyEquivalent: ""); lvlItem.isEnabled = c.cleanup; lvlItem.submenu = lvlSub; menu.addItem(lvlItem)
        menu.addItem(check("Launch at login", c.launchAtLogin) { c.setLaunchAtLogin(!c.launchAtLogin) })
        if c.loginNeedsApproval {
            menu.addItem(ActionItem("Approve in Login Items…") {
                if let u = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") { NSWorkspace.shared.open(u) }
            })
        }
        let beSub = NSMenu(); beSub.autoenablesItems = false
        beSub.addItem(check("Whisper Turbo · fast multilingual", c.backend == "whisper", enabled: editable) { c.setSettings(["backend": "whisper"]) })
        beSub.addItem(check("Whisper Large · highest accuracy", c.backend == "whisper-large", enabled: editable) { c.setSettings(["backend": "whisper-large"]) })
        beSub.addItem(check("Parakeet Unified English 0.6B", c.backend == "parakeet", enabled: editable) { c.setSettings(["backend": "parakeet"]) })
        let beItem = NSMenuItem(title: "Speech recognition", action: nil, keyEquivalent: ""); beItem.submenu = beSub; menu.addItem(beItem)

        let lang = (c.stored["language"] as? String) ?? "en"
        let laSub = NSMenu(); laSub.autoenablesItems = false
        laSub.addItem(check("Detect automatically", lang == "auto", enabled: c.backend != "parakeet") { c.setSettings(["language": "auto"]) })
        laSub.addItem(check("English · skip detection", lang == "en", enabled: c.backend != "parakeet") { c.setSettings(["language": "en"]) })
        laSub.addItem(check("Hindi", lang == "hi", enabled: c.backend != "parakeet") { c.setSettings(["language": "hi"]) })
        let laItem = NSMenuItem(title: "Language", action: nil, keyEquivalent: ""); laItem.isEnabled = c.backend != "parakeet"; laItem.submenu = laSub; menu.addItem(laItem)

        menu.addItem(.separator())
        let memSub = NSMenu(); memSub.autoenablesItems = false
        memSub.addItem(check("Remember terms and connections", c.memoryMode == "terms") { c.setSettings(["memoryMode": "terms"]) })
        memSub.addItem(check("Save linked notes too", c.memoryMode == "notes") { c.setSettings(["memoryMode": "notes"]) })
        memSub.addItem(check("Memory off", c.memoryMode == "off") { c.setSettings(["memoryMode": "off"]) })
        memSub.addItem(.separator())
        memSub.addItem(ActionItem("Personal vocabulary…") { [weak self] in self?.window.show(section: "vocabulary") })
        memSub.addItem(ActionItem("Review correction from clipboard…", enabled: !c.transcript.isEmpty && c.phase == "ready") {
            let fb = c.learnCorrectionFromClipboard()
            if !fb.hasPrefix("Review") { c.hud.notify(title: "Nothing to review", detail: fb) }
        })
        memSub.addItem(check("Remember saved corrections", (c.stored["learnCorrections"] as? Bool) ?? true) {
            c.setSettings(["learnCorrections": !((c.stored["learnCorrections"] as? Bool) ?? true)])
        })
        memSub.addItem(ActionItem("Open memory folder") { AppPaths.openFolder("memory") })
        memSub.addItem(ActionItem("Open linked notes folder") { AppPaths.openFolder("notes") })
        memSub.addItem(ActionItem("Open graph") { [weak self] in self?.window.show(section: "graph") })
        let memItem = NSMenuItem(title: "Local memory · \(c.rememberedTerms) terms", action: nil, keyEquivalent: ""); memItem.submenu = memSub; menu.addItem(memItem)

        menu.addItem(.separator())
        menu.addItem(ActionItem("Quit Dictait", key: "q", mods: [.command]) { NSApp.terminate(nil) })
    }
}

// MARK: - App Delegate

private func applyAppearance(_ name: String) {
    switch name {
    case "light": NSApp.appearance = NSAppearance(named: .aqua)
    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
    default: NSApp.appearance = nil
    }
}

/// Clear Gatekeeper quarantine asynchronously only if the attribute is actually present (zero xattr fork when clean).
private func clearQuarantineAsync() {
    guard AppPaths.isPackaged else { return }
    let bundle = AppPaths.appBundlePath
    if getxattr(bundle, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) < 0 { return }
    DispatchQueue.global(qos: .background).async {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        p.arguments = ["-dr", "com.apple.quarantine", bundle]
        try? p.run(); p.waitUntilExit()
    }
}

final class DictaitAppDelegate: NSObject, NSApplicationDelegate {
    let coordinator = AppCoordinator()
    lazy var updater = NativeUpdater(
        report: { [weak self] patch in self?.coordinator.setUpdate(patch) },
        enabled: { [weak self] in self?.coordinator.autoUpdate ?? false }
    )
    lazy var window = NativeDesktopWindow(coordinator: coordinator, updater: updater)
    var statusMenu: NativeStatusMenu?

    private let args = CommandLine.arguments
    private var sigTermSource: DispatchSourceSignal?
    private var mainMenuInstalled = false

    private func showMainWindow(section: String? = nil) {
        ensureMainMenu()
        window.show(section: section)
    }

    private func ensureMainMenu() {
        guard !mainMenuInstalled else { return }
        mainMenuInstalled = true
        setupMainMenu()
    }

    private static func launchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication,
              let prop = event.paramDescriptor(forKeyword: keyAEPropData) else { return false }
        return prop.typeCodeValue == keyAELaunchedAsLogInItem
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let idx = args.firstIndex(of: "--check-hotkeys") {
            let out = idx + 1 < args.count ? args[idx + 1] : (AppPaths.support as NSString).appendingPathComponent("hotkey-check.json")
            runHotkeyCheck(output: out)
            return
        }
        window.onPolicyChanged = { [weak self] in
            if NSApp.activationPolicy() == .regular { self?.ensureMainMenu() }
            NativeHUD.shared.reapplyWorkspacePolicy()
        }
        coordinator.onOwnFocus = { [weak self] cb in self?.window.focusedTextField(completion: cb) ?? cb(nil) }
        coordinator.onOwnPractice = { [weak self] cb in self?.window.practiceFocused(completion: cb) ?? cb(false) }
        coordinator.onCorrectionRequested = { [weak self] in self?.showMainWindow() }
        coordinator.onStateChanged = { [weak self] s in self?.window.emit("state", s) }
        coordinator.onLevelChanged = { [weak self] l in if self?.window.isVisible == true { self?.window.emit("level", l) } }
        coordinator.onPhaseChanged = { [weak self] in self?.statusMenu?.update() }
        coordinator.onArchiveChanged = { [weak self] in self?.window.refreshIfVisible() }
        coordinator.onSettingsChanged = { patch in if let a = patch["appearance"] as? String { applyAppearance(a) } }

        applyAppearance(coordinator.appearance)
        statusMenu = NativeStatusMenu(coordinator: coordinator, window: window)
        coordinator.start()

        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("org.dictait.mac.activate"), object: nil, queue: .main) { [weak self] _ in
            if ProcessInfo.processInfo.environment["DICTAIT_NO_SINGLE_INSTANCE"] != "1" {
                self?.showMainWindow()
            }
        }
        signal(SIGTERM, SIG_IGN)
        let sig = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sig.setEventHandler { NSApp.terminate(nil) }
        sig.resume()
        sigTermSource = sig

        let launchedMs = Double(DispatchTime.now().uptimeNanoseconds - kProcessStartNs) / 1_000_000.0
        if args.contains("--print-launch-ms") {
            print(String(format: "LAUNCH_MS=%.1f", launchedMs))
            fflush(stdout)
        }
        DispatchQueue.main.async { [weak self] in
            clearQuarantineAsync()
            self?.updater.start()
            if self?.coordinator.setupDone == true { self?.coordinator.promptAccessibilityOnce() }
        }
        if args.contains("--self-test-ui") {
            let outDir = args.firstIndex(of: "--self-test-ui").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            runUISelfTest(outDir: outDir)
            return
        }
        let background = args.contains("--background") || Self.launchedAsLoginItem()
        if !background { showMainWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window.show() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.shutdown()
    }

    private func setupMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Dictait")
        appMenu.addItem(withTitle: "About Dictait", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(ActionItem("Open Dictait", key: "o", mods: [.command]) { [weak self] in self?.window.show() })
        appMenu.addItem(ActionItem("Settings…", key: ",", mods: [.command]) { [weak self] in self?.window.show(section: "settings") })
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Dictait", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Dictait", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        for (i, sec) in ["notes", "graph", "vocabulary", "snippets", "settings", "practice", "studio"].enumerated() {
            viewMenu.addItem(ActionItem(sec.capitalized, key: "\(i + 1)", mods: [.command]) { [weak self] in self?.window.show(section: sec) })
        }
        viewItem.submenu = viewMenu
        main.addItem(viewItem)
        NSApp.mainMenu = main
    }

    private func runHotkeyCheck(output: String) {
        var events: [String] = []
        let testKey: [String: Any] = ["name": "test", "code": 40, "modifiers": ["control", "option", "shift"]]
        let escape: [String: Any] = ["name": "escape", "code": 53, "modifiers": [String]()]
        hotKeys.onEvent = { name, pressed, _ in
            guard name == "test" else { return }
            events.append(pressed ? "down" : "up")
            // Mirror recording startup, which adds Escape before the key is released.
            _ = hotKeys.register(pressed ? [testKey, escape] : [testKey])
        }
        hotKeys.install()
        let reg = hotKeys.register([testKey])
        axQueue.async {
            _ = postTestKey(40, ["control", "option", "shift"])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let payload: [String: Any] = ["registered": reg["test"] == true, "events": events]
                if let data = try? JSONSerialization.data(withJSONObject: payload) {
                    try? data.write(to: URL(fileURLWithPath: output))
                }
                NSApp.terminate(nil)
            }
        }
    }

    private func runUISelfTest(outDir: String?) {
        window.show(section: "notes", headless: true)
        let views = ["Notes", "Graph", "Vocabulary", "Snippets", "Settings", "Practice", "Studio"]
        var step = 0
        func jsonStr(_ v: Any?) -> String {
            guard let v, JSONSerialization.isValidJSONObject(v),
                  let d = try? JSONSerialization.data(withJSONObject: v),
                  let s = String(data: d, encoding: .utf8) else { return String(describing: v ?? "nil") }
            return s
        }
        func finishBridge() {
            let bridgeBody = """
            const errs = [];
            try {
              const t0 = performance.now();
              const a1 = await window.dictait.readArchive();
              const coldMs = +(performance.now() - t0).toFixed(2);
              const t1 = performance.now();
              const a2 = await window.dictait.readArchive();
              const cachedMs = +(performance.now() - t1).toFixed(2);
              const st0 = await window.dictait.getState();
              const studioOk = !!st0.studio && document.querySelectorAll('.studio .studio-option').length === 3 &&
                !!document.querySelector('.studio textarea');
              const addW = await window.dictait.addWord('Zorblax', 'zor blocks');
              const st1 = await window.dictait.getState();
              const added = st1.vocabulary.find(v => v.word === 'Zorblax');
              const remW = added ? await window.dictait.removeWord(added.id) : null;
              const addS = await window.dictait.saveSnippet('sig test', 'Best regards, Test');
              const st2 = await window.dictait.getState();
              const snip = st2.snippets.find(s => s.trigger === 'sig test');
              const remS = snip ? await window.dictait.removeSnippet(snip.id) : null;
              const prevApp = st0.settings.appearance || 'system';
              await window.dictait.setSettings({ appearance: 'light' });
              const stLight = await window.dictait.getState();
              await window.dictait.setSettings({ appearance: prevApp });
              const mics = await window.dictait.microphones();
              const sugg = await window.dictait.suggestions();
              return {
                ok: true,
                studioOk, notes: a1.notes.length, notes2: a2.notes.length,
                terms: a1.terms.length, links: a1.links.length,
                coldMs, cachedMs,
                wordOk: !!added && !!(addW && addW.ok !== false) && remW !== null,
                snipOk: !!snip && !!(addS && addS.ok !== false) && remS !== null,
                appearanceOk: stLight.settings.appearance === 'light',
                micCount: Array.isArray(mics) ? mics.length : -1,
                suggCount: Array.isArray(sugg) ? sugg.length : -1,
                jsErrors: window.__errs || [],
                errs
              };
            } catch (e) {
              return { ok: false, error: String(e), jsErrors: window.__errs || [] };
            }
            """
            window.evalAsyncJS(bridgeBody) { res, err in
                print("BRIDGE \(jsonStr(res)) err=\(err?.localizedDescription ?? "none")")
                print("WINDOW_OPEN_READY")
                fflush(stdout)
                // Hold briefly so an external harness can sample open-window WebContent footprint, then close.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    print("CLOSING_WINDOW")
                    fflush(stdout)
                    self.window.close()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        print("WKWEBVIEW_UI_OK")
                        fflush(stdout)
                        NSApp.terminate(nil)
                    }
                }
            }
        }
        func nextView() {
            if step >= views.count { finishBridge(); return }
            let name = views[step]
            step += 1
            let clickJS = "Array.from(document.querySelectorAll('.nav-item')).find(e => e.textContent.includes('\(name)'))?.click(); 'ok'"
            window.evalJS(clickJS) { _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    let probeJS = """
                    (() => {
                      const hs = Array.from(document.querySelectorAll('h1')).map(e => e.textContent || '');
                      const c = document.querySelector('.graph-edges-canvas');
                      let edgePx = 0;
                      if (c && c.width > 0 && c.height > 0) {
                        try {
                          const d = c.getContext('2d').getImageData(0, 0, c.width, c.height).data;
                          const br = d[0], bg = d[1], bb = d[2];
                          for (let i = 0; i < d.length; i += 16) if (d[i] !== br || d[i+1] !== bg || d[i+2] !== bb) edgePx++;
                        } catch (e) {}
                      }
                      const pane = (document.querySelector('.note-pane, .detail, .note-body')?.textContent || '').trim().slice(0, 60);
                      const viewText = (document.querySelector('.view')?.textContent || '').trim().length;
                      return {
                        h: hs[hs.length - 1] || '',
                        hCount: hs.length,
                        rows: document.querySelectorAll('.note-row').length,
                        pane,
                        canvas: !!c,
                        edgePx,
                        nodes: c ? Number(c.dataset.nodes || 0) : document.querySelectorAll('.graph-svg circle').length,
                        viewText,
                        errs: (window.__errs || []).length
                      };
                    })()
                    """
                    self.window.evalJS(probeJS) { res, err in
                        print("VIEW \(name): \(jsonStr(res)) err=\(err?.localizedDescription ?? "none")")
                        fflush(stdout)
                        if let outDir, ["Notes", "Graph", "Settings", "Studio"].contains(name) {
                            self.window.capturePNG { png in
                                if let png { try? png.write(to: URL(fileURLWithPath: "\(outDir)/wk-\(name.lowercased()).png")) }
                                nextView()
                            }
                        } else {
                            nextView()
                        }
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { nextView() }
    }
}
