import CoreGraphics
import Foundation
import NaturalLanguage

/// Reading the selection and its sentence out of other apps (the Mac's Accessibility and screen text, in
/// Capture.swift). The sentence cutting is shared with the iPhone, which gets its text from the share sheet.
enum ContextCapture {
    // MARK: - Sentence extraction

    /// Whether a part cut from a page starts as a sentence does: its first letter isn't lowercase. Chrome stops a
    /// range at an inline element at its start too ("one has to look at …", the bold half of "To anticipate a debt
    /// crisis well, one has to look at …").
    /// A part cut from a page that is a whole sentence: it ends as one (`isCompleteInPart`) and starts as one.
    static func isWholeInPart(_ sentence: String) -> Bool {
        isCompleteInPart(sentence) && startsLikeSentence(sentence)
    }

    static func startsLikeSentence(_ text: String) -> Bool {
        guard let first = text.first(where: { $0.isLetter || $0.isNumber }) else { return false }
        return !first.isLowercase
    }

    /// `isComplete` for a part cut from a larger text, where a colon alone doesn't show the sentence is whole: a web
    /// range (Chrome can stop one at an inline element right after a colon, "The ratio is 3:" before an italic "1.")
    /// or one line of a PDF paragraph ("…the following:" with the sentence going on below).
    static func isCompleteInPart(_ sentence: String) -> Bool {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        // Past a closing quote: "The ratio is 3:”" ends in a colon too.
        let mark = trimmed.reversed().first { !isClosingMark($0) }
        return isComplete(trimmed) && mark != ":" && mark != "："
    }

    /// Where an ancestor's text runs the paragraph's text into a neighbour: the paragraph's start or end in it, where
    /// a letter or digit sits right against it. Chrome gives some ancestors' text with their blocks run together
    /// ("…DEBT CYCLEThe stylized…:1Early Cycle"); punctuation against an end is the sentence going on past an inline
    /// element ("…difficult" | "."), not a block run on.
    struct GluedEdges: Equatable {
        var start: Int?
        var end: Int?
    }

    /// - Parameter location: where `inner` starts in `outer` (from the selection's offset in each). When it doesn't
    ///   hold `inner` there, or isn't known, every occurrence is looked at and the first glued one counts: the first
    ///   one found may be a spaced copy of the same text.
    /// Whether what follows a paragraph in an ancestor's text (at `index`, UTF-16) starts another block: a capital,
    /// a bullet, or a number starting an item ("1Early Cycle"). Lowercase, or a number going on ("3:" | "1.", "3:15"),
    /// is the same sentence past an inline element that stopped the paragraph's range.
    static func startsNewBlock(_ text: String, at index: Int) -> Bool {
        let ns = text as NSString
        guard index >= 0, index < ns.length, let first = ns.substring(with: ns.rangeOfComposedCharacterSequence(at: index)).first else { return false }
        if first.isUppercase { return true }
        // A marker starts a block only with an item after it ("…adherence▲ then choose size." is a sort arrow, not a bullet).
        if first.unicodeScalars.first.map(ListMarker.isStrongGlyph) == true {
            let markerEnd = ns.rangeOfComposedCharacterSequence(at: index).upperBound
            let after = ns.substring(from: min(ns.length, markerEnd)).unicodeScalars.drop { ListMarker.isSpace($0) }
            return ListMarker.opensItem(after.first)
        }
        guard first.isNumber else { return false }
        var i = index
        while i < ns.length, Unicode.Scalar(ns.character(at: i)).map({ Character($0).isNumber }) == true { i += 1 }
        return i < ns.length && Unicode.Scalar(ns.character(at: i)).map({ Character($0).isUppercase }) == true
    }

