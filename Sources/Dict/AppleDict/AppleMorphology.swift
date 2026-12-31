import Foundation

/// How Dict reads Apple's dictionary keys: the spelling they are filed under, and which keys are regular inflections
/// of their article's headword. A key says only that Apple files it under that article; this says why.
enum AppleMorphology {
    /// The filing form: lower case, compatibility-composed, curly apostrophes straight, hyphens and dashes as spaces
    /// (NOAD files "well-known" as "well known"), spaces collapsed.
    static func normalize(_ text: String) -> String {
        var out = ""
        var spaced = true
        for scalar in text.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars {
            switch scalar {
            case "\u{2019}", "\u{2018}", "\u{02BC}": out.unicodeScalars.append("'"); spaced = false
            case "-", "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}", "_", " ", "\u{00A0}", "\t", "\n":
                if !spaced { out.append(" "); spaced = true }
            default: out.unicodeScalars.append(scalar); spaced = false
            }
        }
        if out.hasSuffix(" ") { out.removeLast() }
        return out
    }

    /// `normalize` with diacritics removed ("café" → "cafe"), for words the dictionary files without them.
    static func folded(_ normalized: String) -> String {
        normalized.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US"))
    }

    /// Whether `form` is a regular inflection of `base` (both normalized): plural or third person -s/-es/-ies/-ves,
    /// -ed/-d/-ied, -ing, and the comparative and superlative -er/-est. A phrase inflects on its first word
    /// ("takes care" of "take care"). Irregular forms are named by the dictionary itself and come from there.
    /// - Parameter pos: the headword's parts of speech ("verb", "noun", "adjective"); -ed/-ing need a verb and -er/-est
    ///   an adjective or adverb, so "better" is not "bet" + -er. Empty when unknown: every pattern is allowed.
    static func isRegularInflection(_ form: String, of base: String, pos: [String] = []) -> Bool {
        guard form != base, !form.isEmpty, !base.isEmpty else { return false }
        if inflectsWord(form, of: base, pos: pos) { return true }
        if base.contains(" "), form.contains(" ") {
            let baseWords = base.split(separator: " "), formWords = form.split(separator: " ")
            guard baseWords.count == formWords.count else { return false }
            // A verb phrase inflects on its first word ("takes care"), a compound noun on its last ("wedding planners").
            if baseWords.dropFirst() == formWords.dropFirst(),
               inflectsWord(String(formWords[0]), of: String(baseWords[0]), pos: pos) { return true }
            if baseWords.dropLast() == formWords.dropLast(),
               inflectsWord(String(formWords[formWords.count - 1]), of: String(baseWords[baseWords.count - 1]), pos: pos) { return true }
        }
        // The same word written closed or hyphenated: "reemerging" for "re-emerge", "stageplays" for "stage play".
        if form.contains(" ") || base.contains(" ") {
            let closedForm = form.replacingOccurrences(of: " ", with: ""), closedBase = base.replacingOccurrences(of: " ", with: "")
            if closedForm != closedBase, inflectsWord(closedForm, of: closedBase, pos: pos) { return true }
        }
        return false
    }

    private static func inflectsWord(_ form: String, of base: String, pos: [String]) -> Bool {
        guard form != base, !form.isEmpty, !base.isEmpty, !form.contains(" "), !base.contains(" ") else { return false }
        let c = candidates(of: base)
        let words = posWords(pos)
        let any = words.isEmpty
        if c.plural.contains(form), any || !words.isDisjoint(with: ["noun", "verb"]) { return true }
        if c.verbal.contains(form), any || words.contains("verb") { return true }
        if c.comparative.contains(form), any || !words.isDisjoint(with: ["adjective", "adverb"]) { return true }
        return false
    }

    /// The words of part-of-speech labels ("plural noun", "adverb"): whole words, so "adverb" is not a verb. Empty labels
    /// (a sub-entry with no part of speech shown) say nothing, which is the same as unknown.
    static func posWords(_ pos: [String]) -> Set<String> {
        Set(pos.joined(separator: " ").lowercased().split { !$0.isLetter }.map(String.init))
    }

