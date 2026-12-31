import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Dict

enum MotionPronunciationFixture {
    static let sentence = "This sets in motion a mirror-opposite cycle from what we saw in the upswing, in which weakening capital inflows and weakening asset prices cause deteriorating economic conditions, which in turn cause capital flows and asset prices to weaken further."
    static let phrase = Sense(id: "collegiate:set:1:dro0#1", source: "MW Collegiate", headword: "set in motion",
                              partOfSpeech: "phr. v.", text: "to give impulse to", example: nil, labels: [], isPhrase: true)
    static let noun = Pronunciation(headword: "motion", partOfSpeech: "noun", transcription: "ˈmō-shən",
                                   audioURL: URL(string: "https://example.com/motion.mp3"), entryIDs: ["collegiate:motion:1"])
    static let name = Pronunciation(headword: "Motion", partOfSpeech: "biographical name", transcription: "ˈmō-shən",
                                   audioURL: URL(string: "https://example.com/motion-name.mp3"), entryIDs: ["collegiate:Motion"])

    @MainActor static func model(entry: MWEntry, dictionary: Gate, selection: Gate, played: Recorder) -> LookupModel {
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in await dictionary.wait(); return .found(entry) },
            transports: .fake(structured: { _, _ in
                await selection.wait()
                return ["status": "matched", "chosen": 1, "meaning_zh": "使开始运转；启动；引发",
                        "sentence_zh": "这启动了一个与上行阶段相反的循环。"]
            }), gather: { _, _ in ([phrase], "n.", [], nil, ["motion"]) },
            autoPlay: { true }, playWord: { played.add($0.absoluteString) })
        return model
    }
}

struct PhrasePronunciationTests {
    @Test func thePhraseVerbDoesNotMakeItsNounComponentAVerb() {
        let f = MotionPronunciationFixture.self
        let selected = Pronunciation.inContext([f.name, f.noun], sense: f.phrase, selectedWord: "motion", selectedPartOfSpeech: "n.")
        #expect(selected?.id == f.noun.id)
        #expect(Pronunciation.inContext([f.name, f.noun], sense: f.phrase, selectedWord: "motion")?.id == f.noun.id)
        #expect(Pronunciation.inContext([f.name, f.noun], sense: f.phrase, selectedWord: "set in motion") == nil)
    }

