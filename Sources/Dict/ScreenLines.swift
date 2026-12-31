import CoreGraphics
import CoreML
import Foundation
import Vision

/// A word Vision recognised, as a UTF-16 range of its line and its frame on screen.
struct RecognisedWord: Equatable {
    let range: NSRange
    let frame: CGRect
    /// For a hyphenated run, its parts' boxes as Vision gave them (left to right), when they look right; else empty.
    var partFrames: [CGRect] = []

    /// The same word, its range `offset` units along.
    func moved(by offset: Int) -> RecognisedWord {
        RecognisedWord(range: NSRange(location: range.location + offset, length: range.length), frame: frame, partFrames: partFrames)
    }
}

/// A line of text Vision recognised, in screen points with the origin at the top left (as Accessibility uses).
/// Its words are its runs of non-space characters, punctuation included.
struct RecognisedLine: Equatable {
    let text: String
    let frame: CGRect
    let words: [RecognisedWord]
}

/// What was read at a point on screen: the word, the sentence around it, and whether that sentence reaches the top
/// or bottom edge of the captured band (so a taller band could show more of it).
struct ScreenRead {
    let word: String
    let context: SentenceContext?
    var reachesTop = false
    var reachesBottom = false

    var runsPastBand: Bool { reachesTop || reachesBottom }

    /// Whether a taller band could show more: an edge of `band` the sentence reaches that isn't the window's own.
    func runsPast(_ band: CGRect, in window: CGRect) -> Bool {
        (reachesTop && band.minY > window.minY + 0.5) || (reachesBottom && band.maxY < window.maxY - 0.5)
    }
}

/// Reads text that exists only as pixels: Kindle draws its pages as images and exposes no text to Accessibility.
/// A band of the window under the pointer is captured (ScreenCaptureKit) and read on this Mac (Vision); nothing
/// leaves it. Needs the Screen Recording permission.
enum ScreenText {
    /// How far around a word's box the pointer still counts as on it.
    static let tolerance = CGSize(width: 3, height: 2)
    /// The height of the captured band, centred on the pointer: a few lines either way, enough for most sentences.
    static let bandHeight: CGFloat = 220

    // MARK: - Reading recognised lines

    /// The word under `point`, without the punctuation around it. Vision's box for a line can come back squashed
    /// (8 pt for 14 pt text) or reaching into the next line: each word is hit through the height of the page's usual
    /// line, centred on its box, and of the words hit, the one in the line whose middle is nearest wins, then the
    /// nearest across.
    static func word(at point: CGPoint, in lines: [RecognisedLine], isWord: (String) -> Bool = Reference.isWord) -> (line: Int, range: NSRange)? {
        let heights = lines.map(\.frame.height).sorted()
        let usual = heights.isEmpty ? 0 : heights[heights.count / 2]
        var best: (line: Int, range: NSRange, word: RecognisedWord, distance: (CGFloat, CGFloat))?
        for (i, line) in lines.enumerated() {
            for word in line.words {
                // At most twice its own height: on a page of big headings, a small word isn't hit from far away.
                let height = max(word.frame.height, min(usual, 2 * word.frame.height))
                let reach = CGRect(x: word.frame.minX, y: word.frame.midY - height / 2, width: word.frame.width, height: height)
                guard reach.insetBy(dx: -tolerance.width, dy: -tolerance.height).contains(point) else { continue }
                let distance = (abs(point.y - word.frame.midY), abs(point.x - word.frame.midX))
                if best == nil || distance < best!.distance { best = (i, word.range, word, distance) }
            }
        }
        guard let best else { return nil }
        let raw = (lines[best.line].text as NSString).substring(with: best.range)
        // Keep a line-end hyphen: it joins the word to the next line.
        let trailingHyphen = raw.hasSuffix("-") && raw.count > 1
        guard let edges = SelectedTerm.stripEdges(trailingHyphen ? String(raw.dropLast()) : raw) else { return nil }
        let length = best.range.length - edges.leading - edges.trailing
        let range = NSRange(location: best.range.location + edges.leading, length: length)
        return (best.line, part(of: range, in: lines[best.line].text as NSString, under: point, run: best.word, isWord: isWord))
    }

    /// Vision reads an em dash as a hyphen ("concentrated—especially" → "concentrated-especially", one run): a
    /// hyphenated run that isn't a word itself, made of words, gives the part under the pointer, placed by its share
    /// of the run's box. A compound that is a word ("well-known"), or has a part that isn't ("co-op"), stays whole.
    private static func part(of range: NSRange, in text: NSString, under point: CGPoint, run: RecognisedWord,
                             isWord: (String) -> Bool) -> NSRange {
        let word = text.substring(with: range)
        let parts = word.components(separatedBy: "-")
        let box = run.frame
        guard parts.count > 1, !isWord(word), parts.allSatisfy({ !$0.isEmpty && isWord($0) }), box.width > 0 else { return range }
        var ranges: [NSRange] = []
        var start = range.location
        for part in parts {
            ranges.append(NSRange(location: start, length: (part as NSString).length))
            start += (part as NSString).length + 1
        }
        // Each part's own box, when Vision gave them: the nearest.
        if run.partFrames.count == ranges.count {
            let nearest = run.partFrames.indices.min { abs(point.x - run.partFrames[$0].midX) < abs(point.x - run.partFrames[$1].midX) }!
            let inside = run.partFrames.firstIndex { $0.minX <= point.x && point.x < $0.maxX }
            return ranges[inside ?? nearest]
        }
        let at = run.range.location + Int((point.x - box.minX) / box.width * CGFloat(run.range.length))
        return ranges.first { at < NSMaxRange($0) } ?? ranges[ranges.count - 1]
    }

    /// The word or phrase under `hit` and the sentence around it, read in the column of lines it belongs to.
    static func read(_ hit: (line: Int, range: NSRange), in lines: [RecognisedLine], band: CGRect,
                     isWord: (String) -> Bool = Reference.isWord) -> ScreenRead? {
        let block = block(containing: hit.line, in: lines)
        guard let start = block.starts[hit.line] else { return nil }
        let range = joiningHyphenation(NSRange(location: start + hit.range.location, length: hit.range.length),
                                       in: block.text as NSString, isWord: isWord)
        return read(range, in: block, lines: lines, band: band, isWord: isWord)
    }

    /// How far from the pointer a copied word may be and still be taken for the selection.
    static let reach: CGFloat = 100

