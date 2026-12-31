import Foundation
import Darwin

/// Cleans what the reader selected before it is classified and looked up.
///
/// Selections arrive with whatever the page had around them: a trailing period, wrapping quotes, PDF ligatures,
/// soft hyphens, non-breaking spaces. Left in, "Account." or "café" fail the word test and lose the sense card.
enum SelectedTerm {
    /// Unicode cleanup that keeps the reader's text: ligatures and compatibility forms (NFKC), soft hyphens and
    /// zero-width characters removed, unusual spaces made plain, curly apostrophes straightened.
    static func canonical(_ raw: String, isWord: (String) -> Bool = Reference.isWord) -> String {
        var s = raw.precomposedStringWithCompatibilityMapping
        // A soft hyphen at a line end is typesetting: "inter\u{AD}\nnational" is "international" (before the soft hyphens go,
        // or the break that shows it is lost).
        s = s.replacingOccurrences(of: #"\u00AD[ \t]*(?:\r\n|[\r\n\u2028\u2029])[ \t]*(?=\p{Ll})"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "[\\u00AD\\u200B\\u200C\\u200D\\u2060\\uFEFF]", with: "", options: .regularExpression)
        s = joiningLineEndHyphens(s, isWord: isWord)
        s = s.replacingOccurrences(of: "[\\u2018\\u2019\\u02BC]", with: "'", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// The text a share sheet item holds: a string, attributed text, UTF-8 data or a text file, as hosts differ in
    /// what they give for "plain text". Nil when it holds none.
    static func sharedText(_ item: Any?) -> String? {
        let text: String?
        switch item {
        case let string as String: text = string
        case let attributed as NSAttributedString: text = attributed.string
        case let data as Data: text = String(data: data, encoding: .utf8)
        case let url as URL where url.isFileURL: text = try? String(contentsOf: url, encoding: .utf8)
        default: text = nil
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    enum SharedTextResult: Equatable {
        case text(String)
        case empty
        case tooLarge
        case unsupported
    }

    /// Limits are checked before decoding/normalizing, and oversized selections are never truncated.
    /// Local files are opened nonblocking and checked on the descriptor, so special files cannot block a share.
    static func boundedSharedText(_ item: Any?, maxBytes: Int, maxCharacters: Int) -> SharedTextResult {
        guard maxBytes >= 0, maxBytes < Int.max, maxCharacters >= 0 else { return .tooLarge }
        let text: String
        switch item {
        case let string as String: text = string
        case let attributed as NSAttributedString: text = attributed.string
        case let data as Data:
            guard data.count <= maxBytes else { return .tooLarge }
            guard let decoded = String(data: data, encoding: .utf8) else { return .unsupported }
            text = decoded
        case let url as URL:
            guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else { return .unsupported }
            let descriptor = url.withUnsafeFileSystemRepresentation { path in
                path.map { open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
            }
            guard descriptor >= 0 else { return .unsupported }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return .unsupported }
            guard info.st_size <= maxBytes else { return .tooLarge }
            // At most maxBytes + 1 bytes, even if the file grows after fstat. Read in small chunks rather than
            // allocating the caller's entire limit for a short file; retry interrupted reads.
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: min(8192, maxBytes + 1))
            while data.count <= maxBytes {
                let count = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(descriptor, bytes.baseAddress!, min(bytes.count, maxBytes + 1 - data.count))
                }
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    return .unsupported
                }
                data.append(contentsOf: buffer.prefix(count))
            }
            guard data.count <= maxBytes else { return .tooLarge }
            guard let decoded = String(data: data, encoding: .utf8) else { return .unsupported }
            text = decoded
        default: return .unsupported
        }
        guard text.utf8.count <= maxBytes, text.count <= maxCharacters else { return .tooLarge }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
        return .text(text)
    }

    /// The text to look up: canonical, and for a word or short phrase, without the punctuation around it.
    /// Sentences keep their punctuation. Nil when nothing but punctuation was selected.
    static func lookupText(_ raw: String, isWord: (String) -> Bool = Reference.isWord) -> String? {
        let text = canonical(raw, isWord: isWord)
        guard let core = stripEdges(text)?.core else { return nil }
        return core.split(separator: " ").count <= 3 ? core : text
    }

    /// Whether the hyphen in `left`-line break-`right` is the word's own ("well-known", "self-aware") rather than
    /// typesetting ("inter-national"). A hyphenated spelling the dictionary lists wins over a joined one it also
    /// lists ("wellknown"); with neither listed, two whole words keep it, and anything else is joined.
    static func keepsLineEndHyphen(_ left: String, _ right: String, isWord: (String) -> Bool) -> Bool {
        if isWord("\(left)-\(right)") { return true }
        if isWord(left + right) { return false }
        return isWord(left) && isWord(right)
    }

    /// "inter-\nnational" → "international", "well-\nknown" → "well-known"; a line break before a capital is
    /// left alone.
    static func joiningLineEndHyphens(_ text: String, isWord: (String) -> Bool) -> String {
        guard text.contains("-") || text.contains("\u{2010}") else { return text }
        let regex = try! NSRegularExpression(pattern: #"(\p{L}+)[-\u2010][ \t]*(?:\r\n|[\r\n\u2028\u2029])[ \t]*(?=(\p{Ll}\p{L}*))"#)
        let ns = text as NSString
        var result = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let left = ns.substring(with: match.range(at: 1)), right = ns.substring(with: match.range(at: 2))
            let joint = NSRange(location: NSMaxRange(match.range(at: 1)), length: NSMaxRange(match.range) - NSMaxRange(match.range(at: 1)))
            result = result.replacingCharacters(in: joint, with: keepsLineEndHyphen(left, right, isWord: isWord) ? "-" : "") as NSString
        }
        return result as String
    }

    /// Apps that append a citation to what they copy.
    static let kindleApps: Set<String> = ["com.amazon.Lassen", "com.amazon.Kindle"]
    static let booksApps: Set<String> = ["com.apple.iBooksX"]

    /// The selection without the citation a reading app appends when copying: Kindle's last paragraph ending in
    /// "Kindle Edition." or naming a Kindle location ("Author. Title (p. 58). (Publisher). Kindle Edition."), and
    /// Apple Books' "Excerpt From" block. A copy from any other app, or without those marks, is returned as copied:
    /// a page reference alone is ordinary text.
    static func withoutCitation(_ copied: String, from app: String?) -> String {
        guard let app, kindleApps.contains(app) || booksApps.contains(app) else { return copied }
        let text = copied.replacingOccurrences(of: "\r\n", with: "\n")
        if booksApps.contains(app), let excerpt = text.range(of: #"\n\s*\n\s*(?:Excerpt From|摘录来自)\s*\n"#, options: .regularExpression) {
            return String(text[..<excerpt.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var paragraphs = text.components(separatedBy: "\n\n")
        guard kindleApps.contains(app), paragraphs.count >= 2, let last = paragraphs.last?.trimmingCharacters(in: .whitespacesAndNewlines),
              last.range(of: #"Kindle Edition\.?$"#, options: .regularExpression) != nil
                || last.range(of: #"\(Kindle Locations? [\d,]+(?:[-–][\d,]+)?\)"#, options: .regularExpression) != nil
        else { return copied }
        paragraphs.removeLast()
        return paragraphs.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Brackets and quotes that wrap a term, as opening → closing, in every script a page quotes in: ASCII and typographic
    /// quotes, guillemets, CJK corner and angle brackets, fullwidth and black-lenticular brackets.
    private static let wrappers: [(open: Character, close: Character)] = [
        ("(", ")"), ("[", "]"), ("{", "}"), ("<", ">"), ("«", "»"), ("‹", "›"), ("\u{201C}", "\u{201D}"), ("\u{201E}", "\u{201C}"),
        ("\u{2018}", "\u{2019}"), ("\u{201A}", "\u{2018}"), ("「", "」"), ("『", "』"), ("〈", "〉"), ("《", "》"), ("【", "】"), ("〔", "〕"),
        ("（", "）"), ("［", "］"), ("｛", "｝"), ("❝", "❞"), ("❛", "❜"), ("⟨", "⟩"), ("〝", "〞"),
    ]
    /// Marks that end a sentence or clause in other scripts, taken off a selected term like "." and "!".
    private static let terminalMarks: Set<Character> = ["。", "！", "？", "‼", "‽", "⁇", "⁈", "⁉", "؟", "۔", "।", "։", "，", "、", "；", "：", "،", "؛"]
    static let openers: Set<Character> = Set(["\"", "'", "\u{2014}", "\u{2013}", "\u{00BF}", "\u{00A1}"] + wrappers.map(\.open))
    static let closers: Set<Character> = Set(["\"", "'", ".", ",", ";", ":", "!", "?", "\u{2026}", "\u{2014}", "\u{2013}"] + wrappers.map(\.close))
        .union(terminalMarks)
    /// Closing marks whose opening mark differs, so one can be looked for inside the selection.
    private static let openerOf: [Character: Character] = Dictionary(
        wrappers.filter { $0.open != $0.close }.map { ($0.close, $0.open) }, uniquingKeysWith: { first, _ in first })

    /// Removes wrapping and trailing punctuation, reporting how many UTF-16 units came off each end so a
    /// range in the sentence can be narrowed to match. Keeps what belongs to the term:
    /// - abbreviation dots ("U.S.", "e.g.", "Ph.D."), but not a lone final period ("etc.", "Account.")
    /// - a leading period of a name (".NET"), a balanced closing bracket ("word(s)")
    /// - a leading apostrophe without a matching one at the end ("'tis")
    static func stripEdges(_ text: String) -> (core: String, leading: Int, trailing: Int)? {
        var chars = Array(text)
        var leading = 0, trailing = 0
        func dropFirst() { leading += String(chars.removeFirst()).utf16.count }
        func dropLast() { trailing += String(chars.removeLast()).utf16.count }

        var changed = true
        while changed, !chars.isEmpty {
            changed = false
            while let c = chars.first, c.isWhitespace { dropFirst(); changed = true }
            while let c = chars.last, c.isWhitespace { dropLast(); changed = true }
            guard let first = chars.first, let last = chars.last else { break }

            if chars.count >= 2, matching(first, last), wrapsWhole(chars) {
                dropFirst(); dropLast(); changed = true
                continue
            }
            // Told without copying the text each time round: a long run of marks ("word……" or "word....") comes off
            // one at a time.
            if closers.contains(last) {
                let keep: Bool
                switch last {
                // An abbreviation's dot follows a letter: in a run of dots none does.
                case ".": keep = chars.count >= 2 && chars[chars.count - 2].isLetter && isAbbreviation(String(chars))
                // "(a) or (b)", "word(s)": the closing mark has its opening one inside.
                case let close where openerOf[close] != nil: keep = chars.dropLast().contains(openerOf[close]!)
                // '"yes" or "no"': the quotes pair up among themselves.
                case "\"": keep = chars.filter { $0 == "\"" }.count.isMultiple(of: 2)
                default: keep = false
                }
                if !keep { dropLast(); changed = true; continue }
            }
            if openers.contains(first) {
                let rest = String(chars.dropFirst())
                let keep = (first == "'" || first == "\u{2018}") && rest.first?.isLetter == true && !rest.contains(first)
                    || openerOf.contains { $0.value == first && rest.contains($0.key) }
                    || first == "\"" && chars.filter { $0 == "\"" }.count.isMultiple(of: 2)
                if !keep { dropFirst(); changed = true; continue }
            }
        }
        let core = String(chars)
        guard core.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return (core, leading, trailing)
    }

    /// The first and last marks enclose everything: in "(a) or (b)" they close and open separate parts.
    private static func wrapsWhole(_ chars: [Character]) -> Bool {
        guard let open = chars.first, let close = chars.last else { return false }
        let inner = chars.dropFirst().dropLast()
        if open == close { return !inner.contains(open) }
        var depth = 0
        for c in inner {
            if c == open { depth += 1 } else if c == close { depth -= 1 }
            if depth < 0 { return false }
        }
        return depth == 0
    }

    private static func matching(_ open: Character, _ close: Character) -> Bool {
        if open == "\"" || open == "'" { return open == close }
        return wrappers.contains { $0.open == open && $0.close == close }
    }

    /// "U.S.", "e.g.", "Ph.D.": letters separated by single dots, ending in a dot. "etc." and ".NET." are not.
    private static func isAbbreviation(_ s: String) -> Bool {
        s.range(of: #"^(?:[A-Za-z]{1,3}\.){2,}$"#, options: .regularExpression) != nil
    }
}

extension SentenceContext {
    /// The same context with the target narrowed to the cleaned selection ("“ephemeral,”" → "ephemeral").
    func narrowedToCleanSelection() -> SentenceContext? {
        guard let edges = SelectedTerm.stripEdges(selected) else { return nil }
        let length = target.length - edges.leading - edges.trailing
        guard length > 0 else { return nil }
        return SentenceContext(sentence: sentence, target: NSRange(location: target.location + edges.leading, length: length),
                               complete: complete)
    }
}
