import Foundation

struct Pronunciation: Identifiable, Hashable {
    let id = UUID()
    let headword: String
    let partOfSpeech: String
    /// Merriam-Webster's own respelling (e.g. "ri-ˈkȯrd"), not IPA.
    let transcription: String
    /// IPA from the Learner's Dictionary, when available.
    var ipa: String?
    let audioURL: URL?
    /// Dictionary-qualified entry IDs sharing this recording, for same-part-of-speech homographs.
    var entryIDs: Set<String> = []
    /// MW's pronunciation-specific usage labels (`l`, `l2`), kept apart from the part of speech.
    var usageLabel = ""

    /// The label ties this reading to a use: a sense, a tense, a contrast (defense, "as antonym of offense
    /// often"), a part of speech. "also" and "chiefly British" only offer another way to say the same word.
    var dependsOnUse: Bool {
        // "transitive senses are also": another way to say them, not the way.
        usageLabel.range(of: #"\balso\b"#, options: [.regularExpression, .caseInsensitive]) == nil && usageLabel.range(of: #"\b(senses?|past|present|participle|antonym|contrast|noun|verb|adjective|adverb|plural|singular|attributive|before|when|for)\b|\d"#,
                         options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Word senses identify their own POS. For a phrase, use the selected component's spelling and local POS,
    /// never the whole phrase's POS or entry ID (motion in set in motion is still a noun).
    static func inContext(_ pronunciations: [Pronunciation], sense: Sense?, derivedFrom: String? = nil,
                          selectedWord: String? = nil, selectedPartOfSpeech: String? = nil) -> Pronunciation? {
        guard let sense, derivedFrom == nil else { return nil }
        let word: String, pos: String, entryID: String
        if sense.isPhrase {
            guard let selectedWord, let selected = SelectedTerm.lookupText(selectedWord), !selected.isEmpty,
                  !selected.contains(where: \.isWhitespace) else { return nil }
            word = selected
            pos = PartOfSpeech.abbreviation(selectedPartOfSpeech ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            entryID = ""
        } else {
            word = sense.headword
            pos = PartOfSpeech.abbreviation(sense.partOfSpeech).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pos.isEmpty else { return nil }
            entryID = String(sense.id.split(separator: "#").first ?? "")
        }
        let matching = pronunciations.filter {
            let candidatePOS = PartOfSpeech.abbreviation($0.partOfSpeech).trimmingCharacters(in: .whitespacesAndNewlines)
            return $0.headword.localizedCaseInsensitiveCompare(word) == .orderedSame
                && (pos.isEmpty ? !candidatePOS.contains("name")
                    : sense.isPhrase ? !candidatePOS.contains("name") && Self.partOfSpeech(candidatePOS, fits: pos)
                    : PartOfSpeech.matches(candidatePOS, pos))
        }
        let exact = matching.filter { $0.entryIDs.contains(entryID) }
        // IDs from different dictionaries aren't interchangeable (e.g. two noun entries for bass).
        let candidates = exact.isEmpty ? matching : exact
        let readings = Set(candidates.map { $0.transcription.isEmpty ? ($0.ipa ?? $0.audioURL?.absoluteString ?? "") : $0.transcription })
        if readings.count <= 1 {
            let unqualified = candidates.filter { $0.usageLabel.isEmpty }
            let pool = unqualified.isEmpty ? candidates : unqualified
            return pool.first(where: { $0.audioURL != nil }) ?? pool.first
        }
        guard !pos.isEmpty else { return nil }
        // Different recordings within one headword entry can be ordinary variants, not different senses.
        // For defense, MW labels the second as "as antonym of offense often"; the unqualified one is the default.
        let sharedEntries = candidates.dropFirst().reduce(candidates.first?.entryIDs ?? []) { $0.intersection($1.entryIDs) }
        guard !sharedEntries.isEmpty else { return nil }
        let unqualified = candidates.filter { $0.usageLabel.isEmpty }
        // A tense-labeled verb reading (read's past) isn't settled by the chosen POS. Unlabeled ones are stress variants
        // (increase, export): MW lists past tenses as inflections, never as unlabeled readings.
        if pos == "v.", candidates.contains(where: {
            $0.usageLabel.range(of: #"\b(past|present|participle)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        }) { return nil }
        if let pick = unqualified.first(where: { $0.audioURL != nil }) ?? unqualified.first { return pick }
        // Readings each labeled with the senses they go with (Collegiate's contract, verb: "sense 2a … usually"
        // ˈkän-ˌtrakt, "other senses usually" kən-ˈtrakt): the chosen sense's own reading, matched by where its
        // stress falls, settles it.
        guard let said = sense.reading.flatMap(stressedSyllable) else { return nil }
        let stressedLikeIt = candidates.filter { stressedSyllable($0.transcription.isEmpty ? $0.ipa ?? "" : $0.transcription) == said }
        guard Set(stressedLikeIt.map { $0.transcription.isEmpty ? $0.ipa ?? "" : $0.transcription }).count == 1 else { return nil }
        return stressedLikeIt.first(where: { $0.audioURL != nil }) ?? stressedLikeIt.first
    }

    /// Which syllable takes the main stress: in a respelling, the hyphen-separated part marked ˈ; in IPA, the
    /// vowel groups before ˈ. Nil without a mark.
    static func stressedSyllable(_ reading: String) -> Int? {
        guard let mark = reading.firstIndex(of: "ˈ") else { return nil }
        if reading.contains("-") { return reading[..<mark].filter { $0 == "-" }.count }
        let vowels = Set("aeiouyæɑɒɔəɚɛɜɝɪʊʌɐɘɵɤøœɯɨʉäēīōüȯ")
        var groups = 0, inVowel = false
        for c in reading[..<mark] {
            let isVowel = vowels.contains(c) || c == "ː"
            if isVowel && !inVowel { groups += 1 }
            inVowel = isVowel
        }
        return groups
    }

    /// `reading` is the base's, said with a regular -ed or -ing on `word`: -əd after t or d, a bare d or t
    /// otherwise, -iŋ. The bases must agree: putting is put's and putt's.
    static func saysRegularEnding(of word: String, in reading: String, bases: [String]) -> Bool {
        func said(_ s: String) -> String { s.filter { !"ˈˌ- ".contains($0) } }
        let w = word.lowercased(), whole = said(reading)
        guard Set(bases.map(said)).count == 1, let base = bases.first.map(said), !base.isEmpty else { return false }
        let endings: [String]
        if w.hasSuffix("ing") { endings = ["iŋ", "ɪŋ"] }
        else if w.hasSuffix("ted") || w.hasSuffix("ded") { endings = ["əd", "ɪd"] }
        else if w.hasSuffix("ed") { endings = ["d", "t"] }
        else { return false }
        return endings.contains { whole == base + $0 }
    }

    /// Only a single reading can be spoken before the sentence's sense is known, even across parts of speech.
    /// A derived word with no reading of its own (judiciously, a run-on of judicious) takes its base's only reading:
    /// close, though not exact, and whichever of the base's parts of speech it comes from.
    static func beforeContext(_ pronunciations: [Pronunciation], selectedWord: String,
                              selectedPartOfSpeech: String? = nil, derivedFrom: String? = nil,
                              baseReadings: [String] = []) -> Pronunciation? {
        guard let word = SelectedTerm.lookupText(selectedWord), !word.isEmpty,
              !word.contains(where: \.isWhitespace) else { return nil }
        // The word's own rows. A derived word may be in its plural ("depositors" in the run-on "depositor"); any
        // other form says only its base's reading ("does" is not do's ˈdü), which this rule doesn't play.
        let matching = pronunciations.filter {
            $0.headword.localizedCaseInsensitiveCompare(word) == .orderedSame
                || (derivedFrom != nil && MWSenses.isForm(word, of: $0.headword))
        }
        if matching.isEmpty, let derivedFrom { return beforeContext(pronunciations, selectedWord: derivedFrom) }
        func reading(_ p: Pronunciation) -> String { p.transcription.isEmpty ? (p.ipa ?? p.audioURL?.absoluteString ?? "") : p.transcription }
        // An entry's first unlabeled reading is its main one; later ones are variants of it (capital's ˈkap-tᵊl,
        // siege's "also" ˈsēzh), so they don't make the word ambiguous. Different main readings across entries
        // (record), an entry whose every reading is labeled (contract, verb, by sense) or a reading tied to a use
        // (read's past tense, defense's antonym stress) still wait for the sense.
        var main: [String: String] = [:], entries = Set<String>()
        for p in matching {
            let ids = p.entryIDs.isEmpty ? [p.id.uuidString] : p.entryIDs.sorted()
            entries.formUnion(ids)
            for id in ids where main[id] == nil && p.usageLabel.isEmpty { main[id] = reading(p) }
        }
        guard main.count == entries.count, Set(main.values).count == 1, let only = main.values.first,
              !matching.contains(where: \.dependsOnUse) else { return nil }
        let common = matching.filter { reading($0) == only && !PartOfSpeech.abbreviation($0.partOfSpeech).contains("name") }
        let candidates = common.isEmpty ? matching.filter { reading($0) == only } : common
        let pos = PartOfSpeech.abbreviation(selectedPartOfSpeech ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // Don't use a sole noun recording when the response is missing the selected word's verb entry. A verb's
        // regular -ed or -ing form is said as its adjective or noun is when that reading is the verb's with the
        // ending (inflated, in-ˈflā-təd: inflate's in-ˈflāt); learned's ˈlər-nəd is not the past tense's lərnd, golf's
        // putting not put's. The tagger's noun is a name's too (Germany), an adverb is spelled and said as the
        // adjective it is tagged against (greater), and a noun before a noun is tagged an adjective (the Mexican peso,
        // where MW lists Mexican only as a noun).
        guard pos.isEmpty || candidates.contains(where: { Self.partOfSpeech(PartOfSpeech.abbreviation($0.partOfSpeech), fits: pos) })
                || (pos == "v." && Self.saysRegularEnding(of: word, in: only, bases: baseReadings)) else { return nil }
        let unqualified = candidates.filter { $0.usageLabel.isEmpty }
        let pool = unqualified.isEmpty ? candidates : unqualified
        if let recorded = pool.first(where: { $0.audioURL != nil }) { return recorded }
        // The main reading unrecorded: another way the same entry says it, recorded (could: kəd, ˈku̇d).
        let poolEntries = Set(pool.flatMap(\.entryIDs))
        return matching.first { $0.audioURL != nil && !$0.dependsOnUse && !$0.entryIDs.isDisjoint(with: poolEntries) } ?? pool.first
    }

    static func partOfSpeech(_ row: String, fits selected: String) -> Bool {
        let row = PartOfSpeech.abbreviation(row).trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = PartOfSpeech.abbreviation(selected).trimmingCharacters(in: .whitespacesAndNewlines)
        let modifiers: Set<String> = ["adj.", "adv.", "adv. or adj."]
        return PartOfSpeech.matches(row, selected) || (selected == "n." && row.contains("name"))
            || (modifiers.contains(row) && modifiers.contains(selected)) || (selected == "adj." && row == "n.")
    }
}

/// English definitions for one part of speech, used to ground the Chinese explanation.
struct DefinitionGroup: Identifiable, Hashable, Codable {
    var id: String { partOfSpeech }
    let partOfSpeech: String
    var definitions: [String]
}

struct MWEntry {
    var headword: String
    var prons: [Pronunciation]
    var definitions: [DefinitionGroup]
    /// Which MW dictionary the definitions came from, for display.
    var definitionSource: String?
    /// The word looked up, when it has no entry of its own and is only listed under this one
    /// ("regularization" under "regularize").
    var derivedWord: String? = nil
    /// How the words the query is a form of are said (inflated: inflate's in-ˈflāt), from the entries MW points
    /// it to ("past tense and past participle of inflate") or that list it among their inflections.
    var baseReadings: [String] = []
    /// The word MW points the query to when it is only a form of it ("kept": past tense of keep).
    var formOf: String? = nil
}

enum MWResult {
    case found(MWEntry)
    case notFound(suggestions: [String])
}

enum MWError: LocalizedError {
    case timeout, invalidWord, cancelled, noKey
    case http(Int)
    case api(String)

    var errorDescription: String? {
        switch self {
        case .timeout: return "Merriam-Webster 请求超时"
        case .invalidWord: return "无效的单词"
        case .cancelled: return "已取消"
        case .noKey: return "还没有设置 Merriam-Webster API key"
        case let .http(code): return "Merriam-Webster API 返回 HTTP \(code)"
        case let .api(message): return "Merriam-Webster API：\(message)"
        }
    }

    /// What went wrong, in the reader's terms, with the next step where there is one.
    static func readable(_ error: Error) -> String {
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "网络连接不可用，无法查询 Merriam-Webster"
            case .timedOut: return "Merriam-Webster 请求超时，请稍后再试"
            default: return "无法连接 Merriam-Webster（\(url.code.rawValue)）"
            }
        }
        switch error as? MWError {
        case .timeout?: return "Merriam-Webster 请求超时，请稍后再试"
        case let .http(code)? where code == 401 || code == 403:
            return "Merriam-Webster API key 无效或未授权，请在菜单「设置…」中检查"
        case let .http(code)? where code == 429:
            return "Merriam-Webster 今天的查询次数已用完（每个 key 每天 1000 次），明天会恢复"
        case let .http(code)? where code >= 500:
            return "Merriam-Webster 服务暂时不可用（HTTP \(code)），请稍后再试"
        case let .api(message)? where message.localizedCaseInsensitiveContains("key"):
            return "Merriam-Webster API key 无效或未授权，请在菜单「设置…」中检查"
        default:
            return error.localizedDescription
        }
    }
}

/// Merriam-Webster lookups.
/// - Collegiate API: pronunciations (the same recordings as merriam-webster.com) and short definitions.
/// - Learner's API: IPA and learner-oriented definitions, preferred for grounding.
/// - Without any key: scrape merriam-webster.com for pronunciations only.
@MainActor
enum MerriamWebster {
    private static var cache: [String: MWResult] = [:]
    private final class InFlight {
        let task: Task<MWResult, Error>
        var waiters = 0
        init(_ task: Task<MWResult, Error>) { self.task = task }
    }
    /// Lookups under way: a second ask for the same word (the sense's readings beside the headline) joins the
    /// first, so the website without a key isn't loaded twice, the later load cancelling the earlier.
    private static var inFlight: [String: InFlight] = [:]
    /// Active follow-up wait edges (`callerKey -> (targetKey, token)`), used to break cross-reference cycles.
    private static var waitingOn: [String: (target: String, token: UUID)] = [:]
    private static let cacheLimit = 500
    /// Bumped by `clearCache`: a lookup begun with the old key doesn't put its answer back in the cleared cache.
    private static var generation = 0

    /// The configured Collegiate and Learner's keys; tests pass none to reach the website fallback.
    static var keys: () -> (collegiate: String?, learners: String?) = { (KeyStore.get(.mwCollegiate), KeyStore.get(.mwLearners)) }

    static var hasAPIKey: Bool { let keys = keys(); return keys.collegiate != nil || keys.learners != nil }

    /// Without a key: how a pronunciation is found anyway (the Mac loads merriam-webster.com off screen). None on
    /// iPhone, where a missing key is said instead.
    static var withoutKey: ((String) async throws -> MWResult)?

    /// After a key change: the headline cache and the raw responses fetched with the old key.
    static func clearCache() {
        generation += 1
        cache.removeAll()
        inFlight.removeAll()
        waitingOn.removeAll()
        Task { await MWRawCache.shared.clear() }
    }

    static func lookup(_ word: String) async throws -> MWResult {
        try await lookup(word, visited: [], from: nil)
    }

    private static func lookup(_ word: String, visited: Set<String>, from callerKey: String?) async throws -> MWResult {
        try Task.checkCancellation()
        let cacheKey = word.lowercased()
        if let hit = cache[cacheKey] { return hit }
        if visited.contains(cacheKey) { return .notFound(suggestions: []) }
        if let callerKey, wouldCycle(from: callerKey, to: cacheKey) { return .notFound(suggestions: []) }
        let waitToken = UUID()
        if let callerKey { waitingOn[callerKey] = (cacheKey, waitToken) }
        defer { if let callerKey, waitingOn[callerKey]?.token == waitToken { waitingOn[callerKey] = nil } }

        if let running = inFlight[cacheKey] {
            // Without a key, a newer page load cancels this one's (A, then B, then A again): load it afresh.
            do { return try await awaitInFlight(running, key: cacheKey) } catch MWError.cancelled {}
            if let hit = cache[cacheKey] { return hit }
            if let fresh = inFlight[cacheKey], fresh !== running { return try await awaitInFlight(fresh, key: cacheKey) }
        }
        try Task.checkCancellation()
        let nextVisited = visited.union([cacheKey])
        let entry = InFlight(Task { try await uncachedLookup(word, visited: nextVisited) })
        inFlight[cacheKey] = entry
        return try await awaitInFlight(entry, key: cacheKey)
    }

    private static func wouldCycle(from callerKey: String, to targetKey: String) -> Bool {
        var current: String? = targetKey
        var seen = Set<String>()
        while let key = current {
            if key == callerKey { return true }
            if !seen.insert(key).inserted { return false }
            current = waitingOn[key]?.target
        }
        return false
    }

    private static func awaitInFlight(_ entry: InFlight, key: String) async throws -> MWResult {
        entry.waiters += 1
        var observer: Task<Void, Never>?
        defer {
            observer?.cancel()
            entry.waiters -= 1
            if entry.waiters == 0 {
                entry.task.cancel()
                if inFlight[key] === entry { inFlight[key] = nil }
            }
        }
        try Task.checkCancellation()
        let once = Deadline.OneShot<MWResult>()
        observer = Task {
            do { once.resume(.success(try await entry.task.value)) } catch { once.resume(.failure(error)) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.attach(continuation)
            }
        } onCancel: {
            once.resume(.failure(CancellationError()))
        }
    }

    private static func uncachedLookup(_ word: String, visited: Set<String>) async throws -> MWResult {
        let cacheKey = word.lowercased()
        let started = generation

        let (collegiateKey, learnersKey) = keys()
        let result: MWResult
        if collegiateKey == nil && learnersKey == nil {
            guard let withoutKey else { throw MWError.noKey }
            result = try await withoutKey(word)
        } else {
            async let collegiate = optionalLookup(word, .collegiate, key: collegiateKey)
            async let learners = optionalLookup(word, .learners, key: learnersKey)
            result = try merge(collegiate: await collegiate, learners: await learners)
        }
        var final = result
        // "regularization" is only listed under "regularize": show that entry whole, Learner's definitions included.
        if case let .found(entry) = result, let derived = entry.derivedWord,
           entry.headword.lowercased() != word.lowercased(),
           case var .found(base)? = try? await lookup(entry.headword, visited: visited, from: cacheKey) {
            base.derivedWord = derived
            // Keep the derived word's own pronunciation when its run-on gave one.
            if entry.prons.map(\.transcription) != base.prons.map(\.transcription), !entry.prons.isEmpty { base.prons = entry.prons }
            final = .found(base)
        }
        // "stabbed" returns only stab:2 (the verb), whose pronunciation is printed on stab:1; borrow the headword's.
        // "kept" returns a pointer to keep with no pronunciation of its own: borrow keep's.
        if case var .found(entry) = final, entry.prons.isEmpty,
           let base = needsHeadwordPronunciation(entry, query: word) ? entry.headword : entry.formOf,
           base.lowercased() != word.lowercased(),
           case let .found(found)? = try? await lookup(base, visited: visited, from: cacheKey) {
            entry.prons = found.prons
            final = .found(entry)
        }
        // "printing" points to print:2, whose reading MW prints on print:1, outside this response: ask the base.
        if case var .found(entry) = final, entry.baseReadings.isEmpty, let base = entry.formOf,
           base.lowercased() != word.lowercased(),
           case let .found(found)? = try? await lookup(base, visited: visited, from: cacheKey) {
            let verbs = found.prons.filter { PartOfSpeech.abbreviation($0.partOfSpeech) == "v." && $0.usageLabel.isEmpty }
            entry.baseReadings = verbs.map(\.transcription).filter { !$0.isEmpty }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
            final = .found(entry)
        }
        guard started == generation, !Task.isCancelled else { return final }
        if cache.count >= cacheLimit { cache.removeAll() }
        cache[cacheKey] = final
        return final
    }

    nonisolated static func needsHeadwordPronunciation(_ entry: MWEntry, query: String) -> Bool {
        entry.prons.isEmpty && entry.headword.lowercased() != query.lowercased()
    }

    private static func optionalLookup(_ word: String, _ reference: MWAPI.Reference, key: String?) async -> Result<MWResult, Error>? {
        guard let key else { return nil }
        do { return .success(try await MWAPI.lookup(word, reference: reference, key: key)) } catch { return .failure(error) }
    }

    /// Pronunciations come from Collegiate (they match the website); Learner's adds IPA and its definitions.
    /// Either source alone is enough; an error is thrown only if every configured source failed.
    static func merge(collegiate: Result<MWResult, Error>?, learners: Result<MWResult, Error>?) throws -> MWResult {
        let c = try? collegiate?.get()
        let l = try? learners?.get()
        switch (c, l) {
        case let (.found(ce)?, .found(le)?):
            var entry = ce
            func sameWord(_ a: Pronunciation, _ b: Pronunciation) -> Bool {
                a.headword.localizedCaseInsensitiveCompare(b.headword) == .orderedSame
            }
            func compatible(_ a: Pronunciation, _ b: Pronunciation) -> Bool {
                sameWord(a, b) && PartOfSpeech.matches(a.partOfSpeech, b.partOfSpeech)
            }
            func uniqueIPA(_ rows: [Pronunciation]) -> String? {
                let readings = Set(rows.map { $0.ipa ?? "" })
                guard readings.count == 1, let ipa = readings.first, !ipa.isEmpty else { return nil }
                return ipa
            }
            for i in entry.prons.indices where entry.prons[i].ipa == nil {
                let target = entry.prons[i]
                // A shared recording identifies the reading, but never changes the word's form. Conflicting
                // IPA for that recording is not settled by whichever Learner's row happened to arrive first.
                if let url = target.audioURL {
                    let recorded = le.prons.filter { sameWord($0, target) && $0.audioURL == url }
                    if !recorded.isEmpty {
                        entry.prons[i].ipa = uniqueIPA(recorded)
                        continue
                    }
                }
                // No shared recording: match dictionary categories, not tagger heuristics. Check every row,
                // not just the first POS, and both directions: a compound label must not bridge two different
                // adjective/adverb readings. Different bass homographs remain ambiguous regardless of order.
                let learners = le.prons.filter { compatible($0, target) }
                guard let ipa = uniqueIPA(learners), learners.allSatisfy({ learner in
                    guard uniqueIPA(le.prons.filter { compatible($0, target) || compatible($0, learner) }) == ipa else { return false }
                    let peers = ce.prons.filter { compatible($0, target) || compatible($0, learner) }
                    let readings = Set(peers.map {
                        $0.transcription.isEmpty ? ($0.ipa ?? $0.audioURL?.absoluteString ?? "") : $0.transcription
                    })
                    return readings.count == 1 && readings.first != ""
                }) else { continue }
                entry.prons[i].ipa = ipa
            }
            // Learner's may answer an idiom with a different entry ("break" for "break the ice"); only reuse its
            // definitions when both dictionaries are describing the same headword.
            if !le.definitions.isEmpty, Prompts.headwordMatches(le.headword, query: ce.headword, lemma: nil) {
                entry.definitions = le.definitions
                entry.definitionSource = le.definitionSource
            }
            return .found(entry)
        case let (.found(entry)?, _), let (_, .found(entry)?):
            return .found(entry)
        case let (.notFound(suggestions)?, _), let (_, .notFound(suggestions)?):
            return .notFound(suggestions: suggestions)
        default:
            if case let .failure(error)? = collegiate { throw error }
            if case let .failure(error)? = learners { throw error }
            throw MWError.api("没有可用的 API key")
        }
    }

    nonisolated static func pageURL(for word: String) -> URL? {
        guard !word.isEmpty, let slug = pathSegment(word.lowercased()) else { return nil }
        return URL(string: "https://www.merriam-webster.com/dictionary/\(slug)")
    }

    nonisolated static func audioURL(file: String?, dir: String?) -> URL? {
        guard let file, !file.isEmpty, let dir, !dir.isEmpty else { return nil }
        return URL(string: "https://media.merriam-webster.com/audio/prons/en/us/mp3/\(dir)/\(file).mp3")
    }

    nonisolated static func pathSegment(_ s: String) -> String? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return s.addingPercentEncoding(withAllowedCharacters: allowed)
    }
}

/// MW requires a query-string key. Avoid persistent URL caches, cookies and credentials on this device;
/// this does not prevent the service or network infrastructure from recording a request.
enum MWNetwork {
    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    static let session = URLSession(configuration: configuration())
}

/// Merriam-Webster's dictionaryapi.com v3 JSON API (Collegiate and Learner's share the format).
/// https://dictionaryapi.com/products/json
enum MWAPI {
    /// A source name as MW's brand guidelines ask products to be titled on screen.
    nonisolated static func fullTitle(_ names: String) -> String {
        names.replacingOccurrences(of: "MW Learner's", with: "Merriam-Webster's Learner's Dictionary")
            .replacingOccurrences(of: "MW Collegiate", with: "Merriam-Webster's Collegiate® Dictionary")
    }

    enum Reference: String {
        case collegiate, learners

        /// Short name in prompts and data; the screen shows `fullTitle`.
        var displayName: String { self == .collegiate ? "MW Collegiate" : "MW Learner's" }
    }

    static func lookup(_ word: String, reference: Reference, key: String) async throws -> MWResult {
        parse(try await MWRawCache.shared.entries(for: word, reference: reference, key: key), reference: reference, query: word)
    }

    /// The raw response: an array of entries, or of spelling suggestions when the word is unknown.
    static func fetch(_ word: String, reference: Reference, key: String,
                      session: URLSession = MWNetwork.session) async throws -> [Any] {
        guard !word.isEmpty, let slug = MerriamWebster.pathSegment(word.lowercased()),
              var components = URLComponents(string: "https://www.dictionaryapi.com/api/v3/references/\(reference.rawValue)/json/\(slug)")
        else { throw MWError.invalidWord }
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = components.url else { throw MWError.invalidWord }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            // URLSession's userInfo can contain the entire failing URL, query-string key and nested errors.
            // Keep the code (including timeout/cancellation), never the underlying request or diagnostics.
            throw URLError(error.code)
        } catch {
            throw MWError.api("网络请求失败")
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw MWError.http(http.statusCode) }
        do { return try decode(data) }
        catch let MWError.api(message) {
            // An invalid key is plain text. Keep that behavior, but don't echo a server's request URL or key.
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var safe = (text.isEmpty ? message : text).replacingOccurrences(of: #"https?://[^\s<>"']+"#, with: "[请求地址已隐藏]",
                                                                         options: [.regularExpression, .caseInsensitive])
            for secret in [key, components.percentEncodedQuery.map { String($0.dropFirst("key=".count)) } ?? ""] where !secret.isEmpty {
                safe = safe.replacingOccurrences(of: secret, with: "[已隐藏]")
            }
            throw MWError.api(String(safe.prefix(200)))
        }
    }

    /// An invalid key yields a plain-text message instead of JSON.
    static func decode(_ data: Data) throws -> [Any] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw MWError.api(text.isEmpty ? "无法解析返回内容" : String(text.prefix(200)))
        }
        return array
    }

    static func parse(_ data: Data, reference: Reference, query: String? = nil) throws -> MWResult {
        parse(try decode(data), reference: reference, query: query)
    }

    static func parse(_ array: [Any], reference: Reference, query: String? = nil) -> MWResult {
        let entries = array.compactMap { $0 as? [String: Any] }
        if entries.isEmpty {
            return .notFound(suggestions: Array(array.compactMap { $0 as? String }.prefix(8)))
        }

        // An idiom is often defined only as a run-on phrase inside another entry ("break the ice" under "ice").
        if let query, query.contains(" "), !Prompts.headwordMatches(headword(entries[0]), query: query, lemma: nil),
           let idiom = definedRunOn(query, in: entries) {
            return .found(MWEntry(headword: query, prons: [],
                                  definitions: [DefinitionGroup(partOfSpeech: "idiom", definitions: idiom)],
                                  definitionSource: reference.displayName))
        }

        // Keep the homographs of the first entry (record:1, record:2, …), not run-ons like "record player". A
        // lowercase word is not its capitalized namesake: "banks", bank's -s form, is not Sir Joseph Banks.
        let firstID = baseID(entries[0])
        let lowercaseQuery = query?.first?.isLowercase ?? false
        func homograph(_ entry: [String: Any]) -> Bool {
            baseID(entry) == firstID && !(lowercaseQuery && headword(entry).first?.isUppercase == true
                                           && (entry["fl"] as? String ?? "").contains("name"))
        }
        var seen: [String: Int] = [:]
        var prons: [Pronunciation] = []
        var groups: [DefinitionGroup] = []
        for entry in entries where homograph(entry) {
            let pos = entry["fl"] as? String ?? ""
            let hwi = entry["hwi"] as? [String: Any]
            let entryPrs = hwi?["prs"] as? [[String: Any]] ?? []
            func written(_ pr: [String: Any]) -> String {
                let mw = pr["mw"] as? String ?? ""
                return mw.isEmpty ? (pr["ipa"] as? String ?? "") : mw
            }
            func isPartial(_ text: String) -> Bool { text.hasPrefix("-") || text.hasSuffix("-") }
            let hasFull = entryPrs.contains { !written($0).isEmpty && !isPartial(written($0)) }
            let fullHasAudio = entryPrs.contains { !isPartial(written($0)) && ($0["sound"] as? [String: Any])?["audio"] != nil }
            for pr in entryPrs {
                let mw = pr["mw"] as? String ?? ""
                let ipa = pr["ipa"] as? String
                let audio = (pr["sound"] as? [String: Any])?["audio"] as? String
                let usageLabel = [pr["l"] as? String, pr["l2"] as? String].compactMap { $0 }
                    .map(cleanMarkup).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                // Partial variants like "-ˌkȯrd" or "-ˈfē-" only make sense next to the full form, which the reader
                // already has; the website shows them inline, not as rows. Without a recording they say nothing,
                // and one stays only while it holds the entry's sole recording.
                let written = written(pr)
                if (written.isEmpty && audio == nil) || (isPartial(written) && (audio == nil || (hasFull && fullHasAudio))) { continue }
                let entryID = (entry["meta"] as? [String: Any])?["id"] as? String ?? firstID
                let qualifiedID = "\(reference.rawValue):\(entryID)"
                let key = "\(PartOfSpeech.abbreviation(pos))|\(written)|\(audio ?? "")|\(usageLabel)"
                if let i = seen[key] { prons[i].entryIDs.insert(qualifiedID); continue }
                // Six rows are listed, but a homograph after them still gets its first reading: zorb:3 said otherwise
                // than zorb:1 keeps the word from being played before the sense is known.
                guard prons.count < 6 || !prons.contains(where: { $0.entryIDs.contains(qualifiedID) }) else { continue }
                seen[key] = prons.count
                prons.append(Pronunciation(
                    headword: headword(entry),
                    partOfSpeech: pos,
                    transcription: mw,
                    ipa: ipa,
                    audioURL: audio.flatMap { MerriamWebster.audioURL(file: $0, dir: audioSubdirectory($0)) },
                    entryIDs: [qualifiedID], usageLabel: usageLabel))
            }
            // A verb's form spelled as the verb but said otherwise is its past (read: ˈred, listed among its
            // inflections): a row of its own, labeled, so the verb's reading isn't taken for it.
            if PartOfSpeech.abbreviation(pos) == "v.", let main = entryPrs.first.map(written) {
                let spelling = headword(entry).lowercased()
                // Not held to the rows' cap: without it the verb's reading would pass for the past's.
                for form in entry["ins"] as? [[String: Any]] ?? [] {
                    guard ((form["if"] as? String) ?? "").replacingOccurrences(of: "*", with: "").lowercased() == spelling,
                          let pr = (form["prs"] as? [[String: Any]])?.first, !written(pr).isEmpty, written(pr) != main else { continue }
                    let entryID = (entry["meta"] as? [String: Any])?["id"] as? String ?? firstID
                    let audio = (pr["sound"] as? [String: Any])?["audio"] as? String
                    prons.append(Pronunciation(headword: headword(entry), partOfSpeech: pos, transcription: pr["mw"] as? String ?? "",
                                               ipa: pr["ipa"] as? String,
                                               audioURL: audio.flatMap { MerriamWebster.audioURL(file: $0, dir: audioSubdirectory($0)) },
                                               entryIDs: ["\(reference.rawValue):\(entryID)"],
                                               usageLabel: "past tense"))
                }
            }

            // Homographs with the same part of speech are merged ("record:2" a written account, "record:3"
            // the best performance; "bass" fish and voice). Rare ones like "stale:3" (urinate) are left
            // for the explanation prompt to drop, which tells the model to keep only common senses.
            let key = PartOfSpeech.abbreviation(pos)
            let defs = definitions(of: entry)
            guard !defs.isEmpty else { continue }
            if let i = groups.firstIndex(where: { $0.partOfSpeech == key }) {
                let room = maxSenses - groups[i].definitions.count
                groups[i].definitions += defs.filter { !groups[i].definitions.contains($0) }.prefix(max(0, room))
            } else {
                groups.append(DefinitionGroup(partOfSpeech: key, definitions: defs))
            }
        }
        // MW omits a homograph's pronunciation when it is the preceding homograph's: rebel:2 (noun) is rebel:1's
        // ˈre-bəl, not rebel:3's ri-ˈbel; capital:2 and :3 are capital:1's. Give the entry that one's main reading,
        // so both early playback and the matched marker find it under the entry's own ID and part of speech.
        // Polish:1 is not polish:1's homograph, though baseID groups them: the chain keeps to one spelling of the ID.
        var preceding: (pronunciation: Pronunciation?, id: Substring)?
        // A pointer ("learned:2, past tense of learn") is not said as the homograph before it (the adjective's ˈlər-nəd).
        for entry in entries where homograph(entry) && !isFormPointer(entry) {
            let hwi = entry["hwi"] as? [String: Any]
            let entryID = (entry["meta"] as? [String: Any])?["id"] as? String ?? firstID
            let qualifiedID = "\(reference.rawValue):\(entryID)"
            let base = entryID.split(separator: ":").first ?? ""
            guard (hwi?["prs"] as? [[String: Any]] ?? []).isEmpty else {
                let own = prons.filter { $0.entryIDs.contains(qualifiedID) }
                preceding = (own.first(where: { $0.usageLabel.isEmpty }) ?? own.first, base)
                continue
            }
            guard let previous = preceding, previous.id == base, let shared = previous.pronunciation else {
                preceding = nil
                continue
            }
            // Learner's may explicitly print an alternate respelling without repeating its recording.
            let alternates = hwi?["altprs"] as? [[String: Any]] ?? []
            guard alternates.allSatisfy({ alternate in
                let mw = alternate["mw"] as? String ?? ""
                let ipa = alternate["ipa"] as? String ?? ""
                return (mw.isEmpty && ipa.isEmpty) || (!mw.isEmpty && mw == shared.transcription) || (!ipa.isEmpty && ipa == shared.ipa)
            }) else {
                // Its own reading has no recording here, and the next homograph without one is pronounced like it.
                preceding = nil
                continue
            }
            let pos = entry["fl"] as? String ?? ""
            if let i = prons.firstIndex(where: {
                $0.headword == shared.headword && PartOfSpeech.abbreviation($0.partOfSpeech) == PartOfSpeech.abbreviation(pos)
                    && $0.transcription == shared.transcription && $0.audioURL == shared.audioURL && $0.usageLabel == shared.usageLabel
            }) {
                prons[i].entryIDs.insert(qualifiedID)
            } else if prons.count < 6 {
                prons.append(Pronunciation(headword: shared.headword, partOfSpeech: pos, transcription: shared.transcription,
                                           ipa: shared.ipa, audioURL: shared.audioURL, entryIDs: [qualifiedID], usageLabel: shared.usageLabel))
            }
        }
        let derived = query.flatMap { MWSenses.derivedBase(of: $0, in: entries) == firstID ? $0 : nil }
        // "regularization" has its own pronunciation and part of speech in the run-on listing it.
        if let derived, let own = derivedPronunciations(of: derived, in: entries), !own.isEmpty { prons = own }
        return .found(MWEntry(headword: headword(entries[0]), prons: prons, definitions: groups,
                              definitionSource: groups.isEmpty ? nil : reference.displayName, derivedWord: derived,
                              baseReadings: query.map { baseReadings(of: $0, in: entries) } ?? [],
                              formOf: query.flatMap { formOf($0, in: entries) }))
    }

    /// The word MW points the query to: "kept" → keep, "banks" → bank.
    static func formOf(_ query: String, in entries: [[String: Any]]) -> String? {
        let wanted = query.lowercased()
        for entry in entries where isFormPointer(entry) && headword(entry).lowercased() == wanted {
            for cx in entry["cxs"] as? [[String: Any]] ?? [] {
                if let target = (cx["cxtis"] as? [[String: Any]])?.first?["cxt"] as? String,
                   let base = target.split(separator: ":").first, !base.isEmpty {
                    return String(base)
                }
            }
        }
        return nil
    }

    /// An entry that only points the query to its base: "inflated:2", "past tense and past participle of inflate".
    static func isFormPointer(_ entry: [String: Any]) -> Bool {
        entry["fl"] == nil && !(entry["cxs"] as? [[String: Any]] ?? []).isEmpty
    }

    static func baseReadings(of query: String, in entries: [[String: Any]]) -> [String] {
        let wanted = query.lowercased()
        func clean(_ s: String) -> String { s.replacingOccurrences(of: "*", with: "").lowercased() }
        var targets = Set<String>()
        for entry in entries where isFormPointer(entry) && clean(headword(entry)) == wanted {
            for cx in entry["cxs"] as? [[String: Any]] ?? [] {
                for t in cx["cxtis"] as? [[String: Any]] ?? [] {
                    if let target = t["cxt"] as? String { targets.insert(target.lowercased()) }
                }
            }
        }
        var readings: [String] = []
        for entry in entries {
            let id = ((entry["meta"] as? [String: Any])?["id"] as? String ?? "").lowercased()
            // A verb lists its forms among its stems (print: printed, printing), irregular ones also as inflections.
            let stems = ((entry["meta"] as? [String: Any])?["stems"] as? [String] ?? []).map { $0.lowercased() }
            let lists = (entry["ins"] as? [[String: Any]] ?? []).contains { ($0["if"] as? String).map(clean) == wanted }
                || (entry["fl"] as? String == "verb" && stems.contains(wanted) && clean(headword(entry)) != wanted)
            guard lists || targets.contains(id) || targets.contains(String(id.split(separator: ":").first ?? "")) else { continue }
            let prs = (entry["hwi"] as? [String: Any])?["prs"] as? [[String: Any]] ?? []
            let main = prs.first { ($0["l"] as? String ?? "").isEmpty } ?? prs.first
            if let reading = main.flatMap({ [$0["mw"], $0["ipa"]].compactMap { $0 as? String }.first { !$0.isEmpty } }),
               !readings.contains(reading) { readings.append(reading) }
        }
        return readings
    }

    /// The pronunciations an undefined run-on (`uros`) gives the derived word, with its own part of speech.
    static func derivedPronunciations(of word: String, in entries: [[String: Any]]) -> [Pronunciation]? {
        for entry in entries {
            for uro in entry["uros"] as? [[String: Any]] ?? [] {
                // "depositors" is said as its run-on "depositor" is, give or take the plural's ending.
                guard let ure = (uro["ure"] as? String)?.replacingOccurrences(of: "*", with: ""), MWSenses.isForm(word, of: ure) else { continue }
                return (uro["prs"] as? [[String: Any]] ?? []).compactMap { pr in
                    let mw = pr["mw"] as? String ?? ""
                    let audio = (pr["sound"] as? [String: Any])?["audio"] as? String
                    // Learner's gives only IPA. Like a headword's, a partial variant ("ˌrā-") without a recording says
                    // nothing on its own.
                    let written = mw.isEmpty ? pr["ipa"] as? String ?? "" : mw
                    guard !written.isEmpty, !(written.hasPrefix("-") || written.hasSuffix("-")) || audio != nil else { return nil }
                    return Pronunciation(headword: ure, partOfSpeech: uro["fl"] as? String ?? "", transcription: mw, ipa: pr["ipa"] as? String,
                                         audioURL: audio.flatMap { MerriamWebster.audioURL(file: $0, dir: audioSubdirectory($0)) })
                }
            }
        }
        return nil
    }

    /// Status labels that mark a sense as unhelpful for a learner's everyday vocabulary.
    static let excludedLabels: Set<String> = ["archaic", "obsolete", "dialect", "dialectal", "slang", "vulgar", "offensive", "old-fashioned"]

    /// Up to `maxSenses` sense texts from `def[].sseq`, skipping senses labeled archaic, obsolete, dialect, …
    /// (`shortdef` drops those labels, so it is only the fallback).
    /// Collegiate orders senses historically, so common ones can sit far down; the model picks the common ones.
    static let maxSenses = 8

    static func definitions(of entry: [String: Any]) -> [String] {
        func labels(_ obj: Any) -> [String] { ((obj as? [String: Any])?["sls"] as? [String] ?? []).map { $0.lowercased() } }
        if !Set(labels(entry)).isDisjoint(with: excludedLabels) { return [] }

        var result: [String] = []
        // Whether the entry has detailed senses at all; if it does but all were filtered out (archaic, …),
        // shortdef must not bring them back unlabeled.
        var sawSense = false
        // A "sen" item labels the lettered senses that follow it, until the next numbered sense.
        var inheritedLabels: [String] = []
        func visit(_ item: [Any]) {
            guard result.count < maxSenses, item.count == 2, let type = item[0] as? String else { return }
            switch type {
            case "pseq":
                (item[1] as? [[Any]])?.forEach(visit)
            case "sen":
                inheritedLabels = labels(item[1])
            case "bs":
                if let sense = (item[1] as? [String: Any])?["sense"] { visit(["sense", sense]) }
            case "sense":
                guard let sense = item[1] as? [String: Any] else { return }
                sawSense = true
                if let sn = sense["sn"] as? String, sn.first?.isNumber == true { inheritedLabels = [] }
                guard Set(labels(sense) + inheritedLabels).isDisjoint(with: excludedLabels) else { return }
                let texts = (sense["dt"] as? [[Any]] ?? []).compactMap { $0.count == 2 && $0[0] as? String == "text" ? $0[1] as? String : nil }
                if let text = texts.first.map(cleanMarkup), !text.isEmpty, !result.contains(text) { result.append(text) }
            default:
                break
            }
        }
        for def in entry["def"] as? [[String: Any]] ?? [] {
            for sequence in def["sseq"] as? [[[Any]]] ?? [] { sequence.forEach(visit) }
        }
        if result.isEmpty, !sawSense, let short = entry["shortdef"] as? [String] {
            result = short.map(cleanMarkup).filter { !$0.isEmpty }
        }
        return Array(result.prefix(maxSenses))
    }

    /// Definitions of a run-on phrase (`dros[].drp`) matching the query, skipping bare cross-references.
    static func definedRunOn(_ query: String, in entries: [[String: Any]]) -> [String]? {
        for entry in entries {
            for dro in entry["dros"] as? [[String: Any]] ?? [] {
                guard let phrase = dro["drp"] as? String, Prompts.headwordMatches(phrase, query: query, lemma: nil) else { continue }
                let defs = definitions(of: ["def": dro["def"] as Any])
                if !defs.isEmpty { return defs }
            }
        }
        return nil
    }

    /// Strips MW inline markup: "{bc}a {it}written{/it} account {sx|chronicle||}" → "a written account chronicle".
    static func cleanMarkup(_ text: String) -> String {
        // {bc} is MW's bold colon between a definition and its synonym gloss.
        var s = text.replacingOccurrences(of: "{bc}", with: ": ")
        s = s.replacingOccurrences(of: #"\{dx\}.*?\{/dx\}"#, with: "", options: .regularExpression)
        // Link tokens keep their visible word: {sx|word||}, {a_link|word}, {d_link|word|id}, {et_link|word|id} …
        s = s.replacingOccurrences(of: #"\{(?:sx|a_link|d_link|i_link|et_link|mat|dxt)\|([^|}]*)[^}]*\}"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":;,")))
    }

    /// Documented rule: "bix…" → bix, "gg…" → gg, starts with a digit or punctuation → number, else the first letter.
    static func audioSubdirectory(_ audio: String) -> String {
        if audio.hasPrefix("bix") { return "bix" }
        if audio.hasPrefix("gg") { return "gg" }
        guard let first = audio.first, first.isLetter else { return "number" }
        return String(first).lowercased()
    }

    private static func baseID(_ entry: [String: Any]) -> String {
        let id = (entry["meta"] as? [String: Any])?["id"] as? String ?? ""
        return String(id.split(separator: ":").first ?? "").lowercased()
    }

    private static func headword(_ entry: [String: Any]) -> String {
        let hw = (entry["hwi"] as? [String: Any])?["hw"] as? String ?? ""
        return hw.replacingOccurrences(of: "*", with: "")
    }
}

enum PartOfSpeech {
    /// Dictionary evidence is stricter than a tagger estimate: a compound label overlaps either
    /// constituent in both directions, but an adjective alone is not an adverb (nor an attributive noun).
    static func matches(_ lhs: String, _ rhs: String) -> Bool {
        func categories(_ label: String) -> Set<String> {
            let pos = abbreviation(label).trimmingCharacters(in: .whitespacesAndNewlines)
            return pos == "adv. or adj." ? ["adv.", "adj."] : [pos]
        }
        let left = categories(lhs), right = categories(rhs)
        return !left.contains("") && !right.contains("") && !left.isDisjoint(with: right)
    }

    /// "noun (1)" → "n.", "transitive verb" → "v.", unknown labels pass through.
    /// Longer names come first so "adverb" and "phrasal verb" aren't read as "verb".
    static func abbreviation(_ label: String) -> String {
        let base = label.replacingOccurrences(of: #"\s*\(\d+\)"#, with: "", options: .regularExpression).lowercased()
        // MW uses both categories in one label; don't silently discard the adjective half.
        if (base.contains("adverb") || base.contains("adv."))
            && (base.contains("adjective") || base.contains("adj.")) { return "adv. or adj." }
        let table: [(String, String)] = [
            ("phrasal verb", "phr. v."), ("adverb", "adv."), ("adjective", "adj."), ("preposition", "prep."),
            ("conjunction", "conj."), ("pronoun", "pron."), ("interjection", "interj."), ("abbreviation", "abbr."),
            ("noun", "n."), ("verb", "v."), ("idiom", "idiom"), ("phrase", "phrase"),
        ]
        for (name, abbr) in table where base.contains(name) { return abbr }
        return base
    }
}
