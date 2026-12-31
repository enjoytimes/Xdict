import Foundation

/// `Dict --apple-audit`: reads both Apple dictionaries end to end and reports whether this reader still understands
/// them: framing, XML, checksums, and that every key record lands on an entry (and every anchor on an element).
enum AppleAudit {
    private final class Silent: NSObject, XMLParserDelegate {
        var failed = false
        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { failed = true }
    }

    static func run() -> String {
        var report = ""
        let bundles = AppleBundle.locate([AppleBundle.noadIdentifier, AppleBundle.ocdIdentifier])
        for id in [AppleBundle.noadIdentifier, AppleBundle.ocdIdentifier] {
            guard let bundle = bundles[id] else { report += "\(id): not installed\n"; continue }
            report += "\(id) \(bundle.version) fields=\(bundle.keyFields.count) \(bundle.url.path)\n"
            do { report += try audit(bundle) } catch { report += "  FAILED: \(error)\n" }
        }
        return report
    }

    static func audit(_ bundle: AppleBundle, width: Int = ProcessInfo.processInfo.activeProcessorCount) throws -> String {
        let started = Date()
        // Keys first: which entry offsets and which anchors of which entry the bodies are then checked against.
        let keys = try AppleKeyText(url: bundle.keyTextURL, fieldCount: bundle.keyFields.count)
        let starts = keys.blockStarts
        let records = try AppleIndexBuilder.readKeys(bundle, width: width)
        var anchorsOf: [Int: [Int: Set<String>]] = [:]
        var anchored = 0
        for record in records {
            guard let id = record.anchorID else { continue }
            anchored += 1
            anchorsOf[record.chunk, default: [:]][record.offset, default: []].insert(id)
        }

        let body = try AppleBody(url: bundle.bodyURL)
        let chunks = try body.chunks()
        let lock = NSLock()
        var entries = 0, xmlFailures = 0, framingErrors = 0, badAnchor = 0
        var offsets: [Int: Set<Int>] = [:]
        AppleParallel.run(iterations: chunks.count, width: width) { i in
            let chunk = chunks[i]
            var count = 0, bad = 0, missing = 0
            var mine = Set<Int>()
            do {
                let raw = try body.inflate(chunk)
                try AppleBody.records(in: raw) { offset, payload in
                    count += 1
                    mine.insert(offset)
                    let delegate = Silent()
                    let parser = XMLParser(data: Data(payload))
                    parser.delegate = delegate
                    if !parser.parse() || delegate.failed { bad += 1 }
                    // The anchors some key names, in the entry that key addresses (not just somewhere in the chunk).
                    if let needed = anchorsOf[chunk.id]?[offset] {
                        var ids = Set<String>()
                        Self.collectIDs(payload, into: &ids)
                        missing += needed.subtracting(ids).count
                    }
                }
            } catch {
                lock.lock(); framingErrors += 1; lock.unlock()
            }
            lock.lock()
            entries += count; xmlFailures += bad; badAnchor += missing; offsets[chunk.id] = mine
            lock.unlock()
        }
        var report = "  chunks \(chunks.count), entries \(entries), xml failures \(xmlFailures), framing errors \(framingErrors)\n"
        let badAddress = records.filter { offsets[$0.chunk]?.contains($0.offset) != true }.count
        report += "  key blocks \(starts.count) (errors 0), records \(records.count), unresolved addresses \(badAddress), "
            + "anchored \(anchored), unresolved anchors \(badAnchor)\n"
        report += String(format: "  %.1f s\n", Date().timeIntervalSince(started))
        return report
    }

    /// The `id="…"` values in an entry, for checking that a key's anchor names something.
    private static func collectIDs(_ payload: UnsafeRawBufferPointer, into ids: inout Set<String>) {
        let needle = Array(" id=\"".utf8)
        var i = 0
        let n = payload.count
        while i + needle.count < n {
            if payload[i] == needle[0], payload[i + 1] == needle[1], payload[i + 2] == needle[2], payload[i + 3] == needle[3], payload[i + 4] == needle[4] {
                var j = i + 5
                while j < n, payload[j] != 0x22 { j += 1 }
                ids.insert(String(decoding: UnsafeRawBufferPointer(rebasing: payload[i + 5 ..< j]), as: UTF8.self))
                i = j
            } else {
                i += 1
            }
        }
    }

    static func build(to url: URL) -> String {
        let bundles = AppleBundle.locate([AppleBundle.noadIdentifier, AppleBundle.ocdIdentifier])
        guard let noad = bundles[AppleBundle.noadIdentifier] else { return "NOAD is not installed\n" }
        let started = Date()
        do {
            let stats = try AppleIndexBuilder.build(noad: noad, ocd: bundles[AppleBundle.ocdIdentifier], destination: url, progress: { fraction, note in
                FileHandle.standardError.write(Data(String(format: "%3.0f%% %@\n", fraction * 100, note).utf8))
            })
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return "\(stats)\nrels \(stats.relCounts.sorted { $0.key < $1.key })\n\(size / 1_000_000) MB, "
                + String(format: "%.1f s\n", Date().timeIntervalSince(started))
        } catch { return "FAILED: \(error)\n" }
    }

    static func words(index: URL, _ words: [String]) -> String {
        let bundles = AppleBundle.locate([AppleBundle.noadIdentifier, AppleBundle.ocdIdentifier])
        guard let noad = bundles[AppleBundle.noadIdentifier] else { return "NOAD is not installed\n" }
        do {
            let lexicon = try AppleLexicon(url: index, noad: noad, ocd: bundles[AppleBundle.ocdIdentifier])
            var out = ""
            let reference = try AppleReference(lexicon: lexicon)
            for word in words {
                let r = lexicon.resolution(word)
                out += "\(word): isWord \(lexicon.isWord(word)) known \(r.known) own \(r.ownStanding) bases \(r.bases.map { "\($0.title)/\($0.kind)" })"
                    + " phrases \(lexicon.phraseTemplates(containing: [word]).count) ocd \(lexicon.ocdAddresses(word).count)\n"
                out += "    glosses \(reference.glosses(word))\n"
            }
            return out
        } catch { return "FAILED: \(error)\n" }
    }
}
