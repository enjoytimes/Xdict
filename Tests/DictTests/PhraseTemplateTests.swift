import Foundation
import Testing
@testable import Dict

struct PhraseTemplateTests {
    private func tokens(_ sentence: String) -> [Token] { PhraseFinder.tokens(sentence) }
    private func target(_ word: String, in sentence: String, _ tokens: [Token]) -> Int {
        PhraseFinder.index(of: (sentence as NSString).range(of: word), in: tokens)!
    }

    @Test func aTemplateCoversOnlyItsOwnWords() {
        let sentence = "They took the extra cost into account before deciding."
        let t = tokens(sentence)
        let covered = PhraseFinder.coverage(of: "take something into account", tokens: t, target: target("account", in: sentence, t))
        #expect(covered.map { $0.map { t[$0].text } } == ["took", "into", "account"])
    }

    @Test func aTemplateTheSentenceDoesNotUseCoversNothing() {
        let sentence = "Check the bank account balance."
        let t = tokens(sentence)
        #expect(PhraseFinder.coverage(of: "take something into account", tokens: t, target: target("account", in: sentence, t)) == nil)
    }

    @Test func aTargetInsideTheSlotIsNotPartOfThePhrase() {
        let sentence = "They took the cost into account."
        let t = tokens(sentence)
        #expect(PhraseFinder.coverage(of: "take something into account", tokens: t, target: target("cost", in: sentence, t)) == nil)
    }