    /// After ⌘C: `copied`, at its occurrence nearest `point` (within `reach`), and the sentence around it.
    static func read(copied: String, near point: CGPoint, in lines: [RecognisedLine], band: CGRect,
                     isWord: (String) -> Bool = Reference.isWord) -> ScreenRead? {
        var best: (block: Block, range: NSRange, distance: CGFloat)?
        var seen = Set<Int>()
        for i in lines.indices where !seen.contains(i) {
            let block = block(containing: i, in: lines)
            seen.formUnion(block.starts.keys)
            // Found as on a page read whole: a word broken at a line end too ("inter-\nnational").
            for range in occurrences(of: copied, in: block.text) {
                // As near as its nearest word: a copy over two lines is under the pointer at either end.
                let distance = frames(of: range, in: block, lines: lines).map { frame in
                    hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
                }.min()
                guard let distance else { continue }
                if best == nil || distance < best!.distance { best = (block, range, distance) }
            }
        }
        guard let best, best.distance <= reach else { return nil }
        return read(best.range, in: best.block, lines: lines, band: band, isWord: isWord)
    }

    /// Every place `copied` is on a page read whole (an iPhone screenshot: nothing says where the selection was),
    /// with the sentence around it: top of the page first, each sentence once.
    static func reads(of copied: String, in lines: [RecognisedLine], band: CGRect,
                      isWord: (String) -> Bool = Reference.isWord) -> [ScreenRead] {
        var reads: [ScreenRead] = []
        var sentences = Set<String>()
        var seen = Set<Int>()
        for i in lines.indices.sorted(by: { (lines[$0].frame.minY, lines[$0].frame.minX) < (lines[$1].frame.minY, lines[$1].frame.minX) })
        where !seen.contains(i) {
            let block = block(containing: i, in: lines)
            seen.formUnion(block.starts.keys)
            for range in occurrences(of: copied, in: block.text) {
                guard let read = read(range, in: block, lines: lines, band: band, isWord: isWord) else { continue }
                let key = read.context?.sentence ?? read.word
                if sentences.insert(key).inserted { reads.append(read) }
            }
        }
        return reads
    }

    /// Whole-word occurrences of `word` in a block, a word broken at a line end included: by the break's hyphen
    /// ("inter-\nnational") or at its own ("well-\nknown"), both read either way. Ranges of the block's text.
    private static func occurrences(of word: String, in text: String) -> [NSRange] {
        let units = Array(text.utf16)
        func isLetter(_ i: Int) -> Bool { i >= 0 && i < units.count && Unicode.Scalar(units[i]).map(CharacterSet.letters.contains) == true }
        func joined(keepingHyphen: Bool) -> [NSRange] {
            var joined: [UInt16] = [], map: [Int] = []
            var i = 0
            while i < units.count {
                if units[i] == 45, i + 1 < units.count, units[i + 1] == 10, isLetter(i - 1), isLetter(i + 2) {
                    if keepingHyphen {
                        joined.append(45)
                        map.append(i)
                    }
                    i += 2
                    continue
                }
                joined.append(units[i])
                map.append(i)
                i += 1
            }
            map.append(units.count)
            return ContextCapture.looseOccurrences(of: word, in: String(utf16CodeUnits: joined, count: joined.count)).map {
                NSRange(location: map[$0.location], length: map[NSMaxRange($0) - 1] + 1 - map[$0.location])
            }
        }
        var found = joined(keepingHyphen: false)
        for range in joined(keepingHyphen: true) where !found.contains(range) { found.append(range) }
        return found.sorted { $0.location < $1.location }
    }

    private static func read(_ range: NSRange, in block: Block, lines: [RecognisedLine], band: CGRect,
                             isWord: (String) -> Bool) -> ScreenRead? {
        let selected = (block.text as NSString).substring(with: range)
        // A sentence reaching the top or bottom of the band may go on past it: the band's edge is cut if another
        // line (one line spacing on) would not have fitted inside it.
        let tops = block.order.map { lines[$0].frame.minY }.sorted()
        let height = block.order.first.map { lines[$0].frame.height } ?? 0
        let gaps = zip(tops, tops.dropFirst()).map { $1 - $0 }.filter { $0 > height / 2 }.sorted()
        let pitch = gaps.isEmpty ? 1.5 * height : gaps[gaps.count / 2]
        let top = tops.first ?? band.minY
        let bottom = block.order.map { lines[$0].frame.maxY }.max() ?? band.maxY
        // A line more: the line beyond the kept ones may have been dropped as cut by the edge (`unclipped`).
        let clippedStart = top - band.minY < pitch + height, clippedEnd = band.maxY - bottom < pitch + height
        var log: [String] = []
        var context = ContextCapture.sentence(in: block.text, around: range, selected: selected,
                                              clippedStart: clippedStart, clippedEnd: clippedEnd, isWord: isWord, log: &log)
        if let span = context?.span { context?.frame = spanFrame(of: span, in: block, lines: lines) }
        guard let word = context?.selected ?? SelectedTerm.lookupText(selected, isWord: isWord), !word.isEmpty else { return nil }
        // Whether the sentence is the block's first (or last): only then does a cut edge of the band cut it.
        let joined = ContextCapture.normalizedForSegmentation(block.text, isWord: isWord).0.trimmingCharacters(in: .whitespacesAndNewlines)
        let startsBlock = context.map { joined.hasPrefix(String($0.sentence.prefix(24))) } ?? false
        let endsBlock = context.map { joined.hasSuffix(String($0.sentence.suffix(24))) } ?? false
        return ScreenRead(word: word, context: context, reachesTop: clippedStart && startsBlock, reachesBottom: clippedEnd && endsBlock)
    }

    /// Band heights tried in turn while the sentence runs past the band; the window's own height comes last.
    static let bandHeights: [CGFloat] = [220, 660]

    /// Reads around `point`, capturing a taller band while the sentence found runs past the one captured: most
    /// sentences fit the first band, a long one costs another capture. Nothing read at the point is tried once more
    /// in the taller band: Vision can miss lines of one band, the one under the pointer among them, and read them in
    /// a band a few points off. Each capture is logged.
    static func readGrowing(around point: CGPoint, window: CGRect, capture: (CGRect) async throws -> [RecognisedLine],
                            read: ([RecognisedLine], CGRect) -> ScreenRead?) async throws -> (result: ScreenRead?, log: [String]) {
        var log: [String] = []
        var found: ScreenRead?
        var previous: CGRect?
        var retried = false
        let heights = bandHeights.filter({ $0 < window.height }) + [window.height]
        var next = 0
        var again: CGRect?
        while next < heights.count || again != nil {
            try Task.checkCancellation()
            let band: CGRect
            if let crop = again {
                band = crop
                again = nil
            } else {
                band = bandRect(height: heights[next], around: point.y, in: window)
                next += 1
            }
            guard !band.isEmpty, band != previous else { break }
            previous = band
            let started = Date()
            let lines: [RecognisedLine]
            do {
                lines = try await capture(band)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A taller capture that fails keeps what the shorter one read.
                guard found != nil else { throw error }
                log.append("screen: band \(Int(band.height)) pt failed: \(error)")
                break
            }
            let result = read(lines, band)
            let grows = result?.runsPast(band, in: window) ?? false
            log.append("screen: band \(Int(band.height)) pt, \(lines.count) lines in \(Int(Date().timeIntervalSince(started) * 1000)) ms"
                       + (result == nil ? ", nothing at the point" : grows ? ", sentence runs past it" : ""))
            guard let result else {
                if found == nil, !retried {
                    retried = true
                    // No taller band (the window is no taller than this one): the same place a few points in, a crop
                    // Vision sees differently.
                    let taller = next < heights.count ? bandRect(height: heights[next], around: point.y, in: window) : nil
                    if taller == nil || taller == band { again = band.insetBy(dx: 0, dy: min(6, band.height / 8)) }
                    continue
                }
                break
            }
            found = result
            if !grows { break }
        }
        return (found, log)
    }

