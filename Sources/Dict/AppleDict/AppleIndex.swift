import CryptoKit
import Foundation
import SQLite3

enum AppleIndex {
    /// Bumped whenever the cache's tables or the rules that fill them change; it is part of every fingerprint.
    static let formatVersion = 4

    /// How a key relates to the article or sub-entry it is filed under. Stored as the integer.
    enum Rel: Int {
        /// The key is the article's own headword (or its diacritic-folded spelling).
        case headword = 0
        /// The dictionary names the key as an inflection of the headword (`<span class="inf">`).
        case explicitInflection = 1
        /// The key is a regular -s/-ed/-ing/-er form of the headword, and Apple files it there.
        case regularInflection = 2
        /// A spelling variant the article names ("democratise" under "democratize").
        case variantSpelling = 3
        /// The title of a derivative, phrase or phrasal verb sub-entry.
        case subIdentity = 4
        /// A variant spelling of a sub-entry ("on someone's behalf" for "on behalf of").
        case subVariant = 5
        /// An inflection of a sub-entry's title ("abbotships" of the derivative "abbotship").
        case subInflection = 6
        /// A surname filed under "Čapek, Karel".
        case nameAlias = 7
        /// Anything else Apple files here: closed or open compounds, shortened phrases, abbreviations. It is a search
        /// term, so it counts as a word; it names no base form.
        case alias = 8
    }

    /// Where an edge to a base form came from, best evidence first.
    enum EdgeKind: Int {
        case explicit = 0
        case redirect = 1
        case regular = 2
    }

    static var cacheDirectory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("Dict/AppleReference", isDirectory: true)
    }()

    static func fileName(noad: AppleBundle, ocd: AppleBundle?) -> String {
        let source = noad.fingerprint() + "||" + (ocd?.fingerprint() ?? "no-ocd")
        let digest = SHA256.hash(data: Data(source.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        return "apple-ref-v\(formatVersion)-\(digest).sqlite"
    }
}

enum AppleParallel {
    /// `body(0 ..< iterations)` on at most `width` threads, each taking the next index as it finishes the last. The build and
    /// the audit use every core by default; the tests narrow it so they do not starve timing-sensitive tests beside them.
    static func run(iterations: Int, width: Int = ProcessInfo.processInfo.activeProcessorCount, _ body: (Int) -> Void) {
        guard iterations > 0 else { return }
        let next = NSLock()
        var index = 0
        DispatchQueue.concurrentPerform(iterations: max(1, min(width, iterations))) { _ in
            while true {
                next.lock()
                let mine = index
                index += 1
                next.unlock()
                if mine >= iterations { return }
                body(mine)
            }
        }
    }
}

/// A minimal SQLite handle for the index: statements are prepared once and bound by position.
final class AppleDB {
    private(set) var handle: OpaquePointer?
    /// Called (once) when a query fails for a reason other than finding nothing: the index is damaged or unreadable.
    var onFailure: ((String) -> Void)?
    private var reported = false

    fileprivate func fail(_ message: String) {
        guard !reported else { return }
        reported = true
        onFailure?(message)
    }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String, readOnly: Bool) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY | SQLITE_OPEN_URI : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        // A published index is never modified, so readers need no locks, journals or -wal files beside it.
        let target = readOnly ? "file:\(path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)?immutable=1" : path
        guard sqlite3_open_v2(target, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            handle = nil
            throw AppleDictError.malformed("index \(path): \(message)")
        }
    }

    deinit { sqlite3_close_v2(handle) }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw AppleDictError.malformed("sql: \(String(cString: sqlite3_errmsg(handle))) in \(sql.prefix(80))")
        }
    }

    func prepare(_ sql: String) throws -> Statement {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw AppleDictError.malformed("sql: \(String(cString: sqlite3_errmsg(handle))) in \(sql.prefix(80))")
        }
        return Statement(stmt, db: self)
    }

    final class Statement {
        fileprivate let stmt: OpaquePointer
        private let db: AppleDB
        fileprivate init(_ stmt: OpaquePointer, db: AppleDB) { self.stmt = stmt; self.db = db }
        deinit { sqlite3_finalize(stmt) }

        @discardableResult func bind(_ values: [Any?]) -> Statement {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            for (i, value) in values.enumerated() {
                let index = Int32(i + 1)
                switch value {
                case let v as String: sqlite3_bind_text(stmt, index, v, -1, AppleDB.transient)
                case let v as Int: sqlite3_bind_int64(stmt, index, Int64(v))
                case let v as Bool: sqlite3_bind_int(stmt, index, v ? 1 : 0)
                default: sqlite3_bind_null(stmt, index)
                }
            }
            return self
        }

        func run() throws {
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw AppleDictError.malformed("sql step: \(String(cString: sqlite3_errmsg(db.handle)))")
            }
        }

        func rows(_ read: (Row) -> Void) {
            var code = sqlite3_step(stmt)
            while code == SQLITE_ROW {
                read(Row(stmt))
                code = sqlite3_step(stmt)
            }
            if code != SQLITE_DONE { db.fail("sqlite \(code): \(String(cString: sqlite3_errmsg(db.handle)))") }
        }

        func first<T>(_ read: (Row) -> T) -> T? {
            var result: T?
            let code = sqlite3_step(stmt)
            if code == SQLITE_ROW { result = read(Row(stmt)) }
            else if code != SQLITE_DONE { db.fail("sqlite \(code): \(String(cString: sqlite3_errmsg(db.handle)))") }
            return result
        }
    }

    struct Row {
        fileprivate let stmt: OpaquePointer
        fileprivate init(_ stmt: OpaquePointer) { self.stmt = stmt }
        func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(stmt, i)) }
    }
}
