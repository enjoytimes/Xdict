import Compression
import Foundation
@testable import Dict

/// A miniature dictionary bundle written in the byte layout of Apple's (header, chunked zlib bodies, 8192-byte key
/// blocks), so the reader, the index and the manager are tested on machines that do not have the real dictionaries.
/// The real layout is pinned separately by tests that run only where the real dictionaries are installed.
struct SyntheticDictionary {
    struct Entry {
        var ref: String
        var title: String
        /// Everything inside the `<d:entry>` element.
        var inner: String

        var xml: String {
            "<d:entry xmlns:d=\"http://www.apple.com/DTDs/DictionaryService-1.0.rng\" id=\"\(ref)\" d:title=\"\(title)\" class=\"entry\">\(inner)</d:entry>"
        }
    }

    struct Key {
        var key: String
        /// Index into the entries.
        var entry: Int
        var headword = ""
        var title = ""
        var anchor = ""
        var flag = 0
    }

    var identifier: String
    var version = "1.0"
    var fieldCount = 5
    var entries: [Entry]
    var keys: [Key]
    var entriesPerChunk = 2

    static func zlib(_ bytes: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: bytes.count + 1024)
        let written = out.withUnsafeMutableBytes { dst in
            bytes.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        out.removeSubrange(written...)
        let adler = Zlib.adler32(bytes)
        return [0x78, 0x9C] + out + [UInt8(adler >> 24), UInt8(adler >> 16 & 255), UInt8(adler >> 8 & 255), UInt8(adler & 255)]
    }

    static func le32(_ v: Int) -> [UInt8] { (0 ..< 4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    static func le16(_ v: Int) -> [UInt8] { (0 ..< 2).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }

    /// The three files of a bundle.
    struct Files {
        var info: Data
        var body: Data
        var keyText: Data
    }

    /// Writes `Contents/{Info.plist, Resources/Body.data, Resources/KeyText.data}` under `directory`.
    @discardableResult
    func write(to directory: URL, name: String = "Synthetic.dictionary") throws -> AppleBundle {
        try write(files: try build(), to: directory, name: name)
    }

    @discardableResult
    func write(files: Files, to directory: URL, name: String = "Synthetic.dictionary") throws -> AppleBundle {
        let bundle = directory.appendingPathComponent(name)
        let resources = bundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try files.info.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try files.body.write(to: resources.appendingPathComponent("Body.data"))
        try files.keyText.write(to: resources.appendingPathComponent("KeyText.data"))
        return AppleBundle(url: bundle)!
    }

    func build() throws -> Files {

        let fieldNames = ["DCSKeyword", "DCSHeadword", "DCSEntryTitle", "DCSAnchor", "DCSSortKey", "DCSExtra"].prefix(fieldCount)
        let plist: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "CFBundleShortVersionString": version,
            "IDXDictionaryIndexes": [[
                "IDXIndexBigEndian": false,
                "IDXIndexDataFields": ["IDXVariableDataFields": fieldNames.map { ["IDXDataFieldName": $0, "IDXDataSizeLength": 2] }],
            ]],
        ]
        let info = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)

        // Body.data: header(64) + region length + padding up to 96, then chunks.
        var body = [UInt8](repeating: 0, count: 96)
        var addresses: [(chunk: Int, offset: Int)] = Array(repeating: (0, 0), count: entries.count)
        var index = 0
        while index < entries.count {
            let slice = entries[index ..< min(index + entriesPerChunk, entries.count)]
            var raw: [UInt8] = []
            for (i, entry) in slice.enumerated() {
                addresses[index + i] = (body.count - 64, raw.count)
                let payload = Array(entry.xml.utf8)
                raw += Self.le32(payload.count) + payload
            }
            let stream = Self.zlib(raw)
            body += Self.le32(stream.count + 8) + Self.le32(0) + Self.le32(raw.count) + stream
            index += entriesPerChunk
        }
        body.replaceSubrange(64 ..< 68, with: Self.le32(body.count - 64))
        let bodyData = Data(body)

        // KeyText.data: header(72), then one 8192-byte block per few groups.
        var groups: [[UInt8]] = []
        var i = 0
        while i < keys.count {
            var j = i
            while j < keys.count, keys[j].entry == keys[i].entry { j += 1 }
            var records: [UInt8] = []
            for key in keys[i ..< j] {
                let address = addresses[key.entry]
                var values = [key.key, key.headword, key.title, key.anchor] + Array(repeating: "", count: fieldCount - 4)
                values = Array(values.prefix(fieldCount))
                var record = Self.le32(address.offset) + Self.le32(address.chunk) + Self.le16(key.flag)
                for value in values {
                    let utf16 = Array(value.utf16)
                    record += Self.le16(utf16.count * 2) + utf16.flatMap { Self.le16(Int($0)) }
                }
                records += Self.le16(record.count) + record
            }
            groups.append(Self.le32(records.count + 4) + Self.le32(j - i) + records)
            i = j
        }
        var keyText = [UInt8](repeating: 0, count: 72)
        var start = 0
        while start < groups.count {
            // A block takes as many groups as still compress into 8 KB: tried in steps, not one group at a time.
            var end = min(start + 1, groups.count)
            while end < groups.count {
                let next = min(end + 8, groups.count)
                if Self.zlib(Array(groups[start ..< next].joined())).count <= 8192 - 8 { end = next } else { break }
            }
            while end > start + 1, Self.zlib(Array(groups[start ..< end].joined())).count > 8192 - 8 { end -= 1 }
            let stream = Self.zlib(Array(groups[start ..< end].joined()))
            precondition(stream.count <= 8192 - 8, "a single group does not fit a key block")
            var block = Self.le32(stream.count + 4) + Self.le32(0) + stream
            block += [UInt8](repeating: 0, count: 8192 - block.count)
            keyText += block
            start = end
        }
        return Files(info: info, body: bodyData, keyText: Data(keyText))
    }
}

