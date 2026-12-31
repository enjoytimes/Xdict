import Combine
import Foundation
import SQLite3

/// One word or phrase the reader looked up, with what the popup showed for it, so it can be read again
/// without spending another dictionary or model request.
///
/// The same word at the same place in the same sentence (or with no sentence) on the same day is one entry; `count`
/// says how many lookups it stands for. Whole-sentence translations are not recorded.
struct HistoryEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    /// The last lookup this entry stands for.
    var date: Date
    /// What was looked up, as the popup's search field showed it.
    var query: String
    var count = 1
    var headword = ""
    var derivedWord: String?
    var prons: [Pron] = []
    var definitions: [DefinitionSource] = []
    /// 中文参考, keyed by the English definition, when the reader opened it.
    var definitionTranslations: [String: String] = [:]
    /// The general explanation (常用释义), in the model's markdown.
    var explanation = ""
    /// Its header, e.g. "释义 · 依据 MW Learner's".
    var explanationTitle = ""
    var engine = ""
    /// The sentence the word was selected in, and what it meant there.
    var context: Context?
    /// Kept past the retention period. A favorite is a word: every entry of the word carries it (`HistoryStore`
    /// keeps them agreeing).
    var isFavorite = false
    /// When the word was last unstarred: from then it is kept for another retention period, at the top of 历史.
    var unfavoritedAt: Date?

    /// What 历史 is ordered and grouped by, and the retention period counted from: the last lookup, or the last
    /// unstarring if that came later.
    var keptSince: Date { max(date, unfavoritedAt ?? date) }

    struct Pron: Codable, Equatable, Hashable {
        var partOfSpeech: String
        var transcription: String
        var ipa: String?
        var audioURL: URL?
        /// The recorded row's word; older history entries may not have it.
        var headword: String? = nil
    }

    struct Context: Codable, Equatable {
        var sentence: String
        /// UTF-16 range of the selection within `sentence`.
        var location: Int
        var length: Int
        var complete = true
        var meaningZh = ""
        var sentenceZh = ""
        var sense: SenseRecord?
        var byReader = false
        /// Why no dictionary sense was chosen, when none was.
        var note: String?

        var isAnswered: Bool { !meaningZh.isEmpty }

        var sentenceContext: SentenceContext {
            SentenceContext(sentence: sentence, target: NSRange(location: location, length: length), complete: complete)
        }
    }

    struct SenseRecord: Codable, Equatable {
        var headword: String
        var partOfSpeech: String
        var text: String
        var source: String
        var isPhrase: Bool
    }

    var title: String { headword.isEmpty ? query : headword }

    /// One line for the list: the meaning in the sentence, else the explanation's first line.
    var summary: String {
        if let context, context.isAnswered { return context.meaningZh }
        let line = explanation.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        return line.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// Whether there is Chinese for the history window to keep hidden until asked: the meaning (`summary`) or the
    /// sentence's translation.
    var hasChinese: Bool { !summary.isEmpty || !(context?.sentenceZh.isEmpty ?? true) }

    /// What makes two lookups the same entry, apart from the day. The place in the sentence counts: "record" in
    /// "They record a record." is a verb, then a noun, each with a meaning of its own.
    static func key(query: String, sentence: String?, location: Int? = nil) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() + "\u{1F}" + (sentence ?? "")
            + (location.map { "\u{1F}\($0)" } ?? "")
    }

    var key: String { Self.key(query: query, sentence: context?.sentence, location: context?.location) }

    /// The word, whatever sentence it was met in: what a favorite is.
    var wordKey: String { Self.key(query: query, sentence: nil) }

    /// Takes what a lookup has produced so far. Empty parts never replace what an earlier lookup of the same
    /// entry stored: a second lookup that leaves 常用释义 closed keeps the first one's explanation.
    mutating func merge(_ s: LookupSnapshot) {
        if !s.headword.isEmpty { headword = s.headword }
        if s.derivedWord != nil { derivedWord = s.derivedWord }
        if !s.prons.isEmpty { prons = s.prons }
        if !s.definitions.isEmpty { definitions = s.definitions }
        // Line by line: a lookup whose 中文参考 is still arriving, or stopped part way, keeps the rest.
        definitionTranslations.merge(s.definitionTranslations) { $1 }
        if !s.explanation.isEmpty {
            explanation = s.explanation
            explanationTitle = s.explanationTitle
            engine = s.engine
        }
        if let c = s.context, c.isAnswered || context == nil { context = c }
    }
}

// MARK: - Decoding rows written by another version

// Swift's synthesized decoding ignores default values: a row written before a field existed would fail to decode,
// and every entry recorded so far would vanish from the list. Every field but the identity is therefore optional
// on the way in. Encoding stays synthesized, so every field is always written.

extension HistoryEntry {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        date = try c.decode(Date.self, forKey: .date)
        query = try c.decode(String.self, forKey: .query)
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 1
        headword = try c.decodeIfPresent(String.self, forKey: .headword) ?? ""
        derivedWord = try c.decodeIfPresent(String.self, forKey: .derivedWord)
        prons = try c.decodeIfPresent([Pron].self, forKey: .prons) ?? []
        definitions = try c.decodeIfPresent([DefinitionSource].self, forKey: .definitions) ?? []
        definitionTranslations = try c.decodeIfPresent([String: String].self, forKey: .definitionTranslations) ?? [:]
        explanation = try c.decodeIfPresent(String.self, forKey: .explanation) ?? ""
        explanationTitle = try c.decodeIfPresent(String.self, forKey: .explanationTitle) ?? ""
        engine = try c.decodeIfPresent(String.self, forKey: .engine) ?? ""
        context = try c.decodeIfPresent(Context.self, forKey: .context)
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        unfavoritedAt = try c.decodeIfPresent(Date.self, forKey: .unfavoritedAt)
    }
}

extension HistoryEntry.Context {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sentence = try c.decode(String.self, forKey: .sentence)
        location = try c.decode(Int.self, forKey: .location)
        length = try c.decode(Int.self, forKey: .length)
        complete = try c.decodeIfPresent(Bool.self, forKey: .complete) ?? true
        meaningZh = try c.decodeIfPresent(String.self, forKey: .meaningZh) ?? ""
        sentenceZh = try c.decodeIfPresent(String.self, forKey: .sentenceZh) ?? ""
        sense = try c.decodeIfPresent(HistoryEntry.SenseRecord.self, forKey: .sense)
        byReader = try c.decodeIfPresent(Bool.self, forKey: .byReader) ?? false
        note = try c.decodeIfPresent(String.self, forKey: .note)
        // A selection outside its sentence would crash whatever draws or re-queries it.
        guard location >= 0, length >= 0, length <= (sentence as NSString).length - location else {
            throw DecodingError.dataCorruptedError(forKey: .location, in: c, debugDescription: "selection outside its sentence")
        }
    }
}

