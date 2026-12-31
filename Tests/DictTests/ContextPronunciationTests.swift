import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Dict

struct ContextPronunciationTests {
    let noun = Pronunciation(headword: "record", partOfSpeech: "noun", transcription: "ˈre-kərd",
                             audioURL: URL(string: "https://example.com/noun.mp3"), entryIDs: ["collegiate:record:2"])
    let verb = Pronunciation(headword: "record", partOfSpeech: "transitive verb", transcription: "ri-ˈkȯrd",
                             audioURL: URL(string: "https://example.com/verb.mp3"), entryIDs: ["collegiate:record:1"])

    func sense(_ pos: String, id: String = "learners:record:1#1", phrase: Bool = false) -> Sense {
        Sense(id: id, source: "MW Learner's", headword: "record", partOfSpeech: pos, text: "a record",
              example: nil, labels: [], isPhrase: phrase)
    }

    @Test func theMatchedPartOfSpeechChoosesTheRecordingInEitherOrder() {
        for prons in [[noun, verb], [verb, noun]] {
            #expect(Pronunciation.inContext(prons, sense: sense("n."))?.id == noun.id)
            #expect(Pronunciation.inContext(prons, sense: sense("v."))?.id == verb.id)
        }
    }

    @Test func uncertainPhraseAndDerivedSensesDoNotClaimAPronunciation() {
        let prons = [noun, verb]
        #expect(Pronunciation.inContext(prons, sense: nil) == nil)
        #expect(Pronunciation.inContext(prons, sense: sense("adj.")) == nil)
        #expect(Pronunciation.inContext(prons, sense: sense("")) == nil)
        #expect(Pronunciation.inContext(prons, sense: sense("v.", phrase: true)) == nil)
        #expect(Pronunciation.inContext(prons, sense: sense("v."), derivedFrom: "record") == nil)
        let otherWord = Sense(id: "l:see#1", source: "MW", headword: "see", partOfSpeech: "v.", text: "to see",
                              example: nil, labels: [], isPhrase: false)
        #expect(Pronunciation.inContext(prons, sense: otherWord) == nil)
    }

    @Test func entryIdentitySeparatesSamePartOfSpeechHomographs() {
        let fish = Pronunciation(headword: "bass", partOfSpeech: "noun", transcription: "ˈbas", audioURL: nil,
                                 entryIDs: ["collegiate:bass:1"])
        let voice = Pronunciation(headword: "bass", partOfSpeech: "noun", transcription: "ˈbās", audioURL: nil,
                                  entryIDs: ["collegiate:bass:2"])
        func bass(_ id: String) -> Sense {
            Sense(id: id, source: "MW", headword: "bass", partOfSpeech: "n.", text: "bass", example: nil, labels: [], isPhrase: false)
        }
        #expect(Pronunciation.inContext([fish, voice], sense: bass("collegiate:bass:2#1"))?.id == voice.id)
        // Learner's homograph numbering need not agree with Collegiate's.
        #expect(Pronunciation.inContext([fish, voice], sense: bass("learners:bass:2#1")) == nil)
    }

    @Test func anUnlabeledSecondVerbReadingIsAVariantNotATense() {
        let present = Pronunciation(headword: "read", partOfSpeech: "verb", transcription: "ˈrēd", audioURL: nil,
                                    entryIDs: ["collegiate:read:1"])
        let past = Pronunciation(headword: "read", partOfSpeech: "verb", transcription: "ˈred", audioURL: nil,
                                 entryIDs: ["collegiate:read:1"])
        let sense = Sense(id: "collegiate:read:1#1", source: "MW", headword: "read", partOfSpeech: "v.", text: "to read",
                          example: nil, labels: [], isPhrase: false)
        #expect(Pronunciation.inContext([present, past], sense: sense)?.id == present.id)
    }

