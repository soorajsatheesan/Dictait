// Paths, shortcuts, settings, personalization, recovery, and context/tone helpers
// matching desktop/src/shared/{types,shortcuts}.ts and desktop/src/main/{settings,personal,recovery}.ts.
import AppKit
import Foundation

let kAppHoldToTalkMs: Double = 1200
let kMaxDictationSeconds: Double = 30 * 60
let kSnippetLimit = 100
let kSnippetChars = 2000
let kTriggerChars = 60
let kFollowUpMs: Double = 2 * 60 * 1000
let kParakeetFileName = "parakeet-unified-en-0.6b-Q8_0.gguf"
let kParakeetURL = URL(string: "https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/main/\(kParakeetFileName)")!
let kRepository = "soorajsatheesan/Dictait"

// MARK: - Paths

enum AppPaths {
    static let support: String = {
        if let env = ProcessInfo.processInfo.environment["DICTAIT_SUPPORT_DIR"], !env.isEmpty {
            return env
        }
        return (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/Dictait")
    }()
    static var notes: String { (support as NSString).appendingPathComponent("Notes") }
    static var models: String { (support as NSString).appendingPathComponent("models") }
    static var recovery: String { (support as NSString).appendingPathComponent("Recovery") }
    static var pending: String { (recovery as NSString).appendingPathComponent("pending") }
    static var settingsFile: String { (support as NSString).appendingPathComponent("settings.json") }
    static var personalFile: String { (support as NSString).appendingPathComponent("personalization.json") }
    static var statusFile: String { (support as NSString).appendingPathComponent("status.json") }
    static var memoryDB: String { (support as NSString).appendingPathComponent("memory.sqlite3") }

    static var isPackaged: Bool {
        Bundle.main.bundlePath.hasSuffix(".app")
    }

    static var resourcesDir: String {
        if let res = Bundle.main.resourcePath, FileManager.default.fileExists(atPath: (res as NSString).appendingPathComponent("bin")) {
            return res
        }
        if let exe = Bundle.main.executablePath {
            let bin = (exe as NSString).deletingLastPathComponent
            let parent = (bin as NSString).deletingLastPathComponent
            let res = (parent as NSString).appendingPathComponent("Resources")
            if FileManager.default.fileExists(atPath: res) { return res }
            return parent
        }
        return FileManager.default.currentDirectoryPath
    }

    static var appBundlePath: String {
        if isPackaged { return Bundle.main.bundlePath }
        if let exe = Bundle.main.executablePath {
            return (((exe as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        }
        return Bundle.main.bundlePath
    }

    static var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.9.0"
    }

    static var speechBinary: String {
        let p = (resourcesDir as NSString).appendingPathComponent("bin/dictait-speech")
        if FileManager.default.fileExists(atPath: p) { return p }
        return (resourcesDir as NSString).appendingPathComponent("build/bin/dictait-speech")
    }

    static var workerScript: String {
        let p = (resourcesDir as NSString).appendingPathComponent("backend/worker.py")
        if FileManager.default.fileExists(atPath: p) { return p }
        return ((resourcesDir as NSString).deletingLastPathComponent as NSString).appendingPathComponent("macos/backend/worker.py")
    }

    static var rendererDir: String {
        let p = (resourcesDir as NSString).appendingPathComponent("renderer")
        if FileManager.default.fileExists(atPath: p) { return p }
        return ((resourcesDir as NSString).deletingLastPathComponent as NSString).appendingPathComponent("out/renderer")
    }

    static var trayDir: String {
        let p = (resourcesDir as NSString).appendingPathComponent("tray")
        if FileManager.default.fileExists(atPath: p) { return p }
        return ((resourcesDir as NSString).deletingLastPathComponent as NSString).appendingPathComponent("resources/tray")
    }

    static func findNativeLib() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["TRANSCRIBE_LIBRARY"], fm.fileExists(atPath: env) { return env }
        let home = NSHomeDirectory()
        var candidates = [
            (resourcesDir as NSString).appendingPathComponent("lib/libtranscribe.dylib"),
            (resourcesDir as NSString).appendingPathComponent("build/lib/libtranscribe.dylib"),
            "/Applications/Dictait.app/Contents/Resources/lib/libtranscribe.dylib"
        ]
        for ver in ["3.12", "3.13", "3.11"] {
            candidates.append("\(home)/Library/Application Support/Dictait/runtime-mlx/lib/python\(ver)/site-packages/transcribe_cpp_native/_native/libtranscribe.dylib")
            candidates.append("\(home)/Library/Application Support/Dictait/runtime/lib/python\(ver)/site-packages/transcribe_cpp_native/_native/libtranscribe.dylib")
            candidates.append("/Applications/Dictait.app/Contents/Resources/python/lib/python\(ver)/site-packages/transcribe_cpp_native/_native/libtranscribe.dylib")
        }
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    static func findParakeetModel() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["DICTAIT_MODEL"], !env.isEmpty, fm.fileExists(atPath: env) { return env }
        let home = NSHomeDirectory()
        let candidates = [
            (models as NSString).appendingPathComponent(kParakeetFileName),
            "\(home)/Library/Application Support/Dictait/models/\(kParakeetFileName)",
            "\(home)/.t3/userdata/speech/models/\(kParakeetFileName)"
        ]
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    static func findPython() -> String {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let baseSupport = "\(home)/Library/Application Support/Dictait"
        let candidates = [
            "\(baseSupport)/runtime-mlx/bin/python3",
            "\(baseSupport)/runtime-mlx/bin/python",
            (resourcesDir as NSString).appendingPathComponent("python/bin/python3"),
            "\(baseSupport)/runtime/bin/python"
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) } ?? "\(baseSupport)/runtime-mlx/bin/python3"
    }

    static func ensureDir(_ path: String, mode: Int = 0o700) {
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
    }

    static func openFolder(_ which: String) {
        let dir = which == "notes" ? notes : support
        ensureDir(dir)
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }

    static func openPrivacy(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

func nowEpochMs() -> Double { Date().timeIntervalSince1970 * 1000.0 }

func writeAtomicFile(_ path: String, data: Data, mode: Int = 0o600) throws {
    let dir = (path as NSString).deletingLastPathComponent
    AppPaths.ensureDir(dir)
    let tmp = "\(path).\(getpid()).\(Int(nowEpochMs())).tmp"
    let tmpURL = URL(fileURLWithPath: tmp)
    let dstURL = URL(fileURLWithPath: path)
    do {
        try data.write(to: tmpURL, options: [])
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: tmp)
        _ = try FileManager.default.replaceItemAt(dstURL, withItemAt: tmpURL)
    } catch {
        // replaceItemAt fails if dst doesn't exist in some cases; fallback to POSIX rename.
        if FileManager.default.fileExists(atPath: tmp) {
            if Darwin.rename(tmp, path) == 0 { return }
            try? FileManager.default.removeItem(atPath: tmp)
        }
        throw error
    }
}

// MARK: - Shortcuts

struct KeyInfo {
    let code: Int
    let label: String
    let menuKey: String
    let typing: Bool
}

enum ShortcutUtil {
    static let actions = ["dictate", "translate", "pasteLast", "undoLast", "retryLast", "learnCorrection"]
    static let actionNames: [String: String] = [
        "dictate": "Start and finish", "translate": "Speak to translate",
        "pasteLast": "Paste last dictation", "undoLast": "Undo last dictation",
        "retryLast": "Retry failed dictation", "learnCorrection": "Review a correction"
    ]
    static let modOrder: [(name: String, glyph: String, word: String, flag: NSEvent.ModifierFlags)] = [
        ("control", "⌃", "Control", .control),
        ("option", "⌥", "Option", .option),
        ("shift", "⇧", "Shift", .shift),
        ("command", "⌘", "Command", .command)
    ]
    static let modifierKeys: [String: (keys: [String], name: String)] = [
        "rightCommand": (["Right ⌘"], "Right Command"),
        "rightOption": (["Right ⌥"], "Right Option"),
        "fn": (["fn"], "fn")
    ]
    static let defaults: [String: [String: Any]] = [
        "dictate": ["kind": "chord", "code": 49, "modifiers": ["control"]],
        "translate": ["kind": "chord", "code": 49, "modifiers": ["control", "shift"]],
        "pasteLast": ["kind": "chord", "code": 9, "modifiers": ["control", "option"]],
        "undoLast": ["kind": "chord", "code": 6, "modifiers": ["control", "option"]],
        "retryLast": ["kind": "chord", "code": 15, "modifiers": ["control", "option"]],
        "learnCorrection": ["kind": "chord", "code": 37, "modifiers": ["control", "option"]]
    ]

    static let byCode: [Int: KeyInfo] = {
        var map: [Int: KeyInfo] = [:]
        func add(_ code: Int, _ label: String, _ menuKey: String? = nil, _ typing: Bool = true) {
            map[code] = KeyInfo(code: code, label: label, menuKey: menuKey ?? label.lowercased(), typing: typing)
        }
        for (l, c) in [("A",0),("S",1),("D",2),("F",3),("H",4),("G",5),("Z",6),("X",7),("C",8),("V",9),("B",11),("Q",12),
                       ("W",13),("E",14),("R",15),("Y",16),("T",17),("O",31),("U",32),("I",34),("P",35),("L",37),("J",38),("K",40),("N",45),("M",46)] { add(c, l) }
        for (d, c) in [("1",18),("2",19),("3",20),("4",21),("6",22),("5",23),("9",25),("7",26),("8",28),("0",29)] { add(c, d) }
        add(24,"="); add(27,"-"); add(30,"]"); add(33,"["); add(39,"'"); add(41,";"); add(42,"\\"); add(43,","); add(44,"/"); add(47,"."); add(50,"`")
        add(49,"Space"," "); add(48,"Tab","\t"); add(36,"Return","\r"); add(51,"Delete","\u{8}")
        add(117,"⌦",String(UnicodeScalar(NSDeleteFunctionKey)!),false)
        add(115,"Home",String(UnicodeScalar(NSHomeFunctionKey)!),false)
        add(119,"End",String(UnicodeScalar(NSEndFunctionKey)!),false)
        add(116,"Page Up",String(UnicodeScalar(NSPageUpFunctionKey)!),false)
        add(121,"Page Down",String(UnicodeScalar(NSPageDownFunctionKey)!),false)
        add(123,"←",String(UnicodeScalar(NSLeftArrowFunctionKey)!),false)
        add(124,"→",String(UnicodeScalar(NSRightArrowFunctionKey)!),false)
        add(125,"↓",String(UnicodeScalar(NSDownArrowFunctionKey)!),false)
        add(126,"↑",String(UnicodeScalar(NSUpArrowFunctionKey)!),false)
        let fCodes = [(1,122),(2,120),(3,99),(4,118),(5,96),(6,97),(7,98),(8,100),(9,101),(10,109),(11,103),
                      (12,111),(13,105),(14,107),(15,113),(16,106),(17,64),(18,79),(19,80),(20,90)]
        for (n, c) in fCodes {
            let scalar = UnicodeScalar(NSF1FunctionKey + n - 1)!
            add(c, "F\(n)", String(scalar), false)
        }
        return map
    }()

    static func keys(_ sc: [String: Any]) -> [String] {
        if sc["kind"] as? String == "modifier", let k = sc["key"] as? String {
            return modifierKeys[k]?.keys ?? ["?"]
        }
        let mods = (sc["modifiers"] as? [String]) ?? []
        let code = (sc["code"] as? Int) ?? (sc["code"] as? NSNumber)?.intValue ?? 0
        var out = modOrder.filter { mods.contains($0.name) }.map { $0.glyph }
        out.append(byCode[code]?.label ?? "Key \(code)")
        return out
    }

    static func name(_ sc: [String: Any]) -> String {
        if sc["kind"] as? String == "modifier", let k = sc["key"] as? String {
            return modifierKeys[k]?.name ?? "the shortcut"
        }
        let mods = (sc["modifiers"] as? [String]) ?? []
        let code = (sc["code"] as? Int) ?? (sc["code"] as? NSNumber)?.intValue ?? 0
        var out = modOrder.filter { mods.contains($0.name) }.map { $0.word }
        out.append(byCode[code]?.label ?? "Key \(code)")
        return out.joined(separator: "–")
    }

    static func menuEquivalent(_ sc: [String: Any]) -> (String, NSEvent.ModifierFlags)? {
        guard sc["kind"] as? String == "chord" else { return nil }
        let code = (sc["code"] as? Int) ?? (sc["code"] as? NSNumber)?.intValue ?? -1
        guard let info = byCode[code] else { return nil }
        let mods = (sc["modifiers"] as? [String]) ?? []
        var flags: NSEvent.ModifierFlags = []
        for m in modOrder where mods.contains(m.name) { flags.insert(m.flag) }
        return (info.menuKey, flags)
    }

    static func same(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        if a["kind"] as? String == "modifier" {
            return b["kind"] as? String == "modifier" && (a["key"] as? String) == (b["key"] as? String)
        }
        if b["kind"] as? String == "modifier" { return false }
        let ac = (a["code"] as? NSNumber)?.intValue, bc = (b["code"] as? NSNumber)?.intValue
        let am = Set((a["modifiers"] as? [String]) ?? []), bm = Set((b["modifiers"] as? [String]) ?? [])
        return ac == bc && am == bm
    }

    static func check(_ value: Any?, allowModifierKey: Bool) -> Result<[String: Any], NSError> {
        func fail(_ msg: String) -> Result<[String: Any], NSError> {
            .failure(NSError(domain: "DictaitShortcut", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]))
        }
        guard let raw = value as? [String: Any] else { return fail("That shortcut can’t be used.") }
        if raw["kind"] as? String == "modifier" {
            if !allowModifierKey { return fail("This shortcut needs a key with modifiers, such as ⌃⌥V.") }
            if let k = raw["key"] as? String, modifierKeys[k] != nil {
                return .success(["kind": "modifier", "key": k])
            }
            return fail("That key can’t be used.")
        }
        guard raw["kind"] as? String == "chord",
              let codeNum = raw["code"] as? NSNumber,
              let rawMods = raw["modifiers"] as? [Any] else { return fail("That shortcut can’t be used.") }
        let code = codeNum.intValue
        guard let info = byCode[code] else { return fail("That key can’t be used in a shortcut.") }
        let modStrs = rawMods.compactMap { $0 as? String }
        let mods = modOrder.map { $0.name }.filter { modStrs.contains($0) }
        let hasCtrl = mods.contains("control"), hasCmd = mods.contains("command")
        if info.typing && !hasCtrl && !(hasCmd && mods.count > 1) {
            return fail(hasCmd
                ? "Add Control, Option or Shift. Command with one key is taken by apps."
                : "Add Control, or Command with another modifier, so typing still works.")
        }
        let isFn = info.label.hasPrefix("F") && Int(info.label.dropFirst()) != nil
        if !info.typing && !isFn && mods.isEmpty {
            return fail("Add a modifier such as Control or Option.")
        }
        return .success(["kind": "chord", "code": code, "modifiers": mods])
    }

    static func normalize(_ value: Any?) -> [String: [String: Any]] {
        let stored = value as? [String: Any] ?? [:]
        var result = defaults
        for action in actions {
            if case .success(let sc) = check(stored[action], allowModifierKey: action == "dictate") {
                result[action] = sc
            }
        }
        return result
    }

    static func specs(_ shortcuts: [String: [String: Any]], includeEscape: Bool = false) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for action in actions {
            guard let sc = shortcuts[action] else { continue }
            if sc["kind"] as? String == "modifier", let k = sc["key"] as? String {
                out.append(["name": action, "modifierKey": k, "holdMs": Int(kAppHoldToTalkMs)])
            } else {
                let code = (sc["code"] as? NSNumber)?.intValue ?? 0
                let mods = (sc["modifiers"] as? [String]) ?? []
                out.append(["name": action, "code": code, "modifiers": mods])
            }
        }
        if includeEscape {
            out.append(["name": "escape", "code": 53, "modifiers": [String]()])
        }
        return out
    }
}

// MARK: - Settings

enum SettingsStore {
    static let legacyAITone = "Write it as a clear request to an AI assistant: the goal first, then details and constraints. Keep file names, code terms and commands exact."
    static let legacyDocsTone = "Well structured. Use paragraphs, or a list when the content is a list."
    static let defaultTones: [String: String] = [
        "ai": "Keep my exact wording, intent and structure. Preserve file names, code terms, paths and commands accurately. Do not turn prose into bullet points unless I ask.",
        "messaging": "Natural and conversational, keeping my exact words and intent. No greeting or sign-off unless I say one.",
        "email": "Clean sentences and natural paragraphs in my own voice. Keep greetings and sign-offs I say.",
        "code": "Literal and precise. Keep technical terms, file names, commands and identifiers exact. Never rephrase.",
        "docs": "Keep my natural wording and paragraph flow. Do not turn normal sentences into bullet points unless I ask."
    ]
    static let settingKeys = [
        "backend", "language", "cleanup", "cleanupLevel", "cleanupModel", "autoPaste", "smartFormatting",
        "writingStyle", "memoryMode", "learnCorrections", "appearance", "useContext", "voiceEdits",
        "appTones", "tones", "microphone", "setupDone", "autoUpdate", "feedbackSounds", "shortcuts", "whileRecording"
    ]

