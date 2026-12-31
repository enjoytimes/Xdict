import Foundation
import SQLite3
import Testing
@testable import Dict

@Suite
struct ECDictResourceProfileTests {
    private func database(at url: URL) throws {
        var connection: OpaquePointer?
        #expect(sqlite3_open(url.path, &connection) == SQLITE_OK)
        let db = try #require(connection)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, """
            CREATE TABLE ecdict (
                word TEXT PRIMARY KEY, translation TEXT, tag TEXT, collins INTEGER,
                oxford INTEGER, exchange TEXT, curated INTEGER
            );
            INSERT INTO ecdict VALUES ('resourcefixture', 'synthetic gloss', '', 1, 0, '', 1);
            """, nil, nil, nil) == SQLITE_OK)
    }

    private func value(_ sql: String, in db: OpaquePointer) throws -> Int64 {
        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK)
        let stmt = try #require(statement)
        defer { sqlite3_finalize(stmt) }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        return sqlite3_column_int64(stmt, 0)
    }

    @Test func constrainedDatabaseLimitsBothIndependentConnections() throws {
        let temp = TemporaryDirectory()
        let url = temp.url.appendingPathComponent("dictionary.sqlite")
        try database(at: url)
        let lookup = try ECDictSQLite.open(url: url, profile: .constrained)
        defer { sqlite3_close(lookup) }
        let membership = try ECDictSQLite.open(url: url, profile: .constrained)
        defer { sqlite3_close(membership) }
        #expect(lookup != membership)
        for db in [lookup, membership] {
            #expect(try value("PRAGMA mmap_size", in: db) == 0)
            #expect(try value("PRAGMA cache_size", in: db) == -512)
            #expect(try value("PRAGMA query_only", in: db) == 1)
            #expect(sqlite3_db_readonly(db, "main") == 1)
            #expect(try value("SELECT count(*) FROM ecdict", in: db) == 1)
            #expect(sqlite3_exec(db, "DELETE FROM ecdict", nil, nil, nil) == SQLITE_READONLY)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: url.path + "-shm"))
    }

    @Test func standardProfileDoesNotOverrideExistingPragmas() throws {
        let temp = TemporaryDirectory()
        let url = temp.url.appendingPathComponent("dictionary.sqlite")
        try database(at: url)
        let db = try ECDictSQLite.open(url: url, profile: .standard)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "PRAGMA mmap_size = 1048576; PRAGMA cache_size = -2048; PRAGMA query_only = OFF;",
                             nil, nil, nil) == SQLITE_OK)
        let mmap = try value("PRAGMA mmap_size", in: db)
        try ECDictSQLite.configure(db, profile: .standard)
        #expect(try value("PRAGMA mmap_size", in: db) == mmap)
        #expect(try value("PRAGMA cache_size", in: db) == -2048)
        #expect(try value("PRAGMA query_only", in: db) == 0)
        #expect(sqlite3_db_readonly(db, "main") == 1)
    }

    @Test func constrainedProfileEnforcesQueryOnlyEvenOnWritableConnection() throws {
        let temp = TemporaryDirectory()
        let url = temp.url.appendingPathComponent("dictionary.sqlite")
        try database(at: url)
        var connection: OpaquePointer?
        #expect(sqlite3_open(url.path, &connection) == SQLITE_OK)
        let db = try #require(connection)
        defer { sqlite3_close(db) }
        try ECDictSQLite.configure(db, profile: .constrained)
        #expect(sqlite3_db_readonly(db, "main") == 0)
        #expect(sqlite3_exec(db, "DELETE FROM ecdict", nil, nil, nil) == SQLITE_READONLY)
        #expect(try value("SELECT count(*) FROM ecdict", in: db) == 1)
    }

    @MainActor
    @Test func bothDictionaryReadersStillWorkWithConstrainedProfile() throws {
        let temp = TemporaryDirectory()
        let url = temp.url.appendingPathComponent("dictionary.sqlite")
        try database(at: url)
        let lookup = ECDict(url: url, profile: .constrained)
        let membership = ECDictWords(url: url, profile: .constrained)
        #expect(lookup.isAvailable)
        #expect(lookup.lookup("resourcefixture")?.translations == ["synthetic gloss"])
        #expect(lookup.hasEntry("resourcefixture"))
        #expect(membership.contains("resourcefixture"))
        #expect(membership.containsCurated("resourcefixture"))
        #expect(!membership.contains("missingfixture"))
    }
}
