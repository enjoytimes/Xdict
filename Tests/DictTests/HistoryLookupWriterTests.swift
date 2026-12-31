import Foundation
import SQLite3
import Testing
@testable import Dict

/// Deliberately independent connections, usable synchronously from the writer's interleaving hooks.
/// Nothing here is MainActor-isolated or captures a HistoryStore.
private enum HistoryWriterSQLite {
    struct Error: Swift.Error { let message: String }
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    static func open(_ url: URL) throws -> OpaquePointer {
        var pointer: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard let db = pointer else { throw Error(message: "SQLite did not return a connection") }
        guard result == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(db))
            sqlite3_close(db)
            throw Error(message: message)
        }
        sqlite3_busy_timeout(db, 0)
        return db
    }

    static func connection<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        let db = try open(url)
        defer { #expect(sqlite3_close(db) == SQLITE_OK) }
        return try body(db)
    }

    static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw Error(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    static func execute(_ url: URL, _ sql: String) throws {
        try connection(url) { try execute($0, sql) }
    }

    static func scalar(_ db: OpaquePointer, _ sql: String) throws -> String? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Error(message: String(cString: sqlite3_errmsg(db)))
        }
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw Error(message: String(cString: sqlite3_errmsg(db))) }
        return sqlite3_column_text(statement, 0).map { String(cString: $0) }
    }

    static func scalar(_ url: URL, _ sql: String) throws -> String? {
        try connection(url) { try scalar($0, sql) }
    }

    static func save(_ entry: HistoryEntry, in db: OpaquePointer) throws {
        try save(id: entry.id.uuidString, date: entry.keptSince.timeIntervalSince1970,
                 data: JSONEncoder().encode(entry), favorite: entry.isFavorite, in: db)
    }

    static func save(id: String, date: TimeInterval, data: Data, favorite: Bool = false,
                     in db: OpaquePointer) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "INSERT INTO entries(id, date, entry, favorite) VALUES(?1, ?2, ?3, ?4) ON CONFLICT(id) DO UPDATE SET date=excluded.date, entry=excluded.entry, favorite=excluded.favorite"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Error(message: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(statement, 1, id, -1, transient)
        sqlite3_bind_double(statement, 2, date)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32($0.count), transient) }
        sqlite3_bind_int(statement, 4, favorite ? 1 : 0)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw Error(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    static func entries(_ url: URL) throws -> [HistoryEntry] {
        try connection(url) { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "SELECT entry FROM entries ORDER BY date DESC, rowid DESC", -1, &statement, nil) == SQLITE_OK else {
                throw Error(message: String(cString: sqlite3_errmsg(db)))
            }
            var entries: [HistoryEntry] = []
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                if let bytes = sqlite3_column_blob(statement, 0) {
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                    if let entry = try? JSONDecoder().decode(HistoryEntry.self, from: data) { entries.append(entry) }
                }
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else { throw Error(message: String(cString: sqlite3_errmsg(db))) }
            return entries
        }
    }
}