/// What the popup shows for the current lookup, as `HistoryEntry.merge` takes it.
struct LookupSnapshot {
    var headword = ""
    var derivedWord: String?
    var prons: [HistoryEntry.Pron] = []
    var definitions: [DefinitionSource] = []
    var definitionTranslations: [String: String] = [:]
    var explanation = ""
    var explanationTitle = ""
    var engine = ""
    var context: HistoryEntry.Context?

    /// Coalesces waiting extension snapshots without losing an answer that has not reached SQLite yet.
    /// Empty parts follow HistoryEntry.merge; an interrupted explanation never displaces a complete one.
    mutating func coalesce(_ newer: LookupSnapshot) {
        if !newer.headword.isEmpty { headword = newer.headword }
        if newer.derivedWord != nil { derivedWord = newer.derivedWord }
        if !newer.prons.isEmpty { prons = newer.prons }
        if !newer.definitions.isEmpty { definitions = newer.definitions }
        definitionTranslations.merge(newer.definitionTranslations) { $1 }
        let interrupted = "（未完：生成被中断）"
        if !newer.explanation.isEmpty,
           !newer.explanation.hasSuffix(interrupted) || explanation.isEmpty || explanation.hasSuffix(interrupted) {
            explanation = newer.explanation
            explanationTitle = newer.explanationTitle
            engine = newer.engine
        }
        if let c = newer.context, c.isAnswered || context == nil { context = c }
    }
}

/// A favorite word on the favorites page, with every entry of it, newest first.
struct FavoriteWord: Identifiable, Equatable {
    var id: String { key }
    let key: String
    let entries: [HistoryEntry]
    var latest: HistoryEntry { entries[0] }
    /// Lookups on every day and in every sentence.
    var lookups: Int { entries.reduce(0) { $0 + $1.count } }
}

/// The entries of one calendar day, newest first.
struct HistoryDay: Identifiable, Equatable {
    var id: Date { day }
    let day: Date
    let entries: [HistoryEntry]
}

// MARK: - Shared SQLite protocol (no history model or main-actor dependency)

enum HistoryDatabase {
    static let schemaVersion: Int32 = 4
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    static let reviewColumns = "id, card_key, entry_id, word, sentence, target_location, target_length, meaning, sentence_zh, state, step, stability, difficulty, due, last_review, reps, lapses, suspended, scheduler_version, created_at"

    struct Failure: Error {
        let code: Int32
        let message: String
    }

    static func failure(_ db: OpaquePointer) -> Failure {
        Failure(code: sqlite3_extended_errcode(db), message: String(cString: sqlite3_errmsg(db)))
    }

