import Foundation

/// The words of a shared or pasted sentence, for the reader to tap one and see what it means there: the iPhone's
/// way to the sentence a word was read in, which the Mac reads from the screen.
enum SentenceWords {
    struct Word: Equatable, Hashable {
        let text: String
        /// UTF-16 range in the text the words were read from.
        let range: NSRange
    }

    /// Letters in the Latin script, with inner apostrophes ("don't", "it’s"), hyphens ("well-known") and soft hyphens
    /// ("inter\u{00AD}national", one word as it reads; the lookup drops them).
    private static let pattern = try! NSRegularExpression(pattern: #"\p{Latin}(?:\x{AD}?[\p{Latin}\p{M}])*(?:['’][\p{Latin}\p{M}]+)*(?:-\p{Latin}(?:\x{AD}?[\p{Latin}\p{M}])*(?:['’][\p{Latin}\p{M}]+)*)*"#)

    static func words(in text: String) -> [Word] {
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            Word(text: ns.substring(with: $0.range), range: $0.range)
        }
    }

    /// The sentence around `word`, cut as the Mac cuts the sentence around a selection.
    static func context(for word: Word, in text: String) -> SentenceContext? {
        var log: [String] = []
        return ContextCapture.sentence(in: text, around: word.range, selected: word.text, log: &log)
    }

    /// A sentence (not a word or a short phrase) with English words in it.
    static func offersWords(_ text: String) -> Bool {
        Prompts.classify(text) == .sentence && !words(in: text).isEmpty
    }
}