/// A NOAD-shaped miniature: the cases the lexical index has to get right.
enum SyntheticNOAD {
    static func article(_ ref: String, _ title: String, pos: String = "verb", definition: String? = "a definition",
                        inflections: String = "", head: String = "", extra: String = "", redirect: String? = nil) -> SyntheticDictionary.Entry {
        let sense: String
        if let redirect {
            sense = "<span class=\"msDict\"><span class=\"xrg\">\(redirect)</span></span>"
        } else if let definition {
            sense = "<span class=\"msDict\"><span class=\"df\">\(definition)</span></span>"
        } else {
            sense = ""
        }
        return .init(ref: ref, title: title, inner: "<span class=\"hg\"><span class=\"hw\">\(title)</span>\(head)</span>"
            + "<span class=\"sg\"><span class=\"se1\"><span class=\"posg\"><span class=\"pos\"><span class=\"gp\">\(pos) </span></span>"
            + "\(inflections)</span>\(sense)</span></span>\(extra)")
    }

    static func xref(_ target: String) -> String {
        "<span class=\"xr\"><a href=\"x-dictionary:r:x:com.apple.dictionary.NOAD:\(target)\" title=\"\(target)\">\(target)1 </a></span>"
    }

    static func inflection(_ pairs: [(String, String)]) -> String {
        "<span class=\"infg\">" + pairs.map { "<span class=\"sy\">\($0.0) </span><span class=\"inf\">\($0.1)</span>" }.joined(separator: "; ") + "</span>"
    }

    static func subEntries(_ kind: String, _ items: [(id: String, title: String, pos: String, variants: [(String, String)])]) -> String {
        "<span class=\"subEntryBlock x_xo0 \(kind)\"><span class=\"gp\">LABEL </span>"
            + items.map { item in
                "<span id=\"\(item.id)\" class=\"subEntry x_xo1\"><span class=\"x_xoh\"><span role=\"text\" class=\"l\">\(item.title) </span>"
                    + item.variants.map { "<span class=\"vg\">(<span id=\"\($0.0)\" class=\"v\">\($0.1)</span>)</span>" }.joined()
                    + (item.pos.isEmpty ? "" : "<span class=\"posg\"><span class=\"pos\"><span class=\"gp\">\(item.pos) </span></span></span>") + "</span>"
                    + "<span id=\"\(item.id).d\" class=\"msDict\"><span class=\"df\">meaning</span></span></span>"
            }.joined() + "</span>"
    }