    @Test func earlyPlaybackRequiresAnUnambiguousReadingOfTheSelectedWord() throws {
        #expect(Pronunciation.beforeContext([noun, verb], selectedWord: "record") == nil)
        #expect(Pronunciation.beforeContext([noun], selectedWord: "record", selectedPartOfSpeech: "v.") == nil)
        #expect(Pronunciation.beforeContext([noun], selectedWord: "recording") == nil)
        #expect(Pronunciation.beforeContext([noun], selectedWord: "on the record") == nil)
        #expect(Pronunciation.beforeContext([noun], selectedWord: "Record.", selectedPartOfSpeech: "n.")?.id == noun.id)
        let defense = try DefensePronunciationFixture.entry()
        #expect(Pronunciation.beforeContext(defense.prons.reversed(), selectedWord: "defense") == nil)
        let nounAsVerb = Pronunciation(headword: "record", partOfSpeech: "verb", transcription: noun.transcription,
                                       audioURL: noun.audioURL)
        #expect(Pronunciation.beforeContext([noun, nounAsVerb], selectedWord: "record")?.audioURL == noun.audioURL)
        let motion = MotionPronunciationFixture.self
        #expect(Pronunciation.beforeContext([motion.name, motion.noun], selectedWord: "motion")?.id == motion.noun.id)

        let fish = Pronunciation(headword: "bass", partOfSpeech: "noun", transcription: "ˈbas", audioURL: nil,
                                 entryIDs: ["collegiate:bass:1"])
        let voice = Pronunciation(headword: "bass", partOfSpeech: "noun", transcription: "ˈbās", audioURL: nil,
                                  entryIDs: ["collegiate:bass:2"])
        #expect(Pronunciation.beforeContext([fish, voice], selectedWord: "bass") == nil)
        let present = Pronunciation(headword: "read", partOfSpeech: "verb", transcription: "ˈrēd", audioURL: nil,
                                    entryIDs: ["collegiate:read:1"])
        let past = Pronunciation(headword: "read", partOfSpeech: "verb", transcription: "ˈred", audioURL: nil,
                                 entryIDs: ["collegiate:read:1"], usageLabel: "past tense")
        #expect(Pronunciation.beforeContext([present, past], selectedWord: "read") == nil)
    }

