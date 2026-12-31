import Foundation
import NaturalLanguage

/// The sentence the selected word was read in, and exactly which occurrence was selected.
struct SentenceContext: Equatable {
    let sentence: String
    /// UTF-16 range of the selection within `sentence`.
    let target: NSRange
    /// False when the sentence may be cut: it runs into the edge of the text that was read, or doesn't end in
    /// terminal punctuation. The model is told, rather than the lookup refusing.
    var complete = true
    /// The sentence's range in the text it was cut from, for finding it on screen.
    var span: NSRange?
    /// Where the sentence is on screen (global, origin top left, as Accessibility and the OCR'd lines measure), so
    /// the popup can leave it in view.
    var frame: CGRect?

    var selected: String { (sentence as NSString).substring(with: target) }

    /// Where it was read doesn't make it another sentence.
    static func == (a: SentenceContext, b: SentenceContext) -> Bool {
        a.sentence == b.sentence && a.target == b.target && a.complete == b.complete
    }

    /// Finds `word` in `sentence` for tests and the self-test, where no real selection exists.
    /// Picks the first whole-word occurrence; real captures carry their own offsets.
    static func locating(_ word: String, in sentence: String) -> SentenceContext? {
        let ns = sentence as NSString
        var search = NSRange(location: 0, length: ns.length)
        while true {
            let r = ns.range(of: word, options: [.caseInsensitive], range: search)
            guard r.location != NSNotFound else { return nil }
            let before = r.location == 0 ? " " : ns.substring(with: NSRange(location: r.location - 1, length: 1))
            let afterIndex = r.location + r.length
            let after = afterIndex >= ns.length ? " " : ns.substring(with: NSRange(location: afterIndex, length: 1))
            if !before.first!.isLetter && !after.first!.isLetter { return SentenceContext(sentence: sentence, target: r) }
            search = NSRange(location: afterIndex, length: ns.length - afterIndex)
        }
    }
}

struct Token: Equatable {
    let text: String
    let range: NSRange
    /// Lowercased surface form plus base forms (NLTagger, ECDICT), most specific first.
    let forms: [String]
    var isVerb = false
    /// The word's part of speech in this sentence as MW abbreviates it ("n.", "v.", "adj.", "adv."), if known.
    var partOfSpeech: String?
    /// Punctuation or a line break separates this token from the preceding one. Modified noun phrases cannot
    /// bridge that boundary, even though the tokenizer leaves punctuation out of the token list.
    var boundaryBefore = false
}

/// A phrase that may contain the selected word, in the form to look it up under.
struct PhraseCandidate: Equatable {
    let phrase: String
    /// Token indices the phrase covers in the sentence (gap excluded).
    let tokens: [Int]
}

