import Foundation
import Testing
@testable import Dict

@MainActor struct AIPronunciationPOSTests {
    static let phrase = Sense(id: "phrase#1", source: "MW", headword: "on the record", partOfSpeech: "idiom",
                              text: "for publication", example: nil, labels: [], isPhrase: true)
    static let rows = [
        Pronunciation(headword: "record", partOfSpeech: "verb", transcription: "ri-ˈkȯrd",
                      audioURL: URL(string: "https://example.com/verb.mp3"), entryIDs: ["record:2"]),
        Pronunciation(headword: "record", partOfSpeech: "noun", transcription: "ˈre-kərd",
                      audioURL: URL(string: "https://example.com/noun.mp3"), entryIDs: ["record:1"]),
    ]
    static func answer(_ pos: Any?) -> [String: Any] {
        var object: [String: Any] = ["status": "matched", "chosen": 1, "reading": 0,
                                     "meaning_zh": "公开发表", "sentence_zh": "这是公开声明。"]
        object["selected_part_of_speech"] = pos
        return object
    }

    @Test func schemaAsksForTheComponentRatherThanThePhrasePOS() throws {
        #expect((SenseSelection.schema["required"] as? [String])?.contains("selected_part_of_speech") == true)
        #expect(SenseSelection.system.contains("motion"))
        let result = try SenseSelection.result(from: Self.answer("noun"), candidates: [Self.phrase])
        #expect(result.selectedPartOfSpeech == "n.")
        #expect(result.overridden(with: Self.phrase).selectedPartOfSpeech == "n.")
    }

    @Test func malformedPOSKeepsTheMeaningWithoutGuessing() throws {
        for value: Any? in [nil, "unknown", "banana", 1, true, ["noun"]] {
            let result = try SenseSelection.result(from: Self.answer(value), candidates: [Self.phrase])
            #expect(result.status == .matched)
            #expect(result.selectedPartOfSpeech == nil)
        }
        #expect(SenseSelection.selectedPOS(" Noun ") == "n.")
        #expect(SenseSelection.selectedPOS("adv.") == "adv.")
    }

    @Test func AIComponentPOSOutranksTheTaggerAndPhrase() async throws {
        let model = LookupModel(), played = Recorder(), spoken = Recorder()
        model.services = LookupServices(dictionary: { _ in .found(MWEntry(headword: "record", prons: Self.rows, definitions: [])) },
            transports: .fake(structured: { _, _ in Self.answer("noun") }),
            gather: { _, _ in ([Self.phrase], "v.", [], nil, ["record"]) },
            autoPlay: { true }, playWord: { played.add($0.lastPathComponent) }, speakWord: { spoken.add($0) })
        defer { model.cancel() }
        model.lookup("record", context: SentenceContext.locating("record", in: "This is on the record."))
        #expect(await eventually { played.all == ["noun.mp3"] })
        #expect(model.contextPronunciation?.partOfSpeech == "noun")
        #expect(spoken.all.isEmpty)
    }

    @Test func unknownComponentFallsBackWithoutClaimingContextReading() async throws {
        let model = LookupModel(), played = Recorder(), spoken = Recorder()
        model.services = LookupServices(dictionary: { _ in .found(MWEntry(headword: "record", prons: Self.rows, definitions: [])) },
            transports: .fake(structured: { _, _ in Self.answer("unknown") }),
            gather: { _, _ in ([Self.phrase], "n.", [], nil, ["record"]) },
            autoPlay: { true }, playWord: { played.add($0.lastPathComponent) }, speakWord: { spoken.add($0) })
        defer { model.cancel() }
        model.lookup("record", context: SentenceContext.locating("record", in: "This is on the record."))
        #expect(await eventually { spoken.all == ["record"] })
        #expect(played.all.isEmpty)
        #expect(model.contextPronunciation == nil)
        #expect(!model.synthesizedIsContextReading)
    }

