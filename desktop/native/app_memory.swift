// Native libsqlite3 contextual memory store (100% schema/WAL/FTS5/COMMON parity with
// macos/backend/memory.py and desktop/src/main/archive.ts). Zero Node/V8 or Python required.
import Foundation
import SQLite3

private let SQLITE_TRANSIENT_PTR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// Kept identical to COMMON in macos/backend/memory.py and desktop/src/main/archive.ts.
private let kCommonWords: Set<String> = Set("""
a about actually add after again ah ahh all alright also am an and any anything are as ask at awesome back bad basically be because
been before being both build bureau but by call can check clean close come cool could day definitely did do does done dude each
eight er erm even every everyone everything fine first five for four from get give go going good got great guys had has have he
hello her here hey hi him his hmm hmmm how i if in into is it its just keep kind know last left let like literally little look looks
made make many maybe me mean mess mine more most much my need needed new next nice nine no nope not now number of off oh ohh ok okay
old on one only or other our ours out over please point pretty probably put read really right run said same say second section
sections see send set seven she should show six so someone something soon sooo sort start still stop stuff such sure take tell ten
test than thank thanks that the their them then there these they thing things think third this those three through to today tomorrow
too try turn two uh uhh uhhh um umm ummm up us use very want was we well were what when where which who why will with would write
yeah yep yes yesterday yet you your monday tuesday wednesday thursday friday saturday sunday
""".split(whereSeparator: { $0.isWhitespace }).map(String.init))

private let kFillerRe = try! NSRegularExpression(pattern: "^(?:u+h+|u+m+|h+m+|s+o+|a+h+|o+h+|e+r+m*|y+e+a+h*|([a-z])\\1{2,})$", options: [.caseInsensitive])
private let kWordRe = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}\\p{M}']+")

private final class CompactDictionary {
    static let shared = CompactDictionary()
    private let lock = NSLock()
    private var loaded = false
    private var data = Data()

    private func loadLocked() {
        if loaded { return }
        loaded = true
        guard let raw = try? Data(contentsOf: URL(fileURLWithPath: "/usr/share/dict/words"), options: .mappedIfSafe) else { return }
        var starts: [Int] = []
        var lens: [Int] = []
        starts.reserveCapacity(max(1024, raw.count / 8))
        lens.reserveCapacity(max(1024, raw.count / 8))
        var total = 0
        var outOfOrder = 0
        raw.withUnsafeBytes { buf in
            guard let base = buf.bindMemory(to: UInt8.self).baseAddress else { return }
            func cmp(_ a: Int, _ al: Int, _ b: Int, _ bl: Int) -> Int {
                let n = min(al, bl)
                if n > 0 {
                    let r = Int(memcmp(base.advanced(by: a), base.advanced(by: b), n))
                    if r != 0 { return r }
                }
                return al - bl
            }
            var s = 0
            for i in 0...raw.count {
                if i != raw.count && base[i] != 10 { continue }
                let len = i - s
                if len > 0 && base[s] >= 97 && base[s] <= 122 {
                    var ok = true
                    for j in s..<i where base[j] < 32 || base[j] > 126 { ok = false; break }
                    if ok {
                        if let ps = starts.last, let pl = lens.last, cmp(ps, pl, s, len) > 0 { outOfOrder += 1 }
                        starts.append(s); lens.append(len); total += len + 1
                    }
                }
                s = i + 1
            }
            if outOfOrder > 0 && outOfOrder <= 256 {
                for i in 1..<starts.count {
                    let si = starts[i], li = lens[i]
                    if cmp(starts[i - 1], lens[i - 1], si, li) <= 0 { continue }
                    var j = i - 1
                    while j >= 0 && cmp(starts[j], lens[j], si, li) > 0 {
                        starts[j + 1] = starts[j]; lens[j + 1] = lens[j]; j -= 1
                    }
                    starts[j + 1] = si; lens[j + 1] = li
                }
            } else if outOfOrder > 256 {
                let order = (0..<starts.count).sorted { cmp(starts[$0], lens[$0], starts[$1], lens[$1]) < 0 }
                starts = order.map { starts[$0] }; lens = order.map { lens[$0] }
            }
            guard total > 0 else { return }
            var out = Data(count: total - 1)
            out.withUnsafeMutableBytes { ob in
                guard let dst = ob.bindMemory(to: UInt8.self).baseAddress else { return }
                var pos = 0
                for i in 0..<starts.count {
                    if i > 0 { dst[pos] = 10; pos += 1 }
                    memcpy(dst.advanced(by: pos), base.advanced(by: starts[i]), lens[i])
                    pos += lens[i]
                }
            }
            self.data = out
        }
    }

