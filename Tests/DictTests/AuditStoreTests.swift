import Foundation
import SQLite3
import Testing
@testable import Dict

/// History and key storage that never loses or invents what the reader saved.
@MainActor
struct AuditStoreTests {
    let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }()
    let temp = TemporaryDirectory()
    var now: () -> Date { { [calendar] in calendar.date(from: DateComponents(year: 2026, month: 10, day: 5, hour: 23))! } }

    func tempURL() -> URL {
        temp.url.appendingPathComponent("\(UUID().uuidString)/history.sqlite")
    }

    func date(_ day: Int, _ hour: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour))!
    }

    func run(_ sql: String, on url: URL) {
        var db: OpaquePointer?
        sqlite3_open(url.path, &db)
        sqlite3_exec(db, sql, nil, nil, nil)
        sqlite3_close(db)
    }

    /// A lookup in a file from a newer Dict isn't recorded, not even in the list: each of the lookup's results
    /// tries again, and would otherwise count the word once more every time.
    @Test func aNewerFileNeitherListsNorCountsALookup() {
        let url = tempURL()
        HistoryStore(url: url, calendar: calendar, now: now).begin(query: "kept", sentence: nil, at: date(5, 9))
        run("PRAGMA user_version = \(HistoryStore.schemaVersion + 1)", on: url)
        let newer = HistoryStore(url: url, calendar: calendar, now: now)
        #expect(newer.begin(query: "kept", sentence: nil, at: date(5, 10)) == nil)
        #expect(newer.begin(query: "dropped", sentence: nil, at: date(5, 10)) == nil)
        #expect(newer.entries.map(\.query) == ["kept"])
        #expect(newer.entries.first?.count == 1)
    }

    /// A competing writer holds off BEGIN IMMEDIATE past the wait; the lookup isn't saved.
    @Test func aCompetingWriterThatTimesOutSaysSo() {
        let url = tempURL()
        let store = HistoryStore(url: url, calendar: calendar, now: now, busyTimeout: 20)
        store.begin(query: "first", sentence: nil, at: date(5, 9))
        var reader: OpaquePointer?
        sqlite3_open(url.path, &reader)
        defer { sqlite3_close(reader) }
        sqlite3_exec(reader, "BEGIN IMMEDIATE", nil, nil, nil)
        #expect(store.begin(query: "second", sentence: nil, at: date(5, 10)) == nil)
        #expect(store.failure != nil)
        #expect(store.entries.map(\.query) == ["first"])
        sqlite3_exec(reader, "COMMIT", nil, nil, nil)
    }

    /// A file that can't be read when a change starts is left as it was, and so is the list: the change isn't
    /// shown as made.
    @Test func aFileThatCantBeReadNeitherChangesNorShowsAChange() {
        let url = tempURL()
        let store = HistoryStore(url: url, calendar: calendar, now: now)
        store.begin(query: "first", sentence: nil, at: date(5, 9))
        run("ALTER TABLE entries RENAME TO elsewhere", on: url)
        #expect(store.begin(query: "second", sentence: nil, at: date(5, 10)) == nil)
        #expect(store.entries.map(\.query) == ["first"])
        #expect(store.failure != nil)
    }

    /// Reading the file again and failing keeps the list as last read, and says so.
    @Test func aReloadThatFailsKeepsTheListAndSaysSo() {
        let url = tempURL()
        let store = HistoryStore(url: url, calendar: calendar, now: now)
        store.begin(query: "first", sentence: nil, at: date(5, 9))
        run("ALTER TABLE entries RENAME TO elsewhere", on: url)
        store.reload()
        #expect(store.entries.map(\.query) == ["first"])
        #expect(store.failure != nil)
    }

    /// A lookup whose 中文参考 is still arriving, or stopped part way, keeps the lines an earlier lookup translated.
    @Test func partOfTheTranslationsKeepsTheRest() {
        var entry = HistoryEntry(date: date(5, 9), query: "record")
        var full = LookupSnapshot()
        full.definitionTranslations = ["to write down": "记录", "a disc": "唱片"]
        entry.merge(full)
        var partial = LookupSnapshot()
        partial.definitionTranslations = ["to write down": "录下"]
        entry.merge(partial)
        #expect(entry.definitionTranslations == ["to write down": "录下", "a disc": "唱片"])
    }

    /// The same word twice in one sentence is two lookups of two meanings: "They record a record."
    @Test func theSameWordElsewhereInTheSentenceIsAnotherEntry() {
        let store = HistoryStore(url: tempURL(), calendar: calendar, now: now)
        let sentence = "They record a record."
        let verb = SentenceContext(sentence: sentence, target: NSRange(location: 5, length: 6))
        let noun = SentenceContext(sentence: sentence, target: NSRange(location: 14, length: 6))
        let first = store.begin(query: "record", sentence: verb, at: date(5, 9))
        let second = store.begin(query: "record", sentence: noun, at: date(5, 10))
        let again = store.begin(query: "record", sentence: verb, at: date(5, 11))
        #expect(first != second && again == first)
        #expect(store.entries.map(\.context?.location) == [5, 14])
        #expect(store.entries.map(\.count) == [2, 1])
        #expect(store.lookupCount(of: store.entries[0]) == 3)
    }

    /// A keys file that is there but can't be read is never written over by saving one key: the others in it
    /// would be gone.
    @Test func aKeysFileThatCantBeReadIsNotReplaced() throws {
        let url = temp.url.appendingPathComponent("\(UUID().uuidString)/keys.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let damaged = Data("{\"mw.collegiate\": \"abc\",".utf8)
        try damaged.write(to: url)
        #expect(KeyStore.get(.mwCollegiate, at: url) == nil)
        // A damaged file is kept beside the new one, as it was, and saving a key still works.
        #expect(KeyStore.set("new", for: .mwLearners, at: url))
        #expect(KeyStore.get(.mwLearners, at: url) == "new")
        let kept = try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("keys.json.damaged-") }
        #expect(kept.count == 1)
        #expect(try kept.first.map { try Data(contentsOf: $0) } == damaged)

        // A file that can't be read at all (no permission) may be fine: it is never replaced.
        let locked = temp.url.appendingPathComponent("\(UUID().uuidString)/keys.json")
        try FileManager.default.createDirectory(at: locked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"mw.collegiate\": \"abc\"}".utf8).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }
        #expect(!KeyStore.set("new", for: .mwLearners, at: locked))

        // No file yet is simply no keys.
        let fresh = temp.url.appendingPathComponent("\(UUID().uuidString)/keys.json")
        #expect(KeyStore.set("new", for: .mwLearners, at: fresh))
        #expect(KeyStore.set("abc", for: .mwCollegiate, at: fresh))
        #expect(KeyStore.get(.mwLearners, at: fresh) == "new" && KeyStore.get(.mwCollegiate, at: fresh) == "abc")
    }
}