    static func execute(_ sql: String, in db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure(db) }
    }

    static func integer(_ sql: String, in db: OpaquePointer) throws -> Int32 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { throw failure(db) }
        return sqlite3_column_int(stmt, 0)
    }

    static func readVersion(_ db: OpaquePointer) throws -> Int32 {
        try integer("PRAGMA user_version", in: db)
    }

    static func configure(_ db: OpaquePointer, busyTimeout: Int32) throws {
        sqlite3_busy_timeout(db, busyTimeout)
        try execute("PRAGMA journal_mode = WAL", in: db)
        try execute("PRAGMA synchronous = FULL", in: db)
        try execute("PRAGMA foreign_keys = ON", in: db)
    }

    /// Returns the pre-migration version, including a newer version which must remain unwritable.
    static func prepareSchema(_ db: OpaquePointer) throws -> Int32 {
        let version = try readVersion(db)
        if version > schemaVersion { return version }
        try execute("BEGIN IMMEDIATE", in: db)
        do {
            let lockedVersion = try readVersion(db)
            if lockedVersion > schemaVersion {
                try execute("ROLLBACK", in: db)
                return lockedVersion
            }
            var migrationFailure: Error?
            guard upgrade(from: lockedVersion, db: db, exec: { sql in
                do { try execute(sql, in: db); return true }
                catch { migrationFailure = error; return false }
            }) else { throw migrationFailure ?? failure(db) }
            try execute("SELECT id, date, entry, favorite FROM entries LIMIT 0", in: db)
            try execute("SELECT \(reviewColumns) FROM review_cards LIMIT 0", in: db)
            try execute("SELECT id, card_id, reviewed_at, rating, elapsed_days, scheduled_days, scheduler_version, previous_state_json FROM review_log LIMIT 0", in: db)
            try execute("COMMIT", in: db)
            return lockedVersion
        } catch {
            try? execute("ROLLBACK", in: db)
            throw error
        }
    }

    static func protect(_ url: URL) { chmod(url.path, 0o600) }

    /// Keep HistoryStore's write/fault-reporting path while sharing the exact SQL and bindings.
    static func upsert(_ entry: HistoryEntry,
                       write: (String, (OpaquePointer?) -> Void) throws -> Bool) throws -> Bool {
        let data = try JSONEncoder().encode(entry)
        return try write("INSERT INTO entries (id, date, entry, favorite) VALUES (?1, ?2, ?3, ?4) ON CONFLICT(id) DO UPDATE SET date = excluded.date, entry = excluded.entry, favorite = excluded.favorite") { stmt in
            sqlite3_bind_text(stmt, 1, entry.id.uuidString, -1, transient)
            sqlite3_bind_double(stmt, 2, entry.keptSince.timeIntervalSince1970)
            _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), transient) }
            sqlite3_bind_int(stmt, 4, entry.isFavorite ? 1 : 0)
        }
    }

    /// Schema changes and their version marker are committed together under the caller's write lock.
    private static func upgrade(from version: Int32, db: OpaquePointer, exec: (String) -> Bool) -> Bool {
        guard version < Self.schemaVersion else { return true }
        guard exec("""
            CREATE TABLE IF NOT EXISTS entries (id TEXT PRIMARY KEY, date REAL NOT NULL, entry BLOB NOT NULL,
                                                favorite INTEGER NOT NULL DEFAULT 0)
            """), let names = columns(db) else { return false }
        if !names.contains("favorite") {
            guard exec("ALTER TABLE entries ADD COLUMN favorite INTEGER NOT NULL DEFAULT 0"),
                  backfillFavoriteColumn(db: db) else { return false }
        }
        guard exec("""
            CREATE TABLE IF NOT EXISTS review_cards (
                id TEXT PRIMARY KEY, card_key TEXT NOT NULL UNIQUE,
                entry_id TEXT NULL REFERENCES entries(id) ON DELETE SET NULL,
                word TEXT NOT NULL, sentence TEXT NOT NULL, target_location INTEGER NOT NULL,
                target_length INTEGER NOT NULL, meaning TEXT NOT NULL, sentence_zh TEXT NOT NULL DEFAULT '',
                state INTEGER NOT NULL DEFAULT 0, step INTEGER NOT NULL DEFAULT 0,
                stability REAL NULL, difficulty REAL NULL, due REAL NOT NULL, last_review REAL NULL,
                reps INTEGER NOT NULL DEFAULT 0, lapses INTEGER NOT NULL DEFAULT 0,
                suspended INTEGER NOT NULL DEFAULT 0, scheduler_version TEXT NOT NULL DEFAULT 'fsrs-5',
                created_at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_review_cards_due ON review_cards(suspended, due);
            CREATE TABLE IF NOT EXISTS review_log (
                id TEXT PRIMARY KEY, card_id TEXT NOT NULL REFERENCES review_cards(id) ON DELETE CASCADE,
                reviewed_at REAL NOT NULL, rating INTEGER NOT NULL, elapsed_days REAL NOT NULL,
                scheduled_days REAL NOT NULL, scheduler_version TEXT NOT NULL, previous_state_json BLOB NOT NULL);
            """) else { return false }
        return exec("PRAGMA user_version = \(Self.schemaVersion)")
    }

    /// Syncs the SQL `favorite` column to 1 for any row whose JSON already has `isFavorite == true`.
    /// Corrupt/unreadable JSON rows are skipped untouched.
    private static func backfillFavoriteColumn(db: OpaquePointer) -> Bool {
        var select: OpaquePointer?
        defer { sqlite3_finalize(select) }
        guard sqlite3_prepare_v2(db, "SELECT id, entry FROM entries WHERE favorite = 0", -1, &select, nil) == SQLITE_OK else {
            return false
        }
        var ids: [String] = []
        let decoder = JSONDecoder()
        var step = sqlite3_step(select)
        while step == SQLITE_ROW {
            if let cID = sqlite3_column_text(select, 0), let bytes = sqlite3_column_blob(select, 1) {
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(select, 1)))
                if let entry = try? decoder.decode(HistoryEntry.self, from: data), entry.isFavorite {
                    ids.append(String(cString: cID))
                }
            }
            step = sqlite3_step(select)
        }
        guard step == SQLITE_DONE else { return false }
        guard !ids.isEmpty else { return true }
        var update: OpaquePointer?
        defer { sqlite3_finalize(update) }
        guard sqlite3_prepare_v2(db, "UPDATE entries SET favorite = 1 WHERE id = ?1", -1, &update, nil) == SQLITE_OK else {
            return false
        }
        for id in ids {
            sqlite3_reset(update)
            sqlite3_clear_bindings(update)
            sqlite3_bind_text(update, 1, id, -1, transient)
            guard sqlite3_step(update) == SQLITE_DONE else { return false }
        }
        return true
    }

    private static func columns(_ db: OpaquePointer) -> Set<String>? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(entries)", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        var names: Set<String> = []
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            if let name = sqlite3_column_text(stmt, 1) { names.insert(String(cString: name)) }
            result = sqlite3_step(stmt)
        }
        guard result == SQLITE_DONE else { return nil }
        return names
    }

}

/// Lookup history in `~/Library/Application Support/Dict/history.sqlite`, readable only by the user (it holds
/// the sentences read). One row per entry, its JSON in a blob; every entry is kept in memory, newest first.
///
/// Entries not looked up for the retention period (the reader's setting, 90 days unless changed) go, at launch and
/// with each new lookup, unless they are favorites.
///
/// What can go wrong is said, never shown as an empty or shorter history: a file that won't open (the history then
/// lasts until the app quits), rows that can't be read (kept in the file), a file from a newer Dict (shown, never
/// written, since this build would drop the fields it doesn't know), and writes that fail.
@MainActor
final class HistoryStore: ObservableObject {
    /// Where `shared` keeps its file: Application Support on the Mac; on iPhone the App Group's container, set at
    /// launch, so the app and its extension write the same history.
    nonisolated(unsafe) static var defaultURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Dict/history.sqlite")

    static let shared = HistoryStore(url: defaultURL)

    /// Stored as the file's `user_version`. Raise it only for a change older builds can't safely write over.
    /// 2 added the `favorite` column, which 1.5.0 would drop on its next write. 3 stores `keptSince` (lookup or
    /// unstarring) in the `date` column and `unfavoritedAt` in the JSON, under a reader-set retention period: 1.6
    /// and 1.7 would purge by a fixed 90 days and drop the field. 4 adds independent sentence-review
    /// cards and transactional FSRS logs; source entry deletion only clears their optional association.
    static let schemaVersion = HistoryDatabase.schemaVersion

    @Published private(set) var entries: [HistoryEntry] = []
    /// What went wrong with the file, for the window to show.
    @Published private(set) var failure: String?
    /// Rows kept in the file that this build can't read.
    @Published private(set) var unreadable = 0
    /// The file comes from a newer Dict: it is shown but never written.
    private(set) var isReadOnly = false
    let calendar: Calendar
    private let now: () -> Date
    private let retention: () -> Int
    /// How many days an entry that isn't a favorite is kept after its last lookup or unstarring.
    var retentionDays: Int { retention() }
    // Touched only on the main actor, and by `deinit` once nothing else can.
    nonisolated(unsafe) private var db: OpaquePointer?
    /// How many times the whole file has been read: opening reads it once, or twice when it needs mending.
    private(set) var rowReads = 0
    /// For tests: a statement this returns true for fails as a write the disk refused would.
    var writeFault: ((String) -> Bool)?

