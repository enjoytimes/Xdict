import Foundation

/// One dictionary sense, with an identity that survives from the dictionary through the model's answer
/// to the starred row in the popup. Unlike `DefinitionGroup`, nothing is merged or capped away.
struct Sense: Identifiable, Hashable {
    /// Stable within a lookup: "learners:record:2#3" (dictionary, entry id, sense index).
    let id: String
    /// "MW Learner's" or "MW Collegiate"; "ECDICT" only in history kept from before its phrase glosses were dropped.
    let source: String
    /// The word or phrase the sense belongs to, in the dictionary's spelling ("take (something) into account").
    let headword: String
    /// "n.", "v.", "idiom", "phr. v.", …
    let partOfSpeech: String
    let text: String
    /// The dictionary's first example, which often separates two similar senses.
    let example: String?
    /// Status and usage labels such as "informal", "archaic", "chiefly British".
    let labels: [String]
    let isPhrase: Bool
    /// How the dictionary says this sense: the sense's own pronunciation, else its entry's only one (Learner's
    /// contract, verb: kənˈtrækt, but ˈkɑːnˌtrækt for "to agree by contract"). Nil when the entry gives several.
    var reading: String? = nil
}

/// A phrase defined inside an entry (`dros`): "break the ice" under "ice", "take (something) into account"
/// under "account". `crossReference` names the entry that really defines it when this one only says "see ice".
struct RunOn: Hashable {
    let phrase: String
    let senses: [Sense]
    let crossReference: String?
}

enum MWSenses {
    /// Every sense of the entries that share the first entry's headword (record:1, record:2, …), in order.
    /// Labeled senses (archaic, offensive) are kept: the sentence may be using exactly that sense.
    static func senses(in entries: [[String: Any]], source: String, reference: MWAPI.Reference) -> [Sense] {
        guard let first = entries.first else { return [] }
        return senses(in: entries, headwords: [baseID(first)], source: source, reference: reference)
    }

    /// Every sense of the entries whose headword is one of `headwords` ("saw" and "see" for a selected "saw"),
    /// in response order; run-ons and compounds ("seesaw") are left out.
    static func senses(in entries: [[String: Any]], headwords: Set<String>, source: String, reference: MWAPI.Reference) -> [Sense] {
        let wanted = Set(headwords.map { $0.lowercased() })
        var result: [Sense] = []
        for entry in entries where wanted.contains(baseID(entry)) {
            let firstID = baseID(entry)
            let id = (entry["meta"] as? [String: Any])?["id"] as? String ?? firstID
            let readings = ((entry["hwi"] as? [String: Any])?["prs"] as? [[String: Any]] ?? []).compactMap(reading)
            result += senses(of: entry["def"], entryLabels: labels(entry), idPrefix: "\(reference.rawValue):\(id)",
                             source: source, headword: headword(entry),
                             partOfSpeech: PartOfSpeech.abbreviation(entry["fl"] as? String ?? ""), isPhrase: false,
                             entryReading: readings.count == 1 ? readings[0] : nil)
        }
        return result
    }

    /// Defined run-on phrases across all returned entries, not just the first headword's.
    static func runOns(in entries: [[String: Any]], source: String, reference: MWAPI.Reference) -> [RunOn] {
        var result: [RunOn] = []
        for entry in entries {
            let id = (entry["meta"] as? [String: Any])?["id"] as? String ?? ""
            for (i, dro) in (entry["dros"] as? [[String: Any]] ?? []).enumerated() {
                guard let phrase = (dro["drp"] as? String).map(MWAPI.cleanMarkup), !phrase.isEmpty else { continue }
                let pos = (dro["gram"] as? String).map(PartOfSpeech.abbreviation) ?? "idiom"
                let senses = senses(of: dro["def"], entryLabels: [], idPrefix: "\(reference.rawValue):\(id):dro\(i)",
                                    source: source, headword: phrase, partOfSpeech: pos, isPhrase: true)
                result.append(RunOn(phrase: phrase, senses: senses, crossReference: crossReference(in: dro["def"])))
            }
        }
        return result
    }

