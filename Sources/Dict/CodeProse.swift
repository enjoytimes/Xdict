import Foundation

/// The English inside source code: the comment, docstring or string literal the selection sits in.
///
/// A code editor's text area holds the whole file, so a sentence cut from it runs straight through
/// `def f(r1: np.ndarray) -> …` into the docstring. Only the prose around the selection is kept, with comment
/// markers and indentation removed and its lines joined, so the sentence cutter sees ordinary text.
enum CodeProse {
    struct Region {
        /// The prose, one source line per line; a line without letters (a "# -----" rule) becomes a blank line.
        let text: String
        /// The selection, moved into `text`.
        let selection: NSRange
        /// The prose runs to the start or end of the text it was found in, so it may continue outside it.
        let touchesStart: Bool
        let touchesEnd: Bool
    }

    /// A comment or string found by one pass over the text, so a `"""` inside a comment or a `/*` inside a
    /// string is never taken for a delimiter.
    struct Span: Equatable {
        enum Kind: Equatable { case block, string, lineComment(String) }
        let kind: Kind
        /// Between the delimiters (after the marker for a line comment).
        let content: NSRange
        /// A line comment whose marker starts its line (only indentation before it).
        var ownLine = false
    }

    /// Nil when the selection is in code itself (an identifier, a keyword): no sentence beats a line of code.
    /// A credential in the prose ("Bearer sk-live-…", a long key) is masked, character for character, so it is never
    /// sent anywhere as part of a sentence; nil when the selection is in it.
    ///
    /// `clippedStart`: `text` is cut out of a longer file, so what came before it is unknown. A `"""` in it may close a
    /// docstring opened above rather than open one, and the code after it read as that docstring's prose: a comment or
    /// string spanning lines is then refused when the selection's line, or most of its lines, read as statements. A
    /// docstring with an example line (`result = f(x)`) among its prose is still prose.
    static func narrow(_ text: String, selection: NSRange, clippedStart: Bool = false) -> Region? {
        guard let region = narrowed(text, selection: selection, clippedStart: clippedStart) else { return nil }
        let (masked, secrets) = maskingCredentials(region.text)
        guard !secrets.contains(where: { NSIntersectionRange($0, region.selection).length > 0 || NSLocationInRange(region.selection.location, $0) })
        else { return nil }
        return Region(text: masked, selection: region.selection, touchesStart: region.touchesStart, touchesEnd: region.touchesEnd)
    }

    private static func narrowed(_ text: String, selection: NSRange, clippedStart: Bool) -> Region? {
        let ns = text as NSString
        guard selection.location >= 0, NSMaxRange(selection) <= ns.length else { return nil }
        let lines = lineRanges(ns)
        guard let at = lines.firstIndex(where: { NSLocationInRange(selection.location, $0) || NSMaxRange($0) == selection.location }),
              NSMaxRange(selection) <= NSMaxRange(lines[at]) else { return nil }

        let spans = lex(ns)
        func holds(_ span: Span) -> Bool {
            NSLocationInRange(selection.location, span.content) && NSMaxRange(selection) <= NSMaxRange(span.content)
        }
        if let index = spans.firstIndex(where: holds) {
            let span = spans[index]
            switch span.kind {
            case .block:
                if clippedStart, readsAsCode(span.content, selectionLine: NSIntersectionRange(lines[at], span.content), in: ns) { return nil }
                return region(ns, pieces: split(span.content, lines: lines), strip: "*", selection: selection)
            case .string:
                // A token, path or key ("sk-live-…") is not prose, and is not sent anywhere as a sentence.
                guard ns.substring(with: span.content).contains(" ") else { return nil }
                return region(ns, pieces: [span.content], strip: "", selection: selection)
            case let .lineComment(marker):
                let strip = String(marker.first!)
                guard span.ownLine else { return region(ns, pieces: [span.content], strip: strip, selection: selection) }
                // A comment on lines of its own joins the same kind of comment on the lines directly around it.
                func line(of s: Span) -> Int? {
                    lines.firstIndex { NSLocationInRange(s.content.location, $0) || NSMaxRange($0) == s.content.location }
                }
                func joins(_ a: Int, _ b: Int) -> Bool {
                    guard spans.indices.contains(a), spans.indices.contains(b), spans[a].kind == span.kind, spans[b].kind == span.kind,
                          spans[a].ownLine, spans[b].ownLine, let la = line(of: spans[a]), let lb = line(of: spans[b]) else { return false }
                    return lb - la == 1
                }
                var first = index, last = index
                while joins(first - 1, first) { first -= 1 }
                while joins(last, last + 1) { last += 1 }
                return region(ns, pieces: spans[first...last].map(\.content), strip: strip, selection: selection)
            }
        }
        // Outside every comment and string. A README or Markdown cell: plain lines that don't look like code, up
        // to a blank line, a comment or code. Anything else is code: no sentence.
        guard !looksLikeCode(ns.substring(with: lines[at])) else { return nil }
        func prose(_ i: Int) -> Bool {
            let line = ns.substring(with: lines[i]).trimmingCharacters(in: .whitespaces)
            return !line.isEmpty && !looksLikeCode(line) && !line.hasPrefix("#") && !line.hasPrefix("//") && !line.hasPrefix("--")
        }
        var first = at, last = at
        while first > 0, prose(first - 1) { first -= 1 }
        while last + 1 < lines.count, prose(last + 1) { last += 1 }
        return region(ns, pieces: Array(lines[first...last]), strip: "", selection: selection)
    }