    /// A band `height` tall around `y`, moved to stay inside `window`: near the window's top or bottom it starts or
    /// ends there instead of being cut short.
    static func bandRect(height: CGFloat, around y: CGFloat, in window: CGRect) -> CGRect {
        let height = min(height, window.height)
        let minY = min(max(y - height / 2, window.minY), window.maxY - height)
        return CGRect(x: window.minX, y: minY, width: window.width, height: height)
    }

    // MARK: - Columns

    /// AX text can join separate caption columns into one grammatical sentence. Reconstruct its rows from word
    /// bounds, then narrow only when another column actually sits beside the selected block. Missing geometry
    /// or an expired budget leaves the original text alone.
    static func columnWindow(in source: String, selection: NSRange, box: (NSRange) -> CGRect?,
                             timeLeft: () -> Bool = { true })
        -> (text: String, selection: NSRange, frame: (NSRange) -> CGRect?)? {
        let text = source as NSString
        guard selection.location >= 0, selection.length > 0, selection.location <= text.length,
              selection.length <= text.length - selection.location,
              text.length <= 4000 else { return nil }
        let ranges = columnWords.matches(in: source, range: NSRange(location: 0, length: text.length)).flatMap { word -> [NSRange] in
            // Chrome sometimes omits the space between blocks: "squeeze,The" or "and/orThe". Box each side
            // separately, otherwise that single token's rectangle itself bridges the columns.
            let cuts = [word.range.location] + columnBreaks.matches(in: source, range: word.range).map { $0.range.location }
                + [NSMaxRange(word.range)]
            return zip(cuts, cuts.dropFirst()).map { NSRange(location: $0, length: $1 - $0) }
        }
        guard ranges.count <= 250 else { return nil }
        var groups: [[(range: NSRange, frame: CGRect)]] = []
        for range in ranges {
            guard timeLeft(), let frame = box(range), !frame.isEmpty, !frame.isNull else { return nil }
            if let last = groups.last?.last {
                let overlap = min(last.frame.maxY, frame.maxY) - max(last.frame.minY, frame.minY)
                let gap = frame.minX - last.frame.maxX
                if overlap >= 0.5 * min(last.frame.height, frame.height), gap >= -1,
                   gap <= max(last.frame.height, frame.height) {
                    groups[groups.count - 1].append((range, frame))
                    continue
                }
            }
            groups.append([(range, frame)])
        }
        let starts = groups.map { $0[0].range.location }
        let lines: [RecognisedLine] = groups.map { group in
            let start = group[0].range.location
            let end = NSMaxRange(group.last!.range)
            return RecognisedLine(text: text.substring(with: NSRange(location: start, length: end - start)),
                                  frame: group.dropFirst().reduce(group[0].frame) { $0.union($1.frame) },
                                  words: group.map { RecognisedWord(range: NSRange(location: $0.range.location - start,
                                                                                  length: $0.range.length), frame: $0.frame) })
        }
        guard let hit = groups.indices.first(where: { starts[$0] <= selection.location &&
            NSMaxRange(selection) <= NSMaxRange(groups[$0].last!.range) }) else { return nil }
        let block = block(containing: hit, in: lines)
        let frame = block.order.reduce(CGRect.null) { $0.union(lines[$1].frame) }
        let beside = lines.indices.contains { i in
            guard block.starts[i] == nil else { return false }
            let other = lines[i].frame
            let gap = max(other.minX - frame.maxX, frame.minX - other.maxX)
            return gap > 0.5 * min(other.height, lines[hit].frame.height)
                && min(other.maxY, frame.maxY) > max(other.minY, frame.minY)
        }
        guard beside, let start = block.starts[hit] else { return nil }
        return (block.text, NSRange(location: start + selection.location - starts[hit], length: selection.length),
                { spanFrame(of: $0, in: block, lines: lines) })
    }

