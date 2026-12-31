import Foundation
import Testing
@testable import Dict

struct CompoundPOSTests {
    private func row(_ pos: String, _ reading: String = "ə-ˈbrest", word: String = "abreast",
                     ipa: String? = nil, audio: String? = nil, entry: String = "1") -> Pronunciation {
        Pronunciation(headword: word, partOfSpeech: pos, transcription: reading, ipa: ipa,
                      audioURL: audio.flatMap(URL.init(string:)), entryIDs: ["collegiate:\(word):\(entry)"])
    }

    private func sense(_ pos: String, phrase: Bool = false) -> Sense {
        Sense(id: "learners:abreast:1#1", source: "MW Learner's", headword: phrase ? "keep abreast of" : "abreast",
              partOfSpeech: pos, text: "alongside", example: nil, labels: [], isPhrase: phrase)
    }

    @Test(arguments: ["adverb or adjective", "adjective or adverb", "adv. or adj.", "adj. or adv."])
    func compoundMatchesBothDirections(label: String) {
        #expect(PartOfSpeech.abbreviation(label) == "adv. or adj.")
        for single in ["adj.", "adv."] {
            #expect(PartOfSpeech.matches(label, single))
            #expect(PartOfSpeech.matches(single, label))
            let plain = row(single), compound = row(label)
            #expect(Pronunciation.inContext([plain], sense: sense(label))?.id == plain.id)
            #expect(Pronunciation.inContext([compound], sense: sense(single))?.id == compound.id)
        }
        #expect(!PartOfSpeech.matches(label, "n."))
        #expect(!PartOfSpeech.matches(label, "v."))
    }

    @Test func dictionaryMatchingDoesNotUseTaggerHeuristics() {
        for pair in [("adjective", "adv."), ("adverb", "adj."), ("noun", "adj."), ("geographical name", "n.")] {
            let p = row(pair.0)
            #expect(!PartOfSpeech.matches(pair.0, pair.1))
            #expect(Pronunciation.inContext([p], sense: sense(pair.1)) == nil)
            #expect(Pronunciation.beforeContext([p], selectedWord: "abreast", selectedPartOfSpeech: pair.1)?.id == p.id)
        }
    }

    @Test func compoundDoesNotSettleAmbiguousReadingsOrWordForms() {
        let rows = [row("adj.", "one"), row("adv.", "two", entry: "2")]
        for candidates in [rows, Array(rows.reversed())] {
            #expect(Pronunciation.inContext(candidates, sense: sense("adv. or adj.")) == nil)
            #expect(Pronunciation.beforeContext(candidates, selectedWord: "abreast", selectedPartOfSpeech: "adj.") == nil)
        }
        #expect(Pronunciation.inContext([row("adj.", word: "abreasts")], sense: sense("adv. or adj.")) == nil)
    }

    @MainActor private func merge(_ c: [Pronunciation], _ l: [Pronunciation]) throws -> [Pronunciation] {
        let result = try MerriamWebster.merge(
            collegiate: .success(.found(MWEntry(headword: "abreast", prons: c, definitions: []))),
            learners: .success(.found(MWEntry(headword: "abreast", prons: l, definitions: []))))
        guard case let .found(entry) = result else { Issue.record("Missing entry"); return [] }
        return entry.prons
    }

    @Test @MainActor func fallbackMergesEveryPOSAndBothCompoundDirections() throws {
        for pair in [("adj.", "adv. or adj."), ("adv. or adj.", "adv." )] {
            let rows = [row("noun", "noun"), row(pair.0)]
            let merged = try merge(rows, [row("noun", "", ipa: "nounIPA"), row(pair.1, "", ipa: "əˈbrɛst")])
            #expect(merged.map(\.ipa) == ["nounIPA", "əˈbrɛst"])
            #expect(merged.map(\.id) == rows.map(\.id))
            #expect(merged.map(\.transcription) == rows.map(\.transcription))
        }
    }

    @Test @MainActor func fallbackRejectsAmbiguityOnEitherSideAndInEitherOrder() throws {
        let distinct = [row("adj.", "one", ipa: "one"), row("adv.", "two", ipa: "two", entry: "2")]
        let compound = [row("adv. or adj.", "compound", ipa: "compound")]
        for order in [distinct, Array(distinct.reversed())] {
            #expect(try merge(order.map { row($0.partOfSpeech, $0.transcription) }, compound).allSatisfy { $0.ipa == nil })
            #expect(try merge([row("adv. or adj.")], order).allSatisfy { $0.ipa == nil })
            // A compound in either source must not bridge incompatible single-category readings.
            #expect(try merge([row("adj.")], compound + order).allSatisfy { $0.ipa == nil })
            #expect(try merge([row("adj.", "one"), row("adv.", "two", entry: "2")], compound).allSatisfy { $0.ipa == nil })
        }
    }

    @Test @MainActor func anAudioMatchInOnePOSDoesNotBlockFallbackInAnother() throws {
        let url = "https://example.com/noun.mp3"
        let merged = try merge([row("noun", "noun", audio: url), row("adj.")],
                               [row("noun", "", ipa: "nounIPA", audio: url), row("adv. or adj.", "", ipa: "modifierIPA")])
        #expect(merged.map(\.ipa) == ["nounIPA", "modifierIPA"])
    }

    @Test @MainActor func fallbackDoesNotConfuseTagsFormsOrMissingIPA() throws {
        for learner in [row("adv.", "", ipa: "wrong"), row("adj.", "", word: "abreasts", ipa: "wrong")] {
            #expect(try merge([row("adj.")], [learner]).first?.ipa == nil)
        }
        #expect(try merge([row("adj.")], [row("adj.", "", ipa: "one"), row("adj.", "")]).first?.ipa == nil)
    }

    @Test @MainActor func sharedAudioResolvesReadingsButNeverFormsOrConflictingIPA() throws {
        let url = "https://example.com/reading.mp3"
        let target = row("adj.", audio: url)
        #expect(try merge([target], [row("adv.", "", ipa: "exact", audio: url)]).first?.ipa == "exact")
        #expect(try merge([target], [row("adj.", "", word: "abreasts", ipa: "wrong", audio: url)]).first?.ipa == nil)
        let learners = [row("adj.", "", ipa: "one", audio: url), row("adj.", "", ipa: "two", audio: url)]
        for order in [learners, Array(learners.reversed())] {
            #expect(try merge([target], order).first?.ipa == nil)
        }
        #expect(try merge([row("adj.", ipa: "existing", audio: url)], learners).first?.ipa == "existing")
    }
}