    static func defaults() -> [String: Any] {
        [
            "backend": "parakeet", "language": "en", "cleanup": false, "cleanupLevel": "light", "cleanupModel": "fast",
            "autoPaste": true, "smartFormatting": false,
            "writingStyle": "Keep my natural tone and wording.", "memoryMode": "notes", "learnCorrections": true,
            "appearance": "system", "useContext": true, "voiceEdits": false, "appTones": true, "microphone": "auto",
            "setupDone": false, "autoUpdate": true, "feedbackSounds": true, "shortcuts": ShortcutUtil.defaults,
            "whileRecording": "pause", "tones": defaultTones,
            "unifiedDefaultApplied": true, "detectedLanguage": "", "configuredLogin": false,
            "promptedAccessibility": false, "dismissedSuggestions": [String]()
        ]
    }

    static func publicSettings(from stored: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for k in settingKeys { if let v = stored[k] { out[k] = v } }
        return out
    }

    static func load() -> [String: Any] {
        var res = defaults()
        let path = AppPaths.settingsFile
        guard FileManager.default.fileExists(atPath: path) else {
            res["shortcuts"] = ShortcutUtil.normalize(nil)
            save(res)
            return res
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              var stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            res["setupDone"] = true
            res["shortcuts"] = ShortcutUtil.normalize(nil)
            return res
        }
        if stored["setupDone"] == nil { stored["setupDone"] = true }
        if let v = stored["whileRecording"] as? String, !["keep", "duck", "pause"].contains(v) { stored.removeValue(forKey: "whileRecording") }
        if let v = stored["backend"] as? String, !["whisper", "whisper-large", "parakeet"].contains(v) { stored.removeValue(forKey: "backend") }
        if let v = stored["cleanupLevel"] as? String, !["light", "balanced", "polish"].contains(v) { stored.removeValue(forKey: "cleanupLevel") }
        if let v = stored["cleanupModel"] as? String, !["fast", "accurate"].contains(v) { stored.removeValue(forKey: "cleanupModel") }
        var tones = defaultTones
        if let rawTones = stored["tones"] as? [String: Any] {
            for (k, v) in rawTones { if let s = v as? String { tones[k] = s } }
        }
        if tones["ai"] == legacyAITone { tones["ai"] = defaultTones["ai"] }
        if tones["docs"] == legacyDocsTone { tones["docs"] = defaultTones["docs"] }
        var migrated = false
        if (stored["unifiedDefaultApplied"] as? Bool) != true, stored["backend"] != nil {
            migrated = true
            if stored["backend"] as? String == "whisper" && stored["language"] as? String == "auto" {
                stored["backend"] = "parakeet"
            }
        }
        for (k, v) in stored { res[k] = v }
        res["unifiedDefaultApplied"] = true
        res["tones"] = tones
        res["shortcuts"] = ShortcutUtil.normalize(stored["shortcuts"])
        if res["backend"] as? String == "parakeet" { res["language"] = "en" }
        if migrated { save(res) }
        return res
    }