    private static let columnWords = try! NSRegularExpression(pattern: #"\S+"#)
    private static let columnBreaks = try! NSRegularExpression(pattern: #"(?<=[,;:!?)\]])(?=\p{L})|(?<=\p{Ll})(?=\p{Lu})"#)

    /// One column's lines joined in reading order: lines of a row with spaces, rows with line breaks (which
    /// `ContextCapture.sentence` reads as spaces, joining hyphenated words).
    struct Block {
        let text: String
        /// Where each line's text starts in `text`.
        let starts: [Int: Int]
        /// The lines, top to bottom.
        let order: [Int]
    }

    /// The lines in the same column as `line`, reached from it line by line: a fragment of the same row (Vision splits
    /// a line at wide gaps) or the next line up or down. A two-page spread's other page is too far across to count,
    /// and a blank line's worth of space ends a paragraph.
    static func block(containing line: Int, in lines: [RecognisedLine]) -> Block {
        // A line over two columns (a heading above a spread, a footer below it) touches both: it is no bridge
        // between them. Its neighbours, above and below, are what show the two columns.
        let spanning = Set(lines.indices.filter { i in
            let span = lines[i].frame.minX...lines[i].frame.maxX
            let row = lines.indices.filter { j in
                let distance = abs(lines[j].frame.midY - lines[i].frame.midY)
                return j != i && distance > 0.5 * lines[i].frame.height && distance <= 4 * lines[i].frame.height
            }
            // Gutters: a wide gap between two pieces of one row, under the line. Columns show one in two rows or more,
            // at the same place; a justified line's wide space is one row's alone, and the lines around it span nothing.
            // A piece needn't reach under the line itself: a centred heading can be narrower than its columns, whose
            // short last lines end before it begins (Dalio's MANAGING BAD DEBTS/DEFAULTS).
            var gutters: [(row: CGFloat, gap: ClosedRange<CGFloat>, left: Int, right: Int)] = []
            for a in row {
                for b in row where abs(lines[a].frame.midY - lines[b].frame.midY) < 0.5 * lines[a].frame.height
                    && lines[b].frame.minX - lines[a].frame.maxX > 2 * lines[a].frame.height {
                    gutters.append((lines[a].frame.midY, lines[a].frame.maxX...lines[b].frame.minX, a, b))
                }
            }
            // The line crosses the whole of the gap the rows share: a column's own line stops inside it. Both gaps
            // part the same two columns, their pieces on each side one above the other: a middle column's indented
            // line and short one leave gaps on its two sides that overlap under it.
            func above(_ a: Int, _ b: Int) -> Bool {
                lines[a].frame.minX < lines[b].frame.maxX && lines[b].frame.minX < lines[a].frame.maxX
            }
            return gutters.contains { g in
                gutters.contains { h in
                    // Rows apart by their own lines' height: a title can be twice as tall as the text under it.
                    let height = min(lines[g.left].frame.height, lines[h.left].frame.height)
                    guard abs(h.row - g.row) >= 0.5 * height, h.gap.overlaps(g.gap),
                          above(g.left, h.left), above(g.right, h.right) else { return false }
                    let shared = max(g.gap.lowerBound, h.gap.lowerBound)...min(g.gap.upperBound, h.gap.upperBound)
                    return span.lowerBound < shared.lowerBound && span.upperBound > shared.upperBound
                }
            }
        })
        // A piece starting with a bullet begins an item: never the same row as a piece before it, however close (a
        // column's long line can run up to the next column's bullet).
        func sameRow(_ i: Int, _ j: Int) -> Bool {
            let right = lines[i].frame.minX <= lines[j].frame.minX ? j : i
            return !startsWithBullet(lines[right].text) && sameRow(lines[i].frame, lines[j].frame)
        }
        // Two pieces of a row are one line only if the text runs across the gap between them: justified lines above
        // or below cross a wide space (40–100 pt for a few short words) however wide, never the gutter between
        // columns. A heading spanning the columns is no such evidence. With no lines near to tell, a gap no wider
        // than a line is tall joins (a space Vision split at); a wider one is two columns, or a label and its value.
        func sameRow(_ a: CGRect, _ b: CGRect) -> Bool {
            guard min(a.maxY, b.maxY) - max(a.minY, b.minY) >= 0.5 * min(a.height, b.height) else { return false }
            let (left, right) = a.minX <= b.minX ? (a, b) : (b, a)
            guard right.minX > left.maxX else { return true }
            let height = max(a.height, b.height)
            let near = lines.indices.filter { !spanning.contains($0) }.map { lines[$0].frame }.filter { f in
                let distance = abs(f.midY - (a.midY + b.midY) / 2)
                return distance > 0.5 * height && distance <= 3 * height && f.maxX >= left.maxX - height && f.minX <= right.minX + height
            }
            guard !near.isEmpty else { return right.minX - left.maxX <= height }
            return near.contains { $0.minX < left.maxX && $0.maxX > right.minX }
        }
        func overlapsAcross(_ a: CGRect, _ b: CGRect) -> Bool {
            min(a.maxX, b.maxX) - max(a.minX, b.minX) >= 0.3 * min(a.width, b.width)
        }
        // The page's own line spacing: the usual gap from a line to the next one under it. Loose spacing (a reader's
        // Kindle setting) leaves gaps taller than the text; only a gap well past the usual one ends a paragraph.
        // A short row with a larger gap and different height can be a heading above body text.
        // Too few lines to tell what is usual: a gap taller than the text does.
        let gaps: [CGFloat] = lines.indices.compactMap { i in
            lines.indices.filter { j in j != i && lines[j].frame.minY > lines[i].frame.midY && overlapsAcross(lines[i].frame, lines[j].frame) }
                .map { lines[$0].frame.minY - lines[i].frame.maxY }.min()
        }.filter { $0 >= 0 }.sorted()
        let usualGap: CGFloat? = gaps.count >= 3 ? gaps[gaps.count / 2] : nil
        func adjacent(_ a: CGRect, _ b: CGRect) -> Bool {
            let gap = max(a.minY, b.minY) - min(a.maxY, b.maxY)
            let usual = usualGap ?? 0
            let notablyLargerGap = usualGap != nil && gap > 1.5 * usual && gap > 0.5 * min(a.height, b.height)
            let upper = a.minY < b.minY ? a : b
            let lower = a.minY < b.minY ? b : a
            let distinctRow = max(upper.height, lower.height) > 1.15 * min(upper.height, lower.height) && upper.width < 0.85 * lower.width
            let limit = notablyLargerGap && distinctRow ? 0 : max(max(a.height, b.height), 1.5 * usual)
            return overlapsAcross(a, b) && gap >= -0.5 * min(a.height, b.height) && gap <= limit
        }
        var members: Set<Int> = [line]
        var queue = [line]
        while let i = queue.popLast() {
            for j in lines.indices where !members.contains(j) && !(spanning.contains(j) && j != line) {
                if sameRow(i, j) || (!spanning.contains(i) && adjacent(lines[i].frame, lines[j].frame)) {
                    members.insert(j)
                    queue.append(j)
                }
            }
        }
        // Rows top to bottom, fragments left to right.
        var rows: [[Int]] = []
        for i in members.sorted(by: { lines[$0].frame.midY < lines[$1].frame.midY }) {
            if let last = rows.last?.last, sameRow(last, i) || abs(lines[last].frame.midY - lines[i].frame.midY) < 2 {
                rows[rows.count - 1].append(i)
            } else {
                rows.append([i])
            }
        }
        var text = ""
        var starts: [Int: Int] = [:]
        var order: [Int] = []
        for (r, row) in rows.enumerated() {
            if r > 0 { text += "\n" }
            for (k, i) in row.sorted(by: { lines[$0].frame.minX < lines[$1].frame.minX }).enumerated() {
                if k > 0 { text += " " }
                starts[i] = (text as NSString).length
                text += lines[i].text
                order.append(i)
            }
        }
        return Block(text: text, starts: starts, order: order)
    }

    /// A word whose first part ends a line with a hyphen ("inter-" / "national", "well-" / "known") is the whole
    /// word: the range is widened over the line break in either direction. When both halves are standalone words and
    /// neither their hyphenated nor joined form is a word (e.g. an em dash at line end read as "-": "demeanor-\neven"),
    /// each half stays separate and any trailing hyphen is stripped, matching intra-line `part(of:)`.
    private static func joiningHyphenation(_ range: NSRange, in text: NSString, isWord: (String) -> Bool) -> NSRange {
        var start = range.location, end = NSMaxRange(range)
        func isLetter(_ i: Int) -> Bool {
            i >= 0 && i < text.length && Unicode.Scalar(text.character(at: i)).map(CharacterSet.letters.contains) == true
        }
        func joins(_ left: String, _ right: String) -> Bool {
            isWord("\(left)-\(right)") || isWord(left + right) || !(isWord(left) && isWord(right))
        }
        // Back: "inter-\n" before a word starting a line.
        if start >= 2, text.character(at: start - 1) == 10, text.character(at: start - 2) == 45, isLetter(start - 3) {
            var leftStart = start - 2
            while isLetter(leftStart - 1) { leftStart -= 1 }
            let left = text.substring(with: NSRange(location: leftStart, length: start - 2 - leftStart))
            var rightEnd = end
            if rightEnd > start, text.character(at: rightEnd - 1) == 45 { rightEnd -= 1 }
            let right = text.substring(with: NSRange(location: start, length: rightEnd - start))
            if joins(left, right) { start = leftStart }
        }
        // Forward: a word ending its line with a hyphen, whether or not the range already holds the hyphen.
        let hadTrailingHyphen = end > start && text.character(at: end - 1) == 45
        if !hadTrailingHyphen, end < text.length, text.character(at: end) == 45 { end += 1 }
        if end >= 2, text.character(at: end - 1) == 45, isLetter(end - 2), end < text.length, text.character(at: end) == 10, isLetter(end + 1) {
            var rightEnd = end + 1
            while isLetter(rightEnd) { rightEnd += 1 }
            let left = text.substring(with: NSRange(location: start, length: end - 1 - start))
            let right = text.substring(with: NSRange(location: end + 1, length: rightEnd - (end + 1)))
            if joins(left, right) {
                end = rightEnd
            } else {
                end -= 1
            }
        } else if end >= 1, text.character(at: end - 1) == 45 {
            end -= 1   // a hyphen after the word that doesn't continue on the next line stays out
        }
        return NSRange(location: start, length: end - start)
    }

    /// The box around a range's words on all the lines it runs over.
    static func spanFrame(of range: NSRange, in block: Block, lines: [RecognisedLine]) -> CGRect? {
        let frames = frames(of: range, in: block, lines: lines)
        return frames.dropFirst().reduce(frames.first) { $0?.union($1) }
    }

    /// The frames of the words a range touches, on all the lines it runs over.
    private static func frames(of range: NSRange, in block: Block, lines: [RecognisedLine]) -> [CGRect] {
        // In block offsets: a line after the range's start would put it at a negative offset in the line.
        block.starts.flatMap { line, start in
            lines[line].words.filter { word in
                max(start + word.range.location, range.location) < min(start + NSMaxRange(word.range), NSMaxRange(range))
            }.map(\.frame)
        }
    }

    /// Vision can read a row across a gutter as one line ("• Income grows in line • A ‘shift’ leads to a", five
    /// bulleted columns in Chrome). A line is split wherever a gap between its words is wider than its words are
    /// tall (spaces are a fraction of that), and before a bullet inside it; whether the pieces join again is `block`'s to decide, as for pieces
    /// Vision split itself: a justified line's wide space is run across by the lines around it, a gutter is not.
    /// List markers: a line or piece starting with one begins an item (see `ListMarker`).
    static func isBullet(_ c: Character) -> Bool { ListMarker.isMarker(c) }

    static func startsWithBullet(_ text: String) -> Bool {
        text.first.map(isBullet) == true
    }

    /// Whether a word inside a line is a marker that starts the next item: a strong glyph (`ListMarker.isStrongGlyph`), with an
    /// item after it (in the same word when Vision glued them, else in the next one).
    static func startsItemInside(_ word: String, next: String?) -> Bool {
        guard let first = word.unicodeScalars.first, ListMarker.isStrongGlyph(first) else { return false }
        let rest = word.unicodeScalars.dropFirst().drop { ListMarker.isInvisible($0) }
        return ListMarker.opensItem(rest.first ?? next?.unicodeScalars.first)
    }

    static func splitAtGutters(_ lines: [RecognisedLine]) -> [RecognisedLine] {
        lines.flatMap { line -> [RecognisedLine] in
            guard line.words.count > 1 else { return [line] }
            // A line read across columns can be as tall as two; its words are as tall as the text.
            let heights = line.words.map(\.frame.height).sorted()
            let height = heights[heights.count / 2]
            var groups: [[RecognisedWord]] = [[line.words[0]]]
            let text = line.text as NSString
            for k in 1 ..< line.words.count {
                let a = line.words[k - 1], b = line.words[k]
                // A bullet inside a line starts the next column's item, however close: a drawn marker with an item after it,
                // not "Press ■ to stop" or a sort arrow in a sentence.
                let after = k + 1 < line.words.count ? text.substring(with: line.words[k + 1].range) : nil
                let bullet = startsItemInside(text.substring(with: b.range), next: after)
                if bullet || b.frame.minX - a.frame.maxX > height { groups.append([b]) } else { groups[groups.count - 1].append(b) }
            }
            guard groups.count > 1 else { return [line] }
            // Each piece runs to the next one's first word, so text Vision gave no box for stays in its piece.
            return groups.indices.map { k in
                fragment(of: line, words: groups[k], from: k == 0 ? 0 : groups[k][0].range.location,
                         to: k == groups.count - 1 ? text.length : groups[k + 1][0].range.location)
            }
        }
    }

    /// The boxes Vision gives the parts of a hyphenated run, kept only when they look like parts: each narrower than
    /// the run, left to right, apart. Vision often answers with the whole run's box for a part (a 105 pt box for one
    /// "-", measured); then there are none, and a part is placed by counting characters.
    private static func partFrames(of run: NSRange, in candidate: VNRecognizedText, run frame: CGRect,
                                   onScreen: (CGRect) -> CGRect) -> [CGRect] {
        let text = candidate.string as NSString
        // Vision's own hyphens too (U+2010, U+2011), read as "-" in the line's text.
        let parts = text.substring(with: run).components(separatedBy: CharacterSet(charactersIn: "-\u{2010}\u{2011}"))
        guard parts.count > 1, parts.allSatisfy({ !$0.isEmpty }) else { return [] }
        var frames: [CGRect] = []
        var start = run.location
        for part in parts {
            let range = NSRange(location: start, length: (part as NSString).length)
            guard let swiftRange = Range(range, in: candidate.string), let box = try? candidate.boundingBox(for: swiftRange) else { return [] }
            frames.append(onScreen(box.boundingBox))
            start += range.length + 1
        }
        let apart = zip(frames, frames.dropFirst()).allSatisfy { $0.maxX <= $1.minX + 1 }
        return apart && frames.allSatisfy({ $0.width < 0.95 * frame.width }) ? frames : []
    }

    /// A possible OCR-misread citation after a terminal mark, never an ordinary alphanumeric word.
    private static let footnotePattern = try! NSRegularExpression(pattern: #"(?<=\p{L}[.!?。！？])(?:\[\d+\]|[!|Il]\d+\]?|\d+\])$"#)
    static func footnoteSuffix(in word: String) -> NSRange? {
        footnotePattern.firstMatch(in: word, range: NSRange(location: 0, length: (word as NSString).length))?.range
    }

    struct FootnoteMarker {
        let digits: String
        let frame: CGRect
    }

    private static let footnoteTokenPattern = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])\[\d+\](?![\p{L}\p{N}])"#)
    static func footnoteTokens(in text: String) -> [NSRange] {
        footnoteTokenPattern.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
    }

    /// Narrow a merged run only when a separate fast-Vision bracketed number is smaller and raised at its right edge.
    static func separatingFootnotes(in lines: [RecognisedLine], markers: [FootnoteMarker]) -> [RecognisedLine] {
        lines.map { line in
            var words: [RecognisedWord] = []
            let text = line.text as NSString
            for word in line.words {
                let run = text.substring(with: word.range) as NSString
                guard let suffix = footnoteSuffix(in: run as String) else { words.append(word); continue }
                let observed = run.substring(with: suffix)
                let digits = observed.filter(\.isNumber)
                let candidates = markers.filter { candidate in
                    let marker = candidate.frame
                    let agrees = digits == candidate.digits || observed.first == "1" && digits == "1" + candidate.digits
                    return agrees && !marker.isNull && !marker.isInfinite && marker.width > 0 && marker.height > 0 &&
                    marker.height < word.frame.height * 0.8 && marker.midY < word.frame.midY - word.frame.height * 0.08 &&
                    marker.minX > word.frame.minX + word.frame.width * 0.45 &&
                    marker.minX < word.frame.maxX && marker.maxX <= word.frame.maxX + word.frame.height * 0.3 &&
                    marker.maxY > word.frame.minY
                }
                guard candidates.count == 1, let marker = candidates.first?.frame else { words.append(word); continue }
                let prefix = NSRange(location: word.range.location, length: suffix.location)
                guard prefix.length > 0 else { words.append(word); continue }
                let frame = CGRect(x: word.frame.minX, y: word.frame.minY,
                                   width: max(1, marker.minX - word.frame.minX), height: word.frame.height)
                words.append(RecognisedWord(range: prefix, frame: frame))
            }
            return RecognisedLine(text: line.text, frame: line.frame, words: words)
        }
    }

    // MARK: - Tiles

    /// The widest image, in pixels, Vision is given at once. Over about 2,400 px it drops small text and its result
    /// swings with the crop: a 3,840 px band (a 1,920 pt window at 2×) read 17 lines where the same band in 2,200 px
    /// tiles read 40 (measured on a page in Chrome; XiaolaiDict measured the cliff between 2,400 and 2,600 px).
    static let maximumTileWidth = 2200
    /// How much neighbouring tiles share, in pixels: a word at the seam between their cores is whole in both.
    static let tileOverlap = 300

    /// Tiles across an image `width` px wide, evenly spaced, each at most `maximumTileWidth`, sharing at least
    /// `tileOverlap`; each keeps the words whose middle is in its `core`, the cores meeting in the middle of each
    /// overlap.
    static func tiles(width: Int) -> [(x: Int, width: Int, core: Range<Int>)] {
        guard width > maximumTileWidth else { return [(0, width, 0..<width)] }
        let count = Int((Double(width - tileOverlap) / Double(maximumTileWidth - tileOverlap)).rounded(.up))
        let starts = (0..<count).map { Int((Double($0) * Double(width - maximumTileWidth) / Double(count - 1)).rounded()) }
        let seams = zip(starts, starts.dropFirst()).map { ($0 + maximumTileWidth + $1) / 2 }
        let bounds = [0] + seams + [width]
        return starts.enumerated().map { i, x in (x, maximumTileWidth, bounds[i]..<bounds[i + 1]) }
    }

    /// The lines of a tile cut to the words whose middle is in `core` (screen points): a word cut by the tile's
    /// edge, or read again by the next tile, isn't this tile's.
    /// The lines of a tile cut to the words whose middle is in `core` (screen points), half-open so a word on a
    /// seam is one tile's; the `last` tile's core includes its end. A word cut by the tile's edge, or read again by
    /// the next tile, isn't this tile's. Text Vision gave no box for stays with the words around it.
    static func keeping(_ lines: [RecognisedLine], within core: Range<CGFloat>, last: Bool = false) -> [RecognisedLine] {
        lines.compactMap { line in
            let words = line.words.filter { core.lowerBound <= $0.frame.midX && ($0.frame.midX < core.upperBound || last && $0.frame.midX <= core.upperBound) }
            guard let first = words.first, let final = words.last else { return nil }
            let text = line.text as NSString
            return fragment(of: line, words: words,
                            from: first == line.words.first ? 0 : first.range.location,
                            to: final == line.words.last ? text.length : NSMaxRange(final.range))
        }
    }

    /// Part of `line`: its text from `start` to `end` (UTF-16), whitespace trimmed, with `words` moved into it.
    static func fragment(of line: RecognisedLine, words: [RecognisedWord], from start: Int, to end: Int) -> RecognisedLine {
        let text = line.text as NSString
        func isSpace(_ i: Int) -> Bool { Unicode.Scalar(text.character(at: i)).map(CharacterSet.whitespacesAndNewlines.contains) ?? false }
        var start = start, end = end
        while start < (words.first?.range.location ?? end), isSpace(start) { start += 1 }
        while end > (words.last.map { NSMaxRange($0.range) } ?? start), isSpace(end - 1) { end -= 1 }
        return RecognisedLine(text: text.substring(with: NSRange(location: start, length: end - start)),
                              frame: words.dropFirst().reduce(words[0].frame) { $0.union($1.frame) },
                              words: words.map { $0.moved(by: -start) })
    }

    /// The lines not cut by the capture's top or bottom edge: half a line is read as nonsense ("Tha Daflatianau,
    /// Nalau" off the bottom of a window). A line touching an edge is cut; so is one near it (within 0.8 of a line)
    /// and shorter than a line, since Vision boxes only what shows of it (its top, 6–8 pt short of the edge,
    /// measured). A whole line near an edge stays. A sentence running into the edge still grows the band, which
    /// reads the line whole.
    static func unclipped(_ lines: [RecognisedLine], in band: CGRect) -> [RecognisedLine] {
        let heights = lines.map(\.frame.height).sorted()
        let usual = heights.isEmpty ? 0 : heights[heights.count / 2]
        return lines.filter { line in
            let gap = min(line.frame.minY - band.minY, band.maxY - line.frame.maxY)
            return gap > 1 && !(gap < 0.8 * usual && line.frame.height < 0.85 * usual)
        }
    }

    /// Pieces of one row either side of a seam made one line again: the left one ending before the seam, the right
    /// one starting after it, no further apart than a space (0.6 of a line): a gutter at the seam, however narrow,
    /// keeps its columns apart, since nothing after this step could part them again.
    static func stitched(_ lines: [RecognisedLine], at seams: [CGFloat]) -> [RecognisedLine] {
        var lines = lines
        for seam in seams {
            var i = 0
            while i < lines.count {
                let left = lines[i]
                let height = left.frame.height
                let partner = lines.indices.filter { j in
                    let right = lines[j]
                    let overlap = min(left.frame.maxY, right.frame.maxY) - max(left.frame.minY, right.frame.minY)
                    let gap = right.frame.minX - left.frame.maxX
                    return j != i && left.frame.maxX <= seam + 2 && right.frame.minX >= seam - 2
                        && overlap >= 0.5 * min(height, right.frame.height) && gap >= -2 && gap <= 0.6 * max(height, right.frame.height)
                }.min { lines[$0].frame.minX < lines[$1].frame.minX }
                guard let j = partner else { i += 1; continue }
                let right = lines[j]
                let shift = (left.text as NSString).length + 1
                lines[i] = RecognisedLine(text: left.text + " " + right.text, frame: left.frame.union(right.frame),
                                          words: left.words + right.words.map { $0.moved(by: shift) })
                lines.remove(at: j)
                if j < i { i -= 1 }
            }
        }
        return lines
    }

    // MARK: - Recognising

    /// The lines Vision reads in `image`, a capture of `band` (screen points, origin top left).
    /// - Parameter known: words already known to be on the page (the iPhone's copied word). Given, the rest of the
    ///   text is read with language correction ("tarmers" → "farmers"), these words kept as they are.
    /// A comma or period under a closing quote (,” .”) has the shape of an "i" and is read as one, glued to the
    /// word before it ("difficult,”" → "difficulti"). An "i" ending a lowercase word that is a word without it and
    /// none with it goes back to a comma: whether a period was meant can't be told ("…,” Mary said" and "….” Then"
    /// look alike), and a comma at worst joins two sentences where a period could cut a sentence from its speaker.
    /// Names (capitalised), real words ending in i ("taxi") and the `known` words (the one the reader copied) are
    /// left alone. The line keeps its length, so the word boxes still fit.
    static func mendingQuotedPunctuation(_ line: String, isWord: (String) -> Bool, known: [String] = []) -> String {
        let text = NSMutableString(string: line)
        let kept = Set(known.flatMap { $0.lowercased().split(whereSeparator: \.isWhitespace).map(String.init) })
        for match in quoteReadAsI.matches(in: line, range: NSRange(location: 0, length: text.length)).reversed() {
            let stem = text.substring(with: match.range(at: 1))
            guard !kept.contains(stem + "i"), isWord(stem), !isWord(stem + "i") else { continue }
            text.replaceCharacters(in: NSRange(location: NSMaxRange(match.range) - 1, length: 1), with: ",")
        }
        return text as String
    }

    private static let quoteReadAsI = try! NSRegularExpression(pattern: #"(?<![\p{L}'’-])(\p{Ll}{3,})i(?=[\s”"’]|$)"#)

    enum VisionCPUFallbackError: Error, Equatable {
        case noStages
        case cpuUnavailable
    }

    #if os(macOS)
    private static let cpuFallbackLock = NSLock()
    private nonisolated(unsafe) static var latchedCPUFallback = false

    static var prefersCPUFallback: Bool {
        get { cpuFallbackLock.withLock { latchedCPUFallback } }
        set { cpuFallbackLock.withLock { latchedCPUFallback = newValue } }
    }
    #else
    static var prefersCPUFallback: Bool {
        get { false }
        set {}
    }
    #endif

    /// Bridges Swift Task cancellation to an in-flight synchronous `VNRequest` via `request.cancel()`.
    final class VisionCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var active: VNRequest?

        var isCancelled: Bool { lock.withLock { cancelled } }

        func cancel() {
            let request: VNRequest? = lock.withLock {
                cancelled = true
                let current = active
                active = nil
                return current
            }
            request?.cancel()
        }

        /// Registers `request` while `body` runs; throws `CancellationError` immediately if already cancelled.
        func withRequest<T>(_ request: VNRequest, _ body: () throws -> T) throws -> T {
            try lock.withLock {
                if cancelled { throw CancellationError() }
                active = request
            }
            defer {
                lock.withLock {
                    if active === request { active = nil }
                }
            }
            return try body()
        }
    }

    static func recognise(_ image: CGImage, band: CGRect, known: [String]? = nil,
                          isWord: (String) -> Bool = Reference.isWord,
                          forceCPU: Bool = false,
                          cancellation: VisionCancellation? = nil,
                          onCPUFallback: (() -> Void)? = nil) throws -> [RecognisedLine] {
        var preferCPU = forceCPU || prefersCPUFallback
        let tiles = tiles(width: image.width)
        guard tiles.count > 1 else {
            if cancellation?.isCancelled == true || Task.isCancelled { throw CancellationError() }
            return splitAtGutters(unclipped(try recogniseWhole(image, band: band, known: known, isWord: isWord,
                                                               preferCPU: &preferCPU, cancellation: cancellation,
                                                               onCPUFallback: onCPUFallback), in: band))
        }
        let scale = band.width / CGFloat(image.width)
        var lines: [RecognisedLine] = []
        for tile in tiles {
            if cancellation?.isCancelled == true || Task.isCancelled { throw CancellationError() }
            guard let crop = image.cropping(to: CGRect(x: tile.x, y: 0, width: tile.width, height: image.height)) else { continue }
            let part = CGRect(x: band.minX + CGFloat(tile.x) * scale, y: band.minY, width: CGFloat(tile.width) * scale, height: band.height)
            let core = (band.minX + CGFloat(tile.core.lowerBound) * scale)..<(band.minX + CGFloat(tile.core.upperBound) * scale)
            lines += keeping(unclipped(try recogniseWhole(crop, band: part, known: known, isWord: isWord,
                                                          preferCPU: &preferCPU, cancellation: cancellation,
                                                          onCPUFallback: onCPUFallback), in: part), within: core,
                             last: tile.core.upperBound == image.width)
        }
        let seams = tiles.dropFirst().map { band.minX + CGFloat($0.core.lowerBound) * scale }
        return splitAtGutters(stitched(lines, at: seams))
    }

    /// Whether an error represents cancellation from Swift concurrency or Vision (`VNErrorCode.requestCancelled`).
    static func isVisionCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == VNErrorDomain && ns.code == VNErrorCode.requestCancelled.rawValue
    }

