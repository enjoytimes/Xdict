import Foundation

/// The query side of a built index. One instance is one generation: it keeps its database open for as long as
/// anyone holds it, so an operation that started on it finishes on it even after a newer index is published.
final class AppleLexicon: @unchecked Sendable {
    struct Base: Equatable {
        var title: String
        var kind: AppleIndex.EdgeKind
    }

    struct Resolution: Equatable {
        /// The word is filed in NOAD (or, for membership, in the Oxford Chinese Dictionary's English side).
        var known: Bool
        /// A headword, variant spelling, derivative or phrase of its own, not merely a form of another word.
        var ownStanding: Bool
        /// Every base form the dictionary gives, best evidence first.
        var bases: [Base]
    }

    /// Set once, before use: told (once) when the index cannot be read.
    var onFailure: ((String) -> Void)? {
        get { db.onFailure }
        set { db.onFailure = newValue; memberDB.onFailure = newValue }
    }

    let url: URL
    let noad: AppleBundle
    let ocd: AppleBundle?
    private let db: AppleDB
    private let lock = NSLock()
    /// Membership has a connection and lock of its own: capture work (OCR, hover) asks "is this a word?" many times a
    /// second off the main actor and must not wait behind a sentence's base-form lookups.
    private let memberDB: AppleDB
    private let memberLock = NSLock()
    private let isForm: AppleDB.Statement
    private let isOCDForm: AppleDB.Statement
    /// The same questions on the lookup connection, for `resolution`.
    private let resolveForm: AppleDB.Statement
    private let resolveOCDForm: AppleDB.Statement
    private let memberAbbreviation: AppleDB.Statement
    private let ownStandingQuery: AppleDB.Statement
    private let edges: AppleDB.Statement
    private let phraseQuery: AppleDB.Statement
    private let ocdQuery: AppleDB.Statement
    private let phraseExact: AppleDB.Statement
    private let abbreviationQuery: AppleDB.Statement

    init(url: URL, noad: AppleBundle, ocd: AppleBundle?) throws {
        self.url = url
        self.noad = noad
        self.ocd = ocd
        db = try AppleDB(path: url.path, readOnly: true)
        guard try db.prepare("SELECT value FROM meta WHERE key = 'complete'").first({ $0.text(0) }) == "1" else {
            throw AppleDictError.malformed("index \(url.lastPathComponent) was never finished")
        }
        memberDB = try AppleDB(path: url.path, readOnly: true)
        isForm = try memberDB.prepare("SELECT 1 FROM form WHERE norm = ?1 LIMIT 1")
        isOCDForm = try memberDB.prepare("SELECT 1 FROM ocd_form WHERE norm = ?1 LIMIT 1")
        resolveForm = try db.prepare("SELECT 1 FROM form WHERE norm = ?1 LIMIT 1")
        resolveOCDForm = try db.prepare("SELECT 1 FROM ocd_form WHERE norm = ?1 LIMIT 1")
        memberAbbreviation = try memberDB.prepare("""
            SELECT 1 FROM form JOIN unit ON unit.id = form.unit JOIN article ON article.id = unit.article
            WHERE form.norm = ?1 AND article.title_norm = form.norm LIMIT 1
            """)
        ownStandingQuery = try db.prepare("""
            SELECT 1 FROM form JOIN unit ON unit.id = form.unit JOIN article ON article.id = unit.article
            WHERE form.norm = ?1 AND form.rel IN (0, 3, 4, 5) AND article.redirect_only = 0 LIMIT 1
            """)
        edges = try db.prepare("SELECT base, kind FROM edge WHERE src = ?1 ORDER BY kind, base")
        phraseQuery = try db.prepare("""
            SELECT DISTINCT phrase.title FROM phrase_word JOIN phrase ON phrase.id = phrase_word.phrase
            WHERE phrase_word.word = ?1 ORDER BY phrase.title LIMIT 400
            """)
        phraseExact = try db.prepare("""
            SELECT 1 FROM form JOIN unit ON unit.id = form.unit JOIN article ON article.id = unit.article
            WHERE form.norm = ?1 AND form.rel IN (0, 3, 4, 5) AND article.redirect_only = 0 LIMIT 1
            """)
        abbreviationQuery = try db.prepare("""
            SELECT 1 FROM form JOIN unit ON unit.id = form.unit JOIN article ON article.id = unit.article
            WHERE form.norm = ?1 AND article.title_norm = form.norm LIMIT 1
            """)
        ocdQuery = try db.prepare("SELECT chunk, off FROM ocd_form WHERE norm = ?1 AND head_norm = '' ORDER BY chunk, off")
    }