    static func save(_ stored: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: stored, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? writeAtomicFile(AppPaths.settingsFile, data: data)
    }

    static func sanitize(_ patch: [String: Any]) -> [String: Any] {
        var clean: [String: Any] = [:]
        func oneOf(_ key: String, _ vals: [String]) {
            if let s = patch[key] as? String, vals.contains(s) { clean[key] = s }
        }
        func flag(_ key: String) {
            if let b = patch[key] as? Bool { clean[key] = b }
        }
        oneOf("backend", ["whisper", "whisper-large", "parakeet"])
        oneOf("cleanupLevel", ["light", "balanced", "polish"])
        oneOf("cleanupModel", ["fast", "accurate"])
        oneOf("language", ["auto", "en", "hi"])
        oneOf("memoryMode", ["notes", "terms", "off"])
        oneOf("appearance", ["system", "light", "dark"])
        oneOf("whileRecording", ["keep", "duck", "pause"])
        for k in ["cleanup", "autoPaste", "smartFormatting", "learnCorrections", "setupDone", "autoUpdate", "feedbackSounds", "useContext", "voiceEdits", "appTones"] { flag(k) }
        if let s = patch["writingStyle"] as? String { clean["writingStyle"] = String(s.prefix(300)) }
        if let s = patch["microphone"] as? String, s.count <= 200 { clean["microphone"] = s }
        if let t = patch["tones"] as? [String: Any] {
            var out: [String: String] = [:]
            for k in ["ai", "messaging", "email", "code", "docs"] {
                if let s = t[k] as? String { out[k] = String(s.prefix(300)) }
            }
            clean["tones"] = out
        }
        return clean
    }
}

// MARK: - Personalization

struct Personalization {
    var vocabulary: [[String: Any]] = []
    var examples: [[String: Any]] = []
    var snippets: [[String: Any]] = []
}

enum PersonalStore {
    static func newID() -> String { UUID().uuidString.uppercased() }

