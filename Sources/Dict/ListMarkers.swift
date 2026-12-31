import Foundation

/// What marks the start of a list item in text that lost its markup, and when a marker may be trusted to start one.
///
/// Pages draw their list markers with whatever their style sheet asks for (●, ○, ■, ➤, ✅ …), and extracted text hands
/// them back glued to the line before ("…reduce adherence●CLAUDE.md loads …"). Two questions, kept apart:
/// - `isGlyph`: *can* this character be a marker? A property of the character (Unicode blocks, not a list of favourites).
/// - `startsItem`: does *this occurrence* start an item? That also needs where it sits and what follows, or "a ● b",
///   "Press ■ to stop" and "★★★★ out of five" would be cut.
enum ListMarker {
    /// A character that can be a list marker at the start of a line: bullets, geometric shapes (■ □ ▪ ● ○ ◆ ▸ ▶ …),
    /// check and ballot marks, stars, dingbat arrows and bullets, and emoji presentation symbols (✅ 👉 🔹).
    static func isGlyph(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x2022, 0x2023, 0x2043, 0x2219: return true                    // • ‣ ⁃ ∙
        case 0x25A0 ... 0x25FF: return true                                 // geometric shapes
        case 0x2605, 0x2606: return true                                    // ★ ☆
        case 0x2610 ... 0x2612: return true                                 // ☐ ☑ ☒
        case 0x2713 ... 0x2718, 0x2726, 0x2727, 0x2756: return true         // ✓ ✔ ✕ ✖ ✗ ✘ ✦ ✧ ❖
        case 0x2794 ... 0x27BF: return true                                 // ➔ ➜ ➢ ➤ …
        case 0x276F, 0x2771, 0x2B24, 0x2B1B ... 0x2B1F: return true        // ❯ ❱ ⬤ ⬛ …
        default: return s.properties.isEmojiPresentation && s.value > 0x2000
        }
    }

    /// The glyphs that are rarely anything but a marker. The others (▲ ▼ ★ ✔ ✘ …) also sort, rate and tick things inline, so
    /// they start an item only at the start of a line.
    static func isStrongGlyph(_ s: Unicode.Scalar) -> Bool {
        guard isGlyph(s) else { return false }
        switch s.value {
        case 0x25B2, 0x25B3, 0x25BC, 0x25BD, 0x25C0, 0x25C1:               // ▲ △ ▼ ▽ ◀ ◁: sort and disclosure arrows
            return false
        case 0x2605, 0x2606, 0x2713 ... 0x2718:                             // ★ ☆ ✓ ✔ ✕ ✖ ✗ ✘: ratings and ticks
            return false
        default: return true
        }
    }

    /// A marker as one `Character`: a glyph, with at most a variation selector after it ("■\u{FE0F}").
    static func isMarker(_ c: Character) -> Bool {
        var scalars = c.unicodeScalars.makeIterator()
        guard let first = scalars.next(), isGlyph(first) else { return false }
        while let rest = scalars.next() { if rest.value != 0xFE0E, rest.value != 0xFE0F { return false } }
        return true
    }

    /// Whether what follows a marker reads as the start of an item: an uppercase letter, a digit, an opening quote or
    /// bracket, or a letter of a script without case. A lowercase letter ("a ●b", "Q●a") is not enough.
    static func opensItem(_ s: Unicode.Scalar?) -> Bool {
        guard let s else { return false }
        if s.properties.isUppercase || s.properties.numericType != nil { return true }
        if s.properties.isAlphabetic { return !s.properties.isLowercase && !s.properties.changesWhenUppercased }
        switch s.properties.generalCategory {
        case .openPunctuation, .initialPunctuation: return true
        default: return s.value == 0x22
        }
    }

    /// Invisible characters that may sit between a marker and its text: variation selectors, joiners, zero-width spaces.
    static func isInvisible(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0xFE0E, 0xFE0F, 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF, 0x00AD: return true
        default: return false
        }
    }

    /// Horizontal space of any kind, invisible ones included.
    static func isSpace(_ s: Unicode.Scalar) -> Bool {
        s.properties.isWhitespace || isInvisible(s)
    }

    /// The marker at the start of `text` and its whitespace, as a UTF-16 length: a glyph, or "-", "*", "·", "–", "—" and a
    /// number ("1.", "12)") only when a space follows (otherwise they are punctuation of the sentence). 0 when none.
    static func leadingMarkerLength(_ text: String) -> Int {
        let scalars = Array(text.unicodeScalars)
        guard let first = scalars.first else { return 0 }
        var i = 0
        if isGlyph(first) {
            i = 1
        } else if "-*·–—".unicodeScalars.contains(first), scalars.count > 1, isSpace(scalars[1]) {
            i = 1
        } else if first.properties.numericType == .decimal {
            var j = 0
            while j < scalars.count, j < 3, scalars[j].properties.numericType == .decimal { j += 1 }
            guard j < scalars.count, ".)".unicodeScalars.contains(scalars[j]), j + 1 < scalars.count, isSpace(scalars[j + 1]) else { return 0 }
            i = j + 1
        } else {
            return 0
        }
        while i < scalars.count, isSpace(scalars[i]) { i += 1 }
        return scalars[0 ..< i].reduce(0) { $0 + $1.utf16.count }
    }

    /// Whether a line break followed by `text` starts a list item: a marker, or a dash, star or number with a space.
    static func startsItemAfterBreak(_ text: Substring) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        if isGlyph(first) { return true }
        return leadingMarkerLength(String(text.prefix(8))) > 0
    }
}
