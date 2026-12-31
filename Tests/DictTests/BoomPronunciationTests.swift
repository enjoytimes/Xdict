import Foundation
import Testing
@testable import Dict

enum BoomPronunciationFixture {
    static let sentence = "As the cycle begins, strong fundamentals and debt growth set the country up for a boom that in turn attracts more capital."
    static let sense = Sense(id: "learners:boom:2#1", source: "MW Learner's", headword: "boom", partOfSpeech: "n.",
                             text: "a rapid increase in growth or economic success", example: nil, labels: [], isPhrase: false)

    static func entry() throws -> MWEntry {
        // Trimmed from the real Collegiate response: only the verb entry repeats the shared recording.
        let json = #"""
        [
          {"meta":{"id":"boom:1"},"hwi":{"hw":"boom","prs":[{"mw":"ˈbüm","sound":{"audio":"boom0001"}}]},
           "fl":"verb","shortdef":["to make a deep hollow sound"]},
          {"meta":{"id":"boom:2"},"hwi":{"hw":"boom"},"fl":"noun",
           "shortdef":["a rapid expansion or increase: such as"]},
          {"meta":{"id":"boom:3"},"hwi":{"hw":"boom"},"fl":"noun","shortdef":["a long spar used to extend the foot of a sail"]}
        ]
        """#
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate) else { throw MWError.invalidWord }
        return entry
    }
}

struct BoomPronunciationTests {
    @Test func aSingleReadingCanBeSharedByAnotherPartOfSpeech() throws {
        let entry = try BoomPronunciationFixture.entry()
        #expect(entry.prons.count == 2)
        #expect(entry.prons[0].partOfSpeech == "verb")
        #expect(entry.prons[1].partOfSpeech == "noun")
        #expect(entry.prons[1].entryIDs == ["collegiate:boom:2", "collegiate:boom:3"])
        #expect(Set(entry.prons.map(\.transcription)).count == 1)
        #expect(Pronunciation.inContext(entry.prons, sense: BoomPronunciationFixture.sense)?.audioURL == entry.prons[0].audioURL)
    }

    @Test(arguments: ["ˈbuːm", "different"])
    func anExplicitAlternateMustAgreeWithTheSharedReading(alternate: String) throws {
        let json = """
        [{"meta":{"id":"boom:1"},"hwi":{"hw":"boom","prs":[{"ipa":"ˈbuːm","sound":{"audio":"boom0001"}}]},"fl":"verb"},
         {"meta":{"id":"boom:2"},"hwi":{"hw":"boom","altprs":[{"ipa":"\(alternate)"}]},"fl":"noun"}]
        """
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .learners) else { Issue.record("Missing boom"); return }
        #expect(entry.prons.contains { $0.partOfSpeech == "noun" } == (alternate == "ˈbuːm"))
    }

    @Test func anEntryThatOmitsItsPronunciationTakesThePrecedingEntrysNotTheWholeWords() throws {
        let json = #"""
        [{"meta":{"id":"record:1"},"hwi":{"hw":"re*cord","prs":[{"mw":"ri-ˈkȯrd","sound":{"audio":"record01"}}]},"fl":"verb"},
         {"meta":{"id":"record:2"},"hwi":{"hw":"rec*ord","prs":[{"mw":"ˈre-kərd","sound":{"audio":"record03"}}]},"fl":"noun"},
         {"meta":{"id":"record:3"},"hwi":{"hw":"rec*ord"},"fl":"adjective"}]
        """#
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate) else { Issue.record("Missing record"); return }
        #expect(entry.prons.count == 3)
        #expect(entry.prons.first { $0.partOfSpeech == "adjective" }?.transcription == "ˈre-kərd")
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "record") == nil)
    }

    @Test(arguments: [true, false]) @MainActor
    func theReportedNounPlaysOnceWhicheverResponseArrivesFirst(dictionaryFirst: Bool) async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let entry = try BoomPronunciationFixture.entry()
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in await dictionary.wait(); return .found(entry) },
            transports: .fake(structured: { _, _ in
                await selection.wait()
                return ["status": "matched", "chosen": 1, "meaning_zh": "经济快速增长；繁荣", "sentence_zh": "随着周期开始，经济繁荣吸引更多资本。"]
            }), gather: { _, _ in ([BoomPronunciationFixture.sense], "n.", [], nil, ["boom"]) },
            autoPlay: { true }, playWord: { played.add($0.absoluteString) })
        defer { model.cancel() }
        model.lookup("boom", context: SentenceContext.locating("boom", in: BoomPronunciationFixture.sentence))
        if dictionaryFirst {
            await dictionary.open()
            #expect(await eventually { model.mwState == .found })
            #expect(model.contextState == .loading)
            #expect(played.all == [entry.prons[0].audioURL!.absoluteString])
        } else {
            await selection.open()
            #expect(await eventually { model.chosenSense != nil })
            #expect(played.all.isEmpty)
        }
        await dictionary.open()
        await selection.open()
        #expect(await eventually { model.mwState == .found && model.chosenSense != nil })
        #expect(model.contextPronunciation?.audioURL == entry.prons[0].audioURL)
        #expect(played.all == [entry.prons[0].audioURL!.absoluteString])
    }
}

/// Explicit opt-in: real MW data, without AI inference or audible playback.
@MainActor struct BoomPronunciationLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.arguments.contains(where: { $0.contains("BoomPronunciationLiveTests") })))
    func theRealNounSharesTheRecordingBeforeAndAfterSenseSelection() async throws {
        guard case let .found(entry) = try await MerriamWebster.lookup("boom") else { Issue.record("Missing real boom"); return }
        let early = try #require(Pronunciation.beforeContext(entry.prons, selectedWord: "boom", selectedPartOfSpeech: "n."))
        let matched = try #require(Pronunciation.inContext(entry.prons, sense: BoomPronunciationFixture.sense))
        #expect(early.audioURL?.lastPathComponent == "boom0001.mp3")
        #expect(matched.partOfSpeech == "noun")
        #expect(matched.audioURL == early.audioURL)
        print("BOOM:", entry.prons.map { "\($0.partOfSpeech): \($0.transcription) /\($0.ipa ?? "")/" })
    }
}
