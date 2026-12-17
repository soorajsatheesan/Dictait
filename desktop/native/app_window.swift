// On-demand NSWindow + NSVisualEffectView(.sidebar) + WKWebView hosting Dictait's existing
// Vite-built React renderer (desktop/out/renderer/) over a custom dictait://app/ scheme.
// Destroyed completely on close so zero WebKit WebContent processes stay resident while idle.
import AppKit
import Foundation
import WebKit

private let kScheme = "dictait"

private final class RendererSchemeHandler: NSObject, WKURLSchemeHandler {
    private let rootURL = URL(fileURLWithPath: AppPaths.rendererDir).standardizedFileURL
    private let rootPath: String

    override init() {
        rootPath = URL(fileURLWithPath: AppPaths.rendererDir).standardizedFileURL.path
        super.init()
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "json": return "application/json; charset=utf-8"
        default: return "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL))
            return
        }
        var rel = url.path
        if rel.isEmpty || rel == "/" { rel = "/index.html" }
        let candidate = rootURL.appendingPathComponent(String(rel.dropFirst())).standardizedFileURL
        guard candidate.path == rootPath || candidate.path.hasPrefix(rootPath + "/"),
              let data = try? Data(contentsOf: candidate) else {
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didFinish()
            return
        }
        let mime = Self.mimeType(for: candidate.pathExtension)
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Access-Control-Allow-Origin": "\(kScheme)://app",
            "Cache-Control": "no-cache"
        ])!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

private let kBridgeJS = """
(() => {
  if (window.dictait) return;
  let nextId = 1;
  const pending = new Map();
  const listeners = new Map();
  const post = (msg) => window.webkit.messageHandlers.dictait.postMessage(msg);
  const invoke = (ch, args) => new Promise((resolve, reject) => {
    const id = nextId++;
    pending.set(id, { resolve, reject });
    post({ id, ch, args: args || [] });
  });
  const send = (ch, args) => post({ ch, args: args || [] });
  const sub = (ch, cb) => {
    let set = listeners.get(ch);
    if (!set) { set = new Set(); listeners.set(ch, set); }
    set.add(cb);
    return () => { set.delete(cb); };
  };
  window.__dictaitResolve = (id, ok, val) => {
    const p = pending.get(id);
    if (!p) return;
    pending.delete(id);
    if (ok) p.resolve(val);
    else p.reject(new Error(typeof val === 'string' ? val : 'Request failed'));
  };
  window.__dictaitEmit = (ch, val) => {
    const set = listeners.get(ch);
    if (!set) return;
    for (const cb of [...set]) { try { cb(val); } catch (e) { console.error(e); } }
  };
  window.dictait = {
    preview: false,
    importNames: () => invoke('studio:import'),
    studioAction: (action, value) => invoke('studio:action', [action, value]),
    getState: () => invoke('state:get'),
    onState: (cb) => sub('state', cb),
    onLevel: (cb) => sub('level', cb),
    onArchiveChanged: (cb) => sub('archive:changed', () => cb()),
    onNavigate: (cb) => sub('navigate', cb),
    readArchive: () => invoke('archive:read'),
    toggleRecording: () => send('recording:toggle'),
    cancelRecording: () => send('recording:cancel'),
    setSettings: (patch) => invoke('settings:set', [patch]),
    setLaunchAtLogin: (enabled) => invoke('login:set', [Boolean(enabled)]),
    openLoginItems: () => send('login:open'),
    retryShortcut: () => send('shortcut:retry'),
    setShortcut: (action, shortcut) => invoke('shortcut:set', [action, shortcut]),
    captureShortcut: (active) => send('shortcut:capture', [active === true]),
    requestMicrophone: () => send('permission:microphone'),
    requestAccessibility: () => send('permission:accessibility'),
    reloadModels: () => send('models:reload'),
    copyText: (text) => invoke('clipboard:copy', [String(text)]),
    learnCorrection: () => invoke('correction:learn'),
    previewCorrection: () => invoke('correction:preview'),
    saveCorrection: (draft) => invoke('correction:save', [draft]),
    dismissCorrection: () => send('correction:dismiss'),
    startMicTest: () => invoke('microphone:test'),
    stopMicTest: () => send('microphone:stop-test'),
    addWord: (word, alias, replaceId) => invoke('vocabulary:add', [word, alias, replaceId]),
    removeWord: (id) => invoke('vocabulary:remove', [id]),
    restoreWord: (entry, index) => invoke('vocabulary:restore', [entry, index]),
    saveSnippet: (trigger, content, replaceId) => invoke('snippets:save', [trigger, content, replaceId]),
    removeSnippet: (id) => invoke('snippets:remove', [id]),
    restoreSnippet: (entry, index) => invoke('snippets:restore', [entry, index]),
    retryRecording: (id) => invoke('recovery:retry', [id]),
    deleteRecording: (id) => invoke('recovery:delete', [id]),
    openFolder: (which) => send('folder:open', [which]),
    microphones: () => invoke('microphones:list'),
    suggestions: () => invoke('vocabulary:suggestions'),
    dismissSuggestion: (word) => invoke('vocabulary:dismiss', [word]),
    checkForUpdates: () => invoke('update:check'),
    installUpdate: () => send('update:install'),
    onHud: () => () => {},
    hudHidden: () => {},
    onRecorder: () => () => {},
    recorderStarted: () => {}, recorderFailed: () => {}, recorderData: () => {},
    recorderPiece: () => {}, recorderEnded: () => {}, recorderLevel: () => {}
  };
  // Enable dragging the borderless window from .sidebar and .header (WKWebView ignores -webkit-app-region).
  window.addEventListener('mousedown', (e) => {
    if (e.button !== 0) return;
    const t = e.target;
    if (!t || !t.closest || !t.closest('.sidebar, .header')) return;
    if (t.closest('button, input, textarea, a, select, [role=button], .search, .nav, .record-wrap, .notice-card')) return;
    send('__drag');
  }, { passive: true });
})();
"""