    static func mtime() -> TimeInterval {
        (try? FileManager.default.attributesOfItem(atPath: AppPaths.personalFile)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
    }

    static func load() -> Personalization {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: AppPaths.personalFile)),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return Personalization() }
        var p = Personalization()
        if let raw = obj["vocabulary"] as? [[String: Any]] {
            p.vocabulary = raw.map { e in
                var m = e
                if m["id"] == nil { m["id"] = newID() }
                if m["alias"] == nil { m["alias"] = "" }
                return m
            }
        }
        if let raw = obj["examples"] as? [[String: Any]] { p.examples = raw }
        if let raw = obj["snippets"] as? [[String: Any]] {
            p.snippets = raw.compactMap { e in
                guard let trigger = e["trigger"] as? String, let content = e["content"] as? String else { return nil }
                return ["id": (e["id"] as? String) ?? newID(), "trigger": trigger, "content": content]
            }
        }
        return p
    }

    static func save(_ p: Personalization) throws {
        let obj: [String: Any] = ["vocabulary": p.vocabulary, "examples": p.examples, "snippets": p.snippets]
        var data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])
        data.append(10)
        try writeAtomicFile(AppPaths.personalFile, data: data)
    }

    static func triggerKey(_ trigger: String) -> String {
        let lower = trigger.lowercased()
        var parts: [String] = []
        var cur = ""
        for ch in lower {
            if ch.isLetter || ch.isNumber { cur.append(ch) }
            else if !cur.isEmpty { parts.append(cur); cur = "" }
        }
        if !cur.isEmpty { parts.append(cur) }
        return parts.joined(separator: " ")
    }
}

