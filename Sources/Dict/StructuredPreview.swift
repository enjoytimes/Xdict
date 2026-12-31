import Foundation

/// Only complete top-level JSON string fields are shown provisionally. Final sense selection, history, and
/// fallback still require the entire validated object. Incomplete input keeps completed fields; known invalid
/// syntax or duplicate keys clears the preview. Incomplete JSON/Unicode strings are never shown.
enum StructuredPreview {
    struct Fields: Equatable {
        var meaning = ""
        var sentence = ""
        var isEmpty: Bool { meaning.isEmpty && sentence.isEmpty }
    }

    static func fields(in source: String) -> Fields {
        let units = Array(source.utf16)
        var i = 0
        // Set when what has arrived can't be JSON, however it goes on: a string can be cut off mid-way, never wrong.
        var invalid = false
        func spaces() { while i < units.count, [9, 10, 13, 32].contains(units[i]) { i += 1 } }
        func string() -> String? {
            guard i < units.count else { return nil }
            guard units[i] == 34 else { invalid = true; return nil }
            let start = i
            i += 1
            var escaped = false
            while i < units.count {
                let c = units[i]
                i += 1
                if escaped {
                    // Only these may follow a backslash: "\q" is wrong before the string ends.
                    guard Array(#""\/bfnrtu"#.utf16).contains(c) else { invalid = true; return nil }
                    escaped = false
                    continue
                }
                if c == 92 { escaped = true; continue }
                if c == 34 {
                    let json = String(utf16CodeUnits: Array(units[start..<i]), count: i - start)
                    let value = (try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])) as? String
                    if value == nil { invalid = true }
                    return value
                }
            }
            return nil
        }
        spaces()
        guard i < units.count, units[i] == 123 else { return Fields() }
        i += 1
        var fields = Fields()
        var keys = Set<String>()
        while i < units.count {
            spaces()
            if i < units.count, units[i] == 125 { return fields }
            guard let key = string() else { return invalid ? Fields() : fields }
            guard keys.insert(key).inserted else { return Fields() }
            spaces()
            guard i < units.count, units[i] == 58 else { return Fields() }
            i += 1
            spaces()
            guard i < units.count else { return fields }
            if units[i] == 34 {
                guard let value = string() else { return invalid ? Fields() : fields }
                if key == "meaning_zh", SenseSelection.containsChinese(value) { fields.meaning = value }
                if key == "sentence_zh", SenseSelection.containsChinese(value) { fields.sentence = value }
            } else {
                // These responses contain only scalar fields. Nested/unexpected values aren't previewed.
                guard ![91, 123].contains(units[i]) else { return Fields() }
                let start = i
                while i < units.count, units[i] != 44, units[i] != 125 { i += 1 }
                guard i < units.count else { return fields }
                let value = String(utf16CodeUnits: Array(units[start..<i]), count: i - start)
                guard (try? JSONSerialization.jsonObject(with: Data(value.utf8), options: [.fragmentsAllowed])) != nil else { return Fields() }
            }
            spaces()
            guard i < units.count else { return fields }
            if units[i] == 125 { return fields }
            guard units[i] == 44 else { return Fields() }
            i += 1
        }
        return fields
    }
}