    @Test func identicalRecordingsKeepAllEntryAssociationsAndPartsOfSpeech() throws {
        let json = #"""
        [
          {"meta":{"id":"record:1"},"hwi":{"hw":"re*cord","prs":[{"mw":"ri-ˈkȯrd","sound":{"audio":"record01"}}]},"fl":"verb"},
          {"meta":{"id":"record:2"},"hwi":{"hw":"rec*ord","prs":[{"mw":"ˈre-kərd","sound":{"audio":"record03"}}]},"fl":"noun"},
          {"meta":{"id":"record:3"},"hwi":{"hw":"rec*ord","prs":[{"mw":"ˈre-kərd","sound":{"audio":"record03"}}]},"fl":"noun"},
          {"meta":{"id":"record:4"},"hwi":{"hw":"rec*ord","prs":[{"mw":"ˈre-kərd","sound":{"audio":"record03"}}]},"fl":"adjective"}
        ]
        """#
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate) else {
            Issue.record("Missing entry"); return
        }
        #expect(entry.prons.count == 3)
        #expect(entry.prons[1].entryIDs == ["collegiate:record:2", "collegiate:record:3"])
        #expect(Pronunciation.inContext(entry.prons, sense: sense("n.", id: "collegiate:record:3#1"))?.id == entry.prons[1].id)
        #expect(Pronunciation.inContext(entry.prons, sense: sense("adj."))?.id == entry.prons[2].id)
    }
}

/// Opt-in visual check of the actual popup, with no dictionary/model requests or changes to saved settings.
@MainActor struct ContextPronunciationRenderTests {
    @Test(.enabled(if: ProcessInfo.processInfo.arguments.contains(where: { $0.contains("ContextPronunciationRenderTests") })))
    func renderSharedReminderSettingsWithClaudeCodeDisabled() async throws {
        let window = SettingsWindow.makeWindow(engines: [.codex, .local])
        window.appearance = NSAppearance(named: .aqua)
        defer { window.close() }
        let tabs = try #require(window.contentViewController as? NSTabViewController)
        tabs.selectedTabViewItemIndex = 1
        try await Task.sleep(nanoseconds: 500_000_000)
        window.layoutIfNeeded()
        let view = try #require(window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: "/private/tmp/dict-shared-reminder-settings.png"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.arguments.contains(where: { $0.contains("ContextPronunciationRenderTests") })))
    func renderNounAndVerbMarkers() async throws {
        let samples = ContextPronunciationTests()
        for (name, pos, sentence) in [("noun", "n.", "Keep a record of it."), ("verb", "v.", "Please record the meeting.")] {
            let model = LookupModel()
            model.query = "record"
            model.headword = "record"
            model.prons = [samples.noun, samples.verb]
            model.mwState = .found
            model.sentenceContext = SentenceContext.locating("record", in: sentence)
            model.contextState = .result(ContextResult(status: .matched, chosen: samples.sense(pos), meaningZh: "记录", sentenceZh: "记录下来。"))
            let content = LookupView(model: model).background(Color.white).environment(\.colorScheme, .light)
            let window = NSWindow(contentViewController: NSHostingController(rootView: content))
            window.appearance = NSAppearance(named: .aqua)
            window.setContentSize(NSSize(width: 408, height: 600))
            defer { window.close() }
            let view = try #require(window.contentView)
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 100_000_000)
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: "/private/tmp/dict-pronunciation-\(name).png"))
        }
    }
}

@MainActor struct ContextPronunciationPlaybackTests {
    let samples = ContextPronunciationTests()

    private func model(dictionaryGate: Gate, senseGate: Gate, chosen: Int, played: Recorder, spoken: Recorder = Recorder(), autoPlay: Bool = true) -> LookupModel {
        let model = LookupModel()
        let senses = [samples.sense("n."), samples.sense("v.", id: "learners:record:2#1")]
        model.services = LookupServices(dictionary: { [samples] _ in
            await dictionaryGate.wait()
            return .found(MWEntry(headword: "record", prons: [samples.verb, samples.noun], definitions: [], definitionSource: nil))
        }, transports: .fake(structured: { schema, _ in
            await senseGate.wait()
            if (schema["properties"] as? [String: Any])?["chosen"] == nil { return ["meaning_zh": "记录"] }
            return ["status": "matched", "chosen": chosen, "meaning_zh": "记录", "sentence_zh": "记录下来。"]
        }), gather: { _, _ in (senses, nil, [], nil, ["record"]) },
            autoPlay: { autoPlay }, playWord: { played.add($0.absoluteString) }, speakWord: { spoken.add($0) })
        return model
    }

    @Test(arguments: [true, false]) func playbackWaitsForBothDictionaryAndSense(dictionaryFirst: Bool) async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let model = model(dictionaryGate: dictionary, senseGate: selection, chosen: 1, played: played)
        defer { model.cancel() }
        model.lookup("record", context: try #require(SentenceContext.locating("record", in: "Keep a record of it.")))
        if dictionaryFirst {
            await dictionary.open()
            #expect(await eventually { model.mwState == .found })
        } else {
            await selection.open()
            #expect(await eventually { model.chosenSense != nil })
        }
        #expect(played.all.isEmpty)
        await dictionary.open(); await selection.open()
        #expect(await eventually { played.all.count == 1 })
        #expect(played.all == [samples.noun.audioURL!.absoluteString])
        #expect(model.contextPronunciation?.id == samples.noun.id)
        // An override moves the triangle immediately, without an unsolicited second playback.
        model.choose(samples.sense("v.", id: "learners:record:2#1"))
        #expect(model.contextPronunciation?.id == samples.verb.id)
        #expect(await eventually { model.overrideState == .idle })
        #expect(played.all.count == 1)
    }

    @Test func manualPlaybackIsNotInterruptedByTheLaterAutomaticChoice() async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let model = model(dictionaryGate: dictionary, senseGate: selection, chosen: 2, played: played)
        defer { model.cancel() }
        model.lookup("record", context: try #require(SentenceContext.locating("record", in: "Please record the meeting.")))
        await dictionary.open()
        #expect(await eventually { model.mwState == .found })
        model.play(samples.noun.audioURL!)
        await selection.open()
        #expect(await eventually { model.chosenSense != nil })
        #expect(model.contextPronunciation?.id == samples.verb.id)
        #expect(played.all == [samples.noun.audioURL!.absoluteString])
    }

    @Test func disabledAutomaticPlaybackStillShowsTheContextMarker() async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let model = model(dictionaryGate: dictionary, senseGate: selection, chosen: 2, played: played, autoPlay: false)
        defer { model.cancel() }
        await dictionary.open(); await selection.open()
        model.lookup("record", context: try #require(SentenceContext.locating("record", in: "Please record the meeting.")))
        #expect(await eventually { model.contextPronunciation != nil })
        #expect(model.contextPronunciation?.id == samples.verb.id)
        #expect(played.all.isEmpty)
    }

    @Test func anAmbiguousSenseSynthesizesWithoutPlayingAnArbitraryRecording() async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder(), spoken = Recorder()
        let model = model(dictionaryGate: dictionary, senseGate: selection, chosen: 1, played: played, spoken: spoken)
        defer { model.cancel() }
        model.services.transports = .fake(structured: { _, _ in
            ["status": "ambiguous", "chosen": 0, "meaning_zh": "记录", "sentence_zh": "记录。"]
        })
        await dictionary.open()
        model.lookup("record", context: try #require(SentenceContext.locating("record", in: "That is a record.")))
        #expect(await eventually {
            if case let .result(result) = model.contextState { return result.status == .ambiguous && model.mwState == .found }
            return false
        })
        #expect(await eventually { spoken.all == ["record"] })
        #expect(model.contextPronunciation == nil && !model.synthesizedIsContextReading)
        #expect(played.all.isEmpty)
    }

    @Test func theOnlyRecordingIsNotUsedForADifferentPartOfSpeech() async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let model = model(dictionaryGate: dictionary, senseGate: selection, chosen: 2, played: played)
        defer { model.cancel() }
        model.services.dictionary = { [samples] _ in
            .found(MWEntry(headword: "record", prons: [samples.noun], definitions: [], definitionSource: nil))
        }
        await selection.open()
        model.lookup("record", context: try #require(SentenceContext.locating("record", in: "Please record the meeting.")))
        #expect(await eventually { model.chosenSense != nil && model.mwState == .found })
        #expect(model.contextPronunciation == nil)
        #expect(played.all.isEmpty)
    }

    @Test func withoutContextAutomaticPlaybackKeepsTheFirstRecording() async {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let model = model(dictionaryGate: dictionary, senseGate: selection, chosen: 1, played: played)
        defer { model.cancel() }
        // General explanation uses a separate fake so no background request escapes the test.
        model.services.transports = .fake(stream: { _ in chunks(["记录"]) })
        await dictionary.open()
        model.lookup("record")
        #expect(await eventually { !played.all.isEmpty })
        #expect(played.all == [samples.verb.audioURL!.absoluteString])
        #expect(model.contextPronunciation == nil)
    }

    @Test func cancelledLookupNeverPlaysItsLateChoice() async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let model = model(dictionaryGate: dictionary, senseGate: selection, chosen: 1, played: played)
        model.lookup("record", context: try #require(SentenceContext.locating("record", in: "Keep a record of it.")))
        await dictionary.open()
        #expect(await eventually { model.mwState == .found })
        model.cancel()
        await selection.open()
        await settle()
        #expect(played.all.isEmpty)
    }

    @Test(arguments: [true, false]) func unambiguousAudioDoesNotWaitForTranslation(autoPlay: Bool) async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        var entry = try DefensePronunciationFixture.entry()
        entry.prons = [entry.prons[0]]
        let model = DefensePronunciationFixture.model(entry: entry, dictionaryGate: dictionary, senseGate: selection, played: played)
        model.services.autoPlay = { autoPlay }
        defer { model.cancel() }
        model.lookup("defense", context: try #require(SentenceContext.locating("defense", in: DefensePronunciationFixture.sentence)))
        await dictionary.open()
        #expect(await eventually { model.mwState == .found })
        #expect(model.contextState == .loading)
        #expect(model.contextPreview.isEmpty)
        #expect(played.all == (autoPlay ? [entry.prons[0].audioURL!.absoluteString] : []))
        await selection.open()
        #expect(await eventually { model.chosenSense != nil })
        #expect(played.all.count == (autoPlay ? 1 : 0))
    }

    @Test func cancelledUnambiguousLookupNeverPlaysItsLateDictionaryReply() async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        var entry = try DefensePronunciationFixture.entry()
        entry.prons = [entry.prons[0]]
        let model = DefensePronunciationFixture.model(entry: entry, dictionaryGate: dictionary, senseGate: selection, played: played)
        model.lookup("defense", context: try #require(SentenceContext.locating("defense", in: DefensePronunciationFixture.sentence)))
        model.cancel()
        await dictionary.open()
        await selection.open()
        await settle()
        #expect(played.all.isEmpty)
    }

    @Test func aSingleReadingStillPlaysWhenTranslationFailsBeforeTheDictionaryReturns() async throws {
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        var entry = try DefensePronunciationFixture.entry()
        entry.prons = [entry.prons[0]]
        let model = DefensePronunciationFixture.model(entry: entry, dictionaryGate: dictionary, senseGate: selection, played: played)
        model.services.transports = .fake()
        defer { model.cancel() }
        model.lookup("defense", context: SentenceContext.locating("defense", in: DefensePronunciationFixture.sentence))
        #expect(await eventually {
            if case .failed = model.contextState { return true }
            return false
        })
        await dictionary.open()
        #expect(await eventually { played.all.count == 1 })
        #expect(played.all == [entry.prons[0].audioURL!.absoluteString])
    }
}