    /// The filing forms to try for `word`: as typed, then without diacritics.
    private func keys(_ word: String) -> [String] {
        let norm = AppleMorphology.normalize(word)
        guard !norm.isEmpty else { return [] }
        let folded = AppleMorphology.folded(norm)
        return folded == norm ? [norm] : [norm, folded]
    }

    /// An abbreviation as a sentence has it, without its full stop ("etc" for "etc."): only where the dictionary has an
    /// article titled with the full stop, and not for two letters ("ed", "st"), which are too often something else.
    private func isAbbreviationWithoutStop(_ norm: String, using statement: AppleDB.Statement) -> Bool {
        guard (3 ... 8).contains(norm.count), norm.allSatisfy(\.isLetter) else { return false }
        return statement.bind([norm + "."]).first { _ in true } == true
    }

    func isWord(_ word: String) -> Bool {
        memberLock.lock(); defer { memberLock.unlock() }
        let candidates = keys(word)
        for key in candidates {
            if isForm.bind([key]).first({ _ in true }) == true { return true }
            if isOCDForm.bind([key]).first({ _ in true }) == true { return true }
        }
        return candidates.first.map { isAbbreviationWithoutStop($0, using: memberAbbreviation) } ?? false
    }

    func resolution(_ word: String) -> Resolution {
        lock.lock(); defer { lock.unlock() }
        var known = false, own = false
        var bases: [Base] = []
        for key in keys(word) {
            let inNOAD = resolveForm.bind([key]).first({ _ in true }) == true
            if inNOAD {
                known = true
                if ownStandingQuery.bind([key]).first({ _ in true }) == true { own = true }
            } else if resolveOCDForm.bind([key]).first({ _ in true }) == true {
                known = true
            }
            edges.bind([key]).rows { row in
                let base = Base(title: row.text(0), kind: AppleIndex.EdgeKind(rawValue: row.int(1)) ?? .regular)
                if !bases.contains(where: { $0.title.lowercased() == base.title.lowercased() }) { bases.append(base) }
            }
            if inNOAD { break }
        }
        if !known, keys(word).first.map({ isAbbreviationWithoutStop($0, using: abbreviationQuery) }) == true { known = true; own = true }
        return Resolution(known: known, ownStanding: own, bases: bases)
    }

    /// Phrases (as the dictionary writes them: "take something into account") that contain `word`.
    func phraseTemplates(containing words: [String]) -> [String] {
        lock.lock(); defer { lock.unlock() }
        var result: [String] = []
        var seen = Set<String>()
        for word in words {
            for key in keys(word) where !key.contains(" ") {
                phraseQuery.bind([key]).rows { row in
                    let title = row.text(0)
                    if seen.insert(title).inserted { result.append(title) }
                }
            }
        }
        return result
    }

    /// Whether `phrase`, as written, is a phrase, phrasal verb or other multi-word term the dictionary lists ("break down",
    /// "grade crossing"). A single word is a word, not a phrase.
    func hasPhrase(_ phrase: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return keys(phrase).contains { $0.contains(" ") && phraseExact.bind([$0]).first({ _ in true }) == true }
    }

    /// Where the Oxford Chinese Dictionary's English articles for `word` are.
    func ocdAddresses(_ word: String) -> [(chunk: Int, offset: Int)] {
        lock.lock(); defer { lock.unlock() }
        var result: [(Int, Int)] = []
        for key in keys(word) {
            ocdQuery.bind([key]).rows { result.append(($0.int(0), $0.int(1))) }
            if !result.isEmpty { break }
        }
        return result
    }

    func meta(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return try? db.prepare("SELECT value FROM meta WHERE key = ?1").bind([key]).first { $0.text(0) }
    }

    func count(_ table: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return (try? db.prepare("SELECT COUNT(*) FROM \(table)").first { $0.int(0) }) ?? -1
    }
}
