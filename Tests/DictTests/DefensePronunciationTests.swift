import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Dict

enum DefensePronunciationFixture {
    static let sentence = "The top-reversal/currency-defense occurs when the bubble bursts—i.e., when the flows that caused the bubble and the high prices of the currency level, the high asset prices, and the high debt growth rates, finally become unsustainable."
    static let sense = Sense(id: "learners:defense:1#1", source: "MW Learner's", headword: "defense", partOfSpeech: "n.",
                             text: "the act of defending someone or something from attack", example: nil, labels: [], isPhrase: false)

    static func entry() throws -> MWEntry {
        // MW's headword pronunciations and l/l2 label shape; the second reading is usage-qualified.
        let json = #"""
        [{"meta":{"id":"defense:1"},"hwi":{"hw":"de*fense","prs":[
          {"mw":"di-ˈfen(t)s","sound":{"audio":"defens02"}},
          {"l":"as antonym of {it}offense{/it} often","mw":"ˈdē-ˌfen(t)s","sound":{"audio":"defens01"}}
        ]},"fl":"noun","shortdef":["the act of defending"]}]
        """#
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate) else { throw MWError.invalidWord }
        return entry
    }

    @MainActor static func model(entry: MWEntry, dictionaryGate: Gate, senseGate: Gate, played: Recorder) -> LookupModel {
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in await dictionaryGate.wait(); return .found(entry) },
            transports: .fake(structured: { _, _ in
                await senseGate.wait()
                return ["status": "matched", "chosen": 1, "meaning_zh": "防御；捍卫（指保卫货币免受冲击的行为）",
                        "sentence_zh": "当泡沫破裂，资产价格和债务增长率变得不可持续时，会出现货币保卫战。"]
            }), gather: { _, _ in ([sense], "n.", [], nil, ["defense"]) },
            autoPlay: { true }, playWord: { played.add($0.absoluteString) })
        return model
    }
}

struct DefensePronunciationTests {
    @Test func identicalReadingsStillPreferTheUnqualifiedDefault() throws {
        let entry = try DefensePronunciationFixture.entry()
        let plain = entry.prons[0]
        var labelled = plain
        labelled.usageLabel = "chiefly British"
        let selected = Pronunciation.inContext([labelled, plain], sense: DefensePronunciationFixture.sense)
        #expect(selected?.usageLabel.isEmpty == true)
        #expect(selected?.audioURL == plain.audioURL)
    }

    @Test func nounVariantsChooseTheUnqualifiedRecording() throws {
        let entry = try DefensePronunciationFixture.entry()
        #expect(entry.prons.count == 2)
        #expect(entry.prons[1].usageLabel == "as antonym of offense often")
        for prons in [entry.prons, entry.prons.reversed().map { $0 }] {
            let selected = Pronunciation.inContext(prons, sense: DefensePronunciationFixture.sense)
            #expect(selected?.id == entry.prons[0].id)
            #expect(selected?.audioURL?.lastPathComponent == "defens02.mp3")
        }
    }

    @Test func ordinaryUnlabelledNounVariantsKeepDictionaryOrder() throws {
        var prons = try DefensePronunciationFixture.entry().prons
        prons[1].usageLabel = ""
        #expect(Pronunciation.inContext(prons, sense: DefensePronunciationFixture.sense)?.id == prons[0].id)
        prons[0].usageLabel = "chiefly British"
        prons[1].usageLabel = "chiefly US"
        #expect(Pronunciation.inContext(prons, sense: DefensePronunciationFixture.sense) == nil)
    }

    @Test func tenseQualifiedAlternatesAreNotTreatedAsInterchangeable() {
        let present = Pronunciation(headword: "read", partOfSpeech: "verb", transcription: "ˈrēd", audioURL: nil,
                                    entryIDs: ["collegiate:read:1"])
        let past = Pronunciation(headword: "read", partOfSpeech: "verb", transcription: "ˈred", audioURL: nil,
                                 entryIDs: ["collegiate:read:1"], usageLabel: "past tense")
        let sense = Sense(id: "collegiate:read:1#1", source: "MW", headword: "read", partOfSpeech: "v.", text: "to read",
                          example: nil, labels: [], isPhrase: false)
        #expect(Pronunciation.inContext([present, past], sense: sense) == nil)
    }

    @Test(arguments: [true, false]) @MainActor
    func theReportedSentenceGetsOneMarkerAndOneAutomaticPlayback(dictionaryFirst: Bool) async throws {
        let entry = try DefensePronunciationFixture.entry()
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        let model = DefensePronunciationFixture.model(entry: entry, dictionaryGate: dictionary, senseGate: selection, played: played)
        defer { model.cancel() }
        let context = try #require(SentenceContext.locating("defense", in: DefensePronunciationFixture.sentence))
        model.lookup("defense", context: context)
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
        #expect(model.contextPronunciation?.id == entry.prons[0].id)
        #expect(model.prons.filter { $0.id == model.contextPronunciation?.id }.count == 1)
        #expect(played.all == [entry.prons[0].audioURL!.absoluteString])
    }
}

/// Explicit opt-in: two real dictionary requests, no AI inference and no recording played aloud.
@MainActor struct DefensePronunciationLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.arguments.contains(where: { $0.contains("DefensePronunciationLiveTests") })))
    func realDictionaryDataMarksAndSelectsTheExpectedRecording() async throws {
        let key = try #require(KeyStore.get(.mwCollegiate))
        let collegiate = try await MWAPI.lookup("defense", reference: .collegiate, key: key)
        let learners: MWResult?
        if let key = KeyStore.get(.mwLearners) { learners = try await MWAPI.lookup("defense", reference: .learners, key: key) }
        else { learners = nil }
        let merged = try MerriamWebster.merge(collegiate: .success(collegiate), learners: learners.map { .success($0) })
        guard case let .found(entry) = merged else { Issue.record("Missing real defense entry"); return }
        let selected = try #require(Pronunciation.inContext(entry.prons, sense: DefensePronunciationFixture.sense))
        print("DEFENSE dictionary pronunciations:", entry.prons.map { "\($0.transcription) [\($0.usageLabel)]" })
        print("DEFENSE selected:", selected.transcription, selected.audioURL?.lastPathComponent ?? "no audio")
        #expect(selected.audioURL?.lastPathComponent == "defens02.mp3")
        let dictionary = Gate(), selection = Gate(), played = Recorder()
        await dictionary.open(); await selection.open()
        let model = DefensePronunciationFixture.model(entry: entry, dictionaryGate: dictionary, senseGate: selection, played: played)
        defer { model.cancel() }
        model.lookup("defense", context: try #require(SentenceContext.locating("defense", in: DefensePronunciationFixture.sentence)))
        #expect(await eventually { played.all.count == 1 })
        #expect(model.contextPronunciation?.id == selected.id)
        #expect(played.all == [selected.audioURL!.absoluteString])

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
        try png.write(to: URL(fileURLWithPath: "/private/tmp/dict-defense-pronunciation.png"))
    }
}