    /// Walks `def[].sseq`, keeping each sense's first definition text, its labels, and its first example.
    static func senses(of def: Any?, entryLabels: [String], idPrefix: String, source: String,
                       headword: String, partOfSpeech: String, isPhrase: Bool, entryReading: String? = nil) -> [Sense] {
        var result: [Sense] = []
        var inherited: [String] = []
        func visit(_ item: [Any]) {
            guard item.count == 2, let type = item[0] as? String else { return }
            switch type {
            case "pseq":
                (item[1] as? [[Any]])?.forEach(visit)
            case "sen":
                inherited = labels(item[1])
            case "bs":
                if let sense = (item[1] as? [String: Any])?["sense"] { visit(["sense", sense]) }
            case "sense":
                guard let sense = item[1] as? [String: Any] else { return }
                if let sn = sense["sn"] as? String, sn.first?.isNumber == true { inherited = [] }
                let dt = sense["dt"] as? [[Any]] ?? []
                func texts(_ dt: [[Any]]) -> [String] {
                    dt.compactMap { $0.count == 2 && $0[0] as? String == "text" ? $0[1] as? String : nil }.map(MWAPI.cleanMarkup).filter { !$0.isEmpty }
                }
                // The whole definition: a text continued after its example, and a divided sense ("also: something on
                // which such a record is kept") that gives a second meaning the sentence may be using.
                var parts = texts(dt)
                guard !parts.isEmpty else { return }
                if let divided = sense["sdsense"] as? [String: Any] {
                    let more = texts(divided["dt"] as? [[Any]] ?? [])
                    let label = (divided["sd"] as? String).map(MWAPI.cleanMarkup) ?? ""
                    if !more.isEmpty { parts.append((label.isEmpty ? "" : label + ": ") + more.joined(separator: "; ")) }
                }
                let text = parts.joined(separator: "; ")
                let own = (sense["prs"] as? [[String: Any]] ?? []).compactMap(reading)
                result.append(Sense(id: "\(idPrefix)#\(result.count + 1)", source: source, headword: headword,
                                    partOfSpeech: partOfSpeech, text: text, example: example(in: dt),
                                    labels: entryLabels + inherited + labels(sense), isPhrase: isPhrase,
                                    reading: own.count == 1 ? own[0] : own.isEmpty ? entryReading : nil))
            default:
                break
            }
        }
        for block in def as? [[String: Any]] ?? [] {
            for sequence in block["sseq"] as? [[[Any]]] ?? [] { sequence.forEach(visit) }
        }
        return result
    }