    @Test func aPhraseComponentWithDifferentNounAndVerbReadingsUsesItsOwnPOS() {
        let samples = ContextPronunciationTests()
        let phrase = Sense(id: "learners:record:1:dro0#1", source: "MW Learner's", headword: "on the record", partOfSpeech: "idiom",
                           text: "for publication", example: nil, labels: [], isPhrase: true)
        #expect(Pronunciation.inContext([samples.verb, samples.noun], sense: phrase,
                                       selectedWord: "record", selectedPartOfSpeech: "n.")?.id == samples.noun.id)
        #expect(Pronunciation.inContext([samples.verb, samples.noun], sense: phrase, selectedWord: "record") == nil)
        #expect(Pronunciation.inContext([samples.verb, samples.noun], sense: phrase,
                                       selectedWord: "record", selectedPartOfSpeech: "adj.")?.id == samples.noun.id)
    }

    @Test(arguments: ["adverb", "adjective", "adverb or adjective", "adjective or adverb"])
    func aPhraseComponentAcceptsTheTaggersModifierPOS(label: String) {
        let phrase = Sense(id: "learners:abreast:1:dro0#1", source: "MW Learner's", headword: "keep abreast of",
                           partOfSpeech: "phr. v.", text: "to stay informed", example: nil, labels: [], isPhrase: true)
        let row = Pronunciation(headword: "abreast", partOfSpeech: label, transcription: "ə-ˈbrest",
                                audioURL: URL(string: "https://example.com/abreast.mp3"), entryIDs: ["collegiate:abreast:1"])
        for pos in ["adj.", "adv."] {
            #expect(Pronunciation.inContext([row], sense: phrase, selectedWord: "abreast", selectedPartOfSpeech: pos)?.id == row.id)
            #expect(Pronunciation.beforeContext([row], selectedWord: "abreast", selectedPartOfSpeech: pos)?.id == row.id)
        }
        for pos in ["n.", "v."] {
            #expect(Pronunciation.inContext([row], sense: phrase, selectedWord: "abreast", selectedPartOfSpeech: pos) == nil)
            #expect(Pronunciation.beforeContext([row], selectedWord: "abreast", selectedPartOfSpeech: pos) == nil)
        }
    }

    @Test func aWrongNounTagDoesNotTurnACombinedModifierIntoANoun() {
        let phrase = Sense(id: "learners:abreast:1:dro0#1", source: "MW Learner's", headword: "keep abreast of",
                           partOfSpeech: "phr. v.", text: "to stay informed", example: nil, labels: [], isPhrase: true)
        let row = Pronunciation(headword: "abreast", partOfSpeech: "adverb or adjective", transcription: "ə-ˈbrest",
                                audioURL: URL(string: "https://example.com/abreast.mp3"), entryIDs: ["collegiate:abreast:1"])
        // NLTagger currently calls abreast a noun in “They work to keep abreast of new developments.”
        // This is not evidence that arbitrary noun/modifier recordings are interchangeable.
        #expect(Pronunciation.inContext([row], sense: phrase, selectedWord: "abreast", selectedPartOfSpeech: "n.") == nil)
        #expect(Pronunciation.beforeContext([row], selectedWord: "abreast", selectedPartOfSpeech: "n.") == nil)
        #expect(Pronunciation.inContext([row], sense: phrase, selectedWord: "abreast")?.id == row.id)
    }

    @Test func compatibleModifiersDoNotResolveDifferentReadings() {
        let phrase = Sense(id: "learners:close:1:dro0#1", source: "MW Learner's", headword: "close by",
                           partOfSpeech: "idiom", text: "nearby", example: nil, labels: [], isPhrase: true)
        let rows = [
            Pronunciation(headword: "close", partOfSpeech: "adjective", transcription: "ˈklōs",
                          audioURL: nil, entryIDs: ["collegiate:close:1"]),
            Pronunciation(headword: "close", partOfSpeech: "adverb or adjective", transcription: "ˈklōz",
                          audioURL: nil, entryIDs: ["collegiate:close:2"]),
        ]
        for candidates in [rows, Array(rows.reversed())] {
            #expect(Pronunciation.inContext(candidates, sense: phrase, selectedWord: "close", selectedPartOfSpeech: "adj.") == nil)
            #expect(Pronunciation.beforeContext(candidates, selectedWord: "close", selectedPartOfSpeech: "adj.") == nil)
        }
        // A dictionary-selected word sense is authoritative, not a tagger estimate.
        let word = Sense(id: "learners:close:1#1", source: "MW Learner's", headword: "close",
                         partOfSpeech: "v.", text: "to shut", example: nil, labels: [], isPhrase: false)
        #expect(Pronunciation.inContext(rows, sense: word) == nil)
    }

    @Test func combinedModifierLabelsKeepBothCategories() {
        #expect(PartOfSpeech.abbreviation("adverb or adjective") == "adv. or adj.")
        #expect(PartOfSpeech.abbreviation("adjective or adverb") == "adv. or adj.")
        #expect(PartOfSpeech.abbreviation("adv. or adj.") == "adv. or adj.")
        #expect(PartOfSpeech.abbreviation("transitive verb") == "v.")
        #expect(PartOfSpeech.abbreviation("noun (1)") == "n.")
    }

    @Test(arguments: [true, false]) @MainActor
    func theReportedMotionPhraseShowsTheNounMarkerAndPlaysOnce(dictionaryFirst: Bool) async throws {
        let f = MotionPronunciationFixture.self
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let entry = MWEntry(headword: "motion", prons: [f.noun, f.name], definitions: [], definitionSource: nil)
        let model = f.model(entry: entry, dictionary: dictionary, selection: selection, played: played)
        defer { model.cancel() }
        model.lookup("motion", context: try #require(SentenceContext.locating("motion", in: f.sentence)))
        if dictionaryFirst {
            await dictionary.open()
            #expect(await eventually { model.mwState == .found })
        } else {
            await selection.open()
            #expect(await eventually { model.chosenSense != nil })
        }
        #expect(played.all == (dictionaryFirst ? [f.noun.audioURL!.absoluteString] : []))
        if dictionaryFirst { #expect(model.contextState == .loading) }
        await dictionary.open(); await selection.open()
        #expect(await eventually { played.all.count == 1 && model.chosenSense != nil })
        #expect(model.chosenSense?.isPhrase == true)
        #expect(model.contextPronunciation?.id == f.noun.id)
        #expect(played.all == [f.noun.audioURL!.absoluteString])
    }
}

/// Explicit opt-in, actual MW entry with a fixed phrase result; no AI inference or audible playback.
@MainActor struct MotionPronunciationLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.arguments.contains(where: { $0.contains("MotionPronunciationLiveTests") })))
    func realMotionEntryPlaysTheWordEvenWhenTheMatchedSenseIsAPhrase() async throws {
        guard case let .found(entry) = try await MerriamWebster.lookup("motion") else { Issue.record("Missing motion entry"); return }
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        await dictionary.open(); await selection.open()
        let f = MotionPronunciationFixture.self
        let model = f.model(entry: entry, dictionary: dictionary, selection: selection, played: played)
        defer { model.cancel() }
        model.lookup("motion", context: try #require(SentenceContext.locating("motion", in: f.sentence)))
        // The word can play before its sense is chosen: wait for both.
        #expect(await eventually { played.all.count == 1 && model.chosenSense != nil })
        let selected = try #require(model.contextPronunciation)
        #expect(PartOfSpeech.abbreviation(selected.partOfSpeech) == "n.")
        #expect(played.all == [selected.audioURL!.absoluteString])
        print("MOTION selected:", selected.partOfSpeech, selected.transcription, selected.audioURL?.lastPathComponent ?? "no audio")

        let content = LookupView(model: model).background(Color.white).environment(\.colorScheme, .light)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: 408, height: 730))
        defer { window.close() }
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: "/private/tmp/dict-motion-pronunciation.png"))
    }
}
