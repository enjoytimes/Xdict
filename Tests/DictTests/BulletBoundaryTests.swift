import Foundation
import Testing
@testable import Dict

/// A list item's marker keeps one item from running into the next, whatever glyph the page draws it with. Chrome gave
/// "…may reduce adherence●CLAUDE.md loads into every session." for two bullets of a page that draws its markers as ●.
struct BulletBoundaryTests {
    private let items = "Target under 200 lines. Longer files still load in full but may reduce adherence%@CLAUDE.md loads into every session. "
        + "If something only matters for specific tasks, move it to a skill or a path-scoped rule so it loads only when needed%@List the commands you run most."

    private func context(marker: String, selecting word: String) throws -> SentenceContext {
        let text = String(format: items, marker, marker)
        var log: [String] = []
        let range = (text as NSString).range(of: word)
        return try #require(ContextCapture.sentence(in: text, around: range, selected: word, log: &log), "\(log)")
    }

    @Test(arguments: ["•", "●", "○", "■", "□", "◆", "◇", "▪", "▸", "▶", "➤"])
    func aMarkerGluedToTheLineBeforeEndsItsSentence(marker: String) throws {
        let c = try context(marker: marker, selecting: "adherence")
        #expect(c.sentence == "Longer files still load in full but may reduce adherence", "\(marker): \(c.sentence)")
        #expect(c.selected == "adherence")
        #expect(!c.complete, "an item with no full stop may be cut")
    }

    @Test(arguments: ["●", "○", "■", "➤"])
    func theNextItemStartsAfterItsMarker(marker: String) throws {
        let c = try context(marker: marker, selecting: "session")
        #expect(c.sentence == "CLAUDE.md loads into every session.", "\(marker): \(c.sentence)")
        let last = try context(marker: marker, selecting: "needed")
        #expect(last.sentence.hasPrefix("If something only matters") && last.sentence.hasSuffix("when needed"), "\(marker): \(last.sentence)")
    }

    @Test func aMarkerWithSpacesAroundItInProseSplitsNothing() throws {
        let text = "The legend uses a ● symbol for items that are on and a ○ symbol for items that are off."
        var log: [String] = []
        let range = (text as NSString).range(of: "legend")
        let c = try #require(ContextCapture.sentence(in: text, around: range, selected: "legend", log: &log))
        #expect(c.sentence == text)
    }

    @Test func aBlockStartingWithAMarkerRunsOnFromTheParagraphBefore() {
        for marker in ["•", "●", "○", "■", "➤"] {
            let outer = "Longer files may reduce adherence\(marker)CLAUDE.md loads into every session."
            let edges = ContextCapture.gluedEdges(of: "Longer files may reduce adherence", in: outer, at: 0)
            #expect(edges.end == 33, "\(marker) glued after the paragraph")
            #expect(ContextCapture.startsNewBlock(outer, at: 33), "\(marker) starts a block")
        }
    }

