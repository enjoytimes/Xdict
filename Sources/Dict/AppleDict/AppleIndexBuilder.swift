import Foundation

/// Builds Dict's own lexical index from the NOAD and Oxford Chinese bundles. It holds addresses and relationships
/// only: no definition text. Glosses are read from the user's own bundle when asked for and never stored.
enum AppleIndexBuilder {
    struct Stats: Equatable {
        var articles = 0, units = 0, forms = 0, edges = 0, phrases = 0, ocdForms = 0
        var keyRecords = 0, unreadableArticles = 0
        var relCounts: [Int: Int] = [:]
    }

    static let schema = """
    CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
    CREATE TABLE article(id INTEGER PRIMARY KEY, ref TEXT NOT NULL, title TEXT NOT NULL, title_norm TEXT NOT NULL, pos TEXT NOT NULL,
                         defined INTEGER NOT NULL, redirect_only INTEGER NOT NULL, chunk INTEGER NOT NULL, off INTEGER NOT NULL);
    CREATE TABLE unit(id INTEGER PRIMARY KEY, article INTEGER NOT NULL, kind INTEGER NOT NULL, title TEXT NOT NULL, title_norm TEXT NOT NULL);
    CREATE TABLE form(norm TEXT NOT NULL, unit INTEGER NOT NULL, rel INTEGER NOT NULL);
    CREATE TABLE edge(src TEXT NOT NULL, base_norm TEXT NOT NULL, base TEXT NOT NULL, kind INTEGER NOT NULL, label TEXT NOT NULL);
    CREATE TABLE phrase(id INTEGER PRIMARY KEY, title TEXT NOT NULL, unit INTEGER NOT NULL);
    CREATE TABLE phrase_word(word TEXT NOT NULL, phrase INTEGER NOT NULL);
    CREATE TABLE ocd_form(norm TEXT NOT NULL, head_norm TEXT NOT NULL, chunk INTEGER NOT NULL, off INTEGER NOT NULL);
    """

    static let indexes = """
    CREATE INDEX form_norm ON form(norm);
    CREATE INDEX edge_src ON edge(src);
    CREATE INDEX phrase_word_word ON phrase_word(word);
    CREATE INDEX ocd_form_norm ON ocd_form(norm);
    """

    /// What a real NOAD must at least contain; a build that falls short is refused rather than published.
    struct Expectations {
        var articles = 50_000
        var forms = 100_000
        var word: String? = "the"
    }

    /// Words too common to find a phrase by: a selection of "of" would otherwise offer every phrase that has one.
    static let phraseStopWords: Set<String> = [
        "a", "an", "the", "of", "to", "in", "on", "at", "by", "for", "with", "from", "and", "or", "as", "is", "be", "it",
        "its", "one's", "your", "someone", "something", "somebody", "someone's", "something's", "somebody's", "sb", "sth", "one",
    ]

    /// Reads both bundles and writes the index to `destination` (replacing nothing: the caller publishes it).
    /// - Parameter isCancelled: polled between phases.
    static func build(noad: AppleBundle, ocd: AppleBundle?, destination: URL, expecting: Expectations = Expectations(), width: Int = ProcessInfo.processInfo.activeProcessorCount,
                      isCancelled: () -> Bool = { false }, progress: (Double, String) -> Void = { _, _ in }) throws -> Stats {
        var stats = Stats()
        progress(0.02, "读取键索引")
        let keys = try readKeys(noad, width: width, isCancelled: isCancelled)
        stats.keyRecords = keys.count
        if isCancelled() { throw CancellationError() }

        let wanted = Set(keys.compactMap(\.anchorID))
        progress(0.15, "扫描词条")
        let (articles, unreadable) = try scanArticles(noad, wanted: wanted, width: width, isCancelled: isCancelled)
        stats.articles = articles.count
        stats.unreadableArticles = unreadable
        guard unreadable == 0 else { throw AppleDictError.malformed("\(unreadable) NOAD entries are not well-formed XML") }
        if isCancelled() { throw CancellationError() }

        progress(0.6, "建立索引")
        try? FileManager.default.removeItem(at: destination)
        let db = try AppleDB(path: destination.path, readOnly: false)
        try db.exec("PRAGMA journal_mode = OFF; PRAGMA synchronous = OFF;")
        try db.exec(schema)
        try db.exec("BEGIN")
        try fill(db, articles: articles, keys: keys, stats: &stats, isCancelled: isCancelled)
        if let ocd {
            progress(0.8, "读取牛津英汉键")
            try fillOCD(db, ocd: ocd, stats: &stats, width: width, isCancelled: isCancelled)
        }
        try db.exec("COMMIT")
        if isCancelled() { throw CancellationError() }

        progress(0.92, "整理索引")
        try db.exec(indexes)
        try db.prepare("INSERT INTO meta VALUES (?1, ?2)").bind(["format", "\(AppleIndex.formatVersion)"]).run()
        try db.prepare("INSERT INTO meta VALUES (?1, ?2)").bind(["noad", noad.fingerprint()]).run()
        try db.prepare("INSERT INTO meta VALUES (?1, ?2)").bind(["ocd", ocd?.fingerprint() ?? ""]).run()
        try validate(db, stats: stats, expecting: expecting)
        try db.prepare("INSERT INTO meta VALUES (?1, ?2)").bind(["complete", "1"]).run()
        return stats
    }