    func contains(_ word: String) -> Bool {
        guard !word.isEmpty, word.allSatisfy({ $0.isASCII }) else { return false }
        lock.lock()
        loadLocked()
        let buf = data
        lock.unlock()
        guard !buf.isEmpty else { return false }
        func has(_ needle: String) -> Bool {
            needle.withCString { cstr in
                let nLen = strlen(cstr)
                return buf.withUnsafeBytes { raw in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                    var lo = 0, hi = buf.count
                    while lo < hi {
                        let mid = (lo + hi) >> 1
                        var start = mid
                        while start > 0 && base[start - 1] != 10 { start -= 1 }
                        var end = mid
                        while end < buf.count && base[end] != 10 { end += 1 }
                        let eLen = end - start
                        let m = min(eLen, nLen)
                        var cmp = m > 0 ? Int(memcmp(base.advanced(by: start), cstr, m)) : 0
                        if cmp == 0 { cmp = eLen - nLen }
                        if cmp == 0 { return true }
                        if cmp < 0 { lo = end + 1 } else { hi = start > 0 ? start - 1 : 0 }
                    }
                    return false
                }
            }
        }
        if has(word) { return true }
        var stems: [String] = []
        if word.hasSuffix("ies") && word.count >= 5 { stems.append(String(word.dropLast(3)) + "y") }
        if word.hasSuffix("es") && word.count >= 5 { stems.append(String(word.dropLast(2))) }
        if word.hasSuffix("s") && word.count >= 4 { stems.append(String(word.dropLast(1))) }
        if word.hasSuffix("ed") && word.count >= 5 {
            stems.append(String(word.dropLast(2)))
            stems.append(String(word.dropLast(1)))
        }
        if word.hasSuffix("ing") && word.count >= 6 {
            stems.append(String(word.dropLast(3)))
            stems.append(String(word.dropLast(3)) + "e")
        }
        return stems.contains { $0.count >= 3 && has($0) }
    }
}

private func isFiller(_ word: String) -> Bool {
    if kCommonWords.contains(word) { return true }
    return kFillerRe.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)) != nil
}

private func nameLike(_ term: String) -> Bool {
    let raw = kWordRe.matches(in: term, range: NSRange(term.startIndex..., in: term)).compactMap { Range($0.range, in: term).map { String(term[$0]) } }
    let parts = raw.map { $0.lowercased() }
    if parts.isEmpty || parts.allSatisfy(isFiller) { return false }
    func ordinary(_ w: String) -> Bool { isFiller(w) || CompactDictionary.shared.contains(w) }
    if parts.count == 1 { return !ordinary(parts[0]) }
    if parts.contains(where: { !ordinary($0) }) { return true }
    let alpha = raw.filter { $0.contains(where: { $0.isLetter }) }
    return !alpha.isEmpty && !parts.contains(where: isFiller) && alpha.allSatisfy { ch in
        guard let first = ch.first else { return false }
        return first.isUppercase || !first.isASCII
    }
}

private func spellingWorthy(_ term: String, kind: String) -> Bool {
    if kind == "topic" { return false }
    if kind == "person" {
        let raw = kWordRe.matches(in: term, range: NSRange(term.startIndex..., in: term)).compactMap { Range($0.range, in: term).map { String(term[$0]) } }
        let alpha = raw.filter { $0.contains(where: { $0.isLetter }) }
        return !alpha.isEmpty && !raw.contains(where: { isFiller($0.lowercased()) }) && alpha.allSatisfy { w in
            guard let f = w.first else { return false }
            return f.isUppercase || !f.isASCII
        }
    }
    return nameLike(term)
}