    /// - Parameter selection: the selection's place in `outer`, when known: of the copies of `inner`, the one
    ///   holding it is the paragraph, glued or not.
    static func gluedEdges(of inner: String, in outer: String, at location: Int?, selection: Int? = nil) -> GluedEdges {
        let outer = outer as NSString
        let leading = inner.prefix { $0.isWhitespace }.utf16.count
        let core = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        let length = (core as NSString).length
        guard length > 0 else { return GluedEdges() }
        // A letter, a digit, or a list bullet ("…fed by the banks• Growth…": list items run together).
        func isGlue(_ i: Int) -> Bool {
            guard i >= 0, i < outer.length else { return false }
            let range = outer.rangeOfComposedCharacterSequence(at: i)
            guard let scalar = outer.substring(with: range).unicodeScalars.first else { return false }
            return CharacterSet.alphanumerics.contains(scalar) || ListMarker.isStrongGlyph(scalar)
        }
        func edges(_ found: NSRange) -> GluedEdges {
            GluedEdges(start: isGlue(found.location - 1) ? found.location : nil, end: isGlue(NSMaxRange(found)) ? NSMaxRange(found) : nil)
        }
        if let location {
            let start = location + leading
            if start >= 0, start + length <= outer.length, outer.substring(with: NSRange(location: start, length: length)) == core {
                return edges(NSRange(location: start, length: length))
            }
        }
        var copies: [NSRange] = []
        var search = NSRange(location: 0, length: outer.length)
        while case let found = outer.range(of: core, range: search), found.location != NSNotFound {
            copies.append(found)
            search = NSRange(location: NSMaxRange(found), length: outer.length - NSMaxRange(found))
        }
        if let selection, let holding = copies.first(where: { $0.location <= selection && selection < NSMaxRange($0) }) { return edges(holding) }
        return copies.lazy.map(edges).first { $0 != GluedEdges() } ?? GluedEdges()
    }

    /// `text` with a paragraph break at `position` (UTF-16), and the selection's offset moved past it if it was after.
    static func settingApart(_ text: String, at position: Int, selection: Int?) -> (text: String, selection: Int?) {
        let mended = NSMutableString(string: text)
        mended.insert("\n\n", at: position)
        return (mended as String, selection.map { $0 >= position ? $0 + 2 : $0 })
    }

    /// Ends in terminal punctuation, or in a colon: sentences are never split at one, so a sentence ending in a colon
    /// is one whose text ends there, a lead-in to a list or a figure ("…the archetypal deflationary debt cycle:").
    /// Read past closing quotes and brackets: "“Why?”" ends, "He called it “unfair”" doesn't.
    static func isComplete(_ sentence: String) -> Bool {
        guard let last = sentence.trimmingCharacters(in: .whitespacesAndNewlines).reversed().first(where: { !isClosingMark($0) })
        else { return false }
        return isTerminal(last)
    }

    /// A quote or bracket that closes what came before: ASCII quotes, and by Unicode category the closing and final
    /// punctuation of every script («», „“, 「」, 『』, （）, 】, ❞ …). An opening quote at the very end opens nothing: a German
    /// "„Warum?“" ends in U+201C, which is an opener elsewhere.
    static func isClosingMark(_ c: Character) -> Bool {
        // ASCII and fullwidth quotes, and the ornamental quotes Unicode files as symbols rather than punctuation.
        if "\"'＂＇❜❞〞〟".contains(c) { return true }
        guard c.unicodeScalars.count == 1, let scalar = c.unicodeScalars.first else { return false }
        switch scalar.properties.generalCategory {
        case .closePunctuation, .finalPunctuation, .initialPunctuation: return true
        default: return false
        }
    }

    /// Terminal punctuation of any script (full stop, ! ?, 。！？, ‽, ؟, ۔, ।, ։ …: Unicode's sentence terminals), the
    /// ellipsis, and the colon, which Dict reads as ending a sentence that leads into a list or a figure.
    static func isTerminal(_ c: Character) -> Bool {
        if "…:：".contains(c) { return true }
        guard c.unicodeScalars.count == 1, let scalar = c.unicodeScalars.first else { return false }
        return scalar.properties.isSentenceTerminal
    }