    /// Selects a `.cpu` compute device for every stage Vision reports; throws if none are reported or any stage lacks CPU.
    static func cpuDevices(in stages: [VNComputeStage: [MLComputeDevice]]) throws -> [VNComputeStage: MLComputeDevice] {
        guard !stages.isEmpty else { throw VisionCPUFallbackError.noStages }
        var chosen: [VNComputeStage: MLComputeDevice] = [:]
        for (stage, devices) in stages {
            guard let cpu = devices.first(where: { if case .cpu = $0 { return true }; return false }) else {
                throw VisionCPUFallbackError.cpuUnavailable
            }
            chosen[stage] = cpu
        }
        return chosen
    }

    /// Runs `primary`, retrying with `fallback` on non-cancellation failures and remembering fallback preference.
    static func performWithFallback<T>(preferFallback: inout Bool,
                                       isCancelled: () -> Bool = { Task.isCancelled },
                                       primary: () throws -> T,
                                       fallback: () throws -> T,
                                       onFallbackSucceeded: () -> Void = {}) throws -> T {
        if isCancelled() { throw CancellationError() }
        if preferFallback { return try fallback() }
        do {
            return try primary()
        } catch {
            if isVisionCancellation(error) || isCancelled() { throw CancellationError() }
            let result = try fallback()
            preferFallback = true
            onFallbackSucceeded()
            return result
        }
    }

