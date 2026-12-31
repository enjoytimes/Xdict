import Foundation
import Testing
@testable import Dict

/// The same kind of mistake as the list marker that was only ● away from working: a closed list of characters where a
/// Unicode property says what a character is. Each case here is one such list, with the characters a page really has.
struct TextBoundaryClassTests {
    @Test(arguments: [
        "He said «Done.»", "He said „Done.“", "[Done.]", "Done.›", "他说「结束。」", "他说『结束。』", "（结束。）", "Fin.】", "Fin.❞", "Done։", "Done۔",
        "Done।", "Really‽", "Wow⁇", "Done。", "Is it so？", "List:", "Trailing…", "She asked “Why?”", "He left (really.)",
    ])
    func aSentenceEndingInAnyScriptsMarkOrClosingQuoteIsComplete(sentence: String) {
        #expect(ContextCapture.isComplete(sentence), "\(sentence)")
    }

    @Test(arguments: ["Ready;", "¿Ready", "¡Go", "He said «Done", "no end", "Hello,", "Hello —"])
    func ThingsThatDoNotEndASentenceDoNot(sentence: String) {
        #expect(!ContextCapture.isComplete(sentence), "\(sentence)")
    }

    @Test func aColonBeforeAClosingQuoteStillOpensAList() {
        #expect(!ContextCapture.isCompleteInPart("The ratio is 3:”"))
        #expect(!ContextCapture.isCompleteInPart("比例是「3："))
        #expect(ContextCapture.isCompleteInPart("The ratio is 3.”"))
    }

    @Test(arguments: [
        ("‹word›", "word"), ("「word」", "word"), ("『word』", "word"), ("〈word〉", "word"), ("《word》", "word"), ("【word】", "word"),
        ("（word）", "word"), ("«word»", "word"), ("„word“", "word"), ("‘word’", "word"), ("word。", "word"), ("word؟", "word"),
        ("word।", "word"), ("word،", "word"), ("“word,”", "word"), ("(a) or (b)", "(a) or (b)"), ("「a」or「b」", "「a」or「b」"),
    ])
    func aTermWrappedInAnyScriptsQuotesIsLookedUpBare(selected: String, term: String) {
        #expect(SelectedTerm.stripEdges(selected)?.core == term, "\(selected)")
    }

    @Test func linesBrokenInEveryWayJoinAHyphenatedWordTheSame() {
        let dictionary: (String) -> Bool = { ["international", "inter", "national", "portfolio", "well-known", "well", "known"].contains($0) }
        for join in ["-\n", "-\r\n", "-\r", "- \n", "-\u{2028}", "\u{2010}\n", "\u{AD}\n", "\u{AD}\u{2028}"] {
            let (text, _) = ContextCapture.normalizedForSegmentation("inter\(join)national agreement", isWord: dictionary)
            #expect(text == "international agreement", "\(join.debugDescription) → \(text.debugDescription)")
            #expect(SelectedTerm.canonical("inter\(join)national agreement", isWord: dictionary) == "international agreement", "\(join.debugDescription)")
        }
        let (kept, _) = ContextCapture.normalizedForSegmentation("a well-\nknown fact", isWord: dictionary)
        #expect(kept == "a well-known fact")
    }

    @Test func aSoftHyphenInsideAWordIsNotABreak() {
        #expect(SelectedTerm.canonical("port\u{AD}folio") == "portfolio")
        let (text, _) = ContextCapture.normalizedForSegmentation("a port\u{AD}folio grows")
        #expect(text.contains("folio"))
    }

    @Test func everyKindOfLineSeparatorWrapsAndEveryBlankOneSeparates() {
        for wrap in ["\n", "\r\n", "\r", "\u{2028}", " \n ", "\n\t"] {
            #expect(ContextCapture.normalizedForSegmentation("one\(wrap)two").0 == "one two", "\(wrap.debugDescription)")
        }
        for gap in ["\n\n", "\r\n\r\n", "\u{2029}", "\n \n", "\n\u{A0}\n", "\n\u{200B}\n"] {
            #expect(ContextCapture.normalizedForSegmentation("one\(gap)two").0 == "one\n\ntwo", "\(gap.debugDescription)")
        }
    }

    @Test func aKeywordIsOnlyCodeWhenItStandsAlone() {
        for prose in ["format the result.", "important notes follow.", "returning to the point", "classical music", "iffy weather", "letter of intent"] {
            #expect(!CodeProse.looksLikeCode(prose), "\(prose)")
        }
        for code in ["for x in items:", "if (a) {", "return value", "class Foo:", "let x = 1", "import os", "def run():"] {
            #expect(CodeProse.looksLikeCode(code), "\(code)")
        }
    }

    @Test func aPhraseWrittenWithOddSpacesOrHyphensIsTheSamePhrase() {
        #expect(PhraseFinder.slotPattern("take\u{00A0}into\u{00A0}account") == PhraseFinder.slotPattern("take into account"))
        #expect(PhraseFinder.slotPattern("well\u{2010}known thing") == PhraseFinder.slotPattern("well-known thing"))
        #expect(PhraseFinder.slotPattern("take\u{2009}care").count == 2)
    }

    @Test func aWordIsFoundOnlyWhereItStandsAlone() {
        let text = "café a\u{0301} count account counted" as NSString
        #expect(ContextCapture.wholeWordOccurrences(of: "a", in: text).isEmpty, "not the a of á written as a + accent")
        #expect(ContextCapture.wholeWordOccurrences(of: "count", in: text).count == 1)
        #expect(ContextCapture.wholeWordOccurrences(of: "caf", in: text).isEmpty)
        // A footnote mark after a word does not take it away.
        #expect(ContextCapture.wholeWordOccurrences(of: "word", in: "the word1 here" as NSString).count == 1)
    }

    @Test func aBulletGlyphIsOneThingEverywhere() {
        // The same function answers for OCR, for capture, for sentence cutting: a variation selector does not change it.
        for marker in ["•", "●", "■\u{FE0F}", "👉", "✅"] { #expect(ScreenText.isBullet(Character(marker)), "\(marker)") }
        for other in ["©", "®", "™", "°", "€", "a", "1", "→"] { #expect(!ScreenText.isBullet(Character(other)), "\(other)") }
        #expect(ListMarker.leadingMarkerLength("●\u{FE0F}\u{200B} Next") == "●\u{FE0F}\u{200B} ".utf16.count)
        #expect(ListMarker.leadingMarkerLength("12) Next") == 4)
        #expect(ListMarker.leadingMarkerLength("2024 was") == 0)
        #expect(ListMarker.leadingMarkerLength("-5 degrees") == 0)
    }
}
