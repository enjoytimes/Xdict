import AppKit
import ApplicationServices
import NaturalLanguage

/// What ⌥D captured: the selected text and, when the app exposes it, the sentence it sits in.
struct SelectionCapture {
    let text: String
    let context: SentenceContext?
    /// How the text was read, for the diagnostics menu item.
    let diagnostics: String
    /// Why no sentence could be read, when that is worth telling the reader.
    var failure: CaptureFailure? = nil
}

extension CaptureFailure {
    init?(_ error: AXError) {
        switch error {
        case .apiDisabled: self = .permission
        case .cannotComplete: self = .unresponsive
        default: return nil
        }
    }
}

/// Reads the sentence around the selection through the Accessibility API, off the main thread.
/// Every call is bounded by a messaging timeout; anything unexpected yields no context rather than a guess.
extension ContextCapture {
    /// Characters read on each side of the selection before cutting out its sentence.
    static let neighborhood = 800

    /// Per request: Safari repainting a fresh selection can take longer than half a second.
    static let requestTimeout: Float = 1.0
    /// For the whole capture; the slower searches (ancestors, window) are skipped once it is spent.
    static let captureBudget: TimeInterval = 2.5

    static func capture() async -> (text: String, context: SentenceContext?, log: [String], failure: CaptureFailure?)? {
        let provider = Reference.current
        return await Task.detached(priority: .userInitiated) { Reference.pin(provider) { captureSync() } }.value
    }