    /// The target of a bare "see ice" run-on: "{dx}see {dxt|ice:1||}{/dx}" → "ice".
    static func crossReference(in def: Any?) -> String? {
        let raw: String
        if let string = def as? String {
            raw = string
        } else if let def, JSONSerialization.isValidJSONObject(def),
                  let data = try? JSONSerialization.data(withJSONObject: def) {
            raw = String(decoding: data, as: UTF8.self)
        } else {
            return nil
        }
        guard let match = raw.firstMatch(of: #/\{dxt\|([^|:}]+)/#) else { return nil }
        return String(match.1).trimmingCharacters(in: .whitespaces)
    }

    private static func example(in dt: [[Any]]) -> String? {
        for item in dt where item.count == 2 && item[0] as? String == "vis" {
            if let first = (item[1] as? [[String: Any]])?.first?["t"] as? String {
                let cleaned = MWAPI.cleanMarkup(first)
                if !cleaned.isEmpty { return cleaned }
            }
        }
        return nil
    }

    /// A pronunciation's respelling (Collegiate) or IPA (Learner's).
    private static func reading(_ pr: [String: Any]) -> String? {
        [pr["mw"], pr["ipa"]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty }
    }

    /// `word` is `base`, or its plural or -s form: "depositors" is a form of the run-on "depositor".
    static func isForm(_ word: String, of base: String) -> Bool {
        let w = word.lowercased(), b = base.lowercased()
        return w == b || w == b + "s" || w == b + "es" || w == b + "'s" || w == b + "’s"
            || (b.hasSuffix("y") && w == b.dropLast() + "ies")
    }

    private static func labels(_ obj: Any) -> [String] {
        let dict = obj as? [String: Any]
        return (dict?["sls"] as? [String] ?? []) + (dict?["lbs"] as? [String] ?? [])
    }

    /// The entry a word is only listed under, without a definition of its own: "regularization" as an undefined
    /// run-on (`uros`) of "regularize". Nil when the word is a headword itself.
    static func derivedBase(of word: String, in entries: [[String: Any]]) -> String? {
        let wanted = word.lowercased()
        guard !entries.contains(where: { baseID($0) == wanted }) else { return nil }
        for entry in entries {
            let uros = entry["uros"] as? [[String: Any]] ?? []
            if uros.contains(where: { ($0["ure"] as? String).map { isForm(wanted, of: $0.replacingOccurrences(of: "*", with: "")) } == true }) {
                return baseID(entry)
            }
        }
        return nil
    }

    static func baseID(_ entry: [String: Any]) -> String {
        let id = (entry["meta"] as? [String: Any])?["id"] as? String ?? ""
        return String(id.split(separator: ":").first ?? "").lowercased()
    }

    static func headword(_ entry: [String: Any]) -> String {
        ((entry["hwi"] as? [String: Any])?["hw"] as? String ?? "").replacingOccurrences(of: "*", with: "")
    }
}

/// Raw MW responses, shared by the word lookup, phrase lookups and cross-reference follows so a word is
/// fetched from each dictionary at most once per session. Each fetch counts against the daily key quota, so
/// requests made while one is in flight wait for it instead of fetching again. Failures are not kept.
actor MWRawCache {
    typealias Fetch = @Sendable (String, MWAPI.Reference, String) async throws -> [Any]
    static let shared = MWRawCache { try await MWAPI.fetch($0, reference: $1, key: $2) }

    private let fetch: Fetch
    private var store: [String: [Any]] = [:]
    private var inFlight: [String: Task<[Any], Error>] = [:]
    /// Why the last fetch of a word failed, until a fetch of it succeeds.
    private var failures: [String: Error] = [:]
    /// Raised by `clear()`: a fetch started before it (with the old key) keeps its result to itself.
    private var generation = 0

    init(fetch: @escaping Fetch) { self.fetch = fetch }

    func entries(for word: String, reference: MWAPI.Reference, key: String) async throws -> [Any] {
        let cacheKey = "\(reference.rawValue):\(word.lowercased())"
        if let hit = store[cacheKey] { return hit }
        if let running = inFlight[cacheKey] { return try await running.value }
        let fetch = self.fetch
        let task = Task { try await fetch(word, reference, key) }
        inFlight[cacheKey] = task
        let started = generation
        // Only its own entry: after a clear, the slot may hold a newer fetch made with the new key.
        defer { if inFlight[cacheKey] == task { inFlight[cacheKey] = nil } }
        let array: [Any]
        do { array = try await task.value } catch {
            if started == generation { failures[cacheKey] = error }
            throw error
        }
        guard started == generation else { return array }
        failures[cacheKey] = nil
        if store.count > 1000 { store.removeAll() }
        store[cacheKey] = array
        return array
    }

    func clear() {
        generation += 1
        store.removeAll()
        failures.removeAll()
        inFlight.removeAll()
    }

    func failure(for word: String, reference: MWAPI.Reference) -> Error? {
        failures["\(reference.rawValue):\(word.lowercased())"]
    }
}