final class NativeDesktopWindow: NSObject, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    private let coordinator: AppCoordinator
    private let updater: NativeUpdater
    private var window: NSWindow?
    private var webView: WKWebView?
    private var loaded = false
    private var isHeadless = false
    private var shown = false
    private var pendingSection: String?
    private var schemeHandler: RendererSchemeHandler?

    var isVisible: Bool { window?.isVisible == true }
    var onPolicyChanged: (() -> Void)?

    init(coordinator: AppCoordinator, updater: NativeUpdater) {
        self.coordinator = coordinator
        self.updater = updater
        super.init()
    }

    func show(section: String? = nil, headless: Bool = false) {
        if let w = window {
            if let section {
                if loaded { emit("navigate", section) } else { pendingSection = section }
            }
            coordinator.refreshPermissions()
            if loaded { emit("archive:changed", NSNull()) }
            if w.isMiniaturized { w.deminiaturize(nil) }
            if !headless {
                w.collectionBehavior.insert(.moveToActiveSpace)
                w.makeKeyAndOrderFront(nil)
                w.collectionBehavior.remove(.moveToActiveSpace)
                NSApp.setActivationPolicy(.regular)
                onPolicyChanged?()
                NSApp.activate(ignoringOtherApps: true)
            }
            return
        }
        create(section: section, headless: headless)
    }

    private func create(section: String?, headless: Bool) {
        loaded = false
        isHeadless = headless
        shown = false
        pendingSection = nil
        var rect = NSRect(x: 0, y: 0, width: 1180, height: 780)
        var center = true
        if let b = coordinator.stored["windowBounds"] as? [String: Any],
           let x = (b["x"] as? NSNumber)?.doubleValue, let y = (b["y"] as? NSNumber)?.doubleValue,
           let w = (b["width"] as? NSNumber)?.doubleValue, let h = (b["height"] as? NSNumber)?.doubleValue,
           w >= 600, h >= 400 {
            let candidate = NSRect(x: x, y: y, width: w, height: h)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(candidate.insetBy(dx: 40, dy: 40)) }) {
                rect = candidate; center = false
            }
        }
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Dictait"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.minSize = NSSize(width: 940, height: 620)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.isReleasedWhenClosed = false
        win.delegate = self
        if center { win.center() }

        let effect = NSVisualEffectView(frame: win.contentView!.bounds)
        effect.autoresizingMask = [.width, .height]
        effect.material = .sidebar
        effect.blendingMode = .behindWindow
        effect.state = .followsWindowActiveState

        let cfg = WKWebViewConfiguration()
        let handler = RendererSchemeHandler()
        schemeHandler = handler
        cfg.setURLSchemeHandler(handler, forURLScheme: kScheme)
        let ucc = WKUserContentController()
        if headless {
            let errHook = "window.__errs=[];window.addEventListener('error',e=>window.__errs.push('err:'+(e.message||e.error)));window.addEventListener('unhandledrejection',e=>window.__errs.push('rej:'+String(e.reason)));const _ce=console.error.bind(console);console.error=(...a)=>{window.__errs.push('ce:'+a.map(String).join(' '));_ce(...a);};"
            ucc.addUserScript(WKUserScript(source: errHook, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        ucc.addUserScript(WKUserScript(source: kBridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.add(self, name: "dictait")
        cfg.userContentController = ucc
        cfg.websiteDataStore = headless ? .nonPersistent() : .default()

        let wv = WKWebView(frame: effect.bounds, configuration: cfg)
        wv.autoresizingMask = [.width, .height]
        wv.setValue(false, forKey: "drawsBackground")
        wv.navigationDelegate = self
        effect.addSubview(wv)
        win.contentView = effect

        window = win
        webView = wv

        var urlStr = "\(kScheme)://app/index.html"
        if let section, !section.isEmpty { urlStr += "?section=\(section)" }
        wv.load(URLRequest(url: URL(string: urlStr)!))

        if headless {
            // Order behind everything at near-zero opacity without activating so WebKit runs rAF/animations
            // while stealing zero focus and staying invisible during automated UI self-tests.
            win.alphaValue = 0.005
            win.ignoresMouseEvents = true
            win.collectionBehavior = [.stationary, .ignoresCycle, .transient]
            win.orderBack(nil)
        } else {
            NSApp.setActivationPolicy(.regular)
            onPolicyChanged?()
            // Reveal once the first navigation commits/finishes (with a short fallback) to avoid any blank flash.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak win] in
                guard let self, let win, self.window === win, !self.shown, !self.isHeadless else { return }
                self.reveal(win)
            }
        }
    }

    private func reveal(_ win: NSWindow) {
        shown = true
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        if let w = window, !isHeadless { coordinator.saveWindowBounds(w.frame) }
        coordinator.stopMicrophoneTest()
        loaded = false
        shown = false
        pendingSection = nil
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "dictait")
            wv.configuration.userContentController.removeAllUserScripts()
            wv.removeFromSuperview()
        }
        webView = nil
        schemeHandler = nil
        window?.contentView = nil
        window?.delegate = nil
        window = nil
        if !isHeadless {
            NSApp.setActivationPolicy(.accessory)
            onPolicyChanged?()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        coordinator.refreshPermissions()
        if loaded { emit("archive:changed", NSNull()) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url?.scheme == kScheme else { return }
        loaded = true
        if let section = pendingSection {
            pendingSection = nil
            emit("navigate", section)
        }
        if let win = window, !isHeadless, !shown {
            DispatchQueue.main.async { [weak self, weak win] in
                guard let self, let win, self.window === win, !self.shown else { return }
                self.reveal(win)
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if url.scheme == kScheme || url.absoluteString == "about:blank" {
            decisionHandler(.allow); return
        }
        if url.scheme == "http" || url.scheme == "https" {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    func emit(_ channel: String, _ value: Any) {
        guard let wv = webView, loaded else { return }
        wv.callAsyncJavaScript("if (window.__dictaitEmit) window.__dictaitEmit(ch, val);", arguments: ["ch": channel, "val": value], in: nil, in: .page, completionHandler: nil)
    }

    func refreshIfVisible() {
        if isVisible && loaded { emit("archive:changed", NSNull()) }
    }

    func focusedTextField(completion: @escaping (Bool?) -> Void) {
        guard NSApp.isActive, let w = window, w.isKeyWindow, let wv = webView, loaded else { completion(nil); return }
        wv.evaluateJavaScript("(() => { const e = document.activeElement; return !!e && (e.matches('input:not([type=checkbox]):not([type=radio]):not([type=button]), textarea') || e.isContentEditable); })()") { res, _ in
            completion((res as? Bool) ?? false)
        }
    }

    func practiceFocused(completion: @escaping (Bool) -> Void) {
        guard NSApp.isActive, let w = window, w.isKeyWindow, let wv = webView, loaded else { completion(false); return }
        wv.evaluateJavaScript("document.activeElement?.matches('textarea[data-practice=true]') === true") { res, _ in
            completion((res as? Bool) ?? false)
        }
    }

    func evalJS(_ script: String, completion: @escaping (Any?, Error?) -> Void) {
        guard let wv = webView else { completion(nil, nil); return }
        wv.evaluateJavaScript(script, completionHandler: completion)
    }

    func evalAsyncJS(_ body: String, completion: @escaping (Any?, Error?) -> Void) {
        guard let wv = webView else { completion(nil, nil); return }
        wv.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
            switch result {
            case .success(let val): completion(val, nil)
            case .failure(let err): completion(nil, err)
            }
        }
    }

    func capturePNG(completion: @escaping (Data?) -> Void) {
        guard let wv = webView else { completion(nil); return }
        wv.takeSnapshot(with: nil) { image, _ in
            guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { completion(nil); return }
            completion(rep.representation(using: .png, properties: [:]))
        }
    }

    private func resolve(_ id: Int?, ok: Bool, value: Any = NSNull()) {
        guard let id, let wv = webView else { return }
        wv.callAsyncJavaScript("if (window.__dictaitResolve) window.__dictaitResolve(id, ok, val);", arguments: ["id": id, "ok": ok, "val": value], in: nil, in: .page, completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let ch = body["ch"] as? String else { return }
        let id = (body["id"] as? NSNumber)?.intValue
        let args = (body["args"] as? [Any]) ?? []
        let c = coordinator
        switch ch {
        case "__drag":
            if let ev = NSApp.currentEvent { window?.performDrag(with: ev) }
        case "studio:import":
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.prompt = "Scan project"
            panel.message = "Read local source files for names. Review the generated rules before saving."
            panel.begin { [weak self] response in
                guard response == .OK, let url = panel.url else { self?.resolve(id, ok: true, value: ""); return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let rules = Studio.importNames(url)
                    DispatchQueue.main.async { self?.resolve(id, ok: true, value: rules) }
                }
            }
        case "studio:action":
            resolve(id, ok: true, value: c.studioAction(args.first as? String ?? "", args.last as? String ?? ""))
        case "state:get": resolve(id, ok: true, value: c.stateJSON())
        case "archive:read":
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let archive = NativeMemory.shared.readArchive()
                DispatchQueue.main.async { self?.resolve(id, ok: true, value: archive) }
            }
        case "recording:toggle": c.toggleRecording()
        case "recording:cancel": c.cancelRecording()
        case "settings:set":
            if let patch = args.first as? [String: Any] { c.setSettings(patch) }
            resolve(id, ok: true)
        case "login:set":
            c.setLaunchAtLogin((args.first as? Bool) ?? false)
            resolve(id, ok: true)
        case "login:open":
            if let u = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") { NSWorkspace.shared.open(u) }
        case "shortcut:retry": _ = c.registerShortcut()
        case "shortcut:set":
            let action = (args.first as? String) ?? ""
            let sc = args.count > 1 ? args[1] : nil
            resolve(id, ok: true, value: c.setShortcut(action: action, value: sc))
        case "shortcut:capture": c.captureShortcut((args.first as? Bool) == true)
        case "permission:microphone": c.requestMicrophone()
        case "permission:accessibility": c.requestAccessibility()
        case "models:reload": c.reloadModels()
        case "clipboard:copy":
            c.copyText((args.first as? String) ?? "")
            resolve(id, ok: true)
        case "correction:learn":
            resolve(id, ok: true, value: c.learnCorrectionFromClipboard())
        case "correction:preview":
            c.previewCorrection(fromShortcut: false) { [weak self] res in self?.resolve(id, ok: true, value: res) }
        case "correction:save":
            resolve(id, ok: true, value: c.saveCorrection(args.first))
        case "correction:dismiss": c.dismissCorrection()
        case "microphone:test":
            c.startMicrophoneTest { [weak self] res in self?.resolve(id, ok: true, value: res) }
        case "microphone:stop-test": c.stopMicrophoneTest()
        case "vocabulary:add":
            let w = (args.count > 0 ? args[0] as? String : nil) ?? ""
            let a = (args.count > 1 ? args[1] as? String : nil) ?? ""
            let r = args.count > 2 ? args[2] as? String : nil
            resolve(id, ok: true, value: c.addWord(rawWord: w, rawAlias: a, replaceId: r))
        case "vocabulary:remove":
            resolve(id, ok: true, value: c.removeWord(id: (args.first as? String) ?? ""))
        case "vocabulary:restore":
            let entry = (args.first as? [String: Any]) ?? [:]
            let idx = args.count > 1 ? ((args[1] as? NSNumber)?.intValue ?? 0) : 0
            resolve(id, ok: true, value: c.restoreWord(entry: entry, index: idx))
        case "snippets:save":
            let t = (args.count > 0 ? args[0] as? String : nil) ?? ""
            let cnt = (args.count > 1 ? args[1] as? String : nil) ?? ""
            let r = args.count > 2 ? args[2] as? String : nil
            resolve(id, ok: true, value: c.saveSnippet(rawTrigger: t, rawContent: cnt, replaceId: r))
        case "snippets:remove":
            resolve(id, ok: true, value: c.removeSnippet(id: (args.first as? String) ?? ""))
        case "snippets:restore":
            let entry = (args.first as? [String: Any]) ?? [:]
            let idx = args.count > 1 ? ((args[1] as? NSNumber)?.intValue ?? 0) : 0
            resolve(id, ok: true, value: c.restoreSnippet(entry: entry, index: idx))
        case "recovery:retry":
            resolve(id, ok: true, value: c.retryRecording(id: args.first as? String))
        case "recovery:delete":
            resolve(id, ok: true, value: c.removeRecording(id: (args.first as? String) ?? ""))
        case "folder:open":
            AppPaths.openFolder((args.first as? String) ?? "memory")
        case "microphones:list":
            resolve(id, ok: true, value: c.microphones())
        case "vocabulary:suggestions":
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let s = c.suggestions()
                DispatchQueue.main.async { self?.resolve(id, ok: true, value: s) }
            }
        case "vocabulary:dismiss":
            c.dismissSuggestion((args.first as? String) ?? "")
            resolve(id, ok: true)
        case "window:show":
            show(section: args.first as? String)
        case "update:check":
            updater.check(quiet: false) { [weak self] in self?.resolve(id, ok: true) }
        case "update:install":
            updater.install()
        default:
            resolve(id, ok: false, value: "Unknown channel: \(ch)")
        }
    }
}
