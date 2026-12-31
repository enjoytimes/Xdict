import Foundation
import Testing
@testable import Dict

/// Simulates a single-flight transport where a newer load supersedes an older one,
/// which then fails as cancelled. Every load waits for `gate`.
@MainActor final class FakeWebsite {
    private var generation = 0
    private(set) var loads: [String] = []
    let gate = Gate()

    func lookup(_ word: String) async throws -> MWResult {
        // Other suites' models with live services may look words up meanwhile ("bank"): not this site's pages.
        guard word.hasPrefix("audit") else { return .notFound(suggestions: []) }
        generation += 1
        let mine = generation
        loads.append(word)
        await gate.wait()
        guard mine == generation else { throw MWError.cancelled }
        return .found(MWEntry(headword: word, prons: [], definitions: [], definitionSource: nil))
    }
}

/// The lookup coordinator without an API key: the website fake answers, and the cache and in-flight requests are
/// MerriamWebster's own.
@MainActor @Suite(.serialized) struct MerriamWebsterCoalescingTests {
    private func withWebsite(_ website: FakeWebsite, _ body: () async throws -> Void) async rethrows {
        let keys = MerriamWebster.keys, withoutKey = MerriamWebster.withoutKey
        MerriamWebster.keys = { (nil, nil) }
        MerriamWebster.withoutKey = { try await website.lookup($0) }
        defer { MerriamWebster.keys = keys; MerriamWebster.withoutKey = withoutKey }
        try await body()
    }

    @Test func aLookupFinishingAfterAKeyChangeIsNotCached() async throws {
        let website = FakeWebsite()
        let word = "auditcache\(UUID().uuidString.prefix(6).lowercased())"
        try await withWebsite(website) {
            let old = Task { try await MerriamWebster.lookup(word) }
            #expect(await eventually { website.loads.count == 1 })
            MerriamWebster.clearCache()
            await website.gate.open()
            _ = try await old.value
            // The answer was fetched with the old key: the next ask loads the word again.
            _ = try await MerriamWebster.lookup(word)
            #expect(website.loads == [word, word])
        }
    }

    @Test func aWordLookedUpAgainAfterAnotherIsNotLeftWithItsCancelledLoad() async throws {
        let website = FakeWebsite()
        let id = UUID().uuidString.prefix(6).lowercased()
        let a = "auditalpha\(id)", b = "auditbravo\(id)"
        try await withWebsite(website) {
            let first = Task { try await MerriamWebster.lookup(a) }
            #expect(await eventually { website.loads.count == 1 })
            let second = Task { try await MerriamWebster.lookup(b) }
            #expect(await eventually { website.loads.count == 2 })
            // A again, while its first load is still waiting to find it was superseded by B's.
            let third = Task { try await MerriamWebster.lookup(a) }
            await settle()
            await website.gate.open()
            _ = try? await first.value
            _ = try? await second.value
            guard case let .found(entry) = try await third.value else { Issue.record("A was not found"); return }
            #expect(entry.headword == a)
        }
    }

    @Test func crossReferenceCycleDoesNotDeadlock() async throws {
        let savedKeys = MerriamWebster.keys, savedWithoutKey = MerriamWebster.withoutKey
        defer {
            MerriamWebster.keys = savedKeys
            MerriamWebster.withoutKey = savedWithoutKey
            MerriamWebster.clearCache()
        }
        MerriamWebster.clearCache()
        MerriamWebster.keys = { (nil, nil) }
        MerriamWebster.withoutKey = { word in
            switch word.lowercased() {
            case "cyclealpha":
                return .found(MWEntry(headword: "cyclealpha", prons: [], definitions: [], formOf: "cyclebeta"))
            case "cyclebeta":
                return .found(MWEntry(headword: "cyclebeta", prons: [], definitions: [], formOf: "cyclealpha"))
            default:
                return .notFound(suggestions: [])
            }
        }
        let result = try await Deadline.value(within: 2, timeout: CancellationError()) {
            try await MerriamWebster.lookup("cyclealpha")
        }
        guard case let .found(entry) = result else { Issue.record("Expected .found for cyclealpha"); return }
        #expect(entry.headword == "cyclealpha")
    }