    /// - Parameters:
    ///   - calendar: decides where days begin; the default follows the system's time zone as it changes.
    ///   - now: the clock the retention period is measured on.
    ///   - retention: the retention period in days, read each time it is applied.
    ///   - busyTimeout: how long, in milliseconds, to wait for another process holding the file.
    ///   - configure: for tests, run after the file is first read and before it is mended and purged.
    init(url: URL, calendar: Calendar = .autoupdatingCurrent, now: @escaping () -> Date = Date.init,
         retention: @escaping () -> Int = { HistorySettings.retentionDays }, busyTimeout: Int32 = 2000,
         configure: ((HistoryStore) -> Void)? = nil) {
        self.calendar = calendar
        self.now = now
        self.retention = retention
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var version = openSchema(at: url, busyTimeout: busyTimeout)
        if version == nil {
            let reason = errorMessage()
            let corrupt = Self.isCorruption(sqliteFailureCode)
            // Close before moving any part of the WAL database. Operational failures must never move it.
            sqlite3_close(db)
            db = nil
            if corrupt {
                do {
                    try quarantine(url)
                    version = openSchema(at: url, busyTimeout: busyTimeout)
                    if version != nil {
                        failure = "查词历史文件已损坏，原文件已隔离备份，已新建历史文件。"
                    }
                } catch {
                    failure = "查词历史文件已损坏，隔离备份失败（\(error.localizedDescription)），原文件未被替换。"
                }
            }
            guard version != nil else {
                if failure == nil {
                    failure = "无法打开查词历史（\(reason)），本次查的词只保留到退出 Xdict。"
                }
                sqlite3_close(db)
                db = nil
                return
            }
        }
        HistoryDatabase.protect(url)
        if let version, version > Self.schemaVersion {
            isReadOnly = true
            failure = "查词历史文件来自更新版本的 Xdict，这里只能查看，新查的词不会保存。"
        }
        load()
        configure?(self)
        // Each only when the first read shows it is needed, and then decided on the file as it is in its transaction.
        if !Self.halfStarred(entries).isEmpty { mendFavorites() }
        if !expired(in: entries).isEmpty { purgeExpired() }
    }

    private var sqliteFailureCode: Int32 = SQLITE_OK

    /// Extended result codes retain their primary classification in the low byte.
    static func isCorruption(_ code: Int32) -> Bool {
        [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xff)
    }

    private func openSchema(at url: URL, busyTimeout: Int32) -> Int32? {
        sqliteFailureCode = SQLITE_OK
        let result = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK else { sqliteFailureCode = result; return nil }
        guard let db else { return nil }
        do {
            try HistoryDatabase.configure(db, busyTimeout: busyTimeout)
            return try HistoryDatabase.prepareSchema(db)
        } catch {
            // A schema rollback clears SQLite's current error; retain the original failure classification.
            sqliteFailureCode = (error as? HistoryDatabase.Failure)?.code ?? sqlite3_extended_errcode(db)
            return nil
        }
    }