enum PhraseFinder {
    /// Words that never make a two-word span a phrase on their own ("the cost", "his account").
    static let function: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our", "their",
        "i", "you", "he", "she", "it", "we", "they", "me", "him", "us", "them",
        "is", "am", "are", "was", "were", "be", "been", "being", "do", "does", "did", "have", "has", "had",
        "and", "or", "but", "so",
    ]
    static let possessives: Set<String> = ["my", "your", "his", "her", "its", "our", "their", "one's", "someone's"]
    /// Adverbial particles that can follow a verb's object ("look it up", "turn the offer down"). Prepositions such
    /// as "after", "at" or "into" are left out: "look at the child after lunch" is not "look after".
    static let particles: Set<String> = [
        "up", "down", "off", "out", "in", "on", "over", "away", "back", "around", "about", "through", "along",
        "apart", "aside", "forward", "together", "across", "by",
    ]

    private static let posMap: [NLTag: String] = [.noun: "n.", .verb: "v.", .adjective: "adj.", .adverb: "adv."]

    /// - Parameter baseForms: base forms ECDICT knows for a lowercased word ("saw" → ["see"]).
    static func tokens(_ sentence: String, baseForms: (String) -> [String] = { _ in [] }) -> [Token] {
        let tagger = NLTagger(tagSchemes: [.lemma, .lexicalClass])
        tagger.string = sentence
        let ns = sentence as NSString
        var result: [Token] = []
        tagger.enumerateTags(in: sentence.startIndex..<sentence.endIndex, unit: .word, scheme: .lemma,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            let text = String(sentence[range])
            let lower = text.lowercased()
            let forms = WordForms.forms(surface: lower, taggerLemma: tag?.rawValue, baseForms: baseForms(lower))
            let lexical = tagger.tag(at: range.lowerBound, unit: .word, scheme: .lexicalClass).0
            let tokenRange = NSRange(range, in: sentence)
            let previousEnd = result.last.map { NSMaxRange($0.range) } ?? 0
            let separator = ns.substring(with: NSRange(location: previousEnd, length: tokenRange.location - previousEnd))
            let boundary = separator.contains { !$0.isWhitespace || $0.isNewline }
            result.append(Token(text: text, range: tokenRange, forms: forms, isVerb: lexical == .verb,
                                partOfSpeech: lexical.flatMap { posMap[$0] }, boundaryBefore: boundary))
            return true
        }
        return result
    }

    static func index(of target: NSRange, in tokens: [Token]) -> Int? {
        tokens.firstIndex { NSIntersectionRange($0.range, target).length > 0 }
    }

    /// Phrases containing the target that `exists` confirms, longest first.
    /// Contiguous spans of 2–5 words, plus verb + gap of 1–3 words + tail ("took the cost into account").
    /// A target inside the gap is the verb's object, not part of the phrase, so it never qualifies.
    static func candidates(in tokens: [Token], target t: Int, exists: (String) -> Bool) -> [PhraseCandidate] {
        var found: [PhraseCandidate] = []
        func consider(_ indices: [Int]) {
            guard indices.count >= 2, indices.contains(t) else { return }
            guard indices.filter({ !function.contains(tokens[$0].forms[0]) }).count >= 2 else { return }
            for phrase in spellings(indices.map { tokens[$0] }) where exists(phrase) {
                if !found.contains(where: { $0.phrase == phrase }) { found.append(PhraseCandidate(phrase: phrase, tokens: indices)) }
                return
            }
        }
        for length in stride(from: 5, through: 2, by: -1) {
            for start in max(0, t - length + 1)...t where start + length <= tokens.count {
                consider(Array(start..<start + length))
            }
        }
        // Verb, a short object, then a particle: "look [it] up", "turn [the offer] down". Longer separated phrases
        // ("take the cost into account") come from the dictionary's own slots in `matches`.
        for verb in max(0, t - 4)...t where tokens[verb].isVerb {
            for gap in 1...3 {
                let particle = verb + 1 + gap
                guard particle < tokens.count, particles.contains(tokens[particle].forms[0]) else { continue }
                consider([verb, particle])
            }
        }
        // A dictionary-confirmed verb + noun may have a short attributive modifier: "cut basic engineering
        // corners". Discover it from either fixed word, never from a selected modifier. This only proposes a
        // sense; the sense selector still decides whether this occurrence is idiomatic or literal.
        for verb in max(0, t - 4)...t where tokens[verb].isVerb {
            for gap in 1...3 {
                let noun = verb + gap + 1
                if modifiedNoun(verb: verb, noun: noun, tokens: tokens) { consider([verb, noun]) }
            }
        }
        return found.sorted { $0.tokens.count > $1.tokens.count }
    }

    /// Narrow, bounded noun modification, not an arbitrary skip between phrase words. Unknown tags fail closed;
    /// a verb, determiner, conjunction, preposition, punctuation or newline cannot be swallowed as a modifier.
    private static func modifiedNoun(verb: Int, noun: Int, tokens: [Token]) -> Bool {
        guard verb >= 0, noun < tokens.count, (2...4).contains(noun - verb),
              tokens[verb].isVerb, tokens[noun].partOfSpeech == "n." else { return false }
        return ((verb + 1)...noun).allSatisfy { !tokens[$0].boundaryBefore }
            && ((verb + 1)..<noun).allSatisfy {
                !tokens[$0].isVerb && tokens[$0].partOfSpeech.map { ["adj.", "n."].contains($0) } == true
                    && !function.contains(tokens[$0].forms[0])
            }
    }

    /// Lookup spellings for a span: as written, then with base forms (first word only, then every word).
    static func spellings(_ tokens: [Token]) -> [String] {
        guard !tokens.isEmpty else { return [] }
        var result: [String] = []
        let surface = tokens.map { $0.forms[0] }
        var candidates: [[String]] = [surface]
        for base in tokens[0].forms.dropFirst() {
            candidates.append([base] + surface.dropFirst())
        }
        // Bounded combinations across tokens' base forms (in priority order; fallback to surface if a token has no base).
        var combos: [[String]] = [[]]
        let maxCombos = 16
        for token in tokens {
            let bases = Array(token.forms.dropFirst())
            let options = bases.isEmpty ? [token.forms[0]] : bases
            var next: [[String]] = []
            for prefix in combos {
                for option in options {
                    next.append(prefix + [option])
                    if next.count >= maxCombos { break }
                }
                if next.count >= maxCombos { break }
            }
            combos = next
        }
        candidates.append(contentsOf: combos)
        // Dictionaries write a possessive as "one's": "change his mind" is filed as "change one's mind".
        let generic = Set(["my", "your", "his", "her", "its", "our", "their"])
        for words in candidates {
            for spelling in [words, words.map { generic.contains($0) ? "one's" : $0 }] {
                let phrase = spelling.joined(separator: " ")
                if !result.contains(phrase) { result.append(phrase) }
            }
        }
        return result
    }

    /// Whether a dictionary phrase such as "take (something) into account" or "change one's mind" occurs in the
    /// sentence around the target. Slots match 1–4 words; possessive slots match one possessive word.
    /// The target must be one of the phrase's own words, not inside a slot.
    static func matches(_ dictionaryPhrase: String, tokens: [Token], target t: Int) -> Bool {
        coverage(of: dictionaryPhrase, tokens: tokens, target: t) != nil
    }

    /// The tokens a dictionary phrase's own words match ("took the cost into account" → took, into, account), or nil
    /// when the phrase does not occur around the target. Slot words are not part of the phrase.
    static func coverage(of dictionaryPhrase: String, tokens: [Token], target t: Int) -> [Int]? {
        let pattern = slotPattern(dictionaryPhrase)
        // A pattern needs two fixed words to be a phrase at all; one word alone would match every use of it.
        guard pattern.filter({ if case .word = $0 { return true } else { return false } }).count >= 2 else { return nil }
        for order in orders(of: pattern) {
            if let covered = matchedTokens(order, tokens: tokens, target: t) { return covered }
        }
        // Apply the same bounded modifier rule to dictionary run-ons and templates as to discovery. Only a
        // two-fixed-word verb/noun phrase qualifies; explicit dictionary slots keep their existing semantics.
        if pattern.count == 2, case let .word(verbs) = pattern[0], case let .word(nouns) = pattern[1] {
            for verb in max(0, t - 4)...t where !verbs.isDisjoint(with: tokens[verb].forms) {
                for gap in 1...3 {
                    let noun = verb + gap + 1
                    if modifiedNoun(verb: verb, noun: noun, tokens: tokens),
                       (t == verb || t == noun), !nouns.isDisjoint(with: tokens[noun].forms) {
                        return [verb, noun]
                    }
                }
            }
        }
        return nil
    }

    /// How MW files a dictionary phrase written with slots: "take something into account" → "take into account",
    /// "change someone's mind" → "change one's mind".
    static func lookupSpelling(of dictionaryPhrase: String) -> String {
        slotPattern(dictionaryPhrase).compactMap { part -> String? in
            switch part {
            case let .word(alternatives): alternatives.sorted().first
            case .possessive: "one's"
            case .slot: nil
            }
        }.joined(separator: " ")
    }

    /// The pattern as written, and for verb + particle + object ("make up one's mind", "make (something) up" is
    /// already in order) the order with the particle after the object: "made her mind up". Only an object that
    /// holds a slot or possessive moves; fixed words ("keep up appearances") keep their order.
    static func orders(of pattern: [PatternPart]) -> [[PatternPart]] {
        guard pattern.count >= 3, case .word = pattern[0], case let .word(second) = pattern[1],
              !second.isDisjoint(with: particles),
              let slot = pattern.dropFirst(2).firstIndex(where: { $0 == .slot || $0 == .possessive }),
              // "make up your mind" moves its particle after "your mind"; "call on (someone)" has no fixed word
              // after the slot, so "call you on Monday" stays a call and a preposition.
              pattern[(slot + 1)...].contains(where: { if case .word = $0 { return true } else { return false } }) else { return [pattern] }
        return [pattern, [pattern[0]] + pattern.dropFirst(2) + [pattern[1]]]
    }

    private static func matchedTokens(_ pattern: [PatternPart], tokens: [Token], target t: Int) -> [Int]? {
        var path: [Int] = []
        var failed = Set<Int>()

        func match(_ p: Int, _ i: Int, _ covered: Bool) -> Bool {
            if p == pattern.count { return covered }
            let state = (p << 20) | (i << 1) | (covered ? 1 : 0)
            if failed.contains(state) { return false }
            let matched: Bool
            switch pattern[p] {
            case let .word(alternatives):
                guard i < tokens.count, !alternatives.isDisjoint(with: tokens[i].forms) else {
                    failed.insert(state)
                    return false
                }
                path.append(i)
                if match(p + 1, i + 1, covered || i == t) { return true }
                path.removeLast()
                matched = false
            case .possessive:
                // "his", "John's" as one token, or "John" + "'s" when the tokenizer splits it.
                guard i < tokens.count else {
                    failed.insert(state)
                    return false
                }
                let word = tokens[i].forms[0]
                if possessives.contains(word) || word.hasSuffix("'s") || word.hasSuffix("\u{2019}s") {
                    matched = match(p + 1, i + 1, covered)
                } else if i + 1 < tokens.count, ["'s", "\u{2019}s", "s"].contains(tokens[i + 1].forms[0]) {
                    matched = match(p + 1, i + 2, covered)
                } else {
                    matched = false
                }
            case .slot:
                // A slot the dictionary wrote may hold a long object: "take what people think … into account".
                var hit = false
                for n in 1...12 where i + n <= tokens.count {
                    if !(i..<i + n).contains(t), match(p + 1, i + n, covered) { hit = true; break }
                }
                // "take into account the cost": the slot may also come later or be left out.
                matched = hit || match(p + 1, i, covered)
            }
            if !matched { failed.insert(state) }
            return matched
        }
        for start in max(0, t - 16)...t {
            path = []
            if match(0, start, false) { return path }
        }
        return nil
    }

    /// A fixed word (with alternatives, "look on/upon"), an object slot, or a possessive slot.
    enum PatternPart: Equatable { case word(Set<String>), slot, possessive }

    private static let unicodeHyphenRegex = try! NSRegularExpression(pattern: "[\u{2010}\u{2011}]")
    private static let parenSlotRegex = try! NSRegularExpression(pattern: #"\((?:something|someone|somebody|sb|sth|one|it)\)"#)
    private static let parenOtherRegex = try! NSRegularExpression(pattern: #"\(([^)]*)\)"#)

    static func slotPattern(_ phrase: String) -> [PatternPart] {
        var cleaned = phrase.lowercased().replacingOccurrences(of: "’", with: "'")
        if cleaned.contains("\u{2010}") || cleaned.contains("\u{2011}") {
            let full = NSRange(location: 0, length: cleaned.utf16.count)
            cleaned = unicodeHyphenRegex.stringByReplacingMatches(in: cleaned, range: full, withTemplate: "-")
        }
        if cleaned.contains("(") {
            var full = NSRange(location: 0, length: cleaned.utf16.count)
            cleaned = parenSlotRegex.stringByReplacingMatches(in: cleaned, range: full, withTemplate: " _slot_ ")
            full = NSRange(location: 0, length: cleaned.utf16.count)
            cleaned = parenOtherRegex.stringByReplacingMatches(in: cleaned, range: full, withTemplate: " ")
        }
        return cleaned.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { word in
            switch word {
            case "_slot_", "something", "someone", "somebody": return .slot
            // Learner's writes the generic possessive as "your" ("make up your mind", "change your mind").
            case "one's", "someone's", "somebody's", "your": return .possessive
            default:
                let alternatives = word.split(separator: "/").map(String.init)
                guard !alternatives.isEmpty,
                      alternatives.allSatisfy({ $0.allSatisfy { $0.isLetter || $0 == "'" || $0 == "-" } }) else { return nil }
                return .word(Set(alternatives))
            }
        }
    }
}