    // MARK: - One pass over the code

    /// Comments and strings in order. Triple-quoted strings and `/* */` may span lines; `"…"`, `'…'` and
    /// `` `…` `` end at the line; `#`, `//` and `--` comments run to the end of the line.
    static func lex(_ ns: NSString) -> [Span] {
        let n = ns.length
        func at(_ i: Int) -> unichar { i >= 0 && i < n ? ns.character(at: i) : 0 }
        func starts(_ s: String, _ i: Int) -> Bool {
            let u = Array(s.utf16)
            guard i + u.count <= n else { return false }
            return u.indices.allSatisfy { at(i + $0) == u[$0] }
        }
        func lineStart(_ i: Int) -> Bool {
            var j = i - 1
            while j >= 0, at(j) == 32 || at(j) == 9 { j -= 1 }
            return j < 0 || at(j) == 10
        }
        func endOfLine(_ i: Int) -> Int {
            var j = i
            while j < n, at(j) != 10 { j += 1 }
            return j
        }
        /// Up to (not including) `close`, or to the end of the text when it never closes.
        func until(_ close: String, from start: Int) -> (end: Int, next: Int) {
            let found = ns.range(of: close, range: NSRange(location: start, length: n - start)).location
            return found == NSNotFound ? (n, n) : (found, found + close.utf16.count)
        }
        var spans: [Span] = []
        var i = 0
        while i < n {
            let u = at(i)
            let triple = ["\"\"\"", "'''"].first { starts($0, i) }
            if let triple {
                let (end, next) = until(triple, from: i + 3)
                spans.append(Span(kind: .block, content: NSRange(location: i + 3, length: end - i - 3)))
                i = next
            } else if starts("/*", i) {
                let (end, next) = until("*/", from: i + 2)
                spans.append(Span(kind: .block, content: NSRange(location: i + 2, length: end - i - 2)))
                i = next
            } else if let marker = commentMarker(i, starts: starts, at: at) {
                let end = endOfLine(i)
                let start = min(i + marker.utf16.count, end)
                spans.append(Span(kind: .lineComment(marker), content: NSRange(location: start, length: end - start), ownLine: lineStart(i)))
                i = end
            } else if u == 34 || u == 96 || (u == 39 && !isLetter(at(i - 1))) {
                // A string ends at its quote or at the line; an apostrophe inside a word ("don't") opens nothing.
                var j = i + 1
                while j < n, at(j) != u, at(j) != 10 { j += at(j) == 92 ? 2 : 1 }
                let end = min(j, n)
                spans.append(Span(kind: .string, content: NSRange(location: i + 1, length: end - i - 1)))
                i = end < n && at(end) == u ? end + 1 : end
            } else {
                i += 1
            }
        }
        return spans
    }

    /// `//`, `#`, or `--` at a word boundary followed by a space or the end of the line (`i--` is code).
    private static func commentMarker(_ i: Int, starts: (String, Int) -> Bool, at: (Int) -> unichar) -> String? {
        if starts("//", i) { return "//" }
        if starts("#", i) { return "#" }
        let before = at(i - 1), after = at(i + 2)
        if starts("--", i), [0, 9, 10, 32].contains(before), [0, 9, 10, 32].contains(after) { return "--" }
        return nil
    }

    private static func isLetter(_ u: unichar) -> Bool {
        UnicodeScalar(u).map { CharacterSet.letters.contains($0) } ?? false
    }

    /// Assignments, braces, calls, a trailing `;`, a leading keyword or decorator, a code fence.
    static func looksLikeCode(_ line: String) -> Bool {
        line.range(of: #"[={}]|\w\(|;\s*$|^\s*(?:(?:def|class|import|from|return|if|elif|else|for|while|function|const|let|var|fn|func|struct|enum|try|except|catch|public|private|static)\b|@\w|```)"#,
                   options: .regularExpression) != nil
    }

    /// A block that may be code read as a docstring: the selection's line is a statement, or most of its lines are.
    private static func readsAsCode(_ content: NSRange, selectionLine: NSRange, in ns: NSString) -> Bool {
        if isStatement(ns.substring(with: selectionLine)) { return true }
        let lines = ns.substring(with: content).components(separatedBy: "\n").filter { $0.contains(where: \.isLetter) }
        return lines.filter(isStatement).count * 2 > lines.count
    }