    @Test func cancellationWakesCallerPromptly() async {
        let savedKeys = MerriamWebster.keys, savedWithoutKey = MerriamWebster.withoutKey
        defer {
            MerriamWebster.keys = savedKeys
            MerriamWebster.withoutKey = savedWithoutKey
            MerriamWebster.clearCache()
        }
        MerriamWebster.clearCache()
        MerriamWebster.keys = { (nil, nil) }
        MerriamWebster.withoutKey = { _ in
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return .notFound(suggestions: [])
        }
        let task = Task { try await MerriamWebster.lookup("slowcancelword") }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let started = Date()
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            #expect(Date().timeIntervalSince(started) < 1.0)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func cancellingFirstCallerKeepsInFlightRegisteredForLaterCallers() async throws {
        let website = FakeWebsite()
        let word = "auditshared\(UUID().uuidString.prefix(6).lowercased())"
        try await withWebsite(website) {
            let first = Task { try await MerriamWebster.lookup(word) }
            #expect(await eventually { website.loads.count == 1 })
            let second = Task { try await MerriamWebster.lookup(word) }
            await settle()
            first.cancel()
            _ = try? await first.value
            // A third caller must still coalesce onto the active lookup instead of starting a duplicate load.
            let third = Task { try await MerriamWebster.lookup(word) }
            await settle()
            #expect(website.loads == [word])
            await website.gate.open()
            guard case let .found(e2) = try await second.value,
                  case let .found(e3) = try await third.value else { Issue.record("Expected .found"); return }
            #expect(e2.headword == word && e3.headword == word)
        }
    }

    @Test func cancellingDuringFollowUpDoesNotCacheIncompleteEntry() async throws {
        let savedKeys = MerriamWebster.keys, savedWithoutKey = MerriamWebster.withoutKey
        defer {
            MerriamWebster.keys = savedKeys
            MerriamWebster.withoutKey = savedWithoutKey
            MerriamWebster.clearCache()
        }
        MerriamWebster.clearCache()
        MerriamWebster.keys = { (nil, nil) }
        let baseGate = Gate()
        var loads: [String] = []
        let pron = Pronunciation(headword: "baseword", partOfSpeech: "verb", transcription: "beɪs", audioURL: nil)
        MerriamWebster.withoutKey = { word in
            loads.append(word.lowercased())
            if word.lowercased() == "inflectedword" {
                return .found(MWEntry(headword: "inflectedword", prons: [], definitions: [], formOf: "baseword"))
            }
            await baseGate.wait()
            try Task.checkCancellation()
            return .found(MWEntry(headword: "baseword", prons: [pron], definitions: []))
        }
        let cancelled = Task { try await MerriamWebster.lookup("inflectedword") }
        #expect(await eventually { loads == ["inflectedword", "baseword"] })
        cancelled.cancel()
        _ = try? await cancelled.value
        await baseGate.open()
        await settle()
        // Subsequent lookup must not receive an incomplete entry cached without the base pronunciation.
        guard case let .found(entry) = try await MerriamWebster.lookup("inflectedword") else {
            Issue.record("Expected .found"); return
        }
        #expect(entry.prons.map(\.transcription) == ["beɪs"])
    }
}