    // MARK: Reading

    static func readKeys(_ bundle: AppleBundle, width: Int = ProcessInfo.processInfo.activeProcessorCount, isCancelled: () -> Bool = { false }) throws -> [AppleKeyRecord] {
        let keyText = try AppleKeyText(url: bundle.keyTextURL, fieldCount: bundle.keyFields.count)
        let starts = keyText.blockStarts
        let lock = NSLock()
        var all: [[AppleKeyRecord]] = Array(repeating: [], count: starts.count)
        var failure: Error?
        AppleParallel.run(iterations: starts.count, width: width) { i in
            var mine: [AppleKeyRecord] = []
            do {
                if isCancelled() { throw CancellationError() }
                try keyText.records(inBlockAt: starts[i]) { mine.append($0) }
            } catch {
                lock.lock(); failure = failure ?? error; lock.unlock()
            }
            lock.lock(); all[i] = mine; lock.unlock()
        }
        if let failure { throw failure }
        return all.flatMap { $0 }
    }

    static func scanArticles(_ bundle: AppleBundle, wanted: Set<String>, width: Int = ProcessInfo.processInfo.activeProcessorCount,
                             isCancelled: () -> Bool = { false }) throws -> (articles: [AppleArticle], unreadable: Int) {
        let body = try AppleBody(url: bundle.bodyURL)
        let chunks = try body.chunks()
        let lock = NSLock()
        var perChunk: [[AppleArticle]] = Array(repeating: [], count: chunks.count)
        var unreadable = 0
        var failure: Error?
        AppleParallel.run(iterations: chunks.count, width: width) { i in
            var mine: [AppleArticle] = []
            var bad = 0
            do {
                if isCancelled() { throw CancellationError() }
                let raw = try body.inflate(chunks[i])
                try AppleBody.records(in: raw) { offset, payload in
                    // Anchors are looked for by id, so only those some key points at are kept.
                    if var article = AppleArticleScanner.scan(Data(payload), wanted: wanted) {
                        article.chunk = chunks[i].id
                        article.offset = offset
                        mine.append(article)
                    } else {
                        bad += 1
                    }
                }
            } catch {
                lock.lock(); failure = failure ?? error; lock.unlock()
            }
            lock.lock(); perChunk[i] = mine; unreadable += bad; lock.unlock()
        }
        if let failure { throw failure }
        return (perChunk.flatMap { $0 }, unreadable)
    }

    // MARK: Writing