    /// Cuts the sentence containing `local` out of `text`.
    /// - Single line breaks are spaces (PDF and mail wrapping), blank lines still separate paragraphs, and a word
    ///   hyphenated across a line break is joined ("inter-\nnational") unless the hyphen is the word's own ("well-known").
    /// - A "sentence" starting in lowercase belongs to the one before it (“Why?” she asked.).
    /// - A leading bullet is dropped.
    /// - `local.location == -1` means the offset is unknown: a unique whole-word occurrence is used instead.
    ///   Any other offset outside the text is a misbehaving app, and yields nothing.
    /// - `clippedStart`/`clippedEnd`: the text is a window into something longer; a sentence touching a clipped
    ///   edge is marked incomplete.
    static func sentence(in text: String, around local: NSRange, selected: String,
                         clippedStart: Bool = false, clippedEnd: Bool = false, isWord: (String) -> Bool = Reference.isWord,
                         log: inout [String]) -> SentenceContext? {
        let original = text as NSString
        let (normalized, map) = normalizedForSegmentation(text, isWord: isWord)
        let ns = normalized as NSString
        // The selection as it reads once normalized: one that crosses a line break ("inter-\nnational") crosses it there too.
        let wanted = normalizedForSegmentation(selected, isWord: isWord).0

        // Translate the selection into the normalized text.
        var target: NSRange?
        if local.location != -1 {
            guard local.location >= 0, local.length >= 0, local.location <= original.length,
                  local.length <= original.length - local.location else {
                log.append("context: selection offset outside the text")
                return nil
            }
            // Among units made for the same source position (a separator put in before a marker, then the marker), the
            // selection starts at the last: the one that is the text.
            if let first = map.firstIndex(where: { $0 >= local.location }), let start = map.lastIndex(where: { $0 == map[first] }),
               let end = map.firstIndex(where: { $0 >= local.location + local.length }), end >= start {
                let candidate = NSRange(location: start, length: end - start)
                if ns.substring(with: candidate) == wanted { target = candidate }
            }
        }
        if target == nil {
            let hits = wholeWordOccurrences(of: wanted, in: ns)
            guard hits.count == 1 else {
                log.append("context: selection not located in surrounding text")
                return nil
            }
            target = hits[0]
        }
        guard let target else { return nil }

        // Sentence ranges, with lowercase-initial pieces merged into the sentence before them.
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = normalized
        var ranges: [NSRange] = []
        var pieces: [NSRange] = []
        tokenizer.enumerateTokens(in: normalized.startIndex..<normalized.endIndex) { range, _ in
            pieces += splitBeforeLowercaseNames(NSRange(range, in: normalized), in: ns)
            return true
        }
        for r in pieces {
            let piece = ns.substring(with: r).drop(while: { !$0.isLetter && !$0.isNumber })
            // An ordinary lowercase word, not a name written that way ("eBay", "iPhone").
            let firstWord = piece.prefix(while: \.isLetter)
            if let last = ranges.last, firstWord.first?.isLowercase == true, !firstWord.contains(where: \.isUppercase),
               !ns.substring(with: NSRange(location: NSMaxRange(last), length: r.location - NSMaxRange(last))).contains("\n\n"),
               !ns.substring(with: last).hasSuffix("\n\n") {
                ranges[ranges.count - 1] = NSUnionRange(last, r)
            } else {
                ranges.append(r)
            }
        }
        guard let range = ranges.first(where: { NSLocationInRange(target.location, $0) }),
              NSMaxRange(target) <= NSMaxRange(range) else {
            log.append("context: selection spans sentences or could not be cut")
            return nil
        }

        // Trim whitespace and a leading bullet ("• ", "- ", "1. ").
        var start = range.location, end = NSMaxRange(range)
        func char(at i: Int) -> Character { Character(ns.substring(with: NSRange(location: i, length: 1))) }
        while start < end, char(at: start).isWhitespace { start += 1 }
        while end > start, char(at: end - 1).isWhitespace { end -= 1 }
        let head = ns.substring(with: NSRange(location: start, length: end - start))
        // A list marker and the space after it: a drawn one (●, ➤ …) at once, a dash, star or number ("1. ") only with a space.
        let markerLength = ListMarker.leadingMarkerLength(head)
        if markerLength > 0, start + markerLength <= target.location { start += markerLength }
        let sentence = ns.substring(with: NSRange(location: start, length: end - start))
        var context = SentenceContext(sentence: sentence, target: NSRange(location: target.location - start, length: target.length))
        if end > start { context.span = NSRange(location: map[start], length: map[end - 1] + 1 - map[start]) }
        guard context.target.location >= 0, context.selected == wanted else {
            log.append("context: selection could not be mapped into its sentence")
            return nil
        }
        let touchesStart = clippedStart && range.location == 0
        let touchesEnd = clippedEnd && NSMaxRange(range) >= ns.length
        context.complete = isComplete(sentence) && !touchesStart && !touchesEnd
        log.append("context: \(sentence.utf16.count)-char sentence\(context.complete ? "" : " (may be cut)")")
        return context
    }