// MARK: - Recovery

enum RecoveryStore {
    static let keep = 20
    static let maxAgeMs: Double = 7 * 24 * 60 * 60 * 1000
    static let bytesPerSec: Double = 32_000

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id != "pending" && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    static func audioSeconds(bytes: Int, files: Int = 1) -> Double {
        max(0, Double(bytes - 44 * files)) / bytesPerSec
    }

    static func removeFiles(_ files: [String]) {
        for f in files { try? FileManager.default.removeItem(atPath: f) }
    }

    static func recordingFiles(_ id: String) -> [String] {
        guard validID(id) else { return [] }
        let dir = (AppPaths.recovery as NSString).appendingPathComponent(id)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
        return names.map { (dir as NSString).appendingPathComponent($0) }
    }

    static func readMeta(_ id: String) -> [String: Any]? {
        let path = ((AppPaths.recovery as NSString).appendingPathComponent(id) as NSString).appendingPathComponent("recording.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let at = obj["at"] as? NSNumber, let sec = obj["seconds"] as? NSNumber else { return nil }
        return ["id": id, "at": at.doubleValue, "seconds": sec.doubleValue, "reason": (obj["reason"] as? String) ?? "", "translate": (obj["translate"] as? Bool) == true]
    }

    static func writeMeta(_ id: String, at: Double, seconds: Double, reason: String, translate: Bool) throws {
        let path = ((AppPaths.recovery as NSString).appendingPathComponent(id) as NSString).appendingPathComponent("recording.json")
        let data = try JSONSerialization.data(withJSONObject: ["at": at, "seconds": seconds, "reason": reason, "translate": translate])
        try writeAtomicFile(path, data: data)
    }

    static func keepRecording(id: String, files: [String], at: Double, seconds: Double, reason: String, translate: Bool) -> [String: Any]? {
        guard validID(id) else { return nil }
        if let existing = readMeta(id) {
            try? writeMeta(id, at: (existing["at"] as? Double) ?? at, seconds: (existing["seconds"] as? Double) ?? seconds, reason: reason, translate: (existing["translate"] as? Bool) ?? translate)
            var updated = existing
            updated["reason"] = reason
            return updated
        }
        guard !files.isEmpty else { return nil }
        let folder = (AppPaths.recovery as NSString).appendingPathComponent(id)
        AppPaths.ensureDir(folder)
        do {
            for (idx, file) in files.enumerated() {
                let dst = (folder as NSString).appendingPathComponent(String(format: "%05d.wav", idx))
                if FileManager.default.fileExists(atPath: file) {
                    try FileManager.default.moveItem(atPath: file, toPath: dst)
                }
            }
            try writeMeta(id, at: at, seconds: seconds, reason: reason, translate: translate)
            _ = list()
            return ["id": id, "at": at, "seconds": seconds, "reason": reason, "translate": translate]
        } catch {
            return nil
        }
    }

    static func delete(_ id: String) {
        guard validID(id) else { return }
        try? FileManager.default.removeItem(atPath: (AppPaths.recovery as NSString).appendingPathComponent(id))
    }

    static func list() -> [[String: Any]] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: AppPaths.recovery)) ?? []
        let now = nowEpochMs()
        var kept: [[String: Any]] = []
        for name in names where validID(name) {
            if let meta = readMeta(name), now - ((meta["at"] as? Double) ?? 0) <= maxAgeMs, !recordingFiles(name).isEmpty {
                kept.append(meta)
            } else {
                delete(name)
            }
        }
        kept.sort { (($0["at"] as? Double) ?? 0) > (($1["at"] as? Double) ?? 0) }
        if kept.count > keep {
            for old in kept.dropFirst(keep) {
                if let id = old["id"] as? String { delete(id) }
            }
            kept = Array(kept.prefix(keep))
        }
        return kept
    }

    static func recoverInterrupted() {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: AppPaths.pending)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
        var sessions: [String: [String]] = [:]
        let suffixRe = try! NSRegularExpression(pattern: "-(?:\\d{5}|final)$")
        for name in names {
            let base = (name as NSString).deletingPathExtension
            let sid = suffixRe.stringByReplacingMatches(in: base, range: NSRange(base.startIndex..., in: base), withTemplate: "")
            sessions[sid, default: []].append((AppPaths.pending as NSString).appendingPathComponent(name))
        }
        for (sid, files) in sessions {
            var bytes = 0
            var at = nowEpochMs()
            for f in files {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: f) {
                    bytes += (attrs[.size] as? Int) ?? 0
                    if let d = attrs[.modificationDate] as? Date { at = min(at, d.timeIntervalSince1970 * 1000) }
                }
            }
            let sec = audioSeconds(bytes: bytes, files: files.count)
            if sec < 0.5 || keepRecording(id: sid, files: files, at: at, seconds: sec, reason: "Dictait closed before this dictation finished", translate: false) == nil {
                removeFiles(files)
            }
        }
    }
}

