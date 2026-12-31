import Foundation

/// The words Dict itself added to ECDICT (current terms Apple's dictionaries may not have yet: "quiet quitting",
/// "dark mode"), which Apple mode still knows. Nothing else of ECDICT is consulted.
protocol CuratedWords: Sendable {
    func isWord(_ word: String) -> Bool
    @MainActor func lookup(_ word: String) -> ECDictEntry?
}

struct ECDictCurated: CuratedWords {
    func isWord(_ word: String) -> Bool { ECDict.lookupKeys(for: word).contains { ECDictWords.shared.containsCurated($0) } }
    @MainActor func lookup(_ word: String) -> ECDictEntry? { isWord(word) ? ECDict.shared.lookup(word) : nil }
}

/// Apple's Oxford dictionaries as a `ReferenceProvider`: membership and base forms from the lexical index, Chinese
/// glosses read from the user's own Oxford Chinese Dictionary when a lookup asks for them (never stored).
/// One instance is one generation: it keeps its index open and the bundle's `Body.data` mapped, so a lookup that began
/// on it finishes on it even if Apple replaces the dictionary meanwhile.
final class AppleReference: ReferenceProvider, @unchecked Sendable {
    let lexicon: AppleLexicon
    private let ocdBody: AppleBody?
    private let bodyLock = NSLock()
    private var chunkCache: [Int: [UInt8]] = [:]
    private var chunkOrder: [Int] = []
    private var cachedBytes = 0
    private static let cacheBudget = 16 * 1024 * 1024
    /// Told (once) when the dictionary or the index can no longer be read; the manager shows it and falls back to ECDICT.
    var onFailure: (@Sendable (String) -> Void)? {
        didSet { lexicon.onFailure = { [weak self] in self?.report($0) } }
    }
    private var reported = false

    private func report(_ reason: String) {
        bodyLock.lock()
        let first = !reported
        reported = true
        bodyLock.unlock()
        if first { onFailure?(reason) }
    }

    var source: ReferenceSource { .apple }
    var providesBadges: Bool { false }

    private let curated: CuratedWords

    init(lexicon: AppleLexicon, curated: CuratedWords = ECDictCurated()) throws {
        self.lexicon = lexicon
        self.curated = curated
        ocdBody = try lexicon.ocd.map { try AppleBody(url: $0.bodyURL) }
    }

    func isWord(_ word: String) -> Bool { lexicon.isWord(word) || curated.isWord(word) }

    @MainActor func hasPhrase(_ phrase: String) -> Bool {
        lexicon.hasPhrase(phrase) || (phrase.contains(" ") && curated.lookup(phrase) != nil)
    }

    @MainActor func phraseTemplates(containing forms: [String]) -> [String] { lexicon.phraseTemplates(containing: forms) }

    /// The entry without glosses: what the sentence code needs (base forms), cheap enough to ask for every token.
    @MainActor func lookup(_ word: String) -> ECDictEntry? { entry(word, glosses: false) }

    @MainActor func resolve(_ word: String) -> (entry: ECDictEntry?, lemma: String?) {
        guard let own = entry(word, glosses: false) else { return (nil, nil) }
        guard own.isBareInflection, let lemma = own.lemma, let base = entry(lemma, glosses: true) else {
            return (withGlosses(own, for: word), nil)
        }
        return (base, lemma)
    }

    @MainActor private func withGlosses(_ own: ECDictEntry, for word: String) -> ECDictEntry {
        // Curated entries from ECDICT already carry their translations.
        guard own.translations.isEmpty else { return own }
        var lines = self.glosses(word)
        if lines.isEmpty { lines = curated.lookup(word)?.translations ?? [] }
        guard !lines.isEmpty else { return own }
        var enriched = ECDictEntry(word: own.word, translations: lines, tags: own.tags, collinsStars: own.collinsStars,
                                   oxford3000: own.oxford3000, lemma: own.lemma, baseForms: own.baseForms, curated: own.curated)
        enriched.inflectionOnly = own.inflectionOnly
        return enriched
    }

    @MainActor private func entry(_ word: String, glosses: Bool) -> ECDictEntry? {
        let resolution = lexicon.resolution(word)
        // Apple does not have it: a word Dict added to ECDICT may still be known, with its own gloss and base forms.
        guard resolution.known else { return curated.lookup(word) }
        let bases = resolution.bases.map { $0.title.lowercased() }
        // The Chinese dictionary may lack a word Apple's English one has ("blockchain"): then a gloss Dict wrote for it will do.
        var lines: [String] = []
        if glosses {
            lines = self.glosses(word)
            if lines.isEmpty { lines = curated.lookup(word)?.translations ?? [] }
        }
        var entry = ECDictEntry(word: word, translations: lines, tags: [], collinsStars: 0, oxford3000: false,
                                lemma: bases.first, baseForms: bases)
        entry.inflectionOnly = !resolution.ownStanding && !bases.isEmpty
        return entry
    }

    /// The Oxford Chinese Dictionary's main-sense translations of `word`, one line per part of speech.
    func glosses(_ word: String) -> [String] {
        guard let body = ocdBody else { return [] }
        var groups: [AppleGlossScanner.Group] = []
        for address in lexicon.ocdAddresses(word) {
            do {
                let chunk = try inflated(address.chunk, in: body)
                let record = try AppleBody.record(in: chunk, at: address.offset)
                switch AppleGlossScanner.parse(Data(record)) {
                case let .glosses(found): groups += found
                case .notEnglish: break
                case .malformed: report("a Chinese article of the Oxford Chinese Dictionary is not well-formed")
                }
            } catch {
                report("\(error)")
            }
        }
        return AppleGlossScanner.lines(groups)
    }

    private func inflated(_ id: Int, in body: AppleBody) throws -> [UInt8] {
        bodyLock.lock()
        if let cached = chunkCache[id] {
            // Most recently used goes last.
            chunkOrder.removeAll { $0 == id }
            chunkOrder.append(id)
            bodyLock.unlock()
            return cached
        }
        bodyLock.unlock()
        let raw = try body.inflate(try body.chunk(id: id))
        bodyLock.lock()
        // Two lookups can miss together: the later store replaces the earlier, and the byte count follows.
        cachedBytes += raw.count - (chunkCache.updateValue(raw, forKey: id)?.count ?? 0)
        chunkOrder.removeAll { $0 == id }
        chunkOrder.append(id)
        while cachedBytes > Self.cacheBudget, chunkOrder.count > 1, let oldest = chunkOrder.first {
            chunkOrder.removeFirst()
            cachedBytes -= chunkCache.removeValue(forKey: oldest)?.count ?? 0
        }
        bodyLock.unlock()
        return raw
    }
}