/// Parsing Merriam-Webster's JSON past the six rows the popup lists.
struct MWRowLimitTests {
    // An entry with six ways to say it fills the rows; the homographs after it still count. Made-up word.
    static let json = #"""
    [{"meta":{"id":"zorb:1"},"hwi":{"hw":"zorb","prs":[{"mw":"ˈzȯrb","sound":{"audio":"zorb0001"}},
       {"l":"also","mw":"ˈzärb"},{"l":"also","mw":"ˈzōrb"},{"l":"also","mw":"ˈzu̇rb"},{"l":"also","mw":"ˈzərb"},{"l":"also","mw":"ˈzirb"}]},
      "fl":"noun","shortdef":["a ball"]},
     {"meta":{"id":"zorb:2"},"hwi":{"hw":"zorb","prs":[{"mw":"ˈzȯrb","sound":{"audio":"zorb0001"}}]},"fl":"noun","shortdef":["a roll"]},
     {"meta":{"id":"zorb:3"},"hwi":{"hw":"zorb","prs":[{"mw":"zə-ˈrēb","sound":{"audio":"zorb0003"}}]},"fl":"noun","shortdef":["a hill"]}]
    """#

    @Test func aHomographPastTheRowLimitKeepsItsEntryAndReading() throws {
        guard case let .found(entry) = try MWAPI.parse(Data(Self.json.utf8), reference: .collegiate, query: "zorb") else {
            Issue.record("zorb not parsed"); return
        }
        // zorb:2 is said with zorb:1's recording, and zorb:3 has a reading of its own.
        #expect(entry.prons.first?.entryIDs == ["collegiate:zorb:1", "collegiate:zorb:2"])
        #expect(entry.prons.contains { $0.audioURL?.lastPathComponent == "zorb0003.mp3" && $0.entryIDs == ["collegiate:zorb:3"] })
        // Two nouns said differently: no reading plays before the sentence's sense is known.
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "zorb", selectedPartOfSpeech: "n.") == nil)
    }
}

/// Learner's IPA put on a Collegiate row without a shared recording.
@MainActor struct LearnersIPAFallbackTests {
    static func row(_ ipa: String?, _ said: String, _ file: String) -> Pronunciation {
        Pronunciation(headword: "bass", partOfSpeech: "noun", transcription: ipa == nil ? said : "", ipa: ipa,
                      audioURL: URL(string: "https://x/\(file).mp3"))
    }

    @Test func aHeteronymsFirstRowsAreNotPairedByOrder() throws {
        // bass: Collegiate lists the fish (ˈbas) first, Learner's the voice (ˈbeɪs), each under its own file name.
        let collegiate = MWResult.found(MWEntry(headword: "bass", prons: [Self.row(nil, "ˈbas", "bass0001"), Self.row(nil, "ˈbās", "bass0002")],
                                                definitions: []))
        let learners = MWResult.found(MWEntry(headword: "bass", prons: [Self.row("ˈbeɪs", "", "l_bass01"), Self.row("ˈbæs", "", "l_bass02")],
                                              definitions: []))
        guard case let .found(merged) = try MerriamWebster.merge(collegiate: .success(collegiate), learners: .success(learners)) else {
            Issue.record("Missing bass"); return
        }
        #expect(merged.prons.map(\.ipa) == [nil, nil])
        // One reading on each side is still the same word's: it keeps its IPA.
        let one = MWResult.found(MWEntry(headword: "bass", prons: [Self.row(nil, "ˈbas", "bass0001")], definitions: []))
        let learnersOne = MWResult.found(MWEntry(headword: "bass", prons: [Self.row("ˈbæs", "", "l_bass02")], definitions: []))
        guard case let .found(single) = try MerriamWebster.merge(collegiate: .success(one), learners: .success(learnersOne)) else {
            Issue.record("Missing bass"); return
        }
        #expect(single.prons.map(\.ipa) == ["ˈbæs"])
    }
}

/// A run-on's own reading when the dictionary gives it only in IPA, as Learner's does.
struct LearnersRunOnTests {
    @Test func aRunOnSaidOnlyInIPAKeepsItsOwnReading() throws {
        let json = #"""
        [{"meta":{"id":"deposit:1"},"hwi":{"hw":"de*pos*it","prs":[{"ipa":"dɪˈpɑːzət","sound":{"audio":"deposi01"}}]},"fl":"verb",
          "uros":[{"ure":"de*pos*i*tor","fl":"noun","prs":[{"ipa":"dɪˈpɑːzətɚ","sound":{"audio":"deposi04"}},{"ipa":"-ˈpɑːztɚ"}]}],
          "shortdef":["to place for safekeeping"]}]
        """#
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .learners, query: "depositors") else {
            Issue.record("depositors not parsed"); return
        }
        #expect(entry.prons.map(\.headword) == ["depositor"])
        #expect(entry.prons.map(\.ipa) == ["dɪˈpɑːzətɚ"])
        #expect(entry.prons.first?.audioURL?.lastPathComponent == "deposi04.mp3")
    }
}

/// 中文参考 and the explanation, opened and reopened across lookups.
@MainActor struct DefinitionTranslationTests {
    static func entry(_ definitions: [String]) -> MWResult {
        .found(MWEntry(headword: "record", prons: [], definitions: [DefinitionGroup(partOfSpeech: "n.", definitions: definitions)],
                       definitionSource: "MW Learner's"))
    }

    func model(dictionary: @escaping (String) async throws -> MWResult, stream: @escaping (String) -> AsyncThrowingStream<String, Error>) -> LookupModel {
        let model = LookupModel()
        model.services = LookupServices(dictionary: dictionary, transports: .fake(stream: stream), gather: { _, _ in ([], nil, [], nil, []) })
        return model
    }

    @Test func theSameHeadwordWithOtherDefinitionsIsTranslatedAgain() async {
        let asked = Recorder(), lookups = Recorder()
        // Looked up again, the same headword comes back defined otherwise (another key's dictionary, another form).
        let model = model(dictionary: { _ in Self.entry(lookups.add("record") == 1 ? ["a written account"] : ["an official copy"]) },
                          stream: { user in
                              guard user.contains("逐条") else { return chunks(["解释"]) }
                              asked.add(user)
                              return chunks([user.contains("a written account") ? "1. 书面记录" : "1. 正式副本"])
                          })
        defer { model.cancel() }
        model.lookup("record")
        #expect(await eventually { !model.translating && model.mwState == .found })
        model.showDefinitionTranslations = true
        #expect(await eventually { model.definitionTranslations == ["a written account": "书面记录"] })
        model.lookup("record")
        #expect(await eventually { !model.translating && model.mwState == .found })
        model.showDefinitionTranslations = true
        #expect(await eventually { model.definitionTranslations == ["an official copy": "正式副本"] })
        #expect(asked.all.count == 2)
    }

    @Test func aPartialTranslationSaysSoAndCanBeRetried() async {
        let asked = Recorder()
        let model = model(dictionary: { _ in Self.entry(["a written account", "the best performance"]) },
                          stream: { user in
                              guard user.contains("逐条") else { return chunks(["解释"]) }
                              // The first answer stops after one line, without an error.
                              return chunks(asked.add(user) == 1 ? ["1. 书面记录\n"] : ["1. 书面记录\n2. 最好成绩"])
                          })
        defer { model.cancel() }
        model.lookup("record")
        #expect(await eventually { !model.translating && model.mwState == .found })
        model.showDefinitionTranslations = true
        #expect(await eventually { !model.translatingDefinitions && asked.all.count == 1 })
        #expect(model.definitionTranslationError != nil)
        model.showDefinitionTranslations = false
        model.showDefinitionTranslations = true
        #expect(await eventually { model.definitionTranslations.count == 2 && !model.translatingDefinitions })
        #expect(model.definitionTranslationError == nil)
    }

    @Test func aRetriedExplanationClearsTheOldError() async throws {
        let asked = Recorder()
        let model = model(dictionary: { _ in Self.entry(["a written account"]) }, stream: { user in
            asked.add(user) == 1 ? failing(MWError.timeout) : chunks(["**n.** 记录"])
        })
        defer { model.cancel() }
        // In a sentence the general entry waits for 常用释义 to be opened.
        model.lookup("record", context: try #require(SentenceContext.locating("record", in: "Keep a record of it.")))
        #expect(await eventually { model.mwState == .found })
        model.showFullEntry = true
        #expect(await eventually { model.translationError != nil && !model.translating })
        model.showFullEntry = false
        model.showFullEntry = true
        #expect(await eventually { model.translation == "**n.** 记录" && !model.translating })
        #expect(model.translationError == nil)
    }
}

/// The `--readpoint` report file, written from several threads at once.
struct ProbeReportFileTests {
    @Test func theFileEndsWithEveryLine() throws {
        let temp = TemporaryDirectory()
        let path = temp.url.appendingPathComponent("report.txt").path
        let report = ProbeReport(path: path)
        DispatchQueue.concurrentPerform(iterations: 200) { report.append("line \($0)") }
        let written = try String(contentsOfFile: path, encoding: .utf8)
        #expect(written == report.text)
        #expect(written.split(separator: "\n").count == 200)
    }
}

/// A sentence too long to send whole: the model still sees the selected word, and knows the sentence is cut.
struct LongSentenceRequestTests {
    static let context: SentenceContext = {
        let filler = String(repeating: "and the clause goes on ", count: 60)
        return SentenceContext.locating("record", in: filler + "until the record of it ends.")!
    }()

    static func json(_ user: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any])
    }

    @Test func theSenseRequestKeepsTheSelectedWord() throws {
        #expect(Self.context.sentence.count > 1100)
        let body = try Self.json(SenseSelection.request(context: Self.context, candidates: []).user)
        #expect((body["marked"] as? String)?.contains("the ⟦record⟧ of it ends.") == true)
        #expect((body["sentence"] as? String)?.hasSuffix("the record of it ends.") == true)
        #expect(body["sentence_complete"] as? Bool == false)
        let override = try Self.json(SenseSelection.overrideRequest(context: Self.context, sense: Sense(
            id: "learners:record:1#1", source: "MW Learner's", headword: "record", partOfSpeech: "n.", text: "a written account",
            example: nil, labels: [], isPhrase: false)).user)
        #expect((override["marked"] as? String)?.contains("⟦record⟧") == true)
    }

    @Test func aShortSentenceIsSentWhole() throws {
        let context = try #require(SentenceContext.locating("record", in: "Keep a record of it."))
        let body = try Self.json(SenseSelection.request(context: context, candidates: []).user)
        #expect(body["marked"] as? String == "Keep a ⟦record⟧ of it.")
        #expect(body["sentence"] as? String == "Keep a record of it.")
        #expect(body["sentence_complete"] as? Bool == true)
    }
}

/// A sense's whole definition, for the model to choose among.
struct DividedSenseTests {
    @Test func aDividedSenseAndAContinuationAreKept() {
        // Collegiate's record:2, sense 1a: an "also" divided sense names a second meaning.
        let def: [[String: Any]] = [["sseq": [[["sense", [
            "sn": "1 a",
            "dt": [["text", "{bc}the state or fact of being recorded "], ["vis", [["t": "a {wi}record{/wi} of the trip"]]],
                   ["text", "{bc}as evidence "]],
            "sdsense": ["sd": "also", "dt": [["text", "{bc}something on which such a record is kept"]]],
        ] as [String: Any]]]]]]
        let senses = MWSenses.senses(of: def, entryLabels: [], idPrefix: "collegiate:record:2", source: "MW Collegiate",
                                     headword: "record", partOfSpeech: "n.", isPhrase: false)
        #expect(senses.map(\.text) == ["the state or fact of being recorded; as evidence; also: something on which such a record is kept"])
        #expect(senses.first?.example == "a record of the trip")
    }
}

/// A name's meaning in the sentence is the name in Chinese, not only what it is: "上海（中国城市）", never "中国的一座城市"
/// (GPT-5.6-Luna glossed the definition "city in China" word for word).
struct NameGlossPromptTests {
    @Test func bothSensePromptsAskForTheChineseName() {
        for prompt in [SenseSelection.system, SenseSelection.overrideSystem] {
            #expect(prompt.contains("geographical name") && prompt.contains("上海（中国城市）"))
        }
    }
}

@MainActor struct AuditLookupTests {
    @Test func localGlossesSurviveMissingKeyNetworkAndExplanationFailures() async throws {
        for error in [MWError.noKey, MWError.timeout] {
            let gate = Gate()
            let model = LookupModel()
            model.services = LookupServices(
                dictionary: { _ in await gate.wait(); throw error },
                transports: .fake(stream: { _ in
                    AsyncThrowingStream { $0.finish(throwing: MWError.timeout) }
                }),
                gather: { _, _ in ([], nil, [], nil, []) },
                engines: { [.codex] }, autoPlay: { false }
            )
            model.lookup("freedom")
            // A deterministic local entry isolates the UI fallback from installed dictionary bundles.
            let reference = ECDictEntry(word: "freedom", translations: ["n. 自由，自主"], tags: [],
                                        collinsStars: 0, oxford3000: false, lemma: nil)
            model.reference = reference
            #expect(model.showsLocalReference)
            await gate.open()
            #expect(await eventually { !model.translating && model.translationError != nil })
            #expect(model.reference == reference)
            #expect(model.localGlosses == ["n. 自由，自主"])
            #expect(model.showsLocalReference)
            #expect(model.historySnapshot().explanationTitle == "本地词典")
            if case .noKey = error { #expect(model.mwState == .skipped) }
            model.cancel()
        }
    }

    @Test func successfulExplanationReplacesLocalFallbackWithoutClearingReference() {
        let model = LookupModel()
        model.reference = ECDictEntry(word: "failure", translations: ["n. 失败"], tags: [],
                                     collinsStars: 0, oxford3000: false, lemma: nil)
        #expect(model.showsLocalReference)
        model.translation = "模型给出的常用释义"
        #expect(!model.showsLocalReference)
        model.translationError = "连接中断"
        #expect(model.showsLocalReference)
        #expect(model.reference != nil)
    }
}
