import Foundation
import SQLite3
import Testing
@testable import Dict

@MainActor
struct AuditStorageTests {
    let temp = TemporaryDirectory()
    var url: URL { temp.url.appendingPathComponent("history.sqlite") }

    func connection(_ url: URL, _ body: (OpaquePointer?) throws -> Void) rethrows {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try body(db)
    }

    func run(_ db: OpaquePointer?, _ sql: String) {
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    func scalar(_ db: OpaquePointer?, _ sql: String) -> String? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }

    func backups() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: temp.url, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("history.sqlite.corrupt-") }
    }

    @Test func walAndUpsertPreserveRowAndForeignKey() throws {
        let store = HistoryStore(url: url)
        let id = try #require(store.begin(query: "kept", sentence: nil))
        connection(url) { db in
            #expect(scalar(db, "PRAGMA journal_mode") == "wal")
            run(db, "CREATE TABLE child (parent TEXT REFERENCES entries(id) ON DELETE CASCADE)")
            run(db, "INSERT INTO child VALUES ('\(id.uuidString)')")
            let rowid = scalar(db, "SELECT rowid FROM entries")
            store.update(id, with: LookupSnapshot(explanation: "updated"))
            #expect(scalar(db, "SELECT rowid FROM entries") == rowid)
            #expect(scalar(db, "SELECT count(*) FROM child") == "1")
            #expect(store.entries.first?.explanation == "updated")
        }
    }

    @Test func failedMigrationRollsBackDDLAndVersionTogether() {
        connection(url) { db in
            // ALTER succeeds, and the version marker is written, but final schema validation fails.
            run(db, "CREATE TABLE entries (id TEXT PRIMARY KEY, date REAL NOT NULL); PRAGMA user_version = 1")
        }
        let failed = HistoryStore(url: url)
        #expect(failed.failure != nil)
        connection(url) { db in
            #expect(scalar(db, "PRAGMA user_version") == "1")
            #expect(scalar(db, "SELECT count(*) FROM pragma_table_info('entries') WHERE name = 'favorite'") == "0")
            run(db, "ALTER TABLE entries ADD COLUMN entry BLOB")
        }
        let repaired = HistoryStore(url: url)
        #expect(repaired.failure == nil)
        #expect(repaired.begin(query: "works", sentence: nil) != nil)
        connection(url) { db in
            #expect(scalar(db, "PRAGMA user_version") == String(HistoryStore.schemaVersion))
            #expect(scalar(db, "SELECT count(*) FROM pragma_table_info('entries') WHERE name = 'favorite'") == "1")
        }
    }

    @Test func corruptDatabaseIsQuarantinedAndCopiesAreCapped() throws {
        let broken = Data(repeating: 0x41, count: 8192)
        for _ in 0..<4 {
            try broken.write(to: url)
            do {
                let store = HistoryStore(url: url)
                #expect(store.failure?.contains("隔离备份") == true)
                #expect(store.begin(query: "fresh", sentence: nil) != nil)
                #expect(store.entries.count == 1)
                let copies = try backups()
                #expect(copies.count <= 2)
                #expect(try copies.contains { try Data(contentsOf: $0.appendingPathComponent("history.sqlite")) == broken })
            }
        }
        #expect(try backups().count == 2)
    }

    @Test func corruptSidecarsStayWithTheirDatabase() throws {
        let broken = Data(repeating: 0x42, count: 8192)
        try broken.write(to: url)
        // SQLite may rewrite invalid sidecars while probing; whatever remains must be quarantined together.
        let wal = Data("original wal".utf8)
        let shm = Data("original shm".utf8)
        try wal.write(to: URL(fileURLWithPath: url.path + "-wal"))
        try shm.write(to: URL(fileURLWithPath: url.path + "-shm"))
        let store = HistoryStore(url: url)
        #expect(store.failure?.contains("隔离备份") == true)
        let backup = try #require(backups().first)
        #expect(try Data(contentsOf: backup.appendingPathComponent("history.sqlite")) == broken)
        #expect(FileManager.default.fileExists(atPath: backup.appendingPathComponent("history.sqlite-wal").path))
        #expect(FileManager.default.fileExists(atPath: backup.appendingPathComponent("history.sqlite-shm").path))
        #expect(store.begin(query: "fresh", sentence: nil) != nil)
    }

    @Test func failedCommitRestoresUnreadableCountAfterClear() throws {
        let store = HistoryStore(url: url)
        let id = try #require(store.begin(query: "kept", sentence: nil))
        connection(url) { db in
            run(db, """
                INSERT INTO entries VALUES ('bad', 0, X'00', 0);
                CREATE TABLE deferred_child (parent TEXT REFERENCES entries(id) DEFERRABLE INITIALLY DEFERRED);
                CREATE TRIGGER break_commit AFTER DELETE ON entries BEGIN
                    INSERT INTO deferred_child VALUES (old.id);
                END;
                """)
        }
        store.clearHistory()
        #expect(store.failure != nil)
        #expect(store.entries.map(\.id) == [id])
        #expect(store.unreadable == 1)
        connection(url) { db in
            #expect(scalar(db, "SELECT count(*) FROM entries") == "2")
            #expect(scalar(db, "SELECT count(*) FROM deferred_child") == "0")
        }
    }

    @Test func operationalFailuresNeverClassifyAsCorruption() {
        for code in [SQLITE_BUSY, SQLITE_LOCKED, SQLITE_READONLY, SQLITE_FULL, SQLITE_IOERR, SQLITE_CANTOPEN,
                     SQLITE_IOERR | (1 << 8), SQLITE_READONLY | (1 << 8)] {
            #expect(!HistoryStore.isCorruption(code))
        }
        #expect(HistoryStore.isCorruption(SQLITE_CORRUPT))
        #expect(HistoryStore.isCorruption(SQLITE_CORRUPT | (1 << 8)))
        #expect(HistoryStore.isCorruption(SQLITE_NOTADB))
    }

    @Test func busySchemaOpenLeavesDatabaseUntouched() throws {
        do { let store = HistoryStore(url: url); #expect(store.begin(query: "original", sentence: nil) != nil) }
        connection(url) { db in
            run(db, "BEGIN IMMEDIATE")
            let blocked = HistoryStore(url: url, busyTimeout: 1)
            #expect(blocked.failure != nil)
            #expect(blocked.begin(query: "memory only", sentence: nil) != nil)
            #expect(scalar(db, "SELECT count(*) FROM entries") == "1")
            run(db, "ROLLBACK")
        }
        #expect(try backups().isEmpty)
        let reopened = HistoryStore(url: url)
        #expect(reopened.entries.map(\.query) == ["original"])
    }

    @Test func cantOpenDoesNotMoveTheTarget() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let sentinel = url.appendingPathComponent("sentinel")
        try Data("unchanged".utf8).write(to: sentinel)
        let store = HistoryStore(url: url)
        #expect(store.failure != nil)
        #expect(try Data(contentsOf: sentinel) == Data("unchanged".utf8))
        #expect(try backups().isEmpty)
    }

    @Test func externalUnreadableRowsSyncAndFailedTransactionRestoresThem() throws {
        let store = HistoryStore(url: url)
        let id = try #require(store.begin(query: "original", sentence: nil))
        connection(url) { db in
            run(db, "INSERT INTO entries VALUES ('bad', 0, X'00', 0)")
        }
        store.writeFault = { $0.hasPrefix("INSERT") }
        #expect(store.begin(query: "rolled back", sentence: nil) == nil)
        #expect(store.unreadable == 1)
        #expect(store.entries.map(\.id) == [id])
        // A failed clear must retain the freshly loaded unreadable count as well as all entries.
        connection(url) { db in
            run(db, "CREATE TRIGGER refuse_clear BEFORE DELETE ON entries BEGIN SELECT RAISE(ABORT, 'refused'); END")
            run(db, "INSERT INTO entries VALUES ('bad2', 0, X'00', 0)")
        }
        store.clearHistory()
        #expect(store.unreadable == 2)
        #expect(store.entries.map(\.id) == [id])
        connection(url) { db in run(db, "DROP TRIGGER refuse_clear; DELETE FROM entries WHERE id LIKE 'bad%'") }
        store.reload()
        #expect(store.unreadable == 0)
        store.writeFault = nil
        store.clearHistory()
        #expect(store.unreadable == 0)
        #expect(store.entries.isEmpty)
    }
}
