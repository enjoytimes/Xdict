import Foundation
import Testing
@testable import Dict

enum CapitalPronunciationFixture {
    static let sentence = "The central bank could offset this pull back in capital by printing money."
    static let sense = Sense(id: "learners:capital:2#1", source: "MW Learner's", headword: "capital", partOfSpeech: "n.",
                             text: "the money, property, etc., that a person or business owns", example: nil, labels: [], isPhrase: false)

    static func entry() throws -> MWEntry {
        // Trimmed from the real Collegiate response: the adjective prints a recorded reading and an unrecorded
        // variant; both noun entries print nothing.
        let json = #"""
        [
          {"meta":{"id":"capital:1"},"hwi":{"hw":"cap*i*tal","prs":[{"mw":"ˈka-pə-tᵊl","sound":{"audio":"capita01"}},{"mw":"ˈkap-tᵊl"}]},
           "fl":"adjective","shortdef":["of or conforming to the series A, B, C, etc. rather than a, b, c, etc."]},
          {"meta":{"id":"capital:2"},"hwi":{"hw":"capital"},"fl":"noun","shortdef":["a stock of accumulated goods"]},
          {"meta":{"id":"capital:3"},"hwi":{"hw":"capital"},"fl":"noun","shortdef":["the uppermost member of a column"]}
        ]
        """#
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate) else { throw MWError.invalidWord }
        return entry
    }
}

struct CapitalPronunciationTests {
    @Test func unlabeledVariantsOfOneEntryDoNotKeepItsReadingFromTheOtherPartsOfSpeech() throws {
        let entry = try CapitalPronunciationFixture.entry()
        let recorded = try #require(entry.prons.first)
        #expect(recorded.audioURL?.lastPathComponent == "capita01.mp3")
        let noun = try #require(entry.prons.first { $0.partOfSpeech == "noun" })
        #expect(noun.entryIDs == ["collegiate:capital:2", "collegiate:capital:3"])
        #expect(noun.audioURL == recorded.audioURL)
        #expect(Pronunciation.inContext(entry.prons, sense: CapitalPronunciationFixture.sense)?.audioURL == recorded.audioURL)
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "capital", selectedPartOfSpeech: "n.")?.audioURL == recorded.audioURL)
    }

    @Test func aLabeledOrPerEntryAlternativeStillWaitsForTheSense() {
        let main = Pronunciation(headword: "x", partOfSpeech: "noun", transcription: "A", audioURL: URL(string: "https://a"),
                                 entryIDs: ["collegiate:x:1"])
        let variant = Pronunciation(headword: "x", partOfSpeech: "noun", transcription: "B", audioURL: nil, entryIDs: ["collegiate:x:1"])
        #expect(Pronunciation.beforeContext([main, variant], selectedWord: "x")?.id == main.id)
        // Another way to say it ("also", "chiefly British") leaves the main reading the one to play; a reading tied
        // to a sense or a contrast waits.
        var labeled = variant
        labeled.usageLabel = "chiefly British"
        #expect(Pronunciation.beforeContext([main, labeled], selectedWord: "x")?.id == main.id)
        labeled.usageLabel = "for sense 2"
        #expect(Pronunciation.beforeContext([main, labeled], selectedWord: "x") == nil)
        labeled.usageLabel = "as antonym of offense often"
        #expect(Pronunciation.beforeContext([main, labeled], selectedWord: "x") == nil)
        // Every reading labeled: no main one.
        var other = main
        other.usageLabel = "chiefly US"
        #expect(Pronunciation.beforeContext([other, labeled], selectedWord: "x") == nil)
        let otherEntry = Pronunciation(headword: "x", partOfSpeech: "verb", transcription: "B", audioURL: nil, entryIDs: ["collegiate:x:2"])
        #expect(Pronunciation.beforeContext([main, variant, otherEntry], selectedWord: "x") == nil)
    }

    @Test(arguments: [true, false]) @MainActor
    func theNounPlaysOnceWhicheverResponseArrivesFirst(dictionaryFirst: Bool) async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let entry = try CapitalPronunciationFixture.entry()
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in await dictionary.wait(); return .found(entry) },
            transports: .fake(structured: { _, _ in
                await selection.wait()
                return ["status": "matched", "chosen": 1, "meaning_zh": "资本", "sentence_zh": "中央银行可以通过印钞来抵消资本的这种回撤。"]
            }), gather: { _, _ in ([CapitalPronunciationFixture.sense], "n.", [], nil, ["capital"]) },
            autoPlay: { true }, playWord: { played.add($0.absoluteString) })
        defer { model.cancel() }
        model.lookup("capital", context: SentenceContext.locating("capital", in: CapitalPronunciationFixture.sentence))
        if dictionaryFirst {
            await dictionary.open()
            #expect(await eventually { played.all.count == 1 })
        } else {
            await selection.open()
            #expect(await eventually { model.chosenSense != nil })
            #expect(played.all.isEmpty)
        }
        await dictionary.open()
        await selection.open()
        #expect(await eventually { model.mwState == .found && model.chosenSense != nil && played.all.count == 1 })
        #expect(model.contextPronunciation?.audioURL == entry.prons[0].audioURL)
        #expect(played.all == [entry.prons[0].audioURL!.absoluteString])
    }
}

struct OmittedPronunciationTests {
    static func parse(_ json: String) throws -> MWEntry {
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate) else { throw MWError.invalidWord }
        return entry
    }

    @Test func aHomographWithoutAPronunciationTakesThePrecedingOnesNotTheFollowing() throws {
        // Real rebel: the noun is ˈre-bəl like the adjective before it, not the verb's ri-ˈbel.
        let entry = try Self.parse(#"""
        [{"meta":{"id":"rebel:1"},"hwi":{"hw":"reb*el","prs":[{"mw":"ˈre-bəl","sound":{"audio":"rebel001"}}]},"fl":"adjective"},
         {"meta":{"id":"rebel:2"},"hwi":{"hw":"rebel"},"fl":"noun"},
         {"meta":{"id":"rebel:3"},"hwi":{"hw":"re*bel","prs":[{"mw":"ri-ˈbel","sound":{"audio":"rebel002"}}]},"fl":"verb"}]
        """#)
        let sense = Sense(id: "learners:rebel:1#1", source: "MW Learner's", headword: "rebel", partOfSpeech: "n.",
                          text: "a person who opposes a government", example: nil, labels: [], isPhrase: false)
        #expect(entry.prons.first { $0.partOfSpeech == "noun" }?.entryIDs == ["collegiate:rebel:2"])
        #expect(Pronunciation.inContext(entry.prons, sense: sense)?.audioURL?.lastPathComponent == "rebel001.mp3")
    }

    @Test func aLabeledVariantOfThePrecedingHomographDoesNotStopItsMainReadingBeingShared() throws {
        // Real pull: the noun omits its pronunciation; the verb's ˈpəl is only "also".
        let entry = try Self.parse(#"""
        [{"meta":{"id":"pull:1"},"hwi":{"hw":"pull","prs":[{"mw":"ˈpu̇l","sound":{"audio":"pull0001"}},
           {"l":"also","mw":"ˈpəl","sound":{"audio":"pull0002"}}]},"fl":"verb"},
         {"meta":{"id":"pull:2"},"hwi":{"hw":"pull"},"fl":"noun"}]
        """#)
        let sense = Sense(id: "learners:pull:2#1", source: "MW Learner's", headword: "pull", partOfSpeech: "n.",
                          text: "the act of pulling", example: nil, labels: [], isPhrase: false)
        #expect(Pronunciation.inContext(entry.prons, sense: sense)?.audioURL?.lastPathComponent == "pull0001.mp3")
    }

    @Test func aHomographWhoseAlternateDisagreesPassesNothingOn() throws {
        // x:2 prints its own reading B without a recording; x:3 is pronounced like x:2, not like x:1.
        guard case let .found(entry) = try MWAPI.parse(Data(#"""
        [{"meta":{"id":"x:1"},"hwi":{"hw":"x","prs":[{"ipa":"A","sound":{"audio":"x0000001"}}]},"fl":"noun"},
         {"meta":{"id":"x:2"},"hwi":{"hw":"x","altprs":[{"ipa":"B"}]},"fl":"noun"},
         {"meta":{"id":"x:3"},"hwi":{"hw":"x"},"fl":"adjective"}]
        """#.utf8), reference: .learners) else { Issue.record("Missing x"); return }
        #expect(!entry.prons.contains { $0.partOfSpeech == "adjective" })
    }

    @Test func theRowLimitDoesNotDropAnInheritedEntrysAssociation() throws {
        let verbs = (1...5).map { #"{"mw":"v\#($0)","sound":{"audio":"x000000\#($0)"}}"# }.joined(separator: ",")
        let entry = try Self.parse(#"""
        [{"meta":{"id":"x:1"},"hwi":{"hw":"x","prs":[\#(verbs)]},"fl":"verb"},
         {"meta":{"id":"x:2"},"hwi":{"hw":"x","prs":[{"mw":"n","sound":{"audio":"x0000009"}}]},"fl":"noun"},
         {"meta":{"id":"x:3"},"hwi":{"hw":"x"},"fl":"noun"}]
        """#)
        #expect(entry.prons.count == 6)
        #expect(entry.prons.last?.entryIDs == ["collegiate:x:2", "collegiate:x:3"])
    }

    @Test func aCapitalizedHomographDoesNotInheritTheLowercaseWordsReading() throws {
        let entry = try Self.parse(#"""
        [{"meta":{"id":"polish:1"},"hwi":{"hw":"pol*ish","prs":[{"mw":"ˈpä-lish","sound":{"audio":"polish01"}}]},"fl":"verb"},
         {"meta":{"id":"Polish:1"},"hwi":{"hw":"Pol*ish"},"fl":"adjective"}]
        """#)
        #expect(!entry.prons.contains { $0.partOfSpeech == "adjective" })
    }

    @Test func aVerbsUnlabeledStressVariantDoesNotHideItsMainReading() throws {
        // Real increase: MW lists past tenses as inflections, never as unlabeled readings of the verb.
        let entry = try Self.parse(#"""
        [{"meta":{"id":"increase:1"},"hwi":{"hw":"in*crease","prs":[{"mw":"in-ˈkrēs","sound":{"audio":"increa02"}},
           {"mw":"ˈin-ˌkrēs","sound":{"audio":"increa01"}}]},"fl":"verb"},
         {"meta":{"id":"increase:2"},"hwi":{"hw":"in*crease","prs":[{"mw":"ˈin-ˌkrēs","sound":{"audio":"increa01"}},
           {"mw":"in-ˈkrēs","sound":{"audio":"increa02"}}]},"fl":"noun"}]
        """#)
        let sense = Sense(id: "learners:increase:1#1", source: "MW Learner's", headword: "increase", partOfSpeech: "v.",
                          text: "to become larger", example: nil, labels: [], isPhrase: false)
        #expect(Pronunciation.inContext(entry.prons, sense: sense)?.audioURL?.lastPathComponent == "increa02.mp3")
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "increase") == nil)
    }
}

/// Explicit opt-in: real MW data, without AI inference or audible playback.
@MainActor struct CapitalPronunciationLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.arguments.contains(where: { $0.contains("CapitalPronunciationLiveTests") })))
    func theRealNounSharesTheAdjectivesRecording() async throws {
        guard case let .found(entry) = try await MerriamWebster.lookup("capital") else { Issue.record("Missing real capital"); return }
        let early = try #require(Pronunciation.beforeContext(entry.prons, selectedWord: "capital", selectedPartOfSpeech: "n."))
        let matched = try #require(Pronunciation.inContext(entry.prons, sense: CapitalPronunciationFixture.sense))
        #expect(early.audioURL?.lastPathComponent == "capita01.mp3")
        #expect(matched.partOfSpeech == "noun")
        #expect(matched.audioURL == early.audioURL)
        print("CAPITAL:", entry.prons.map { "\($0.partOfSpeech): \($0.transcription) /\($0.ipa ?? "")/ \($0.audioURL?.lastPathComponent ?? "-")" })
    }
}