    private static func captureSync() -> (text: String, context: SentenceContext?, log: [String], failure: CaptureFailure?)? {
        var log: [String] = []
        let deadline = Date().addingTimeInterval(captureBudget)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, requestTimeout)
        var focusedValue: CFTypeRef?
        let focusError = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedValue)
        let failure = CaptureFailure(focusError)
        if let failure { log.append("failure: \(failure)") }

        var appElement: AXUIElement?
        var inCodeEditor = false
        if let app = NSWorkspace.shared.frontmostApplication {
            log.append("app: \(app.bundleIdentifier ?? "?")")
            inCodeEditor = isCodeEditor(app.bundleIdentifier)
            appElement = AXUIElementCreateApplication(app.processIdentifier)
            if enableChromiumAccessibility(pid: app.processIdentifier, log: &log) {
                // Chromium builds its tree asynchronously after being asked; give it a moment the first time.
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        // Chrome doesn't always answer the system-wide focus query; asking the app itself does.
        var focused: AXUIElement? = focusedValue.flatMap(element(from:))
        if focused == nil, let appElement {
            AXUIElementSetMessagingTimeout(appElement, requestTimeout)
            focused = attribute(appElement, kAXFocusedUIElementAttribute)
            log.append("focus via app element: \(focused == nil ? "none" : "ok")")
        }
        guard let focused else {
            log.append("no focused element")
            // Safari's PDF view reports no focus; the selection is still on one of its line elements.
            if let found = selectionInWindow(deadline: deadline, log: &log) { return (found.text, found.context, log, nil) }
            return ("", nil, log, failure)
        }
        AXUIElementSetMessagingTimeout(focused, requestTimeout)
        log.append("focused role: \(attribute(focused, kAXRoleAttribute) as String? ?? "?")")

        // Never read around a password field.
        if attribute(focused, kAXSubroleAttribute) as String? == kAXSecureTextFieldSubrole {
            log.append("secure text field")
            return ("", nil, log, nil)
        }
        // Chrome's web area answers the plain selection but not the text around it, so a plain result without
        // a sentence still tries text markers before settling for the bare selection.
        let plain = plainText(focused, code: inCodeEditor, log: &log)
        if let plain, plain.context != nil { return (plain.text, plain.context, log, nil) }
        // In a code editor a word without a sentence was read in code; the web path would only find the code again.
        if inCodeEditor, let plain { return (plain.text, nil, log, nil) }
        if let web = webText(focused, deadline: deadline, log: &log), web.context != nil || plain == nil {
            return (web.text, web.context, log, web.context == nil ? failure : nil)
        }
        // Focus without a selection (a PDF view's container, a toolbar): look for the selection in the window.
        if plain == nil, let found = selectionInWindow(deadline: deadline, log: &log) {
            return (found.text, found.context, log, nil)
        }
        if let plain { return (plain.text, nil, log, failure) }
        log.append("no AX text")
        return ("", nil, log, failure)
    }

    // MARK: - Plain text controls (native apps, many PDF viewers)

    /// Editors whose text is source code, where the sentence comes from the comment or string around the word.
    static func isCodeEditor(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        let editors = ["com.microsoft.vscode", "com.vscodium", "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf",
                       "dev.zed.zed", "com.apple.dt.xcode", "com.sublimetext", "com.jetbrains.", "com.google.android.studio",
                       "com.panic.nova", "com.barebones.bbedit"]
        return editors.contains { id.hasPrefix($0) }
    }

    private static func plainText(_ element: AXUIElement, code: Bool = false, log: inout [String]) -> (text: String, context: SentenceContext?)? {
        guard let selected: String = attribute(element, kAXSelectedTextAttribute),
              !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            log.append("plain: no selected text")
            return nil
        }
        let role: String? = attribute(element, kAXRoleAttribute)
        let reported = (attribute(element, kAXSelectedTextRangeAttribute) as AXValue?).flatMap(cfRange)
        let count = (attribute(element, kAXNumberOfCharactersAttribute) as NSNumber?)?.intValue
        guard trustsFocusedSelection(role: role, range: reported, characters: count) else {
            log.append("plain: selection on \(role ?? "?") is not in its text")
            return nil
        }
        if let ranges: [AXValue] = attribute(element, kAXSelectedTextRangesAttribute), ranges.count > 1 {
            log.append("plain: \(ranges.count) disjoint selections")
            return (selected, nil)
        }
        guard let selection = reported else {
            log.append("plain: no selected range")
            return (selected, nil)
        }
        var total = count ?? Int.max
        guard let (start, initialEnd) = readWindow(selection: selection, total: total, neighborhood: neighborhood) else {
            log.append("plain: selection \(selection.location)+\(selection.length) outside the text (\(total == Int.max ? "?" : String(total)))")
            return (selected, nil)
        }
        var end = initialEnd
        var window: String?
        var request = CFRange(location: start, length: max(0, end - start))
        if let requestValue = AXValueCreate(.cfRange, &request) {
            window = parameterized(element, kAXStringForRangeParameterizedAttribute, requestValue)
        }
        if window?.isEmpty == true { window = nil }
        if window == nil, let value: String = attribute(element, kAXValueAttribute) {
            let ns = value as NSString
            if count == nil {
                total = ns.length
                end = min(end, ns.length)
            }
            if selection.location + selection.length <= ns.length, start <= end, end <= ns.length {
                window = ns.substring(with: NSRange(location: start, length: end - start))
            }
        }
        guard let window else {
            log.append("plain: selection \(selection.location)+\(selection.length), no surrounding text")
            return (selected, nil)
        }
        let local = NSRange(location: selection.location - start, length: selection.length)
        log.append("plain: selection \(selection.location)+\(selection.length), window \(window.utf16.count)")
        if code {
            guard let prose = CodeProse.narrow(window, selection: local, clippedStart: start > 0) else {
                log.append("code: selection is in code, a credential, or a docstring the window may misread")
                return (selected, nil)
            }
            log.append("code: \(prose.text.utf16.count)-char comment or string")
            return (selected, sentence(in: prose.text, around: prose.selection, selected: selected,
                                       clippedStart: start > 0 && prose.touchesStart,
                                       clippedEnd: end < total && prose.touchesEnd, log: &log))
        }
        var context = sentence(in: window, around: local, selected: selected,
                               clippedStart: start > 0, clippedEnd: end < total, log: &log)
        if let span = context?.span { context?.frame = bounds(of: NSRange(location: start + span.location, length: span.length), in: element) }
        return (selected, context)
    }

    /// The box of `range` of an element's text, on all the lines it runs over.
    static func bounds(of range: NSRange, in element: AXUIElement) -> CGRect? {
        var request = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &request),
              let value: AXValue = parameterized(element, kAXBoundsForRangeParameterizedAttribute, rangeValue) else { return nil }
        return screenFrame(value)
    }

    /// A box an app answered, if it is one: some answer an empty one, or one at the origin, for text off screen.
    static func screenFrame(_ value: AXValue) -> CGRect? {
        var frame = CGRect.zero
        guard AXValueGetValue(value, .cgRect, &frame), frame.width > 0, frame.height > 0, frame.origin != .zero else { return nil }
        return frame
    }

    /// The range to read around a selection, or nil when the app reported one outside its own text (stale
    /// ranges, NSNotFound): reading with it would ask for a negative length.
    static func readWindow(selection: CFRange, total: Int, neighborhood: Int) -> (start: Int, end: Int)? {
        guard selection.location >= 0, selection.length >= 0, selection.location <= total,
              selection.length <= total - selection.location else { return nil }
        let selectionEnd = selection.location + selection.length
        let start = max(0, selection.location - neighborhood)
        let end = selectionEnd > total - neighborhood ? total : selectionEnd + neighborhood
        return (start, end)
    }

    // MARK: - Web content (Safari/WebKit, Chrome/Chromium) through text markers

    private static func webText(_ focused: AXUIElement, deadline: Date, log: inout [String]) -> (text: String, context: SentenceContext?)? {
        // The selection's marker range lives on the web area, which may be an ancestor of the focused element.
        // Keyboard focus can sit in a page's search box while the selection is in the article (Chrome on
        // merriam-webster.com): an empty selection on the way up is skipped until the web area answers.
        var element: AXUIElement? = focused
        var found: (host: AXUIElement, range: AnyObject, text: String)?
        // Bounded by the capture's budget, as each request is: fifteen slow ancestors would otherwise hold the next ⌥D.
        for _ in 0..<15 {
            let left = deadline.timeIntervalSinceNow
            guard let current = element, left > 0 else { break }
            AXUIElementSetMessagingTimeout(current, min(requestTimeout, Float(left)))
            if let range: AnyObject = attribute(current, "AXSelectedTextMarkerRange"),
               let text: String = parameterized(current, "AXStringForTextMarkerRange", range),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                found = (current, range, text)
                break
            }
            if attribute(current, kAXRoleAttribute) as String? == "AXWebArea" { break }
            element = attribute(current, kAXParentAttribute)
        }
        if found == nil, Date() < deadline {
            // Focus may be outside the page entirely (Chrome's address bar): look for web areas in the window.
            found = selectionInWindowWebAreas(log: &log)
        }
        guard let (host, markerRange, selected) = found else {
            log.append("web: no selected text in focused element or any web area")
            return nil
        }
        log.append("web: selection on \(attribute(host, kAXRoleAttribute) as String? ?? "?")")
        guard let startMarker = start(of: markerRange, host: host) else {
            log.append("web: no start marker")
            return (selected, nil)
        }
        return (selected, webContext(host: host, at: startMarker, plus: 0, selected: selected, deadline: deadline, log: &log))
    }

    /// Structural boundaries take precedence over paragraph recovery and visual column inference.
    enum WebAncestorStep {
        case read, row, stop

        init(role: String?) {
            switch role {
            case "AXWebArea", "AXTable": self = .stop
            case "AXRow": self = .row
            default: self = .read
            }
        }

        /// A row remains a boundary even when its text is empty, unavailable, or cannot be cut.
        var stopsClimbing: Bool { self != .read }
    }

    struct WebCandidateState {
        var partial: SentenceContext?

        mutating func accept(_ context: SentenceContext?) -> SentenceContext? {
            guard let context else { return nil }
            // Inline elements may stop a range at either end of a sentence.
            if isWholeInPart(context.sentence) { return context }
            if partial == nil || context.sentence.count > partial!.sentence.count { partial = context }
            return nil
        }

        func rowContext(_ context: SentenceContext) -> SentenceContext {
            if context.sentence.utf16.count > 1000, let partial,
               partial.sentence.utf16.count < context.sentence.utf16.count { return partial }
            return context
        }
    }

    /// The sentence around `selected` on a page (`host`, its web area): `plus` UTF-16 units past `startMarker`. Chrome's
    /// paragraph, sentence and line ranges first, then ancestors' text, where blocks run together are set apart.
    /// ⌥D starts at the selection; a hover starts at its text run, the word `plus` units into it.
    static func webContext(host: AXUIElement, at startMarker: AnyObject, plus: Int, selected: String, deadline: Date,
                           log: inout [String]) -> SentenceContext? {
        // A sentence counts as complete once it ends in terminal punctuation. Chrome ends its sentence, paragraph
        // and line ranges at inline element boundaries, so on a page that italicizes or links a word they stop short
        // ("...victory in pay" | "equity."); an incomplete one is kept only as a last resort.
        var candidates = WebCandidateState()
        /// The paragraph's own text, the selection's offset in it and the sentence cut from it, to see whether an
        /// ancestor's text runs it into its neighbours.
        var paragraph: (text: String, offset: Int?, context: SentenceContext?)?
        /// The sentence's box: `range` holds `text`, the sentence is the `span` of it (where `inserted`, a break was put
        /// in before it). Chrome counts characters from nowhere useful: a range found by counting must read as the
        /// sentence, or the box of all of `range` is taken, which holds it.
        func located(_ context: SentenceContext?, in range: AnyObject, text: String, inserted: Int? = nil) -> SentenceContext? {
            guard var context, let span = context.span, Date() < deadline else { return context }
            var source = span
            if let inserted, span.location >= inserted { source.location -= 2 }
            let ns = text as NSString
            if source.location >= 0, source.length >= 0, source.location <= ns.length,
               source.length <= ns.length - source.location, let start = start(of: range, host: host),
               let index: NSNumber = parameterized(host, "AXIndexForTextMarker", start),
               let spanIndices = textMarkerIndexSpan(base: index.intValue, range: source),
               let a: AnyObject = parameterized(host, "AXTextMarkerForIndex", spanIndices.start as NSNumber),
               let b: AnyObject = parameterized(host, "AXTextMarkerForIndex", spanIndices.end as NSNumber),
               let markers: AnyObject = parameterized(host, "AXTextMarkerRangeForUnorderedTextMarkers", [a, b] as CFArray),
               parameterized(host, "AXStringForTextMarkerRange", markers) as String? == ns.substring(with: source),
               let value: AXValue = parameterized(host, "AXBoundsForTextMarkerRange", markers) {
                context.frame = screenFrame(value)
            } else {
                context.frame = (parameterized(host, "AXBoundsForTextMarkerRange", range) as AXValue?).flatMap(screenFrame)
            }
            return context
        }
        for unit in ["AXParagraphTextMarkerRangeForTextMarker", "AXSentenceTextMarkerRangeForTextMarker", "AXLineTextMarkerRangeForTextMarker"] where Date() < deadline {
            guard let unitRange: AnyObject = parameterized(host, unit, startMarker),
                  let text: String = parameterized(host, "AXStringForTextMarkerRange", unitRange),
                  !text.isEmpty else { continue }
            let offset = length(from: unitRange, to: startMarker, host: host).flatMap { checkedOffset(prefixLength: $0, plus: plus) }
            log.append("web: \(unit) gave \(text.utf16.count) chars, offset \(offset.map(String.init) ?? "?")")
            let local = NSRange(location: offset ?? -1, length: (selected as NSString).length)
            if let column = webColumnContext(text, selection: local, range: unitRange, host: host,
                                             selected: selected, deadline: deadline, log: &log) { return column }
            let cut = located(sentence(in: text, around: local, selected: selected, log: &log), in: unitRange, text: text)
            if unit == "AXParagraphTextMarkerRangeForTextMarker" { paragraph = (text, offset, cut) }
            if let context = candidates.accept(cut) { return context }
        }
        // Climb from the element holding the selection to an ancestor whose whole text holds the full sentence.
        if Date() < deadline, var element: AXUIElement = parameterized(host, "AXUIElementForTextMarker", startMarker) {
            for level in 0...5 where Date() < deadline {
                if level > 0 {
                    guard let parent: AXUIElement = attribute(element, kAXParentAttribute) else { break }
                    element = parent
                }
                let left = deadline.timeIntervalSinceNow
                guard left > 0 else { break }
                AXUIElementSetMessagingTimeout(element, min(requestTimeout, Float(left)))
                let role: String? = attribute(element, kAXRoleAttribute)
                let step = WebAncestorStep(role: role)
                if step == .stop { break }
                guard let range: AnyObject = parameterized(host, "AXTextMarkerRangeForUIElement", element),
                      let text: String = parameterized(host, "AXStringForTextMarkerRange", range), !text.isEmpty else {
                    if step.stopsClimbing { break }
                    continue
                }
                let offset = length(from: range, to: startMarker, host: host).flatMap { checkedOffset(prefixLength: $0, plus: plus) }
                log.append("web: ancestor \(level) (\(role ?? "?")) gave \(text.utf16.count) chars, offset \(offset.map(String.init) ?? "?")")
                let selection = NSRange(location: offset ?? -1, length: (selected as NSString).length)
                if step == .row {
                    if let row = located(sentence(in: text, around: selection, selected: selected, log: &log), in: range, text: text) {
                        return candidates.rowContext(row)
                    }
                    break
                }
                if let column = webColumnContext(text, selection: selection, range: range, host: host,
                                                 selected: selected, deadline: deadline, log: &log) { return column }
                // Checked before anything is taken from it, even as a fallback: run-together blocks aren't sentences.
                var source = text, at = offset, inserted: Int?
                if let paragraph {
                    let glued = gluedEdges(of: paragraph.text, in: text, at: offset.flatMap { a in paragraph.offset.map { a - $0 } },
                                           selection: offset)
                    // A block runs on right after the paragraph: the paragraph ends where a block does, and its sentence
                    // is as long as it gets. What runs on in lowercase, or a number going on ("3:" | "1."), is the same
                    // sentence past an inline element: the ancestor's sentence is taken.
                    if let end = glued.end, startsNewBlock(text, at: end), var whole = paragraph.context {
                        log.append("web: ancestor \(level) runs the next block on; the paragraph ends there")
                        let ending = paragraph.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if ending.hasSuffix(whole.sentence.trimmingCharacters(in: .whitespacesAndNewlines)) { whole.complete = true }
                        return whole
                    }
                    // A block run on before it (a heading): set apart, the sentence is cut from what follows.
                    if let start = glued.start {
                        log.append("web: ancestor \(level) runs a block on before the paragraph; set apart")
                        (source, at) = settingApart(text, at: start, selection: offset)
                        inserted = start
                    }
                }
                let local = NSRange(location: at ?? -1, length: (selected as NSString).length)
                if let context = candidates.accept(located(sentence(in: source, around: local, selected: selected, log: &log),
                                                in: range, text: text, inserted: inserted)) { return context }
                if text.utf16.count > 4000 { break }
            }
        }
        guard var partial = candidates.partial else { return nil }
        log.append("web: using an incomplete sentence")
        // Not shown whole by anything but, perhaps, a colon a range stopped at.
        partial.complete = partial.complete && isWholeInPart(partial.sentence)
        return partial
    }

    /// Chrome's text markers preserve geometry even when its paragraph text runs across visual columns.
    private static func webColumnContext(_ text: String, selection: NSRange, range: AnyObject, host: AXUIElement,
                                         selected: String, deadline: Date, log: inout [String]) -> SentenceContext? {
        guard !containsTabularLine(text), Date() < deadline, selection.location >= 0,
              let start = start(of: range, host: host),
              let index: NSNumber = parameterized(host, "AXIndexForTextMarker", start),
              let baseIndex = validAXTextIndex(index.intValue) else { return nil }
        let end = min(deadline, Date().addingTimeInterval(0.35))
        let window = ScreenText.columnWindow(in: text, selection: selection, box: { word in
            guard let spanIndices = textMarkerIndexSpan(base: baseIndex, range: word),
                  let a: AnyObject = parameterized(host, "AXTextMarkerForIndex", spanIndices.start as NSNumber),
                  let b: AnyObject = parameterized(host, "AXTextMarkerForIndex", spanIndices.end as NSNumber),
                  let markers: AnyObject = parameterized(host, "AXTextMarkerRangeForUnorderedTextMarkers", [a, b] as CFArray),
                  let value: AXValue = parameterized(host, "AXBoundsForTextMarkerRange", markers) else { return nil }
            var frame = CGRect.zero
            return AXValueGetValue(value, .cgRect, &frame) ? frame : nil
        }, timeLeft: { Date() < end })
        guard let window else { return nil }
        log.append("web: limited text to its visual column (\(window.text.utf16.count) chars)")
        guard var context = sentence(in: window.text, around: window.selection, selected: selected, log: &log) else { return nil }
        context.complete = context.complete && isWholeInPart(context.sentence)
        if let span = context.span { context.frame = window.frame(span) }
        return context
    }

    /// Validates an integer index or length returned by Accessibility text-marker APIs, rejecting negative
    /// values and `NSNotFound` (`Int.max` on 64-bit macOS) before any arithmetic can overflow.
    static func validAXTextIndex(_ raw: Int) -> Int? {
        guard raw >= 0, raw != NSNotFound else { return nil }
        return raw
    }

    /// Safely adds a non-negative `plus` offset to an Accessibility prefix length, returning `nil` on negative
    /// inputs, `NSNotFound`, arithmetic overflow, or a result that lands on `NSNotFound`.
    static func checkedOffset(prefixLength: Int, plus: Int) -> Int? {
        guard let base = validAXTextIndex(prefixLength), plus >= 0 else { return nil }
        let (result, overflow) = base.addingReportingOverflow(plus)
        guard !overflow else { return nil }
        return validAXTextIndex(result)
    }

    /// Safely maps a UTF-16 `NSRange` relative to an Accessibility text-marker base index to `(start, end)`.
    static func textMarkerIndexSpan(base: Int, range: NSRange) -> (start: Int, end: Int)? {
        guard let start = checkedOffset(prefixLength: base, plus: range.location),
              let end = checkedOffset(prefixLength: start, plus: range.length) else { return nil }
        return (start, end)
    }

    /// The UTF-16 length from the start of `range` to `marker`, or nil if the host can't measure it.
    private static func length(from range: AnyObject, to marker: AnyObject, host: AXUIElement) -> Int? {
        guard let start = start(of: range, host: host),
              let prefix: AnyObject = parameterized(host, "AXTextMarkerRangeForUnorderedTextMarkers", [start, marker] as CFArray),
              let length: NSNumber = parameterized(host, "AXLengthForTextMarkerRange", prefix) else { return nil }
        return validAXTextIndex(length.intValue)
    }

    /// Breadth-first search of the frontmost window for web areas (the page and its iframes) with a selection.
    private static func selectionInWindowWebAreas(log: inout [String]) -> (host: AXUIElement, range: AnyObject, text: String)? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, requestTimeout)
        guard let window: AXUIElement = attribute(appElement, kAXFocusedWindowAttribute) else { return nil }
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0, webAreas = 0
        let deadline = Date().addingTimeInterval(1.0)
        while !queue.isEmpty, visited < 400, Date() < deadline {
            let (element, depth) = queue.removeFirst()
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.2)
            if attribute(element, kAXRoleAttribute) as String? == "AXWebArea" {
                webAreas += 1
                if let range: AnyObject = attribute(element, "AXSelectedTextMarkerRange"),
                   let text: String = parameterized(element, "AXStringForTextMarkerRange", range),
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    log.append("web: selection found in a window web area (\(visited) elements searched)")
                    return (element, range, text)
                }
            }
            guard depth < 12, let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) else { continue }
            queue += children.prefix(60).map { ($0, depth + 1) }
        }
        log.append("web: searched \(visited) elements, \(webAreas) web areas, no selection")
        return nil
    }

    // MARK: - After ⌘C: placing a selection the app doesn't report (Safari's PDF view, Apple Books)

    /// The sentence around `word`, copied with ⌘C from an app that never reports where its selection is: read
    /// from the text under the pointer, or, in a PDF view, from the only paragraph that contains the word.
    /// In Apple Books it is placed among the texts of the page under the pointer.
    /// - Parameter pointer: screen position in Accessibility coordinates (origin at the top left).
    static func contextAtPointer(for word: String, pointer: CGPoint) async -> (context: SentenceContext?, log: [String]) {
        let provider = Reference.current
        return await Task.detached(priority: .userInitiated) { Reference.pin(provider) { contextAtPointerSync(word, pointer) } }.value
    }

    private static func contextAtPointerSync(_ word: String, _ pointer: CGPoint) -> (SentenceContext?, [String]) {
        var log: [String] = []
        let deadline = Date().addingTimeInterval(captureBudget)
        guard let app = NSWorkspace.shared.frontmostApplication else { return (nil, log) }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, requestTimeout)
        func context(_ value: String, _ range: NSRange, in element: AXUIElement) -> SentenceContext? {
            var context = sentence(in: value, around: range, selected: (value as NSString).substring(with: range), log: &log)
            if let span = context?.span { context?.frame = bounds(of: span, in: element) }
            return context
        }
        // Only a PDF view and Apple Books hide their selection while showing their text. Elsewhere a ⌘C copy stays
        // a word: the pointer need not be on a keyboard selection, and a guessed sentence is worse than none.
        guard let window: AXUIElement = attribute(appElement, kAXFocusedWindowAttribute) else { return (nil, log) }
        let bundleID = app.bundleIdentifier
        // Kindle draws its pages as images and never has AXPage elements; skip the 2,000-node PDF BFS and go straight to OCR.
        if bundleID == "com.amazon.Lassen" || bundleID == "com.amazon.Kindle" {
            log.append("pointer: skipping PDF walk for Kindle")
            return (nil, log)
        }
        // Apple Books EPUBs expose a bookPage tree; check it before walking up to 2,000 elements for PDF AXPage.
        if bundleID == "com.apple.iBooksX",
           let page = bookPage(in: window, pointer: pointer, deadline: deadline, log: &log),
           let placed = placeByGeometry(word, among: staticTexts(under: page.element, within: page.visible, deadline: deadline),
                                        visible: page.visible, pointer: pointer, deadline: deadline,
                                        label: "book page", log: &log) {
            return (context(placed.value, placed.range, in: placed.element), log)
        }
        let pages = pdfPages(in: window, deadline: deadline)
        guard !pages.isEmpty else {
            log.append("pointer: no PDF in the window")
            return (nil, log)
        }

        var hit: AXUIElement?
        let hitError = AXUIElementCopyElementAtPosition(appElement, Float(pointer.x), Float(pointer.y), &hit)
        if hitError == .success, let hit, !geometryOnly {
            AXUIElementSetMessagingTimeout(hit, requestTimeout)
            let value: String? = attribute(hit, kAXValueAttribute)
            log.append("pointer: hit \(attribute(hit, kAXRoleAttribute) as String? ?? "?")/\(attribute(hit, kAXSubroleAttribute) as String? ?? "-"), "
                       + "value \(value.map { "\($0.utf16.count) chars" } ?? "none")")
            if let value, !looseOccurrences(of: word, in: value).isEmpty {
                var point = pointer
                let index = AXValueCreate(.cgPoint, &point).flatMap { (parameterized(hit, kAXRangeForPositionParameterizedAttribute, $0) as AXValue?) }
                    .flatMap(cfRange)?.location
                if let range = occurrence(of: word, in: value, near: index ?? nil) {
                    log.append("pointer: occurrence under the pointer\(index == nil ? " (only one)" : "")")
                    return (context(value, range, in: hit), log)
                }
                log.append("pointer: text under the pointer doesn't place the word")
            }
        } else if hitError != .success {
            log.append("pointer: hit test failed (\(hitError.rawValue))")
        }
        if geometryOnly { hit = nil }

        // A designed PDF puts links, figures and containers over its text: place the word by the on-screen
        // rectangles of its occurrences on the page under the pointer, measuring the nearest text first.
        if let page = pdfPage(hit: hit, pages: pages, pointer: pointer, log: &log), let pageFrame = frame(of: page),
           let placed = placeByGeometry(word, among: staticTexts(under: page, deadline: deadline), visible: pageFrame,
                                        pointer: pointer, deadline: deadline, label: "pdf page", log: &log) {
            return (context(placed.value, placed.range, in: placed.element), log)
        }

        // Selected with the keyboard, or the pointer moved away: a word that occurs once in the PDF's on-screen
        // text layer (the page-point duplicate is not counted twice).
        var found: [(String, NSRange, AXUIElement)] = []
        for page in pages where found.count < 2 && Date() < deadline {
            guard let pageFrame = frame(of: page) else { continue }
            for text in staticTexts(under: page, deadline: deadline) where pageFrame.insetBy(dx: -4, dy: -4).contains(text.frame) {
                found += looseOccurrences(of: word, in: text.value).map { (text.value, $0, text.element) }
            }
        }
        guard found.count == 1 else {
            log.append("pdf: \(found.isEmpty ? "word not found in" : "word occurs more than once in") the PDF text")
            return (nil, log)
        }
        log.append("pdf: the only occurrence in the PDF text")
        return (context(found[0].0, found[0].1, in: found[0].2), log)
    }

    /// Diagnostic (`--clickprobe … --geometry`): skip the hit element's own text to exercise placement by geometry.
    nonisolated(unsafe) static var geometryOnly = false

    /// The occurrence of `word` at the pointer, placed by the on-screen rectangles of its occurrences in `texts`,
    /// measuring the nearest text first. Only rectangles inside `visible` count: a designed PDF repeats its text in
    /// page points, and Apple Books lays a chapter out in columns that sit off screen or behind the other page.
    private static func placeByGeometry(_ word: String, among texts: [(element: AXUIElement, value: String, frame: CGRect)],
                                        visible: CGRect, pointer: CGPoint, deadline: Date, label: String,
                                        log: inout [String]) -> (element: AXUIElement, value: String, range: NSRange)? {
        func distance(_ r: CGRect) -> CGFloat {
            hypot(max(r.minX - pointer.x, 0, pointer.x - r.maxX), max(r.minY - pointer.y, 0, pointer.y - r.maxY))
        }
        var candidates: [(element: AXUIElement, value: String, range: NSRange, rect: CGRect)] = []
        var occurrences = 0, failed = 0, offPage = 0, measured = 0
        measuring: for text in texts.sorted(by: { distance($0.frame) < distance($1.frame) }) {
            AXUIElementSetMessagingTimeout(text.element, 0.3)
            for range in looseOccurrences(of: word, in: text.value) {
                occurrences += 1
                guard measured < 60, Date() < deadline else { break measuring }
                measured += 1
                var cf = CFRange(location: range.location, length: range.length)
                guard let rv = AXValueCreate(.cfRange, &cf),
                      let bounds: AXValue = parameterized(text.element, kAXBoundsForRangeParameterizedAttribute, rv) else { failed += 1; continue }
                var rect = CGRect.zero
                AXValueGetValue(bounds, .cgRect, &rect)
                // Safari lists a designed PDF's text twice: in screen coordinates and in the page's own points
                // (x≈100–540 on a Letter page). Only a word inside the page's screen frame is the one on screen.
                guard visible.insetBy(dx: -2, dy: -2).intersects(rect), rect.intersects(text.frame.insetBy(dx: -2, dy: -2)) else {
                    offPage += 1
                    continue
                }
                candidates.append((text.element, text.value, range, rect))
                if rect.insetBy(dx: -1, dy: -1).contains(pointer) { break measuring }
            }
        }
        let nearest = candidates.map { distance($0.rect) }.min()
        log.append("\(label): \(texts.count) texts, \(occurrences) occurrences, \(candidates.count) placed"
                   + (failed > 0 ? ", \(failed) without bounds" : "") + (offPage > 0 ? ", \(offPage) off the screen layer" : "")
                   + (nearest.map { ", nearest \(Int($0))pt" } ?? ""))
        if let i = nearestRect(candidates.map(\.rect), to: pointer) {
            log.append("\(label): occurrence at the pointer")
            return (candidates[i].element, candidates[i].value, candidates[i].range)
        }
        if occurrences == 0 {
            // Text layer and copy disagree: report the shape of the difference, not the text.
            log.append("\(label): copied word (\(word.utf16.count) chars) not found in the page text")
        }
        return nil
    }

    /// The Apple Books page under the pointer: a web area holding the whole chapter in columns, scrolled so one
    /// column shows. The web area and the element scrolled with it keep the frame of the chapter's first column,
    /// off screen once a later column shows, so the visible part is found walking up from the web area: each
    /// ancestor's frame narrows it, and an ancestor that misses everything below it is the viewport the content
    /// was scrolled out of, so the visible part starts again from that frame. Of the pages whose visible part holds
    /// the pointer, the smallest is the one under it; a larger one is only a container both pages share.
    private static func bookPage(in window: AXUIElement, pointer: CGPoint, deadline: Date,
                                 log: inout [String]) -> (element: AXUIElement, visible: CGRect)? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var webAreas = 0, visited = 0
        var best: (element: AXUIElement, visible: CGRect, index: Int)?
        while !queue.isEmpty, visited < 1000, Date() < deadline {
            let (element, depth) = queue.removeFirst()
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.3)
            guard attribute(element, kAXRoleAttribute) as String? == "AXWebArea" else {
                if depth < 12 { queue += ((attribute(element, kAXChildrenAttribute) as [AXUIElement]?) ?? []).map { ($0, depth + 1) } }
                continue
            }
            webAreas += 1
            guard var visible = frame(of: element) else { continue }
            var node: AXUIElement? = attribute(element, kAXParentAttribute)
            for _ in 0..<12 {
                guard let n = node, let f = frame(of: n) else { break }
                visible = visible.intersects(f) ? visible.intersection(f) : f
                if attribute(n, kAXRoleAttribute) as String? == kAXWindowRole as String { break }
                node = attribute(n, kAXParentAttribute)
            }
            if visible.contains(pointer), best.map({ visible.width * visible.height < $0.visible.width * $0.visible.height }) ?? true {
                best = (element, visible, webAreas)
            }
        }
        guard let best else {
            log.append("book page: pointer on none of \(webAreas) web areas")
            return nil
        }
        log.append("book page: web area \(best.index) of \(webAreas) holds the pointer")
        return (best.element, best.visible)
    }

    /// The PDF page under the pointer: an ancestor of the hit element, or the page whose frame holds the pointer.
    private static func pdfPage(hit: AXUIElement?, pages: [AXUIElement], pointer: CGPoint, log: inout [String]) -> AXUIElement? {
        // The hit element's own page, but only if the pointer is really on it: in a designed PDF the element under
        // the pointer can belong to another page's duplicate text layer.
        var node = hit
        for _ in 0..<12 {
            guard let n = node else { break }
            if attribute(n, kAXRoleAttribute) as String? == "AXPage" {
                if frame(of: n)?.contains(pointer) == true { log.append("pdf page: ancestor of the hit"); return n }
                log.append("pdf page: the hit's page is not under the pointer")
                break
            }
            node = attribute(n, kAXParentAttribute)
        }
        if let index = pages.firstIndex(where: { frame(of: $0)?.contains(pointer) == true }) {
            log.append("pdf page: page \(index + 1) of \(pages.count) holds the pointer")
            return pages[index]
        }
        log.append("pdf page: pointer on none of \(pages.count) pages")
        return nil
    }

    /// The AXPage elements of the window's PDF views, found without descending into the pages.
    private static func pdfPages(in window: AXUIElement, deadline: Date = .distantFuture) -> [AXUIElement] {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var pages: [AXUIElement] = []
        var visited = 0
        while !queue.isEmpty, visited < 2000, Date() < deadline {
            let (element, depth) = queue.removeFirst()
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.3)
            if attribute(element, kAXRoleAttribute) as String? == "AXPage" { pages.append(element); continue }
            guard depth < 14 else { continue }
            queue += ((attribute(element, kAXChildrenAttribute) as [AXUIElement]?) ?? []).map { ($0, depth + 1) }
        }
        return pages
    }

    /// - Parameter within: when given, only texts whose frame meets it are read (Apple Books: the visible page).
    private static func staticTexts(under root: AXUIElement, within: CGRect? = nil,
                                    deadline: Date = .distantFuture) -> [(element: AXUIElement, value: String, frame: CGRect)] {
        var queue = [root]
        var result: [(AXUIElement, String, CGRect)] = []
        var visited = 0
        while !queue.isEmpty, visited < 3000, Date() < deadline {
            let element = queue.removeFirst()
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.3)
            if attribute(element, kAXRoleAttribute) as String? == kAXStaticTextRole as String,
               let frame = frame(of: element), within.map(frame.intersects) ?? true, let value = text(of: element) {
                result.append((element, value, frame))
            }
            queue += (attribute(element, kAXChildrenAttribute) as [AXUIElement]?) ?? []
        }
        return result
    }

    /// A static text's string: its value, or, where the value is left empty (Apple Books), its characters by range.
    private static func text(of element: AXUIElement) -> String? {
        if let value: String = attribute(element, kAXValueAttribute), !value.isEmpty { return value }
        guard let count = (attribute(element, kAXNumberOfCharactersAttribute) as NSNumber?)?.intValue, count > 0 else { return nil }
        var range = CFRange(location: 0, length: count)
        if let text: String = AXValueCreate(.cfRange, &range).flatMap({ parameterized(element, kAXStringForRangeParameterizedAttribute, $0) }) {
            return text
        }
        // Books also gives a text run's string as its description.
        return (attribute(element, kAXDescriptionAttribute) as String?).flatMap { $0.utf16.count == count ? $0 : nil }
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let value: AXValue = attribute(element, "AXFrame") else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(value, .cgRect, &rect) ? rect : nil
    }

    // MARK: - Selection without focus (PDF views)

    /// Finds the deepest element in the front window holding selected text, and reads its sentence. When that
    /// element is one line of a PDF paragraph, the paragraph's lines (the element's siblings) are joined first.
    private static func selectionInWindow(deadline: Date, log: inout [String]) -> (text: String, context: SentenceContext?)? {
        guard Date() < deadline, let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, requestTimeout)
        guard let window: AXUIElement = attribute(appElement, kAXFocusedWindowAttribute) else { return nil }
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var best: (element: AXUIElement, depth: Int)?
        var visited = 0, untrusted = 0
        while !queue.isEmpty, visited < 1500, Date() < deadline {
            let (element, depth) = queue.removeFirst()
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.3)
            if let selected: String = attribute(element, kAXSelectedTextAttribute),
               !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               best.map({ depth > $0.depth }) ?? true {
                // Passed over, not the end of the search: a caption's text may hold the selection the figure claimed.
                if trustsWindowSelection(role: attribute(element, kAXRoleAttribute),
                                         range: (attribute(element, kAXSelectedTextRangeAttribute) as AXValue?).flatMap(cfRange),
                                         characters: (attribute(element, kAXNumberOfCharactersAttribute) as NSNumber?)?.intValue) {
                    best = (element, depth)
                } else {
                    untrusted += 1
                }
            }
            guard depth < 16, let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) else { continue }
            queue += children.prefix(120).map { ($0, depth + 1) }
        }
        guard let element = best?.element, let selected: String = attribute(element, kAXSelectedTextAttribute) else {
            log.append("window: no element with selected text (\(visited) searched"
                       + (untrusted > 0 ? ", \(untrusted) passed over: not in their text)" : ")"))
            return nil
        }
        log.append("window: selection on \(attribute(element, kAXRoleAttribute) as String? ?? "?") at depth \(best!.depth) (\(visited) searched)")
        let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        var lineLog: [String] = []
        // One line of a PDF paragraph ending in a colon may go on below: only terminal punctuation keeps it alone.
        let plain = plainText(element, log: &lineLog)
        if let plain, let context = plain.context, context.complete, isCompleteInPart(context.sentence) {
            log += lineLog
            return (plain.text, context)
        }
        // One line of a paragraph: join the paragraph's lines and cut the sentence from them.
        if let parent: AXUIElement = attribute(element, kAXParentAttribute),
           let siblings: [AXUIElement] = attribute(parent, kAXChildrenAttribute),
           let index = siblings.firstIndex(where: { CFEqual($0, element) }),
           let rangeValue: AXValue = attribute(element, kAXSelectedTextRangeAttribute), let range = cfRange(rangeValue) {
            let lines = siblings.map { (attribute($0, kAXValueAttribute) as String?) ?? "" }
            // Joined only if another line adds text: a paragraph of this one line is no more than the line's own read.
            if lines.filter({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }).count > 1 {
                let (text, local) = joined(lines, selectionIn: index, at: NSRange(location: range.location, length: range.length))
                log.append("window: joined \(lines.count) lines of the paragraph")
                if var context = sentence(in: text, around: local, selected: selected, log: &log) {
                    // Each line's part of the sentence, boxed in that line.
                    if let span = context.span {
                        var offset = 0
                        let frames = zip(siblings, lines).compactMap { line, value -> CGRect? in
                            defer { offset += (value as NSString).length + 1 }
                            let start = max(span.location, offset), end = min(NSMaxRange(span), offset + (value as NSString).length)
                            // A line that won't box its part is boxed whole: the sentence's box may grow, never shrink.
                            guard end > start else { return nil }
                            return bounds(of: NSRange(location: start - offset, length: end - start), in: line) ?? frame(of: line)
                        }
                        context.frame = frames.dropFirst().reduce(frames.first) { $0?.union($1) }
                    }
                    return (trimmed, context)
                }
            }
        }
        log += lineLog
        // The line's own sentence, when the paragraph couldn't be joined: perhaps cut, and said so.
        if let plain, var context = plain.context {
            context.complete = false
            return (plain.text, context)
        }
        return (trimmed, nil)
    }

    /// Roles whose characters are text the reader selects. An image's characters are its accessible name
    /// ("Image", "图像"), and Apple Books reports the selection of a word right after a figure on the figure.
    static let textRoles: Set<String> = [kAXStaticTextRole, kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXWebArea"]

    /// Whether a selection found searching the window is the reader's: on a text element, inside its own text.
    static func trustsWindowSelection(role: String?, range: CFRange?, characters: Int?) -> Bool {
        guard let role, textRoles.contains(role) else { return false }
        return selection(range, fits: characters)
    }

    /// Whether the focused element's selection is the reader's. A text control's stale range still has the right
    /// word; an element of another role is trusted only within its own text, and an image never.
    static func trustsFocusedSelection(role: String?, range: CFRange?, characters: Int?) -> Bool {
        if role == kAXImageRole as String { return false }
        if let role, textRoles.contains(role) { return true }
        return selection(range, fits: characters)
    }

    /// An element that doesn't say where its selection is, or how long its text is, is taken at its word.
    private static func selection(_ range: CFRange?, fits characters: Int?) -> Bool {
        guard let range, let characters else { return true }
        return readWindow(selection: range, total: characters, neighborhood: 0) != nil
    }

    /// The lines of a paragraph joined by line breaks (which segmentation treats as spaces, rejoining hyphenated
    /// words), and the selection's range in that text.
    static func joined(_ lines: [String], selectionIn index: Int, at range: NSRange) -> (text: String, range: NSRange) {
        let offset = lines.prefix(index).reduce(0) { $0 + ($1 as NSString).length + 1 }
        return (lines.joined(separator: "\n"), NSRange(location: offset + range.location, length: range.length))
    }

    // MARK: - AX helpers

    /// The first marker of a text-marker range. Safari doesn't answer the AXStartTextMarkerForTextMarkerRange
    /// query, so the range is taken apart with HIServices first; the query is the fallback for other hosts.
    static func start(of range: AnyObject, host: AXUIElement) -> AnyObject? {
        if CFGetTypeID(range) == AXTextMarkerRangeGetTypeID() {
            return AXTextMarkerRangeCopyStartMarker(range as! AXTextMarkerRange)
        }
        return parameterized(host, "AXStartTextMarkerForTextMarkerRange", range)
    }

    /// Chromium and Electron build their accessibility tree only for assistive apps that ask for it.
    private static var resolvedPIDs = Set<pid_t>()
    private static let enabledLock = NSLock()

    /// - Returns: whether accessibility was just switched on for this app (first capture in it).
    @discardableResult
    static func enableChromiumAccessibility(pid: pid_t, log: inout [String]) -> Bool {
        enabledLock.lock()
        let alreadyResolved = resolvedPIDs.contains(pid)
        enabledLock.unlock()
        guard !alreadyResolved else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, requestTimeout)
        // Electron answers AXManualAccessibility; Chrome and other Chromium browsers build their tree for
        // AXEnhancedUserInterface, the switch screen readers flip. Chrome reports that write as not implemented;
        // it stays because sentence capture in Chrome is verified with it and not without it.
        // Cache successful or definitively unsupported PIDs so repeated captures don't pay cross-process AX IPCs,
        // while retrying after transient failures (no permission yet, or app still launching).
        var sawTransientFailure = false
        for name in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            let status = AXUIElementSetAttributeValue(app, name as CFString, kCFBooleanTrue)
            log.append("\(name): \(status == .success ? "enabled" : "not supported (\(status.rawValue))")")
            if status == .success {
                enabledLock.lock()
                resolvedPIDs.insert(pid)
                enabledLock.unlock()
                return true
            }
            if status == .apiDisabled || status == .cannotComplete { sawTransientFailure = true }
        }
        if !sawTransientFailure {
            enabledLock.lock()
            resolvedPIDs.insert(pid)
            enabledLock.unlock()
        }
        return false
    }

    static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else { return nil }
        return typed(value)
    }

    static func parameterized<T>(_ element: AXUIElement, _ name: String, _ parameter: AnyObject) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &value) == .success,
              let value else { return nil }
        return typed(value)
    }

    /// `as?` to a CF type always succeeds, so values from other apps are checked by CF type ID instead.
    private static func typed<T>(_ value: CFTypeRef) -> T? {
        if T.self == AXUIElement.self { return element(from: value) as? T }
        if T.self == AXValue.self { return axValue(from: value) as? T }
        if T.self == [AXUIElement].self { return ((value as? [AnyObject]) ?? []).compactMap { element(from: $0) } as? T }
        if T.self == [AXValue].self { return ((value as? [AnyObject]) ?? []).compactMap { axValue(from: $0) } as? T }
        return value as? T
    }

    static func element(from value: CFTypeRef) -> AXUIElement? {
        CFGetTypeID(value) == AXUIElementGetTypeID() ? (value as! AXUIElement) : nil
    }

    static func axValue(from value: CFTypeRef) -> AXValue? {
        CFGetTypeID(value) == AXValueGetTypeID() ? (value as! AXValue) : nil
    }

    static func cfRange(_ value: AXValue) -> CFRange? {
        var range = CFRange()
        return AXValueGetValue(value, .cfRange, &range) ? range : nil
    }

    /// Debug aid for `--probe`: selects `word` in the focused text control, then captures like ⌥D does.
    static func probe(selecting word: String) async -> (report: String, capture: SelectionCapture?) {
        var lines: [String] = []
        let system = AXUIElementCreateSystemWide()
        // A freshly opened page often leaves focus in the address bar; move it to the page's web area.
        var webArea: AXUIElement?
        if let focused: AXUIElement = attribute(system, kAXFocusedUIElementAttribute),
           attribute(focused, kAXRoleAttribute) as String? == "AXTextField",
           let app = NSWorkspace.shared.frontmostApplication,
           let window: AXUIElement = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute) {
            var queue = [window]
            var steps = 0
            while !queue.isEmpty, steps < 400 {
                let element = queue.removeFirst()
                steps += 1
                let role = attribute(element, kAXRoleAttribute) as String?
                if role == "AXWebArea" || role == "AXPage" {
                    let status = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    lines.append("focus \(role!): \(status == .success ? "ok" : "error \(status.rawValue)")")
                    if role == "AXWebArea" { webArea = element }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    break
                }
                queue += (attribute(element, kAXChildrenAttribute) as [AXUIElement]? ?? []).prefix(60)
            }
        }
        if webArea == nil, let current: AXUIElement = attribute(system, kAXFocusedUIElementAttribute),
           attribute(current, kAXRoleAttribute) as String? == "AXWebArea" {
            webArea = current
        }
        if webArea == nil, let focused: AXUIElement = attribute(system, kAXFocusedUIElementAttribute)
            ?? NSWorkspace.shared.frontmostApplication.flatMap({ attribute(AXUIElementCreateApplication($0.processIdentifier), kAXFocusedUIElementAttribute) }),
           attribute(focused, kAXRoleAttribute) as String? != "AXTextField",
           let value: String = attribute(focused, kAXValueAttribute) {
            let r = (value as NSString).range(of: word)
            var range = CFRange(location: r.location, length: r.length)
            if r.location != NSNotFound, let axRange = AXValueCreate(.cfRange, &range) {
                let status = AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, axRange)
                lines.append("set selection: \(status == .success ? "ok" : "error \(status.rawValue)")")
            }
        } else if let focused: AXUIElement = webArea ?? attribute(system, kAXFocusedUIElementAttribute),
                  attribute(focused, kAXRoleAttribute) as String? == "AXWebArea",
                  let whole: AnyObject = parameterized(focused, "AXTextMarkerRangeForUIElement", focused),
                  let text: String = parameterized(focused, "AXStringForTextMarkerRange", whole) {
            // Web pages: select through text markers built from character indices (Safari implements this).
            let r = (text as NSString).range(of: word)
            if r.location != NSNotFound,
               let start: AnyObject = parameterized(focused, "AXTextMarkerForIndex", r.location as NSNumber),
               let end: AnyObject = parameterized(focused, "AXTextMarkerForIndex", (r.location + r.length) as NSNumber) {
                let range = AXTextMarkerRangeCreate(nil, start as! AXTextMarker, end as! AXTextMarker)
                let status = AXUIElementSetAttributeValue(focused, "AXSelectedTextMarkerRange" as CFString, range)
                lines.append("set web selection: \(status == .success ? "ok" : "error \(status.rawValue)")")
            }
            // Chrome accepts index markers without selecting anything; then select the whole text node instead.
            let current: AnyObject? = attribute(focused, "AXSelectedTextMarkerRange")
            let selectedNow = current.flatMap { parameterized(focused, "AXStringForTextMarkerRange", $0) as String? } ?? ""
            if selectedNow.isEmpty, let node = staticText(containing: word, under: focused),
               let nodeRange: AnyObject = parameterized(focused, "AXTextMarkerRangeForUIElement", node) {
                let status = AXUIElementSetAttributeValue(focused, "AXSelectedTextMarkerRange" as CFString, nodeRange)
                lines.append("set web selection (whole text node): \(status == .success ? "ok" : "error \(status.rawValue)")")
            }
        } else if let app = NSWorkspace.shared.frontmostApplication,
                  let window: AXUIElement = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute),
                  let line = staticText(containing: word, under: window),
                  let value: String = attribute(line, kAXValueAttribute) {
            // No focus (Safari's PDF view): select the word on the line that holds it. A freshly opened window leaves
            // the URL selected in the address bar, which a reader clicking into the PDF would have cleared.
            if let field: AXUIElement = attribute(system, kAXFocusedUIElementAttribute),
               attribute(field, kAXRoleAttribute) as String? == "AXTextField" {
                var caret = CFRange(location: 0, length: 0)
                if let caretValue = AXValueCreate(.cfRange, &caret) {
                    AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, caretValue)
                }
            }
            let r = (value as NSString).range(of: word)
            var range = CFRange(location: r.location, length: r.length)
            let status = AXValueCreate(.cfRange, &range).map {
                AXUIElementSetAttributeValue(line, kAXSelectedTextRangeAttribute as CFString, $0)
            }
            lines.append("set line selection: \(status == .success ? "ok" : "error \(status?.rawValue ?? 0)")")
        } else {
            lines.append("set selection: no focused text value")
        }
        if let app = NSWorkspace.shared.frontmostApplication {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            var names: CFArray?
            let status = AXUIElementCopyAttributeNames(appElement, &names)
            lines.append("app pid \(app.processIdentifier) attributes (\(status.rawValue)): " + ((names as? [String]) ?? []).joined(separator: ", "))
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            for attempt in 0..<8 {
                var windows: CFTypeRef?, focused: CFTypeRef?
                let we = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windows)
                let fe = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused)
                lines.append("t+\(attempt * 250)ms windows: \((windows as? [AnyObject])?.count ?? -1) (err \(we.rawValue)), focused: \(focused == nil ? "none" : "yes") (err \(fe.rawValue))")
                if focused != nil { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        // The focused element and its ancestors: role, subrole, plain attributes, and anything range- or marker-based.
        if var element: AXUIElement = attribute(system, kAXFocusedUIElementAttribute) {
            for level in 0..<6 {
                var names: CFArray?, params: CFArray?
                AXUIElementCopyAttributeNames(element, &names)
                AXUIElementCopyParameterizedAttributeNames(element, &params)
                let role = attribute(element, kAXRoleAttribute) as String? ?? "?"
                let subrole = attribute(element, kAXSubroleAttribute) as String? ?? "-"
                lines.append("ax[\(level)] \(role)/\(subrole) attrs: " + ((names as? [String]) ?? []).joined(separator: ","))
                let interesting = ((params as? [String]) ?? []).filter { $0.contains("Range") || $0.contains("Marker") || $0.contains("String") }
                if !interesting.isEmpty { lines.append("ax[\(level)] params: " + interesting.joined(separator: ",")) }
                guard let parent: AXUIElement = attribute(element, kAXParentAttribute) else { break }
                element = parent
            }
        }
        // Elements in the front window that can hold a selection (for apps that report no focus, like Safari's PDF view).
        if let app = NSWorkspace.shared.frontmostApplication,
           let window: AXUIElement = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute) {
            var queue: [(AXUIElement, Int)] = [(window, 0)]
            var seen = 0
            var roles: [String: Int] = [:]
            while !queue.isEmpty, seen < 600 {
                let (element, depth) = queue.removeFirst()
                seen += 1
                let role = attribute(element, kAXRoleAttribute) as String? ?? "?"
                roles[role, default: 0] += 1
                var names: CFArray?
                AXUIElementCopyAttributeNames(element, &names)
                let selectionNames = ((names as? [String]) ?? []).filter { $0.contains("Selected") }
                if !selectionNames.isEmpty, lines.filter({ $0.hasPrefix("win ") }).count < 30 {
                    let selected = (attribute(element, kAXSelectedTextAttribute) as String?).map { "\($0.count) chars" } ?? "-"
                    let marker = (attribute(element, "AXSelectedTextMarkerRange") as AnyObject?) != nil
                    lines.append("win d\(depth) \(role)/\(attribute(element, kAXSubroleAttribute) as String? ?? "-") sel=\(selected) marker=\(marker) attrs=\(selectionNames.joined(separator: ","))")
                }
                guard depth < 14, let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) else { continue }
                queue += children.prefix(80).map { ($0, depth + 1) }
            }
            lines.append("window roles: " + roles.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: " "))
        }
        // List the text-marker API the focused element offers, to see which calls a browser implements.
        if let focused: AXUIElement = attribute(system, kAXFocusedUIElementAttribute) {
            var names: CFArray?
            if AXUIElementCopyParameterizedAttributeNames(focused, &names) == .success, let names = names as? [String] {
                lines.append("parameterized: " + names.filter { $0.contains("Marker") || $0.contains("Range") }.sorted().joined(separator: ", "))
            }
        }
        guard let result = await capture() else { return ((lines + ["capture: nil"]).joined(separator: "\n"), nil) }
        lines += result.log
        lines.append("text: \(shown(result.text))")
        if let context = result.context {
            lines.append("sentence: \(shown(context.sentence))")
            lines.append("selected in sentence: \(shown(context.selected)) @\(context.target.location)")
        } else {
            lines.append("sentence: none")
        }
        return (lines.joined(separator: "\n"), SelectionCapture(text: result.text, context: result.context, diagnostics: result.log.joined(separator: "\n")))
    }

    /// Diagnostic reports (`--probe`, `--clickprobe`, `--axtree`) give text as its length unless `--show-text` was
    /// passed, which is meant only for test documents: a report must not carry what the reader was reading.
    nonisolated(unsafe) static var showTextInReports = false

    static func shown(_ text: String) -> String {
        showTextInReports ? text.debugDescription : "<\(text.utf16.count) chars>"
    }

    /// Diagnostic: the accessibility tree of an app's focused window, with each element's role, child count,
    /// selection attributes and the start of its value. Only for test documents: it prints their text.
    static func treeDump(bundleID: String) -> String {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return "not running" }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 1)
        guard let window: AXUIElement = attribute(appElement, kAXFocusedWindowAttribute) ?? attribute(appElement, kAXMainWindowAttribute) else {
            return "no window"
        }
        var lines: [String] = []
        var seenRoles = Set<String>()
        func visit(_ element: AXUIElement, _ depth: Int) {
            guard lines.count < 3000, depth < 30 else { return }
            AXUIElementSetMessagingTimeout(element, 0.5)
            let role = attribute(element, kAXRoleAttribute) as String? ?? "?"
            let subrole = attribute(element, kAXSubroleAttribute) as String? ?? ""
            let children: [AXUIElement] = attribute(element, kAXChildrenAttribute) ?? []
            var line = String(repeating: "  ", count: depth) + role + (subrole.isEmpty ? "" : "/\(subrole)") + " [\(children.count)]"
            if let value: String = attribute(element, kAXValueAttribute) { line += " value=\(shown(String(value.prefix(40))))" }
            if let selected: String = attribute(element, kAXSelectedTextAttribute), !selected.isEmpty { line += " SELECTED=\(shown(String(selected.prefix(40))))" }
            if let range: AXValue = attribute(element, kAXSelectedTextRangeAttribute), let r = cfRange(range) { line += " range=\(r.location)+\(r.length)" }
            if let marker: AnyObject = attribute(element, "AXSelectedTextMarkerRange") {
                let text: String? = parameterized(element, "AXStringForTextMarkerRange", marker)
                line += " MARKER=\(text.map { shown(String($0.prefix(40))) } ?? "nil")"
            }
            if seenRoles.insert(role + subrole).inserted {
                var names: CFArray?
                AXUIElementCopyAttributeNames(element, &names)
                var params: CFArray?
                AXUIElementCopyParameterizedAttributeNames(element, &params)
                line += "\n" + String(repeating: "  ", count: depth) + "  attrs: \((names as? [String] ?? []).joined(separator: ","))"
                line += "\n" + String(repeating: "  ", count: depth) + "  params: \((params as? [String] ?? []).joined(separator: ","))"
            }
            lines.append(line)
            for child in children { visit(child, depth + 1) }
        }
        visit(window, 0)
        return lines.joined(separator: "\n")
    }

    /// Diagnostic for views that refuse a selection set through Accessibility (Safari's PDF view): double-clicks
    /// `word` in the front window's text, then runs the ⌥D capture and reports it with the PDF elements' state.
    static func clickProbe(selecting word: String, scroll: Int32 = 0) async -> String {
        var report: [String] = []
        if scroll != 0, let app = NSWorkspace.shared.frontmostApplication,
           let window: AXUIElement = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute),
           let f = frame(of: window) {
            // Scroll the document under the window's centre, in line steps, to reach a later page.
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: f.midX, y: f.midY), mouseButton: .left)?.post(tap: .cghidEventTap)
            for _ in 0..<abs(scroll) {
                CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: scroll > 0 ? -10 : 10, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard let app = NSWorkspace.shared.frontmostApplication else { return "no app" }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let (word, nth) = probeTarget(word) else { return "no word: give word or word#n, n from 1" }
        guard let window: AXUIElement = attribute(appElement, kAXFocusedWindowAttribute), let windowFrame = frame(of: window) else { return "no window" }
        report.append("window frame: \(windowFrame)")
        var onScreen: [CGRect] = []
        var pages = pdfPages(in: window)
        if pages.isEmpty { pages = [window] }
        for page in pages {
            for text in staticTexts(under: page) {
                for range in looseOccurrences(of: word, in: text.value) {
                    var cf = CFRange(location: range.location, length: range.length)
                    guard let rv = AXValueCreate(.cfRange, &cf),
                          let b: AXValue = parameterized(text.element, kAXBoundsForRangeParameterizedAttribute, rv) else { continue }
                    var rect = CGRect.zero
                    AXValueGetValue(b, .cgRect, &rect)
                    report.append("occurrence bounds \(rect) in text frame \(text.frame)")
                    if windowFrame.contains(CGPoint(x: rect.midX, y: rect.midY)), rect.intersects(text.frame) { onScreen.append(rect) }
                }
            }
        }
        report.append("page frames: \(pages.compactMap { frame(of: $0) })")
        let point: CGPoint? = onScreen.count >= nth ? CGPoint(x: onScreen[nth - 1].midX, y: onScreen[nth - 1].midY) : nil
        guard let point else { return report.joined(separator: "\n") }
        let source = CGEventSource(stateID: .hidSystemState)
        for click in 1...2 {
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(click))
                event?.post(tap: .cghidEventTap)
            }
        }
        try? await Task.sleep(nanoseconds: 700_000_000)
        let system = AXUIElementCreateSystemWide()
        let focused: AXUIElement? = attribute(system, kAXFocusedUIElementAttribute)
        report.append("system focus: \(focused.flatMap { attribute($0, kAXRoleAttribute) as String? } ?? "none")")
        if let capture = await Selection.capture() {
            report.append("capture: text=\(shown(capture.text)) sentence=\(capture.context.map { shown($0.sentence) } ?? "nil")")
            report.append(capture.diagnostics)
        }
        return report.joined(separator: "\n")
    }

    /// "word#2": the second on-screen occurrence of the word in the window's text; nil without a word, or for a
    /// count below one.
    static func probeTarget(_ argument: String) -> (word: String, nth: Int)? {
        let parts = argument.split(separator: "#", omittingEmptySubsequences: false)
        guard let word = parts.first, !word.isEmpty else { return nil }
        let nth = parts.count > 1 ? Int(parts[1]) ?? 1 : 1
        return nth >= 1 ? (String(word), nth) : nil
    }

    private static func staticText(containing word: String, under root: AXUIElement, skipping: Int = 0) -> AXUIElement? {
        var queue = [root]
        var steps = 0, skipped = 0
        while !queue.isEmpty, steps < 3000 {
            let element = queue.removeFirst()
            steps += 1
            if attribute(element, kAXRoleAttribute) as String? == "AXStaticText",
               let value: String = attribute(element, kAXValueAttribute), value.contains(word) {
                if skipped == skipping { return element }
                skipped += 1
            }
            queue += (attribute(element, kAXChildrenAttribute) as [AXUIElement]? ?? []).prefix(80)
        }
        return nil
    }
}