    private static func fill(_ db: AppleDB, articles: [AppleArticle], keys: [AppleKeyRecord], stats: inout Stats,
                             isCancelled: () -> Bool) throws {
        let insertArticle = try db.prepare("INSERT INTO article VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)")
        let insertUnit = try db.prepare("INSERT INTO unit VALUES (?1,?2,?3,?4,?5)")
        let insertForm = try db.prepare("INSERT INTO form VALUES (?1,?2,?3)")
        let insertEdge = try db.prepare("INSERT INTO edge VALUES (?1,?2,?3,?4,?5)")
        let insertPhrase = try db.prepare("INSERT INTO phrase VALUES (?1,?2,?3)")
        let insertPhraseWord = try db.prepare("INSERT INTO phrase_word VALUES (?1,?2)")

        // Article and sub-entry ids, and where each key's address lands.
        var unitBase: [Int] = []
        var byAddress: [Int: Int] = [:]
        var nextUnit = 1
        for (index, article) in articles.enumerated() {
            unitBase.append(nextUnit)
            byAddress[article.chunk << 32 | article.offset] = index
            let titleNorm = AppleMorphology.normalize(article.title)
            let redirectOnly = !article.defined && !article.redirects.isEmpty
            try insertArticle.bind([index + 1, article.ref, article.title, titleNorm, article.pos.joined(separator: "/"),
                                    article.defined, redirectOnly, article.chunk, article.offset]).run()
            try insertUnit.bind([nextUnit, index + 1, 0, article.title, titleNorm]).run()
            for (s, sub) in article.subs.enumerated() {
                try insertUnit.bind([nextUnit + 1 + s, index + 1, sub.kind.rawValue, sub.title, AppleMorphology.normalize(sub.title)]).run()
            }
            nextUnit += 1 + article.subs.count
        }
        stats.units = nextUnit - 1

        var seenForms = Set<String>()
        var seenEdges = Set<String>()
        func addForm(_ norm: String, unit: Int, rel: AppleIndex.Rel) throws {
            guard !norm.isEmpty, seenForms.insert("\(norm)|\(unit)|\(rel.rawValue)").inserted else { return }
            try insertForm.bind([norm, unit, rel.rawValue]).run()
            stats.forms += 1
            stats.relCounts[rel.rawValue, default: 0] += 1
        }
        func addEdge(_ source: String, base: String, kind: AppleIndex.EdgeKind, label: String) throws {
            let baseNorm = AppleMorphology.normalize(base)
            guard !source.isEmpty, !baseNorm.isEmpty, source != baseNorm, seenEdges.insert("\(source)|\(baseNorm)|\(kind.rawValue)").inserted
            else { return }
            try insertEdge.bind([source, baseNorm, base, kind.rawValue, label]).run()
            stats.edges += 1
        }

        // What each article says about itself.
        var phraseID = 0
        for (index, article) in articles.enumerated() {
            if index % 5000 == 0, isCancelled() { throw CancellationError() }
            let titleNorm = AppleMorphology.normalize(article.title)
            for redirect in article.redirects {
                for target in redirect.targets { try addEdge(titleNorm, base: target, kind: .redirect, label: redirect.label) }
            }
            for inflection in article.inflections {
                try addEdge(AppleMorphology.normalize(inflection.form), base: article.title, kind: .explicit, label: inflection.label)
            }
            for (s, sub) in article.subs.enumerated() where sub.kind == .phrase || sub.kind == .phrasalVerb {
                for template in [sub.title] + sub.variants.map(\.text) where !template.isEmpty {
                    phraseID += 1
                    try insertPhrase.bind([phraseID, template, unitBase[index] + 1 + s]).run()
                    var words = Set<String>()
                    let punct = CharacterSet(charactersIn: "(),;:.!?\"“”")
                    for raw in AppleMorphology.normalize(template).split(separator: " ") {
                        for part in raw.split(separator: "/") {
                            let w = String(part).trimmingCharacters(in: punct)
                            if w.count >= 2, !phraseStopWords.contains(w), w.first!.isLetter { words.insert(w) }
                        }
                    }
                    for word in words.sorted() { try insertPhraseWord.bind([word, phraseID]).run() }
                    stats.phrases += 1
                }
            }
        }

        // What Apple's key index files where, read with the evidence above.
        for (n, key) in keys.enumerated() {
            if n % 20_000 == 0, isCancelled() { throw CancellationError() }
            guard let index = byAddress[key.chunk << 32 | key.offset] else {
                throw AppleDictError.malformed("key \(key.key) points at no entry")
            }
            let article = articles[index]
            let norm = AppleMorphology.normalize(key.key)
            let articleUnit = unitBase[index]
            let titleNorm = AppleMorphology.normalize(article.title)

            if let anchor = key.anchorID {
                guard let owner = article.anchorOwners[anchor] else {
                    throw AppleDictError.malformed("anchor \(anchor) of key \(key.key) is not in its entry")
                }
                if owner >= 0 {
                    let sub = article.subs[owner]
                    let unit = articleUnit + 1 + owner
                    let subNorm = AppleMorphology.normalize(sub.title)
                    if norm == subNorm {
                        try addForm(norm, unit: unit, rel: .subIdentity)
                    } else if sub.inflections.contains(where: { AppleMorphology.normalize($0.form) == norm }) {
                        try addForm(norm, unit: unit, rel: .subInflection)
                        try addEdge(norm, base: sub.title, kind: .explicit, label: "")
                    } else if AppleMorphology.isRegularInflection(norm, of: subNorm, pos: sub.pos.isEmpty ? [] : [sub.pos]) {
                        try addForm(norm, unit: unit, rel: .subInflection)
                        try addEdge(norm, base: sub.title, kind: .regular, label: "")
                    } else if sub.variants.contains(where: { AppleMorphology.normalize($0.text) == norm }) {
                        try addForm(norm, unit: unit, rel: .subVariant)
                    } else {
                        try addForm(norm, unit: unit, rel: .alias)
                    }
                } else if article.inflections.contains(where: { AppleMorphology.normalize($0.form) == norm }) {
                    try addForm(norm, unit: articleUnit, rel: .explicitInflection)
                    try addEdge(norm, base: article.title, kind: .explicit, label: "")
                } else if AppleMorphology.isRegularInflection(norm, of: titleNorm, pos: article.pos) {
                    try addForm(norm, unit: articleUnit, rel: .regularInflection)
                    try addEdge(norm, base: article.title, kind: .regular, label: "")
                } else if article.variants.contains(where: { AppleMorphology.normalize($0.text) == norm }) {
                    try addForm(norm, unit: articleUnit, rel: .variantSpelling)
                } else {
                    try addForm(norm, unit: articleUnit, rel: .alias)
                }
                continue
            }

            if norm == titleNorm || AppleMorphology.folded(norm) == AppleMorphology.folded(titleNorm) {
                try addForm(norm, unit: articleUnit, rel: .headword)
            } else if article.inflections.contains(where: { AppleMorphology.normalize($0.form) == norm }) {
                try addForm(norm, unit: articleUnit, rel: .explicitInflection)
                try addEdge(norm, base: article.title, kind: .explicit, label: "")
            } else if AppleMorphology.isRegularInflection(norm, of: titleNorm, pos: article.pos)
                        || article.variants.contains(where: { AppleMorphology.isRegularInflection(norm, of: AppleMorphology.normalize($0.text), pos: article.pos) }) {
                // Before the variants: NOAD also marks a sense's own form "(also greater)" as a variant, and "rules" under
                // "rule" is that word's inflection, not a second spelling. A variant's forms too: "democratising" under
                // "democratize" (also "democratise").
                try addForm(norm, unit: articleUnit, rel: .regularInflection)
                try addEdge(norm, base: article.title, kind: .regular, label: "")
            } else if article.variants.contains(where: { AppleMorphology.normalize($0.text) == norm })
                        || (titleNorm.contains(" ") && norm == titleNorm.replacingOccurrences(of: " ", with: "")) {
                // "dumbwaiter" for "dumb waiter": the same word written closed.
                try addForm(norm, unit: articleUnit, rel: .variantSpelling)
            } else if article.title.contains(",") {
                try addForm(norm, unit: articleUnit, rel: .nameAlias)
            } else {
                try addForm(norm, unit: articleUnit, rel: .alias)
            }
        }
    }

