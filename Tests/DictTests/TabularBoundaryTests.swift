import Foundation
import Testing
@testable import Dict

struct TabularBoundaryTests {
    private let rows = [
        "English term\t中文术语\t语境释义",
        "recursive self improvement (RSI)\t递归自我改进\t每一代模型承担更多构建下一代模型的工作，并反复推动能力提升。",
        "singularity\t奇点\tAI 持续加速并可能引发根本性社会与技术转变的阶段。",
        "exponential growth\t指数增长\t能力或业务规模以不断复合放大的方式增长。",
        "understanding gap\t认知差距\t不同群体对 AI 实际能力及其意义的认识存在的时间差。",
        "deployment gap\t部署差距\tAI 实际落地应用滞后于能力和信息传播的差距。",
        "diffusion\t技术扩散\tAI 从实验室向企业及社会其他领域普及的过程。",
        "exponential company\t指数型公司\t在技术转变中定义或推动变化、实现指数级增长的公司。",
        "linear company\t线性型公司\t增长未达到指数级，却可能被赋予过高估值的公司。",
        "AI native\t...\t...",
    ]
    private let dictionary: Set<String> = ["international", "well-known"]

    @discardableResult
    private func check(_ text: String, selecting word: String, in source: String, sentence expected: String? = nil,
                       complete: Bool) throws -> SentenceContext {
        let ns = text as NSString
        let sourceRange = ns.range(of: source)
        #expect(sourceRange.location != NSNotFound)
        let local = (source as NSString).range(of: word)
        let selection = NSRange(location: sourceRange.location + local.location, length: local.length)
        var log: [String] = []
        let context = try #require(ContextCapture.sentence(in: text, around: selection, selected: word,
                                                         isWord: { dictionary.contains($0) }, log: &log), "\(log)")
        let expected = expected ?? source
        #expect(context.sentence == expected)
        #expect(context.selected == word)
        #expect(context.target == (expected as NSString).range(of: word))
        #expect(context.span == sourceRange)
        #expect(context.complete == complete)
        return context
    }

    @Test(arguments: ["。", "."])
    func glossaryRowsStaySeparate(terminal: String) throws {
        let rows = rows.map { $0.replacingOccurrences(of: "。", with: terminal) }
        let text = rows.joined(separator: "\n")
        for (index, word) in [(1, "recursive"), (2, "singularity"), (3, "exponential"),
                              (7, "exponential"), (8, "linear"), (9, "AI native")] {
            try check(text, selecting: word, in: rows[index], complete: true)
        }
    }

    @Test(arguments: ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}"])
    func punctuationlessRowsAndEmptyColumnsAreBoundaries(lineBreak: String) throws {
        let rows = ["alpha\t第一项", "beta\t第二项", "gamma\t第三项"]
        let text = rows.joined(separator: lineBreak)
        for (row, word) in zip(rows, ["alpha", "beta", "gamma"]) {
            try check(text, selecting: word, in: row, complete: false)
        }
        let empty = "a\t\tb\(lineBreak)c\t\td"
        try check(empty, selecting: "a", in: "a\t\tb", complete: false)
        try check(empty, selecting: "c", in: "c\t\td", complete: false)
    }

    @Test func aWrappedCellRemainsOneSentence() throws {
        let row = "exponential growth\t指数增长\t能力或业务规模以不断\n复合放大的方式增长。"
        try check(row, selecting: "exponential", in: row,
                  sentence: row.replacingOccurrences(of: "\n", with: " "), complete: true)
    }

    @Test func proseAboveTheFirstRowStaysApart() throws {
        let prose = "A glossary without punctuation"
        let row = "alpha\t第一项"
        let text = prose + "\n" + row
        try check(text, selecting: "glossary", in: prose, complete: false)
        try check(text, selecting: "alpha", in: row, complete: false)
    }

    @Test(arguments: ["-", "\u{00AD}", "\u{2010}"])
    func rowBreaksTakePrecedenceOverHyphenation(hyphen: String) throws {
        let first = "term\tinter\(hyphen)", second = "national\t国际"
        let text = first + "\n" + second
        #expect(ContextCapture.normalizedForSegmentation(text).0 == first + "\n\n" + second)
        try check(text, selecting: "term", in: first, complete: false)
        try check(text, selecting: "national", in: second, complete: false)
    }

    @Test func ordinaryProseKeepsItsWrappingAndQuotedSpeech() throws {
        for (text, word, expected, complete) in [
            ("one\n\ttwo", "two", "one two", false),
            ("This\tprose wraps\nonto another line.", "prose", "This\tprose wraps onto another line.", true),
            ("“Why?” she asked.", "asked", "“Why?” she asked.", true),
            ("inter-\nnational", "inter-\nnational", "international", false),
            ("well-\nknown", "well-\nknown", "well-known", false),
        ] {
            var log: [String] = []
            let context = try #require(ContextCapture.sentence(in: text, around: (text as NSString).range(of: word),
                                                             selected: word, isWord: { dictionary.contains($0) }, log: &log))
            #expect(context.sentence == expected)
            let selected = ContextCapture.normalizedForSegmentation(word, isWord: { dictionary.contains($0) }).0
            #expect(context.selected == selected)
            #expect(context.target == (expected as NSString).range(of: selected))
            #expect(context.span == NSRange(location: 0, length: text.utf16.count))
            #expect(context.complete == complete)
        }
    }

    @Test(arguments: [
        "a\tb", "a \t b", "a\t\tb", "\ta\tb", "😀\t🔹", "\t😀\tb",
        "prefix\r\na\tb", "a\tb\u{2028}suffix", "a\u{200B}\t\u{FE0F}b",
    ])
    func internalTabsIdentifyTabularText(text: String) {
        #expect(ContextCapture.containsTabularLine(text))
    }

    @Test(arguments: [
        "", "foo", "\tfoo", "foo\t", "\t\tfoo", "   \tfoo", "foo\t   ",
        "one\n\ttwo", "a\t\nb", "a\r\tb", "a\u{2028}\tb", "a\u{2029}\tb",
        "\u{200B}\tfoo", "foo\t\u{FE0F}", "a\t\r\nb", "\t😀", "😀\t",
    ])
    func indentationAndTrailingTabsAreNotColumns(text: String) {
        #expect(!ContextCapture.containsTabularLine(text))
    }

    @Test(arguments: [
        "🔹 alpha\t第一项。\r\n😀 beta\t第二项。",
        "alpha\t😀\r\nalpha\t🔹", "Header\n\talpha\t第一项", "a\tinter-\r\nb\t下一项",
        "one\n\ttwo", "a\t\tb\u{2029}c\t\td", "\ta\tb\r\n\tc\td",
    ])
    func normalizedMapsStayAlignedAndMonotonic(text: String) {
        let (normalized, map) = ContextCapture.normalizedForSegmentation(text)
        #expect(map.count == normalized.utf16.count + 1)
        #expect(zip(map, map.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(map.last == text.utf16.count)
    }

    @Test func duplicateWordsAtTheNextRowStartKeepTheirUTF16Offsets() throws {
        let first = "alpha\t😀 第一项。", second = "alpha\t🔹 第二项。"
        try check(first + "\r\n" + second, selecting: "alpha", in: second, complete: true)
        let marked = "🔹 alpha\t第一项。\r\n😀 beta\t第二项。"
        try check(marked, selecting: "alpha", in: "alpha\t第一项。", complete: true)
        try check(marked, selecting: "beta", in: "beta\t第二项。", complete: true)
    }

    private func candidate(_ text: String, selected: String) throws -> SentenceContext {
        try #require(SentenceContext.locating(selected, in: text))
    }

    @Test func aShortCellYieldsToTheRowWithoutLosingCompleteness() throws {
        var state = ContextCapture.WebCandidateState()
        let cell = try candidate("exponential growth", selected: "exponential")
        #expect(state.accept(cell) == nil)
        let row = try candidate(rows[3], selected: "exponential")
        let result = state.rowContext(row)
        #expect(result == row)
        #expect(result.complete)
        #expect(!ContextCapture.isWholeInPart(row.sentence))
    }

    @Test func aCompleteCellIsAcceptedBeforeReachingTheRow() throws {
        var state = ContextCapture.WebCandidateState()
        let cell = try candidate("Growth is exponential.", selected: "exponential")
        #expect(state.accept(cell) == cell)
        #expect(state.partial == nil)
    }

    @Test func theRowWinsOverALongerCrossRowPartial() throws {
        var state = ContextCapture.WebCandidateState()
        let crossRow = try candidate(rows.dropFirst().joined(separator: " "), selected: "exponential")
        #expect(state.accept(crossRow) == nil)
        let row = try candidate(rows[3], selected: "exponential")
        #expect(state.rowContext(row) == row)
    }

    @Test func anUnreadableRowStopsBeforeAnyGroupOrTable() throws {
        var state = ContextCapture.WebCandidateState()
        let cell = try candidate("exponential growth", selected: "exponential")
        #expect(state.accept(cell) == nil)
        var visited: [String] = []
        for role in ["AXStaticText", "AXRow", "AXGroup", "AXTable"] {
            visited.append(role)
            if ContextCapture.WebAncestorStep(role: role).stopsClimbing { break }
        }
        #expect(visited == ["AXStaticText", "AXRow"])
        #expect(state.partial == cell)
    }

    @Test func startingRowsAndTablesUseTheSameStructuralDecision() {
        #expect(ContextCapture.WebAncestorStep(role: "AXRow") == .row)
        for role in ["AXTable", "AXWebArea"] {
            #expect(ContextCapture.WebAncestorStep(role: role) == .stop)
        }
        for role in ["AXList", "AXOutline", "AXGroup", "AXStaticText"] {
            #expect(ContextCapture.WebAncestorStep(role: role) == .read)
            #expect(!ContextCapture.WebAncestorStep(role: role).stopsClimbing)
        }
    }

    @Test func hugeSpreadsheetRowsPreferAnExistingShorterPartial() throws {
        var state = ContextCapture.WebCandidateState()
        let cell = try candidate("alpha", selected: "alpha")
        #expect(state.accept(cell) == nil)
        let row = try candidate("alpha\t" + String(repeating: "😀", count: 500), selected: "alpha")
        #expect(row.sentence.count < 1000 && row.sentence.utf16.count > 1000)
        #expect(state.rowContext(row) == cell)
        #expect(ContextCapture.WebCandidateState().rowContext(row) == row)
        let limit = try candidate("alpha\t" + String(repeating: "x", count: 994), selected: "alpha")
        #expect(limit.sentence.utf16.count == 1000)
        #expect(state.rowContext(limit) == limit)
    }
}