    /// Whether a line reads as a statement, which docstring or comment prose has none of: a `def`/`class` header, an
    /// import, a decorator, an assignment (`api_key = "…"`), a `return` or `raise`, or a line ending in `;` or `{`.
    private static func isStatement(_ line: String) -> Bool {
        statement.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    private static let statement = try! NSRegularExpression(pattern:
        #"^\s*(?:(?:async\s+)?def\s+\w+\s*\(|class\s+\w+\s*[(:]|from\s+[\w.]+\s+import\s|import\s+[\w.]+\s*$|@\w|(?:return|raise|yield)\b(?!\s+(?:the|a|an)\b)|[A-Za-z_][\w.]*(?:\[[^\]]*\])?\s*[-+*/]?=(?!=))|[;{]\s*$"#,
        options: .anchorsMatchLines)

    /// Keys, tokens and passwords in the prose, each replaced by as many "•" (one UTF-16 unit each, so the selection
    /// keeps its place): an auth scheme with a token ("Bearer sk-live-secret", not "Bearer of bad news": a token has a
    /// digit, `_` or `-`), a known key prefix (`sk-`, `ghp_`, `xoxb-`, `AKIA…`), or a run of 20 letters, digits, `_`,
    /// `-`, `+`, `=` mixing letters and digits. A heuristic: a key of another shape gets through, and a long hash in a
    /// comment is masked too.
    static func maskingCredentials(_ text: String) -> (text: String, masked: [NSRange]) {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let secrets = credential.matches(in: text, range: range).map(\.range) + longToken.matches(in: text, range: range).map(\.range).filter {
            let token = ns.substring(with: $0)
            return token.contains(where: \.isLetter) && token.contains(where: \.isNumber)
        }
        let masked = NSMutableString(string: text)
        for secret in secrets { masked.replaceCharacters(in: secret, with: String(repeating: "•", count: secret.length)) }
        return (masked as String, secrets)
    }

    private static let credential = try! NSRegularExpression(pattern:
        #"\b(?:Bearer|Basic|Token)\s+(?=[\w\-.~+/]*[\d_-])[\w\-.~+/]{8,}|(?<![\w-])(?:sk|pk|rk)[-_](?:live|test|proj)[-_][\w-]+|(?<![\w-])sk-[\w-]{20,}|\b(?:ghp|gho|ghs|ghu|github_pat)_\w+|\bxox[abprs]-[\w-]+|\bAKIA[0-9A-Z]{12,}|\bAIza[\w-]{20,}"#)

    private static let longToken = try! NSRegularExpression(pattern: #"[A-Za-z0-9_\-+=]{20,}"#)

    // MARK: - Building the region

    private static func lineRanges(_ ns: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var start = 0
        for i in 0...ns.length where i == ns.length || ns.character(at: i) == 10 {
            result.append(NSRange(location: start, length: i - start))
            start = i + 1
        }
        return result
    }

    /// `range` cut at line breaks.
    private static func split(_ range: NSRange, lines: [NSRange]) -> [NSRange] {
        lines.compactMap { line in
            let piece = NSIntersectionRange(line, range)
            if piece.length > 0 { return piece }
            // An empty line inside the range keeps the paragraph break.
            return line.length == 0 && NSLocationInRange(line.location, range) ? line : nil
        }
    }

    /// Joins the pieces one per line, trimming indentation and repeated marker characters ("##", "///", " * ").
    private static func region(_ ns: NSString, pieces: [NSRange], strip: String, selection: NSRange) -> Region? {
        let stripped = Set(strip.utf16)
        var text = "", moved: NSRange?
        for (i, piece) in pieces.enumerated() where piece.length >= 0 {
            var start = piece.location, end = NSMaxRange(piece)
            func white(_ u: unichar) -> Bool { u == 32 || u == 9 || u == 13 }
            while start < end, white(ns.character(at: start)) || stripped.contains(ns.character(at: start)) { start += 1 }
            while end > start, white(ns.character(at: end - 1)) { end -= 1 }
            var line = ns.substring(with: NSRange(location: start, length: end - start))
            if !line.contains(where: { $0.isLetter || $0.isNumber }) { line = "" }
            if i > 0 { text += "\n" }
            if NSLocationInRange(selection.location, piece) {
                guard selection.location >= start, NSMaxRange(selection) <= end, !line.isEmpty else { return nil }
                moved = NSRange(location: text.utf16.count + selection.location - start, length: selection.length)
            }
            text += line
        }
        guard let moved else { return nil }
        return Region(text: text, selection: moved, touchesStart: (pieces.first?.location ?? 0) <= 3,
                      touchesEnd: NSMaxRange(pieces.last ?? NSRange()) >= ns.length - 3)
    }
}