private func fallbackEntities(_ text: String) -> [String] {
    let sentRe = try! NSRegularExpression(pattern: "(?<=[.!?\\n])\\s+")
    let alphaRe = try! NSRegularExpression(pattern: "\\b[A-Za-z]{2,}\\b")
    let candRe = try! NSRegularExpression(pattern: "\\b(?:[A-Z][a-zA-Z0-9]+(?:\\s+[A-Z][a-zA-Z0-9]+){0,2}|[a-z]+[A-Z][a-zA-Z0-9]*)\\b")
    var sentences: [String] = []
    var last = text.startIndex
    for m in sentRe.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        if let r = Range(m.range, in: text) {
            sentences.append(String(text[last..<r.lowerBound]))
            last = r.upperBound
        }
    }
    sentences.append(String(text[last...]))
    var candidates: [String] = []
    var seen: Set<String> = []
    for sentence in sentences {
        let ns = NSRange(sentence.startIndex..., in: sentence)
        let alpha = alphaRe.matches(in: sentence, range: ns).dropFirst().compactMap { Range($0.range, in: sentence).map { String(sentence[$0]) } }
        if alpha.count >= 5 {
            let titled = alpha.filter { $0.first?.isUppercase == true && $0 != $0.uppercased() }.count
            if Double(titled) / Double(alpha.count) >= 0.8 { continue }
        }
        for m in candRe.matches(in: sentence, range: ns) {
            guard let r = Range(m.range, in: sentence) else { continue }
            var words = sentence[r].split(whereSeparator: { $0.isWhitespace }).map(String.init)
            while let f = words.first, isFiller(f.lowercased()) { words.removeFirst() }
            while let l = words.last, isFiller(l.lowercased()) { words.removeLast() }
            if !words.isEmpty {
                let joined = words.joined(separator: " ")
                if !seen.contains(joined) { seen.insert(joined); candidates.append(joined) }
            }
        }
    }
    return Array(candidates.filter { $0.count > 1 && $0.count <= 80 && nameLike($0) }.prefix(24))
}

final class NativeMemory {
    static let shared = NativeMemory()
    private let lock = NSLock()
    private var roDb: OpaquePointer?
    private var rwDb: OpaquePointer?
    private var cachedVersion: Int64 = -1
    private var cachedArchive: [String: Any]?
    private var hasWorthy = false

    private func exec(_ db: OpaquePointer, _ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func colString(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: c)
    }

    private func openROLocked() -> OpaquePointer? {
        let path = AppPaths.memoryDB
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        if let roDb { return roDb }
        var db: OpaquePointer?
        // On macOS libsqlite3, opening a cleanly-checkpointed WAL DB (no -wal/-shm yet) with
        // SQLITE_OPEN_READONLY succeeds on open/PRAGMA data_version, then fails SELECT with
        // SQLITE_CANTOPEN (14). Open READWRITE with PRAGMA query_only = ON instead (keeping a
        // separate connection from rwDb so PRAGMA data_version tracks commits), falling back to
        // READONLY only when the database file is not writable.
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let opened = db {
            sqlite3_busy_timeout(opened, 1000)
            exec(opened, "PRAGMA query_only = ON")
            roDb = opened
            cachedVersion = -1
            hasWorthy = false
            return opened
        }
        if let db { sqlite3_close(db) }
        db = nil
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let opened = db {
            sqlite3_busy_timeout(opened, 1000)
            roDb = opened
            cachedVersion = -1
            hasWorthy = false
            return opened
        }
        if let db { sqlite3_close(db) }
        return nil
    }

