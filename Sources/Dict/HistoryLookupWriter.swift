import Foundation
import SQLite3

/// A write-only history client. Opening, scanning and lock waits happen only on this actor, never on MainActor.
/// v4 has no word index: candidates are streamed outside the write lock, not cached as a history list.
actor HistoryLookupWriter {
    struct Receipt: Equatable, Sendable {
        let id: UUID
        let isFavorite: Bool
    }

    enum Failure: LocalizedError, Equatable {
        case busy, newerDatabase, missingEntry, corruptDatabase, storage(String)

        var errorDescription: String? {
            switch self {
            case .busy: return "历史数据库正忙，本次改动未保存，请稍后重试。"
            case .newerDatabase: return "历史数据库需要更新，请先打开最新版本的 Xdict。"
            case .missingEntry: return "这条历史已被删除或无法读取，本次改动未保存。"
            case .corruptDatabase: return "历史数据库无法读取，请打开 Xdict 检查和修复。"
            case let .storage(reason): return "历史没能保存（\(reason)）。"
            }
        }
    }

    /// Owns the connection's lifetime without making SQLite pointers Sendable.
    private final class Connection {
        let db: OpaquePointer
        init(_ db: OpaquePointer) { self.db = db }
        deinit { sqlite3_close(db) }
    }

    private let url: URL
    private let calendar: Calendar
    private let busyTimeout: Int32
    private var connection: Connection?
    // Deterministic fault/interleaving hooks, confined to the writer just like its connection.
    private var writeFault: ((String) -> Bool)?
    private var afterCandidateRead: ((Int) throws -> Void)?
    private(set) var candidateRowReads = 0
    private(set) var exactRowReads = 0
    private(set) var candidateScans = 0
    private(set) var peakRetainedCandidateEntries = 0

    init(url: URL, calendar: Calendar = .autoupdatingCurrent, busyTimeout: Int32 = 3000) {
        self.url = url
        self.calendar = calendar
        self.busyTimeout = max(0, busyTimeout)
    }

    func configureForTesting(writeFault: ((String) -> Bool)? = nil,
                             afterCandidateRead: ((Int) throws -> Void)? = nil) {
        self.writeFault = writeFault
        self.afterCandidateRead = afterCandidateRead
    }

    /// Also useful when an extension's work is finished; all statements are scoped and finalized before this.
    func close() { connection = nil }

    func record(_ record: LookupHistoryRecord, at date: Date = Date()) throws -> Receipt {
        try perform { db in
            let key = HistoryEntry.key(query: record.query, sentence: record.sentence?.sentence,
                                       location: record.sentence?.target.location)
            let word = HistoryEntry.key(query: record.query, sentence: nil)
            return try optimistic(db, scan: { deadline in
                var target: HistoryEntry?
                var targetOrder: (Double, Int64) = (0, 0)
                var favorite = false
                // No ORDER BY sorter holding JSON blobs: track the full store's stable tie-break explicitly.
                // Include legacy migrated rows where JSON has isFavorite=true while the SQL column is still 0.
                try scan(db, sql: """
                    SELECT entry, date, rowid FROM entries
                    WHERE date >= ?1 OR favorite = 1
                       OR (json_valid(CAST(entry AS TEXT)) AND json_extract(CAST(entry AS TEXT), '$.isFavorite') = 1)
                    """,
                         bind: { sqlite3_bind_double($0, 1, calendar.startOfDay(for: date).timeIntervalSince1970) },
                         deadline: deadline) { entry, sqlDate, rowID in
                    if entry.wordKey == word, entry.isFavorite { favorite = true }
                    if entry.key == key, calendar.isDate(entry.date, inSameDayAs: date),
                       target == nil || entry.keptSince > target!.keptSince ||
                        (entry.keptSince == target!.keptSince && (entry.date > target!.date ||
                         (entry.date == target!.date && (sqlDate > targetOrder.0 ||
                          (sqlDate == targetOrder.0 && rowID > targetOrder.1))))) {
                        target = entry
                        targetOrder = (sqlDate, rowID)
                        peakRetainedCandidateEntries = max(peakRetainedCandidateEntries, 1)
                    }
                }
                return (target?.id, favorite)
            }, write: { candidate in
                var entry: HistoryEntry
                if let id = candidate.0 {
                    guard let current = try read(id, in: db), current.key == key,
                          calendar.isDate(current.date, inSameDayAs: date) else { throw Failure.busy }
                    entry = current
                    // Legacy half-starred words still inherit their established word-level favorite.
                    entry.isFavorite = entry.isFavorite || candidate.1
                    entry.count += 1
                    entry.date = date
                    entry.query = record.query
                } else {
                    entry = HistoryEntry(date: date, query: record.query)
                    entry.isFavorite = candidate.1
                    entry.context = record.sentence.map {
                        HistoryEntry.Context(sentence: $0.sentence, location: $0.target.location,
                                             length: $0.target.length, complete: $0.complete)
                    }
                }
                merge(record.snapshot, into: &entry)
                try save(entry, in: db)
                return Receipt(id: entry.id, isFavorite: entry.isFavorite)
            })
        }
    }

    /// Exact PK lookup under one short transaction. A deleted row is never resurrected by a late result.
    func update(_ id: UUID, with snapshot: LookupSnapshot) throws {
        try perform { db in
            try transaction(db) {
                guard var entry = try read(id, in: db) else { throw Failure.missingEntry }
                let previous = entry
                merge(snapshot, into: &entry)
                if entry != previous { try save(entry, in: db) }
            }
        }
    }

    /// Favorites belong to a word, across all days, sentences and selection locations.
    func setFavorite(_ id: UUID, _ favorite: Bool, at date: Date = Date()) throws -> Receipt {
        try perform { db in
            try optimistic(db, scan: { deadline in
                guard let source = try read(id, in: db) else { throw Failure.missingEntry }
                var ids: [UUID] = []
                try scan(db, sql: "SELECT entry FROM entries", deadline: deadline) { entry, _, _ in
                    if entry.wordKey == source.wordKey { ids.append(entry.id) }
                }
                return (source.wordKey, ids)
            }, write: { candidate in
                for target in candidate.1 {
                    guard var entry = try read(target, in: db), entry.wordKey == candidate.0 else { throw Failure.busy }
                    if entry.isFavorite != favorite {
                        entry.isFavorite = favorite
                        if !favorite { entry.unfavoritedAt = date }
                        try save(entry, in: db)
                    }
                }
                return Receipt(id: id, isFavorite: favorite)
            })
        }
    }

    /// Optional extension maintenance, separate from lookup writes. Retain at most one bounded batch,
    /// protect a favorite anywhere in a word (including legacy half-starred rows), and never delete bad JSON.
    @discardableResult
    func purgeExpired(retentionDays: Int, at date: Date = Date(), limit: Int = 128) throws -> Int {
        guard retentionDays > 0, limit > 0,
              let cutoff = calendar.date(byAdding: .day, value: -retentionDays, to: date) else { return 0 }
        let batchLimit = min(limit, 128)
        return try perform { db in
            try optimistic(db, scan: { deadline in
                var ids: [UUID] = []
                try scan(db, sql: "SELECT entry FROM entries WHERE date < ?1 AND favorite = 0",
                         bind: { sqlite3_bind_double($0, 1, cutoff.timeIntervalSince1970) }, deadline: deadline,
                         stopWhen: { ids.count >= batchLimit }) { entry, _, _ in
                    guard ids.count < batchLimit, !entry.isFavorite, entry.keptSince < cutoff else { return }
                    // v4 has no word index. Check one candidate's protection at a time rather than cache every
                    // starred word. Protected rows never consume the batch, so they cannot starve later rows.
                    var protected = false
                    try scan(db, sql: """
                        SELECT entry FROM entries
                        WHERE favorite = 1
                           OR (json_valid(CAST(entry AS TEXT)) AND json_extract(CAST(entry AS TEXT), '$.isFavorite') = 1)
                        """, deadline: deadline) { starred, _, _ in
                        if starred.isFavorite, starred.wordKey == entry.wordKey { protected = true }
                    }
                    if !protected { ids.append(entry.id) }
                }
                return ids
            }, write: { ids in
                var deleted = 0
                for id in ids {
                    guard let entry = try read(id, in: db), !entry.isFavorite, entry.keptSince < cutoff else { continue }
                    let sql = "DELETE FROM entries WHERE id = ?1"
                    if writeFault?(sql) == true { throw Failure.storage("测试写入失败") }
                    var stmt: OpaquePointer?
                    defer { sqlite3_finalize(stmt) }
                    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw HistoryDatabase.failure(db) }
                    sqlite3_bind_text(stmt, 1, id.uuidString, -1, HistoryDatabase.transient)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw HistoryDatabase.failure(db) }
                    deleted += Int(sqlite3_changes(db))
                }
                return deleted
            })
        }
    }

    // MARK: - Bounded read / validate / write protocol

    private func optimistic<Candidate, Result>(_ db: OpaquePointer,
        scan: (TimeInterval) throws -> Candidate, write: (Candidate) throws -> Result) throws -> Result {
        // One total budget, not a fresh busy timeout on each retry. Even timeout=0 allows an uncontended scan.
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.1, Double(busyTimeout) / 1000)
        defer { sqlite3_busy_timeout(db, busyTimeout) }
        for attempt in 0..<3 {
            try checkDeadline(deadline)
            let version = try HistoryDatabase.integer("PRAGMA data_version", in: db)
            try execute("BEGIN", in: db)
            let candidate: Candidate
            do {
                try writableVersion(db)
                candidateScans += 1
                candidate = try scan(deadline)
                try execute("COMMIT", in: db)
            } catch {
                try? HistoryDatabase.execute("ROLLBACK", in: db)
                throw error
            }
            try afterCandidateRead?(attempt)
            try checkDeadline(deadline)
            let remaining = max(0, Int32((deadline - ProcessInfo.processInfo.systemUptime) * 1000))
            sqlite3_busy_timeout(db, min(busyTimeout, remaining))
            try execute("BEGIN IMMEDIATE", in: db)
            do {
                let lockedVersion = try HistoryDatabase.integer("PRAGMA data_version", in: db)
                if version != lockedVersion {
                    try HistoryDatabase.execute("ROLLBACK", in: db)
                    continue
                }
                try writableVersion(db)
                let result = try write(candidate)
                try execute("COMMIT", in: db)
                return result
            } catch {
                try? HistoryDatabase.execute("ROLLBACK", in: db)
                throw error // Never repeat a write or an ambiguous failed COMMIT.
            }
        }
        throw Failure.busy
    }

    private func transaction<Result>(_ db: OpaquePointer, _ body: () throws -> Result) throws -> Result {
        try execute("BEGIN IMMEDIATE", in: db)
        do {
            try writableVersion(db)
            let result = try body()
            try execute("COMMIT", in: db)
            return result
        } catch {
            try? HistoryDatabase.execute("ROLLBACK", in: db)
            throw error
        }
    }

    private func checkDeadline(_ deadline: TimeInterval) throws {
        try Task.checkCancellation()
        if ProcessInfo.processInfo.systemUptime >= deadline { throw Failure.busy }
    }

    private func writableVersion(_ db: OpaquePointer) throws {
        guard try HistoryDatabase.readVersion(db) <= HistoryDatabase.schemaVersion else { throw Failure.newerDatabase }
    }

    private func scan(_ db: OpaquePointer, sql: String, bind: (OpaquePointer?) -> Void = { _ in },
                      deadline: TimeInterval, stopWhen: () -> Bool = { false },
                      visit: (HistoryEntry, Double, Int64) throws -> Void) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw HistoryDatabase.failure(db) }
        bind(stmt)
        var status = sqlite3_step(stmt)
        let decoder = JSONDecoder()
        while status == SQLITE_ROW {
            if stopWhen() { return }
            try checkDeadline(deadline)
            candidateRowReads += 1
            if let entry = decode(stmt, decoder: decoder) {
                let hasOrder = sqlite3_column_count(stmt) >= 3
                try visit(entry, hasOrder ? sqlite3_column_double(stmt, 1) : 0,
                      hasOrder ? sqlite3_column_int64(stmt, 2) : 0)
            }
            status = sqlite3_step(stmt)
        }
        guard status == SQLITE_DONE else { throw HistoryDatabase.failure(db) }
    }

    private func read(_ id: UUID, in db: OpaquePointer) throws -> HistoryEntry? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT entry FROM entries WHERE id = ?1", -1, &stmt, nil) == SQLITE_OK else {
            throw HistoryDatabase.failure(db)
        }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, HistoryDatabase.transient)
        exactRowReads += 1
        let status = sqlite3_step(stmt)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw HistoryDatabase.failure(db) }
        guard let entry = decode(stmt, decoder: JSONDecoder()), entry.id == id else { throw Failure.missingEntry }
        return entry
    }

    private func decode(_ stmt: OpaquePointer?, decoder: JSONDecoder) -> HistoryEntry? {
        guard let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
        return try? decoder.decode(HistoryEntry.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
    }

    private func merge(_ snapshot: LookupSnapshot, into entry: inout HistoryEntry) {
        var snapshot = snapshot
        // A dismiss-time partial explanation must not replace an earlier complete answer.
        let interrupted = "（未完：生成被中断）"
        if snapshot.explanation.hasSuffix(interrupted), !entry.explanation.isEmpty,
           !entry.explanation.hasSuffix(interrupted) { snapshot.explanation = "" }
        entry.merge(snapshot)
    }

    private func save(_ entry: HistoryEntry, in db: OpaquePointer) throws {
        _ = try HistoryDatabase.upsert(entry) { sql, bind in
            if writeFault?(sql) == true { throw Failure.storage("测试写入失败") }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw HistoryDatabase.failure(db) }
            bind(stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw HistoryDatabase.failure(db) }
            return true
        }
    }

    private func execute(_ sql: String, in db: OpaquePointer) throws {
        if writeFault?(sql) == true { throw Failure.storage("测试写入失败") }
        try HistoryDatabase.execute(sql, in: db)
    }

    private func open() throws -> OpaquePointer {
        if let connection { return connection.db }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var pointer: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard let db = pointer else { throw Failure.storage("无法打开共享历史") }
        let opened = Connection(db)
        guard status == SQLITE_OK else { throw HistoryDatabase.failure(db) }
        try HistoryDatabase.configure(db, busyTimeout: busyTimeout)
        guard try HistoryDatabase.prepareSchema(db) <= HistoryDatabase.schemaVersion else { throw Failure.newerDatabase }
        HistoryDatabase.protect(url)
        connection = opened
        return db
    }

    private func perform<Result>(_ body: (OpaquePointer) throws -> Result) throws -> Result {
        do { return try body(open()) }
        catch let error as HistoryDatabase.Failure {
            switch error.code & 0xff {
            case SQLITE_BUSY, SQLITE_LOCKED: throw Failure.busy
            case SQLITE_CORRUPT, SQLITE_NOTADB: throw Failure.corruptDatabase
            default: throw Failure.storage(error.message)
            }
        }
    }
}
