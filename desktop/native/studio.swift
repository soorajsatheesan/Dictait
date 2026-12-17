import Foundation

struct Studio: Codable {
    var phonetic = false
    var developer = false
    var learning = false
    var projects = ""
    var corrections: [String: Int] = [:]
    var blocks: [String: String] = [:]
    static let sections = ["Draft", "Context", "Task", "Requirements", "Constraints", "Output"]
    static let path = AppPaths.support + "/studio.json"

    static func load() -> Studio {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Studio() }
        return value
    }

    func save() throws { try writeAtomicFile(Self.path, data: JSONEncoder().encode(self)) }

    func rules(_ target: [String: Any]?) -> [[String: String]] {
        guard let target, target["secure"] as? Bool != true else { return [] }
        let context = ["document","window","appName","url"].compactMap { target[$0] as? String }
        return projects.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.count <= 100 }),
                  context.contains(where: { $0.localizedCaseInsensitiveContains(parts[0]) }) else { return nil }
            return ["word":parts[2], "alias":parts[1]]
        }
    }

    func appending(_ text: String, to section: String) -> String {
        let previous = blocks[section] ?? ""
        return previous.isEmpty ? text : previous + "\n\n" + text
    }

    static func developerText(_ input: String) -> String {
        let value = input.trimmingCharacters(in: CharacterSet(charactersIn: " .!?\n")).lowercased()
        let commands = ["npm run dev":"npm run dev", "n p m run dev":"npm run dev",
                        "npm install":"npm install", "git status":"git status", "git pull":"git pull"]
        if let command = commands[value] { return command }
        if value.hasPrefix("hex ") {
            let digits = ["zero":"0","one":"1","two":"2","three":"3","four":"4","five":"5",
                          "six":"6","seven":"7","eight":"8","nine":"9","bee":"b","see":"c","eff":"f"]
            var hex = "", twice = false
            for piece in value.dropFirst(4).split(separator: " ") {
                if (piece == "hash" || piece == "#") && hex.isEmpty { continue }
                if piece == "double" && !twice { twice = true; continue }
                let digit = digits[String(piece)] ?? String(piece).replacingOccurrences(of: "#", with: "")
                guard !digit.isEmpty, digit.allSatisfy({ $0.isHexDigit }), !twice || digit.count == 1 else { return input }
                hex += twice ? digit + digit : digit
                twice = false
            }
            if !twice && [3,4,6,8].contains(hex.count) { return "#" + hex.uppercased() }
        }
        let words = value.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let numbers = ["one":1,"two":2,"three":3,"four":4,"five":5,"six":6,"seven":7,"eight":8,"nine":9,
                       "ten":10,"eleven":11,"twelve":12,"thirteen":13,"fourteen":14,"fifteen":15,"sixteen":16,
                       "seventeen":17,"eighteen":18,"nineteen":19,"twenty":20]
        let host = value.replacingOccurrences(of: "local host ", with: "localhost ").replacingOccurrences(of: ",", with: "")
        if host.hasPrefix("localhost ") {
            let portText = String(host.dropFirst(10))
            if portText.hasSuffix(" thousand"), let n = numbers[String(portText.dropLast(9))] {
                return "localhost:\(n * 1000)"
            }
            guard let port = UInt16(portText), port > 0 else { return input }
            return "localhost:\(port)"
        }
        if words.count == 3, ["margin","padding","height","width","gap"].contains(words[0]),
           let n = Int(words[1]) ?? numbers[words[1]], ["pixel","pixels","px"].contains(words[2]) { return "\(words[0]): \(n)px;" }
        for prefix in ["create a function called ", "function named ", "camel case ", "snake case ", "kebab case ", "pascal case ", "file name "] where value.hasPrefix(prefix) {
            var terms = value.dropFirst(prefix.count).split(separator: " ").map(String.init)
            guard !terms.isEmpty, terms.count <= 12, terms.allSatisfy({ $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }) else { return input }
            if prefix == "file name " {
                guard terms.count >= 3, terms[terms.count-2] == "dot" else { return input }
                let ext = terms.removeLast()
                terms.removeLast()
                return terms.joined(separator: "_") + "." + ext
            }
            if prefix == "snake case " { return terms.joined(separator: "_") }
            if prefix == "kebab case " { return terms.joined(separator: "-") }
            let first = terms.removeFirst()
            return (prefix == "pascal case " ? first.capitalized : first) +
                terms.map { $0.capitalized }.joined() + (prefix.contains("function") ? "()" : "")
        }
        return input
    }

    // Only consider a single changed word in an otherwise identical paste.
    static func correction(_ old: String, _ new: String) -> String? {
        let tokens: (String) -> [String] = { $0.split(whereSeparator: { !$0.isLetter }).map(String.init) }
        let a = tokens(old), b = tokens(new)
        guard a.count == b.count else { return nil }
        let changed = zip(a,b).filter { $0 != $1 }
        guard changed.count == 1, let (from,to) = changed.first, (3...40).contains(from.count),
              (3...40).contains(to.count), from.first?.lowercased() == to.first?.lowercased() else { return nil }
        return from.lowercased() + "|" + to
    }
}

extension Studio {
    // Scan only a user-chosen folder, without executing project code or following links.
    static func importNames(_ root: URL) -> String {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return "" }
        let declarations = try! NSRegularExpression(pattern: #"\b(?:func|function|class|struct|interface|enum|def|const)\s+([a-zA-Z][a-zA-Z0-9_]{3,55})"#)
        var names = Set<String>(), total = 0
        let project = root.lastPathComponent
        for case let file as URL in files.prefix(3000) {
            guard let info = try? file.resourceValues(forKeys: keys), info.isSymbolicLink != true else { continue }
            if info.isDirectory == true {
                if ["build","out","dist","node_modules","vendor","target","venv","Pods","DerivedData"].contains(file.lastPathComponent) { files.skipDescendants() }
                continue
            }
            guard info.isRegularFile == true, ["swift","ts","tsx","js","jsx","py","rs","go","java","kt","vue"].contains(file.pathExtension) else { continue }
            names.insert(file.deletingPathExtension().lastPathComponent)
            guard let bytes = info.fileSize, bytes <= 128000, total + bytes <= 3000000,
                  let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
            total += bytes
            for match in declarations.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                names.insert((source as NSString).substring(with: match.range(at: 1)))
            }
        }
        return names.sorted().compactMap { name -> String? in
            guard name.range(of: #"^[a-zA-Z][a-zA-Z0-9_-]{3,55}$"#, options: .regularExpression) != nil else { return nil }
            let alias = name.replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1 $2", options: .regularExpression)
                .replacingOccurrences(of: #"[_-]+"#, with: " ", options: .regularExpression).lowercased()
            return alias.contains(" ") ? "\(project) => \(alias) => \(name)" : nil
        }.prefix(100).joined(separator: "\n")
    }
}