    @Test func aLineStartingWithAMarkerIsAListItem() {
        for marker in ["•", "●", "○", "■"] { #expect(ScreenText.startsWithBullet("\(marker) Income grows"), "\(marker)") }
        #expect(!ScreenText.startsWithBullet("Income grows"))
    }

    // MARK: found by grilling the first fix

    private func cut(_ text: String, _ word: String) -> String? {
        var log: [String] = []
        return ContextCapture.sentence(in: text, around: (text as NSString).range(of: word), selected: word, log: &log)?.sentence
    }

    @Test(arguments: ["✅", "☐", "☑", "👉", "🔹", "➜", "❯", "⬤", "◉", "▸"])
    func otherMarkerFamiliesAreRecognisedByTheirUnicodeProperties(marker: String) {
        #expect(cut("Reduce adherence\(marker)Next item.", "adherence") == "Reduce adherence", "\(marker)")
        #expect(cut("Reduce adherence\(marker)Next item.", "Next") == "Next item.", "\(marker)")
    }

    @Test func aMarkerWithItsTextAgainstItAfterASpaceStartsTheNextItem() {
        #expect(cut("Reduce adherence ●Next item.", "adherence") == "Reduce adherence")
        #expect(cut("Reduce adherence ●Next item.", "Next") == "Next item.")
    }

    @Test(arguments: [
        "The legend uses a ● symbol for items that are on.", "Press ■ to stop the recording and save it now.",
        "Sort by name ▲ or size ▼ in the table above.", "Sort by name▲ then choose size.", "The notation a●b denotes composition.",
        "He rated it ★★★★ out of five stars overall.", "Token ••• works as a mask here.", "Use ✔ for done and ✘ for failed items, please.",
        "Results: A → B → C are all valid steps in this flow.", "Reduce adherence ● next item is lower case.",
    ])
    func proseWithSymbolsInItIsNotCut(text: String) {
        #expect(cut(text, text.split(separator: " ").first(where: { $0.count > 4 }).map(String.init) ?? "the") == text)
    }

    @Test func aRunOfTheSameMarkerIsNotAnItemBoundary() {
        for text in ["Score●●●Great stuff here.", "Level ●●●Great stuff here.", "Wait•••Now it starts."] {
            #expect(cut(text, "stuff") == text || cut(text, "starts") == text, "\(text)")
        }
        #expect(ContextCapture.normalizedForSegmentation("Score●●Great").0 == "Score●●Great")
    }

    @Test func anItemThatStartsInLowerCaseStaysApartWhenTheMarkerIsAtALineStart() {
        // After a line break the marker is certain; the next item may begin in lower case.
        #expect(cut("First item\n● second item here.", "First") == "First item")
        #expect(cut("First item\n● second item here.", "second") == "second item here.")
    }

    @Test func aListItemIsAParagraphOfItsOwnSoALowerCaseNextItemIsNotMergedBack() {
        let (text, _) = ContextCapture.normalizedForSegmentation("Reduce adherence\n- second item here.\n1. third item.")
        #expect(text == "Reduce adherence\n\n- second item here.\n\n1. third item.")
    }

    @Test func aMarkerIsRemovedWholeIncludingWhatHidesBehindIt() {
        for (head, expected) in [("●\u{FE0F} Next item.", "Next item."), ("●\u{200B}Next item.", "Next item."), ("■Next item.", "Next item."),
                                 ("1. Next item.", "Next item."), ("- Next item.", "Next item."), ("12) Next item.", "Next item.")] {
            #expect(cut(head, "Next") == expected, "\(head.debugDescription)")
        }
        // A number or dash that is part of the sentence stays.
        #expect(cut("2024 was a good year.", "good") == "2024 was a good year.")
        #expect(cut("-5 degrees today.", "degrees") == "-5 degrees today.")
    }

    // MARK: offsets after a separator was put in

    @Test func aSelectionThatStartsAtAMarkerFindsItsOwnOccurrenceNotAnAmbiguousOne() {
        let text = "A●Word. B ●Word."
        var log: [String] = []
        let context = ContextCapture.sentence(in: text, around: NSRange(location: 1, length: 5), selected: "●Word", log: &log)
        #expect(context != nil, "\(log)")
        #expect(context?.selected == "●Word")
    }

    @Test func theSentenceSpanExcludesTheSeparator() throws {
        let text = "Longer files reduce adherence●CLAUDE.md loads every session."
        var log: [String] = []
        let range = (text as NSString).range(of: "session")
        let context = try #require(ContextCapture.sentence(in: text, around: range, selected: "session", log: &log))
        let span = try #require(context.span)
        #expect((text as NSString).substring(with: span) == "CLAUDE.md loads every session.")
        let emoji = "😀 Reduce adherence👉Next item here."
        let r2 = (emoji as NSString).range(of: "Next")
        let c2 = try #require(ContextCapture.sentence(in: emoji, around: r2, selected: "Next", log: &log))
        #expect(c2.sentence == "Next item here.")
        #expect((emoji as NSString).substring(with: try #require(c2.span)) == "Next item here.")
    }

    // MARK: glue at the capture layer

    @Test func aWeakSymbolAfterAParagraphIsNotABlockStart() {
        let outer = "Sort by name▲ then choose size."
        #expect(!ContextCapture.startsNewBlock(outer, at: 12))
        #expect(!ContextCapture.startsNewBlock("Reduce adherence● next.", at: 16), "a lower-case word after it: not an item")
        #expect(ContextCapture.startsNewBlock("Reduce adherence●Next.", at: 16))
        #expect(ContextCapture.startsNewBlock("Reduce adherence👉 Next.", at: 16), "an emoji outside the BMP, one character")
        #expect(!ContextCapture.startsNewBlock("Sort by name▲Then choose size.", at: 12), "a sort arrow, even with a capital after it")
    }

    // MARK: the same class in the OCR path

    @Test func aSymbolInsideAnOCRLineDoesNotCutIt() {
        #expect(!ScreenText.startsItemInside("■", next: "to"))
        #expect(!ScreenText.startsItemInside("●", next: "b"))
        #expect(!ScreenText.startsItemInside("▲", next: "Size"), "a sort arrow")
        #expect(ScreenText.startsItemInside("•", next: "Income"))
        #expect(ScreenText.startsItemInside("●CLAUDE.md", next: "loads"), "Vision glued the marker to the word")
        #expect(!ScreenText.startsItemInside("Income", next: "grows"))
    }
}