    @Test func aPossessiveSlotMatchesAnyPossessive() {
        let sentence = "She finally made up her mind."
        let t = tokens(sentence)
        #expect(PhraseFinder.coverage(of: "make up one's mind", tokens: t, target: target("mind", in: sentence, t))
            .map { $0.map { t[$0].text } } == ["made", "up", "mind"])
    }

    @Test(arguments: [
        ("take something into account", "take into account"), ("change someone's mind", "change one's mind"),
        ("break the ice", "break the ice"), ("on behalf of", "on behalf of"), ("look up", "look up"),
    ])
    func aTemplateIsFiledUnderItsFixedWords(template: String, spelling: String) {
        #expect(PhraseFinder.lookupSpelling(of: template) == spelling)
    }

    @Test(arguments: ["cut", "corners"])
    func modifiedVerbNounPhraseWorksFromEitherFixedWord(word: String) throws {
        let sentence = "They cut basic engineering corners to ship sooner."
        let t = tokens(sentence)
        let i = target(word, in: sentence, t)
        let found = PhraseFinder.candidates(in: t, target: i) { $0 == "cut corners" }
        #expect(found.map(\.phrase) == ["cut corners"])
        #expect(found.first?.tokens.map { t[$0].text } == ["cut", "corners"])
        #expect(PhraseFinder.coverage(of: "cut corners", tokens: t, target: i) == found.first?.tokens)
        let merged = ContextSenses.withTemplates(found, templates: ["cut corners"], tokens: t, target: i)
        #expect(merged == found)

        // Use the actual discovered candidate in the same numbered dictionary-sense selection path as the app.
        let phrase = try #require(found.first)
        let senses = [Sense(id: "cut-corners", source: "MW Learner's", headword: phrase.phrase, partOfSpeech: "v.",
                            text: "to save time or money by doing less than one should", example: nil, labels: [], isPhrase: true)]
        let context = try #require(SentenceContext.locating(word, in: sentence))
        let request = SenseSelection.request(context: context, candidates: senses)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(request.user.utf8)) as? [String: Any])
        #expect((json["candidates"] as? [[String: Any]])?.first?["headword"] as? String == "cut corners")
        let result = try SenseSelection.result(from: ["status": "matched", "chosen": 1,
            "meaning_zh": "偷工减料", "sentence_zh": "他们在基本工程上偷工减料以更快交付。"], candidates: senses)
        #expect(result.chosen?.headword == "cut corners")
    }

    @Test(arguments: ["cut", "corners"])
    func exactScreenshotSentenceFindsThePhrase(word: String) {
        let sentence = "We're not advocating panic: it is equally unprofessional to promise impossible time scales and to cut basic engineering corners to meet a deadline."
        let t = tokens(sentence), i = target(word, in: sentence, tokens(sentence))
        let found = PhraseFinder.candidates(in: t, target: i) { $0 == "cut corners" }
        #expect(found.map(\.phrase) == ["cut corners"])
        #expect(found.first?.tokens.map { t[$0].text } == ["cut", "corners"])
        #expect(PhraseFinder.matches("cut corners", tokens: t, target: i))
        #expect(ContextSenses.withTemplates([], templates: ["cut corners"], tokens: t, target: i) == found)
    }

    @Test(arguments: ["basic", "engineering"])
    func selectedModifierIsNotPartOfThePhrase(word: String) {
        let sentence = "They cut basic engineering corners to ship sooner."
        let t = tokens(sentence), i = target(word, in: sentence, tokens(sentence))
        #expect(PhraseFinder.candidates(in: t, target: i) { $0 == "cut corners" }.isEmpty)
        #expect(!PhraseFinder.matches("cut corners", tokens: t, target: i))
    }

    @Test(arguments: [
        "They cut costs and corners.", "They cut around corners.", "They cut basic, engineering corners.",
        "They cut basic. Engineering corners remain.", "They cut basic\nengineering corners.",
        "They cut basic engineering and manufacturing corners.",
        "They cut very many basic engineering corners.",
    ])
    func modifiedPhraseCannotSkipOtherSyntaxOrBoundaries(sentence: String) {
        let t = tokens(sentence), i = target("cut", in: sentence, tokens(sentence))
        #expect(PhraseFinder.candidates(in: t, target: i) { $0 == "cut corners" }.isEmpty)
        #expect(!PhraseFinder.matches("cut corners", tokens: t, target: i))
    }

    @Test func modifiedPhraseKeepsBaseFormsAndLeavesLiteralMeaningToSelection() throws {
        let sentence = "She cuts sharp paper corners with scissors."
        let t = PhraseFinder.tokens(sentence) { ["cuts": ["cut"]][$0] ?? [] }
        let i = target("corners", in: sentence, t)
        #expect(PhraseFinder.candidates(in: t, target: i) { $0 == "cut corners" }.map(\.phrase) == ["cut corners"])
        #expect(PhraseFinder.matches("cut corners", tokens: t, target: i))
        // Recognition is not a decision that the phrase sense applies to a literal occurrence.
        let result = try SenseSelection.result(from: ["status": "no_fit", "chosen": 0,
            "meaning_zh": "角", "sentence_zh": "她用剪刀裁剪纸角。"], candidates: [])
        #expect(result.status == .noFit && result.chosen == nil)
    }

    @Test func modifiedPhraseStillNeedsDictionaryConfirmation() {
        let sentence = "They cut basic engineering corners."
        let t = tokens(sentence), i = target("corners", in: sentence, tokens(sentence))
        #expect(PhraseFinder.candidates(in: t, target: i) { _ in false }.isEmpty)
    }

    @Test func templateCandidatesJoinTheListLongestFirstWithoutDuplicates() {
        let sentence = "They took the extra cost into account before deciding."
        let t = tokens(sentence)
        let i = target("account", in: sentence, t)
        let plain = [PhraseCandidate(phrase: "into account", tokens: [i - 1, i])]
        let merged = ContextSenses.withTemplates(plain, templates: ["take something into account", "take into account", "break the ice"],
                                                 tokens: t, target: i)
        #expect(merged.map(\.phrase) == ["take into account", "into account"])
        #expect(merged[0].tokens.count == 3)
        // Asked twice, a phrase is listed once.
        #expect(ContextSenses.withTemplates(merged, templates: ["take something into account"], tokens: t, target: i).count == 2)
    }
}