    /// NLTokenizer never starts a sentence at a lowercase letter, so "Apple rose. eBay fell." is one sentence to it.
    /// Splits after a full stop followed by a name written that way (eBay, iPhone, macOS), when the word before the
    /// stop ends a sentence rather than abbreviates: a lowercase word ("rose."), or a capitalized one of four or more
    /// letters ("Apple."), except known abbreviations ("etc.", "Corp.", "Dept."). "e.g." and "Mr." never match.
    static func splitBeforeLowercaseNames(_ range: NSRange, in text: NSString) -> [NSRange] {
        let regex = try! NSRegularExpression(pattern: #"(?<![\p{L}.])(\p{Ll}{2,}|\p{Lu}\p{Ll}{3,})[.!?]["”’)]?\s+(?=\p{Ll}+\p{Lu})"#)
        var result: [NSRange] = []
        var start = range.location
        for match in regex.matches(in: text as String, range: range)
        where !sentenceAbbreviations.contains(text.substring(with: match.range(at: 1)).lowercased()) {
            result.append(NSRange(location: start, length: NSMaxRange(match.range) - start))
            start = NSMaxRange(match.range)
        }
        result.append(NSRange(location: start, length: NSMaxRange(range) - start))
        return result
    }

    /// Words that end with a full stop without ending the sentence, among those `splitBeforeLowercaseNames` could match.
    static let sentenceAbbreviations: Set<String> = [
        "etc", "vs", "approx", "incl", "esp", "viz", "cf", "al", "ca", "fig", "eds", "vol", "nos",
        "corp", "dept", "prof", "govt", "assn", "bros", "univ", "inst", "intl", "natl", "sept", "messrs", "mlle", "mme",
    ]

    /// A tab separates columns only with visible content on both sides on the same physical line.
    private static func hasInternalTab(_ units: [UInt16], in line: Range<Int>) -> Bool {
        var hasContent = false, tabAfterContent = false
        var i = line.lowerBound
        while i < line.upperBound {
            let unit = units[i]
            if unit == 9, hasContent { tabAfterContent = true }
            let scalar: Unicode.Scalar?
            if UTF16.isLeadSurrogate(unit), i + 1 < line.upperBound, UTF16.isTrailSurrogate(units[i + 1]) {
                scalar = Unicode.Scalar(0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(units[i + 1]) - 0xDC00))
                i += 2
            } else {
                scalar = Unicode.Scalar(unit)
                i += 1
            }
            if let scalar, !ListMarker.isSpace(scalar) {
                if tabAfterContent { return true }
                hasContent = true
            }
        }
        return false
    }

    static func containsTabularLine(_ text: String) -> Bool {
        let units = Array(text.utf16)
        var start = 0
        for end in 0...units.count where end == units.count || isBreakUnit(units[end]) {
            if hasInternalTab(units, in: start..<end) { return true }
            start = end + 1
        }
        return false
    }

