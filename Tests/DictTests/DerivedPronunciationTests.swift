import Foundation
import Testing
@testable import Dict

enum DerivedPronunciationFixture {
    static let sentence = "Use reserves judiciously to smooth the withdrawal of foreign capital while working to close imbalances."
    static let sense = Sense(id: "learners:judicious#1", source: "MW Learner's", headword: "judicious", partOfSpeech: "adj.",
                             text: "having or showing good judgment : wise", example: nil, labels: [], isPhrase: false)

    static func entry() throws -> MWEntry {
        // Trimmed from the real Collegiate response: judiciously is only a run-on, with no pronunciation of its own.
        let json = #"""
        [{"meta":{"id":"judicious"},"hwi":{"hw":"ju*di*cious","prs":[{"mw":"jü-ˈdi-shəs","sound":{"audio":"judici02"}}]},
          "fl":"adjective","uros":[{"ure":"ju*di*cious*ly","fl":"adverb"},{"ure":"ju*di*cious*ness","fl":"noun"}],
          "shortdef":["having, exercising, or characterized by sound judgment"]}]
        """#
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate, query: "judiciously") else {
            throw MWError.invalidWord
        }
        return entry
    }
}

struct DerivedPronunciationTests {
    @Test func aDerivedWordWithoutItsOwnReadingTakesItsBasesOnlyOne() throws {
        let entry = try DerivedPronunciationFixture.entry()
        #expect(entry.derivedWord == "judiciously")
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "judiciously", derivedFrom: "judicious")?.audioURL
                == entry.prons[0].audioURL)
        // The base's part of speech isn't the derived word's (an adverb from an adjective).
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "judiciously", selectedPartOfSpeech: "adv.",
                                            derivedFrom: "judicious") != nil)
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "judiciously") == nil)
    }

    @Test func aDerivedWordsOwnReadingPlaysDespiteAnUnrecordedPartialVariant() throws {
        // Real regularization: a run-on of regularize with its own recorded reading and an unrecorded "ˌrā-" variant
        // (a trailing partial; a leading one like "-ˈzā-shən" says as little).
        let json = #"""
        [{"meta":{"id":"regularize"},"hwi":{"hw":"reg*u*lar*ize","prs":[{"mw":"ˈre-gyə-lə-ˌrīz","sound":{"audio":"regula05"}}]},
          "fl":"verb","uros":[{"ure":"reg*u*lar*i*za*tion","fl":"noun",
            "prs":[{"mw":"ˌre-gyə-lə-rə-ˈzā-shən","sound":{"audio":"regula06"}},{"mw":"ˌrā-"},{"mw":"-ˈzā-shən"}]}],
          "shortdef":["to make regular"]}]
        """#
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate, query: "regularization") else {
            Issue.record("Missing regularize"); return
        }
        #expect(entry.prons.map(\.transcription) == ["ˌre-gyə-lə-rə-ˈzā-shən"])
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "regularization", derivedFrom: "regularize")?.audioURL?
            .lastPathComponent == "regula06.mp3")
    }

    @Test func aDerivedWordOfAHeteronymStillWaits() {
        let verb = Pronunciation(headword: "record", partOfSpeech: "verb", transcription: "ri-ˈkȯrd",
                                 audioURL: URL(string: "https://record01"), entryIDs: ["collegiate:record:1"])
        let noun = Pronunciation(headword: "record", partOfSpeech: "noun", transcription: "ˈre-kərd",
                                 audioURL: URL(string: "https://record03"), entryIDs: ["collegiate:record:2"])
        #expect(Pronunciation.beforeContext([verb, noun], selectedWord: "recordable", derivedFrom: "record") == nil)
    }

    @Test(arguments: [true, false]) @MainActor
    func theDerivedWordIsSynthesizedOnceWhicheverResponseArrivesFirst(dictionaryFirst: Bool) async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder(), spoken = Recorder()
        let entry = try DerivedPronunciationFixture.entry()
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in await dictionary.wait(); return .found(entry) },
            transports: .fake(structured: { _, _ in
                await selection.wait()
                return ["status": "matched", "chosen": 1, "meaning_zh": "明智地；审慎地", "sentence_zh": "要审慎地动用储备。"]
            }), gather: { _, _ in ([DerivedPronunciationFixture.sense], nil, [], "judicious", ["judiciously"]) },
            autoPlay: { true }, playWord: { played.add($0.absoluteString) }, speakWord: { spoken.add($0) })
        defer { model.cancel() }
        model.lookup("judiciously", context: SentenceContext.locating("judiciously", in: DerivedPronunciationFixture.sentence))
        if dictionaryFirst {
            await dictionary.open()
            #expect(await eventually { spoken.all.count == 1 })
        } else {
            await selection.open()
            #expect(await eventually { model.chosenSense != nil })
            #expect(spoken.all.isEmpty)
        }
        await dictionary.open()
        await selection.open()
        #expect(await eventually { model.mwState == .found && model.chosenSense != nil && spoken.all.count == 1 })
        // MW records judicious, not judiciously: the word itself, synthesized, rather than its base's recording.
        #expect(spoken.all == ["judiciously"] && played.all.isEmpty)
        #expect(model.contextPronunciation == nil && model.synthesizedIsContextReading)
    }
}