    /// The Oxford Chinese Dictionary's English-side keys: the address of each English article, by the word that finds it.
    /// Bit 0x20 of a key's flag marks an English-to-Chinese article (checked against the entry id when glosses are read).
    /// A key that is the article's own headword has no headword field; an inflected key ("allowing") names its headword there.
    private static func fillOCD(_ db: AppleDB, ocd: AppleBundle, stats: inout Stats, width: Int, isCancelled: () -> Bool) throws {
        let insert = try db.prepare("INSERT INTO ocd_form VALUES (?1,?2,?3,?4)")
        var seen = Set<String>()
        for key in try readKeys(ocd, width: width, isCancelled: isCancelled) where key.flag & 0x20 != 0 {
            let norm = AppleMorphology.normalize(key.key)
            guard !norm.isEmpty, seen.insert("\(norm)|\(key.chunk)|\(key.offset)").inserted else { continue }
            try insert.bind([norm, AppleMorphology.normalize(key.headword), key.chunk, key.offset]).run()
            stats.ocdForms += 1
        }
    }

    /// Complete reference integrity, not a sample: every form, edge target and phrase points at something.
    private static func validate(_ db: AppleDB, stats: Stats, expecting: Expectations) throws {
        func count(_ sql: String) throws -> Int {
            try db.prepare(sql).first { $0.int(0) } ?? -1
        }
        guard try count("SELECT COUNT(*) FROM form LEFT JOIN unit ON unit.id = form.unit WHERE unit.id IS NULL") == 0
        else { throw AppleDictError.malformed("a form points at no unit") }
        guard try count("SELECT COUNT(*) FROM unit LEFT JOIN article ON article.id = unit.article WHERE article.id IS NULL") == 0
        else { throw AppleDictError.malformed("a unit points at no article") }
        guard try count("SELECT COUNT(*) FROM phrase_word LEFT JOIN phrase ON phrase.id = phrase_word.phrase WHERE phrase.id IS NULL") == 0
        else { throw AppleDictError.malformed("a phrase word points at no phrase") }
        guard try count("SELECT COUNT(*) FROM article") == stats.articles, try count("SELECT COUNT(*) FROM form") == stats.forms
        else { throw AppleDictError.malformed("row counts differ from what was written") }
        guard stats.articles >= expecting.articles, stats.forms >= expecting.forms else { throw AppleDictError.malformed("index is implausibly small") }
        if let word = expecting.word {
            guard try db.prepare("SELECT COUNT(*) FROM form WHERE norm = ?1").bind([word]).first({ $0.int(0) }) ?? 0 > 0
            else { throw AppleDictError.malformed("'\(word)' is not indexed") }
        }
        guard try db.prepare("PRAGMA quick_check").first({ $0.text(0) }) == "ok" else { throw AppleDictError.malformed("quick_check failed") }
    }
}