    /// The text NLTokenizer sees, and for each of its UTF-16 units the unit it came from (plus one entry for the end).
    /// Line breaks of any kind (LF, CR, CRLF, U+2028) inside a paragraph are spaces (PDF and mail wrapping), a hyphen at
    /// a line end is joined by the dictionary's say, and a blank line or a list item starts a paragraph of its own:
    /// "\n\n", which the sentence merging never crosses. Synthetic units map to the unit they were made for.
    static func normalizedForSegmentation(_ text: String, isWord: (String) -> Bool = Reference.isWord) -> (String, [Int]) {
        let units = Array(text.utf16)
        var out: [UInt16] = []
        var map: [Int] = []
        let newline: UInt16 = 10, cr: UInt16 = 13, hyphen: UInt16 = 45, space: UInt16 = 32, tab: UInt16 = 9
        let lineSeparator: UInt16 = 0x2028, paragraphSeparator: UInt16 = 0x2029, hyphenCharacter: UInt16 = 0x2010, softHyphen: UInt16 = 0x00AD
        // Unicode letters, as SelectedTerm's \p{L} and \p{Ll}: curly quotes and dashes are not part of the word the
        // dictionary is asked about. A surrogate half counts as neither (letters outside the BMP are rare in prose).
        func isLetter(_ u: UInt16) -> Bool { Unicode.Scalar(u).map { CharacterSet.letters.contains($0) } ?? false }
        func isLower(_ u: UInt16) -> Bool { Unicode.Scalar(u).map { CharacterSet.lowercaseLetters.contains($0) } ?? false }
        func isBreak(_ u: UInt16) -> Bool { u == newline || u == cr || u == lineSeparator || u == paragraphSeparator }
        /// The scalar starting at unit `i` of `units` and how many units it takes.
        func scalar(at i: Int) -> (Unicode.Scalar, Int)? {
            guard i >= 0, i < units.count else { return nil }
            let u = units[i]
            if UTF16.isLeadSurrogate(u), i + 1 < units.count, UTF16.isTrailSurrogate(units[i + 1]) {
                return combined(u, units[i + 1]).map { ($0, 2) }
            }
            return Unicode.Scalar(u).map { ($0, 1) }
        }
        func combined(_ lead: UInt16, _ trail: UInt16) -> Unicode.Scalar? {
            Unicode.Scalar(0x10000 + ((UInt32(lead) - 0xD800) << 10) + (UInt32(trail) - 0xDC00))
        }
        func lastScalar(of units: [UInt16]) -> Unicode.Scalar? {
            guard let last = units.last else { return nil }
            if UTF16.isTrailSurrogate(last), units.count >= 2, UTF16.isLeadSurrogate(units[units.count - 2]) {
                return combined(units[units.count - 2], last)
            }
            return Unicode.Scalar(last)
        }
        var i = 0
        while i < units.count {
            let u = units[i]
            guard isBreak(u) else {
                // A marker run right up against the text it follows or leads ("…reduce adherence●CLAUDE.md loads…": items of
                // a list whose line breaks the page's text lost) starts an item of its own: when what follows reads as one,
                // and it is not a run of the same symbol ("•••", "★★★★").
                if let (glyph, length) = scalar(at: i), ListMarker.isStrongGlyph(glyph), let previous = lastScalar(of: out),
                   previous != glyph, !ListMarker.isSpace(previous), !isBreakUnit(out.last) {
                    var k = i + length
                    while let (next, n) = scalar(at: k), next.value == 0xFE0E || next.value == 0xFE0F { k += n }
                    var visible = k
                    while let (next, n) = scalar(at: visible), ListMarker.isSpace(next) { visible += n }
                    if ListMarker.opensItem(scalar(at: visible)?.0), scalar(at: k)?.0 != glyph {
                        out += [newline, newline]; map += [i, i]
                    }
                } else if let (glyph, length) = scalar(at: i), ListMarker.isStrongGlyph(glyph), let previous = lastScalar(of: out),
                          ListMarker.isSpace(previous), !isBreakUnit(out.last) {
                    // After a space: only a marker with its text against it ("adherence ●CLAUDE"), never "a ● b".
                    var k = i + length
                    while let (next, n) = scalar(at: k), next.value == 0xFE0E || next.value == 0xFE0F { k += n }
                    if let after = scalar(at: k), !ListMarker.isSpace(after.0), after.0 != glyph, ListMarker.opensItem(after.0) {
                        out += [newline, newline]; map += [i, i]
                    }
                }
                out.append(u); map.append(i); i += 1
                continue
            }
            // Spaces before the break are not part of the text: "inter- \nnational" is "inter-\nnational".
            while let last = out.last, last == space || last == tab { out.removeLast(); map.removeLast() }
            // A run of line breaks, with spaces or tabs (of any kind) between them.
            var j = i, breaks = 0
            while j < units.count {
                if isBreak(units[j]) {
                    if units[j] == paragraphSeparator { breaks += 2 }
                    else if units[j] == newline || units[j] == lineSeparator || (units[j] == cr && (j + 1 >= units.count || units[j + 1] != newline)) { breaks += 1 }
                    j += 1
                } else if let (next, n) = scalar(at: j), ListMarker.isSpace(next) {
                    j += n
                } else {
                    break
                }
            }
            var lineEnd = j
            while lineEnd < units.count, !isBreak(units[lineEnd]) { lineEnd += 1 }
            // The next tabbed row starts a paragraph; a non-tabbed continuation still wraps within its cell.
            // Check before hyphenation so neither ordinary nor soft hyphens join separate rows.
            if breaks >= 2 || hasInternalTab(units, in: j..<lineEnd) {
                out += [newline, newline]; map += [i, i]
            } else if out.count >= 2, out.last == softHyphen, j < units.count {
                // A soft hyphen is typesetting by definition: "port\u{00AD}\nfolio" is "portfolio".
                out.removeLast(); map.removeLast()
                if !isLower(units[j]) { out.append(space); map.append(i) }
            } else if out.count >= 2, out.last == hyphen || out.last == hyphenCharacter, isLetter(out[out.count - 2]), j < units.count, isLower(units[j]) {
                // "inter-\nnational" → "international", but "well-\nknown" → "well-known".
                var k = out.count - 2
                while k > 0, isLetter(out[k - 1]) { k -= 1 }
                var e = j
                while e < units.count, isLetter(units[e]) { e += 1 }
                let left = String(utf16CodeUnits: Array(out[k..<(out.count - 1)]), count: out.count - 1 - k)
                let right = String(utf16CodeUnits: Array(units[j..<e]), count: e - j)
                if !SelectedTerm.keepsLineEndHyphen(left, right, isWord: isWord) { out.removeLast(); map.removeLast() }
            } else if j < units.count, ListMarker.startsItemAfterBreak(Substring(String(utf16CodeUnits: Array(units[j ..< min(j + 8, units.count)]), count: min(8, units.count - j)))) {
                out += [newline, newline]; map += [i, i]       // a list item starts a paragraph of its own
            } else {
                out.append(space); map.append(i)
            }
            i = j
        }
        map.append(units.count)
        return (String(utf16CodeUnits: out, count: out.count), map)
    }