    private static let vowels: Set<Character> = ["a", "e", "i", "o", "u"]

    struct Candidates {
        var plural: Set<String> = []
        var verbal: Set<String> = []
        var comparative: Set<String> = []
    }

    static func candidates(of base: String) -> Candidates {
        var result = Candidates()
        let chars = Array(base)
        guard let last = chars.last, chars.allSatisfy({ $0.isLetter || $0 == "'" }) else { return result }
        let beforeLast = chars.count >= 2 ? chars[chars.count - 2] : nil
        let consonantY = last == "y" && beforeLast.map { !vowels.contains($0) } == true
        let stem = String(chars.dropLast())

        // -s, -es, -ies, -ves
        result.plural.insert(base + "s")
        if "sxz".contains(last) || base.hasSuffix("ch") || base.hasSuffix("sh") || (last == "o" && beforeLast.map { !vowels.contains($0) } == true) {
            result.plural.insert(base + "es")
        }
        if consonantY { result.plural.insert(stem + "ies") }
        if last == "f" { result.plural.insert(stem + "ves") }
        if base.hasSuffix("fe") { result.plural.insert(String(base.dropLast(2)) + "ves") }

        // -ed, -d, -ied, -ing
        if last == "e" {
            result.verbal.insert(base + "d")
            let keepsE = base.hasSuffix("ee") || base.hasSuffix("ye") || base.hasSuffix("oe")
            result.verbal.insert((keepsE ? base : stem) + "ing")
        } else {
            result.verbal.insert(base + "ed")
            result.verbal.insert(base + "ing")
        }
        if consonantY { result.verbal.insert(stem + "ied") }
        if base.hasSuffix("ie") { result.verbal.insert(String(base.dropLast(2)) + "ying") }
        if base.hasSuffix("ic") { result.verbal.insert(base + "ked"); result.verbal.insert(base + "king") }

        // -er, -est
        if last == "e" {
            result.comparative.insert(base + "r")
            result.comparative.insert(base + "st")
        } else {
            result.comparative.insert(base + "er")
            result.comparative.insert(base + "est")
        }
        if consonantY {
            result.comparative.insert(stem + "ier")
            result.comparative.insert(stem + "iest")
        }
        // The doubled final consonant of "stop" → "stopped", "big" → "bigger", and "quit" → "quitted" ("qu" is a consonant).
        let beforeVowel = chars.count >= 3 ? chars[chars.count - 3] : nil
        let consonantBeforeVowel = beforeVowel.map {
            !vowels.contains($0) || ($0 == "u" && chars.count >= 4 && chars[chars.count - 4] == "q")
        } == true
        if chars.count >= 3, !vowels.contains(last), !"wxy".contains(last), vowels.contains(chars[chars.count - 2]),
           consonantBeforeVowel || chars.count == 3 {
            let doubled = base + String(last)
            for suffix in ["ed", "ing"] { result.verbal.insert(doubled + suffix) }
            for suffix in ["er", "est"] { result.comparative.insert(doubled + suffix) }
        }
        return result
    }

    /// The kinds of redirect NOAD writes for an inflected form: "past of see", "plural form of …". Returns the label
    /// when the whole cross-reference is of that kind (not "variant of", "short for", "another term for").
    static func inflectionRedirectLabel(_ text: String) -> String? {
        let cleaned = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces).lowercased()
        let match = cleaned.firstMatch(of: #/^(?:(?:archaic|nonstandard|dialect|dated|informal|literary|rare|north american|british|us|chiefly [a-z ]+?)\s+)*(past and past participle|past participle|past tense|past|present participle|plural form|plural|comparative|superlative|(?:second|third)(?: person)? singular(?: present)?|gerund|-ing form)\s+of\s/#)
        return match.map { String($0.1) }
    }
}
