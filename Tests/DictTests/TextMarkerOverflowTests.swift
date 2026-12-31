import Foundation
import Testing
@testable import Dict

struct TextMarkerOverflowTests {
    @Test func rejectsInvalidAXBaseIndices() {
        #expect(ContextCapture.validAXTextIndex(NSNotFound) == nil)
        #expect(ContextCapture.validAXTextIndex(-1) == nil)
        #expect(ContextCapture.validAXTextIndex(Int.min) == nil)
        #expect(ContextCapture.textMarkerIndexSpan(base: NSNotFound, range: NSRange(location: 0, length: 4)) == nil)
        #expect(ContextCapture.textMarkerIndexSpan(base: -1, range: NSRange(location: 0, length: 4)) == nil)
        #expect(ContextCapture.textMarkerIndexSpan(base: Int.min, range: NSRange(location: 0, length: 4)) == nil)
    }

    @Test func rejectsStartAndEndOverflow() {
        #expect(ContextCapture.textMarkerIndexSpan(base: Int.max - 2, range: NSRange(location: 3, length: 1)) == nil)
        #expect(ContextCapture.textMarkerIndexSpan(base: Int.max - 2, range: NSRange(location: 1, length: 2)) == nil)
        #expect(ContextCapture.textMarkerIndexSpan(base: Int.max - 2, range: NSRange(location: 1, length: 1)) == nil)
    }

    @Test func rejectsSentinelResultAndNegativeOffsets() {
        #expect(ContextCapture.checkedOffset(prefixLength: Int.max - 1, plus: 1) == nil)
        #expect(ContextCapture.checkedOffset(prefixLength: Int.max - 1, plus: 2) == nil)
        #expect(ContextCapture.checkedOffset(prefixLength: NSNotFound, plus: 0) == nil)
        #expect(ContextCapture.checkedOffset(prefixLength: 10, plus: -1) == nil)
        #expect(ContextCapture.checkedOffset(prefixLength: -5, plus: 2) == nil)
    }

    @Test func acceptsValidRangesAndBoundaries() {
        let normal = ContextCapture.textMarkerIndexSpan(base: 100, range: NSRange(location: 5, length: 3))
        #expect(normal?.start == 105 && normal?.end == 108)

        let boundary = ContextCapture.textMarkerIndexSpan(base: Int.max - 2, range: NSRange(location: 1, length: 0))
        #expect(boundary?.start == Int.max - 1 && boundary?.end == Int.max - 1)

        #expect(ContextCapture.textMarkerIndexSpan(base: 10, range: NSRange(location: -1, length: 2)) == nil)
        #expect(ContextCapture.textMarkerIndexSpan(base: 10, range: NSRange(location: 1, length: -2)) == nil)
        #expect(ContextCapture.checkedOffset(prefixLength: 12, plus: 5) == 17)
    }
}