    /// Entries in a fixed order, `index` finds one by title (the first with it).
    static let entries: [SyntheticDictionary.Entry] = [
        // Its etymology points at another word the way an inflection redirect does; that is no base form of "allow".
        article("n_allow", "allow", extra: "<span class=\"etym\"><span class=\"xrg\">past of " + xref("allocate") + "</span></span>"),
        article("n_go", "go", inflections: inflection([("third singular present", "goes"), ("present participle", "going"), ("past", "went"), ("past participle", "gone")]),
                extra: subEntries("t_phrasalVerbs", [("n_go.1", "go on", "phrasal verb", []), ("n_go.2", "take care", "", [])])),
        article("n_see", "see"),
        article("n_saw1", "saw", pos: "noun"),
        article("n_saw2", "saw", definition: nil, redirect: "past of " + xref("see")),
        article("n_leave", "leave"),
        article("n_left1", "left", pos: "adjective"),
        article("n_left2", "left", definition: nil, redirect: "past and past participle of " + xref("leave")),
        article("n_sophisticate", "sophisticate"),
        article("n_sophisticated", "sophisticated", pos: "adjective",
                extra: subEntries("t_derivatives", [("n_soph.1", "sophisticatedly", "adverb", [])])),
        article("n_ice", "ice", pos: "noun",
                extra: subEntries("t_phrases", [("n_ice.1", "break the ice", "phrase", []),
                                                ("n_ice.2", "take something into account", "phrase", [("n_ice.2v", "take into account")])])),
        article("n_capek", "Čapek, Karel", pos: "proper noun"),
        article("n_democratize", "democratize", head: "<span class=\"vg\">(also <span id=\"n_dem.v\" class=\"v\">democratise</span>)</span>"),
        article("n_dumb", "dumb waiter", pos: "noun"),
        article("n_axis", "axis", pos: "noun", inflections: inflection([("plural", "axes")])),
        article("n_axe", "axe", pos: "noun"),
        article("n_ax", "ax", pos: "noun"),
        article("n_better", "better", pos: "adjective"),
        article("n_bet", "bet", pos: "verb"),
        article("n_abbot", "abbot", pos: "noun", extra: subEntries("t_derivatives", [("n_abbot.1", "abbotship", "noun", [])])),
        article("n_aae", "AAE", pos: "abbreviation", definition: nil, redirect: "another term for " + xref("African American English")),
        article("n_etc", "etc.", pos: "abbreviation"),
        article("n_st", "st.", pos: "abbreviation"), article("n_ed", "ed.", pos: "abbreviation"),
        // Words filed under articles of their own, with no key to the headword they come from.
        // NOAD marks a sense's own form as a variant: "(also greater)" on a sense of "great", "rules" under "rule".
        article("n_rule", "rule", pos: "noun/verb", head: "<span class=\"vg\">(<span id=\"n_rule.v\" class=\"v\">rules</span>)</span>"),
        article("n_great", "great", pos: "adjective", head: "<span class=\"vg\">(also <span id=\"n_great.v\" class=\"v\">greater</span>)</span>"),
        article("n_tight", "tight", pos: "adjective"),
        article("n_tights", "tights", pos: "plural noun"),
        article("n_unexpect", "unexpected", pos: "adjective"),
        // Look like a regular inflection of a headword, and are not.
        article("n_seed", "seed", pos: "noun/verb"), article("n_bed", "bed", pos: "noun/verb"), article("n_be", "be", pos: "verb"),
        article("n_offer", "offer", pos: "noun/verb"), article("n_off", "off", pos: "adverb/adjective"),
        article("n_stilted", "stilted", pos: "adjective"), article("n_stilt", "stilt", pos: "noun/verb"),
        article("n_quick", "quick", pos: "adjective"), article("n_quickly", "quickly", pos: "adverb"),
        article("n_grade", "grade crossing", pos: "noun"),
    ]

    static func index(_ title: String, nth: Int = 0) -> Int {
        entries.indices.filter { entries[$0].title == title }[nth]
    }

    static var keys: [SyntheticDictionary.Key] {
        func k(_ key: String, _ title: String, nth: Int = 0, anchor: String = "", headword: String = "") -> SyntheticDictionary.Key {
            .init(key: key, entry: index(title, nth: nth), headword: headword, anchor: anchor.isEmpty ? "" : "xpointer(//*[@id='\(anchor)'])")
        }
        return [
            k("allow", "allow"), k("allows", "allow"), k("allowed", "allow"), k("allowing", "allow"),
            k("go", "go"), k("goes", "go"), k("going", "go"), k("went", "go"), k("gone", "go"), k("go on", "go", anchor: "n_go.1"),
            k("see", "see"), k("saw", "saw"), k("saw", "saw", nth: 1), k("leave", "leave"), k("left", "left"), k("left", "left", nth: 1),
            k("sophisticate", "sophisticate"), k("sophisticated", "sophisticate"), k("sophisticated", "sophisticated"), k("sophisticatedly", "sophisticated", anchor: "n_soph.1"),
            k("ice", "ice"), k("break the ice", "ice", anchor: "n_ice.1"), k("take something into account", "ice", anchor: "n_ice.2"),
            k("take into account", "ice", anchor: "n_ice.2v"),
            k("čapek", "Čapek, Karel"), k("capek", "Čapek, Karel"),
            k("democratize", "democratize"), k("democratise", "democratize", anchor: "n_dem.v"), k("democratising", "democratize"),
            k("dumb waiter", "dumb waiter"), k("dumbwaiter", "dumb waiter"),
            k("axis", "axis"), k("axes", "axis"), k("axe", "axe"), k("axes", "axe"), k("ax", "ax"), k("axes", "ax"),
            k("better", "better"), k("bet", "bet"), k("better", "bet"),
            k("abbot", "abbot"), k("abbotship", "abbot", anchor: "n_abbot.1"), k("abbotships", "abbot", anchor: "n_abbot.1"),
            k("aae", "AAE"), k("etc.", "etc."), k("st.", "st."), k("ed.", "ed."),
            k("rule", "rule"), k("rules", "rule", anchor: "n_rule.v"), k("great", "great"), k("greater", "great"), k("tight", "tight"),
            k("tights", "tights"), k("unexpected", "unexpected"),
            k("see", "see", nth: 0), k("seed", "seed"), k("bed", "bed"), k("be", "be"), k("offer", "offer"), k("off", "off"),
            k("stilted", "stilted"), k("stilt", "stilt"), k("quick", "quick"), k("quickly", "quickly"),
            k("grade crossing", "grade crossing"), k("take care", "go", anchor: "n_go.2"), k("taking care", "go", anchor: "n_go.2"),
        ]
    }