@MainActor
struct HistoryLookupWriterTests {
    let temp = TemporaryDirectory()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var url: URL { temp.url.appendingPathComponent("history.sqlite") }
    var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 0)!
        return result
    }

    func record(_ query: String = "record", sentence: SentenceContext? = nil,
                snapshot: LookupSnapshot = LookupSnapshot()) -> LookupHistoryRecord {
        LookupHistoryRecord(query: query, sentence: sentence, snapshot: snapshot)
    }

    func store() -> HistoryStore {
        HistoryStore(url: url, calendar: calendar, now: { now }, retention: { 10_000 })
    }

    func entry(_ id: UUID) throws -> HistoryEntry {
        try #require(HistoryWriterSQLite.entries(url).first { $0.id == id })
    }

    func backups() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: temp.url.path)
            .filter { $0.contains(".corrupt-") }
    }

    @Test func writerOpensLazilyAndCreatesCompatibleVersionFourDatabase() async throws {
        let file = temp.url.appendingPathComponent("not-created/history.sqlite")
        let writer = HistoryLookupWriter(url: file, calendar: calendar)
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
        #expect(await writer.candidateRowReads == 0)
        await writer.close()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let receipt = try await writer.record(record(snapshot: LookupSnapshot(explanation: "synthetic answer")), at: now)
        #expect(!receipt.isFavorite)
        #expect(try HistoryWriterSQLite.entries(file).map(\.id) == [receipt.id])
        try HistoryWriterSQLite.connection(file) { db throws -> Void in
            #expect(try HistoryWriterSQLite.scalar(db, "PRAGMA user_version") == "4")
            #expect(try HistoryWriterSQLite.scalar(db, "PRAGMA journal_mode") == "wal")
            #expect(try HistoryWriterSQLite.scalar(db, "SELECT group_concat(name, ',') FROM pragma_table_info('entries')") == "id,date,entry,favorite")
            #expect(try HistoryWriterSQLite.scalar(db, "SELECT count(*) FROM review_cards") == "0")
            #expect(try HistoryWriterSQLite.scalar(db, "SELECT count(*) FROM review_log") == "0")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        await writer.close()
    }

    @Test func writerOpensExistingVersionFourDatabaseAndFullStoreReadsResults() async throws {
        let full = store()
        let id = try #require(full.begin(query: "record", sentence: nil, at: now))
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record(snapshot: LookupSnapshot(headword: "record", explanation: "writer answer")), at: now)
        #expect(receipt.id == id)
        full.reload()
        #expect(full.failure == nil)
        #expect(full.entries.count == 1)
        #expect(full.entries.first?.count == 2)
        #expect(full.entries.first?.explanation == "writer answer")
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA user_version") == "4")
        await writer.close()
    }

    @Test func writerReadsFullStoreChangesWithoutReopening() async throws {
        let full = store()
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record(), at: now)
        full.reload()
        full.setFavorite(receipt.id, true)
        _ = full.begin(query: "record", sentence: nil, at: now)
        full.update(receipt.id, with: LookupSnapshot(explanation: "full store answer"))
        try await writer.update(receipt.id, with: LookupSnapshot(headword: "new headword"))
        let saved = try entry(receipt.id)
        #expect(saved.count == 2)
        #expect(saved.isFavorite)
        #expect(saved.explanation == "full store answer")
        #expect(saved.headword == "new headword")
        await writer.close()
    }

    @Test(arguments: [0, 1, 2, 3])
    func writerMigratesOlderSchemasWithoutDroppingRows(version: Int) async throws {
        let oldID = UUID()
        let minimal = try JSONSerialization.data(withJSONObject: [
            "id": oldID.uuidString, "query": "old", "date": now.timeIntervalSinceReferenceDate
        ])
        try HistoryWriterSQLite.connection(url) { db in
            try HistoryWriterSQLite.execute(db, "CREATE TABLE entries(id TEXT PRIMARY KEY, date REAL NOT NULL, entry BLOB NOT NULL\(version >= 2 ? ", favorite INTEGER NOT NULL DEFAULT 0" : "")); PRAGMA user_version = \(version)")
            // An old JSON row has no optional fields; use a blob literal so v1 needs no favorite column.
            let hex = minimal.map { String(format: "%02x", $0) }.joined()
            try HistoryWriterSQLite.execute(db, "INSERT INTO entries(id,date,entry) VALUES('\(oldID.uuidString)',\(now.timeIntervalSince1970),X'\(hex)')")
        }
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record("old", snapshot: LookupSnapshot(explanation: "upgraded")), at: now)
        #expect(receipt.id == oldID)
        #expect(try entry(oldID).count == 2)
        #expect(try entry(oldID).explanation == "upgraded")
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA user_version") == "4")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM review_cards") == "0")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM review_log") == "0")
        await writer.close()
    }

    @Test func failedMigrationRollsBackSchemaAndVersion() async throws {
        try HistoryWriterSQLite.execute(url, "CREATE TABLE entries(id TEXT PRIMARY KEY, date REAL NOT NULL, entry BLOB NOT NULL); CREATE VIEW review_log AS SELECT 1 AS bad; PRAGMA user_version = 1")
        let writer = HistoryLookupWriter(url: url, busyTimeout: 0)
        await #expect(throws: HistoryLookupWriter.Failure.self) { try await writer.record(record(), at: now) }
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA user_version") == "1")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM pragma_table_info('entries') WHERE name='favorite'") == "0")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM sqlite_master WHERE name='review_cards'") == "0")
        #expect(try backups().isEmpty)
        await writer.close()
    }

    @Test func snapshotsDoNotIncrementLookupCountAndReceiptsIdentifyCommittedRows() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let first = try await writer.record(record(" Record "), at: now)
        try await writer.update(first.id, with: LookupSnapshot(headword: "record"))
        try await writer.update(first.id, with: LookupSnapshot(explanation: "answer"))
        try await writer.update(first.id, with: LookupSnapshot())
        #expect(try entry(first.id).count == 1)
        let second = try await writer.record(record("RECORD"), at: now.addingTimeInterval(60))
        #expect(first == second)
        let saved = try entry(first.id)
        #expect(saved.count == 2)
        #expect(saved.query == "RECORD")
        #expect(saved.date == now.addingTimeInterval(60))
        #expect(saved.explanation == "answer")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "1")
        await writer.close()
    }

    @Test func differentSentencesAndRepeatedWordLocationsHaveDistinctIdentities() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let verb = SentenceContext(sentence: "They record a record.", target: NSRange(location: 5, length: 6))
        let noun = SentenceContext(sentence: verb.sentence, target: NSRange(location: 14, length: 6))
        let other = SentenceContext(sentence: "A record lasts.", target: NSRange(location: 2, length: 6), complete: false)
        let plain = try await writer.record(record(), at: now)
        let a = try await writer.record(record(sentence: verb), at: now)
        let b = try await writer.record(record(sentence: noun), at: now)
        let c = try await writer.record(record(sentence: other), at: now)
        #expect(Set([plain.id, a.id, b.id, c.id]).count == 4)
        #expect(try entry(a.id).context?.location == 5)
        #expect(try entry(b.id).context?.location == 14)
        #expect(try entry(c.id).context?.complete == false)
        let repeated = try await writer.record(record(sentence: noun), at: now)
        #expect(repeated.id == b.id)
        #expect(try entry(b.id).count == 2)
        #expect(try entry(a.id).count == 1)
        await writer.close()
    }

    @Test func sameDayUsesCalendarAcrossTwentyFiveHourDSTDayAndClockReversal() async throws {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let early = try #require(local.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 0, minute: 10)))
        let late = try #require(local.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 23, minute: 50)))
        #expect(late.timeIntervalSince(early) > 24 * 3600)
        let writer = HistoryLookupWriter(url: url, calendar: local)
        let first = try await writer.record(record(), at: early)
        let second = try await writer.record(record(), at: late)
        let reversed = try await writer.record(record(), at: early)
        #expect(first.id == second.id)
        #expect(first.id == reversed.id)
        #expect(try entry(first.id).count == 3)
        #expect(try entry(first.id).date == early)
        let tomorrow = try #require(local.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 0, minute: 1)))
        let next = try await writer.record(record(), at: tomorrow)
        #expect(next.id != first.id)
        let yesterday = try #require(local.date(byAdding: .day, value: -1, to: early))
        let old = try await writer.record(record(), at: yesterday)
        #expect(old.id != first.id && old.id != next.id)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "3")
        await writer.close()
    }

    @Test func springDSTAdjacentDaysDoNotDeduplicateByElapsedSeconds() async throws {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let before = try #require(local.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 0, minute: 30)))
        let after = try #require(local.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 0, minute: 15)))
        #expect(after.timeIntervalSince(before) < 24 * 3600)
        let writer = HistoryLookupWriter(url: url, calendar: local)
        let first = try await writer.record(record(), at: before)
        let second = try await writer.record(record(), at: after)
        #expect(first.id != second.id)
        await writer.close()
    }

    @Test func futureUnfavoritedDateDoesNotBreakSameDayMatchingOrSelectAnotherDay() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let first = try await writer.record(record(), at: now)
        _ = try await writer.setFavorite(first.id, true, at: now)
        let future = now.addingTimeInterval(7 * 86_400)
        _ = try await writer.setFavorite(first.id, false, at: future)
        let same = try await writer.record(record(), at: now.addingTimeInterval(-60))
        #expect(same.id == first.id)
        #expect(!same.isFavorite)
        #expect(try entry(first.id).unfavoritedAt == future)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT date FROM entries WHERE id='\(first.id.uuidString)'") == String(future.timeIntervalSince1970))
        let next = try await writer.record(record(), at: now.addingTimeInterval(86_400))
        #expect(next.id != first.id)
        await writer.close()
    }

    @Test func duplicateCandidatesChooseSameOrderingAsFullStore() async throws {
        let full = store()
        let firstID = try #require(full.begin(query: "record", sentence: nil, at: now))
        var highKeptSince = try entry(firstID)
        highKeptSince.id = UUID()
        highKeptSince.date = now.addingTimeInterval(-60)
        highKeptSince.unfavoritedAt = now.addingTimeInterval(86_400)
        var tie = highKeptSince
        tie.id = UUID()
        try HistoryWriterSQLite.connection(url) { db in
            try HistoryWriterSQLite.save(highKeptSince, in: db)
            try HistoryWriterSQLite.save(tie, in: db)
        }
        full.reload()
        #expect(full.entries.first?.id == tie.id)
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record(), at: now)
        #expect(receipt.id == tie.id)
        #expect(try entry(tie.id).count == 2)
        #expect(try entry(highKeptSince.id).count == 1)
        #expect(try entry(firstID).count == 1)
        await writer.close()
    }

    @Test func favoritesApplyToEveryDateSentenceAndOccurrenceAndAreInherited() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let sentence = "They record a record."
        let verb = SentenceContext(sentence: sentence, target: NSRange(location: 5, length: 6))
        let noun = SentenceContext(sentence: sentence, target: NSRange(location: 14, length: 6))
        let first = try await writer.record(record(), at: now.addingTimeInterval(-500 * 86_400))
        let second = try await writer.record(record(" RECORD ", sentence: verb), at: now)
        let third = try await writer.record(record(sentence: noun), at: now)
        let unrelated = try await writer.record(record("other"), at: now)
        let starred = try await writer.setFavorite(second.id, true, at: now)
        #expect(starred == HistoryLookupWriter.Receipt(id: second.id, isFavorite: true))
        for id in [first.id, second.id, third.id] { #expect(try entry(id).isFavorite) }
        #expect(try !entry(unrelated.id).isFavorite)
        let inherited = try await writer.record(record(), at: now.addingTimeInterval(86_400))
        #expect(inherited.isFavorite)
        #expect(try entry(inherited.id).isFavorite)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries WHERE favorite=1") == "4")
        let unstarDate = now.addingTimeInterval(2 * 86_400)
        let unstarred = try await writer.setFavorite(third.id, false, at: unstarDate)
        #expect(!unstarred.isFavorite && unstarred.id == third.id)
        for id in [first.id, second.id, third.id, inherited.id] {
            let saved = try entry(id)
            #expect(!saved.isFavorite)
            #expect(saved.unfavoritedAt == unstarDate)
            #expect(saved.keptSince == unstarDate)
        }
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries WHERE favorite=1") == "0")
        _ = try await writer.setFavorite(first.id, false, at: unstarDate.addingTimeInterval(60))
        #expect(try entry(first.id).unfavoritedAt == unstarDate)
        let noLongerInherited = try await writer.record(record(), at: now.addingTimeInterval(3 * 86_400))
        #expect(!noLongerInherited.isFavorite)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "6") // Writer intentionally never purges.
        await writer.close()
    }

    @Test func sameDayLegacyHalfStarredEntryInheritsOlderWordFavorite() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let sameDay = try await writer.record(record(), at: now)
        var older = HistoryEntry(date: now.addingTimeInterval(-500 * 86_400), query: " RECORD ")
        older.isFavorite = true
        try HistoryWriterSQLite.connection(url) { try HistoryWriterSQLite.save(older, in: $0) }
        #expect(try !entry(sameDay.id).isFavorite)
        let receipt = try await writer.record(record(snapshot: LookupSnapshot(explanation: "new result")), at: now)
        #expect(receipt.id == sameDay.id)
        #expect(receipt.isFavorite)
        let saved = try entry(sameDay.id)
        #expect(saved.isFavorite)
        #expect(saved.count == 2)
        #expect(saved.explanation == "new result")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT favorite FROM entries WHERE id='\(sameDay.id.uuidString)'") == "1")
        #expect(try entry(older.id) == older)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "2")
        await writer.close()
    }

    @Test func cancelledCandidateScanStopsBeforeDecodingRowsAndLeavesConnectionUsable() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let original = try await writer.record(record(), at: now)
        let readsBefore = await writer.candidateRowReads
        let scansBefore = await writer.candidateScans
        await writer.configureForTesting(writeFault: { sql in
            // Cancel this operation after the optimistic protocol's entry check but before its row loop.
            // No clock/sleep or cross-thread scheduling race is needed to exercise the scan's bound.
            if sql == "BEGIN" { withUnsafeCurrentTask { $0?.cancel() } }
            return false
        })
        let payload = record()
        let date = now
        let operation = Task { try await writer.record(payload, at: date) }
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(await writer.candidateScans == scansBefore + 1)
        #expect(await writer.candidateRowReads == readsBefore)
        #expect(try entry(original.id).count == 1)
        await writer.configureForTesting()
        let retry = try await writer.record(record(), at: now)
        #expect(retry.id == original.id)
        #expect(try entry(original.id).count == 2)
        await writer.close()
    }

    @Test func partialAndEmptySnapshotsPreserveCompleteAnswersAndMergeTranslations() async throws {
        let context = HistoryEntry.Context(sentence: "A record lasts.", location: 2, length: 6,
                                           meaningZh: "合成释义", sentenceZh: "合成译文")
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let original = LookupSnapshot(headword: "record", derivedWord: "records",
                                      prons: [.init(partOfSpeech: "noun", transcription: "synthetic")],
                                      definitionTranslations: ["first": "一", "second": "二"],
                                      explanation: "complete", explanationTitle: "complete title", engine: "test", context: context)
        let sentence = context.sentenceContext
        let receipt = try await writer.record(record(sentence: sentence, snapshot: original), at: now)
        let partial = LookupSnapshot(definitionTranslations: ["first": "新一"],
                                     explanation: "partial（未完：生成被中断）", explanationTitle: "partial title", engine: "other",
                                     context: .init(sentence: context.sentence, location: 2, length: 6))
        try await writer.update(receipt.id, with: partial)
        _ = try await writer.record(record(sentence: sentence, snapshot: partial), at: now)
        try await writer.update(receipt.id, with: LookupSnapshot())
        let saved = try entry(receipt.id)
        #expect(saved.explanation == "complete")
        #expect(saved.explanationTitle == "complete title")
        #expect(saved.engine == "test")
        #expect(saved.context == context)
        #expect(saved.derivedWord == "records")
        #expect(saved.prons == original.prons)
        #expect(saved.definitionTranslations == ["first": "新一", "second": "二"])
        #expect(saved.count == 2)
        let incomplete = try await writer.record(record("new", snapshot: partial), at: now)
        #expect(try entry(incomplete.id).explanation.hasSuffix("（未完：生成被中断）"))
        try await writer.update(incomplete.id, with: LookupSnapshot(explanation: "finished"))
        #expect(try entry(incomplete.id).explanation == "finished")
        await writer.close()
    }

    @Test func exactSnapshotUpdatesPreserveConcurrentCountFavoriteAndDoNotScan() async throws {
        let full = store()
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record(), at: now)
        full.reload()
        _ = full.begin(query: "record", sentence: nil, at: now)
        full.setFavorite(receipt.id, true)
        let reads = await writer.candidateRowReads
        let scans = await writer.candidateScans
        let exact = await writer.exactRowReads
        await writer.configureForTesting(afterCandidateRead: { _ in
            throw HistoryWriterSQLite.Error(message: "An exact update must not enter candidate scanning")
        })
        try await writer.update(receipt.id, with: LookupSnapshot(explanation: "late answer"))
        #expect(await writer.candidateRowReads == reads)
        #expect(await writer.candidateScans == scans)
        #expect(await writer.exactRowReads == exact + 1)
        let saved = try entry(receipt.id)
        #expect(saved.count == 2)
        #expect(saved.isFavorite)
        #expect(saved.explanation == "late answer")
        full.reload()
        #expect(full.entries.first == saved)
        await writer.close()
    }

    @Test func deletedEntryIsNotResurrectedByLateSnapshotOrFavorite() async throws {
        let full = store()
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record(), at: now)
        full.reload()
        full.remove([receipt.id])
        await #expect(throws: HistoryLookupWriter.Failure.missingEntry) {
            try await writer.update(receipt.id, with: LookupSnapshot(explanation: "late"))
        }
        await #expect(throws: HistoryLookupWriter.Failure.missingEntry) {
            try await writer.setFavorite(receipt.id, true, at: now)
        }
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "0")
        await writer.close()
    }

    @Test func candidateReadReleasesWriteLockAndRetriesConcurrentCountAndFavorite() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let original = try await writer.record(record(), at: now)
        let file = url
        await writer.configureForTesting(afterCandidateRead: { attempt in
            guard attempt == 0 else { return }
            // With timeout zero this can succeed only if the writer holds no write lock or active read snapshot.
            try HistoryWriterSQLite.connection(file) { db in
                try HistoryWriterSQLite.execute(db, "BEGIN IMMEDIATE")
                var changed = try #require(HistoryWriterSQLite.entries(file).first { $0.id == original.id })
                changed.count += 10
                changed.isFavorite = true
                try HistoryWriterSQLite.save(changed, in: db)
                try HistoryWriterSQLite.execute(db, "COMMIT")
            }
        })
        let receipt = try await writer.record(record(snapshot: LookupSnapshot(explanation: "new result")), at: now)
        #expect(receipt.id == original.id && receipt.isFavorite)
        #expect(try entry(receipt.id).count == 12)
        #expect(try entry(receipt.id).explanation == "new result")
        #expect(await writer.candidateScans == 3) // Initial record plus two attempts.
        await writer.close()
    }

    @Test func concurrentNewFavoriteIsInheritedAfterVersionRetry() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let file = url
        var old = HistoryEntry(date: now.addingTimeInterval(-365 * 86_400), query: " RECORD ")
        old.isFavorite = true
        let favorite = old
        await writer.configureForTesting(afterCandidateRead: { attempt in
            if attempt == 0 { try HistoryWriterSQLite.connection(file) { try HistoryWriterSQLite.save(favorite, in: $0) } }
        })
        let receipt = try await writer.record(record(), at: now)
        #expect(receipt.id != favorite.id && receipt.isFavorite)
        #expect(await writer.candidateScans == 2)
        #expect(try entry(receipt.id).count == 1)
        await writer.close()
    }

    @Test func concurrentDeletionDuringRecordIsRevalidatedWithoutResurrectingOldID() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let old = try await writer.record(record(), at: now)
        let file = url
        await writer.configureForTesting(afterCandidateRead: { attempt in
            if attempt == 0 { try HistoryWriterSQLite.execute(file, "DELETE FROM entries WHERE id='\(old.id.uuidString)'") }
        })
        let replacement = try await writer.record(record(), at: now)
        #expect(replacement.id != old.id)
        #expect(try HistoryWriterSQLite.entries(url).map(\.id) == [replacement.id])
        #expect(try entry(replacement.id).count == 1)
        await writer.close()
    }

    @Test func favoriteScanRetriesWhenAnotherOccurrenceAppears() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let original = try await writer.record(record(), at: now)
        let file = url
        let added = HistoryEntry(date: now.addingTimeInterval(-86_400), query: "RECORD")
        await writer.configureForTesting(afterCandidateRead: { attempt in
            if attempt == 0 { try HistoryWriterSQLite.connection(file) { try HistoryWriterSQLite.save(added, in: $0) } }
        })
        let receipt = try await writer.setFavorite(original.id, true, at: now)
        #expect(receipt.isFavorite)
        #expect(try entry(original.id).isFavorite)
        #expect(try entry(added.id).isFavorite)
        #expect(await writer.candidateScans == 3)
        await writer.close()
    }

    @Test func favoriteSourceDeletedDuringScanReportsMissingInsteadOfFalseReceipt() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let original = try await writer.record(record(), at: now)
        let file = url
        await writer.configureForTesting(afterCandidateRead: { attempt in
            if attempt == 0 { try HistoryWriterSQLite.execute(file, "DELETE FROM entries WHERE id='\(original.id.uuidString)'") }
        })
        await #expect(throws: HistoryLookupWriter.Failure.missingEntry) {
            try await writer.setFavorite(original.id, true, at: now)
        }
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "0")
        await writer.close()
    }

    @Test func persistentDataVersionChangesRetryAtMostThreeTimesWithoutWriting() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let original = try await writer.record(record(), at: now)
        try HistoryWriterSQLite.execute(url, "CREATE TABLE interleavings(attempt INTEGER)")
        let file = url
        await writer.configureForTesting(afterCandidateRead: { attempt in
            try HistoryWriterSQLite.execute(file, "INSERT INTO interleavings VALUES(\(attempt))")
        })
        await #expect(throws: HistoryLookupWriter.Failure.busy) { try await writer.record(record(), at: now) }
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT group_concat(attempt, ',') FROM interleavings") == "0,1,2")
        #expect(await writer.candidateScans == 4)
        #expect(try entry(original.id).count == 1)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "1")
        await writer.close()
    }

    @Test func trueWriteLockReportsBusyWithoutQuarantiningOrCounting() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar, busyTimeout: 0)
        let original = try await writer.record(record(), at: now)
        let lock = try HistoryWriterSQLite.open(url)
        defer { sqlite3_close(lock) }
        try HistoryWriterSQLite.execute(lock, "BEGIN IMMEDIATE")
        await #expect(throws: HistoryLookupWriter.Failure.busy) { try await writer.record(record(), at: now) }
        await #expect(throws: HistoryLookupWriter.Failure.busy) {
            try await writer.update(original.id, with: LookupSnapshot(explanation: "blocked"))
        }
        await #expect(throws: HistoryLookupWriter.Failure.busy) { try await writer.setFavorite(original.id, true, at: now) }
        #expect(try entry(original.id).count == 1)
        #expect(try entry(original.id).explanation.isEmpty)
        #expect(try backups().isEmpty)
        try HistoryWriterSQLite.execute(lock, "ROLLBACK")
        let successful = try await writer.record(record(), at: now)
        #expect(successful.id == original.id)
        #expect(try entry(original.id).count == 2)
        await writer.close()
    }

    @Test func busyFirstOpenDoesNotReplaceOrQuarantineDatabase() async throws {
        let initial = HistoryLookupWriter(url: url, calendar: calendar)
        let original = try await initial.record(record(), at: now)
        await initial.close()
        let lock = try HistoryWriterSQLite.open(url)
        defer { sqlite3_close(lock) }
        try HistoryWriterSQLite.execute(lock, "BEGIN IMMEDIATE")
        let writer = HistoryLookupWriter(url: url, calendar: calendar, busyTimeout: 0)
        await #expect(throws: HistoryLookupWriter.Failure.busy) { try await writer.record(record(), at: now) }
        #expect(try HistoryWriterSQLite.entries(url).map(\.id) == [original.id])
        #expect(try backups().isEmpty)
        try HistoryWriterSQLite.execute(lock, "ROLLBACK")
        let retry = try await writer.record(record(), at: now)
        #expect(retry.id == original.id)
        #expect(try entry(original.id).count == 2)
        await writer.close()
    }

    @Test func failedUpsertAndCommitRollBackRecordWithoutReturningReceipt() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let original = try await writer.record(record(snapshot: LookupSnapshot(explanation: "original")), at: now)
        let before = try entry(original.id)
        // The update is an UPSERT and therefore starts INSERT, not UPDATE.
        await writer.configureForTesting(writeFault: { $0.hasPrefix("INSERT INTO entries") })
        await #expect(throws: HistoryLookupWriter.Failure.self) {
            try await writer.record(record(snapshot: LookupSnapshot(explanation: "must roll back")), at: now)
        }
        await #expect(throws: HistoryLookupWriter.Failure.self) {
            try await writer.update(original.id, with: LookupSnapshot(explanation: "also roll back"))
        }
        #expect(try entry(original.id) == before)
        var commits = 0
        await writer.configureForTesting(writeFault: { sql in
            guard sql == "COMMIT" else { return false }
            commits += 1
            return commits == 2 // Permit the read transaction's COMMIT; fail the write COMMIT.
        })
        await #expect(throws: HistoryLookupWriter.Failure.self) {
            try await writer.record(record(snapshot: LookupSnapshot(explanation: "not committed")), at: now)
        }
        #expect(try entry(original.id) == before)
        await writer.configureForTesting(writeFault: { $0 == "COMMIT" })
        await #expect(throws: HistoryLookupWriter.Failure.self) {
            try await writer.update(original.id, with: LookupSnapshot(explanation: "uncommitted update"))
        }
        #expect(try entry(original.id) == before)
        await writer.configureForTesting()
        let retry = try await writer.record(record(), at: now)
        #expect(retry.id == original.id)
        #expect(try entry(original.id).count == 2)
        await writer.close()
    }

    @Test func failedNewRecordCommitLeavesNoRowAndDoesNotRetryWrite() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        var inserts = 0
        var commits = 0
        await writer.configureForTesting(writeFault: { sql in
            if sql.hasPrefix("INSERT INTO entries") { inserts += 1 }
            if sql == "COMMIT" { commits += 1; return commits == 2 }
            return false
        })
        await #expect(throws: HistoryLookupWriter.Failure.self) { try await writer.record(record(), at: now) }
        #expect(inserts == 1)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "0")
        #expect(await writer.candidateScans == 1)
        await writer.close()
    }

    @Test func favoriteBatchRollsBackAfterPartialUpsertAndFailedCommit() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let a = try await writer.record(record(), at: now)
        let b = try await writer.record(record(), at: now.addingTimeInterval(86_400))
        var writes = 0
        await writer.configureForTesting(writeFault: { sql in
            guard sql.hasPrefix("INSERT INTO entries") else { return false }
            writes += 1
            return writes == 2
        })
        await #expect(throws: HistoryLookupWriter.Failure.self) { try await writer.setFavorite(a.id, true, at: now) }
        #expect(try !entry(a.id).isFavorite && !entry(b.id).isFavorite)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries WHERE favorite=1") == "0")
        await writer.configureForTesting()
        _ = try await writer.setFavorite(a.id, true, at: now)
        var commits = 0
        await writer.configureForTesting(writeFault: { sql in
            guard sql == "COMMIT" else { return false }
            commits += 1
            return commits == 2
        })
        await #expect(throws: HistoryLookupWriter.Failure.self) { try await writer.setFavorite(a.id, false, at: now) }
        for id in [a.id, b.id] {
            #expect(try entry(id).isFavorite)
            #expect(try entry(id).unfavoritedAt == nil)
        }
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries WHERE favorite=1") == "2")
        await writer.close()
    }

    @Test func newerDatabaseNeverReceivesRecordSnapshotOrFavoriteWrites() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let original = try await writer.record(record(), at: now)
        let before = try entry(original.id)
        try HistoryWriterSQLite.execute(url, "PRAGMA user_version = 99")
        await #expect(throws: HistoryLookupWriter.Failure.newerDatabase) { try await writer.record(record(), at: now) }
        await #expect(throws: HistoryLookupWriter.Failure.newerDatabase) {
            try await writer.update(original.id, with: LookupSnapshot(explanation: "future"))
        }
        await #expect(throws: HistoryLookupWriter.Failure.newerDatabase) { try await writer.setFavorite(original.id, true, at: now) }
        await writer.close()
        let fresh = HistoryLookupWriter(url: url, calendar: calendar)
        await #expect(throws: HistoryLookupWriter.Failure.newerDatabase) { try await fresh.record(record(), at: now) }
        #expect(try entry(original.id) == before)
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA user_version") == "99")
        #expect(try backups().isEmpty)
        await fresh.close()
    }

    @Test func schemaVersionChangedBetweenCandidateAndWriteIsNeverOverwritten() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let original = try await writer.record(record(), at: now)
        let file = url
        await writer.configureForTesting(afterCandidateRead: { attempt in
            if attempt == 0 { try HistoryWriterSQLite.execute(file, "PRAGMA user_version = 99") }
        })
        await #expect(throws: HistoryLookupWriter.Failure.newerDatabase) { try await writer.record(record(), at: now) }
        #expect(try entry(original.id).count == 1)
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA user_version") == "99")
        await writer.close()
    }

    @Test func corruptDatabaseIsReportedAndNeverQuarantined() async throws {
        let broken = Data(repeating: 0x41, count: 8192)
        try broken.write(to: url)
        let writer = HistoryLookupWriter(url: url, busyTimeout: 0)
        await #expect(throws: HistoryLookupWriter.Failure.corruptDatabase) { try await writer.record(record(), at: now) }
        #expect(try Data(contentsOf: url) == broken)
        #expect(try backups().isEmpty)
        await writer.close()
    }

    @Test func unreadableRowsAndExpiredEntriesRemainUntouched() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let old = try await writer.record(record("old"), at: now.addingTimeInterval(-1000 * 86_400))
        let invalidID = UUID()
        let badContextID = UUID()
        let badContext = try JSONSerialization.data(withJSONObject: [
            "id": badContextID.uuidString, "query": "record", "date": now.timeIntervalSinceReferenceDate,
            "context": ["sentence": "short", "location": 100, "length": 6]
        ])
        try HistoryWriterSQLite.connection(url) { db in
            try HistoryWriterSQLite.save(id: invalidID.uuidString, date: now.timeIntervalSince1970, data: Data([0]), favorite: true, in: db)
            try HistoryWriterSQLite.save(id: badContextID.uuidString, date: now.timeIntervalSince1970, data: badContext, in: db)
        }
        let rawBefore = try HistoryWriterSQLite.scalar(url, "SELECT group_concat(id || ':' || hex(entry), '|') FROM entries WHERE id IN ('\(invalidID.uuidString)','\(badContextID.uuidString)')")
        let valid = try await writer.record(record(), at: now)
        _ = try await writer.setFavorite(valid.id, true, at: now)
        _ = try await writer.setFavorite(valid.id, false, at: now)
        for id in [invalidID, badContextID] {
            await #expect(throws: HistoryLookupWriter.Failure.missingEntry) {
                try await writer.update(id, with: LookupSnapshot(explanation: "must not replace unreadable data"))
            }
        }
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT group_concat(id || ':' || hex(entry), '|') FROM entries WHERE id IN ('\(invalidID.uuidString)','\(badContextID.uuidString)')") == rawBefore)
        #expect(try entry(old.id).query == "old")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "4")
        #expect(try backups().isEmpty)
        await writer.close()
    }

    @Test func writerPreservesReviewCardAssociationLogAndRowIdentity() async throws {
        let full = store()
        let sentence = SentenceContext(sentence: "A record lasts.", target: NSRange(location: 2, length: 6))
        let id = try #require(full.begin(query: "record", sentence: sentence, at: now))
        full.update(id, with: LookupSnapshot(context: .init(sentence: sentence.sentence, location: 2, length: 6, meaningZh: "合成释义")))
        let source = try #require(full.entries.first)
        let card = try #require(full.enrollReviewCard(from: source))
        #expect(full.submitReview(cardID: card.id, rating: .good, at: now) != nil)
        let rowID = try HistoryWriterSQLite.scalar(url, "SELECT rowid FROM entries WHERE id='\(id.uuidString)'")
        let cardBefore = try HistoryWriterSQLite.scalar(url, "SELECT quote(entry_id) || ':' || reps || ':' || due FROM review_cards")
        let logBefore = try HistoryWriterSQLite.scalar(url, "SELECT hex(previous_state_json) FROM review_log")
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record(sentence: sentence), at: now)
        #expect(receipt.id == id)
        try await writer.update(id, with: LookupSnapshot(explanation: "updated"))
        _ = try await writer.setFavorite(id, true, at: now)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT rowid FROM entries WHERE id='\(id.uuidString)'") == rowID)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT quote(entry_id) || ':' || reps || ':' || due FROM review_cards") == cardBefore)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT hex(previous_state_json) FROM review_log") == logBefore)
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA foreign_key_check") == nil)
        full.reload()
        full.remove([id])
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT entry_id IS NULL FROM review_cards") == "1")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM review_log") == "1")
        await writer.close()
    }

    @Test func writerEnforcesForeignKeysAndRollsBackConstraintFailure() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record(), at: now)
        let before = try entry(receipt.id)
        try HistoryWriterSQLite.execute(url, """
            CREATE TABLE fk_probe(parent TEXT REFERENCES entries(id));
            CREATE TRIGGER enforce_writer_foreign_keys AFTER UPDATE ON entries BEGIN
                INSERT INTO fk_probe VALUES ('nonexistent-parent');
            END;
            """)
        await #expect(throws: HistoryLookupWriter.Failure.self) {
            try await writer.update(receipt.id, with: LookupSnapshot(explanation: "must fail"))
        }
        #expect(try entry(receipt.id) == before)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM fk_probe") == "0")
        await writer.close()
    }

    @Test func realDeferredCommitFailureRollsBackWithoutCountingTwice() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record(), at: now)
        try HistoryWriterSQLite.execute(url, """
            CREATE TABLE deferred_probe(parent TEXT REFERENCES entries(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER reject_commit AFTER UPDATE ON entries BEGIN
                INSERT INTO deferred_probe VALUES ('nonexistent-parent');
            END;
            """)
        await #expect(throws: HistoryLookupWriter.Failure.self) { try await writer.record(record(), at: now) }
        #expect(try entry(receipt.id).count == 1)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM deferred_probe") == "0")
        try HistoryWriterSQLite.execute(url, "DROP TRIGGER reject_commit")
        let retry = try await writer.record(record(), at: now)
        #expect(retry.id == receipt.id)
        #expect(try entry(receipt.id).count == 2)
        await writer.close()
    }

    @Test func writerStreamsLargeCandidateSetAndExactUpdatesStayConstantCost() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar, busyTimeout: 10_000)
        let target = try await writer.record(record(), at: now)
        let count = 10_000
        try HistoryWriterSQLite.connection(url) { db in
            try HistoryWriterSQLite.execute(db, "BEGIN IMMEDIATE")
            for index in 0..<count {
                var candidate = HistoryEntry(date: now, query: "synthetic-\(index)")
                candidate.explanation = String(repeating: "x", count: 64)
                try HistoryWriterSQLite.save(candidate, in: db)
            }
            // Old nonfavorite rows are filtered before decoding, not loaded into a cache.
            for index in 0..<100 {
                try HistoryWriterSQLite.save(HistoryEntry(date: now.addingTimeInterval(-1000 * 86_400), query: "expired-\(index)"), in: db)
            }
            try HistoryWriterSQLite.execute(db, "COMMIT")
        }
        let before = await writer.candidateRowReads
        let repeated = try await writer.record(record(), at: now)
        #expect(repeated.id == target.id)
        #expect(await writer.candidateRowReads == before + count + 1)
        #expect(await writer.peakRetainedCandidateEntries == 1)
        let afterScan = await writer.candidateRowReads
        let exactBefore = await writer.exactRowReads
        for index in 0..<10 {
            try await writer.update(target.id, with: LookupSnapshot(explanation: "incremental \(index)"))
        }
        #expect(await writer.candidateRowReads == afterScan)
        #expect(await writer.exactRowReads == exactBefore + 10)
        #expect(try entry(target.id).count == 2)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == String(count + 101))
        await writer.close()
    }

    @Test func purgeDeletesOnlyBoundedBatchesOfExpiredDecodedEntries() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let recent = try await writer.record(record("recent"), at: now)
        let cutoff = try #require(calendar.date(byAdding: .day, value: -30, to: now))
        let boundary = HistoryEntry(date: cutoff, query: "exact-boundary")
        try HistoryWriterSQLite.connection(url) { db in
            try HistoryWriterSQLite.execute(db, "BEGIN IMMEDIATE")
            for index in 0..<140 {
                try HistoryWriterSQLite.save(HistoryEntry(date: cutoff.addingTimeInterval(-1), query: "expired-\(index)"), in: db)
            }
            try HistoryWriterSQLite.save(boundary, in: db)
            try HistoryWriterSQLite.execute(db, "COMMIT")
        }
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now, limit: 3) == 3)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "139")
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now, limit: 10_000) == 128)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "11")
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now) == 9)
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now) == 0)
        #expect(try Set(HistoryWriterSQLite.entries(url).map(\.id)) == Set([recent.id, boundary.id]))
        await writer.close()
    }

    @Test func invalidPurgeBoundsAreLazyNoOps() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        #expect(try await writer.purgeExpired(retentionDays: 0, at: now) == 0)
        #expect(try await writer.purgeExpired(retentionDays: -1, at: now) == 0)
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now, limit: 0) == 0)
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now, limit: -1) == 0)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(await writer.candidateScans == 0)
        await writer.close()
    }

    @Test func purgePreservesMalformedRowsFutureUnstarringAndHalfStarredWords() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        _ = try await writer.record(record("recent"), at: now)
        let oldDate = now.addingTimeInterval(-500 * 86_400)
        let malformed = UUID()
        var deferred = HistoryEntry(date: oldDate, query: "recently-unstarred")
        deferred.unfavoritedAt = now.addingTimeInterval(86_400)
        var favorite = HistoryEntry(date: oldDate, query: " PROTECTED ")
        favorite.isFavorite = true
        let unstarredOccurrence = HistoryEntry(date: oldDate, query: "protected")
        let expired = HistoryEntry(date: oldDate, query: "expired")
        try HistoryWriterSQLite.connection(url) { db in
            try HistoryWriterSQLite.save(id: malformed.uuidString, date: oldDate.timeIntervalSince1970, data: Data([0]), in: db)
            try HistoryWriterSQLite.save(deferred, in: db)
            try HistoryWriterSQLite.save(favorite, in: db)
            try HistoryWriterSQLite.save(unstarredOccurrence, in: db)
            try HistoryWriterSQLite.save(expired, in: db)
        }
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now) == 1)
        #expect(try entry(deferred.id) == deferred)
        #expect(try entry(favorite.id) == favorite)
        #expect(try entry(unstarredOccurrence.id) == unstarredOccurrence)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT hex(entry) FROM entries WHERE id='\(malformed.uuidString)'") == "00")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries WHERE id='\(expired.id.uuidString)'") == "0")
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now) == 0)
        await writer.close()
    }

    @Test func protectedExpiredRowsDoNotStarveLaterPurgeCandidates() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        _ = try await writer.record(record("recent"), at: now)
        let oldDate = now.addingTimeInterval(-500 * 86_400)
        var favorite = HistoryEntry(date: oldDate, query: "protected")
        favorite.isFavorite = true
        let expired = HistoryEntry(date: oldDate, query: "deletable")
        try HistoryWriterSQLite.connection(url) { db in
            for _ in 0..<130 {
                try HistoryWriterSQLite.save(HistoryEntry(date: oldDate, query: "protected"), in: db)
            }
            try HistoryWriterSQLite.save(favorite, in: db)
            try HistoryWriterSQLite.save(expired, in: db)
        }
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now, limit: 1) == 1)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries WHERE id='\(expired.id.uuidString)'") == "0")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "132")
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now, limit: 1) == 0)
        await writer.close()
    }

    @Test func purgeRetriesAndProtectsConcurrentFavoriteOutsideItsWriteLock() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let source = try await writer.record(record(), at: now.addingTimeInterval(-500 * 86_400))
        let file = url
        var newlyStarred = HistoryEntry(date: now, query: " RECORD ")
        newlyStarred.isFavorite = true
        let protected = newlyStarred
        let scans = await writer.candidateScans
        await writer.configureForTesting(afterCandidateRead: { attempt in
            guard attempt == 0 else { return }
            try HistoryWriterSQLite.connection(file) { db in
                try HistoryWriterSQLite.execute(db, "BEGIN IMMEDIATE")
                try HistoryWriterSQLite.save(protected, in: db)
                try HistoryWriterSQLite.execute(db, "COMMIT")
            }
        })
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now) == 0)
        #expect(await writer.candidateScans == scans + 2)
        #expect(try entry(source.id).query == "record")
        #expect(try entry(protected.id).isFavorite)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "2")
        await writer.close()
    }

    @Test func purgeDeleteAndCommitFaultsRollBackWithoutBreakingLaterRecords() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let oldDate = now.addingTimeInterval(-500 * 86_400)
        let first = try await writer.record(record("first"), at: oldDate)
        let second = try await writer.record(record("second"), at: oldDate)
        let before = try HistoryWriterSQLite.entries(url)
        var deletes = 0
        await writer.configureForTesting(writeFault: { sql in
            guard sql.hasPrefix("DELETE FROM entries") else { return false }
            deletes += 1
            return deletes == 2
        })
        await #expect(throws: HistoryLookupWriter.Failure.self) {
            try await writer.purgeExpired(retentionDays: 30, at: now)
        }
        #expect(try HistoryWriterSQLite.entries(url) == before)
        var commits = 0
        await writer.configureForTesting(writeFault: { sql in
            guard sql == "COMMIT" else { return false }
            commits += 1
            return commits == 2
        })
        await #expect(throws: HistoryLookupWriter.Failure.self) {
            try await writer.purgeExpired(retentionDays: 30, at: now)
        }
        #expect(try HistoryWriterSQLite.entries(url) == before)
        await writer.configureForTesting()
        let later = try await writer.record(record("first", snapshot: LookupSnapshot(explanation: "later result")), at: now)
        #expect(later.id != first.id)
        #expect(try entry(first.id).count == 1)
        #expect(try entry(second.id).count == 1)
        #expect(try entry(later.id).explanation == "later result")
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now) == 2)
        #expect(try HistoryWriterSQLite.entries(url).map(\.id) == [later.id])
        await writer.close()
    }

    @Test func purgeNullsReviewAssociationButPreservesCardAndReviewLog() async throws {
        let full = store()
        let oldDate = now.addingTimeInterval(-500 * 86_400)
        let sentence = SentenceContext(sentence: "A record lasts.", target: NSRange(location: 2, length: 6))
        let id = try #require(full.begin(query: "record", sentence: sentence, at: oldDate))
        full.update(id, with: LookupSnapshot(context: .init(sentence: sentence.sentence, location: 2, length: 6, meaningZh: "合成释义")))
        let source = try #require(full.entries.first)
        let card = try #require(full.enrollReviewCard(from: source))
        #expect(full.submitReview(cardID: card.id, rating: .good, at: now) != nil)
        let cardBefore = try HistoryWriterSQLite.scalar(url, "SELECT id || ':' || reps || ':' || due FROM review_cards")
        let logBefore = try HistoryWriterSQLite.scalar(url, "SELECT hex(previous_state_json) FROM review_log")
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now) == 1)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT count(*) FROM entries") == "0")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT entry_id IS NULL FROM review_cards") == "1")
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT id || ':' || reps || ':' || due FROM review_cards") == cardBefore)
        #expect(try HistoryWriterSQLite.scalar(url, "SELECT hex(previous_state_json) FROM review_log") == logBefore)
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA foreign_key_check") == nil)
        full.reload()
        #expect(full.entries.isEmpty)
        #expect(full.undoLastReview()?.entryID == nil)
        await writer.close()
    }

    @Test func writerClosesAllStatementsAndConnectionAndCanReopen() async throws {
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        let receipt = try await writer.record(record(), at: now)
        try await writer.update(receipt.id, with: LookupSnapshot(explanation: "saved"))
        _ = try await writer.setFavorite(receipt.id, true, at: now)
        await writer.close()
        await writer.close()
        // Switching away from WAL fails while another WAL connection remains open. This also detects an
        // sqlite3_close returning BUSY because a statement was leaked; that would leave the connection alive.
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA journal_mode = DELETE") == "delete")
        let reopened = try await writer.record(record(), at: now)
        #expect(reopened.id == receipt.id && reopened.isFavorite)
        #expect(try entry(receipt.id).count == 2)
        #expect(try entry(receipt.id).explanation == "saved")
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA journal_mode") == "wal")
        await writer.close()
        #expect(try HistoryWriterSQLite.scalar(url, "PRAGMA journal_mode = DELETE") == "delete")
    }

    @Test func legacyJSONFavoriteWithZeroSQLColumnSurvivesRecordPurgeAndClear() async throws {
        // Simulate a v4 DB migrated before favorite-column backfill: JSON has isFavorite = true, SQL column is 0.
        let writer = HistoryLookupWriter(url: url, calendar: calendar)
        _ = try await writer.record(record("seed"), at: now)
        let oldDate = now.addingTimeInterval(-400 * 86_400)
        var starred = HistoryEntry(date: oldDate, query: "legacy")
        starred.isFavorite = true
        let sibling = HistoryEntry(date: oldDate, query: "legacy")
        let starredData = try JSONEncoder().encode(starred)
        let siblingData = try JSONEncoder().encode(sibling)
        try HistoryWriterSQLite.connection(url) { db in
            // Also include an unreadable row to verify json_valid guards against malformed JSON.
            try HistoryWriterSQLite.execute(db, "INSERT INTO entries (id, date, entry, favorite) VALUES ('bad', 0, X'7B626164', 0)")
            for (entry, data) in [(starred, starredData), (sibling, siblingData)] {
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                #expect(sqlite3_prepare_v2(db, "INSERT INTO entries (id, date, entry, favorite) VALUES (?1, ?2, ?3, 0)", -1, &stmt, nil) == SQLITE_OK)
                sqlite3_bind_text(stmt, 1, entry.id.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_double(stmt, 2, entry.keptSince.timeIntervalSince1970)
                _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                #expect(sqlite3_step(stmt) == SQLITE_DONE)
            }
        }
        // 1. Extension purge must protect both the legacy starred row and its unstarred sibling of the same word.
        #expect(try await writer.purgeExpired(retentionDays: 30, at: now) == 0)
        // 2. New lookup of the same word must inherit favorite even when the legacy SQL column is 0.
        let fresh = try await writer.record(record("legacy"), at: now)
        #expect(fresh.isFavorite)
        // 3. HistoryStore.clearHistory() must preserve legacy JSON-favorited rows in SQLite too.
        let full = store()
        full.clearHistory()
        full.reload()
        #expect(full.entries.contains(where: { $0.id == starred.id && $0.isFavorite }))
        #expect(full.entries.contains(where: { $0.id == fresh.id && $0.isFavorite }))
        await writer.close()
    }
}