    /// A directory keeps the database and both sidecars as one quarantine copy.
    private func quarantine(_ url: URL) throws {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".corrupt-"
        let backup = parent.appendingPathComponent(prefix + "\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString)")
        try fm.createDirectory(at: backup, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var moved: [(URL, URL)] = []
        do {
            for suffix in ["", "-wal", "-shm"] {
                let source = URL(fileURLWithPath: url.path + suffix)
                guard fm.fileExists(atPath: source.path) else { continue }
                let target = backup.appendingPathComponent(source.lastPathComponent)
                try fm.moveItem(at: source, to: target)
                moved.append((source, target))
            }
        } catch {
            for (source, target) in moved.reversed() { try? fm.moveItem(at: target, to: source) }
            if (try? fm.contentsOfDirectory(atPath: backup.path).isEmpty) == true { try? fm.removeItem(at: backup) }
            throw error
        }
        let copies = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for old in copies.prefix(max(0, copies.count - 2)) { try fm.removeItem(at: old) }
    }

    deinit { sqlite3_close(db) }

    /// Starts recording a lookup: the same word and sentence looked up earlier today becomes the newest entry
    /// again, counted once more; anything else is a new entry. Counted against the file as it is now: another
    /// process (the iPhone app's extension, a Shortcuts lookup) may have recorded the same word meanwhile.
    /// Nil when the file didn't take it: the caller has no entry to update, and tries again with its next result.
    @discardableResult
    func begin(query: String, sentence: SentenceContext?, at date: Date = Date()) -> UUID? {
        var id: UUID?
        let done = inTransaction {
            // A menu-bar app runs for weeks: expired entries go as the reader keeps looking things up. A purge that
            // fails is undone on its own and doesn't stop the lookup being recorded.
            _ = purgeExpiredInTransaction()
            let key = HistoryEntry.key(query: query, sentence: sentence?.sentence, location: sentence?.target.location)
            var entry: HistoryEntry
            if let i = entries.firstIndex(where: { $0.key == key && calendar.isDate($0.date, inSameDayAs: date) }) {
                entry = entries.remove(at: i)
                entry.count += 1
                entry.date = date
                entry.query = query
            } else {
                entry = HistoryEntry(date: date, query: query)
                // A word already starred stays starred in its new lookups.
                let word = HistoryEntry.key(query: query, sentence: nil)
                entry.isFavorite = entries.contains { $0.isFavorite && $0.wordKey == word }
                entry.context = sentence.map {
                    HistoryEntry.Context(sentence: $0.sentence, location: $0.target.location, length: $0.target.length, complete: $0.complete)
                }
            }
            // By date, not simply first: the clock can go backwards, and the list is grouped by day in this order.
            entries.insert(entry, at: entries.firstIndex { $0.keptSince <= entry.keptSince } ?? entries.endIndex)
            id = entry.id
            return db == nil || save(entry)
        }
        return done ? id : nil
    }

    /// Adds what a lookup produced to its entry as the file has it now: what another process added (or a star it
    /// gave) stays.
    func update(_ id: UUID, with snapshot: LookupSnapshot) {
        inTransaction {
            guard let i = entries.firstIndex(where: { $0.id == id }) else { return true }
            var entry = entries[i]
            entry.merge(snapshot)
            guard entry != entries[i] else { return true }
            entries[i] = entry
            return db == nil || save(entry)
        }
    }

    /// Deletes the entries from the file, all or none, and only then from the list: a delete shown as done but
    /// not on disk would bring the entries back at the next launch. Refused for a file from a newer Dict.
    func remove(_ ids: Set<UUID>) {
        guard !isReadOnly, !ids.isEmpty else { return }
        let done = inTransaction {
            for id in ids where db != nil {
                guard write("DELETE FROM entries WHERE id = ?1", bind: { sqlite3_bind_text($0, 1, id.uuidString, -1, Self.transient) },
                            reportingFailure: false) else { return false }
            }
            entries.removeAll { ids.contains($0.id) }
            return true
        }
        if !done { failure = deleteFailure() }
    }

    /// Clears the history page: every row that isn't a favorite, including rows this build couldn't read.
    /// Favorites stay, on both pages.
    func clearHistory() {
        guard !isReadOnly else { return }
        let done = inTransaction {
            if let db {
                for entry in entries where entry.isFavorite {
                    guard save(entry) else { return false }
                }
                guard exec("DELETE FROM entries WHERE favorite = 0") else { return false }
                _ = db
            }
            entries.removeAll { !$0.isFavorite }
            unreadable = db == nil ? 0 : max(0, rowCount() - entries.count)
            return true
        }
        if !done { failure = deleteFailure() }
    }

    /// Stars or unstars the word of entry `id`: every entry of it, in one transaction, and shown only once it is
    /// in the file. Favorites are kept past the retention period; an unstarred word goes to the top of 历史 and is
    /// kept for another period from now.
    func setFavorite(_ id: UUID, _ favorite: Bool) {
        guard !isReadOnly, let word = entries.first(where: { $0.id == id })?.wordKey else { return }
        setFavorite(word: word, favorite)
    }

    private func setFavorite(word: String, _ favorite: Bool) {
        inTransaction {
            let changing = entries.indices.filter { entries[$0].wordKey == word && entries[$0].isFavorite != favorite }
            guard !changing.isEmpty else { return true }
            var changed = entries
            let unstarredAt = now()
            for i in changing {
                changed[i].isFavorite = favorite
                if !favorite { changed[i].unfavoritedAt = unstarredAt }
            }
            for i in changing where db != nil && !save(changed[i]) { return false }
            entries = Self.ordered(changed)
            return true
        }
    }

    /// Runs `change` as one transaction on the file as it is now: the entries are read afresh when it starts (another
    /// process may have written), and put back as read then if it fails, so the list never shows what the file
    /// doesn't hold. Nested calls join the outer transaction. Without a file (it couldn't be opened) `change` runs on
    /// the list alone; a file from a newer Dict changes neither (a lookup retried with each result would otherwise
    /// count again).
    @discardableResult
    private func inTransaction(_ change: () -> Bool) -> Bool {
        guard db != nil else { return change() }
        guard !isReadOnly else { return false }
        var started: [HistoryEntry] = []
        var startedUnreadable = unreadable
        if transactionDepth == 0 {
            guard exec("BEGIN IMMEDIATE") else {
                failure = writeFailure()
                return false
            }
            let version = dataVersion()
            if let version, version == loadedDataVersion {
                started = entries
            } else {
                // Another process wrote since our last read (or first transaction): reload the whole table so a
                // change is never decided on stale state.
                let rows = readRows()
                if let error = rows.error {
                    _ = exec("ROLLBACK")
                    failure = readFailure(error)
                    return false
                }
                entries = rows.entries
                unreadable = rows.unreadable
                started = rows.entries
                startedUnreadable = rows.unreadable
                loadedDataVersion = version
            }
        }
        transactionDepth += 1
        let succeeded = change()
        transactionDepth -= 1
        guard transactionDepth == 0 else { return succeeded }
        if succeeded {
            if exec("COMMIT") {
                // Keep `loadedDataVersion` as observed under BEGIN IMMEDIATE: SQLite does not bump `data_version`
                // for commits on this connection, and reading it again after COMMIT could swallow a concurrent
                // write from another process before we reload it.
                return true
            }
            // Said before the rollback, which would replace the reason (another reader holding the file too long).
            failure = writeFailure()
        }
        _ = exec("ROLLBACK")
        // The file is back as the transaction read it, no other process having written while it held the file.
        entries = started
        unreadable = startedUnreadable
        return false
    }

    private var transactionDepth = 0
    private var loadedDataVersion: Int32?

    /// Reads the file again: what another process (the iPhone app's extension) wrote since, the app shows on return.
    /// A read that fails keeps the list as last read, rather than show part of it as all there is.
    func reload() {
        guard db != nil else { return }
        let version = dataVersion()
        if let version, version == loadedDataVersion { return }
        let rows = readRows()
        if let error = rows.error {
            failure = "查词历史没能重新读取（\(error)），显示的是上次读到的记录。"
            return
        }
        entries = rows.entries
        unreadable = rows.unreadable
        loadedDataVersion = version
    }

    /// Newest first by `keptSince`, then by lookup; otherwise as they were (the file's order for equal times).
    private static func ordered(_ entries: [HistoryEntry]) -> [HistoryEntry] {
        entries.enumerated().sorted { a, b in
            if a.element.keptSince != b.element.keptSince { return a.element.keptSince > b.element.keptSince }
            if a.element.date != b.element.date { return a.element.date > b.element.date }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// How many entries a retention period of `days` would delete now: for confirming a smaller setting.
    func expiredCount(retentionDays days: Int) -> Int {
        guard let cutoff = calendar.date(byAdding: .day, value: -days, to: now()) else { return 0 }
        return entries.filter { !$0.isFavorite && $0.keptSince < cutoff }.count
    }

    /// Applies the retention period now (after the reader changed it); the window's text about it changes too.
    func purgeNow() {
        objectWillChange.send()
        purgeExpired()
    }

    /// Favorite words, the most recently looked up first, keeping those whose entries match `search`.
    func favorites(matching search: String) -> [FavoriteWord] {
        var order: [String] = []
        var byWord: [String: [HistoryEntry]] = [:]
        for entry in entries where entry.isFavorite {
            if byWord[entry.wordKey] == nil { order.append(entry.wordKey) }
            byWord[entry.wordKey, default: []].append(entry)
        }
        let words = order.map { FavoriteWord(key: $0, entries: byWord[$0]!) }
        let needle = search.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return words }
        return words.filter { !Self.days($0.entries, matching: needle, calendar: calendar).isEmpty }
    }

    /// Deletes entries kept for longer than the retention period, unless their word is a favorite. By id, from the
    /// entries as loaded and mended: a row's favorite column alone could belong to a half-starred word. Rows this
    /// build can't read are left alone (clearing 历史 removes them).
    private func purgeExpired() {
        inTransaction { purgeExpiredInTransaction() }
    }

    /// Deletes every expired entry or none (a delete that fails undoes the others, under a savepoint), so the
    /// list and the file never part ways; what stays goes at the next purge.
    private func purgeExpiredInTransaction() -> Bool {
        guard !isReadOnly else { return true }
        let expired = expired(in: entries)
        guard !expired.isEmpty else { return true }
        if db != nil {
            guard exec("SAVEPOINT purge") else { return false }
            for id in expired {
                guard write("DELETE FROM entries WHERE id = ?1", bind: { sqlite3_bind_text($0, 1, id.uuidString, -1, Self.transient) }) else {
                    _ = exec("ROLLBACK TO purge")
                    _ = exec("RELEASE purge")
                    return false
                }
            }
            guard exec("RELEASE purge") else { return false }
        }
        entries.removeAll { expired.contains($0.id) }
        return true
    }

    /// Entries kept for longer than the retention period whose word isn't a favorite.
    private func expired(in entries: [HistoryEntry]) -> Set<UUID> {
        guard let cutoff = calendar.date(byAdding: .day, value: -retentionDays, to: now()) else { return [] }
        let starred = Set(entries.filter(\.isFavorite).map(\.wordKey))
        return Set(entries.filter { $0.keptSince < cutoff && !starred.contains($0.wordKey) }.map(\.id))
    }

    /// Words with some entries starred and some not, as rows from before favorites were words can be.
    private static func halfStarred(_ entries: [HistoryEntry]) -> Set<String> {
        let starred = Set(entries.filter(\.isFavorite).map(\.wordKey))
        return Set(entries.filter { !$0.isFavorite && starred.contains($0.wordKey) }.map(\.wordKey))
    }

    /// A starred entry stars its word: decided on the rows as the transaction reads them, in one transaction, so
    /// a word another process unstarred since the first read stays unstarred.
    private func mendFavorites() {
        inTransaction {
            let words = Self.halfStarred(entries)
            guard !words.isEmpty else { return true }
            var mended = entries
            for i in mended.indices where words.contains(mended[i].wordKey) && !mended[i].isFavorite {
                mended[i].isFavorite = true
                if db != nil, !save(mended[i]) { return false }
            }
            entries = Self.ordered(mended)
            return true
        }
    }

    /// How many times `entry`'s word was looked up, on every day and in every sentence.
    func lookupCount(of entry: HistoryEntry) -> Int {
        let word = HistoryEntry.key(query: entry.query, sentence: nil)
        return entries.reduce(0) { HistoryEntry.key(query: $1.query, sentence: nil) == word ? $0 + $1.count : $0 }
    }

    /// `entries` grouped by day, keeping those whose word, headword, sentence or meaning contains `search`.
    func days(matching search: String) -> [HistoryDay] {
        Self.days(entries, matching: search, calendar: calendar)
    }

    /// Entries of one day are grouped wherever they sit, so each day is listed once even if `entries` is out of order.
    nonisolated static func days(_ entries: [HistoryEntry], matching search: String, calendar: Calendar) -> [HistoryDay] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        let kept = needle.isEmpty ? entries : entries.filter { e in
            [e.query, e.headword, e.context?.sentence ?? "", e.summary].contains { $0.localizedCaseInsensitiveContains(needle) }
        }
        var order: [Date] = []
        var byDay: [Date: [HistoryEntry]] = [:]
        for entry in kept {
            let day = calendar.startOfDay(for: entry.keptSince)
            if byDay[day] == nil { order.append(day) }
            byDay[day, default: []].append(entry)
        }
        return order.sorted(by: >).map { HistoryDay(day: $0, entries: byDay[$0]!) }
    }

    // MARK: - SQLite

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func dataVersion() -> Int32? {
        var stmt: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int(stmt, 0)
    }

    private func load() {
        let version = dataVersion()
        let rows = readRows()
        entries = rows.entries
        unreadable = rows.unreadable
        if rows.error == nil { loadedDataVersion = version }
        if let broken = rows.error {
            failure = "查词历史文件已损坏，只读出了 \(rows.entries.count) 条（\(broken)）。"
        } else if rows.unreadable > 0 {
            failure = "有 \(rows.unreadable) 条查词历史无法读取，已原样保留在文件中。"
        }
    }

    /// Every row in the file, newest first; how many couldn't be read; and why reading stopped early, if it did.
    private func readRows() -> (entries: [HistoryEntry], unreadable: Int, error: String?) {
        rowReads += 1
        var stmt: OpaquePointer?
        // Ties in date go to the row written last, which is where `begin` put it.
        guard let db else { return (entries, unreadable, nil) }
        guard sqlite3_prepare_v2(db, "SELECT entry FROM entries ORDER BY date DESC, rowid DESC", -1, &stmt, nil) == SQLITE_OK
        else { return (entries, unreadable, String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        let decoder = JSONDecoder()
        var loaded: [HistoryEntry] = []
        var skipped = 0
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            let bytes = sqlite3_column_blob(stmt, 0)
            let data = bytes.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, 0))) } ?? Data()
            if let entry = try? decoder.decode(HistoryEntry.self, from: data) { loaded.append(entry) } else { skipped += 1 }
            result = sqlite3_step(stmt)
        }
        return (Self.ordered(loaded), skipped, result == SQLITE_DONE ? nil : String(cString: sqlite3_errmsg(db)))
    }

    @discardableResult
    private func save(_ entry: HistoryEntry) -> Bool {
        (try? HistoryDatabase.upsert(entry) { sql, bind in
            write(sql, bind: bind)
        }) ?? false
    }

    /// Runs one statement that returns no rows, after `bind` sets its parameters. False when it failed (and, unless
    /// told not to, says so), or when the file can't be written at all.
    @discardableResult
    private func write(_ sql: String, bind: (OpaquePointer?) -> Void, reportingFailure: Bool = true) -> Bool {
        guard let db, !isReadOnly else { return false }
        if writeFault?(sql) == true {
            if reportingFailure { failure = writeFailure() }
            return false
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if reportingFailure { failure = writeFailure() }
            return false
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            if reportingFailure { failure = writeFailure() }
            return false
        }
        return true
    }

    private func rowCount() -> Int {
        var stmt: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, "SELECT count(*) FROM entries", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    private func writeFailure() -> String {
        "查词历史没能保存（\(errorMessage())），这次查的词没有记下。"
    }

    private func readFailure(_ error: String) -> String {
        "查词历史没能读取（\(error)），这次的改动没有保存。"
    }

    private func deleteFailure() -> String {
        "删除没有成功（\(errorMessage())），记录仍在文件里。"
    }

    private func errorMessage() -> String { db.map { String(cString: sqlite3_errmsg($0)) } ?? "未知错误" }

    private func exec(_ sql: String) -> Bool {
        guard let db else { return false }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            sqliteFailureCode = sqlite3_extended_errcode(db)
            return false
        }
        return true
    }
}