    private static let built: [Int: SyntheticDictionary.Files] = Dictionary(uniqueKeysWithValues: [5, 6].map { fields in
        (fields, try! SyntheticDictionary(identifier: AppleBundle.noadIdentifier, version: "9.9", fieldCount: fields, entries: entries, keys: keys).build())
    })

    /// Built once for the whole run: dozens of tests write it, and compressing it each time slowed the others.
    static func write(to directory: URL, fieldCount: Int = 5) throws -> AppleBundle {
        try SyntheticDictionary(identifier: AppleBundle.noadIdentifier, version: "9.9", fieldCount: fieldCount, entries: [], keys: [])
            .write(files: built[fieldCount]!, to: directory, name: "NOAD.dictionary")
    }
}

/// An Oxford Chinese Dictionary-shaped miniature: English articles (id `e_`), a redirect one, and a Chinese one.
enum SyntheticOCD {
    static func english(_ ref: String, _ title: String, groups: [(pos: String, glosses: [String])], example: String? = nil) -> SyntheticDictionary.Entry {
        let blocks = groups.map { group in
            "<span class=\"gramb\"><span class=\"x_xdh\"><span class=\"ps\">\(group.pos) </span></span>"
                + group.glosses.map { "<span class=\"semb\"><span class=\"trgg\"><span class=\"trg\"><span class=\"trans\">\($0) </span><span class=\"trans ty_pinyin\">pin yin</span></span></span>"
                    + (example.map { "<span class=\"exg\"><span class=\"ex\">an example</span><span class=\"trg\"><span class=\"trans\">\($0)</span></span></span>" } ?? "")
                    + "</span>" }.joined() + "</span>"
        }.joined()
        return .init(ref: ref, title: title, inner: "<span class=\"hwg\"><span class=\"hw\">\(title)</span></span>\(blocks)")
    }

    static let entries: [SyntheticDictionary.Entry] = [
        english("e_allow", "allow", groups: [("transitive verb", ["允许", "准许"])], example: "不要乱写"),
        english("e_left1", "left", groups: [("past tense", [])]),
        english("e_left2", "left", groups: [("noun", ["左边"]), ("adjective", ["左边的"])]),
        .init(ref: "z_run", title: "跑", inner: "<span class=\"hw\">跑</span>"),
        english("e_stale", "stale", groups: [("adjective", ["不新鲜的", "陈腐的"])]),
    ]

    static var keys: [SyntheticDictionary.Key] {
        [
            .init(key: "allow", entry: 0, flag: 32), .init(key: "allowing", entry: 0, headword: "allow", flag: 32),
            .init(key: "left", entry: 1, headword: "leave", flag: 32), .init(key: "left", entry: 2, flag: 32),
            .init(key: "pao", entry: 3, flag: 0), .init(key: "stale", entry: 4, flag: 32),
        ]
    }

    private static let built = try! SyntheticDictionary(identifier: AppleBundle.ocdIdentifier, version: "8.8", fieldCount: 6, entries: entries,
                                                        keys: keys).build()

    static func write(to directory: URL) throws -> AppleBundle {
        try SyntheticDictionary(identifier: AppleBundle.ocdIdentifier, version: "8.8", fieldCount: 6, entries: [], keys: [])
            .write(files: built, to: directory, name: "OCD.dictionary")
    }
}
