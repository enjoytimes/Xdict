import Foundation
import SQLite3

/// Offline English–Chinese reference data from ECDICT (https://github.com/skywind3000/ECDICT, MIT).
/// Used as reference terms for the model and for exam tags; its glosses mix in rare and archaic senses,
/// so they are not shown verbatim.
struct ECDictEntry: Equatable {
    let word: String
    /// One line per part of speech, e.g. "n. 记录, 履历, 唱片". Domain-tagged lines like "[医] …" are dropped.
    let translations: [String]
    /// Display names, e.g. ["四级", "六级", "雅思"].
    let tags: [String]
    /// Collins frequency band, 0–5.
    let collinsStars: Int
    let oxford3000: Bool
    /// Base form for inflections, e.g. "run" for "running". `ECDict.resolve` uses it only for bare inflections.
    let lemma: String?
    /// Every base form the row names, even for words with their own standing: "saw" → see, "left" → leave.
    var baseForms: [String] = []
    /// A gloss Dict wrote (scripts/ecdict-fixes.tsv, ecdict-additions.tsv): it stands on its own.
    var curated = false

    /// Set by a source that knows whether the word has an entry of its own (Apple's dictionaries); ECDICT infers it
    /// from stars, the Oxford 3000 and curation.
    var inflectionOnly: Bool?

    var isBareInflection: Bool { inflectionOnly ?? (collinsStars == 0 && !oxford3000 && !curated) }
}

/// The default preserves SQLite's existing tuning; extensions opt in before either singleton opens.
enum ECDictResourceProfile: Equatable, Sendable {
    case standard, constrained
}

enum ECDictSQLite {
    /// Startup configuration only: changing this does not reconfigure an already-open connection.
    static var resourceProfile: ECDictResourceProfile = .standard

    struct Failure: LocalizedError {
        let code: Int32
        var errorDescription: String? { "无法打开本地词典（SQLite \(code)）" }
    }

    /// Both dictionary readers use their own read-only connection and the same opening protocol.
    static func open(url: URL, profile: ECDictResourceProfile) throws -> OpaquePointer {
        var connection: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READONLY, nil)
        guard code == SQLITE_OK, let db = connection else {
            sqlite3_close(connection)
            throw Failure(code: code)
        }
        do {
            try configure(db, profile: profile)
            return db
        } catch {
            sqlite3_close(db)
            throw error
        }
    }

    static func configure(_ db: OpaquePointer, profile: ECDictResourceProfile) throws {
        guard profile == .constrained else { return }
        // A KiB budget per connection, not a page count or a process-wide memory limit. Never alter the
        // bundled database's journal mode or create sidecar files beside its signed resources.
        let code = sqlite3_exec(db, "PRAGMA mmap_size = 0; PRAGMA cache_size = -512; PRAGMA query_only = ON;", nil, nil, nil)
        guard code == SQLITE_OK else { throw Failure(code: code) }
    }
}

@MainActor
final class ECDict {
    static let shared = ECDict()

    /// Where the database is: the app's own resources, unless the platform says otherwise before first use (an
    /// iPhone Action extension reads its containing app's copy rather than carry 42 MB of its own).
    nonisolated(unsafe) static var databaseURL: URL? = Bundle.main.url(forResource: "ecdict", withExtension: "sqlite")

    private var db: OpaquePointer?
    private var lookupStmt: OpaquePointer?
    private var existsStmt: OpaquePointer?
    private nonisolated static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private convenience init() {
        self.init(url: Self.databaseURL, profile: ECDictSQLite.resourceProfile)
    }

    init(url: URL?, profile: ECDictResourceProfile) {
        guard let url, let connection = try? ECDictSQLite.open(url: url, profile: profile) else { return }
        db = connection
        sqlite3_prepare_v2(db, "SELECT word, translation, tag, collins, oxford, exchange, curated FROM ecdict WHERE word = ?1", -1, &lookupStmt, nil)
        sqlite3_prepare_v2(db, "SELECT 1 FROM ecdict WHERE word = ?1", -1, &existsStmt, nil)
    }