    private static func isBreakUnit(_ u: UInt16?) -> Bool { u == 10 || u == 13 || u == 0x2028 || u == 0x2029 }

    /// Ranges of `word` not touching other letters on either side ("count" is not found in "account").
    /// The occurrence of `word` the reader selected: the one nearest the character under the pointer, if one is
    /// within `reach`; without a pointer position, the only one. Nil when it can't be told apart.
    static func occurrence(of word: String, in text: String, near index: Int?, reach: Int = 80) -> NSRange? {
        let hits = looseOccurrences(of: word, in: text)
        guard let index else { return hits.count == 1 ? hits[0] : nil }
        func distance(_ r: NSRange) -> Int { index < r.location ? r.location - index : max(0, index - NSMaxRange(r)) }
        guard let best = hits.min(by: { distance($0) < distance($1) }), distance(best) <= reach else { return nil }
        return best
    }

    /// Whole-word occurrences ignoring case, soft hyphens, zero-width characters, ligatures and unusual spaces,
    /// as ranges of the original text: a PDF's text layer often has "port\u{00AD}folio" where ⌘C gives "portfolio".
    static func looseOccurrences(of word: String, in text: String) -> [NSRange] {
        func fold(_ c: Character) -> String {
            if c == "\u{00AD}" || c == "\u{200B}" || c == "\u{200C}" || c == "\u{200D}" || c == "\u{2060}" || c == "\u{FEFF}" { return "" }
            if c.isWhitespace { return " " }
            return String(c).precomposedStringWithCompatibilityMapping.lowercased()
        }
        // The folded text, and for each of its UTF-16 units the original offset it came from (plus the end).
        var folded = "", map: [Int] = []
        var offset = 0
        for c in text {
            let f = fold(c)
            map += Array(repeating: offset, count: f.utf16.count)
            folded += f
            offset += String(c).utf16.count
        }
        map.append(offset)
        let needle = word.map(fold).joined()
        guard !needle.isEmpty else { return [] }
        return wholeWordOccurrences(of: needle, in: folded as NSString).map {
            NSRange(location: map[$0.location], length: map[NSMaxRange($0)] - map[$0.location])
        }
    }