    /// Runs a Vision text recognition request, falling back to CPU compute devices if the default device
    /// (Neural Engine / E5RT) fails — a long-lived macOS process can hit E5RT errors on ANE after days of uptime.
    static func performTextRecognition(on image: CGImage, preferCPU: inout Bool,
                                       cancellation: VisionCancellation? = nil,
                                       onCPUFallback: (() -> Void)? = nil,
                                       configure: (VNRecognizeTextRequest) -> Void) throws -> [VNRecognizedTextObservation] {
        func run(cpuOnly: Bool) throws -> [VNRecognizedTextObservation] {
            let request = VNRecognizeTextRequest()
            configure(request)
            if cpuOnly {
                let stages = try request.supportedComputeStageDevices
                for (stage, cpu) in try cpuDevices(in: stages) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
            let perform: () throws -> Void = {
                try VNImageRequestHandler(cgImage: image).perform([request])
            }
            do {
                if let cancellation {
                    try cancellation.withRequest(request, perform)
                } else {
                    try perform()
                }
            } catch {
                if isVisionCancellation(error) || cancellation?.isCancelled == true || Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }
            return request.results ?? []
        }
        return try performWithFallback(
            preferFallback: &preferCPU,
            isCancelled: { cancellation?.isCancelled == true || Task.isCancelled },
            primary: { try run(cpuOnly: false) },
            fallback: { try run(cpuOnly: true) },
            onFallbackSucceeded: {
                prefersCPUFallback = true
                onCPUFallback?()
            }
        )
    }

    /// One image read by Vision at once, its lines as Vision gives them.
    private static func recogniseWhole(_ image: CGImage, band: CGRect, known: [String]?,
                                       isWord: (String) -> Bool,
                                       preferCPU: inout Bool,
                                       cancellation: VisionCancellation?,
                                       onCPUFallback: (() -> Void)?) throws -> [RecognisedLine] {
        let observations = try performTextRecognition(on: image, preferCPU: &preferCPU, cancellation: cancellation,
                                                      onCPUFallback: onCPUFallback) { request in
            request.recognitionLevel = .accurate
            // Otherwise book text is read as printed: the word under the pointer comes from this reading, and a corrected
            // word would not be the one on the page.
            request.usesLanguageCorrection = known != nil
            if let known { request.customWords = known }
            request.automaticallyDetectsLanguage = true
        }
        // Vision's boxes are normalized with the origin at the bottom left.
        func onScreen(_ box: CGRect) -> CGRect {
            CGRect(x: band.minX + box.minX * band.width, y: band.minY + (1 - box.maxY) * band.height,
                   width: box.width * band.width, height: box.height * band.height)
        }
        let runs = try NSRegularExpression(pattern: #"\S+"#)
        let lines: [RecognisedLine] = observations.compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            // Vision may read a printed hyphen as U+2010 or U+2011; the sentence code joins line breaks at "-".
            // Same length in UTF-16, so the candidate's ranges still apply.
            let text = mendingQuotedPunctuation(
                candidate.string.replacingOccurrences(of: "\u{2010}", with: "-").replacingOccurrences(of: "\u{2011}", with: "-"), isWord: isWord,
                known: known ?? [])
            let words: [RecognisedWord] = runs.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).compactMap {
                guard let range = Range($0.range, in: candidate.string), let box = try? candidate.boundingBox(for: range) else { return nil }
                let frame = onScreen(box.boundingBox)
                return RecognisedWord(range: $0.range, frame: frame, partFrames: partFrames(of: $0.range, in: candidate, run: frame, onScreen: onScreen))
            }
            return RecognisedLine(text: text, frame: onScreen(observation.boundingBox), words: words)
        }
        // Accurate Vision can merge a raised footnote into the preceding word and misread its brackets.
        // Only when such a run exists, ask fast Vision for the independent marker's geometry.
        guard lines.contains(where: { line in line.words.contains { word in
            footnoteSuffix(in: (line.text as NSString).substring(with: word.range)) != nil
        } }) else { return lines }
        let fastObservations: [VNRecognizedTextObservation]
        do {
            fastObservations = try performTextRecognition(on: image, preferCPU: &preferCPU, cancellation: cancellation,
                                                          onCPUFallback: onCPUFallback) { fast in
                fast.recognitionLevel = .fast
                fast.usesLanguageCorrection = false
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return lines
        }
        let markers: [FootnoteMarker] = fastObservations.flatMap { observation -> [FootnoteMarker] in
            guard let candidate = observation.topCandidates(1).first else { return [] }
            return footnoteTokens(in: candidate.string).compactMap { range in
                guard let span = Range(range, in: candidate.string), let box = try? candidate.boundingBox(for: span) else { return nil }
                let frame = onScreen(box.boundingBox)
                let whole = onScreen(observation.boundingBox)
                guard !frame.isNull, !frame.isInfinite, frame.width > 0, frame.height > 0,
                      frame.width <= whole.width + 1, frame.height <= whole.height + 1,
                      range.length == (candidate.string as NSString).length || frame.width < whole.width * 0.9 else { return nil }
                return FootnoteMarker(digits: candidate.string[span].filter(\.isNumber), frame: frame)
            }
        }
        return separatingFootnotes(in: lines, markers: markers)
    }
}