    deinit {
        sqlite3_finalize(lookupStmt)
        sqlite3_finalize(existsStmt)
        sqlite3_close_v2(db)
    }

    var isAvailable: Bool { db != nil }

    /// The entry to show for `word`, and the base form MW may answer with.
    /// A bare inflection row ("allowing": no stars, not in the Oxford 3000) defers to its base form; a word with
    /// its own standing ("sophisticated", 3 stars) keeps its own row even though ECDICT also lists it as a participle.
    func resolve(_ word: String) -> (entry: ECDictEntry?, lemma: String?) {
        guard let own = lookup(word) else { return (nil, nil) }
        guard let lemma = own.lemma, own.isBareInflection, let base = lookup(lemma) else { return (own, nil) }
        return (base, lemma)
    }

    /// The forms to try in order: as written, then with diacritics folded ("café" → "cafe"), since ECDICT
    /// mostly spells loanwords without them.
    nonisolated static func lookupKeys(for word: String) -> [String] {
        let folded = word.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US"))
        return folded == word ? [word] : [word, folded]
    }

    func lookup(_ word: String) -> ECDictEntry? {
        for key in Self.lookupKeys(for: word) {
            if let entry = lookupExact(key) { return entry }
        }
        return nil
    }

    func hasEntry(_ word: String) -> Bool {
        guard let stmt = existsStmt, !word.isEmpty else { return false }
        for key in Self.lookupKeys(for: word) {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, key, -1, Self.transient)
            if sqlite3_step(stmt) == SQLITE_ROW {
                sqlite3_reset(stmt)
                return true
            }
        }
        sqlite3_reset(stmt)
        return false
    }

    private func lookupExact(_ word: String) -> ECDictEntry? {
        guard let stmt = lookupStmt else { return nil }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        sqlite3_bind_text(stmt, 1, word, -1, Self.transient)
        defer { sqlite3_reset(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        return Self.entry(word: text(0), translation: text(1), tag: text(2),
                          collins: Int(sqlite3_column_int(stmt, 3)), oxford: sqlite3_column_int(stmt, 4) != 0, exchange: text(5),
                          curated: sqlite3_column_int(stmt, 6) != 0)
    }

    nonisolated static func entry(word: String, translation: String, tag: String, collins: Int, oxford: Bool, exchange: String,
                                  curated: Bool = false) -> ECDictEntry {
        let all = translation.components(separatedBy: "\\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Domain lines ("[计] …") go, unless they are all there is ("machine learning": "[计] 机器学习"); then their tag goes.
        let general = all.filter { !$0.hasPrefix("[") }
        let lines = !general.isEmpty ? general
            : all.map { $0.replacingOccurrences(of: #"^\[[^\]]*\]\s*"#, with: "", options: .regularExpression) }.filter { !$0.isEmpty }
        // The gloss names the base form ("do的第三人称单数形式"); prefer it over exchange's "0:" field, which can
        // be wrong ("does" → "0:doe", the deer).
        // ECDICT separates lines with a literal "\\n"; matching across it would read "\\nsee的过去式" as "nsee".
        // Also with the part of speech between ("deer的名词复数").
        let mentioned = translation.components(separatedBy: "\\n").lazy.compactMap { $0.firstMatch(of: #/([A-Za-z][A-Za-z'\-]*)的(?:名词|动词|形容词|副词)?(?:过去式|过去分词|现在分词|复数|第三人称单数|比较级|最高级)/#)
            .map { String($0.1) } }.first
        let exchanged = exchange.split(separator: "/").first { $0.hasPrefix("0:") }.map { String($0.dropFirst(2)) }
        let lemma = mentioned ?? exchanged
        // Exchange's base only when the gloss names none: where both name one, the gloss is right.
        let bases = [mentioned ?? exchanged].compactMap { $0?.lowercased() }.filter { $0 != word.lowercased() }
        return ECDictEntry(word: word, translations: lines, tags: tag.split(separator: " ").compactMap { tagNames[String($0)] },
                           collinsStars: collins, oxford3000: oxford, lemma: lemma.flatMap { $0 == word ? nil : $0 },
                           baseForms: bases, curated: curated)
    }

    private nonisolated static let tagNames: [String: String] = [
        "zk": "中考", "gk": "高考", "cet4": "四级", "cet6": "六级", "ky": "考研", "toefl": "托福", "ielts": "雅思", "gre": "GRE",
    ]
}

extension ECDict {
    /// Whether ECDICT lists `word`, in any case. Safe off the main actor (capture runs there): it uses a
    /// connection of its own. False for everything when ECDICT isn't bundled.
    nonisolated static func isWord(_ word: String) -> Bool {
        lookupKeys(for: word).contains { ECDictWords.shared.contains($0) }
    }
}

final class ECDictWords: @unchecked Sendable {
    static let shared = ECDictWords(url: ECDict.databaseURL, profile: ECDictSQLite.resourceProfile)
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var containsStmt: OpaquePointer?
    private var curatedStmt: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL?, profile: ECDictResourceProfile = .standard) {
        guard let url, let connection = try? ECDictSQLite.open(url: url, profile: profile) else { return }
        db = connection
        sqlite3_prepare_v2(db, "SELECT 1 FROM ecdict WHERE word = ?1", -1, &containsStmt, nil)
        sqlite3_prepare_v2(db, """
            SELECT 1 FROM ecdict e WHERE e.word = ?1 AND (e.curated = 1 OR (
                instr('/' || e.exchange || '/', '/0:') > 0 AND EXISTS (
                    SELECT 1 FROM ecdict b WHERE b.curated = 1 AND b.word = substr(
                        substr('/' || e.exchange || '/', instr('/' || e.exchange || '/', '/0:') + 3),
                        1,
                        instr(substr('/' || e.exchange || '/', instr('/' || e.exchange || '/', '/0:') + 3), '/') - 1
                    )
                )
            ))
            """, -1, &curatedStmt, nil)
    }

    deinit {
        sqlite3_finalize(containsStmt)
        sqlite3_finalize(curatedStmt)
        sqlite3_close_v2(db)
    }

    func contains(_ word: String) -> Bool { step(containsStmt, word) }

    /// Whether `word` is one Dict wrote into ECDICT (scripts/ecdict-additions.tsv, ecdict-fixes.tsv), or an inflected form
    /// that leads back to one ("blockchains" → "blockchain"): the words Apple's dictionaries may lack.
    func containsCurated(_ word: String) -> Bool { step(curatedStmt, word) }

    private func step(_ stmt: OpaquePointer?, _ word: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let stmt, !word.isEmpty else { return false }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        sqlite3_bind_text(stmt, 1, word, -1, Self.transient)
        let hit = sqlite3_step(stmt) == SQLITE_ROW
        sqlite3_reset(stmt)
        return hit
    }
}

/// The forms of a selected word to look up in the dictionaries, most specific first.
enum WordForms {
    /// NLTagger lemmas known to be wrong: "broke"/"broken" → "brake" (the car part); some past forms get nothing.
    static let taggerCorrections: [String: String?] = [
        "broke": "break", "broken": "break", "swore": "swear", "sprang": "spring", "leant": "lean", "learnt": "learn",
    ]

    /// The surface form, the tagger's lemma (corrected), and every base form ECDICT names. "saw" yields saw and
    /// see, so the tool and the past of see are both candidates and the sentence decides.
    static func forms(surface: String, taggerLemma: String?, baseForms: [String]) -> [String] {
        let lower = surface.lowercased()
        var tagged = taggerLemma?.lowercased()
        if let correction = taggerCorrections[lower] { tagged = correction }
        var result = [lower]
        for form in [tagged].compactMap({ $0 }) + baseForms.map({ $0.lowercased() }) where !form.isEmpty && !result.contains(form) {
            result.append(form)
        }
        return result
    }
}
