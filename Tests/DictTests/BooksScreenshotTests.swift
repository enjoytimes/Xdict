import AppKit
import Testing
@testable import Dict

/// Optional local replay of a reader-provided screenshot; the image is not included in the repository.
struct BooksScreenshotTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DICT_BOOKS_HEADING_IMAGE"] != nil))
    func headingIsNotPartOfTheBodySentence() throws {
        let path = try #require(ProcessInfo.processInfo.environment["DICT_BOOKS_HEADING_IMAGE"])
        let image = try #require(NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let band = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let lines = try ScreenText.recognise(image, band: band, isWord: { _ in false }).filter { $0.frame.maxX < band.width * 0.64 }
        let rowIndex = try #require(lines.firstIndex { $0.text.contains("Probably the most difficult") })
        let row = lines[rowIndex]
        let range = (row.text as NSString).range(of: "formal")
        let word = try #require(row.words.first { NSIntersectionRange($0.range, range).length > 0 })
        let hit = try #require(ScreenText.word(at: CGPoint(x: word.frame.midX, y: word.frame.midY), in: lines))
        let read = try #require(ScreenText.read(hit, in: lines, band: band, isWord: { _ in false }))
        print("BOOKS OCR: \(read.context?.sentence ?? "none")")
        #expect(read.word == "formal")
        #expect(read.context?.sentence.hasPrefix("Probably") == true)
        #expect(read.context?.sentence.contains("KNOW WHAT YOU WANT TO SAY") == false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DICT_BOOKS_FOOTNOTE_IMAGE"] != nil))
    func superscriptDoesNotBecomePartOfTheHoveredWord() throws {
        let path = try #require(ProcessInfo.processInfo.environment["DICT_BOOKS_FOOTNOTE_IMAGE"])
        let image = try #require(NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let band = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let lines = try ScreenText.recognise(image, band: band, isWord: { _ in false })
        let row = try #require(lines.first { $0.text.contains("annoying") && $0.frame.minY > band.height * 0.8 })
        let range = (row.text as NSString).range(of: "annoying")
        let word = try #require(row.words.first { NSIntersectionRange($0.range, range).length > 0 })
        let hit = try #require(ScreenText.word(at: CGPoint(x: word.frame.midX, y: word.frame.midY), in: lines))
        let read = try #require(ScreenText.read(hit, in: lines, band: band, isWord: { _ in false }))
        print("BOOKS FOOTNOTE: word=\(read.word), sentence=\(read.context?.sentence ?? "none")")
        #expect(read.word == "annoying")
        #expect(read.context?.selected == "annoying")
    }
}
