import Foundation

/// The Chinese translations in one English-to-Chinese article of the Oxford Chinese Dictionary: for each part-of-speech
/// block, the main-sense `trans` spans. Pinyin, example translations and everything outside the blocks (phrasal verbs,
/// idioms) are left out, and a block that only points elsewhere ("past tense of → leave") has none.
final class AppleGlossScanner: NSObject, XMLParserDelegate {
    struct Group: Equatable {
        var partOfSpeech: String
        var glosses: [String]
    }

    private struct Frame {
        var isBlock = false
        var isExample = false
        var capture: Kind?
    }

    private enum Kind { case pos, gloss }

    private var groups: [Group] = []
    private var frames: [Frame] = []
    private var blockDepth = 0
    private var exampleDepth = 0
    private var block = Group(partOfSpeech: "", glosses: [])
    private var posParts: [String] = []
    private var buffer = ""
    private var capturing: Kind?
    private var isEnglish = false
    private var failed = false

    enum Outcome: Equatable {
        case glosses([Group])
        /// A well-formed article of the Chinese-to-English side: it has no glosses to give.
        case notEnglish
        /// Not well-formed: the dictionary file is damaged or changed.
        case malformed
    }

    static func parse(_ payload: Data) -> Outcome {
        let scanner = AppleGlossScanner()
        let parser = XMLParser(data: payload)
        parser.delegate = scanner
        guard parser.parse(), !scanner.failed else { return .malformed }
        return scanner.isEnglish ? .glosses(scanner.groups.filter { !$0.glosses.isEmpty }) : .notEnglish
    }

    /// nil when the entry isn't well-formed or isn't an English-to-Chinese article.
    static func glosses(in payload: Data) -> [Group]? {
        if case let .glosses(groups) = parse(payload) { return groups }
        return nil
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { failed = true }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        var frame = Frame()
        defer { frames.append(frame) }
        if elementName == "d:entry" {
            isEnglish = (attributeDict["id"] ?? "").hasPrefix("e_")
            return
        }
        guard elementName == "span", let classes = attributeDict["class"] else { return }
        var isGramb = false, isEx = false, isPs = false, isTrans = false, isPinyin = false
        for token in classes.split(separator: " ") {
            switch token {
            case "gramb": isGramb = true
            case "exg": isEx = true
            case "ps": isPs = true
            case "trans": isTrans = true
            case "ty_pinyin": isPinyin = true
            default: break
            }
        }
        if isGramb, blockDepth == 0 {
            frame.isBlock = true
            blockDepth += 1
            block = Group(partOfSpeech: "", glosses: [])
            posParts = []
        }
        if isEx { frame.isExample = true; exampleDepth += 1 }
        guard blockDepth > 0, capturing == nil else { return }
        if isPs, exampleDepth == 0 { capturing = .pos; frame.capture = .pos; buffer = "" }
        else if isTrans, !isPinyin, exampleDepth == 0 { capturing = .gloss; frame.capture = .gloss; buffer = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturing != nil { buffer += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let frame = frames.popLast() else { return }
        if let kind = frame.capture {
            capturing = nil
            let text = buffer.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ",，;；")))
            switch kind {
            case .pos: if !text.isEmpty { posParts.append(text) }
            case .gloss: if !text.isEmpty, !block.glosses.contains(text) { block.glosses.append(text) }
            }
        }
        if frame.isExample { exampleDepth -= 1 }
        if frame.isBlock {
            blockDepth -= 1
            block.partOfSpeech = Self.abbreviation(posParts)
            groups.append(block)
        }
    }

    /// ECDICT's short labels ("n.", "v.", "adj."), so the model reads the same shape from either source.
    static func abbreviation(_ parts: [String]) -> String {
        // Whole words: "adverb" is not a verb.
        let words = Set(parts.joined(separator: " ").lowercased().split { !$0.isLetter }.map(String.init))
        let table: [(String, String)] = [
            ("noun", "n."), ("verb", "v."), ("adjective", "adj."), ("adverb", "adv."), ("preposition", "prep."),
            ("conjunction", "conj."), ("pronoun", "pron."), ("exclamation", "int."), ("interjection", "int."),
            ("determiner", "det."), ("abbreviation", "abbr."), ("prefix", "pref."), ("suffix", "suf."), ("numeral", "num."),
        ]
        var unique: [String] = []
        for (word, label) in table where words.contains(word) && !unique.contains(label) { unique.append(label) }
        return unique.isEmpty ? parts.joined(separator: ", ").lowercased() : unique.joined(separator: "/")
    }

    /// "n. 左边；左侧道路", one line per part of speech, at most `perGroup` glosses each.
    static func lines(_ groups: [Group], perGroup: Int = 6, maxGroups: Int = 5) -> [String] {
        var merged: [Group] = []
        for group in groups {
            if let i = merged.firstIndex(where: { $0.partOfSpeech == group.partOfSpeech }) {
                for gloss in group.glosses where !merged[i].glosses.contains(gloss) { merged[i].glosses.append(gloss) }
            } else {
                merged.append(group)
            }
        }
        return merged.prefix(maxGroups).map { group in
            let body = group.glosses.prefix(perGroup).joined(separator: "；")
            return group.partOfSpeech.isEmpty ? body : "\(group.partOfSpeech) \(body)"
        }
    }
}