    @Test func explicitIncompatibleAIComponentPOSDoesNotUseTheSoleRecording() async throws {
        let model = LookupModel(), played = Recorder(), spoken = Recorder()
        let gate = Gate()
        model.services = LookupServices(dictionary: { _ in
                await gate.wait()
                return .found(MWEntry(headword: "record", prons: [Self.rows[1]], definitions: []))
            }, transports: .fake(structured: { _, _ in Self.answer("verb") }),
            gather: { _, _ in ([Self.phrase], "n.", [], nil, ["record"]) },
            autoPlay: { true }, playWord: { played.add($0.lastPathComponent) }, speakWord: { spoken.add($0) })
        defer { model.cancel() }
        model.lookup("record", context: SentenceContext.locating("record", in: "This is on the record."))
        #expect(await eventually { model.chosenSense != nil })
        await gate.open()
        #expect(await eventually { spoken.all == ["record"] })
        #expect(played.all.isEmpty)
        #expect(model.contextPronunciation == nil)
        #expect(!model.synthesizedIsContextReading)
    }

    @Test func noFitAIAdjectiveDoesNotBorrowANounRecording() async {
        let model = LookupModel(), played = Recorder(), spoken = Recorder(), gate = Gate()
        model.services = LookupServices(dictionary: { _ in
                await gate.wait()
                return .found(MWEntry(headword: "record", prons: [Self.rows[1]], definitions: []))
            }, transports: .fake(structured: { _, _ in
                var answer = Self.answer("adjective")
                answer["status"] = "no_fit"
                answer["chosen"] = 0
                return answer
            }), gather: { _, _ in ([], "n.", [], nil, ["record"]) },
            autoPlay: { true }, playWord: { played.add($0.lastPathComponent) }, speakWord: { spoken.add($0) })
        defer { model.cancel() }
        model.lookup("record", context: SentenceContext.locating("record", in: "This is a record year."))
        #expect(await eventually { if case .result = model.contextState { return true }; return false })
        await gate.open()
        #expect(await eventually { spoken.all == ["record"] })
        #expect(played.all.isEmpty)
        #expect(!model.synthesizedIsContextReading)
    }

    @Test func conflictingAIWordSensePOSWaitsForReaderOverride() async {
        let model = LookupModel()
        model.prons = Self.rows
        model.mwState = .found
        model.sentenceContext = SentenceContext.locating("record", in: "This is on the record.")
        let noun = Sense(id: "record:1#1", source: "MW", headword: "record", partOfSpeech: "noun",
                         text: "an account", example: nil, labels: [], isPhrase: false)
        var result = ContextResult(status: .matched, chosen: noun, meaningZh: "记录", sentenceZh: "这是记录。")
        result.selectedPartOfSpeech = "v."
        model.contextState = .result(result)
        #expect(model.contextPronunciation == nil)
        model.contextState = .result(result.overridden(with: noun))
        #expect(model.contextPronunciation?.id == Self.rows[1].id)
        model.cancel()
    }

    @Test func manualBaseRecordingFailureSaysTheRowWordAndIgnoresStaleCallbacks() async throws {
        let model = LookupModel(), spoken = Recorder()
        var failed: (@MainActor () -> Void)?
        model.services = LookupServices(dictionary: { _ in .found(MWEntry(headword: "record", prons: Self.rows, definitions: [])) },
            transports: .fake(stream: { _ in chunks(["解释"]) }), gather: { _, _ in ([], nil, [], nil, []) },
            autoPlay: { false }, speakWord: { spoken.add($0) },
            playWordWithFailure: { _, callback in failed = callback })
        defer { model.cancel() }
        model.lookup("records")
        #expect(await eventually { model.mwState == .found })
        model.play(try #require(Self.rows[0].audioURL), word: "record")
        let stale = failed
        failed?(); failed?()
        #expect(spoken.all == ["record"])
        #expect(model.synthesizedWord == "records")
        model.cancel()
        stale?()
        #expect(spoken.all == ["record"])
    }
}
