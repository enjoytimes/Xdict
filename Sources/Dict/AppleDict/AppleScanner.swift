import Foundation

/// What the lexical index needs from one NOAD article: its headword, the sense group's parts of speech, whether it
/// defines anything or only points elsewhere ("past of see"), the inflections and variants it names, and its
/// derivatives, phrases and phrasal verbs. Definitions and examples are not kept.
struct AppleArticle {
    enum SubKind: Int { case derivative = 1, phrase, phrasalVerb, other }

    struct Inflection: Equatable { var label: String; var form: String }
    struct Variant: Equatable { var id: String; var text: String }
    struct Redirect: Equatable { var label: String; var targets: [String] }

    struct Sub {
        var id: String
        var kind: SubKind
        var title = ""
        var pos = ""
        var inflections: [Inflection] = []
        var variants: [Variant] = []
    }

    var ref = ""
    var title = ""
    var chunk = 0
    var offset = 0
    var pos: [String] = []
    var defined = false
    var inflections: [Inflection] = []
    var redirects: [Redirect] = []
    var crossReferences: [String] = []
    var variants: [Variant] = []
    var subs: [Sub] = []
    /// For each wanted anchor id found inside the article: the index in `subs` it belongs to, or -1 for the article.
    var anchorOwners: [String: Int] = [:]
}

final class AppleArticleScanner: NSObject, XMLParserDelegate {
    private struct Capture {
        enum Kind { case pos, xrg, inf, sy, variant, subTitle }
        var kind: Kind
        var id = ""
        var text = ""
        var targets: [String] = []
    }

    private struct Frame {
        /// What this element replaced, put back when it closes: sub-entries and their blocks may nest.
        var outerSub: Int?
        var outerBlock: AppleArticle.SubKind = .other
        var isBlock = false
        var isSubEntry = false
        var isEtym = false
        var isMainGroup = false
        var captured = false
    }

    private var article = AppleArticle()
    private let wanted: Set<String>
    private var frames: [Frame] = []
    private var captures: [Capture] = []
    private var currentSub: Int?
    private var blockKind: AppleArticle.SubKind = .other
    private var etymDepth = 0
    private var mainGroupDepth = 0
    private var lastLabel = ""
    private var failed = false

    private init(wanted: Set<String>) { self.wanted = wanted }

    /// nil when the entry isn't well-formed XML.
    static func scan(_ payload: Data, wanted: Set<String> = []) -> AppleArticle? {
        let scanner = AppleArticleScanner(wanted: wanted)
        let parser = XMLParser(data: payload)
        parser.delegate = scanner
        guard parser.parse(), !scanner.failed else { return nil }
        return scanner.article
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { failed = true }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        var frame = Frame()
        defer { frames.append(frame) }
        if elementName == "d:entry" {
            article.ref = attributeDict["id"] ?? ""
            article.title = attributeDict["d:title"] ?? ""
            return
        }
        if elementName == "a" {
            if let title = attributeDict["title"], let i = captures.lastIndex(where: { $0.kind == .xrg }) { captures[i].targets.append(title) }
            return
        }
        guard elementName == "span" else { return }

        var isSg = false, isPos = false, isDf = false, isXrg = false, isInf = false, isSy = false, isVariant = false, isLabel = false
        if let classes = attributeDict["class"] {
            for token in classes.split(separator: " ") {
                switch token {
                case "sg": isSg = true
                case "pos": isPos = true
                case "df": isDf = true
                case "xrg": isXrg = true
                case "inf": isInf = true
                case "sy": isSy = true
                case "v": isVariant = true
                case "l": isLabel = true
                case "etym": frame.isEtym = true
                case "subEntry": frame.isSubEntry = true
                case "t_derivatives": frame.isBlock = true; frame.outerBlock = blockKind; blockKind = .derivative
                case "t_phrases": frame.isBlock = true; frame.outerBlock = blockKind; blockKind = .phrase
                case "t_phrasalVerbs": frame.isBlock = true; frame.outerBlock = blockKind; blockKind = .phrasalVerb
                default: break
                }
            }
        }
        let id = attributeDict["id"]
        if frame.isSubEntry {
            article.subs.append(AppleArticle.Sub(id: id ?? "", kind: blockKind))
            frame.outerSub = currentSub
            currentSub = article.subs.count - 1
        }
        if let id, wanted.contains(id) { article.anchorOwners[id] = currentSub ?? -1 }
        if frame.isEtym { etymDepth += 1 }
        if isSg, currentSub == nil {
            frame.isMainGroup = true
            mainGroupDepth += 1
        }
        let inMain = currentSub == nil && mainGroupDepth > 0 && etymDepth == 0
        if isDf, inMain { article.defined = true }

        var capture: Capture?
        if isPos, currentSub != nil || inMain { capture = Capture(kind: .pos) }
        else if isXrg, inMain { capture = Capture(kind: .xrg) }
        else if isInf, etymDepth == 0 { capture = Capture(kind: .inf) }
        else if isSy, etymDepth == 0 { capture = Capture(kind: .sy) }
        else if isVariant, etymDepth == 0 { capture = Capture(kind: .variant, id: id ?? "") }
        else if isLabel, let s = currentSub, article.subs[s].title.isEmpty { capture = Capture(kind: .subTitle) }
        if let capture {
            captures.append(capture)
            frame.captured = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        for i in captures.indices { captures[i].text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let frame = frames.popLast() else { return }
        if frame.isEtym { etymDepth -= 1 }
        if frame.isMainGroup { mainGroupDepth -= 1 }
        if frame.captured, let capture = captures.popLast() { finish(capture) }
        if frame.isSubEntry { currentSub = frame.outerSub }
        if frame.isBlock { blockKind = frame.outerBlock }
    }

    private func finish(_ capture: Capture) {
        let text = capture.text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        switch capture.kind {
        case .pos:
            guard !text.isEmpty else { return }
            if let s = currentSub {
                if article.subs[s].pos.isEmpty { article.subs[s].pos = text }
            } else if !article.pos.contains(text) {
                article.pos.append(text)
            }
        case .xrg:
            if let label = AppleMorphology.inflectionRedirectLabel(text), !capture.targets.isEmpty {
                article.redirects.append(.init(label: label, targets: capture.targets))
            } else if !text.isEmpty {
                article.crossReferences.append(text)
            }
        case .sy:
            lastLabel = text
        case .inf:
            guard !text.isEmpty else { return }
            let inflection = AppleArticle.Inflection(label: lastLabel, form: text)
            if let s = currentSub { article.subs[s].inflections.append(inflection) } else { article.inflections.append(inflection) }
        case .variant:
            guard !text.isEmpty else { return }
            let variant = AppleArticle.Variant(id: capture.id, text: text)
            if let s = currentSub { article.subs[s].variants.append(variant) } else { article.variants.append(variant) }
        case .subTitle:
            if let s = currentSub, article.subs[s].title.isEmpty { article.subs[s].title = text }
        }
    }
}