@MainActor
struct AuditKokoroInstallerTests {
    /// The reader's own uv settings don't send Kokoro's Python or download cache outside its folder, where 删除
    /// wouldn't reach them and removing that Python elsewhere would break Kokoro.
    @Test func theReadersUvFoldersAreNotPassedOn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kokoro-uv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("install-kokoro.sh")
        try #"mkdir -p "$KOKORO_DIR"; echo "${UV_PYTHON_INSTALL_DIR-unset} ${UV_CACHE_DIR-unset}" > "$KOKORO_DIR/uv""#
            .write(to: script, atomically: true, encoding: .utf8)
        let installer = KokoroInstaller(kokoro: KokoroSpeech(directory: root.appendingPathComponent("Kokoro")), script: script)
        setenv("UV_PYTHON_INSTALL_DIR", "/elsewhere/python", 1)
        setenv("UV_CACHE_DIR", "/elsewhere/cache", 1)
        installer.install()
        unsetenv("UV_PYTHON_INSTALL_DIR")
        unsetenv("UV_CACHE_DIR")
        let start = Date()
        while installer.state.progress != nil, Date().timeIntervalSince(start) < 10 { try await Task.sleep(nanoseconds: 50_000_000) }
        let said = try String(contentsOf: root.appendingPathComponent("Kokoro/uv"), encoding: .utf8)
        #expect(said.trimmingCharacters(in: .whitespacesAndNewlines) == "unset unset")
    }
}

extension AuditKokoroInstallerTests {
    /// Why the script stopped, said last on its error output after much else, still reaches 设置 though the script
    /// has gone by the time it is read.
    @Test func theLastErrorIsReadAfterTheScriptHasGone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kokoro-err-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("install-kokoro.sh")
        try #"for i in $(seq 1 100); do echo "noise $i"; done >&2; echo "error: the real reason" >&2; exit 1"#
            .write(to: script, atomically: true, encoding: .utf8)
        let installer = KokoroInstaller(kokoro: KokoroSpeech(directory: root.appendingPathComponent("Kokoro")), script: script)
        installer.install()
        let start = Date()
        while installer.state.progress != nil, Date().timeIntervalSince(start) < 10 { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(installer.state == .failed("the real reason"))
    }
}

struct AuditECDictWordsTests {
    /// How many of this process's open files are `path`.
    static func openFiles(at path: String) -> Int {
        var count = 0
        for fd in 0..<Int32(getdtablesize()) {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if fcntl(fd, F_GETPATH, &buffer) != -1, String(cString: buffer) == path { count += 1 }
        }
        return count
    }

    /// A word list let go closes its file.
    @Test func aReleasedWordListClosesItsFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ecdict-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ecdict.sqlite")
        var db: OpaquePointer?
        sqlite3_open(url.path, &db)
        sqlite3_exec(db, "CREATE TABLE ecdict (word TEXT); INSERT INTO ecdict VALUES ('record')", nil, nil, nil)
        sqlite3_close(db)
        let resolved = try #require(realpath(url.path, nil))
        defer { free(resolved) }
        let path = String(cString: resolved)
        var words: ECDictWords? = ECDictWords(url: url)
        #expect(words?.contains("record") == true)
        #expect(Self.openFiles(at: path) == 1)
        words = nil
        #expect(Self.openFiles(at: path) == 0)
    }
}