// MARK: - Sentence review (shared by macOS and iOS)

/// A self-contained snapshot: deleting or expiring its source lookup never deletes a review card.
struct ReviewCard: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var cardKey: String
    var entryID: UUID?
    var word: String
    var sentence: String
    var targetLocation: Int
    var targetLength: Int
    var meaning: String
    var sentenceZh: String
    var scheduling: FSRS.CardState
    var suspended = false
    var schedulerVersion = "fsrs-5"
    var createdAt: Date
}

extension HistoryEntry {
    /// Only reader/model Chinese is enrolled. In particular, never persist dictionary sense.text or
    /// a local dictionary gloss (which may be Apple's verbatim prose) as the review answer.
    var reviewMeaning: String? {
        guard let context, !context.sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              context.location >= 0, context.length > 0,
              context.location <= (context.sentence as NSString).length,
              context.length <= (context.sentence as NSString).length - context.location,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let contextual = context.meaningZh.trimmingCharacters(in: .whitespacesAndNewlines)
        if !contextual.isEmpty { return contextual }
        let title = explanationTitle.lowercased()
        guard !["本地词典", "apple", "oxford", "牛津"].contains(where: title.contains) else { return nil }
        let fallback = explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }

    var reviewCardKey: String? {
        guard let context, reviewMeaning != nil else { return nil }
        return Self.key(query: query, sentence: context.sentence, location: context.location)
    }
}