// MARK: - App tone classification, context extraction, correction word diff

func classifyAppKind(bundle: String, title: String = "", url: String = "") -> String {
    func matches(_ pattern: String, _ text: String, ci: Bool = false) -> Bool {
        guard !text.isEmpty, let re = try? NSRegularExpression(pattern: pattern, options: ci ? [.caseInsensitive] : []) else { return false }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    if matches("^(com\\.apple\\.Safari|com\\.google\\.Chrome|com\\.brave\\.Browser|company\\.thebrowser\\.(Browser|dia)|org\\.mozilla\\.firefox|com\\.microsoft\\.edgemac|com\\.operasoftware\\.Opera|com\\.vivaldi\\.Vivaldi|ai\\.perplexity\\.comet)$", bundle) {
        let tabURLs = [
            ("ai", "(?:^|//|\\.)(chatgpt\\.com|chat\\.openai\\.com|claude\\.ai|gemini\\.google\\.com|perplexity\\.ai|t3\\.chat|grok\\.com|copilot\\.microsoft\\.com|poe\\.com)\\b"),
            ("email", "(?:^|//|\\.)(mail\\.google\\.com|outlook\\.(?:live|office|office365)\\.com|mail\\.proton\\.me|fastmail\\.com|mail\\.superhuman\\.com|app\\.hey\\.com)\\b"),
            ("messaging", "(?:^|//|\\.)(app\\.slack\\.com|web\\.whatsapp\\.com|discord\\.com|web\\.telegram\\.org|teams\\.microsoft\\.com|messenger\\.com)\\b"),
            ("code", "(?:^|//|\\.)(github\\.com|gitlab\\.com|linear\\.app)\\b"),
            ("docs", "(?:^|//|\\.)(docs\\.google\\.com|notion\\.so|notion\\.site|coda\\.io|paper\\.dropbox\\.com)\\b")
        ]
        if !url.isEmpty { for (k, p) in tabURLs where matches(p, url, ci: true) { return k } }
        let tabTitles = [
            ("ai", "\\b(ChatGPT|Claude|Gemini|Perplexity|Codex|T3 Chat|Grok|Copilot)\\b"),
            ("email", "\\b(Gmail|Outlook|Proton Mail|Fastmail|Superhuman|Hey\\.com)\\b|\\bInbox\\b"),
            ("messaging", "\\b(Slack|WhatsApp|Discord|Messenger|Telegram|Microsoft Teams)\\b"),
            ("docs", "\\b(Google Docs|Notion|Confluence|Coda|Dropbox Paper|Quip)\\b")
        ]
        for (k, p) in tabTitles where matches(p, title, ci: true) { return k }
        return ""
    }
    let apps = [
        ("ai", "^(com\\.openai\\.chat|com\\.openai\\.codex|com\\.anthropic\\.claudefordesktop|com\\.t3tools\\.t3code|com\\.google\\.GeminiMacOS|ai\\.perplexity\\.mac)$"),
        ("messaging", "^(com\\.apple\\.MobileSMS|com\\.tinyspeck\\.slackmacgap|net\\.whatsapp\\.WhatsApp|desktop\\.WhatsApp|com\\.hnc\\.Discord|ru\\.keepcoder\\.Telegram|org\\.telegram\\.desktop|com\\.facebook\\.archon|com\\.microsoft\\.teams2?|us\\.zoom\\.xos|com\\.apple\\.iChat)$"),
        ("email", "^(com\\.apple\\.mail|com\\.microsoft\\.Outlook|com\\.readdle\\.smartemail-Mac|com\\.superhuman\\.electron|it\\.bloop\\.airmail2|com\\.mimestream\\.Mimestream)$"),
        ("code", "^(com\\.microsoft\\.VSCode|com\\.todesktop\\.230313mzl4w4u92|com\\.apple\\.dt\\.Xcode|com\\.jetbrains\\..*|com\\.apple\\.Terminal|com\\.googlecode\\.iterm2|dev\\.warp\\.Warp-Stable|com\\.sublimetext\\.4|dev\\.zed\\.Zed|com\\.exafunction\\.windsurf|com\\.mitchellh\\.ghostty)$"),
        ("docs", "^(com\\.apple\\.Notes|notion\\.id|md\\.obsidian|com\\.microsoft\\.Word|com\\.apple\\.iWork\\.Pages|com\\.apple\\.TextEdit|net\\.shinyfrog\\.bear|com\\.craft\\.craft|com\\.ulyssesapp\\.mac)$")
    ]
    for (k, p) in apps where matches(p, bundle) {
        if k == "code" && matches("✳|\\b(claude|codex|gemini|aider|opencode)\\b", title, ci: true) { return "ai" }
        return k
    }
    return ""
}

func extractContextTerms(from target: [String: Any]?) -> [String] {
    guard let target, (target["secure"] as? Bool) != true else { return [] }
    let generic: Set<String> = ["users","desktop","documents","downloads","projects","code","dev","src","app","lib","out","dist","build","bin","main","index","public","private","var","tmp","home","volumes"]
    var found: [String] = []
    var seen: Set<String> = []
    func push(_ value: String) {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 3, clean.count <= 60, !generic.contains(clean.lowercased()), !seen.contains(clean) else { return }
        seen.insert(clean); found.append(clean)
    }
    if let win = target["window"] as? String, !win.isEmpty,
       let re = try? NSRegularExpression(pattern: "\\b[\\w.-]+\\.(?:ts|tsx|js|jsx|cjs|mjs|py|swift|rs|go|md|json|yml|yaml|css|html|sh|sql)\\b", options: [.caseInsensitive]) {
        for m in re.matches(in: win, range: NSRange(win.startIndex..., in: win)) {
            if let r = Range(m.range, in: win) {
                let s = String(win[r])
                push(s)
                push((s as NSString).deletingPathExtension)
            }
        }
    }
    if let doc = target["document"] as? String, !doc.isEmpty {
        let decoded = doc.hasPrefix("file://") ? (String(doc.dropFirst(7)).removingPercentEncoding ?? doc) : doc
        if decoded.hasPrefix("/") {
            let file = (decoded as NSString).lastPathComponent
            push(file); push((file as NSString).deletingPathExtension)
            var dir = (decoded as NSString).deletingLastPathComponent
            for _ in 0..<3 where !dir.isEmpty && dir != "/" {
                push((dir as NSString).lastPathComponent)
                dir = (dir as NSString).deletingLastPathComponent
            }
            let parent = (decoded as NSString).deletingLastPathComponent
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: parent) {
                for entry in entries.prefix(40) where !entry.hasPrefix(".") && entry != "node_modules" {
                    push(entry)
                    if found.count >= 24 { break }
                }
            }
        }
    }
    return Array(found.prefix(20))
}