    private func openRWLocked() -> OpaquePointer? {
        if let rwDb { return rwDb }
        AppPaths.ensureDir(AppPaths.support)
        let path = AppPaths.memoryDB
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        exec(db, """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA temp_store = MEMORY;
            PRAGMA busy_timeout = 5000;
            PRAGMA foreign_keys = ON;
            CREATE TABLE IF NOT EXISTS terms (
                id INTEGER PRIMARY KEY, term TEXT NOT NULL, normalized TEXT NOT NULL UNIQUE,
                kind TEXT NOT NULL DEFAULT 'term', uses INTEGER NOT NULL DEFAULT 1,
                last_used REAL NOT NULL, language TEXT, worthy INTEGER
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS term_search USING fts5(term, tokenize='unicode61');
            CREATE TABLE IF NOT EXISTS links (
                source INTEGER REFERENCES terms(id), target INTEGER REFERENCES terms(id),
                weight INTEGER NOT NULL DEFAULT 1, PRIMARY KEY(source, target), CHECK(source < target)
            );
            CREATE TABLE IF NOT EXISTS notes (
                id TEXT PRIMARY KEY, body TEXT NOT NULL, created REAL NOT NULL, language TEXT
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS note_search USING fts5(id UNINDEXED, body, tokenize='unicode61');
            CREATE TABLE IF NOT EXISTS note_terms (
                note_id TEXT REFERENCES notes(id) ON DELETE CASCADE,
                term_id INTEGER REFERENCES terms(id), PRIMARY KEY(note_id, term_id)
            );
            CREATE INDEX IF NOT EXISTS idx_links_target ON links(target);
            CREATE INDEX IF NOT EXISTS idx_note_terms_term ON note_terms(term_id);
            CREATE INDEX IF NOT EXISTS idx_notes_created ON notes(created DESC);
            CREATE INDEX IF NOT EXISTS idx_terms_rank ON terms(uses DESC, last_used DESC);
            CREATE INDEX IF NOT EXISTS idx_terms_recent ON terms(last_used DESC, uses DESC);
        """)
        var foundWorthy = false
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(terms)", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if colString(stmt, 1) == "worthy" { foundWorthy = true; break }
            }
            sqlite3_finalize(stmt)
        }
        if !foundWorthy { exec(db, "ALTER TABLE terms ADD COLUMN worthy INTEGER") }
        hasWorthy = true
        backfillWorthyLocked(db)
        rwDb = db
        return db
    }

    private func backfillWorthyLocked(_ db: OpaquePointer) {
        var stmt: OpaquePointer?
        var nulls: [(Int64, String, String)] = []
        if sqlite3_prepare_v2(db, "SELECT id, term, kind FROM terms WHERE worthy IS NULL", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                nulls.append((sqlite3_column_int64(stmt, 0), colString(stmt, 1), colString(stmt, 2)))
            }
            sqlite3_finalize(stmt)
        }
        if !nulls.isEmpty {
            exec(db, "BEGIN IMMEDIATE")
            stmt = nil
            if sqlite3_prepare_v2(db, "UPDATE terms SET worthy=? WHERE id=?", -1, &stmt, nil) == SQLITE_OK {
                for (id, term, kind) in nulls {
                    sqlite3_bind_int(stmt, 1, spellingWorthy(term, kind: kind) ? 1 : 0)
                    sqlite3_bind_int64(stmt, 2, id)
                    sqlite3_step(stmt)
                    sqlite3_reset(stmt)
                }
                sqlite3_finalize(stmt)
            }
            exec(db, "COMMIT")
            cachedArchive = nil
            cachedVersion = -1
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if let roDb { sqlite3_close(roDb); self.roDb = nil }
        cachedArchive = nil; cachedVersion = -1; hasWorthy = false
        if let rwDb {
            exec(rwDb, "PRAGMA wal_checkpoint(TRUNCATE)")
            sqlite3_close(rwDb)
            self.rwDb = nil
        }
    }

    func getStats() -> (terms: Int, links: Int, notes: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openROLocked() else { return (0, 0, 0) }
        func count(_ table: String) -> Int {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(db, "SELECT count(*) FROM \(table)", -1, &stmt, nil) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW {
                return Int(sqlite3_column_int64(stmt, 0))
            }
            return 0
        }
        return (count("terms"), count("links"), count("notes"))
    }

    func readRecentSaved(beforeMs: Double) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openROLocked() else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT body, created FROM notes WHERE created < ? ORDER BY created DESC, rowid DESC LIMIT 2", -1, &stmt, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_double(stmt, 1, beforeMs / 1000.0)
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(["text": colString(stmt, 0), "at": sqlite3_column_double(stmt, 1) * 1000.0, "app": ""])
        }
        return out
    }

    func readArchive() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openROLocked() else { return ["notes": [], "terms": [], "links": [], "error": ""] }
        var stmt: OpaquePointer?
        var version: Int64 = -2
        if sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &stmt, nil) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW {
            version = sqlite3_column_int64(stmt, 0)
        }
        sqlite3_finalize(stmt); stmt = nil
        if let cached = cachedArchive, version == cachedVersion, version >= 0 { return cached }
        if !hasWorthy {
            if sqlite3_prepare_v2(db, "PRAGMA table_info(terms)", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if colString(stmt, 1) == "worthy" { hasWorthy = true; break }
                }
            }
            sqlite3_finalize(stmt); stmt = nil
        }
        var noteTerms: [String: [Int64]] = [:]
        if sqlite3_prepare_v2(db, "SELECT note_id, term_id FROM note_terms", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                noteTerms[colString(stmt, 0), default: []].append(sqlite3_column_int64(stmt, 1))
            }
        }
        sqlite3_finalize(stmt); stmt = nil
        var terms: [[String: Any]] = []
        var kept: Set<Int64> = []
        var sawNullWorthy = false
        let termSQL = hasWorthy
            ? "SELECT id, term, kind, uses, worthy FROM terms ORDER BY uses DESC, last_used DESC"
            : "SELECT id, term, kind, uses, NULL FROM terms ORDER BY uses DESC, last_used DESC"
        if sqlite3_prepare_v2(db, termSQL, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let term = colString(stmt, 1)
                let kind = colString(stmt, 2)
                let uses = sqlite3_column_int64(stmt, 3)
                let keep: Bool
                if sqlite3_column_type(stmt, 4) != SQLITE_NULL {
                    keep = sqlite3_column_int(stmt, 4) == 1
                } else {
                    sawNullWorthy = true
                    keep = spellingWorthy(term, kind: kind)
                }
                if keep {
                    kept.insert(id)
                    terms.append(["id": id, "name": term, "kind": kind, "mentions": uses])
                }
            }
        }
        sqlite3_finalize(stmt); stmt = nil
        var notes: [[String: Any]] = []
        if sqlite3_prepare_v2(db, "SELECT id, body, created, language FROM notes ORDER BY created DESC", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = colString(stmt, 0)
                let tIds = (noteTerms[id] ?? []).filter { kept.contains($0) }
                notes.append(["id": id, "body": colString(stmt, 1), "created": sqlite3_column_double(stmt, 2) * 1000.0, "language": colString(stmt, 3), "terms": tIds])
            }
        }
        sqlite3_finalize(stmt); stmt = nil
        var links: [[String: Any]] = []
        if sqlite3_prepare_v2(db, "SELECT source, target, weight FROM links", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let s = sqlite3_column_int64(stmt, 0), t = sqlite3_column_int64(stmt, 1), w = sqlite3_column_int64(stmt, 2)
                if kept.contains(s) && kept.contains(t) { links.append(["source": s, "target": t, "weight": w]) }
            }
        }
        sqlite3_finalize(stmt)
        if sawNullWorthy, let rw = openRWLocked() {
            // Persist the computed worthy flag once so future cold reads skip loading /usr/share/dict/words.
            backfillWorthyLocked(rw)
            var dvStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &dvStmt, nil) == SQLITE_OK && sqlite3_step(dvStmt) == SQLITE_ROW {
                version = sqlite3_column_int64(dvStmt, 0)
            }
            sqlite3_finalize(dvStmt)
        }
        let archive: [String: Any] = ["notes": notes, "terms": terms, "links": links, "error": ""]
        cachedArchive = archive
        cachedVersion = version
        return archive
    }

    func saveDictation(text: String, language: String, mode: String) -> Int? {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, mode != "off" else { return nil }
        let entities = fallbackEntities(body)
        let now = Date().timeIntervalSince1970
        lock.lock()
        guard let db = openRWLocked() else { lock.unlock(); return nil }
        var ids: [(id: Int64, term: String)] = []
        var noteID: String?
        exec(db, "BEGIN IMMEDIATE")
        var sel: OpaquePointer?, upd: OpaquePointer?, ins: OpaquePointer?, insFts: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT id FROM terms WHERE normalized=?", -1, &sel, nil)
        sqlite3_prepare_v2(db, "UPDATE terms SET uses=uses+1, last_used=?, language=COALESCE(?,language), worthy=1 WHERE id=?", -1, &upd, nil)
        sqlite3_prepare_v2(db, "INSERT INTO terms(term,normalized,kind,last_used,language,worthy) VALUES(?,?,?,?,?,1)", -1, &ins, nil)
        sqlite3_prepare_v2(db, "INSERT INTO term_search(rowid,term) VALUES(?,?)", -1, &insFts, nil)
        var seen: Set<Int64> = []
        for term in entities {
            let key = term.lowercased()
            sqlite3_bind_text(sel, 1, key, -1, SQLITE_TRANSIENT_PTR)
            let tid: Int64
            if sqlite3_step(sel) == SQLITE_ROW {
                tid = sqlite3_column_int64(sel, 0)
                sqlite3_bind_double(upd, 1, now)
                sqlite3_bind_text(upd, 2, language, -1, SQLITE_TRANSIENT_PTR)
                sqlite3_bind_int64(upd, 3, tid)
                sqlite3_step(upd); sqlite3_reset(upd)
            } else {
                sqlite3_bind_text(ins, 1, term, -1, SQLITE_TRANSIENT_PTR)
                sqlite3_bind_text(ins, 2, key, -1, SQLITE_TRANSIENT_PTR)
                sqlite3_bind_text(ins, 3, "term", -1, SQLITE_TRANSIENT_PTR)
                sqlite3_bind_double(ins, 4, now)
                sqlite3_bind_text(ins, 5, language, -1, SQLITE_TRANSIENT_PTR)
                sqlite3_step(ins); sqlite3_reset(ins)
                tid = sqlite3_last_insert_rowid(db)
                sqlite3_bind_int64(insFts, 1, tid)
                sqlite3_bind_text(insFts, 2, term, -1, SQLITE_TRANSIENT_PTR)
                sqlite3_step(insFts); sqlite3_reset(insFts)
            }
            sqlite3_reset(sel)
            if !seen.contains(tid) { seen.insert(tid); ids.append((tid, term)) }
        }
        sqlite3_finalize(sel); sqlite3_finalize(upd); sqlite3_finalize(ins); sqlite3_finalize(insFts)
        if ids.count > 1 {
            let ordered = ids.sorted { $0.id < $1.id }
            var insLink: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO links(source,target) VALUES(?,?) ON CONFLICT(source,target) DO UPDATE SET weight=weight+1", -1, &insLink, nil)
            for i in 0..<ordered.count {
                for j in (i + 1)..<ordered.count {
                    sqlite3_bind_int64(insLink, 1, ordered[i].id)
                    sqlite3_bind_int64(insLink, 2, ordered[j].id)
                    sqlite3_step(insLink); sqlite3_reset(insLink)
                }
            }
            sqlite3_finalize(insLink)
        }
        if mode == "notes" {
            let nid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            noteID = nid
            var insN: OpaquePointer?, insNF: OpaquePointer?, insNT: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO notes VALUES(?,?,?,?)", -1, &insN, nil)
            sqlite3_bind_text(insN, 1, nid, -1, SQLITE_TRANSIENT_PTR)
            sqlite3_bind_text(insN, 2, body, -1, SQLITE_TRANSIENT_PTR)
            sqlite3_bind_double(insN, 3, now)
            sqlite3_bind_text(insN, 4, language, -1, SQLITE_TRANSIENT_PTR)
            sqlite3_step(insN); sqlite3_finalize(insN)
            sqlite3_prepare_v2(db, "INSERT INTO note_search(id,body) VALUES(?,?)", -1, &insNF, nil)
            sqlite3_bind_text(insNF, 1, nid, -1, SQLITE_TRANSIENT_PTR)
            sqlite3_bind_text(insNF, 2, body, -1, SQLITE_TRANSIENT_PTR)
            sqlite3_step(insNF); sqlite3_finalize(insNF)
            if !ids.isEmpty {
                sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO note_terms VALUES(?,?)", -1, &insNT, nil)
                for item in ids {
                    sqlite3_bind_text(insNT, 1, nid, -1, SQLITE_TRANSIENT_PTR)
                    sqlite3_bind_int64(insNT, 2, item.id)
                    sqlite3_step(insNT); sqlite3_reset(insNT)
                }
                sqlite3_finalize(insNT)
            }
        }
        exec(db, "COMMIT")
        cachedArchive = nil; cachedVersion = -1
        var count = 0
        var cStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT count(*) FROM terms", -1, &cStmt, nil) == SQLITE_OK && sqlite3_step(cStmt) == SQLITE_ROW {
            count = Int(sqlite3_column_int64(cStmt, 0))
        }
        sqlite3_finalize(cStmt)
        lock.unlock()

        if let nid = noteID {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd HH-mm-ss"
            let title = fmt.string(from: Date(timeIntervalSince1970: now))
            let links = ids.map { item -> String in
                let bad = CharacterSet(charactersIn: "/\\:*?\"<>|#[]").union(.controlCharacters)
                let safe = item.term.components(separatedBy: bad).joined(separator: "_").trimmingCharacters(in: CharacterSet(charactersIn: " ."))
                return "[[\(safe.isEmpty ? "Term" : String(safe.prefix(70)))-\(item.id)]]"
            }.joined(separator: " ")
            let md = "# Dictation \(title)\n\n\(body)\n\n\(links)\n\nLanguage: \(language.isEmpty ? "unknown" : language)\n"
            let file = (AppPaths.notes as NSString).appendingPathComponent("Dictation \(title)-\(nid.prefix(8)).md")
            try? writeAtomicFile(file, data: Data(md.utf8))
        }
        return count
    }
}