extension HistoryStore {
    @discardableResult
    func enrollReviewCard(from entry: HistoryEntry) -> ReviewCard? {
        guard db != nil, !isReadOnly, let key = entry.reviewCardKey,
              let context = entry.context, let meaning = entry.reviewMeaning else { return nil }
        var result: ReviewCard?
        let done = inTransaction {
            if let existing = reviewCards(where: "card_key = ?1", values: [.text(key)]).first {
                result = existing
                return true
            }
            let date = now()
            let card = ReviewCard(cardKey: key, entryID: entries.contains { $0.id == entry.id } ? entry.id : nil,
                                  word: entry.query.trimmingCharacters(in: .whitespacesAndNewlines),
                                  sentence: context.sentence, targetLocation: context.location, targetLength: context.length,
                                  meaning: meaning, sentenceZh: context.sentenceZh,
                                  scheduling: FSRS.CardState(due: date), createdAt: date)
            guard saveReviewCard(card) else { return false }
            result = card
            return true
        }
        if done { objectWillChange.send() }
        return done ? result : nil
    }

    func isEnrolledForReview(_ entry: HistoryEntry) -> Bool {
        guard let key = entry.reviewCardKey else { return false }
        return !reviewCards(where: "card_key = ?1", values: [.text(key)]).isEmpty
    }

    func dueReviewCards(at now: Date = Date()) -> [ReviewCard] {
        reviewCards(where: "suspended = 0 AND due <= ?1 ORDER BY due, created_at, id",
                    values: [.real(now.timeIntervalSince1970)])
    }

    @discardableResult
    func submitReview(cardID: UUID, rating: FSRS.Rating, at now: Date = Date()) -> ReviewCard? {
        guard db != nil, !isReadOnly else { return nil }
        var result: ReviewCard?
        let done = inTransaction {
            guard var card = reviewCards(where: "id = ?1", values: [.text(cardID.uuidString)]).first,
                  !card.suspended, card.schedulerVersion == "fsrs-5",
                  let previous = try? JSONEncoder().encode(card) else { return false }
            let scheduled = FSRS.schedule(card.scheduling, rating: rating, now: now)
            card.scheduling = scheduled.nextState
            guard saveReviewCard(card), reviewWrite("""
                INSERT INTO review_log
                (id, card_id, reviewed_at, rating, elapsed_days, scheduled_days, scheduler_version, previous_state_json)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                """, [.text(UUID().uuidString), .text(cardID.uuidString), .real(now.timeIntervalSince1970),
                       .integer(rating.rawValue), .real(scheduled.logEntry.elapsedDays),
                       .real(scheduled.logEntry.scheduledDays), .text(card.schedulerVersion), .blob(previous)]) else { return false }
            result = card
            return true
        }
        if done { objectWillChange.send() }
        return done ? result : nil
    }

