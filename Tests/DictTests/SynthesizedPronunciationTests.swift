import Foundation
import Testing
@testable import Dict

/// A form Merriam-Webster has no recording of (printed, kept) is said by a synthesized voice; a word said
/// differently by use alone (read's past tense) is said as the model heard it in the sentence.
@MainActor struct SynthesizedPronunciationTests {
    static func row(_ headword: String, _ pos: String, _ reading: String, _ audio: String?, entry: String, label: String = "") -> Pronunciation {
        Pronunciation(headword: headword, partOfSpeech: pos, transcription: reading, audioURL: audio.flatMap { URL(string: "https://x/\($0).mp3") },
                      entryIDs: ["collegiate:\(entry)"], usageLabel: label)
    }

    static func sense(_ headword: String, _ pos: String, id: String) -> Sense {
        Sense(id: id, source: "MW Learner's", headword: headword, partOfSpeech: pos, text: "a sense of \(headword)",
              example: nil, labels: [], isPhrase: false)
    }

    struct Heard {
        let played = Recorder(), spoken = Recorder()
    }

    func model(_ entry: MWEntry, senses: [Sense], answer: [String: Any], heard: Heard,
               readings: @escaping @MainActor (String) async -> [Pronunciation] = { _ in [] }) -> LookupModel {
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .found(entry) },
            transports: .fake(stream: { _ in chunks(["解释"]) }, structured: { _, _ in answer }),
            gather: { word, _ in (senses, nil, [], nil, [word]) },
            autoPlay: { true }, playWord: { heard.played.add($0.absoluteString) }, speakWord: { heard.spoken.add($0) },
            readings: readings)
        return model
    }

    // MARK: - read's past tense

    static let readJSON = #"""
    [
      {"meta":{"id":"read:1"},"hwi":{"hw":"read","prs":[{"mw":"ˈrēd","sound":{"audio":"read0001"}}]},"fl":"verb",
       "ins":[{"if":"read","prs":[{"mw":"ˈred","sound":{"audio":"read0002"}}]},{"if":"read*ing","prs":[{"mw":"ˈrē-diŋ","sound":{"audio":"read0003"}}]}]},
      {"meta":{"id":"read:2"},"hwi":{"hw":"read","prs":[{"mw":"ˈred","sound":{"audio":"read0004"}}]},"fl":"adjective"},
      {"meta":{"id":"read:3"},"hwi":{"hw":"read","prs":[{"mw":"ˈrēd","sound":{"audio":"read0005"}}]},"fl":"noun"}
    ]
    """#

    static func readEntry() throws -> MWEntry {
        guard case let .found(entry) = try MWAPI.parse(Data(readJSON.utf8), reference: .collegiate, query: "read") else {
            throw SelectionError.noEntry
        }
        return entry
    }

    enum SelectionError: Error { case noEntry }

    @Test func aVerbsPastSpelledAsItIsARowOfItsOwn() throws {
        let entry = try Self.readEntry()
        let past = try #require(entry.prons.first { $0.audioURL?.lastPathComponent == "read0002.mp3" })
        #expect(past.transcription == "ˈred" && PartOfSpeech.abbreviation(past.partOfSpeech) == "v." && past.usageLabel == "past tense")
        // Its -ing form is spelled otherwise: no row.
        #expect(!entry.prons.contains { $0.audioURL?.lastPathComponent == "read0003.mp3" })
        // The verb's sense doesn't tell the tenses apart, and nothing plays before it either.
        #expect(Pronunciation.inContext(entry.prons, sense: Self.sense("read", "v.", id: "collegiate:read:1#1")) == nil)
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "read", selectedPartOfSpeech: "v.") == nil)
    }

    @Test func aPastTenseRowIsKeptPastTheRowsCap() throws {
        let many = (1...6).map { #"{"mw":"ˈrēd\#($0)","sound":{"audio":"r\#($0)"}}"# }.joined(separator: ",")
        let json = #"[{"meta":{"id":"read:1"},"hwi":{"hw":"read","prs":["# + many + #"]},"fl":"verb","ins":[{"if":"read","prs":[{"mw":"ˈred","sound":{"audio":"read0002"}}]}]}]"#
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate, query: "read") else { throw SelectionError.noEntry }
        #expect(entry.prons.contains { $0.usageLabel == "past tense" })
    }

    @Test func learnersIPAAloneIsOfferedToo() {
        let present = Pronunciation(headword: "read", partOfSpeech: "verb", transcription: "", ipa: "ˈriːd", audioURL: nil, entryIDs: ["learners:read:1"])
        let past = Pronunciation(headword: "read", partOfSpeech: "verb", transcription: "", ipa: "ˈrɛd", audioURL: nil,
                                 entryIDs: ["learners:read:1"], usageLabel: "past tense")
        let offered = SenseSelection.readingChoices([present, past], selected: "read")
        #expect(offered.count == 2)
        let context = SentenceContext.locating("read", in: "I read it yesterday.")!
        let user = SenseSelection.request(context: context, candidates: [], readings: offered).user
        #expect(user.contains("ˈrɛd"))
    }

    @Test func theReadingsOfferedAreTheWordsOwnElseItsBases() throws {
        let entry = try Self.readEntry()
        #expect(SenseSelection.readingChoices(entry.prons, selected: "read").map(\.transcription) == ["ˈrēd", "ˈred", "ˈred", "ˈrēd"])
        let contract = [Self.row("contract", "noun", "ˈkän-ˌtrakt", "c1", entry: "contract:1"),
                        Self.row("contract", "verb", "kən-ˈtrakt", "c2", entry: "contract:2", label: "other senses usually")]
        #expect(SenseSelection.readingChoices(contract, selected: "contracts").count == 2)
        // Said one way: nothing to ask.
        #expect(SenseSelection.readingChoices([Self.row("print", "noun", "ˈprint", "p1", entry: "print:1"),
                                               Self.row("print", "verb", "ˈprint", "p1", entry: "print:2")], selected: "printed").isEmpty)
        #expect(SenseSelection.readingChoices(entry.prons, selected: "read the room").isEmpty)
        // The word's own rows, when it has them, not those of another word beside them.
        let inflated = [Self.row("inflated", "adjective", "in-ˈflā-təd", "i1", entry: "inflated:1"),
                        Self.row("inflate", "verb", "in-ˈflāt", "i2", entry: "inflate:1")]
        #expect(SenseSelection.readingChoices(inflated, selected: "inflated").isEmpty)
    }

    @Test func theRequestNumbersTheReadingsAndTheAnswerPicksOne() throws {
        let entry = try Self.readEntry()
        let offered = SenseSelection.readingChoices(entry.prons, selected: "read")
        let context = try #require(SentenceContext.locating("read", in: "I read it yesterday."))
        let user = SenseSelection.request(context: context, candidates: [], readings: offered).user
        let body = try #require(try JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any])
        let listed = try #require(body["readings"] as? [[String: Any]])
        #expect(listed.count == 4 && listed[1]["label"] as? String == "past tense" && listed[1]["n"] as? Int == 2)
        #expect((SenseSelection.schema["required"] as? [String])?.contains("reading") == true)
        func answer(_ reading: Any?) throws -> ContextResult {
            var object: [String: Any] = ["status": "no_fit", "chosen": 0, "meaning_zh": "读", "sentence_zh": "我昨天读了。"]
            object["reading"] = reading
            return try SenseSelection.result(from: object, candidates: [], readings: offered)
        }
        #expect(try answer(2).reading == offered[1])
        #expect(try answer(0).reading == nil)
        #expect(try answer(5).reading == nil)
        // An engine leaving it out still gives its sense.
        #expect(try answer(nil).reading == nil && answer(nil).status == .noFit)
    }

    @Test(arguments: [true, false])
    func thePastTenseIsPlayedAsTheModelHeardIt(matched: Bool) async throws {
        let entry = try Self.readEntry()
        let verb = Self.sense("read", "v.", id: "learners:read:1#1")
        let heard = Heard()
        let model = model(entry, senses: [verb],
                          answer: ["status": matched ? "matched" : "no_fit", "chosen": matched ? 1 : 0, "reading": 2,
                                   "meaning_zh": "阅读", "sentence_zh": "我昨天读了它。"],
                          heard: heard, readings: { _ in entry.prons })
        defer { model.cancel() }
        model.lookup("read", context: SentenceContext.locating("read", in: "I read it yesterday."))
        #expect(await eventually { heard.played.all.map { URL(string: $0)?.lastPathComponent } == ["read0002.mp3"] })
        #expect(model.contextPronunciation?.usageLabel == "past tense")
        #expect(heard.spoken.all.isEmpty)
    }

    @Test func theReadersPickKeepsTheTenseOnceItsMeaningArrives() async throws {
        let entry = try Self.readEntry()
        let verb = Self.sense("read", "v.", id: "learners:read:1#1"), study = Self.sense("read", "v.", id: "learners:read:1#2")
        let heard = Heard()
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .found(entry) },
            transports: .fake(structured: { schema, _ in
                if (schema["properties"] as? [String: Any])?["chosen"] == nil { return ["meaning_zh": "研读"] }
                return ["status": "matched", "chosen": 1, "reading": 2, "meaning_zh": "阅读", "sentence_zh": "我昨天读了它。"]
            }),
            gather: { _, _ in ([verb, study], nil, [], nil, ["read"]) },
            autoPlay: { true }, playWord: { heard.played.add($0.absoluteString) }, speakWord: { heard.spoken.add($0) },
            readings: { _ in entry.prons })
        defer { model.cancel() }
        model.lookup("read", context: SentenceContext.locating("read", in: "I read it yesterday."))
        #expect(await eventually { model.contextPronunciation?.usageLabel == "past tense" })
        model.choose(study)
        #expect(await eventually { model.overrideState == .idle })
        if case let .result(result) = model.contextState { #expect(result.meaningZh == "研读") }
        #expect(model.contextPronunciation?.usageLabel == "past tense")
    }

    @Test func withoutTheModelsReadingTheTenseFallsBackToSynthesis() async throws {
        let entry = try Self.readEntry()
        let heard = Heard()
        let model = model(entry, senses: [Self.sense("read", "v.", id: "learners:read:1#1")],
                          answer: ["status": "matched", "chosen": 1, "meaning_zh": "阅读", "sentence_zh": "我读它。"], heard: heard)
        defer { model.cancel() }
        model.lookup("read", context: SentenceContext.locating("read", in: "I read it every day."))
        #expect(await eventually { heard.spoken.all == ["read"] })
        #expect(model.mwState == .found && model.chosenSense != nil)
        #expect(heard.played.all.isEmpty && model.contextPronunciation == nil)
    }

    @Test func incompatibleRecordingFallsBackAfterContext() async {
        let entry = MWEntry(headword: "abreast", prons: [Self.row("abreast", "verb", "ə-ˈbrest", "wrong", entry: "abreast:1"),
                                                         Self.row("abreast", "adverb", "ˈā-brest", "other", entry: "abreast:2")], definitions: [])
        let phrase = Sense(id: "phrase#1", source: "MW", headword: "abreast of", partOfSpeech: "phrase", text: "aware of", example: nil, labels: [], isPhrase: true)
        let heard = Heard(), gate = Gate(), model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .found(entry) },
            transports: .fake(structured: { _, _ in await gate.wait(); return ["status": "matched", "chosen": 1, "meaning_zh": "了解", "sentence_zh": "了解最新动态"] }),
            gather: { _, _ in ([phrase], nil, [], nil, ["abreast"]) }, autoPlay: { true },
            playWord: { heard.played.add($0.absoluteString) }, speakWord: { heard.spoken.add($0) })
        defer { model.cancel() }
        model.lookup("abreast", context: SentenceContext.locating("abreast", in: "They work to keep abreast of new developments."))
        #expect(await eventually { model.mwState == .found })
        #expect(heard.played.all.isEmpty && heard.spoken.all.isEmpty)
        await gate.open()
        #expect(await eventually { heard.spoken.all == ["abreast"] })
        #expect(heard.played.all.isEmpty && model.contextPronunciation == nil && !model.synthesizedIsContextReading)
    }

    @Test(arguments: [true, false]) func abreastUsesTheUnambiguousRecordingDespiteTheWrongTag(dictionaryFirst: Bool) async {
        let row = Self.row("abreast", "adverb or adjective", "ə-ˈbrest", "abreast", entry: "abreast:1")
        let entry = MWEntry(headword: "abreast", prons: [row], definitions: [])
        let phrase = Sense(id: "phrase#1", source: "MW", headword: "abreast of", partOfSpeech: "phrase", text: "aware of", example: nil, labels: [], isPhrase: true)
        let heard = Heard(), dictionary = Gate(), selection = Gate(), model = LookupModel()
        model.services = LookupServices(dictionary: { _ in await dictionary.wait(); return .found(entry) },
            transports: .fake(structured: { _, _ in await selection.wait(); return ["status": "matched", "chosen": 1, "meaning_zh": "了解", "sentence_zh": "了解最新动态"] }),
            gather: { _, _ in ([phrase], nil, [], nil, ["abreast"]) }, autoPlay: { true },
            playWord: { heard.played.add($0.absoluteString) }, speakWord: { heard.spoken.add($0) })
        defer { model.cancel() }
        let sentence = "You try hard to be familiar with a broad range of technologies and environments, and you work to keep abreast of new developments."
        model.lookup("abreast", context: SentenceContext.locating("abreast", in: sentence))
        if dictionaryFirst { await dictionary.open(); #expect(await eventually { model.mwState == .found }) }
        else { await selection.open(); #expect(await eventually { model.chosenSense != nil }) }
        await dictionary.open(); await selection.open()
        #expect(await eventually { heard.played.all == [row.audioURL!.absoluteString] })
        #expect(heard.spoken.all.isEmpty && model.contextPronunciation?.id == row.id)
    }

    @Test func failedDictionarySynthesizesTheWord() async {
        let heard = Heard(), model = LookupModel()
        model.services = LookupServices(dictionary: { _ in throw URLError(.notConnectedToInternet) },
            transports: .fake(stream: { _ in chunks(["解释"]) }), gather: { _, _ in ([], nil, [], nil, []) },
            autoPlay: { true }, playWord: { heard.played.add($0.absoluteString) }, speakWord: { heard.spoken.add($0) })
        defer { model.cancel() }
        model.lookup("abreast")
        #expect(await eventually { heard.spoken.all == ["abreast"] })
        #expect(heard.played.all.isEmpty)
    }

    @Test func recordingFailureFallsBackOnceAndStaleCallbacksAreIgnored() async {
        let row = Self.row("abreast", "adverb", "ə-ˈbrest", "abreast", entry: "abreast:1")
        let entry = MWEntry(headword: "abreast", prons: [row], definitions: [])
        let heard = Heard(), model = model(entry, senses: [], answer: [:], heard: heard)
        var failed: (@MainActor () -> Void)?
        model.services.playWordWithFailure = { url, callback in heard.played.add(url.absoluteString); failed = callback }
        defer { model.cancel() }
        model.lookup("abreast")
        #expect(await eventually { failed != nil })
        let stale = failed
        failed?(); failed?()
        #expect(heard.spoken.all == ["abreast"])
        model.lookup("abreast")
        #expect(await eventually { heard.played.all.count == 2 })
        stale?()
        #expect(heard.spoken.all == ["abreast"])
        model.cancel()
        failed?()
        #expect(heard.spoken.all == ["abreast"])
    }

    // MARK: - Forms without a recording

    static let printEntry = MWEntry(headword: "print", prons: [row("print", "noun", "ˈprint", "print01", entry: "print:1"),
                                                         row("print", "verb", "ˈprint", "print01", entry: "print:2")], definitions: [])

    @Test func aFormSaidOneWayIsSynthesizedAtOnce() async throws {
        let heard = Heard()
        // The model never answers: the form needs no sense.
        let model = LookupModel()
        let gate = Gate()
        model.services = LookupServices(dictionary: { _ in .found(Self.printEntry) },
            transports: .fake(structured: { _, _ in await gate.wait(); return [:] }),
            gather: { _, _ in ([], nil, [], nil, ["printed"]) },
            autoPlay: { true }, playWord: { heard.played.add($0.absoluteString) }, speakWord: { heard.spoken.add($0) })
        defer { model.cancel() }
        model.lookup("printed", context: SentenceContext.locating("printed", in: "They printed more money."))
        #expect(await eventually { heard.spoken.all == ["printed"] })
        #expect(model.synthesizedWord == "printed" && model.synthesizedIsContextReading)
        #expect(heard.played.all.isEmpty)
        // Not marked as print's recording either.
        #expect(model.contextPronunciation == nil)
        await gate.open()
    }

    @Test func aFormSaidOneWayIsNotMarkedAsItsBasesRecordingOnceItsSenseIsKnown() async throws {
        let heard = Heard()
        let model = model(Self.printEntry, senses: [Self.sense("print", "v.", id: "learners:print:2#1")],
                          answer: ["status": "matched", "chosen": 1, "reading": 0, "meaning_zh": "印刷", "sentence_zh": "他们印了更多钱。"],
                          heard: heard)
        defer { model.cancel() }
        model.lookup("printed", context: SentenceContext.locating("printed", in: "They printed more money."))
        #expect(await eventually { model.chosenSense != nil && model.mwState == .found })
        #expect(model.contextPronunciation == nil && model.synthesizedIsContextReading)
        #expect(heard.spoken.all == ["printed"] && heard.played.all.isEmpty)
    }

    /// A word Merriam-Webster doesn't have at all (battle-hardened) is still said, in the synthesized voice.
    @Test func aWordMerriamWebsterLacksIsSynthesized() async throws {
        let heard = Heard()
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .notFound(suggestions: ["case-hardened"]) },
            transports: .fake(stream: { _ in chunks(["解释"]) }, structured: { _, _ in
                ["status": "no_fit", "chosen": 0, "reading": 0, "meaning_zh": "久经战斗磨炼的", "sentence_zh": "新一代人较少经历战斗磨炼。"]
            }),
            gather: { _, _ in ([], nil, [], nil, ["battle-hardened"]) },
            autoPlay: { true }, playWord: { heard.played.add($0.absoluteString) }, speakWord: { heard.spoken.add($0) })
        defer { model.cancel() }
        model.lookup("battle-hardened", context: SentenceContext.locating("battle-hardened", in: "The new generation is less battle-hardened, steeped in luxuries."))
        #expect(await eventually { heard.spoken.all == ["battle-hardened"] })
        #expect(model.synthesizedWord == "battle-hardened" && model.synthesizedIsContextReading)
        // Typed too.
        let typed = Heard()
        model.services.speakWord = { typed.spoken.add($0) }
        model.lookup("recieve")
        #expect(await eventually { typed.spoken.all == ["recieve"] })
    }

    @Test func aTypedFormIsSynthesizedToo() async {
        let heard = Heard()
        let model = model(Self.printEntry, senses: [], answer: [:], heard: heard)
        defer { model.cancel() }
        model.lookup("Printed")
        #expect(await eventually { heard.spoken.all == ["Printed"] })
        #expect(heard.played.all.isEmpty && !model.synthesizedIsContextReading)
    }

    @Test func aTypedFormOfAWordSaidSeveralWaysIsNotLeftToTheVoice() async {
        let entry = MWEntry(headword: "contract", prons: [Self.row("contract", "noun", "ˈkän-ˌtrakt", "c1", entry: "contract:1"),
                                                         Self.row("contract", "verb", "kən-ˈtrakt", "c2", entry: "contract:2")],
                            definitions: [])
        let heard = Heard()
        let model = model(entry, senses: [], answer: [:], heard: heard)
        defer { model.cancel() }
        model.lookup("contracts")
        #expect(await eventually { heard.played.all == ["https://x/c1.mp3"] })
        #expect(heard.spoken.all.isEmpty && model.synthesizedWord == "contracts")
    }

    @Test func aWordWithItsOwnRecordingIsNotSynthesized() async {
        let heard = Heard()
        let model = model(Self.printEntry, senses: [], answer: [:], heard: heard)
        defer { model.cancel() }
        model.lookup("print")
        #expect(await eventually { heard.played.all == ["https://x/print01.mp3"] })
        #expect(model.synthesizedWord == nil && heard.spoken.all.isEmpty)
    }

    @Test func aFormOfAWordSaidSeveralWaysPlaysTheBasesReadingForTheSentence() async throws {
        // contracts: contract's noun ˈkän-ˌtrakt, verb kən-ˈtrakt. A voice would guess the stress.
        let entry = MWEntry(headword: "contract", prons: [Self.row("contract", "noun", "ˈkän-ˌtrakt", "c1", entry: "contract:1"),
                                                         Self.row("contract", "verb", "kən-ˈtrakt", "c2", entry: "contract:2")],
                            definitions: [])
        let heard = Heard()
        let model = model(entry, senses: [Self.sense("contract", "v.", id: "learners:contract:2#1")],
                          answer: ["status": "matched", "chosen": 1, "reading": 0, "meaning_zh": "收缩", "sentence_zh": "经济迅速收缩。"],
                          heard: heard)
        defer { model.cancel() }
        model.lookup("contracts", context: SentenceContext.locating("contracts", in: "The economy contracts rapidly."))
        #expect(await eventually { heard.played.all == ["https://x/c2.mp3"] })
        #expect(model.synthesizedWord == "contracts" && !model.synthesizedIsContextReading)
        #expect(heard.spoken.all.isEmpty)
    }

}
