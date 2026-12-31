import AppKit
import Testing
@testable import Dict

/// Runs directly on the reported screenshot when DICT_COLUMN_IMAGE points to it. No browser or live capture.
struct ScreenshotColumnTests {
    private let expected = "The debt service requirements are reduced in some other way (e.g. forbearance) and/or"

    private func page() throws -> (lines: [RecognisedLine], band: CGRect) {
        let path = try #require(ProcessInfo.processInfo.environment["DICT_COLUMN_IMAGE"])
        let image = try #require(NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let band = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let recognised = try ScreenText.recognise(image, band: band, isWord: { _ in false })
        // Keep the source page, excluding the Dict panel on the screenshot's right.
        return (recognised.filter { $0.frame.maxX < band.width * 0.63 }, band)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DICT_COLUMN_IMAGE"] != nil))
    func screenshotHoverReadsOnlyTheMiddleColumn() throws {
        let (lines, band) = try page()
        let row = try #require(lines.first { $0.text.hasPrefix("forbearance") })
        let word = try #require(row.words.first)
        for height in [0.25, 0.5, 0.8] {
            let point = CGPoint(x: word.frame.midX, y: word.frame.minY + word.frame.height * height)
            let hit = try #require(ScreenText.word(at: point, in: lines, isWord: { _ in false }))
            let read = try #require(ScreenText.read(hit, in: lines, band: band, isWord: { _ in false }))
            #expect(read.word == "forbearance")
            #expect(read.context?.sentence == expected)
        }
        let copied = try #require(ScreenText.read(copied: "forbearance", near: CGPoint(x: word.frame.midX, y: word.frame.midY),
                                                  in: lines, band: band, isWord: { _ in false }))
        #expect(copied.context?.sentence == expected)
        print("SCREENSHOT hover + selection: \(copied.context?.sentence ?? "nil")")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DICT_COLUMN_IMAGE"] != nil))
    func screenshotGeometryLimitsChromeStyleJoinedText() throws {
        let (lines, _) = try page()
        var text = ""
        var boxes: [Int: CGRect] = [:]
        // AX reads each column in full, then the next. Feed that joined text and the screenshot's word boxes
        // through the same boundary function Chrome's text-marker adapter calls.
        for line in lines.sorted(by: { ($0.frame.minX < 600 ? 0 : 1, $0.frame.minY) < ($1.frame.minX < 600 ? 0 : 1, $1.frame.minY) }) {
            if !text.isEmpty { text += " " }
            let start = text.utf16.count
            for word in line.words { boxes[start + word.range.location] = word.frame }
            text += line.text
        }
        let selection = (text as NSString).range(of: "forbearance")
        let window = try #require(ScreenText.columnWindow(in: text, selection: selection, box: { boxes[$0.location] }))
        var log: [String] = []
        let context = try #require(ContextCapture.sentence(in: window.text, around: window.selection, selected: "forbearance",
                                                          isWord: { _ in false }, log: &log))
        #expect(context.sentence == expected)
        #expect(!context.sentence.contains("currency"))
        print("SCREENSHOT AX geometry: \(context.sentence)")
    }
}