    @discardableResult
    func undoLastReview() -> ReviewCard? {
        guard let db, !isReadOnly else { return nil }
        var result: ReviewCard?
        let done = inTransaction {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT id, card_id, previous_state_json FROM review_log ORDER BY reviewed_at DESC, rowid DESC LIMIT 1",
                                     -1, &stmt, nil) == SQLITE_OK else { failure = writeFailure(); return false }
            guard sqlite3_step(stmt) == SQLITE_ROW, let id = sqlite3_column_text(stmt, 0),
                  let cardID = sqlite3_column_text(stmt, 1), let bytes = sqlite3_column_blob(stmt, 2) else { return false }
            let logID = String(cString: id)
            let key = String(cString: cardID)
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 2)))
            guard var previous = try? JSONDecoder().decode(ReviewCard.self, from: data), previous.id.uuidString == key,
                  let current = reviewCards(where: "id = ?1", values: [.text(key)]).first else { return false }
            // ON DELETE SET NULL is permanent, even if the source entry disappeared after this rating.
            previous.entryID = current.entryID
            guard saveReviewCard(previous), reviewWrite("DELETE FROM review_log WHERE id = ?1", [.text(logID)]) else { return false }
            result = previous
            return true
        }
        if done { objectWillChange.send() }
        return done ? result : nil
    }

    func setReviewCardSuspended(cardID: UUID, suspended: Bool) {
        guard db != nil, !isReadOnly else { return }
        if inTransaction({
            reviewWrite("UPDATE review_cards SET suspended = ?1 WHERE id = ?2",
                        [.integer(suspended ? 1 : 0), .text(cardID.uuidString)])
        }) { objectWillChange.send() }
    }

    private enum ReviewValue {
        case text(String), real(Double), integer(Int), blob(Data), null
    }

    private func bindReview(_ values: [ReviewValue], to stmt: OpaquePointer?) {
        for (offset, value) in values.enumerated() {
            let i = Int32(offset + 1)
            switch value {
            case .text(let s): sqlite3_bind_text(stmt, i, s, -1, Self.transient)
            case .real(let n): sqlite3_bind_double(stmt, i, n)
            case .integer(let n): sqlite3_bind_int64(stmt, i, sqlite3_int64(n))
            case .blob(let data):
                _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32($0.count), Self.transient) }
            case .null: sqlite3_bind_null(stmt, i)
            }
        }
    }

    private func reviewWrite(_ sql: String, _ values: [ReviewValue]) -> Bool {
        write(sql, bind: { bindReview(values, to: $0) })
    }

    private static let reviewColumns = HistoryDatabase.reviewColumns

    private func saveReviewCard(_ c: ReviewCard) -> Bool {
        let s = c.scheduling
        return reviewWrite("""
            INSERT INTO review_cards (\(Self.reviewColumns))
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20)
            ON CONFLICT(id) DO UPDATE SET
            entry_id=excluded.entry_id, state=excluded.state, step=excluded.step, stability=excluded.stability,
            difficulty=excluded.difficulty, due=excluded.due, last_review=excluded.last_review,
            reps=excluded.reps, lapses=excluded.lapses, suspended=excluded.suspended, scheduler_version=excluded.scheduler_version
            """, [.text(c.id.uuidString), .text(c.cardKey), c.entryID.map { .text($0.uuidString) } ?? .null,
                   .text(c.word), .text(c.sentence), .integer(c.targetLocation), .integer(c.targetLength),
                   .text(c.meaning), .text(c.sentenceZh), .integer(s.state.rawValue), .integer(s.step),
                   s.stability.map { .real($0) } ?? .null, s.difficulty.map { .real($0) } ?? .null,
                   .real(s.due.timeIntervalSince1970), s.lastReview.map { .real($0.timeIntervalSince1970) } ?? .null,
                   .integer(s.reps), .integer(s.lapses), .integer(c.suspended ? 1 : 0),
                   .text(c.schedulerVersion), .real(c.createdAt.timeIntervalSince1970)])
    }

    private func reviewCards(where predicate: String, values: [ReviewValue]) -> [ReviewCard] {
        guard let db, !isReadOnly else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT \(Self.reviewColumns) FROM review_cards WHERE \(predicate)", -1, &stmt, nil) == SQLITE_OK else {
            failure = readFailure(errorMessage()); return []
        }
        bindReview(values, to: stmt)
        func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(stmt, i)) }
        func optionalDouble(_ i: Int32) -> Double? {
            sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, i)
        }
        var cards: [ReviewCard] = []
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            guard let id = UUID(uuidString: text(0)), let state = FSRS.State(rawValue: int(9)) else {
                failure = readFailure("复习卡片格式无效"); return []
            }
            var scheduling = FSRS.CardState(due: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 13)))
            scheduling.state = state
            scheduling.step = int(10)
            scheduling.stability = optionalDouble(11)
            scheduling.difficulty = optionalDouble(12)
            scheduling.lastReview = optionalDouble(14).map { Date(timeIntervalSince1970: $0) }
            scheduling.reps = int(15)
            scheduling.lapses = int(16)
            cards.append(ReviewCard(id: id, cardKey: text(1), entryID: UUID(uuidString: text(2)),
                                    word: text(3), sentence: text(4), targetLocation: int(5), targetLength: int(6),
                                    meaning: text(7), sentenceZh: text(8), scheduling: scheduling,
                                    suspended: int(17) != 0, schedulerVersion: text(18),
                                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 19))))
            status = sqlite3_step(stmt)
        }
        guard status == SQLITE_DONE else { failure = readFailure(errorMessage()); return [] }
        return cards
    }
}

/// The reader's settings for 历史.
enum HistorySettings {
    static let retentionKey = "historyRetentionDays"
    static let defaultRetentionDays = 90
    static let maximumRetentionDays = 3650

    /// How many days an entry that isn't a favorite is kept: the reader's number, or 90.
    static var retentionDays: Int {
        get {
            let stored = AppDefaults.store.integer(forKey: retentionKey)
            return (1...maximumRetentionDays).contains(stored) ? stored : defaultRetentionDays
        }
        set { AppDefaults.store.set(newValue, forKey: retentionKey) }
    }

    /// A whole number of days from 1 to 3650, as the reader typed it; nil for anything else.
    static func days(from text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII), let days = Int(trimmed), (1...maximumRetentionDays).contains(days) else { return nil }
        return days
    }
}

/// The retention setting as typed: saved at once, or, when the smaller number would delete entries, after the
/// reader confirms. The confirmed change is handed back to `confirm`, never read from `pending`: SwiftUI may close
/// the alert (clearing `pending`) before it runs the button's action.
@MainActor
final class RetentionEditor: ObservableObject {
    @Published var text: String
    @Published var pending: (days: Int, deleting: Int)?
    @Published private(set) var savedDays: Int
    private let store: HistoryStore
    private let save: (Int) -> Void

    init(days: Int, store: HistoryStore, save: @escaping (Int) -> Void) {
        text = String(days)
        savedDays = days
        self.store = store
        self.save = save
    }

    var typed: Int? { HistorySettings.days(from: text) }

    func submit() {
        guard let days = typed, days != savedDays else { return }
        let deleting = store.expiredCount(retentionDays: days)
        if deleting > 0 { pending = (days, deleting) } else { apply(days) }
    }

    func confirm(_ change: (days: Int, deleting: Int)) {
        pending = nil
        apply(change.days)
    }

    private func apply(_ days: Int) {
        save(days)
        savedDays = days
        text = String(days)
        store.purgeNow()
    }
}