func changedWords(original: String, corrected: String) -> [(String, String)] {
    let stopwords: Set<String> = ["the","and","for","that","this","with","from","into","are","was","were","have","has","had","not","but","you","your","our","they","their","she","her","him","his","its","who","what","when","where","why","how","can","could","will","would","should","all","any","some","just","very","too","also","then","than","about","like","well","now","out","use","get","got","make"]
    let re = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}][\\p{L}\\p{N}'’._-]*")
    func tokens(_ s: String) -> [String] {
        re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Range($0.range, in: s).map { String(s[$0]) } }
    }
    let a = tokens(original), b = tokens(corrected)
    var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in stride(from: a.count - 1, through: 0, by: -1) {
        for j in stride(from: b.count - 1, through: 0, by: -1) {
            table[i][j] = a[i].lowercased() == b[j].lowercased() ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
        }
    }
    var pairs: [(String, String)] = []
    var i = 0, j = 0, gapA: [String] = [], gapB: [String] = []
    func flush() {
        if gapB.count == 1 && gapA.count >= 1 && gapA.count <= 3 {
            let target = gapB[0].hasSuffix(".") ? String(gapB[0].dropLast()) : gapB[0]
            let looksLike = target.contains(where: { $0.isUppercase || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" }) ||
                (target.count >= 4 && !stopwords.contains(target.lowercased()))
            if looksLike { pairs.append((gapA.joined(separator: " "), target)) }
        }
        gapA.removeAll(); gapB.removeAll()
    }
    while i < a.count && j < b.count {
        if a[i].lowercased() == b[j].lowercased() { flush(); i += 1; j += 1 }
        else if table[i + 1][j] >= table[i][j + 1] { gapA.append(a[i]); i += 1 }
        else { gapB.append(b[j]); j += 1 }
    }
    gapA.append(contentsOf: a[i...]); gapB.append(contentsOf: b[j...]); flush()
    return pairs
}