    /// The rectangle the pointer is on (the smallest, if several), else the nearest within `reach` points when
    /// it is clearly nearer than the next. Nil when the pointer is near nothing, or between two.
    static func nearestRect(_ rects: [CGRect], to point: CGPoint, reach: CGFloat = 30) -> Int? {
        let containing = rects.indices.filter { rects[$0].insetBy(dx: -1, dy: -1).contains(point) }
        if let smallest = containing.min(by: { rects[$0].width * rects[$0].height < rects[$1].width * rects[$1].height }) {
            return smallest
        }
        func distance(_ r: CGRect) -> CGFloat {
            hypot(max(r.minX - point.x, 0, point.x - r.maxX), max(r.minY - point.y, 0, point.y - r.maxY))
        }
        let sorted = rects.indices.sorted { distance(rects[$0]) < distance(rects[$1]) }
        guard let best = sorted.first, distance(rects[best]) <= reach else { return nil }
        if sorted.count > 1, distance(rects[sorted[1]]) - distance(rects[best]) < 4 { return nil }
        return best
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
                return true
            default:
                return false
            }
        }
    }

    static func wholeWordOccurrences(of word: String, in text: NSString) -> [NSRange] {
        guard let firstChar = word.first, let lastChar = word.last else { return [] }
        let wordStartsCJK = isCJK(firstChar)
        let wordEndsCJK = isCJK(lastChar)
        var result: [NSRange] = []
        var search = NSRange(location: 0, length: text.length)
        while search.length > 0 {
            let r = text.range(of: word, options: [], range: search)
            guard r.location != NSNotFound else { break }
            // On character boundaries, and not against a letter of the same non-CJK script ("a" is not found in "á").
            let startsClean = r.location == 0 || text.rangeOfComposedCharacterSequence(at: r.location).location == r.location
            let endsClean = NSMaxRange(r) >= text.length || text.rangeOfComposedCharacterSequence(at: NSMaxRange(r) - 1).upperBound == NSMaxRange(r)
            let before: Character = r.location > 0 ? Character(text.substring(with: text.rangeOfComposedCharacterSequence(at: r.location - 1))) : " "
            let after: Character = NSMaxRange(r) < text.length ? Character(text.substring(with: text.rangeOfComposedCharacterSequence(at: NSMaxRange(r)))) : " "
            let beforeOK = !before.isLetter || wordStartsCJK || isCJK(before)
            let afterOK = !after.isLetter || wordEndsCJK || isCJK(after)
            if startsClean, endsClean, beforeOK, afterOK { result.append(r) }
            search = NSRange(location: NSMaxRange(r), length: text.length - NSMaxRange(r))
        }
        return result
    }
}
