import AppKit
import Testing
@testable import Dict

/// The popup leaves the sentence it was read in in view: under it, else to its right, else to its left, else above.
struct SentencePlacementTests {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let mouse = CGPoint(x: 300, y: 720)

    func place(_ sentence: CGRect) -> PanelPlacement? {
        PanelPlacement.avoiding(sentence, width: 380, mouse: mouse, visible: visible)
    }

    @Test func underTheSentenceFirstEvenWithRoomBesideIt() {
        #expect(place(CGRect(x: 100, y: 700, width: 800, height: 40))
                == PanelPlacement(x: 312, anchor: .top(692), maxHeight: 600))
    }

    @Test func toItsRightWhenThePanelAtItsTallestWouldNotFitUnderIt() {
        // 384 points under it: enough for the word, not for the translation streaming in after it.
        #expect(place(CGRect(x: 100, y: 400, width: 500, height: 60))
                == PanelPlacement(x: 608, anchor: .top(608), maxHeight: 600))
        // Level with its first line when that leaves the room.
        #expect(place(CGRect(x: 100, y: 100, width: 500, height: 600))
                == PanelPlacement(x: 608, anchor: .top(700), maxHeight: 600))
    }

    @Test func toItsLeftWhenItRunsToTheRightEdge() {
        #expect(place(CGRect(x: 500, y: 100, width: 900, height: 60))
                == PanelPlacement(x: 112, anchor: .top(608), maxHeight: 600))
    }

    @Test func aboveItLast() {
        #expect(place(CGRect(x: 50, y: 100, width: 1340, height: 60))
                == PanelPlacement(x: 312, anchor: .bottom(168), maxHeight: 600))
    }

    @Test func theRoomiestPlaceWhenNoneHoldsThePanelAtItsTallest() {
        // 334 points under it, 474 above.
        #expect(place(CGRect(x: 50, y: 350, width: 1340, height: 60))
                == PanelPlacement(x: 312, anchor: .bottom(418), maxHeight: 474))
        // As much under it as above: under it, the first.
        #expect(place(CGRect(x: 50, y: 400, width: 1340, height: 100))
                == PanelPlacement(x: 312, anchor: .top(392), maxHeight: 384))
    }

    @Test func nowhereWhenItFillsTheScreen() {
        #expect(place(CGRect(x: 50, y: 50, width: 1340, height: 800)) == nil)
    }

    @Test func aScreenShorterThanThePanelIsAsMuchAsItGets() {
        let short = CGRect(x: 0, y: 0, width: 1440, height: 250)
        #expect(PanelPlacement.avoiding(CGRect(x: 100, y: 100, width: 300, height: 40), width: 380, mouse: mouse, visible: short)
                == PanelPlacement(x: 408, anchor: .top(242), maxHeight: 234))
    }

    @Test func aSentenceKnowsWhereItWasCutFrom() throws {
        var log: [String] = []
        let text = "First one. The sec-\nond line of it\nends here. Third."
        let at = (text as NSString).range(of: "line")
        let context = try #require(ContextCapture.sentence(in: text, around: at, selected: "line", isWord: { $0 == "second" }, log: &log))
        #expect(context.sentence == "The second line of it ends here.")
        let span = try #require(context.span)
        #expect((text as NSString).substring(with: span) == "The sec-\nond line of it\nends here.")
        // Where it is on screen doesn't make it another sentence.
        var placed = context
        placed.frame = CGRect(x: 1, y: 2, width: 3, height: 4)
        #expect(placed == context)
    }

    @Test func aSentenceReadFromTheScreenIsBoxedOverAllItsLines() throws {
        func line(_ text: String, x: CGFloat, y: CGFloat) -> RecognisedLine {
            let ns = text as NSString
            let words = try! NSRegularExpression(pattern: #"\S+"#).matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
                RecognisedWord(range: $0.range, frame: CGRect(x: x + CGFloat($0.range.location) * 7, y: y, width: CGFloat($0.range.length) * 7, height: 14))
            }
            return RecognisedLine(text: text, frame: CGRect(x: x, y: y, width: CGFloat(ns.length) * 7, height: 14), words: words)
        }
        let lines = [line("Before it. The word we", x: 100, y: 200), line("want sits in a sentence", x: 100, y: 218),
                     line("over three lines. After.", x: 100, y: 236)]
        let hit = (line: 1, range: ("want sits in a sentence" as NSString).range(of: "sits"))
        let read = try #require(ScreenText.read(hit, in: lines, band: CGRect(x: 0, y: 0, width: 900, height: 600), isWord: { _ in true }))
        #expect(read.context?.sentence == "The word we want sits in a sentence over three lines.")
        // From "The" on the first line to "lines." on the last.
        #expect(read.context?.frame == CGRect(x: 100 + 11 * 7, y: 200, width: 23 * 7 - 11 * 7, height: 236 + 14 - 200)
            .union(CGRect(x: 100, y: 218, width: 23 * 7, height: 14)))
    }
}
